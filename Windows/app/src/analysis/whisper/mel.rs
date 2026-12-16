//! Whisper's front end: 30 seconds of 16 kHz sound as a log-mel spectrogram, as OpenAI's `log_mel_spectrogram`
//! (and Hugging Face's `WhisperFeatureExtractor`) make it: a 400-sample Hann window every 160 samples (centred,
//! the ends mirrored), the power of each of its 201 frequencies, the mel filters of librosa (Slaney's scale and
//! area), log10, at most 8 below the loudest, then (x + 4) / 4. `n_mels` rows of 3000 frames.

use rayon::prelude::*;

pub const SAMPLE_RATE: usize = 16_000;
pub const N_FFT: usize = 400;
pub const HOP: usize = 160;
/// One window: 30 seconds.
pub const CHUNK: usize = 30 * SAMPLE_RATE;
pub const FRAMES: usize = CHUNK / HOP;
const BINS: usize = N_FFT / 2 + 1;

/// Slaney's mel scale (librosa's default): straight below 1 kHz, logarithmic above.
fn hz_to_mel(f: f64) -> f64 {
    let (f_sp, min_log_hz) = (200.0 / 3.0, 1000.0);
    let min_log_mel = min_log_hz / f_sp;
    let logstep = 6.4f64.ln() / 27.0;
    if f >= min_log_hz { min_log_mel + (f / min_log_hz).ln() / logstep } else { f / f_sp }
}

fn mel_to_hz(m: f64) -> f64 {
    let (f_sp, min_log_hz) = (200.0 / 3.0, 1000.0);
    let min_log_mel = min_log_hz / f_sp;
    let logstep = 6.4f64.ln() / 27.0;
    if m >= min_log_mel { min_log_hz * (logstep * (m - min_log_mel)).exp() } else { f_sp * m }
}

/// librosa.filters.mel(sr=16000, n_fft=400, n_mels) with Slaney's normalisation: `n_mels` rows of 201 weights.
pub fn mel_filters(n_mels: usize) -> Vec<f32> {
    let fft_freqs: Vec<f64> = (0..BINS).map(|i| i as f64 * SAMPLE_RATE as f64 / N_FFT as f64).collect();
    let (lo, hi) = (hz_to_mel(0.0), hz_to_mel(SAMPLE_RATE as f64 / 2.0));
    let mel_f: Vec<f64> = (0..n_mels + 2).map(|i| mel_to_hz(lo + (hi - lo) * i as f64 / (n_mels + 1) as f64)).collect();
    let mut w = vec![0f32; n_mels * BINS];
    for i in 0..n_mels {
        let (d0, d1) = (mel_f[i + 1] - mel_f[i], mel_f[i + 2] - mel_f[i + 1]);
        let norm = 2.0 / (mel_f[i + 2] - mel_f[i]);
        for (k, &f) in fft_freqs.iter().enumerate() {
            let lower = (f - mel_f[i]) / d0;
            let upper = (mel_f[i + 2] - f) / d1;
            w[i * BINS + k] = (lower.min(upper).max(0.0) * norm) as f32;
        }
    }
    w
}

/// The log-mel spectrogram of up to 30 seconds of sound (shorter is padded with silence): `n_mels` × 3000, row by
/// row.
pub fn log_mel(samples: &[f32], n_mels: usize) -> Vec<f32> {
    let mut audio = samples[..samples.len().min(CHUNK)].to_vec();
    audio.resize(CHUNK, 0.0);
    // Centred frames: the ends mirrored by half a window (reflect, without repeating the edge sample).
    let pad = N_FFT / 2;
    let mut padded = Vec::with_capacity(CHUNK + 2 * pad);
    padded.extend((1..=pad).rev().map(|i| audio[i]));
    padded.extend_from_slice(&audio);
    padded.extend((1..=pad).map(|i| audio[CHUNK - 1 - i]));
    let window: Vec<f64> = (0..N_FFT).map(|n| 0.5 - 0.5 * (2.0 * std::f64::consts::PI * n as f64 / N_FFT as f64).cos()).collect();
    let (cos, sin): (Vec<f64>, Vec<f64>) = (0..BINS * N_FFT).map(|i| {
        let (k, n) = (i / N_FFT, i % N_FFT);
        let a = -2.0 * std::f64::consts::PI * ((k * n) % N_FFT) as f64 / N_FFT as f64;
        (a.cos(), a.sin())
    }).unzip();
    let filters = mel_filters(n_mels);
    // Each frame: its power spectrum, then the mel filters over it.
    let columns: Vec<Vec<f32>> = (0..FRAMES).into_par_iter().map(|t| {
        let frame: Vec<f64> = (0..N_FFT).map(|n| padded[t * HOP + n] as f64 * window[n]).collect();
        let power: Vec<f64> = (0..BINS).map(|k| {
            let (c, s) = (&cos[k * N_FFT..(k + 1) * N_FFT], &sin[k * N_FFT..(k + 1) * N_FFT]);
            let (mut re, mut im) = (0.0, 0.0);
            for n in 0..N_FFT { re += frame[n] * c[n]; im += frame[n] * s[n]; }
            re * re + im * im
        }).collect();
        (0..n_mels).map(|m| {
            let f = &filters[m * BINS..(m + 1) * BINS];
            let e: f64 = f.iter().zip(&power).map(|(w, p)| *w as f64 * p).sum();
            e.max(1e-10).log10() as f32
        }).collect()
    }).collect();
    let top = columns.iter().flatten().fold(f32::NEG_INFINITY, |a, &b| a.max(b));
    let mut out = vec![0f32; n_mels * FRAMES];
    for (t, col) in columns.iter().enumerate() {
        for (m, &v) in col.iter().enumerate() { out[m * FRAMES + t] = (v.max(top - 8.0) + 4.0) / 4.0; }
    }
    out
}

