//! Tracking, as Core/Sources/EditorCore/Tracking.swift: a box followed through a clip's frames, handed over as a
//! `TrackedPath` in the clip's media time, and made into a mask's keyframes. The iPad follows the box with Apple's
//! Vision; here `track` does it in plain Rust: the box's picture found again in each frame (correlation, coarse to
//! fine), its size from how points inside it spread (Lucas–Kanade, flow.rs), and lost when nothing alike is found.
//!
//! Boxes are in the clip's OWN picture, like masks: centre from the picture's centre in picture widths and heights
//! (y down), size in picture widths and heights.

use super::flow::{self, Pyramid};
use super::frames::{self, FrameRequest, FrameSource, Gray};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use super::stabilize::{CameraPose, Stabilization, StabilizationLibrary, Stabilizer};
use editor_core::{Easing, Id, MediaKind, Project, Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::PathBuf;

// MARK: - Boxes and paths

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

    /// The box after a change of the picture (in picture heights) of a picture `aspect` wide and 1 high: its centre
    /// moved, its size scaled (a turn doesn't turn it: boxes stay upright).
    pub fn mapped(&self, pose: &CameraPose, aspect: f64) -> PictureBox {
        let p = pose.apply(self.center_x * aspect, self.center_y);
        PictureBox::new(p.0 / aspect, p.1, self.width * pose.scale(), self.height * pose.scale())
    }

    pub fn interpolated(&self, other: &PictureBox, f: f64) -> PictureBox {
        PictureBox::new(self.center_x + (other.center_x - self.center_x) * f, self.center_y + (other.center_y - self.center_y) * f,
                        self.width + (other.width - self.width) * f, self.height + (other.height - self.height) * f)
    }

    pub fn is_finite(&self) -> bool { self.center_x.is_finite() && self.center_y.is_finite() && self.width.is_finite() && self.height.is_finite() }
}

/// Where the followed thing was at one frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TrackSample {
    /// The clip's media time.
    pub time: Time,
    pub b: PictureBox,
    /// How sure the tracker was, 0…1.
    pub confidence: f64,
}

impl TrackSample {
    pub fn new(time: Time, b: PictureBox) -> TrackSample { TrackSample { time, b, confidence: 1.0 } }
}

/// A followed box over time, in a clip's media time: sorted, one sample per time.
#[derive(Clone, Debug, PartialEq, Default)]
pub struct TrackedPath {
    samples: Vec<TrackSample>,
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
        let sigma = seconds / Stabilizer::frame_seconds(&self.samples.iter().map(|s| s.time).collect::<Vec<_>>());
        let pick = |f: fn(&PictureBox) -> f64| Stabilizer::smooth(&self.samples.iter().map(|s| f(&s.b)).collect::<Vec<_>>(), sigma);
        let (x, y, w, h) = (pick(|b| b.center_x), pick(|b| b.center_y), pick(|b| b.width), pick(|b| b.height));
        TrackedPath::new(self.samples.iter().enumerate().map(|(i, s)| TrackSample {
            time: s.time, b: PictureBox::new(x[i], y[i], w[i].max(0.0), h[i].max(0.0)), confidence: s.confidence,
        }).collect())
    }

    /// The usual gap between samples (1/30 s when unknown).
    pub fn sample_gap(&self) -> Time {
        Time::seconds(Stabilizer::frame_seconds(&self.samples.iter().map(|s| s.time).collect::<Vec<_>>()))
    }
}

// MARK: - Keyframes

/// A value at a moment of a clip's media time (Keyframes.swift; the project file's form).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Keyframe {
    pub time: Time,
    pub value: f64,
    pub easing: Easing,
}

impl Keyframe {
    pub fn new(time: Time, value: f64) -> Keyframe { Keyframe { time, value, easing: Easing::Linear } }

