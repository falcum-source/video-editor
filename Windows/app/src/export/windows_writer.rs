//! Writing the file on Windows with Media Foundation's sink writer: H.264, HEVC or AV1 video and AAC sound, 48 kHz
//! stereo, in an MP4 (or the same layout named .mov); and M4A files of sound alone (`AacFile`).
//!
//! Speed: the sink writer is given a Direct3D 11 device (through a DXGI device manager) and may use hardware
//! encoders, so NVIDIA NVENC, Intel Quick Sync or AMD AMF encode when the PC has them. Frames go to the encoder in
//! pooled samples from a video sample allocator: on the graphics chip they are D3D11 textures the encoder reads
//! directly, written through a write-only lock (no copy back from the card); in software they are reused memory
//! buffers. Nothing is allocated per frame. The driver draws frame n+1 while this encodes frame n (driver.rs).
//!
//! Fallbacks: each encoder the plan lists (`EncodeOptions::resolve`) is tried in turn, a hardware one first with
//! the Direct3D device and then without; the first that starts writes the file. A pool that can't be made or
//! locked falls back to plain memory buffers.

use super::driver::{Encoder, MakeEncoder};
use super::frame_copy::{self, Frame};
use super::options::{AacBitrate, Attempt, ColourTags, Matrix, Primaries, Transfer};
use super::plan::SAMPLE_RATE;
use super::windows_media::MfThread;
use super::{Codec, EncodePlan, ExportSettings};
use parking_lot::Mutex;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::core::{Interface, GUID, HSTRING, PWSTR};
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::{
    D3D_DRIVER_TYPE_HARDWARE, D3D_FEATURE_LEVEL_10_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1,
};
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11Multithread, ID3D11Texture2D, D3D11_BIND_VIDEO_ENCODER, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_SDK_VERSION,
};
use windows::Win32::Graphics::Dxgi::IDXGIAdapter;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::CoTaskMemFree;

/// Made on the encoder's thread. Says in `used` which encoder took the job, with the plan's notes.
pub(super) fn make_encoder(output: PathBuf, settings: ExportSettings, plan: EncodePlan, used: Arc<Mutex<Option<String>>>,
                           card_out: super::driver::CardOutSlot) -> MakeEncoder {
    Box::new(move || {
        let mf = MfThread::new()?;
        // Frames left on the card come in textures of the card output's Direct3D 11 device: the writer then runs on
        // that device (the same graphics chip as the renderer).
        let card_out = card_out.lock().clone();
        let out = card_out.as_ref().and_then(|c| c.as_any().downcast_ref::<super::windows_card_out::CardOut>());
        let shared_gpu = out.map(|c| Gpu { manager: c.manager.clone(), _device: c.d11.clone() });
        let from_card_out = shared_gpu.is_some();
        let gpu = shared_gpu.or_else(|| if plan.attempts.iter().any(|a| a.hardware) { Gpu::new().ok() } else { None });
        // Says, whatever happens below, whether the frames on the card are taken.
        struct Say<'a>(Option<&'a super::windows_card_out::CardOut>, bool);
        impl Drop for Say<'_> { fn drop(&mut self) { if let Some(c) = self.0 { c.set_taken(self.1); } } }
        let mut say = Say(out, false);
        let mut tried: Vec<(Codec, bool, bool)> = vec![];
        let mut last_error = String::from("This PC has no video encoder for these settings.");
        for attempt in &plan.attempts {
            // The sink writer picks the encoder itself among those of a kind: one try per kind.
            let kind = (attempt.codec, attempt.hardware, attempt.ten_bit);
            if tried.contains(&kind) { continue; }
            tried.push(kind);
            let with_gpu: &[bool] = if gpu.is_some() && attempt.hardware { &[true, false] } else { &[false] };
            for &with_gpu in with_gpu {
                let device = if with_gpu { gpu.as_ref() } else { None };
                let _ = std::fs::remove_file(&output);
                match Writer::new(&output, &settings, &plan, attempt, device) {
                    Ok(writer) => {
                        let mut said = writer.encoder_name(attempt);
                        for note in &plan.notes { said.push_str(". "); said.push_str(note); }
                        // 8-bit frames on the card output's device: its textures go in as they are.
                        let takes_card = from_card_out && with_gpu && !writer.ten_bit;
                        if takes_card { said.push_str(" (frames handed over on the graphics card)"); }
                        *used.lock() = Some(said);
                        say.1 = takes_card;
                        let pool = writer.make_pool(device);
                        let card_out = if takes_card { card_out.clone() } else { None };
                        return Ok(Box::new(MfEncoder { writer, pool, throttle: true, scratch: vec![], nv12: vec![], card_out, _gpu: gpu, _mf: mf }) as Box<dyn Encoder>);
                    }
                    Err(e) => last_error = e,
                }
            }
        }
        let _ = std::fs::remove_file(&output);
        Err(last_error)
    })
}