/// How loud a stretch of sound is (root mean square): a window quieter than about −60 dB is not listened to, so
/// the model isn't asked to find words in silence (where it makes some up).
pub fn loudness(samples: &[f32]) -> f32 {
    if samples.is_empty() { return 0.0; }
    (samples.iter().map(|v| v * v).sum::<f32>() / samples.len() as f32).sqrt()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_mel_scale_goes_both_ways_and_is_straight_below_a_kilohertz() {
        for f in [0.0, 300.0, 999.0, 1000.0, 4000.0, 8000.0] { assert!((mel_to_hz(hz_to_mel(f)) - f).abs() < 1e-6); }
        assert!((hz_to_mel(500.0) - 7.5).abs() < 1e-12);
        assert!((hz_to_mel(1000.0) - 15.0).abs() < 1e-12);
    }

    #[test]
    fn the_filters_are_triangles_in_order_with_slaney_area() {
        let f = mel_filters(128);
        assert_eq!(f.len(), 128 * BINS);
        // Each filter's peak is to the right of the last one's; its weights are never negative.
        let peaks: Vec<usize> = (0..128).map(|m| (0..BINS).max_by(|&a, &b| f[m * BINS + a].total_cmp(&f[m * BINS + b])).unwrap()).collect();
        assert!(peaks.windows(2).all(|p| p[0] <= p[1]));
        assert!(f.iter().all(|&w| w >= 0.0));
        // The first filter (0 Hz up to the second mel edge) has its peak at a low bin and some weight.
        assert!(peaks[0] <= 2 && f[peaks[0]] > 0.0);
        // 80 filters work too (the older Whisper models).
        assert_eq!(mel_filters(80).len(), 80 * BINS);
    }

    #[test]
    fn a_tone_shows_in_the_filter_of_its_pitch() {
        let tone: Vec<f32> = (0..SAMPLE_RATE * 2).map(|i| (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / SAMPLE_RATE as f32).sin() * 0.5).collect();
        let mel = log_mel(&tone, 128);
        assert_eq!(mel.len(), 128 * FRAMES);
        // Halfway through the tone: the loudest filter is the one around 1 kHz.
        let t = 100;
        let loudest = (0..128).max_by(|&a, &b| mel[a * FRAMES + t].total_cmp(&mel[b * FRAMES + t])).unwrap();
        let f = mel_filters(128);
        let k = 1000 * N_FFT / SAMPLE_RATE;
        let best = (0..128).max_by(|&a, &b| f[a * BINS + k].total_cmp(&f[b * BINS + k])).unwrap();
        assert!((loudest as i64 - best as i64).abs() <= 1, "loudest {loudest}, 1 kHz filter {best}");
        // After the tone, silence: the floor, 8 below the loudest, then (x + 4) / 4.
        let top = mel.iter().fold(f32::NEG_INFINITY, |a, &b| a.max(b));
        let silent = mel[loudest * FRAMES + 2000];
        assert!((silent - (top - 2.0)).abs() < 1e-5, "{silent} {top}");
    }

    #[test]
    fn silence_is_flat_and_quiet() {
        let mel = log_mel(&[], 80);
        assert!(mel.iter().all(|&v| (v - (-10.0f32 + 4.0) / 4.0).abs() < 1e-6));
        assert_eq!(loudness(&[0.0; 100]), 0.0);
        assert!((loudness(&[0.5, -0.5]) - 0.5).abs() < 1e-7);
    }
}
