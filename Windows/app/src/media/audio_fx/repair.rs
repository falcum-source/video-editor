//! The effects that repair a recording: noise reduction (Core/Sources/EditorCore/SpectralDenoise.swift), de-esser
//! and hum removal (DeEssHum.swift). The same maths as the iPad's, on interleaved sound. Memory is made with them;
//! processing never allocates.

use super::meter::{Memory, Section};
use serde_json::Value;

// ---------------------------------------------------------------------------------------------------------------
// De-esser and hum removal
// ---------------------------------------------------------------------------------------------------------------

/// Takes the edge off "s" sounds: while the sound above `frequency` (heard through a high pass) is louder than
/// `threshold`, a high shelf turns that part down, three quarters of the excess and at most `range` dB. Worked out
/// again every 32 samples; with no cut the sound is untouched.
pub struct DeEsser {
    rate: f64,
    channels: usize,
    detector: Section,
    detector_memory: Vec<Memory>,
    shelf_memory: Vec<Memory>,
    envelope: Vec<f64>,
    shelf: Section,
    shelf_cut: f64,
    frequency: f64,
    threshold: f64,
    range: f64,
    attack: f64,
    release: f64,
    last: (f64, f64, f64),
    /// The deepest cut in the last `process` call, dB.
    pub last_reduction: f64,
}

pub const DE_ESS_STEP: usize = 32;

impl DeEsser {
    pub fn new(rate: f64, channels: usize) -> DeEsser {
        let channels = channels.max(1);
        DeEsser {
            rate, channels, detector: Section::IDENTITY,
            detector_memory: vec![Memory::default(); channels], shelf_memory: vec![Memory::default(); channels],
            envelope: vec![0.0; channels], shelf: Section::IDENTITY, shelf_cut: 0.0, frequency: 6000.0,
            threshold: 1.0, range: 1.0,
            attack: (-1.0 / (0.0005 * rate)).exp(), release: (-1.0 / (0.06 * rate)).exp(),
            last: (f64::NAN, f64::NAN, f64::NAN), last_reduction: 0.0,
        }
    }

    pub fn set(&mut self, frequency: f64, threshold_db: f64, range: f64) {
        if (frequency, threshold_db, range) == self.last { return; }
        self.last = (frequency, threshold_db, range);
        self.frequency = frequency;
        self.detector = Section::high_pass(frequency, super::dsp::Q, self.rate);
        self.threshold = 10f64.powf(threshold_db / 20.0);
        self.range = range.max(0.0);
        self.shelf_cut = 0.0;
        self.shelf = Section::IDENTITY;
    }

    pub fn reset(&mut self) {
        self.detector_memory.iter_mut().for_each(|m| *m = Memory::default());
        self.shelf_memory.iter_mut().for_each(|m| *m = Memory::default());
        self.envelope.iter_mut().for_each(|e| *e = 0.0);
        self.shelf_cut = 0.0;
        self.shelf = Section::IDENTITY;
    }

    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        self.last_reduction = 0.0;
        let count = channels.min(self.channels);
        for step in x.chunks_mut(DE_ESS_STEP * channels) {
            // The loudest high band of any channel decides the cut (all channels alike).
            let mut loudest = 0.0f64;
            for c in 0..count {
                let (mut m, mut env) = (self.detector_memory[c], self.envelope[c]);
                for frame in step.chunks_exact(channels) {
                    let level = m.run(frame[c] as f64, &self.detector).abs();
                    env = if level > env { level + (env - level) * self.attack } else { level + (env - level) * self.release };
                    loudest = loudest.max(env);
                }
                self.detector_memory[c] = m;
                self.envelope[c] = env;
            }
            let cut = if loudest > self.threshold { self.range.min(20.0 * (loudest / self.threshold).log10() * 0.75) } else { 0.0 };
            self.last_reduction = self.last_reduction.max(cut);
            if (cut - self.shelf_cut).abs() > 0.05 || (cut == 0.0 && self.shelf_cut != 0.0) {
                self.shelf_cut = cut;
                self.shelf = if cut < 0.01 { Section::IDENTITY } else { Section::high_shelf(self.frequency, -cut, self.rate) };
            }
            for c in 0..count {
                let mut m = self.shelf_memory[c];
                for frame in step.chunks_exact_mut(channels) {
                    let y = m.run(frame[c] as f64, &self.shelf);
                    // Untouched without a cut, but the shelf's memory follows the sound so a cut starts cleanly.
                    if self.shelf_cut != 0.0 { frame[c] = y as f32; }
                }
                self.shelf_memory[c] = m;
            }
        }
    }
}

