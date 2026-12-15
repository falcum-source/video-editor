//! Scene edit detection, as in Core/Sources/EditorCore/SceneDetection.swift: finds the cuts between shots inside one
//! media file, so a clip of a finished video can be split into its shots, marked at them, or browsed shot by shot.
//!
//! The app reads the file's frames small and gives each one's colour make-up, as a histogram, to
//! `SceneSignalBuilder`. That turns them into a `SceneSignal`: per frame, how much the picture changed from the frame
//! before (`difference`), and whether the picture before it comes back soon after (`flash`, for camera flashes and
//! one-frame glitches, which are not cuts). `SceneSignal::cuts` decides, for any sensitivity, without reading again:
//! a frame is a cut when its change is at least a floor that falls as the sensitivity rises, larger than the frames
//! either side of it, well above the changes around it (about a second each side), and not a flash. Cuts closer
//! together than `minimum_shot` keep only the strongest, and none comes closer than that to the ends.

use crate::beats::range_between;
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};

/// How the cuts are chosen from a signal.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SceneDetectionSettings {
    /// 0 only the clearest cuts … 1 every likely one. 0.5 suits most footage.
    pub sensitivity: f64,
    /// No shot shorter than this (cuts closer together keep the strongest).
    pub minimum_shot: Time,
    /// Camera flashes and one-frame glitches are not cuts.
    pub suppress_flashes: bool,
}

impl Default for SceneDetectionSettings {
    fn default() -> Self { SceneDetectionSettings { sensitivity: 0.5, minimum_shot: Time::seconds(0.5), suppress_flashes: true } }
}

impl SceneDetectionSettings {
    /// The range offered for the minimum shot, in seconds.
    pub const MINIMUM_SHOT_RANGE: (f64, f64) = (0.0, 10.0);

    /// Numbers inside their ranges.
    pub fn clamped(&self) -> SceneDetectionSettings {
        SceneDetectionSettings {
            sensitivity: if self.sensitivity.is_finite() { self.sensitivity.clamp(0.0, 1.0) } else { 0.5 },
            minimum_shot: self.minimum_shot.max(Time::ZERO).min(Time::seconds(Self::MINIMUM_SHOT_RANGE.1)),
            suppress_flashes: self.suppress_flashes,
        }
    }
}

/// A cut between two shots: the media time of the new shot's first frame, and how big the change was (0…1).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct SceneCut {
    pub time: Time,
    pub strength: f64,
}

/// Per frame of a stretch of a media file: how much the picture changed from the frame before, and how close the
/// picture before it comes back soon after. Made by `SceneSignalBuilder`, saved by the app per media file.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SceneSignal {
    pub format: i64,
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    /// The stretch of the media read.
    pub range: TimeRange,
    /// How far ahead (and back) a flash is looked for.
    pub flash_window: Time,
    /// Each frame's media time, in order.
    pub times: Vec<Time>,
    /// Change from the frame before, 0 (the same) … 1 (nothing alike). 0 for the first frame.
    pub difference: Vec<f32>,
    /// The smallest change between the picture just before this frame and one within `flash_window` after it (or
    /// between this frame and one within `flash_window` before the frame before it). Low: a flash. 1 where nothing
    /// was there to compare.
    pub flash: Vec<f32>,
}

impl SceneSignal {
    pub const CURRENT_FORMAT: i64 = 1;

    pub fn count(&self) -> usize { self.times.len() }

    /// Whether it was read over all of a stretch of the media.
    pub fn covers(&self, wanted: TimeRange) -> bool { self.range.start <= wanted.start && self.range.end() >= wanted.end() }

