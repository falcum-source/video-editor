//! How loud a clip is over the timeline, as `Clip.loudness` in Core/Sources/EditorCore/Loudness.swift: its volume
//! (or its volume keyframes), times its fade or transition in and out.

use super::keyframes::{Easing, Keyframe, KeyframeRead};
use editor_core::{Clip, Time, TimeRange};

/// The loudest a clip's volume goes (`ClipProperty.volume.range`).
pub const MAX_VOLUME: f64 = 4.0;

/// A clip's volume keyframes as points on the timeline joined by straight lines, as the iPad's mix plays them:
/// a point at every keyframe; along an eased stretch one every 50 ms, closer on short stretches (at least 32 per
/// stretch, never closer than 5 ms); before a hold's jump, one just before it.
#[derive(Clone, Debug, PartialEq)]
pub struct VolumeCurve {
    /// Timeline times, in order, with the gain there (0…4).
    points: Vec<(Time, f64)>,
}

const CURVE_POINTS: i64 = 32;
const STEP_SECONDS: f64 = 0.05;
const FINEST_SECONDS: f64 = 0.005;

impl VolumeCurve {
    /// None when the clip's volume has no keyframes.
    pub fn of(clip: &Clip) -> Option<VolumeCurve> {
        let keys = Keyframe::list_from_json(clip.keyframes.get("volume"));
        if keys.is_empty() { return None; }
        let step = Time::seconds(STEP_SECONDS);
        let finest = Time(step.0.min(Time::seconds(FINEST_SECONDS).0));
        let mut times = vec![clip.start, clip.end()];
        for (i, k) in keys.iter().enumerate() {
            let at = timeline_time_at_source(clip, k.time);
            times.push(at);
            let Some(next) = keys.get(i + 1) else { continue };
            let next = timeline_time_at_source(clip, next.time);
            match k.easing {
                Easing::Linear => {}
                Easing::Hold => times.push(next - Time((step.0 / 10).max(1))),
                _ => {
                    // A reversed clip plays its keyframes backwards: the stretch runs from the later one.
                    let (low, high) = (at.min(next), at.max(next));
                    let every = Time(1.max(finest.0).max(step.0.min((high - low).0 / CURVE_POINTS)));
                    let mut t = low + every;
                    while t < high {
                        times.push(t);
                        t += every;
                    }
                }
            }
        }
        times.sort();
        times.dedup();
        let points = times
            .into_iter()
            .map(|t| {
                let v = Keyframe::value(&keys, clip.source_time(t), clip.volume);
                (t, if v.is_finite() { v.clamp(0.0, MAX_VOLUME) } else { 0.0 })
            })
            .collect();
        Some(VolumeCurve { points })
    }

    /// The volume at a timeline time: in straight lines between the points, the end points' outside them.
    pub fn at(&self, t: Time) -> f64 {
        let i = self.points.partition_point(|p| p.0 <= t);
        if i == 0 { return self.points.first().map_or(0.0, |p| p.1); }
        if i == self.points.len() { return self.points[i - 1].1; }
        let ((t0, v0), (t1, v1)) = (self.points[i - 1], self.points[i]);
        let f = (t - t0).0 as f64 / (t1 - t0).0.max(1) as f64;
        v0 + (v1 - v0) * f
    }

    /// The loudest it gets (0 means it is silent throughout).
    pub fn loudest(&self) -> f64 { self.points.iter().fold(0.0, |m, p| m.max(p.1)) }
}

/// The timeline time at which a clip plays a moment of its media: the inverse of `Clip::source_time`. Straight
/// arithmetic for a steady speed; found by halving for a speed ramp or a reversed clip, whose source time still only
/// ever goes one way. Kept inside the clip.
pub fn timeline_time_at_source(clip: &Clip, source: Time) -> Time {
    if clip.speed_ramp.is_none() && !clip.reversed && !clip.freeze {
        let speed = if clip.speed.is_finite() && clip.speed > 0.0 { clip.speed } else { 1.0 };
        return clip.start + (source - clip.source_start).scaled(1.0 / speed);
    }
    let (mut low, mut high) = (clip.start, clip.end());
    let rising = clip.source_time(high) >= clip.source_time(low);
    while high.0 - low.0 > 1 {
        let mid = Time(low.0 + (high.0 - low.0) / 2);
        if (clip.source_time(mid) < source) == rising { low = mid } else { high = mid }
    }
    low
}

