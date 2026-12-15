//! Loudness as EBU R128 and ITU-R BS.1770-4 measure it, and the true-peak limiter for the end of an export: the
//! iPad's Core/Sources/EditorCore/LoudnessMeter.swift and TruePeakLimiter.swift, the same sums in the same order.

/// One second-order filter section, normalised so a0 = 1.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Section { pub b0: f64, pub b1: f64, pub b2: f64, pub a1: f64, pub a2: f64 }

impl Section {
    pub const IDENTITY: Section = Section { b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0 };

    /// How much it passes (linear) at a frequency.
    pub fn magnitude(&self, frequency: f64, rate: f64) -> f64 {
        let w = 2.0 * std::f64::consts::PI * frequency / rate;
        let nr = self.b0 + self.b1 * w.cos() + self.b2 * (2.0 * w).cos();
        let ni = -(self.b1 * w.sin() + self.b2 * (2.0 * w).sin());
        let dr = 1.0 + self.a1 * w.cos() + self.a2 * (2.0 * w).cos();
        let di = -(self.a1 * w.sin() + self.a2 * (2.0 * w).sin());
        ((nr * nr + ni * ni) / (dr * dr + di * di).max(f64::MIN_POSITIVE)).sqrt()
    }

    fn omega(frequency: f64, rate: f64) -> f64 { 2.0 * std::f64::consts::PI * frequency.max(1.0).min(rate * 0.49) / rate }

    /// A narrow cut at one frequency, `q` = frequency / bandwidth.
    pub fn notch(frequency: f64, q: f64, rate: f64) -> Section {
        let w = Self::omega(frequency, rate);
        let alpha = w.sin() / (2.0 * q.max(0.05));
        let a0 = 1.0 + alpha;
        Section { b0: 1.0 / a0, b1: -2.0 * w.cos() / a0, b2: 1.0 / a0, a1: -2.0 * w.cos() / a0, a2: (1.0 - alpha) / a0 }
    }

    /// 12 dB per octave high pass.
    pub fn high_pass(frequency: f64, q: f64, rate: f64) -> Section {
        let w = Self::omega(frequency, rate);
        let (c, alpha) = (w.cos(), w.sin() / (2.0 * q.max(0.05)));
        let a0 = 1.0 + alpha;
        Section { b0: (1.0 + c) / 2.0 / a0, b1: -(1.0 + c) / a0, b2: (1.0 + c) / 2.0 / a0, a1: -2.0 * c / a0, a2: (1.0 - alpha) / a0 }
    }

    /// High shelf, slope 1: `gain` dB above `frequency`.
    pub fn high_shelf(frequency: f64, gain: f64, rate: f64) -> Section {
        let w = Self::omega(frequency, rate);
        let (c, a) = (w.cos(), 10f64.powf(gain / 40.0));
        let s = 2.0 * a.sqrt() * w.sin() / 2.0 * 2f64.sqrt();
        let a0 = (a + 1.0) - (a - 1.0) * c + s;
        Section {
            b0: a * ((a + 1.0) + (a - 1.0) * c + s) / a0,
            b1: -2.0 * a * ((a - 1.0) + (a + 1.0) * c) / a0,
            b2: a * ((a + 1.0) + (a - 1.0) * c - s) / a0,
            a1: 2.0 * ((a - 1.0) - (a + 1.0) * c) / a0,
            a2: ((a + 1.0) - (a - 1.0) * c - s) / a0,
        }
    }
}

/// A section's memory for one channel (transposed direct form II).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Memory { pub z1: f64, pub z2: f64 }

impl Memory {
    #[inline(always)]
    pub fn run(&mut self, x: f64, s: &Section) -> f64 {
        let y = s.b0 * x + self.z1;
        self.z1 = s.b1 * x - s.a1 * y + self.z2;
        self.z2 = s.b2 * x - s.a2 * y;
        y
    }
}

// ---------------------------------------------------------------------------------------------------------------
// K-weighting and the loudness sums
// ---------------------------------------------------------------------------------------------------------------