/// The graphics chip, shared with the encoder through a DXGI device manager.
pub(super) struct Gpu {
    manager: IMFDXGIDeviceManager,
    _device: ID3D11Device,
}

impl Gpu {
    fn new() -> windows::core::Result<Gpu> {
        unsafe {
            let mut device = None;
            let levels = [D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0];
            D3D11CreateDevice(None::<&IDXGIAdapter>, D3D_DRIVER_TYPE_HARDWARE, HMODULE::default(),
                              D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT, Some(&levels),
                              D3D11_SDK_VERSION, Some(&mut device), None, None)?;
            let device = device.ok_or_else(windows::core::Error::empty)?;
            // The encoder uses the device from its own threads.
            let _ = device.cast::<ID3D11Multithread>()?.SetMultithreadProtected(true);
            let (mut token, mut manager) = (0u32, None);
            MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
            let manager = manager.ok_or_else(windows::core::Error::empty)?;
            manager.ResetDevice(&device, token)?;
            Ok(Gpu { manager, _device: device })
        }
    }
}

fn pack(hi: u32, lo: u32) -> u64 { ((hi as u64) << 32) | lo as u64 }

fn subtype(codec: Codec) -> GUID {
    match codec { Codec::H264 => MFVideoFormat_H264, Codec::Hevc => MFVideoFormat_HEVC, Codec::Av1 => MFVideoFormat_AV1 }
}

/// The profile written in the file: what players check before they try.
fn profile(codec: Codec, ten_bit: bool) -> u32 {
    match (codec, ten_bit) {
        (Codec::H264, _) => eAVEncH264VProfile_High.0 as u32,
        (Codec::Hevc, false) => eAVEncH265VProfile_Main_420_8.0 as u32,
        (Codec::Hevc, true) => eAVEncH265VProfile_Main_420_10.0 as u32,
        (Codec::Av1, false) => eAVEncAV1VProfile_Main_420_8.0 as u32,
        (Codec::Av1, true) => eAVEncAV1VProfile_Main_420_10.0 as u32,
    }
}

fn set_colour(t: &IMFMediaType, c: &ColourTags) -> windows::core::Result<()> {
    unsafe {
        t.SetUINT32(&MF_MT_VIDEO_PRIMARIES, match c.primaries {
            Primaries::Bt709 => MFVideoPrimaries_BT709.0, Primaries::Bt2020 => MFVideoPrimaries_BT2020.0,
        } as u32)?;
        t.SetUINT32(&MF_MT_TRANSFER_FUNCTION, match c.transfer {
            Transfer::Bt709 => MFVideoTransFunc_709.0, Transfer::Srgb => MFVideoTransFunc_sRGB.0,
            Transfer::Pq => MFVideoTransFunc_2084.0, Transfer::Hlg => MFVideoTransFunc_HLG.0,
        } as u32)?;
        t.SetUINT32(&MF_MT_YUV_MATRIX, match c.matrix {
            Matrix::Bt709 => MFVideoTransferMatrix_BT709.0, Matrix::Bt601 => MFVideoTransferMatrix_BT601.0,
            Matrix::Bt2020 => MFVideoTransferMatrix_BT2020_10.0,
        } as u32)?;
        t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, if c.full_range { MFNominalRange_0_255.0 } else { MFNominalRange_16_235.0 } as u32)?;
        if c.transfer == Transfer::Pq {
            // HDR10's static metadata, so TVs and players map the picture to their screens: mastered on a
            // 1000-nit display (0.005 nits black), as the iPad's PQ exports say, with content up to 1000 nits and
            // 400 on average. An encoder that ignores these still writes a valid PQ file.
            let (max_master, min_master, max_cll, max_fall) = HDR10_LEVELS;
            let _ = t.SetUINT32(&MF_MT_MAX_MASTERING_LUMINANCE, max_master);
            let _ = t.SetUINT32(&MF_MT_MIN_MASTERING_LUMINANCE, min_master);
            let _ = t.SetUINT32(&MF_MT_MAX_LUMINANCE_LEVEL, max_cll);
            let _ = t.SetUINT32(&MF_MT_MAX_FRAME_AVERAGE_LUMINANCE_LEVEL, max_fall);
        }
        Ok(())
    }
}

