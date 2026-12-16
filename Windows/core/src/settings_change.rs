//! Changing a project's frame size and frame rate after it was made, as Core/Sources/EditorCore/
//! ProjectSettingsChange.swift.

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::{FrameRate, Time};

impl Project {
    /// Changes the frame's size, the frame rate, or both (None keeps that one as it is). With a new frame rate every
    /// clip and marker moves to the nearest frame of it: clips keep their order and never overlap (one pushed a
    /// frame later where two would touch the same frame), stay at least a frame long and inside their media, and
    /// fades and transitions stay on frames. Keyframes are kept: they are in the clip's own media time. A size that
    /// isn't positive is refused.
    /// Nested sequences move to the new frames too, and their media items take the new size and rate.
    pub fn change_settings(&mut self, size: Option<(i64, i64)>, rate: Option<FrameRate>) -> EditResult<()> {
        let mut changed = false;
        if let Some((width, height)) = size {
            if width <= 0 || height <= 0 { return Err(EditError::OutOfRange); }
            if width != self.settings.width || height != self.settings.height {
                self.settings.width = width;
                self.settings.height = height;
                // Picked by hand: the first video put in an empty project no longer replaces it.
                self.settings.size_chosen = true;
                changed = true;
            }
        }
        if let Some(rate) = rate.filter(|&r| r != self.settings.frame_rate) {
            self.adopt_frame_rate(rate);
            changed = true;
        }
        if changed && !self.nested.is_empty() { self.refresh_nested_media(); }
        Ok(())
    }

    /// Moves to a new frame rate: every timeline (nested sequences too), its markers and the in and out marks go to
    /// its frames. Nested sequences' media items are left to `refresh_nested_media`.
    pub(crate) fn adopt_frame_rate(&mut self, rate: FrameRate) {
        self.settings.frame_rate = rate;
        self.snap_to_frames();
        // Snapped track by track, linked clips can come out of step: those links come apart, as when pasting.
        self.repair_links();
        // The sequence being edited is `tracks` here (just snapped); its stored copy is replaced when it is taken back.
        for i in 0..self.nested.len() {
            if Some(self.nested[i].id) == self.focused_sequence { continue; }
            let mut view = self.clone();
            view.tracks = self.nested[i].tracks.clone();
            view.nested = vec![];
            view.snap_to_frames();
            view.repair_links();
            self.nested[i].tracks = view.tracks;
        }
        self.snap_marks_to_frames();
    }

    /// Puts the timeline's and the media files' in and out marks back on the project's frames, as setting them does
    /// (an out mark at or before its in mark is dropped). Their order in `source_marks` is kept.
    fn snap_marks_to_frames(&mut self) {
        let (marks_in, marks_out) = (self.in_point.take(), self.out_point.take());
        if let Some(o) = marks_out { self.set_out_point(Some(o)); }
        if let Some(i) = marks_in { self.set_in_point(Some(i)); }
        for marks in self.source_marks.clone() {
            self.source_marks.retain(|m| m.media_id != marks.media_id);
            if let Some(o) = marks.out_point { let _ = self.set_source_out(marks.media_id, Some(o)); }
            if let Some(i) = marks.in_point { let _ = self.set_source_in(marks.media_id, Some(i)); }
        }
    }

    /// Puts every clip and marker back on the project's frames (after its frame rate changed).
    pub(crate) fn snap_to_frames(&mut self) {
        let rate = self.settings.frame_rate;
        let frame = self.frame();
        for t in 0..self.tracks.len() {
            let mut cursor = Time::ZERO;
            for c in 0..self.tracks[t].clips.len() {
                let mut clip = self.tracks[t].clips[c].clone();
                // A nested sequence's own time is on the project's frames too, so a compound clip starts in it on one.
                let is_sequence = self.media_item(clip.media_id).is_some_and(|m| m.kind == MediaKind::Sequence);
                if is_sequence { clip.source_start = rate.snap(clip.source_start).max(Time::ZERO); }
                let start = rate.snap(clip.start).max(cursor);
                let mut length = (rate.snap(clip.end()) - start).max(frame);
                if let Some(source) = self.source_length(&clip) {
                    // Never more frames than the media has left after where the clip starts in it.
                    let available = self.frames_from_source_start(&clip, source);
                    if available >= 1 {
                        length = length.min(Time(available * frame.0));
                    } else {
                        // Less than a frame left (the clip was its media's last frame at the old rate): it starts
                        // that much earlier in the media instead.
                        // That much is what a frame of it plays (its speed ramp included).
                        length = frame;
                        clip.duration = frame;
                        clip.source_start = (source - clip.source_duration()).max(Time::ZERO);
                        // In a nested sequence, on one of its frames (its end needn't be on one).
                        if is_sequence { clip.source_start = rate.floor(clip.source_start); }
                    }
                }
                clip.start = start;
                clip.duration = length;
                self.clamp_fades(&mut clip);
                if let Some(transition) = clip.transition_in.as_mut() {
                    transition.duration = frame.max(rate.floor(transition.duration));
                }
                cursor = clip.end();
                self.tracks[t].clips[c] = clip;
            }
        }
        for m in &mut self.markers { m.time = rate.snap(m.time).max(Time::ZERO); }
        self.markers.sort_by_key(|m| m.time);
    }

    /// Links clips (and the clips already linked to them) into one group, as `link` in Links.swift: on different
    /// tracks, at the same place and length, the same media playing the same moments. Gives the new link's id.
    pub fn link(&mut self, clip_ids: &[Id]) -> EditResult<Id> {
        let mut ids: Vec<Id> = vec![];
        for &id in clip_ids {
            for (t, c) in self.unlocked_group(id)? {
                let clip = self.tracks[t].clips[c].id;
                if !ids.contains(&clip) { ids.push(clip); }
            }
        }
        if ids.len() < 2 { return Err(EditError::NotLinkable); }
        let at: Vec<(usize, usize)> = ids.iter().filter_map(|&id| self.locate(id)).collect();
        let clips: Vec<&Clip> = at.iter().map(|&(t, c)| &self.tracks[t].clips[c]).collect();
        let tracks: std::collections::HashSet<usize> = at.iter().map(|a| a.0).collect();
        if tracks.len() != at.len() || clips.iter().any(|c| c.start != clips[0].start || c.duration != clips[0].duration) {
            return Err(EditError::NotLinkable);
        }
        if clips.iter().any(|a| clips.iter().any(|b| a.media_id == b.media_id && !a.plays_same_time(b))) {
            return Err(EditError::NotLinkable);
        }
        let link = Id::new();
        for (t, c) in at { self.tracks[t].clips[c].link_id = Some(link); }
        Ok(link)
    }
}
