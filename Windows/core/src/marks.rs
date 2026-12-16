//! In and out marks, as in Core/Sources/EditorCore/Marks.swift: on the timeline (`Project::in_point` /
//! `out_point`) for lift, extract and fit to fill; in media files (`Project::source_marks`) for three-point edits.
//!
//! - Marks are on frames. The out mark is where the marked part ends (the first frame not in it).
//! - An in mark after the out mark (or the other way round) drops the other mark.
//! - Lift removes the marked part from the chosen tracks and leaves a gap; extract also closes the gap. Clips across
//!   the marks are cut there. Linked clips of what is cut are cut on their tracks too, so link groups stay together;
//!   the edit is refused (`TrackLocked`) if one of those tracks is locked.
//! - A three-point edit (`source_edit`) puts the marked part of a media file (all of it when unmarked) at the
//!   timeline in mark, else ending at the timeline out mark, else at the playhead. Fit to fill changes the speed so
//!   it fills the timeline in to out.

use crate::edits::{EditError, EditResult, PlaceMode};
use crate::model::*;
use crate::time::{Time, TimeRange};
use std::collections::BTreeSet;

/// How a three-point edit makes room on the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SourceEditMode {
    /// Pushes what comes after it later (and cuts a clip the in point falls inside).
    Insert,
    /// Replaces what it covers.
    Overwrite,
}

impl SourceEditMode {
    pub fn title(self) -> &'static str { if self == SourceEditMode::Insert { "Insert" } else { "Overwrite" } }
}

impl Project {
    // MARK: Timeline marks

    /// From the in mark (or the start) to the out mark (or the end of the timeline); None with no marks, or when
    /// that is empty.
    pub fn marked_range(&self) -> Option<TimeRange> {
        if self.in_point.is_none() && self.out_point.is_none() { return None; }
        let start = self.in_point.unwrap_or(Time::ZERO);
        let end = self.out_point.unwrap_or_else(|| self.duration());
        if end > start { Some(TimeRange::new(start, end - start)) } else { None }
    }

    /// Sets (None: clears) the in mark, snapped to frames. An out mark at or before it is dropped.
    pub fn set_in_point(&mut self, time: Option<Time>) {
        self.in_point = time.map(|t| self.settings.frame_rate.snap(t).max(Time::ZERO));
        if let (Some(i), Some(o)) = (self.in_point, self.out_point) { if o <= i { self.out_point = None; } }
    }

    /// Sets (None: clears) the out mark, where the marked part ends, snapped to frames. An in mark at or after it is
    /// dropped; an out mark at zero is none.
    pub fn set_out_point(&mut self, time: Option<Time>) {
        self.out_point = time.map(|t| self.settings.frame_rate.snap(t).max(Time::ZERO));
        if self.out_point == Some(Time::ZERO) { self.out_point = None; }
        if let (Some(i), Some(o)) = (self.in_point, self.out_point) { if o <= i { self.in_point = None; } }
    }

    pub fn clear_in_out(&mut self) { self.in_point = None; self.out_point = None; }

