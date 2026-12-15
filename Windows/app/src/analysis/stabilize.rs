//! Stabilisation, as Core/Sources/EditorCore/Stabilize.swift: the picture's motion from frame to frame
//! (`MotionAnalysis`, kept in a file of its own next to the project, the same file as the iPad's), added up into the
//! camera's path, smoothed (or held still), and each frame's correction plus the zoom that hides the edges. The iPad
//! measures the motion with Apple's Vision; here `measure_motion` does it in plain Rust (flow.rs).
//!
//! Geometry: a picture's points are measured from its centre in PICTURE HEIGHTS (both x and y, so turns stay round),
//! y pointing down, angles in radians clockwise.

use super::flow::{self, Pyramid};
use super::frames::{self, FrameRequest, FrameSource, Gray};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use super::tracking::PictureBox;
use editor_core::{EditError, Id, MediaKind, Project, Time, TimeRange, TrackKind};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

// MARK: - Poses

/// A move, turn and resize of a picture about its centre: p' = scale · R(angle) · p + (x, y), in picture heights
/// from the centre (y down), the angle in radians, clockwise.
#[derive(Clone, Copy, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraPose {
    pub x: f64,
    pub y: f64,
    pub angle: f64,
    /// The natural log of the scale, so poses can be averaged and smoothed.
    pub log_scale: f64,
}

impl CameraPose {
    pub const IDENTITY: CameraPose = CameraPose { x: 0.0, y: 0.0, angle: 0.0, log_scale: 0.0 };

    pub fn new(x: f64, y: f64, angle: f64, log_scale: f64) -> CameraPose { CameraPose { x, y, angle, log_scale } }
    pub fn shift(x: f64, y: f64) -> CameraPose { CameraPose { x, y, ..Self::IDENTITY } }
    pub fn turn(angle: f64, log_scale: f64) -> CameraPose { CameraPose { angle, log_scale, ..Self::IDENTITY } }

    pub fn scale(&self) -> f64 { self.log_scale.exp() }

    pub fn apply(&self, px: f64, py: f64) -> (f64, f64) {
        let (s, c, n) = (self.scale(), self.angle.cos(), self.angle.sin());
        (s * (c * px - n * py) + self.x, s * (n * px + c * py) + self.y)
    }

    /// `self` done after `first`: p ↦ self(first(p)).
    pub fn composed_after(&self, first: &CameraPose) -> CameraPose {
        let moved = CameraPose::turn(self.angle, self.log_scale).apply(first.x, first.y);
        CameraPose::new(moved.0 + self.x, moved.1 + self.y, self.angle + first.angle, self.log_scale + first.log_scale)
    }

    pub fn inverse(&self) -> CameraPose {
        let back = CameraPose::turn(-self.angle, -self.log_scale).apply(-self.x, -self.y);
        CameraPose::new(back.0, back.1, -self.angle, -self.log_scale)
    }

    /// Each number moved `share` of the way to `other`'s.
    pub fn interpolated(&self, other: &CameraPose, share: f64) -> CameraPose {
        CameraPose::new(self.x + (other.x - self.x) * share, self.y + (other.y - self.y) * share,
                        self.angle + (other.angle - self.angle) * share,
                        self.log_scale + (other.log_scale - self.log_scale) * share)
    }

    pub fn is_finite(&self) -> bool { self.x.is_finite() && self.y.is_finite() && self.angle.is_finite() && self.log_scale.is_finite() }

    /// The move, turn and resize that best takes `from` points to `to` points (least squares). None for fewer than
    /// two distinct points.
    pub fn fit(from: &[(f64, f64)], to: &[(f64, f64)]) -> Option<CameraPose> {
        let n = from.len().min(to.len());
        if n < 2 { return None; }
        let (mut mx, mut my, mut nx, mut ny) = (0.0, 0.0, 0.0, 0.0);
        for i in 0..n { mx += from[i].0; my += from[i].1; nx += to[i].0; ny += to[i].1; }
        let k = n as f64;
        (mx, my, nx, ny) = (mx / k, my / k, nx / k, ny / k);
        // As complex numbers: to = c · from + d, c = Σ (to − m')·conj(from − m) / Σ |from − m|².
        let (mut re, mut im, mut norm) = (0.0, 0.0, 0.0);
        for i in 0..n {
            let (ax, ay) = (from[i].0 - mx, from[i].1 - my);
            let (bx, by) = (to[i].0 - nx, to[i].1 - ny);
            re += bx * ax + by * ay;
            im += by * ax - bx * ay;
            norm += ax * ax + ay * ay;
        }
        if norm <= 1e-12 { return None; }
        re /= norm;
        im /= norm;
        let size = re.hypot(im);
        if size <= 1e-9 { return None; }
        let pose = CameraPose::turn(im.atan2(re), size.ln());
        let m = pose.apply(mx, my);
        Some(CameraPose::new(nx - m.0, ny - m.1, pose.angle, pose.log_scale))
    }

    /// The same change in pixels with y up (as Core Image has it) as an affine a, b, c, d, tx, ty, for a picture
    /// whose centre is at `mid_x`, `mid_y` and that is `height` pixels high.
    pub fn pixel_affine(&self, mid_x: f64, mid_y: f64, height: f64) -> [f64; 6] {
        let (s, co, si) = (self.scale(), self.angle.cos(), self.angle.sin());
        let (a, c, b, d) = (s * co, s * si, -s * si, s * co);
        let tx = mid_x - (a * mid_x + c * mid_y) + height * self.x;
        let ty = mid_y - (b * mid_x + d * mid_y) - height * self.y;
        [a, b, c, d, tx, ty]
    }

    /// The same change in pixels with y DOWN (as a picture's rows run), as `x' = a·x + c·y + tx`,
    /// `y' = b·x + d·y + ty`, for the picture renderer.
    pub fn pixel_affine_y_down(&self, mid_x: f64, mid_y: f64, height: f64) -> [f64; 6] {
        let (s, co, si) = (self.scale(), self.angle.cos(), self.angle.sin());
        let (a, c, b, d) = (s * co, -s * si, s * si, s * co);
        let tx = mid_x - (a * mid_x + c * mid_y) + height * self.x;
        let ty = mid_y - (b * mid_x + d * mid_y) + height * self.y;
        [a, b, c, d, tx, ty]
    }
}

// MARK: - Analysis (kept in a file of its own)

/// How the picture of a stretch of a media file moves from frame to frame. Saved in the project's Analysis folder as
/// `<id>.motion` (`encoded`), not in the project file: it can be long. The same file as the iPad's.
#[derive(Clone, Debug, PartialEq)]
pub struct MotionAnalysis {
    pub id: Id,
    pub media_id: Id,
    /// The part of the media file that was read, in its own time.
    pub source_range: TimeRange,
    /// The upright picture's width over its height.
    pub aspect: f64,
    /// The media time of each frame read, rising.
    pub times: Vec<Time>,
    /// How the picture moved from the frame before to each frame (the first is the identity), in picture heights.
    pub steps: Vec<CameraPose>,
}

