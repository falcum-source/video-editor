//! Pro trim tools, as in Core/Sources/EditorCore/TrimTools.swift: roll, slip, slide and ripple trims, and the edit
//! points the playhead jumps between. Like every edit they act on whole link groups, refuse clips on locked tracks,
//! keep clips inside their media and land on frames.
//!
//! Each tool is asked for a change of so many frames. When the whole change can't be done it does as much of it as
//! there is room for (a drag stops at the limit); when not even one frame can be done it fails with `NoRoom` and
//! nothing changes.

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use std::collections::BTreeSet;

/// Which way to look for the next edit point.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EditDirection { Next, Previous }

impl Project {
    // MARK: Helpers

    /// The tracks are sound after a trim: in order, not overlapping, every clip at least a frame long and inside
    /// its media.
    fn trimmed_tracks_are_sound(&self, ts: &BTreeSet<usize>) -> bool {
        let slack = Time(128);
        for &t in ts.iter().filter(|&&t| t < self.tracks.len()) {
            let mut cursor = Time::ZERO;
            for clip in &self.tracks[t].clips {
                if clip.start < cursor || clip.duration < self.frame() || clip.source_start < Time::ZERO { return false; }
                if let Some(length) = self.source_length(clip) {
                    if clip.source_start + clip.source_duration() > length + slack { return false; }
                }
                cursor = clip.end();
            }
        }
        true
    }

    /// Whole frames from one time on the grid to another.
    fn frames_between(&self, from: Time, to: Time) -> i64 { ((to - from).0 as f64 / self.frame().0 as f64).round() as i64 }

    /// A clip with its left edge moved by `delta` (later when positive), its right edge staying: its media start
    /// moves along. Moving past the start of the media leaves a negative source start, which the check refuses.
    fn head_trimmed(&self, clip: &Clip, delta: Time) -> Clip {
        let mut clip = clip.clone();
        if self.source_length(&clip).is_some() { clip.source_start = slipped(clip.source_start, delta.scaled(clip.speed)); }
        clip.start += delta;
        clip.duration -= delta;
        if clip.duration > Time::ZERO { self.clamp_fades(&mut clip); }
        clip
    }

    /// Does `apply` for `asked` frames, or for as many frames toward it as can be done. `apply` changes a copy of
    /// the project for a time and gives the tracks to check. `NoRoom` when not even one frame can be done, or the
    /// edit's own error (a locked track…).
    fn trim_by_frames(&mut self, asked: i64, apply: impl Fn(&mut Project, Time) -> EditResult<BTreeSet<usize>>) -> EditResult<()> {
        if asked == 0 { return Ok(()); }
        let frame = self.frame();
        let attempt = |base: &Project, k: i64| -> EditResult<Project> {
            let mut copy = base.clone();
            let ts = apply(&mut copy, Time(k * frame.0))?;
            if copy.trimmed_tracks_are_sound(&ts) { Ok(copy) } else { Err(EditError::NoRoom) }
        };
        if let Ok(done) = attempt(self, asked) { *self = done; return Ok(()); }
        let sign = if asked > 0 { 1 } else { -1 };
        let mut best = attempt(self, sign)?;
        // Between `low` frames (they work) and `high` (they don't).
        let (mut low, mut high) = (1, asked.abs());
        while high - low > 1 {
            let mid = low + (high - low) / 2;
            match attempt(self, mid * sign) {
                Ok(done) => { low = mid; best = done; }
                Err(_) => high = mid,
            }
        }
        *self = best;
        Ok(())
    }

    fn all_tracks(&self) -> BTreeSet<usize> { (0..self.tracks.len()).collect() }

    // MARK: Roll

