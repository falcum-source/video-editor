//! The edit rules, as in Core/Sources/EditorCore/Edits.swift, Links.swift, FirstVideo.swift and the parts of
//! Looks.swift for fades, transitions and markers. Keep them the same as the Swift ones:
//! core/tests/agrees_with_swift.rs runs random edits through both and compares.

use crate::model::*;
use crate::time::{FrameRate, Time, TimeRange};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditError {
    NoSuchClip, NoSuchTrack, NoSuchMedia, WrongTrackKind, TrackLocked, OutOfRange, LastTrack, NoSound,
    LinkedClipInTheWay, NotLinkable, NothingBefore,
    /// A ripple would push a sync-locked track's clips into a clip on it that doesn't move (`Track::sync_locked`).
    SyncLockedClipInTheWay,
    /// Nesting (nesting.rs, multicam.rs): nothing to nest; not a compound (or multicam) clip; a sequence would hold
    /// itself; a compound clip that isn't at normal speed can't be unnested; no such nested sequence.
    NothingToNest, NotACompoundClip, WouldContainItself, NotSimple, NoSuchSequence,
    /// A trim tool (roll, slip, slide, ripple trim) can't go even one frame further that way (trim_tools.rs).
    NoRoom,
    /// A roll needs a clip that touches the next clip on its track.
    NoEditPoint,
    /// Lift, extract and fit to fill need in and out marks on the timeline (marks.rs).
    NoMarks,
    /// `group` needs clips of at least two different clips (a clip and the clips linked to it count as one).
    NotGroupable,
    /// A paste was given a clipboard without clips (clipboard.rs).
    NothingToPaste,
    /// An effect or a mask that isn't on the clip (any more).
    NoSuchEffect, NoSuchMask,
    /// Only a title clip has words to change.
    NotATitle,
}

impl fmt::Display for EditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            EditError::NoSuchClip => "That clip is no longer there.",
            EditError::NoSuchTrack => "That track is no longer there.",
            EditError::NoSuchMedia => "That media is no longer in the project.",
            EditError::WrongTrackKind => "That doesn't go on this kind of track.",
            EditError::TrackLocked => "The track is locked.",
            EditError::OutOfRange => "That's out of range.",
            EditError::LastTrack => "A project keeps at least one track of each kind.",
            EditError::NoSound => "This clip has no sound.",
            EditError::LinkedClipInTheWay => "A linked clip is in the way.",
            EditError::SyncLockedClipInTheWay => "A clip on a sync-locked track is in the way.",
            EditError::NotLinkable => "Only clips at the same place and length, on different tracks, can be linked.",
            EditError::NothingBefore => "A transition needs a clip right before this one.",
            EditError::NothingToNest => "There is nothing to nest.",
            EditError::NotACompoundClip => "That isn't a compound clip.",
            EditError::WouldContainItself => "A sequence can't be put inside itself.",
            EditError::NotSimple => "Set the compound clip back to normal speed first.",
            EditError::NoSuchSequence => "That nested sequence is no longer there.",
            EditError::NoRoom => "There's no room to go further that way.",
            EditError::NoEditPoint => "A roll needs a clip that touches the next one.",
            EditError::NoMarks => "Set in and out marks on the timeline first.",
            EditError::NotGroupable => "Choose at least two clips to group.",
            EditError::NothingToPaste => "There are no clips to paste.",
            EditError::NoSuchEffect => "That effect is no longer there.",
            EditError::NoSuchMask => "That mask is no longer there.",
            EditError::NotATitle => "That isn't a title.",
        })
    }
}

pub type EditResult<T> = Result<T, EditError>;

/// How a clip takes its place when something is already there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlaceMode {
    /// Goes to the nearest free space that fits.
    NearestFree,
    /// Pushes everything from that point on later.
    Ripple,
    /// Replaces what it covers.
    Overwrite,
}

pub(crate) type At = (usize, usize);

impl Project {
    /// The length a picture gets when first placed.
    pub const STILL_DURATION: Time = Time(5 * Time::PER_SECOND);
    pub const SPEED_MIN: f64 = 0.05;
    pub const SPEED_MAX: f64 = 20.0;

    pub(crate) fn track_index(&self, id: Id) -> EditResult<usize> {
        self.tracks.iter().position(|t| t.id == id).ok_or(EditError::NoSuchTrack)
    }
    pub(crate) fn located(&self, clip_id: Id) -> EditResult<At> { self.locate(clip_id).ok_or(EditError::NoSuchClip) }

    /// The media's length, or None when it has none (a picture can be stretched to any length, and so can a
    /// freeze frame).
    pub(crate) fn source_length(&self, clip: &Clip) -> Option<Time> {
        let item = self.media_item(clip.media_id)?;
        if matches!(item.kind, MediaKind::Image | MediaKind::Title | MediaKind::Adjustment) || clip.freeze { return None; }
        Some(item.duration)
    }

    /// How many whole frames of timeline a stretch of media lasts at a speed, with a sliver of slack.
    pub(crate) fn frames_in(&self, source: Time, speed: f64) -> i64 {
        (((source.0 as f64 + 64.0) / (self.frame().0 as f64 * speed)).floor() as i64).max(0)
    }

    /// The kind of track a media file goes on when it is first placed.
    pub fn track_kind_for(media: MediaKind) -> TrackKind {
        if media == MediaKind::Audio { TrackKind::Audio } else { TrackKind::Video }
    }

    /// Whether a media file can be on a track of this kind.
    pub fn fits(item: &MediaItem, kind: TrackKind) -> bool {
        match kind {
            TrackKind::Video => item.kind != MediaKind::Audio,
            // Never a title; a nested sequence's sound like a video's.
            TrackKind::Audio => item.kind == MediaKind::Audio
                || ((item.kind == MediaKind::Video || item.kind == MediaKind::Sequence) && item.has_audio),
        }
    }

