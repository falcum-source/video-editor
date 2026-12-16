//! Smart rendering on Windows (see smart.rs): the files' compressed pictures copied into the export with Media
//! Foundation (a source reader handing out the file's own samples, a sink writer taking them as they are), the
//! stretches that can't be copied encoded the usual way into files of their own and their samples joined in the
//! same way, the sound mixed and encoded as for any export. Everything is checked before anything is written: each
//! copied stretch begins on a key frame and ends on one (or at the end of its file), and every stream is the
//! export's codec, so a check that fails leaves the usual export.
//!
//! Joined streams that were encoded differently (an encoded stretch between copied ones, two cameras) are one
//! H.264 stream in the file: each key frame from a stream other than the first carries its own parameter sets, as
//! a camera's stream does when it changes settings, so players decode it with the right ones.

use super::audio_only::{self, AudioExportSettings, AudioFormat, AudioSink};
use super::options::{AacBitrate, EncodeOptions, VideoSound};
use super::smart::{self, KeyFrames, NotCopied, Part, Segment};
use super::windows_media::MfMedia;
use super::windows_media::MfThread;
use super::windows_writer::{add_aac, memory_sample, open_sink};
use super::driver::CANCELLED;
use super::{Codec, ExportSettings, Shared};
use crate::export::driver::Media;
use editor_core::{Project, Time, TimeRange};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;
use windows::core::HSTRING;
use windows::Win32::Media::MediaFoundation::*;

const VIDEO: u32 = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;

fn hns(t: Time) -> i64 { super::plan::to_100ns(t) }

/// A file's video stream as it is stored, not decoded.
struct Packets {
    reader: IMFSourceReader,
    native: IMFMediaType,
}

impl Packets {
    fn open(path: &Path) -> windows::core::Result<Packets> {
        // SAFETY: a source reader over a file, asked for the video stream's own (compressed) type.
        unsafe {
            let reader = MFCreateSourceReaderFromURL(&HSTRING::from(path), None)?;
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
            reader.SetStreamSelection(VIDEO, true)?;
            let native = reader.GetNativeMediaType(VIDEO, 0)?;
            reader.SetCurrentMediaType(VIDEO, None, &native)?;
            Ok(Packets { reader, native })
        }
    }

    fn seek(&self, t: Time) -> windows::core::Result<()> {
        use windows::Win32::System::Com::StructuredStorage::PROPVARIANT;
        use windows::Win32::System::Variant::VT_I8;
        let mut at = PROPVARIANT::default();
        // SAFETY: a 64-bit time in a PROPVARIANT, as the source reader takes it (GUID_NULL: 100 ns units).
        unsafe {
            let v = &mut *at.Anonymous.Anonymous;
            v.vt = VT_I8;
            v.Anonymous.hVal = hns(t).max(0);
            self.reader.SetCurrentPosition(&windows::core::GUID::zeroed(), &at)
        }
    }

    /// The next sample in decoding order with its time and whether it is a key frame; None at the end.
    fn next(&self) -> windows::core::Result<Option<(IMFSample, i64, bool)>> {
        for _ in 0..10_000 {
            let (mut flags, mut time, mut sample) = (0u32, 0i64, None);
            // SAFETY: out-pointers to locals.
            unsafe { self.reader.ReadSample(VIDEO, 0, None, Some(&mut flags), Some(&mut time), Some(&mut sample))?; }
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(windows::core::Error::empty()); }
            if let Some(s) = sample {
                // SAFETY: an attribute read on a sample we hold.
                let key = unsafe { s.GetUINT32(&MFSampleExtension_CleanPoint) }.unwrap_or(0) != 0;
                return Ok(Some((s, time, key)));
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { return Ok(None); }
        }
        Ok(None)
    }

    /// The codec and the stream's description (the parameter sets players need), to tell whether streams join.
    fn signature(&self) -> Option<(windows::core::GUID, Vec<u8>)> {
        // SAFETY: attribute reads on a media type we hold.
        unsafe {
            let subtype = self.native.GetGUID(&MF_MT_SUBTYPE).ok()?;
            let mut size = 0u32;
            let header = match self.native.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) {
                Ok(n) => {
                    size = n;
                    let mut blob = vec![0u8; n as usize];
                    self.native.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut blob, Some(&mut size)).ok()?;
                    blob
                }
                Err(_) => vec![],
            };
            let _ = size;
            Some((subtype, header))
        }
    }
}

