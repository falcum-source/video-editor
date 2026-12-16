//! Smart rendering on Windows (see smart.rs): the files' compressed pictures copied into the export with Media
//! Foundation (a source reader handing out the file's own samples, a sink writer taking them as they are), the
//! sound mixed and encoded as for any export. Everything is checked before anything is written: each stretch
//! begins on a key frame and ends on one (or at the end of its file), every file's stream is the export's codec and
//! can be joined to the others' (the same stream description), so a check that fails leaves the usual export.

use super::audio_only::{self, AudioExportSettings, AudioFormat, AudioSink};
use super::options::{AacBitrate, EncodeOptions, VideoSound};
use super::smart::{NotCopied, Segment};
use super::windows_media::MfMedia;
use super::windows_media::MfThread;
use super::windows_writer::{add_aac, memory_sample, open_sink};
use super::driver::CANCELLED;
use super::{Codec, ExportSettings, Shared};
use crate::export::driver::Media;
use editor_core::{Project, Time};
use std::path::Path;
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

/// Copies the export's pictures and encodes its sound into `output`, when it can be done exactly. Err(why) when
/// it can't (nothing is written then): the caller exports the usual way.
pub(super) fn run(project: &Project, folder: &Path, output: &Path, settings: &ExportSettings, options: &EncodeOptions,
                  segments: &[Segment], shared: &Shared) -> Result<Result<(), String>, NotCopied> {
    let _mf = MfThread::new()?;
    let want = match settings.codec { Codec::H264 => MFVideoFormat_H264, Codec::Hevc => MFVideoFormat_HEVC, Codec::Av1 => return Err("AV1".into()) };
    // The streams: all the export's codec, all joinable.
    let mut signature = None;
    for s in segments {
        let p = Packets::open(&s.path).map_err(|e| format!("can't read {} as it is ({})", s.path.display(), e.message()))?;
        let sig = p.signature().ok_or("a file's stream has no description")?;
        if sig.0 != want { return Err("a file isn't in the export's codec".into()); }
        match &signature {
            None => signature = Some((sig, p.native.clone())),
            Some((first, _)) if *first != sig => return Err("the files' streams were encoded differently".into()),
            _ => {}
        }
    }
    let Some((_, native)) = signature else { return Err("nothing to copy".into()) };
    let frame = settings.frame_rate.frame();
    for s in segments { check(s, frame)?; }

    // From here on the export is copied.
    *shared.encoder_slot().lock() = Some("Copied from the source files (no re-encoding)".into());
    let result = (|| -> Result<(), String> {
        let fail = |e: windows::core::Error| format!("Couldn't write the video file: {}", e.message());
        let sink = open_sink(output, false, None).map_err(fail)?;
        // SAFETY: the stream is added with the files' own type and given samples of that type (passed through).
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
        let total: f64 = segments.iter().map(|s| s.source.duration.as_seconds()).sum::<f64>().max(1e-6);
        let mut done = 0.0;
        for s in segments {
            let p = Packets::open(&s.path).map_err(fail)?;
            p.seek(s.source.start).map_err(fail)?;
            let (start, end) = (hns(s.source.start), hns(s.source.end()));
            let half = hns(Time(frame.0 / 2));
            let shift = hns(s.at) - start;
            while let Some((sample, t, key)) = p.next().map_err(fail)? {
                if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
                if t >= end - half && key { break; }
                // SAFETY: re-timing a sample we hold, then handing it to the writer.
                unsafe {
                    sample.SetSampleTime(t + shift).map_err(fail)?;
                    sink.WriteSample(video, &sample).map_err(fail)?;
                }
                shared.set_progress((0.3 * (done + (t - start) as f64 / 1e7) / total) as f32);
            }
            done += s.source.duration.as_seconds();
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
