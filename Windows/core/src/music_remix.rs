//! Remix (as Premiere's Remix tool), as Core/Sources/EditorCore/MusicRemix.swift: a music clip made a chosen length
//! by cutting the song and joining it again at places where it sounds the same, so it still starts at its own start
//! and ends at its own ending. Longer than the song works the same way (sections are played again).
//!
//! 1. Each beat of the song (beats.rs) gets a profile: a chroma (12 pitch classes, from an FFT), the spread over 8
//!    frequency bands (the timbre) and its loudness.
//! 2. Every pair of beats is compared; a jump from boundary p to q sounds seamless when the bar before p is like the
//!    bar before q and the bar after p like the bar after q.
//! 3. A dynamic programme over (beats played, where in the song) finds the cheapest way from the song's start to its
//!    true ending that plays the target length.
//!
//! The sums are in Swift's order and in the same precision (`f32` where Swift uses `Float`), so both give the same
//! plan.

use crate::beats::{self, AnalysisSignal, BeatGrid, BeatSettings};
use crate::edits::EditError;
use crate::fft::RadixTwoFft;
use crate::keyframes::ClipKeyframes;
use crate::model::{Clip, Id, MediaKind, Project, TrackKind};
use crate::time::{Time, TimeRange};
use crate::transitions::{Transition, TransitionKind};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;

/// How the pieces of a remix are joined.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MusicRemixCrossfade {
    /// Hard cuts.
    None,
    /// About 50 ms (at least a frame).
    #[default]
    Short,
    /// One beat.
    Beat,
}

/// What a remix looks for.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MusicRemixSettings {
    pub tolerance_beats: f64,
    pub jump_cost: f64,
    pub keep_intro_bars: i64,
    pub keep_outro_bars: i64,
    pub trim_silence: bool,
    pub crossfade: MusicRemixCrossfade,
}

impl Default for MusicRemixSettings {
    fn default() -> Self {
        MusicRemixSettings { tolerance_beats: 1.0, jump_cost: 1.0, keep_intro_bars: 2, keep_outro_bars: 2, trim_silence: true,
                             crossfade: MusicRemixCrossfade::Short }
    }
}

impl MusicRemixSettings {
    fn clamped(&self) -> MusicRemixSettings {
        MusicRemixSettings {
            tolerance_beats: if self.tolerance_beats.is_finite() { self.tolerance_beats.clamp(0.25, 8.0) } else { 1.0 },
            jump_cost: if self.jump_cost.is_finite() { self.jump_cost.clamp(0.0, 20.0) } else { 1.0 },
            keep_intro_bars: self.keep_intro_bars.clamp(0, 16),
            keep_outro_bars: self.keep_outro_bars.clamp(0, 16),
            ..*self
        }
    }
}

/// One piece of the song, in the media file's time.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MusicRemixSegment { pub source_start: Time, pub source_end: Time }

impl MusicRemixSegment {
    pub fn duration(&self) -> Time { self.source_end - self.source_start }
}

/// One join of a remix: the song is left at `from` and picked up at `to` (media time).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MusicRemixJump {
    pub from: Time,
    pub to: Time,
    /// How alike the two places sound, 0…1.
    pub similarity: f64,
    pub on_downbeat: bool,
    pub keeps_bar: bool,
}

/// A remix worked out: play `segments` one after the other.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MusicRemixPlan {
    #[serde(rename = "mediaID", skip_serializing_if = "Option::is_none", default)]
    pub media_id: Option<Id>,
    pub segments: Vec<MusicRemixSegment>,
    pub jumps: Vec<MusicRemixJump>,
    pub target: Time,
    pub duration: Time,
    /// One beat (the median), the unit of the tolerance.
    pub beat: Time,
    pub within_tolerance: bool,
    /// The song as it is, start to end (silence left out).
    pub song_range: TimeRange,
}

