//! Followed boxes, as in Core/Sources/EditorCore/Tracking.swift: the app follows a box through a clip's frames and
//! hands the boxes over as a `TrackedPath` in the clip's media time; here they become keyframes (`KeyframeReducer`).
//! Used by auto reframe (reframe.rs) and by the app's tracking (Windows/app/src/analysis/tracking.rs).
//!
//! Boxes are in the clip's OWN picture, like masks: centre from the picture's centre in picture widths and heights
//! (y down), size in picture widths and heights.

use crate::easing::Easing;
use crate::keyframes::Keyframe;
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// How far (in frame widths or heights) keyframes made from a followed path may stray from it.
pub const TRACK_TOLERANCE: f64 = 0.0008;

#[derive(Clone, Copy, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PictureBox {
    pub center_x: f64,
    pub center_y: f64,
    pub width: f64,
    pub height: f64,
}

impl PictureBox {
    pub fn new(center_x: f64, center_y: f64, width: f64, height: f64) -> PictureBox { PictureBox { center_x, center_y, width, height } }

    /// From a rectangle 0…1 of the picture from its lower-left corner, y up (as Vision gives them).
    pub fn from_lower_left(x: f64, y: f64, width: f64, height: f64) -> PictureBox {
        PictureBox::new(x + width / 2.0 - 0.5, 0.5 - (y + height / 2.0), width, height)
    }

    /// 0…1 of the picture from its lower-left corner, y up: x, y, width, height.
    pub fn lower_left(&self) -> (f64, f64, f64, f64) {
        (self.center_x + 0.5 - self.width / 2.0, 0.5 - self.center_y - self.height / 2.0, self.width, self.height)
    }

    /// The box made `factor` times as wide and high about its centre.
    pub fn grown(&self, factor: f64) -> PictureBox { PictureBox::new(self.center_x, self.center_y, self.width * factor, self.height * factor) }

    /// How much two boxes overlap: their shared area over their joint area, 0…1.
    pub fn overlap(&self, other: &PictureBox) -> f64 {
        let (a, b) = (self.lower_left(), other.lower_left());
        let w = (a.0 + a.2).min(b.0 + b.2) - a.0.max(b.0);
        let h = (a.1 + a.3).min(b.1 + b.3) - a.1.max(b.1);
        if w <= 0.0 || h <= 0.0 { return 0.0; }
        let shared = w * h;
        let joint = a.2 * a.3 + b.2 * b.3 - shared;
        if joint > 0.0 { shared / joint } else { 0.0 }
    }

    pub fn interpolated(&self, other: &PictureBox, f: f64) -> PictureBox {
        PictureBox::new(self.center_x + (other.center_x - self.center_x) * f, self.center_y + (other.center_y - self.center_y) * f,
                        self.width + (other.width - self.width) * f, self.height + (other.height - self.height) * f)
    }

    pub fn is_finite(&self) -> bool { self.center_x.is_finite() && self.center_y.is_finite() && self.width.is_finite() && self.height.is_finite() }
}

/// Where the followed thing was at one frame. Written in files as {"time", "box", "confidence"} (a caption
/// speaker's `followPath`), as Tracking.swift writes it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct TrackSample {
    /// The clip's media time.
    pub time: Time,
    #[serde(rename = "box")]
    pub b: PictureBox,
    /// How sure the tracker was, 0…1.
    #[serde(default = "full_confidence")]
    pub confidence: f64,
}

fn full_confidence() -> f64 { 1.0 }

impl TrackSample {
    pub fn new(time: Time, b: PictureBox) -> TrackSample { TrackSample { time, b, confidence: 1.0 } }
}