/// HDR10 levels: mastering display peak (nits), its black (in 1/10 000 nit, Media Foundation's unit), MaxCLL and
/// MaxFALL (nits).
pub const HDR10_LEVELS: (u32, u32, u32, u32) = (1000, 50, 1000, 400);

fn audio_type(subtype: &GUID) -> windows::core::Result<IMFMediaType> {
    unsafe {
        let t = MFCreateMediaType()?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
        t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
        t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
        t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, SAMPLE_RATE)?;
        t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 2)?;
        Ok(t)
    }
}

/// Adds an AAC stream fed 16-bit 48 kHz stereo; its index.
pub(super) fn add_aac(sink: &IMFSinkWriter, bytes_per_second: u32) -> windows::core::Result<u32> {
    unsafe {
        let out = audio_type(&MFAudioFormat_AAC)?;
        out.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, bytes_per_second)?;
        let stream = sink.AddStream(&out)?;
        let input = audio_type(&MFAudioFormat_PCM)?;
        input.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, 4)?;
        input.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, SAMPLE_RATE * 4)?;
        sink.SetInputMediaType(stream, &input, None)?;
        Ok(stream)
    }
}

/// A sink writer for an MPEG-4 file (whatever the file is called).
pub(super) fn open_sink(path: &Path, hardware: bool, gpu: Option<&Gpu>) -> windows::core::Result<IMFSinkWriter> {
    unsafe {
        let mut attributes = None;
        MFCreateAttributes(&mut attributes, 4)?;
        let attributes = attributes.ok_or_else(windows::core::Error::empty)?;
        attributes.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, hardware as u32)?;
        if let Some(gpu) = gpu { attributes.SetUnknown(&MF_SINK_WRITER_D3D_MANAGER, &gpu.manager)?; }
        // The export paces itself (see `wait_for_encoder`); the writer's own pacing would make it wait for sound
        // and pictures to be given in step.
        attributes.SetUINT32(&MF_SINK_WRITER_DISABLE_THROTTLING, 1)?;
        attributes.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4)?;
        MFCreateSinkWriterFromURL(&HSTRING::from(path), None, &attributes)
    }
}

/// Copies bytes into a new memory sample.
pub(super) fn memory_sample(len: usize, fill: impl FnOnce(&mut [u8]) -> bool, time: i64, duration: i64) -> windows::core::Result<IMFSample> {
    unsafe {
        let buffer = MFCreateMemoryBuffer(len as u32)?;
        let mut data = std::ptr::null_mut::<u8>();
        buffer.Lock(&mut data, None, None)?;
        let ok = !data.is_null() && fill(std::slice::from_raw_parts_mut(data, len));
        buffer.Unlock()?;
        if !ok { return Err(windows::core::Error::empty()); }
        buffer.SetCurrentLength(len as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buffer)?;
        sample.SetSampleTime(time)?;
        sample.SetSampleDuration(duration.max(1))?;
        Ok(sample)
    }
}

struct Writer {
    sink: IMFSinkWriter,
    video: u32,
    audio: Option<u32>,
    input_type: IMFMediaType,
    width: usize,
    height: usize,
    ten_bit: bool,
}

