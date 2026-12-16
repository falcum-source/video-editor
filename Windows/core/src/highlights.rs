//! "Find highlights" for long gameplay recordings, as in Core/Sources/EditorCore/Highlights.swift: every second of a
//! media file gets a score from several cues, and the best stretches become highlights, put on the timeline as
//! markers, as subclips in a "Highlights" bin, or assembled in order in a new sequence.
//!
//! The cues (`HighlightCue`), each read per second of the file's own time: action (sudden rises in loudness),
//! intensity (loud over about five seconds), voice (the player's voice louder and higher than usual), keywords
//! (excited words in the transcript), motion (the picture changing) and region (new detail in the kill-feed corner).
//! The app reads the file in the background into `HighlightSignals` with `HighlightAudioAnalyzer` and
//! `HighlightVideoAccumulator`; everything after that is here and instant: `HighlightScorer` scores each second,
//! `HighlightFinder` picks the peaks, merges near ones, pads them and keeps their lengths in bounds.

use crate::bins::{fold_text, BinError};
use crate::edits::{EditError, PlaceMode};
use crate::model::*;
use crate::scenes::SceneSignal;
use crate::time::{FrameRate, Time, TimeRange};
use crate::transcript::TranscriptWord;
use crate::transitions::{Transition, TransitionKind};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};

/// One kind of evidence that a moment is a highlight.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HighlightCue { Action, Intensity, Voice, Keywords, Motion, Region }

impl HighlightCue {
    pub const ALL: [HighlightCue; 6] = [HighlightCue::Action, HighlightCue::Intensity, HighlightCue::Voice, HighlightCue::Keywords,
                                         HighlightCue::Motion, HighlightCue::Region];
    pub fn raw(self) -> &'static str {
        match self {
            HighlightCue::Action => "action", HighlightCue::Intensity => "intensity", HighlightCue::Voice => "voice",
            HighlightCue::Keywords => "keywords", HighlightCue::Motion => "motion", HighlightCue::Region => "region",
        }
    }
    pub fn title(self) -> &'static str {
        match self {
            HighlightCue::Action => "Action", HighlightCue::Intensity => "Intensity", HighlightCue::Voice => "Voice",
            HighlightCue::Keywords => "Words", HighlightCue::Motion => "Motion", HighlightCue::Region => "On screen",
        }
    }
}

// MARK: - Keywords

/// An excited word or phrase heard in a transcript, in the file's own time.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct HighlightKeywordHit {
    pub time: Time,
    pub duration: Time,
    /// The phrase as listed (or the stretched word as heard, for "yesss").
    pub phrase: String,
    pub weight: f64,
}

/// The excited words and phrases looked for in transcripts, each with a weight (1: a sure sign, 0.5: a hint).
/// Matching ignores case, accents, punctuation and apostrophes, and letters held long ("gooooo" is "go"). A word
/// with a letter held three times or more is a hint of its own.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HighlightKeywords {
    pub phrases: BTreeMap<String, f64>,
    /// Weight of a word with a letter held long ("yesss", "noooo"); 0 to ignore them.
    pub stretched_word_weight: f64,
}

const STRONG: &[&str] = &[
    // English
    "lets go", "oh my god", "oh my gosh", "omg", "clutch", "ace", "no way", "holy", "insane",
    "headshot", "one tap", "one tapped", "triple kill", "quad kill", "double kill", "multi kill", "team wipe",
    "wiped", "get in", "what a shot", "are you kidding", "you kidding me", "oh no", "hell yeah",
    "huge", "massive", "sheesh", "noscope", "no scope", "flick",
    // Dutch / Flemish
    "kom op", "oh mijn god", "allee", "allez", "ongelooflijk", "zalig", "wat een schot", "nee toch", "amai", "wauw",
    // French
    "oh mon dieu", "incroyable", "cest fou", "trop fort", "cest pas possible", "quel tir", "mais non",
    // German
    "los gehts", "oh mein gott", "wahnsinn", "krass", "alter", "unglaublich", "was fur ein schuss",
    // Spanish
    "vamos", "dios mio", "increible", "que locura", "no puede ser", "madre mia",
    // Portuguese
    "vamo", "vamoo", "meu deus", "caramba", "que isso", "nao acredito",
    // Italian
    "andiamo", "dio mio", "pazzesco", "incredibile",
];
const HINTS: &[&str] = &[
    "yes", "wow", "nice", "what", "gg", "ez", "easy", "dude", "bro", "lol", "haha", "hahaha", "oh", "go",
    "ja", "jaa", "oui", "si", "sim", "boom", "pog", "poggers", "crazy", "sick", "clean", "unreal",
];

/// Punctuation as Foundation's `punctuationCharacters` has it (symbols such as "$" or "+" are not).
fn is_punctuation(c: char) -> bool {
    (c.is_ascii_punctuation() && !"$+<=>^`|~".contains(c))
        || "‘’‚‛“”„‟…‐‑‒–—―¡¿«»‹›·•′″§¶†‡※⁂、。〈〉《》「」『』【】〔〕！？，．：；".contains(c)
}

impl HighlightKeywords {
    /// English, Dutch, French, German, Spanish, Portuguese and Italian gaming exclamations.
    pub fn standard() -> HighlightKeywords {
        let mut phrases = BTreeMap::new();
        for s in STRONG { phrases.insert(s.to_string(), 1.0); }
        for h in HINTS { phrases.insert(h.to_string(), 0.4); }
        HighlightKeywords { phrases, stretched_word_weight: 0.5 }
    }

    /// A text as matching sees it: lower case, no accents or apostrophes, letters held long cut to one, words
    /// split at anything that isn't a letter or digit.
    pub fn tokens(text: &str) -> Vec<String> {
        let folded: String = fold_text(text).to_lowercase().chars().filter(|&c| c != '\'' && c != '’').collect();
        let mut out = vec![];
        let mut word = String::new();
        for ch in folded.chars() {
            if ch.is_alphanumeric() { word.push(ch); } else if !word.is_empty() { out.push(std::mem::take(&mut word)); }
        }
        if !word.is_empty() { out.push(word); }
        out.iter().map(|w| Self::unstretched(w)).collect()
    }

    /// Runs of three or more of the same letter cut to one ("gooo" → "go"; "good" stays).
    pub fn unstretched(word: &str) -> String {
        let chars: Vec<char> = word.chars().collect();
        let (mut out, mut i) = (String::new(), 0);
        while i < chars.len() {
            let mut j = i;
            while j < chars.len() && chars[j] == chars[i] { j += 1; }
            if j - i >= 3 { out.push(chars[i]); } else { out.extend(&chars[i..j]); }
            i = j;
        }
        out
    }