/// A followed box over time, in a clip's media time: sorted, one sample per time. Written as {"samples": [...]};
/// read back as `new` makes one (sorted, one per time, boxes that aren't numbers dropped).
#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(from = "TrackedPathFile", into = "TrackedPathFile")]
pub struct TrackedPath {
    samples: Vec<TrackSample>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct TrackedPathFile {
    #[serde(default)]
    samples: Vec<TrackSample>,
}

impl From<TrackedPathFile> for TrackedPath {
    fn from(f: TrackedPathFile) -> TrackedPath { TrackedPath::new(f.samples) }
}

impl From<TrackedPath> for TrackedPathFile {
    fn from(p: TrackedPath) -> TrackedPathFile { TrackedPathFile { samples: p.samples } }
}

impl TrackedPath {
    /// Sorted by time; of samples at the same time the last given is kept; boxes that aren't numbers are dropped.
    pub fn new(samples: Vec<TrackSample>) -> TrackedPath {
        let mut by_time = std::collections::BTreeMap::new();
        for s in samples.into_iter().filter(|s| s.b.is_finite()) { by_time.insert(s.time, s); }
        TrackedPath { samples: by_time.into_values().collect() }
    }

    pub fn samples(&self) -> &[TrackSample] { &self.samples }
    pub fn is_empty(&self) -> bool { self.samples.is_empty() }
    /// The first and last sample's times.
    pub fn span(&self) -> Option<(Time, Time)> { Some((self.samples.first()?.time, self.samples.last()?.time)) }

    /// The box at a media time: between samples by straight lines, the first or last one's outside.
    pub fn box_at(&self, time: Time) -> Option<PictureBox> {
        let (first, last) = (self.samples.first()?, self.samples.last()?);
        if time <= first.time { return Some(first.b); }
        if time >= last.time { return Some(last.b); }
        let low = self.samples.partition_point(|s| s.time <= time) - 1;
        let (a, b) = (&self.samples[low], &self.samples[low + 1]);
        Some(a.b.interpolated(&b.b, (time - a.time).0 as f64 / (b.time - a.time).0.max(1) as f64))
    }

    /// This path and another one (a backward run and a forward one) as one; where both have a time, `other` wins.
    pub fn merged(&self, other: &TrackedPath) -> TrackedPath {
        TrackedPath::new(self.samples.iter().chain(&other.samples).copied().collect())
    }

    /// Every box changed (e.g. into the stabilised picture).
    pub fn mapped(&self, change: impl Fn(&TrackSample) -> PictureBox) -> TrackedPath {
        TrackedPath::new(self.samples.iter().map(|s| TrackSample { time: s.time, b: change(s), confidence: s.confidence }).collect())
    }

    /// Only the samples within a stretch of media time (both ends included).
    pub fn clipped(&self, from: Time, to: Time) -> TrackedPath {
        TrackedPath::new(self.samples.iter().filter(|s| s.time >= from && s.time <= to).copied().collect())
    }

    /// Jitter taken out: every number smoothed with a Gaussian `seconds` wide (one standard deviation).
    pub fn smoothed(&self, seconds: f64) -> TrackedPath {
        if self.samples.len() <= 2 || seconds <= 0.0 { return self.clone(); }
        let sigma = seconds / frame_seconds(&self.samples.iter().map(|s| s.time).collect::<Vec<_>>());
        let pick = |f: fn(&PictureBox) -> f64| smooth(&self.samples.iter().map(|s| f(&s.b)).collect::<Vec<_>>(), sigma);
        let (x, y, w, h) = (pick(|b| b.center_x), pick(|b| b.center_y), pick(|b| b.width), pick(|b| b.height));
        TrackedPath::new(self.samples.iter().enumerate().map(|(i, s)| TrackSample {
            time: s.time, b: PictureBox::new(x[i], y[i], w[i].max(0.0), h[i].max(0.0)), confidence: s.confidence,
        }).collect())
    }

