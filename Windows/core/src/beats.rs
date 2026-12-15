//! Beat detection for music clips, as in Core/Sources/EditorCore/BeatDetection.swift: an onset envelope from the
//! spectral flux of the sound, the tempo from its autocorrelation (weighted towards 120 BPM so a beat isn't taken for
//! half or two beats), the beats by dynamic programming (Ellis 2007) and the downbeats from which beat of the bar is
//! accented most in the low frequencies (the kick drum). Fed the mono sound the app reads at
//! `AnalysisSignal::STANDARD_RATE`.
//!
//! The grid is kept on the media item (`beats` in its file, here in `MediaItem::extra`, in the file's own time) and
//! mapped through each clip's timing to the timeline (`timeline_beats`), so it follows trims, moves and speed changes.

use crate::edits::{EditError, EditResult};
use crate::fft::RadixTwoFft;
use crate::model::*;
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashSet};

/// A sound read for analysis: one channel, −1…1.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct AnalysisSignal {
    pub sample_rate: f64,
    pub samples: Vec<f32>,
}

impl AnalysisSignal {
    /// What the app reads sound at for analysis (beats, sync, silence): plenty for rhythm and lining up, and a
    /// quarter of the data of 44.1 kHz.
    pub const STANDARD_RATE: f64 = 11_025.0;

    pub fn new(sample_rate: f64, samples: Vec<f32>) -> AnalysisSignal { AnalysisSignal { sample_rate, samples } }

    pub fn duration(&self) -> Time {
        if self.sample_rate > 0.0 { Time::seconds(self.samples.len() as f64 / self.sample_rate) } else { Time::ZERO }
    }

    pub fn is_empty(&self) -> bool { self.samples.is_empty() || self.sample_rate <= 0.0 }

    /// Several channels interleaved (L R L R…) made into one, their average.
    pub fn downmix(interleaved: &[f32], channels: usize, sample_rate: f64) -> AnalysisSignal {
        let c = channels.max(1);
        if c == 1 { return AnalysisSignal::new(sample_rate, interleaved.to_vec()); }
        let out = (0..interleaved.len() / c)
            .map(|i| {
                let mut sum = 0f32;
                for k in 0..c { sum += interleaved[i * c + k]; }
                sum / c as f32
            })
            .collect();
        AnalysisSignal::new(sample_rate, out)
    }
}

fn clamp(v: f64, low: f64, high: f64) -> f64 { v.max(low).min(high) }

/// What beat detection looks for.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BeatSettings {
    /// The tempo range searched, in beats per minute.
    #[serde(rename = "minBPM")]
    pub min_bpm: f64,
    #[serde(rename = "maxBPM")]
    pub max_bpm: f64,
    /// The tempo the search leans towards when the music could be heard at two speeds.
    #[serde(rename = "preferredBPM")]
    pub preferred_bpm: f64,
    /// Beats in a bar, for the downbeats (4 for most music, 3 for a waltz).
    pub beats_per_bar: i64,
    /// How strictly beats keep to one period (higher: steadier; music with tempo changes wants lower).
    pub tightness: f64,
}

impl Default for BeatSettings {
    fn default() -> Self { BeatSettings { min_bpm: 60.0, max_bpm: 200.0, preferred_bpm: 120.0, beats_per_bar: 4, tightness: 100.0 } }
}

impl BeatSettings {
    pub fn new(min_bpm: f64, max_bpm: f64) -> BeatSettings { BeatSettings { min_bpm, max_bpm, ..Default::default() } }

    /// Values made usable: a range of at least an octave inside 30…300 BPM, 1…16 beats a bar.
    pub fn clamped(&self) -> BeatSettings {
        let fin = |v: f64, d: f64| if v.is_finite() { v } else { d };
        let min_bpm = clamp(fin(self.min_bpm, 60.0), 30.0, 240.0);
        let max_bpm = clamp(fin(self.max_bpm, 200.0), min_bpm * 2.0, 300.0);
        BeatSettings {
            min_bpm,
            max_bpm,
            preferred_bpm: clamp(fin(self.preferred_bpm, 120.0), min_bpm, max_bpm),
            beats_per_bar: self.beats_per_bar.clamp(1, 16),
            tightness: clamp(fin(self.tightness, 100.0), 1.0, 1000.0),
        }
    }
}

