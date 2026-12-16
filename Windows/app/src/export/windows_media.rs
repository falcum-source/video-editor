//! Reading what the export needs on Windows: video frames and sound through Media Foundation's source reader (one
//! per clip, one seek, then read in order), pictures through WIC, titles drawn with DirectWrite on Direct2D.

use super::driver::{Media, VideoSource};
use super::picture::{self, Picture};
use super::plan;
use super::sound::{self, SoundSource};
use super::title::{Align, Backdrop, TitleLook};
use crate::media::{CardFrame, CardShare};
use editor_core::Time;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use windows::core::{Interface, HSTRING, PCWSTR};
use windows::Win32::Graphics::Direct2D::Common::{D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_RECT_F};
use windows::Win32::Graphics::Direct2D::{
    D2D1CreateFactory, ID2D1Factory, D2D1_DRAW_TEXT_OPTIONS_NONE, D2D1_FACTORY_TYPE_SINGLE_THREADED,
    D2D1_FEATURE_LEVEL_DEFAULT, D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_TYPE_DEFAULT,
    D2D1_RENDER_TARGET_USAGE_NONE, D2D1_ROUNDED_RECT, D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE,
};
use windows::Win32::Graphics::DirectWrite::{
    DWriteCreateFactory, IDWriteFactory, IDWriteFontCollection, DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL,
    DWRITE_FONT_STYLE_ITALIC, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT, DWRITE_MEASURING_MODE_NATURAL,
    DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING,
    DWRITE_TEXT_ALIGNMENT_TRAILING, DWRITE_TEXT_METRICS, DWRITE_WORD_WRAPPING_WRAP,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Imaging::{
    CLSID_WICImagingFactory, GUID_WICPixelFormat32bppPBGRA, IWICBitmapSource, IWICImagingFactory,
    WICBitmapCacheOnLoad, WICBitmapInterpolationModeFant, WICConvertBitmapSource, WICDecodeMetadataCacheOnDemand,
};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::StructuredStorage::{PropVariantClear, PropVariantToUInt16, PROPVARIANT};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::VT_I8;

/// COM and Media Foundation, started on a thread for as long as this lives. Declare it after the media objects
/// that need it, so it is dropped after them.
pub(super) struct MfThread { com: bool }

impl MfThread {
    pub(super) fn new() -> Result<MfThread, String> {
        // Already started on this thread (S_FALSE) is fine; another threading model only matters for objects
        // that care, and these don't.
        let com = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.is_ok();
        unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }.map_err(|e| {
            if com { unsafe { CoUninitialize() }; }
            format!("Windows' media engine didn't start: {e}")
        })?;
        Ok(MfThread { com })
    }
}

impl Drop for MfThread {
    fn drop(&mut self) {
        unsafe {
            let _ = MFShutdown();
            if self.com { CoUninitialize(); }
        }
    }
}

pub(super) struct MfMedia {
    wic: Option<IWICImagingFactory>,
    d2d: Option<ID2D1Factory>,
    dwrite: Option<IDWriteFactory>,
    fonts: Option<IDWriteFontCollection>,
    /// Set by `use_card`: video decoded on the graphics chip is handed to the renderer's device as it is.
    card: Option<Arc<CardShare>>,
    _mf: MfThread,
}

impl MfMedia {
    pub(super) fn new() -> Result<MfMedia, String> {
        Ok(MfMedia { wic: None, d2d: None, dwrite: None, fonts: None, card: None, _mf: MfThread::new()? })
    }

    fn wic(&mut self) -> windows::core::Result<IWICImagingFactory> {
        if self.wic.is_none() {
            self.wic = Some(unsafe { CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)? });
        }
        Ok(self.wic.clone().expect("just made"))
    }
}

impl Media for MfMedia {
    fn video(&mut self, path: &Path, from: Time) -> Result<Box<dyn VideoSource>, String> {
        if let Some(share) = &self.card {
            if let Ok(v) = CardVideo::open(path, from, share.clone()) { return Ok(Box::new(v)); }
        }
        MfVideo::open(path, from).map(|v| Box::new(v) as Box<dyn VideoSource>).map_err(|e| e.message())
    }

    fn video_in_memory(&mut self, path: &Path, from: Time) -> Option<Result<Box<dyn VideoSource>, String>> {
        Some(MfVideo::open(path, from).map(|v| Box::new(v) as Box<dyn VideoSource>).map_err(|e| e.message()))
    }