    pub fn is_stretched(word: &str) -> bool {
        let chars: Vec<char> = word.to_lowercase().chars().collect();
        if chars.len() < 3 { return false; }
        (2..chars.len()).any(|i| chars[i].is_alphabetic() && chars[i] == chars[i - 1] && chars[i] == chars[i - 2])
    }

    /// Every phrase heard in a transcript's words (in time order). Longer phrases win over the words inside them.
    pub fn hits(&self, words: &[TranscriptWord]) -> Vec<HighlightKeywordHit> {
        // Each transcript word may hold several tokens ("let's go!" as one word); each token keeps its word's time.
        let mut tokens: Vec<(String, usize)> = vec![];
        for (w, word) in words.iter().enumerate() { for t in Self::tokens(&word.text) { tokens.push((t, w)); } }
        let mut table: HashMap<Vec<String>, (String, f64)> = HashMap::new();
        let mut longest = 1;
        for (phrase, &weight) in self.phrases.iter().filter(|(_, w)| **w > 0.0) {
            let key = Self::tokens(phrase);
            if key.is_empty() { continue; }
            // Two phrases the same once matched: the heavier, then the first by name.
            if let Some(known) = table.get(&key) {
                if known.1 > weight || (known.1 == weight && known.0.as_str() < phrase.as_str()) { continue; }
            }
            longest = longest.max(key.len());
            table.insert(key, (phrase.clone(), weight));
        }
        let mut out: Vec<HighlightKeywordHit> = vec![];
        let mut i = 0;
        while i < tokens.len() {
            let mut matched = 0;
            for n in (1..=longest.min(tokens.len() - i)).rev() {
                let key: Vec<String> = tokens[i..i + n].iter().map(|t| t.0.clone()).collect();
                let Some(found) = table.get(&key) else { continue };
                let (first, last) = (&words[tokens[i].1], &words[tokens[i + n - 1].1]);
                out.push(HighlightKeywordHit { time: first.start, duration: (last.end() - first.start).max(Time::ZERO),
                                               phrase: found.0.clone(), weight: found.1 });
                matched = n;
                break;
            }
            if matched == 0 {
                let word = &words[tokens[i].1];
                if self.stretched_word_weight > 0.0 && Self::is_stretched(&word.text) && out.last().is_none_or(|h| h.time != word.start) {
                    out.push(HighlightKeywordHit { time: word.start, duration: word.duration,
                                                   phrase: word.text.trim_matches(is_punctuation).to_string(),
                                                   weight: self.stretched_word_weight });
                }
                matched = 1;
            }
            i += matched;
        }
        out
    }
}

// MARK: - Reading the sound

/// What `HighlightAudioAnalyzer` found, one value per second of the sound.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct HighlightAudioFeatures {
    /// Mean level in the second, dBFS (−100 for silence).
    pub loudness: Vec<f32>,
    /// The strongest sudden rise in the second: dB above the quieter part of the 200 ms before it (0: none).
    pub transients: Vec<f32>,
    /// How many sudden rises of `BURST_RISE` or more start in the second.
    pub bursts: Vec<f32>,
    /// The voice's pitch in the second (median of its voiced moments), Hz; 0 when nothing voiced. Empty when the
    /// analyzer didn't track pitch.
    pub pitch: Vec<f32>,
    /// The share of the second that is voiced (0…1). Empty when the analyzer didn't track pitch.
    pub voiced: Vec<f32>,
}

impl HighlightAudioFeatures {
    pub fn seconds(&self) -> usize { self.loudness.len() }
}

/// Reads one sound stream for highlights, a buffer at a time. Blocks of 25 ms: their level, how far it rises over
/// the 200 ms before (a shot, a hit), and with `tracks_pitch` the voice's pitch.
#[derive(Clone, Debug)]
pub struct HighlightAudioAnalyzer {
    pub sample_rate: f64,
    pub tracks_pitch: bool,
    block: usize,
    decimation: usize,
    pending: Vec<f32>,
    last_block: Vec<f32>,
    history: Vec<f32>,
    block_index: usize,
    rising: bool,
    second: usize,
    power: f64,
    blocks: usize,
    max_rise: f32,
    rises: usize,
    voiced_blocks: usize,
    pitches: Vec<f32>,
    out: HighlightAudioFeatures,
}

impl HighlightAudioAnalyzer {
    pub const BLOCK_SECONDS: f64 = 0.025;
    /// A rise of this many dB over the 200 ms before counts as a shot in `bursts`.
    pub const BURST_RISE: f32 = 9.0;
    /// Blocks quieter than this (dBFS) are neither a shot nor a voice.
    pub const FLOOR: f32 = -50.0;

    pub fn new(sample_rate: f64, tracks_pitch: bool) -> HighlightAudioAnalyzer {
        let sample_rate = if sample_rate > 0.0 { sample_rate } else { 48_000.0 };
        HighlightAudioAnalyzer {
            sample_rate, tracks_pitch,
            block: ((sample_rate * Self::BLOCK_SECONDS).round() as usize).max(8),
            decimation: ((sample_rate / 5_000.0) as usize).max(1),
            pending: vec![], last_block: vec![], history: vec![], block_index: 0, rising: false, second: 0,
            power: 0.0, blocks: 0, max_rise: 0.0, rises: 0, voiced_blocks: 0, pitches: vec![], out: Default::default(),
        }
    }

    /// Adds the next samples (one channel, −1…1).
    pub fn add(&mut self, samples: &[f32]) {
        let mut i = 0;
        while i < samples.len() {
            let take = (self.block - self.pending.len()).min(samples.len() - i);
            self.pending.extend_from_slice(&samples[i..i + take]);
            i += take;
            if self.pending.len() == self.block { self.process(); self.pending.clear(); }
        }
    }

    /// The features of everything added (a last part-block counts as a block).
    pub fn finish(&self) -> HighlightAudioFeatures {
        let mut copy = self.clone();
        if !copy.pending.is_empty() { copy.process(); }
        if copy.blocks > 0 { copy.close_second(); }
        if !copy.tracks_pitch { copy.out.pitch.clear(); copy.out.voiced.clear(); }
        copy.out
    }

