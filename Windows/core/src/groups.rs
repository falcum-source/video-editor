//! Groups, as in Core/Sources/EditorCore/Groups.swift (Premiere's Group and Ungroup): clips with the same
//! `Clip::group_id` are selected, moved, trimmed at the group's outer edges, deleted, copied and duplicated together.
//! Unlike a link group a group's clips may be anywhere. A clip's links always come along, so a group holds whole
//! link groups. A group id that only one clip has counts as none (`prune_groups` takes it away).
//!
//! Also here: the edits on several clips at once (a selection or a group): `move_clips`, `remove_clips`.

use crate::edits::{At, EditError, EditResult, PlaceMode};
use crate::model::*;
use crate::time::{Time, TimeRange};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

impl Project {
    /// Where each clip of a group is.
    pub(crate) fn group_locations(&self, group: Id) -> Vec<At> {
        let mut out = vec![];
        for (t, track) in self.tracks.iter().enumerate() {
            for (c, clip) in track.clips.iter().enumerate() { if clip.group_id == Some(group) { out.push((t, c)); } }
        }
        out
    }

    /// Clip ids and every clip that goes with them: the clips linked to them and the clips grouped with them (and,
    /// in turn, theirs). In timeline order: by track, then by time. Ids of clips that aren't there are left out.
    pub fn selection_closure(&self, clip_ids: &[Id]) -> Vec<Id> {
        let mut by_link: HashMap<Id, Vec<Id>> = HashMap::new();
        let mut by_group: HashMap<Id, Vec<Id>> = HashMap::new();
        let mut clips: HashMap<Id, &Clip> = HashMap::new();
        let mut order: HashMap<Id, usize> = HashMap::new();
        for track in &self.tracks {
            for clip in &track.clips {
                order.insert(clip.id, order.len());
                clips.insert(clip.id, clip);
                if let Some(l) = clip.link_id { by_link.entry(l).or_default().push(clip.id); }
                if let Some(g) = clip.group_id { by_group.entry(g).or_default().push(clip.id); }
            }
        }
        let mut seen = HashSet::new();
        let mut queue: Vec<Id> = clip_ids.iter().copied().filter(|id| clips.contains_key(id)).collect();
        while let Some(id) = queue.pop() {
            if !seen.insert(id) { continue; }
            let clip = clips[&id];
            if let Some(l) = clip.link_id { queue.extend(by_link[&l].iter().copied()); }
            if let Some(g) = clip.group_id { queue.extend(by_group[&g].iter().copied()); }
        }
        let mut out: Vec<Id> = seen.into_iter().collect();
        out.sort_by_key(|id| order[id]);
        out
    }

    /// The clip and every clip that goes with it (its group and links), the clip first; none when there is no such
    /// clip. For showing a group selected when one of its clips is clicked.
    pub fn grouped_clips(&self, clip_id: Id) -> Vec<Clip> {
        let Some(clip) = self.clip(clip_id) else { return vec![] };
        let mut out = vec![clip.clone()];
        out.extend(self.selection_closure(&[clip_id]).into_iter().filter(|&id| id != clip_id)
            .filter_map(|id| self.clip(id).cloned()));
        out
    }

    /// The group a clip is in, if any (an id that only this clip has counts as none).
    pub fn group_of(&self, clip_id: Id) -> Option<Id> {
        let g = self.clip(clip_id)?.group_id?;
        if self.group_locations(g).len() > 1 { Some(g) } else { None }
    }

    pub fn is_grouped(&self, clip_id: Id) -> bool { self.group_of(clip_id).is_some() }

    /// Fails if a clip of these isn't there or is on a locked track.
    fn unlocked_clips(&self, ids: &[Id]) -> EditResult<Vec<At>> {
        let at = ids.iter().map(|&id| self.located(id)).collect::<EditResult<Vec<At>>>()?;
        if at.iter().any(|a| self.tracks[a.0].locked) { return Err(EditError::TrackLocked); }
        Ok(at)
    }

    // MARK: Group and ungroup

