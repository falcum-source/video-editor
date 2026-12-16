//! "Enhance voice": one-click clean-up of a spoken recording (a game commentary, a Discord or headset track), as the
//! iPad's Core/Sources/EditorCore/VoiceEnhance.swift, the same sums in the same order so both sound the same. One
//! `strength` (0 the sound untouched, 1 the full clean-up) turns a fixed chain; the `VoiceMic` tunes it for the kind
//! of microphone.
//!
//! The chain, in order: hum removal (50 or 60 Hz and harmonics, found by itself), a rumble high pass, plosive
//! softening, noise reduction with a light de-reverb, a voice EQ (less mud, warmth for thin mics, presence, air), a
//! de-esser, mouth-click softening, a slow leveller, a gentle compressor and a peak limiter.
//!
//! The iPad works on planar sound; this works on interleaved sound, one control step (16 frames) at a time through
//! a small interleaved copy of the channels it handles, so the per-sample sums are the iPad's.

use super::dsp::Q;
use super::meter::{Memory, Section};
use super::repair::{frame_size, window, DeEsser, DeHummer, Fft, NoiseProfile, MAX_HARMONICS, MAX_REDUCTION};
use super::PeakLimiter;
use std::f64::consts::PI;

// ---------------------------------------------------------------------------------------------------------------
// Microphones and what they do to the chain
// ---------------------------------------------------------------------------------------------------------------

/// The kind of microphone a voice was recorded with: each tunes "Enhance voice" a little differently.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum VoiceMic {
    /// Unknown or a decent microphone: the middle of the road.
    General,
    /// A gaming headset's boom mic: close, boomy, pops and mouth noises, little room.
    Headset,
    /// A USB or desk microphone a little way off: keyboard, room and some echo.
    DeskMic,
    /// A laptop's built-in microphone: thin, far, fan noise and a lot of room.
    Laptop,
    /// A phone's microphone (a call, a phone recording): narrow and already processed.
    Phone,
}

impl VoiceMic {
    pub const ALL: [VoiceMic; 5] = [VoiceMic::General, VoiceMic::Headset, VoiceMic::DeskMic, VoiceMic::Laptop, VoiceMic::Phone];

    /// As saved (`voiceMic` on the effect).
    pub fn name(self) -> &'static str {
        match self {
            VoiceMic::General => "general",
            VoiceMic::Headset => "headset",
            VoiceMic::DeskMic => "deskMic",
            VoiceMic::Laptop => "laptop",
            VoiceMic::Phone => "phone",
        }
    }

    /// None for a name this version doesn't know (the iPad opens those as `General`).
    pub fn from_name(name: &str) -> Option<VoiceMic> { VoiceMic::ALL.into_iter().find(|m| m.name() == name) }

    pub fn title(self) -> &'static str {
        match self {
            VoiceMic::General => "General",
            VoiceMic::Headset => "Headset",
            VoiceMic::DeskMic => "Desk mic",
            VoiceMic::Laptop => "Laptop mic",
            VoiceMic::Phone => "Phone",
        }
    }

    /// One line for menus.
    pub fn summary(self) -> &'static str {
        match self {
            VoiceMic::General => "Balanced clean-up for most microphones.",
            VoiceMic::Headset => "Less boom, pops and mouth clicks from a gaming headset.",
            VoiceMic::DeskMic => "Less keyboard, room and echo from a desk or USB mic.",
            VoiceMic::Laptop => "Fuller and cleaner sound from a laptop's built-in mic, with less fan noise and echo.",
            VoiceMic::Phone => "Fuller, clearer voice from a phone or a call, without brightening the hiss.",
        }
    }

    pub fn recipe(self) -> VoiceEnhanceRecipe { VoiceEnhanceRecipe::of(self) }
}

/// What "Enhance voice" does at strength 1 for a microphone. Every stage is scaled by the strength.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VoiceEnhanceRecipe {
    /// Hum removal's depth (0…1).
    pub hum: f64,
    /// The rumble high pass, Hz.
    pub rumble: f64,
    /// Plosive softening: how much of a "p"/"b" thump's low end is taken off (0…1).
    pub plosive: f64,
    /// Noise reduction and de-reverb, 0…1.
    pub noise: f64,
    pub dereverb: f64,
    /// A bell, dB, and its frequency.
    pub mud: f64,
    pub mud_frequency: f64,
    /// A low shelf at 200 Hz (body for thin mics), dB.
    pub warmth: f64,
    pub presence: f64,
    pub presence_frequency: f64,
    /// A high shelf at 10 kHz, dB.
    pub air: f64,
    /// The de-esser's share (0…1) and its threshold (dB of the band above 5.5 kHz).
    pub de_ess: f64,
    pub de_ess_threshold: f64,
    /// Mouth-click softening (0…1).
    pub clicks: f64,
    /// The leveller's reach, dB up or down (it rides each phrase towards the voice's own long-term level).
    pub level: f64,
    /// The compressor: threshold dB and ratio. What it and the other stages take off the voice's loudness is put
    /// back slowly afterwards, so the voice ends up about as loud as it came in.
    pub threshold: f64,
    pub ratio: f64,
}