    fn use_card(&mut self, device: &wgpu::Device) -> bool {
        self.card = CardShare::new(device).map(Arc::new);
        self.card.is_some()
    }

    fn still(&mut self, path: &Path, max_side: u32) -> Result<Picture, String> {
        let wic = self.wic().map_err(|e| e.message())?;
        read_still(&wic, path, max_side).map_err(|e| e.message())
    }

    fn title(&mut self, look: &TitleLook, width: u32, height: u32) -> Result<Picture, String> {
        if self.d2d.is_none() {
            self.d2d = Some(unsafe { D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None) }.map_err(|e| e.message())?);
            let dwrite: IDWriteFactory = unsafe { DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED) }.map_err(|e| e.message())?;
            let mut fonts = None;
            unsafe { dwrite.GetSystemFontCollection(&mut fonts, false) }.map_err(|e| e.message())?;
            self.fonts = fonts;
            self.dwrite = Some(dwrite);
        }
        let wic = self.wic().map_err(|e| e.message())?;
        let (Some(d2d), Some(dwrite)) = (self.d2d.as_ref(), self.dwrite.as_ref()) else { return Err("No text drawing".into()) };
        draw_title(&wic, d2d, dwrite, self.fonts.as_ref(), look, width, height).map_err(|e| e.message())
    }

    fn sound(&mut self, path: &Path, from: Time) -> Result<Box<dyn SoundSource>, String> {
        MfSound::open(path, from).map(|s| Box::new(s) as Box<dyn SoundSource>).map_err(|e| e.message())
    }
}

// MARK: Source readers

const VIDEO_STREAM: u32 = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
const AUDIO_STREAM: u32 = MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32;

fn open_reader(path: &Path, stream: u32, subtype: &windows::core::GUID, video: bool) -> windows::core::Result<IMFSourceReader> {
    unsafe {
        let mut attributes = None;
        MFCreateAttributes(&mut attributes, 1)?;
        let attributes = attributes.ok_or_else(windows::core::Error::empty)?;
        // Lets the reader turn the decoder's YUV into RGB (and handle 10-bit and odd formats) for us.
        if video { attributes.SetUINT32(&MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1)?; }
        let reader = MFCreateSourceReaderFromURL(&HSTRING::from(path), &attributes)?;
        reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
        reader.SetStreamSelection(stream, true)?;
        let wanted = MFCreateMediaType()?;
        wanted.SetGUID(&MF_MT_MAJOR_TYPE, if video { &MFMediaType_Video } else { &MFMediaType_Audio })?;
        wanted.SetGUID(&MF_MT_SUBTYPE, subtype)?;
        reader.SetCurrentMediaType(stream, None, &wanted)?;
        Ok(reader)
    }
}

fn seek(reader: &IMFSourceReader, to_100ns: i64) -> windows::core::Result<()> {
    if to_100ns <= 0 { return Ok(()); }
    let mut at = PROPVARIANT::default();
    unsafe {
        let v = &mut *at.Anonymous.Anonymous;
        v.vt = VT_I8;
        v.Anonymous.hVal = to_100ns;
        reader.SetCurrentPosition(&windows::core::GUID::zeroed(), &at)
    }
}

/// The next sample of a stream with its time, None at its end. Gaps and ticks are skipped.
fn read_sample(reader: &IMFSourceReader, stream: u32, format_changed: &mut bool) -> Option<(IMFSample, i64, bool)> {
    for _ in 0..10_000 {
        let (mut flags, mut time, mut sample) = (0u32, 0i64, None);
        if unsafe { reader.ReadSample(stream, 0, None, Some(&mut flags), Some(&mut time), Some(&mut sample)) }.is_err() {
            return None;
        }
        if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 { *format_changed = true; }
        let ended = flags & (MF_SOURCE_READERF_ENDOFSTREAM.0 | MF_SOURCE_READERF_ERROR.0) as u32 != 0;
        if let Some(s) = sample { return Some((s, time, ended)); }
        if ended { return None; }
    }
    None
}

/// The decoded picture's layout, from the reader's current output type.
#[derive(Clone, Copy, Default)]
struct VideoFormat {
    width: usize,
    height: usize,
    /// Bytes from one row to the next, negative for bottom-up; None: not said.
    stride: Option<i32>,
    /// The part to show (codecs pad 1080 to 1088).
    crop: (usize, usize, usize, usize),
}