/// BS.1770's K-weighting from the analogue designs behind it (as libebur128), so any sample rate works.
pub fn k_shelf(rate: f64) -> Section {
    let (f0, gain, q) = (1681.974450955533, 3.999843853973347, 0.7071752369554196);
    let k = (std::f64::consts::PI * f0 / rate).tan();
    let vh = 10f64.powf(gain / 20.0);
    let vb = vh.powf(0.4996667741545416);
    let a0 = 1.0 + k / q + k * k;
    Section {
        b0: (vh + vb * k / q + k * k) / a0, b1: 2.0 * (k * k - vh) / a0, b2: (vh - vb * k / q + k * k) / a0,
        a1: 2.0 * (k * k - 1.0) / a0, a2: (1.0 - k / q + k * k) / a0,
    }
}

pub fn k_high_pass(rate: f64) -> Section {
    let (f0, q) = (38.13547087602444, 0.5003270373238773);
    let k = (std::f64::consts::PI * f0 / rate).tan();
    let a0 = 1.0 + k / q + k * k;
    Section { b0: 1.0, b1: -2.0, b2: 1.0, a1: 2.0 * (k * k - 1.0) / a0, a2: (1.0 - k / q + k * k) / a0 }
}

/// The weight of each channel in the sum (BS.1770 table 3).
pub fn channel_weights(channels: usize) -> Vec<f64> {
    match channels {
        0 => vec![],
        4 => vec![1.0, 1.0, 1.41, 1.41],
        5 => vec![1.0, 1.0, 1.0, 1.41, 1.41],
        6 => vec![1.0, 1.0, 1.0, 0.0, 1.41, 1.41],
        n => vec![1.0; n],
    }
}

/// Loudness from a weighted mean square; −∞ for silence.
pub fn lufs(mean_square: f64) -> f64 { if mean_square > 0.0 { -0.691 + 10.0 * mean_square.log10() } else { f64::NEG_INFINITY } }

/// The mean square a loudness stands for.
pub fn mean_square(lufs: f64) -> f64 { if lufs.is_finite() { 10f64.powf((lufs + 0.691) / 10.0) } else { 0.0 } }

pub const ABSOLUTE_GATE: f64 = -70.0;
pub const RELATIVE_GATE: f64 = -10.0;
pub const RANGE_RELATIVE_GATE: f64 = -20.0;

/// Means of every run of `length` blocks, one per block from the first full one.
fn sliding(blocks: &[f64], length: usize) -> Vec<f64> {
    if blocks.len() < length { return vec![]; }
    let mut sum: f64 = blocks[..length].iter().sum();
    let mut out = Vec::with_capacity(blocks.len() - length + 1);
    out.push(sum / length as f64);
    for i in length..blocks.len() {
        sum += blocks[i] - blocks[i - length];
        out.push(sum.max(0.0) / length as f64);
    }
    out
}

fn mean(v: &[f64]) -> f64 { v.iter().sum::<f64>() / v.len().max(1) as f64 }

/// BS.1770-4 gated integrated loudness from 100 ms blocks of weighted mean squares. −∞ when nothing passes.
pub fn integrated(blocks: &[f64]) -> f64 {
    let windows = sliding(blocks, 4);
    let threshold = mean_square(ABSOLUTE_GATE);
    let loud: Vec<f64> = windows.into_iter().filter(|&w| w > threshold).collect();
    if loud.is_empty() { return f64::NEG_INFINITY; }
    let relative = mean_square(lufs(mean(&loud)) + RELATIVE_GATE);
    let kept: Vec<f64> = loud.into_iter().filter(|&w| w > relative).collect();
    if kept.is_empty() { f64::NEG_INFINITY } else { lufs(mean(&kept)) }
}

