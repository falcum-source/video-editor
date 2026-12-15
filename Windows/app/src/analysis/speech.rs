//! Automatic captions: the timeline's speech heard by Windows' own offline speech recogniser, then cut into caption
//! lines (`captions::timed_caption_lines`) for `captions::add_captions`, as on the iPad (EditorModel+Captions.swift).
//!
//! Why not Windows.Media.SpeechRecognition (the newer WinRT recogniser)? It only listens to the default microphone:
//! it can't be handed a file or a stream, so it can't hear a timeline. The desktop speech engine (SAPI 5,
//! `windows/sapi.rs`) can read a WAV file, works offline with the speech language installed in Windows' settings,
//! and gives each word's time. It hears one language: the one Windows' speech settings name.
//!
//! The timeline's sound is mixed down here from the clips' files (one channel, 16 kHz, levels ignored so quiet
//! speech is still heard) and heard in two-minute pieces that overlap by two seconds, as on the iPad.

use super::captions::{self, CaptionStyle, TimedCaption, TranscribedWord, TranscriptionChunk};
use super::frames;
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use editor_core::{Clip, MediaItem, MediaKind, Project, Time, TimeRange};
use std::io::Write;
use std::path::{Path, PathBuf};

/// The rate the recogniser hears at.
pub const SAMPLE_RATE: u32 = 16_000;
/// The longest piece heard at once, and how much neighbouring pieces overlap.
pub const PIECE_SECONDS: f64 = 120.0;
pub const OVERLAP_SECONDS: f64 = 2.0;

/// What hears words in sound. SAPI on Windows; tests give their own.
pub trait Recognizer: Send {
    /// The words heard in one channel of 16-bit sound at `rate`, timed from its start.
    fn recognize(&mut self, samples: &[i16], rate: u32, cancel: &Cancel) -> AnalysisResult<Vec<TranscribedWord>>;
}

/// This PC's recogniser. `NotAvailable` (with a sentence for the person) when Windows has no speech recogniser for
/// its speech language, or off Windows.
pub fn platform_recognizer() -> AnalysisResult<Box<dyn Recognizer>> {
    #[cfg(windows)]
    {
        super::windows::sapi::SapiRecognizer::new().map(|r| Box::new(r) as Box<dyn Recognizer>)
    }
    #[cfg(not(windows))]
    {
        Err(AnalysisError::NotAvailable("Automatic captions need Windows' speech recogniser.".into()))
    }
}

/// Whether automatic captions can work on this PC: Ok, or why not (for greying out the button).
pub fn speech_available() -> AnalysisResult<()> { platform_recognizer().map(|_| ()) }

/// Whether a clip's sound is part of the timeline's sound (its file has sound, it isn't muted or a freeze frame).
fn heard(project: &Project, clip: &Clip) -> Option<MediaItem> {
    if clip.muted || clip.freeze || clip.volume <= 0.0 { return None; }
    let item = project.media_item(clip.media_id)?;
    let sounds = match item.kind { MediaKind::Audio => true, MediaKind::Video => item.has_audio, _ => false };
    sounds.then(|| item.clone())
}

/// A stretch of the timeline's sound in one channel at `rate`: every heard clip of every playing track (solo
/// respected) added together, following each clip's speed, ramp and reversal. `file_of` gives a media item's file.
pub fn timeline_sound(project: &Project, file_of: &dyn Fn(&MediaItem) -> PathBuf, range: TimeRange, rate: u32,
                      cancel: &Cancel) -> AnalysisResult<Vec<f32>> {
    let count = (range.duration.as_seconds() * rate as f64).floor().max(0.0) as usize;
    let mut mix = vec![0f32; count];
    let solo = project.tracks.iter().any(|t| t.solo);
    for track in project.tracks.iter().filter(|t| !t.muted && (!solo || t.solo)) {
        for clip in &track.clips {
            cancel.check()?;
            let (a, b) = (clip.start.max(range.start), clip.end().min(range.end()));
            if b <= a { continue; }
            let Some(item) = heard(project, clip) else { continue };
            // The stretch of the file the overlap plays (a ramp or reversal can reach anywhere in between).
            let steps = ((b - a).as_seconds() * 2.0).ceil().max(1.0) as i64;
            let (mut lo, mut hi) = (Time(i64::MAX), Time(i64::MIN));
            for k in 0..=steps {
                let s = clip.source_time(a + Time((b - a).0 * k / steps));
                lo = lo.min(s);
                hi = hi.max(s);
            }
            let pad = Time::seconds(0.1);
            let lo = (lo - pad).max(Time::ZERO);
            let span = TimeRange::new(lo, hi + pad - lo);
            let mut sound = match frames::open_sound(&file_of(&item)) {
                Ok(s) => s,
                // A missing or silent file leaves silence, as in the player.
                Err(AnalysisError::NotAvailable(m)) => return Err(AnalysisError::NotAvailable(m)),
                Err(_) => continue,
            };
            let source: Vec<f32> = frames::mono_samples(sound.as_mut(), span, rate, cancel, &mut |_| {})?
                .into_iter().map(|v| v as f32 / 32767.0).collect();
            if source.is_empty() { continue; }
            let first = ((a - range.start).as_seconds() * rate as f64).round() as usize;
            let last = (((b - range.start).as_seconds() * rate as f64).round() as usize).min(count);
            let fast = !clip.is_remapped();
            for (i, out) in mix.iter_mut().enumerate().take(last).skip(first) {
                let t = range.start + Time::seconds(i as f64 / rate as f64);
                let s = if fast { clip.source_start + (t - clip.start).scaled(clip.speed) } else { clip.source_time(t) };
                let at = (s - lo).as_seconds() * rate as f64;
                if at < 0.0 { continue; }
                let k = at.floor() as usize;
                if k + 1 >= source.len() { continue; }
                let f = (at - k as f64) as f32;
                *out += source[k] * (1.0 - f) + source[k + 1] * f;
            }
        }
    }
    Ok(mix)
}