impl Writer {
    fn new(path: &Path, s: &ExportSettings, plan: &EncodePlan, a: &Attempt, gpu: Option<&Gpu>) -> Result<Writer, String> {
        let name = a.codec.title();
        let where_ = if a.hardware { "graphics chip" } else { "processor" };
        let step = |what: &'static str| move |e: windows::core::Error| format!("Couldn't start the {name} video file on the {where_} ({what}): {}", e.message());
        unsafe {
            let sink = open_sink(path, a.hardware, gpu).map_err(step("file"))?;
            let (num, den) = (s.frame_rate.numerator.clamp(1, u32::MAX as i64) as u32, s.frame_rate.denominator.clamp(1, u32::MAX as i64) as u32);
            let video_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
                let t = MFCreateMediaType()?;
                t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
                t.SetUINT64(&MF_MT_FRAME_SIZE, pack(s.width, s.height))?;
                t.SetUINT64(&MF_MT_FRAME_RATE, pack(num, den))?;
                t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
                t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                set_colour(&t, &plan.colour)?;
                Ok(t)
            };

            let out = video_type(&subtype(a.codec)).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_AVG_BITRATE, plan.bitrate(a.codec)).map_err(step("video format"))?;
            out.SetUINT32(&MF_MT_MPEG2_PROFILE, profile(a.codec, a.ten_bit)).map_err(step("video format"))?;
            if let Some(k) = plan.keyframe_frames {
                out.SetUINT32(&MF_MT_MAX_KEYFRAME_SPACING, k).map_err(step("video format"))?;
            }
            let video = sink.AddStream(&out).map_err(step("video encoder"))?;
            let input = video_type(if a.ten_bit { &MFVideoFormat_P010 } else { &MFVideoFormat_NV12 }).map_err(step("video input"))?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, frame_copy::row_bytes(s.width as usize, a.ten_bit) as u32).map_err(step("video input"))?;
            // No B-frames. With them (Windows' H.264 encoder uses them at High profile) the MP4 writer stores every
            // frame's time a frame or two late and writes no edit list to undo it, so players showed the picture
            // about 67 ms behind its sound (the self-test found this).
            let mut params = None;
            MFCreateAttributes(&mut params, 4).map_err(step("video encoder settings"))?;
            let params = params.ok_or("Couldn't start the video file.")?;
            params.SetUINT32(&CODECAPI_AVEncMPVDefaultBPictureCount, 0).map_err(step("video encoder settings"))?;
            // A bitrate that was asked for is kept to: without a rate-control mode Windows' encoder works to a quality
            // and ignores it (the self-test saw a 1.4 Mbps request come out ten times larger). Constant bitrate lands
            // within a few per cent of it. The automatic bitrate is left to the encoder, as before.
            if plan.explicit_bitrate {
                let bitrate = plan.bitrate(a.codec);
                let _ = params.SetUINT32(&CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR.0 as u32);
                let _ = params.SetUINT32(&CODECAPI_AVEncCommonMeanBitRate, bitrate);
            }
            sink.SetInputMediaType(video, &input, &params).map_err(step("video encoder"))?;

            let audio = match plan.audio_bytes_per_second {
                Some(rate) => Some(add_aac(&sink, rate).map_err(step("sound encoder"))?),
                None => None,
            };
            sink.BeginWriting().map_err(step("start"))?;
            Ok(Writer { sink, video, audio, input_type: input, width: s.width as usize, height: s.height as usize, ten_bit: a.ten_bit })
        }
    }

    /// The encoder that was really chosen, from the encoder itself when it says ("NVIDIA HEVC Encoder MFT (graphics
    /// chip)"); else what was asked for.
    fn encoder_name(&self, a: &Attempt) -> String {
        let fallback = || {
            let what = if a.name.is_empty() { format!("{} encoder", a.codec.title()) } else { a.name.clone() };
            format!("{what} ({})", if a.hardware { "graphics chip" } else { "processor" })
        };
        unsafe {
            let mut raw = std::ptr::null_mut();
            if self.sink.GetServiceForStream(self.video, &GUID::zeroed(), &IMFTransform::IID, &mut raw).is_err() || raw.is_null() {
                return fallback();
            }
            let transform = IMFTransform::from_raw(raw);
            let Ok(attributes) = transform.GetAttributes() else { return fallback() };
            let hardware = attributes.GetStringLength(&MFT_ENUM_HARDWARE_URL_Attribute).is_ok();
            let (mut text, mut length) = (PWSTR::null(), 0u32);
            if attributes.GetAllocatedString(&MFT_FRIENDLY_NAME_Attribute, &mut text, &mut length).is_err() { return fallback(); }
            let name = text.to_string().unwrap_or_default();
            CoTaskMemFree(Some(text.0 as *const _));
            if name.trim().is_empty() { return fallback(); }
            format!("{name} ({})", if hardware { "graphics chip" } else { "processor" })
        }
    }

    /// A pool of samples for the frames: D3D11 textures with the graphics chip, memory buffers without. None when
    /// it can't be made: then each frame gets a memory buffer of its own.
    fn make_pool(&self, gpu: Option<&Gpu>) -> Option<IMFVideoSampleAllocatorEx> {
        unsafe {
            let mut raw = std::ptr::null_mut();
            MFCreateVideoSampleAllocatorEx(&IMFVideoSampleAllocatorEx::IID, &mut raw).ok()?;
            if raw.is_null() { return None; }
            let pool = IMFVideoSampleAllocatorEx::from_raw(raw);
            // Enough for the encoder to hold a few frames ahead (hardware encoders look ahead) while the next
            // ones are filled; `next_sample` copes when it runs dry.
            let (first, most) = (4, 12);
            if let Some(gpu) = gpu {
                pool.SetDirectXManager(&gpu.manager).ok()?;
                // Textures the encoder can read as they are; some drivers refuse the flag, then the default.
                let mut attributes = None;
                if MFCreateAttributes(&mut attributes, 1).is_ok() {
                    if let Some(a) = attributes {
                        if a.SetUINT32(&MF_SA_D3D11_BINDFLAGS, D3D11_BIND_VIDEO_ENCODER.0 as u32).is_ok()
                            && pool.InitializeSampleAllocatorEx(first, most, &a, &self.input_type).is_ok() {
                            return Some(pool);
                        }
                    }
                }
            }
            pool.InitializeSampleAllocatorEx(first, most, None, &self.input_type).ok()?;
            Some(pool)
        }
    }

    fn write_bytes(&self, stream: u32, bytes: &[u8], time: i64, duration: i64) -> windows::core::Result<()> {
        let sample = memory_sample(bytes.len(), |d| { d.copy_from_slice(bytes); true }, time, duration)?;
        unsafe { self.sink.WriteSample(stream, &sample) }
    }

    /// How far ahead of the file the video given to the encoder is, in 100 ns steps.
    fn video_lead(&self) -> Option<(i64, i64)> {
        let mut stats = MF_SINK_WRITER_STATISTICS { cb: std::mem::size_of::<MF_SINK_WRITER_STATISTICS>() as u32, ..Default::default() };
        unsafe { self.sink.GetStatistics(self.video, &mut stats) }.ok()?;
        Some((stats.llLastTimestampReceived - stats.llLastTimestampProcessed, stats.llLastTimestampProcessed))
    }
}

