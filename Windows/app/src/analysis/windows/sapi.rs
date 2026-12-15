//! Hearing words in sound with Windows' desktop speech recogniser (SAPI 5, in-process, offline): the sound is
//! written to a WAV file, the recogniser reads it through dictation, and each recognised phrase's words come back
//! with their times. It hears the language chosen in Windows' speech settings.

use super::ensure;
use crate::analysis::captions::TranscribedWord;
use crate::analysis::job::{AnalysisError, AnalysisResult, Cancel};
use crate::analysis::speech::{write_wav_i16, Recognizer};
use editor_core::Time;
use windows::core::{Interface, IUnknown, HSTRING, PCWSTR};
use windows::Win32::Media::Speech::*;
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_ALL};

/// Turns an event number into its bit in an interest mask. SAPI wants two reserved bits set in every mask too.
fn bit(event: SPEVENTENUM) -> u64 { 1u64 << event.0 }
const FLAG_CHECK: u64 = (1u64 << 30) | (1u64 << 33);

/// What an event's lParam holds, from the event's upper bits (SPEVENTLPARAMTYPE).
const LPARAM_IS_TOKEN: i32 = 1;
const LPARAM_IS_OBJECT: i32 = 2;
const LPARAM_IS_POINTER: i32 = 3;
const LPARAM_IS_STRING: i32 = 4;

pub struct SapiRecognizer;

impl SapiRecognizer {
    /// Checks that this PC has a recogniser for its speech language (dictation can be set up).
    pub fn new() -> AnalysisResult<SapiRecognizer> {
        ensure();
        // SAFETY: plain COM creation and set-up; every result is checked.
        unsafe {
            let recognizer: ISpRecognizer = CoCreateInstance(&SpInprocRecognizer, None, CLSCTX_ALL).map_err(missing)?;
            let context = recognizer.CreateRecoContext().map_err(missing)?;
            let grammar = context.CreateGrammar(0).map_err(missing)?;
            grammar.LoadDictation(PCWSTR::null(), SPLO_STATIC).map_err(missing)?;
        }
        Ok(SapiRecognizer)
    }
}

fn missing(_: windows::core::Error) -> AnalysisError {
    AnalysisError::NotAvailable("Windows has no speech recogniser for its speech language. Add one in Settings, Time & language, Speech.".into())
}

impl Recognizer for SapiRecognizer {
    fn recognize(&mut self, samples: &[i16], rate: u32, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
        ensure();
        let wav = std::env::temp_dir().join(format!("destinova-speech-{}.wav", editor_core::Id::new()));
        write_wav_i16(&wav, samples, rate).map_err(|e| AnalysisError::Failed(e.to_string()))?;
        let heard = listen(&wav, cancel);
        let _ = std::fs::remove_file(&wav);
        heard
    }
}

