//! Making proxies with Media Foundation: reading a file's traits, then decoding it at the proxy's size and writing
//! every frame again with the same times into an H.264 file.

use super::reader::{frame_len, open_reader, MfFrameSource};
use super::unreadable;
use crate::analysis::frames::{self, FrameRequest, FrameSource, VideoSettings};
use crate::analysis::job::{AnalysisError, AnalysisResult, Cancel};
use crate::analysis::proxies::{ProxyMaker, ProxyPolicy, VideoCodecFamily, VideoTraits};
use editor_core::Time;
use std::path::Path;
use windows::Win32::Media::MediaFoundation::*;

pub struct MfProxyMaker;

/// ProRes's four-character codes (the first part of its Media Foundation subtype).
const PRORES: [&[u8; 4]; 6] = [b"apco", b"apcs", b"apcn", b"apch", b"ap4h", b"ap4x"];

impl ProxyMaker for MfProxyMaker {
    fn traits(&self, source: &Path) -> AnalysisResult<VideoTraits> {
        let reader = open_reader(source, false, None).map_err(unreadable(source))?;
        // SAFETY: reads on a reader we own.
        unsafe {
            let native = reader.GetNativeMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32, 0).map_err(|_| AnalysisError::NoVideo)?;
            let (width, height) = super::unpack(native.GetUINT64(&MF_MT_FRAME_SIZE).map_err(unreadable(source))?);
            let subtype = native.GetGUID(&MF_MT_SUBTYPE).map_err(unreadable(source))?;
            let codec = if subtype == MFVideoFormat_H264 || subtype == MFVideoFormat_H264_ES {
                VideoCodecFamily::H264
            } else if subtype == MFVideoFormat_HEVC || subtype == MFVideoFormat_HEVC_ES {
                VideoCodecFamily::Hevc
            } else if PRORES.iter().any(|c| u32::from_le_bytes(**c) == subtype.data1) {
                VideoCodecFamily::Prores
            } else {
                VideoCodecFamily::Other
            };
            // HEVC's Main 10 profile (2), or a 10-bit picture format, means more than 8 bits.
            let profile = native.GetUINT32(&MF_MT_MPEG2_PROFILE).unwrap_or(0);
            let ten_bit = (codec == VideoCodecFamily::Hevc && profile == eAVEncH265VProfile_Main_420_10.0 as u32)
                || subtype == MFVideoFormat_P010 || subtype == MFVideoFormat_P016;
            let len = frame_len(&native);
            let duration = super::reader::duration(&reader);
            let bits = native.GetUINT32(&MF_MT_AVG_BITRATE).ok().filter(|b| *b > 0).map(|b| b as f64).unwrap_or_else(|| {
                // Unknown: the whole file's data rate is near enough (the picture is most of it).
                let bytes = std::fs::metadata(source).map(|m| m.len()).unwrap_or(0) as f64;
                if duration > Time::ZERO { bytes * 8.0 / duration.as_seconds() } else { 0.0 }
            });
            Ok(VideoTraits {
                width, height, frames_per_second: 1.0 / len.as_seconds().max(1e-6), codec,
                bits_per_component: if ten_bit { 10 } else { 8 }, bits_per_second: bits,
                rotation: native.GetUINT32(&MF_MT_VIDEO_ROTATION).unwrap_or(0) % 360,
            })
        }
    }

    fn make(&self, source: &Path, traits: &VideoTraits, long_side: u32, destination: &Path, cancel: &Cancel,
            progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
        let (width, height) = ProxyPolicy::proxy_size(traits.width, traits.height, long_side);
        if width == 0 { return Err(AnalysisError::NoVideo); }
        // Kept as stored, turned by the player as the original is.
        let mut reader = MfFrameSource::open(source, FrameRequest { long_side: None, exact: Some((width, height)), upright: false })?;
        let info = reader.info();
        let settings = VideoSettings {
            width, height, frames_per_second: traits.frames_per_second,
            bits_per_second: ProxyPolicy::proxy_bits_per_second(width, height, traits.frames_per_second),
            key_frame_interval: ProxyPolicy::key_frame_interval(traits.frames_per_second),
            rotation: info.rotation,
        };
        // Decoded, shrunk and encoded on the graphics chip, nothing copied through memory; else (no chip, a file
        // it refuses, or `DESTINOVA_PROXY=processor` to compare) through memory as below.
        if std::env::var("DESTINOVA_PROXY").map_or(true, |v| v != "processor") {
            drop(reader);
            match make_on_chip(source, settings, destination, cancel, progress) {
                Ok(()) => return Ok(()),
                Err(AnalysisError::Cancelled) => return Err(AnalysisError::Cancelled),
                Err(_) => { let _ = std::fs::remove_file(destination); }
            }
            reader = MfFrameSource::open(source, FrameRequest { long_side: None, exact: Some((width, height)), upright: false })?;
        }
        let mut writer = frames::create_video(destination, settings)?;
        frames::copy_frames(&mut reader, writer.as_mut(), cancel, progress)
    }
}