    fn process(&mut self) {
        let x = self.pending.clone();
        let start = self.block_index * self.block;
        self.block_index += 1;
        let s = (start as f64 / self.sample_rate) as usize;
        while s > self.second { self.close_second(); self.second += 1; }

        let sum: f64 = x.iter().map(|&v| v as f64 * v as f64).sum();
        let p = sum / x.len().max(1) as f64;
        let db = (10.0 * (p + 1e-10).log10()) as f32;
        let mut rise = 0f32;
        if self.history.len() == 8 {
            // Against the quieter part of the 200 ms before (its lower quartile), so each shot of a burst counts.
            let mut sorted = self.history.clone();
            sorted.sort_by(|a, b| a.total_cmp(b));
            let quiet = sorted[sorted.len() / 4];
            rise = (db - (10.0 * (quiet as f64 + 1e-10).log10()) as f32).max(0.0);
        }
        if db < Self::FLOOR { rise = 0.0; }
        self.history.push(p as f32);
        if self.history.len() > 8 { self.history.remove(0); }
        self.power += p;
        self.blocks += 1;
        self.max_rise = self.max_rise.max(rise);
        let is_rising = rise >= Self::BURST_RISE;
        if is_rising && !self.rising { self.rises += 1; }
        self.rising = is_rising;

        if self.tracks_pitch && db >= Self::FLOOR && !self.last_block.is_empty() {
            let joined: Vec<f32> = self.last_block.iter().chain(&x).copied().collect();
            if let Some(f0) = Self::pitch(&joined, self.sample_rate, self.decimation) {
                self.pitches.push(f0);
                self.voiced_blocks += 1;
            }
        }
        self.last_block = x;
    }

    fn close_second(&mut self) {
        if self.blocks == 0 { self.append_empty(); return; }
        let level = (10.0 * (self.power / self.blocks as f64 + 1e-10).log10()) as f32;
        self.out.loudness.push(if level.is_finite() { level.clamp(-100.0, 0.0) } else { -100.0 });
        self.out.transients.push(self.max_rise);
        self.out.bursts.push(self.rises as f32);
        let mut sorted = self.pitches.clone();
        sorted.sort_by(|a, b| a.total_cmp(b));
        self.out.pitch.push(if sorted.is_empty() { 0.0 } else { sorted[sorted.len() / 2] });
        self.out.voiced.push(self.voiced_blocks as f32 / self.blocks as f32);
        self.power = 0.0; self.blocks = 0; self.max_rise = 0.0; self.rises = 0; self.voiced_blocks = 0;
        self.pitches.clear();
    }

    fn append_empty(&mut self) {
        self.out.loudness.push(-100.0); self.out.transients.push(0.0); self.out.bursts.push(0.0);
        self.out.pitch.push(0.0); self.out.voiced.push(0.0);
    }

    /// The pitch of a short stretch of voice (Hz), None when it isn't voiced: the normalised square difference
    /// (McLeod) on the sound averaged down by `decimation`, its first peak within 85 % of the highest.
    pub fn pitch(x: &[f32], sample_rate: f64, decimation: usize) -> Option<f32> {
        let d = decimation.max(1);
        let n = x.len() / d;
        if n < 32 { return None; }
        let y: Vec<f32> = (0..n).map(|i| { let mut s = 0f32; for k in 0..d { s += x[i * d + k]; } s / d as f32 }).collect();
        let rate = sample_rate / d as f64;
        let min_lag = ((rate / 500.0) as usize).max(2);
        let max_lag = (n / 2).min((rate / 75.0).ceil() as usize);
        if max_lag <= min_lag + 2 { return None; }
        let mut nsdf = vec![0f32; max_lag + 2];
        for lag in min_lag..=max_lag + 1 {
            let (mut r, mut e) = (0f32, 0f32);
            for i in 0..n.saturating_sub(lag) {
                let (a, b) = (y[i], y[i + lag]);
                r += a * b;
                e += a * a + b * b;
            }
            nsdf[lag] = if e > 1e-9 { 2.0 * r / e } else { 0.0 };
        }
        let best = (min_lag..=max_lag).map(|l| nsdf[l]).fold(0f32, f32::max);
        if best < 0.6 { return None; }
        for lag in (min_lag + 1)..=max_lag {
            if nsdf[lag] >= 0.85 * best && nsdf[lag] >= nsdf[lag - 1] && nsdf[lag] >= nsdf[lag + 1] {
                // Parabolic interpolation around the peak.
                let (a, b, c) = (nsdf[lag - 1], nsdf[lag], nsdf[lag + 1]);
                let den = a - 2.0 * b + c;
                let shift = if den.abs() > 1e-9 { 0.5 * (a - c) / den } else { 0.0 };
                let period = lag as f64 + shift.clamp(-0.5, 0.5) as f64;
                return Some((rate / period) as f32);
            }
        }
        None
    }
}

// MARK: - Reading the picture

/// A part of the picture to watch (the kill feed, a score), as fractions of the upright picture, from its top left.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct HighlightRegion { pub x: f64, pub y: f64, pub width: f64, pub height: f64 }

impl HighlightRegion {
    pub const TOP_RIGHT_FEED: HighlightRegion = HighlightRegion { x: 0.68, y: 0.02, width: 0.30, height: 0.22 };
    pub const TOP_LEFT_FEED: HighlightRegion = HighlightRegion { x: 0.02, y: 0.02, width: 0.30, height: 0.22 };

    /// Inside the picture, at least 2 % each way.
    pub fn clamped(&self) -> HighlightRegion {
        let ok = |v: f64, fallback: f64| if v.is_finite() { v } else { fallback };
        let (x0, y0) = (ok(self.x, 0.0).clamp(0.0, 0.98), ok(self.y, 0.0).clamp(0.0, 0.98));
        let w = ok(self.width, 1.0).max(0.02).min(1.0 - x0);
        let h = ok(self.height, 1.0).max(0.02).min(1.0 - y0);
        HighlightRegion { x: x0, y: y0, width: w, height: h }
    }

    /// The pixels it covers in a picture of that size (at least one each way): columns, rows.
    pub fn pixel_bounds(&self, w: usize, h: usize) -> (std::ops::Range<usize>, std::ops::Range<usize>) {
        let r = self.clamped();
        let x0 = ((r.x * w as f64).floor().max(0.0) as usize).min(w.saturating_sub(1));
        let y0 = ((r.y * h as f64).floor().max(0.0) as usize).min(h.saturating_sub(1));
        let x1 = w.min((x0 + 1).max(((r.x + r.width) * w as f64).ceil() as usize));
        let y1 = h.min((y0 + 1).max(((r.y + r.height) * h as f64).ceil() as usize));
        (x0..x1, y0..y1)
    }