    /// Moves the cut between a clip and the clip that touches it on its right to a time. The clip's group gets
    /// longer or shorter at its end, the right clip's group at its start; nothing else moves. `NoEditPoint` when no
    /// clip touches it on the right. Gives the two clips as they are after.
    pub fn roll(&mut self, left_id: Id, time: Time) -> EditResult<(Clip, Clip)> {
        let (t, c) = self.located(left_id)?;
        let clips = &self.tracks[t].clips;
        if c + 1 >= clips.len() || clips[c + 1].start != clips[c].end() { return Err(EditError::NoEditPoint); }
        let right_id = clips[c + 1].id;
        let cut = clips[c].end();
        self.unlocked_group(left_id)?;
        self.unlocked_group(right_id)?;
        let asked = self.frames_between(cut, self.settings.frame_rate.snap(time));
        self.trim_by_frames(asked, |p, delta| {
            let (lefts, rights) = (p.unlocked_group(left_id)?, p.unlocked_group(right_id)?);
            for &(gt, gc) in &lefts {
                let mut clip = p.tracks[gt].clips[gc].clone();
                clip.duration += delta;
                if clip.duration > Time::ZERO { p.clamp_fades(&mut clip); }
                p.tracks[gt].clips[gc] = clip;
            }
            for &(gt, gc) in &rights { p.tracks[gt].clips[gc] = p.head_trimmed(&p.tracks[gt].clips[gc], delta); }
            Ok(lefts.iter().chain(&rights).map(|g| g.0).collect())
        })?;
        let left = self.clip(left_id).ok_or(EditError::NoSuchClip)?.clone();
        let right = self.clip(right_id).ok_or(EditError::NoSuchClip)?.clone();
        Ok((left, right))
    }

    // MARK: Slip

