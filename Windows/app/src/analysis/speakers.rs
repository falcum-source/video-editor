//! Who says each word (diarisation), offline: the words are grouped into stretches of speech, each stretch's voice
//! is turned into a "voice print" (an embedding) by a small speaker model, and the prints are grouped by how alike
//! they are. Each group is a speaker, numbered in the order they first speak, so the first voice heard is speaker 0.
//!
//! The model is WeSpeaker's ResNet34 r-vector (voxceleb_resnet34_LM.onnx, 26 MB): code Apache 2.0 (WeNet), weights
//! CC BY 4.0, trained on VoxCeleb2 (CC BY 4.0). It hears 80 log mel filter banks computed as Kaldi computes them
//! (`fbank`), and is run on ONNX Runtime like Whisper. Without the model every word stays with no speaker (one
//! speaker).

use super::captions::TranscribedWord;
#[cfg(windows)]
use super::job::AnalysisError;
use super::job::{AnalysisResult, Cancel};
use editor_core::Time;
use std::path::PathBuf;

pub const FOLDER: &str = "speakers";
pub const MODEL: &str = "voxceleb_resnet34_LM.onnx";
pub const RATE: usize = 16_000;
pub const BANKS: usize = 80;

/// How alike two groups of voice prints must be on average (cosine, −1…1) to be one speaker. Checked on
/// LibriSpeech (8 speakers, 1.2 s and 3 s stretches): 0.3 kept every group to one speaker and found 8 or 9 groups.
pub const SAME_SPEAKER: f32 = 0.3;

// MARK: Filter banks (Kaldi's fbank, as WeSpeaker computes them)

const FRAME: usize = 400;
const SHIFT: usize = 160;
const FFT: usize = 512;

/// An in-place radix-2 FFT of `re` + i`im` (length a power of two).
fn fft(re: &mut [f64], im: &mut [f64]) {
    let n = re.len();
    let mut j = 0;
    for i in 1..n {
        let mut bit = n >> 1;
        while j & bit != 0 { j ^= bit; bit >>= 1; }
        j |= bit;
        if i < j { re.swap(i, j); im.swap(i, j); }
    }
    let mut len = 2;
    while len <= n {
        let a = -2.0 * std::f64::consts::PI / len as f64;
        for start in (0..n).step_by(len) {
            for k in 0..len / 2 {
                let (c, s) = ((a * k as f64).cos(), (a * k as f64).sin());
                let (u, v) = (start + k, start + k + len / 2);
                let (tr, ti) = (re[v] * c - im[v] * s, re[v] * s + im[v] * c);
                re[v] = re[u] - tr;
                im[v] = im[u] - ti;
                re[u] += tr;
                im[u] += ti;
            }
        }
        len <<= 1;
    }
}

fn mel(f: f64) -> f64 { 1127.0 * (1.0 + f / 700.0).ln() }

/// Kaldi's triangular filters (in the mel scale, from 20 Hz to half the rate) over the FFT's first 256 bins.
fn banks() -> Vec<[f64; FFT / 2]> {
    let (lo, hi) = (mel(20.0), mel(RATE as f64 / 2.0));
    let step = (hi - lo) / (BANKS + 1) as f64;
    (0..BANKS).map(|b| {
        let (left, centre, right) = (lo + b as f64 * step, lo + (b + 1) as f64 * step, lo + (b + 2) as f64 * step);
        let mut w = [0.0; FFT / 2];
        for (i, x) in w.iter_mut().enumerate() {
            let m = mel(i as f64 * RATE as f64 / FFT as f64);
            if m > left && m < right { *x = if m <= centre { (m - left) / (centre - left) } else { (right - m) / (right - centre) }; }
        }
        w
    }).collect()
}

