//! Reversed copies of media files, for reversed clips (`Clip.reversed`), as on the iPad (ReverseProxy.swift).
//! Decoders only play forwards, and decoding compressed video backwards frame by frame is far too slow to play, so
//! a reversed clip plays from a copy whose picture and sound run backwards. Time `t` in the copy is `length - t` in
//! the original.
//!
//! The copies live in the project's folder (`Cache\Reversed`) and are kept for next time. The picture keeps the
//! iPad's `-reversed.mov` name (H.264 in MPEG-4 inside); the sound is a 32-bit float WAV (`-reversed.wav`) where
//! the iPad writes a CAF, which Windows can't read.

use super::frames::{self, FrameRequest, FrameSource, Picture, SoundSource, VideoSettings, VideoSink};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use super::proxies::ProxyPolicy;
use editor_core::{MediaItem, MediaKind, Time, TimeRange};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

/// Most memory spent on decoded frames held at once (they are written out backwards a stretch at a time).
pub const FRAME_BUDGET: usize = 192 * 1024 * 1024;

/// Where a media file's reversed copies go: the project folder's `Cache\Reversed`, named after the file (so a
/// relinked file gets copies of its own). `media_folder` is the project's media folder.
pub fn reversed_paths(file_name: &str, media_folder: &Path) -> (PathBuf, PathBuf) {
    let folder = media_folder.parent().unwrap_or(media_folder).join("Cache").join("Reversed");
    let base = Path::new(file_name).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| file_name.to_string());
    (folder.join(format!("{base}-reversed.mov")), folder.join(format!("{base}-reversed.wav")))
}

/// Seconds of frames decoded at once, so they stay within the budget (0.2…2 s).
pub fn stretch(width: u32, height: u32, frames_per_second: f64) -> Time {
    let per_frame = width as f64 * height as f64 * 1.5;
    let rate = if frames_per_second > 0.0 { frames_per_second } else { 30.0 };
    Time::seconds((FRAME_BUDGET as f64 / per_frame.max(1.0) / rate).clamp(0.2, 2.0))
}

/// The reversed picture: decoded a stretch at a time from the end, each stretch's frames written last first. A
/// frame shown from `t` for `d` in the original is shown from `length - t - d` in the copy. `progress` 0…1.
pub fn reverse_video(source: &mut dyn FrameSource, length: Time, sink: &mut dyn VideoSink, cancel: &Cancel,
                     progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
    let info = source.info();
    let last = if info.duration > Time::ZERO { info.duration.min(length) } else { length };
    if last <= Time::ZERO { return Err(AnalysisError::NoVideo); }
    let window = stretch(info.width, info.height, 1.0 / info.frame_len.as_seconds().max(1e-6));
    let range = TimeRange::new(Time::ZERO, last);
    // The start of the frame after the one being written: the end of the frame shown before it in the copy.
    let mut after = last;
    let mut first_shown = last;
    let mut any = false;
    frames::for_each_frame_backwards(source, range, window, cancel, |frame: Picture| {
        let duration = after - frame.time;
        if duration <= Time::ZERO { return Ok(true); }
        after = frame.time;
        first_shown = frame.time;
        sink.write(&frame, length - frame.time - duration, duration)?;
        any = true;
        progress(frames::fraction(last - frame.time, range));
        Ok(true)
    })?;
    if !any { return Err(AnalysisError::NoVideo); }
    sink.finish(length - first_shown)?;
    progress(1.0);
    Ok(())
}