/// The beats found in a media file, in its own time. Saved with the media item (`beats`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BeatGrid {
    /// The tempo, beats per minute.
    pub bpm: f64,
    /// Every beat, in the file's time, in order.
    pub beats: Vec<Time>,
    pub beats_per_bar: i64,
    /// The index in `beats` of the first downbeat (the "one" of a bar), 0 ..< beats_per_bar.
    pub first_downbeat: i64,
    /// How sure the detection is of the tempo, 0…1 (low for speech, noise or free-time music).
    pub confidence: f64,
}

impl BeatGrid {
    pub fn new(bpm: f64, beats: Vec<Time>, beats_per_bar: i64, first_downbeat: i64, confidence: f64) -> BeatGrid {
        BeatGrid { bpm, beats, beats_per_bar: beats_per_bar.max(1), first_downbeat, confidence }
    }

    /// Whether beat `index` is the first of a bar.
    pub fn is_downbeat(&self, index: i64) -> bool {
        let n = self.beats_per_bar.max(1);
        (index - self.first_downbeat).rem_euclid(n) == 0
    }

    pub fn downbeats(&self) -> Vec<Time> {
        self.beats.iter().enumerate().filter(|(i, _)| self.is_downbeat(*i as i64)).map(|(_, t)| *t).collect()
    }

    /// A grid fit to keep: finite values, beats in order, inside `0…length` (when given), no two at the same time.
    pub fn cleaned(&self, length: Option<Time>) -> BeatGrid {
        let beats_per_bar = self.beats_per_bar.clamp(1, 16);
        let beats: BTreeSet<Time> =
            self.beats.iter().copied().filter(|&t| t >= Time::ZERO && length.is_none_or(|l| t <= l)).collect();
        BeatGrid {
            bpm: if self.bpm.is_finite() { clamp(self.bpm, 1.0, 1000.0) } else { 120.0 },
            beats: beats.into_iter().collect(),
            beats_per_bar,
            first_downbeat: self.first_downbeat.rem_euclid(beats_per_bar),
            confidence: if self.confidence.is_finite() { clamp(self.confidence, 0.0, 1.0) } else { 0.0 },
        }
    }
}

/// How strongly the sound starts something, `rate` values a second (one every ~10 ms).
#[derive(Clone, Debug, PartialEq)]
pub struct OnsetEnvelope {
    pub rate: f64,
    /// Over all frequencies: normalised (zero mean of the local average, unit spread), never negative.
    pub strength: Vec<f32>,
    /// The same in the lows only (under ~150 Hz: the kick), for downbeats.
    pub low: Vec<f32>,
}

impl OnsetEnvelope {
    pub fn time_of_frame(&self, f: f64) -> Time { Time::seconds(f / self.rate) }
}

/// The whole analysis. None when the sound is too short (under ~2 s) or silent.
pub fn analyze(signal: &AnalysisSignal, settings: &BeatSettings) -> Option<BeatGrid> {
    let s = settings.clamped();
    let env = onset_envelope(signal);
    if env.strength.len() as f64 <= (2.0 * env.rate).trunc() || !env.strength.iter().any(|&v| v > 0.0) { return None; }
    let (tempo_bpm, confidence) = tempo(&env, &s)?;
    let period = env.rate * 60.0 / tempo_bpm;
    let frames = track(&env, period, s.tightness);
    if frames.len() < 2 { return None; }
    let refined: Vec<f64> = frames.iter().map(|&f| refine(&env.strength, f)).collect();
    let beats = refined.iter().map(|&f| env.time_of_frame(f)).collect();
    // The tempo the beats actually keep (the median gap), finer than the autocorrelation's lag.
    let mut gaps: Vec<f64> = refined.windows(2).map(|w| w[1] - w[0]).collect();
    gaps.sort_by(|a, b| a.total_cmp(b));
    let bpm = if gaps.is_empty() { tempo_bpm } else { env.rate * 60.0 / gaps[gaps.len() / 2] };
    let first = downbeat_phase(&env, &frames, s.beats_per_bar);
    Some(BeatGrid::new(bpm, beats, s.beats_per_bar, first, confidence))
}

// MARK: Onsets