    /// The value at a time: before the first keyframe its value, after the last its value, in between by the
    /// earlier one's easing. `fallback` when there are none.
    pub fn value(keyframes: &[Keyframe], time: Time, fallback: f64) -> f64 {
        let (Some(first), Some(last)) = (keyframes.first(), keyframes.last()) else { return fallback };
        if time <= first.time { return first.value; }
        if time >= last.time { return last.value; }
        let low = keyframes.partition_point(|k| k.time <= time) - 1;
        let (a, b) = (&keyframes[low], &keyframes[low + 1]);
        let span = (b.time - a.time).0 as f64;
        let f = if span > 0.0 { (time - a.time).0 as f64 / span } else { 1.0 };
        if a.easing == Easing::Hold { return a.value; }
        a.value + (b.value - a.value) * a.easing.progress(f)
    }
}

pub struct KeyframeReducer;

impl KeyframeReducer {
    /// The fewest keyframes (straight lines between them) that stay within `tolerance` of every value: the
    /// Ramer–Douglas–Peucker way. Points must be in time order; the first and last are always kept.
    pub fn reduce(points: &[(Time, f64)], tolerance: f64) -> Vec<Keyframe> {
        if points.len() <= 2 { return points.iter().map(|p| Keyframe::new(p.0, p.1)).collect(); }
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
        points.iter().zip(keep).filter(|(_, k)| *k).map(|(p, _)| Keyframe::new(p.0, p.1)).collect()
    }

    /// `keyframes` with those inside `from…to` replaced by `new` (those outside are kept), in order.
    pub fn splice(keyframes: &[Keyframe], new: &[Keyframe], from: Time, to: Time) -> Vec<Keyframe> {
        let mut out: Vec<Keyframe> = keyframes.iter().filter(|k| k.time < from || k.time > to).chain(new).copied().collect();
        out.sort_by_key(|k| k.time);
        out
    }
}

// MARK: - A mask that follows a track

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrackError { NoSuchClip, NoSuchMask, TrackLocked, OutOfRange }

impl std::fmt::Display for TrackError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            TrackError::NoSuchClip => "That clip is no longer there.",
            TrackError::NoSuchMask => "That mask is no longer there.",
            TrackError::TrackLocked => "The track is locked.",
            TrackError::OutOfRange => "The track has nothing where the clip plays.",
        })
    }
}

/// How closely keyframes made from a track follow it, in picture or frame widths and heights.
pub const TRACK_TOLERANCE: f64 = 0.0008;

/// Reads one of a box's values (for a mask's keyframes).
type Measure = Box<dyn Fn(&PictureBox) -> f64>;

/// Makes a mask follow a tracked path: keyframes on its position (and, with `follow_size`, its width and height,
/// grown by `padding`, e.g. 0.2 for a fifth larger) over the path's time; keyframes outside that time stay. Only the
/// path's samples within the clip's media are used. One edit; `OutOfRange` when none are. (Project.followTrack on
/// the iPad; here until the Rust core has masks of its own: it edits the mask as the project file has it.)
pub fn follow_track(project: &mut Project, path: &TrackedPath, mask_id: Id, clip_id: Id, follow_size: bool, padding: f64) -> Result<(), TrackError> {
    let (t, c) = project.locate(clip_id).ok_or(TrackError::NoSuchClip)?;
    if project.tracks[t].locked { return Err(TrackError::TrackLocked); }
    let clip = &project.tracks[t].clips[c];
    let range = clip.source_range();
    let m = clip.masks.iter().position(|m| m.get("id").and_then(Value::as_str).and_then(Id::parse) == Some(mask_id))
        .ok_or(TrackError::NoSuchMask)?;
    let used = path.clipped(range.start, range.end());
    let (from, to) = used.span().ok_or(TrackError::OutOfRange)?;
    let mut parameters: Vec<(&str, (f64, f64), Measure)> = vec![
        ("centerX", (-2.0, 2.0), Box::new(|b: &PictureBox| b.center_x)),
        ("centerY", (-2.0, 2.0), Box::new(|b: &PictureBox| b.center_y)),
    ];
    if follow_size {
        parameters.push(("width", (0.0, 4.0), Box::new(move |b: &PictureBox| b.width * (1.0 + padding))));
        parameters.push(("height", (0.0, 4.0), Box::new(move |b: &PictureBox| b.height * (1.0 + padding))));
    }
    let mut mask = project.tracks[t].clips[c].masks[m].clone();
    for (name, (lo, hi), value) in parameters {
        let points: Vec<(Time, f64)> = used.samples().iter().map(|s| (s.time, value(&s.b).clamp(lo, hi))).collect();
        let keys = KeyframeReducer::reduce(&points, TRACK_TOLERANCE);
        let default = if name.starts_with("center") { 0.0 } else { 0.5 };
        let animatable = mask.get(name).cloned().unwrap_or_else(|| json!({"value": default, "keyframes": []}));
        let old: Vec<Keyframe> = animatable.get("keyframes").cloned().and_then(|k| serde_json::from_value(k).ok()).unwrap_or_default();
        let value = animatable.get("value").and_then(Value::as_f64).unwrap_or(default);
        mask[name] = json!({"value": value, "keyframes": KeyframeReducer::splice(&old, &keys, from, to)});
    }
    project.tracks[t].clips[c].masks[m] = mask;
    Ok(())
}