/// 80 log filter banks every 10 ms of `samples` (16 kHz, −1…1), the mean of each bank taken away (as WeSpeaker
/// does before its model). Kaldi's settings: 25 ms frames, no dither, DC removed, pre-emphasis 0.97, Povey window.
pub fn fbank(samples: &[f32]) -> Vec<[f32; BANKS]> {
    if samples.len() < FRAME { return vec![]; }
    let frames = 1 + (samples.len() - FRAME) / SHIFT;
    let window: Vec<f64> = (0..FRAME).map(|i| (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / (FRAME - 1) as f64).cos()).powf(0.85)).collect();
    let filters = banks();
    let mut out: Vec<[f32; BANKS]> = Vec::with_capacity(frames);
    let (mut re, mut im) = (vec![0.0; FFT], vec![0.0; FFT]);
    for f in 0..frames {
        // WeSpeaker scales the sound to 16-bit numbers first.
        let frame: Vec<f64> = samples[f * SHIFT..f * SHIFT + FRAME].iter().map(|&v| v as f64 * 32768.0).collect();
        let mean = frame.iter().sum::<f64>() / FRAME as f64;
        re.iter_mut().for_each(|v| *v = 0.0);
        im.iter_mut().for_each(|v| *v = 0.0);
        for i in (0..FRAME).rev() {
            let prev = if i == 0 { frame[0] - mean } else { frame[i - 1] - mean };
            re[i] = ((frame[i] - mean) - 0.97 * prev) * window[i];
        }
        fft(&mut re, &mut im);
        let power: Vec<f64> = (0..FFT / 2).map(|k| re[k] * re[k] + im[k] * im[k]).collect();
        let mut row = [0f32; BANKS];
        for (b, w) in filters.iter().enumerate() {
            let e: f64 = w.iter().zip(&power).map(|(a, p)| a * p).sum();
            row[b] = e.max(f32::EPSILON as f64).ln() as f32;
        }
        out.push(row);
    }
    let mut mean = [0f32; BANKS];
    for row in &out { for (m, v) in mean.iter_mut().zip(row) { *m += v / frames as f32; } }
    for row in &mut out { for (v, m) in row.iter_mut().zip(&mean) { *v -= m; } }
    out
}

// MARK: Stretches of speech

/// A stretch of speech by one voice (as far as the words' timing tells): its words (indices) and time.
#[derive(Clone, Debug, PartialEq)]
pub struct Stretch { pub words: std::ops::Range<usize>, pub start: Time, pub end: Time }

/// The words cut into stretches: a pause of `pause` or more, or a stretch longer than `longest`, starts a new one.
pub fn stretches(words: &[TranscribedWord], pause: Time, longest: Time) -> Vec<Stretch> {
    let mut out: Vec<Stretch> = vec![];
    for (i, w) in words.iter().enumerate() {
        match out.last_mut() {
            Some(s) if w.start - s.end < pause && w.end() - s.start <= longest => { s.words.end = i + 1; s.end = s.end.max(w.end()); }
            _ => out.push(Stretch { words: i..i + 1, start: w.start, end: w.end() }),
        }
    }
    out
}

/// The time heard for a stretch's voice print: at least `shortest`, grown evenly round it.
pub fn heard_range(s: &Stretch, shortest: Time) -> (Time, Time) {
    let length = s.end - s.start;
    if length >= shortest { return (s.start, s.end); }
    let grow = Time((shortest - length).0 / 2);
    ((s.start - grow).max(Time::ZERO), s.end + grow)
}

// MARK: Grouping voices

fn normalised(v: &[f32]) -> Vec<f32> {
    let n = v.iter().map(|x| x * x).sum::<f32>().sqrt().max(1e-9);
    v.iter().map(|x| x / n).collect()
}

fn cosine(a: &[f32], b: &[f32]) -> f32 { a.iter().zip(b).map(|(x, y)| x * y).sum() }

/// Groups voice prints: the two most alike groups (average of their members' likeness) are joined until no two are
/// at least `same` alike. Groups are numbered by their first member, so the first print is in group 0.
pub fn group(prints: &[Vec<f32>], same: f32) -> Vec<usize> {
    let unit: Vec<Vec<f32>> = prints.iter().map(|p| normalised(p)).collect();
    let n = unit.len();
    let like: Vec<Vec<f32>> = (0..n).map(|i| (0..n).map(|j| cosine(&unit[i], &unit[j])).collect()).collect();
    let mut groups: Vec<Vec<usize>> = (0..n).map(|i| vec![i]).collect();
    loop {
        let mut best = (f32::NEG_INFINITY, 0, 0);
        for a in 0..groups.len() {
            for b in a + 1..groups.len() {
                let mut sum = 0.0;
                for &i in &groups[a] { for &j in &groups[b] { sum += like[i][j]; } }
                let avg = sum / (groups[a].len() * groups[b].len()) as f32;
                if avg > best.0 { best = (avg, a, b); }
            }
        }
        if best.0 < same || groups.len() < 2 { break; }
        let joined = groups.remove(best.2);
        groups[best.1].extend(joined);
    }
    groups.sort_by_key(|g| g.iter().copied().min());
    let mut out = vec![0; n];
    for (k, g) in groups.iter().enumerate() { for &i in g { out[i] = k; } }
    out
}

// MARK: The model

/// What turns filter banks into a voice print. ONNX Runtime on Windows; tests give their own.
pub trait Embedder: Send {
    fn embed(&mut self, banks: &[[f32; BANKS]]) -> AnalysisResult<Vec<f32>>;
}