impl MusicRemixPlan {
    /// How far the remix ends from the target (positive: later).
    pub fn error(&self) -> Time { self.duration - self.target }
    /// The song is shorter than the remix (extended).
    pub fn extends(&self) -> bool { self.duration > self.song_range.duration }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MusicRemixError {
    /// No steady beat in the sound.
    NoBeat,
    /// The song is too short to cut.
    TooShort,
    /// The target is more than the remix can plan in one go.
    TooLong,
    Cancelled,
    /// The clip isn't a sound clip on an audio track, or plays at another speed, backwards or frozen.
    NotMusic,
    /// The clip is the sound of a video: unlink it first.
    LinkedToPicture,
    /// Other clips on the track are where the remix would go.
    NoRoom,
    /// The target ends at or before the remix would start (or there are no marks / no video).
    NoTarget,
    Edit(EditError),
}

impl From<EditError> for MusicRemixError { fn from(e: EditError) -> Self { MusicRemixError::Edit(e) } }

impl fmt::Display for MusicRemixError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            MusicRemixError::NoBeat => "No steady beat was found in this music.",
            MusicRemixError::TooShort => "The music is too short to remix.",
            MusicRemixError::TooLong => "That's longer than a remix can be made in one go.",
            MusicRemixError::Cancelled => "Cancelled.",
            MusicRemixError::NotMusic => "Remix works on a music clip on an audio track, playing forwards at normal speed.",
            MusicRemixError::LinkedToPicture => "This sound belongs to a video: unlink it first.",
            MusicRemixError::NoRoom => "Other clips on the track are in the way of the remix.",
            MusicRemixError::NoTarget => "There's nothing to fit the remix to there.",
            MusicRemixError::Edit(e) => return write!(f, "{e}"),
        })
    }
}

pub type RemixResult<T> = Result<T, MusicRemixError>;

/// What each beat sounds like.
#[derive(Clone, Debug, PartialEq)]
pub struct MusicBeatFeatures {
    /// The beats used (inside the song), in media time.
    pub beats: Vec<Time>,
    /// For each beat, which beat of the bar it is (0: the downbeat).
    pub phase: Vec<i64>,
    pub beats_per_bar: i64,
    /// Per unit (beat k to k + 1): normalised chroma (12), normalised timbre (8), loudness (dB).
    pub chroma: Vec<[f32; 12]>,
    pub timbre: Vec<[f32; 8]>,
    pub loudness: Vec<f32>,
    pub song_start: Time,
    pub song_end: Time,
}

impl MusicBeatFeatures {
    pub fn units(&self) -> usize { self.beats.len().saturating_sub(1) }
}

/// The song's start and end: where the sound first and last reaches 45 dB under its loudest (50 ms windows), a
/// little release kept at the end. The whole file when `trim` is off or it's silent.
pub fn song_range(signal: &AnalysisSignal, trim: bool) -> TimeRange {
    let whole = TimeRange::new(Time::ZERO, signal.duration());
    if !trim || signal.is_empty() { return whole; }
    let window = ((signal.sample_rate * 0.05) as usize).max(1);
    let count = signal.samples.len() / window;
    if count <= 2 { return whole; }
    let x = &signal.samples;
    let levels: Vec<f32> = (0..count).map(|w| {
        let mut sum = 0f32;
        for v in &x[w * window..(w + 1) * window] { sum += v * v; }
        (sum / window as f32).sqrt()
    }).collect();
    let peak = levels.iter().copied().fold(f32::NEG_INFINITY, |a, b| if b > a { b } else { a });
    if peak.is_nan() || peak <= 1e-5 { return whole; }
    let floor = peak * 10f32.powf(-45.0 / 20.0);
    let (Some(first), Some(last)) = (levels.iter().position(|&l| l >= floor), levels.iter().rposition(|&l| l >= floor)) else { return whole };
    let start = Time::seconds((first * window) as f64 / signal.sample_rate);
    let end = signal.duration().min(Time::seconds(((last + 1) * window) as f64 / signal.sample_rate + 0.25));
    TimeRange::new(start, end - start)
}