/// What copying a stretch would take: its samples' decoding-order run from the key frame at its start to the key
/// frame at (or the end of the file after) its end. Err when it can't be copied exactly.
fn check(segment: &Segment, frame: Time) -> Result<(), NotCopied> {
    let name = segment.path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let p = Packets::open(&segment.path).map_err(|e| format!("{name} can't be read as it is ({})", e.message()))?;
    p.seek(segment.source.start).map_err(|e| e.message())?;
    let half = hns(Time(frame.0 / 2));
    let (start, end) = (hns(segment.source.start), hns(segment.source.end()));
    match p.next().map_err(|e| e.message())? {
        Some((_, t, true)) if (t - start).abs() <= half => {}
        _ => return Err(format!("a cut in {name} isn't on a key frame")),
    }
    loop {
        match p.next().map_err(|e| e.message())? {
            None => return Ok(()),
            Some((_, t, key)) if t >= end - half => {
                return if key && (t - end).abs() <= half { Ok(()) } else { Err(format!("a cut in {name} isn't on a key frame")) };
            }
            Some(_) => {}
        }
    }
}

/// A file's key frames, read from its own samples (quick: nothing is decoded).
fn key_frames(path: &Path) -> Result<KeyFrames, NotCopied> {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let p = Packets::open(path).map_err(|e| format!("{name} can't be read as it is ({})", e.message()))?;
    let (mut times, mut length) = (vec![], 0i64);
    while let Some((sample, t, key)) = p.next().map_err(|e| e.message())? {
        if key { times.push(super::plan::from_100ns(t)); }
        // SAFETY: an attribute read on a sample we hold.
        let d = unsafe { sample.GetSampleDuration() }.unwrap_or(0);
        length = length.max(t + d);
    }
    Ok(KeyFrames { times, length: super::plan::from_100ns(length) })
}

/// `sample` with `units` (parameter sets) before it, written the way it is.
fn with_units(sample: &IMFSample, units: &[&[u8]]) -> windows::core::Result<IMFSample> {
    // SAFETY: the sample's own buffer, locked while it is read and unlocked after; a new sample of the same time.
    unsafe {
        let buffer = sample.ConvertToContiguousBuffer()?;
        let (mut data, mut len) = (std::ptr::null_mut(), 0u32);
        buffer.Lock(&mut data, None, Some(&mut len))?;
        let bytes = std::slice::from_raw_parts(data, len as usize);
        let head = smart::framed_like(bytes, units);
        let time = sample.GetSampleTime().unwrap_or(0);
        let duration = sample.GetSampleDuration().unwrap_or(0);
        let out = memory_sample(head.len() + bytes.len(), |d| {
            d[..head.len()].copy_from_slice(&head);
            d[head.len()..].copy_from_slice(bytes);
            true
        }, time, duration);
        buffer.Unlock()?;
        let out = out?;
        out.SetUINT32(&MFSampleExtension_CleanPoint, 1)?;
        Ok(out)
    }
}

/// The encoded stretches' files, deleted however the export ends.
struct Temporary(Vec<PathBuf>);

impl Drop for Temporary {
    fn drop(&mut self) {
        for p in &self.0 { let _ = std::fs::remove_file(p); }
    }
}

/// Encodes `range` of the timeline the usual way, without sound, into `path`: the encoder's name, or why not.
/// Progress goes into `shared` between `from` and `from + share`; cancelling `shared` stops it.
#[allow(clippy::too_many_arguments)]
fn encode_part(project: &Project, folder: &Path, path: &Path, settings: &ExportSettings, options: &EncodeOptions, range: TimeRange,
               shared: &Shared, (from, share): (f32, f32)) -> Result<Option<String>, String> {
    let part = Shared::default();
    let settings = ExportSettings { range: Some(range), ..*settings };
    let options = EncodeOptions { sound: VideoSound::Off, ..*options };
    std::thread::scope(|scope| {
        let job = scope.spawn(|| super::encode(project, folder, path, settings, options, &part));
        while !job.is_finished() {
            if shared.is_cancelled() { part.cancel(); }
            shared.set_progress(from + part.progress() * share);
            std::thread::sleep(Duration::from_millis(30));
        }
        job.join().unwrap_or_else(|_| Err("the encoder stopped".into()))
    })?;
    let name = part.encoder_slot().lock().clone();
    Ok(name)
}

