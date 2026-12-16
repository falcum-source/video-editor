//! Multicam, as in Core/Sources/EditorCore/Multicam.swift: several recordings of the same moment lined up as the
//! angles of a nested sequence; its compound clip shows one angle at a time (`Clip::multicam_angle`, None meaning
//! the first). Switching angle cuts the clip, so the cuts are plain cuts. Lining up by sound needs the files'
//! waveforms, which only the apps read: here the angles start together, by timecode or by sync points.

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use std::collections::HashSet;

/// How the angles of a multicam sequence are lined up. Lists have one entry per angle, in order.
#[derive(Clone, Debug, PartialEq)]
pub enum MulticamSync {
    /// All start together.
    Start,
    /// Each file's start timecode.
    Timecode(Vec<Time>),
    /// The same moment (a clap, a marker) in each file, in the file's own time.
    SyncPoints(Vec<Time>),
    /// Where each file starts in the first file's time, as audio sync finds it from the sound itself.
    Offsets(Vec<Time>),
}

impl MulticamInfo {
    /// Whether a track of the sequence plays while `angle` is shown. A track that is no angle's always plays.
    pub fn plays(&self, track: &Track, angle: i64) -> bool {
        if self.angles.is_empty() { return true; }
        let has = |i: i64| i >= 0 && (i as usize) < self.angles.len();
        let shown = if has(angle) { angle as usize } else { 0 };
        if track.kind == TrackKind::Video {
            if !self.angles.iter().any(|a| a.video_track_id == Some(track.id)) { return true; }
            return self.angles[shown].video_track_id == Some(track.id);
        }
        if !self.angles.iter().any(|a| a.audio_track_id == Some(track.id)) { return true; }
        let heard = if self.audio_follows_video { shown } else if has(self.audio_angle) { self.audio_angle as usize } else { 0 };
        self.angles[heard].audio_track_id == Some(track.id)
    }
}

impl Project {
    /// Lines up media files as the angles of a new multicam sequence: each video on a video track of its own
    /// ("Angle 1"…) with its sound linked on an audio track, a sound file on an audio track only. Starts are on
    /// frames. Gives the sequence's id, which is also its media item's id.
    pub fn create_multicam(&mut self, ids: &[Id], sync: &MulticamSync, name: Option<&str>) -> EditResult<Id> {
        if ids.is_empty() { return Err(EditError::NoSuchMedia); }
        let mut items = vec![];
        for &id in ids {
            match self.media_item(id) {
                Some(item) if matches!(item.kind, MediaKind::Video | MediaKind::Audio) && item.duration >= self.frame() =>
                    items.push(item.clone()),
                _ => return Err(EditError::NoSuchMedia),
            }
        }
        let mut starts: Vec<Time> = match sync {
            MulticamSync::Start => ids.iter().map(|_| Time::ZERO).collect(),
            MulticamSync::Timecode(t) | MulticamSync::Offsets(t) => {
                let first = t.iter().min().copied().unwrap_or(Time::ZERO);
                t.iter().map(|&x| x - first).collect()
            }
            MulticamSync::SyncPoints(t) => {
                let latest = t.iter().max().copied().unwrap_or(Time::ZERO);
                t.iter().map(|&x| latest - x).collect()
            }
        };
        if starts.len() != ids.len() { return Err(EditError::OutOfRange); }
        let rate = self.settings.frame_rate;
        starts = starts.into_iter().map(|s| rate.snap(s)).collect();
        let first = starts.iter().min().copied().unwrap_or(Time::ZERO);
        starts = starts.into_iter().map(|s| s - first).collect();

        let (mut video, mut audio, mut angles) = (vec![], vec![], vec![]);
        for (i, item) in items.iter().enumerate() {
            let name = format!("Angle {}", i + 1);
            let length = Time(self.frames_in(item.duration, 1.0) * self.frame().0);
            let mut angle = MulticamAngle { name: name.clone(), video_track_id: None, audio_track_id: None };
            let link = if item.kind == MediaKind::Video && item.has_audio { Some(Id::new()) } else { None };
            if item.kind == MediaKind::Video {
                let mut clip = Clip::new(item.id, starts[i], length);
                clip.link_id = link;
                clip.transform.fit = self.settings.default_fit;
                let mut track = Track::new(TrackKind::Video, name.clone());
                track.clips = vec![clip];
                angle.video_track_id = Some(track.id);
                video.push(track);
            }
            if item.kind == MediaKind::Audio || item.has_audio {
                let mut clip = Clip::new(item.id, starts[i], length);
                clip.link_id = link;
                // One audio track per angle: a file with several sound tracks plays them all there.
                if item.audio_stream_count() > 1 { clip.set_audio_stream_value(Some(crate::audio_streams::ALL_AUDIO_STREAMS)); }
                let mut track = Track::new(TrackKind::Audio, name);
                track.clips = vec![clip];
                angle.audio_track_id = Some(track.id);
                audio.push(track);
            }
            angles.push(angle);
        }
        let name = name.map(String::from)
            .unwrap_or_else(|| format!("Multicam {}", self.nested.iter().filter(|s| s.multicam.is_some()).count() + 1));
        video.extend(audio);
        let seq = NestedSequence { id: Id::new(), name, tracks: video,
            multicam: Some(MulticamInfo { angles, audio_angle: 0, audio_follows_video: false }) };
        let id = seq.id;
        self.media.push(MediaItem { id, name: seq.name.clone(), kind: MediaKind::Sequence, file_name: String::new(),
            duration: seq.duration(), width: 0, height: 0, frame_rate: None, has_audio: false, extra: Default::default() });
        self.nested.push(seq);
        self.refresh_nested_media();
        Ok(id)
    }

