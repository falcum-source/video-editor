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
        let mut writer = frames::create_video(destination, settings)?;
        frames::copy_frames(&mut reader, writer.as_mut(), cancel, progress)
    }
}