    /// How much fine detail a grey picture of the region holds: the mean step between neighbouring pixels, 0…1.
    pub fn detail(luma: &[u8], width: usize) -> f32 {
        if width <= 1 || luma.len() < width { return 0.0; }
        let rows = luma.len() / width;
        let mut sum = 0i64;
        for r in 0..rows {
            let base = r * width;
            for c in 1..width { sum += (luma[base + c] as i64 - luma[base + c - 1] as i64).abs(); }
        }
        sum as f32 / (rows * (width - 1)) as f32 / 255.0
    }

    /// The mean change between two grey pictures of the region, 0…1 (0 when their sizes differ).
    pub fn difference(a: &[u8], b: &[u8]) -> f32 {
        if a.len() != b.len() || a.is_empty() { return 0.0; }
        let sum: i64 = a.iter().zip(b).map(|(x, y)| (*x as i64 - *y as i64).abs()).sum();
        sum as f32 / a.len() as f32 / 255.0
    }
}

/// What `HighlightVideoAccumulator` found, one value per second of the picture.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct HighlightVideoFeatures {
    /// Mean change between the frames read in the second (colour histogram distance, 0…1).
    pub motion: Vec<f32>,
    /// The most new detail that appeared in the region in the second (0…1); empty without a region.
    pub region: Vec<f32>,
}

impl HighlightVideoFeatures {
    /// The motion of a file already read for scene detection, per second. Seconds it doesn't cover are 0.
    pub fn from_scenes(scenes: &SceneSignal, seconds: usize) -> HighlightVideoFeatures {
        let (mut sum, mut count) = (vec![0f64; seconds], vec![0usize; seconds]);
        for (i, t) in scenes.times.iter().enumerate() {
            if i == 0 || i >= scenes.difference.len() { continue; }
            let s = t.as_seconds().trunc();
            if s < 0.0 || s as usize >= sum.len() { continue; }
            sum[s as usize] += scenes.difference[i] as f64;
            count[s as usize] += 1;
        }
        HighlightVideoFeatures { motion: (0..seconds).map(|s| if count[s] > 0 { (sum[s] / count[s] as f64) as f32 } else { 0.0 }).collect(), region: vec![] }
    }
}

/// Turns frames read in time order into per-second motion and region change. Give each frame's colour histogram
/// (as scene detection makes it) and, when a region is watched, its grey pixels.
#[derive(Clone, Debug, Default)]
pub struct HighlightVideoAccumulator {
    previous: Option<Vec<f32>>,
    previous_region: Option<Vec<u8>>,
    previous_detail: f32,
    motion_sum: Vec<f64>,
    motion_count: Vec<usize>,
    region_max: Vec<f32>,
    watches_region: bool,
}

impl HighlightVideoAccumulator {
    pub fn add(&mut self, time: Time, histogram: &[f32], region: Option<&[u8]>, region_width: usize) {
        let s = time.as_seconds().trunc().max(0.0) as usize;
        while self.motion_sum.len() <= s { self.motion_sum.push(0.0); self.motion_count.push(0); self.region_max.push(0.0); }
        let h = SceneSignal::normalized(histogram);
        if let Some(previous) = &self.previous {
            if !h.is_empty() {
                self.motion_sum[s] += SceneSignal::distance(previous, &h) as f64;
                self.motion_count[s] += 1;
            }
        }
        if !h.is_empty() { self.previous = Some(h); }
        if let Some(region) = region.filter(|r| region_width > 0 && !r.is_empty()) {
            self.watches_region = true;
            let detail = HighlightRegion::detail(region, region_width);
            if let Some(before) = &self.previous_region {
                // New detail appearing (an entry added) counts fully; any change (it moved, it went) half.
                let value = ((detail - self.previous_detail).max(0.0) * 4.0).max(HighlightRegion::difference(before, region) * 0.5);
                self.region_max[s] = self.region_max[s].max(value.min(1.0));
            }
            self.previous_region = Some(region.to_vec());
            self.previous_detail = detail;
        }
    }

    pub fn finish(&self, seconds: Option<usize>) -> HighlightVideoFeatures {
        let n = seconds.unwrap_or(self.motion_sum.len());
        let (mut motion, mut region) = (vec![0f32; n], vec![0f32; n]);
        for s in 0..n.min(self.motion_sum.len()) {
            motion[s] = if self.motion_count[s] > 0 { (self.motion_sum[s] / self.motion_count[s] as f64) as f32 } else { 0.0 };
            region[s] = self.region_max[s];
        }
        HighlightVideoFeatures { motion, region: if self.watches_region { region } else { vec![] } }
    }
}

// MARK: - The signals of one recording

/// Everything read from one media file for highlights, per second of its own time. Saved by the app beside the
/// project (`highlights-<media id>.json`) so new settings need no new reading.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HighlightSignals {
    #[serde(default = "one")]
    pub format: i64,
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    pub duration: Time,
    /// The main sound (the game, or everything), when read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio: Option<HighlightAudioFeatures>,
    /// The voice (a microphone stream, or the main sound when the file has only one), when read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice: Option<HighlightAudioFeatures>,
    /// Which sound stream `voice` came from (0 = the first), None when it is the main sound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_stream: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video: Option<HighlightVideoFeatures>,
    /// The region `video.region` watched.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<HighlightRegion>,
}

fn one() -> i64 { 1 }

impl HighlightSignals {
    pub const CURRENT_FORMAT: i64 = 1;

    pub fn new(media_id: Id, duration: Time) -> HighlightSignals {
        HighlightSignals { format: Self::CURRENT_FORMAT, media_id, duration, audio: None, voice: None, voice_stream: None, video: None, region: None }
    }

    /// Whole seconds covered (a last part-second counts).
    pub fn seconds(&self) -> usize { self.duration.as_seconds().ceil().max(0.0) as usize }
}

// MARK: - Scoring

/// How much each cue counts (0 leaves it out).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct HighlightWeights { pub action: f64, pub intensity: f64, pub voice: f64, pub keywords: f64, pub motion: f64, pub region: f64 }

impl Default for HighlightWeights {
    fn default() -> Self { HighlightWeights { action: 1.0, intensity: 0.6, voice: 1.0, keywords: 1.2, motion: 0.4, region: 1.0 } }
}

impl HighlightWeights {
    /// A cue's weight, kept within 0…10 (0 when not a number).
    pub fn get(&self, cue: HighlightCue) -> f64 {
        let w = match cue {
            HighlightCue::Action => self.action, HighlightCue::Intensity => self.intensity, HighlightCue::Voice => self.voice,
            HighlightCue::Keywords => self.keywords, HighlightCue::Motion => self.motion, HighlightCue::Region => self.region,
        };
        if w.is_finite() { w.clamp(0.0, 10.0) } else { 0.0 }
    }
    pub fn set(&mut self, cue: HighlightCue, value: f64) {
        match cue {
            HighlightCue::Action => self.action = value, HighlightCue::Intensity => self.intensity = value,
            HighlightCue::Voice => self.voice = value, HighlightCue::Keywords => self.keywords = value,
            HighlightCue::Motion => self.motion = value, HighlightCue::Region => self.region = value,
        }
    }
}

