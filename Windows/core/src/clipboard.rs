//! Copying and pasting clips, as in Core/Sources/EditorCore/Clipboard.swift (Premiere's Copy, Cut, Paste, Paste
//! Insert and Option-drag duplicate). A `ClipClipboard` is a plain value that can be saved as JSON, so it goes on the
//! system clipboard and pastes into another project: it carries the media items its clips use and the nested
//! sequences compound clips show. Paste gives every clip a new id; linked clips stay linked to each other and a
//! copied group becomes a new group of its own. Into a project with another frame rate, places and lengths are put on
//! its frames (never longer than they were).

use crate::edits::{EditError, EditResult, PlaceMode};
use crate::model::*;
use crate::time::{FrameRate, Time};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet, VecDeque};

/// The clips of one copied track.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardLane {
    pub kind: TrackKind,
    /// Its place among the copied tracks of its kind, from the first one: up for video (0 is the lowest video track
    /// copied), down for sound (0 is the top sound track copied).
    pub offset: i64,
    /// The track's name where it was copied (for showing).
    pub track_name: String,
    /// In time order; `start` counts from the earliest copied clip's start.
    pub clips: Vec<Clip>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipClipboard {
    pub format: i64,
    /// The project it was copied from, and the nested sequence if one was being edited.
    pub source_project: Id,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub source_sequence: Option<Id>,
    /// The frame rate it was copied at.
    pub frame_rate: FrameRate,
    /// The place, among the tracks of its kind, of the lowest video track and the top sound track copied.
    pub video_base: i64,
    pub audio_base: i64,
    pub lanes: Vec<ClipboardLane>,
    /// Every media item a clip uses, and the media of the nested sequences below.
    pub media: Vec<MediaItem>,
    /// The nested sequences the compound clips show (and the ones those show).
    pub nested: Vec<NestedSequence>,
    /// The clip asked for first: where Paste Attributes takes its settings from.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub primary: Option<Id>,
}

impl ClipClipboard {
    /// Raised when the saved form changes in a way an older app can't read.
    pub const CURRENT_FORMAT: i64 = 1;
    /// The clipboard format name the iPad app uses for it.
    pub const TYPE_IDENTIFIER: &'static str = "com.destinova.studio.clips";

    pub fn is_empty(&self) -> bool { self.lanes.iter().all(|l| l.clips.is_empty()) }
    pub fn clip_count(&self) -> usize { self.lanes.iter().map(|l| l.clips.len()).sum() }
    /// From the earliest copied clip's start to the latest one's end.
    pub fn duration(&self) -> Time { self.clips().map(|c| c.end()).max().unwrap_or(Time::ZERO) }
    pub fn clips(&self) -> impl Iterator<Item = &Clip> { self.lanes.iter().flat_map(|l| l.clips.iter()) }
    pub fn has_video(&self) -> bool { self.lanes.iter().any(|l| l.kind == TrackKind::Video && !l.clips.is_empty()) }
    pub fn has_audio(&self) -> bool { self.lanes.iter().any(|l| l.kind == TrackKind::Audio && !l.clips.is_empty()) }
    /// The media items whose files a paste into another project needs.
    pub fn media_with_files(&self) -> Vec<&MediaItem> {
        self.media.iter().filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Image)).collect()
    }

    /// The clip Paste Attributes takes its settings from (the clip asked for first, else the first copied), and the
    /// clip that plays its sound (its linked sound clip, when that was copied too).
    pub fn attribute_source(&self) -> Option<(Clip, Clip)> {
        let all: Vec<&Clip> = self.clips().collect();
        let first = all.iter().find(|c| Some(c.id) == self.primary).or(all.first())?;
        let audio: HashSet<Id> = self.lanes.iter().filter(|l| l.kind == TrackKind::Audio).flat_map(|l| l.clips.iter().map(|c| c.id)).collect();
        if !audio.contains(&first.id) {
            if let Some(link) = first.link_id {
                if let Some(sound) = all.iter().find(|c| c.link_id == Some(link) && c.media_id == first.media_id && audio.contains(&c.id)) {
                    return Some(((*first).clone(), (*sound).clone()));
                }
            }
        }
        Some(((*first).clone(), (*first).clone()))
    }

    /// Whether the clip given is on a sound lane.
    pub fn is_sound(&self, clip_id: Id) -> bool {
        self.lanes.iter().any(|l| l.kind == TrackKind::Audio && l.clips.iter().any(|c| c.id == clip_id))
    }

    /// For the system clipboard (keys sorted, as the iPad writes it).
    pub fn encoded(&self) -> String {
        let value = serde_json::to_value(self).expect("a clipboard always encodes");
        serde_json::to_string(&value).expect("a clipboard always encodes")
    }

    /// Refused when made by a newer app or not a clipboard at all.
    pub fn decode(text: &str) -> Result<ClipClipboard, String> {
        #[derive(Deserialize)]
        struct Head { format: i64 }
        let head: Head = serde_json::from_str(text).map_err(|e| format!("Not copied clips: {e}"))?;
        if head.format > Self::CURRENT_FORMAT { return Err("These clips were copied by a newer version of the app.".into()); }
        serde_json::from_str(text).map_err(|e| format!("The copied clips are damaged: {e}"))
    }
}