fn video_format(reader: &IMFSourceReader) -> windows::core::Result<VideoFormat> {
    unsafe {
        let t = reader.GetCurrentMediaType(VIDEO_STREAM)?;
        let size = t.GetUINT64(&MF_MT_FRAME_SIZE)?;
        let (width, height) = ((size >> 32) as usize, (size & 0xffff_ffff) as usize);
        let stride = t.GetUINT32(&MF_MT_DEFAULT_STRIDE).ok().map(|s| s as i32);
        let mut crop = (0, 0, width, height);
        let mut area = [0u8; std::mem::size_of::<MFVideoArea>()];
        if t.GetBlob(&MF_MT_MINIMUM_DISPLAY_APERTURE, &mut area, None).is_ok() {
            let a: MFVideoArea = std::ptr::read_unaligned(area.as_ptr() as *const MFVideoArea);
            let (x, y) = (a.OffsetX.value.max(0) as usize, a.OffsetY.value.max(0) as usize);
            let (w, h) = (a.Area.cx.max(0) as usize, a.Area.cy.max(0) as usize);
            if w > 0 && h > 0 && x + w <= width && y + h <= height { crop = (x, y, w, h); }
        }
        Ok(VideoFormat { width, height, stride, crop })
    }
}

/// Frame times come rounded: to 100 ns by Media Foundation (frame 2 of 30 fps video is stamped 666 667, a hair
/// after 2/30 s) or to the file's own time scale, which can be as coarse as a millisecond. Without this slack a
/// frame stamped just after the time asked was taken as not showing yet, and every third frame of 30 fps video was
/// exported as a repeat of the one before.
const STAMP_SLACK: Time = Time(Time::PER_SECOND / 1000);

struct MfVideo {
    reader: IMFSourceReader,
    format: VideoFormat,
    /// EXIF-style orientation that turns the stored frames upright (phones store upright video sideways).
    orientation: u16,
    next: Option<(IMFSample, Time)>,
    /// The frame to show, not yet copied out.
    pending: Option<IMFSample>,
    has_frame: bool,
    ended: bool,
    picture: Picture,
    /// An HDR file read as P010, 10 bits (export/p010.rs); otherwise 8-bit BGRA.
    p010: bool,
}

/// A decoded P010 sample's part `crop` (x, y, width, height) as 16-bit RGBA (export/p010.rs), not yet turned upright.
/// `width` × `height` is the decoded picture's size, `stride` its row length in bytes when the type says. None if
/// the buffer can't be read. The preview's decoder reads HDR files with it too (media/windows/video.rs).
pub(crate) fn read_p010(sample: &IMFSample, width: usize, height: usize, stride: Option<i32>,
                        crop: (usize, usize, usize, usize)) -> Option<Vec<[u16; 4]>> {
    let (cx, cy, cw, ch) = crop;
    if width == 0 || height < 2 || cw == 0 || ch == 0 || cx + cw > width || cy + ch > height { return None; }
    // SAFETY: the buffer stays locked while its rows are read, and every row read lies inside the locked length
    // (checked against `needed`, or a 2D lock, which covers the whole picture).
    unsafe {
        let buffer = sample.ConvertToContiguousBuffer().ok()?;
        let row_bytes = width * 2;
        // The brightness plane's first row and the distance between rows; the colour plane follows the
        // brightness plane's `height` rows.
        let (mut scan0, mut pitch, mut length) = (std::ptr::null_mut::<u8>(), 0i32, 0usize);
        let two_d = buffer.cast::<IMF2DBuffer>().ok();
        let locked = match &two_d {
            Some(b2) => b2.Lock2D(&mut scan0, &mut pitch).is_ok().then(|| { length = usize::MAX; }),
            None => {
                let mut len = 0u32;
                let ok = buffer.Lock(&mut scan0, None, Some(&mut len)).is_ok();
                pitch = stride.filter(|s| *s > 0).unwrap_or(row_bytes as i32);
                length = len as usize;
                ok.then_some(())
            }
        };
        locked?;
        let pitch_bytes = pitch as usize;
        let needed = pitch_bytes * (height + height / 2);
        let ok = !scan0.is_null() && pitch > 0 && pitch_bytes >= row_bytes && (length == usize::MAX || length >= needed);
        let mut out = None;
        if ok {
            let base = scan0 as *const u8;
            let values = |at: usize| std::slice::from_raw_parts(base.add(at) as *const u16, cw);
            let rows = crate::export::p010::P010Rows {
                width: cw,
                height: ch,
                y: |r: usize| values((r + cy) * pitch_bytes + cx * 2),
                uv: |r: usize| values((height + (r + cy / 2)) * pitch_bytes + (cx & !1) * 2),
            };
            out = Some(crate::export::p010::to_rgba16(&rows));
        }
        match &two_d { Some(b2) => { let _ = b2.Unlock2D(); } None => { let _ = buffer.Unlock(); } }
        out
    }
}

