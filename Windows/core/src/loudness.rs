//! A clip's loudness over time, as in Core/Sources/EditorCore/Loudness.swift: points joined by straight lines (what
//! an audio mix's volume ramps play), from its volume and volume keyframes, times its fade or transition in and out.

use crate::easing::Easing;
use crate::keyframes::ClipProperty;
use crate::model::Clip;
use crate::time::{Time, TimeRange};
use std::collections::BTreeSet;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LoudnessPoint { pub time: Time, pub gain: f64 }

impl Clip {
    /// The fewest points a curved volume stretch is followed with.
    const CURVE_POINTS: i64 = 32;

    /// From the start of `rise` (or the clip's start) to the end of `fall` (or the clip's end). `rise` and `fall`
    /// are the transition windows into and out of the clip, when it has them; otherwise its fades are used. Eased
    /// keyframes are followed with a point every `step`, closer on short stretches (at least 32 per stretch, at most
    /// every 5 ms).
    pub fn loudness(&self, transition_in: Option<TimeRange>, transition_out: Option<TimeRange>, step: Time) -> Vec<LoudnessPoint> {
        let finest_step = Time::seconds(0.005);
        let mut rise = transition_in.or((self.fade_in > Time::ZERO).then(|| TimeRange::new(self.start, self.fade_in)));
        let mut fall = transition_out.or((self.fade_out > Time::ZERO).then(|| TimeRange::new(self.end() - self.fade_out, self.fade_out)));
        // A fall that starts before the rise is over starts where it ends.
        if let (Some(r), Some(f)) = (rise, fall) {
            if f.start < r.end() {
                fall = (f.end() > r.end()).then(|| TimeRange::new(r.end(), f.end() - r.end()));
                if r.duration <= Time::ZERO { rise = None; }
            }
        }
        let first = rise.map_or(self.start, |r| r.start);
        let last = fall.map_or(self.end(), |f| f.end());
        if last <= first { return vec![]; }

        let shape = |t: Time| -> f64 {
            let mut g = 1.0;
            if let Some(r) = rise.filter(|r| r.duration > Time::ZERO && t < r.end()) {
                g *= ((t - r.start).0 as f64 / r.duration.0 as f64).clamp(0.0, 1.0);
            }
            if let Some(f) = fall.filter(|f| f.duration > Time::ZERO && t > f.start) {
                g *= ((f.end() - t).0 as f64 / f.duration.0 as f64).clamp(0.0, 1.0);
            }
            g
        };

        let mut times: BTreeSet<Time> = [first, last].into_iter().collect();
        for r in [rise, fall].into_iter().flatten() { times.insert(r.start); times.insert(r.end()); }
        let keys = self.keys_of(ClipProperty::Volume);
        for (i, k) in keys.iter().enumerate() {
            let at = self.timeline_time_at_source(k.time);
            times.insert(at);
            // Between an eased keyframe and the next one the curve isn't straight: follow it closely. A hold jumps
            // at the next keyframe: a point just before it keeps the jump short.
            let Some(next_key) = keys.get(i + 1) else { continue };
            let next = self.timeline_time_at_source(next_key.time);
            match k.easing {
                Easing::Linear => {}
                Easing::Hold => { times.insert(next - Time((step.0 / 10).max(1))); }
                Easing::EaseIn | Easing::EaseOut | Easing::EaseInOut | Easing::CubicBezier { .. } => {
                    let finest = step.0.min(finest_step.0);
                    // A reversed clip plays its keyframes backwards: the stretch runs from the later one.
                    let (low, high) = (at.min(next), at.max(next));
                    let every = Time(1.max(finest).max(step.0.min((high - low).0 / Self::CURVE_POINTS)));
                    let mut t = low + every;
                    while t < high { times.insert(t); t = t + every; }
                }
            }
        }
        times.into_iter().filter(|t| *t >= first && *t <= last)
            .map(|t| LoudnessPoint { time: t, gain: self.value_of(ClipProperty::Volume, t).max(0.0) * shape(t) }).collect()
    }
}
