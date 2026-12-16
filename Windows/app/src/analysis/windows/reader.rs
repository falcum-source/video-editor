//! Reading a file's pictures and sound one after another with Media Foundation's source reader, for the analyses,
//! proxies and reversed copies. The reader decodes (on the graphics chip when it can), converts to BGRA and scales;
//! this copies the pictures out as RGBA, turning them upright when asked.

use super::{ensure, hns_from_time, pack, time_from_hns, unpack, unreadable, wide};
use crate::analysis::frames::{self, FrameRequest, FrameSource, Picture, SoundChunk, SoundSource, SourceInfo};
use crate::analysis::job::{AnalysisError, AnalysisResult};
use editor_core::Time;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use windows::core::{Interface, GUID, PCWSTR};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
use windows::Win32::Graphics::Direct3D11::{
    D3D11CreateDevice, ID3D11Device, ID3D11Multithread, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_SDK_VERSION,
};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PropVariantToUInt64, PROPVARIANT};
use windows::Win32::System::Variant::VT_I8;

const VIDEO: u32 = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
const AUDIO: u32 = MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32;

/// The graphics chip for decoding, shared by the analyses' readers (the device is switched to multithread
/// protection and Media Foundation's device manager is free-threaded).
struct Gpu(IMFDXGIDeviceManager, #[allow(dead_code)] ID3D11Device);
// SAFETY: see above; both are only used through their thread-safe methods.
unsafe impl Send for Gpu {}
unsafe impl Sync for Gpu {}

static GPU: OnceLock<Option<Gpu>> = OnceLock::new();

pub(super) fn gpu_manager() -> Option<IMFDXGIDeviceManager> {
    GPU.get_or_init(|| {
        ensure();
        // SAFETY: standard D3D11 device creation; every out-parameter is checked.
        unsafe {
            let mut device: Option<ID3D11Device> = None;
            D3D11CreateDevice(None, D3D_DRIVER_TYPE_HARDWARE, Default::default(),
                D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT, None, D3D11_SDK_VERSION,
                Some(&mut device), None, None).ok()?;
            let device = device?;
            if let Ok(mt) = device.cast::<ID3D11Multithread>() { let _ = mt.SetMultithreadProtected(true); }
            let mut token = 0u32;
            let mut manager: Option<IMFDXGIDeviceManager> = None;
            MFCreateDXGIDeviceManager(&mut token, &mut manager).ok()?;
            let manager = manager?;
            manager.ResetDevice(&device, token).ok()?;
            Some(Gpu(manager, device))
        }
    }).as_ref().map(|g| g.0.clone())
}

/// Opens a source reader; `video` asks it to convert and scale pictures (on `gpu` when given).
pub fn open_reader(path: &Path, video: bool, gpu: Option<&IMFDXGIDeviceManager>) -> windows::core::Result<IMFSourceReader> {
    ensure();
    let url = wide(path);
    // SAFETY: attribute store and reader creation; `url` outlives the call.
    unsafe {
        let mut attrs: Option<IMFAttributes> = None;
        MFCreateAttributes(&mut attrs, 3)?;
        let attrs = attrs.ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
        if video {
            attrs.SetUINT32(&MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1)?;
            attrs.SetUINT32(&MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1)?;
            if let Some(m) = gpu { attrs.SetUnknown(&MF_SOURCE_READER_D3D_MANAGER, m)?; }
        }
        MFCreateSourceReaderFromURL(PCWSTR(url.as_ptr()), &attrs)
    }
}

/// Seeks a reader to `t`.
fn seek(reader: &IMFSourceReader, t: Time) -> windows::core::Result<()> {
    let mut pv = PROPVARIANT::default();
    // SAFETY: writing the tag and the matching member of a zeroed union; GUID_NULL means 100 ns units.
    unsafe {
        let inner = &mut *pv.Anonymous.Anonymous;
        inner.vt = VT_I8;
        inner.Anonymous.hVal = hns_from_time(t.max(Time::ZERO));
        let result = reader.SetCurrentPosition(&GUID::zeroed(), &pv);
        let _ = PropVariantClear(&mut pv);
        result
    }
}

/// The file's length (zero when it doesn't say).
pub fn duration(reader: &IMFSourceReader) -> Time {
    // SAFETY: reads an attribute into a variant that is cleared afterwards.
    unsafe {
        let Ok(mut pv) = reader.GetPresentationAttribute(MF_SOURCE_READER_MEDIASOURCE.0 as u32, &MF_PD_DURATION) else { return Time::ZERO };
        let hns = PropVariantToUInt64(&pv).unwrap_or(0);
        let _ = PropVariantClear(&mut pv);
        time_from_hns(hns.min(i64::MAX as u64) as i64)
    }
}

/// A frame rate as a frame length (a thirtieth of a second when unknown).
pub fn frame_len(native: &IMFMediaType) -> Time {
    // SAFETY: plain attribute read.
    let (n, d) = unsafe { native.GetUINT64(&MF_MT_FRAME_RATE) }.map(unpack).unwrap_or((30, 1));
    if n == 0 || d == 0 { return Time(Time::PER_SECOND / 30); }
    Time((Time::PER_SECOND as i128 * d as i128 / n as i128) as i64).max(Time(1))
}

/// A video file's pictures, one after another.
pub struct MfFrameSource {
    reader: IMFSourceReader,
    path: PathBuf,
    request: FrameRequest,
    /// The stored picture's size and the degrees to turn it clockwise to show it upright.
    native: (u32, u32),
    rotation: u32,
    /// What the reader hands out, and the size the pictures should end up at before turning.
    out: (u32, u32, i32),
    crop: (u32, u32, u32, u32),
    target: (u32, u32),
    frame_len: Time,
    duration: Time,
}

// SAFETY: the reader is made in the multithreaded COM apartment and used by one thread at a time (the source is
// moved to the analysis thread and stays there).
unsafe impl Send for MfFrameSource {}

impl MfFrameSource {
    pub fn open(path: &Path, request: FrameRequest) -> AnalysisResult<MfFrameSource> {
        if !path.is_file() { return Err(AnalysisError::Unreadable(format!("{} is missing.", path.display()))); }
        // The graphics chip first; software decoding when it refuses this file.
        let mut last = None;
        for gpu in [gpu_manager(), None] {
            match Self::open_with(path, request, gpu.as_ref()) {
                Ok(s) => return Ok(s),
                Err(e) => last = Some(e),
            }
        }
        Err(last.unwrap_or(AnalysisError::NoVideo))
    }

    fn open_with(path: &Path, request: FrameRequest, gpu: Option<&IMFDXGIDeviceManager>) -> AnalysisResult<MfFrameSource> {
        let reader = open_reader(path, true, gpu).map_err(unreadable(path))?;
        // SAFETY: plain calls on a reader we own; every result is checked.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false).map_err(unreadable(path))?;
            reader.SetStreamSelection(VIDEO, true).map_err(|_| AnalysisError::NoVideo)?;
            let native_type = reader.GetNativeMediaType(VIDEO, 0).map_err(|_| AnalysisError::NoVideo)?;
            let native = unpack(native_type.GetUINT64(&MF_MT_FRAME_SIZE).map_err(unreadable(path))?);
            if native.0 == 0 || native.1 == 0 { return Err(AnalysisError::NoVideo); }
            let rotation = native_type.GetUINT32(&MF_MT_VIDEO_ROTATION).unwrap_or(0) % 360;
            let target = match (request.exact, request.long_side) {
                (Some(size), _) => size,
                (None, Some(long)) => frames::fitted_size(native.0, native.1, long),
                (None, None) => native,
            };
            configure(&reader, target).map_err(unreadable(path))?;
            let mut source = MfFrameSource {
                reader, path: path.to_path_buf(), request, native, rotation, out: (0, 0, 0), crop: (0, 0, 0, 0), target,
                frame_len: frame_len(&native_type), duration: Time::ZERO,
            };
            source.duration = duration(&source.reader);
            source.read_output().map_err(unreadable(path))?;
            Ok(source)
        }
    }

    /// Reads back what the reader hands out.
    unsafe fn read_output(&mut self) -> windows::core::Result<()> {
        let cur = self.reader.GetCurrentMediaType(VIDEO)?;
        let (w, h) = unpack(cur.GetUINT64(&MF_MT_FRAME_SIZE)?);
        if w == 0 || h == 0 { return Err(windows::Win32::Foundation::E_FAIL.into()); }
        let subtype = cur.GetGUID(&MF_MT_SUBTYPE)?;
        let stride = match cur.GetUINT32(&MF_MT_DEFAULT_STRIDE) {
            Ok(s) => s as i32,
            Err(_) => MFGetStrideForBitmapInfoHeader(subtype.data1, w).unwrap_or(w as i32 * 4),
        };
        self.out = (w, h, stride);
        self.crop = (0, 0, w, h);
        let mut area = [0u8; std::mem::size_of::<MFVideoArea>()];
        if cur.GetBlob(&MF_MT_MINIMUM_DISPLAY_APERTURE, &mut area, None).is_ok() {
            let a: MFVideoArea = std::ptr::read_unaligned(area.as_ptr() as *const MFVideoArea);
            let (x, y) = (a.OffsetX.value.max(0) as u32, a.OffsetY.value.max(0) as u32);
            let (cw, ch) = (a.Area.cx.max(0) as u32, a.Area.cy.max(0) as u32);
            if cw > 0 && ch > 0 && x + cw <= w && y + ch <= h { self.crop = (x, y, cw, ch); }
        }
        // A reader that turned the picture itself (the size came back turned) mustn't have it turned twice.
        if self.rotation % 180 == 90 && self.native.0 != self.native.1 && (self.native.0 > self.native.1) != (w > h) {
            self.rotation = 0;
        }
        Ok(())
    }

    fn upright_size(&self) -> (u32, u32) {
        if self.request.upright && self.rotation % 180 == 90 { (self.target.1, self.target.0) } else { self.target }
    }

    /// Copies a sample out as RGBA at the target size, turned upright when asked.
    unsafe fn picture(&self, sample: &IMFSample) -> Option<(Vec<u8>, u32, u32)> {
        let buffer = sample.ConvertToContiguousBuffer().ok()?;
        let (w, h, stride) = self.out;
        let row = w as usize * 4;
        let (mut scan0, mut pitch) = (std::ptr::null_mut::<u8>(), stride);
        let two_d = buffer.cast::<IMF2DBuffer>().ok();
        let mut plain = false;
        if let Some(b) = &two_d {
            if b.Lock2D(&mut scan0, &mut pitch).is_err() { scan0 = std::ptr::null_mut(); }
        }
        if scan0.is_null() {
            let mut len = 0u32;
            buffer.Lock(&mut scan0, None, Some(&mut len)).ok()?;
            plain = true;
            if (len as usize) < row * h as usize { let _ = buffer.Unlock(); return None; }
            if pitch < 0 { scan0 = scan0.offset(pitch.unsigned_abs() as isize * (h as isize - 1)); }
        }
        let (cx, cy, cw, ch) = self.crop;
        let mut rgba = vec![0u8; cw as usize * ch as usize * 4];
        if pitch.unsigned_abs() as usize >= row {
            for y in 0..ch as usize {
                let src = scan0.offset(pitch as isize * (y + cy as usize) as isize + cx as isize * 4);
                let line = std::slice::from_raw_parts(src, cw as usize * 4);
                for (d, s) in rgba[y * cw as usize * 4..(y + 1) * cw as usize * 4].as_chunks_mut::<4>().0.iter_mut().zip(line.as_chunks::<4>().0) {
                    *d = [s[2], s[1], s[0], 255];
                }
            }
        }
        if plain { let _ = buffer.Unlock(); } else if let Some(b) = &two_d { let _ = b.Unlock2D(); }
        let (mut rgba, mut pw, mut ph) = (rgba, cw, ch);
        if (pw, ph) != self.target && self.target.0 > 0 && self.target.1 > 0 {
            rgba = frames::scale_rgba(&rgba, pw, ph, self.target.0, self.target.1);
            (pw, ph) = self.target;
        }
        if self.request.upright && self.rotation != 0 { (rgba, pw, ph) = frames::rotate_rgba(rgba, pw, ph, self.rotation); }
        Some((rgba, pw, ph))
    }
}