/// The saved form; fields in name order, as the iPad writes them (sorted keys).
#[derive(Serialize, Deserialize)]
struct MotionFile {
    aspect: f64,
    format: i64,
    id: Id,
    #[serde(rename = "mediaID")]
    media_id: Id,
    #[serde(rename = "sourceRange")]
    source_range: TimeRange,
    /// Four little-endian f32 each (x, y, angle, logScale), base64.
    steps: String,
    /// Little-endian i64 flicks each, base64.
    times: String,
}

impl MotionAnalysis {
    pub const FILE_FORMAT: i64 = 1;

    /// Where the camera was at each frame, against the first frame (the steps added up).
    pub fn path(&self) -> Vec<CameraPose> {
        let mut out = Vec::with_capacity(self.steps.len());
        let mut pose = CameraPose::IDENTITY;
        for (i, step) in self.steps.iter().enumerate() {
            if i > 0 && step.is_finite() { pose = step.composed_after(&pose); }
            out.push(pose);
        }
        out
    }

    /// Whether it was made from the same file and covers a stretch of it (to within a frame).
    pub fn covers(&self, media_id: Id, range: TimeRange) -> bool {
        let slack = Time::seconds(0.05);
        media_id == self.media_id && range.start + slack >= self.source_range.start && range.end() <= self.source_range.end() + slack
    }

    /// The file's bytes: JSON, with the times and steps packed as little-endian numbers.
    pub fn encoded(&self) -> Vec<u8> {
        let mut t = Vec::with_capacity(self.times.len() * 8);
        for time in &self.times { t.extend_from_slice(&time.0.to_le_bytes()); }
        let mut s = Vec::with_capacity(self.steps.len() * 16);
        for step in &self.steps {
            for v in [step.x, step.y, step.angle, step.log_scale] { s.extend_from_slice(&(v as f32).to_le_bytes()); }
        }
        let file = MotionFile {
            aspect: self.aspect, format: Self::FILE_FORMAT, id: self.id, media_id: self.media_id,
            source_range: self.source_range, steps: base64_encode(&s), times: base64_encode(&t),
        };
        serde_json::to_vec(&file).expect("an analysis always encodes")
    }

    pub fn decode(bytes: &[u8]) -> Result<MotionAnalysis, MotionFileError> {
        #[derive(Deserialize)]
        struct Head { format: i64 }
        let head: Head = serde_json::from_slice(bytes).map_err(|_| MotionFileError::Damaged)?;
        if head.format > Self::FILE_FORMAT { return Err(MotionFileError::NewerFormat(head.format)); }
        let f: MotionFile = serde_json::from_slice(bytes).map_err(|_| MotionFileError::Damaged)?;
        let t = base64_decode(&f.times).ok_or(MotionFileError::Damaged)?;
        let s = base64_decode(&f.steps).ok_or(MotionFileError::Damaged)?;
        if t.len() % 8 != 0 || s.len() % 16 != 0 || t.len() / 8 != s.len() / 16 { return Err(MotionFileError::Damaged); }
        let times: Vec<Time> = t.as_chunks::<8>().0.iter().map(|b| Time(i64::from_le_bytes(*b))).collect();
        let f32s: Vec<f64> = s.as_chunks::<4>().0.iter().map(|b| f32::from_le_bytes(*b) as f64).collect();
        let steps = f32s.as_chunks::<4>().0.iter().map(|v| CameraPose::new(v[0], v[1], v[2], v[3])).collect();
        if times.windows(2).any(|w| w[0] >= w[1]) { return Err(MotionFileError::Damaged); }
        Ok(MotionAnalysis { id: f.id, media_id: f.media_id, source_range: f.source_range, aspect: f.aspect, times, steps })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MotionFileError { NewerFormat(i64), Damaged }

// MARK: - The clip's setting

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum StabilizationMode {
    /// The camera's path smoothed by `smoothness`: shake goes, pans stay.
    #[default]
    Smooth,
    /// The camera held still, as on a tripod (as far as the zoom limit allows).
    NoMotion,
}

impl StabilizationMode {
    pub const ALL: [StabilizationMode; 2] = [StabilizationMode::Smooth, StabilizationMode::NoMotion];
    pub fn title(self) -> &'static str {
        match self { StabilizationMode::Smooth => "Smooth motion", StabilizationMode::NoMotion => "No motion" }
    }
}

/// A clip's stabilisation (`Clip.stabilization` in the project file). The measured motion is in the file
/// `analysis_id` names; this keeps the choices and the zoom.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Stabilization {
    #[serde(rename = "analysisID")]
    pub analysis_id: Id,
    /// The clip it was made for (a split's halves share it: the analysis is in media time).
    #[serde(rename = "clipID")]
    pub clip_id: Id,
    /// The part of the media the analysis covers, in its own time.
    pub source_range: TimeRange,
    pub mode: StabilizationMode,
    /// 0 (none) … 100 (smoothest), for `Smooth`.
    pub smoothness: f64,
    /// The zoom is worked out from the analysis whenever the settings change, no larger than `max_zoom`.
    pub auto_scale: bool,
    /// The zoom around the picture's centre that hides the edges the correction uncovers, 1 … 4.
    pub crop: f64,
    /// The most `auto_scale` may zoom; where steadier would need more, the correction is eased off instead.
    pub max_zoom: f64,
}

impl Stabilization {
    pub const SMOOTHNESS_RANGE: (f64, f64) = (0.0, 100.0);
    pub const CROP_RANGE: (f64, f64) = (1.0, 4.0);
    pub const MAX_ZOOM_RANGE: (f64, f64) = (1.0, 3.0);
    pub const DEFAULT_SMOOTHNESS: f64 = 50.0;
    pub const DEFAULT_MAX_ZOOM: f64 = 1.5;

    pub fn new(analysis_id: Id, clip_id: Id, source_range: TimeRange) -> Stabilization {
        Stabilization { analysis_id, clip_id, source_range, mode: StabilizationMode::Smooth,
            smoothness: Self::DEFAULT_SMOOTHNESS, auto_scale: true, crop: 1.0, max_zoom: Self::DEFAULT_MAX_ZOOM }
    }

    /// Every number finite and inside its range.
    pub fn clamped(&self) -> Stabilization {
        let c = |v: f64, r: (f64, f64), d: f64| if v.is_finite() { v.clamp(r.0, r.1) } else { d };
        let mut s = *self;
        s.smoothness = c(s.smoothness, Self::SMOOTHNESS_RANGE, Self::DEFAULT_SMOOTHNESS);
        s.crop = c(s.crop, Self::CROP_RANGE, 1.0);
        s.max_zoom = c(s.max_zoom, Self::MAX_ZOOM_RANGE, Self::DEFAULT_MAX_ZOOM);
        s
    }

    pub fn is_sound(&self) -> bool { *self == self.clamped() }

    /// A clip's setting as read from the project file (None when it has none or it can't be read).
    pub fn of(clip: &editor_core::Clip) -> Option<Stabilization> {
        serde_json::from_value(clip.stabilization.clone()?).ok()
    }
}

// MARK: - Solving

/// The correction of each analysed frame.
#[derive(Clone, Debug, PartialEq)]
pub struct StabilizationSolution {
    pub times: Vec<Time>,
    /// Per frame, before the zoom: what moves the frame from where the camera was to where it should be.
    pub corrections: Vec<CameraPose>,
    /// The zoom needed to hide the edges of every corrected frame (at most the zoom limit asked for).
    pub zoom: f64,
    /// Even at `zoom` some frames would show an edge (the correction couldn't be eased off enough).
    pub edges_show: bool,
    pub aspect: f64,
}