/// Fills a pooled sample's buffer with the frame through a write-only lock. False if it can't be locked or its
/// layout isn't one this understands.
fn fill_pooled(sample: &IMFSample, frame: Frame, w: usize, h: usize, ten_bit: bool) -> bool {
    unsafe {
        let Ok(buffer) = sample.GetBufferByIndex(0) else { return false };
        let Ok(b2) = buffer.cast::<IMF2DBuffer2>() else { return false };
        let (mut scan0, mut pitch, mut start, mut length) = (std::ptr::null_mut::<u8>(), 0i32, std::ptr::null_mut::<u8>(), 0u32);
        if b2.Lock2DSize(MF2DBuffer_LockFlags_Write, &mut scan0, &mut pitch, &mut start, &mut length).is_err() { return false; }
        // Top-down rows only, with both planes inside what was locked.
        let ok = !scan0.is_null() && pitch > 0 && !start.is_null() && scan0 >= start && {
            let offset = scan0.offset_from(start) as usize;
            let pitch = pitch as usize;
            let need = frame_copy::needed(h, pitch);
            offset + need <= length as usize
                && frame_copy::copy_frame(frame, w, h, ten_bit, std::slice::from_raw_parts_mut(scan0, need), pitch)
        };
        let _ = b2.Unlock2D();
        // A buffer's data length isn't set by writing through a lock; the sink writer refuses one that says it
        // holds nothing.
        if ok {
            if let Ok(len) = b2.GetContiguousLength() { let _ = buffer.SetCurrentLength(len); }
        }
        ok
    }
}

