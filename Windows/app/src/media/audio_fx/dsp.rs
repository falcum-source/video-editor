//! The building blocks of the audio effects, as the iPad's App/Sources/Engine/Audio/AudioDSP.swift: biquad filters,
//! a compressor, a noise gate, a reverb, an echo and a pitch shifter. They work on interleaved sound (`channels`
//! samples per frame) in place. Their memory is made when they are; processing never allocates.

use std::f64::consts::PI;

pub fn decibels_to_gain(db: f64) -> f64 { 10f64.powf(db / 20.0) }

/// A smoothing coefficient: how much of the old value is kept each sample to reach ~63 % in `seconds`.
/// The filters' usual Q (Butterworth), written as the iPad writes it so the two compute the same curves.
#[allow(clippy::approx_constant)]
pub const Q: f64 = 0.7071;

pub fn smoothing(seconds: f64, rate: f64) -> f64 { if seconds <= 0.0 { 0.0 } else { (-1.0 / (seconds * rate)).exp() } }

// ---------------------------------------------------------------------------------------------------------------
// Biquad filters (Robert Bristow-Johnson's audio EQ cookbook)
// ---------------------------------------------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape { LowPass, HighPass, Peak, LowShelf, HighShelf }

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Coefficients { pub b0: f64, pub b1: f64, pub b2: f64, pub a1: f64, pub a2: f64 }

impl Coefficients {
    pub const IDENTITY: Coefficients = Coefficients { b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0 };

    /// `gain` (dB) only counts for peak and shelves. Frequencies are kept below Nyquist.
    pub fn new(shape: Shape, frequency: f64, q: f64, gain: f64, rate: f64) -> Coefficients {
        let f = frequency.max(10.0).min(rate * 0.45);
        let w0 = 2.0 * PI * f / rate;
        let (cosw, sinw) = (w0.cos(), w0.sin());
        let alpha = sinw / (2.0 * q.max(0.05));
        let a = 10f64.powf(gain / 40.0);
        let (b0, b1, b2, a0, a1, a2);
        match shape {
            Shape::LowPass => {
                b0 = (1.0 - cosw) / 2.0; b1 = 1.0 - cosw; b2 = (1.0 - cosw) / 2.0;
                a0 = 1.0 + alpha; a1 = -2.0 * cosw; a2 = 1.0 - alpha;
            }
            Shape::HighPass => {
                b0 = (1.0 + cosw) / 2.0; b1 = -(1.0 + cosw); b2 = (1.0 + cosw) / 2.0;
                a0 = 1.0 + alpha; a1 = -2.0 * cosw; a2 = 1.0 - alpha;
            }
            Shape::Peak => {
                b0 = 1.0 + alpha * a; b1 = -2.0 * cosw; b2 = 1.0 - alpha * a;
                a0 = 1.0 + alpha / a; a1 = -2.0 * cosw; a2 = 1.0 - alpha / a;
            }
            Shape::LowShelf | Shape::HighShelf => {
                // Shelf slope 1 (the same sum as the iPad's).
                let s = 2.0 * a.sqrt() * sinw / 2.0 * 2f64.sqrt();
                if shape == Shape::LowShelf {
                    b0 = a * ((a + 1.0) - (a - 1.0) * cosw + s);
                    b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosw);
                    b2 = a * ((a + 1.0) - (a - 1.0) * cosw - s);
                    a0 = (a + 1.0) + (a - 1.0) * cosw + s;
                    a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosw);
                    a2 = (a + 1.0) + (a - 1.0) * cosw - s;
                } else {
                    b0 = a * ((a + 1.0) + (a - 1.0) * cosw + s);
                    b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosw);
                    b2 = a * ((a + 1.0) + (a - 1.0) * cosw - s);
                    a0 = (a + 1.0) - (a - 1.0) * cosw + s;
                    a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosw);
                    a2 = (a + 1.0) - (a - 1.0) * cosw - s;
                }
            }
        }
        Coefficients { b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0 }
    }

    /// How much the filter changes the loudness of a steady tone at `frequency` (1: not at all).
    #[cfg(test)]
    pub fn response(&self, frequency: f64, rate: f64) -> f64 {
        let w = 2.0 * PI * frequency / rate;
        let (c1, s1, c2, s2) = (w.cos(), w.sin(), (2.0 * w).cos(), (2.0 * w).sin());
        let (nr, ni) = (self.b0 + self.b1 * c1 + self.b2 * c2, -(self.b1 * s1 + self.b2 * s2));
        let (dr, di) = (1.0 + self.a1 * c1 + self.a2 * c2, -(self.a1 * s1 + self.a2 * s2));
        ((nr * nr + ni * ni) / (dr * dr + di * di)).sqrt()
    }
}