/// A recording's score per second, with each cue's own part (each 0…1).
#[derive(Clone, Debug, PartialEq, Default)]
pub struct HighlightScores {
    /// The combined score, 0…1, per second.
    pub seconds: Vec<f64>,
    /// Each cue that was read, scaled 0…1 against the recording, per second.
    pub parts: BTreeMap<HighlightCue, Vec<f64>>,
    pub keyword_hits: Vec<HighlightKeywordHit>,
}

pub struct HighlightScorer;

impl HighlightScorer {
    /// How much of the score is the strongest single cue (the rest is the weighted mean of all of them).
    pub const STRONGEST_SHARE: f64 = 0.5;

    /// Scores every second. `keyword_hits` from `HighlightKeywords::hits` on the file's transcript.
    pub fn score(signals: &HighlightSignals, keyword_hits: &[HighlightKeywordHit], weights: &HighlightWeights) -> HighlightScores {
        let n = signals.seconds();
        let mut parts: BTreeMap<HighlightCue, Vec<f64>> = BTreeMap::new();
        if let Some(audio) = signals.audio.as_ref().filter(|a| !a.loudness.is_empty()) {
            parts.insert(HighlightCue::Action, Self::action(audio, n));
            parts.insert(HighlightCue::Intensity, Self::intensity(audio, n));
        }
        let voice = signals.voice.as_ref().or(signals.audio.as_ref().filter(|a| !a.voiced.is_empty()));
        if let Some(voice) = voice.filter(|v| !v.loudness.is_empty()) { parts.insert(HighlightCue::Voice, Self::excitement(voice, n)); }
        if !keyword_hits.is_empty() { parts.insert(HighlightCue::Keywords, Self::keywords(keyword_hits, n)); }
        if let Some(video) = &signals.video {
            if !video.motion.is_empty() {
                parts.insert(HighlightCue::Motion, Self::normalize(&fit(&video.motion.iter().map(|&v| v as f64).collect::<Vec<_>>(), n, 0.0), 0.04));
            }
            if !video.region.is_empty() {
                parts.insert(HighlightCue::Region, Self::normalize(&fit(&video.region.iter().map(|&v| v as f64).collect::<Vec<_>>(), n, 0.0), 0.03));
            }
        }
        let used: Vec<HighlightCue> = HighlightCue::ALL.into_iter().filter(|c| parts.contains_key(c) && weights.get(*c) > 0.0).collect();
        let total: f64 = used.iter().map(|c| weights.get(*c)).sum();
        let strongest_weight = used.iter().map(|c| weights.get(*c)).reduce(f64::max).unwrap_or(1.0);
        let mut combined = vec![0f64; n];
        if total > 0.0 {
            for (s, out) in combined.iter_mut().enumerate() {
                let (mut mean, mut strongest) = (0.0, 0.0f64);
                for cue in &used {
                    let v = parts[cue][s] * weights.get(*cue);
                    mean += v;
                    strongest = strongest.max(v / strongest_weight);
                }
                *out = (1.0 - Self::STRONGEST_SHARE) * mean / total + Self::STRONGEST_SHARE * strongest;
            }
        }
        HighlightScores { seconds: smooth3(&combined), parts, keyword_hits: keyword_hits.to_vec() }
    }

    fn action(a: &HighlightAudioFeatures, n: usize) -> Vec<f64> {
        let rise = Self::normalize(&fit(&a.transients.iter().map(|&v| v as f64).collect::<Vec<_>>(), n, 0.0), 8.0);
        // Shots over about three seconds: a burst of fire.
        let shots = fit(&a.bursts.iter().map(|&v| v as f64).collect::<Vec<_>>(), n, 0.0);
        let window: Vec<f64> = (0..n).map(|s| (s.saturating_sub(1)..=(s + 1).min(n - 1)).map(|k| shots[k]).sum()).collect();
        let burst = Self::normalize(&window, 4.0);
        (0..n).map(|i| rise[i].max(burst[i])).collect()
    }

    fn intensity(a: &HighlightAudioFeatures, n: usize) -> Vec<f64> {
        // Mean power over five seconds, in dB.
        let power = fit(&a.loudness.iter().map(|&v| 10f64.powf(v as f64 / 10.0)).collect::<Vec<_>>(), n, 0.0);
        let out: Vec<f64> = (0..n).map(|s| {
            let (lo, hi) = (s.saturating_sub(2), (s + 2).min(n - 1));
            let sum: f64 = (lo..=hi).map(|k| power[k]).sum();
            10.0 * (sum / (hi - lo + 1) as f64 + 1e-10).log10()
        }).collect();
        Self::normalize(&out, 4.0)
    }

    /// The voice against its own usual level and pitch: louder by 2 dB or more (full at 10 dB), higher by a
    /// semitone or more (full at 6), weighted by how much of the second is voiced.
    fn excitement(v: &HighlightAudioFeatures, n: usize) -> Vec<f64> {
        let loud = fit(&v.loudness.iter().map(|&x| x as f64).collect::<Vec<_>>(), n, -100.0);
        let has_pitch = !v.voiced.is_empty();
        let voiced = fit(&v.voiced.iter().map(|&x| x as f64).collect::<Vec<_>>(), n, 0.0);
        let pitch = fit(&v.pitch.iter().map(|&x| x as f64).collect::<Vec<_>>(), n, 0.0);
        let mut speaking: Vec<usize> = (0..n).filter(|&s| if has_pitch { voiced[s] >= 0.15 } else { loud[s] > HighlightAudioAnalyzer::FLOOR as f64 }).collect();
        if speaking.len() < 5 { speaking = (0..n).collect(); }
        let base_level = median(&speaking.iter().map(|&s| loud[s]).collect::<Vec<_>>());
        let base_pitch = median(&speaking.iter().filter(|&&s| pitch[s] > 0.0).map(|&s| pitch[s]).collect::<Vec<_>>());
        (0..n).map(|s| {
            let l = ((loud[s] - base_level - 2.0) / 8.0).clamp(0.0, 1.0);
            if !has_pitch { return l; }
            let p = if pitch[s] > 0.0 && base_pitch > 0.0 { ((12.0 * (pitch[s] / base_pitch).log2() - 1.0) / 5.0).clamp(0.0, 1.0) } else { 0.0 };
            (0.55 * l + 0.45 * p) * (voiced[s] * 3.0).min(1.0)
        }).collect()
    }

