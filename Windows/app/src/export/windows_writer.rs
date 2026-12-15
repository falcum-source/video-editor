//! Writing the .mp4 on Windows: Media Foundation's sink writer, H.264 or HEVC video (on the graphics chip's
//! encoder when there is one) and AAC sound, 48 kHz stereo.

use super::driver::{Encoder, MakeEncoder};
use super::plan::SAMPLE_RATE;
use super::windows_media::MfThread;
use super::{Codec, ExportSettings};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use windows::core::{GUID, HSTRING};
use windows::Win32::Media::MediaFoundation::*;

/// Made on the encoder's thread. HEVC falls back to H.264 when this computer can't write it.
pub(super) fn make_encoder(output: PathBuf, settings: ExportSettings) -> MakeEncoder {
    Box::new(move || {
        let mf = MfThread::new()?;
        let writer = match Writer::new(&output, &settings, settings.codec) {
            Ok(w) => w,
            Err(_) if settings.codec == Codec::Hevc => {
                let _ = std::fs::remove_file(&output);
                Writer::new(&output, &settings, Codec::H264)?
            }
            Err(e) => return Err(e),
        };
        Ok(Box::new(MfEncoder { writer, throttle: true, _mf: mf }) as Box<dyn Encoder>)
    })
}

struct Writer {
    sink: IMFSinkWriter,
    video: u32,
    audio: u32,
}

fn pack(hi: u32, lo: u32) -> u64 { ((hi as u64) << 32) | lo as u64 }

impl Writer {
    fn new(path: &Path, s: &ExportSettings, codec: Codec) -> Result<Writer, String> {
        let name = match codec { Codec::H264 => "H.264", Codec::Hevc => "HEVC" };
        let step = |what: &'static str| move |e: windows::core::Error| format!("Couldn't start the {name} video file ({what}): {}", e.message());
        unsafe {
            let mut attributes = None;
            MFCreateAttributes(&mut attributes, 3).map_err(step("settings"))?;
            let attributes = attributes.ok_or("Couldn't start the video file.")?;
            attributes.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1).map_err(step("settings"))?;
            // The export paces itself (see `wait_for_encoder`); the writer's own pacing would make it wait for sound
            // and pictures to be given in step.
            attributes.SetUINT32(&MF_SINK_WRITER_DISABLE_THROTTLING, 1).map_err(step("settings"))?;
            // MP4 whatever the file is called.
            attributes.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4).map_err(step("settings"))?;
            let sink = MFCreateSinkWriterFromURL(&HSTRING::from(path), None, &attributes).map_err(step("file"))?;