/// Takes out mains hum: narrow notches (about 5 Hz wide) at `frequency` and its harmonics; `amount` blends from the
/// untouched sound to the fully notched one.
pub struct DeHummer {
    rate: f64,
    channels: usize,
    sections: [Section; MAX_HARMONICS],
    memory: Vec<Memory>,
    used: usize,
    amount: f64,
    last: (f64, f64),
}

pub const MAX_HARMONICS: usize = 8;

impl DeHummer {
    pub fn new(rate: f64, channels: usize) -> DeHummer {
        let channels = channels.max(1);
        DeHummer {
            rate, channels, sections: [Section::IDENTITY; MAX_HARMONICS],
            memory: vec![Memory::default(); MAX_HARMONICS * channels], used: 0, amount: 0.0, last: (f64::NAN, f64::NAN),
        }
    }

    /// The notches' centres: `base` × 1…`harmonics`, below 45 % of the sample rate.
    pub fn frequencies(base: f64, harmonics: i64, rate: f64) -> Vec<f64> {
        (1..=harmonics.clamp(1, MAX_HARMONICS as i64)).map(|k| base * k as f64).filter(|&f| f < rate * 0.45).collect()
    }

    pub fn set(&mut self, frequency: f64, harmonics: f64, amount: f64) {
        self.amount = amount.clamp(0.0, 1.0);
        if (frequency, harmonics) == self.last { return; }
        self.last = (frequency, harmonics);
        let centres = Self::frequencies(frequency, harmonics.round() as i64, self.rate);
        self.used = centres.len();
        for (k, f) in centres.into_iter().enumerate() { self.sections[k] = Section::notch(f, f / 5.0, self.rate); }
    }