/// One biquad with its own memory for every channel (transposed direct form II, in doubles so low frequencies stay
/// clean).
pub struct Biquad {
    pub coefficients: Coefficients,
    z1: Vec<f64>,
    z2: Vec<f64>,
}

impl Biquad {
    pub fn new(channels: usize) -> Biquad {
        Biquad { coefficients: Coefficients::IDENTITY, z1: vec![0.0; channels.max(1)], z2: vec![0.0; channels.max(1)] }
    }

    pub fn reset(&mut self) {
        self.z1.iter_mut().for_each(|z| *z = 0.0);
        self.z2.iter_mut().for_each(|z| *z = 0.0);
    }

    /// Every channel of interleaved sound with `channels` samples per frame.
    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        let k = self.coefficients;
        for c in 0..channels.min(self.z1.len()) {
            let (mut s1, mut s2) = (self.z1[c], self.z2[c]);
            for frame in x.chunks_exact_mut(channels) {
                let input = frame[c] as f64;
                let output = k.b0 * input + s1;
                s1 = k.b1 * input - k.a1 * output + s2;
                s2 = k.b2 * input - k.a2 * output;
                frame[c] = output as f32;
            }
            // Tiny leftovers would turn into denormal numbers, which are very slow.
            self.z1[c] = if s1.abs() < 1e-25 { 0.0 } else { s1 };
            self.z2[c] = if s2.abs() < 1e-25 { 0.0 } else { s2 };
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Dynamics
// ---------------------------------------------------------------------------------------------------------------

/// A feed-forward compressor with a soft knee. Channels are linked (the loudest one decides), so the stereo picture
/// doesn't shift.
pub struct Compressor {
    threshold: f64,
    ratio: f64,
    makeup: f64,
    attack: f64,
    release: f64,
    /// The gain reduction now, in dB (0 or less).
    reduction: f64,
    rate: f64,
}

const KNEE: f64 = 6.0;

impl Compressor {
    pub fn new(rate: f64) -> Compressor {
        Compressor { threshold: -18.0, ratio: 4.0, makeup: 0.0, attack: 0.0, release: 0.0, reduction: 0.0, rate }
    }

    pub fn set(&mut self, threshold: f64, ratio: f64, attack_ms: f64, release_ms: f64, makeup: f64) {
        self.threshold = threshold;
        self.ratio = ratio.max(1.0);
        self.makeup = makeup;
        self.attack = smoothing(attack_ms / 1000.0, self.rate);
        self.release = smoothing(release_ms / 1000.0, self.rate);
    }

    pub fn reset(&mut self) { self.reduction = 0.0; }

    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        let slope = 1.0 / self.ratio - 1.0;
        for frame in x.chunks_exact_mut(channels) {
            let peak = frame.iter().fold(0.0f32, |m, s| m.max(s.abs()));
            let level = 20.0 * (peak as f64).max(1e-6).log10();
            let over = level - self.threshold;
            let target = if 2.0 * over < -KNEE {
                0.0
            } else if 2.0 * over.abs() <= KNEE {
                let x = over + KNEE / 2.0;
                slope * x * x / (2.0 * KNEE)
            } else {
                slope * over
            };
            let k = if target < self.reduction { self.attack } else { self.release };
            self.reduction = target + k * (self.reduction - target);
            let gain = decibels_to_gain(self.reduction + self.makeup) as f32;
            frame.iter_mut().for_each(|s| *s *= gain);
        }
        if self.reduction.abs() < 1e-9 { self.reduction = 0.0; }
    }
}

/// Silences sound quieter than a threshold: opens at once, closes softly after a short hold, with 6 dB between
/// opening and closing so it doesn't flutter.
pub struct NoiseGate {
    open: f64,
    close: f64,
    level: f64,
    gain: f64,
    held: usize,
    is_open: bool,
    fall: f64,
    opening: f64,
    closing: f64,
    hold: usize,
}

impl NoiseGate {
    pub fn new(rate: f64) -> NoiseGate {
        NoiseGate {
            open: 0.0, close: 0.0, level: 0.0, gain: 0.0, held: 0, is_open: false,
            fall: smoothing(0.02, rate),
            opening: 1.0 - smoothing(0.001, rate),
            closing: 1.0 - smoothing(0.06, rate),
            hold: (0.05 * rate) as usize,
        }
    }