impl StabilizationSolution {
    /// The correction at a media time: in between frames by straight lines, the first or last frame's outside.
    pub fn correction(&self, source_time: Time) -> CameraPose {
        let (Some(first), Some(last)) = (self.times.first(), self.times.last()) else { return CameraPose::IDENTITY };
        if self.corrections.is_empty() { return CameraPose::IDENTITY; }
        if source_time <= *first { return self.corrections[0]; }
        if source_time >= *last { return self.corrections[self.corrections.len() - 1]; }
        let low = self.times.partition_point(|t| *t <= source_time) - 1;
        let (a, b) = (self.times[low], self.times[low + 1]);
        let f = (source_time - a).0 as f64 / (b - a).0.max(1) as f64;
        self.corrections[low].interpolated(&self.corrections[low + 1], f)
    }

    /// The whole change of the picture at a media time: the correction, then `zoom` about the centre.
    pub fn warp(&self, source_time: Time, zoom: f64) -> CameraPose {
        CameraPose::turn(0.0, zoom.max(1e-6).ln()).composed_after(&self.correction(source_time))
    }

    /// A box of the unstabilised picture where it is in the stabilised one (the zoom included).
    pub fn stabilized(&self, b: PictureBox, source_time: Time, zoom: f64) -> PictureBox {
        b.mapped(&self.warp(source_time, zoom), self.aspect)
    }

    /// A box of the stabilised picture where it is in the unstabilised one.
    pub fn unstabilized(&self, b: PictureBox, source_time: Time, zoom: f64) -> PictureBox {
        b.mapped(&self.warp(source_time, zoom).inverse(), self.aspect)
    }
}

pub struct Stabilizer;

impl Stabilizer {
    /// How long (seconds) the smoothing reaches at smoothness 100 (one standard deviation).
    pub const LONGEST_SMOOTHING: f64 = 2.0;

    /// The smoothing's standard deviation in frames for a smoothness and frame length.
    pub fn sigma_frames(smoothness: f64, frame_seconds: f64) -> f64 {
        if frame_seconds <= 0.0 || smoothness <= 0.0 { return 0.0; }
        smoothness.min(100.0) / 100.0 * Self::LONGEST_SMOOTHING / frame_seconds
    }

    /// Values smoothed with a Gaussian of `sigma` samples. The ends are mirrored through the end value, so a steady
    /// pan stays exactly as it is up to the last frame.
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
        (0..n)
            .map(|i| {
                let (mut sum, mut total) = (values[i] * weights[0], weights[0]);
                for (k, w) in weights.iter().enumerate().skip(1) {
                    sum += (at(i as i64 - k as i64) + at(i as i64 + k as i64)) * w;
                    total += 2.0 * w;
                }
                sum / total
            })
            .collect()
    }

    /// A camera path smoothed number by number.
    pub fn smooth_path(path: &[CameraPose], sigma: f64) -> Vec<CameraPose> {
        let pick = |f: fn(&CameraPose) -> f64| Self::smooth(&path.iter().map(f).collect::<Vec<_>>(), sigma);
        let (x, y, a, s) = (pick(|p| p.x), pick(|p| p.y), pick(|p| p.angle), pick(|p| p.log_scale));
        (0..path.len()).map(|i| CameraPose::new(x[i], y[i], a[i], s[i])).collect()
    }

    /// The zoom about the centre (≥ 1) that keeps the whole frame covered once `correction` is applied to a picture
    /// `aspect` wide and 1 high; infinity when no zoom can (it was moved further than half the frame).
    pub fn required_zoom(correction: &CameraPose, aspect: f64) -> f64 {
        let back = correction.inverse();
        let turn = CameraPose::turn(back.angle, back.log_scale);
        let w = (back.x, back.y);
        let halves = (aspect / 2.0, 0.5);
        let (mut upper, mut lower) = (1.0f64, 0.0f64);
        for corner in [(-halves.0, -halves.1), (halves.0, -halves.1), (-halves.0, halves.1), (halves.0, halves.1)] {
            let u = turn.apply(corner.0, corner.1);
            for (uc, wc, h) in [(u.0, w.0, halves.0), (u.1, w.1, halves.1)] {
                if uc.abs() < 1e-12 {
                    if wc.abs() > h + 1e-12 { return f64::INFINITY; }
                    continue;
                }
                let (k1, k2) = ((-h - wc) / uc, (h - wc) / uc);
                upper = upper.min(k1.max(k2));
                lower = lower.max(k1.min(k2));
            }
        }
        if upper <= 1e-9 || upper < lower - 1e-12 { return f64::INFINITY; }
        1.0 / upper
    }

    /// Each frame's correction and the zoom for an analysis and a clip's choices.
    pub fn solve(analysis: &MotionAnalysis, mode: StabilizationMode, smoothness: f64, max_zoom: f64) -> StabilizationSolution {
        let path = analysis.path();
        let aspect = if analysis.aspect > 0.0 && analysis.aspect.is_finite() { analysis.aspect } else { 16.0 / 9.0 };
        if path.is_empty() {
            return StabilizationSolution { times: analysis.times.clone(), corrections: vec![], zoom: 1.0, edges_show: false, aspect };
        }
        let frame_seconds = Self::frame_seconds(&analysis.times);
        let target: Vec<CameraPose> = match mode {
            StabilizationMode::Smooth => Self::smooth_path(&path, Self::sigma_frames(smoothness, frame_seconds)),
            StabilizationMode::NoMotion => {
                // Held at the camera's average place: the least zoom on the whole.
                let n = path.len() as f64;
                let mean = CameraPose::new(path.iter().map(|p| p.x).sum::<f64>() / n, path.iter().map(|p| p.y).sum::<f64>() / n,
                    path.iter().map(|p| p.angle).sum::<f64>() / n, path.iter().map(|p| p.log_scale).sum::<f64>() / n);
                vec![mean; path.len()]
            }
        };
        let limit = (if max_zoom.is_finite() { max_zoom } else { Stabilization::DEFAULT_MAX_ZOOM }).max(1.0);
        let correction = |i: usize, share: f64| path[i].interpolated(&target[i], share).composed_after(&path[i].inverse());
        // How much of each frame's correction fits inside the zoom limit (1 all of it).
        let mut shares = vec![1.0; path.len()];
        for (i, share) in shares.iter_mut().enumerate() {
            if Self::required_zoom(&correction(i, 1.0), aspect) > limit {
                let (mut low, mut high) = (0.0, 1.0);
                for _ in 0..24 {
                    let mid = (low + high) / 2.0;
                    if Self::required_zoom(&correction(i, mid), aspect) <= limit { low = mid } else { high = mid }
                }
                *share = low;
            }
        }
        // Eased in and out over nearby frames, never above what a frame allows.
        if shares.iter().any(|s| *s < 1.0) {
            let reach = ((Self::sigma_frames(smoothness.max(25.0), frame_seconds) / 2.0).round() as usize).max(1);
            let n = shares.len();
            let window = |v: &[f64], i: usize| v[i.saturating_sub(reach)..=(i + reach).min(n - 1)].to_vec();
            let lowest: Vec<f64> = (0..n).map(|i| window(&shares, i).into_iter().fold(1.0, f64::min)).collect();
            shares = (0..n).map(|i| { let w = window(&lowest, i); w.iter().sum::<f64>() / w.len() as f64 }).collect();
        }
        let corrections: Vec<CameraPose> = (0..path.len()).map(|i| correction(i, shares[i])).collect();
        let needed = corrections.iter().map(|c| Self::required_zoom(c, aspect)).fold(1.0, f64::max);
        StabilizationSolution { times: analysis.times.clone(), corrections, zoom: needed.min(limit),
            edges_show: needed > limit + 1e-6, aspect }
    }

    /// The usual length of a frame in seconds (the median gap), 1/30 when unknown.
    pub fn frame_seconds(times: &[Time]) -> f64 {
        let mut gaps: Vec<f64> = times.windows(2).map(|w| (w[1] - w[0]).as_seconds()).filter(|g| *g > 0.0).collect();
        if gaps.is_empty() { return 1.0 / 30.0; }
        gaps.sort_by(|a, b| a.total_cmp(b));
        gaps[gaps.len() / 2]
    }
}