/// EBU Tech 3342 loudness range in LU; 0 when too short or silent.
pub fn loudness_range(blocks: &[f64]) -> f64 {
    let windows = sliding(blocks, 30);
    let threshold = mean_square(ABSOLUTE_GATE);
    let loud: Vec<f64> = windows.into_iter().filter(|&w| w > threshold).collect();
    if loud.is_empty() { return 0.0; }
    let relative = mean_square(lufs(mean(&loud)) + RANGE_RELATIVE_GATE);
    let mut kept: Vec<f64> = loud.into_iter().filter(|&w| w > relative).map(lufs).collect();
    kept.sort_by(f64::total_cmp);
    if kept.len() < 2 { return 0.0; }
    let percentile = |p: f64| kept[((kept.len() - 1) as f64 * p).round() as usize];
    percentile(0.95) - percentile(0.10)
}

// ---------------------------------------------------------------------------------------------------------------
// True peak
// ---------------------------------------------------------------------------------------------------------------

const PHASES: [[f64; 12]; 4] = [
    [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
     0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
    [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
     0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
    [-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
     0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
    [-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
     0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750],
];
const TAPS: usize = 12;

/// The 4× oversampling interpolator of BS.1770-4 annex 2. Each new sample gives four points between it and the one
/// before; the largest of them is the true peak there (about six samples late).
pub struct TruePeakDetector {
    channels: usize,
    /// The last 12 samples of each channel, twice over (a ring read without wrapping).
    history: Vec<f64>,
    position: usize,
}

impl TruePeakDetector {
    pub fn new(channels: usize) -> TruePeakDetector {
        let channels = channels.max(1);
        TruePeakDetector { channels, history: vec![0.0; channels * 2 * TAPS], position: 0 }
    }

    pub fn reset(&mut self) {
        self.history.iter_mut().for_each(|h| *h = 0.0);
        self.position = 0;
    }

    /// The next sample of a channel (call `advance` once all channels of a frame are in): the largest absolute
    /// value of the four interpolated points.
    #[inline(always)]
    pub fn push(&mut self, x: f32, c: usize) -> f64 {
        let base = c * 2 * TAPS;
        let v = x as f64;
        self.history[base + self.position] = v;
        self.history[base + self.position + TAPS] = v;
        let h = &self.history[base + self.position..base + self.position + TAPS];
        let mut peak = 0.0f64;
        for k in &PHASES {
            let mut sum = 0.0;
            for i in 0..TAPS { sum += k[i] * h[i]; }
            peak = peak.max(sum.abs());
        }
        peak
    }

    #[inline(always)]
    pub fn advance(&mut self) { self.position = if self.position == 0 { TAPS - 1 } else { self.position - 1 }; }

    pub fn channels(&self) -> usize { self.channels }
}

// ---------------------------------------------------------------------------------------------------------------
// The meter
// ---------------------------------------------------------------------------------------------------------------

/// What a measurement found. None for values silence leaves without a number.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LoudnessReport {
    /// Gated integrated loudness, LUFS.
    pub integrated: Option<f64>,
    /// Loudness range, LU.
    pub loudness_range: f64,
    /// dBTP.
    pub true_peak: Option<f64>,
    /// dBFS.
    pub sample_peak: Option<f64>,
    /// Loudest 400 ms and 3 s, LUFS.
    pub max_momentary: Option<f64>,
    pub max_short_term: Option<f64>,
    /// How long was measured.
    pub seconds: f64,
}

impl LoudnessReport {
    pub const SILENT: LoudnessReport = LoudnessReport {
        integrated: None, loudness_range: 0.0, true_peak: None, sample_peak: None, max_momentary: None,
        max_short_term: None, seconds: 0.0,
    };

    /// The gain in dB that brings it to the target; None for silence.
    pub fn gain_to(&self, target: LoudnessTarget) -> Option<f64> {
        let m = self.integrated?;
        let t = target.lufs();
        (m.is_finite() && t.is_finite()).then_some(t - m)
    }
}

/// Where loudness is aimed.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum LoudnessTarget {
    /// −14 LUFS: YouTube, Spotify, most streaming.
    Streaming,
    /// −16 LUFS: podcasts, Apple.
    Podcast,
    /// −23 LUFS: EBU R128 broadcast.
    Broadcast,
    /// Any loudness, LUFS (kept within −40…−5).
    Custom(f64),
}

impl LoudnessTarget {
    pub const PRESETS: [LoudnessTarget; 3] = [LoudnessTarget::Streaming, LoudnessTarget::Podcast, LoudnessTarget::Broadcast];
    /// The true peak a normalised export never goes over, dBTP.
    pub const TRUE_PEAK_CEILING: f64 = -1.0;

    pub fn lufs(self) -> f64 {
        match self {
            LoudnessTarget::Streaming => -14.0,
            LoudnessTarget::Podcast => -16.0,
            LoudnessTarget::Broadcast => -23.0,
            LoudnessTarget::Custom(v) => if v.is_finite() { v.clamp(-40.0, -5.0) } else { -14.0 },
        }
    }

    pub fn title(self) -> String {
        match self {
            LoudnessTarget::Streaming => "YouTube / Spotify (−14 LUFS)".into(),
            LoudnessTarget::Podcast => "Podcast / Apple (−16 LUFS)".into(),
            LoudnessTarget::Broadcast => "Broadcast EBU R128 (−23 LUFS)".into(),
            LoudnessTarget::Custom(_) => format!("Custom ({} LUFS)", self.lufs().round() as i64),
        }
    }

    /// As the iPad saves it (`"streaming"`, `"podcast"`, `"broadcast"`, `{"custom": {"_0": -18}}`).
    pub fn from_json(v: &serde_json::Value) -> Option<LoudnessTarget> {
        if let Some(name) = v.as_str() {
            return match name {
                "streaming" => Some(LoudnessTarget::Streaming),
                "podcast" => Some(LoudnessTarget::Podcast),
                "broadcast" => Some(LoudnessTarget::Broadcast),
                _ => None,
            };
        }
        let c = v.get("custom")?;
        c.get("_0").and_then(|x| x.as_f64()).or_else(|| c.as_f64()).map(LoudnessTarget::Custom)
    }
}

/// Measures loudness as sound goes through it: feed it the mixed sound in order, read the values any time. With
/// `keeps_history` it keeps one number per 100 ms for the integrated loudness and range (about 300 kB an hour);
/// without, `process` never allocates (for a sound thread).
pub struct LoudnessMeter {
    pub rate: f64,
    pub channels: usize,
    keeps_history: bool,
    measures_true_peak: bool,
    block_length: usize,
    weights: Vec<f64>,
    shelf: Section,
    high_pass: Section,
    shelf_memory: Vec<Memory>,
    high_pass_memory: Vec<Memory>,
    sums: Vec<f64>,
    in_block: usize,
    recent: [f64; 30],
    recent_count: usize,
    recent_next: usize,
    blocks: Vec<f64>,
    detector: TruePeakDetector,
    true_peak_linear: f64,
    sample_peak_linear: f64,
    max_momentary: f64,
    max_short_term: f64,
    frames: u64,
}

impl LoudnessMeter {
    pub fn new(rate: f64, channels: usize, keeps_history: bool, true_peak: bool) -> LoudnessMeter {
        let channels = channels.max(1);
        let rate = if rate > 0.0 { rate } else { 48_000.0 };
        LoudnessMeter {
            rate, channels, keeps_history, measures_true_peak: true_peak,
            block_length: ((rate / 10.0).round() as usize).max(1),
            weights: channel_weights(channels),
            shelf: k_shelf(rate),
            high_pass: k_high_pass(rate),
            shelf_memory: vec![Memory::default(); channels],
            high_pass_memory: vec![Memory::default(); channels],
            sums: vec![0.0; channels],
            in_block: 0,
            recent: [0.0; 30],
            recent_count: 0,
            recent_next: 0,
            blocks: if keeps_history { Vec::with_capacity(36_000) } else { vec![] },
            detector: TruePeakDetector::new(channels),
            true_peak_linear: 0.0,
            sample_peak_linear: 0.0,
            max_momentary: f64::NEG_INFINITY,
            max_short_term: f64::NEG_INFINITY,
            frames: 0,
        }
    }

    pub fn reset(&mut self) {
        let keep = self.keeps_history;
        let mut blocks = std::mem::take(&mut self.blocks);
        blocks.clear();
        *self = LoudnessMeter::new(self.rate, self.channels, keep, self.measures_true_peak);
        if keep { self.blocks = blocks; }
    }

    /// Interleaved frames with `channels` channels.
    pub fn process(&mut self, interleaved: &[f32]) {
        let ch = self.channels;
        for frame in interleaved.chunks_exact(ch) {
            for (c, &x) in frame.iter().enumerate() {
                let v = x as f64;
                let y = self.high_pass_memory[c].run(self.shelf_memory[c].run(v, &self.shelf), &self.high_pass);
                self.sums[c] += y * y;
                self.sample_peak_linear = self.sample_peak_linear.max(v.abs());
                if self.measures_true_peak {
                    self.true_peak_linear = self.true_peak_linear.max(self.detector.push(x, c));
                }
            }
            self.end_frame();
        }
    }

    fn end_frame(&mut self) {
        if self.measures_true_peak { self.detector.advance(); }
        self.frames += 1;
        self.in_block += 1;
        if self.in_block != self.block_length { return; }
        let mut z = 0.0;
        for c in 0..self.channels {
            z += self.weights[c] * self.sums[c] / self.block_length as f64;
            self.sums[c] = 0.0;
        }
        self.in_block = 0;
        self.recent[self.recent_next] = z;
        self.recent_next = (self.recent_next + 1) % self.recent.len();
        self.recent_count = (self.recent_count + 1).min(self.recent.len());
        if self.keeps_history { self.blocks.push(z); }
        // The windows count only once they are full.
        if self.recent_count >= 4 { self.max_momentary = self.max_momentary.max(self.momentary()); }
        if self.recent_count >= 30 { self.max_short_term = self.max_short_term.max(self.short_term()); }
    }

    fn mean_of_last(&self, n: usize) -> f64 {
        let len = self.recent.len();
        (1..=n).map(|i| self.recent[(self.recent_next + 2 * len - i) % len]).sum::<f64>() / n as f64
    }

    /// LUFS over the last 400 ms (the time before the start counts as silence).
    pub fn momentary(&self) -> f64 { lufs(self.mean_of_last(4)) }
    /// The weighted mean square of the last 400 ms (to add meters as power).
    pub fn momentary_power(&self) -> f64 { self.mean_of_last(4) }
    /// LUFS over the last 3 s.
    pub fn short_term(&self) -> f64 { lufs(self.mean_of_last(30)) }
    /// dBTP, −∞ for silence (the sample peak when the true peak isn't measured).
    pub fn true_peak(&self) -> f64 {
        let p = self.true_peak_linear.max(self.sample_peak_linear);
        if p > 0.0 { 20.0 * p.log10() } else { f64::NEG_INFINITY }
    }
    pub fn sample_peak(&self) -> f64 {
        if self.sample_peak_linear > 0.0 { 20.0 * self.sample_peak_linear.log10() } else { f64::NEG_INFINITY }
    }
    /// Gated integrated loudness (needs `keeps_history`).
    pub fn integrated(&self) -> f64 { integrated(&self.blocks) }
    pub fn loudness_range(&self) -> f64 { loudness_range(&self.blocks) }
    pub fn frames(&self) -> u64 { self.frames }

    pub fn report(&self) -> LoudnessReport {
        let v = |x: f64| x.is_finite().then_some(x);
        LoudnessReport {
            integrated: v(self.integrated()),
            loudness_range: self.loudness_range(),
            true_peak: v(self.true_peak()),
            sample_peak: v(self.sample_peak()),
            max_momentary: v(self.max_momentary),
            max_short_term: v(self.max_short_term),
            seconds: self.frames as f64 / self.rate,
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// True-peak limiter
// ---------------------------------------------------------------------------------------------------------------

/// A look-ahead limiter that keeps the true peak under a ceiling, for the end of an export. The sound comes out
/// `latency` frames late; `flush` gives the last of it. Every frame's needed gain goes through a sliding minimum a
/// little longer than the look-ahead, a smooth release and a moving average as long as the look-ahead, so the gain
/// is already down when a peak comes out; samples are also hard-limited to the ceiling as a last guard.
pub struct TruePeakLimiter {
    pub channels: usize,
    /// The ceiling, linear.
    pub ceiling: f64,
    /// Frames the sound comes out late.
    pub latency: usize,
    lookahead: usize,
    window: usize,
    release: f64,
    detector: TruePeakDetector,
    delay: Vec<f32>,
    delay_position: usize,
    min_frames: Vec<i64>,
    min_gains: Vec<f64>,
    min_front: usize,
    min_count: usize,
    average: Vec<f64>,
    average_position: usize,
    average_sum: f64,
    envelope: f64,
    frame: i64,
    /// The smallest gain used so far, linear.
    pub deepest_gain: f64,
}

impl TruePeakLimiter {
    /// `ceiling` dBTP (−1 usually); look-ahead 5 ms, release 0.1 s, as the iPad's.
    pub fn new(rate: f64, channels: usize, ceiling: f64) -> TruePeakLimiter {
        TruePeakLimiter::with_timing(rate, channels, ceiling, 0.005, 0.1)
    }

    pub fn with_timing(rate: f64, channels: usize, ceiling: f64, lookahead: f64, release: f64) -> TruePeakLimiter {
        let channels = channels.max(1);
        let ahead = ((lookahead * rate) as usize).max(1);
        let window = ahead + 8;
        let latency = ahead + 6;
        TruePeakLimiter {
            channels,
            // A tenth of a dB below what was asked: the interpolated peaks between gain steps are estimates.
            ceiling: 10f64.powf((ceiling - 0.1) / 20.0),
            latency,
            lookahead: ahead,
            window,
            release: (-1.0 / (release * rate).max(1.0)).exp(),
            detector: TruePeakDetector::new(channels),
            delay: vec![0.0; latency * channels],
            delay_position: 0,
            min_frames: vec![0; window + 1],
            min_gains: vec![1.0; window + 1],
            min_front: 0,
            min_count: 0,
            average: vec![1.0; ahead],
            average_position: 0,
            average_sum: ahead as f64,
            envelope: 1.0,
            frame: 0,
            deepest_gain: 1.0,
        }
    }

    /// Processes interleaved frames in place, after multiplying them by `gain`. The output is the input of
    /// `latency` frames before (silence at first).
    pub fn process(&mut self, x: &mut [f32], gain: f32) {
        let ch = self.channels;
        for frame in x.chunks_exact_mut(ch) { self.step(frame, gain); }
    }

    /// The last `latency` frames still inside, interleaved (call once at the end).
    pub fn flush(&mut self) -> Vec<f32> {
        let mut out = vec![0.0; self.latency * self.channels];
        self.process(&mut out, 1.0);
        out
    }

    /// For tests and small jobs: the processed sound with the delay taken out (same length).
    pub fn process_whole(&mut self, x: &[f32], gain: f32) -> Vec<f32> {
        let mut data = x.to_vec();
        self.process(&mut data, gain);
        data.extend(self.flush());
        data.split_off(self.latency * self.channels)
    }

    fn step(&mut self, x: &mut [f32], gain: f32) {
        let mut peak = 0.0f64;
        for (c, s) in x.iter_mut().enumerate() {
            let v = *s * gain;
            *s = v;
            peak = peak.max(self.detector.push(v, c)).max((v as f64).abs());
        }
        self.detector.advance();
        let needed = if peak > self.ceiling { self.ceiling / peak } else { 1.0 };

        // Sliding minimum over the last `window` frames.
        let size = self.window + 1;
        while self.min_count > 0 && self.min_gains[(self.min_front + self.min_count - 1) % size] >= needed {
            self.min_count -= 1;
        }
        let back = (self.min_front + self.min_count) % size;
        self.min_frames[back] = self.frame;
        self.min_gains[back] = needed;
        self.min_count += 1;
        while self.min_frames[self.min_front] <= self.frame - self.window as i64 {
            self.min_front = (self.min_front + 1) % size;
            self.min_count -= 1;
        }
        let held = self.min_gains[self.min_front];

        // Down at once, back up slowly.
        self.envelope = if held < self.envelope { held } else { held + (self.envelope - held) * self.release };
        self.average_sum += self.envelope - self.average[self.average_position];
        self.average[self.average_position] = self.envelope;
        self.average_position = (self.average_position + 1) % self.lookahead;
        let g = (self.average_sum / self.lookahead as f64).min(1.0);
        self.deepest_gain = self.deepest_gain.min(g);
        self.frame += 1;

        // Out goes the frame from `latency` ago, at the gain worked out for it.
        let ch = self.channels;
        let slot = &mut self.delay[self.delay_position * ch..(self.delay_position + 1) * ch];
        let limit = self.ceiling as f32;
        for c in 0..ch {
            let out = slot[c] * g as f32;
            slot[c] = x[c];
            x[c] = out.clamp(-limit, limit);
        }
        self.delay_position = (self.delay_position + 1) % self.latency;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::PI;

    fn sine(frequency: f64, amplitude: f64, seconds: f64, rate: f64, channels: usize) -> Vec<f32> {
        let n = (seconds * rate) as usize;
        (0..n).flat_map(|i| std::iter::repeat_n((amplitude * (2.0 * PI * frequency * i as f64 / rate).sin()) as f32, channels)).collect()
    }

    fn db(x: f64) -> f64 { 10f64.powf(x / 20.0) }

    #[test]
    fn k_weighting_matches_the_standard_at_48k() {
        // BS.1770's published coefficients at 48 kHz.
        let s = k_shelf(48_000.0);
        assert!((s.b0 - 1.53512485958697).abs() < 1e-9 && (s.a1 + 1.69065929318241).abs() < 1e-9);
        assert!((s.a2 - 0.73248077421585).abs() < 1e-9);
        let h = k_high_pass(48_000.0);
        assert!((h.a1 + 1.99004745483398).abs() < 1e-9 && (h.a2 - 0.99007225036621).abs() < 1e-9);
        assert_eq!(channel_weights(6), vec![1.0, 1.0, 1.0, 0.0, 1.41, 1.41]);
    }

    /// EBU Tech 3341 case 1 and 2: a 1 kHz stereo sine at −23 / −33 dBFS reads −23 / −33 LUFS.
    #[test]
    fn tech_3341_steady_tones() {
        for (level, expected) in [(-23.0, -23.0), (-33.0, -33.0)] {
            let mut m = LoudnessMeter::new(48_000.0, 2, true, true);
            m.process(&sine(1000.0, db(level), 20.0, 48_000.0, 2));
            let r = m.report();
            assert!((r.integrated.unwrap() - expected).abs() < 0.1, "{:?}", r.integrated);
            assert!((m.momentary() - expected).abs() < 0.1);
            assert!((m.short_term() - expected).abs() < 0.1);
            assert!((r.true_peak.unwrap() - level).abs() < 0.2);
            assert!(r.loudness_range < 0.1);
        }
        // Another sample rate measures the same.
        let mut m = LoudnessMeter::new(44_100.0, 2, true, false);
        m.process(&sine(1000.0, db(-23.0), 10.0, 44_100.0, 2));
        assert!((m.integrated() + 23.0).abs() < 0.1);
    }

    /// Tech 3341 case 3-ish: the relative gate leaves out the quiet part (−36 then −23 then −36 dBFS).
    #[test]
    fn gating_and_range() {
        let mut x = sine(1000.0, db(-36.0), 10.0, 48_000.0, 2);
        x.extend(sine(1000.0, db(-23.0), 60.0, 48_000.0, 2));
        x.extend(sine(1000.0, db(-36.0), 10.0, 48_000.0, 2));
        let mut m = LoudnessMeter::new(48_000.0, 2, true, false);
        m.process(&x);
        assert!((m.integrated() + 23.0).abs() < 0.1, "{}", m.integrated());
        // Tech 3342 case 1: −20 then −30 dBFS, 20 s each: range 10 LU.
        let mut y = sine(1000.0, db(-20.0), 20.0, 48_000.0, 2);
        y.extend(sine(1000.0, db(-30.0), 20.0, 48_000.0, 2));
        let mut m = LoudnessMeter::new(48_000.0, 2, true, false);
        m.process(&y);
        assert!((m.loudness_range() - 10.0).abs() < 0.2, "{}", m.loudness_range());
        // Silence: nothing.
        let mut s = LoudnessMeter::new(48_000.0, 2, true, true);
        s.process(&vec![0.0; 48_000 * 2]);
        let r = s.report();
        assert_eq!((r.integrated, r.true_peak, r.max_momentary), (None, None, None));
        assert_eq!(r.loudness_range, 0.0);
        assert!((r.seconds - 1.0).abs() < 1e-9);
        assert_eq!(r.gain_to(LoudnessTarget::Streaming), None);
        assert!(integrated(&[]).is_infinite());
    }

    #[test]
    fn true_peak_sees_between_samples() {
        // A sine at a quarter of the rate, sampled 45° off its peaks: samples reach 0.707 of it, the true peak 1.
        let x: Vec<f32> = (0..4800).map(|i| (0.5 * (PI / 2.0 * i as f64 + PI / 4.0).sin()) as f32).collect();
        let mut m = LoudnessMeter::new(48_000.0, 1, false, true);
        m.process(&x);
        assert!((m.sample_peak() - 20.0 * (0.5f64 * std::f64::consts::FRAC_1_SQRT_2).log10()).abs() < 0.05);
        assert!((m.true_peak() - 20.0 * 0.5f64.log10()).abs() < 0.3, "{}", m.true_peak());
    }

    #[test]
    fn targets() {
        assert_eq!(LoudnessTarget::Custom(-100.0).lufs(), -40.0);
        assert_eq!(LoudnessTarget::Custom(f64::NAN).lufs(), -14.0);
        assert_eq!(LoudnessTarget::Podcast.lufs(), -16.0);
        let r = LoudnessReport { integrated: Some(-20.0), ..LoudnessReport::SILENT };
        assert_eq!(r.gain_to(LoudnessTarget::Streaming), Some(6.0));
        assert_eq!(LoudnessTarget::from_json(&serde_json::json!("broadcast")), Some(LoudnessTarget::Broadcast));
        assert_eq!(LoudnessTarget::from_json(&serde_json::json!({"custom": {"_0": -18.0}})), Some(LoudnessTarget::Custom(-18.0)));
        assert!(LoudnessTarget::Custom(-18.4).title().contains("-18"));
    }

    #[test]
    fn limiter_keeps_true_peaks_under_the_ceiling() {
        let rate = 48_000.0;
        let mut l = TruePeakLimiter::new(rate, 2, -1.0);
        let loud = sine(997.0, 1.0, 1.0, rate, 2);
        let out = l.process_whole(&loud, 2.0);
        assert_eq!(out.len(), loud.len());
        let mut m = LoudnessMeter::new(rate, 2, false, true);
        m.process(&out);
        assert!(m.true_peak() <= -1.0 + 0.05, "{}", m.true_peak());
        assert!(l.deepest_gain < 0.5);
        // Quiet sound passes unchanged, only late by `latency` (taken out by process_whole).
        let mut q = TruePeakLimiter::new(rate, 1, -1.0);
        let quiet = sine(440.0, 0.1, 0.1, rate, 1);
        let out = q.process_whole(&quiet, 1.0);
        assert!(out.iter().zip(&quiet).all(|(a, b)| (a - b).abs() < 1e-7));
        assert_eq!(q.deepest_gain, 1.0);
    }
}