    /// Marks in and out around a clip (its link group shares its place).
    pub fn mark_clip(&mut self, clip_id: Id) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        let clip = &self.tracks[t].clips[c];
        (self.in_point, self.out_point) = (Some(clip.start), Some(clip.end()));
        Ok(())
    }

    // MARK: Lift and extract

    /// The tracks a lift or extract works on: the chosen ones (every unlocked track when None) and the tracks of
    /// clips linked to clips it cuts. Refused when one of them is locked.
    pub(crate) fn marked_tracks(&self, track_ids: Option<&[Id]>, range: TimeRange) -> EditResult<BTreeSet<usize>> {
        let mut ts: BTreeSet<usize> = match track_ids {
            Some(ids) => {
                let ts = ids.iter().map(|&id| self.track_index(id)).collect::<EditResult<BTreeSet<usize>>>()?;
                if ts.iter().any(|&t| self.tracks[t].locked) { return Err(EditError::TrackLocked); }
                ts
            }
            None => (0..self.tracks.len()).filter(|&t| !self.tracks[t].locked).collect(),
        };
        let mut queue: Vec<usize> = ts.iter().copied().collect();
        while let Some(t) = queue.pop() {
            for clip in self.tracks[t].clips.iter().filter(|c| c.range().overlaps(&range)) {
                let Some(link) = clip.link_id else { continue };
                for (other, _) in self.link_locations(link) {
                    if ts.insert(other) { queue.push(other); }
                }
            }
        }
        if ts.iter().any(|&t| self.tracks[t].locked) { return Err(EditError::TrackLocked); }
        Ok(ts)
    }

    /// Removes the marked part from the tracks and leaves a gap: clips across the marks are cut there. `track_ids`
    /// None: every track that isn't locked. `NoMarks` without marks. Gives the range removed.
    pub fn lift(&mut self, track_ids: Option<&[Id]>) -> EditResult<TimeRange> {
        let range = self.marked_range().ok_or(EditError::NoMarks)?;
        let ts = self.marked_tracks(track_ids, range)?;
        self.carve(&ts.into_iter().collect::<Vec<_>>(), range);
        Ok(range)
    }

    /// Removes the marked part and closes the gap: what comes after it on the tracks (and on the tracks of clips
    /// linked to what moves) moves earlier. The marks are kept.
    pub fn extract(&mut self, track_ids: Option<&[Id]>) -> EditResult<TimeRange> {
        let range = self.marked_range().ok_or(EditError::NoMarks)?;
        let ts = self.marked_tracks(track_ids, range)?;
        self.transact(|p| {
            p.carve(&ts.iter().copied().collect::<Vec<_>>(), range);
            p.ripple_shift(&ts, range.end(), Time::ZERO - range.duration)
        })?;
        Ok(range)
    }

    // MARK: Source marks

    pub fn source_marks_of(&self, media_id: Id) -> Option<&SourceMarks> { self.source_marks.iter().find(|m| m.media_id == media_id) }

    fn change_source_marks(&mut self, media_id: Id, change: impl FnOnce(&mut SourceMarks, Time)) -> EditResult<()> {
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?;
        if item.kind != MediaKind::Video && item.kind != MediaKind::Audio { return Err(EditError::WrongTrackKind); }
        let length = item.duration;
        let mut marks = self.source_marks_of(media_id).cloned()
            .unwrap_or(SourceMarks { media_id, in_point: None, out_point: None });
        change(&mut marks, length);
        self.source_marks.retain(|m| m.media_id != media_id);
        if marks.in_point.is_some() || marks.out_point.is_some() { self.source_marks.push(marks); }
        Ok(())
    }

    /// Sets (None: clears) a media file's in mark, in the file's time, snapped to frames and inside the file. Only
    /// video and sound files have marks (`WrongTrackKind` otherwise).
    pub fn set_source_in(&mut self, media_id: Id, time: Option<Time>) -> EditResult<()> {
        let rate = self.settings.frame_rate;
        self.change_source_marks(media_id, |marks, length| {
            marks.in_point = time.map(|t| rate.snap(t).clamped(Time::ZERO, (length - rate.frame()).max(Time::ZERO)));
            if let (Some(i), Some(o)) = (marks.in_point, marks.out_point) { if o <= i { marks.out_point = None; } }
        })
    }

    /// Sets (None: clears) a media file's out mark (where the marked part ends), snapped to frames and inside the file.
    pub fn set_source_out(&mut self, media_id: Id, time: Option<Time>) -> EditResult<()> {
        let rate = self.settings.frame_rate;
        self.change_source_marks(media_id, |marks, length| {
            marks.out_point = time.map(|t| rate.snap(t).min(length));
            if marks.out_point.is_some_and(|o| o <= Time::ZERO) { marks.out_point = None; }
            if let (Some(i), Some(o)) = (marks.in_point, marks.out_point) { if o <= i { marks.in_point = None; } }
        })
    }

    pub fn clear_source_marks(&mut self, media_id: Id) { self.source_marks.retain(|m| m.media_id != media_id); }

    /// The marked part of a video or sound file (all of it where unmarked), in the file's time. None for a picture,
    /// a title or no such media.
    pub fn source_range_of(&self, media_id: Id) -> Option<TimeRange> {
        let item = self.media_item(media_id)?;
        if !item.has_length() { return None; }
        let marks = self.source_marks_of(media_id);
        let start = marks.and_then(|m| m.in_point).unwrap_or(Time::ZERO).min(item.duration);
        let end = marks.and_then(|m| m.out_point).unwrap_or(item.duration).min(item.duration);
        if end > start { Some(TimeRange::new(start, end - start)) } else { None }
    }

    // MARK: Three-point edit

    /// Puts the marked part of a media file on the timeline (a three-point edit). Where: the timeline's in mark;
    /// else ending at its out mark; else at `playhead`. How long: the source marks (all of the file where unmarked;
    /// a picture or title gets `STILL_DURATION`); with in and out marked on the timeline and no source out mark, the
    /// timeline's marked length (no further than the file goes).
    ///
    /// `video_track` takes the picture, `audio_track` the sound: a video with sound given both goes on both,
    /// linked; given only a video track its picture goes alone, silent; given only an audio track its sound alone.
    ///
    /// `fit_to_fill`: the clip fills the timeline's in to out exactly, its speed changed to fit (`NoMarks` without
    /// both marks; `OutOfRange` when that speed is out of range). Gives the clips placed (the picture first).
    pub fn source_edit(&mut self, media_id: Id, mode: SourceEditMode, playhead: Time, video_track: Option<Id>,
                       audio_track: Option<Id>, fit_to_fill: bool) -> EditResult<Vec<Clip>> {
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?.clone();
        let rate = self.settings.frame_rate;
        let frame = self.frame();
        let v = video_track.map(|id| self.track_index(id)).transpose()?.filter(|_| Project::fits(&item, TrackKind::Video));
        let a = audio_track.map(|id| self.track_index(id)).transpose()?.filter(|_| Project::fits(&item, TrackKind::Audio));
        for t in [v, a].into_iter().flatten() {
            let want = if Some(t) == v { TrackKind::Video } else { TrackKind::Audio };
            if self.tracks[t].kind != want { return Err(EditError::WrongTrackKind); }
            if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        }
        if v.is_none() && a.is_none() { return Err(EditError::NoSuchTrack); }
        self.check_placeable(&item)?;

        // The part of the media, and the clip's length and speed.
        let has_length = item.has_length();
        let marks = self.source_marks_of(media_id).cloned();
        let timeline_marks = match (self.in_point, self.out_point) { (Some(i), Some(o)) if o > i => Some((i, o)), _ => None };
        let mut source_start = Time::ZERO;
        let mut speed = 1.0;
        let duration;
        if fit_to_fill {
            let (i, o) = timeline_marks.ok_or(EditError::NoMarks)?;
            duration = o - i;
            if has_length {
                let source = self.source_range_of(media_id).ok_or(EditError::OutOfRange)?;
                source_start = source.start;
                speed = source.duration.0 as f64 / duration.0 as f64;
                if !(Project::SPEED_MIN..=Project::SPEED_MAX).contains(&speed) { return Err(EditError::OutOfRange); }
            }
        } else if has_length {
            let mut source = self.source_range_of(media_id).ok_or(EditError::OutOfRange)?;
            if let (None, Some((i, o))) = (marks.as_ref().and_then(|m| m.out_point), timeline_marks) {
                source.duration = source.duration.min(o - i);
            }
            source_start = source.start;
            duration = Time(self.frames_in(source.duration, 1.0) * frame.0);
        } else {
            duration = match timeline_marks { Some((i, o)) => o - i, None => rate.floor(Project::STILL_DURATION) };
        }
        if duration < frame { return Err(EditError::OutOfRange); }

        // Where it goes.
        let mut start = rate.snap(playhead);
        if let Some(i) = self.in_point { start = i } else if let Some(o) = self.out_point { start = o - duration }
        start = start.max(Time::ZERO);

        let mut clip = Clip::new(media_id, start, duration);
        clip.source_start = source_start;
        clip.speed = speed;
        clip.transform.fit = self.settings.default_fit;
        if item.kind == MediaKind::Title {
            clip.title = self.tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == media_id)
                .and_then(|c| c.title.clone())
                .or_else(|| Some(crate::title::default_title(&item.name)));
            clip.graphic = self.placed_graphic(media_id);
        }
        let place = if mode == SourceEditMode::Insert { PlaceMode::Ripple } else { PlaceMode::Overwrite };
        self.transact(|p| {
            let mut items: Vec<(Clip, usize)> = vec![];
            if let Some(v) = v {
                let mut picture = clip.clone();
                if item.kind == MediaKind::Video && item.has_audio && a.is_none() { picture.muted = true; }
                items.push((picture, v));
            }
            if let Some(a) = a {
                let mut sound = clip.clone();
                sound.id = Id::new();
                sound.transform = ClipTransform::default();
                // A file with several sound tracks: one clip per stream from `a` down, or one of them all.
                let layout = p.settings.audio_stream_layout;
                items.extend(p.stream_sound_clips(sound, &item, layout, Some(a), None));
            }
            if items.len() > 1 {
                let link = Id::new();
                for item in items.iter_mut() { item.0.link_id = Some(link); }
            }
            p.place_together(items, place)
        })
    }
}
