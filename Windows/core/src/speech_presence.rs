//! A quick look at a stretch of sound for whether someone may be talking in it, before (and after) the speech
//! recogniser listens, as in Core/Sources/EditorCore/SpeechPresence.swift: so captions can tell "nothing to hear"
//! apart from "something like speech that wasn't made out".
//!
//! The sound is narrowed to the speech band (300–3400 Hz) and looked at in 20 ms frames. Frames with sound in that
//! band count as active; stretches where that sound rises and falls like syllables (its level in each second spreads
//! by several decibels) count as speech-like. Music and game sound can too, so this says "may have speech", never
//! "has speech".

use std::collections::HashSet;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SpeechPresence {
    /// The loudest 20 ms frame of the whole signal, in dBFS (−160 for silence).
    pub loudest_db: f64,
    /// How long it has sound in the speech band.
    pub active_seconds: f64,
    /// How long that sound rises and falls like syllables.
    pub speech_like_seconds: f64,
    /// How long was looked at.
    pub seconds: f64,
}

impl Default for SpeechPresence {
    fn default() -> Self { SpeechPresence { loudest_db: -160.0, active_seconds: 0.0, speech_like_seconds: 0.0, seconds: 0.0 } }
}

impl SpeechPresence {
    const SILENCE_DB: f64 = -60.0;
    /// Speech-band sound quieter than this isn't counted (far below a voice at any normal level).
    const ACTIVE_DB: f64 = -50.0;
    const FRAME_SECONDS: f64 = 0.02;
    /// The spread (standard deviation, in dB) of a second's speech-band level above which it counts as speech-like.
    const SYLLABLE_SPREAD_DB: f64 = 4.0;

    /// Nothing to hear: no frame above −60 dBFS.
    pub fn is_silent(&self) -> bool { self.loudest_db < Self::SILENCE_DB }
    /// Something in it may be someone talking (a second or more that rises and falls like speech).
    pub fn may_have_speech(&self) -> bool { self.speech_like_seconds >= 1.0 }

    /// Several stretches as one.
    pub fn combined(parts: &[SpeechPresence]) -> SpeechPresence {
        parts.iter().fold(SpeechPresence::default(), |sum, part| SpeechPresence {
            loudest_db: sum.loudest_db.max(part.loudest_db), active_seconds: sum.active_seconds + part.active_seconds,
            speech_like_seconds: sum.speech_like_seconds + part.speech_like_seconds, seconds: sum.seconds + part.seconds,
        })
    }

    /// Looks at mono samples (−1…1) at a sample rate.
    pub fn analyze(samples: &[f32], sample_rate: f64) -> SpeechPresence {
        if sample_rate <= 0.0 || samples.is_empty() { return SpeechPresence::default(); }
        let frame = ((sample_rate * Self::FRAME_SECONDS).round() as usize).max(1);
        // Two of each, for steep edges: a loud rumble or hiss shouldn't count as the band's.
        let mut high = [Biquad::new(300.0, sample_rate, true), Biquad::new(300.0, sample_rate, true)];
        let top = 3400f64.min(sample_rate * 0.45);
        let mut low = [Biquad::new(top, sample_rate, false), Biquad::new(top, sample_rate, false)];
        let mut levels: Vec<f64> = Vec::with_capacity(samples.len() / frame + 1);
        let mut loudest = -160f64;
        for chunk in samples.chunks(frame) {
            let (mut all, mut band) = (0.0, 0.0);
            for &v in chunk {
                let x = if v.is_finite() { v as f64 } else { 0.0 };
                all += x * x;
                let mut y = high[0].run(x);
                y = high[1].run(y);
                y = low[0].run(y);
                y = low[1].run(y);
                band += y * y;
            }
            let n = chunk.len() as f64;
            loudest = loudest.max(decibels(all / n));
            levels.push(decibels(band / n));
        }
        let active = levels.iter().filter(|&&l| l > Self::ACTIVE_DB).count();
        // Speech-like: one-second windows (half overlapping) whose active frames' levels spread widely.
        let window = ((1.0 / Self::FRAME_SECONDS).round() as usize).max(1);
        let mut speech_frames = HashSet::new();
        let mut start = 0;
        while start < levels.len() {
            let range = start..(start + window).min(levels.len());
            let loud: Vec<usize> = range.clone().filter(|&i| levels[i] > Self::ACTIVE_DB).collect();
            // Syllables need some sound and some pauses between them.
            if loud.len() >= window / 5 {
                let values: Vec<f64> = range.map(|i| levels[i].max(Self::ACTIVE_DB - 10.0)).collect();
                let mean = values.iter().sum::<f64>() / values.len() as f64;
                let spread = (values.iter().fold(0.0, |s, v| s + (v - mean) * (v - mean)) / values.len() as f64).sqrt();
                if spread >= Self::SYLLABLE_SPREAD_DB { speech_frames.extend(loud); }
            }
            start += (window / 2).max(1);
        }
        SpeechPresence { loudest_db: loudest, active_seconds: active as f64 * Self::FRAME_SECONDS,
                         speech_like_seconds: speech_frames.len() as f64 * Self::FRAME_SECONDS, seconds: samples.len() as f64 / sample_rate }
    }
}

fn decibels(mean_square: f64) -> f64 { if mean_square > 1e-16 { 10.0 * mean_square.log10() } else { -160.0 } }

/// A second-order filter (RBJ's cookbook).
struct Biquad { b0: f64, b1: f64, b2: f64, a1: f64, a2: f64, x1: f64, x2: f64, y1: f64, y2: f64 }

impl Biquad {
    fn new(f: f64, rate: f64, high: bool) -> Biquad {
        let w = 2.0 * std::f64::consts::PI * f / rate;
        #[allow(clippy::approx_constant)]
        let alpha = w.sin() / (2.0 * 0.7071);
        let c = w.cos();
        let a0 = 1.0 + alpha;
        let (b0, b1, b2) = if high { ((1.0 + c) / 2.0 / a0, -(1.0 + c) / a0, (1.0 + c) / 2.0 / a0) }
                           else { ((1.0 - c) / 2.0 / a0, (1.0 - c) / a0, (1.0 - c) / 2.0 / a0) };
        Biquad { b0, b1, b2, a1: -2.0 * c / a0, a2: (1.0 - alpha) / a0, x1: 0.0, x2: 0.0, y1: 0.0, y2: 0.0 }
    }

    fn run(&mut self, x: f64) -> f64 {
        let y = self.b0 * x + self.b1 * self.x1 + self.b2 * self.x2 - self.a1 * self.y1 - self.a2 * self.y2;
        self.x2 = self.x1; self.x1 = x; self.y2 = self.y1; self.y1 = y;
        y
    }
}