/// Asks the reader for BGRA at size `want`, falling back to the file's size (scaled here afterwards).
unsafe fn configure(reader: &IMFSourceReader, want: (u32, u32)) -> windows::core::Result<()> {
    let mut last: windows::core::Error = windows::Win32::Foundation::E_FAIL.into();
    for (subtype, sized) in [(MFVideoFormat_RGB32, true), (MFVideoFormat_RGB32, false), (MFVideoFormat_ARGB32, false)] {
        let attempt = (|| -> windows::core::Result<()> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, &subtype)?;
            if sized { t.SetUINT64(&MF_MT_FRAME_SIZE, pack(want.0, want.1))?; }
            reader.SetCurrentMediaType(VIDEO, None, &t)
        })();
        match attempt { Ok(()) => return Ok(()), Err(e) => last = e }
    }
    Err(last)
}

impl FrameSource for MfFrameSource {
    fn info(&self) -> SourceInfo {
        let (w, h) = self.upright_size();
        let upright = if self.rotation % 180 == 90 { (self.native.1, self.native.0) } else { self.native };
        SourceInfo {
            width: w, height: h, aspect: upright.0 as f64 / upright.1.max(1) as f64,
            rotation: if self.request.upright { 0 } else { self.rotation },
            frame_len: self.frame_len, duration: self.duration,
        }
    }

