//! A transcript for each media file with speech (editor_core::transcript), made by listening to the file's own sound
//! and kept in the project folder's `Transcripts` folder (one `<MEDIA ID>.json` a file, as the iPad keeps them; the
//! project archive takes that folder along). The words are timed in the file's own time, so they follow every edit.

use super::captions::{self, TranscribedWord};
use super::frames::{open_sound, resample, SoundSource};
use super::job::{AnalysisResult, Cancel, Job};
use super::speech::{platform_recognizer, Recognizer, OVERLAP_SECONDS, PIECE_SECONDS, SAMPLE_RATE};
use editor_core::transcript::{Transcript, TranscriptWord};
use editor_core::{Id, Time};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// The language written on transcripts made here: the recogniser listens in the PC's speech language.
pub const LOCALE: &str = "en-US";

pub fn folder(project: &Path) -> PathBuf { project.join("Transcripts") }

pub fn file(project: &Path, media: Id) -> PathBuf { folder(project).join(format!("{}.json", media.to_string().to_uppercase())) }

/// The kept transcript of a media file, if any (and readable).
pub fn load(project: &Path, media: Id) -> Option<Transcript> {
    Transcript::decode(&std::fs::read_to_string(file(project, media)).ok()?).filter(|t| t.media_id == media)
}

pub fn save(project: &Path, transcript: &Transcript) -> std::io::Result<()> {
    std::fs::create_dir_all(folder(project))?;
    let target = file(project, transcript.media_id);
    let temp = target.with_extension("json.tmp");
    std::fs::write(&temp, transcript.encoded())?;
    std::fs::rename(temp, target)
}

/// The kept transcripts of these media files.
pub fn load_all(project: &Path, media: &[Id]) -> HashMap<Id, Transcript> {
    media.iter().filter_map(|&id| load(project, id).map(|t| (id, t))).collect()
}

/// A source's sound, all of it, its channels averaged, at `rate`.
fn read_mono(source: &mut dyn SoundSource, rate: u32, cancel: &Cancel) -> AnalysisResult<Vec<f32>> {
    let (from, channels) = (source.rate().max(1), source.channels().max(1));
    let mut mono: Vec<f32> = vec![];
    source.seek(Time::ZERO)?;
    while let Some(chunk) = source.next_chunk()? {
        cancel.check()?;
        let first = (chunk.start.as_seconds() * from as f64).round().max(0.0) as usize;
        for (k, frame) in chunk.samples.chunks_exact(channels).enumerate() {
            let at = first + k;
            if at >= mono.len() { mono.resize(at + 1, 0.0); }
            mono[at] = frame.iter().sum::<f32>() / channels as f32;
        }
    }
    Ok(resample(&mono, from, rate))
}

/// Listens to one file's sound, a piece at a time, and gives its transcript. `progress` is 0…1 of this file.
pub fn transcribe(source: &mut dyn SoundSource, media: Id, recognizer: &mut dyn Recognizer, cancel: &Cancel,
                  progress: &mut dyn FnMut(f64)) -> AnalysisResult<Transcript> {
    let sound = read_mono(source, SAMPLE_RATE, cancel)?;
    progress(0.2);
    let length = Time::seconds(sound.len() as f64 / SAMPLE_RATE as f64);
    let chunks = captions::transcription_chunks(length, Time::seconds(PIECE_SECONDS), Time::seconds(OVERLAP_SECONDS));
    let mut pieces: Vec<(captions::TranscriptionChunk, Vec<TranscribedWord>)> = vec![];
    for (n, chunk) in chunks.iter().enumerate() {
        cancel.check()?;
        let a = ((chunk.range.start.as_seconds() * SAMPLE_RATE as f64) as usize).min(sound.len());
        let b = ((chunk.range.end().as_seconds() * SAMPLE_RATE as f64) as usize).min(sound.len());
        let part = &sound[a..b];
        // A silent piece needs no listening (the recogniser can make words of silence).
        let words = if part.iter().all(|v| v.abs() < 1e-4) { vec![] } else {
            let samples: Vec<i16> = part.iter().map(|v| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16).collect();
            recognizer.recognize(&samples, SAMPLE_RATE, cancel)?
        };
        pieces.push((*chunk, words));
        progress(0.2 + 0.8 * (n + 1) as f64 / chunks.len().max(1) as f64);
    }
    let words = captions::merge_transcriptions(&pieces).into_iter()
        .map(|w| TranscriptWord::new(&w.text, w.start, w.duration, w.confidence, None)).collect();
    Ok(Transcript::new(media, LOCALE, words, vec![]))
}

/// Transcribes media files (id, file) in the background. A file that can't be read is skipped; the job fails only
/// when there is no recogniser or nothing could be made of any file.
pub fn transcribe_job(files: Vec<(Id, PathBuf)>) -> Job<Vec<Transcript>> {
    Job::spawn("transcripts", move |cancel, progress| {
        let mut recognizer = platform_recognizer()?;
        let mut out = vec![];
        let count = files.len().max(1) as f64;
        for (n, (id, path)) in files.iter().enumerate() {
            cancel.check()?;
            let Ok(mut source) = open_sound(path) else { continue };
            let base = n as f64;
            match transcribe(source.as_mut(), *id, recognizer.as_mut(), cancel, &mut |f| progress((base + f) / count)) {
                Ok(t) => out.push(t),
                Err(super::job::AnalysisError::Cancelled) => return Err(super::job::AnalysisError::Cancelled),
                Err(_) => {}
            }
        }
        if out.is_empty() { return Err(super::job::AnalysisError::Failed("No speech could be read from these files.".into())); }
        Ok(out)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::SoundChunk;
    use crate::analysis::reverse::tests::VecSound;

    /// Hears "hello" at 1 s into every piece it is given, "world" at 2 s.
    struct Fake;
    impl Recognizer for Fake {
        fn recognize(&mut self, _: &[i16], _: u32, _: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
            Ok(vec![TranscribedWord { text: "hello".into(), start: Time::seconds(1.0), duration: Time::seconds(0.4), confidence: 0.9 },
                    TranscribedWord { text: "world".into(), start: Time::seconds(2.0), duration: Time::seconds(0.4), confidence: 0.9 }])
        }
    }

    #[test]
    fn a_files_sound_becomes_a_transcript_that_is_kept_and_read_back() {
        let rate = 16_000;
        let samples: Vec<f32> = (0..rate * 4).map(|i| if i % 2 == 0 { 0.3 } else { -0.3 }).collect();
        let mut sound = VecSound { rate: rate as u32, channels: 1, next: 0, chunks: vec![SoundChunk { start: Time::ZERO, samples }] };
        let id = Id::new();
        let t = transcribe(&mut sound, id, &mut Fake, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(t.words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["hello", "world"]);
        assert_eq!(t.words[0].start, Time::seconds(1.0));
        let dir = std::env::temp_dir().join(format!("transcripts-{}", Id::new()));
        save(&dir, &t).unwrap();
        let back = load(&dir, id).unwrap();
        assert_eq!(back.words, t.words);
        assert!(load(&dir, Id::new()).is_none());
        assert_eq!(load_all(&dir, &[id]).len(), 1);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn silence_is_not_listened_to() {
        let mut sound = VecSound { rate: 16_000, channels: 1, next: 0, chunks: vec![SoundChunk { start: Time::ZERO, samples: vec![0.0; 16_000 * 3] }] };
        let t = transcribe(&mut sound, Id::new(), &mut Fake, &Cancel::new(), &mut |_| {}).unwrap();
        assert!(t.words.is_empty());
    }
}