fn unit_vector<const N: usize>(v: [f32; N]) -> [f32; N] {
    let norm = v.iter().fold(0f32, |a, b| a + b * b).sqrt();
    if norm > 1e-9 { v.map(|x| x / norm) } else { v }
}

/// The profile of every beat of the song: an FFT of the analysis sound (2048 points, hop 1024), each frame's
/// magnitudes summed into pitch classes (65 Hz…2.1 kHz) and 8 log-spaced bands (50 Hz…5 kHz), averaged over the
/// frames inside each beat; the loudness from the samples themselves.
pub fn features(signal: &AnalysisSignal, grid: &BeatGrid, trim_silence: bool) -> MusicBeatFeatures {
    let range = song_range(signal, trim_silence);
    let n = grid.beats_per_bar.max(1);
    let (mut beats, mut phase): (Vec<Time>, Vec<i64>) = (vec![], vec![]);
    for (i, &b) in grid.beats.iter().enumerate() {
        if b < range.start || b > range.end() { continue; }
        if beats.last().is_some_and(|&last| b <= last) { continue; }
        beats.push(b);
        phase.push(((i as i64 - grid.first_downbeat) % n + n) % n);
    }
    let units = beats.len().saturating_sub(1);
    let mut chroma = vec![[0f32; 12]; units];
    let mut timbre = vec![[0f32; 8]; units];
    let mut loudness = vec![-100f32; units];
    let sr = signal.sample_rate;
    let done = |beats, phase, chroma, timbre, loudness| MusicBeatFeatures {
        beats, phase, beats_per_bar: n, chroma, timbre, loudness, song_start: range.start, song_end: range.end() };
    if units == 0 || sr <= 0.0 || signal.samples.is_empty() { return done(beats, phase, chroma, timbre, loudness); }
    let x = &signal.samples;
    let sample = |t: Time| -> usize { ((t.as_seconds() * sr).round().max(0.0) as usize).min(x.len()) };

    for k in 0..units {
        let (a, b) = (sample(beats[k]), sample(beats[k + 1]));
        if b <= a { continue; }
        let mut sum = 0f64;
        for v in &x[a..b] { sum += *v as f64 * *v as f64; }
        loudness[k] = (10.0 * (sum / (b - a) as f64).max(1e-10).log10()) as f32;
    }

    let mut fft = RadixTwoFft::new(2048);
    let size = 2048usize;
    let (hop, bins) = (size / 2, size / 2 + 1);
    let window: Vec<f32> = (0..size).map(|i| (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / size as f64).cos()) as f32).collect();
    let (mut pitch_class, mut band) = (vec![-1i64; bins], vec![-1i64; bins]);
    for k in 1..bins {
        let f = k as f64 * sr / size as f64;
        if (65.0..=2100.0).contains(&f) {
            let midi = 12.0 * (f / 440.0).log2() + 69.0;
            pitch_class[k] = ((midi.round() as i64 % 12) + 12) % 12;
        }
        if (50.0..=5000.0).contains(&f) { band[k] = 7.min((8.0 * (f / 50.0).ln() / 100f64.ln()) as i64); }
    }
    let mut frames = vec![0usize; units];
    let mut frame = vec![0f32; size];
    let (mut re, mut im) = (vec![0f32; bins], vec![0f32; bins]);
    let (first, last) = (sample(beats[0]), sample(beats[units]));
    let mut unit = 0;
    let mut centre = (first + hop / 2) as i64;
    while centre < last as i64 {
        while unit < units - 1 && centre >= sample(beats[unit + 1]) as i64 { unit += 1; }
        for (i, slot) in frame.iter_mut().enumerate() {
            let j = centre - (size / 2) as i64 + i as i64;
            *slot = if j >= 0 && (j as usize) < x.len() { x[j as usize] * window[i] } else { 0.0 };
        }
        fft.forward(&frame, &mut re, &mut im);
        for k in 1..bins {
            let mag = (re[k] * re[k] + im[k] * im[k]).sqrt();
            if pitch_class[k] >= 0 { chroma[unit][pitch_class[k] as usize] += mag; }
            if band[k] >= 0 { timbre[unit][band[k] as usize] += mag * mag; }
        }
        frames[unit] += 1;
        centre += hop as i64;
    }
    // A unit shorter than a hop got no frame: it borrows its neighbour's.
    for k in 0..units {
        if frames[k] != 0 { continue; }
        if let Some(near) = (k..units).find(|&j| frames[j] > 0).or_else(|| (0..k).rev().find(|&j| frames[j] > 0)) {
            chroma[k] = chroma[near]; timbre[k] = timbre[near];
        }
    }
    for k in 0..units {
        let count = frames[k].max(1) as f32;
        timbre[k] = timbre[k].map(|v| (v / count * 1e-2f32).ln_1p());
        chroma[k] = unit_vector(chroma[k]);
        timbre[k] = unit_vector(timbre[k]);
    }
    done(beats, phase, chroma, timbre, loudness)
}