    pub fn set(&mut self, threshold: f64) {
        self.open = decibels_to_gain(threshold);
        self.close = self.open * 0.5;
    }

    pub fn reset(&mut self) {
        self.level = 0.0;
        self.gain = 0.0;
        self.held = 0;
        self.is_open = false;
    }

    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        for frame in x.chunks_exact_mut(channels) {
            let p = frame.iter().fold(0.0f32, |m, s| m.max(s.abs())) as f64;
            self.level = if p > self.level { p } else { self.level * self.fall };
            if self.level >= self.open {
                self.is_open = true;
                self.held = self.hold;
            } else if self.level < self.close {
                if self.held > 0 { self.held -= 1 } else { self.is_open = false }
            }
            let target = if self.is_open { 1.0 } else { 0.0 };
            self.gain += (target - self.gain) * if self.is_open { self.opening } else { self.closing };
            let g = self.gain as f32;
            frame.iter_mut().for_each(|s| *s *= g);
        }
        if self.gain < 1e-9 { self.gain = 0.0; }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Time-based effects
// ---------------------------------------------------------------------------------------------------------------

const COMB_TUNING: [usize; 8] = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617];
const ALLPASS_TUNING: [usize; 4] = [556, 441, 341, 225];
const SPREAD: usize = 23;

/// One delay line of the reverb.
struct Line { memory: Vec<f32>, at: usize, store: f32 }

/// Freeverb (Jezar's public-domain design): eight damped comb filters and four all-passes per channel, the channels
/// a little apart for width.
pub struct Reverb {
    /// Per channel: the eight combs, then the four all-passes.
    lines: Vec<Vec<Line>>,
    feedback: f32,
    wet: Vec<f32>,
}

const DAMP: f32 = 0.2;

impl Reverb {
    pub fn new(rate: f64, channels: usize) -> Reverb {
        let scale = rate / 44_100.0;
        let lines = (0..channels.max(1))
            .map(|c| {
                COMB_TUNING.iter().chain(ALLPASS_TUNING.iter())
                    .map(|&tuning| {
                        let length = (((tuning + if c % 2 == 1 { SPREAD } else { 0 }) as f64 * scale).round() as usize).max(1);
                        Line { memory: vec![0.0; length], at: 0, store: 0.0 }
                    })
                    .collect()
            })
            .collect();
        Reverb { lines, feedback: 0.84, wet: vec![0.0; channels.max(1)] }
    }

    pub fn set_size(&mut self, size: f64) { self.feedback = (0.7 + 0.28 * size.clamp(0.0, 1.0)) as f32; }