/// Whether a file's video is HDR (PQ or HLG), from its native type's transfer function.
fn is_hdr_video(path: &Path) -> bool {
    let Ok(reader) = open_native(path) else { return false };
    unsafe {
        reader.GetNativeMediaType(VIDEO_STREAM, 0).and_then(|t| t.GetUINT32(&MF_MT_TRANSFER_FUNCTION)).is_ok_and(|t| {
            let t = MFVideoTransferFunction(t as i32);
            t == MFVideoTransFunc_2084 || t == MFVideoTransFunc_HLG
        })
    }
}

fn open_native(path: &Path) -> windows::core::Result<IMFSourceReader> {
    unsafe { MFCreateSourceReaderFromURL(&HSTRING::from(path), None) }
}

impl MfVideo {
    fn open(path: &Path, from: Time) -> windows::core::Result<MfVideo> {
        // HDR files in 10 bits, so PQ's steps stay fine; if the reader can't give P010, as BGRA like the rest.
        let deep = if is_hdr_video(path) { open_reader(path, VIDEO_STREAM, &MFVideoFormat_P010, true).ok() } else { None };
        let p010 = deep.is_some();
        let reader = match deep { Some(r) => r, None => open_reader(path, VIDEO_STREAM, &MFVideoFormat_RGB32, true)? };
        // Degrees the stored frames must be turned clockwise to stand upright.
        let degrees = unsafe { reader.GetNativeMediaType(VIDEO_STREAM, 0).and_then(|t| t.GetUINT32(&MF_MT_VIDEO_ROTATION)) }.unwrap_or(0);
        let format = video_format(&reader)?;
        seek(&reader, plan::to_100ns(from))?;
        Ok(MfVideo {
            reader, format, orientation: picture::quarter_turns(degrees / 90), next: None, pending: None,
            has_frame: false, ended: false, picture: Picture::new(0, 0), p010,
        })
    }

    fn read(&mut self) -> Option<(IMFSample, Time)> {
        if self.ended { return None; }
        let mut changed = false;
        let got = read_sample(&self.reader, VIDEO_STREAM, &mut changed);
        if changed {
            match video_format(&self.reader) { Ok(f) => self.format = f, Err(_) => self.ended = true }
        }
        match got {
            Some((s, t, ended)) => {
                self.ended |= ended;
                Some((s, plan::from_100ns(t)))
            }
            None => {
                self.ended = true;
                None
            }
        }
    }

    /// Copies a decoded P010 frame out, upright and cropped, as 16-bit RGBA with its 8-bit copy. False if its
    /// buffer can't be read.
    fn copy_out_p010(&mut self, sample: &IMFSample) -> bool {
        let f = self.format;
        let Some(px) = read_p010(sample, f.width, f.height, f.stride, f.crop) else { return false };
        let (px, w, h) = crate::export::p010::reorient(px, f.crop.2, f.crop.3, self.orientation);
        crate::export::p010::into_picture(px, w, h, &mut self.picture);
        true
    }

    /// Copies a decoded frame out, upright and cropped. False if its buffer can't be read.
    fn copy_out(&mut self, sample: &IMFSample) -> bool {
        if self.p010 { return self.copy_out_p010(sample); }
        let f = self.format;
        let (cx, cy, cw, ch) = f.crop;
        if f.width == 0 || f.height == 0 || cw == 0 || ch == 0 { return false; }
        unsafe {
            let Ok(buffer) = sample.ConvertToContiguousBuffer() else { return false };
            let row_bytes = f.width * 4;
            if let Ok(b2) = buffer.cast::<IMF2DBuffer>() {
                let (mut scan0, mut pitch) = (std::ptr::null_mut::<u8>(), 0i32);
                if b2.Lock2D(&mut scan0, &mut pitch).is_err() { return false; }
                let ok = !scan0.is_null() && pitch.unsigned_abs() as usize >= row_bytes;
                if ok {
                    let row = |y: usize| {
                        std::slice::from_raw_parts(scan0.offset((y + cy) as isize * pitch as isize + (cx * 4) as isize), cw * 4)
                    };
                    picture::reorient(cw, ch, self.orientation, true, row, &mut self.picture);
                }
                let _ = b2.Unlock2D();
                return ok;
            }
            let (mut data, mut length) = (std::ptr::null_mut::<u8>(), 0u32);
            if buffer.Lock(&mut data, None, Some(&mut length)).is_err() { return false; }
            // Without a stride said, uncompressed RGB is bottom-up (Media Foundation's rule).
            let pitch = f.stride.unwrap_or(-(row_bytes as i32));
            let ok = !data.is_null() && pitch.unsigned_abs() as usize >= row_bytes
                && length as usize >= pitch.unsigned_abs() as usize * (f.height - 1) + row_bytes;
            if ok {
                let scan0 = if pitch < 0 { data.add(pitch.unsigned_abs() as usize * (f.height - 1)) } else { data };
                let row = |y: usize| {
                    std::slice::from_raw_parts(scan0.offset((y + cy) as isize * pitch as isize + (cx * 4) as isize), cw * 4)
                };
                picture::reorient(cw, ch, self.orientation, true, row, &mut self.picture);
            }
            let _ = buffer.Unlock();
            ok
        }
    }
}