/// Spectral flux: frames of ~46 ms every ~10 ms (Hann), log-compressed magnitudes, the rises summed over the
/// frequencies. Then the slow drift taken out and scaled to unit spread, so loudness doesn't matter.
pub fn onset_envelope(signal: &AnalysisSignal) -> OnsetEnvelope {
    let sr = signal.sample_rate;
    if sr <= 0.0 || signal.samples.is_empty() { return OnsetEnvelope { rate: 100.0, strength: vec![], low: vec![] }; }
    let hop = ((sr * 0.01).round() as usize).max(1);
    let mut n = 64usize;
    while (n as f64) < sr * 0.046 { n <<= 1; }
    let mut fft = RadixTwoFft::new(n);
    n = fft.size();
    let window: Vec<f32> =
        (0..n).map(|i| (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / n as f64).cos()) as f32).collect();
    let bins = n / 2 + 1;
    let low_bins = bins.min(((150.0 * n as f64 / sr).ceil() as usize) + 1).max(2);
    let x = &signal.samples;
    let count = x.len() / hop + 1;
    let mut strength = vec![0f32; count];
    let mut low = vec![0f32; count];
    let mut frame = vec![0f32; n];
    let (mut re, mut im) = (vec![0f32; bins], vec![0f32; bins]);
    let (mut previous, mut current) = (vec![0f32; bins], vec![0f32; bins]);
    let gain = 100f32 / (n / 2) as f32;
    for f in 0..count {
        let centre = (f * hop) as isize;
        for i in 0..n {
            let j = centre - (n / 2) as isize + i as isize;
            frame[i] = if j >= 0 && (j as usize) < x.len() { x[j as usize] * window[i] } else { 0.0 };
        }
        fft.forward(&frame, &mut re, &mut im);
        let (mut all, mut lows) = (0f32, 0f32);
        for k in 0..bins {
            let mag = (re[k] * re[k] + im[k] * im[k]).sqrt();
            let v = (gain * mag).ln_1p();
            current[k] = v;
            let rise = (v - previous[k]).max(0.0);
            if f > 0 {
                all += rise;
                if k < low_bins { lows += rise; }
            }
        }
        std::mem::swap(&mut previous, &mut current);
        strength[f] = all;
        low[f] = lows;
    }
    let rate = sr / hop as f64;
    OnsetEnvelope { rate, strength: normalized(&strength, rate), low: normalized(&low, rate) }
}

/// Minus the local average (±0.25 s), negatives dropped, divided by the spread. All zero when flat.
pub(crate) fn normalized(x: &[f32], rate: f64) -> Vec<f32> {
    if x.is_empty() { return vec![]; }
    let half = ((rate * 0.25) as usize).max(1);
    let mut prefix = vec![0f64; x.len() + 1];
    for i in 0..x.len() { prefix[i + 1] = prefix[i] + x[i] as f64; }
    let mut out = vec![0f32; x.len()];
    for i in 0..x.len() {
        let a = i.saturating_sub(half);
        let b = x.len().min(i + half + 1);
        let mean = (prefix[b] - prefix[a]) / (b - a) as f64;
        out[i] = (x[i] as f64 - mean).max(0.0) as f32;
    }
    let mean_square = out.iter().fold(0.0, |s, &v| s + v as f64 * v as f64) / out.len() as f64;
    if mean_square <= 1e-12 { return vec![0.0; x.len()]; }
    let scale = (1.0 / mean_square.sqrt()) as f32;
    out.into_iter().map(|v| v * scale).collect()
}

// MARK: Tempo

