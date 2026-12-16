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
        let runtime = cutout::runtime::Runtime::load(&files.runtime).map_err(failed)?;
        let encoder = runtime.open(&files.encoder, "Whisper's encoder").map_err(failed)?;
        let decoder = runtime.open(&files.decoder, "Whisper's decoder").map_err(failed)?;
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
                    // Nothing kept yet: an empty attention.
                    None => floats(&self.decoder, n, vec![1, self.heads, 0, self.head_size], &[])?.into(),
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

impl WhisperRecognizer {
    /// `language`: a code ("en") to hear in, or None to hear which.
    pub fn new(files: &WhisperFiles, language: Option<&str>) -> AnalysisResult<WhisperRecognizer> {
        let text = |p: &std::path::Path| std::fs::read_to_string(p).map_err(|e| failed(format!("{} can't be read ({e})", p.display())));
        let tokens = Tokens::load(&text(&files.vocabulary)?, &text(&files.added)?).map_err(AnalysisError::Failed)?;
        let language = language.and_then(|l| tokens.language(l));
        Ok(WhisperRecognizer { model: OnnxWhisper::load(files)?, tokens, language })
    }
}

impl Recognizer for WhisperRecognizer {
    fn recognize(&mut self, samples: &[i16], rate: u32, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
        if rate as usize != super::mel::SAMPLE_RATE { return Err(failed(format!("sound at {rate} Hz (16000 needed)"))); }
        let sound: Vec<f32> = samples.iter().map(|&v| v as f32 / 32768.0).collect();
        super::decode::transcribe(&mut self.model, &self.tokens, &sound, self.language, cancel, &mut |_| {})
    }
}