    pub fn reset(&mut self) {
        for line in self.lines.iter_mut().flatten() {
            line.memory.iter_mut().for_each(|s| *s = 0.0);
            line.at = 0;
            line.store = 0.0;
        }
    }

    pub fn process(&mut self, x: &mut [f32], channels: usize, mix: f64) {
        let n = channels.min(self.lines.len());
        if n == 0 { return; }
        let input_gain = 0.03 / n as f32;
        let (feedback, dry, wet_gain) = (self.feedback, (1.0 - mix) as f32, (3.0 * mix) as f32);
        let combs = COMB_TUNING.len();
        for frame in x.chunks_exact_mut(channels) {
            let input = frame[..n].iter().sum::<f32>() * input_gain;
            for c in 0..n {
                let mut out = 0.0f32;
                for line in &mut self.lines[c][..combs] {
                    let y = line.memory[line.at];
                    line.store = y * (1.0 - DAMP) + line.store * DAMP;
                    line.memory[line.at] = input + line.store * feedback;
                    line.at = if line.at + 1 == line.memory.len() { 0 } else { line.at + 1 };
                    out += y;
                }
                for line in &mut self.lines[c][combs..] {
                    let b = line.memory[line.at];
                    line.memory[line.at] = out + b * 0.5;
                    line.at = if line.at + 1 == line.memory.len() { 0 } else { line.at + 1 };
                    out = b - out;
                }
                self.wet[c] = out;
            }
            for c in 0..n { frame[c] = frame[c] * dry + self.wet[c] * wet_gain; }
        }
        for line in self.lines.iter_mut().flatten() {
            if line.store.abs() < 1e-20 { line.store = 0.0; }
        }
    }
}

/// An echo: a delay line per channel with feedback. The time glides to a new setting, so changing it doesn't click.
pub struct Delay {
    lines: Vec<Vec<f32>>,
    length: usize,
    write: usize,
    current: f64,
    target: f64,
    glide: f64,
    rate: f64,
}

impl Delay {
    pub fn new(rate: f64, channels: usize) -> Delay {
        let length = (2.0 * rate) as usize + 4;
        Delay {
            lines: vec![vec![0.0; length]; channels.max(1)], length, write: 0, current: -1.0, target: 0.0,
            glide: 1.0 - smoothing(0.05, rate), rate,
        }
    }

    pub fn set_milliseconds(&mut self, ms: f64) {
        self.target = (ms / 1000.0 * self.rate).max(1.0).min((self.length - 3) as f64);
        if self.current < 0.0 { self.current = self.target; }
    }

    pub fn reset(&mut self) {
        self.lines.iter_mut().flatten().for_each(|s| *s = 0.0);
        self.write = 0;
        self.current = self.target;
    }

    pub fn process(&mut self, x: &mut [f32], channels: usize, feedback: f64, mix: f64) {
        let n = channels.min(self.lines.len());
        let (fb, wet, dry) = (feedback as f32, mix as f32, (1.0 - mix) as f32);
        let (mut w, mut d) = (self.write, self.current);
        let length = self.length;
        for frame in x.chunks_exact_mut(channels) {
            d += (self.target - d) * self.glide;
            let mut read = w as f64 - d;
            if read < 0.0 { read += length as f64; }
            let i0 = read as usize;
            let frac = (read - i0 as f64) as f32;
            let i1 = if i0 + 1 == length { 0 } else { i0 + 1 };
            for (c, line) in self.lines[..n].iter_mut().enumerate() {
                let delayed = line[i0] + (line[i1] - line[i0]) * frac;
                let input = frame[c];
                let mut stored = input + delayed * fb;
                if stored.abs() < 1e-20 { stored = 0.0; }
                line[w] = stored;
                frame[c] = input * dry + delayed * wet;
            }
            w = if w + 1 == length { 0 } else { w + 1 };
        }
        self.write = w;
        self.current = d;
    }
}

/// A simple pitch shifter: two read heads sweep through a short delay line at the new speed, each faded in and out
/// (triangle windows half a window apart, which add up to one). Good for voices; not studio quality, and while it
/// shifts it delays the sound by 25 ms on average.
pub struct PitchShifter {
    lines: Vec<Vec<f32>>,
    length: usize,
    window: f64,
    write: usize,
    /// Where the first head is in its window, 0..<1.
    phase: f64,
    ratio: f64,
}

impl PitchShifter {
    pub fn new(rate: f64, channels: usize) -> PitchShifter {
        let window = (0.05 * rate).round();
        let length = window as usize * 2 + 4;
        PitchShifter { lines: vec![vec![0.0; length]; channels.max(1)], length, window, write: 0, phase: 0.0, ratio: 1.0 }
    }