/// The tempo (bpm, confidence) from the onsets' autocorrelation over the searched range, weighted by a log-normal
/// around the preferred tempo (one octave wide). The confidence: how much the best lag stands out, 0…1.
pub fn tempo(env: &OnsetEnvelope, settings: &BeatSettings) -> Option<(f64, f64)> {
    let s = settings.clamped();
    let x = &env.strength;
    if x.is_empty() { return None; }
    let lo = ((env.rate * 60.0 / s.max_bpm).floor() as i64).max(1);
    let hi = (x.len() as i64 - 1).min((env.rate * 60.0 / s.min_bpm).ceil() as i64);
    if hi <= lo + 1 { return None; }
    let (lo, hi) = (lo as usize, hi as usize);
    let energy = x.iter().fold(0.0, |s, &v| s + v as f64 * v as f64);
    if energy <= 0.0 { return None; }
    let mut ac = vec![0f64; hi + 2];
    let count = x.len();
    for lag in lo.saturating_sub(1)..=(count - 1).min(hi + 1) {
        let mut sum = 0.0;
        for i in 0..(count - lag) { sum += x[i] as f64 * x[i + lag] as f64; }
        // Fewer products at long lags: scaled up so long lags aren't favoured less for it.
        ac[lag] = sum * count as f64 / (count - lag) as f64;
    }
    let weight = |lag: f64| {
        let bpm = env.rate * 60.0 / lag;
        let octaves = (bpm / s.preferred_bpm).log2();
        (-0.5 * octaves * octaves).exp()
    };
    let mut best = lo;
    for lag in lo..=hi {
        if ac[lag] * weight(lag as f64) > ac[best] * weight(best as f64) { best = lag; }
    }
    // Between lags: a parabola through the peak and its neighbours.
    let mut lag = best as f64;
    if best > lo && best < hi {
        let (a, b, c) = (ac[best - 1], ac[best], ac[best + 1]);
        let d = a - 2.0 * b + c;
        if d < 0.0 { lag += (0.5 * (a - c) / d).clamp(-0.5, 0.5); }
    }
    let confidence = (ac[best] / energy).clamp(0.0, 1.0);
    Some((env.rate * 60.0 / lag, confidence))
}

// MARK: Beats

/// The beat frames: dynamic programming over the onsets (smoothed), each beat about `period` after the one before,
/// a jump of a different length costing `tightness × log(ratio)²`. Weak beats at the very start and end dropped.
pub fn track(env: &OnsetEnvelope, period: f64, tightness: f64) -> Vec<usize> {
    let n = env.strength.len();
    if n == 0 || period < 1.0 { return vec![]; }
    // Smoothed with a Gaussian of a 32nd of the period, as in Ellis.
    let sigma = (period / 32.0).max(0.5);
    let radius = (3.0 * sigma).ceil() as i64;
    let kernel: Vec<f64> = (-radius..=radius).map(|k| (-0.5 * (k * k) as f64 / (sigma * sigma)).exp()).collect();
    let mut local = vec![0f64; n];
    for (i, l) in local.iter_mut().enumerate() {
        let mut sum = 0.0;
        for (k, w) in kernel.iter().enumerate() {
            let j = i as i64 + k as i64 - radius;
            if j >= 0 && (j as usize) < n { sum += w * env.strength[j as usize] as f64; }
        }
        *l = sum;
    }
    let mut score = local.clone();
    let mut back = vec![-1i64; n];
    let near = ((period / 2.0).round() as i64).max(1);
    let far = (near + 1).max((2.0 * period).round() as i64);
    for t in 0..n as i64 {
        let (mut best_value, mut best_from) = (f64::NEG_INFINITY, -1i64);
        let from = (t - far).max(0);
        let to = t - near;
        if to >= from {
            for prev in from..=to {
                let r = ((t - prev) as f64 / period).ln();
                let v = score[prev as usize] - tightness * r * r;
                if v > best_value { best_value = v; best_from = prev; }
            }
        }
        if best_from >= 0 && best_value > 0.0 {
            score[t as usize] = local[t as usize] + best_value;
            back[t as usize] = best_from;
        }
    }
    // The last beat: the best score within the last period (the first of equals, as Swift's `max(by:)`).
    let tail = n.saturating_sub(period.ceil() as usize);
    if tail >= n { return vec![]; }
    let mut t = tail;
    for i in tail..n { if score[i] > score[t] { t = i; } }
    let mut beats = vec![];
    let mut at = t as i64;
    while at >= 0 { beats.push(at as usize); at = back[at as usize]; }
    beats.reverse();
    // Trim beats in silence at the ends: below half the beats' root-mean-square onset.
    let rms = (beats.iter().fold(0.0, |s, &b| s + local[b] * local[b]) / beats.len().max(1) as f64).sqrt();
    let floor = 0.5 * rms;
    let first = beats.iter().position(|&b| local[b] >= floor).unwrap_or(beats.len());
    beats.drain(..first);
    while beats.last().is_some_and(|&l| local[l] < floor) { beats.pop(); }
    beats
}