    pub fn has_sound(&self, clip: &Clip) -> bool {
        if clip.freeze { return false; }   // a still is silent
        match self.media_item(clip.media_id) {
            Some(item) => item.kind == MediaKind::Audio
                || ((item.kind == MediaKind::Video || item.kind == MediaKind::Sequence) && item.has_audio),
            None => false,
        }
    }

    pub(crate) fn transact<T>(&mut self, edit: impl FnOnce(&mut Project) -> EditResult<T>) -> EditResult<T> {
        let mut copy = self.clone();
        let result = edit(&mut copy)?;
        *self = copy;
        Ok(result)
    }

    // MARK: Tracks

    /// Adds a track: a video track on top of the other video tracks, an audio track at the bottom.
    pub fn add_track(&mut self, kind: TrackKind) -> Id {
        let count = self.tracks.iter().filter(|t| t.kind == kind).count();
        let track = Track::new(kind, format!("{}{}", if kind == TrackKind::Video { "V" } else { "A" }, count + 1));
        let id = track.id;
        if kind == TrackKind::Video {
            let at = self.tracks.iter().position(|t| t.kind == TrackKind::Audio).unwrap_or(self.tracks.len());
            self.tracks.insert(at, track);
        } else {
            self.tracks.push(track);
        }
        id
    }

    pub fn remove_track(&mut self, id: Id) -> EditResult<()> {
        let i = self.track_index(id)?;
        let kind = self.tracks[i].kind;
        if self.tracks.iter().filter(|t| t.kind == kind).count() <= 1 { return Err(EditError::LastTrack); }
        let links: HashSet<Id> = self.tracks[i].clips.iter().filter_map(|c| c.link_id).collect();
        for link in links { self.dissolve_link(link); }
        self.tracks.remove(i);
        Ok(())
    }

    /// Moves a track up (positive) or down among the tracks of its kind.
    pub fn move_track(&mut self, id: Id, offset: i64) -> EditResult<()> {
        let from = self.track_index(id)?;
        let same: Vec<usize> = (0..self.tracks.len()).filter(|&i| self.tracks[i].kind == self.tracks[from].kind).collect();
        let place = same.iter().position(|&i| i == from).ok_or(EditError::NoSuchTrack)? as i64;
        let target = (place + offset).clamp(0, same.len() as i64 - 1);
        if target == place { return Ok(()); }
        let track = self.tracks.remove(from);
        self.tracks.insert(same[target as usize], track);
        Ok(())
    }

    // MARK: Placing

    /// Where a clip of this length can start on the track, as near to `desired` as possible without overlapping.
    pub fn nearest_free_start(&self, track_id: Id, duration: Time, desired: Time, ignoring: Option<Id>) -> Time {
        match self.tracks.iter().position(|t| t.id == track_id) {
            Some(t) => self.nearest_free_start_in(&[t], duration, desired, ignoring),
            None => desired.max(Time::ZERO),
        }
    }

    fn nearest_free_start_in(&self, ts: &[usize], duration: Time, desired: Time, ignoring: Option<Id>) -> Time {
        let want = self.settings.frame_rate.snap(desired).max(Time::ZERO);
        let mut best: Option<Time> = None;
        let mut offer = |low: Time, high: Option<Time>| {
            if let Some(high) = high { if high - low < duration { return; } }
            let start = match high { Some(high) => want.clamped(low, high - duration), None => want.max(low) };
            if best.map_or(true, |b| (start.0 - want.0).abs() < (b.0 - want.0).abs()) { best = Some(start); }
        };
        let mut taken: Vec<TimeRange> = ts.iter()
            .flat_map(|&t| self.tracks[t].clips.iter().filter(|c| Some(c.id) != ignoring).map(|c| c.range()))
            .collect();
        if ts.len() > 1 { taken.sort_by_key(|r| r.start); }
        let mut cursor = Time::ZERO;
        for range in &taken {
            offer(cursor, Some(range.start));
            cursor = cursor.max(range.end());
        }
        offer(cursor, None);
        best.unwrap_or(cursor)
    }

    /// Clears a stretch of a track: clips inside it go, clips reaching into it are cut back, a clip around it is cut
    /// in two.
    fn carve_track(&mut self, t: usize, range: TimeRange, new_links: &mut HashMap<Id, Id>) {
        let clips = std::mem::take(&mut self.tracks[t].clips);
        let mut out = vec![];
        for clip in clips {
            if !clip.range().overlaps(&range) { out.push(clip); continue; }
            if clip.start < range.start {
                let mut left = clip.clone();
                left.rewindow(Time::ZERO, range.start - clip.start);
                left.duration = range.start - clip.start;
                left.fade_out = Time::ZERO;
                self.clamp_fades(&mut left);
                out.push(left);
            }
            if clip.end() > range.end() {
                let mut right = clip.clone();
                if clip.start < range.start {
                    right.id = Id::new();
                    right.renew_effect_ids();
                    if let Some(old) = clip.link_id {
                        let new = *new_links.entry(old).or_insert_with(Id::new);
                        right.link_id = Some(new);
                    }
                }
                right.rewindow(range.end() - clip.start, clip.duration);
                right.start = range.end();
                right.duration = clip.end() - range.end();
                right.fade_in = Time::ZERO;
                right.transition_in = None;
                self.clamp_fades(&mut right);
                out.push(right);
            }
        }
        self.tracks[t].clips = out;
    }

    pub(crate) fn carve(&mut self, ts: &[usize], range: TimeRange) {
        let seed: BTreeSet<usize> = ts.iter().copied().collect();
        let mut cut_links = HashSet::new();
        for &t in &seed {
            for clip in &self.tracks[t].clips {
                if clip.range().overlaps(&range) { if let Some(l) = clip.link_id { cut_links.insert(l); } }
            }
        }
        for link in cut_links {
            if self.link_locations(link).iter().any(|(t, _)| !seed.contains(t)) { self.dissolve_link(link); }
        }
        let mut new_links = HashMap::new();
        for &t in &seed { self.carve_track(t, range, &mut new_links); }
    }