/// The reversed sound as 32-bit float samples: decoded forwards into a scratch file, then read back from its end
/// into a WAV. The copy is exactly `length` long (silence where the original's sound is shorter). `progress` 0…1.
pub fn reverse_audio(source: &mut dyn SoundSource, length: Time, destination: &Path, cancel: &Cancel,
                     progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
    let rate = source.rate();
    let channels = source.channels().clamp(1, 8);
    if rate == 0 { return Err(AnalysisError::Unreadable("The sound has no sample rate.".into())); }
    let total = (length.as_seconds() * rate as f64).floor() as u64;
    if total == 0 { return Err(AnalysisError::Unreadable("The sound is empty.".into())); }
    let frame_bytes = (channels * 4) as u64;
    let failed = |e: std::io::Error| AnalysisError::Failed(e.to_string());

    // Forwards into the scratch file, the first sample at time zero.
    let scratch = destination.with_extension("forward");
    let mut out = std::fs::File::create(&scratch).map_err(failed)?;
    let outcome = (|| -> AnalysisResult<()> {
        let mut written: u64 = 0;
        let mut bytes = Vec::new();
        source.seek(Time::ZERO)?;
        while let Some(chunk) = source.next_chunk()? {
            cancel.check()?;
            let at = (chunk.start.as_seconds() * rate as f64).round().max(0.0) as u64;
            if at > written {
                // A gap (or a late first sample): silence.
                let gap = at.min(total) - written;
                out.write_all(&vec![0u8; (gap * frame_bytes) as usize]).map_err(failed)?;
                written += gap;
            }
            let given = chunk.samples.len() / source.channels().max(1);
            let skip = written.saturating_sub(at) as usize;
            let keep = (given.saturating_sub(skip) as u64).min(total - written) as usize;
            if keep == 0 { if written >= total { break; } continue; }
            bytes.clear();
            let src_channels = source.channels().max(1);
            for frame in chunk.samples.chunks_exact(src_channels).skip(skip).take(keep) {
                for c in 0..channels { bytes.extend_from_slice(&frame.get(c).copied().unwrap_or(0.0).to_le_bytes()); }
            }
            out.write_all(&bytes).map_err(failed)?;
            written += keep as u64;
            progress(0.5 * written as f64 / total as f64);
        }
        if written < total { out.write_all(&vec![0u8; ((total - written) * frame_bytes) as usize]).map_err(failed)?; }
        out.flush().map_err(failed)?;

        // Backwards into the copy.
        let mut input = std::fs::File::open(&scratch).map_err(failed)?;
        let mut wav = std::io::BufWriter::new(std::fs::File::create(destination).map_err(failed)?);
        write_float_wav_header(&mut wav, rate, channels as u16, total).map_err(failed)?;
        let piece: u64 = 65_536;
        let mut end = total;
        let mut data = Vec::new();
        let mut flipped = Vec::new();
        while end > 0 {
            cancel.check()?;
            let start = end.saturating_sub(piece);
            let count = (end - start) as usize;
            input.seek(SeekFrom::Start(start * frame_bytes)).map_err(failed)?;
            data.resize(count * frame_bytes as usize, 0);
            input.read_exact(&mut data).map_err(failed)?;
            flipped.clear();
            for frame in data.chunks_exact(frame_bytes as usize).rev() { flipped.extend_from_slice(frame); }
            wav.write_all(&flipped).map_err(failed)?;
            end = start;
            progress(0.5 + 0.5 * (total - end) as f64 / total as f64);
        }
        wav.flush().map_err(failed)?;
        Ok(())
    })();
    drop(out);
    let _ = std::fs::remove_file(&scratch);
    if outcome.is_err() { let _ = std::fs::remove_file(destination); }
    outcome
}

/// The header of a WAV of 32-bit float samples (format 3, with the `fact` chunk the format asks for).
pub fn write_float_wav_header(out: &mut impl Write, rate: u32, channels: u16, frames: u64) -> std::io::Result<()> {
    let data_bytes = frames * channels as u64 * 4;
    let riff = 4 + (8 + 18) + (8 + 4) + 8 + data_bytes;
    out.write_all(b"RIFF")?;
    out.write_all(&(riff.min(u32::MAX as u64) as u32).to_le_bytes())?;
    out.write_all(b"WAVEfmt ")?;
    out.write_all(&18u32.to_le_bytes())?;
    out.write_all(&3u16.to_le_bytes())?;
    out.write_all(&channels.to_le_bytes())?;
    out.write_all(&rate.to_le_bytes())?;
    out.write_all(&(rate * channels as u32 * 4).to_le_bytes())?;
    out.write_all(&(channels * 4).to_le_bytes())?;
    out.write_all(&32u16.to_le_bytes())?;
    out.write_all(&0u16.to_le_bytes())?;
    out.write_all(b"fact")?;
    out.write_all(&4u32.to_le_bytes())?;
    out.write_all(&(frames.min(u32::MAX as u64) as u32).to_le_bytes())?;
    out.write_all(b"data")?;
    out.write_all(&(data_bytes.min(u32::MAX as u64) as u32).to_le_bytes())
}

