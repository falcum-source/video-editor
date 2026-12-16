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
    Ok(Probe { kind: MediaKind::Image, duration: Time::ZERO, width: width as i64, height: height as i64, frame_rate: None, has_audio: false, color: None, video_codec: None, audio_codec: None })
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
        let audio_type = reader.GetNativeMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32, 0).ok();
        let has_audio = audio_type.is_some();
        let audio_codec = audio_type.as_ref().and_then(|t| t.GetGUID(&MF_MT_SUBTYPE).ok()).map(|g| codec_name(&g, true));
        let Ok(video) = reader.GetNativeMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32, 0) else {
            if has_audio {
                return Ok(Probe { kind: MediaKind::Audio, duration, width: 0, height: 0, frame_rate: None, has_audio, color: None, video_codec: None, audio_codec });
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
        let video_codec = video.GetGUID(&MF_MT_SUBTYPE).ok().map(|g| codec_name(&g, false));
        drop(reader);
        // Make sure this computer can actually decode the pictures (HEVC and AV1 need extensions), so the owner
        // hears about it now rather than seeing a black clip.
        if VideoDecoder::open(path, 64, true).is_err() {
            VideoDecoder::open(path, 64, false)?;
        }
        let (width, height) = maths::upright_size(w, h, rotation);
        Ok(Probe { kind: MediaKind::Video, duration, width: width as i64, height: height as i64, frame_rate, has_audio, color, video_codec, audio_codec })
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

/// A stream's codec in words, from its media type's subtype GUID. Not one of the usual: its four letters (the
/// subtype GUIDs are `{FOURCC}-0000-0010-8000-00AA00389B71`), so the column is never empty for a known file.
fn codec_name(subtype: &windows::core::GUID, audio: bool) -> String {
    let known: &[(windows::core::GUID, &str)] = &[
        (MFVideoFormat_H264, "H.264"), (MFVideoFormat_HEVC, "HEVC"), (MFVideoFormat_H265, "HEVC"), (MFVideoFormat_MJPG, "Motion JPEG"),
        (MFVideoFormat_AV1, "AV1"), (MFVideoFormat_VP90, "VP9"), (MFVideoFormat_MPEG2, "MPEG-2"), (MFVideoFormat_MP4V, "MPEG-4"),
        (MFVideoFormat_WMV3, "WMV"),
        (MFAudioFormat_AAC, "AAC"), (MFAudioFormat_PCM, "PCM"), (MFAudioFormat_Float, "PCM (float)"), (MFAudioFormat_MP3, "MP3"),
        (MFAudioFormat_FLAC, "FLAC"), (MFAudioFormat_Opus, "Opus"), (MFAudioFormat_ALAC, "ALAC"), (MFAudioFormat_Dolby_AC3, "AC-3"),
        (MFAudioFormat_WMAudioV8, "WMA"), (MFAudioFormat_MPEG, "MPEG audio"),
    ];
    if let Some((_, name)) = known.iter().find(|(g, _)| g == subtype) { return (*name).to_string(); }
    let letters: String = subtype.data1.to_le_bytes().iter().map(|&b| if b.is_ascii_graphic() { b as char } else { ' ' }).collect::<String>().trim().to_string();
    if letters.is_empty() { (if audio { "Sound" } else { "Video" }).to_string() } else { letters }
}