    /// Puts clips that go together (one link group) each on its track, all at the first one's start. Fails (with
    /// some of it done: callers work on a copy) if a ripple can't be done.
    pub(crate) fn place_together(&mut self, items: Vec<(Clip, usize)>, mode: PlaceMode) -> EditResult<Vec<Clip>> {
        let Some(first) = items.first().map(|i| i.0.clone()) else { return Ok(vec![]) };
        let ts: Vec<usize> = items.iter().map(|i| i.1).collect();
        if ts.iter().any(|&t| self.tracks[t].locked) { return Err(EditError::TrackLocked); }
        if ts.iter().collect::<HashSet<_>>().len() != ts.len() { return Err(EditError::LinkedClipInTheWay); }
        let mut start = self.settings.frame_rate.snap(first.start).max(Time::ZERO);
        let duration = first.duration;
        match mode {
            PlaceMode::NearestFree => start = self.nearest_free_start_in(&ts, duration, start, None),
            PlaceMode::Overwrite => self.carve(&ts, TimeRange::new(start, duration)),
            PlaceMode::Ripple => {
                for &t in &ts {
                    if let Some(inside) = self.tracks[t].clips.iter().find(|c| c.start < start && c.end() > start) {
                        let id = inside.id;
                        self.split(id, start)?;
                    }
                }
                self.ripple_shift(&ts.iter().copied().collect(), start, duration)?;
            }
        }
        let mut placed = vec![];
        for (mut clip, t) in items {
            clip.start = start;
            clip.duration = duration;
            self.tracks[t].clips.push(clip.clone());
            self.tracks[t].clips.sort_by_key(|c| c.start);
            placed.push(clip);
        }
        Ok(placed)
    }

    /// Moves every clip that starts at or after `time` on these tracks by `delta`; the tracks of clips linked to
    /// them move along, and so do sync-locked tracks (`Track::sync_locked`) that aren't locked.
    pub(crate) fn ripple_shift(&mut self, seed: &BTreeSet<usize>, time: Time, delta: Time) -> EditResult<()> {
        if delta == Time::ZERO { return Ok(()); }
        let mut all = seed.clone();
        let mut queue: Vec<usize> = seed.iter().copied().collect();
        // Sync-locked tracks move along with any ripple (a locked track stays where it is: the lock wins).
        let mut followers = BTreeSet::new();
        if !seed.is_empty() {
            for (t, track) in self.tracks.iter().enumerate() {
                if track.sync_locked && !track.locked && all.insert(t) {
                    queue.push(t);
                    followers.insert(t);
                }
            }
        }
        let mut groups: HashMap<Id, BTreeSet<usize>> = HashMap::new();
        for (t, track) in self.tracks.iter().enumerate() {
            for clip in &track.clips { if let Some(l) = clip.link_id { groups.entry(l).or_default().insert(t); } }
        }
        while let Some(t) = queue.pop() {
            for clip in self.tracks[t].clips.iter().filter(|c| c.start >= time) {
                let Some(l) = clip.link_id else { continue };
                for &other in groups.get(&l).into_iter().flatten() {
                    if all.insert(other) { queue.push(other); }
                }
            }
        }
        for &t in all.difference(seed) {
            if self.tracks[t].locked { return Err(EditError::TrackLocked); }
            if delta < Time::ZERO && self.tracks[t].clips.iter().any(|c| c.start < time && c.end() > time + delta) {
                return Err(if followers.contains(&t) { EditError::SyncLockedClipInTheWay } else { EditError::LinkedClipInTheWay });
            }
        }
        for &t in &all {
            for clip in self.tracks[t].clips.iter_mut() { if clip.start >= time { clip.start += delta; } }
        }
        Ok(())
    }

    /// Puts a media file on a track as a new clip, using all of it. A video with sound put on a video track gets
    /// its sound as a linked clip on an audio track (unless `link_sound` is false). Gives the clip put on the track.
    pub fn insert(&mut self, media_id: Id, track_id: Id, start: Time, mode: PlaceMode, link_sound: bool) -> EditResult<Clip> {
        self.insert_streams(media_id, track_id, start, mode, link_sound, None)
    }

