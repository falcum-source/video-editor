//! Whisper itself on Windows: the encoder (the sound's 30 seconds heard once) and the merged decoder (the next
//! token, with the attention of earlier tokens kept: its "past" keys and values), from the ONNX export pinned in
//! analysis/model_download.rs, on ONNX Runtime with DirectML where it can (cutout's `Runtime`). The export's inputs
//! and outputs may be in half floats or full ones: each is read and made in the type the graph says.

use super::decode::Model;
use super::tokens::Tokens;
use super::WhisperFiles;
use crate::analysis::captions::TranscribedWord;
use crate::analysis::job::{AnalysisError, AnalysisResult, Cancel};
use crate::analysis::speech::Recognizer;
use cutout::half::f16;
use cutout::ort::session::Session;
use cutout::ort::value::{DynValue, Tensor, TensorElementType};

fn failed(e: impl std::fmt::Display) -> AnalysisError { AnalysisError::Failed(format!("Whisper: {e}")) }

/// The type a graph wants for one of its inputs (full floats when it doesn't say).
fn wants(session: &Session, name: &str) -> TensorElementType {
    session.inputs().iter().find(|i| i.name() == name).and_then(|i| i.dtype().tensor_type()).unwrap_or(TensorElementType::Float32)
}

/// Floats as a tensor of the type the input wants.
fn floats(session: &Session, name: &str, shape: Vec<usize>, data: &[f32]) -> AnalysisResult<DynValue> {
    Ok(if wants(session, name) == TensorElementType::Float16 {
        Tensor::from_array((shape, data.iter().map(|&v| f16::from_f32(v)).collect::<Vec<_>>())).map_err(failed)?.into_dyn()
    } else {
        Tensor::from_array((shape, data.to_vec())).map_err(failed)?.into_dyn()
    })
}

/// An output's numbers, whichever float type it has.
fn read(v: &DynValue) -> AnalysisResult<Vec<f32>> {
    if let Ok((_, d)) = v.try_extract_tensor::<f32>() { return Ok(d.to_vec()); }
    let (_, d) = v.try_extract_tensor::<f16>().map_err(failed)?;
    Ok(d.iter().map(|v| v.to_f32()).collect())
}

pub struct OnnxWhisper {
    encoder: Session,
    decoder: Session,
    mels: usize,
    /// The heard window (the encoder's output), kept on the device for every step.
    heard: Option<DynValue>,
    /// The attention kept from earlier steps, by the decoder input it goes back into.
    past: Vec<(String, DynValue)>,
    /// The tokens the past was worked out for.
    fed: Vec<u32>,
    heads: usize,
    head_size: usize,
}

impl OnnxWhisper {
    pub fn load(files: &WhisperFiles) -> AnalysisResult<OnnxWhisper> {
        Self::load_on(&cutout::runtime::Runtime::load(&files.runtime).map_err(failed)?, files)
    }

    pub fn load_on(runtime: &cutout::runtime::Runtime, files: &WhisperFiles) -> AnalysisResult<OnnxWhisper> {
        let encoder = runtime.open_with(&files.encoder, "Whisper's encoder", true).map_err(failed)?;
        let decoder = runtime.open_with(&files.decoder, "Whisper's decoder", true).map_err(failed)?;
        let mels = encoder.inputs().first().and_then(|i| match i.dtype() {
            cutout::ort::value::ValueType::Tensor { shape, .. } => shape.get(1).copied().filter(|&d| d > 0).map(|d| d as usize),
            _ => None,
        }).unwrap_or(128);
        // The attention's shape (batch, heads, tokens, size) from the first past input; large-v3's otherwise.
        let (heads, head_size) = decoder.inputs().iter().find(|i| i.name().starts_with("past_key_values")).and_then(|i| match i.dtype() {
            cutout::ort::value::ValueType::Tensor { shape, .. } if shape.len() == 4 && shape[1] > 0 && shape[3] > 0 => Some((shape[1] as usize, shape[3] as usize)),
            _ => None,
        }).unwrap_or((20, 64));
        Ok(OnnxWhisper { encoder, decoder, mels, heard: None, past: vec![], fed: vec![], heads, head_size })
    }

    /// Where the model runs, in words.
    pub fn device(files: &WhisperFiles) -> &'static str {
        match cutout::runtime::Runtime::load(&files.runtime).ok().and_then(|r| r.device()) {
            Some(cutout::runtime::Device::GraphicsCard) => "graphics card (DirectML)",
            Some(_) => "processor",
            None => "unknown",
        }
    }
}

