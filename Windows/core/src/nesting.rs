//! Nested sequences (compound clips) and adjustment layers, as in Core/Sources/EditorCore/Nesting.swift and
//! Adjustment.swift.
//!
//! - A nested sequence is a timeline of its own (`Project::nested`). It is placed through a media item of kind
//!   `Sequence` whose id is the sequence's id: to the other rules a compound clip is a clip of media with a known
//!   length (kept by `refresh_nested_media`), moved, trimmed, cut, sped up and linked like a video clip.
//! - `nest` makes one from clips of the timeline, `unnest` puts them back.
//! - Editing inside: `focused` gives a project whose `tracks` are the nested sequence's, on which every edit works
//!   unchanged; `absorb` writes it back into the project it came from.
//! - A sequence never holds itself, directly or through others (`check_placeable`, `problems`).

use crate::edits::{EditError, EditResult, PlaceMode};
use crate::model::*;
use crate::time::{Time, TimeRange};
use std::collections::{HashMap, HashSet};

/// Whether a compound clip's content gets ids made from the compound clip's (the same every time, for playing) or
/// new ones (for `unnest`).
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ContentIds { Derived, Fresh }

impl Id {
    /// An id made from two others, the same every time (as `UUID.derived` in Nesting.swift).
    pub fn derived(a: Id, b: Id) -> Id {
        let (mut h1, mut h2): (u64, u64) = (0xcbf2_9ce4_8422_2325, 0x8422_2325_cbf2_9ce4);
        for byte in a.0.as_bytes().iter().chain(b.0.as_bytes().iter()) {
            h1 = (h1 ^ *byte as u64).wrapping_mul(0x0000_0100_0000_01b3);
            h2 = (h2 ^ *byte as u64).wrapping_mul(0x0000_0100_0000_01b3) ^ (h1 >> 29);
        }
        let mut bytes = [0u8; 16];
        for i in 0..8 {
            bytes[i] = (h1 >> (8 * i)) as u8;
            bytes[8 + i] = (h2 >> (8 * i)) as u8;
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x50;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        Id(uuid::Uuid::from_bytes(bytes))
    }
}

fn new_track(kind: TrackKind, name: &str, clips: Vec<Clip>, muted: bool, hidden: bool) -> Track {
    let mut track = Track::new(kind, name.into());
    track.clips = clips;
    track.muted = muted;
    track.hidden = hidden;
    track
}

impl Project {
    // MARK: Looking up

    pub fn nested_sequence(&self, id: Id) -> Option<&NestedSequence> { self.nested.iter().find(|s| s.id == id) }

    /// A nested sequence's tracks as they are now (for the sequence being edited, `tracks`).
    pub fn sequence_tracks(&self, id: Id) -> Option<&[Track]> {
        if Some(id) == self.focused_sequence { return Some(&self.tracks); }
        self.nested_sequence(id).map(|s| s.tracks.as_slice())
    }

    pub fn is_compound_clip(&self, clip: &Clip) -> bool { self.media_item(clip.media_id).map(|m| m.kind) == Some(MediaKind::Sequence) }
    pub fn is_adjustment_layer(&self, clip: &Clip) -> bool { self.media_item(clip.media_id).map(|m| m.kind) == Some(MediaKind::Adjustment) }

    /// Whether `outer` holds `inner` (directly, or through compound clips of other sequences).
    pub fn sequence_contains(&self, outer: Id, inner: Id) -> bool {
        let mut seen = HashSet::new();
        let mut queue = vec![outer];
        while let Some(s) = queue.pop() {
            if !seen.insert(s) { continue; }
            let Some(ts) = self.sequence_tracks(s) else { continue };
            for clip in ts.iter().flat_map(|t| &t.clips) {
                if self.is_compound_clip(clip) {
                    if clip.media_id == inner { return true; }
                    queue.push(clip.media_id);
                }
            }
        }
        false
    }