/// How alike two units sound, 0…1: chroma mostly, then timbre and loudness.
fn similarity(f: &MusicBeatFeatures, a: usize, b: usize) -> f32 {
    let (mut c, mut t) = (0f32, 0f32);
    for i in 0..12 { c += f.chroma[a][i] * f.chroma[b][i]; }
    for i in 0..8 { t += f.timbre[a][i] * f.timbre[b][i]; }
    let l = (1.0 - (f.loudness[a] - f.loudness[b]).abs() / 12.0).max(0.0);
    0.55 * c + 0.3 * t + 0.15 * l
}

/// A remix of the song `target` long: the beats from `grid` (found with the beat detector when None). `progress`
/// gets 0…1; `cancelled` is asked between steps.
pub fn plan_remix(signal: &AnalysisSignal, grid: Option<&BeatGrid>, target: Time, settings: &MusicRemixSettings,
                  progress: &mut dyn FnMut(f64), cancelled: &dyn Fn() -> bool) -> RemixResult<MusicRemixPlan> {
    let s = settings.clamped();
    let found;
    let grid = match grid {
        Some(g) => g,
        None => { found = beats::analyze(signal, &BeatSettings::default()).ok_or(MusicRemixError::NoBeat)?; &found }
    };
    if grid.beats.len() < 4 { return Err(MusicRemixError::NoBeat); }
    if cancelled() { return Err(MusicRemixError::Cancelled); }
    let f = features(signal, grid, s.trim_silence);
    progress(0.3);
    plan_from_features(&f, target, &s, &mut |p| progress(0.3 + 0.7 * p), cancelled)
}

#[derive(Clone, Copy)]
struct Candidate { to: usize, cost: f32 }