    /// The cuts in a stretch of the media (all that was read when None), in time order.
    pub fn cuts(&self, settings: &SceneDetectionSettings, wanted: Option<TimeRange>) -> Vec<SceneCut> {
        let s = settings.clamped();
        let n = self.times.len().min(self.difference.len()).min(self.flash.len());
        if n <= 1 { return vec![]; }
        let floor = 0.5 - 0.38 * s.sensitivity; // 0.5 … 0.12
        let deviations = 7.0 - 4.0 * s.sensitivity; // 7 … 3
        let ratio = 4.0 - 2.2 * s.sensitivity; // 4 … 1.8
        // About a second each side, at whatever rate the frames were read.
        let span = ((self.times[n - 1].0 - self.times[0].0) as f64).max(1.0);
        let per_second = (n - 1) as f64 / (span / Time::PER_SECOND as f64);
        let reach = (per_second.round() as i64).max(4);
        let window = wanted.unwrap_or(self.range);
        let mut candidates = vec![];
        for i in 1..n {
            let d = self.difference[i] as f64;
            if d < floor || !(window.contains(self.times[i]) || self.times[i] == window.start) { continue; }
            // Bigger than the change of the frames either side (the earlier one wins a tie).
            let mut peak = true;
            for j in (i - 1).max(1)..=(n - 1).min(i + 1) {
                if j == i { continue; }
                let o = self.difference[j] as f64;
                if o > d || (o == d && j < i) { peak = false; break; }
            }
            if !peak { continue; }
            // Against the changes around it, leaving out its own and its two neighbours'.
            let (mut sum, mut squares, mut count) = (0.0, 0.0, 0.0);
            let lo = (i as i64 - reach).max(1) as usize;
            let hi = (n as i64 - 1).min(i as i64 + reach) as usize;
            for j in lo..=hi {
                if (j as i64 - i as i64).abs() <= 1 { continue; }
                let o = self.difference[j] as f64;
                sum += o;
                squares += o * o;
                count += 1.0;
            }
            if count > 0.0 {
                let mean = sum / count;
                let sd = (squares / count - mean * mean).max(0.0).sqrt();
                if !(d >= mean + deviations * sd.max(0.01) && d >= ratio * mean) { continue; }
            }
            if s.suppress_flashes && (self.flash[i] as f64) < 0.5 * d { continue; }
            candidates.push(SceneCut { time: self.times[i], strength: d });
        }
        // The strongest first; one too close to a stronger one, or to the ends, goes.
        candidates.sort_by(|a, b| {
            if a.strength != b.strength { b.strength.total_cmp(&a.strength) } else { a.time.cmp(&b.time) }
        });
        let gap = s.minimum_shot;
        let edge = gap.max(Time(1));
        let mut kept: Vec<SceneCut> = vec![];
        for c in candidates {
            if c.time - window.start < edge || window.end() - c.time < edge { continue; }
            if kept.iter().any(|k| (k.time - c.time).0.abs() < gap.0) { continue; }
            kept.push(c);
        }
        kept.sort_by_key(|c| c.time);
        kept
    }

    /// The shots between the cuts, covering the stretch asked about (all that was read when None).
    pub fn shots(&self, settings: &SceneDetectionSettings, wanted: Option<TimeRange>) -> Vec<TimeRange> {
        let window = wanted.unwrap_or(self.range);
        if window.duration <= Time::ZERO { return vec![]; }
        let mut edges = vec![window.start];
        edges.extend(self.cuts(settings, Some(window)).iter().map(|c| c.time));
        edges.push(window.end());
        edges.sort();
        edges.windows(2).filter(|w| w[0] < w[1]).map(|w| range_between(w[0], w[1])).collect()
    }

    /// How alike two histograms are not: half the sum of the differences of their shares, 0 … 1. Histograms of
    /// different lengths, or with nothing in them, count as nothing alike.
    pub fn distance(a: &[f32], b: &[f32]) -> f32 {
        if a.len() != b.len() || a.is_empty() { return 1.0; }
        let mut total = 0f32;
        for i in 0..a.len() { total += (a[i] - b[i]).abs(); }
        (total / 2.0).min(1.0)
    }

    /// The histogram as shares adding up to 1 (empty when it holds nothing).
    pub fn normalized(h: &[f32]) -> Vec<f32> {
        let mut sum = 0f32;
        for &v in h { if v.is_finite() && v > 0.0 { sum += v; } }
        if sum <= 0.0 { return vec![]; }
        h.iter().map(|&v| if v.is_finite() && v > 0.0 { v / sum } else { 0.0 }).collect()
    }
}

/// Turns frames read in time order (each one's colour histogram) into a `SceneSignal`, holding only the frames of
/// the last `flash_window`.
#[derive(Clone, Debug)]
pub struct SceneSignalBuilder {
    media_id: Id,
    range: TimeRange,
    flash_window: Time,
    times: Vec<Time>,
    difference: Vec<f32>,
    flash: Vec<f32>,
    /// The latest frames: those within `flash_window` of the newest, and one more before them.
    recent: std::collections::VecDeque<(usize, Time, Vec<f32>)>,
}

impl SceneSignalBuilder {
    /// The flash window most callers want.
    pub const STANDARD_FLASH_WINDOW: f64 = 0.3;