struct MfEncoder {
    writer: Writer,
    /// None once it failed: then plain memory buffers.
    pool: Option<IMFVideoSampleAllocatorEx>,
    /// False once the writer's statistics stopped moving: then nothing is held back.
    throttle: bool,
    scratch: Vec<u8>,
    /// A 10-bit frame rounded for an 8-bit encoder.
    nv12: Vec<u8>,
    /// Told how far the file is written, so its textures are reused (frames on the card).
    card_out: Option<Arc<dyn super::driver::CardOutput>>,
    // Dropped after the writer: the encoder may use the device until then.
    _gpu: Option<Gpu>,
    _mf: MfThread,
}

impl MfEncoder {
    /// Tells the card output how far the file is written (its textures of earlier frames are free again).
    fn tell_written(&self) {
        let Some(out) = &self.card_out else { return };
        let Some(c) = out.as_any().downcast_ref::<super::windows_card_out::CardOut>() else { return };
        if let Some((_, done)) = self.writer.video_lead() { c.set_written(done); }
    }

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

    /// A sample of the pool holding this frame. The pool runs dry while the encoder holds all its samples: it
    /// waits a little for one to come back, then gives up on this frame (it goes in a memory buffer).
    fn pooled_sample(&mut self, frame: Frame) -> Option<IMFSample> {
        let pool = self.pool.clone()?;
        let until = Instant::now() + Duration::from_millis(500);
        let sample = loop {
            match unsafe { pool.AllocateSample() } {
                Ok(s) => break s,
                Err(e) if e.code() == MF_E_SAMPLEALLOCATOR_EMPTY && Instant::now() < until => std::thread::sleep(Duration::from_millis(1)),
                Err(e) if e.code() == MF_E_SAMPLEALLOCATOR_EMPTY => return None,
                Err(_) => { self.pool = None; return None; }
            }
        };
        let (w, h, ten) = (self.writer.width, self.writer.height, self.writer.ten_bit);
        if fill_pooled(&sample, frame, w, h, ten) { Some(sample) } else { self.pool = None; None }
    }

    fn write_frame(&mut self, frame: Frame, time: i64, duration: i64) -> Result<(), String> {
        let fail = |e: windows::core::Error| format!("The video encoder failed: {}", e.message());
        let (w, h, ten) = (self.writer.width, self.writer.height, self.writer.ten_bit);
        let given = match frame { Frame::Nv12(f) => f.len(), Frame::P010(f) => f.len() };
        if given < frame_copy::nv12_len(w, h) { return Err("The video encoder was given a frame of the wrong size.".into()); }
        self.wait_for_encoder();
        // A pooled sample the writer refuses (the self-test saw "The parameter is incorrect" on the first frame
        // in software) isn't the end of the export: the pool is dropped and the frame goes in plain memory, as
        // every later one then does.
        let mut pool_error = None;
        if let Some(s) = self.pooled_sample(frame) {
            let written = unsafe {
                s.SetSampleTime(time)
                    .and_then(|_| s.SetSampleDuration(duration.max(1)))
                    .and_then(|_| self.writer.sink.WriteSample(self.writer.video, &s))
            };
            match written {
                Ok(()) => return Ok(()),
                Err(e) => { self.pool = None; pool_error = Some(e.message()); }
            }
        }
        let pitch = frame_copy::row_bytes(w, ten);
        let sample = memory_sample(frame_copy::needed(h, pitch), |d| frame_copy::copy_frame(frame, w, h, ten, d, pitch), time, duration).map_err(fail)?;
        unsafe { self.writer.sink.WriteSample(self.writer.video, &sample) }.map_err(|e| match &pool_error {
            Some(p) => format!("The video encoder failed: {} (and with the pooled frame: {p})", e.message()),
            None => fail(e),
        })
    }
}