/// The same from the beats' profiles.
pub fn plan_from_features(f: &MusicBeatFeatures, target: Time, settings: &MusicRemixSettings,
                          progress: &mut dyn FnMut(f64), cancelled: &dyn Fn() -> bool) -> RemixResult<MusicRemixPlan> {
    let s = settings.clamped();
    let (n_beats, units, bpb) = (f.beats.len(), f.units(), f.beats_per_bar.max(1) as usize);
    if n_beats < 2 * bpb + 1 || f.song_end <= f.song_start { return Err(MusicRemixError::TooShort); }
    let mut gaps: Vec<f64> = f.beats.windows(2).map(|w| (w[1] - w[0]).as_seconds()).collect();
    gaps.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let period = gaps[gaps.len() / 2].max(0.05);
    let pre = (f.beats[0] - f.song_start).as_seconds().max(0.0);
    let post = (f.song_end - f.beats[n_beats - 1]).as_seconds().max(0.0);
    let dur: Vec<f64> = (0..units).map(|k| (f.beats[k + 1] - f.beats[k]).as_seconds()).collect();
    let song = TimeRange::new(f.song_start, f.song_end - f.song_start);
    let t_target = target.as_seconds();
    let tolerance = s.tolerance_beats * period + 1e-6;

    if (song.duration.as_seconds() - t_target).abs() <= tolerance.min(period / 2.0) {
        return Ok(MusicRemixPlan {
            media_id: None, segments: vec![MusicRemixSegment { source_start: f.song_start, source_end: f.song_end }],
            jumps: vec![], target, duration: song.duration, beat: Time::seconds(period),
            within_tolerance: (song.duration.as_seconds() - t_target).abs() <= tolerance, song_range: song,
        });
    }

    let downbeats: Vec<usize> = (0..n_beats).filter(|&i| f.phase[i] == 0).collect();
    let (Some(&first_down), Some(&last_down)) = (downbeats.first(), downbeats.last()) else { return Err(MusicRemixError::TooShort) };
    let (fd, ld) = (first_down as i64, last_down as i64);
    let b = bpb as i64;
    let mut low = fd + s.keep_intro_bars * b;
    let mut high = ld - s.keep_outro_bars * b;
    if high - low < 2 * b {
        low = fd + s.keep_intro_bars.min(1) * b;
        high = ld - s.keep_outro_bars.min(1) * b;
    }
    high = high.min(n_beats as i64 - 2);
    if high - low < b { return Err(MusicRemixError::TooShort); }
    let (low, high) = (low as usize, high as usize);

    let u = units;
    let mut sim = vec![0f32; u * u];
    for a in 0..u {
        for c in a..u {
            let v = similarity(f, a, c);
            sim[a * u + c] = v; sim[c * u + a] = v;
        }
        if a % 32 == 0 {
            if cancelled() { return Err(MusicRemixError::Cancelled); }
            progress(0.3 * a as f64 / u as f64);
        }
    }
    let context = |p: usize, q: usize| -> f32 {
        let (mut sum, mut count) = (0f32, 0);
        for k in -(bpb as i64)..(bpb as i64) {
            let (a, c) = (p as i64 + k, q as i64 + k);
            if a < 0 || c < 0 || a >= u as i64 || c >= u as i64 { continue; }
            sum += sim[a as usize * u + c as usize]; count += 1;
        }
        if count > 0 { sum / count as f32 } else { 0.0 }
    };
    let best = |list: &[Candidate], k: usize| -> Vec<Candidate> {
        let mut l = list.to_vec();
        l.sort_by(|x, y| x.cost.partial_cmp(&y.cost).unwrap_or(std::cmp::Ordering::Equal).then(x.to.cmp(&y.to)));
        l.truncate(k);
        l
    };
    let mut candidates: Vec<Vec<Candidate>> = vec![vec![]; n_beats];
    #[allow(clippy::needless_range_loop)] // p is a beat boundary, used far beyond indexing
    for p in low..=high {
        let (mut kept, mut broken) = (vec![], vec![]);
        for q in low..=high {
            if (p as i64 - q as i64).abs() < bpb as i64 { continue; }
            let c = context(p, q);
            let mut cost = s.jump_cost as f32 + 3.0 * (1.0 - c);
            if f.phase[p] == f.phase[q] {
                if f.phase[p] != 0 { cost += 0.6; }
                kept.push(Candidate { to: q, cost });
            } else {
                cost += 4.0;
                broken.push(Candidate { to: q, cost });
            }
        }
        let mut by_distance: BTreeMap<i64, Vec<Candidate>> = BTreeMap::new();
        for c in kept { by_distance.entry((c.to as i64 - p as i64) / bpb as i64).or_default().push(c); }
        let mut chosen = vec![];
        for list in by_distance.values() { chosen.extend(best(list, 2)); }
        chosen.extend(best(&broken, 6));
        candidates[p] = chosen;
    }
    progress(0.45);

    let body = t_target - pre - post;
    let max_layers = ((body.max(0.0) + tolerance) / gaps[0].max(0.02) + 2.0) as i64;
    let layers = max_layers.min(((body.max(0.0) + tolerance) / period).ceil() as i64 + 2 * bpb as i64 + 2);
    if layers < 1 { return Err(MusicRemixError::TooShort); }
    if layers > 20 * u as i64 + 64 || layers * n_beats as i64 > 12_000_000 { return Err(MusicRemixError::TooLong); }
    let layers = layers as usize;
    let mut back = vec![-1i32; (layers + 1) * n_beats];
    let mut cost = vec![f32::INFINITY; n_beats];
    let mut next = cost.clone();
    let mut time = vec![0f64; n_beats];
    let mut next_time = time.clone();
    cost[0] = 0.0;
    let mut finals: Vec<(usize, f32, f64)> = vec![];
    if u == 0 { finals.push((0, 0.0, 0.0)); }
    for n in 0..layers {
        if n % 16 == 0 {
            if cancelled() { return Err(MusicRemixError::Cancelled); }
            progress(0.45 + 0.5 * n as f64 / layers as f64);
        }
        for v in next.iter_mut() { *v = f32::INFINITY; }
        let row = (n + 1) * n_beats;
        for bi in 0..n_beats - 1 {
            if !cost[bi].is_finite() { continue; }
            let mut relax = |to: usize, c: f32, t: f64| {
                if c < next[to] { next[to] = c; next_time[to] = t; back[row + to] = bi as i32; }
            };
            relax(bi + 1, cost[bi], time[bi] + dur[bi]);
            for j in &candidates[bi] { relax(j.to + 1, cost[bi] + j.cost, time[bi] + dur[j.to]); }
        }
        std::mem::swap(&mut cost, &mut next);
        std::mem::swap(&mut time, &mut next_time);
        if cost[n_beats - 1].is_finite() { finals.push((n + 1, cost[n_beats - 1], time[n_beats - 1])); }
    }
    if finals.is_empty() { return Err(MusicRemixError::TooShort); }

    let error = |e: &(usize, f32, f64)| (pre + e.2 + post - t_target).abs();
    let lt = |a: (f64, f64, usize), b: (f64, f64, usize)| a.0 < b.0 || (a.0 == b.0 && (a.1 < b.1 || (a.1 == b.1 && a.2 < b.2)));
    let mut pick: Option<(usize, f32, f64)> = None;
    for e in finals.iter().filter(|e| error(e) <= tolerance) {
        let key = |e: &(usize, f32, f64)| (e.1 as f64 + 0.25 * error(e) / period, 0.0, e.0);
        if pick.is_none_or(|p| lt(key(e), key(&p))) { pick = Some(*e); }
    }
    if pick.is_none() {
        for e in &finals {
            let key = |e: &(usize, f32, f64)| (error(e), e.1 as f64, e.0);
            if pick.is_none_or(|p| lt(key(e), key(&p))) { pick = Some(*e); }
        }
    }
    let pick = pick.expect("finals isn't empty");

    let mut path = vec![n_beats - 1];
    let mut bi = n_beats - 1;
    for n in (1..=pick.0).rev() {
        let prev = back[n * n_beats + bi] as usize;
        path.push(prev);
        bi = prev;
    }
    path.reverse();
    let (mut segments, mut jumps) = (vec![], vec![]);
    let mut segment_start = f.song_start;
    for i in 1..path.len() {
        if path[i] == path[i - 1] + 1 { continue; }
        let (p, q) = (path[i - 1], path[i] - 1);
        segments.push(MusicRemixSegment { source_start: segment_start, source_end: f.beats[p] });
        jumps.push(MusicRemixJump { from: f.beats[p], to: f.beats[q], similarity: context(p, q) as f64,
                                    on_downbeat: f.phase[p] == 0 && f.phase[q] == 0, keeps_bar: f.phase[p] == f.phase[q] });
        segment_start = f.beats[q];
    }
    segments.push(MusicRemixSegment { source_start: segment_start, source_end: f.song_end });
    let total = segments.iter().fold(Time::ZERO, |a, s| a + s.duration());
    progress(1.0);
    Ok(MusicRemixPlan { media_id: None, segments, jumps, target, duration: total, beat: Time::seconds(period),
                        within_tolerance: (total.as_seconds() - t_target).abs() <= tolerance, song_range: song })
}