    /// Groups clips (with the clips linked to them; clips already in groups bring their groups along: one group of
    /// all of them). Needs at least two clips that aren't one link group (`NotGroupable`), none on a locked track.
    /// Gives the group's id.
    pub fn group(&mut self, clip_ids: &[Id]) -> EditResult<Id> {
        for &id in clip_ids { self.located(id)?; }
        let ids = self.selection_closure(clip_ids);
        let at = self.unlocked_clips(&ids)?;
        // Two separate things at least: two link groups, or clips that aren't linked.
        let units: HashSet<Id> = at.iter().map(|a| { let c = &self.tracks[a.0].clips[a.1]; c.link_id.unwrap_or(c.id) }).collect();
        if units.len() < 2 { return Err(EditError::NotGroupable); }
        let group = Id::new();
        for a in at { self.tracks[a.0].clips[a.1].group_id = Some(group); }
        Ok(group)
    }

    /// Ungroups the groups these clips are in (each whole group comes apart). Nothing happens to clips that aren't
    /// grouped. Refused (`TrackLocked`) when a clip of such a group is on a locked track.
    pub fn ungroup(&mut self, clip_ids: &[Id]) -> EditResult<()> {
        for &id in clip_ids { self.located(id)?; }
        let groups: HashSet<Id> = clip_ids.iter().filter_map(|&id| self.clip(id)?.group_id).collect();
        let at: Vec<At> = groups.into_iter().flat_map(|g| self.group_locations(g)).collect();
        if at.iter().any(|a| self.tracks[a.0].locked) { return Err(EditError::TrackLocked); }
        for a in at { self.tracks[a.0].clips[a.1].group_id = None; }
        Ok(())
    }

    /// Takes away group ids that only one clip has.
    pub(crate) fn prune_groups(&mut self) {
        let mut count: HashMap<Id, usize> = HashMap::new();
        for track in &self.tracks { for clip in &track.clips { if let Some(g) = clip.group_id { *count.entry(g).or_default() += 1; } } }
        if !count.values().any(|&n| n == 1) { return; }
        for track in self.tracks.iter_mut() {
            for clip in track.clips.iter_mut() {
                if clip.group_id.is_some_and(|g| count[&g] == 1) { clip.group_id = None; }
            }
        }
    }

    // MARK: Several clips at once (a selection or a group)

    /// The track index `offset` tracks of the same kind away from `t` (up for video, down for audio).
    fn track_moved_by(&self, t: usize, offset: i64) -> EditResult<usize> {
        if offset == 0 { return Ok(t); }
        let same: Vec<usize> = (0..self.tracks.len()).filter(|&i| self.tracks[i].kind == self.tracks[t].kind).collect();
        let i = same.iter().position(|&x| x == t).ok_or(EditError::NoSuchTrack)? as i64 + offset;
        if i < 0 || i as usize >= same.len() { return Err(EditError::NoSuchTrack); }
        Ok(same[i as usize])
    }

    /// Moves clips, with their links and groups, by a time (snapped to frames; never before the start) and by a
    /// number of tracks: video clips `video_tracks` up (negative: down), sound clips `audio_tracks` down.
    /// `NoSuchTrack` when there is no track that far. `mode` as for one clip: `NearestFree` finds the nearest time
    /// where every clip fits, `Overwrite` replaces what they cover, `Ripple` pushes later clips along by the moved
    /// stretch. Gives the moved clips' ids, in timeline order.
    pub fn move_clips(&mut self, clip_ids: &[Id], delta: Time, video_tracks: i64, audio_tracks: i64, mode: PlaceMode)
        -> EditResult<Vec<Id>> {
        for &id in clip_ids { self.located(id)?; }
        let ids = self.selection_closure(clip_ids);
        if ids.is_empty() { return Err(EditError::NoSuchClip); }
        let at = self.unlocked_clips(&ids)?;
        let mut items = vec![];
        for &(t, c) in &at {
            let offset = if self.tracks[t].kind == TrackKind::Video { video_tracks } else { audio_tracks };
            items.push((self.tracks[t].clips[c].clone(), self.track_moved_by(t, offset)?));
        }
        if items.iter().any(|i| self.tracks[i.1].locked) { return Err(EditError::TrackLocked); }
        let earliest = items.iter().map(|i| i.0.start).min().unwrap_or(Time::ZERO);
        let d = self.settings.frame_rate.snap(delta).max(-earliest);
        self.transact(|p| {
            let moving: HashSet<Id> = ids.iter().copied().collect();
            for t in at.iter().map(|a| a.0).collect::<BTreeSet<_>>() { p.tracks[t].clips.retain(|c| !moving.contains(&c.id)); }
            let ranges: Vec<(TimeRange, usize)> = items.iter().map(|i| (i.0.range(), i.1)).collect();
            let shift = p.make_room(&ranges, d, mode)?;
            for i in items.iter_mut() { i.0.start += shift; }
            p.put(items);
            Ok(ids)
        })
    }