/// Copies what can be copied of the export's pictures, encodes the rest, and encodes its sound, into `output`.
/// Err(why) when it can't be done this way (nothing is written then): the caller exports the usual way.
pub(super) fn run(project: &Project, folder: &Path, output: &Path, settings: &ExportSettings, options: &EncodeOptions,
                  parts: Vec<Part>, shared: &Shared) -> Result<Result<(), String>, NotCopied> {
    let _mf = MfThread::new()?;
    let want = match settings.codec { Codec::H264 => MFVideoFormat_H264, Codec::Hevc => MFVideoFormat_HEVC, Codec::Av1 => return Err("AV1".into()) };
    let range = settings.resolved_range(project).ok_or("the export is empty")?;
    let frame = settings.frame_rate.frame();
    // Each copy cut down to its file's key frames.
    let mut known: HashMap<PathBuf, (Vec<Time>, Time)> = HashMap::new();
    let parts = smart::fit(parts, range.start, settings.frame_rate, &mut |path| {
        if !known.contains_key(path) {
            let k = key_frames(path)?;
            known.insert(path.to_path_buf(), (k.times, k.length));
        }
        let (times, length) = known[path].clone();
        Ok(KeyFrames { times, length })
    })?;
    // The copied streams: all the export's codec. The first one's description is the file's.
    let mut stream: Option<(IMFMediaType, Vec<u8>)> = None;
    let mut joined = false;
    for part in &parts {
        let Part::Copy(s) = part else { joined = true; continue };
        let p = Packets::open(&s.path).map_err(|e| format!("can't read {} as it is ({})", s.path.display(), e.message()))?;
        let (subtype, header) = p.signature().ok_or("a file's stream has no description")?;
        if subtype != want { return Err("a file isn't in the export's codec".into()); }
        match &stream {
            None => stream = Some((p.native.clone(), header)),
            Some((_, first)) if *first != header => joined = true,
            _ => {}
        }
    }
    let Some((native, header)) = stream else { return Err("nothing to copy".into()) };
    // Joining streams that were encoded differently is done for H.264 only (checked by the self-test).
    if joined && settings.codec != Codec::H264 { return Err("only H.264 is copied in part".into()); }
    for part in &parts {
        if let Part::Copy(s) = part { check(s, frame)?; }
    }

    let result = (|| -> Result<(), String> {
        // The stretches to encode, each into a file of its own next to the export.
        let encoded: f64 = parts.iter().filter(|p| matches!(p, Part::Encode { .. })).map(|p| p.duration().as_seconds()).sum();
        let total: f64 = parts.iter().map(|p| p.duration().as_seconds()).sum::<f64>().max(1e-6);
        let mut temporary = Temporary(vec![]);
        let mut encoder = None;
        let mut progress = 0.0f32;
        for (i, part) in parts.iter().enumerate() {
            let Part::Encode { range, .. } = part else { continue };
            let path = output.with_extension(format!("part{i}.mp4"));
            temporary.0.push(path.clone());
            let share = 0.6 * (range.duration.as_seconds() / encoded.max(1e-6)) as f32;
            let name = encode_part(project, folder, &path, settings, options, *range, shared, (progress, share))?;
            encoder = encoder.or(name);
            progress += share;
            if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
        }
        *shared.encoder_slot().lock() = Some(match &encoder {
            None => "Copied from the source files (no re-encoding)".into(),
            Some(e) => format!("Copied from the source files where it could be ({:.1} of {total:.1} s), the rest encoded: {e}", total - encoded),
        });

        let fail = |e: windows::core::Error| format!("Couldn't write the video file: {}", e.message());
        let sink = open_sink(output, false, None).map_err(fail)?;
        // SAFETY: the stream is added with the first file's own type and given samples of that codec (passed through).
        let video = unsafe {
            let v = sink.AddStream(&native).map_err(fail)?;
            sink.SetInputMediaType(v, &native, None).map_err(fail)?;
            v
        };
        // As the usual export: the rate asked for, else the quality's.
        let rate = match options.sound {
            VideoSound::Aac(r) => r,
            _ => if settings.audio_bytes_per_second() >= 24_000 { AacBitrate::Kbps192 } else { AacBitrate::Kbps128 },
        };
        let audio = add_aac(&sink, rate.bytes_per_second()).map_err(fail)?;
        unsafe { sink.BeginWriting() }.map_err(fail)?;
        let half = hns(Time(frame.0 / 2));
        let mut temps = temporary.0.iter();
        let mut done = 0.0;
        for part in &parts {
            let (p, start, end, shift) = match part {
                Part::Copy(s) => {
                    let p = Packets::open(&s.path).map_err(fail)?;
                    p.seek(s.source.start).map_err(fail)?;
                    (p, hns(s.source.start), hns(s.source.end()), hns(s.at) - hns(s.source.start))
                }
                Part::Encode { range, at } => {
                    let path = temps.next().ok_or("an encoded stretch is missing")?;
                    let p = Packets::open(path).map_err(fail)?;
                    match p.signature() {
                        Some((subtype, _)) if subtype == want => {}
                        _ => return Err("an encoded stretch came out in another codec".into()),
                    }
                    (p, 0, hns(range.duration), hns(*at))
                }
            };
            // A stream other than the file's: its parameter sets before each of its key frames.
            let own = p.signature().map(|s| s.1).unwrap_or_default();
            let units: Vec<&[u8]> = if own != header { smart::parameter_sets(&own) } else { vec![] };
            while let Some((sample, t, key)) = p.next().map_err(fail)? {
                if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
                // A copy ends on the key frame at its end; an encoded stretch's file ends with it.
                if t >= end - half && (key || matches!(part, Part::Encode { .. })) { break; }
                let sample = if key && !units.is_empty() { with_units(&sample, &units).map_err(fail)? } else { sample };
                // SAFETY: re-timing a sample we hold, then handing it to the writer.
                unsafe {
                    sample.SetSampleTime(t + shift).map_err(fail)?;
                    sink.WriteSample(video, &sample).map_err(fail)?;
                }
                shared.set_progress(0.6 + (0.1 * (done + (t - start) as f64 / 1e7) / total) as f32);
            }
            done += part.duration().as_seconds();
        }
        // The sound: the export's own mix, into the same file.
        let file = Box::new(SoundInto { sink, stream: audio, written: 0, pcm: vec![], bytes: vec![] });
        let audio_settings = AudioExportSettings { format: AudioFormat::M4a(rate), range: settings.range, loudness_target: settings.loudness_target };
        let mut media = MfMedia::new()?;
        let mut open = |p: &Path, f: Time| media.sound(p, f);
        audio_only::render(project, folder, &mut open, &audio_settings, file, shared)
    })();
    Ok(result)
}