/// A beat frame moved onto the strongest onset within a frame of it, between frames (parabola).
pub(crate) fn refine(x: &[f32], f: usize) -> f64 {
    let mut peak = f;
    for j in f.saturating_sub(1)..=(x.len() - 1).min(f + 1) { if x[j] > x[peak] { peak = j; } }
    if peak == 0 || peak + 1 >= x.len() { return peak as f64; }
    let (a, b, c) = (x[peak - 1] as f64, x[peak] as f64, x[peak + 1] as f64);
    let d = a - 2.0 * b + c;
    if d >= 0.0 { return peak as f64; }
    peak as f64 + (0.5 * (a - c) / d).clamp(-0.5, 0.5)
}

/// Which of the first `beats_per_bar` beats starts the bars: the phase whose beats have the strongest low onsets
/// (with a little of the full-range onsets, for music without a kick).
pub fn downbeat_phase(env: &OnsetEnvelope, beats: &[usize], beats_per_bar: i64) -> i64 {
    let n = beats_per_bar.max(1) as usize;
    if n <= 1 || beats.len() < n { return 0; }
    let accent = |f: usize| {
        let mut best = 0f64;
        for j in f.saturating_sub(2)..=(env.low.len() - 1).min(f + 2) {
            best = best.max(env.low[j] as f64 + 0.25 * env.strength[j] as f64);
        }
        best
    };
    let mut sums = vec![0f64; n];
    let mut counts = vec![0usize; n];
    for (i, &f) in beats.iter().enumerate() { sums[i % n] += accent(f); counts[i % n] += 1; }
    let means: Vec<f64> = (0..n).map(|i| if counts[i] > 0 { sums[i] / counts[i] as f64 } else { 0.0 }).collect();
    // The first of equal largest, as Swift's `max(by:)`.
    let mut best = 0;
    for i in 0..n { if means[i] > means[best] { best = i; } }
    best as i64
}

// MARK: - Beats on the timeline

/// A beat where it is heard on the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TimelineBeat {
    pub time: Time,
    pub is_downbeat: bool,
    /// The clip it comes from, and its index in that clip's media's `BeatGrid::beats`.
    pub clip_id: Id,
    pub index: usize,
}

impl MediaItem {
    /// The beats found in the file (`beats` in the project file), if any.
    pub fn beat_grid(&self) -> Option<BeatGrid> {
        self.extra.get("beats").and_then(|v| serde_json::from_value(v.clone()).ok())
    }
}

impl Project {
    /// Keeps (None: removes) the beats found in a media file. Cleaned (ordered, inside the file). `NoSuchMedia` for a
    /// file that isn't a video or sound.
    pub fn set_beat_grid(&mut self, grid: Option<&BeatGrid>, media_id: Id) -> EditResult<()> {
        let item = self.media.iter_mut().find(|m| m.id == media_id).ok_or(EditError::NoSuchMedia)?;
        if !matches!(item.kind, MediaKind::Video | MediaKind::Audio) { return Err(EditError::NoSuchMedia); }
        match grid {
            Some(g) => {
                let value = serde_json::to_value(g.cleaned(Some(item.duration))).expect("a beat grid always encodes");
                item.extra.insert("beats".into(), value);
            }
            None => { item.extra.remove("beats"); }
        }
        Ok(())
    }

    /// The beats heard on the timeline: every clip of a media file with a beat grid, through its timing (speed,
    /// ramps, reverse; none from a freeze frame), on the clip. Linked picture and sound give each beat once. Only
    /// `clip_ids` when given; none of `excluding`'s (and their linked clips'). In time order.
    pub fn timeline_beats(&self, clip_ids: Option<&HashSet<Id>>, excluding: &HashSet<Id>) -> Vec<TimelineBeat> {
        let excluded_links: HashSet<Id> = excluding.iter().filter_map(|&id| self.clip(id)?.link_id).collect();
        let mut out = vec![];
        let mut seen = HashSet::new();
        for track in &self.tracks {
            for clip in track.clips.iter().filter(|c| !c.freeze) {
                if clip_ids.is_some_and(|only| !only.contains(&clip.id)) { continue; }
                if excluding.contains(&clip.id) || clip.link_id.is_some_and(|l| excluded_links.contains(&l)) { continue; }
                let Some(grid) = self.media_item(clip.media_id).and_then(|m| m.beat_grid()) else { continue };
                if grid.beats.is_empty() { continue; }
                let piece = clip.source_range();
                let mut i = grid.beats.partition_point(|&b| b < piece.start);
                while i < grid.beats.len() && grid.beats[i] < piece.end() {
                    let t = clip.timeline_time_at_source(grid.beats[i]);
                    if t >= clip.start && t < clip.end() && seen.insert(t) {
                        out.push(TimelineBeat { time: t, is_downbeat: grid.is_downbeat(i as i64), clip_id: clip.id, index: i });
                    }
                    i += 1;
                }
            }
        }
        out.sort_by_key(|b| b.time);
        out
    }