/// The speaker model's file and ONNX Runtime, when both are there.
pub fn find() -> Option<(PathBuf, PathBuf)> {
    let runtime = super::subject_masks::find_models().map(|m| m.runtime).or_else(|| {
        let name = if cfg!(windows) { "onnxruntime.dll" } else { "libonnxruntime.so" };
        super::subject_masks::model_folders().into_iter().map(|d| d.join(name)).find(|p| p.is_file())
    })?;
    super::subject_masks::model_folders().into_iter().map(|d| d.join(FOLDER).join(MODEL)).find(|p| p.is_file()).map(|m| (runtime, m))
}

#[cfg(windows)]
pub struct OnnxEmbedder { session: cutout::ort::session::Session }

#[cfg(windows)]
impl OnnxEmbedder {
    pub fn load(runtime: &std::path::Path, model: &std::path::Path) -> AnalysisResult<OnnxEmbedder> {
        let failed = |e: String| AnalysisError::Failed(format!("Speaker model: {e}"));
        let rt = cutout::runtime::Runtime::load(runtime).map_err(|e| failed(e.to_string()))?;
        let session = rt.open(model, "the speaker model").map_err(|e| failed(e.to_string()))?;
        Ok(OnnxEmbedder { session })
    }
}

#[cfg(windows)]
impl Embedder for OnnxEmbedder {
    fn embed(&mut self, banks: &[[f32; BANKS]]) -> AnalysisResult<Vec<f32>> {
        use cutout::ort::value::Tensor;
        let failed = |e: String| AnalysisError::Failed(format!("Speaker model: {e}"));
        let flat: Vec<f32> = banks.iter().flatten().copied().collect();
        let input = Tensor::from_array((vec![1usize, banks.len(), BANKS], flat)).map_err(|e| failed(e.to_string()))?;
        let name = self.session.inputs().first().map(|i| i.name().to_string()).unwrap_or_else(|| "feats".into());
        let out = self.session.run(vec![(name, input.into_dyn())]).map_err(|e| failed(e.to_string()))?;
        let first = out.keys().next().map(|k| k.to_string()).ok_or_else(|| failed("no output".into()))?;
        let (_, data) = out[first.as_str()].try_extract_tensor::<f32>().map_err(|e| failed(e.to_string()))?;
        Ok(data.to_vec())
    }
}

/// This PC's speaker model, when it is downloaded.
pub fn platform_embedder() -> Option<Box<dyn Embedder>> {
    #[cfg(windows)]
    {
        let (runtime, model) = find()?;
        OnnxEmbedder::load(&runtime, &model).ok().map(|e| Box::new(e) as Box<dyn Embedder>)
    }
    #[cfg(not(windows))]
    { None }
}

// MARK: All together