impl Encoder for MfEncoder {
    fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String> {
        self.write_frame(Frame::Nv12(nv12), time, duration)
    }

    fn video_p010(&mut self, p010: &[u16], time: i64, duration: i64) -> Result<(), String> {
        if self.writer.ten_bit { return self.write_frame(Frame::P010(p010), time, duration); }
        // The encoder that started only takes 8 bits.
        let mut nv12 = std::mem::take(&mut self.nv12);
        super::picture::p010_to_nv12(p010, &mut nv12);
        let result = self.write_frame(Frame::Nv12(&nv12), time, duration);
        self.nv12 = nv12;
        result
    }

    fn video_card(&mut self, frame: &(dyn std::any::Any + Send), time: i64, duration: i64) -> Result<(), String> {
        let fail = |e: windows::core::Error| format!("The video encoder failed (frame on the graphics card): {}", e.message());
        let frame = frame.downcast_ref::<super::windows_card_out::CardOutFrame>().ok_or("Not a frame on the graphics card.")?;
        if !frame.wait() { return Err("The graphics card didn't finish a frame for the encoder.".into()); }
        self.wait_for_encoder();
        // SAFETY: a sample around the shared texture, which stays unchanged until the file is written past this
        // frame (`set_written` below lets it be reused only then).
        unsafe {
            let buffer = MFCreateDXGISurfaceBuffer(&ID3D11Texture2D::IID, &frame.texture, 0, false).map_err(fail)?;
            if let Ok(b2) = buffer.cast::<IMF2DBuffer>() {
                if let Ok(len) = b2.GetContiguousLength() { let _ = buffer.SetCurrentLength(len); }
            }
            let sample = MFCreateSample().map_err(fail)?;
            sample.AddBuffer(&buffer).map_err(fail)?;
            sample.SetSampleTime(time).map_err(fail)?;
            sample.SetSampleDuration(duration.max(1)).map_err(fail)?;
            self.writer.sink.WriteSample(self.writer.video, &sample).map_err(fail)?;
        }
        self.tell_written();
        Ok(())
    }

    fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String> {
        let Some(stream) = self.writer.audio else { return Ok(()) };
        self.scratch.clear();
        self.scratch.extend(pcm.iter().flat_map(|s| s.to_le_bytes()));
        self.writer.write_bytes(stream, &self.scratch, time, duration).map_err(|e| format!("The sound encoder failed: {}", e.message()))
    }

    fn finish(self: Box<Self>) -> Result<(), String> {
        unsafe { self.writer.sink.Finalize() }.map_err(|e| format!("Couldn't finish the video file: {}", e.message()))
    }
}

// MARK: Sound alone

/// An M4A of AAC sound, fed 48 kHz stereo (`ExportJob::start_audio`, which the dialog doesn't offer yet).
#[allow(dead_code)]
pub(super) struct AacFile {
    sink: IMFSinkWriter,
    stream: u32,
    /// Samples (per channel) written so far: the next piece's time.
    written: i64,
    pcm: Vec<i16>,
    bytes: Vec<u8>,
    _mf: MfThread,
}

#[allow(dead_code)]
impl AacFile {
    pub(super) fn create(path: &Path, rate: AacBitrate) -> Result<AacFile, String> {
        let mf = MfThread::new()?;
        let fail = |e: windows::core::Error| format!("Couldn't start the M4A file: {}", e.message());
        let sink = open_sink(path, false, None).map_err(fail)?;
        let stream = add_aac(&sink, rate.bytes_per_second()).map_err(fail)?;
        unsafe { sink.BeginWriting() }.map_err(fail)?;
        Ok(AacFile { sink, stream, written: 0, pcm: vec![], bytes: vec![], _mf: mf })
    }
}

impl super::audio_only::AudioSink for AacFile {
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
        unsafe { self.sink.WriteSample(self.stream, &sample) }.map_err(|e| format!("The sound encoder failed: {}", e.message()))?;
        self.written += frames;
        Ok(())
    }

    fn finish(self: Box<Self>) -> Result<(), String> {
        unsafe { self.sink.Finalize() }.map_err(|e| format!("Couldn't finish the M4A file: {}", e.message()))
    }
}