    /// The beats as snap points (on frames). The dragged clip's own beats (and its linked clips') aren't included:
    /// they move with it.
    pub fn beat_snap_points(&self, ignoring: Option<Id>) -> Vec<Time> {
        let rate = self.settings.frame_rate;
        let excluding: HashSet<Id> = ignoring.into_iter().collect();
        let set: BTreeSet<Time> = self.timeline_beats(None, &excluding).iter().map(|b| rate.snap(b.time)).collect();
        set.into_iter().collect()
    }

    /// The times a dragged clip or edge can snap to, with the beats heard on the timeline when `beats`.
    pub fn snap_points_with_beats(&self, ignoring: Option<Id>, extra: &[Time], beats: bool) -> Vec<Time> {
        let points = self.snap_points(ignoring, extra);
        if !beats { return points; }
        let mut set: BTreeSet<Time> = points.into_iter().collect();
        set.extend(self.beat_snap_points(ignoring));
        set.into_iter().collect()
    }

    /// Puts a marker on the beats of a clip (every `every`th, counted from its first beat; only the bars' first beats
    /// with `downbeats_only`), named "Beat n" or "Bar n", skipping frames that already have a marker. Gives how many
    /// were added. `NoSuchClip`; `OutOfRange` when the clip has no beats.
    pub fn add_beat_markers(&mut self, clip_id: Id, every: i64, downbeats_only: bool, color: MarkerColor) -> EditResult<usize> {
        if self.clip(clip_id).is_none() { return Err(EditError::NoSuchClip); }
        let only: HashSet<Id> = [clip_id].into_iter().collect();
        let beats: Vec<TimelineBeat> =
            self.timeline_beats(Some(&only), &HashSet::new()).into_iter().filter(|b| !downbeats_only || b.is_downbeat).collect();
        if beats.is_empty() { return Err(EditError::OutOfRange); }
        let step = every.max(1) as usize;
        let rate = self.settings.frame_rate;
        let mut taken: HashSet<Time> = self.markers.iter().map(|m| rate.snap(m.time)).collect();
        let mut added = 0;
        for (n, beat) in beats.iter().enumerate().filter(|(n, _)| n % step == 0) {
            let t = rate.snap(beat.time);
            if !taken.insert(t) { continue; }
            let name = if downbeats_only { format!("Bar {}", n + 1) } else { format!("Beat {}", n + 1) };
            self.add_marker(t, &name, color);
            added += 1;
        }
        Ok(added)
    }