// MARK: - Measuring the motion

/// The longer side, in pixels, of the frames the motion is measured on (as the iPad's).
pub const READING_SIZE: u32 = 480;

/// How the picture moves from each frame to the next over a stretch of media time. `source` hands out upright
/// frames (`FrameRequest::analysis(READING_SIZE)`).
pub fn measure_motion(source: &mut dyn FrameSource, media_id: Id, range: TimeRange, cancel: &Cancel,
                      progress: &mut dyn FnMut(f64)) -> AnalysisResult<MotionAnalysis> {
    let info = source.info();
    let mut times = vec![];
    let mut steps = vec![];
    let mut previous: Option<Pyramid> = None;
    frames::for_each_frame(source, range, cancel, |frame| {
        let pyramid = Pyramid::new(Gray::from_picture(&frame), 4);
        if times.last().is_some_and(|t| *t >= frame.time) { return Ok(true); }
        times.push(frame.time);
        steps.push(match &previous { Some(before) => motion(before, &pyramid).unwrap_or(CameraPose::IDENTITY), None => CameraPose::IDENTITY });
        previous = Some(pyramid);
        progress(frames::fraction(frame.time, range));
        Ok(true)
    })?;
    if times.is_empty() { return Err(AnalysisError::Unreadable("No frames could be read from the clip.".into())); }
    let aspect = if info.aspect > 0.0 { info.aspect } else { info.width as f64 / info.height.max(1) as f64 };
    Ok(MotionAnalysis { id: Id::new(), media_id, source_range: range, aspect, times, steps })
}

/// How the content moved from `previous` to `current`, in picture heights from the centre: corners followed both
/// ways, the move, turn and resize most of them agree on (so a person walking through doesn't count), else the
/// whole picture's shift.
pub fn motion(previous: &Pyramid, current: &Pyramid) -> Option<CameraPose> {
    let base = previous.base();
    let (w, h) = (base.width as f64, base.height as f64);
    let centred = |p: (f32, f32)| ((p.0 as f64 - (w - 1.0) / 2.0) / h, (p.1 as f64 - (h - 1.0) / 2.0) / h);
    let shift = flow::global_shift(previous, current, 4);
    let margin = 8.0;
    let points = flow::corners(&previous.levels[0], (margin, margin, w as f32 - margin, h as f32 - margin), 10, 7);
    let mut from = vec![];
    let mut to = vec![];
    for p in points {
        let Some(q) = flow::follow(previous, current, p, shift) else { continue };
        // Followed back to where it started, or it isn't trusted.
        let Some(back) = flow::follow(current, previous, q, (p.0 - q.0, p.1 - q.1)) else { continue };
        if (back.0 - p.0).hypot(back.1 - p.1) > 0.75 { continue; }
        from.push(centred(p));
        to.push(centred(q));
    }
    let pose = if from.len() >= 3 { consensus(&from, &to, 1.0 / h) } else { None };
    let pose = pose.or_else(|| (shift != (0.0, 0.0)).then(|| CameraPose::shift(shift.0 as f64 / h, shift.1 as f64 / h)))?;
    plausible(&pose).then_some(pose)
}

/// The change most point pairs agree on to within `tolerance`: pairs of pairs tried (a fixed sequence, so the same
/// frames always give the same answer), the best refitted to all that agree.
fn consensus(from: &[(f64, f64)], to: &[(f64, f64)], tolerance: f64) -> Option<CameraPose> {
    let n = from.len();
    let agreeing = |pose: &CameraPose| -> Vec<usize> {
        (0..n).filter(|&i| { let p = pose.apply(from[i].0, from[i].1); (p.0 - to[i].0).hypot(p.1 - to[i].1) <= tolerance }).collect()
    };
    let mut best: Vec<usize> = vec![];
    let mut seed = 0x2545_f491_4f6c_dd1du64;
    for _ in 0..80 {
        seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17;
        let i = (seed % n as u64) as usize;
        let j = ((seed >> 32) % n as u64) as usize;
        if i == j { continue; }
        let Some(pose) = CameraPose::fit(&[from[i], from[j]], &[to[i], to[j]]) else { continue };
        if !plausible(&pose) { continue; }
        let agree = agreeing(&pose);
        if agree.len() > best.len() { best = agree; }
    }
    if best.len() < 3 || best.len() * 3 < n { return None; }
    let pick = |v: &[(f64, f64)], idx: &[usize]| idx.iter().map(|&i| v[i]).collect::<Vec<_>>();
    let mut pose = CameraPose::fit(&pick(from, &best), &pick(to, &best))?;
    // Once more with the points that agree with the refitted change.
    let again = agreeing(&pose);
    if again.len() >= 3 { pose = CameraPose::fit(&pick(from, &again), &pick(to, &again))?; }
    Some(pose)
}

/// A frame-to-frame move that a camera can make (a failed match can give wild numbers).
fn plausible(p: &CameraPose) -> bool {
    p.is_finite() && p.x.abs() < 0.5 && p.y.abs() < 0.5 && p.angle.abs() < 0.35 && p.log_scale.abs() < 0.3
}

// MARK: - The library of analyses

/// The analyses of open projects (in each project's Analysis folder as `<id>.motion`) and their solved corrections,
/// for the picture renderer. Safe from any thread.
#[derive(Default)]
pub struct StabilizationLibrary {
    state: Mutex<LibraryState>,
}

#[derive(Default)]
struct LibraryState {
    analyses: HashMap<Id, MotionAnalysis>,
    folders: Vec<PathBuf>,
    missing: std::collections::HashSet<Id>,
    solutions: HashMap<(Id, StabilizationMode, u64, u64), StabilizationSolution>,
}

impl StabilizationLibrary {
    pub const FOLDER_NAME: &'static str = "Analysis";