impl VideoSource for MfVideo {
    fn advance(&mut self, source_time: Time) {
        loop {
            if self.next.is_none() { self.next = self.read(); }
            // The next frame is due, or there is nothing to show yet (a seek that landed a little late).
            let due = match &self.next {
                Some((_, t)) => *t <= source_time + STAMP_SLACK || (!self.has_frame && self.pending.is_none()),
                None => false,
            };
            if !due { break; }
            self.pending = self.next.take().map(|(s, _)| s);
        }
        // Only the frame that is shown is copied out; frames skipped over (a fast clip) never are.
        if let Some(sample) = self.pending.take() {
            if self.copy_out(&sample) { self.has_frame = true; }
        }
    }

    fn picture(&self) -> Option<&Picture> { self.has_frame.then_some(&self.picture) }
}

/// A video decoded on the graphics chip whose pictures stay there (zero-copy), handed to the renderer as NV12
/// textures. Turned pictures, and a file whose pictures can't be shared, are read as BGRA (`MfVideo`) instead.
struct CardVideo {
    path: PathBuf,
    reader: IMFSourceReader,
    share: Arc<CardShare>,
    format: VideoFormat,
    yuv: crate::render::gpu::Yuv,
    next: Option<(IMFSample, Time)>,
    pending: Option<IMFSample>,
    shown: Option<CardFrame>,
    ended: bool,
    /// Sharing failed: read in memory from here on.
    fallback: Option<MfVideo>,
}

impl CardVideo {
    fn open(path: &Path, from: Time, share: Arc<CardShare>) -> windows::core::Result<CardVideo> {
        let reader = share.open_reader(path)?;
        let degrees = unsafe { reader.GetNativeMediaType(VIDEO_STREAM, 0).and_then(|t| t.GetUINT32(&MF_MT_VIDEO_ROTATION)) }.unwrap_or(0);
        if degrees % 360 != 0 { return Err(windows::core::Error::empty()); }
        let format = video_format(&reader)?;
        seek(&reader, plan::to_100ns(from))?;
        let yuv = crate::media::yuv_of(&reader);
        Ok(CardVideo { path: path.to_path_buf(), reader, share, format, yuv, next: None, pending: None, shown: None, ended: false,
                       fallback: None })
    }

    fn read(&mut self) -> Option<(IMFSample, Time)> {
        if self.ended { return None; }
        let mut changed = false;
        let got = read_sample(&self.reader, VIDEO_STREAM, &mut changed);
        if changed {
            match video_format(&self.reader) { Ok(f) => self.format = f, Err(_) => self.ended = true }
        }
        match got {
            Some((s, t, ended)) => {
                self.ended |= ended;
                Some((s, plan::from_100ns(t)))
            }
            None => {
                self.ended = true;
                None
            }
        }
    }
}

impl VideoSource for CardVideo {
    fn advance(&mut self, source_time: Time) {
        if let Some(f) = &mut self.fallback { return f.advance(source_time); }
        loop {
            if self.next.is_none() { self.next = self.read(); }
            let due = match &self.next {
                Some((_, t)) => *t <= source_time + STAMP_SLACK || (self.shown.is_none() && self.pending.is_none()),
                None => false,
            };
            if !due { break; }
            self.pending = self.next.take().map(|(s, _)| s);
        }
        if let Some(sample) = self.pending.take() {
            let (x, y, w, h) = self.format.crop;
            let crop = crate::media::Crop { x: x as u32, y: y as u32, w: w as u32, h: h as u32 };
            match self.share.share(&sample, crop, self.yuv) {
                Some(c) => self.shown = Some(c),
                None => {
                    // Not shareable after all: the same file, read into memory, from here.
                    self.shown = None;
                    if let Ok(mut f) = MfVideo::open(&self.path, source_time) {
                        f.advance(source_time);
                        self.fallback = Some(f);
                    }
                }
            }
        }
    }