    /// Makes room for clips about to be put on tracks, each moved by `delta` (with `NearestFree`, the nearest delta
    /// at which they all fit, which is given back).
    pub(crate) fn make_room(&mut self, items: &[(TimeRange, usize)], delta: Time, mode: PlaceMode) -> EditResult<Time> {
        if items.is_empty() { return Ok(delta); }
        match mode {
            PlaceMode::NearestFree => return Ok(self.nearest_free_delta(items, delta)),
            PlaceMode::Overwrite => {
                // Clips at the same place (a link group) are carved together, so their own links hold.
                let mut by_range: BTreeMap<(Time, Time), BTreeSet<usize>> = BTreeMap::new();
                for &(range, t) in items { by_range.entry((range.start + delta, range.duration)).or_default().insert(t); }
                for ((start, duration), ts) in by_range {
                    self.carve(&ts.into_iter().collect::<Vec<_>>(), TimeRange::new(start, duration));
                }
            }
            PlaceMode::Ripple => {
                let start = items.iter().map(|i| i.0.start).min().unwrap() + delta;
                let span = items.iter().map(|i| i.0.end()).max().unwrap() + delta - start;
                let ts: BTreeSet<usize> = items.iter().map(|i| i.1).collect();
                // A clip the point falls inside is cut there (with its linked clips); its second half moves along.
                for &t in &ts {
                    if let Some(inside) = self.tracks[t].clips.iter().find(|c| c.start < start && c.end() > start) {
                        let id = inside.id;
                        self.split(id, start)?;
                    }
                }
                self.ripple_shift(&ts, start, span)?;
            }
        }
        Ok(delta)
    }

    /// The delta nearest to `desired` at which every range, moved by it, is free on its track and starts at or
    /// after zero. One always exists (after everything).
    pub(crate) fn nearest_free_delta(&self, items: &[(TimeRange, usize)], desired: Time) -> Time {
        let floor = -items.iter().map(|i| i.0.start).min().unwrap_or(Time::ZERO);
        let fits = |d: Time| -> bool {
            if d < floor { return false; }
            items.iter().all(|&(range, t)| {
                let moved = TimeRange::new(range.start + d, range.duration);
                !self.tracks[t].clips.iter().any(|c| c.range().overlaps(&moved))
            })
        };
        let want = desired.max(floor);
        if fits(want) { return want; }
        // The free deltas are stretches whose ends are where a moved clip touches a clip that stays.
        let mut candidates: BTreeSet<Time> = BTreeSet::from([floor]);
        for &(range, t) in items {
            for other in &self.tracks[t].clips {
                candidates.insert(other.end() - range.start);
                candidates.insert(other.start - range.end());
            }
        }
        let mut sorted: Vec<Time> = candidates.into_iter().filter(|&d| d >= floor).collect();
        sorted.sort_by(|a, b| (a.0 - want.0).abs().cmp(&(b.0 - want.0).abs()).then(b.cmp(a)));
        if let Some(best) = sorted.into_iter().find(|&d| fits(d)) { return best; }
        // Not reached: after the last clip of every track is always free.
        let last = items.iter().map(|&(range, t)| self.tracks[t].end() - range.start).max().unwrap_or(Time::ZERO);
        last.max(floor)
    }

    /// Puts clips on tracks (room made already) and keeps each track in time order.
    pub(crate) fn put(&mut self, items: Vec<(Clip, usize)>) {
        let ts: BTreeSet<usize> = items.iter().map(|i| i.1).collect();
        for (clip, t) in items { self.tracks[t].clips.push(clip); }
        for t in ts { self.tracks[t].clips.sort_by_key(|c| c.start); }
    }