/// A proxy made on the graphics chip end to end: the source reader decodes and shrinks to NV12 at the proxy's size
/// on the chip's device, and its samples go as they are to a sink writer on the same device (the chip's encoder).
fn make_on_chip(source: &Path, settings: VideoSettings, destination: &Path, cancel: &Cancel, progress: &mut dyn FnMut(f64))
                -> AnalysisResult<()> {
    let manager = super::reader::gpu_manager().ok_or_else(|| AnalysisError::Failed("no graphics chip".into()))?;
    let reader = open_reader(source, true, Some(&manager)).map_err(unreadable(source))?;
    const VIDEO: u32 = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
    let (width, height) = (settings.width.max(2) & !1, settings.height.max(2) & !1);
    // SAFETY: plain calls on a reader we own; every result is checked.
    let (frame, length) = unsafe {
        reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false).map_err(unreadable(source))?;
        reader.SetStreamSelection(VIDEO, true).map_err(|_| AnalysisError::NoVideo)?;
        let native = reader.GetNativeMediaType(VIDEO, 0).map_err(|_| AnalysisError::NoVideo)?;
        let t = MFCreateMediaType().map_err(unreadable(source))?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video).map_err(unreadable(source))?;
        t.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12).map_err(unreadable(source))?;
        t.SetUINT64(&MF_MT_FRAME_SIZE, super::pack(width, height)).map_err(unreadable(source))?;
        t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32).map_err(unreadable(source))?;
        reader.SetCurrentMediaType(VIDEO, None, &t).map_err(unreadable(source))?;
        // Only when the reader shrinks to exactly the proxy's size (no padding to crop).
        let cur = reader.GetCurrentMediaType(VIDEO).map_err(unreadable(source))?;
        if super::unpack(cur.GetUINT64(&MF_MT_FRAME_SIZE).map_err(unreadable(source))?) != (width, height) {
            return Err(AnalysisError::Failed("the reader didn't shrink to the proxy's size".into()));
        }
        (frame_len(&native), super::reader::duration(&reader))
    };
    let mut writer = super::writer::MfVideoWriter::create_with(destination, VideoSettings { width, height, ..settings }, Some(&manager))?;
    let mut end = Time::ZERO;
    let mut any = false;
    loop {
        cancel.check()?;
        let (mut flags, mut stamp, mut sample) = (0u32, 0i64, None::<IMFSample>);
        // SAFETY: every out-pointer points at a live local.
        unsafe { reader.ReadSample(VIDEO, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample)) }.map_err(unreadable(source))?;
        if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(AnalysisError::Failed("the decoder failed".into())); }
        if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 {
            return Err(AnalysisError::Failed("the picture changed size".into()));
        }
        if let Some(sample) = sample {
            // SAFETY: plain getter on a sample we hold.
            let length_hns = unsafe { sample.GetSampleDuration() }.ok().filter(|d| *d > 0);
            let duration = length_hns.map(super::time_from_hns).unwrap_or(frame).max(Time(1));
            // A frame starting before the previous one ended (a decoder's rounding) is moved to after it.
            let time = super::time_from_hns(stamp).max(end);
            writer.write_sample(&sample, time, duration)?;
            end = time + duration;
            any = true;
            if length > Time::ZERO { progress(frames::fraction(end, editor_core::TimeRange::new(Time::ZERO, length))); }
        }
        if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { break; }
    }
    if !any { return Err(AnalysisError::NoVideo); }
    crate::analysis::frames::VideoSink::finish(&mut writer, end)?;
    progress(1.0);
    Ok(())
}