/// How loud a clip is at every moment it sounds: its volume or volume keyframes, faded in and out, or crossfaded
/// under its transitions (the same as export/plan.rs's `Envelope`, with the keyframes).
#[derive(Clone, Debug, PartialEq)]
pub struct Loudness {
    /// From the start of its transition in (or its start) to the end of its transition out (or its end).
    pub first: Time,
    pub last: Time,
    rise: Option<TimeRange>,
    fall: Option<TimeRange>,
    volume: f64,
    curve: Option<VolumeCurve>,
}

impl Loudness {
    /// `transition_in` and `transition_out` are the windows of the transitions into and out of the clip, when it
    /// has them; otherwise its fades are used. None when it is never heard.
    pub fn new(clip: &Clip, transition_in: Option<TimeRange>, transition_out: Option<TimeRange>) -> Option<Loudness> {
        let mut rise = transition_in.or((clip.fade_in > Time::ZERO).then(|| TimeRange::new(clip.start, clip.fade_in)));
        let mut fall = transition_out
            .or((clip.fade_out > Time::ZERO).then(|| TimeRange::new(clip.end() - clip.fade_out, clip.fade_out)));
        // A fall that starts before the rise is over starts where it ends.
        if let (Some(r), Some(f)) = (rise, fall) {
            if f.start < r.end() {
                fall = (f.end() > r.end()).then(|| TimeRange::new(r.end(), f.end() - r.end()));
                if r.duration <= Time::ZERO { rise = None; }
            }
        }
        let first = rise.map(|r| r.start).unwrap_or(clip.start);
        let last = fall.map(|f| f.end()).unwrap_or(clip.end());
        let curve = VolumeCurve::of(clip);
        let silent = match &curve {
            Some(c) => c.loudest() <= 0.0,
            None => clip.volume.is_nan() || clip.volume <= 0.0,
        };
        if last <= first || silent { return None; }
        Some(Loudness { first, last, rise, fall, volume: clip.volume.clamp(0.0, MAX_VOLUME), curve })
    }

    /// Just the volume and fades (no keyframes, no transitions).
    pub fn plain(start: Time, duration: Time, volume: f64, fade_in: Time, fade_out: Time) -> Option<Loudness> {
        let mut clip = Clip::new(Default::default(), start, duration);
        clip.volume = if volume.is_finite() { volume } else { 1.0 };
        clip.fade_in = fade_in;
        clip.fade_out = fade_out;
        Loudness::new(&clip, None, None)
    }

    /// Fades and transitions alone, 0…1.
    pub fn shape(&self, t: Time) -> f64 {
        if t < self.first || t > self.last { return 0.0; }
        let mut g = 1.0;
        if let Some(r) = self.rise.filter(|r| r.duration > Time::ZERO && t < r.end()) {
            g *= ((t - r.start).0 as f64 / r.duration.0 as f64).clamp(0.0, 1.0);
        }
        if let Some(f) = self.fall.filter(|f| f.duration > Time::ZERO && t > f.start) {
            g *= ((f.end() - t).0 as f64 / f.duration.0 as f64).clamp(0.0, 1.0);
        }
        g
    }

    /// The volume alone (keyframes followed), 0…4.
    pub fn volume(&self, t: Time) -> f64 { self.curve.as_ref().map_or(self.volume, |c| c.at(t)) }