    fn seek(&mut self, t: Time) -> AnalysisResult<()> { seek(&self.reader, t).map_err(unreadable(&self.path)) }

    fn next_frame(&mut self) -> AnalysisResult<Option<Picture>> {
        // Gaps come as reads without a sample; give up on a file that only sends those.
        for _ in 0..256 {
            let (mut flags, mut stamp, mut sample) = (0u32, 0i64, None::<IMFSample>);
            // SAFETY: every out-pointer points at a live local.
            unsafe { self.reader.ReadSample(VIDEO, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample)) }
                .map_err(unreadable(&self.path))?;
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(AnalysisError::Unreadable(format!("{} couldn't be decoded.", self.path.display()))); }
            if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 {
                // SAFETY: reads the reader's new output type.
                unsafe { self.read_output() }.map_err(unreadable(&self.path))?;
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { return Ok(None); }
            let Some(sample) = sample else { continue };
            let time = time_from_hns(stamp);
            // SAFETY: plain getter on a sample we hold.
            let duration = unsafe { sample.GetSampleDuration() }.ok().filter(|d| *d > 0).map(time_from_hns).unwrap_or(self.frame_len);
            // SAFETY: the sample is held while it is copied.
            let Some((rgba, width, height)) = (unsafe { self.picture(&sample) }) else { continue };
            return Ok(Some(Picture { width, height, rgba, time, duration }));
        }
        Err(AnalysisError::Unreadable(format!("{} sends no pictures.", self.path.display())))
    }
}