    /// Cut to the beat: each of the clips (one per link group, in timeline order) is trimmed at its end, rippling
    /// what follows on its tracks, so it lasts `every` beats from the first beat at or after its start. A clip whose
    /// media runs out first ends on the last beat it reaches; one that doesn't reach a single beat is left alone.
    /// Beats come from `beat_source` (a clip) or every clip with beats but those being cut, worked out again after
    /// each trim. Gives the clips trimmed. `OutOfRange` when no beats are heard.
    pub fn cut_to_beats(&mut self, clip_ids: &[Id], every: i64, beat_source: Option<Id>) -> EditResult<Vec<Id>> {
        let step = every.max(1) as usize;
        let targets = group_leaders(self, clip_ids)?;
        let excluded = linked_and_self(self, &targets);
        let source: Option<HashSet<Id>> = beat_source.map(|s| [s].into_iter().collect());
        let none = HashSet::new();
        let beats = |p: &Project| -> Vec<Time> {
            let ex = if beat_source.is_none() { &excluded } else { &none };
            p.timeline_beats(source.as_ref(), ex).into_iter().map(|b| b.time).collect()
        };
        if beats(self).is_empty() { return Err(EditError::OutOfRange); }
        let half = Time(self.frame().0 / 2);
        self.transact(|p| {
            let mut trimmed = vec![];
            let mut ordered: Vec<&Clip> = targets.iter().filter_map(|&id| p.clip(id)).collect();
            ordered.sort_by_key(|c| (c.start, c.id.to_string().to_uppercase()));
            let ordered: Vec<Id> = ordered.into_iter().map(|c| c.id).collect();
            for id in ordered {
                let Some(clip) = p.clip(id).cloned() else { continue };
                let grid = beats(p);
                let Some(first) = grid.iter().position(|&b| b >= clip.start - half) else { continue };
                // How far the media lets it go.
                let group = p.unlocked_group(id)?;
                let mut reach = Time(i64::MAX / 4);
                for (t, c) in group {
                    let c = &p.tracks[t].clips[c];
                    if let Some(length) = p.source_length(c) {
                        reach = reach.min(c.start + Time(p.frames_available(c, length) * p.frame().0));
                    }
                }
                let rate = p.settings.frame_rate;
                let mut k = step.min(grid.len() - 1 - first);
                while k > 0 && rate.snap(grid[first + k]) > reach { k -= 1; }
                if k == 0 { continue; }
                let end = rate.snap(grid[first + k]);
                if end <= clip.start || end == clip.end() {
                    if end == clip.end() { trimmed.push(id); }
                    continue;
                }
                p.trim_end(id, end, true)?;
                trimmed.push(id);
            }
            Ok(trimmed)
        })
    }

    /// Cuts each of the clips (and its linked clips) on every `every`th beat inside it, counted from its first beat.
    /// Gives the new pieces (their first clips). `OutOfRange` when no beat falls inside any of them.
    pub fn split_at_beats(&mut self, clip_ids: &[Id], every: i64, beat_source: Option<Id>) -> EditResult<Vec<Id>> {
        let step = every.max(1) as usize;
        let targets = group_leaders(self, clip_ids)?;
        let excluded = linked_and_self(self, &targets);
        let source: Option<HashSet<Id>> = beat_source.map(|s| [s].into_iter().collect());
        let rate = self.settings.frame_rate;
        let none = HashSet::new();
        let grid: Vec<Time> = self
            .timeline_beats(source.as_ref(), if beat_source.is_none() { &excluded } else { &none })
            .into_iter()
            .map(|b| rate.snap(b.time))
            .collect();
        let half = Time(self.frame().0 / 2);
        self.transact(|p| {
            let mut pieces = vec![];
            for &id in &targets {
                let Some(clip) = p.clip(id).cloned() else { continue };
                let Some(first) = grid.iter().position(|&b| b >= clip.start - half) else { continue };
                let mut cuts: Vec<Time> = vec![];
                let mut i = first;
                while i < grid.len() && grid[i] < clip.end() {
                    if grid[i] > clip.start && cuts.last() != Some(&grid[i]) { cuts.push(grid[i]); }
                    i += step;
                }
                for &cut in cuts.iter().rev() { pieces.push(p.split(id, cut)?.1); }
            }
            if pieces.is_empty() { return Err(EditError::OutOfRange); }
            Ok(pieces)
        })
    }
}

/// One clip of each link group among `ids` (the first named), all of them existing.
pub(crate) fn group_leaders(p: &Project, ids: &[Id]) -> EditResult<Vec<Id>> {
    let (mut out, mut links, mut seen) = (vec![], HashSet::new(), HashSet::new());
    for &id in ids {
        let c = p.clip(id).ok_or(EditError::NoSuchClip)?;
        if !seen.insert(id) { continue; }
        if let Some(l) = c.link_id { if !links.insert(l) { continue; } }
        out.push(id);
    }
    Ok(out)
}

/// The clips and every clip linked to them.
fn linked_and_self(p: &Project, targets: &[Id]) -> HashSet<Id> {
    targets.iter().flat_map(|&t| p.linked_clips(t).into_iter().map(|c| c.id).chain([t])).collect()
}

/// A range from its two ends (Swift's `TimeRange(start:end:)`).
pub(crate) fn range_between(start: Time, end: Time) -> TimeRange { TimeRange::new(start, end - start) }