    pub fn new(media_id: Id, range: TimeRange, flash_window: Time) -> SceneSignalBuilder {
        SceneSignalBuilder {
            media_id, range, flash_window: flash_window.max(Time::ZERO), times: vec![], difference: vec![], flash: vec![],
            recent: Default::default(),
        }
    }

    pub fn frame_count(&self) -> usize { self.times.len() }

    /// The next frame. One that isn't later than the last is ignored.
    pub fn add(&mut self, time: Time, histogram: &[f32]) {
        if self.times.last().is_some_and(|&last| time <= last) { return; }
        let h = SceneSignal::normalized(histogram);
        let j = self.times.len();
        self.times.push(time);
        self.difference.push(self.recent.back().map_or(0.0, |r| SceneSignal::distance(&r.2, &h)));
        // Back: does this picture match one from shortly before the frame before it?
        let mut back = 1f32;
        for r in &self.recent {
            if r.0 + 2 <= j && time - r.1 <= self.flash_window { back = back.min(SceneSignal::distance(&r.2, &h)); }
        }
        self.flash.push(back);
        // Ahead, for the frames before: does the picture from before each come back here?
        for k in 1..self.recent.len() {
            let (i, t) = (self.recent[k].0, self.recent[k].1);
            if !(i < j && time - t <= self.flash_window && self.recent[k - 1].0 + 1 == i) { continue; }
            self.flash[i] = self.flash[i].min(SceneSignal::distance(&self.recent[k - 1].2, &h));
        }
        self.recent.push_back((j, time, h));
        while self.recent.len() > 2 && time - self.recent[1].1 > self.flash_window { self.recent.pop_front(); }
    }

    pub fn finish(self) -> SceneSignal {
        SceneSignal {
            format: SceneSignal::CURRENT_FORMAT, media_id: self.media_id, range: self.range, flash_window: self.flash_window,
            times: self.times, difference: self.difference, flash: self.flash,
        }
    }
}

// MARK: - Using the cuts on the timeline

impl Project {
    /// Where cuts in a clip's media (media times, e.g. `SceneCut::time`) fall on the timeline inside the clip: on
    /// frames, at least a frame from its ends and from each other, in time order. None for a freeze frame or a clip
    /// without media of its own length.
    pub fn scene_cut_times(&self, clip_id: Id, cuts: &[Time]) -> Vec<Time> {
        let Some(clip) = self.clip(clip_id) else { return vec![] };
        if clip.freeze || self.source_length(clip).is_none() { return vec![]; }
        let range = clip.source_range();
        let frame = self.frame();
        let mut out: Vec<Time> = cuts
            .iter()
            .filter(|&&c| c > range.start && c < range.end())
            .map(|&c| self.settings.frame_rate.snap(clip.timeline_time_at_source(c)))
            .filter(|&t| t - clip.start >= frame && clip.end() - t >= frame)
            .collect();
        out.sort();
        let mut kept: Vec<Time> = vec![];
        for t in out { if kept.last().is_none_or(|&l| t - l >= frame) { kept.push(t); } }
        kept
    }

    /// Cuts a clip (and its linked clips) at every cut in its media (`scene_cut_times`). Gives the ids of its pieces
    /// in time order; the first keeps the clip's id. `OutOfRange` when no cut falls inside it. One edit.
    pub fn split_at_scene_cuts(&mut self, clip_id: Id, cuts: &[Time]) -> EditResult<Vec<Id>> {
        self.unlocked_group(clip_id)?;
        let times = self.scene_cut_times(clip_id, cuts);
        if times.is_empty() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            let mut rights = vec![];
            // Latest first, so the clip keeps its id as the left piece each time.
            for &t in times.iter().rev() { rights.push(p.split(clip_id, t)?.1); }
            rights.reverse();
            Ok(std::iter::once(clip_id).chain(rights).collect())
        })
    }

    /// A timeline marker at every cut in a clip's media (`scene_cut_times`), named "Scene 2", "Scene 3"… (the clip's
    /// first shot is scene 1). A time that already has a marker gets none. Gives the markers added.
    pub fn add_scene_markers(&mut self, clip_id: Id, cuts: &[Time], color: MarkerColor) -> EditResult<Vec<Marker>> {
        if self.clip(clip_id).is_none() { return Err(EditError::NoSuchClip); }
        let mut added = vec![];
        for (n, t) in self.scene_cut_times(clip_id, cuts).into_iter().enumerate() {
            if self.markers.iter().any(|m| m.time == t) { continue; }
            added.push(self.add_marker(t, &format!("Scene {}", n + 2), color));
        }
        Ok(added)
    }
}