// MARK: On the timeline

/// Where a remix should end.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MusicRemixTarget {
    /// This long, from where the music starts.
    Duration(Time),
    /// Ending at this time on the timeline, from where the music starts.
    EndingAt(Time),
    /// Ending where the last clip on a video track ends.
    VideoEnd,
    /// Between the timeline's in and out marks (the music moves to the in mark).
    Marks,
}

/// The music a remix replaces: one clip, or the pieces of an earlier remix of the same song.
#[derive(Clone, Debug, PartialEq)]
pub struct MusicRemixSource {
    pub media_id: Id,
    pub track_index: usize,
    /// Every clip that goes (the old remix's pieces, in order).
    pub clip_ids: Vec<Id>,
    pub start: Time,
    pub end: Time,
    pub is_remix: bool,
}

fn plain(c: &Clip) -> bool { c.speed == 1.0 && !c.reversed && c.speed_ramp.is_none() && !c.freeze }

impl Project {
    /// The music a remix of this clip replaces: the clip, or every piece of an earlier remix of it (a group of
    /// touching clips of the same file on one track).
    pub fn music_remix_source(&self, clip_id: Id) -> RemixResult<MusicRemixSource> {
        let (t, c) = self.located(clip_id)?;
        let track = &self.tracks[t];
        let clip = &track.clips[c];
        let item = self.media_item(clip.media_id).ok_or(MusicRemixError::NotMusic)?;
        if track.kind != TrackKind::Audio || !(item.kind == MediaKind::Audio || (item.kind == MediaKind::Video && item.has_audio)) {
            return Err(MusicRemixError::NotMusic);
        }
        if !plain(clip) { return Err(MusicRemixError::NotMusic); }
        if self.linked_clips(clip_id).len() > 1 { return Err(MusicRemixError::LinkedToPicture); }
        if let Some(g) = self.group_of(clip_id) {
            let members = self.group_locations(g);
            let mut pieces: Vec<&Clip> = members.iter().filter(|a| a.0 == t).map(|a| &track.clips[a.1]).collect();
            pieces.sort_by_key(|p| p.start);
            let touching = pieces.windows(2).all(|w| w[0].end() == w[1].start);
            if members.len() == pieces.len() && pieces.len() > 1 && touching
                && pieces.iter().all(|p| p.media_id == clip.media_id && plain(p) && p.link_id.is_none()) {
                return Ok(MusicRemixSource { media_id: clip.media_id, track_index: t, clip_ids: pieces.iter().map(|p| p.id).collect(),
                                             start: pieces[0].start, end: pieces[pieces.len() - 1].end(), is_remix: true });
            }
        }
        Ok(MusicRemixSource { media_id: clip.media_id, track_index: t, clip_ids: vec![clip_id], start: clip.start, end: clip.end(), is_remix: false })
    }