    /// Plays an earlier (negative) or later part of the media in the same place and length: the media moves under
    /// the clip by `offset` of timeline time. Its linked clips slip with it. `NoRoom` at the ends of the media, and
    /// for a picture or title.
    pub fn slip(&mut self, clip_id: Id, offset: Time) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        if !group.iter().any(|&(t, c)| self.source_length(&self.tracks[t].clips[c]).is_some()) { return Err(EditError::NoRoom); }
        let asked = self.frames_between(Time::ZERO, self.settings.frame_rate.snap(offset));
        self.trim_by_frames(asked, |p, delta| {
            let group = p.unlocked_group(clip_id)?;
            for &(t, c) in &group {
                if p.source_length(&p.tracks[t].clips[c]).is_none() { continue; }
                let clip = &mut p.tracks[t].clips[c];
                clip.source_start = slipped(clip.source_start, delta.scaled(clip.speed));
            }
            Ok(group.iter().map(|g| g.0).collect())
        })?;
        Ok(self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone())
    }

    /// Slips a clip so it starts at this time of its media (to the nearest whole frame of slip).
    pub fn slip_to_source_start(&mut self, clip_id: Id, source_start: Time) -> EditResult<Clip> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?;
        let offset = (source_start - clip.source_start).scaled(1.0 / clip.speed);
        self.slip(clip_id, offset)
    }

    // MARK: Slide

    /// Moves a clip (and its group) by `offset` between its neighbours: a clip that touches it on the left gets
    /// longer or shorter at its end, one that touches it on the right at its start (with their groups). Where
    /// nothing touches it, it moves into the free space there. `NoRoom` when it can't move that way at all.
    pub fn slide(&mut self, clip_id: Id, offset: Time) -> EditResult<Clip> {
        let group = self.unlocked_group(clip_id)?;
        let moving: BTreeSet<Id> = group.iter().map(|&(t, c)| self.tracks[t].clips[c].id).collect();
        let (mut lefts, mut rights) = (BTreeSet::new(), BTreeSet::new());
        for &(t, c) in &group {
            let clips = &self.tracks[t].clips;
            if c > 0 && clips[c - 1].end() == clips[c].start {
                for (nt, nc) in self.unlocked_group(clips[c - 1].id)? { lefts.insert(self.tracks[nt].clips[nc].id); }
            }
            if c + 1 < clips.len() && clips[c + 1].start == clips[c].end() {
                for (nt, nc) in self.unlocked_group(clips[c + 1].id)? { rights.insert(self.tracks[nt].clips[nc].id); }
            }
        }
        let asked = self.frames_between(Time::ZERO, self.settings.frame_rate.snap(offset));
        self.trim_by_frames(asked, |p, delta| {
            let mut ts = BTreeSet::new();
            for &id in moving.iter().chain(&lefts).chain(&rights).collect::<BTreeSet<_>>() {
                let (t, c) = p.located(id)?;
                ts.insert(t);
                let mut clip = p.tracks[t].clips[c].clone();
                if moving.contains(&id) {
                    clip.start += delta;
                } else if lefts.contains(&id) {
                    clip.duration += delta;
                    if clip.duration > Time::ZERO { p.clamp_fades(&mut clip); }
                } else {
                    clip = p.head_trimmed(&clip, delta);
                }
                p.tracks[t].clips[c] = clip;
            }
            Ok(ts)
        })?;
        Ok(self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone())
    }

    /// Slides a clip so it starts at this time.
    pub fn slide_to_start(&mut self, clip_id: Id, start: Time) -> EditResult<Clip> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?;
        let offset = self.settings.frame_rate.snap(start) - clip.start;
        self.slide(clip_id, offset)
    }

    // MARK: Ripple trims

    /// Drags a clip's left edge to a time with a ripple: the clip stays where it starts and loses (or gains) that
    /// much of the start of its media, and everything after it on its tracks (and the tracks of linked clips there)
    /// moves by the same. `NoRoom` at the start of the media or the clip's one-frame minimum.
    pub fn ripple_trim_start(&mut self, clip_id: Id, time: Time) -> EditResult<Clip> {
        let (t, c) = self.located(clip_id)?;
        let start = self.tracks[t].clips[c].start;
        self.unlocked_group(clip_id)?;
        let asked = self.frames_between(start, self.settings.frame_rate.snap(time));
        self.trim_by_frames(asked, |p, delta| {
            let group = p.unlocked_group(clip_id)?;
            let old_end = p.tracks[group[0].0].clips[group[0].1].end();
            for &(gt, gc) in &group {
                let mut clip = p.head_trimmed(&p.tracks[gt].clips[gc], delta);
                clip.start -= delta;
                p.tracks[gt].clips[gc] = clip;
            }
            p.ripple_shift(&group.iter().map(|g| g.0).collect(), old_end, Time::ZERO - delta)?;
            Ok(p.all_tracks())
        })?;
        Ok(self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone())
    }

    /// Drags a clip's right edge to a time with a ripple (`trim_end` with ripple), but refuses with `NoRoom` when
    /// the edge can't move that way at all.
    pub fn ripple_trim_end(&mut self, clip_id: Id, time: Time) -> EditResult<Clip> {
        let (t, c) = self.located(clip_id)?;
        let end = self.tracks[t].clips[c].end();
        self.unlocked_group(clip_id)?;
        let asked = self.frames_between(end, self.settings.frame_rate.snap(time));
        self.trim_by_frames(asked, |p, delta| {
            let clip = p.trim_end(clip_id, end + delta, true)?;
            if clip.end() != end + delta { return Err(EditError::NoRoom); }
            Ok(p.all_tracks())
        })?;
        Ok(self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone())
    }

    // MARK: Edit points

    /// Every place a clip starts or ends, on any track, and the start of the timeline: sorted, each once.
    pub fn edit_points(&self) -> Vec<Time> {
        let mut points: BTreeSet<Time> = [Time::ZERO].into_iter().collect();
        for clip in self.tracks.iter().flat_map(|t| &t.clips) {
            points.insert(clip.start);
            points.insert(clip.end());
        }
        points.into_iter().collect()
    }

    /// The next edit point after a time, or the last one before it (for jumping the playhead between cuts).
    pub fn edit_point(&self, direction: EditDirection, time: Time) -> Option<Time> {
        let points = self.edit_points();
        match direction {
            EditDirection::Next => points.into_iter().find(|&p| p > time),
            EditDirection::Previous => points.into_iter().rev().find(|&p| p < time),
        }
    }
}

/// A media start moved by `by`: a sliver past the start of the media (rounding to whole flicks) counts as the start.
fn slipped(source_start: Time, by: Time) -> Time {
    let raw = source_start + by;
    if raw >= Time(-64) { raw.max(Time::ZERO) } else { raw }
}