    pub fn reset(&mut self) { self.memory.iter_mut().for_each(|m| *m = Memory::default()); }

    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        if self.used == 0 { return; }
        for c in 0..channels.min(self.channels) {
            let memory = &mut self.memory[c * MAX_HARMONICS..c * MAX_HARMONICS + self.used];
            for frame in x.chunks_exact_mut(channels) {
                let v = frame[c] as f64;
                let mut y = v;
                for (m, s) in memory.iter_mut().zip(&self.sections) { y = m.run(y, s); }
                frame[c] = (v + self.amount * (y - v)) as f32;
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// FFT and noise profiles
// ---------------------------------------------------------------------------------------------------------------

/// A plain radix-2 FFT of a real signal, as the core's `RadixTwoFFT`. Tables made in `new`.
pub struct Fft {
    pub size: usize,
    cosines: Vec<f32>,
    sines: Vec<f32>,
    reversed: Vec<usize>,
    work_re: Vec<f32>,
    work_im: Vec<f32>,
}

impl Fft {
    /// `size` rounded up to a power of two (at least 4).
    pub fn new(size: usize) -> Fft {
        let n = size.max(4).next_power_of_two();
        let (cosines, sines) = (0..n / 2)
            .map(|k| {
                let a = -2.0 * std::f64::consts::PI * k as f64 / n as f64;
                (a.cos() as f32, a.sin() as f32)
            })
            .unzip();
        let bits = n.trailing_zeros();
        let reversed = (0..n).map(|i: usize| i.reverse_bits() >> (usize::BITS - bits)).collect();
        Fft { size: n, cosines, sines, reversed, work_re: vec![0.0; n], work_im: vec![0.0; n] }
    }

    fn transform(&mut self, forward: bool) {
        let n = self.size;
        let mut length = 2;
        while length <= n {
            let (half, step) = (length / 2, n / length);
            let mut start = 0;
            while start < n {
                for j in 0..half {
                    let wr = self.cosines[j * step];
                    let wi = if forward { self.sines[j * step] } else { -self.sines[j * step] };
                    let (a, b) = (start + j, start + j + half);
                    let tr = self.work_re[b] * wr - self.work_im[b] * wi;
                    let ti = self.work_re[b] * wi + self.work_im[b] * wr;
                    self.work_re[b] = self.work_re[a] - tr;
                    self.work_im[b] = self.work_im[a] - ti;
                    self.work_re[a] += tr;
                    self.work_im[a] += ti;
                }
                start += length;
            }
            length <<= 1;
        }
    }

    /// `size` samples → bins 0…size/2, unscaled.
    pub fn forward(&mut self, input: &[f32], re: &mut [f32], im: &mut [f32]) {
        for i in 0..self.size {
            self.work_re[self.reversed[i]] = input[i];
            self.work_im[self.reversed[i]] = 0.0;
        }
        self.transform(true);
        let h = self.size / 2;
        re[..=h].copy_from_slice(&self.work_re[..=h]);
        im[..=h].copy_from_slice(&self.work_im[..=h]);
    }

    /// Bins 0…size/2 → `size` samples, so that inverse(forward(x)) == x.
    pub fn inverse(&mut self, re: &[f32], im: &[f32], output: &mut [f32]) {
        let n = self.size;
        for k in 0..n {
            let (r, i) = if k <= n / 2 { (re[k], im[k]) } else { (re[n - k], -im[n - k]) };
            self.work_re[self.reversed[k]] = r;
            self.work_im[self.reversed[k]] = i;
        }
        self.work_im[self.reversed[0]] = 0.0;
        self.work_im[self.reversed[n / 2]] = 0.0;
        self.transform(false);
        let scale = 1.0 / n as f32;
        for i in 0..n { output[i] = self.work_re[i] * scale; }
    }
}

/// The denoiser's frame size at a sample rate (about 21 ms: 1024 at 44.1 and 48 kHz); hop a quarter of it.
pub fn frame_size(rate: f64) -> usize {
    let mut n = 256;
    while (n as f64) < rate * 0.0213 { n <<= 1; }
    n
}

/// Square-root periodic Hann: its square sums to 2 over frames a quarter apart.
pub fn window(size: usize) -> Vec<f32> {
    (0..size).map(|i| (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / size as f64).cos()).sqrt() as f32).collect()
}

/// What a recording's background noise sounds like: its average power at each frequency (`NoiseProfile`).
#[derive(Clone, Debug, PartialEq)]
pub struct NoiseProfile {
    pub sample_rate: f64,
    pub frame_size: usize,
    pub power: Vec<f32>,
}

impl NoiseProfile {
    /// As saved on a denoise effect (`{"sampleRate", "frameSize", "power"}`); None when missing or unusable.
    pub fn from_json(v: Option<&Value>) -> Option<NoiseProfile> {
        let v = v?;
        let p = NoiseProfile {
            sample_rate: v.get("sampleRate")?.as_f64()?,
            frame_size: v.get("frameSize")?.as_u64()? as usize,
            power: v.get("power")?.as_array()?.iter().map(|x| x.as_f64().map(|x| x as f32)).collect::<Option<_>>()?,
        };
        p.is_sound().then_some(p)
    }

    pub fn is_sound(&self) -> bool {
        self.sample_rate > 0.0 && self.frame_size >= 4 && self.frame_size.is_power_of_two()
            && self.power.len() == self.frame_size / 2 + 1 && self.power.iter().all(|p| p.is_finite() && *p >= 0.0)
    }

    /// Learns from one channel of sound: every frame inside `range` (sample indices) when given, else the
    /// quietest tenth of the frames, leaving out digital silence. None without enough sound.
    pub fn learn(samples: &[f32], rate: f64, range: Option<std::ops::Range<usize>>) -> Option<NoiseProfile> {
        let n = frame_size(rate);
        let hop = n / 4;
        let (lower, upper) = match &range { Some(r) => (r.start, r.end.min(samples.len())), None => (0, samples.len()) };
        if upper < lower + n { return None; }
        let w = window(n);
        let mut starts: Vec<usize> = (lower..=upper - n).step_by(hop).collect();
        if range.is_none() {
            let mut energies: Vec<(usize, f64)> = starts.iter().filter_map(|&s| {
                let e: f64 = (0..n).map(|i| { let v = (samples[s + i] * w[i]) as f64; v * v }).sum();
                (e > 1e-12 * n as f64).then_some((s, e))
            }).collect();
            if energies.is_empty() { return None; }
            let keep = ((energies.len() as f64 * 0.1).round() as usize).max(1);
            energies.sort_by(|a, b| a.1.total_cmp(&b.1));
            starts = energies.into_iter().take(keep).map(|e| e.0).collect();
        }
        let mut fft = Fft::new(n);
        let mut sum = vec![0.0f64; n / 2 + 1];
        let (mut frame, mut re, mut im) = (vec![0.0f32; n], vec![0.0f32; n / 2 + 1], vec![0.0f32; n / 2 + 1]);
        for &s in &starts {
            for i in 0..n { frame[i] = samples[s + i] * w[i]; }
            fft.forward(&frame, &mut re, &mut im);
            for k in 0..=n / 2 { sum[k] += (re[k] * re[k] + im[k] * im[k]) as f64; }
        }
        let count = starts.len().max(1) as f64;
        Some(NoiseProfile { sample_rate: rate, frame_size: n, power: sum.into_iter().map(|s| (s / count) as f32).collect() })
    }

    /// The profile for another frame size or sample rate (power per bin scales with the frame length).
    pub fn power_for(&self, n: usize, rate: f64) -> Vec<f32> {
        if n == self.frame_size && rate == self.sample_rate { return self.power.clone(); }
        let bins = n / 2 + 1;
        if self.power.len() < 2 || self.frame_size == 0 || self.sample_rate <= 0.0 { return vec![0.0; bins]; }
        let scale = n as f32 / self.frame_size as f32;
        let step = self.sample_rate / self.frame_size as f64;
        let last = self.power.len() - 1;
        (0..bins).map(|k| {
            let f = k as f64 * rate / n as f64;
            let x = (f / step).min(last as f64);
            let i = x as usize;
            let t = (x - i as f64) as f32;
            let j = (i + 1).min(last);
            (self.power[i] * (1.0 - t) + self.power[j] * t) * scale
        }).collect()
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Noise reduction
// ---------------------------------------------------------------------------------------------------------------

/// One channel's state.
struct DenoiseChannel {
    input: Vec<f32>,
    output: Vec<f32>,
    ready: Vec<f32>,
    last_power: Vec<f32>,
    last_gain: Vec<f32>,
    smoothed: Vec<f32>,
    tracked: Vec<f32>,
    warming: usize,
}

/// Spectral noise reduction (a Wiener-style gain with the decision-directed estimate, smoothed over neighbouring
/// frequencies). The sound comes out `latency()` samples late (one frame, about 21 ms), not made up for, as on the
/// iPad.
pub struct SpectralDenoiser {
    rate: f64,
    pub frame_size: usize,
    pub hop: usize,
    bins: usize,
    /// 0…1: how far the noise comes down (1: up to `MAX_REDUCTION` dB).
    pub amount: f64,
    fft: Fft,
    window: Vec<f32>,
    channels: Vec<DenoiseChannel>,
    profile: Option<Vec<f32>>,
    filled: usize,
    frame: Vec<f32>,
    re: Vec<f32>,
    im: Vec<f32>,
    gains: Vec<f32>,
    rise: f32,
}

pub const MAX_REDUCTION: f64 = 30.0;
const TRACKED_BIAS: f32 = 2.0;

impl SpectralDenoiser {
    pub fn new(rate: f64, channels: usize) -> SpectralDenoiser {
        let n = frame_size(rate);
        let (hop, bins) = (n / 4, n / 2 + 1);
        let channels = (0..channels.max(1)).map(|_| DenoiseChannel {
            input: vec![0.0; n], output: vec![0.0; n], ready: vec![0.0; hop], last_power: vec![0.0; bins],
            last_gain: vec![1.0; bins], smoothed: vec![0.0; bins], tracked: vec![-1.0; bins], warming: n / hop,
        }).collect();
        SpectralDenoiser {
            rate, frame_size: n, hop, bins, amount: 0.6, fft: Fft::new(n), window: window(n), channels, profile: None,
            filled: 0, frame: vec![0.0; n], re: vec![0.0; bins], im: vec![0.0; bins], gains: vec![0.0; bins],
            rise: 10f64.powf(0.3 * (n / 4) as f64 / rate) as f32,
        }
    }

    pub fn latency(&self) -> usize { self.frame_size }

    /// Uses a learned profile (None: follows the noise floor by itself). Allocates.
    pub fn set_profile(&mut self, noise: Option<&NoiseProfile>) {
        self.profile = noise.filter(|p| p.is_sound()).map(|p| p.power_for(self.frame_size, self.rate));
    }

    /// Forgets the sound inside (after a seek); the followed noise floor is kept.
    pub fn reset(&mut self) {
        let warm = self.frame_size / self.hop;
        for ch in &mut self.channels {
            ch.input.iter_mut().for_each(|v| *v = 0.0);
            ch.output.iter_mut().for_each(|v| *v = 0.0);
            ch.ready.iter_mut().for_each(|v| *v = 0.0);
            ch.last_power.iter_mut().for_each(|v| *v = 0.0);
            ch.last_gain.iter_mut().for_each(|v| *v = 1.0);
            ch.warming = warm;
        }
        self.filled = 0;
    }

    /// Interleaved frames in place (the output `latency()` samples late).
    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        let count = channels.min(self.channels.len());
        let frames = x.len() / channels.max(1);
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
    pub fn process_whole(&mut self, mono: &[f32]) -> Vec<f32> {
        let mut data = mono.to_vec();
        data.extend(std::iter::repeat_n(0.0, self.latency()));
        self.process(&mut data, 1);
        data.split_off(self.latency())
    }

    fn run_frame(&mut self, c: usize) {
        let (n, hop, bins) = (self.frame_size, self.hop, self.bins);
        let amount = self.amount.clamp(0.0, 1.0);
        let floor_gain = 10f64.powf(-amount * MAX_REDUCTION / 20.0) as f32;
        let over = (1.0 + amount) as f32;
        let ch = &mut self.channels[c];
        for i in 0..n { self.frame[i] = ch.input[i] * self.window[i]; }
        self.fft.forward(&self.frame, &mut self.re, &mut self.im);
        if ch.warming > 0 { ch.warming -= 1; }
        let following = ch.warming == 0;
        let first = following && ch.tracked[0] < 0.0;
        for k in 0..bins {
            let p = self.re[k] * self.re[k] + self.im[k] * self.im[k];
            if following {
                let s = if first { p } else { ch.smoothed[k] * 0.92 + p * 0.08 };
                ch.smoothed[k] = s;
                let t = ch.tracked[k];
                ch.tracked[k] = if t < 0.0 || s < t { s } else { t * self.rise };
            }
            let base = match &self.profile { Some(pr) => pr[k], None => ch.tracked[k] * TRACKED_BIAS };
            let noise = (base * over).max(1e-20);
            let posterior = p / noise;
            let prior = 0.98 * ch.last_gain[k] * ch.last_gain[k] * ch.last_power[k] / noise + 0.02 * (posterior - 1.0).max(0.0);
            self.gains[k] = prior / (1.0 + prior);
            ch.last_power[k] = p;
        }
        let mut previous = self.gains[0];
        for k in 0..bins {
            let next = if k + 1 < bins { self.gains[k + 1] } else { self.gains[k] };
            let g = 0.25 * previous + 0.5 * self.gains[k] + 0.25 * next;
            previous = self.gains[k];
            ch.last_gain[k] = self.gains[k];
            let applied = g.max(floor_gain);
            self.re[k] *= applied;
            self.im[k] *= applied;
        }
        self.fft.inverse(&self.re, &self.im, &mut self.frame);
        for i in 0..n { ch.output[i] += self.frame[i] * self.window[i] * 0.5; }
        ch.ready.copy_from_slice(&ch.output[..hop]);
        ch.output.copy_within(hop.., 0);
        ch.input.copy_within(hop.., 0);
        ch.output[n - hop..].iter_mut().for_each(|v| *v = 0.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::PI;

    const RATE: f64 = 48_000.0;

    fn sine(frequency: f64, amplitude: f64, frames: usize) -> Vec<f32> {
        (0..frames).map(|i| (amplitude * (2.0 * PI * frequency * i as f64 / RATE).sin()) as f32).collect()
    }

    /// Repeatable noise, −1…1 times `amplitude`.
    fn noise(frames: usize, amplitude: f32) -> Vec<f32> {
        let mut s = 0x2545F4914F6CDD1Du64;
        (0..frames).map(|_| {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17;
            ((s >> 40) as f32 / (1u64 << 24) as f32 * 2.0 - 1.0) * amplitude
        }).collect()
    }

    fn rms(x: &[f32]) -> f64 { (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len().max(1) as f64).sqrt() }

    #[test]
    fn fft_round_trip() {
        let mut f = Fft::new(1000);
        assert_eq!(f.size, 1024);
        let x = noise(1024, 1.0);
        let (mut re, mut im, mut y) = (vec![0.0; 513], vec![0.0; 513], vec![0.0; 1024]);
        f.forward(&x, &mut re, &mut im);
        f.inverse(&re, &im, &mut y);
        assert!(x.iter().zip(&y).all(|(a, b)| (a - b).abs() < 1e-4));
        // A sine of amplitude a in bin 8 gives a·size/2 there.
        let s: Vec<f32> = (0..1024).map(|i| (0.5 * (2.0 * PI * 8.0 * i as f64 / 1024.0).sin()) as f32).collect();
        f.forward(&s, &mut re, &mut im);
        assert!(((re[8] * re[8] + im[8] * im[8]).sqrt() - 256.0).abs() < 0.1);
        assert_eq!(frame_size(48_000.0), 1024);
        assert_eq!(frame_size(96_000.0), 4096 / 2);
    }

    #[test]
    fn denoiser_takes_noise_down_and_keeps_the_tone() {
        let n = 48_000 * 3;
        let hiss = noise(n, 0.05);
        let tone = sine(1000.0, 0.3, n);
        let mixed: Vec<f32> = hiss.iter().zip(&tone).map(|(a, b)| a + b).collect();
        let mut d = SpectralDenoiser::new(RATE, 1);
        d.amount = 1.0;
        let profile = NoiseProfile::learn(&hiss, RATE, None).unwrap();
        assert!(profile.is_sound());
        d.set_profile(Some(&profile));
        let out = d.process_whole(&mixed);
        assert_eq!(out.len(), mixed.len());
        let tail = 48_000..n;
        let left_noise: Vec<f32> = out[tail.clone()].iter().zip(&tone[tail.clone()]).map(|(a, b)| a - b).collect();
        assert!(rms(&left_noise) < rms(&hiss[tail.clone()]) * 0.5, "{} {}", rms(&left_noise), rms(&hiss[tail.clone()]));
        assert!((rms(&out[tail.clone()]) / rms(&tone[tail]) - 1.0).abs() < 0.15);
        // Amount 0 changes nothing (but for the delay, taken out here).
        let mut off = SpectralDenoiser::new(RATE, 1);
        off.amount = 0.0;
        let quiet = sine(440.0, 0.2, 20_000);
        let out = off.process_whole(&quiet);
        // Without a profile the floor is followed; with amount 0 the floor gain is 1.
        assert!(out[2048..].iter().zip(&quiet[2048..]).all(|(a, b)| (a - b).abs() < 1e-3));
        // Following the floor by itself also brings plain hiss down.
        let mut follow = SpectralDenoiser::new(RATE, 2);
        follow.amount = 1.0;
        let mut stereo: Vec<f32> = hiss.iter().flat_map(|&s| [s, s]).collect();
        follow.process(&mut stereo, 2);
        let left: Vec<f32> = stereo.iter().step_by(2).copied().collect();
        assert!(rms(&left[96_000..]) < rms(&hiss[96_000..]) * 0.5);
        follow.reset();
    }

    #[test]
    fn noise_profiles() {
        assert!(NoiseProfile::learn(&[0.0; 100], RATE, None).is_none());
        assert!(NoiseProfile::learn(&vec![0.0; 48_000], RATE, None).is_none(), "digital silence");
        let p = NoiseProfile::learn(&noise(48_000, 0.1), RATE, Some(0..24_000)).unwrap();
        assert_eq!(p.power.len(), 513);
        assert_eq!(p.power_for(2048, RATE).len(), 1025);
        let j = serde_json::json!({"sampleRate": 48000.0, "frameSize": 4, "power": [1.0, 2.0, 3.0]});
        assert_eq!(NoiseProfile::from_json(Some(&j)).unwrap().power, vec![1.0, 2.0, 3.0]);
        let bad = serde_json::json!({"sampleRate": 48000.0, "frameSize": 6, "power": [1.0, 2.0, 3.0, 4.0]});
        assert!(NoiseProfile::from_json(Some(&bad)).is_none());
    }

    #[test]
    fn de_esser_cuts_only_loud_highs() {
        let mut d = DeEsser::new(RATE, 1);
        d.set(6000.0, -30.0, 8.0);
        let mut low = sine(300.0, 0.5, 9600);
        let orig = low.clone();
        d.process(&mut low, 1);
        assert_eq!(low, orig, "nothing above the frequency: untouched");
        let mut ess = sine(9000.0, 0.5, 9600);
        let before = rms(&ess[4800..]);
        d.process(&mut ess, 1);
        assert!(d.last_reduction > 7.9);
        let after = rms(&ess[4800..]);
        assert!(after < before * 0.5, "{after} {before}");
        // Range 0: never cuts.
        let mut none = DeEsser::new(RATE, 2);
        none.set(2000.0, -60.0, 0.0);
        let mut x: Vec<f32> = sine(9000.0, 0.5, 4800).iter().flat_map(|&s| [s, s]).collect();
        let orig = x.clone();
        none.process(&mut x, 2);
        assert_eq!(x, orig);
        none.reset();
    }

    #[test]
    fn de_hummer_notches_the_hum() {
        let mut h = DeHummer::new(RATE, 1);
        h.set(50.0, 4.0, 1.0);
        assert_eq!(DeHummer::frequencies(50.0, 4, RATE), vec![50.0, 100.0, 150.0, 200.0]);
        assert_eq!(DeHummer::frequencies(65.0, 99, 400.0), vec![65.0, 130.0]);
        let mut hum: Vec<f32> = sine(50.0, 0.3, 96_000).iter().zip(sine(150.0, 0.2, 96_000)).map(|(a, b)| a + b).collect();
        h.process(&mut hum, 1);
        assert!(rms(&hum[48_000..]) < 0.01);
        // Music between the notches stays.
        let mut tone = sine(1000.0, 0.3, 48_000);
        let mut h2 = DeHummer::new(RATE, 1);
        h2.set(60.0, 8.0, 1.0);
        h2.process(&mut tone, 1);
        assert!((rms(&tone[24_000..]) / (0.3 / 2f64.sqrt()) - 1.0).abs() < 0.02);
        // Amount 0: untouched.
        let mut h3 = DeHummer::new(RATE, 1);
        h3.set(50.0, 1.0, 0.0);
        let mut x = sine(50.0, 0.3, 1000);
        let orig = x.clone();
        h3.process(&mut x, 1);
        assert!(x.iter().zip(&orig).all(|(a, b)| (a - b).abs() < 1e-7));
        h3.reset();
    }
}