    /// A drag of a clip that may be grouped: an ungrouped clip moves as `move_clip`; a grouped one takes its whole
    /// group along, by the same time and the same number of tracks of its kind. Gives the clip asked for.
    pub fn move_grouped(&mut self, clip_id: Id, track_id: Id, start: Time, mode: PlaceMode) -> EditResult<Clip> {
        if !self.is_grouped(clip_id) { return self.move_clip(clip_id, track_id, start, mode); }
        let from = self.located(clip_id)?;
        let t = self.track_index(track_id)?;
        if self.tracks[t].kind != self.tracks[from.0].kind { return Err(EditError::WrongTrackKind); }
        let same: Vec<usize> = (0..self.tracks.len()).filter(|&i| self.tracks[i].kind == self.tracks[t].kind).collect();
        let offset = same.iter().position(|&x| x == t).unwrap_or(0) as i64 - same.iter().position(|&x| x == from.0).unwrap_or(0) as i64;
        let clip_start = self.tracks[from.0].clips[from.1].start;
        let delta = self.settings.frame_rate.snap(start) - clip_start;
        let video = self.tracks[t].kind == TrackKind::Video;
        self.move_clips(&[clip_id], delta, if video { offset } else { 0 }, if video { 0 } else { offset }, mode)?;
        self.clip(clip_id).cloned().ok_or(EditError::NoSuchClip)
    }

    /// Drags the start of a clip that may be grouped: for the clips of a group that start where the group starts,
    /// the group's left edge (all trimmed to the same time, as far as every one can go); any other clip alone.
    pub fn trim_group_start(&mut self, clip_id: Id, time: Time) -> EditResult<Clip> {
        let members = self.grouped_clips(clip_id);
        if !self.is_grouped(clip_id) || members.is_empty() { return self.trim_start(clip_id, time); }
        let edge = members.iter().map(|c| c.start).min().unwrap();
        if members[0].start != edge { return self.trim_start(clip_id, time); }
        let ends: Vec<Id> = members.iter().filter(|c| c.start == edge).map(|c| c.id).collect();
        let target = self.settings.frame_rate.snap(time);
        // Where each one alone would stop; the one that stops first sets it for all.
        let reached = ends.iter().map(|&id| { let mut copy = self.clone(); copy.trim_start(id, target).map(|c| c.start) })
            .collect::<EditResult<Vec<Time>>>()?;
        let common = if target < edge { *reached.iter().max().unwrap() } else { *reached.iter().min().unwrap() };
        self.transact(|p| {
            for &id in &ends { p.trim_start(id, common)?; }
            p.clip(clip_id).cloned().ok_or(EditError::NoSuchClip)
        })
    }

    /// Drags the end of a clip that may be grouped: the group's right edge for the clips that end where the group
    /// ends, else the clip alone.
    pub fn trim_group_end(&mut self, clip_id: Id, time: Time) -> EditResult<Clip> {
        let members = self.grouped_clips(clip_id);
        if !self.is_grouped(clip_id) || members.is_empty() { return self.trim_end(clip_id, time, false); }
        let edge = members.iter().map(|c| c.end()).max().unwrap();
        if members[0].end() != edge { return self.trim_end(clip_id, time, false); }
        let ends: Vec<Id> = members.iter().filter(|c| c.end() == edge).map(|c| c.id).collect();
        let target = self.settings.frame_rate.snap(time);
        let reached = ends.iter().map(|&id| { let mut copy = self.clone(); copy.trim_end(id, target, false).map(|c| c.end()) })
            .collect::<EditResult<Vec<Time>>>()?;
        let common = if target > edge { *reached.iter().min().unwrap() } else { *reached.iter().max().unwrap() };
        self.transact(|p| {
            for &id in &ends { p.trim_end(id, common, false)?; }
            p.clip(clip_id).cloned().ok_or(EditError::NoSuchClip)
        })
    }

    /// Removes clips with their links and groups. With `ripple`, each stretch they leave empty on all of their
    /// tracks is closed; a stretch where a clip stays on one of those tracks is left as a gap.
    pub fn remove_clips(&mut self, clip_ids: &[Id], ripple: bool) -> EditResult<()> {
        for &id in clip_ids { self.located(id)?; }
        let ids = self.selection_closure(clip_ids);
        if ids.is_empty() { return Err(EditError::NoSuchClip); }
        let at = self.unlocked_clips(&ids)?;
        let ranges: Vec<TimeRange> = at.iter().map(|a| self.tracks[a.0].clips[a.1].range()).collect();
        let ts: BTreeSet<usize> = at.iter().map(|a| a.0).collect();
        self.transact(|p| {
            let gone: HashSet<Id> = ids.iter().copied().collect();
            for &t in &ts { p.tracks[t].clips.retain(|c| !gone.contains(&c.id)); }
            if !ripple { return Ok(()); }
            for gap in Project::union(&ranges).into_iter().rev() {
                if ts.iter().any(|&t| p.tracks[t].clips.iter().any(|c| c.range().overlaps(&gap))) { continue; }
                // A linked clip in the way on another track leaves this gap as it is.
                let mut copy = p.clone();
                if copy.ripple_shift(&ts, gap.end(), -gap.duration).is_ok() { *p = copy; }
            }
            Ok(())
        })
    }