/// Dictation over a whole WAV file, until the recogniser reaches its end.
fn listen(wav: &std::path::Path, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
    let failed = |e: windows::core::Error| AnalysisError::Failed(format!("Speech recognition failed: {}", e.message()));
    let mut words = vec![];
    // SAFETY: COM calls on objects we own; event payloads are released as SAPI's SpClearEvent would, and the phrase
    // memory is freed with CoTaskMemFree after use.
    unsafe {
        let stream: ISpStream = CoCreateInstance(&SpStream, None, CLSCTX_ALL).map_err(failed)?;
        stream.BindToFile(&HSTRING::from(wav.as_os_str()), SPFM_OPEN_READONLY, None, None, 0).map_err(failed)?;
        let recognizer: ISpRecognizer = CoCreateInstance(&SpInprocRecognizer, None, CLSCTX_ALL).map_err(missing)?;
        recognizer.SetInput(&stream, true).map_err(failed)?;
        let context = recognizer.CreateRecoContext().map_err(missing)?;
        context.SetNotifyWin32Event().map_err(failed)?;
        let interest = bit(SPEI_RECOGNITION) | bit(SPEI_END_SR_STREAM) | bit(SPEI_FALSE_RECOGNITION) | FLAG_CHECK;
        context.SetInterest(interest, interest).map_err(failed)?;
        let grammar = context.CreateGrammar(0).map_err(missing)?;
        grammar.LoadDictation(PCWSTR::null(), SPLO_STATIC).map_err(missing)?;
        grammar.SetDictationState(SPRS_ACTIVE).map_err(failed)?;

        let mut done = false;
        while !done {
            if cancel.is_cancelled() {
                let _ = grammar.SetDictationState(SPRS_INACTIVE);
                return Err(AnalysisError::Cancelled);
            }
            // Times out after a fifth of a second (S_FALSE) so cancelling is noticed.
            let _ = context.WaitForNotifyEvent(200);
            loop {
                let mut event = SPEVENT::default();
                let mut fetched = 0u32;
                if context.GetEvents(1, &mut event, &mut fetched).is_err() || fetched == 0 { break; }
                let id = event._bitfield & 0xFFFF;
                let kind = (event._bitfield >> 16) & 0xFFFF;
                // Take ownership of what the event carries, so it is released.
                let mut object: Option<IUnknown> = None;
                match kind {
                    LPARAM_IS_OBJECT | LPARAM_IS_TOKEN if event.lParam.0 != 0 => object = Some(IUnknown::from_raw(event.lParam.0 as *mut _)),
                    LPARAM_IS_POINTER | LPARAM_IS_STRING if event.lParam.0 != 0 => CoTaskMemFree(Some(event.lParam.0 as *const _)),
                    _ => {}
                }
                if id == SPEI_END_SR_STREAM.0 { done = true; }
                if id == SPEI_RECOGNITION.0 {
                    if let Some(result) = object.as_ref().and_then(|o| o.cast::<ISpRecoResult>().ok()) {
                        words.extend(phrase_words(&result));
                    }
                }
            }
        }
        let _ = grammar.SetDictationState(SPRS_INACTIVE);
    }
    Ok(words)
}

/// The words of one recognised phrase, timed from the start of the sound. Punctuation that joins the word before it
/// (a full stop, a comma) is added to that word.
unsafe fn phrase_words(result: &ISpRecoResult) -> Vec<TranscribedWord> {
    let mut out: Vec<TranscribedWord> = vec![];
    let mut times = SPRECORESULTTIMES::default();
    if result.GetResultTimes(&mut times).is_err() { return out; }
    let Ok(phrase) = result.cast::<ISpPhrase>().and_then(|p| p.GetPhrase()) else { return out };
    if phrase.is_null() { return out; }
    let base = &(*phrase).Base;
    let first = base.Rule.ulFirstElement as usize;
    let count = base.Rule.ulCountOfElements as usize;
    let hns_to_time = |hns: u64| super::time_from_hns(hns.min(i64::MAX as u64) as i64);
    if !base.pElements.is_null() {
        let elements = std::slice::from_raw_parts(base.pElements, first + count);
        for e in &elements[first..] {
            let text = if e.pszDisplayText.is_null() { String::new() } else { e.pszDisplayText.to_string().unwrap_or_default() };
            let text = text.trim().to_string();
            if text.is_empty() { continue; }
            let start = hns_to_time(times.ullStart + e.ulAudioTimeOffset as u64);
            let duration = hns_to_time(e.ulAudioSizeTime as u64).max(Time(1));
            let confidence = match e.ActualConfidence { c if c < 0 => 0.3, 0 => 0.6, _ => 0.9 };
            let joins = e.bDisplayAttributes as i32 & SPAF_CONSUME_LEADING_SPACES.0 != 0;
            match out.last_mut() {
                Some(previous) if joins => {
                    previous.text.push_str(&text);
                    previous.duration = (start + duration - previous.start).max(previous.duration);
                }
                _ => out.push(TranscribedWord::new(&text, start, duration, confidence)),
            }
        }
    }
    CoTaskMemFree(Some(phrase as *const _));
    out
}