    fn picture(&self) -> Option<&Picture> { self.fallback.as_ref().and_then(|f| f.picture()) }

    fn card(&self) -> Option<&CardFrame> { if self.fallback.is_some() { None } else { self.shown.as_ref() } }
}

struct MfSound {
    reader: IMFSourceReader,
    /// The reader's number for the sound track played.
    stream: u32,
    rate: u32,
    channels: usize,
    /// Where the next piece is expected (file samples), once the first has been read.
    next_index: Option<i64>,
    ended: bool,
    scratch: Vec<f32>,
}

impl MfSound {
    fn open(path: &Path, from: Time) -> windows::core::Result<MfSound> {
        // "file?stream=2" is that file's third sound track (media::maths::stream_path).
        let (path, ordinal) = crate::media::maths::split_stream_path(path);
        let stream = if ordinal == 0 { AUDIO_STREAM } else {
            let probe = open_native(&path)?;
            nth_audio_stream(&probe, ordinal).ok_or_else(windows::core::Error::empty)?
        };
        let reader = open_reader(&path, stream, &MFAudioFormat_Float, false)?;
        let (rate, channels) = audio_format(&reader, stream)?;
        // A little early: a seek may land a little late, and the mixer skips what comes before.
        seek(&reader, plan::to_100ns(from) - 1_000_000)?;
        Ok(MfSound { reader, stream, rate, channels, next_index: None, ended: false, scratch: vec![] })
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

fn audio_format(reader: &IMFSourceReader, stream: u32) -> windows::core::Result<(u32, usize)> {
    unsafe {
        let t = reader.GetCurrentMediaType(stream)?;
        Ok((t.GetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND)?.max(1), t.GetUINT32(&MF_MT_AUDIO_NUM_CHANNELS)?.max(1) as usize))
    }
}

impl SoundSource for MfSound {
    fn rate(&self) -> u32 { self.rate }