    /// Refuses a media item that can't go on the timeline being edited: a nested sequence that is, or holds, that
    /// timeline; or one with nothing in it.
    pub(crate) fn check_placeable(&self, item: &MediaItem) -> EditResult<()> {
        if item.kind != MediaKind::Sequence { return Ok(()); }
        if self.nested_sequence(item.id).is_none() { return Err(EditError::NoSuchSequence); }
        if let Some(open) = self.focused_sequence {
            if item.id == open || self.sequence_contains(item.id, open) { return Err(EditError::WouldContainItself); }
        }
        if item.duration < self.frame() { return Err(EditError::OutOfRange); }
        Ok(())
    }

    // MARK: Keeping the media items right

    /// Brings every nested sequence's media item in line with it: its length (that of the sequence, or the
    /// furthest any compound clip plays, whichever is longer), whether it has sound, and the project's size.
    pub fn refresh_nested_media(&mut self) {
        let mut used: HashMap<Id, Time> = HashMap::new();
        // Used as sound (on an audio track): it keeps having sound, so the clip stays where it is.
        let mut heard = HashSet::new();
        let mut timelines: Vec<&[Track]> = vec![&self.tracks];
        for seq in self.nested.iter().filter(|s| Some(s.id) != self.focused_sequence) { timelines.push(&seq.tracks); }
        for track in timelines.into_iter().flatten() {
            for clip in &track.clips {
                if track.kind == TrackKind::Audio { heard.insert(clip.media_id); }
                let end = clip.source_start + clip.source_duration();
                let entry = used.entry(clip.media_id).or_insert(Time::ZERO);
                *entry = (*entry).max(end);
            }
        }
        // An angle whose track was taken out (editing inside) has none.
        for i in 0..self.nested.len() {
            if self.nested[i].multicam.is_none() { continue; }
            let ids: HashSet<Id> = self.sequence_tracks(self.nested[i].id).unwrap_or(&[]).iter().map(|t| t.id).collect();
            for angle in &mut self.nested[i].multicam.as_mut().unwrap().angles {
                if angle.video_track_id.is_some_and(|v| !ids.contains(&v)) { angle.video_track_id = None; }
                if angle.audio_track_id.is_some_and(|s| !ids.contains(&s)) { angle.audio_track_id = None; }
            }
        }
        // Twice: a sequence's sound can come from a compound clip of another one.
        for _ in 0..2 {
            for s in 0..self.nested.len() {
                let id = self.nested[s].id;
                let Some(m) = self.media.iter().position(|m| m.id == id) else { continue };
                let Some(ts) = self.sequence_tracks(id) else { continue };
                let length = ts.iter().map(|t| t.end()).max().unwrap_or(Time::ZERO);
                let duration = length.max(self.settings.frame_rate.ceil(used.get(&id).copied().unwrap_or(Time::ZERO)));
                let sounding = ts.iter().any(|t| t.clips.iter().any(|c| t.kind == TrackKind::Audio || self.has_sound(c)));
                let (settings, item) = (self.settings, &mut self.media[m]);
                item.duration = duration;
                // Once with sound, always: clips of it may have sound settings (audio effects, a sound clip).
                item.has_audio = item.has_audio || heard.contains(&id) || sounding;
                item.width = settings.width;
                item.height = settings.height;
                item.frame_rate = Some(settings.frame_rate);
            }
        }
    }

    // MARK: Editing inside

    /// The project with a nested sequence as its timeline: `tracks` are that sequence's. None when there is no such
    /// sequence, or when this project is already such a view. Put it back with `absorb`.
    pub fn focused(&self, id: Id) -> Option<Project> {
        if self.focused_sequence.is_some() { return None; }
        let seq = self.nested_sequence(id)?;
        let mut p = self.clone();
        p.tracks = seq.tracks.clone();
        p.focused_sequence = Some(id);
        Some(p)
    }

