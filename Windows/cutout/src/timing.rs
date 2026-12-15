//! Which saved matte frame belongs to a moment of a clip.
//!
//! Matte frames are kept in the media's own time, at the presentation times the decoder gives its frames. A clip
//! turns timeline time into media time (`Clip::source_time`), so trimming, splitting, moving and speed changes need
//! nothing from the matte: the same media moment always finds the same matte frame.
//!
//! The rule is the decoder's: the frame shown at media time `t` is the last one starting at or before `t`, as long
//! as `t` is before its end. Played *backwards*, a clip's first moment is the end of its media range, which belongs
//! to the frame *before* it: so reversed playback takes the last frame starting strictly before `t`.

use crate::dmat::{FrameEntry, FrameFlags};
use editor_core::{Clip, Time};

/// Media time rounding (speed changes round to whole flicks) may land a hair before a frame's start; this much is
/// taken as on it. Far below a frame at any rate (a frame at 240 fps is 2 940 000 flicks).
pub const TOLERANCE: Time = Time(1000);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction { Forward, Reversed }

/// The matte frame shown at media time `t`, or nil where none was saved.
pub fn frame_at(entries: &[FrameEntry], t: Time, direction: Direction) -> Option<usize> {
    let probe = match direction { Direction::Forward => t + TOLERANCE, Direction::Reversed => t - TOLERANCE };
    // The first frame starting after the probe (strictly after, for reversed: at or after).
    let after = entries.partition_point(|e| match direction {
        Direction::Forward => e.time <= probe,
        Direction::Reversed => e.time < probe,
    });
    let index = after.checked_sub(1)?;
    let e = &entries[index];
    let inside = match direction {
        Direction::Forward => t < e.time + e.duration,
        Direction::Reversed => probe <= e.time + e.duration,
    };
    inside.then_some(index)
}

/// A clip's media time at a timeline time, and which way it plays there. Speed ramps and freeze frames
/// (`speedRamp`, `freeze`) aren't in the Windows core yet; `reversed` is read from the saved clip.
pub fn clip_source(clip: &Clip, timeline: Time) -> (Time, Direction) {
    let reversed = clip.extra.get("reversed").and_then(|v| v.as_bool()).unwrap_or(false);
    if reversed {
        // As Core/Sources/EditorCore/TimeRemap.swift at a constant speed: the latest moment first.
        let offset = (timeline - clip.start).scaled(clip.speed);
        (clip.source_start + clip.source_duration() - offset, Direction::Reversed)
    } else {
        (clip.source_time(timeline), Direction::Forward)
    }
}

/// The parts of `[start, end)` of media time with no saved frame (or a frame marked lost), merged: what a clip
/// would show without a cutout. Empty when everything is covered.
pub fn gaps(entries: &[FrameEntry], start: Time, end: Time) -> Vec<(Time, Time)> {
    let mut out: Vec<(Time, Time)> = Vec::new();
    let push = |a: Time, b: Time, out: &mut Vec<(Time, Time)>| {
        if b <= a { return; }
        match out.last_mut() {
            Some(last) if last.1 >= a => last.1 = last.1.max(b),
            _ => out.push((a, b)),
        }
    };
    let mut at = start;
    for e in entries {
        let (a, b) = (e.time, e.time + e.duration);
        if b <= at { continue; }
        if a >= end { break; }
        if a > at + TOLERANCE { push(at, a.min(end), &mut out); }
        if e.flags.has(FrameFlags::LOST) { push(a.max(at), b.min(end), &mut out); }
        at = at.max(b);
        if at >= end { break; }
    }
    if at < end { push(at, end, &mut out); }
    out
}

/// The frames worth a look: unsure, lost, or at a scene change.
pub fn needs_review(entries: &[FrameEntry]) -> Vec<usize> {
    entries.iter().enumerate()
        .filter(|(_, e)| e.flags.0 & (FrameFlags::UNCERTAIN | FrameFlags::LOST | FrameFlags::SCENE_CUT) != 0)
        .map(|(i, _)| i)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entries(times: &[i64], duration: i64) -> Vec<FrameEntry> {
        times.iter().map(|&t| FrameEntry { time: Time(t), duration: Time(duration), flags: FrameFlags::default(), confidence: 255 }).collect()
    }

    const F: i64 = 23_543_520; // one frame at 30000/1001

    #[test]
    fn forward_and_reversed_rules() {
        let e = entries(&[0, F, 2 * F], F);
        assert_eq!(frame_at(&e, Time(0), Direction::Forward), Some(0));
        assert_eq!(frame_at(&e, Time(F - 2000), Direction::Forward), Some(0));
        assert_eq!(frame_at(&e, Time(F), Direction::Forward), Some(1));
        assert_eq!(frame_at(&e, Time(F - 500), Direction::Forward), Some(1)); // within the rounding allowance
        assert_eq!(frame_at(&e, Time(3 * F), Direction::Forward), None);
        assert_eq!(frame_at(&e, Time(-5000), Direction::Forward), None);
        // Backwards, the end of the range shows the last frame, and a frame's start belongs to the one before.
        assert_eq!(frame_at(&e, Time(3 * F), Direction::Reversed), Some(2));
        assert_eq!(frame_at(&e, Time(F), Direction::Reversed), Some(0));
        assert_eq!(frame_at(&e, Time(F + 500), Direction::Reversed), Some(0));
        assert_eq!(frame_at(&e, Time(F + 2000), Direction::Reversed), Some(1));
        assert_eq!(frame_at(&e, Time(0), Direction::Reversed), None);
    }

    #[test]
    fn gaps_include_lost_frames() {
        let t = |n: i64| Time(n * F);
        let mut e = entries(&[0, F, 3 * F], F);
        assert_eq!(gaps(&e, t(0), t(4)), vec![(t(2), t(3))]);
        assert_eq!(gaps(&e, Time(F / 2), Time(3 * F / 2)), vec![]);
        assert_eq!(gaps(&e, t(-1), t(5)), vec![(t(-1), t(0)), (t(2), t(3)), (t(4), t(5))]);
        e[1].flags = FrameFlags(FrameFlags::LOST);
        assert_eq!(gaps(&e, t(0), t(4)), vec![(t(1), t(3))]);
        assert_eq!(needs_review(&e), vec![1]);
        assert_eq!(gaps(&[], t(0), t(1)), vec![(t(0), t(1))]);
    }
}