    fn read(&mut self) -> Option<(i64, Vec<f32>)> {
        if self.ended { return None; }
        let mut changed = false;
        let Some((sample, time, ended)) = read_sample(&self.reader, self.stream, &mut changed) else {
            self.ended = true;
            return None;
        };
        self.ended = ended;
        if changed {
            match audio_format(&self.reader, self.stream) {
                Ok((rate, channels)) if rate == self.rate => self.channels = channels,
                // The mixer can't follow a change of rate mid-file: the rest is silent.
                _ => { self.ended = true; return None; }
            }
        }
        self.scratch.clear();
        unsafe {
            let buffer = sample.ConvertToContiguousBuffer().ok()?;
            let (mut data, mut length) = (std::ptr::null_mut::<u8>(), 0u32);
            buffer.Lock(&mut data, None, Some(&mut length)).ok()?;
            if !data.is_null() {
                let bytes = std::slice::from_raw_parts(data, length as usize);
                self.scratch.extend(bytes.as_chunks::<4>().0.iter().map(|b| f32::from_le_bytes(*b)));
            }
            let _ = buffer.Unlock();
        }
        let mut stereo = vec![];
        sound::to_stereo(&self.scratch, self.channels, &mut stereo);
        // Pieces follow on from each other; the time stamp is trusted for the first one, and after a real gap.
        let stamped = ((time as f64) * self.rate as f64 / 1e7).round() as i64;
        let index = match self.next_index {
            Some(next) if (stamped - next).abs() <= self.rate as i64 / 20 => next,
            _ => stamped,
        };
        self.next_index = Some(index + (stereo.len() / 2) as i64);
        Some((index, stereo))
    }
}

// MARK: Pictures and titles

fn read_still(wic: &IWICImagingFactory, path: &Path, max_side: u32) -> windows::core::Result<Picture> {
    unsafe {
        let decoder = wic.CreateDecoderFromFilename(&HSTRING::from(path), None, windows::Win32::Foundation::GENERIC_READ,
                                                    WICDecodeMetadataCacheOnDemand)?;
        let frame = decoder.GetFrame(0)?;
        let orientation = exif_orientation(&frame.GetMetadataQueryReader().ok());
        let (mut w, mut h) = (0u32, 0u32);
        frame.GetSize(&mut w, &mut h)?;
        if w == 0 || h == 0 { return Err(windows::core::Error::empty()); }
        let mut source: IWICBitmapSource = frame.cast()?;
        let longest = w.max(h);
        if longest > max_side.max(1) {
            let f = max_side.max(1) as f64 / longest as f64;
            (w, h) = (((w as f64 * f).round() as u32).max(1), ((h as f64 * f).round() as u32).max(1));
            let scaler = wic.CreateBitmapScaler()?;
            scaler.Initialize(&source, w, h, WICBitmapInterpolationModeFant)?;
            source = scaler.cast()?;
        }
        let converted = WICConvertBitmapSource(&GUID_WICPixelFormat32bppPBGRA, &source)?;
        let mut pixels = vec![0u8; w as usize * h as usize * 4];
        converted.CopyPixels(std::ptr::null(), w * 4, &mut pixels)?;
        let mut out = Picture::new(0, 0);
        let row_bytes = w as usize * 4;
        picture::reorient(w as usize, h as usize, orientation, false, |y| &pixels[y * row_bytes..(y + 1) * row_bytes], &mut out);
        Ok(out)
    }
}

/// A photo's EXIF orientation (1 when it has none).
fn exif_orientation(reader: &Option<windows::Win32::Graphics::Imaging::IWICMetadataQueryReader>) -> u16 {
    let Some(reader) = reader else { return 1 };
    for name in ["/app1/ifd/{ushort=274}", "/ifd/{ushort=274}"] {
        let wide = HSTRING::from(name);
        let mut value = PROPVARIANT::default();
        unsafe {
            if reader.GetMetadataByName(PCWSTR(wide.as_ptr()), &mut value).is_ok() {
                let o = PropVariantToUInt16(&value).unwrap_or(1);
                let _ = PropVariantClear(&mut value);
                if (1..=8).contains(&o) { return o; }
            }
        }
    }
    1
}

fn draw_title(wic: &IWICImagingFactory, d2d: &ID2D1Factory, dwrite: &IDWriteFactory, fonts: Option<&IDWriteFontCollection>,
              look: &TitleLook, width: u32, height: u32) -> windows::core::Result<Picture> {
    unsafe {
        let bitmap = wic.CreateBitmap(width, height, &GUID_WICPixelFormat32bppPBGRA, WICBitmapCacheOnLoad)?;
        let props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT { format: DXGI_FORMAT_B8G8R8A8_UNORM, alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED },
            dpiX: 96.0,
            dpiY: 96.0,
            usage: D2D1_RENDER_TARGET_USAGE_NONE,
            minLevel: D2D1_FEATURE_LEVEL_DEFAULT,
        };
        let target = d2d.CreateWicBitmapRenderTarget(&bitmap, &props)?;
        // Grey smoothing: ClearType's coloured edges look wrong on a transparent picture laid over video.
        target.SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);