    /// Takes back a view made by `focused` (and edited): its sequence's tracks, and everything else it changed,
    /// with the main timeline kept.
    pub fn absorb(&mut self, view: Project) {
        if self.focused_sequence.is_some() { return; }
        let Some(id) = view.focused_sequence else { return };
        let Some(i) = view.nested.iter().position(|s| s.id == id) else { return };
        let mut out = view;
        let inner = std::mem::replace(&mut out.tracks, std::mem::take(&mut self.tracks));
        out.nested[i].tracks = inner;
        out.focused_sequence = None;
        out.refresh_nested_media();
        *self = out;
    }

    // MARK: Adjustment layers

    /// Puts an adjustment layer on a video track: a clip like any other, with a media item of its own.
    pub fn insert_adjustment_layer(&mut self, start: Time, duration: Time, track_id: Id, mode: PlaceMode) -> EditResult<Clip> {
        let t = self.track_index(track_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let item = MediaItem { id: Id::new(), name: "Adjustment layer".into(), kind: MediaKind::Adjustment, file_name: String::new(),
            duration: Time::ZERO, width: 0, height: 0, frame_rate: None, has_audio: false, extra: Default::default() };
        let length = self.frame().max(self.settings.frame_rate.floor(duration));
        let mut clip = Clip::new(item.id, start, length);
        self.media.push(item);
        // Drawn the frame's size: scale 1 leaves what is under it where it is.
        clip.transform.fit = FitMode::Fit;
        Ok(self.place(clip, t, mode))
    }

    /// Puts one clip on a track. If a ripple can't be done it goes to the nearest free space instead.
    pub(crate) fn place(&mut self, clip: Clip, t: usize, mode: PlaceMode) -> Clip {
        let mut copy = self.clone();
        if let Ok(mut placed) = copy.place_together(vec![(clip.clone(), t)], mode) {
            *self = copy;
            return placed.remove(0);
        }
        self.place_together(vec![(clip.clone(), t)], PlaceMode::NearestFree).ok().and_then(|mut p| p.pop()).unwrap_or(clip)
    }

    // MARK: Nest and unnest

    /// Turns clips into one compound clip: their linked clips come along, each track they are on becomes a track of
    /// a new nested sequence, and they keep their places relative to the earliest of them. The compound clip covers
    /// them all, on the lowest of their video tracks that is free there; with sound, a linked sound clip of it goes
    /// on one of their audio tracks the same way. Gives the compound clip's id (the picture's, when there is one).
    pub fn nest(&mut self, clip_ids: &[Id], name: Option<&str>) -> EditResult<Id> { self.transact(|p| p.nest_now(clip_ids, name)) }

    fn nest_now(&mut self, clip_ids: &[Id], name: Option<&str>) -> EditResult<Id> {
        let mut chosen = HashSet::new();
        for &id in clip_ids {
            if self.locate(id).is_none() { continue; }
            for (t, c) in self.unlocked_group(id)? { chosen.insert(self.tracks[t].clips[c].id); }
        }
        if chosen.is_empty() { return Err(EditError::NothingToNest); }
        let all: Vec<&Clip> = self.tracks.iter().flat_map(|t| &t.clips).filter(|c| chosen.contains(&c.id)).collect();
        let start = all.iter().map(|c| c.start).min().unwrap();
        let end = all.iter().map(|c| c.end()).max().unwrap();
        let range = TimeRange::new(start, end - start);

        let mut inner = vec![];
        let (mut video_from, mut audio_from) = (vec![], vec![]);
        for t in 0..self.tracks.len() {
            let track = &self.tracks[t];
            let mut clips = vec![];
            for (i, clip) in track.clips.iter().enumerate().filter(|(_, c)| chosen.contains(&c.id)) {
                let mut moved = clip.clone();
                moved.start -= start;
                // Groups end at the sequence's edge: inside, the clips are no group (groups.rs).
                moved.group_id = None;
                // A transition only from a clip that comes along.
                if i == 0 || !chosen.contains(&track.clips[i - 1].id) { moved.transition_in = None; }
                clips.push(moved);
            }
            if clips.is_empty() { continue; }
            inner.push(new_track(track.kind, &track.name, clips, track.muted, track.hidden));
            if track.kind == TrackKind::Video { video_from.push(track.id) } else { audio_from.push(track.id) }
            self.tracks[t].clips.retain(|c| !chosen.contains(&c.id));
        }
        // A group whose other clips went into the sequence is one clip: no group any more.
        self.prune_groups();

        let name = name.map(String::from).unwrap_or_else(|| format!("Nested sequence {}", self.nested.len() + 1));
        let seq = NestedSequence { id: Id::new(), name, tracks: inner, multicam: None };
        let s = self.settings;
        self.media.push(MediaItem { id: seq.id, name: seq.name.clone(), kind: MediaKind::Sequence, file_name: String::new(),
            duration: seq.duration(), width: s.width, height: s.height, frame_rate: Some(s.frame_rate), has_audio: false,
            extra: Default::default() });
        let seq_id = seq.id;
        self.nested.push(seq);
        self.refresh_nested_media();
        let has_sound = self.media_item(seq_id).is_some_and(|m| m.has_audio);

        let link = if !video_from.is_empty() && has_sound { Some(Id::new()) } else { None };
        let mut made = vec![];
        if !video_from.is_empty() { made.push(self.place_compound(seq_id, range, TrackKind::Video, &video_from, link)); }
        if has_sound { made.push(self.place_compound(seq_id, range, TrackKind::Audio, &audio_from, link)); }
        Ok(made[0])
    }

    /// Puts a compound clip over a range on a track of a kind that is free there.
    fn place_compound(&mut self, seq_id: Id, range: TimeRange, kind: TrackKind, preferring: &[Id], link: Option<Id>) -> Id {
        let t = self.free_track(kind, &[range], preferring, &HashSet::new());
        let mut clip = Clip::new(seq_id, range.start, range.duration);
        clip.link_id = link;
        // The nested sequence's picture is the frame's size already.
        clip.transform.fit = FitMode::Fit;
        let id = clip.id;
        self.tracks[t].clips.push(clip);
        self.tracks[t].clips.sort_by_key(|c| c.start);
        id
    }

    /// An unlocked track of a kind with nothing in these ranges (`preferring` first, in that order, then the others
    /// from the lowest), adding one if there is none.
    pub(crate) fn free_track(&mut self, kind: TrackKind, ranges: &[TimeRange], preferring: &[Id], avoiding: &HashSet<Id>) -> usize {
        let mut order: Vec<Id> = preferring.to_vec();
        order.extend(self.tracks.iter().filter(|t| t.kind == kind).map(|t| t.id).filter(|id| !preferring.contains(id)));
        for id in order.into_iter().filter(|id| !avoiding.contains(id)) {
            let Some(t) = self.tracks.iter().position(|t| t.id == id) else { continue };
            let track = &self.tracks[t];
            if track.kind != kind || track.locked { continue; }
            if !track.clips.iter().any(|c| ranges.iter().any(|r| c.range().overlaps(r))) { return t; }
        }
        let id = self.add_track(kind);
        self.tracks.iter().position(|t| t.id == id).unwrap()
    }

    /// Puts a compound clip's content back on the timeline in its place (the clip and its linked sound clip go):
    /// only the part it shows, each nested track on a track of its kind that is free there. The clips get new ids.
    /// The nested sequence stays in the project. Needs a compound clip at normal speed (`NotSimple`). Gives the ids
    /// of the clips put back.
    pub fn unnest(&mut self, clip_id: Id) -> EditResult<Vec<Id>> { self.transact(|p| p.unnest_now(clip_id)) }

    fn unnest_now(&mut self, clip_id: Id) -> EditResult<Vec<Id>> {
        let group = self.unlocked_group(clip_id)?;
        let first = self.tracks[group[0].0].clips[group[0].1].clone();
        if !self.is_compound_clip(&first) { return Err(EditError::NotACompoundClip); }
        if first.speed != 1.0 || first.is_remapped() { return Err(EditError::NotSimple); }
        let members: Vec<(Id, TrackKind, Clip)> = group.iter()
            .map(|&(t, c)| (self.tracks[t].id, self.tracks[t].kind, self.tracks[t].clips[c].clone()))
            .filter(|m| m.2.media_id == first.media_id).collect();
        let picture = members.iter().find(|m| m.1 == TrackKind::Video);
        let sound = members.iter().find(|m| m.1 == TrackKind::Audio);
        let want_sound = sound.is_some() || picture.is_some_and(|m| self.plays_own_sound(&m.2));
        let content = self.content_tracks(&first, picture.is_some(), want_sound, ContentIds::Fresh);

        let ids: HashSet<Id> = members.iter().map(|m| m.2.id).collect();
        for track in self.tracks.iter_mut() { track.clips.retain(|c| !ids.contains(&c.id)); }

        let (mut used, mut placed) = (HashSet::new(), vec![]);
        for (track, kept) in content {
            if !kept || track.clips.is_empty() { continue; }
            let home = if track.kind == TrackKind::Video { picture.map(|m| m.0) } else { sound.map(|m| m.0) };
            let same: Vec<Id> = self.tracks.iter().filter(|t| t.kind == track.kind).map(|t| t.id).collect();
            let from = home.and_then(|h| same.iter().position(|&id| id == h)).unwrap_or(0);
            let ranges: Vec<TimeRange> = track.clips.iter().map(|c| c.range()).collect();
            let t = self.free_track(track.kind, &ranges, &same[from..], &used);
            used.insert(self.tracks[t].id);
            for mut clip in track.clips {
                self.clamp_fades(&mut clip);
                clip.group_id = None;
                placed.push(clip.id);
                self.tracks[t].clips.push(clip);
            }
            self.tracks[t].clips.sort_by_key(|c| c.start);
        }
        // A link group the window cut down to one clip (its partner was on a track left out) is no group.
        let mut count: HashMap<Id, usize> = HashMap::new();
        for clip in self.tracks.iter().flat_map(|t| &t.clips) { if let Some(l) = clip.link_id { *count.entry(l).or_default() += 1; } }
        for clip in self.tracks.iter_mut().flat_map(|t| &mut t.clips) {
            if clip.link_id.is_some_and(|l| count[&l] == 1) { clip.link_id = None; }
        }
        self.refresh_nested_media();
        Ok(placed)
    }

    // MARK: A compound clip's content

    /// A compound clip's nested tracks, with the part it shows moved into this timeline's time (at its speed; a
    /// ramp counts as its average speed, and reverse and freeze frames are not applied inside), each with whether
    /// it is played here (false for a multicam angle that isn't shown or heard, a picture track when `picture` is
    /// false, a sound track when `sound` is false).
    pub fn content_tracks(&self, compound: &Clip, picture: bool, sound: bool, ids: ContentIds) -> Vec<(Track, bool)> {
        let Some(inner) = self.sequence_tracks(compound.media_id) else { return vec![] };
        let multicam = self.nested_sequence(compound.media_id).and_then(|s| s.multicam.as_ref());
        let a = compound.source_start;
        let b = compound.source_start + compound.source_duration();
        if !(b > a && compound.duration > Time::ZERO) { return vec![]; }
        let speed = if compound.is_remapped() { (b.0 - a.0) as f64 / compound.duration.0 as f64 } else { compound.speed };
        let new_id = |old: Id| if ids == ContentIds::Derived { Id::derived(compound.id, old) } else { Id::new() };
        let scale = |t: Time| if speed == 1.0 { t } else { t.scaled(1.0 / speed) };
        let mut renamed_links: HashMap<Id, Id> = HashMap::new();

        let mut out = vec![];
        for track in inner {
            let mut clips = vec![];
            for clip in track.clips.iter().filter(|c| c.end() > a && c.start < b) {
                let mut c = clip.clone();
                if c.start < a {
                    c.rewindow(a - c.start, c.duration);
                    c.duration = c.end() - a;
                    c.start = a;
                    c.fade_in = Time::ZERO;
                    c.transition_in = None;
                }
                if c.end() > b {
                    c.rewindow(Time::ZERO, b - c.start);
                    c.duration = b - c.start;
                    c.fade_out = Time::ZERO;
                }
                c.fade_in = c.fade_in.min(c.duration);
                c.fade_out = c.fade_out.min(c.duration - c.fade_in);
                c.start = compound.start + scale(c.start - a);
                if speed != 1.0 {
                    c.duration = scale(c.duration);
                    c.fade_in = scale(c.fade_in);
                    c.fade_out = scale(c.fade_out);
                    c.speed *= speed;
                    if let Some(keys) = c.speed_ramp.as_mut() {
                        for k in keys.iter_mut() { k.time = scale(k.time); k.speed *= speed; }
                    }
                    if let Some(tr) = c.transition_in.as_mut() { tr.duration = scale(tr.duration); }
                }
                c.id = new_id(clip.id);
                if ids == ContentIds::Fresh { c.renew_effect_ids(); }
                if let Some(l) = clip.link_id { c.link_id = Some(*renamed_links.entry(l).or_insert_with(|| new_id(l))); }
                clips.push(c);
            }
            let mut kept = if track.kind == TrackKind::Video { picture } else { sound };
            if let Some(m) = multicam { kept = kept && m.plays(track, compound.multicam_angle.unwrap_or(0)); }
            let mut copy = new_track(track.kind, &track.name, clips, track.muted, track.hidden);
            copy.id = new_id(track.id);
            copy.volume = track.volume;
            copy.pan = track.pan;
            out.push((copy, kept));
        }
        out
    }

    /// The content of a compound clip as it plays on a track (picture on a video track unless hidden; sound on an
    /// audio track, or on a video track when no linked sound clip plays it), moved into this timeline's time:
    /// tracks left out are hidden and muted. Its clips' ids are derived from the compound clip's.
    pub fn expanded_tracks(&self, compound: &Clip, track: &Track, timeline: &[Track]) -> Vec<Track> {
        if !compound.enabled { return vec![]; }
        let sound_linked = track.kind == TrackKind::Video && compound.link_id.is_some() && timeline.iter().any(|t| {
            t.kind == TrackKind::Audio && t.clips.iter().any(|c| c.link_id == compound.link_id && c.media_id == compound.media_id)
        });
        let picture = track.kind == TrackKind::Video && !track.hidden;
        let sound = (track.kind == TrackKind::Audio || !sound_linked) && !track.muted && !compound.muted;
        self.content_tracks(compound, picture, sound, ContentIds::Derived).into_iter().filter_map(|(mut t, kept)| {
            if !kept {
                t.muted = true;
                if t.kind == TrackKind::Video { t.hidden = true; }
            }
            // Video clips that play their own sound are heard from a hidden track too.
            if t.kind == TrackKind::Video && !picture { t.hidden = true; }
            // Neither seen nor heard here: no track for it.
            if t.muted && (t.kind == TrackKind::Audio || t.hidden) { return None; }
            if compound.volume != 1.0 { for c in t.clips.iter_mut() { c.volume *= compound.volume; } }
            // Heard through the compound clip's track: its fader, pan and solo.
            t.volume = (t.volume * track.volume).min(crate::mixer::VOLUME_MAX);
            if t.pan == 0.0 { t.pan = track.pan; }
            t.solo = track.solo;
            Some(t)
        }).collect()
    }

    /// The project with the content of every compound clip (nested ones too) added as tracks of its own, after the
    /// timeline's video and audio tracks: what is played. Compound clips stay where they are.
    pub fn flattened_for_playback(&self) -> Project { self.flattened_with_compounds().silencing_disabled_clips() }

    fn flattened_with_compounds(&self) -> Project {
        if !self.tracks.iter().any(|t| t.clips.iter().any(|c| self.is_compound_clip(c))) { return self.clone(); }
        let (mut video, mut audio, mut hosts) = (vec![], vec![], vec![]);
        fn walk(p: &Project, timeline: &[Track], depth: usize, video: &mut Vec<Track>, audio: &mut Vec<Track>,
                hosts: &mut Vec<(Id, Id)>) {
            if depth >= 32 { return; }   // a cycle (never made by the edits) can't hang playing
            for track in timeline {
                for clip in track.clips.iter().filter(|c| p.is_compound_clip(c)) {
                    let inner = p.expanded_tracks(clip, track, timeline);
                    for t in &inner { if t.kind == TrackKind::Video { video.push(t.clone()) } else { audio.push(t.clone()) } }
                    // The content plays with the routing and effects of the track it is on (mix.rs).
                    hosts.extend(inner.iter().map(|t| (t.id, track.id)));
                    walk(p, &inner, depth + 1, video, audio, hosts);
                }
            }
        }
        walk(self, &self.tracks, 0, &mut video, &mut audio, &mut hosts);
        let mut out = self.clone();
        let first_audio = out.tracks.iter().position(|t| t.kind == TrackKind::Audio).unwrap_or(out.tracks.len());
        out.tracks.splice(first_audio..first_audio, video);
        out.tracks.extend(audio);
        out.inherit_mix(&hosts);
        out
    }

    // MARK: Checking

    pub(crate) fn nested_problems(&self) -> Vec<String> {
        // A view `problems` made of one nested sequence (below) has none of its own to check.
        if self.focused_sequence.is_some() && self.nested.is_empty() { return vec![]; }
        let mut out = vec![];
        let mut ids = HashSet::new();
        let mut clip_ids: HashSet<Id> = self.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).collect();
        for seq in &self.nested {
            if !ids.insert(seq.id) { out.push("nested sequence id used twice".into()); }
            let Some(item) = self.media_item(seq.id).filter(|m| m.kind == MediaKind::Sequence) else {
                out.push(format!("nested sequence {} without its media item", seq.name));
                continue;
            };
            if self.sequence_contains(seq.id, seq.id) { out.push(format!("nested sequence {} holds itself", seq.name)); }
            if Some(seq.id) == self.focused_sequence { continue; }
            if item.duration < seq.duration() { out.push(format!("nested sequence {} longer than its media item", seq.name)); }
            for clip in seq.tracks.iter().flat_map(|t| &t.clips) {
                if !clip_ids.insert(clip.id) { out.push("clip id used in two timelines".into()); }
            }
            let mut view = self.clone();
            view.tracks = seq.tracks.clone();
            view.nested = vec![];
            view.focused_sequence = Some(seq.id);
            view.markers = vec![];
            out.extend(view.problems().into_iter().map(|p| format!("in {}: {p}", seq.name)));
        }
        for item in self.media.iter().filter(|m| m.kind == MediaKind::Sequence) {
            if self.nested_sequence(item.id).is_none() { out.push("sequence media without its nested sequence".into()); }
        }
        out.extend(self.multicam_problems());
        out
    }
}

// MARK: Sequences of their own

impl Project {
    fn sequence_item(&mut self, seq: NestedSequence) -> Id {
        let s = self.settings;
        self.media.push(MediaItem { id: seq.id, name: seq.name.clone(), kind: MediaKind::Sequence, file_name: String::new(),
            duration: seq.duration(), width: s.width, height: s.height, frame_rate: Some(s.frame_rate), has_audio: false,
            extra: Default::default() });
        let id = seq.id;
        self.nested.push(seq);
        self.refresh_nested_media();
        id
    }

