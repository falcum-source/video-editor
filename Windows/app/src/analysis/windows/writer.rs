//! Writing H.264 video files with Media Foundation's sink writer (on the graphics chip's encoder when there is
//! one), for proxies and reversed copies: picture only, MPEG-4 whatever the file is called, Baseline profile so
//! frames are never reordered (scrubbing a proxy lands quickly).

use super::{ensure, hns_from_time, pack};
use crate::analysis::frames::{self, Picture, VideoSettings, VideoSink};
use crate::analysis::job::{AnalysisError, AnalysisResult};
use editor_core::Time;
use std::path::Path;
use windows::core::{GUID, HSTRING};
use windows::Win32::Media::MediaFoundation::*;

pub struct MfVideoWriter {
    sink: IMFSinkWriter,
    stream: u32,
    settings: VideoSettings,
    finished: bool,
}

// SAFETY: the writer is made in the multithreaded COM apartment and used by one thread at a time.
unsafe impl Send for MfVideoWriter {}

impl MfVideoWriter {
    pub fn create(path: &Path, settings: VideoSettings) -> AnalysisResult<MfVideoWriter> { Self::create_with(path, settings, None) }

    /// `create` on the graphics chip's device: samples already on the chip (a decoder's, from a reader with the same
    /// device manager) go to its encoder with no copy through memory (`write_sample`).
    pub fn create_with(path: &Path, settings: VideoSettings, gpu: Option<&IMFDXGIDeviceManager>) -> AnalysisResult<MfVideoWriter> {
        ensure();
        let s = VideoSettings { width: settings.width.max(2) & !1, height: settings.height.max(2) & !1, ..settings };
        let step = |what: &'static str| move |e: windows::core::Error| AnalysisError::Failed(format!("Couldn't start the video file ({what}): {}", e.message()));
        let _ = std::fs::remove_file(path);
        // SAFETY: attribute and media type set-up on objects we own; every result is checked.
        unsafe {
            let mut attributes = None;
            MFCreateAttributes(&mut attributes, 3).map_err(step("settings"))?;
            let attributes = attributes.ok_or_else(|| AnalysisError::Failed("Couldn't start the video file.".into()))?;
            attributes.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1).map_err(step("settings"))?;
            attributes.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4).map_err(step("settings"))?;
            if let Some(m) = gpu { attributes.SetUnknown(&MF_SINK_WRITER_D3D_MANAGER, m).map_err(step("settings"))?; }
            let sink = MFCreateSinkWriterFromURL(&HSTRING::from(path), None, &attributes).map_err(step("file"))?;

            // The frame rate as a fraction (NTSC rates exactly).
            let fps = if s.frames_per_second > 0.0 { s.frames_per_second } else { 30.0 };
            let (num, den) = if (fps * 1.001 - (fps * 1.001).round()).abs() < 0.01 && fps.fract() > 0.5 {
                ((fps * 1.001).round() as u32 * 1000, 1001)
            } else { ((fps * 1000.0).round() as u32, 1000) };
            let video_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
                t.SetUINT64(&MF_MT_FRAME_SIZE, pack(s.width, s.height))?;
                t.SetUINT64(&MF_MT_FRAME_RATE, pack(num, den))?;
                t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
                t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                t.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
                t.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
                t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
                t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
                Ok(t)
            };
            let out = video_type(&MFVideoFormat_H264).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_AVG_BITRATE, s.bits_per_second.max(100_000)).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_MAX_KEYFRAME_SPACING, s.key_frame_interval.max(1)).map_err(step("video format"))?;
            // The player turns the picture as the original was turned (the MP4 keeps it in the track's matrix).
            if s.rotation != 0 { out.SetUINT32(&MF_MT_VIDEO_ROTATION, s.rotation).map_err(step("video format"))?; }
            let stream = sink.AddStream(&out).map_err(step("video encoder"))?;
            let input = video_type(&MFVideoFormat_NV12).map_err(step("video input"))?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, s.width).map_err(step("video input"))?;
            sink.SetInputMediaType(stream, &input, None).map_err(step("video encoder"))?;
            sink.BeginWriting().map_err(step("start"))?;
            Ok(MfVideoWriter { sink, stream, settings: s, finished: false })
        }
    }

    /// Writes a decoded NV12 sample of the writer's size as it is (it may be on the graphics chip), at `time`.
    pub fn write_sample(&mut self, sample: &IMFSample, time: Time, duration: Time) -> AnalysisResult<()> {
        let failed = |e: windows::core::Error| AnalysisError::Failed(format!("The video encoder failed: {}", e.message()));
        // SAFETY: plain calls on a sample and the writer we hold.
        unsafe {
            sample.SetSampleTime(hns_from_time(time)).map_err(failed)?;
            sample.SetSampleDuration(hns_from_time(duration).max(1)).map_err(failed)?;
            self.sink.WriteSample(self.stream, sample).map_err(failed)
        }
    }
}

impl VideoSink for MfVideoWriter {
    fn write(&mut self, picture: &Picture, time: Time, duration: Time) -> AnalysisResult<()> {
        let (w, h) = (self.settings.width, self.settings.height);
        let scaled;
        let rgba = if (picture.width, picture.height) != (w, h) {
            scaled = frames::scale_rgba(&picture.rgba, picture.width, picture.height, w, h);
            &scaled
        } else { &picture.rgba };
        let nv12 = frames::rgba_to_nv12(rgba, w, h, false);
        let failed = |e: windows::core::Error| AnalysisError::Failed(format!("The video encoder failed: {}", e.message()));
        // SAFETY: the buffer is locked only while the bytes are copied in, and is as long as they are.
        unsafe {
            let buffer = MFCreateMemoryBuffer(nv12.len() as u32).map_err(failed)?;
            let mut data = std::ptr::null_mut::<u8>();
            buffer.Lock(&mut data, None, None).map_err(failed)?;
            std::ptr::copy_nonoverlapping(nv12.as_ptr(), data, nv12.len());
            buffer.Unlock().map_err(failed)?;
            buffer.SetCurrentLength(nv12.len() as u32).map_err(failed)?;
            let sample = MFCreateSample().map_err(failed)?;
            sample.AddBuffer(&buffer).map_err(failed)?;
            sample.SetSampleTime(hns_from_time(time)).map_err(failed)?;
            sample.SetSampleDuration(hns_from_time(duration).max(1)).map_err(failed)?;
            // The writer's own pacing makes this wait while the encoder is behind, so frames never pile up.
            self.sink.WriteSample(self.stream, &sample).map_err(failed)
        }
    }

    fn finish(&mut self, _end: Time) -> AnalysisResult<()> {
        if self.finished { return Ok(()); }
        self.finished = true;
        // SAFETY: plain call on the writer we own.
        unsafe { self.sink.Finalize() }.map_err(|e| AnalysisError::Failed(format!("Couldn't finish the video file: {}", e.message())))
    }
}