        let family = look.families.iter().copied().find(|f| {
            let (mut index, mut exists) = (0u32, windows::core::BOOL(0));
            fonts.is_some_and(|c| c.FindFamilyName(&HSTRING::from(*f), &mut index, &mut exists).is_ok() && exists.as_bool())
        }).unwrap_or("Segoe UI");
        let size = look.font_size(height);
        let style = if look.italic { DWRITE_FONT_STYLE_ITALIC } else { DWRITE_FONT_STYLE_NORMAL };
        let format = dwrite.CreateTextFormat(&HSTRING::from(family), None, DWRITE_FONT_WEIGHT(look.weight as i32), style,
                                             DWRITE_FONT_STRETCH_NORMAL, size, &HSTRING::from("en-us"))?;
        format.SetTextAlignment(match look.align {
            Align::Leading => DWRITE_TEXT_ALIGNMENT_LEADING,
            Align::Center => DWRITE_TEXT_ALIGNMENT_CENTER,
            Align::Trailing => DWRITE_TEXT_ALIGNMENT_TRAILING,
        })?;
        format.SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER)?;
        format.SetWordWrapping(DWRITE_WORD_WRAPPING_WRAP)?;

        // The words wrap within the frame less a margin each side, and sit in its middle, as on the iPad.
        let (w, h) = (width as f32, height as f32);
        let margin = w * 0.06;
        let text: Vec<u16> = look.text.encode_utf16().collect();
        let color = |c: [f32; 4]| D2D1_COLOR_F { r: c[0], g: c[1], b: c[2], a: c[3] };

        target.BeginDraw();
        target.Clear(Some(&D2D1_COLOR_F { r: 0.0, g: 0.0, b: 0.0, a: 0.0 }));
        if look.backdrop != Backdrop::None && look.background[3] > 0.0 && !look.text.trim().is_empty() {
            let layout = dwrite.CreateTextLayout(&text, &format, (w - 2.0 * margin).max(1.0), h)?;
            let mut m = DWRITE_TEXT_METRICS::default();
            layout.GetMetrics(&mut m)?;
            let pad = size * 0.3;
            let rect = D2D_RECT_F {
                left: margin + m.left - pad, top: m.top - pad,
                right: margin + m.left + m.width + pad, bottom: m.top + m.height + pad,
            };
            let radius = match look.backdrop {
                Backdrop::Pill => (m.height / m.lineCount.max(1) as f32 + 2.0 * pad) / 2.0,
                _ => pad,
            };
            let brush = target.CreateSolidColorBrush(&color(look.background), None)?;
            target.FillRoundedRectangle(&D2D1_ROUNDED_RECT { rect, radiusX: radius, radiusY: radius }, &brush);
        }
        let brush = target.CreateSolidColorBrush(&color(look.color), None)?;
        let area = D2D_RECT_F { left: margin, top: 0.0, right: (w - margin).max(margin + 1.0), bottom: h };
        target.DrawText(&text, &format, &area, &brush, D2D1_DRAW_TEXT_OPTIONS_NONE, DWRITE_MEASURING_MODE_NATURAL);
        target.EndDraw(None, None)?;

        let mut out = Picture::new(width, height);
        bitmap.CopyPixels(std::ptr::null(), width * 4, &mut out.bgra)?;
        Ok(out)
    }
}

/// An RGBA picture saved as a JPEG with WIC (Windows' own encoder), `quality` 0…1.
pub(super) fn write_jpeg(dest: &Path, width: u32, height: u32, rgba: &[u8], quality: f64) -> Result<(), String> {
    use windows::Win32::Graphics::Imaging::{GUID_ContainerFormatJpeg, GUID_WICPixelFormat24bppBGR, WICBitmapEncoderNoCache};
    use windows::Win32::System::Com::StructuredStorage::{IPropertyBag2, PROPBAG2};
    let _mf = MfThread::new()?;
    let fail = |e: windows::core::Error| format!("Couldn't save the picture: {}", e.message());
    // WIC's JPEG encoder takes BGR, rows padded to whole 4 bytes.
    let stride = ((width * 3 + 3) & !3) as usize;
    let mut bgr = vec![0u8; stride * height as usize];
    for y in 0..height as usize {
        for x in 0..width as usize {
            let s = (y * width as usize + x) * 4;
            let d = y * stride + x * 3;
            bgr[d] = rgba[s + 2];
            bgr[d + 1] = rgba[s + 1];
            bgr[d + 2] = rgba[s];
        }
    }
    unsafe {
        let wic: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER).map_err(fail)?;
        let stream = wic.CreateStream().map_err(fail)?;
        stream.InitializeFromFilename(&HSTRING::from(dest), windows::Win32::Foundation::GENERIC_WRITE.0).map_err(fail)?;
        let encoder = wic.CreateEncoder(&GUID_ContainerFormatJpeg, std::ptr::null()).map_err(fail)?;
        encoder.Initialize(&stream, WICBitmapEncoderNoCache).map_err(fail)?;
        let mut frame = None;
        let mut props: Option<IPropertyBag2> = None;
        encoder.CreateNewFrame(&mut frame, &mut props).map_err(fail)?;
        let frame = frame.ok_or("Couldn't save the picture.")?;
        if let Some(props) = &props {
            // The quality, if the encoder takes it; its own default otherwise.
            let name = HSTRING::from("ImageQuality");
            let option = PROPBAG2 { pstrName: windows::core::PWSTR(name.as_ptr() as *mut u16), ..Default::default() };
            let value = windows::Win32::System::Variant::VARIANT::from(quality.clamp(0.0, 1.0) as f32);
            let _ = props.Write(1, &option, &value);
        }
        frame.Initialize(props.as_ref()).map_err(fail)?;
        frame.SetSize(width, height).map_err(fail)?;
        let mut format = GUID_WICPixelFormat24bppBGR;
        frame.SetPixelFormat(&mut format).map_err(fail)?;
        frame.WritePixels(height, stride as u32, &bgr).map_err(fail)?;
        frame.Commit().map_err(fail)?;
        encoder.Commit().map_err(fail)?;
    }
    Ok(())
}