/// A mask's box at a media time, from the project file's form (None when the clip or mask isn't there).
pub fn mask_box(project: &Project, clip_id: Id, mask_id: Id, source_time: Time) -> Option<PictureBox> {
    let clip = project.clip(clip_id)?;
    let mask = clip.masks.iter().find(|m| m.get("id").and_then(Value::as_str).and_then(Id::parse) == Some(mask_id))?;
    let value = |name: &str, default: f64, lo: f64, hi: f64| -> f64 {
        let a = mask.get(name);
        let plain = a.and_then(|a| a.get("value")).and_then(Value::as_f64).unwrap_or(default);
        let keys: Vec<Keyframe> = a.and_then(|a| a.get("keyframes")).cloned().and_then(|k| serde_json::from_value(k).ok()).unwrap_or_default();
        let v = Keyframe::value(&keys, source_time, plain);
        if v.is_finite() { v.clamp(lo, hi) } else { default }
    };
    Some(PictureBox::new(value("centerX", 0.0, -2.0, 2.0), value("centerY", 0.0, -2.0, 2.0), value("width", 0.5, 0.0, 4.0), value("height", 0.5, 0.0, 4.0)))
}

// MARK: - Following a box through frames

/// The longer side, in pixels, of the frames tracking reads (as the iPad's).
pub const READING_SIZE: u32 = 640;
/// Below this likeness the thing is lost and following it stops (as the iPad's tracker's confidence).
pub const LOST_BELOW: f64 = 0.3;

/// Follows a box from a media time towards the end of `range` (and, with `backwards`, also towards its start).
/// Stops in a direction where it loses it. `source` hands out upright frames.
pub fn track(source: &mut dyn FrameSource, b: PictureBox, start: Time, range: TimeRange, backwards: bool, cancel: &Cancel,
             progress: &mut dyn FnMut(f64)) -> AnalysisResult<TrackedPath> {
    let forward_start = range.start.max(start);
    let forward = TimeRange::new(forward_start, (range.end() - forward_start).max(Time::ZERO));
    let back_end = range.end().min(start + Time::seconds(0.001));
    let backward = TimeRange::new(range.start, (back_end - range.start).max(Time::ZERO));
    let total = (forward.duration + if backwards { backward.duration } else { Time::ZERO }).0.max(1) as f64;
    let ahead = follow(source, b, forward, false, cancel, &mut |share| progress(share * forward.duration.0 as f64 / total))?;
    let done = forward.duration.0 as f64 / total;
    let mut samples = ahead;
    samples.push(TrackSample::new(start, b));
    let mut path = TrackedPath::new(samples);
    if backwards && backward.duration > Time::ZERO {
        let back = follow(source, b, backward, true, cancel, &mut |share| progress(done + share * (1.0 - done)))?;
        path = TrackedPath::new(back).merged(&path);
    }
    Ok(path)
}