/// The reversed copies made of one file.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ReversedCopies {
    pub video: Option<PathBuf>,
    pub audio: Option<PathBuf>,
}

/// Makes the reversed copies of a media item in the background (picture for video, sound when it has sound),
/// replacing older ones. `path` is the original file, `media_folder` the project's media folder. A copy is written
/// under a temporary name and renamed when done, so a cut-short one is never taken for finished.
pub fn reverse_job(item: &MediaItem, path: PathBuf, media_folder: &Path) -> Job<ReversedCopies> {
    let (video_path, audio_path) = reversed_paths(&item.file_name, media_folder);
    let wants_video = item.kind == MediaKind::Video;
    let wants_audio = item.has_audio || item.kind == MediaKind::Audio;
    let length = item.duration;
    Job::spawn("Reverse", move |cancel, progress| {
        if let Some(folder) = video_path.parent() { std::fs::create_dir_all(folder).map_err(|e| AnalysisError::Failed(e.to_string()))?; }
        let mut copies = ReversedCopies::default();
        let video_share = if wants_video && wants_audio { 0.8 } else { 1.0 };
        if wants_video {
            let mut source = frames::open_video(&path, FrameRequest { long_side: None, exact: None, upright: false })?;
            let info = source.info();
            let fps = 1.0 / info.frame_len.as_seconds().max(1e-6);
            let settings = VideoSettings {
                width: info.width & !1, height: info.height & !1, frames_per_second: fps,
                // As the iPad: 0.3 bits a pixel a frame, a key frame every second.
                bits_per_second: (info.width as f64 * info.height as f64 * fps * 0.3).min(u32::MAX as f64) as u32,
                key_frame_interval: ProxyPolicy::key_frame_interval(fps) * 2,
                rotation: info.rotation,
            };
            let partial = video_path.with_extension("partial.mov");
            let mut sink = frames::create_video(&partial, settings)?;
            let made = reverse_video(source.as_mut(), length, sink.as_mut(), cancel, &mut |p| progress(p * video_share));
            drop(sink);
            finish(made, &partial, &video_path)?;
            copies.video = Some(video_path.clone());
        }
        if wants_audio {
            let mut sound = frames::open_sound(&path)?;
            let partial = audio_path.with_extension("partial.wav");
            let made = reverse_audio(sound.as_mut(), length, &partial, cancel, &mut |p| progress(video_share + p * (1.0 - video_share)));
            finish(made, &partial, &audio_path)?;
            copies.audio = Some(audio_path.clone());
        }
        Ok(copies)
    })
}

