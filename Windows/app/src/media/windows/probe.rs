//! Finding out what a file is: its kind, length, picture size, frame rate and whether it has sound.

use super::{com, picture, video::VideoDecoder};
use crate::media::maths;
use crate::media::Probe;
use editor_core::hdr::MediaColorInfo;
use editor_core::{MediaKind, Time};
use std::path::Path;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::StructuredStorage::PropVariantToUInt64;

pub fn probe(path: &Path) -> Result<Probe, String> {
    let name = com::file_name(path);
    if !path.is_file() { return Err(maths::friendly_error(0x8007_0002, &name)); }
    com::ensure();
    if maths::is_picture_path(path) {
        return picture_probe(path).map_err(|e| maths::friendly_error(com::code(&e), &name));
    }
    match media_probe(path) {
        Ok(p) => Ok(p),
        // Some pictures have unusual names; try them as pictures before giving up.
        Err(e) => picture_probe(path).map_err(|_| maths::friendly_error(com::code(&e), &name)),
    }
}

fn picture_probe(path: &Path) -> windows::core::Result<Probe> {
    let (width, height) = picture::size(path)?;
    Ok(Probe { kind: MediaKind::Image, duration: Time::ZERO, width: width as i64, height: height as i64, frame_rate: None, has_audio: false, color: None, audio_streams: vec![], video_codec: None, audio_codec: None })
}

fn media_probe(path: &Path) -> windows::core::Result<Probe> {
    let reader = com::open_reader(path, false, None)?;
    // SAFETY: reads on a reader we own; the duration variant is cleared by its wrapper.
    unsafe {
        let duration = reader
            .GetPresentationAttribute(MF_SOURCE_READER_MEDIASOURCE.0 as u32, &MF_PD_DURATION)
            .ok()
            .map(com::Variant)
            .and_then(|v| PropVariantToUInt64(&v.0).ok())
            .map(|hns| maths::time_from_hns(hns.min(i64::MAX as u64) as i64))
            .unwrap_or(Time::ZERO);
        let audio = reader.GetNativeMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32, 0).ok();
        let has_audio = audio.is_some();
        let audio_streams = com::audio_tracks(&reader).iter().enumerate().map(|(i, (stream, channels))| editor_core::audio_streams::MediaAudioStream {
            index: i as i64, track_id: *stream as i64, channels: *channels as i64, name: None, language: None, duration, enabled: true,
        }).collect();
        let audio_codec = audio.as_ref().and_then(|a| a.GetGUID(&MF_MT_SUBTYPE).ok()).and_then(|g| maths::audio_codec_name(g.data1));
        let Ok(video) = reader.GetNativeMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32, 0) else {
            if has_audio {
                return Ok(Probe { kind: MediaKind::Audio, duration, width: 0, height: 0, frame_rate: None, has_audio, color: None, audio_streams, video_codec: None, audio_codec });
            }
            return Err(MF_E_UNSUPPORTED_BYTESTREAM_TYPE.into());
        };
        let (w, h) = maths::unpack_pair(video.GetUINT64(&MF_MT_FRAME_SIZE)?);
        let rotation = video.GetUINT32(&MF_MT_VIDEO_ROTATION).unwrap_or(0) % 360;
        let frame_rate = video
            .GetUINT64(&MF_MT_FRAME_RATE)
            .ok()
            .map(maths::unpack_pair)
            .and_then(|(n, d)| maths::frame_rate_from_ratio(n, d));
        let color = Some(colour_of(&video));
        let video_codec = video.GetGUID(&MF_MT_SUBTYPE).ok().and_then(|g| maths::video_codec_name(g.data1));
        drop(reader);
        // Make sure this computer can actually decode the pictures (HEVC and AV1 need extensions), so the owner
        // hears about it now rather than seeing a black clip.
        if VideoDecoder::open(path, 64, true).is_err() {
            VideoDecoder::open(path, 64, false)?;
        }
        let (width, height) = maths::upright_size(w, h, rotation);
        Ok(Probe { kind: MediaKind::Video, duration, width: width as i64, height: height as i64, frame_rate, has_audio, color, audio_streams, video_codec, audio_codec })
    }
}

/// A video stream's colour from its type's tags (transfer function, primaries; 10 bits from a P010-like subtype or
/// the codec's 10-bit profile), in the words `MediaColorInfo::detect` reads.
unsafe fn colour_of(video: &IMFMediaType) -> MediaColorInfo {
    let transfer = video.GetUINT32(&MF_MT_TRANSFER_FUNCTION).ok().map(|t| {
        let t = MFVideoTransferFunction(t as i32);
        if t == MFVideoTransFunc_2084 { "SMPTE_ST_2084_PQ" } else if t == MFVideoTransFunc_HLG { "ITU_R_2100_HLG" } else { "" }
    });
    let primaries = video.GetUINT32(&MF_MT_VIDEO_PRIMARIES).ok().map(|p| {
        let p = MFVideoPrimaries(p as i32);
        if p == MFVideoPrimaries_BT2020 { "ITU_R_2020" } else if p == MFVideoPrimaries_DCI_P3 { "P3_D65" } else { "" }
    });
    let subtype = video.GetGUID(&MF_MT_SUBTYPE).unwrap_or_default();
    let profile = video.GetUINT32(&MF_MT_VIDEO_PROFILE).unwrap_or(0);
    let ten = subtype == MFVideoFormat_P010 || subtype == MFVideoFormat_P016
        || (subtype == MFVideoFormat_HEVC && profile == eAVEncH265VProfile_Main_420_10.0 as u32);
    MediaColorInfo::detect(transfer, primaries, false, ten.then_some(10))
}