    /// Shows another angle from a time on in a multicam clip (and its linked sound clip): the clip is cut there and
    /// the part after the cut gets the angle (at or before its start, the whole clip does). Gives the id of the clip
    /// that now shows it.
    pub fn switch_angle(&mut self, clip_id: Id, angle: i64, time: Time) -> EditResult<Id> {
        let (t, c) = self.located(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let Some(info) = self.nested_sequence(clip.media_id).and_then(|s| s.multicam.as_ref()) else {
            return Err(EditError::NotACompoundClip);
        };
        if angle < 0 || angle as usize >= info.angles.len() { return Err(EditError::OutOfRange); }
        if clip.multicam_angle.unwrap_or(0) == angle { return Ok(clip_id); }
        let cut = self.settings.frame_rate.snap(time);
        self.transact(|p| {
            let mut target = clip_id;
            if cut > clip.start && cut < clip.end() { target = p.split(clip_id, cut)?.1; }
            for (t, c) in p.unlocked_group(target)? {
                if p.tracks[t].clips[c].media_id == clip.media_id { p.tracks[t].clips[c].multicam_angle = Some(angle); }
            }
            Ok(target)
        })
    }

    /// Which angle's sound a multicam sequence plays, or that it follows the angle shown.
    pub fn set_multicam_audio(&mut self, sequence_id: Id, angle: i64, follows_video: bool) -> EditResult<()> {
        let Some(i) = self.nested.iter().position(|s| s.id == sequence_id && s.multicam.is_some()) else {
            return Err(EditError::NoSuchSequence);
        };
        let info = self.nested[i].multicam.as_mut().unwrap();
        if angle < 0 || angle as usize >= info.angles.len() { return Err(EditError::OutOfRange); }
        info.audio_angle = angle;
        info.audio_follows_video = follows_video;
        Ok(())
    }

    pub(crate) fn multicam_problems(&self) -> Vec<String> {
        let mut out = vec![];
        let mut timelines: Vec<&[Track]> = vec![&self.tracks];
        for seq in self.nested.iter().filter(|s| Some(s.id) != self.focused_sequence) { timelines.push(&seq.tracks); }
        for clip in timelines.into_iter().flatten().flat_map(|t| &t.clips) {
            let Some(angle) = clip.multicam_angle else { continue };
            let Some(info) = self.nested_sequence(clip.media_id).and_then(|s| s.multicam.as_ref()) else {
                out.push("an angle on a clip that isn't multicam".into());
                continue;
            };
            if angle < 0 || angle as usize >= info.angles.len() { out.push("a multicam clip showing an angle it hasn't".into()); }
        }
        for seq in &self.nested {
            let (Some(info), Some(ts)) = (seq.multicam.as_ref(), self.sequence_tracks(seq.id)) else { continue };
            let ids: HashSet<Id> = ts.iter().map(|t| t.id).collect();
            for a in &info.angles {
                if a.video_track_id.is_some_and(|v| !ids.contains(&v)) { out.push("a multicam angle without its track".into()); }
                if a.audio_track_id.is_some_and(|s| !ids.contains(&s)) { out.push("a multicam angle without its track".into()); }
            }
            if !info.angles.is_empty() && (info.audio_angle < 0 || info.audio_angle as usize >= info.angles.len()) {
                out.push("multicam sound from an angle it hasn't".into());
            }
        }
        out
    }
}