impl Model for OnnxWhisper {
    fn mels(&self) -> usize { self.mels }

    fn hear(&mut self, mel: &[f32]) -> AnalysisResult<()> {
        let name = self.encoder.inputs()[0].name().to_string();
        let input = floats(&self.encoder, &name, vec![1, self.mels, mel.len() / self.mels], mel)?;
        let mut out = self.encoder.run(vec![(name, input)]).map_err(failed)?;
        let first = out.keys().next().map(|k| k.to_string()).ok_or_else(|| failed("the encoder gave nothing"))?;
        self.heard = Some(out.remove(&first).ok_or_else(|| failed("the encoder gave nothing"))?);
        self.past.clear();
        self.fed.clear();
        Ok(())
    }

    fn next(&mut self, tokens: &[u32]) -> AnalysisResult<Vec<f32>> {
        // Only the tokens since the last step go in, with the attention kept for the others.
        if !tokens.starts_with(&self.fed) || tokens.len() == self.fed.len() { self.past.clear(); self.fed.clear(); }
        let new: Vec<i64> = tokens[self.fed.len()..].iter().map(|&t| t as i64).collect();
        let heard = self.heard.as_ref().ok_or_else(|| failed("nothing heard yet"))?;
        let cached = !self.past.is_empty();
        let names: Vec<String> = self.decoder.inputs().iter().map(|i| i.name().to_string()).collect();
        let mut inputs: Vec<(String, cutout::ort::session::SessionInputValue)> = vec![];
        for name in &names {
            let value: cutout::ort::session::SessionInputValue = match name.as_str() {
                "input_ids" => Tensor::from_array((vec![1usize, new.len()], new.clone())).map_err(failed)?.into_dyn().into(),
                "encoder_hidden_states" => heard.into(),
                "use_cache_branch" => Tensor::from_array((vec![1usize], vec![cached])).map_err(failed)?.into_dyn().into(),
                n if n.starts_with("past_key_values") => match self.past.iter().find(|p| p.0 == n) {
                    Some((_, v)) => v.into(),
                    // Nothing kept yet: the first step's branch doesn't read these, so one zero step stands in (a
                    // tensor with no steps at all upsets some graphics cards' drivers).
                    None => floats(&self.decoder, n, vec![1, self.heads, 1, self.head_size], &vec![0.0; self.heads * self.head_size])?.into(),
                },
                _ => continue,
            };
            inputs.push((name.clone(), value));
        }
        let mut out = self.decoder.run(inputs).map_err(failed)?;
        let logits = out.get("logits").ok_or_else(|| failed("the decoder gave no scores"))?;
        let all = read(logits)?;
        let vocabulary = all.len() / new.len().max(1);
        let last = all[all.len() - vocabulary..].to_vec();
        // What to keep: the decoder's own attention every step, the heard window's only from the first.
        let keys: Vec<String> = out.keys().filter(|k| k.starts_with("present")).map(|k| k.to_string()).collect();
        let mut kept = vec![];
        for k in keys {
            let input = k.replacen("present", "past_key_values", 1);
            if cached && k.contains(".encoder.") { continue; }
            if let Some(v) = out.remove(&k) { kept.push((input, v)); }
        }
        drop(out);
        if cached {
            for (name, v) in kept { if let Some(p) = self.past.iter_mut().find(|p| p.0 == name) { p.1 = v; } }
        } else {
            self.past = kept;
        }
        self.fed = tokens.to_vec();
        Ok(last)
    }
}

/// Whisper as the captions' recogniser.
pub struct WhisperRecognizer { model: OnnxWhisper, tokens: Tokens, language: Option<u32> }

/// 11 s of public-domain speech (assets/speech/README.md), and what must be heard in it.
pub const CHECK_SPEECH: &[u8] = include_bytes!("../../../assets/speech/jfk-16k-mono.raw");
pub const CHECK_WORDS: &str = "ask not what your country can do for you";

/// The check speech as samples.
pub fn check_samples() -> Vec<i16> { CHECK_SPEECH.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect() }