    /// A new, empty sequence (one video and one audio track), as Premiere's New Sequence: a nested sequence that
    /// isn't in any timeline yet, to open on its own tab and to edit into others. An empty name gives "Sequence N".
    /// Gives its id (also its media item's).
    pub fn new_sequence(&mut self, name: &str) -> EditResult<Id> {
        if self.focused_sequence.is_some() { return Err(EditError::NoSuchSequence); }
        let name = if name.trim().is_empty() { format!("Sequence {}", self.nested.len() + 1) } else { name.trim().to_string() };
        let tracks = vec![Track::new(TrackKind::Video, "V1".into()), Track::new(TrackKind::Audio, "A1".into())];
        Ok(self.sequence_item(NestedSequence { id: Id::new(), name, tracks, multicam: None }))
    }

    /// A copy of a sequence, named "… copy", with new tracks and clips (linked and grouped clips stay together
    /// among themselves). Gives the copy's id.
    pub fn duplicate_sequence(&mut self, id: Id) -> EditResult<Id> {
        if self.focused_sequence.is_some() { return Err(EditError::NoSuchSequence); }
        let original = self.nested_sequence(id).ok_or(EditError::NoSuchSequence)?.clone();
        let mut links: HashMap<Id, Id> = HashMap::new();
        let mut groups: HashMap<Id, Id> = HashMap::new();
        let tracks = original.tracks.iter().map(|t| {
            let mut copy = new_track(t.kind, &t.name, vec![], t.muted, t.hidden);
            (copy.locked, copy.volume, copy.pan, copy.solo, copy.extra) = (t.locked, t.volume, t.pan, t.solo, t.extra.clone());
            copy.clips = t.clips.iter().map(|c| {
                let mut c = c.clone();
                c.id = Id::new();
                c.link_id = c.link_id.map(|l| *links.entry(l).or_default());
                c.group_id = c.group_id.map(|g| *groups.entry(g).or_default());
                c
            }).collect();
            copy
        }).collect();
        // A multicam source's angles name its tracks: a copy is a plain sequence.
        Ok(self.sequence_item(NestedSequence { id: Id::new(), name: format!("{} copy", original.name), tracks, multicam: None }))
    }
}

#[cfg(test)]
mod sequence_tests {
    use super::*;