/// The box followed frame by frame through a stretch (backwards with `reversed`); the first frame is the one the box
/// was drawn on.
fn follow(source: &mut dyn FrameSource, b: PictureBox, range: TimeRange, reversed: bool, cancel: &Cancel,
          progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<TrackSample>> {
    let info = source.info();
    let (w, h) = (info.width as f64, info.height as f64);
    if w < 8.0 || h < 8.0 { return Err(AnalysisError::NoVideo); }
    // In pixels, pixel centres at whole numbers.
    let mut centre = (((0.5 + b.center_x) * w - 0.5) as f32, ((0.5 + b.center_y) * h - 0.5) as f32);
    let mut half = ((b.width * w / 2.0).clamp(0.0, w) as f32, (b.height * h / 2.0).clamp(0.0, h) as f32);
    if half.0 < 2.0 || half.1 < 2.0 { return Ok(vec![]); }
    let mut previous: Option<Pyramid> = None;
    let mut velocity = (0f32, 0f32);
    let mut samples = vec![];
    let mut each = |frame: frames::Picture| -> AnalysisResult<bool> {
        let share = frames::fraction(frame.time, range);
        progress(if reversed { 1.0 - share } else { share });
        let pyramid = Pyramid::new(Gray::from_picture(&frame), 4);
        let Some(before) = previous.replace(pyramid) else { return Ok(true) };
        let now = previous.as_ref().unwrap();
        let Some(step) = step(&before, now, centre, half, velocity) else { return Ok(false) };
        velocity = (step.centre.0 - centre.0, step.centre.1 - centre.1);
        centre = step.centre;
        half = (half.0 * step.scale, half.1 * step.scale);
        let inside = centre.0 >= -0.5 && centre.1 >= -0.5 && centre.0 <= w as f32 - 0.5 && centre.1 <= h as f32 - 0.5;
        if !inside || step.alike < LOST_BELOW as f32 || half.0 < 2.0 || half.1 < 2.0 { return Ok(false); }
        samples.push(TrackSample {
            time: frame.time,
            b: PictureBox::new((centre.0 as f64 + 0.5) / w - 0.5, (centre.1 as f64 + 0.5) / h - 0.5, half.0 as f64 * 2.0 / w, half.1 as f64 * 2.0 / h),
            confidence: (step.alike as f64).clamp(0.0, 1.0),
        });
        Ok(true)
    };
    if reversed {
        frames::for_each_frame_backwards(source, range, Time::seconds(1.0), cancel, &mut each)?;
    } else {
        frames::for_each_frame(source, range, cancel, &mut each)?;
    }
    Ok(samples)
}

struct Step {
    centre: (f32, f32),
    scale: f32,
    alike: f32,
}

/// Where the box went between two frames: its size from points inside it followed both ways (the median of how
/// far apart pairs of them grew), its place from its picture found again in the new frame.
fn step(before: &Pyramid, now: &Pyramid, centre: (f32, f32), half: (f32, f32), velocity: (f32, f32)) -> Option<Step> {
    let mut moved = vec![];
    let n = 8;
    for j in 0..n {
        for i in 0..n {
            let p = (centre.0 - half.0 * 0.8 + 1.6 * half.0 * (i as f32 + 0.5) / n as f32,
                     centre.1 - half.1 * 0.8 + 1.6 * half.1 * (j as f32 + 0.5) / n as f32);
            let Some(q) = flow::follow(before, now, p, velocity) else { continue };
            let Some(back) = flow::follow(now, before, q, (p.0 - q.0, p.1 - q.1)) else { continue };
            if (back.0 - p.0).hypot(back.1 - p.1) <= 1.0 { moved.push((p, q)); }
        }
    }
    let mut scale = 1.0f32;
    if moved.len() >= 6 {
        let mut ratios = vec![];
        for a in 0..moved.len() {
            for b in (a + 1)..moved.len() {
                let d0 = (moved[a].0 .0 - moved[b].0 .0).hypot(moved[a].0 .1 - moved[b].0 .1);
                let d1 = (moved[a].1 .0 - moved[b].1 .0).hypot(moved[a].1 .1 - moved[b].1 .1);
                if d0 > 4.0 { ratios.push(d1 / d0); }
            }
        }
        scale = flow::median(&mut ratios).unwrap_or(1.0).clamp(0.85, 1.15);
        // Too small a change to be more than noise.
        if (scale - 1.0).abs() < 0.004 { scale = 1.0; }
    }
    let mut dx: Vec<f32> = moved.iter().map(|(p, q)| q.0 - p.0).collect();
    let mut dy: Vec<f32> = moved.iter().map(|(p, q)| q.1 - p.1).collect();
    let guess_move = if moved.len() >= 4 { (flow::median(&mut dx)?, flow::median(&mut dy)?) } else { velocity };
    let guess = (centre.0 + guess_move.0, centre.1 + guess_move.1);
    let reach = (half.0.max(half.1) * 0.5).max(8.0) + velocity.0.hypot(velocity.1);
    let (found, alike) = flow::match_template(before, now, centre, half, scale, guess, reach);
    (found.0.is_finite() && found.1.is_finite()).then_some(Step { centre: found, scale, alike })
}

/// Follows a box drawn on a clip's picture (as the clip shows it, steadied when stabilised) from a timeline time,
/// in the background: forwards to the clip's end and, with `backwards`, to its start. The path is in the steadied
/// picture, ready for `follow_track`.
pub fn track_job(project: &Project, clip_id: Id, b: PictureBox, at: Time, backwards: bool, media_path: PathBuf) -> AnalysisResult<Job<TrackedPath>> {
    let clip = project.clip(clip_id).ok_or(AnalysisError::NoVideo)?.clone();
    if project.media_item(clip.media_id).is_none_or(|m| m.kind != MediaKind::Video) { return Err(AnalysisError::NoVideo); }
    let at = project.settings.frame_rate.snap(at).clamped(clip.start, clip.end());
    let source_time = clip.source_time(at);
    let range = clip.source_range();
    let steady = Stabilization::of(&clip).and_then(|s| StabilizationLibrary::shared().solution(&s).map(|sol| (s, sol)));
    // Tracked in the frames as they are in the file.
    let start_box = match &steady { Some((s, sol)) => sol.unstabilized(b, source_time, s.crop), None => b };
    Ok(Job::spawn("Track", move |cancel, report| {
        let mut source = frames::open_video(&media_path, FrameRequest::analysis(READING_SIZE))?;
        let path = track(source.as_mut(), start_box, source_time, range, backwards, cancel, report)?;
        if path.samples().len() <= 1 {
            return Err(AnalysisError::Failed("Couldn't follow it: try a larger box around something with clear edges.".into()));
        }
        Ok(match &steady {
            Some((s, sol)) => path.mapped(|sample| sol.stabilized(sample.b, sample.time, s.crop)),
            None => path,
        })
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::flow::tests::{gray, texture};
    use crate::analysis::frames::{Picture, VecSource};
    use editor_core::{FrameRate, MediaItem, PlaceMode};

    fn gap() -> Time { FrameRate::FPS30.frame() }
    fn frame_time(i: i64, from: Time) -> Time { from + Time(gap().0 * i) }
    fn s(x: f64) -> Time { Time::seconds(x) }

    // The Swift tests (Core/Tests/EditorCoreTests/TrackingTests.swift), with the same numbers.

    #[test]
    fn boxes() {
        let b = PictureBox::from_lower_left(0.1, 0.6, 0.2, 0.3);
        assert!((b.center_x + 0.3).abs() < 1e-12 && (b.center_y + 0.25).abs() < 1e-12);
        let back = b.lower_left();
        assert!((back.0 - 0.1).abs() < 1e-12 && (back.1 - 0.6).abs() < 1e-12);
        assert!((b.overlap(&b) - 1.0).abs() < 1e-12);
        assert_eq!(b.overlap(&PictureBox::new(0.4, 0.3, 0.1, 0.1)), 0.0);
        let half = PictureBox::new(b.center_x + 0.1, b.center_y, 0.2, 0.3);
        assert!((b.overlap(&half) - 1.0 / 3.0).abs() < 1e-9);
    }

    #[test]
    fn paths_interpolate_merge_and_smooth() {
        let z = Time::ZERO;
        let bx = |x: f64| PictureBox::new(x, 0.0, 0.1, 0.1);
        let a = TrackedPath::new(vec![TrackSample::new(frame_time(2, z), bx(0.2)), TrackSample::new(frame_time(0, z), bx(0.0)),
                                      TrackSample::new(frame_time(1, z), bx(f64::NAN))]);
        assert_eq!(a.samples().iter().map(|s| s.time).collect::<Vec<_>>(), vec![frame_time(0, z), frame_time(2, z)]);
        assert!((a.box_at(frame_time(1, z)).unwrap().center_x - 0.1).abs() < 1e-9);
        assert_eq!(a.box_at(frame_time(9, z)).unwrap().center_x, 0.2);
        assert!(TrackedPath::new(vec![]).box_at(z).is_none());
        let backward = TrackedPath::new(vec![TrackSample::new(frame_time(-1, z), bx(-0.1)), TrackSample::new(frame_time(0, z), bx(0.5))]);
        let both = backward.merged(&a);
        assert_eq!(both.samples().len(), 3);
        assert_eq!(both.box_at(frame_time(0, z)).unwrap().center_x, 0.0);
        assert_eq!(both.span(), Some((frame_time(-1, z), frame_time(2, z))));
        let jittery = TrackedPath::new((0..60).map(|i| TrackSample::new(frame_time(i, z),
            bx(0.005 * i as f64 + if i % 2 == 0 { 0.01 } else { -0.01 }))).collect());
        let calm = jittery.smoothed(0.2);
        for i in 15..45 { assert!((calm.samples()[i].b.center_x - 0.005 * i as f64).abs() < 0.002); }
        assert!((jittery.sample_gap().0 - gap().0).abs() <= 2);
    }

    #[test]
    fn keyframe_reduction() {
        let z = Time::ZERO;
        let line: Vec<(Time, f64)> = (0..30).map(|i| (frame_time(i, z), 0.01 * i as f64)).collect();
        assert_eq!(KeyframeReducer::reduce(&line, 0.0001).iter().map(|k| k.time).collect::<Vec<_>>(), vec![frame_time(0, z), frame_time(29, z)]);
        let corner: Vec<(Time, f64)> = (0..30).map(|i| (frame_time(i, z), if i < 15 { 0.01 * i as f64 } else { 0.14 })).collect();
        assert_eq!(KeyframeReducer::reduce(&corner, 0.0001).iter().map(|k| k.time).collect::<Vec<_>>(),
                   vec![frame_time(0, z), frame_time(14, z), frame_time(29, z)]);
        let wobbly: Vec<(Time, f64)> = (0..100).map(|i| (frame_time(i, z), (i as f64 / 30.0).sin())).collect();
        let reduced = KeyframeReducer::reduce(&wobbly, 0.01);
        assert!(reduced.len() < 25);
        for p in &wobbly { assert!((Keyframe::value(&reduced, p.0, 0.0) - p.1).abs() < 0.0101); }
        assert!(KeyframeReducer::reduce(&[], 0.1).is_empty());
        let old = [Keyframe::new(frame_time(0, z), 1.0), Keyframe::new(frame_time(5, z), 2.0), Keyframe::new(frame_time(20, z), 3.0)];
        let new = [Keyframe::new(frame_time(3, z), 9.0), Keyframe::new(frame_time(10, z), 9.0)];
        assert_eq!(KeyframeReducer::splice(&old, &new, frame_time(3, z), frame_time(10, z)).iter().map(|k| k.time).collect::<Vec<_>>(),
                   vec![frame_time(0, z), frame_time(3, z), frame_time(10, z), frame_time(20, z)]);
    }

    #[test]
    fn mask_follows_track() {
        let mut p = Project::new("Track");
        let item = MediaItem { id: Id::new(), name: "Clip".into(), kind: MediaKind::Video, file_name: "a.mov".into(), duration: s(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        // Plays media from 1 s (a trim, as the Swift test's trimStart).
        {
            let c = &mut p.tracks[0].clips[0];
            c.source_start = s(1.0);
            c.duration = s(9.0);
        }
        let mask_id = Id::new();
        p.tracks[0].clips[0].masks.push(json!({
            "id": mask_id, "shape": "rectangle", "inverted": false,
            "centerX": {"value": 0, "keyframes": [{"time": s(8.0), "value": -1, "easing": "linear"}]},
            "centerY": {"value": 0, "keyframes": []}, "width": {"value": 0.5, "keyframes": []}, "height": {"value": 0.5, "keyframes": []},
        }));
        let path = TrackedPath::new((-40..31).map(|i| TrackSample::new(frame_time(i, s(2.0)), PictureBox::new(0.01 * i as f64, 0.1, 0.2, 0.1))).collect());
        follow_track(&mut p, &path, mask_id, clip.id, true, 0.5).unwrap();
        let b = mask_box(&p, clip.id, mask_id, s(2.5)).unwrap();
        assert!((b.center_x - 0.15).abs() < 0.001);
        assert!((b.center_y - 0.1).abs() < 1e-9 && (b.width - 0.3).abs() < 1e-9 && (b.height - 0.15).abs() < 1e-9);
        let keys: Vec<Keyframe> = serde_json::from_value(p.tracks[0].clips[0].masks[0]["centerX"]["keyframes"].clone()).unwrap();
        assert_eq!(keys.first().unwrap().time, s(1.0));
        assert_eq!(keys.last().unwrap().value, -1.0);
        assert!(keys.len() < 6);
        // The other parts of the mask are kept.
        assert_eq!(p.tracks[0].clips[0].masks[0]["shape"], "rectangle");
        let elsewhere = TrackedPath::new(vec![TrackSample::new(s(20.0), PictureBox::new(0.0, 0.0, 0.1, 0.1))]);
        assert_eq!(follow_track(&mut p, &elsewhere, mask_id, clip.id, true, 0.0), Err(TrackError::OutOfRange));
        assert_eq!(follow_track(&mut p, &path, Id::new(), clip.id, true, 0.0), Err(TrackError::NoSuchMask));
    }

    // Following made-up moving squares.

    fn frames_of(count: i64, w: usize, h: usize, place: impl Fn(i64) -> (f64, f64, f64), picture: impl Fn(f64, f64, f64, f64, f64) -> f64 + Copy) -> Vec<Picture> {
        (0..count).map(|i| {
            let (left, top, size) = place(i);
            let g = gray(w, h, |x, y| picture(x, y, left, top, size));
            let rgba = g.data.iter().flat_map(|v| { let v = *v as u8; [v, v, v, 255] }).collect();
            Picture { width: w as u32, height: h as u32, rgba, time: Time(gap().0 * i), duration: gap() }
        }).collect()
    }

    /// A textured square on a dim textured background.
    fn textured_square(x: f64, y: f64, left: f64, top: f64, size: f64) -> f64 {
        if x >= left && x < left + size && y >= top && y < top + size {
            let (u, v) = ((x - left) / size * 60.0, (y - top) / size * 60.0);
            200.0 + 0.8 * (texture(u * 1.7, v * 1.7) - 128.0)
        } else {
            40.0 + 0.3 * (texture(x * 0.5 + 900.0, y * 0.5) - 128.0)
        }
    }

    fn box_of(left: f64, top: f64, size: f64, w: f64, h: f64) -> PictureBox {
        PictureBox::new((left + size / 2.0) / w - 0.5, (top + size / 2.0) / h - 0.5, size / w, size / h)
    }

    #[test]
    fn follows_a_moving_square_both_ways() {
        let (w, h) = (320usize, 180usize);
        let place = |i: i64| (60.0 + 4.3 * i as f64, 50.0 + 1.6 * i as f64, 50.0);
        let frames = frames_of(30, w, h, place, textured_square);
        let mut source = VecSource::new(frames);
        // Drawn on frame 10, followed to the end and back to the start.
        let (l, t, sz) = place(10);
        let drawn = box_of(l, t, sz, w as f64, h as f64);
        let range = TimeRange::new(Time::ZERO, Time(gap().0 * 30));
        let mut last = 0.0;
        let path = track(&mut source, drawn, Time(gap().0 * 10), range, true, &Cancel::new(), &mut |p| last = p).unwrap();
        assert_eq!(path.samples().len(), 30, "every frame followed");
        assert!(last > 0.95);
        for s in path.samples() {
            let i = s.time.0 / gap().0;
            let (l, t, sz) = place(i);
            let want = box_of(l, t, sz, w as f64, h as f64);
            assert!((s.b.center_x - want.center_x).abs() < 0.006 && (s.b.center_y - want.center_y).abs() < 0.01, "frame {i}: {:?} vs {want:?}", s.b);
            assert!((s.b.width - want.width).abs() < 0.02, "frame {i}: size {:?}", s.b);
            assert!(s.confidence > 0.5);
        }
    }

    #[test]
    fn follows_a_growing_plain_square_and_stops_when_it_goes() {
        // A plain white square on black, coming closer (growing); the box drawn with a margin around it. It leaves
        // at frame 20 (the picture goes black), and following stops there.
        let (w, h) = (320usize, 180usize);
        let place = |i: i64| { let size = 40.0 + 1.2 * i as f64; (150.0 - size / 2.0 - 2.0 * i as f64, 90.0 - size / 2.0, size) };
        let plain = |x: f64, y: f64, left: f64, top: f64, size: f64| if x >= left && x < left + size && y >= top && y < top + size { 230.0 } else { 20.0 };
        let mut frames = frames_of(20, w, h, place, plain);
        frames.extend(frames_of(10, w, h, |_| (-500.0, -500.0, 1.0), plain).into_iter().map(|mut f| { f.time += Time(gap().0 * 20); f }));
        let mut source = VecSource::new(frames);
        let (l, t, sz) = place(0);
        let drawn = box_of(l - 8.0, t - 8.0, sz + 16.0, w as f64, h as f64);
        let path = track(&mut source, drawn, Time::ZERO, TimeRange::new(Time::ZERO, Time(gap().0 * 30)), false, &Cancel::new(), &mut |_| {}).unwrap();
        let n = path.samples().len();
        assert!((15..=21).contains(&n), "{n} samples");
        let last = *path.samples().last().unwrap();
        let i = last.time.0 / gap().0;
        let (l, t, sz) = place(i);
        let want = box_of(l, t, sz, w as f64, h as f64);
        // A plain square gives the matcher little to hold on to inside it, so the box may slide a couple of pixels
        // (it doesn't keep sliding: about 2 px after 20 frames).
        assert!((last.b.center_x - want.center_x).abs() < 0.02 && (last.b.center_y - want.center_y).abs() < 0.02, "{:?} vs {want:?}", last.b);
        // It grew with the square.
        assert!(last.b.width > drawn.width * 1.2, "{} vs {}", last.b.width, drawn.width);
    }
}