    pub fn shared() -> &'static StabilizationLibrary {
        static SHARED: OnceLock<StabilizationLibrary> = OnceLock::new();
        SHARED.get_or_init(StabilizationLibrary::default)
    }

    /// A project's folder of analysis files.
    pub fn folder(project_folder: &Path) -> PathBuf { project_folder.join(Self::FOLDER_NAME) }
    pub fn file(id: Id, folder: &Path) -> PathBuf { folder.join(format!("{id}.motion")) }

    /// Analyses in this folder can be found from now on.
    pub fn register(&self, folder: &Path) {
        let mut s = self.state.lock().unwrap();
        if !s.folders.iter().any(|f| f == folder) { s.folders.push(folder.to_path_buf()); }
        s.missing.clear();
    }

    /// Keeps an analysis in memory and writes it to the folder.
    pub fn save(&self, analysis: &MotionAnalysis, folder: &Path) -> std::io::Result<()> {
        std::fs::create_dir_all(folder)?;
        let path = Self::file(analysis.id, folder);
        let partial = path.with_extension("motion.partial");
        std::fs::write(&partial, analysis.encoded())?;
        std::fs::rename(&partial, &path)?;
        let mut s = self.state.lock().unwrap();
        s.analyses.insert(analysis.id, analysis.clone());
        s.missing.remove(&analysis.id);
        if !s.folders.iter().any(|f| f == folder) { s.folders.push(folder.to_path_buf()); }
        Ok(())
    }

    pub fn analysis(&self, id: Id) -> Option<MotionAnalysis> {
        let folders = {
            let s = self.state.lock().unwrap();
            if let Some(a) = s.analyses.get(&id) { return Some(a.clone()); }
            if s.missing.contains(&id) { return None; }
            s.folders.clone()
        };
        for folder in folders {
            if let Some(a) = std::fs::read(Self::file(id, &folder)).ok().and_then(|b| MotionAnalysis::decode(&b).ok()) {
                if a.id == id {
                    self.state.lock().unwrap().analyses.insert(id, a.clone());
                    return Some(a);
                }
            }
        }
        self.state.lock().unwrap().missing.insert(id);
        None
    }

    /// An analysis already made of the same file that covers a stretch of it (a clip cut from an analysed one needs
    /// no new analysis).
    pub fn analysis_covering(&self, media_id: Id, range: TimeRange) -> Option<MotionAnalysis> {
        self.state.lock().unwrap().analyses.values().find(|a| a.covers(media_id, range)).cloned()
    }

    /// The corrections for a clip's stabilisation; None while its analysis can't be found (the clip is then drawn
    /// unsteadied).
    pub fn solution(&self, s: &Stabilization) -> Option<StabilizationSolution> {
        let key = (s.analysis_id, s.mode, s.smoothness.to_bits(), s.max_zoom.to_bits());
        if let Some(known) = self.state.lock().unwrap().solutions.get(&key) { return Some(known.clone()); }
        let analysis = self.analysis(s.analysis_id)?;
        let solved = Stabilizer::solve(&analysis, s.mode, s.smoothness, s.max_zoom);
        let mut st = self.state.lock().unwrap();
        // A slider being dragged makes many: only the latest few are kept.
        if st.solutions.len() > 16 { st.solutions.clear(); }
        st.solutions.insert(key, solved.clone());
        Some(solved)
    }
}

// MARK: - Edits and the steps around them

/// Sets or (None) removes a clip's stabilisation. Only for video clips on a video track; numbers are kept inside
/// their ranges. (Project.setStabilization on the iPad; here until the Rust core has the type.)
pub fn set_stabilization(project: &mut Project, stabilization: Option<Stabilization>, clip_id: Id) -> Result<(), EditError> {
    let (t, c) = project.locate(clip_id).ok_or(EditError::NoSuchClip)?;
    if project.tracks[t].locked { return Err(EditError::TrackLocked); }
    let is_video = project.media_item(project.tracks[t].clips[c].media_id).is_some_and(|m| m.kind == MediaKind::Video);
    if project.tracks[t].kind != TrackKind::Video || !is_video { return Err(EditError::WrongTrackKind); }
    project.tracks[t].clips[c].stabilization = stabilization.map(|s| serde_json::to_value(s.clamped()).expect("encodes"));
    Ok(())
}

/// Whether a stabilised clip now plays media its analysis doesn't cover (it was trimmed longer): the screens can
/// offer to analyse it again. False for clips without stabilisation.
pub fn stabilization_needs_analysis(project: &Project, clip_id: Id) -> bool {
    let Some(clip) = project.clip(clip_id) else { return false };
    let Some(s) = Stabilization::of(clip) else { return false };
    let slack = project.frame();
    clip.source_start + slack < s.source_range.start || clip.source_range().end() > s.source_range.end() + slack
}

/// The stretch of media a clip's analysis reads: a second either side of what it plays, so a small trim later needs
/// no new analysis. None for a clip that isn't video.
pub fn analysis_range(project: &Project, clip_id: Id) -> Option<(Id, TimeRange)> {
    let clip = project.clip(clip_id)?;
    let item = project.media_item(clip.media_id).filter(|m| m.kind == MediaKind::Video)?;
    let handle = Time(Time::PER_SECOND);
    let start = (clip.source_start - handle).max(Time::ZERO);
    let end = (clip.source_range().end() + handle).min(item.duration);
    Some((item.id, TimeRange::new(start, (end - start).max(Time::ZERO))))
}

/// Measures a clip's motion in the background (reusing an analysis of the same file that covers it), saved in
/// `analysis_folder`. Then `stabilization_for` and `set_stabilization` put it on the clip as one undo step.
pub fn stabilize_job(project: &Project, clip_id: Id, media_path: PathBuf, analysis_folder: PathBuf) -> AnalysisResult<Job<MotionAnalysis>> {
    let (media_id, range) = analysis_range(project, clip_id).ok_or(AnalysisError::NoVideo)?;
    let clip_range = project.clip(clip_id).map(|c| c.source_range()).ok_or(AnalysisError::NoVideo)?;
    let library = StabilizationLibrary::shared();
    library.register(&analysis_folder);
    if let Some(known) = library.analysis_covering(media_id, clip_range) { return Ok(Job::spawn("Stabilise", move |_, _| Ok(known))); }
    Ok(Job::spawn("Stabilise", move |cancel, report| {
        let mut source = frames::open_video(&media_path, FrameRequest::analysis(READING_SIZE))?;
        let measured = measure_motion(source.as_mut(), media_id, range, cancel, report)?;
        library.save(&measured, &analysis_folder).map_err(|e| AnalysisError::Failed(format!("Couldn't save the analysis: {e}")))?;
        Ok(measured)
    }))
}

/// A clip's stabilisation from an analysis, with auto-scale's zoom.
pub fn stabilization_for(analysis: &MotionAnalysis, clip_id: Id, mode: StabilizationMode, smoothness: f64) -> Stabilization {
    let mut s = Stabilization { mode, smoothness, ..Stabilization::new(analysis.id, clip_id, analysis.source_range) }.clamped();
    s.crop = Stabilizer::solve(analysis, s.mode, s.smoothness, s.max_zoom).zoom;
    s.clamped()
}

/// A setting changed (smoothness, mode, auto-scale, crop, zoom limit) without a new analysis: kept in range, and with
/// auto-scale the zoom follows.
pub fn adjusted(s: Stabilization, change: impl FnOnce(&mut Stabilization)) -> Stabilization {
    let mut s = s;
    change(&mut s);
    let mut s = s.clamped();
    if s.auto_scale {
        if let Some(solution) = StabilizationLibrary::shared().solution(&s) { s.crop = solution.zoom; }
    }
    s.clamped()
}