    #[test]
    fn new_and_duplicated_sequences_are_whole_and_apart() {
        let mut p = Project::new("t");
        let a = p.new_sequence("").unwrap();
        assert_eq!(p.nested_sequence(a).unwrap().name, "Sequence 1");
        assert_eq!(p.media_item(a).unwrap().kind, MediaKind::Sequence);
        assert_eq!(p.nested_sequence(a).unwrap().tracks.len(), 2);
        // Edit inside it, then copy it.
        let mut view = p.focused(a).unwrap();
        let item = MediaItem::new("clip", MediaKind::Video, "c.mp4", Time::seconds(4.0));
        view.media.push(item.clone());
        let v1 = view.tracks[0].id;
        view.insert(item.id, v1, Time::ZERO, PlaceMode::Overwrite, false).unwrap();
        p.absorb(view);
        assert_eq!(p.media_item(a).unwrap().duration, Time::seconds(4.0));
        let b = p.duplicate_sequence(a).unwrap();
        let (sa, sb) = (p.nested_sequence(a).unwrap(), p.nested_sequence(b).unwrap());
        assert_eq!(sb.name, "Sequence 1 copy");
        assert_eq!(sb.duration(), sa.duration());
        assert_ne!(sb.tracks[0].clips[0].id, sa.tracks[0].clips[0].id);
        assert_ne!(sb.tracks[0].id, sa.tracks[0].id);
        assert!(p.problems().is_empty());
        assert_eq!(p.duplicate_sequence(Id::new()), Err(EditError::NoSuchSequence));
        // Not from inside a sequence's view.
        assert!(p.focused(a).unwrap().new_sequence("x").is_err());
    }
}