/// Sets each word's speaker. `sound(from, to)` gives the timeline's sound (16 kHz, −1…1) between two times. Words
/// keep no speaker when nothing could be heard.
pub fn label(words: &mut [TranscribedWord], embedder: &mut dyn Embedder, sound: &mut dyn FnMut(Time, Time) -> AnalysisResult<Vec<f32>>,
             cancel: &Cancel) -> AnalysisResult<()> {
    let parts = stretches(words, Time::seconds(0.35), Time::seconds(4.0));
    let mut prints = vec![];
    let mut printed = vec![];
    for (i, s) in parts.iter().enumerate() {
        cancel.check()?;
        let (a, b) = heard_range(s, Time::seconds(1.5));
        let banks = fbank(&sound(a, b)?);
        if banks.len() < 20 { continue; }
        prints.push(embedder.embed(&banks)?);
        printed.push(i);
    }
    if prints.is_empty() { return Ok(()); }
    let groups = group(&prints, SAME_SPEAKER);
    // A stretch too short to print takes the speaker of the nearest one in time that has one.
    for s in &parts {
        let near = printed.iter().enumerate().min_by_key(|(_, &p)| (parts[p].start - s.start).0.abs()).map(|(n, _)| groups[n]);
        let Some(g) = near else { continue };
        for w in &mut words[s.words.clone()] { w.speaker = Some(g as i64); }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn fft_matches_a_slow_transform() {
        let x: Vec<f64> = (0..16).map(|i| ((i * 7 % 5) as f64) - 2.0).collect();
        let (mut re, mut im) = (x.clone(), vec![0.0; 16]);
        fft(&mut re, &mut im);
        for k in 0..16 {
            let (mut r, mut m) = (0.0, 0.0);
            for (n, v) in x.iter().enumerate() {
                let a = -2.0 * std::f64::consts::PI * (k * n) as f64 / 16.0;
                r += v * a.cos();
                m += v * a.sin();
            }
            assert!((r - re[k]).abs() < 1e-9 && (m - im[k]).abs() < 1e-9);
        }
    }

    #[test]
    fn a_tone_lights_its_bank_and_each_bank_is_centred() {
        let tone: Vec<f32> = (0..RATE).map(|i| (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / RATE as f32).sin() * 0.3
            + if i % 7 == 0 { 0.001 } else { 0.0 }).collect();
        let b = fbank(&tone);
        assert_eq!(b.len(), 1 + (RATE - FRAME) / SHIFT);
        // The bank round 1 kHz is the loudest in a frame (before the mean is taken away every bank is alike here, so
        // look at the filters themselves).
        let filters = banks();
        let bin = 1000 * FFT / RATE;
        let peak = (0..BANKS).max_by(|&a, &c| filters[a][bin].partial_cmp(&filters[c][bin]).unwrap()).unwrap();
        assert!((20..40).contains(&peak), "{peak}");
        for k in 0..BANKS {
            let m: f32 = b.iter().map(|r| r[k]).sum::<f32>() / b.len() as f32;
            assert!(m.abs() < 1e-3);
        }
        assert!(fbank(&tone[..100]).is_empty());
    }

    #[test]
    fn words_make_stretches_by_their_pauses() {
        let w = |t: &str, a: f64, d: f64| TranscribedWord::new(t, s(a), s(d), 1.0);
        let words = vec![w("oh", 0.0, 0.3), w("here", 0.4, 0.2), w("we", 1.5, 0.2), w("go", 1.75, 0.2)];
        let parts = stretches(&words, s(0.35), s(4.0));
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0].words, 0..2);
        assert_eq!(parts[1].words, 2..4);
        let (a, b) = heard_range(&parts[1], s(1.2));
        assert!((b - a - s(1.2)).0.abs() < 2 && a < s(1.5));
    }

    #[test]
    fn voices_are_grouped_in_the_order_they_speak() {
        let prints = vec![vec![1.0, 0.1, 0.0], vec![0.0, 1.0, 0.1], vec![0.9, 0.2, 0.05], vec![0.1, 0.95, 0.0], vec![0.0, 0.0, 1.0]];
        assert_eq!(group(&prints, 0.6), vec![0, 1, 0, 1, 2]);
        assert_eq!(group(&prints, -1.0), vec![0; 5]);
        assert!(group(&[], 0.5).is_empty());
    }

    #[test]
    fn each_word_gets_its_stretchs_speaker() {
        struct Fixed(Vec<Vec<f32>>);
        impl Embedder for Fixed {
            fn embed(&mut self, _: &[[f32; BANKS]]) -> AnalysisResult<Vec<f32>> { Ok(self.0.remove(0)) }
        }
        let w = |t: &str, a: f64| TranscribedWord::new(t, s(a), s(0.3), 1.0);
        let mut words = vec![w("a", 0.0), w("b", 2.0), w("c", 4.0), w("d", 6.0)];
        let mut model = Fixed(vec![vec![1.0, 0.0], vec![0.0, 1.0], vec![1.0, 0.05], vec![0.02, 1.0]]);
        let noise = |a: Time, b: Time| -> AnalysisResult<Vec<f32>> {
            let n = ((b - a).as_seconds() * RATE as f64) as usize;
            Ok((0..n).map(|i| ((i * 7919 % 1000) as f32 / 1000.0 - 0.5) * 0.1).collect())
        };
        label(&mut words, &mut model, &mut { noise }, &Cancel::default()).unwrap();
        let who: Vec<Option<i64>> = words.iter().map(|w| w.speaker).collect();
        assert_eq!(who, vec![Some(0), Some(1), Some(0), Some(1)]);
    }
}

#[cfg(test)]
mod check {
    /// Filter banks of every `*.f32` (16 kHz) in SPEAKER_CHECK_DIR, written next to each as `*.fbank`, for checking
    /// the model's voice prints outside the app.
    #[test]
    #[ignore]
    fn write_banks() {
        let Some(dir) = std::env::var_os("SPEAKER_CHECK_DIR") else { return };
        for e in std::fs::read_dir(dir).unwrap().flatten() {
            let p = e.path();
            if p.extension().and_then(|x| x.to_str()) != Some("f32") { continue; }
            let bytes = std::fs::read(&p).unwrap();
            let samples: Vec<f32> = bytes.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
            let banks: Vec<u8> = super::fbank(&samples).iter().flatten().flat_map(|v| v.to_le_bytes()).collect();
            std::fs::write(p.with_extension("fbank"), banks).unwrap();
        }
    }
}