    pub fn gain(&self, t: Time) -> f64 {
        let s = self.shape(t);
        if s <= 0.0 { 0.0 } else { s * self.volume(t) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn clip(start: f64, len: f64) -> Clip { Clip::new(Default::default(), s(start), s(len)) }

    fn with_volume_keys(mut c: Clip, keys: serde_json::Value) -> Clip {
        c.keyframes["volume"] = keys;
        c
    }

    #[test]
    fn plain_volume_and_fades() {
        let mut c = clip(1.0, 2.0);
        c.volume = 2.0;
        c.fade_in = s(0.5);
        c.fade_out = s(1.0);
        let l = Loudness::new(&c, None, None).unwrap();
        assert_eq!(l.gain(s(0.9)), 0.0);
        assert_eq!(l.gain(s(1.0)), 0.0);
        assert!((l.gain(s(1.25)) - 1.0).abs() < 1e-9);
        assert!((l.gain(s(1.75)) - 2.0).abs() < 1e-9);
        assert!((l.gain(s(2.5)) - 1.0).abs() < 1e-9);
        assert_eq!(l.gain(s(3.0)), 0.0);
        c.volume = 9.0;
        assert_eq!(Loudness::new(&c, None, None).unwrap().volume(s(2.0)), 4.0);
        c.volume = 0.0;
        assert!(Loudness::new(&c, None, None).is_none());
        c.volume = f64::NAN;
        assert!(Loudness::new(&c, None, None).is_none());
        assert!(Loudness::new(&clip(1.0, 0.0), None, None).is_none(), "zero length");
    }

    #[test]
    fn transitions_reach_past_the_edges_and_fades_never_overlap() {
        let c = clip(2.0, 2.0);
        let l = Loudness::new(&c, Some(TimeRange::new(s(1.5), s(1.0))), Some(TimeRange::new(s(3.5), s(1.0)))).unwrap();
        assert_eq!((l.first, l.last), (s(1.5), s(4.5)));
        assert!((l.gain(s(2.0)) - 0.5).abs() < 1e-9);
        assert!((l.gain(s(4.0)) - 0.5).abs() < 1e-9);
        // A fade out that starts before the fade in ends starts where it ends.
        let mut c = clip(0.0, 1.0);
        c.fade_in = s(0.75);
        c.fade_out = s(0.5);
        let l = Loudness::new(&c, None, None).unwrap();
        assert!((l.gain(s(0.75)) - 1.0).abs() < 1e-9);
        assert!((l.gain(s(0.875)) - 0.5).abs() < 1e-9);
    }

    #[test]
    fn volume_keyframes_with_easing() {
        // Source time = timeline time - 10 s + 1 s (source start 1 s).
        let mut c = clip(10.0, 4.0);
        c.source_start = s(1.0);
        let c = with_volume_keys(c, json!([
            {"time": s(1.0).0, "value": 0.0, "easing": "linear"},
            {"time": s(2.0).0, "value": 2.0, "easing": "hold"},
            {"time": s(3.0).0, "value": 1.0, "easing": "easeInOut"},
            {"time": s(4.0).0, "value": 9.0}
        ]));
        let l = Loudness::new(&c, None, None).unwrap();
        assert_eq!(l.gain(s(10.0)), 0.0);
        assert!((l.gain(s(10.5)) - 1.0).abs() < 1e-9);
        assert!((l.gain(s(11.5)) - 2.0).abs() < 1e-9, "held");
        // Just before the hold's jump it is still held; the jump takes 5 ms.
        assert!((l.gain(s(11.995)) - 2.0).abs() < 1e-9);
        assert!((l.gain(s(12.0)) - 1.0).abs() < 1e-9);
        // Smoothstep from 1 to 9, followed closely, then kept inside 0…4 (as the iPad clamps after easing).
        let u: f64 = 0.3;
        let expected = (1.0 + 8.0 * u * u * (3.0 - 2.0 * u)).min(4.0);
        assert!((l.gain(s(12.3)) - expected).abs() < 0.01, "{} {expected}", l.gain(s(12.3)));
        assert_eq!(l.gain(s(13.5)), 4.0);
        // Static volume 0 but keyframes heard: still heard (as on the iPad).
        let mut quiet = with_volume_keys(clip(0.0, 1.0), json!([{"time": 0, "value": 0.5}]));
        quiet.volume = 0.0;
        assert!((Loudness::new(&quiet, None, None).unwrap().gain(s(0.5)) - 0.5).abs() < 1e-9);
        // All keyframes at 0: never heard.
        let silent = with_volume_keys(clip(0.0, 1.0), json!([{"time": 0, "value": 0.0}]));
        assert!(Loudness::new(&silent, None, None).is_none());
    }

    #[test]
    fn speed_and_inverse_time() {
        let mut c = clip(10.0, 4.0);
        c.source_start = s(2.0);
        c.speed = 2.0;
        assert_eq!(timeline_time_at_source(&c, s(4.0)), s(11.0));
        let c = with_volume_keys(c, json!([{"time": s(2.0).0, "value": 0.0}, {"time": s(10.0).0, "value": 4.0}]));
        let l = Loudness::new(&c, None, None).unwrap();
        assert!((l.gain(s(12.0)) - 2.0).abs() < 1e-9);
        // Reversed: found by halving, to within a flick.
        let mut r = clip(0.0, 4.0);
        r.reversed = true;
        let t = timeline_time_at_source(&r, r.source_time(s(1.0)));
        assert!((t.0 - s(1.0).0).abs() <= 2, "{t:?}");
    }

    #[test]
    fn plain_helper() {
        let l = Loudness::plain(s(0.0), s(2.0), 0.5, s(1.0), Time::ZERO).unwrap();
        assert!((l.gain(s(0.5)) - 0.25).abs() < 1e-9);
        assert!(Loudness::plain(s(0.0), s(2.0), 0.0, Time::ZERO, Time::ZERO).is_none());
    }
}