    /// As `insert`, for a file with several sound tracks: one linked sound clip per stream on as many audio tracks,
    /// or one that plays them all mixed, as `streams` says (None: the project's `audio_stream_layout`); put on an
    /// audio track, its streams go on that track and the ones below it.
    pub fn insert_streams(&mut self, media_id: Id, track_id: Id, start: Time, mode: PlaceMode, link_sound: bool,
                          streams: Option<crate::audio_streams::AudioStreamLayout>) -> EditResult<Clip> {
        use crate::audio_streams::AudioStreamLayout;
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?.clone();
        let t = self.track_index(track_id)?;
        if !Project::fits(&item, self.tracks[t].kind) { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        self.check_placeable(&item)?;
        let length = if item.has_no_length() { Project::STILL_DURATION } else { item.duration };
        let duration = self.frame().max(self.settings.frame_rate.floor(length));
        let mut clip = Clip::new(media_id, start, duration);
        clip.transform.fit = self.settings.default_fit;
        if item.kind == MediaKind::Title {
            clip.title = self.tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == media_id)
                .and_then(|c| c.title.clone())
                .or_else(|| Some(crate::title::default_title(&item.name)));
            clip.graphic = self.placed_graphic(media_id);
        }
        let layout = streams.unwrap_or(self.settings.audio_stream_layout);
        let many_streams = item.audio_stream_count() > 1;
        let sounding = (item.kind == MediaKind::Video || item.kind == MediaKind::Sequence) && item.has_audio;
        if !(link_sound && self.tracks[t].kind == TrackKind::Video && sounding) {
            // A picture playing its own sound, or sound alone kept in one clip: every stream, mixed.
            if many_streams && (self.tracks[t].kind == TrackKind::Video || layout == AudioStreamLayout::Merged || !link_sound) {
                clip.audio_stream = Some(Clip::ALL_AUDIO_STREAMS);
            } else if many_streams {
                // Sound alone, one clip per stream, linked: on this track and the ones below it.
                clip.link_id = Some(Id::new());
                return self.transact(|p| {
                    if mode != PlaceMode::NearestFree {
                        let all = p.stream_sound_clips(clip, &item, AudioStreamLayout::Separate, Some(t), None);
                        return Ok(p.place_together(all, mode)?.remove(0));
                    }
                    // The first stream finds its place; the others go where it went, on tracks free there.
                    let first = p.place_together(vec![(clip, t)], mode)?.remove(0);
                    let rest = p.stream_sound_clips(first.clone(), &item, AudioStreamLayout::Separate, Some(t), Some(first.range()));
                    p.place_together(rest.into_iter().skip(1).collect(), PlaceMode::NearestFree)?;
                    Ok(first)
                });
            }
            return self.transact(|p| Ok(p.place_together(vec![(clip, t)], mode)?.remove(0)));
        }
        self.transact(|p| {
            let link = Id::new();
            clip.link_id = Some(link);
            let mut sound = Clip::new(media_id, start, duration);
            sound.link_id = Some(link);
            if mode == PlaceMode::NearestFree {
                // The picture finds its place first; the sound goes where it went.
                let picture = p.place_together(vec![(clip, t)], mode)?.remove(0);
                sound.start = picture.start;
                let sounds = p.stream_sound_clips(sound, &item, layout, None, Some(picture.range()));
                p.place_together(sounds, PlaceMode::NearestFree)?;
                return Ok(picture);
            }
            let sounds = p.stream_sound_clips(sound, &item, layout, None, None);
            let mut items = vec![(clip, t)];
            items.extend(sounds);
            Ok(p.place_together(items, mode)?.remove(0))
        })
    }

    /// Moves a clip to a time, on its own track or another of the same kind. Its linked clips move by the same time.
    pub fn move_clip(&mut self, clip_id: Id, track_id: Id, start: Time, mode: PlaceMode) -> EditResult<Clip> {
        let from = self.located(clip_id)?;
        let t = self.track_index(track_id)?;
        if self.tracks[t].kind != self.tracks[from.0].kind { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let group = self.unlocked_group(clip_id)?;
        if group.iter().skip(1).any(|a| a.0 == t) { return Err(EditError::LinkedClipInTheWay); }
        self.transact(|p| {
            let mut items: Vec<(Clip, usize)> = group.iter().map(|&(gt, gc)| (p.tracks[gt].clips[gc].clone(), gt)).collect();
            for (clip, track) in &items { p.tracks[*track].clips.retain(|c| c.id != clip.id); }
            items[0].1 = t;
            items[0].0.start = start;
            Ok(p.place_together(items, mode)?.remove(0))
        })
    }

    /// A copy of a clip right after it on its track; what comes later moves along. Its linked clips are copied too.
    pub fn duplicate(&mut self, clip_id: Id) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        let link = self.tracks[group[0].0].clips[group[0].1].link_id.map(|_| Id::new());
        self.transact(|p| {
            let items = group.iter().map(|&(t, c)| {
                let mut copy = p.tracks[t].clips[c].clone();
                copy.id = Id::new();
                copy.renew_effect_ids();
                copy.start = copy.end();
                copy.transition_in = None;
                copy.link_id = link;
                copy.group_id = None;   // a copy isn't in the original's group
                (copy, t)
            }).collect();
            Ok(p.place_together(items, PlaceMode::Ripple)?.remove(0))
        })
    }

    /// Puts a video clip's sound on an audio track as a clip of its own and silences the video clip. For a video
    /// whose sound is already a linked clip, it only unlinks them.
    pub fn detach_audio(&mut self, clip_id: Id) -> EditResult<Clip> {
        let at = self.located(clip_id)?;
        if self.tracks[at.0].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[at.0].locked { return Err(EditError::TrackLocked); }
        let clip = self.tracks[at.0].clips[at.1].clone();
        if let Some(sound) = self.linked_sound(&clip).cloned() {
            self.unlink(clip_id)?;
            return Ok(self.clip(sound.id).cloned().unwrap_or(sound));
        }
        match self.media_item(clip.media_id) {
            Some(item) if item.kind == MediaKind::Video && item.has_audio && !clip.muted => {}
            _ => return Err(EditError::NoSound),
        }
        let mut target = self.tracks.iter().position(|track| {
            track.kind == TrackKind::Audio && !track.locked && !track.clips.iter().any(|c| c.range().overlaps(&clip.range()))
        });
        if target.is_none() {
            let id = self.add_track(TrackKind::Audio);
            target = self.tracks.iter().position(|t| t.id == id);
        }
        let t = target.ok_or(EditError::NoSuchTrack)?;
        let mut sound = clip.clone();
        sound.id = Id::new();
        sound.reset_look();
        sound.audio_effects = clip.audio_effects.clone();
        self.tracks[at.0].clips[at.1].muted = true;
        self.tracks[at.0].clips[at.1].audio_effects.clear();
        self.tracks[t].clips.push(sound.clone());
        self.tracks[t].clips.sort_by_key(|c| c.start);
        Ok(sound)
    }

    // MARK: Cutting

    /// Removes a clip and its linked clips. With `ripple`, what comes after closes the gap.
    pub fn remove(&mut self, clip_id: Id, ripple: bool) -> EditResult<()> {
        let group = self.unlocked_group(clip_id)?;
        let clip = self.tracks[group[0].0].clips[group[0].1].clone();
        let ids: HashSet<Id> = group.iter().map(|&(t, c)| self.tracks[t].clips[c].id).collect();
        let ts: BTreeSet<usize> = group.iter().map(|a| a.0).collect();
        self.transact(|p| {
            for &t in &ts { p.tracks[t].clips.retain(|c| !ids.contains(&c.id)); }
            if ripple { p.ripple_shift(&ts, clip.end(), -clip.duration)?; }
            Ok(())
        })
    }