/// A file's sound (its first sound track, or the one a "file?stream=N" path names) as 32-bit float samples at its
/// own rate and channels.
pub struct MfSoundSource {
    reader: IMFSourceReader,
    /// The reader's stream number of the sound track read.
    stream: u32,
    path: PathBuf,
    rate: u32,
    channels: usize,
}

// SAFETY: as for MfFrameSource.
unsafe impl Send for MfSoundSource {}

impl MfSoundSource {
    pub fn open(path: &Path) -> AnalysisResult<MfSoundSource> {
        let (file, ordinal) = crate::media::maths::split_stream_path(path);
        let path = file.as_path();
        if !path.is_file() { return Err(AnalysisError::Unreadable(format!("{} is missing.", path.display()))); }
        let reader = open_reader(path, false, None).map_err(unreadable(path))?;
        let no_sound = |_| AnalysisError::Unreadable(format!("{} has no sound.", path.display()));
        let audio = if ordinal == 0 { AUDIO } else {
            nth_audio_stream(&reader, ordinal).ok_or_else(|| AnalysisError::Unreadable(format!("{} has no sound track {}.", path.display(), ordinal + 1)))?
        };
        // SAFETY: plain calls on a reader we own; every result is checked.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false).map_err(unreadable(path))?;
            reader.SetStreamSelection(audio, true).map_err(no_sound)?;
            let native = reader.GetNativeMediaType(audio, 0).map_err(no_sound)?;
            let rate = native.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND).unwrap_or(48_000);
            let channels = native.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS).unwrap_or(2).clamp(1, 8);
            let t = MFCreateMediaType().map_err(unreadable(path))?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio).map_err(unreadable(path))?;
            t.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float).map_err(unreadable(path))?;
            t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, rate).map_err(unreadable(path))?;
            t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, channels).map_err(unreadable(path))?;
            t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 32).map_err(unreadable(path))?;
            t.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, channels * 4).map_err(unreadable(path))?;
            t.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, rate * channels * 4).map_err(unreadable(path))?;
            reader.SetCurrentMediaType(audio, None, &t).map_err(unreadable(path))?;
            // What it actually hands out.
            let cur = reader.GetCurrentMediaType(audio).map_err(unreadable(path))?;
            let rate = cur.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND).unwrap_or(rate);
            let channels = cur.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS).unwrap_or(channels) as usize;
            Ok(MfSoundSource { reader, stream: audio, path: path.to_path_buf(), rate, channels })
        }
    }
}