/// The export's sound, encoded into the copied file's sound stream.
struct SoundInto {
    sink: IMFSinkWriter,
    stream: u32,
    written: i64,
    pcm: Vec<i16>,
    bytes: Vec<u8>,
}

impl AudioSink for SoundInto {
    fn write(&mut self, stereo: &[f32]) -> Result<(), String> {
        let frames = (stereo.len() / 2) as i64;
        if frames == 0 { return Ok(()); }
        super::sound::to_pcm16(&stereo[..frames as usize * 2], &mut self.pcm);
        self.bytes.clear();
        self.bytes.extend(self.pcm.iter().flat_map(|s| s.to_le_bytes()));
        let t0 = super::plan::sample_to_100ns(self.written);
        let t1 = super::plan::sample_to_100ns(self.written + frames);
        let bytes = &self.bytes;
        let sample = memory_sample(bytes.len(), |d| { d.copy_from_slice(bytes); true }, t0, t1 - t0)
            .map_err(|e| format!("The sound encoder failed: {}", e.message()))?;
        // SAFETY: a sample of the stream's input type, handed to the writer.
        unsafe { self.sink.WriteSample(self.stream, &sample) }.map_err(|e| format!("The sound encoder failed: {}", e.message()))?;
        self.written += frames;
        Ok(())
    }

    fn finish(self: Box<Self>) -> Result<(), String> {
        // SAFETY: finishing the writer we made.
        unsafe { self.sink.Finalize() }.map_err(|e| format!("Couldn't finish the video file: {}", e.message()))
    }
}