    /// Cuts a clip (and its linked clips) in two at a timeline time. Gives the ids of both halves.
    pub fn split(&mut self, clip_id: Id, time: Time) -> EditResult<(Id, Id)> {
        let group = self.unlocked_group(clip_id)?;
        let cut = self.settings.frame_rate.snap(time);
        for &(t, c) in &group {
            let clip = &self.tracks[t].clips[c];
            if !(cut > clip.start && cut < clip.end()) { return Err(EditError::OutOfRange); }
        }
        let link = if group.len() > 1 { Some(Id::new()) } else { None };
        let ids: Vec<Id> = group.iter().map(|&(t, c)| self.tracks[t].clips[c].id).collect();
        let mut halves = vec![];
        for id in ids {
            let Some((t, c)) = self.locate(id) else { continue };
            let clip = self.tracks[t].clips[c].clone();
            let (mut left, mut right) = (clip.clone(), clip.clone());
            left.rewindow(Time::ZERO, cut - clip.start);
            left.duration = cut - clip.start;
            left.fade_out = Time::ZERO;
            self.clamp_fades(&mut left);
            right.id = Id::new();
            right.renew_effect_ids();
            right.rewindow(cut - clip.start, clip.duration);
            right.start = cut;
            right.duration = clip.end() - cut;
            right.fade_in = Time::ZERO;
            right.transition_in = None;
            right.link_id = link;
            self.clamp_fades(&mut right);
            halves.push((left.id, right.id));
            self.tracks[t].clips[c] = left;
            self.tracks[t].clips.insert(c + 1, right);
        }
        Ok(halves[0])
    }

    /// Cuts every clip under a time, on tracks that aren't locked.
    pub fn split_all(&mut self, time: Time) {
        let cut = self.settings.frame_rate.snap(time);
        for t in 0..self.tracks.len() {
            if self.tracks[t].locked { continue; }
            let found = self.tracks[t].clip_at(cut).filter(|c| c.start < cut).map(|c| c.id);
            if let Some(id) = found { let _ = self.split(id, cut); }
        }
    }