    fn keywords(hits: &[HighlightKeywordHit], n: usize) -> Vec<f64> {
        let mut out = vec![0f64; n];
        for hit in hits {
            let s = hit.time.as_seconds().trunc();
            if s < 0.0 || s as usize >= n { continue; }
            let s = s as usize;
            out[s] += hit.weight;
            if s + 1 < n { out[s + 1] += 0.6 * hit.weight; }
        }
        out.into_iter().map(|v| v.min(1.0)).collect()
    }

    /// Scaled 0…1 against the recording itself: its median is 0, its 98th percentile (or the median plus
    /// `minimum_spread`, if more) is 1.
    pub fn normalize(x: &[f64], minimum_spread: f64) -> Vec<f64> {
        if x.is_empty() { return vec![]; }
        let mut sorted: Vec<f64> = x.iter().copied().filter(|v| v.is_finite()).collect();
        if sorted.is_empty() { return vec![0.0; x.len()]; }
        sorted.sort_by(|a, b| a.total_cmp(b));
        let mid = sorted[sorted.len() / 2];
        let high = sorted[(sorted.len() - 1).min(((sorted.len() - 1) as f64 * 0.98) as usize)];
        let spread = (high - mid).max(minimum_spread).max(1e-9);
        x.iter().map(|&v| if v.is_finite() { ((v - mid) / spread).clamp(0.0, 1.0) } else { 0.0 }).collect()
    }
}

fn median(x: &[f64]) -> f64 {
    if x.is_empty() { return 0.0; }
    let mut s = x.to_vec();
    s.sort_by(|a, b| a.total_cmp(b));
    s[s.len() / 2]
}

/// `x` cut or filled (with `empty`) to `n` values.
fn fit(x: &[f64], n: usize, empty: f64) -> Vec<f64> {
    let mut out: Vec<f64> = x.iter().take(n).copied().collect();
    out.resize(n, empty);
    out
}

/// Each second with half of its neighbours' (¼, ½, ¼).
fn smooth3(x: &[f64]) -> Vec<f64> {
    if x.len() <= 2 { return x.to_vec(); }
    (0..x.len()).map(|i| 0.25 * x[i.saturating_sub(1)] + 0.5 * x[i] + 0.25 * x[(i + 1).min(x.len() - 1)]).collect()
}

// MARK: - Picking the highlights

/// How highlights are picked from the scores.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HighlightSettings {
    /// Kept before the moment (the build-up) and after it (the reaction).
    pub pad_before: Time,
    pub pad_after: Time,
    /// Highlights shorter are lengthened, longer ones cut around their peak.
    pub min_length: Time,
    pub max_length: Time,
    /// Moments closer than this become one highlight (as long as it stays within `max_length`).
    pub merge_gap: Time,
    /// At most this many (the best ones); None: every one above the threshold. Left out of the JSON it is None,
    /// as Swift reads it, not the 10 a new value starts with.
    #[serde(default)]
    pub max_count: Option<i64>,
    /// The score a moment needs, 0…1; None: worked out from the recording.
    pub threshold: Option<f64>,
}

impl Default for HighlightSettings {
    fn default() -> Self {
        HighlightSettings { pad_before: Time::seconds(3.0), pad_after: Time::seconds(2.0), min_length: Time::seconds(4.0),
                            max_length: Time::seconds(30.0), merge_gap: Time::seconds(3.0), max_count: Some(10), threshold: None }
    }
}

impl HighlightSettings {
    /// Usable values: pads 0…30 s, a length of 1 s…10 min with the minimum not above the maximum, a gap of 0…60 s,
    /// a count of at least 1, a threshold of 0…1.
    pub fn clamped(&self) -> HighlightSettings {
        let mut s = *self;
        s.pad_before = self.pad_before.clamped(Time::ZERO, Time::seconds(30.0));
        s.pad_after = self.pad_after.clamped(Time::ZERO, Time::seconds(30.0));
        s.max_length = self.max_length.clamped(Time::seconds(1.0), Time::seconds(600.0));
        s.min_length = self.min_length.clamped(Time::seconds(1.0), s.max_length);
        s.merge_gap = self.merge_gap.clamped(Time::ZERO, Time::seconds(60.0));
        s.max_count = self.max_count.map(|c| c.max(1));
        s.threshold = self.threshold.map(|t| if t.is_finite() { t.clamp(0.0, 1.0) } else { 0.5 });
        s
    }
}

/// One highlight of a recording, in its own time.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Highlight {
    pub range: TimeRange,
    /// The best moment in it.
    pub peak: Time,
    /// Its peak's score, 0…1.
    pub score: f64,
    /// The cues that show it (their part at the peak's moment ½ or more), strongest first.
    #[serde(default)]
    pub cues: Vec<HighlightCue>,
    /// The excited words heard in it.
    #[serde(default)]
    pub keywords: Vec<String>,
}

impl Highlight {
    /// "Action, Voice · “clutch”", for a list or a marker's note.
    pub fn summary(&self) -> String {
        let mut text = self.cues.iter().map(|c| c.title()).collect::<Vec<_>>().join(", ");
        if !self.keywords.is_empty() {
            let words = self.keywords.iter().take(3).map(|k| format!("“{k}”")).collect::<Vec<_>>().join(" ");
            text = if text.is_empty() { words } else { format!("{text} · {words}") };
        }
        text
    }
}

pub struct HighlightFinder;

impl HighlightFinder {
    /// The threshold `HighlightSettings::threshold` None means for these scores.
    pub fn automatic_threshold(scores: &[f64]) -> f64 {
        if scores.is_empty() { return 0.5; }
        let mean = scores.iter().sum::<f64>() / scores.len() as f64;
        let variance = scores.iter().fold(0.0, |v, s| v + (s - mean) * (s - mean)) / scores.len() as f64;
        (mean + 1.5 * variance.sqrt()).clamp(0.25, 0.8)
    }