            let (num, den) = (s.frame_rate.numerator.clamp(1, u32::MAX as i64) as u32, s.frame_rate.denominator.clamp(1, u32::MAX as i64) as u32);
            let video_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
                t.SetUINT64(&MF_MT_FRAME_SIZE, pack(s.width, s.height))?;
                t.SetUINT64(&MF_MT_FRAME_RATE, pack(num, den))?;
                t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
                t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                // BT.709, video range: what picture.rs writes and every player expects of HD video.
                t.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
                t.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
                t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
                t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
                Ok(t)
            };

            let out = video_type(if codec == Codec::Hevc { &MFVideoFormat_HEVC } else { &MFVideoFormat_H264 }).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_AVG_BITRATE, s.video_bitrate()).map_err(step("video format"))?;
            if codec == Codec::H264 {
                out.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High.0 as u32).map_err(step("video format"))?;
            }
            let video = sink.AddStream(&out).map_err(step("video encoder"))?;
            let input = video_type(&MFVideoFormat_NV12).map_err(step("video input"))?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, s.width).map_err(step("video input"))?;
            // No B-frames. With them (Windows' H.264 encoder uses them at High profile) the MP4 writer stores every
            // frame's time a frame or two late and writes no edit list to undo it, so players showed the picture
            // about 67 ms behind its sound (the self-test found this).
            let mut params = None;
            MFCreateAttributes(&mut params, 1).map_err(step("video encoder settings"))?;
            let params = params.ok_or("Couldn't start the video file.")?;
            params.SetUINT32(&CODECAPI_AVEncMPVDefaultBPictureCount, 0).map_err(step("video encoder settings"))?;
            sink.SetInputMediaType(video, &input, &params).map_err(step("video encoder"))?;

            let audio_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
                t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
                t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
                t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, SAMPLE_RATE)?;
                t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 2)?;
                Ok(t)
            };
            let out = audio_type(&MFAudioFormat_AAC).map_err(step("sound format"))?;
            out.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, s.audio_bytes_per_second()).map_err(step("sound format"))?;
            let audio = sink.AddStream(&out).map_err(step("sound encoder"))?;
            let input = audio_type(&MFAudioFormat_PCM).map_err(step("sound input"))?;
            input.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, 4).map_err(step("sound input"))?;
            input.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, SAMPLE_RATE * 4).map_err(step("sound input"))?;
            sink.SetInputMediaType(audio, &input, None).map_err(step("sound encoder"))?;

            sink.BeginWriting().map_err(step("start"))?;
            Ok(Writer { sink, video, audio })
        }
    }

    fn write(&self, stream: u32, bytes: &[u8], time: i64, duration: i64) -> windows::core::Result<()> {
        unsafe {
            let buffer = MFCreateMemoryBuffer(bytes.len() as u32)?;
            let mut data = std::ptr::null_mut::<u8>();
            buffer.Lock(&mut data, None, None)?;
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), data, bytes.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(bytes.len() as u32)?;
            let sample = MFCreateSample()?;
            sample.AddBuffer(&buffer)?;
            sample.SetSampleTime(time)?;
            sample.SetSampleDuration(duration.max(1))?;
            self.sink.WriteSample(stream, &sample)
        }
    }

    /// How far ahead of the file the video given to the encoder is, in 100 ns steps.
    fn video_lead(&self) -> Option<(i64, i64)> {
        let mut stats = MF_SINK_WRITER_STATISTICS { cb: std::mem::size_of::<MF_SINK_WRITER_STATISTICS>() as u32, ..Default::default() };
        unsafe { self.sink.GetStatistics(self.video, &mut stats) }.ok()?;
        Some((stats.llLastTimestampReceived - stats.llLastTimestampProcessed, stats.llLastTimestampProcessed))
    }
}

struct MfEncoder {
    writer: Writer,
    /// False once the writer's statistics stopped moving: then nothing is held back.
    throttle: bool,
    _mf: MfThread,
}

impl MfEncoder {
    /// With the writer's pacing off, frames would pile up in memory when encoding is slower than drawing: this
    /// waits while the video given is more than two seconds ahead of what is written. If the statistics stop
    /// moving for a second (an encoder that reports nothing), it stops waiting for good.
    fn wait_for_encoder(&mut self) {
        if !self.throttle { return; }
        let (mut last, mut since) = (None, Instant::now());
        while let Some((lead, done)) = self.writer.video_lead() {
            if lead <= 20_000_000 { return; }
            if last == Some(done) {
                if since.elapsed() > Duration::from_secs(1) { self.throttle = false; return; }
            } else {
                (last, since) = (Some(done), Instant::now());
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

impl Encoder for MfEncoder {
    fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String> {
        self.wait_for_encoder();
        self.writer.write(self.writer.video, nv12, time, duration).map_err(|e| format!("The video encoder failed: {}", e.message()))
    }

    fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String> {
        let bytes: Vec<u8> = pcm.iter().flat_map(|s| s.to_le_bytes()).collect();
        self.writer.write(self.writer.audio, &bytes, time, duration).map_err(|e| format!("The sound encoder failed: {}", e.message()))
    }

    fn finish(self: Box<Self>) -> Result<(), String> {
        unsafe { self.writer.sink.Finalize() }.map_err(|e| format!("Couldn't finish the video file: {}", e.message()))
    }
}