/// Whether heard words contain the check's words (letters only, any case).
pub fn heard_check(words: &[TranscribedWord]) -> bool {
    let plain = |s: &str| s.chars().filter(|c| c.is_alphabetic() || c.is_whitespace()).collect::<String>().to_lowercase()
        .split_whitespace().collect::<Vec<_>>().join(" ");
    plain(&words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ")).contains(CHECK_WORDS)
}

fn load_tokens(files: &WhisperFiles) -> AnalysisResult<Tokens> {
    let text = |p: &std::path::Path| std::fs::read_to_string(p).map_err(|e| failed(format!("{} can't be read ({e})", p.display())));
    Tokens::load(&text(&files.vocabulary)?, &text(&files.added)?).map_err(AnalysisError::Failed)
}

impl WhisperRecognizer {
    /// `language`: a code ("en") to hear in, or None to hear which. On a graphics card, the check speech is heard
    /// first: a card whose driver gets Whisper wrong (made-up words in any language) is left for the processor.
    pub fn new(files: &WhisperFiles, language: Option<&str>) -> AnalysisResult<WhisperRecognizer> {
        let tokens = load_tokens(files)?;
        let language = tokens.choice(language);
        let mut r = WhisperRecognizer { model: OnnxWhisper::load(files)?, tokens, language };
        if Self::on_card(files) && !r.passes_check()? {
            drop(r);
            let runtime = cutout::runtime::Runtime::load_with(&files.runtime, cutout::runtime::Preference::ProcessorOnly).map_err(failed)?;
            r = WhisperRecognizer { model: OnnxWhisper::load_on(&runtime, files)?, tokens: load_tokens(files)?, language };
        }
        Ok(r)
    }

    fn on_card(files: &WhisperFiles) -> bool {
        cutout::runtime::Runtime::load(&files.runtime).ok().and_then(|r| r.device()) == Some(cutout::runtime::Device::GraphicsCard)
    }

    /// Hears the check speech (in English); true when the right words come out.
    pub fn passes_check(&mut self) -> AnalysisResult<bool> {
        let english = self.tokens.language("en");
        let words = self.recognize_with(&check_samples(), english, &Cancel::new())?;
        Ok(heard_check(&words))
    }

    fn recognize_with(&mut self, samples: &[i16], language: Option<u32>, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
        let sound: Vec<f32> = samples.iter().map(|&v| v as f32 / 32768.0).collect();
        super::decode::transcribe(&mut self.model, &self.tokens, &sound, language, cancel, &mut |_| {})
    }
}

impl Recognizer for WhisperRecognizer {
    fn recognize(&mut self, samples: &[i16], rate: u32, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
        if rate as usize != super::mel::SAMPLE_RATE { return Err(failed(format!("sound at {rate} Hz (16000 needed)"))); }
        let language = self.language;
        self.recognize_with(samples, language, cancel)
    }
}

/// The real model on real speech, run by hand (it needs the model's files, about 1.6 GB, and ONNX Runtime):
/// `WHISPER_MODELS=<folder with libonnxruntime.so and whisper/> WHISPER_SPEECH=<a.raw,b.raw> cargo test -p
/// destinova-studio --features onnx --release whisper_on_real_speech -- --ignored --nocapture`, the speech as 16 kHz
/// mono 16-bit raw files.
#[cfg(test)]
mod tests {
    use super::*;

    fn files() -> Option<WhisperFiles> {
        let dir = std::path::PathBuf::from(std::env::var_os("WHISPER_MODELS")?);
        let runtime = ["libonnxruntime.so", "onnxruntime.dll"].iter().map(|n| dir.join(n)).find(|p| p.is_file())?;
        let w = dir.join(super::super::FOLDER);
        Some(WhisperFiles { runtime, encoder: w.join(super::super::ENCODER), decoder: w.join(super::super::DECODER),
                            vocabulary: w.join(super::super::VOCABULARY), added: w.join(super::super::ADDED) })
    }

    fn line(words: &[TranscribedWord]) -> String {
        words.iter().map(|w| format!("[{:.2}–{:.2}] {}", w.start.as_seconds(), (w.start + w.duration).as_seconds(), w.text)).collect::<Vec<_>>().join(" ")
    }

    #[test]
    #[ignore]
    fn whisper_on_real_speech() {
        let Some(files) = files() else { eprintln!("WHISPER_MODELS isn't set"); return };
        let speech = std::env::var("WHISPER_SPEECH").unwrap_or_default();
        for language in [None, Some("en")] {
            let mut r = WhisperRecognizer::new(&files, language).unwrap();
            for path in speech.split(',').filter(|p| !p.is_empty()) {
                let bytes = std::fs::read(path).unwrap();
                let samples: Vec<i16> = bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
                let started = std::time::Instant::now();
                let words = r.recognize(&samples, 16_000, &Cancel::new()).unwrap();
                eprintln!("WHISPER {language:?} {path} ({:.1} s): {}", started.elapsed().as_secs_f64(), line(&words));
                assert!(!words.is_empty());
            }
            // Silence, and quiet hiss: nothing said.
            let quiet: Vec<i16> = (0..20 * 16_000i64).map(|i| ((i * 7919 % 61) as i16 - 30) * 2).collect();
            let words = r.recognize(&quiet, 16_000, &Cancel::new()).unwrap();
            eprintln!("WHISPER {language:?} hiss: {}", line(&words));
            assert!(words.is_empty(), "nothing is said in hiss");
            // Music-like sound (a chord coming and going, with noise), as a game's: no words made up.
            let music: Vec<i16> = (0..30 * 16_000i64).map(|i| {
                let t = i as f32 / 16_000.0;
                let chord = [220.0f32, 277.2, 329.6].iter().map(|f| (t * f * std::f32::consts::TAU).sin()).sum::<f32>();
                let noise = ((i * 1103515245 + 12345) % 2001) as f32 / 1000.0 - 1.0;
                ((chord * 0.2 * (t * 0.7).sin().abs() + noise * 0.05) * 20000.0) as i16
            }).collect();
            let words = r.recognize(&music, 16_000, &Cancel::new()).unwrap();
            eprintln!("WHISPER {language:?} music: {}", line(&words));
            assert!(words.is_empty(), "nothing is said in music");
        }
        let mut r = WhisperRecognizer::new(&files, None).unwrap();
        let words = r.recognize(&check_samples(), 16_000, &Cancel::new()).unwrap();
        eprintln!("WHISPER check speech: {}", line(&words));
        assert!(heard_check(&words) && r.passes_check().unwrap());
    }
}

/// The app's own sound path, as a 48 kHz stereo game recording takes it (`frames::mono_samples`: both channels
/// mixed, brought to 16 kHz), then Whisper: `WHISPER_MODELS=… WHISPER_48K=<48 kHz stereo f32le raw> cargo test …
/// sound_path_to_whisper -- --ignored --nocapture`.
#[cfg(test)]
mod sound_path {
    use super::*;
    use crate::analysis::frames::{self, SoundChunk, SoundSource};
    use editor_core::{Time, TimeRange};

    struct Stereo { samples: Vec<f32>, at: usize }
    impl SoundSource for Stereo {
        fn rate(&self) -> u32 { 48_000 }
        fn channels(&self) -> usize { 2 }
        fn seek(&mut self, t: Time) -> AnalysisResult<()> { self.at = (t.as_seconds() * 48_000.0) as usize * 2; Ok(()) }
        fn next_chunk(&mut self) -> AnalysisResult<Option<SoundChunk>> {
            if self.at >= self.samples.len() { return Ok(None); }
            // Chunks of 1024 frames, as a decoder hands them over.
            let end = (self.at + 2048).min(self.samples.len());
            let chunk = SoundChunk { start: Time::seconds(self.at as f64 / 2.0 / 48_000.0), samples: self.samples[self.at..end].to_vec() };
            self.at = end;
            Ok(Some(chunk))
        }
    }

    #[test]
    #[ignore]
    fn sound_path_to_whisper() {
        let (Some(dir), Some(raw)) = (std::env::var_os("WHISPER_MODELS"), std::env::var_os("WHISPER_48K")) else { return };
        let bytes = std::fs::read(raw).unwrap();
        let samples: Vec<f32> = bytes.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
        let seconds = samples.len() as f64 / 2.0 / 48_000.0;
        let mut source = Stereo { samples, at: 0 };
        let mono = frames::mono_samples(&mut source, TimeRange::new(Time::ZERO, Time::seconds(seconds)), 16_000, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(mono.len(), (seconds * 16_000.0) as usize);
        let dir = std::path::PathBuf::from(dir);
        let w = dir.join(super::super::FOLDER);
        let files = WhisperFiles { runtime: dir.join("libonnxruntime.so"), encoder: w.join(super::super::ENCODER), decoder: w.join(super::super::DECODER),
                                   vocabulary: w.join(super::super::VOCABULARY), added: w.join(super::super::ADDED) };
        let words = WhisperRecognizer::new(&files, None).unwrap().recognize(&mono, 16_000, &Cancel::new()).unwrap();
        let text = words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ");
        eprintln!("WHISPER through the app's sound path: {text}");
        assert!(text.to_lowercase().contains("i have a dream"));
    }
}