    /// Drags a clip's left edge (and its linked clips'). It stops at the clip before it, at the start of the media
    /// and one frame before its end.
    pub fn trim_start(&mut self, clip_id: Id, time: Time) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        let frame = self.frame();
        let mut low = Time::ZERO;
        for &(t, c) in &group {
            let clip = &self.tracks[t].clips[c];
            if c > 0 { low = low.max(self.tracks[t].clips[c - 1].end()); }
            if let Some(length) = self.source_length(clip) {
                low = low.max(clip.start - Time(self.frames_before(clip, length) * frame.0));
            }
        }
        let asked = self.tracks[group[0].0].clips[group[0].1].clone();
        let start = self.settings.frame_rate.snap(time).clamped(low, asked.end() - frame);
        for &(t, c) in &group {
            let mut clip = self.tracks[t].clips[c].clone();
            if self.source_length(&clip).is_some() { clip.rewindow(start - clip.start, clip.duration); }
            clip.duration = clip.end() - start;
            clip.start = start;
            self.clamp_fades(&mut clip);
            self.tracks[t].clips[c] = clip;
        }
        Ok(self.tracks[group[0].0].clips[group[0].1].clone())
    }

    /// Drags a clip's right edge (and its linked clips'). It stops at the end of the media and, unless `ripple`, at
    /// the next clip.
    pub fn trim_end(&mut self, clip_id: Id, time: Time, ripple: bool) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        let frame = self.frame();
        let mut high: Option<Time> = None;
        for &(t, c) in &group {
            let clip = &self.tracks[t].clips[c];
            if let Some(length) = self.source_length(clip) {
                let limit = clip.start + Time(self.frames_available(clip, length) * frame.0);
                high = Some(high.map_or(limit, |h| h.min(limit)));
            }
            let next = self.tracks[t].clips.get(c + 1).map(|n| n.start);
            if let (false, Some(next)) = (ripple, next) { high = Some(high.map_or(next, |h| h.min(next))); }
        }
        let asked = self.tracks[group[0].0].clips[group[0].1].clone();
        let mut end = self.settings.frame_rate.snap(time).max(asked.start + frame);
        if let Some(high) = high { end = end.min(high.max(asked.start + frame)); }
        let old_end = asked.end();
        self.transact(|p| {
            for &(t, c) in &group {
                let mut clip = p.tracks[t].clips[c].clone();
                clip.rewindow(Time::ZERO, end - clip.start);   // a reversed clip ends on another moment
                clip.duration = end - clip.start;
                p.clamp_fades(&mut clip);
                p.tracks[t].clips[c] = clip;
            }
            if ripple { p.ripple_shift(&group.iter().map(|a| a.0).collect(), old_end, end - old_end)?; }
            Ok(p.tracks[group[0].0].clips[group[0].1].clone())
        })
    }

    /// Plays a clip faster or slower, keeping the same piece of the media. Later clips make room if it gets longer.
    pub fn set_speed(&mut self, clip_id: Id, speed: f64) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        let rate = self.settings.frame_rate;
        let frame = self.frame();
        let mut changed: Vec<Option<Clip>> = group.iter().map(|&(t, c)| {
            let mut clip = self.tracks[t].clips[c].clone();
            let length = self.source_length(&clip)?;
            let source = clip.source_duration();
            clip.speed_ramp = None;   // one steady speed again (see remap.rs)
            clip.speed = speed.clamp(Project::SPEED_MIN, Project::SPEED_MAX);
            clip.duration = frame.max(rate.snap(source.scaled(1.0 / clip.speed)));
            let left = length - clip.source_start;
            let slack = Time(64);
            if clip.source_duration() > left + slack {
                clip.duration = Time(self.frames_in(left, clip.speed).max(1) * frame.0);
                if clip.source_duration() > left + slack {
                    clip.speed = Project::SPEED_MIN.max(left.0 as f64 / clip.duration.0 as f64);
                }
            }
            Some(clip)
        }).collect();
        let Some(duration) = changed.iter().flatten().map(|c| c.duration).min() else {
            return Ok(self.tracks[group[0].0].clips[group[0].1].clone());
        };
        for (i, &(t, c)) in group.iter().enumerate() {
            let mut clip = changed[i].clone().unwrap_or_else(|| self.tracks[t].clips[c].clone());
            clip.duration = duration;
            self.clamp_fades(&mut clip);
            changed[i] = Some(clip);
        }
        let old_end = self.tracks[group[0].0].clips[group[0].1].end();
        self.transact(|p| {
            let mut overlap = Time::ZERO;
            for (i, &(t, c)) in group.iter().enumerate() {
                let Some(clip) = changed[i].clone() else { continue };
                let end = clip.end();
                p.tracks[t].clips[c] = clip;
                if let Some(next) = p.tracks[t].clips.get(c + 1) { overlap = overlap.max(end - next.start); }
            }
            if overlap > Time::ZERO { p.ripple_shift(&group.iter().map(|a| a.0).collect(), old_end, overlap)?; }
            Ok(p.tracks[group[0].0].clips[group[0].1].clone())
        })
    }

    /// Changes a clip's look or sound (volume, opacity, position, fades, muted). Its place, length, links and
    /// effects can't be changed this way; values are kept in range.
    pub fn adjust(&mut self, clip_id: Id, change: impl FnOnce(&mut Clip)) -> EditResult<()> {
        let at = self.located(clip_id)?;
        let old = self.tracks[at.0].clips[at.1].clone();
        let mut clip = old.clone();
        change(&mut clip);
        clip.id = old.id; clip.media_id = old.media_id;
        clip.start = old.start; clip.duration = old.duration; clip.source_start = old.source_start; clip.speed = old.speed;
        clip.transition_in = old.transition_in;
        clip.effects = old.effects.clone(); clip.keyframes = old.keyframes.clone(); clip.audio_effects = old.audio_effects.clone();
        clip.blend_mode = old.blend_mode.clone(); clip.masks = old.masks.clone();
        clip.link_id = old.link_id;
        clip.group_id = old.group_id;   // groups change through group and ungroup
        // Time remapping goes through its own edits (remap.rs); stabilising is done on the iPad.
        clip.speed_ramp = old.speed_ramp.clone(); clip.reversed = old.reversed; clip.freeze = old.freeze;
        clip.slow_motion_quality = old.slow_motion_quality;
        clip.stabilization = old.stabilization.clone();
        // A title stays a title (its content kept in range), and nothing else becomes one; colour kept in range.
        clip.title = match &old.title {
            None => None,
            // Kept as it was written when nothing in it changed (so the same title is no undo step).
            Some(_) => match clip.title_content().map(|t| t.clamped()) {
                Some(t) if old.title_content().as_ref() != Some(&t) => Some(t.to_value()),
                _ => old.title.clone(),
            },
        };
        let color = serde_json::from_value::<crate::color::ColorAdjustment>(clip.color.clone()).unwrap_or_else(|_| old.color_adjustment()).clamped();
        clip.color = if color == old.color_adjustment() { old.color.clone() } else { color.to_value() };
        clip.volume = if clip.volume.is_finite() { clip.volume.clamp(0.0, 4.0) } else { old.volume };
        clip.opacity = if clip.opacity.is_finite() { clip.opacity.clamp(0.0, 1.0) } else { old.opacity };
        clip.transform.scale = if clip.transform.scale.is_finite() { clip.transform.scale.clamp(0.01, 100.0) } else { old.transform.scale };
        let t = &clip.transform;
        if ![t.x, t.y, t.rotation].iter().all(|v| v.is_finite()) { return Err(EditError::OutOfRange); }
        self.clamp_fades(&mut clip);
        self.tracks[at.0].clips[at.1] = clip;
        Ok(())
    }

    /// Takes away links that no longer hold (a group of one, clips that no longer match), as `repairLinks` in
    /// Links.swift: after edits that change clips one by one, such as relinking a file. A video clip whose linked
    /// sound clip goes on playing its sound is silenced.
    pub(crate) fn repair_links(&mut self) {
        let mut groups: HashMap<Id, Vec<&Clip>> = HashMap::new();
        for clip in self.tracks.iter().flat_map(|t| &t.clips) {
            if let Some(l) = clip.link_id { groups.entry(l).or_default().push(clip); }
        }
        let broken: Vec<Id> = groups.iter().filter(|(_, clips)| {
            let first = clips[0];
            clips.len() < 2
                || clips.iter().any(|c| c.start != first.start || c.duration != first.duration)
                || clips.iter().any(|a| clips.iter().any(|b| a.media_id == b.media_id && !b.plays_same_time(a)))
        }).map(|(l, _)| *l).collect();
        for link in broken {
            let sounds: HashSet<Id> = self.tracks.iter().filter(|t| t.kind == TrackKind::Audio).flat_map(|t| &t.clips)
                .filter(|c| c.link_id == Some(link)).map(|c| c.media_id).collect();
            for track in self.tracks.iter_mut() {
                let video = track.kind == TrackKind::Video;
                for clip in track.clips.iter_mut().filter(|c| c.link_id == Some(link)) {
                    if video && sounds.contains(&clip.media_id) { clip.muted = true; }
                    clip.link_id = None;
                }
            }
        }
    }

    pub(crate) fn clamp_fades(&self, clip: &mut Clip) {
        let rate = self.settings.frame_rate;
        clip.fade_in = rate.floor(clip.fade_in.clamped(Time::ZERO, clip.duration));
        clip.fade_out = rate.floor(clip.fade_out.clamped(Time::ZERO, clip.duration));
        if clip.fade_in + clip.fade_out > clip.duration { clip.fade_out = clip.duration - clip.fade_in; }
    }

    // MARK: Transitions and markers

    /// Gives a clip a transition from the clip right before it on its track, or takes it away (None).
    pub fn set_transition(&mut self, clip_id: Id, transition: Option<Transition>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let Some(mut transition) = transition else { self.tracks[t].clips[c].transition_in = None; return Ok(()) };
        if c == 0 { return Err(EditError::NothingBefore); }
        let (before, clip) = (&self.tracks[t].clips[c - 1], &self.tracks[t].clips[c]);
        if before.end() != clip.start { return Err(EditError::NothingBefore); }
        let rate = self.settings.frame_rate;
        transition.duration = rate.frame().max(rate.floor(transition.duration.min(before.duration).min(clip.duration)));
        transition.easing = transition.easing.normalized();
        self.tracks[t].clips[c].transition_in = Some(transition);
        Ok(())
    }

    /// Whether the clip touches the one before it, so it can have a transition.
    pub fn can_have_transition(&self, clip_id: Id) -> bool {
        match self.locate(clip_id) {
            Some((t, c)) if c > 0 => self.tracks[t].clips[c - 1].end() == self.tracks[t].clips[c].start,
            _ => false,
        }
    }

    pub fn add_marker(&mut self, time: Time, name: &str, color: MarkerColor) -> Marker {
        let marker = Marker { id: Id::new(), time: self.settings.frame_rate.snap(time).max(Time::ZERO), name: name.into(), color, extra: Default::default() };
        self.markers.push(marker.clone());
        self.markers.sort_by_key(|m| m.time);
        marker
    }

    pub fn update_marker(&mut self, id: Id, change: impl FnOnce(&mut Marker)) {
        let Some(i) = self.markers.iter().position(|m| m.id == id) else { return };
        let mut marker = self.markers[i].clone();
        change(&mut marker);
        marker.id = id;
        marker.time = self.settings.frame_rate.snap(marker.time).max(Time::ZERO);
        self.markers[i] = marker;
        self.markers.sort_by_key(|m| m.time);
    }

    pub fn remove_marker(&mut self, id: Id) { self.markers.retain(|m| m.id != id); }
    pub fn marker_after(&self, t: Time) -> Option<&Marker> { self.markers.iter().find(|m| m.time > t) }
    pub fn marker_before(&self, t: Time) -> Option<&Marker> { self.markers.iter().rev().find(|m| m.time < t) }

    // MARK: Links

    pub(crate) fn link_locations(&self, link: Id) -> Vec<At> {
        let mut out = vec![];
        for (t, track) in self.tracks.iter().enumerate() {
            for (c, clip) in track.clips.iter().enumerate() { if clip.link_id == Some(link) { out.push((t, c)); } }
        }
        out
    }

    /// A clip and the clips linked to it, the clip itself first. Fails if any of them is on a locked track.
    pub(crate) fn unlocked_group(&self, clip_id: Id) -> EditResult<Vec<At>> {
        let at = self.located(clip_id)?;
        let mut group = vec![at];
        if let Some(link) = self.tracks[at.0].clips[at.1].link_id {
            group.extend(self.link_locations(link).into_iter().filter(|&a| a != at));
        }
        if group.iter().any(|a| self.tracks[a.0].locked) { return Err(EditError::TrackLocked); }
        Ok(group)
    }

    /// The clip and every clip linked to it.
    pub fn linked_clips(&self, clip_id: Id) -> Vec<&Clip> {
        let Some(clip) = self.clip(clip_id) else { return vec![] };
        let Some(link) = clip.link_id else { return vec![clip] };
        let mut out = vec![clip];
        out.extend(self.link_locations(link).into_iter().map(|(t, c)| &self.tracks[t].clips[c]).filter(|c| c.id != clip_id));
        out
    }

    /// For a clip on a video track: the linked clip on an audio track that plays its sound, if any.
    pub fn linked_sound(&self, clip: &Clip) -> Option<&Clip> {
        let link = clip.link_id?;
        let (t, _) = self.locate(clip.id)?;
        if self.tracks[t].kind != TrackKind::Video { return None; }
        self.tracks.iter().filter(|t| t.kind == TrackKind::Audio)
            .find_map(|t| t.clips.iter().find(|c| c.link_id == Some(link) && c.media_id == clip.media_id))
    }

    /// Whether a clip's own sound is played: it has sound and no linked sound clip plays it instead.
    pub fn plays_own_sound(&self, clip: &Clip) -> bool { self.has_sound(clip) && self.linked_sound(clip).is_none() }

    pub(crate) fn dissolve_link(&mut self, link: Id) {
        let members = self.link_locations(link);
        let sounds: HashSet<Id> = members.iter().filter(|a| self.tracks[a.0].kind == TrackKind::Audio)
            .map(|a| self.tracks[a.0].clips[a.1].media_id).collect();
        for (t, c) in members {
            if self.tracks[t].kind == TrackKind::Video && sounds.contains(&self.tracks[t].clips[c].media_id) {
                self.tracks[t].clips[c].muted = true;
            }
            self.tracks[t].clips[c].link_id = None;
        }
    }

    /// Unlinks a clip from the clips linked to it. A video clip whose sound clip was linked to it is silenced.
    pub fn unlink(&mut self, clip_id: Id) -> EditResult<()> {
        let group = self.unlocked_group(clip_id)?;
        if let Some(link) = self.tracks[group[0].0].clips[group[0].1].link_id { self.dissolve_link(link); }
        Ok(())
    }

    // MARK: First video

    /// Makes an empty project match the first video put in it: its frame rate and, while the size is the default
    /// nobody picked, its size. Not inside a nested sequence: the main timeline, not in that view, would stay on
    /// the old frames. True if anything changed.
    pub fn match_first_video(&mut self, item: &MediaItem) -> bool {
        if !self.is_empty() || self.focused_sequence.is_some() || item.kind != MediaKind::Video { return false; }
        let mut next = self.settings;
        if let Some(rate) = item.frame_rate { next.frame_rate = FrameRate::nearest_standard(rate.per_second()); }
        if !next.size_chosen && next.width == ProjectSettings::DEFAULT_WIDTH && next.height == ProjectSettings::DEFAULT_HEIGHT
            && item.width > 0 && item.height > 0 {
            next.width = (item.width / 2 * 2).max(2);
            next.height = (item.height / 2 * 2).max(2);
            next.size_chosen = true;
        }
        if next == self.settings { return false; }
        let rate = next.frame_rate;
        next.frame_rate = self.settings.frame_rate;
        self.settings = next;
        // No clips, but markers, marks and nested sequences may be there already: they go to the new frames.
        if rate != self.settings.frame_rate { self.adopt_frame_rate(rate); }
        if !self.nested.is_empty() { self.refresh_nested_media(); }
        true
    }

    // MARK: Snapping

    /// The times a dragged clip or edge can snap to: the start, every clip edge but its own group's, and `extra`.
    pub fn snap_points(&self, ignoring: Option<Id>, extra: &[Time]) -> Vec<Time> {
        let mut points: BTreeSet<Time> = [Time::ZERO].into_iter().collect();
        let link = ignoring.and_then(|id| self.clip(id)).and_then(|c| c.link_id);
        for track in &self.tracks {
            for clip in &track.clips {
                if Some(clip.id) == ignoring || (link.is_some() && clip.link_id == link) { continue; }
                points.insert(clip.start);
                points.insert(clip.end());
            }
        }
        points.extend(extra.iter().copied());
        points.into_iter().collect()
    }

    /// The nearest of `points` (sorted) within `tolerance`, if any.
    pub fn snap(time: Time, points: &[Time], tolerance: Time) -> Option<Time> {
        let low = points.partition_point(|p| *p < time);
        let mut best: Option<Time> = None;
        for i in [low.wrapping_sub(1), low] {
            let Some(p) = points.get(i) else { continue };
            let d = (p.0 - time.0).abs();
            if d <= tolerance.0 && best.map_or(true, |b| d < (b.0 - time.0).abs()) { best = Some(*p); }
        }
        best
    }

    // MARK: Checking

    /// What is wrong with the project, if anything (for the tests).
    pub fn problems(&self) -> Vec<String> {
        let mut out = vec![];
        let mut seen = HashSet::new();
        let (mut effects_seen, mut masks_seen) = (HashSet::new(), HashSet::new());
        let mut audio_seen = false;
        let rate = self.settings.frame_rate;
        for track in &self.tracks {
            if track.kind == TrackKind::Audio { audio_seen = true } else if audio_seen { out.push(format!("video track {} after an audio track", track.name)) }
            let mut cursor = Time::ZERO;
            for clip in &track.clips {
                if !seen.insert(clip.id) { out.push("clip id used twice".into()) }
                if clip.start < cursor { out.push(format!("clips overlap or are out of order on {}", track.name)) }
                if clip.duration < self.frame() { out.push(format!("clip shorter than a frame on {}", track.name)) }
                if clip.start != rate.snap(clip.start) || clip.duration != rate.snap(clip.duration) {
                    out.push(format!("clip off the frame grid on {}", track.name))
                }
                cursor = clip.end();
                let Some(item) = self.media_item(clip.media_id) else { out.push(format!("clip without media on {}", track.name)); continue };
                if !Project::fits(item, track.kind) { out.push(format!("clip on the wrong kind of track {}", track.name)) }
                if clip.source_start < Time::ZERO { out.push(format!("clip starts before its media on {}", track.name)) }
                if clip.fade_in < Time::ZERO || clip.fade_out < Time::ZERO || clip.fade_in + clip.fade_out > clip.duration {
                    out.push(format!("fades longer than the clip on {}", track.name))
                }
                if (item.kind == MediaKind::Title) != clip.title.is_some() { out.push("title without words, or words on a non-title".into()) }
                out.extend(Project::effect_problems(clip, track, &mut effects_seen));
                out.extend(Project::keyframe_problems(clip, track));
                out.extend(Project::color_keyframe_problems(clip, track));
                out.extend(Project::mask_problems(clip, track, &mut masks_seen));
                out.extend(self.audio_effect_problems(clip, track, &mut effects_seen));
                let has_length = item.has_length();
                if has_length && clip.source_start + clip.source_duration() > item.duration + Time(128) {
                    out.push(format!("clip runs past its media on {}", track.name))
                }
                out.extend(Project::remap_problems(clip, if has_length { Some(item.duration) } else { None }));
                out.extend(Project::audio_stream_problems(clip, item));
            }
        }
        let mut groups: HashMap<Id, Vec<(usize, &Clip)>> = HashMap::new();
        for (t, track) in self.tracks.iter().enumerate() {
            for clip in &track.clips { if let Some(l) = clip.link_id { groups.entry(l).or_default().push((t, clip)); } }
        }
        for clips in groups.values() {
            if clips.len() < 2 { out.push("a link group of one clip".into()) }
            if clips.iter().map(|c| c.0).collect::<HashSet<_>>().len() != clips.len() { out.push("two linked clips on one track".into()) }
            let first = clips[0].1;
            if clips.iter().any(|(_, c)| c.start != first.start || c.duration != first.duration) { out.push("linked clips out of step".into()) }
            if clips.iter().any(|(_, a)| clips.iter().any(|(_, b)| a.media_id == b.media_id && !a.plays_same_time(b))) {
                out.push("linked picture and sound out of sync".into())
            }
        }
        if self.markers.windows(2).any(|w| w[0].time > w[1].time) { out.push("markers out of order".into()) }
        out.extend(self.mixer_problems());
        out.extend(self.mix_routing_problems());
        if let (Some(i), Some(o)) = (self.in_point, self.out_point) { if o <= i { out.push("out mark at or before the in mark".into()) } }
        out.extend(self.nested_problems());
        out.extend(self.graphic_problems());
        out.extend(self.panel_problems());
        out
    }
}