fn finish(made: AnalysisResult<()>, partial: &Path, finished: &Path) -> AnalysisResult<()> {
    if let Err(e) = made {
        let _ = std::fs::remove_file(partial);
        return Err(e);
    }
    let _ = std::fs::remove_file(finished);
    std::fs::rename(partial, finished).map_err(|e| AnalysisError::Failed(e.to_string()))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::analysis::frames::{SoundChunk, VecSink, VecSource};

    /// Sound given in advance, in chunks.
    pub struct VecSound { pub rate: u32, pub channels: usize, pub chunks: Vec<SoundChunk>, pub next: usize }

    impl SoundSource for VecSound {
        fn rate(&self) -> u32 { self.rate }
        fn channels(&self) -> usize { self.channels }
        fn seek(&mut self, t: Time) -> AnalysisResult<()> {
            self.next = self.chunks.iter().rposition(|c| c.start <= t).unwrap_or(0);
            Ok(())
        }
        fn next_chunk(&mut self) -> AnalysisResult<Option<SoundChunk>> {
            let c = self.chunks.get(self.next).cloned();
            self.next += 1;
            Ok(c)
        }
    }

    #[test]
    fn names_follow_the_ipad() {
        let (v, a) = reversed_paths("Beach Day.MOV", Path::new("/p/My.destinova/Media"));
        assert_eq!(v, Path::new("/p/My.destinova/Cache/Reversed/Beach Day-reversed.mov"));
        assert_eq!(a, Path::new("/p/My.destinova/Cache/Reversed/Beach Day-reversed.wav"));
        assert!((stretch(3840, 2160, 30.0).as_seconds() - 201_326_592.0 / 12_441_600.0 / 30.0).abs() < 1e-6);
        assert_eq!(stretch(320, 240, 30.0), Time::seconds(2.0));
        assert_eq!(stretch(8000, 8000, 120.0), Time::seconds(0.2));
    }

    #[test]
    fn frames_come_out_last_first_at_mirrored_times() {
        let gap = Time(Time::PER_SECOND / 25);
        let frames: Vec<Picture> = (0..50).map(|i| Picture { width: 2, height: 2, rgba: vec![i as u8; 16], time: Time(gap.0 * i), duration: gap }).collect();
        let length = Time(gap.0 * 50);
        let mut source = VecSource::new(frames);
        let mut sink = VecSink::default();
        let mut seen = vec![];
        reverse_video(&mut source, length, &mut sink, &Cancel::new(), &mut |p| seen.push(p)).unwrap();
        assert_eq!(sink.written.len(), 50);
        for (k, (picture, time, duration)) in sink.written.iter().enumerate() {
            assert_eq!(picture.rgba[0] as usize, 49 - k);
            assert_eq!(*time, Time(gap.0 * k as i64));
            assert_eq!(*duration, gap);
        }
        assert_eq!(sink.end, Some(length));
        assert!(seen.windows(2).all(|w| w[0] <= w[1]) && *seen.last().unwrap() == 1.0);
    }

    #[test]
    fn sound_runs_backwards_and_is_exactly_as_long() {
        // One second at 1000 Hz, stereo; left counts up, right is minus left. A late first chunk and a short end.
        let rate = 1000;
        let chunk = |from: usize, n: usize| SoundChunk {
            start: Time::seconds(from as f64 / rate as f64),
            samples: (from..from + n).flat_map(|i| [i as f32, -(i as f32)]).collect(),
        };
        let mut sound = VecSound { rate, channels: 2, chunks: vec![chunk(10, 400), chunk(410, 400)], next: 0 };
        let folder = std::env::temp_dir().join(format!("destinova-reverse-{}", editor_core::Id::new()));
        std::fs::create_dir_all(&folder).unwrap();
        let wav = folder.join("x-reversed.wav");
        reverse_audio(&mut sound, Time::seconds(1.0), &wav, &Cancel::new(), &mut |_| {}).unwrap();
        let bytes = std::fs::read(&wav).unwrap();
        assert_eq!(&bytes[0..4], b"RIFF");
        let data = &bytes[58..];
        assert_eq!(data.len(), 1000 * 2 * 4);
        let sample = |i: usize, c: usize| f32::from_le_bytes(data[(i * 2 + c) * 4..(i * 2 + c) * 4 + 4].try_into().unwrap());
        // Copy sample k is original sample 999 - k: silence first (the original's end had none).
        assert_eq!(sample(0, 0), 0.0);
        assert_eq!(sample(999 - 809, 0), 809.0);
        assert_eq!(sample(999 - 10, 0), 10.0);
        assert_eq!(sample(999 - 10, 1), -10.0);
        assert_eq!(sample(999 - 5, 0), 0.0);
        assert!(!folder.join("x-reversed.forward").exists());
        let _ = std::fs::remove_dir_all(&folder);
    }
}