    /// The usual gap between samples (1/30 s when unknown).
    pub fn sample_gap(&self) -> Time { Time::seconds(frame_seconds(&self.samples.iter().map(|s| s.time).collect::<Vec<_>>())) }
}

/// Values smoothed with a Gaussian of `sigma` samples (Swift's `Stabilizer.smooth`). The ends are mirrored through
/// the end value, so a steady pan stays exactly as it is up to the last frame.
pub fn smooth(values: &[f64], sigma: f64) -> Vec<f64> {
    let n = values.len();
    if sigma <= 0.01 || n <= 2 { return values.to_vec(); }
    let reach = ((3.0 * sigma).ceil() as usize).max(1);
    let weights: Vec<f64> = (0..=reach).map(|k| (-((k * k) as f64) / (2.0 * sigma * sigma)).exp()).collect();
    let at = |j: i64| -> f64 {
        let last = n as i64 - 1;
        if j < 0 { return 2.0 * values[0] - values[(-j).min(last) as usize]; }
        if j > last { return 2.0 * values[n - 1] - values[(2 * last - j).max(0) as usize]; }
        values[j as usize]
    };
    (0..n).map(|i| {
        let (mut sum, mut total) = (values[i] * weights[0], weights[0]);
        for (k, w) in weights.iter().enumerate().skip(1) {
            sum += (at(i as i64 - k as i64) + at(i as i64 + k as i64)) * w;
            total += 2.0 * w;
        }
        sum / total
    }).collect()
}

/// The usual length of a frame in seconds (the median gap), 1/30 when unknown (Swift's `Stabilizer.frameSeconds`).
pub fn frame_seconds(times: &[Time]) -> f64 {
    let mut gaps: Vec<f64> = times.windows(2).map(|w| (w[1] - w[0]).as_seconds()).filter(|g| *g > 0.0).collect();
    if gaps.is_empty() { return 1.0 / 30.0; }
    gaps.sort_by(|a, b| a.total_cmp(b));
    gaps[gaps.len() / 2]
}

/// Fewer keyframes.
pub struct KeyframeReducer;

impl KeyframeReducer {
    /// The fewest keyframes (straight lines between them) that stay within `tolerance` of every value: the
    /// Ramer–Douglas–Peucker way. Points must be in time order; the first and last are always kept.
    pub fn reduce(points: &[(Time, f64)], tolerance: f64) -> Vec<Keyframe> { Self::reduce_with(points, tolerance, Easing::Linear) }

    /// `reduce`, every keyframe with `easing`.
    pub fn reduce_with(points: &[(Time, f64)], tolerance: f64, easing: Easing) -> Vec<Keyframe> {
        if points.len() <= 2 { return points.iter().map(|p| Keyframe::new(p.0, p.1, easing)).collect(); }
        let mut keep = vec![false; points.len()];
        keep[0] = true;
        keep[points.len() - 1] = true;
        let mut stack = vec![(0usize, points.len() - 1)];
        while let Some((a, b)) = stack.pop() {
            if b <= a + 1 { continue; }
            let (ta, tb) = (points[a].0 .0 as f64, points[b].0 .0 as f64);
            let (mut worst, mut at) = (-1.0, 0usize);
            for (i, p) in points.iter().enumerate().take(b).skip(a + 1) {
                let f = if tb > ta { (p.0 .0 as f64 - ta) / (tb - ta) } else { 0.0 };
                let line = points[a].1 + (points[b].1 - points[a].1) * f;
                let off = (p.1 - line).abs();
                if off > worst { worst = off; at = i; }
            }
            if worst > tolerance && at > 0 {
                keep[at] = true;
                stack.push((a, at));
                stack.push((at, b));
            }
        }
        points.iter().zip(keep).filter(|(_, k)| *k).map(|(p, _)| Keyframe::new(p.0, p.1, easing)).collect()
    }

    /// `keyframes` with those inside `from…to` replaced by `new` (those outside are kept), in order.
    pub fn splice(keyframes: &[Keyframe], new: &[Keyframe], from: Time, to: Time) -> Vec<Keyframe> {
        let mut out: Vec<Keyframe> = keyframes.iter().filter(|k| k.time < from || k.time > to).chain(new).cloned().collect();
        out.sort_by_key(|k| k.time);
        out
    }
}