    /// The highlights in the scores, in time order: peaks above the threshold, best first (a peak near a better one
    /// joins it while that stays within `max_length`, or is dropped), each from where its score falls under half its
    /// peak, padded, kept within `min_length`…`max_length`, never overlapping, inside `within` (default: the whole
    /// recording, `duration` long) and on frames of `frame_rate`.
    pub fn find(scores: &HighlightScores, duration: Time, settings: &HighlightSettings, within: Option<TimeRange>,
                frame_rate: Option<FrameRate>) -> Vec<Highlight> {
        let s = settings.clamped();
        let score = &scores.seconds;
        let b_start = within.map_or(Time::ZERO, |w| w.start).max(Time::ZERO);
        let b_end = within.map_or(duration, |w| w.end()).min(duration);
        if score.is_empty() || b_end <= b_start { return vec![]; }
        let lo = b_start.as_seconds().trunc().max(0.0) as usize;
        let hi = score.len().min(b_end.as_seconds().ceil().max(0.0) as usize);
        if hi <= lo { return vec![]; }
        let threshold = s.threshold.unwrap_or_else(|| Self::automatic_threshold(&score[lo..hi])).max(0.05);

        // Peaks: above the threshold, higher than the second before, not lower than the one after.
        let mut peaks: Vec<usize> = (lo..hi).filter(|&i| {
            let left = if i > lo { score[i - 1] } else { -1.0 };
            let right = if i + 1 < hi { score[i + 1] } else { -1.0 };
            score[i] >= threshold && score[i] > left && score[i] >= right
        }).collect();
        peaks.sort_by(|&a, &b| if score[a] != score[b] { score[b].total_cmp(&score[a]) } else { a.cmp(&b) });

        #[derive(Clone)]
        struct Pick { start: f64, end: f64, peak: usize, core: (usize, usize) }
        let (before, after, gap) = (s.pad_before.as_seconds(), s.pad_after.as_seconds(), s.merge_gap.as_seconds());
        let (max_len, min_len) = (s.max_length.as_seconds(), s.min_length.as_seconds());
        let (first, last) = (b_start.as_seconds(), b_end.as_seconds());
        let mut picks: Vec<Pick> = vec![];
        for &p in &peaks {
            if s.max_count.is_some_and(|cap| picks.len() as i64 >= cap) { break; }
            if picks.iter().any(|k| (k.core.0..=k.core.1).contains(&p) || (p as f64 >= k.start && (p as f64) < k.end)) { continue; }
            let floor = (threshold * 0.75).max(score[p] * 0.5);
            let (mut l, mut r) = (p, p);
            while l > lo && score[l - 1] >= floor { l -= 1; }
            while r + 1 < hi && score[r + 1] >= floor { r += 1; }
            let mut pick = Pick { start: first.max(l as f64 - before), end: last.min((r + 1) as f64 + after), peak: p, core: (l, r) };
            // Join a better highlight it is near, when the two fit in one.
            if let Some(k) = picks.iter().position(|q| pick.start < q.end + gap && q.start < pick.end + gap) {
                let (start, end) = (picks[k].start.min(pick.start), picks[k].end.max(pick.end));
                if end - start <= max_len {
                    picks[k].start = start;
                    picks[k].end = end;
                    picks[k].core = (picks[k].core.0.min(l), picks[k].core.1.max(r));
                }
                continue;
            }
            pick.start = pick.start.min(pick.end);
            picks.push(pick);
        }

        // Lengths, then no overlaps.
        for pick in picks.iter_mut() {
            let (mut a, mut b) = (pick.start, pick.end);
            let peak = pick.peak as f64 + 0.5;
            if b - a > max_len {
                // Cut around the peak, with the build-up's share before it.
                let share = if before + after > 0.0 { before / (before + after) } else { 0.5 };
                a = (peak - max_len * share.max(0.3)).max(a).min(b - max_len);
                b = a + max_len;
            }
            if b - a < min_len {
                let extra = min_len - (b - a);
                a -= extra / 2.0;
                b += extra / 2.0;
                if a < first { b += first - a; a = first; }
                if b > last { a -= b - last; b = last; }
                a = first.max(a);
            }
            pick.start = a;
            pick.end = b;
        }
        picks.sort_by(|x, y| x.start.total_cmp(&y.start));
        let mut merged: Vec<Pick> = vec![];
        for pick in picks {
            let Some(prev) = merged.last_mut().filter(|prev| pick.start < prev.end) else { merged.push(pick); continue };
            if prev.end.max(pick.end) - prev.start <= max_len {
                prev.end = prev.end.max(pick.end);
                prev.core = (prev.core.0.min(pick.core.0), prev.core.1.max(pick.core.1));
                if score[pick.peak] > score[prev.peak] { prev.peak = pick.peak; }
            } else {
                let cut = (prev.end + pick.start) / 2.0;
                prev.end = cut;
                let mut next = pick;
                next.start = cut;
                merged.push(next);
            }
        }

        let mut previous_end = b_start;
        merged.into_iter().filter_map(|pick| {
            let (mut start, mut end) = (Time::seconds(pick.start), Time::seconds(pick.end));
            if let Some(rate) = frame_rate { start = rate.floor(start); end = rate.ceil(end); }
            start = start.max(b_start).max(previous_end);
            end = end.min(b_end);
            if end <= start { return None; }
            previous_end = end;
            let peak_time = Time::seconds(pick.peak as f64 + 0.5).max(start).min(end);
            let mut cues: Vec<(HighlightCue, f64)> = vec![];
            for cue in HighlightCue::ALL {
                let Some(part) = scores.parts.get(&cue) else { continue };
                let best = (pick.core.0..=pick.core.1).filter(|&i| i < part.len()).map(|i| part[i]).fold(0.0, f64::max);
                if best >= 0.5 { cues.push((cue, best)); }
            }
            cues.sort_by(|a, b| if a.1 != b.1 { b.1.total_cmp(&a.1) } else { a.0.raw().cmp(b.0.raw()) });
            let mut words: Vec<String> = vec![];
            for hit in scores.keyword_hits.iter().filter(|h| h.time >= start && h.time < end && h.weight >= 0.5) {
                if !words.contains(&hit.phrase) { words.push(hit.phrase.clone()); }
            }
            Some(Highlight { range: TimeRange::new(start, end - start), peak: peak_time, score: score[pick.peak],
                             cues: cues.into_iter().map(|c| c.0).collect(), keywords: words })
        }).collect()
    }
}

// MARK: - Using highlights in the project

#[derive(Clone, Debug, PartialEq)]
pub enum HighlightError {
    /// No highlight was given (or none fits the media).
    NoHighlights,
    /// None of the highlights is played by a clip on the timeline (for markers).
    NotOnTimeline,
    Edit(EditError),
    Bin(BinError),
}

impl From<EditError> for HighlightError { fn from(e: EditError) -> Self { HighlightError::Edit(e) } }
impl From<BinError> for HighlightError { fn from(e: BinError) -> Self { HighlightError::Bin(e) } }

impl std::fmt::Display for HighlightError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HighlightError::NoHighlights => f.write_str("No highlights were found."),
            HighlightError::NotOnTimeline => f.write_str("None of the highlights is on the timeline."),
            HighlightError::Edit(e) => e.fmt(f),
            HighlightError::Bin(e) => e.fmt(f),
        }
    }
}