// MARK: - Base64 (as Foundation writes Data in JSON)

const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn base64_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
        for k in 0..4 {
            if k <= chunk.len() { out.push(ALPHABET[(n >> (18 - 6 * k) & 63) as usize] as char) } else { out.push('=') }
        }
    }
    out
}

pub fn base64_decode(text: &str) -> Option<Vec<u8>> {
    let text = text.as_bytes();
    if !text.len().is_multiple_of(4) { return None; }
    let value = |c: u8| ALPHABET.iter().position(|a| *a == c).map(|v| v as u32);
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    for (q, quad) in text.chunks(4).enumerate() {
        let pads = quad.iter().rev().take_while(|c| **c == b'=').count();
        if pads > 2 || (pads > 0 && q + 1 != text.len() / 4) { return None; }
        let mut n = 0u32;
        for (k, c) in quad.iter().enumerate() {
            n |= if k >= 4 - pads { 0 } else { value(*c)? } << (18 - 6 * k);
        }
        out.extend_from_slice(&[(n >> 16) as u8, (n >> 8) as u8, n as u8][..3 - pads]);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::flow::tests::{gray, texture};
    use crate::analysis::frames::{Picture, VecSource};

    fn s(x: f64) -> Time { Time::seconds(x) }
    fn gap() -> Time { editor_core::FrameRate::FPS30.frame() }

    /// Frames 1/30 s apart from `start`, each moved by `step(i)` (as the Swift tests' helper).
    fn analysis(frames: usize, start: Time, aspect: f64, step: impl Fn(usize) -> CameraPose) -> MotionAnalysis {
        let times = (0..frames).map(|i| start + Time(gap().0 * i as i64)).collect();
        let steps = (0..frames).map(|i| if i == 0 { CameraPose::IDENTITY } else { step(i) }).collect();
        MotionAnalysis { id: Id::new(), media_id: Id::new(), source_range: TimeRange::new(start, Time(gap().0 * frames as i64)),
            aspect, times, steps }
    }

    fn assert_pose(a: CameraPose, b: CameraPose, accuracy: f64) {
        assert!((a.x - b.x).abs() <= accuracy, "x {a:?} {b:?}");
        assert!((a.y - b.y).abs() <= accuracy, "y {a:?} {b:?}");
        assert!((a.angle - b.angle).abs() <= accuracy, "angle {a:?} {b:?}");
        assert!((a.log_scale - b.log_scale).abs() <= accuracy, "scale {a:?} {b:?}");
    }

    // The Swift tests (Core/Tests/EditorCoreTests/StabilizeTests.swift), with the same numbers.

    #[test]
    fn poses_compose_invert_and_fit() {
        let a = CameraPose::new(0.1, -0.2, 0.3, 1.2f64.ln());
        let b = CameraPose::new(-0.05, 0.07, -0.1, 0.9f64.ln());
        let p = (0.3, -0.4);
        let ab = a.composed_after(&b).apply(p.0, p.1);
        let step = b.apply(p.0, p.1);
        let then = a.apply(step.0, step.1);
        assert!((ab.0 - then.0).abs() < 1e-12 && (ab.1 - then.1).abs() < 1e-12);
        assert_pose(a.composed_after(&a.inverse()), CameraPose::IDENTITY, 1e-12);
        assert_pose(a.inverse().composed_after(&a), CameraPose::IDENTITY, 1e-12);
        let turned = CameraPose::turn(std::f64::consts::FRAC_PI_2, 0.0).apply(1.0, 0.0);
        assert!(turned.0.abs() < 1e-12 && (turned.1 - 1.0).abs() < 1e-12);
        let from = [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0), (0.2, 0.1)];
        let to: Vec<(f64, f64)> = from.iter().map(|p| a.apply(p.0, p.1)).collect();
        assert_pose(CameraPose::fit(&from, &to).unwrap(), a, 1e-9);
        assert!(CameraPose::fit(&[(0.0, 0.0)], &[(1.0, 1.0)]).is_none());
        assert!(CameraPose::fit(&[(0.0, 0.0), (0.0, 0.0)], &[(1.0, 1.0), (2.0, 2.0)]).is_none());
    }

    #[test]
    fn pixel_affine_matches_the_pose() {
        let pose = CameraPose::new(0.05, 0.1, 0.2, 1.1f64.ln());
        let m = pose.pixel_affine(960.0, 540.0, 1080.0);
        let d = pose.pixel_affine_y_down(960.0, 540.0, 1080.0);
        for (px, py) in [(0.0, 0.0), (1920.0, 1080.0), (300.0, 900.0)] {
            let (cx, cy) = (m[0] * px + m[2] * py + m[4], m[1] * px + m[3] * py + m[5]);
            let p = pose.apply((px - 960.0) / 1080.0, -(py - 540.0) / 1080.0);
            assert!((cx - (960.0 + 1080.0 * p.0)).abs() < 1e-6);
            assert!((cy - (540.0 - 1080.0 * p.1)).abs() < 1e-6);
            // y down: the same pose straight on the rows.
            let q = pose.apply((px - 960.0) / 1080.0, (py - 540.0) / 1080.0);
            assert!((d[0] * px + d[2] * py + d[4] - (960.0 + 1080.0 * q.0)).abs() < 1e-6);
            assert!((d[1] * px + d[3] * py + d[5] - (540.0 + 1080.0 * q.1)).abs() < 1e-6);
        }
        assert!((CameraPose::shift(0.0, 0.1).pixel_affine(0.0, 0.0, 1000.0)[5] + 100.0).abs() < 1e-9);
    }

    #[test]
    fn path_adds_up_steps() {
        let a = analysis(5, Time::ZERO, 16.0 / 9.0, |_| CameraPose::shift(0.01, 0.0));
        let xs: Vec<f64> = a.path().iter().map(|p| (p.x * 1000.0).round() / 1000.0).collect();
        assert_eq!(xs, vec![0.0, 0.01, 0.02, 0.03, 0.04]);
        let broken = analysis(3, Time::ZERO, 16.0 / 9.0, |i| CameraPose::shift(if i == 1 { f64::NAN } else { 0.01 }, 0.0));
        assert!((broken.path().last().unwrap().x - 0.01).abs() < 1e-12);
    }

    #[test]
    fn smoothing_keeps_a_pan_and_removes_shake() {
        let line: Vec<f64> = (0..50).map(|i| 0.3 + 0.02 * i as f64).collect();
        for (a, b) in Stabilizer::smooth(&line, 8.0).iter().zip(&line) { assert!((a - b).abs() < 1e-12); }
        let shaky: Vec<f64> = line.iter().enumerate().map(|(i, v)| v + if i % 2 == 0 { 0.01 } else { -0.01 }).collect();
        let smoothed = Stabilizer::smooth(&shaky, 4.0);
        for i in 10..40 { assert!((smoothed[i] - line[i]).abs() < 0.001); }
        assert_eq!(Stabilizer::smooth(&shaky, 0.0), shaky);
        assert_eq!(Stabilizer::smooth(&[1.0, 2.0], 5.0), vec![1.0, 2.0]);
        assert_eq!(Stabilizer::sigma_frames(0.0, 1.0 / 30.0), 0.0);
        assert!((Stabilizer::sigma_frames(100.0, 1.0 / 30.0) - 60.0).abs() < 1e-9);
    }

    #[test]
    fn required_zoom() {
        let aspect = 16.0 / 9.0;
        assert!((Stabilizer::required_zoom(&CameraPose::IDENTITY, aspect) - 1.0).abs() < 1e-12);
        assert!((Stabilizer::required_zoom(&CameraPose::shift(0.0, 0.1), aspect) - 1.0 / 0.8).abs() < 1e-9);
        assert!((Stabilizer::required_zoom(&CameraPose::shift(0.1, 0.0), aspect) - (aspect / 2.0) / (aspect / 2.0 - 0.1)).abs() < 1e-9);
        assert!((Stabilizer::required_zoom(&CameraPose::turn(0.0, 1.25f64.ln()), aspect) - 1.0).abs() < 1e-9);
        assert!((Stabilizer::required_zoom(&CameraPose::turn(0.0, 0.8f64.ln()), aspect) - 1.25).abs() < 1e-9);
        let turn = CameraPose::turn(0.05, 0.0);
        let zoom = Stabilizer::required_zoom(&turn, aspect);
        assert!(zoom > 1.0);
        let back = CameraPose::turn(0.0, zoom.ln()).composed_after(&turn).inverse();
        let mut worst = 0.0f64;
        for c in [(-aspect / 2.0, -0.5), (aspect / 2.0, -0.5), (-aspect / 2.0, 0.5), (aspect / 2.0, 0.5)] {
            let p = back.apply(c.0, c.1);
            worst = worst.max((p.0.abs() / (aspect / 2.0)).max(p.1.abs() / 0.5));
        }
        assert!((worst - 1.0).abs() < 1e-9);
        assert_eq!(Stabilizer::required_zoom(&CameraPose::shift(0.0, 0.6), aspect), f64::INFINITY);
    }

    #[test]
    fn solve_smooths_shake_and_keeps_pan() {
        let a = analysis(120, Time::ZERO, 16.0 / 9.0, |i| CameraPose::shift(0.004 + if i % 2 == 0 { 0.006 } else { -0.006 }, 0.0));
        let none = Stabilizer::solve(&a, StabilizationMode::Smooth, 0.0, 1.5);
        assert!(none.corrections.iter().all(|c| c.x.abs() < 1e-12));
        assert!((none.zoom - 1.0).abs() < 1e-9);
        let sol = Stabilizer::solve(&a, StabilizationMode::Smooth, 30.0, 1.5);
        assert_eq!(sol.corrections.len(), 120);
        let corrected: Vec<f64> = a.path().iter().zip(&sol.corrections).map(|(p, c)| c.composed_after(p).x).collect();
        for i in 30..90 { assert!((corrected[i + 1] - corrected[i] - 0.004).abs() < 0.0015); }
        assert!(sol.zoom > 1.0 && sol.zoom < 1.1);
        assert!(!sol.edges_show);
        for c in &sol.corrections { assert!(Stabilizer::required_zoom(c, sol.aspect) <= sol.zoom + 1e-9); }
        let mid = sol.correction(Time(a.times[10].0 + gap().0 / 2));
        assert!((mid.x - (sol.corrections[10].x + sol.corrections[11].x) / 2.0).abs() < 1e-12);
        assert_eq!(sol.correction(-s(1.0)), sol.corrections[0]);
        assert_eq!(sol.correction(s(100.0)), *sol.corrections.last().unwrap());
    }

    #[test]
    fn no_motion_and_the_zoom_limit() {
        let drift = analysis(60, Time::ZERO, 16.0 / 9.0, |_| CameraPose::shift(0.0, 0.002));
        let held = Stabilizer::solve(&drift, StabilizationMode::NoMotion, 50.0, 2.0);
        let still: Vec<CameraPose> = drift.path().iter().zip(&held.corrections).map(|(p, c)| c.composed_after(p)).collect();
        for pose in &still { assert!((pose.y - still[0].y).abs() < 1e-9); }
        assert!(!held.edges_show);
        let wild = analysis(90, Time::ZERO, 16.0 / 9.0, |i| CameraPose::shift(0.0, if i % 10 == 0 { 0.15 } else { -0.015 }));
        let limited = Stabilizer::solve(&wild, StabilizationMode::NoMotion, 50.0, 1.1);
        assert!(limited.zoom <= 1.1 + 1e-9);
        for c in &limited.corrections { assert!(Stabilizer::required_zoom(c, limited.aspect) <= 1.1 + 1e-6); }
        assert!(limited.corrections.iter().any(|c| c.y.abs() > 1e-4));
    }

    #[test]
    fn boxes_through_the_correction() {
        let a = analysis(3, Time::ZERO, 16.0 / 9.0, |_| CameraPose::shift(0.1, 0.0));
        let sol = Stabilizer::solve(&a, StabilizationMode::NoMotion, 0.0, 2.0);
        let b = PictureBox { center_x: 0.1, center_y: -0.2, width: 0.2, height: 0.1 };
        let there = sol.stabilized(b, a.times[2], 1.2);
        let back = sol.unstabilized(there, a.times[2], 1.2);
        assert!((back.center_x - b.center_x).abs() < 1e-12 && (back.center_y - b.center_y).abs() < 1e-12);
        assert!((there.width - 0.24).abs() < 1e-12);
        let moved = b.mapped(&CameraPose::shift(0.16, 0.0), 1.6);
        assert!((moved.center_x - 0.2).abs() < 1e-12);
    }

    #[test]
    fn file_round_trip() {
        let a = analysis(40, s(2.0), 16.0 / 9.0, |i| CameraPose::new(0.001 * i as f64, -0.002, 0.0005, 0.0001));
        let bytes = a.encoded();
        let back = MotionAnalysis::decode(&bytes).unwrap();
        assert_eq!((back.id, back.media_id, back.source_range, &back.times), (a.id, a.media_id, a.source_range, &a.times));
        for (x, y) in back.steps.iter().zip(&a.steps) { assert_pose(*x, *y, 1e-6); }
        assert!(bytes.len() < 400 + 40 * 40);
        // The keys as the iPad writes them.
        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        for key in ["aspect", "format", "id", "mediaID", "sourceRange", "steps", "times"] { assert!(json.get(key).is_some(), "{key}"); }
        let mut newer = json.clone();
        newer["format"] = serde_json::json!(2);
        assert_eq!(MotionAnalysis::decode(&serde_json::to_vec(&newer).unwrap()), Err(MotionFileError::NewerFormat(2)));
        let mut damaged = json;
        damaged["times"] = serde_json::json!(base64_encode(&[1, 2, 3]));
        assert_eq!(MotionAnalysis::decode(&serde_json::to_vec(&damaged).unwrap()), Err(MotionFileError::Damaged));
        assert!(a.covers(a.media_id, TimeRange::new(s(2.5), s(0.5))));
        assert!(!a.covers(a.media_id, TimeRange::new(s(1.0), s(1.0))));
        assert!(!a.covers(Id::new(), TimeRange::new(s(2.5), s(0.5))));
    }

    #[test]
    fn reads_a_file_the_ipad_wrote() {
        // Written by MotionAnalysis.encoded() in Swift: two frames, the second moved 0.25 right and 0.5 down.
        let text = r#"{"aspect":1.7777777777777777,"format":1,"id":"11111111-2222-3333-4444-555555555555","mediaID":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","sourceRange":{"duration":705600000,"start":0},"steps":"AAAAAAAAAAAAAAAAAAAAAAAAgD4AAAA\/AAAAAAAAAAA=","times":"AAAAAAAAAABAKg0BAAAAAA=="}"#;
        let a = MotionAnalysis::decode(text.as_bytes()).unwrap();
        assert_eq!(a.times, vec![Time(0), Time(17_640_000)]);
        assert_eq!(a.steps[1], CameraPose::shift(0.25, 0.5));
        assert_eq!(a.id.to_string(), "11111111-2222-3333-4444-555555555555");
        assert_eq!(base64_encode(b"hello"), "aGVsbG8=");
        assert_eq!(base64_decode("aGVsbG8="), Some(b"hello".to_vec()));
        assert_eq!(base64_decode("aGV=sbG8"), None);
        assert_eq!(base64_decode(""), Some(vec![]));
    }

    #[test]
    fn clip_setting_and_edits() {
        let mut p = Project::new("Stabilise");
        let item = editor_core::MediaItem { id: Id::new(), name: "Clip".into(), kind: MediaKind::Video, file_name: "a.mov".into(),
            duration: s(10.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        let picture = editor_core::MediaItem { id: Id::new(), kind: MediaKind::Image, duration: Time::ZERO, ..item.clone() };
        p.media.push(item.clone());
        p.media.push(picture.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, Time::ZERO, editor_core::PlaceMode::NearestFree, false).unwrap();
        let mut stab = Stabilization::new(Id::new(), clip.id, clip.source_range());
        stab.smoothness = 500.0;
        stab.crop = 0.5;
        set_stabilization(&mut p, Some(stab), clip.id).unwrap();
        let set = Stabilization::of(p.clip(clip.id).unwrap()).unwrap();
        assert_eq!((set.smoothness, set.crop), (100.0, 1.0));
        // The project file keeps it as the iPad writes it.
        let json = serde_json::to_value(&p.clip(clip.id).unwrap().stabilization).unwrap();
        for key in ["analysisID", "clipID", "sourceRange", "mode", "smoothness", "autoScale", "crop", "maxZoom"] { assert!(json.get(key).is_some(), "{key}"); }
        assert_eq!(json["mode"], "smooth");
        assert!(!stabilization_needs_analysis(&p, clip.id));
        let mut narrow = set;
        narrow.source_range = TimeRange::new(s(1.0), s(2.0));
        set_stabilization(&mut p, Some(narrow), clip.id).unwrap();
        assert!(stabilization_needs_analysis(&p, clip.id));
        set_stabilization(&mut p, None, clip.id).unwrap();
        assert!(p.clip(clip.id).unwrap().stabilization.is_none());
        let photo = p.insert(picture.id, v1, s(20.0), editor_core::PlaceMode::NearestFree, false).unwrap();
        assert_eq!(set_stabilization(&mut p, Some(stab), photo.id), Err(EditError::WrongTrackKind));
        let (media, range) = analysis_range(&p, clip.id).unwrap();
        assert_eq!((media, range.start, range.end()), (item.id, Time::ZERO, s(10.0)));
    }

    // Measuring motion on made-up frames.

    fn frame(w: usize, h: usize, time: Time, f: impl Fn(f64, f64) -> f64) -> Picture {
        let g = gray(w, h, f);
        let rgba = g.data.iter().flat_map(|v| { let v = *v as u8; [v, v, v, 255] }).collect();
        Picture { width: w as u32, height: h as u32, rgba, time, duration: gap() }
    }

    #[test]
    fn measures_a_camera_that_moves_turns_and_zooms() {
        // The camera's place at frame i: the content seen through it moves by `step` each frame.
        let (w, h) = (320usize, 180usize);
        let hh = h as f64;
        let truth: Vec<CameraPose> = (0..12).map(|i| {
            let i = i as f64;
            CameraPose::new(0.012 * i + 0.004 * (i * 1.7).sin(), -0.006 * i + 0.005 * (i * 2.3).cos(), 0.004 * (i * 0.9).sin(), 0.003 * i)
        }).collect();
        // A frame shows the texture moved by the camera's pose: picture point p shows texture at pose⁻¹(p).
        let frames: Vec<Picture> = truth.iter().enumerate().map(|(i, pose)| {
            let back = pose.inverse();
            frame(w, h, Time(gap().0 * i as i64), move |x, y| {
                let p = back.apply((x - (w as f64 - 1.0) / 2.0) / hh, (y - (hh - 1.0) / 2.0) / hh);
                texture(p.0 * hh + 400.0, p.1 * hh + 300.0)
            })
        }).collect();
        let mut source = VecSource::new(frames);
        let range = TimeRange::new(Time::ZERO, Time(gap().0 * 12));
        let media = Id::new();
        let mut last = 0.0;
        let a = measure_motion(&mut source, media, range, &Cancel::new(), &mut |p| last = p).unwrap();
        assert_eq!(a.steps.len(), 12);
        assert_eq!(a.media_id, media);
        assert!((a.aspect - 16.0 / 9.0).abs() < 1e-9);
        assert!(last > 0.9);
        for i in 1..12 {
            let want = truth[i].composed_after(&truth[i - 1].inverse());
            let got = a.steps[i];
            assert!((got.x - want.x).abs() < 0.002 && (got.y - want.y).abs() < 0.002, "step {i}: {got:?} vs {want:?}");
            assert!((got.angle - want.angle).abs() < 0.002 && (got.log_scale - want.log_scale).abs() < 0.002, "step {i}: {got:?} vs {want:?}");
        }
        // The camera's path comes back to within a few thousandths of a picture height after twelve frames.
        let end = a.path()[11];
        assert!((end.x - truth[11].x).abs() < 0.01 && (end.y - truth[11].y).abs() < 0.01, "{end:?} {:?}", truth[11]);
    }

    #[test]
    fn a_moving_square_on_a_still_background_is_not_camera_motion() {
        // A bright textured square crosses a still background: the camera didn't move.
        let (w, h) = (320usize, 180usize);
        let frames: Vec<Picture> = (0..8).map(|i| {
            let left = 40.0 + 6.0 * i as f64;
            frame(w, h, Time(gap().0 * i as i64), move |x, y| {
                if (left..left + 50.0).contains(&x) && (60.0..110.0).contains(&y) { 255.0 - texture(x - left, y) * 0.5 } else { texture(x, y) }
            })
        }).collect();
        let mut source = VecSource::new(frames);
        let a = measure_motion(&mut source, Id::new(), TimeRange::new(Time::ZERO, Time(gap().0 * 8)), &Cancel::new(), &mut |_| {}).unwrap();
        for step in &a.steps { assert!(step.x.abs() < 0.002 && step.y.abs() < 0.002, "{step:?}"); }
        // Solving a still camera needs no zoom.
        let sol = Stabilizer::solve(&a, StabilizationMode::Smooth, 50.0, 1.5);
        assert!(sol.zoom < 1.02);
    }
}