    /// Where the remix of a clip goes on the timeline and how long it is.
    pub fn music_remix_range(&self, clip_id: Id, target: MusicRemixTarget) -> RemixResult<TimeRange> {
        let source = self.music_remix_source(clip_id)?;
        let rate = self.settings.frame_rate;
        let mut start = source.start;
        let end = match target {
            MusicRemixTarget::Duration(d) => start + d,
            MusicRemixTarget::EndingAt(t) => t,
            MusicRemixTarget::VideoEnd => self.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
                .map(|c| c.end()).max().ok_or(MusicRemixError::NoTarget)?,
            MusicRemixTarget::Marks => {
                let (Some(i), Some(o)) = (self.in_point, self.out_point) else { return Err(MusicRemixError::NoTarget) };
                start = i;
                o
            }
        };
        let (start, end) = (rate.snap(start), rate.snap(end));
        if end <= start + self.frame() { return Err(MusicRemixError::NoTarget); }
        Ok(TimeRange::new(start, end - start))
    }

    /// Puts a remix in place of the music: the plan's segments as clips one after the other on the same track from
    /// `start` (the music's own start when None), on frames, grouped, each join crossfaded. The pieces keep the
    /// clip's volume, mute and sound effects (and its fade in on the first, fade out on the last); keyframes don't
    /// carry over. Gives the pieces' ids in order. One edit.
    pub fn apply_music_remix(&mut self, plan: &MusicRemixPlan, clip_id: Id, start: Option<Time>, crossfade: MusicRemixCrossfade) -> RemixResult<Vec<Id>> {
        let source = self.music_remix_source(clip_id)?;
        let t = source.track_index;
        if self.tracks[t].locked { return Err(EditError::TrackLocked.into()); }
        let item = self.media_item(source.media_id).cloned().ok_or(MusicRemixError::NotMusic)?;
        if plan.segments.is_empty() { return Err(MusicRemixError::NotMusic); }
        let mut template = self.clip(source.clip_ids[0]).cloned().ok_or(EditError::NoSuchClip)?;
        let first_clip = template.clone();
        let last_clip = self.clip(source.clip_ids[source.clip_ids.len() - 1]).cloned().unwrap_or_else(|| template.clone());
        let rate = self.settings.frame_rate;
        let origin = rate.snap(start.unwrap_or(source.start));
        if origin < Time::ZERO { return Err(EditError::OutOfRange.into()); }
        let mut copy = self.clone();
        let p = &mut copy;
        p.tracks[t].clips.retain(|c| !source.clip_ids.contains(&c.id));
        let mut pieces: Vec<Clip> = vec![];
        let mut exact = 0.0;
        let group = (plan.segments.len() > 1).then(Id::new);
        template.set_clip_keyframes(&ClipKeyframes::default());
        template.transition_in = None;
        template.link_id = None;
        template.fade_in = Time::ZERO; template.fade_out = Time::ZERO;
        let frame = rate.frame();
        for segment in &plan.segments {
            let from = origin + rate.snap(Time::seconds(exact));
            exact += segment.duration().as_seconds();
            let mut to = origin + rate.snap(Time::seconds(exact));
            while to > from && segment.source_start + (to - from) > item.duration + Time(64) { to -= frame; }
            if to - from < frame { continue; }
            let mut piece = template.clone();
            piece.id = Id::new();
            piece.renew_effect_ids();
            piece.start = from;
            piece.duration = to - from;
            piece.source_start = segment.source_start;
            piece.group_id = group;
            pieces.push(piece);
        }
        if pieces.is_empty() { return Err(MusicRemixError::TooShort); }
        let range = TimeRange::new(pieces[0].start, pieces[pieces.len() - 1].end() - pieces[0].start);
        if p.tracks[t].clips.iter().any(|c| c.range().overlaps(&range)) { return Err(MusicRemixError::NoRoom); }
        pieces[0].fade_in = first_clip.fade_in;
        let n = pieces.len();
        pieces[n - 1].fade_out = last_clip.fade_out;
        for piece in pieces.iter_mut() { p.clamp_fades(piece); }
        let fade = match crossfade {
            MusicRemixCrossfade::None => None,
            MusicRemixCrossfade::Short => Some(frame.max(rate.floor(Time::seconds(0.05)))),
            MusicRemixCrossfade::Beat => Some(frame.max(rate.floor(plan.beat))),
        };
        let ids: Vec<Id> = pieces.iter().map(|c| c.id).collect();
        p.tracks[t].clips.extend(pieces);
        p.tracks[t].clips.sort_by_key(|c| c.start);
        if let Some(fade) = fade {
            for id in &ids[1..] { p.set_transition(*id, Some(Transition::new(TransitionKind::CrossDissolve, fade)))?; }
        }
        p.prune_groups();
        *self = copy;
        Ok(ids)
    }
}