impl VoiceEnhanceRecipe {
    pub fn of(mic: VoiceMic) -> VoiceEnhanceRecipe {
        let mut r = VoiceEnhanceRecipe {
            hum: 1.0, rumble: 80.0, plosive: 0.6, noise: 0.6, dereverb: 0.35, mud: -3.0, mud_frequency: 300.0,
            warmth: 0.0, presence: 4.0, presence_frequency: 4000.0, air: 2.5, de_ess: 1.0, de_ess_threshold: -33.0,
            clicks: 0.5, level: 8.0, threshold: -22.0, ratio: 3.0,
        };
        match mic {
            VoiceMic::General => {}
            VoiceMic::Headset => {
                // Close to the mouth: boomy (proximity effect), pops and lip noise, hardly any room.
                r.rumble = 150.0; r.plosive = 0.9; r.noise = 0.55; r.dereverb = 0.15; r.mud = -4.5;
                r.mud_frequency = 280.0; r.presence = 3.0; r.presence_frequency = 3500.0; r.air = 1.5; r.clicks = 0.75;
            }
            VoiceMic::DeskMic => {
                r.noise = 0.65; r.dereverb = 0.5; r.presence = 3.0; r.air = 2.0; r.plosive = 0.5; r.clicks = 0.4;
            }
            VoiceMic::Laptop => {
                // Far and thin, with a fan: more noise and room taken out, body put back.
                r.rumble = 110.0; r.noise = 0.8; r.dereverb = 0.6; r.mud = -1.5; r.mud_frequency = 350.0;
                r.warmth = 3.0; r.presence = 3.0; r.presence_frequency = 3000.0; r.air = 1.0; r.plosive = 0.3;
                r.clicks = 0.3; r.level = 10.0; r.ratio = 3.5;
            }
            VoiceMic::Phone => {
                // Already narrow and processed: no air (it would only lift the hiss), some body back.
                r.rumble = 100.0; r.noise = 0.65; r.dereverb = 0.4; r.mud = -2.0; r.warmth = 2.0; r.presence = 2.5;
                r.presence_frequency = 3000.0; r.air = 0.0; r.de_ess = 0.7; r.clicks = 0.4; r.ratio = 2.5;
            }
        }
        r
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Small pieces: the filter shapes meter.rs doesn't have, and an envelope follower
// ---------------------------------------------------------------------------------------------------------------

// These keep frequencies between 1 Hz and 49 % of the sample rate, as the iPad's `MoodFilters` do; dsp.rs's
// `Coefficients` keeps them elsewhere (10 Hz…45 %), so they are written out here.
fn angle(frequency: f64, rate: f64) -> f64 { 2.0 * PI * frequency.max(1.0).min(rate * 0.49) / rate }

/// A bell: `gain` dB at `frequency`, `q` = frequency / bandwidth.
fn peak(frequency: f64, q: f64, gain: f64, rate: f64) -> Section {
    let w = angle(frequency, rate);
    let (a, alpha, c) = (10f64.powf(gain / 40.0), w.sin() / (2.0 * q.max(0.05)), w.cos());
    let a0 = 1.0 + alpha / a;
    Section { b0: (1.0 + alpha * a) / a0, b1: -2.0 * c / a0, b2: (1.0 - alpha * a) / a0, a1: -2.0 * c / a0, a2: (1.0 - alpha / a) / a0 }
}

/// Low shelf, slope 1: `gain` dB below `frequency`.
fn low_shelf(frequency: f64, gain: f64, rate: f64) -> Section {
    let w = angle(frequency, rate);
    let (c, a) = (w.cos(), 10f64.powf(gain / 40.0));
    let s = 2.0 * a.sqrt() * w.sin() / 2.0 * 2f64.sqrt();
    let a0 = (a + 1.0) + (a - 1.0) * c + s;
    Section {
        b0: a * ((a + 1.0) - (a - 1.0) * c + s) / a0,
        b1: 2.0 * a * ((a - 1.0) - (a + 1.0) * c) / a0,
        b2: a * ((a + 1.0) - (a - 1.0) * c - s) / a0,
        a1: -2.0 * ((a - 1.0) + (a + 1.0) * c) / a0,
        a2: ((a + 1.0) + (a - 1.0) * c - s) / a0,
    }
}

/// Band pass with 0 dB at its centre.
fn band_pass(frequency: f64, q: f64, rate: f64) -> Section {
    let w = angle(frequency, rate);
    let alpha = w.sin() / (2.0 * q.max(0.05));
    let a0 = 1.0 + alpha;
    Section { b0: alpha / a0, b1: 0.0, b2: -alpha / a0, a1: -2.0 * w.cos() / a0, a2: (1.0 - alpha) / a0 }
}

fn lerp(a: &Section, b: &Section, t: f64) -> Section {
    Section {
        b0: a.b0 + (b.b0 - a.b0) * t, b1: a.b1 + (b.b1 - a.b1) * t, b2: a.b2 + (b.b2 - a.b2) * t,
        a1: a.a1 + (b.a1 - a.a1) * t, a2: a.a2 + (b.a2 - a.a2) * t,
    }
}

fn clamp01(x: f64) -> f64 { x.clamp(0.0, 1.0) }

/// Follows a level: fast up, slow down (seconds to about 63 %).
#[derive(Clone, Copy, Debug)]
struct Envelope { value: f64, up: f64, down: f64 }

impl Envelope {
    fn new(attack: f64, release: f64, rate: f64) -> Envelope {
        Envelope { value: 0.0, up: 1.0 - (-1.0 / (attack * rate).max(1.0)).exp(), down: 1.0 - (-1.0 / (release * rate).max(1.0)).exp() }
    }

    #[inline(always)]
    fn run(&mut self, x: f64) -> f64 {
        let a = x.abs();
        self.value += (a - self.value) * if a > self.value { self.up } else { self.down };
        if self.value < 1e-12 { self.value = 0.0; }
        self.value
    }

    fn reset(&mut self) { self.value = 0.0; }
}

// ---------------------------------------------------------------------------------------------------------------
// Finding hum
// ---------------------------------------------------------------------------------------------------------------

const HUM_BANDS: usize = 4;

/// Finds mains hum in a sound: narrow bands (3 Hz) at 50 Hz and three harmonics and at 60 Hz and three harmonics,
/// each against the two bands 5 Hz either side of it. Speech, music and noise put about as much beside each band
/// as in it (a voice's harmonics sweep through such narrow bands); a steady hum puts many times more in it. Each
/// family's weight (0…1) comes up within about a second when it stands out and goes down slowly (seconds), so it
/// stays on through speech. Mono, one sample at a time.
pub struct HumDetector {
    /// Per family: the bands, then below and above each.
    sections: [Section; 6 * HUM_BANDS],
    memory: [Memory; 6 * HUM_BANDS],
    /// 50 Hz bands, beside them, 60 Hz bands, beside them.
    energy: [f64; 4],
    smooth: f64,
    /// How much of each family is there now (0…1).
    pub weight50: f64,
    pub weight60: f64,
}

impl HumDetector {
    pub fn new(rate: f64) -> HumDetector {
        let mut sections = [Section::IDENTITY; 6 * HUM_BANDS];
        let mut i = 0;
        for base in [50.0, 60.0] {
            for offset in [0.0, -5.0, 5.0] {
                for h in 1..=HUM_BANDS {
                    let f = base * h as f64 + offset;
                    sections[i] = band_pass(f, f / 3.0, rate);
                    i += 1;
                }
            }
        }
        HumDetector {
            sections, memory: [Memory::default(); 6 * HUM_BANDS], energy: [0.0; 4],
            smooth: 1.0 - (-1.0 / (0.2 * rate)).exp(), weight50: 0.0, weight60: 0.0,
        }
    }

    /// The weights are about the recording, not where it plays from: they stay.
    pub fn reset(&mut self) {
        self.memory = [Memory::default(); 6 * HUM_BANDS];
        self.energy = [0.0; 4];
    }

    #[inline(always)]
    pub fn run(&mut self, x: f64) {
        let b = HUM_BANDS;
        let mut e = [0.0f64; 4];
        for k in 0..b {
            let mut y = self.memory[k].run(x, &self.sections[k]); e[0] += y * y;
            y = self.memory[b + k].run(x, &self.sections[b + k]); e[1] += y * y;
            y = self.memory[2 * b + k].run(x, &self.sections[2 * b + k]); e[1] += y * y;
            y = self.memory[3 * b + k].run(x, &self.sections[3 * b + k]); e[2] += y * y;
            y = self.memory[4 * b + k].run(x, &self.sections[4 * b + k]); e[3] += y * y;
            y = self.memory[5 * b + k].run(x, &self.sections[5 * b + k]); e[3] += y * y;
        }
        let smooth = self.smooth;
        let follow = |v: &mut f64, to: f64| {
            *v += (to - *v) * smooth;
            if *v < 1e-30 { *v = 0.0; }
        };
        follow(&mut self.energy[0], e[0]);
        follow(&mut self.energy[1], e[1] / 2.0);
        follow(&mut self.energy[2], e[2]);
        follow(&mut self.energy[3], e[3] / 2.0);
    }

    /// Moves the weights on by `samples` samples (once per control step).
    pub fn update(&mut self, samples: usize, rate: f64) {
        let [hum50, side50, hum60, side60] = self.energy;
        if hum50 + hum60 <= 1e-14 { return; } // silence says nothing
        let target = |e: f64, side: f64, other: f64| -> f64 {
            // The weaker family is the stronger one leaking into the other's bands.
            if e < other { return 0.0; }
            let r = e / side.max(1e-20);
            let x = clamp01((r - 2.5) / 2.5);
            x * x * (3.0 - 2.0 * x)
        };
        let t50 = target(hum50, side50, hum60);
        let t60 = target(hum60, side60, hum50);
        let n = samples as f64;
        let (rise, fall) = (1.0 - (-n / (0.3 * rate)).exp(), 1.0 - (-n / (6.0 * rate)).exp());
        self.weight50 += (t50 - self.weight50) * if t50 > self.weight50 { rise } else { fall };
        self.weight60 += (t60 - self.weight60) * if t60 > self.weight60 { rise } else { fall };
        if self.weight50 > 0.999 { self.weight50 = 1.0; }
        if self.weight60 > 0.999 { self.weight60 = 1.0; }
    }

    /// 50, 60 or None.
    pub fn detected(&self) -> Option<f64> {
        if self.weight50.max(self.weight60) <= 0.5 { return None; }
        Some(if self.weight50 >= self.weight60 { 50.0 } else { 60.0 })
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Noise reduction with de-reverb
// ---------------------------------------------------------------------------------------------------------------

/// Seconds (RT60) the room is taken to die away over, and how far back its late sound starts.
pub const REVERB_TIME: f64 = 0.5;
pub const REVERB_DELAY: f64 = 0.05;
pub const MAX_REVERB_REDUCTION: f64 = 12.0;
/// How far the followed noise floor (the lows of the smoothed power) sits under the noise's mean power.
const TRACKED_BIAS: f32 = 2.0;

struct RoomChannel {
    input: Vec<f32>,
    output: Vec<f32>,
    ready: Vec<f32>,
    last_power: Vec<f32>,
    last_gain: Vec<f32>,
    smoothed: Vec<f32>,
    tracked: Vec<f32>,
    /// The last `reverb_frames` frames' power (two frames averaged), a ring at `history_at`.
    history: Vec<f32>,
    history_at: usize,
    warming: usize,
}

/// The iPad's `SpectralDenoiser` (SpectralDenoise.swift) with its light de-reverb, which repair.rs's denoiser
/// doesn't have. With `dereverb` 0 it is repair.rs's denoiser exactly.
///
/// De-reverb: a room's late sound is taken to be each frequency's power of `REVERB_DELAY` seconds ago, died away as
/// a room of `REVERB_TIME` would; that share of the power now is taken off, at most `MAX_REVERB_REDUCTION` dB. A tail
/// that dies away like the room loses it all; a steady sound only the decayed share; an onset, which nothing before
/// it explains, nothing. The sound comes out `latency()` samples late (one frame, about 21 ms).
pub struct RoomDenoiser {
    rate: f64,
    pub frame_size: usize,
    pub hop: usize,
    pub bins: usize,
    /// 0…1: how far the noise comes down (1: up to `MAX_REDUCTION` dB).
    pub amount: f64,
    /// 0…1: the de-reverb's share.
    pub dereverb: f64,
    fft: Fft,
    window: Vec<f32>,
    channels: Vec<RoomChannel>,
    reverb_frames: usize,
    /// The share of power a room keeps over `reverb_frames` frames.
    reverb_share: f32,
    reverb_gains: Vec<f32>,
    profile: Vec<f32>,
    has_profile: bool,
    filled: usize,
    frame: Vec<f32>,
    re: Vec<f32>,
    im: Vec<f32>,
    gains: Vec<f32>,
    /// How fast the followed noise floor may rise, per frame (about 3 dB a second).
    rise: f32,
}

impl RoomDenoiser {
    pub fn new(rate: f64, channels: usize) -> RoomDenoiser {
        let n = frame_size(rate);
        let (hop, bins) = (n / 4, n / 2 + 1);
        let reverb_frames = ((REVERB_DELAY * rate / (n / 4) as f64).round() as usize).max(1);
        let channels = (0..channels.max(1)).map(|_| RoomChannel {
            input: vec![0.0; n], output: vec![0.0; n], ready: vec![0.0; hop], last_power: vec![0.0; bins],
            last_gain: vec![1.0; bins], smoothed: vec![0.0; bins], tracked: vec![-1.0; bins],
            history: vec![0.0; bins * reverb_frames], history_at: 0, warming: n / hop,
        }).collect();
        RoomDenoiser {
            rate, frame_size: n, hop, bins, amount: 0.6, dereverb: 0.0, fft: Fft::new(n), window: window(n), channels,
            reverb_frames,
            reverb_share: 10f64.powf(-6.0 * (reverb_frames * (n / 4)) as f64 / rate / REVERB_TIME) as f32,
            reverb_gains: vec![1.0; bins], profile: vec![-1.0; bins], has_profile: false, filled: 0,
            frame: vec![0.0; n], re: vec![0.0; bins], im: vec![0.0; bins], gains: vec![0.0; bins],
            rise: 10f64.powf(0.3 * (n / 4) as f64 / rate) as f32,
        }
    }

    pub fn latency(&self) -> usize { self.frame_size }

    /// Uses a learned profile (None: follows the noise floor by itself). Allocates: not on the audio thread.
    pub fn set_profile(&mut self, noise: Option<&NoiseProfile>) {
        match noise.filter(|p| p.is_sound()) {
            None => {
                self.has_profile = false;
                self.profile.iter_mut().for_each(|v| *v = -1.0);
            }
            Some(p) => {
                let power = p.power_for(self.frame_size, self.rate);
                for (k, v) in self.profile.iter_mut().enumerate() { *v = power.get(k).copied().unwrap_or(0.0); }
                self.has_profile = true;
            }
        }
    }

    /// Forgets the sound inside (after a seek). The followed noise floor is kept: it is about the recording.
    pub fn reset(&mut self) {
        let warm = self.frame_size / self.hop;
        for ch in &mut self.channels {
            ch.input.iter_mut().for_each(|v| *v = 0.0);
            ch.output.iter_mut().for_each(|v| *v = 0.0);
            ch.ready.iter_mut().for_each(|v| *v = 0.0);
            ch.last_power.iter_mut().for_each(|v| *v = 0.0);
            ch.last_gain.iter_mut().for_each(|v| *v = 1.0);
            ch.history.iter_mut().for_each(|v| *v = 0.0);
            ch.warming = warm;
        }
        self.filled = 0;
    }

    /// Interleaved frames in place (the output `latency()` samples late).
    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        if channels == 0 { return; }
        let count = channels.min(self.channels.len());
        let frames = x.len() / channels;
        let (n, hop) = (self.frame_size, self.hop);
        let mut i = 0;
        while i < frames {
            let take = (frames - i).min(hop - self.filled);
            for c in 0..count {
                let ch = &mut self.channels[c];
                for j in 0..take {
                    let s = &mut x[(i + j) * channels + c];
                    ch.input[n - hop + self.filled + j] = *s;
                    *s = ch.ready[self.filled + j];
                }
            }
            self.filled += take;
            i += take;
            if self.filled == hop {
                for c in 0..count { self.run_frame(c); }
                self.filled = 0;
            }
        }
    }

    /// For tests: one channel processed with the delay taken out (same length).
    #[cfg(test)]
    pub fn process_whole(&mut self, mono: &[f32]) -> Vec<f32> {
        let mut data = mono.to_vec();
        data.extend(std::iter::repeat_n(0.0, self.latency()));
        self.process(&mut data, 1);
        data.split_off(self.latency())
    }

    fn run_frame(&mut self, c: usize) {
        let (n, hop, bins) = (self.frame_size, self.hop, self.bins);
        let amount = clamp01(self.amount);
        let floor_gain = 10f64.powf(-amount * MAX_REDUCTION / 20.0) as f32;
        // Taking out more than the noise's own level at higher amounts keeps the leftovers quieter.
        let over = (1.0 + amount) as f32;
        let ch = &mut self.channels[c];
        for i in 0..n { self.frame[i] = ch.input[i] * self.window[i]; }
        self.fft.forward(&self.frame, &mut self.re, &mut self.im);
        if ch.warming > 0 { ch.warming -= 1; }
        let following = ch.warming == 0;
        // The first whole frame starts the smoothed power afresh.
        let first = following && ch.tracked[0] < 0.0;
        // The room's late sound, from the power `reverb_frames` frames ago (always kept, so turning it up later
        // starts with what was there).
        let room = clamp01(self.dereverb) as f32;
        let past = ch.history_at * bins;
        ch.history_at = if ch.history_at + 1 == self.reverb_frames { 0 } else { ch.history_at + 1 };
        if room > 0.0 {
            let floor = 10f64.powf(-(room as f64) * MAX_REVERB_REDUCTION / 20.0) as f32;
            for k in 0..bins {
                let p = 0.5 * (self.re[k] * self.re[k] + self.im[k] * self.im[k] + ch.last_power[k]);
                let late = room * self.reverb_share * ch.history[past + k];
                self.reverb_gains[k] = if p > 1e-20 { (1.0 - late / p).max(floor) } else { 1.0 };
            }
        }
        for k in 0..bins {
            let p = self.re[k] * self.re[k] + self.im[k] * self.im[k];
            ch.history[past + k] = 0.5 * (p + ch.last_power[k]);
            // The noise floor followed through the quiet moments: down at once, up slowly.
            if following {
                let s = if first { p } else { ch.smoothed[k] * 0.92 + p * 0.08 };
                ch.smoothed[k] = s;
                let t = ch.tracked[k];
                ch.tracked[k] = if t < 0.0 || s < t { s } else { t * self.rise };
            }
            let base = if self.has_profile { self.profile[k] } else { ch.tracked[k] * TRACKED_BIAS };
            let noise = (base * over).max(1e-20);
            let posterior = p / noise;
            let prior = 0.98 * ch.last_gain[k] * ch.last_gain[k] * ch.last_power[k] / noise + 0.02 * (posterior - 1.0).max(0.0);
            self.gains[k] = prior / (1.0 + prior);
            ch.last_power[k] = p;
        }
        // Smoothed across neighbouring frequencies: lone bins popping up and down are what twitters.
        let mut previous = self.gains[0];
        for k in 0..bins {
            let next = if k + 1 < bins { self.gains[k + 1] } else { self.gains[k] };
            let g = 0.25 * previous + 0.5 * self.gains[k] + 0.25 * next;
            previous = self.gains[k];
            ch.last_gain[k] = self.gains[k];
            let mut applied = g.max(floor_gain);
            if room > 0.0 {
                let a = self.reverb_gains[if k > 0 { k - 1 } else { k }];
                let b = self.reverb_gains[if k + 1 < bins { k + 1 } else { k }];
                applied *= 0.25 * a + 0.5 * self.reverb_gains[k] + 0.25 * b;
            }
            self.re[k] *= applied;
            self.im[k] *= applied;
        }
        self.fft.inverse(&self.re, &self.im, &mut self.frame);
        // Overlap-add (Hann squared sums to 2 at a quarter hop), then the oldest hop is ready.
        for i in 0..n { ch.output[i] += self.frame[i] * self.window[i] * 0.5; }
        ch.ready.copy_from_slice(&ch.output[..hop]);
        ch.output.copy_within(hop.., 0);
        ch.input.copy_within(hop.., 0);
        ch.output[n - hop..].iter_mut().for_each(|v| *v = 0.0);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The whole chain
// ---------------------------------------------------------------------------------------------------------------

pub const DEFAULT_STRENGTH: f64 = 0.7;
/// How often the stages' settings are worked out again, in frames.
pub const CONTROL_STEP: usize = 16;
/// Below this strength the result also crossfades to the sound itself.
pub const BLEND: f64 = 0.25;
/// The limiter's ceiling, dBFS.
pub const CEILING: f64 = -1.0;
/// Rumble, mud, warmth, presence, air; per channel.
const SECTIONS: usize = 5;

/// How much of the processed sound is heard at a strength.
fn weight(s: f64) -> f64 {
    if s >= BLEND { return 1.0; }
    let x = s / BLEND;
    x * x * (3.0 - 2.0 * x)
}

/// "Enhance voice" with its memory, ready to run on interleaved sound in place. Everything is made in `new`;
/// `process` never allocates.
///
/// The sound comes out `latency()` samples late (the noise reduction's frame, about 21 ms at 48 kHz) at every
/// strength, so a strength that moves never makes the sound jump. The strength glides over about 40 ms and the
/// stages follow it every `CONTROL_STEP` frames; below `BLEND` the result also crossfades to the (delayed) sound
/// itself, and at exactly 0 the output is the input delayed by `latency()`, bit for bit.
pub struct VoiceEnhancer {
    pub mic: VoiceMic,
    pub recipe: VoiceEnhanceRecipe,
    rate: f64,
    channels: usize,

    target: f64,
    now: f64,
    configured: bool,
    computed: f64,
    weight: f64,

    hum50: DeHummer,
    hum60: DeHummer,
    hum_detector: HumDetector,
    denoiser: RoomDenoiser,
    de_esser: DeEsser,
    limiter: PeakLimiter,

    sections: [Section; SECTIONS],
    previous: [Section; SECTIONS],
    memory: Vec<Memory>,
    /// Per channel: the one-pole low band for plosives (150 Hz) and for mouth clicks (3 kHz).
    plosive_low: Vec<f64>,
    click_low: Vec<f64>,
    plosive_coefficient: f64,
    click_coefficient: f64,
    plosive_fast: Envelope,
    plosive_slow: Envelope,
    full_fast: Envelope,
    click_fast: Envelope,
    click_slow: Envelope,
    plosive_gain: f64,
    click_gain: f64,
    plosive_attack: f64,
    plosive_release: f64,
    click_attack: f64,
    click_release: f64,

    // Leveller and compressor (all channels share their gain).
    mean_square: f64,
    mean_square_smooth: f64,
    long_term: f64,
    level_db: f64,
    compressor_envelope: Envelope,
    // Loudness kept: the voice's long-term level going in and coming out of the stages (while it speaks), and the
    // gain that puts back what they took off.
    in_square: f64,
    out_square: f64,
    in_long: f64,
    out_long: f64,
    speaking: f64,
    keep_db: f64,

    /// The delayed sound itself, per channel (`delay` samples each, a ring).
    dry_line: Vec<f32>,
    delay: usize,
    dry_at: usize,
    /// One control step, interleaved over the channels handled: the sound being worked on, the delayed dry sound,
    /// the sound before the de-esser.
    work: Vec<f32>,
    dry: Vec<f32>,
    before: Vec<f32>,
    glide: f64,
}

impl VoiceEnhancer {
    pub fn new(mic: VoiceMic, rate: f64, channels: usize) -> VoiceEnhancer { Self::with_recipe(mic, mic.recipe(), rate, channels) }

    /// Another recipe than the mic's own (for experiments and tests).
    pub fn with_recipe(mic: VoiceMic, recipe: VoiceEnhanceRecipe, rate: f64, channels: usize) -> VoiceEnhancer {
        let sr = if rate > 0.0 { rate } else { 48_000.0 };
        let n = channels.max(1);
        let mut hum50 = DeHummer::new(sr, n);
        let mut hum60 = DeHummer::new(sr, n);
        hum50.set(50.0, MAX_HARMONICS as f64, 0.0);
        hum60.set(60.0, MAX_HARMONICS as f64, 0.0);
        let mut denoiser = RoomDenoiser::new(sr, n);
        denoiser.amount = 0.0;
        let mut de_esser = DeEsser::new(sr, n);
        de_esser.set(5500.0, recipe.de_ess_threshold, 10.0);
        let mut limiter = PeakLimiter::new(sr);
        limiter.set(CEILING, 80.0, 0.0);
        let delay = denoiser.latency().max(1);
        let smoothing = |seconds: f64| 1.0 - (-1.0 / (seconds * sr)).exp();
        VoiceEnhancer {
            mic, recipe, rate: sr, channels: n,
            target: 0.0, now: 0.0, configured: false, computed: f64::NAN, weight: 0.0,
            hum50, hum60, hum_detector: HumDetector::new(sr), denoiser, de_esser, limiter,
            sections: [Section::IDENTITY; SECTIONS], previous: [Section::IDENTITY; SECTIONS],
            memory: vec![Memory::default(); SECTIONS * n],
            plosive_low: vec![0.0; n], click_low: vec![0.0; n],
            plosive_coefficient: 1.0 - (-2.0 * PI * 150.0 / sr).exp(),
            click_coefficient: 1.0 - (-2.0 * PI * 3000.0 / sr).exp(),
            plosive_fast: Envelope::new(0.001, 0.03, sr),
            plosive_slow: Envelope::new(0.15, 0.3, sr),
            full_fast: Envelope::new(0.001, 0.03, sr),
            click_fast: Envelope::new(0.00005, 0.002, sr),
            click_slow: Envelope::new(0.02, 0.06, sr),
            plosive_gain: 0.0, click_gain: 0.0,
            plosive_attack: smoothing(0.002), plosive_release: smoothing(0.06),
            click_attack: smoothing(0.0002), click_release: smoothing(0.006),
            mean_square: 0.0, mean_square_smooth: smoothing(0.3), long_term: f64::NAN, level_db: 0.0,
            compressor_envelope: Envelope::new(0.004, 0.15, sr),
            in_square: 0.0, out_square: 0.0, in_long: f64::NAN, out_long: f64::NAN, speaking: 0.0, keep_db: 0.0,
            dry_line: vec![0.0; delay * n], delay, dry_at: 0,
            work: vec![0.0; CONTROL_STEP * n], dry: vec![0.0; CONTROL_STEP * n], before: vec![0.0; CONTROL_STEP * n],
            glide: smoothing(0.04),
        }
    }

    /// How many samples late the sound comes out.
    pub fn latency(&self) -> usize { self.denoiser.latency() }

    /// The hum found so far: 50, 60 or None.
    pub fn detected_hum(&self) -> Option<f64> { self.hum_detector.detected() }

    /// Strength 0…1 (kept in range; not finite counts as 0). The first call sets it at once; later ones glide.
    pub fn set_strength(&mut self, strength: f64) {
        self.target = if strength.is_finite() { strength.clamp(0.0, 1.0) } else { 0.0 };
        if !self.configured {
            self.now = self.target;
            self.weight = weight(self.now);
            self.configured = true;
        }
    }

    /// A learned noise profile for the noise reduction (None: it follows the noise floor by itself). Allocates:
    /// not on the audio thread.
    pub fn set_profile(&mut self, noise: Option<&NoiseProfile>) { self.denoiser.set_profile(noise); }

    /// Forgets the sound so far (a seek) and jumps to the strength. What it learnt about the recording (the noise
    /// floor, the hum, the voice's long-term level) stays.
    pub fn reset(&mut self) {
        self.hum50.reset();
        self.hum60.reset();
        self.hum_detector.reset();
        self.denoiser.reset();
        self.de_esser.reset();
        self.limiter.reset();
        self.memory.iter_mut().for_each(|m| *m = Memory::default());
        self.plosive_low.iter_mut().for_each(|v| *v = 0.0);
        self.click_low.iter_mut().for_each(|v| *v = 0.0);
        for e in [&mut self.plosive_fast, &mut self.plosive_slow, &mut self.full_fast, &mut self.click_fast, &mut self.click_slow] {
            e.reset();
        }
        self.plosive_gain = 0.0;
        self.click_gain = 0.0;
        self.mean_square = 0.0;
        self.level_db = 0.0;
        self.in_square = 0.0;
        self.out_square = 0.0;
        self.compressor_envelope.reset();
        self.dry_line.iter_mut().for_each(|v| *v = 0.0);
        self.dry_at = 0;
        self.now = self.target;
        self.weight = weight(self.now);
        self.computed = f64::NAN;
    }

    fn compute_sections(&mut self) {
        let (s, r, sr) = (self.now, self.recipe, self.rate);
        self.computed = s;
        self.sections[0] = Section::high_pass(20.0 * (r.rumble / 20.0).powf(s), Q, sr);
        self.sections[1] = peak(r.mud_frequency, 1.0, r.mud * s, sr);
        self.sections[2] = low_shelf(200.0, r.warmth * s, sr);
        self.sections[3] = peak(r.presence_frequency, 0.8, r.presence * s, sr);
        self.sections[4] = Section::high_shelf(10_000.0, r.air * s, sr);
        self.denoiser.amount = r.noise * s;
        self.denoiser.dereverb = r.dereverb * s;
    }

    /// In place, `channels` samples per frame, interleaved. The output is `latency()` samples late. Channels past
    /// the ones it was made for are left as they are.
    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        if channels == 0 { return; }
        let n = channels.min(self.channels);
        let frames = x.len() / channels;
        if frames == 0 { return; }
        if !self.configured { self.set_strength(0.0); }
        let mut start = 0;
        while start < frames {
            let m = CONTROL_STEP.min(frames - start);
            for i in 0..m {
                let frame = &x[(start + i) * channels..];
                self.work[i * n..(i + 1) * n].copy_from_slice(&frame[..n]);
            }
            self.run_step(n, m);
            for i in 0..m {
                let frame = &mut x[(start + i) * channels..];
                frame[..n].copy_from_slice(&self.work[i * n..(i + 1) * n]);
            }
            start += m;
        }
    }

    /// For tests: one channel processed with the delay taken out (same length).
    #[cfg(test)]
    pub fn process_whole(&mut self, mono: &[f32]) -> Vec<f32> {
        let mut data = mono.to_vec();
        data.extend(std::iter::repeat_n(0.0, self.latency()));
        self.process(&mut data, 1);
        data.split_off(self.latency())
    }

    /// One control step of `m` frames of `n` channels in `work`.
    fn run_step(&mut self, n: usize, m: usize) {
        let (sr, recipe, delay) = (self.rate, self.recipe, self.delay);
        let nf = n as f64;
        let mf = m as f64;

        // The sound itself, delayed to line up with the processed sound; and the input made safe.
        let mut at = self.dry_at;
        for i in 0..m {
            for c in 0..n {
                let x = self.work[i * n + c];
                let line = &mut self.dry_line[c * delay..(c + 1) * delay];
                self.dry[i * n + c] = line[at];
                line[at] = if x.is_finite() { x } else { 0.0 };
                if !x.is_finite() { self.work[i * n + c] = 0.0; }
            }
            at = if at + 1 == delay { 0 } else { at + 1 };
        }
        self.dry_at = at;
        for i in 0..m {
            let mut e = 0.0;
            for c in 0..n { let x = self.work[i * n + c] as f64; e += x * x; }
            self.in_square += (e / nf - self.in_square) * self.mean_square_smooth;
        }

        // The strength, glided; the stages follow it.
        let s0 = self.now;
        self.now += (self.target - self.now) * (1.0 - (1.0 - self.glide).powf(mf));
        if (self.now - self.target).abs() < 1e-6 { self.now = self.target; }
        let (w0, w1) = (self.weight, weight(self.now));
        self.weight = w1;
        let s = self.now;

        // Hum: found on the input, then notched.
        for i in 0..m {
            let mut mono = 0.0;
            for c in 0..n { mono += self.work[i * n + c] as f64; }
            self.hum_detector.run(mono / nf);
        }
        self.hum_detector.update(m, sr);
        let moving = self.computed.is_finite() && s != self.computed;
        if moving { self.previous = self.sections; }
        if s != self.computed { self.compute_sections(); }
        let (sections, previous) = (self.sections, self.previous);
        // Avoid a gain step at each control boundary when automating a high shelf or a rumble filter.
        let section = |k: usize, i: usize| -> Section {
            if moving { lerp(&previous[k], &sections[k], (i + 1) as f64 / mf) } else { sections[k] }
        };
        let hum = (2.0 * s).min(1.0) * recipe.hum;
        self.hum50.set(50.0, MAX_HARMONICS as f64, self.hum_detector.weight50 * hum);
        self.hum60.set(60.0, MAX_HARMONICS as f64, self.hum_detector.weight60 * hum);
        self.hum50.process(&mut self.work[..m * n], n);
        self.hum60.process(&mut self.work[..m * n], n);

        // Rumble, then plosives: a sudden thump whose low end outweighs the rest loses some of that low end.
        let plosive_depth = recipe.plosive * s * 0.8;
        for i in 0..m {
            let rumble = section(0, i);
            let (mut full, mut low) = (0.0f64, 0.0f64);
            for c in 0..n {
                let y = self.memory[c * SECTIONS].run(self.work[i * n + c] as f64, &rumble);
                let pl = &mut self.plosive_low[c];
                *pl += (y - *pl) * self.plosive_coefficient;
                if pl.abs() < 1e-20 { *pl = 0.0; }
                self.work[i * n + c] = y as f32;
                full = full.max(y.abs());
                low = low.max(pl.abs());
            }
            let (fast, slow, whole) = (self.plosive_fast.run(low), self.plosive_slow.run(low), self.full_fast.run(full));
            let mut wanted = 0.0;
            if plosive_depth > 0.0 && fast > 0.003 {
                let burst = clamp01((fast / (slow + 1e-9) - 1.8) / 1.5);
                let share = clamp01((fast / (whole + 1e-9) - 0.55) / 0.3);
                wanted = plosive_depth * burst * share;
            }
            let g = self.plosive_gain;
            self.plosive_gain += (wanted - g) * if wanted > g { self.plosive_attack } else { self.plosive_release };
            if self.plosive_gain > 1e-6 {
                for c in 0..n {
                    let v = &mut self.work[i * n + c];
                    *v = (*v as f64 - self.plosive_gain * self.plosive_low[c]) as f32;
                }
            }
        }

        // Noise and room.
        self.denoiser.process(&mut self.work[..m * n], n);

        // Voice EQ.
        for i in 0..m {
            let eq = [section(1, i), section(2, i), section(3, i), section(4, i)];
            for c in 0..n {
                let mut y = self.work[i * n + c] as f64;
                for (k, s) in eq.iter().enumerate() { y = self.memory[c * SECTIONS + 1 + k].run(y, s); }
                self.work[i * n + c] = y as f32;
            }
        }

        // De-esser, mixed in with the strength.
        let de_ess = (recipe.de_ess * s) as f32;
        self.before[..m * n].copy_from_slice(&self.work[..m * n]);
        self.de_esser.process(&mut self.work[..m * n], n);
        for (x, b) in self.work[..m * n].iter_mut().zip(&self.before[..m * n]) { *x = b + (*x - b) * de_ess; }

        // Mouth clicks: a sharp spike in the top end, far above what is around it, loses most of that top end.
        let click_depth = recipe.clicks * s * 0.8;
        for i in 0..m {
            let mut high = 0.0f64;
            for c in 0..n {
                let x = self.work[i * n + c] as f64;
                let cl = &mut self.click_low[c];
                *cl += (x - *cl) * self.click_coefficient;
                if cl.abs() < 1e-20 { *cl = 0.0; }
                high = high.max((x - *cl).abs());
            }
            let (fast, slow) = (self.click_fast.run(high), self.click_slow.run(high));
            let mut wanted = 0.0;
            if click_depth > 0.0 && fast > 0.002 { wanted = click_depth * clamp01((fast / (slow + 1e-9) - 3.0) / 3.0); }
            let g = self.click_gain;
            self.click_gain += (wanted - g) * if wanted > g { self.click_attack } else { self.click_release };
            if self.click_gain > 1e-6 {
                for c in 0..n {
                    let v = &mut self.work[i * n + c];
                    let x = *v as f64;
                    *v = (x - self.click_gain * (x - self.click_low[c])) as f32;
                }
            }
        }

        // Leveller: rides each phrase towards the voice's own long-term level (pauses leave it where it is).
        for i in 0..m {
            let mut e = 0.0;
            for c in 0..n { let x = self.work[i * n + c] as f64; e += x * x; }
            self.mean_square += (e / nf - self.mean_square) * self.mean_square_smooth;
        }
        let short = 10.0 * self.mean_square.max(1e-12).log10();
        let reach = recipe.level * s;
        let mut wanted_level = self.level_db;
        if short > -50.0 {
            self.long_term = if self.long_term.is_nan() {
                short
            } else {
                self.long_term + (short - self.long_term) * (1.0 - (-mf / (8.0 * sr)).exp())
            };
            wanted_level = (self.long_term - short).max(-reach).min(reach);
        }
        wanted_level = wanted_level.max(-reach).min(reach);
        let level0 = self.level_db;
        self.level_db += (wanted_level - self.level_db) * (1.0 - (-mf / (0.5 * sr)).exp());

        // Compressor (soft knee) with the leveller's gain, all channels alike.
        let threshold = recipe.threshold;
        let knee = 6.0;
        for i in 0..m {
            let t = (i + 1) as f64 / mf;
            // Step changes to the compressor ratio can make audible ticks during automation.
            let ratio = 1.0 + (recipe.ratio - 1.0) * (s0 + (s - s0) * t);
            let level = level0 + (self.level_db - level0) * t;
            let g0 = 10f64.powf(level / 20.0);
            let mut peak = 0.0f64;
            for c in 0..n { peak = peak.max((self.work[i * n + c] as f64 * g0).abs()); }
            let env = self.compressor_envelope.run(peak);
            let mut reduction = 0.0;
            if ratio > 1.0001 && env > 1e-6 {
                let over = 20.0 * env.log10() - threshold;
                let kneed = if 2.0 * over < -knee {
                    0.0
                } else if 2.0 * over.abs() <= knee {
                    (over + knee / 2.0) * (over + knee / 2.0) / (2.0 * knee)
                } else {
                    over
                };
                reduction = kneed * (1.0 - 1.0 / ratio);
            }
            let g = (g0 * 10f64.powf(-reduction / 20.0)) as f32;
            let mut e = 0.0;
            for c in 0..n {
                let v = &mut self.work[i * n + c];
                *v *= g;
                let y = *v as f64;
                e += y * y;
            }
            self.out_square += (e / nf - self.out_square) * self.mean_square_smooth;
        }

        // Loudness kept: while the voice speaks (well above the pauses), its level in and out are followed (a running
        // mean over the first three seconds, then a three-second memory); the difference comes back slowly.
        let in_db = 10.0 * self.in_square.max(1e-12).log10();
        let out_db = 10.0 * self.out_square.max(1e-12).log10();
        if in_db > -50.0 && (self.in_long.is_nan() || in_db > self.in_long - 15.0) {
            self.speaking += mf;
            let a = (mf / (3.0 * sr)).max(mf / self.speaking);
            self.in_long = if self.in_long.is_nan() { in_db } else { self.in_long + (in_db - self.in_long) * a };
            self.out_long = if self.out_long.is_nan() { out_db } else { self.out_long + (out_db - self.out_long) * a };
        }
        let keep0 = self.keep_db;
        if !self.in_long.is_nan() {
            // Headset pops can dominate the measured input and falsely inflate make-up gain.
            let most = if self.mic == VoiceMic::Headset { 8.0 } else { 12.0 };
            let wanted = (self.in_long - self.out_long).max(-12.0).min(most);
            self.keep_db += (wanted - self.keep_db) * (1.0 - (-mf / (0.7 * sr)).exp());
        }
        if keep0 != 0.0 || self.keep_db != 0.0 {
            for i in 0..m {
                let g = 10f64.powf((keep0 + (self.keep_db - keep0) * (i + 1) as f64 / mf) / 20.0) as f32;
                for v in &mut self.work[i * n..(i + 1) * n] { *v *= g; }
            }
        }

        // Peaks.
        self.limiter.process(&mut self.work[..m * n], n);

        // Crossfade with the sound itself (exactly it at 0).
        if w0 == 0.0 && w1 == 0.0 {
            self.work[..m * n].copy_from_slice(&self.dry[..m * n]);
            return;
        }
        for i in 0..m {
            let w = (w0 + (w1 - w0) * (i + 1) as f64 / mf) as f32;
            for c in 0..n {
                let (x, d) = (self.work[i * n + c], self.dry[i * n + c]);
                let y = if w == 1.0 { x } else { d + (x - d) * w };
                self.work[i * n + c] = if y.is_finite() { y } else { 0.0 };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: f64 = 48_000.0;

    /// White noise from a fixed seed (xorshift), as the iPad's `NoiseSource`. −1…1.
    struct NoiseSource(u32);

    impl NoiseSource {
        fn new(seed: u32) -> NoiseSource { NoiseSource(if seed == 0 { 1 } else { seed }) }
        fn unit(&mut self) -> f64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 17;
            self.0 ^= self.0 << 5;
            self.0 as f64 / u32::MAX as f64
        }
        fn next(&mut self) -> f64 { self.unit() * 2.0 - 1.0 }
    }

    /// A voice-like sound: a gliding pitch (170…210 Hz) with harmonics shaped by three formants, spoken in
    /// syllables of 0.25 s with 0.15 s pauses. Peaks around 0.3. With `sibilance`, every third syllable ends in a
    /// loud "s" (noise around 7 kHz).
    fn voice(seconds: f64, sibilance: bool, level: f64) -> Vec<f32> {
        let count = (seconds * RATE) as usize;
        let mut out = vec![0.0f32; count];
        let mut phase = 0.0;
        let mut noise = NoiseSource::new(99);
        let (mut hiss, mut hiss2) = (Memory::default(), Memory::default());
        let band = band_pass(7000.0, 1.5, RATE);
        let formants = |f: f64| {
            let bell = |c: f64, w: f64| 1.0 / (1.0 + ((f - c) / w).powi(2));
            0.15 + bell(600.0, 150.0) + 0.6 * bell(1200.0, 200.0) + 0.35 * bell(2600.0, 300.0)
        };
        let harmonics = 30;
        let mut weights = vec![0.0; harmonics];
        for (i, o) in out.iter_mut().enumerate() {
            let t = i as f64 / RATE;
            let f0 = 190.0 + 20.0 * (2.0 * PI * 0.7 * t).sin();
            phase += f0 / RATE;
            if phase > 1.0 { phase -= 1.0; }
            if i % 64 == 0 {
                for (k, w) in weights.iter_mut().enumerate() {
                    let f = f0 * (k + 1) as f64;
                    *w = if f < 7000.0 { formants(f) / (k + 1) as f64 } else { 0.0 };
                }
            }
            let mut v = 0.0;
            for (k, w) in weights.iter().enumerate() {
                if *w > 0.0 { v += w * (2.0 * PI * phase * (k + 1) as f64).sin(); }
            }
            let cycle = t % 0.4;
            let mut env = 0.0;
            if cycle < 0.25 {
                let edge = 0.02;
                env = if cycle < edge { cycle / edge } else if cycle > 0.25 - edge { (0.25 - cycle) / edge } else { 1.0 };
                env = env * env * (3.0 - 2.0 * env);
            }
            let mut y = v * env * 0.25;
            if sibilance && (t / 0.4) as i64 % 3 == 2 && cycle > 0.17 && cycle < 0.25 {
                let s = hiss2.run(hiss.run(noise.next(), &band), &band);
                y += s * 0.9;
            }
            *o = (y * level) as f32;
        }
        out
    }

    fn hum(seconds: f64, base: f64, amplitude: f64) -> Vec<f32> {
        (0..(seconds * RATE) as usize).map(|i| {
            let t = i as f64 / RATE;
            (amplitude * ((2.0 * PI * base * t).sin() + 0.5 * (2.0 * PI * 2.0 * base * t + 0.3).sin()
                + 0.35 * (2.0 * PI * 3.0 * base * t + 1.1).sin())) as f32
        }).collect()
    }

    fn noise(seconds: f64, amplitude: f64) -> Vec<f32> {
        let mut n = NoiseSource::new(5);
        (0..(seconds * RATE) as usize).map(|_| (n.next() * amplitude) as f32).collect()
    }

    fn add(a: &[f32], b: &[f32]) -> Vec<f32> { a.iter().zip(b).map(|(x, y)| x + y).collect() }

    /// The level (RMS) of a frequency in a stretch, by correlation.
    fn level_of(frequency: f64, x: &[f32]) -> f64 {
        let (mut re, mut im) = (0.0, 0.0);
        for (k, v) in x.iter().enumerate() {
            let a = 2.0 * PI * frequency * k as f64 / RATE;
            re += *v as f64 * a.cos();
            im += *v as f64 * a.sin();
        }
        (re * re + im * im).sqrt() / x.len() as f64 * 2f64.sqrt()
    }

    fn rms(x: &[f32]) -> f64 { (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len().max(1) as f64).sqrt() }

    fn db(x: f64) -> f64 { 20.0 * x.max(1e-12).log10() }

    /// RMS of the samples inside the syllables' pauses (the middle of each pause) from `from` seconds on.
    fn pause_level(x: &[f32], from: f64) -> f64 {
        let (mut sum, mut n) = (0.0, 0);
        for (i, v) in x.iter().enumerate().skip((from * RATE) as usize) {
            let cycle = (i as f64 / RATE) % 0.4;
            if cycle > 0.29 && cycle < 0.37 { sum += (*v as f64).powi(2); n += 1; }
        }
        (sum / n.max(1) as f64).sqrt()
    }

    /// The energy of a band (a fourth-order band pass) over a stretch.
    fn band_energy(x: &[f32], f: f64, q: f64, range: std::ops::Range<usize>) -> f64 {
        let (mut a, mut b) = (Memory::default(), Memory::default());
        let s = band_pass(f, q, RATE);
        let mut e = 0.0;
        for (i, v) in x.iter().enumerate().take(range.end) {
            let y = b.run(a.run(*v as f64, &s), &s);
            if i >= range.start { e += y * y; }
        }
        e
    }

    fn enhancer(strength: f64, mic: VoiceMic, channels: usize) -> VoiceEnhancer {
        let mut e = VoiceEnhancer::new(mic, RATE, channels);
        e.set_strength(strength);
        e
    }

    /// Runs on copies of `input` (`channels` alike, interleaved) in blocks, `strength(block index)` before each
    /// block; each channel's output as it comes (late by `latency()`).
    fn run(e: &mut VoiceEnhancer, input: &[f32], block: usize, channels: usize, strength: Option<&dyn Fn(usize) -> f64>) -> Vec<Vec<f32>> {
        let mut data: Vec<f32> = input.iter().flat_map(|&s| std::iter::repeat_n(s, channels)).collect();
        for (index, chunk) in data.chunks_mut(block * channels).enumerate() {
            if let Some(f) = strength { e.set_strength(f(index)); }
            e.process(chunk, channels);
        }
        (0..channels).map(|c| data.iter().skip(c).step_by(channels).copied().collect()).collect()
    }

    #[test]
    fn mic_names_round_trip() {
        for mic in VoiceMic::ALL {
            assert_eq!(VoiceMic::from_name(mic.name()), Some(mic));
            assert!(!mic.title().is_empty() && !mic.summary().is_empty());
        }
        assert_eq!(VoiceMic::from_name("general"), Some(VoiceMic::General));
        assert_eq!(VoiceMic::from_name("deskMic"), Some(VoiceMic::DeskMic));
        assert_eq!(VoiceMic::from_name("vintageRibbon"), None);
    }

    #[test]
    fn every_mic_is_tuned_differently() {
        let recipes: Vec<_> = VoiceMic::ALL.iter().map(|m| m.recipe()).collect();
        for i in 0..recipes.len() {
            for j in i + 1..recipes.len() { assert_ne!(recipes[i], recipes[j]); }
        }
        assert_eq!(VoiceMic::Phone.recipe().air, 0.0);
        assert!(VoiceMic::Laptop.recipe().noise > VoiceMic::Headset.recipe().noise);
    }

    #[test]
    fn every_mic_cleans_noisy_stereo_speech() {
        let input = add(&add(&voice(1.5, true, 1.0), &noise(1.5, 0.02)), &hum(1.5, 60.0, 0.02));
        for mic in VoiceMic::ALL {
            let mut e = enhancer(DEFAULT_STRENGTH, mic, 2);
            let out = run(&mut e, &input, 480, 2, None);
            for c in &out {
                assert!(c.iter().all(|v| v.is_finite()), "{mic:?}");
                assert!(rms(&c[RATE as usize..]) > 0.01, "{mic:?}: the voice is still there");
            }
            assert_eq!(out[0], out[1], "{mic:?}: both channels alike");
        }
    }

    #[test]
    fn dry_path_rejects_non_finite_input() {
        let out = enhancer(0.0, VoiceMic::General, 1).process_whole(&[f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 0.125]);
        assert_eq!(out, vec![0.0, 0.0, 0.0, 0.125]);
    }

    #[test]
    fn strength_zero_is_the_sound_itself_delayed_bit_for_bit() {
        let input = add(&add(&voice(1.0, true, 1.0), &hum(1.0, 50.0, 0.03)), &noise(1.0, 0.01));
        let mut e = enhancer(0.0, VoiceMic::General, 2);
        let out = run(&mut e, &input, 333, 2, None);
        let l = e.latency();
        assert!(l > 0);
        for c in &out {
            assert!(c[..l].iter().all(|v| *v == 0.0));
            assert_eq!(c[l..], input[..input.len() - l]);
        }
    }

    #[test]
    fn hum_is_taken_down_by_more_than_20_db() {
        for base in [50.0, 60.0] {
            let seconds = 4.0;
            let input = add(&add(&voice(seconds, false, 1.0), &hum(seconds, base, 0.03)), &noise(seconds, 0.002));
            let mut e = enhancer(1.0, VoiceMic::General, 1);
            let out = e.process_whole(&input);
            assert_eq!(e.detected_hum(), Some(base));
            let from = (2.0 * RATE) as usize;
            for h in 1..=3 {
                let f = base * h as f64;
                let change = db(level_of(f, &out[from..])) - db(level_of(f, &input[from..]));
                assert!(change < -20.0, "{f} Hz: {change}");
            }
        }
    }

    #[test]
    fn no_hum_is_found_in_clean_speech_or_noise() {
        let input = add(&voice(3.0, false, 1.0), &noise(3.0, 0.01));
        let mut e = enhancer(1.0, VoiceMic::General, 1);
        e.process_whole(&input);
        assert_eq!(e.detected_hum(), None);
    }

    #[test]
    fn noise_floor_comes_down_and_speech_stays() {
        let seconds = 4.0;
        let clean = voice(seconds, false, 1.0);
        let input = add(&clean, &noise(seconds, 0.01));
        let out = enhancer(1.0, VoiceMic::General, 1).process_whole(&input);
        let change = db(pause_level(&out, 2.0)) - db(pause_level(&input, 2.0));
        assert!(change < -10.0, "{change}");
        let range = (2.0 * RATE) as usize..input.len();
        for f in [600.0, 1200.0, 2600.0] {
            let change = 10.0 * (band_energy(&out, f, 2.0, range.clone()) / band_energy(&clean, f, 2.0, range.clone())).log10();
            assert!(change > -6.0 && change < 9.0, "{f} Hz: {change}");
        }
    }

    #[test]
    fn sibilance_is_tamed() {
        let input = voice(4.0, true, 1.0);
        let out = enhancer(1.0, VoiceMic::General, 1).process_whole(&input);
        let range = (1.2 * RATE) as usize..input.len();
        let ratio = |x: &[f32]| band_energy(x, 7000.0, 1.5, range.clone()) / band_energy(x, 1200.0, 1.5, range.clone());
        let change = 10.0 * (ratio(&out) / ratio(&input)).log10();
        assert!(change < -2.0, "{change}");
    }

    #[test]
    fn rumble_and_plosives_come_down() {
        let mut input = voice(3.0, false, 1.0);
        // A "p": a 40 ms thump at 90 Hz… with a 30 Hz rumble under everything.
        for (i, v) in input.iter_mut().enumerate() {
            let t = i as f64 / RATE;
            *v += (0.02 * (2.0 * PI * 30.0 * t).sin()) as f32;
            let p = t % 0.8;
            if p < 0.04 { *v += (0.5 * (PI * p / 0.04).sin() * (2.0 * PI * 90.0 * p).sin()) as f32; }
        }
        let out = enhancer(1.0, VoiceMic::Headset, 1).process_whole(&input);
        let from = RATE as usize;
        assert!(db(level_of(30.0, &out[from..])) - db(level_of(30.0, &input[from..])) < -15.0);
        let (mut before, mut after) = (0.0f64, 0.0f64);
        for i in from..input.len() {
            if (i as f64 / RATE) % 0.8 < 0.04 {
                before = before.max(input[i].abs() as f64);
                after = after.max(out[i].abs() as f64);
            }
        }
        assert!(after < before * 0.7, "{after} {before}");
    }

    #[test]
    fn mouth_clicks_are_softened() {
        let seconds = 2.0;
        let clean = voice(seconds, false, 0.5);
        let mut input = clean.clone();
        let mut clicks = vec![];
        let mut t = 0.83;
        while t < seconds - 0.1 { clicks.push((t * RATE) as usize); t += 0.27; }
        for &c in &clicks {
            for k in 0..12 { input[c + k] += ((if k % 2 == 0 { 0.3 } else { -0.3 }) * (-(k as f64) / 4.0).exp()) as f32; }
        }
        // What of each click is left (against the same chain on the voice alone), with the click softening and
        // without it.
        let left = |share: f64| {
            let mut recipe = VoiceMic::Headset.recipe();
            recipe.clicks = share;
            let mut a = VoiceEnhancer::with_recipe(VoiceMic::Headset, recipe, RATE, 1);
            let mut b = VoiceEnhancer::with_recipe(VoiceMic::Headset, recipe, RATE, 1);
            a.set_strength(1.0);
            b.set_strength(1.0);
            let (reference, out) = (a.process_whole(&clean), b.process_whole(&input));
            let mut e = 0.0;
            for &c in &clicks {
                for k in c - 24..c + 48 { e += ((out[k] - reference[k]) as f64).powi(2); }
            }
            e
        };
        let change = 10.0 * (left(1.0) / left(0.0)).log10();
        assert!(change < -3.0, "{change}");
    }

    #[test]
    fn dereverb_turns_down_a_tail() {
        let count = (RATE * 1.5) as usize;
        let x: Vec<f32> = (0..count).map(|i| {
            let t = i as f64 / RATE;
            let env = if t < 0.3 { 1.0 } else { (-(t - 0.3) * 6.9 / 0.5).exp() };
            (env * (0.2 * (2.0 * PI * 220.0 * t).sin() + 0.1 * (2.0 * PI * 660.0 * t).sin() + 0.05 * (2.0 * PI * 1500.0 * t).sin())) as f32
        }).collect();
        let process = |amount: f64| {
            let mut d = RoomDenoiser::new(RATE, 1);
            d.amount = 0.6;
            d.dereverb = amount;
            d.set_profile(Some(&NoiseProfile { sample_rate: RATE, frame_size: d.frame_size, power: vec![1e-9; d.bins] }));
            d.process_whole(&x)
        };
        let (dry, wet) = (process(0.0), process(1.0));
        let tail = (0.4 * RATE) as usize..(0.7 * RATE) as usize;
        let held = (0.1 * RATE) as usize..(0.28 * RATE) as usize;
        assert!(db(rms(&wet[tail.clone()])) - db(rms(&dry[tail])) < -3.0);
        assert!(db(rms(&wet[held.clone()])) - db(rms(&dry[held])) > -3.0);
    }

    #[test]
    fn dereverb_off_is_the_plain_denoiser() {
        let x = add(&voice(1.0, false, 1.0), &noise(1.0, 0.01));
        let mut a = RoomDenoiser::new(RATE, 1);
        let mut b = super::super::repair::SpectralDenoiser::new(RATE, 1);
        a.amount = 0.6;
        b.amount = 0.6;
        assert_eq!(a.process_whole(&x), b.process_whole(&x));
    }

    #[test]
    fn no_clicks_when_the_strength_switches_or_ramps() {
        let input: Vec<f32> = (0..(2.0 * RATE) as usize).map(|i| {
            let t = i as f64 / RATE;
            (0.2 * (2.0 * PI * 220.0 * t).sin() + 0.1 * (2.0 * PI * 660.0 * t).sin()) as f32
        }).collect();
        let roughness = |y: &[f32]| {
            let mut m = 0.0f64;
            for i in (0.3 * RATE) as usize..y.len() - 2 {
                m = m.max((y[i + 2] as f64 - 2.0 * y[i + 1] as f64 + y[i] as f64).abs());
            }
            m
        };
        let general = VoiceMic::General;
        let steady = roughness(&run(&mut enhancer(1.0, general, 1), &input, 512, 1, None)[0])
            .max(roughness(&run(&mut enhancer(0.0, general, 1), &input, 512, 1, None)[0]));
        // Switched hard every 0.1 s (about 9 blocks of 512).
        let switch = |i: usize| if (i / 9).is_multiple_of(2) { 0.0 } else { 1.0 };
        let switched = run(&mut enhancer(0.0, general, 1), &input, 512, 1, Some(&switch)).remove(0);
        assert!(roughness(&switched) < steady * 1.5);
        // Ramped up and down, block by block (as keyframes do).
        let ramp = |i: usize| { let p = (i % 60) as f64 / 30.0; if p < 1.0 { p } else { 2.0 - p } };
        let ramped = run(&mut enhancer(0.0, general, 1), &input, 512, 1, Some(&ramp)).remove(0);
        assert!(roughness(&ramped) < steady * 1.5);
        assert!(switched.iter().chain(&ramped).all(|v| v.is_finite()));
    }

    #[test]
    fn stays_finite_and_under_the_ceiling_at_extremes() {
        let count = RATE as usize;
        let mut loud = noise(1.0, 1.0);
        for i in (0..count).step_by(97) { loud[i] = if i % 2 == 0 { 1.0 } else { -1.0 }; }
        let square: Vec<f32> = (0..count).map(|i| if (i / 40) % 2 == 0 { 1.0 } else { -1.0 }).collect();
        let tiny = vec![1e-30f32; count];
        let dc = vec![0.9f32; count];
        let mut broken = voice(1.0, false, 1.0);
        broken[1000] = f32::NAN;
        broken[2000] = f32::INFINITY;
        broken[3000] = f32::NEG_INFINITY;
        let silence = vec![0.0f32; count];
        for mic in VoiceMic::ALL {
            for input in [&loud, &square, &tiny, &dc, &broken, &silence] {
                let out = run(&mut enhancer(1.0, mic, 2), input, 512, 2, None);
                for c in &out {
                    assert!(c.iter().all(|v| v.is_finite()), "{mic:?}");
                    // The limiter's ceiling (−1 dBFS), with a little room for its one-sample catch.
                    assert!(c.iter().fold(0.0f32, |m, v| m.max(v.abs())) <= 0.95, "{mic:?}");
                }
            }
        }
        // Not finite strengths count as 0.
        let mut e = enhancer(f64::NAN, VoiceMic::General, 1);
        let v = voice(0.2, false, 1.0);
        assert_eq!(e.process_whole(&v), v);
    }

    #[test]
    fn reset_forgets_the_sound_but_keeps_the_hum() {
        let input = add(&voice(3.0, false, 1.0), &hum(3.0, 50.0, 0.03));
        let mut e = enhancer(1.0, VoiceMic::General, 1);
        e.process_whole(&input);
        assert_eq!(e.detected_hum(), Some(50.0));
        e.reset();
        assert_eq!(e.detected_hum(), Some(50.0));
        assert!(e.process_whole(&[0.0; 4096]).iter().all(|v| *v == 0.0));
    }

    #[test]
    fn a_learned_profile_is_used_and_can_be_dropped() {
        let hiss = noise(2.0, 0.01);
        let profile = NoiseProfile::learn(&hiss, RATE, None).unwrap();
        let input = add(&voice(2.0, false, 1.0), &hiss);
        let mut e = enhancer(1.0, VoiceMic::DeskMic, 1);
        e.set_profile(Some(&profile));
        let out = e.process_whole(&input);
        assert!(out.iter().all(|v| v.is_finite()));
        assert!(db(pause_level(&out, 1.0)) - db(pause_level(&input, 1.0)) < -10.0);
        e.set_profile(None);
        e.reset();
        assert!(e.process_whole(&input).iter().all(|v| v.is_finite()));
    }

    #[test]
    fn extra_channels_are_left_alone() {
        // Made for one channel, handed two: the second passes untouched, as the iPad leaves channels it wasn't made
        // for.
        let v = voice(0.3, false, 1.0);
        let mut data: Vec<f32> = v.iter().flat_map(|&s| [s, s]).collect();
        let mut e = enhancer(1.0, VoiceMic::General, 1);
        e.process(&mut data, 2);
        assert!(data.iter().skip(1).step_by(2).zip(&v).all(|(a, b)| a == b));
    }
}