/// The bin highlight subclips go in (a new one each time: "Highlights", "Highlights 2"…).
pub const HIGHLIGHT_BIN_NAME: &str = "Highlights";

impl Project {
    /// Puts a marker "Highlight 1", "Highlight 2"… (numbered in the highlights' order) where each highlight of a
    /// media file starts on the timeline: in every clip of that file (only `clip_ids` when given) that plays part
    /// of it, at the first frame of that part. Linked picture and sound give one marker; a frame that already has
    /// a marker gets none. Gives the markers added.
    pub fn add_highlight_markers(&mut self, highlights: &[Highlight], media_id: Id, clip_ids: Option<&HashSet<Id>>,
                                 color: MarkerColor) -> Result<Vec<Marker>, HighlightError> {
        if self.media_item(media_id).is_none() { return Err(EditError::NoSuchMedia.into()); }
        if highlights.is_empty() { return Err(HighlightError::NoHighlights); }
        let rate = self.settings.frame_rate;
        let mut taken: HashSet<Time> = self.markers.iter().map(|m| rate.snap(m.time)).collect();
        let mut places: Vec<(Time, usize, String)> = vec![];
        for (n, h) in highlights.iter().enumerate() {
            for track in &self.tracks {
                for clip in track.clips.iter().filter(|c| c.media_id == media_id && !c.freeze) {
                    if clip_ids.is_some_and(|only| !only.contains(&clip.id)) { continue; }
                    let piece = clip.source_range();
                    let (a, b) = (piece.start.max(h.range.start), piece.end().min(h.range.end()));
                    if b <= a { continue; }
                    let (t1, t2) = (clip.timeline_time_at_source(a), clip.timeline_time_at_source(b - Time(1)));
                    let t = rate.snap(t1.min(t2)).clamped(clip.start, clip.start.max(clip.end() - rate.frame()));
                    places.push((t, n, h.summary()));
                }
            }
        }
        places.sort_by_key(|p| (p.1, p.0));
        let mut added = vec![];
        for (time, n, _) in places {
            if taken.insert(time) { added.push(self.add_marker(time, &format!("Highlight {}", n + 1), color)); }
        }
        if added.is_empty() { return Err(HighlightError::NotOnTimeline); }
        Ok(added)
    }

    /// Makes a subclip of each highlight of a media file, "Highlight 1"…, in a new bin "Highlights" next to the
    /// media in the Project panel.
    pub fn make_highlight_subclips(&mut self, highlights: &[Highlight], media_id: Id, bin_name: &str, added_at: Option<f64>)
        -> Result<(Option<Id>, Vec<Id>), HighlightError> {
        if highlights.is_empty() { return Err(HighlightError::NoHighlights); }
        let ranges: Vec<TimeRange> = highlights.iter().map(|h| h.range).collect();
        let names: Vec<String> = (0..highlights.len()).map(|i| format!("Highlight {}", i + 1)).collect();
        let made = self.make_subclips(media_id, &ranges, &names, Some(bin_name), added_at)?;
        if made.1.is_empty() { return Err(HighlightError::NoHighlights); }
        Ok(made)
    }

    /// A new sequence with the highlights of a media file back to back, in the order given, each as the file is
    /// placed (a video with sound gets its sound linked), with a cross dissolve of `crossfade` between them (none at
    /// zero). Named `name` or "<media> highlights". Gives the sequence's id (also its media item's). Not inside an
    /// open nested sequence.
    pub fn assemble_highlights(&mut self, highlights: &[Highlight], media_id: Id, name: Option<&str>, crossfade: Time) -> Result<Id, HighlightError> {
        let item = self.media_item(media_id).cloned()
            .filter(|i| matches!(i.kind, MediaKind::Video | MediaKind::Audio) && i.duration >= self.frame())
            .ok_or(EditError::NoSuchMedia)?;
        if self.focused_sequence.is_some() { return Err(EditError::NoSuchSequence.into()); }
        let rate = self.settings.frame_rate;
        let trimmed = name.map(str::trim).unwrap_or("");
        let seq_name = if trimmed.is_empty() { format!("{} highlights", item.name) } else { trimmed.to_string() };
        let (kind, track_name) = if item.kind == MediaKind::Video { (TrackKind::Video, "Video 1") } else { (TrackKind::Audio, "Audio 1") };
        let seq = NestedSequence { id: Id::new(), name: seq_name.clone(), tracks: vec![Track::new(kind, track_name.into())], multicam: None };
        let mut p = self.clone();
        p.nested.push(seq.clone());
        let mut seq_item = MediaItem::new(&seq_name, MediaKind::Sequence, "", Time::ZERO);
        seq_item.id = seq.id;
        seq_item.has_audio = item.kind == MediaKind::Audio || item.has_audio;
        p.media.push(seq_item);
        let mut view = p.focused(seq.id).ok_or(EditError::NoSuchSequence)?;
        let m = view.media.iter().position(|i| i.id == media_id).ok_or(EditError::NoSuchSequence)?;
        let main = view.tracks[0].id;
        let mut placed = vec![];
        for h in highlights {
            let start = rate.snap(h.range.start.max(Time::ZERO));
            let end = item.duration.min(h.range.end());
            if end - start < rate.frame() { continue; }
            let length = Time(view.frames_in(end - start, 1.0) * view.frame().0);
            if length < view.frame() { continue; }
            // Placed as the whole file is (track choice, sound link), on a copy of the media item as long as the
            // highlight, then shown from the highlight's start (as subclips are placed).
            let at = view.tracks[view.track_index(main)?].end();
            view.media[m].duration = length;
            let clip = view.insert(media_id, main, at, PlaceMode::NearestFree, true)?;
            view.media[m] = item.clone();
            let linked: Vec<Id> = view.linked_clips(clip.id).iter().map(|c| c.id).collect();
            for id in linked {
                if let Some((t, c)) = view.locate(id) { view.tracks[t].clips[c].source_start = start; }
            }
            placed.push(clip.id);
        }
        if placed.is_empty() { return Err(HighlightError::NoHighlights); }
        if crossfade > Time::ZERO {
            for &id in &placed[1..] {
                let linked: Vec<Id> = view.linked_clips(id).iter().map(|c| c.id).collect();
                for c in linked { let _ = view.set_transition(c, Some(Transition::new(TransitionKind::CrossDissolve, crossfade))); }
            }
        }
        p.absorb(view);
        *self = p;
        Ok(seq.id)
    }
}