/// The reader's stream number of the file's `ordinal`-th sound track.
fn nth_audio_stream(reader: &IMFSourceReader, ordinal: usize) -> Option<u32> {
    let mut seen = 0;
    for stream in 0..64u32 {
        // SAFETY: plain getters; an error means there is no such stream.
        let Ok(t) = (unsafe { reader.GetNativeMediaType(stream, 0) }) else { return None };
        if unsafe { t.GetGUID(&MF_MT_MAJOR_TYPE) }.is_ok_and(|g| g == MFMediaType_Audio) {
            if seen == ordinal { return Some(stream); }
            seen += 1;
        }
    }
    None
}

impl SoundSource for MfSoundSource {
    fn rate(&self) -> u32 { self.rate }
    fn channels(&self) -> usize { self.channels }
    fn seek(&mut self, t: Time) -> AnalysisResult<()> { seek(&self.reader, t).map_err(unreadable(&self.path)) }

    fn next_chunk(&mut self) -> AnalysisResult<Option<SoundChunk>> {
        for _ in 0..256 {
            let (mut flags, mut stamp, mut sample) = (0u32, 0i64, None::<IMFSample>);
            // SAFETY: every out-pointer points at a live local.
            unsafe { self.reader.ReadSample(self.stream, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample)) }
                .map_err(unreadable(&self.path))?;
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(AnalysisError::Unreadable(format!("{}'s sound couldn't be decoded.", self.path.display()))); }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { return Ok(None); }
            let Some(sample) = sample else { continue };
            // SAFETY: the buffer stays locked while it is copied, and the slice is limited to the locked length.
            let samples = unsafe {
                let buffer = sample.ConvertToContiguousBuffer().map_err(unreadable(&self.path))?;
                let (mut data, mut len) = (std::ptr::null_mut::<u8>(), 0u32);
                buffer.Lock(&mut data, None, Some(&mut len)).map_err(unreadable(&self.path))?;
                let out: Vec<f32> = if data.is_null() { vec![] } else {
                    std::slice::from_raw_parts(data as *const u8, len as usize).as_chunks::<4>().0.iter()
                        .map(|b| f32::from_le_bytes(*b)).collect()
                };
                let _ = buffer.Unlock();
                out
            };
            return Ok(Some(SoundChunk { start: time_from_hns(stamp), samples }));
        }
        Ok(None)
    }
}