    /// Closes every gap on a track (before its first clip too), as Premiere's Close Gap: what follows each gap moves
    /// back to the clip before it, and the clips linked to them on other tracks move along. A gap whose closing
    /// would push a linked clip into another one is left as it is. Gives how many gaps were closed.
    pub fn close_gaps(&mut self, track_id: Id) -> EditResult<usize> {
        let t = self.track_index(track_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let mut gaps = vec![];
        let mut end = Time::ZERO;
        for c in &self.tracks[t].clips {
            if c.start > end { gaps.push(TimeRange::new(end, c.start - end)); }
            end = end.max(c.end());
        }
        let seed: BTreeSet<usize> = [t].into_iter().collect();
        self.transact(|p| {
            let mut closed = 0;
            for gap in gaps.into_iter().rev() {
                let mut copy = p.clone();
                if copy.ripple_shift(&seed, gap.end(), -gap.duration).is_ok() { *p = copy; closed += 1; }
            }
            Ok(closed)
        })
    }

    /// Ranges joined where they overlap or touch, in time order.
    pub fn union(ranges: &[TimeRange]) -> Vec<TimeRange> {
        let mut sorted: Vec<TimeRange> = ranges.iter().copied().filter(|r| r.duration > Time::ZERO).collect();
        sorted.sort_by_key(|r| r.start);
        let mut out: Vec<TimeRange> = vec![];
        for r in sorted {
            if let Some(last) = out.last_mut().filter(|l| r.start <= l.end()) {
                let end = last.end().max(r.end());
                last.duration = end - last.start;
            } else {
                out.push(r);
            }
        }
        out
    }
}

#[cfg(test)]
mod gap_tests {
    use crate::edits::{EditError, PlaceMode};
    use crate::model::*;
    use crate::time::Time;

    #[test]
    fn close_gaps_pulls_clips_together_with_their_sound() {
        let s = Time::seconds;
        let mut p = Project::new("t");
        let video = MediaItem { has_audio: true, ..MediaItem::new("v", MediaKind::Video, "v.mp4", s(2.0)) };
        p.media.push(video.clone());
        let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
        // Clips at 1 s, 4 s and 8 s, each with its sound linked on A1.
        for at in [1.0, 4.0, 8.0] { p.insert(video.id, v1, s(at), PlaceMode::Overwrite, true).unwrap(); }
        assert_eq!(p.close_gaps(v1), Ok(3));
        let starts: Vec<Time> = p.tracks[0].clips.iter().map(|c| c.start).collect();
        assert_eq!(starts, vec![s(0.0), s(2.0), s(4.0)]);
        let sound: Vec<Time> = p.tracks[1].clips.iter().map(|c| c.start).collect();
        assert_eq!(sound, starts);
        assert!(p.problems().is_empty());
        // Nothing left to close.
        assert_eq!(p.close_gaps(v1), Ok(0));
        // A clip on A1 alone, in the way of a linked sound moving back: that gap stays.
        let mut q = Project::new("q");
        q.media.push(video.clone());
        let music = MediaItem::new("m", MediaKind::Audio, "m.wav", s(1.0));
        q.media.push(music.clone());
        let (v1, a1q) = (q.tracks[0].id, q.tracks[1].id);
        q.insert(video.id, v1, s(3.0), PlaceMode::Overwrite, true).unwrap();
        q.insert(music.id, a1q, s(1.0), PlaceMode::Overwrite, false).unwrap();
        assert_eq!(q.close_gaps(v1), Ok(0));
        assert_eq!(q.tracks[0].clips[0].start, s(3.0));
        // Locked: refused.
        q.tracks[0].locked = true;
        assert_eq!(q.close_gaps(v1), Err(EditError::TrackLocked));
        let _ = a1;
    }
}