    pub fn set_semitones(&mut self, semitones: f64) { self.ratio = 2f64.powf(semitones / 12.0); }

    pub fn reset(&mut self) {
        self.lines.iter_mut().flatten().for_each(|s| *s = 0.0);
        self.write = 0;
        self.phase = 0.0;
    }

    fn read(line: &[f32], w: usize, delay: f64) -> f32 {
        let length = line.len();
        let mut at = w as f64 - delay;
        if at < 0.0 { at += length as f64; }
        let i0 = at as usize;
        let frac = (at - i0 as f64) as f32;
        let i1 = if i0 + 1 == length { 0 } else { i0 + 1 };
        line[i0] + (line[i1] - line[i0]) * frac
    }

    pub fn process(&mut self, x: &mut [f32], channels: usize) {
        let n = channels.min(self.lines.len());
        let step = (1.0 - self.ratio) / self.window;
        let bypass = (self.ratio - 1.0).abs() < 1e-4;
        let (mut w, mut p) = (self.write, self.phase);
        for frame in x.chunks_exact_mut(channels) {
            for c in 0..n { self.lines[c][w] = frame[c]; }
            if !bypass {
                let q = if p + 0.5 < 1.0 { p + 0.5 } else { p - 0.5 };
                let g1 = (1.0 - (2.0 * p - 1.0).abs()) as f32;
                let g2 = 1.0 - g1;
                for c in 0..n {
                    let line = &self.lines[c];
                    frame[c] = Self::read(line, w, p * self.window) * g1 + Self::read(line, w, q * self.window) * g2;
                }
                p += step;
                if p >= 1.0 { p -= 1.0 } else if p < 0.0 { p += 1.0 }
            }
            w = if w + 1 == self.length { 0 } else { w + 1 };
        }
        self.write = w;
        self.phase = p;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: f64 = 48_000.0;

    /// A sine of `frequency` Hz, `frames` long, on every one of `channels` channels.
    pub fn sine(frequency: f64, amplitude: f32, frames: usize, channels: usize) -> Vec<f32> {
        (0..frames)
            .flat_map(|i| std::iter::repeat_n(amplitude * (2.0 * PI * frequency * i as f64 / RATE).sin() as f32, channels))
            .collect()
    }

    pub fn peak(x: &[f32]) -> f32 { x.iter().fold(0.0, |m, s| m.max(s.abs())) }

    #[test]
    fn filters_pass_and_cut() {
        let lp = Coefficients::new(Shape::LowPass, 1000.0, Q, 0.0, RATE);
        assert!((lp.response(20.0, RATE) - 1.0).abs() < 0.01);
        assert!((lp.response(1000.0, RATE) - std::f64::consts::FRAC_1_SQRT_2).abs() < 0.01, "-3 dB at the corner");
        assert!(lp.response(8000.0, RATE) < 0.02);
        let hp = Coefficients::new(Shape::HighPass, 1000.0, Q, 0.0, RATE);
        assert!(hp.response(50.0, RATE) < 0.01 && (hp.response(15_000.0, RATE) - 1.0).abs() < 0.01);
        // A bell of +6 dB doubles its own frequency, leaves the rest.
        let peak = Coefficients::new(Shape::Peak, 1000.0, 1.0, 6.0, RATE);
        assert!((peak.response(1000.0, RATE) - 1.995).abs() < 0.01);
        assert!((peak.response(20.0, RATE) - 1.0).abs() < 0.01);
        // Shelves.
        let low = Coefficients::new(Shape::LowShelf, 120.0, Q, -12.0, RATE);
        assert!((low.response(10.0, RATE) - 0.251).abs() < 0.01 && (low.response(10_000.0, RATE) - 1.0).abs() < 0.01);
        let high = Coefficients::new(Shape::HighShelf, 8000.0, Q, 12.0, RATE);
        assert!((high.response(20.0, RATE) - 1.0).abs() < 0.01 && (high.response(20_000.0, RATE) - 3.98).abs() < 0.1);
        // 0 dB peak and shelves change nothing.
        for s in [Shape::Peak, Shape::LowShelf, Shape::HighShelf] {
            let c = Coefficients::new(s, 500.0, 1.0, 0.0, RATE);
            for f in [30.0, 500.0, 9000.0] { assert!((c.response(f, RATE) - 1.0).abs() < 1e-9); }
        }
        // Frequencies past Nyquist or below 10 Hz are kept in range, and stay stable.
        for f in [0.0, -5.0, 1e9] {
            let c = Coefficients::new(Shape::LowPass, f, 0.0, 0.0, RATE);
            assert!(c.b0.is_finite() && c.a1.is_finite() && c.a2.abs() < 1.0);
        }
    }

    #[test]
    fn biquad_runs_per_channel() {
        let mut b = Biquad::new(2);
        b.coefficients = Coefficients::new(Shape::LowPass, 200.0, Q, 0.0, RATE);
        let mut x = sine(8000.0, 1.0, 4800, 2);
        b.process(&mut x, 2);
        assert!(peak(&x[4800..]) < 0.01);
        // Identity coefficients leave the sound exactly as it is.
        let mut id = Biquad::new(2);
        let orig = sine(440.0, 0.5, 100, 2);
        let mut y = orig.clone();
        id.process(&mut y, 2);
        assert_eq!(y, orig);
    }

    #[test]
    fn compressor_squeezes_loud_sound_only() {
        let mut c = Compressor::new(RATE);
        c.set(-20.0, 4.0, 1.0, 100.0, 0.0);
        // A quiet tone well under the threshold (and the knee) is untouched.
        let mut quiet = sine(200.0, 0.01, 4800, 1);
        let orig = quiet.clone();
        c.process(&mut quiet, 1);
        assert!(quiet.iter().zip(&orig).all(|(a, b)| (a - b).abs() < 1e-6));
        // A full-scale tone (0 dB, 20 over) comes down to about -15 dB once settled.
        let mut loud = sine(200.0, 1.0, 48_000, 1);
        c.process(&mut loud, 1);
        let settled = peak(&loud[24_000..]);
        assert!((settled - decibels_to_gain(-15.0) as f32).abs() < 0.03, "{settled}");
        // Ratio 1 changes nothing; makeup adds gain.
        let mut c1 = Compressor::new(RATE);
        c1.set(-60.0, 1.0, 10.0, 150.0, 6.0);
        let mut x = vec![0.5f32; 10];
        c1.process(&mut x, 1);
        assert!((x[9] - 0.5 * 1.995).abs() < 0.01);
        c1.reset();
    }

    #[test]
    fn gate_silences_quiet_sound() {
        let mut g = NoiseGate::new(RATE);
        g.set(-40.0);
        let mut quiet = sine(200.0, 0.001, 9600, 1);
        g.process(&mut quiet, 1);
        assert!(peak(&quiet) < 1e-6);
        let mut loud = sine(200.0, 0.5, 9600, 1);
        g.process(&mut loud, 1);
        assert!(peak(&loud[4800..]) > 0.49);
        // At the lowest threshold even very quiet sound opens it; at 0 dB only full scale does.
        let mut open = NoiseGate::new(RATE);
        open.set(-90.0);
        let mut x = sine(200.0, 0.001, 9600, 1);
        open.process(&mut x, 1);
        assert!(peak(&x[4800..]) > 0.0009);
        let mut shut = NoiseGate::new(RATE);
        shut.set(0.0);
        let mut x = sine(200.0, 0.5, 9600, 1);
        shut.process(&mut x, 1);
        assert!(peak(&x) < 1e-6);
    }

    #[test]
    fn reverb_mix_ends() {
        let mut r = Reverb::new(RATE, 2);
        r.set_size(0.5);
        // Dry only: the sound is unchanged (the tail is still being built underneath).
        let orig = sine(300.0, 0.5, 2000, 2);
        let mut x = orig.clone();
        r.process(&mut x, 2, 0.0);
        assert_eq!(x, orig);
        // A click leaves a tail.
        r.reset();
        let mut click = vec![0.0f32; 2 * 20_000];
        click[0] = 1.0;
        click[1] = 1.0;
        r.process(&mut click, 2, 1.0);
        assert_eq!(click[0], 0.0, "all wet: the dry click is gone");
        assert!(peak(&click[2 * 5000..]) > 1e-4);
        assert!(click.iter().all(|s| s.is_finite()));
        // Largest room, long loud input: stays bounded.
        let mut big = Reverb::new(44_100.0, 1);
        big.set_size(1.0);
        let mut x = sine(100.0, 1.0, 44_100, 1);
        big.process(&mut x, 1, 1.0);
        assert!(peak(&x) < 10.0);
    }

    #[test]
    fn echo_repeats_after_its_time() {
        let mut d = Delay::new(RATE, 1);
        d.set_milliseconds(10.0); // 480 samples
        let mut x = vec![0.0f32; 2000];
        x[0] = 1.0;
        d.process(&mut x, 1, 0.5, 0.5);
        assert_eq!(x[0], 0.5);
        assert!((x[480] - 0.5).abs() < 1e-6);
        assert!((x[960] - 0.25).abs() < 1e-6, "feedback");
        // Mix 0: dry only.
        let mut d = Delay::new(RATE, 1);
        d.set_milliseconds(1.0);
        let mut x = vec![0.3f32; 100];
        d.process(&mut x, 1, 0.95, 0.0);
        assert!(x.iter().all(|&s| s == 0.3));
        // The longest time fits in the line.
        let mut d = Delay::new(RATE, 2);
        d.set_milliseconds(2000.0);
        let mut x = vec![0.1f32; 2 * 1000];
        d.process(&mut x, 2, 0.95, 1.0);
        assert!(x.iter().all(|s| s.is_finite()));
    }

    #[test]
    fn pitch_shift() {
        // No shift: the sound passes unchanged.
        let mut p = PitchShifter::new(RATE, 1);
        p.set_semitones(0.0);
        let orig = sine(440.0, 0.5, 1000, 1);
        let mut x = orig.clone();
        p.process(&mut x, 1);
        assert_eq!(x, orig);
        // An octave up doubles the frequency: count zero crossings once the heads are going.
        let crossings = |x: &[f32]| x.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
        for (st, factor) in [(12.0, 2.0), (-12.0, 0.5)] {
            let mut p = PitchShifter::new(RATE, 1);
            p.set_semitones(st);
            let mut x = sine(400.0, 0.5, 48_000, 1);
            p.process(&mut x, 1);
            let n = crossings(&x[9600..]) as f64 / (38_400.0 / RATE);
            assert!((n / 400.0 - factor).abs() < 0.1, "{st}: {n}");
        }
    }
}