impl Project {
    // MARK: Copy

    /// The clips (with their links and groups) as a clipboard. `NoSuchClip` when none of them is there. Changes
    /// nothing: a cut is a copy and then `remove_clips`.
    pub fn copy_clips(&self, clip_ids: &[Id]) -> EditResult<ClipClipboard> {
        let ids = self.selection_closure(clip_ids);
        if ids.is_empty() { return Err(EditError::NoSuchClip); }
        let chosen: HashSet<Id> = ids.iter().copied().collect();
        let picked: Vec<usize> = (0..self.tracks.len()).filter(|&t| self.tracks[t].clips.iter().any(|c| chosen.contains(&c.id))).collect();
        let earliest = self.tracks.iter().flat_map(|t| &t.clips).filter(|c| chosen.contains(&c.id)).map(|c| c.start).min().unwrap();
        let video: Vec<usize> = (0..self.tracks.len()).filter(|&t| self.tracks[t].kind == TrackKind::Video).collect();
        let audio: Vec<usize> = (0..self.tracks.len()).filter(|&t| self.tracks[t].kind == TrackKind::Audio).collect();
        let index = |list: &[usize], t: usize| list.iter().position(|&x| x == t);
        let video_base = picked.iter().filter_map(|&t| index(&video, t)).min().unwrap_or(0) as i64;
        let audio_base = picked.iter().filter_map(|&t| index(&audio, t)).min().unwrap_or(0) as i64;

        let mut lanes = vec![];
        for &t in &picked {
            let track = &self.tracks[t];
            let mut clips = vec![];
            for (i, clip) in track.clips.iter().enumerate() {
                if !chosen.contains(&clip.id) { continue; }
                let mut c = clip.clone();
                c.start -= earliest;
                // A transition only from a clip that comes along and touches this one.
                let before = if i > 0 { Some(&track.clips[i - 1]) } else { None };
                if !before.is_some_and(|b| chosen.contains(&b.id) && b.end() == clip.start) { c.transition_in = None; }
                clips.push(c);
            }
            let offset = if track.kind == TrackKind::Video { index(&video, t).unwrap_or(0) as i64 - video_base }
                         else { index(&audio, t).unwrap_or(0) as i64 - audio_base };
            lanes.push(ClipboardLane { kind: track.kind, offset, track_name: track.name.clone(), clips });
        }

        // The media they use, and the nested sequences (with their media) compound clips show, all the way down.
        let (mut media_ids, mut seen, mut sequences) = (vec![], HashSet::new(), vec![]);
        let mut queue: VecDeque<Id> = lanes.iter().flat_map(|l| l.clips.iter().map(|c| c.media_id)).collect();
        while let Some(id) = queue.pop_front() {
            if !seen.insert(id) { continue; }
            let Some(item) = self.media_item(id) else { continue };
            media_ids.push(id);
            if item.kind == MediaKind::Sequence {
                if let (Some(ts), Some(seq)) = (self.sequence_tracks(id), self.nested_sequence(id)) {
                    let mut seq = seq.clone();
                    seq.tracks = ts.to_vec();   // the sequence being edited: as it is now
                    queue.extend(seq.tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.media_id)));
                    sequences.push(seq);
                }
            }
        }
        let primary = clip_ids.iter().copied().find(|id| chosen.contains(id));
        Ok(ClipClipboard {
            format: ClipClipboard::CURRENT_FORMAT, source_project: self.id, source_sequence: self.focused_sequence,
            frame_rate: self.settings.frame_rate, video_base, audio_base, lanes,
            media: media_ids.iter().filter_map(|&id| self.media_item(id).cloned()).collect(), nested: sequences, primary,
        })
    }

    // MARK: Paste

    /// Puts a clipboard's clips on the timeline with their earliest start at `time` (snapped to a frame), each copied
    /// track on a track of its kind: the lowest copied video track on `video_track`, the top copied sound track on
    /// `audio_track`, the others above or below them as they were (None: the track numbers they were copied from).
    /// Tracks that aren't there are added. `Overwrite` (Paste) replaces what the clips cover; `Ripple` (Paste Insert)
    /// moves what comes later along; `NearestFree` puts them at the nearest time where they all fit. Media and nested
    /// sequences the project lacks are added. Gives the new clips' ids, in timeline order.
    pub fn paste(&mut self, board: &ClipClipboard, time: Time, video_track: Option<Id>, audio_track: Option<Id>,
                 mode: PlaceMode) -> EditResult<Vec<Id>> {
        let base = |p: &Project, id: Option<Id>, kind: TrackKind, fallback: i64| -> EditResult<i64> {
            let Some(id) = id else { return Ok(fallback) };
            let t = p.track_index(id)?;
            if p.tracks[t].kind != kind { return Err(EditError::WrongTrackKind); }
            Ok((0..p.tracks.len()).filter(|&i| p.tracks[i].kind == kind).position(|i| i == t).unwrap_or(0) as i64)
        };
        let v = base(self, video_track, TrackKind::Video, board.video_base)?;
        let a = base(self, audio_track, TrackKind::Audio, board.audio_base)?;
        self.transact(|p| p.paste_now(board, time, v, a, mode))
    }

    fn paste_now(&mut self, board: &ClipClipboard, time: Time, video_base: i64, audio_base: i64, mode: PlaceMode)
        -> EditResult<Vec<Id>> {
        if board.is_empty() { return Err(EditError::NothingToPaste); }
        // What the project lacks.
        let mut added_sequence = false;
        for item in &board.media {
            if self.media_item(item.id).is_none() {
                self.media.push(item.clone());
                if item.kind == MediaKind::Sequence { added_sequence = true; }
            }
        }
        for seq in &board.nested {
            if self.nested_sequence(seq.id).is_some() || Some(seq.id) == self.focused_sequence { continue; }
            let mut seq = seq.clone();
            if board.frame_rate != self.settings.frame_rate {
                // Its clips on this project's frames, as a change of frame rate does.
                let mut view = self.clone();
                view.tracks = seq.tracks;
                view.snap_to_frames();
                view.repair_links();
                seq.tracks = view.tracks;
            }
            self.nested.push(seq);
            added_sequence = true;
        }
        if added_sequence { self.refresh_nested_media(); }
        for clip in board.clips() {
            let item = self.media_item(clip.media_id).ok_or(EditError::NoSuchMedia)?;
            self.check_placeable(item)?;
        }

        // The tracks: as many as needed, then where each copied track goes.
        let lanes: Vec<&ClipboardLane> = board.lanes.iter().filter(|l| !l.clips.is_empty()).collect();
        for kind in [TrackKind::Video, TrackKind::Audio] {
            let base = if kind == TrackKind::Video { video_base } else { audio_base };
            let needed = lanes.iter().filter(|l| l.kind == kind).map(|l| l.offset).max().map(|o| base + o + 1).unwrap_or(0);
            while (self.tracks.iter().filter(|t| t.kind == kind).count() as i64) < needed { self.add_track(kind); }
        }
        let video: Vec<usize> = (0..self.tracks.len()).filter(|&t| self.tracks[t].kind == TrackKind::Video).collect();
        let audio: Vec<usize> = (0..self.tracks.len()).filter(|&t| self.tracks[t].kind == TrackKind::Audio).collect();
        let target = |lane: &ClipboardLane| -> EditResult<usize> {
            let (list, base) = if lane.kind == TrackKind::Video { (&video, video_base) } else { (&audio, audio_base) };
            let i = base + lane.offset;
            if i < 0 || i as usize >= list.len() { return Err(EditError::NoSuchTrack); }
            Ok(list[i as usize])
        };

        // New clips: new ids, links among themselves, a group of their own; on this project's frames.
        let rate = self.settings.frame_rate;
        let start = rate.snap(time).max(Time::ZERO);
        let same_rate = board.frame_rate == rate;
        let (mut links, mut groups): (HashMap<Id, Id>, HashMap<Id, Id>) = Default::default();
        let mut items: Vec<(Clip, usize)> = vec![];
        for lane in lanes {
            let t = target(lane)?;
            if self.tracks[t].locked { return Err(EditError::TrackLocked); }
            let mut previous_end: Option<Time> = None;
            for old in &lane.clips {
                match self.media_item(old.media_id) {
                    Some(item) if Project::fits(item, lane.kind) => {}
                    _ => return Err(EditError::WrongTrackKind),
                }
                let mut clip = old.clone();
                clip.id = Id::new();
                clip.renew_effect_ids();
                clip.link_id = old.link_id.map(|l| *links.entry(l).or_insert_with(Id::new));
                clip.group_id = old.group_id.map(|g| *groups.entry(g).or_insert_with(Id::new));
                if same_rate {
                    clip.start = start + old.start;
                } else {
                    // Both ends on this project's frames, never longer than it was (so it stays inside its media).
                    let s = rate.snap(start + old.start);
                    let e = rate.snap(start + old.end());
                    let length = self.frame().max((e - s).min(rate.floor(old.duration)));
                    clip.rewindow(Time::ZERO, length);
                    clip.duration = length;
                    clip.start = s;
                    self.clamp_fades(&mut clip);
                    if previous_end.is_some_and(|end| clip.start < end) { continue; }   // shorter than a frame here
                }
                previous_end = Some(clip.end());
                items.push((clip, t));
            }
        }
        if items.is_empty() { return Err(EditError::NothingToPaste); }

        let ranges: Vec<_> = items.iter().map(|i| (i.0.range(), i.1)).collect();
        let shift = self.make_room(&ranges, Time::ZERO, mode)?;
        for i in items.iter_mut() { i.0.start += shift; }
        let placed: HashSet<Id> = items.iter().map(|i| i.0.id).collect();
        self.put(items);
        if !same_rate { self.repair_links(); }
        self.prune_groups();
        Ok(self.tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.id)).filter(|id| placed.contains(id)).collect())
    }

    // MARK: Duplicate

    /// Copies of clips (with their links and groups) somewhere else at once, as an Option-drag: their earliest start
    /// at `start`, `video_tracks` tracks up and `audio_tracks` tracks down from where they are, placed as `paste`
    /// does. Makes no new tracks. Gives the copies' ids.
    pub fn duplicate_clips(&mut self, clip_ids: &[Id], start: Time, video_tracks: i64, audio_tracks: i64, mode: PlaceMode)
        -> EditResult<Vec<Id>> {
        for &id in clip_ids { self.located(id)?; }
        let board = self.copy_clips(clip_ids)?;
        let (v, a) = (board.video_base + video_tracks, board.audio_base + audio_tracks);
        if v < 0 || a < 0 { return Err(EditError::NoSuchTrack); }
        for lane in &board.lanes {
            let count = self.tracks.iter().filter(|t| t.kind == lane.kind).count() as i64;
            if (if lane.kind == TrackKind::Video { v } else { a }) + lane.offset >= count { return Err(EditError::NoSuchTrack); }
        }
        self.transact(|p| p.paste_now(&board, start, v, a, mode))
    }

    /// Where the latest of these clips (with their links and groups) ends: where Duplicate puts the copies.
    pub fn end_of_clips(&self, clip_ids: &[Id]) -> Option<Time> {
        self.selection_closure(clip_ids).into_iter().filter_map(|id| self.clip(id).map(|c| c.end())).max()
    }

    // MARK: Helpers shared with other edits (Links.swift, ProjectSettingsChange.swift)

    /// Takes away links that no longer hold (a group of one, clips that no longer match).
    pub(crate) fn repair_links(&mut self) {
        let mut groups: HashMap<Id, Vec<Clip>> = HashMap::new();
        let mut order = vec![];
        for track in &self.tracks {
            for clip in &track.clips {
                if let Some(l) = clip.link_id {
                    if !groups.contains_key(&l) { order.push(l); }
                    groups.entry(l).or_default().push(clip.clone());
                }
            }
        }
        for link in order {
            let clips = &groups[&link];
            let first = &clips[0];
            let broken = clips.len() < 2
                || clips.iter().any(|c| c.start != first.start || c.duration != first.duration)
                || clips.iter().any(|a| clips.iter().any(|b| a.media_id == b.media_id && !a.plays_same_time(b)));
            if broken { self.dissolve_link(link); }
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
                let start = rate.snap(clip.start).max(cursor);
                let mut length = (rate.snap(clip.end()) - start).max(frame);
                if let Some(source) = self.source_length(&clip) {
                    // Never more frames than the media has left after where the clip starts in it.
                    let available = self.frames_from_source_start(&clip, source);
                    if available >= 1 {
                        length = length.min(Time(available * frame.0));
                    } else {
                        // Less than a frame left: it starts that much earlier in the media instead.
                        length = frame;
                        clip.source_start = (source - frame.scaled(clip.speed)).max(Time::ZERO);
                    }
                }
                clip.start = start;
                clip.duration = length;
                self.clamp_fades(&mut clip);
                if let Some(tr) = clip.transition_in.as_mut() { tr.duration = frame.max(rate.floor(tr.duration)); }
                cursor = clip.end();
                self.tracks[t].clips[c] = clip;
            }
        }
        for m in self.markers.iter_mut() { m.time = rate.snap(m.time).max(Time::ZERO); }
        self.markers.sort_by_key(|m| m.time);
    }
}