/// Every word said on the timeline, in timeline time. `progress` 0…1.
pub fn transcribe_timeline(project: &Project, file_of: &dyn Fn(&MediaItem) -> PathBuf, recognizer: &mut dyn Recognizer,
                           cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<TranscribedWord>> {
    let duration = project.duration();
    let chunks = captions::transcription_chunks(duration, Time::seconds(PIECE_SECONDS), Time::seconds(OVERLAP_SECONDS));
    if chunks.is_empty() { return Ok(vec![]); }
    let mut pieces: Vec<(TranscriptionChunk, Vec<TranscribedWord>)> = vec![];
    for (n, chunk) in chunks.iter().enumerate() {
        cancel.check()?;
        let sound = timeline_sound(project, file_of, chunk.range, SAMPLE_RATE, cancel)?;
        // A silent piece needs no listening (the recogniser can make words of silence).
        let words = if sound.iter().all(|v| v.abs() < 1e-4) { vec![] } else {
            let samples: Vec<i16> = sound.iter().map(|v| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16).collect();
            recognizer.recognize(&samples, SAMPLE_RATE, cancel)?
        };
        pieces.push((*chunk, words));
        progress((n + 1) as f64 / chunks.len() as f64);
    }
    Ok(captions::merge_transcriptions(&pieces))
}

/// Listens to the whole timeline in the background and hands back the caption lines, timed to the timeline as it
/// was when this started. Put them on with `captions::add_captions(project, &lines, &style)` as one undo step
/// ("Add captions"). Fails with `NotAvailable` (no recogniser) or `Failed("No speech was found on the timeline.")`.
pub fn captions_job(project: Project, file_of: impl Fn(&MediaItem) -> PathBuf + Send + 'static, style: CaptionStyle) -> Job<Vec<TimedCaption>> {
    Job::spawn("Captions", move |cancel, progress| {
        let mut recognizer = platform_recognizer()?;
        let words = transcribe_timeline(&project, &file_of, recognizer.as_mut(), cancel, progress)?;
        let lines = captions::timed_caption_lines(&words, &style, project.settings.frame_rate);
        if lines.is_empty() { return Err(AnalysisError::Failed("No speech was found on the timeline.".into())); }
        Ok(lines)
    })
}

/// Every word said in one media file, timed in the file's own time (for its transcript), heard in the same
/// overlapping pieces as the timeline. `length`: the file's length.
pub fn transcribe_file(path: &Path, length: Time, recognizer: &mut dyn Recognizer, cancel: &Cancel,
                       progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<TranscribedWord>> {
    let chunks = captions::transcription_chunks(length, Time::seconds(PIECE_SECONDS), Time::seconds(OVERLAP_SECONDS));
    if chunks.is_empty() { return Ok(vec![]); }
    let mut sound = frames::open_sound(path)?;
    let mut pieces: Vec<(TranscriptionChunk, Vec<TranscribedWord>)> = vec![];
    for (n, chunk) in chunks.iter().enumerate() {
        cancel.check()?;
        let samples = frames::mono_samples(sound.as_mut(), chunk.range, SAMPLE_RATE, cancel, &mut |_| {})?;
        let words = if samples.iter().all(|v| v.unsigned_abs() < 4) { vec![] } else { recognizer.recognize(&samples, SAMPLE_RATE, cancel)? };
        pieces.push((*chunk, words));
        progress((n + 1) as f64 / chunks.len() as f64);
    }
    Ok(captions::merge_transcriptions(&pieces))
}

/// Transcripts of media files (id, file, length), made in the background one after the other, in the format the
/// iPad keeps (`editor_core::transcript::Transcript`). Files with no speech get an empty transcript, so they aren't
/// listened to again.
pub fn transcripts_job(files: Vec<(editor_core::Id, PathBuf, Time)>) -> Job<Vec<editor_core::transcript::Transcript>> {
    Job::spawn("Transcripts", move |cancel, progress| {
        let mut recognizer = platform_recognizer()?;
        let mut out = vec![];
        let count = files.len().max(1) as f64;
        for (n, (id, path, length)) in files.iter().enumerate() {
            let base = n as f64 / count;
            let words = transcribe_file(path, *length, recognizer.as_mut(), cancel, &mut |p| progress(base + p / count))?;
            let words = words.iter().map(|w| editor_core::transcript::TranscriptWord::new(&w.text, w.start, w.duration, w.confidence, None)).collect();
            // SAPI hears the language Windows' speech settings name; it doesn't say which, so none is written.
            out.push(editor_core::transcript::Transcript::new(*id, "", words, vec![]));
        }
        Ok(out)
    })
}

/// A WAV of 16-bit samples, one channel (what the recogniser reads).
pub fn write_wav_i16(path: &Path, samples: &[i16], rate: u32) -> std::io::Result<()> {
    let mut out = std::io::BufWriter::new(std::fs::File::create(path)?);
    let data = (samples.len() * 2) as u32;
    out.write_all(b"RIFF")?;
    out.write_all(&(36 + data).to_le_bytes())?;
    out.write_all(b"WAVEfmt ")?;
    out.write_all(&16u32.to_le_bytes())?;
    out.write_all(&1u16.to_le_bytes())?;
    out.write_all(&1u16.to_le_bytes())?;
    out.write_all(&rate.to_le_bytes())?;
    out.write_all(&(rate * 2).to_le_bytes())?;
    out.write_all(&2u16.to_le_bytes())?;
    out.write_all(&16u16.to_le_bytes())?;
    out.write_all(b"data")?;
    out.write_all(&data.to_le_bytes())?;
    let mut bytes = Vec::with_capacity(samples.len() * 2);
    for s in samples { bytes.extend_from_slice(&s.to_le_bytes()); }
    out.write_all(&bytes)?;
    out.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// "Hears" a word wherever the sound is loud, a tenth of a second long.
    struct Loud;

    impl Recognizer for Loud {
        fn recognize(&mut self, samples: &[i16], rate: u32, _: &Cancel) -> AnalysisResult<Vec<TranscribedWord>> {
            let mut words = vec![];
            let mut i = 0;
            while i < samples.len() {
                if samples[i].unsigned_abs() > 1000 {
                    words.push(TranscribedWord::new("word", Time::seconds(i as f64 / rate as f64), Time::seconds(0.1), 1.0));
                    i += rate as usize / 2;
                } else { i += 1; }
            }
            Ok(words)
        }
    }

    #[test]
    fn pieces_are_merged_on_the_timeline() {
        // No sound files (off Windows, nothing can be opened): the mix is silence and nothing is heard.
        let project = Project::new("Empty");
        let words = transcribe_timeline(&project, &|_| PathBuf::new(), &mut Loud, &Cancel::new(), &mut |_| {}).unwrap();
        assert!(words.is_empty());
        let mut loud = Loud;
        let samples: Vec<i16> = (0..32_000).map(|i| if (16_000..16_100).contains(&i) { 20_000 } else { 0 }).collect();
        let heard = loud.recognize(&samples, SAMPLE_RATE, &Cancel::new()).unwrap();
        assert_eq!(heard.len(), 1);
        assert_eq!(heard[0].start, Time::seconds(1.0));
    }

    #[test]
    fn wav_header() {
        let path = std::env::temp_dir().join(format!("destinova-speech-{}.wav", editor_core::Id::new()));
        write_wav_i16(&path, &[1, -1, 2], 16_000).unwrap();
        let bytes = std::fs::read(&path).unwrap();
        assert_eq!(bytes.len(), 44 + 6);
        assert_eq!(&bytes[36..40], b"data");
        assert_eq!(i16::from_le_bytes([bytes[46], bytes[47]]), -1);
        let _ = std::fs::remove_file(&path);
    }
}
