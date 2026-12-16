//! One open video file: Media Foundation's source reader decodes it (on the graphics chip when it can), converts the
//! colours and shrinks it to the size asked (on the graphics chip too, with the device manager); this turns samples
//! into upright RGBA pictures. RGBA straight from the converter is asked for first, so copying a picture out is a
//! plain copy of its rows; BGRA, swapped on the processor, is the fallback.

use super::card::CardShare;
use super::com;
use std::sync::Arc;
use crate::media::maths::{self, Crop};
use crate::media::pixels;
use crate::media::Frame;
use editor_core::Time;
use std::path::Path;
use windows::core::{Interface, Result, GUID};
use windows::Win32::Foundation::E_FAIL;
use windows::Win32::Media::MediaFoundation::*;

const VIDEO: u32 = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;

/// RGBA in memory order (D3DFMT_A8B8G8R8, FourCC 32): what the screen's textures take, so no swapping is needed.
/// Not named by the `windows` crate.
const MF_VIDEO_FORMAT_ABGR32: GUID = GUID::from_u128(0x00000020_0000_0010_8000_00aa00389b71);

/// A decoded sample, not yet copied out of the decoder's memory (skipped samples never are, which saves time).
pub struct Decoded {
    pub sample: IMFSample,
    pub time: Time,
    pub duration: Time,
}

impl Decoded {
    /// True when this sample is the picture showing at `t`.
    pub fn covers(&self, t: Time) -> bool { t < self.time + self.duration }
}

/// What the reader hands out, as last told.
struct Output {
    width: u32,
    height: u32,
    stride: i32,
    /// The row length the type states, when it does (a P010 picture's rows are read with it).
    stride_said: Option<i32>,
    crop: Crop,
    opaque: bool,
    /// Red first in memory (ABGR32); otherwise blue first.
    rgba: bool,
    /// Degrees still to turn the picture clockwise.
    rotation: u32,
    /// The size (before turning) the picture should end up at, when the reader couldn't shrink it itself.
    target: (u32, u32),
}

pub struct VideoDecoder {
    reader: IMFSourceReader,
    native: (u32, u32),
    native_rotation: u32,
    pub max_width: u32,
    pub frame_len: Time,
    out: Output,
    /// Where the next sample starts (about): the end of the last one read, or at most the time last sought to.
    pub position: Option<Time>,
    pub at_end: bool,
    /// Opened with the graphics chip's decoder.
    pub hardware: bool,
    /// Pictures stay on the graphics card, handed over as NV12 textures (card.rs).
    card: Option<Arc<CardShare>>,
    /// How the file's colours are stored, for pictures left on the card.
    yuv: crate::render::gpu::Yuv,
    /// An HDR file read as P010, 10 bits, for the preview: `picture` gives `Frame::deep` too.
    p010: bool,
}

impl VideoDecoder {
    /// Opens `path` to decode pictures no wider than `max_width` once upright. With `gpu`, decoding and scaling run
    /// on the graphics chip.
    pub fn open(path: &Path, max_width: u32, gpu: bool) -> Result<VideoDecoder> { Self::open_with(path, max_width, gpu, None, false) }

    /// `open` for the preview: an HDR file (PQ or HLG) is read in 10 bits, so its steps don't band once its light
    /// is read (`Frame::deep`); other files as `open` does.
    pub fn open_preview(path: &Path, max_width: u32, gpu: bool) -> Result<VideoDecoder> {
        Self::open_with(path, max_width, gpu, None, true)
    }

    /// Opens `path` decoding on the graphics chip into NV12 that stays there (`picture` gives `Frame::card`).
    /// Fails for pictures that would still need turning, where the chip can't hand out NV12, and for HDR files
    /// (NV12 has 8 bits; `open_preview` reads those in 10).
    pub fn open_for_card(path: &Path, max_width: u32, share: Arc<CardShare>) -> Result<VideoDecoder> {
        Self::open_with(path, max_width, true, Some(share), false)
    }

    fn open_with(path: &Path, max_width: u32, gpu: bool, card: Option<Arc<CardShare>>, deep: bool) -> Result<VideoDecoder> {
        let manager = if gpu { com::gpu_manager() } else { None };
        if gpu && manager.is_none() { return Err(E_FAIL.into()); }
        let reader = com::open_reader(path, true, manager.as_ref())?;
        // SAFETY: plain calls on a reader we own; every result is checked.
        unsafe {
            reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
            reader.SetStreamSelection(VIDEO, true)?;
            let native = reader.GetNativeMediaType(VIDEO, 0)?;
            let (nw, nh) = maths::unpack_pair(native.GetUINT64(&MF_MT_FRAME_SIZE)?);
            if nw == 0 || nh == 0 { return Err(E_FAIL.into()); }
            let native_rotation = native.GetUINT32(&MF_MT_VIDEO_ROTATION).unwrap_or(0) % 360;
            let frame_len = native
                .GetUINT64(&MF_MT_FRAME_RATE)
                .ok()
                .map(maths::unpack_pair)
                .and_then(|(n, d)| maths::frame_rate_from_ratio(n, d))
                .map(|r| r.frame())
                .unwrap_or(Time(Time::PER_SECOND / 30));
            let want = maths::decode_size(nw, nh, native_rotation, max_width);
            let hdr = native.GetUINT32(&MF_MT_TRANSFER_FUNCTION).is_ok_and(|t| {
                let t = MFVideoTransferFunction(t as i32);
                t == MFVideoTransFunc_2084 || t == MFVideoTransFunc_HLG
            });
            if card.is_some() && hdr { return Err(E_FAIL.into()); }
            // If the reader can't give P010, as 8-bit like the rest.
            let p010 = deep && hdr && configure_p010(&reader).is_ok();
            if !p010 {
                if card.is_some() { configure_nv12(&reader, want)?; } else { configure(&reader, want)?; }
            }
            let out = output(&reader, (nw, nh), native_rotation, max_width)?;
            if card.is_some() && out.rotation != 0 { return Err(E_FAIL.into()); }
            let yuv = super::card::yuv_of(&reader);
            Ok(VideoDecoder {
                reader,
                yuv,
                native: (nw, nh),
                native_rotation,
                max_width,
                frame_len,
                out,
                position: Some(Time::ZERO),
                at_end: false,
                hardware: manager.is_some(),
                card,
                p010,
            })
        }
    }

    /// Bytes of one picture as handed out (for memory limits).
    pub fn frame_bytes(&self) -> usize {
        // NV12 on the card; 8-bit RGBA; or that and its 16-bit copy.
        let per = if self.card.is_some() { 3 } else if self.p010 { 24 } else { 8 };
        self.out.target.0 as usize * self.out.target.1 as usize * per / 2
    }

    /// Goes to the key frame at or before `t`; the next `read` decodes from there.
    pub fn seek(&mut self, t: Time) -> Result<()> {
        // The next sample starts at or before `t`.
        self.position = Some(t.max(Time::ZERO));
        self.at_end = false;
        com::seek(&self.reader, maths::hns_from_time(t.max(Time::ZERO)))
    }

    /// The next decoded sample, or None at the end of the file.
    pub fn read(&mut self) -> Result<Option<Decoded>> {
        // Gaps in a stream come as samples-less reads; give up on a file that only sends those.
        for _ in 0..64 {
            let mut flags = 0u32;
            let mut stamp = 0i64;
            let mut sample: Option<IMFSample> = None;
            // SAFETY: every out-pointer points at a live local.
            unsafe {
                self.reader.ReadSample(VIDEO, 0, None, Some(&mut flags), Some(&mut stamp), Some(&mut sample))?;
            }
            if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 { return Err(E_FAIL.into()); }
            if flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED.0 as u32 != 0 {
                // SAFETY: reads the reader's new output type.
                self.out = unsafe { output(&self.reader, self.native, self.native_rotation, self.max_width)? };
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 {
                self.at_end = true;
                return Ok(None);
            }
            let Some(sample) = sample else { continue };
            let start = maths::time_from_hns(stamp);
            // SAFETY: plain getter on a sample we hold.
            let length = unsafe { sample.GetSampleDuration() }
                .ok()
                .filter(|d| *d > 0)
                .map(maths::time_from_hns)
                .unwrap_or(self.frame_len);
            let time = maths::snap_to_frames(start, self.frame_len);
            let duration = (maths::snap_to_frames(start + length, self.frame_len) - time).max(Time(1));
            self.position = Some(time + duration);
            return Ok(Some(Decoded { sample, time, duration }));
        }
        Err(E_FAIL.into())
    }

    /// Copies a decoded sample out as an upright RGBA picture.
    pub fn picture(&self, d: &Decoded) -> Result<Frame> {
        let o = &self.out;
        if let Some(share) = &self.card {
            let card = share.share(&d.sample, o.crop, self.yuv).ok_or_else(|| windows::core::Error::from(E_FAIL))?;
            return Ok(Frame { width: o.crop.w & !1, height: o.crop.h & !1, rgba: vec![], card: Some(card), deep: None, time: d.time });
        }
        if self.p010 { return self.picture_p010(d); }
        // SAFETY: the buffer stays locked while `bytes` is used, and the slice is limited to the locked memory.
        let rgba = unsafe {
            let buffer = if d.sample.GetBufferCount()? == 1 {
                d.sample.GetBufferByIndex(0)?
            } else {
                d.sample.ConvertToContiguousBuffer()?
            };
            copy_out(&buffer, o)
        }
        .ok_or_else(|| windows::core::Error::from(E_FAIL))?;
        let (mut rgba, mut w, mut h) = (rgba, o.crop.w, o.crop.h);
        if (w, h) != o.target && o.target.0 > 0 && o.target.1 > 0 {
            rgba = maths::scale_rgba(&rgba, w, h, o.target.0, o.target.1);
            (w, h) = o.target;
        }
        if o.rotation != 0 { (rgba, w, h) = maths::rotate_rgba(rgba, w, h, o.rotation); }
        Ok(Frame { width: w, height: h, rgba, card: None, deep: None, time: d.time })
    }

    /// `picture` for a P010 sample: 16 bits a channel kept (`Frame::deep`), with the 8-bit copy, shrunk and turned
    /// as the 8-bit pictures are.
    fn picture_p010(&self, d: &Decoded) -> Result<Frame> {
        use crate::export::p010;
        let o = &self.out;
        let crop = (o.crop.x as usize, o.crop.y as usize, o.crop.w as usize, o.crop.h as usize);
        let px = crate::export::read_p010(&d.sample, o.width as usize, o.height as usize, o.stride_said, crop)
            .ok_or_else(|| windows::core::Error::from(E_FAIL))?;
        let (mut px, mut w, mut h) = (px, crop.2, crop.3);
        let target = (o.target.0 as usize, o.target.1 as usize);
        if (w, h) != target && target.0 > 0 && target.1 > 0 {
            px = p010::shrink(&px, w, h, target.0, target.1);
            (w, h) = target;
        }
        let (px, w, h) = p010::reorient(px, w, h, crate::export::quarter_turns(o.rotation / 90));
        let rgba = p010::to_rgba8(&px);
        let deep = Arc::new(px.into_iter().flatten().collect::<Vec<u16>>());
        Ok(Frame { width: w as u32, height: h as u32, rgba, card: None, deep: Some(deep), time: d.time })
    }
}

/// Asks the reader for P010 (10 bits) at the file's size, for HDR files in the preview. The decoder gives it
/// as it is: no resizing on the way (`picture_p010` shrinks).
unsafe fn configure_p010(reader: &IMFSourceReader) -> Result<()> {
    let t = MFCreateMediaType()?;
    t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
    t.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_P010)?;
    reader.SetCurrentMediaType(VIDEO, None, &t)
}

/// Asks the reader for BGRA at size `want`; falls back to the full size (shrunk on the processor later) and to
/// other forms of BGRA when the reader refuses.
unsafe fn configure(reader: &IMFSourceReader, want: (u32, u32)) -> Result<()> {
    let attempts: [(GUID, bool, bool); 6] = [
        (MF_VIDEO_FORMAT_ABGR32, true, true),
        (MF_VIDEO_FORMAT_ABGR32, true, false),
        (MFVideoFormat_RGB32, true, true),
        (MFVideoFormat_RGB32, true, false),
        (MFVideoFormat_RGB32, false, false),
        (MFVideoFormat_ARGB32, false, false),
    ];
    let mut last: windows::core::Error = E_FAIL.into();
    for (subtype, sized, progressive) in attempts {
        let attempt = (|| -> Result<()> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, &subtype)?;
            if sized { t.SetUINT64(&MF_MT_FRAME_SIZE, maths::pack_pair(want.0, want.1))?; }
            if progressive { t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?; }
            reader.SetCurrentMediaType(VIDEO, None, &t)
        })();
        match attempt {
            Ok(()) => return Ok(()),
            Err(e) => last = e,
        }
    }
    Err(last)
}

/// Asks the reader for NV12 at size `want` (or at the file's size), for pictures that stay on the graphics card.
unsafe fn configure_nv12(reader: &IMFSourceReader, want: (u32, u32)) -> Result<()> {
    let mut last: windows::core::Error = E_FAIL.into();
    for sized in [true, false] {
        let attempt = (|| -> Result<()> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            t.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            if sized { t.SetUINT64(&MF_MT_FRAME_SIZE, maths::pack_pair(want.0 & !1, want.1 & !1))?; }
            t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            reader.SetCurrentMediaType(VIDEO, None, &t)
        })();
        match attempt {
            Ok(()) => return Ok(()),
            Err(e) => last = e,
        }
    }
    Err(last)
}

/// Reads back what the reader will hand out and works out what is left to do on the processor.
unsafe fn output(reader: &IMFSourceReader, native: (u32, u32), native_rotation: u32, max_width: u32) -> Result<Output> {
    let cur = reader.GetCurrentMediaType(VIDEO)?;
    let (width, height) = maths::unpack_pair(cur.GetUINT64(&MF_MT_FRAME_SIZE)?);
    if width == 0 || height == 0 { return Err(E_FAIL.into()); }
    let subtype = cur.GetGUID(&MF_MT_SUBTYPE)?;
    let stride = match cur.GetUINT32(&MF_MT_DEFAULT_STRIDE) {
        Ok(s) => s as i32,
        Err(_) => MFGetStrideForBitmapInfoHeader(subtype.data1, width).unwrap_or(width as i32 * 4),
    };
    let mut crop = Crop { x: 0, y: 0, w: width, h: height };
    let mut area = [0u8; std::mem::size_of::<MFVideoArea>()];
    if cur.GetBlob(&MF_MT_MINIMUM_DISPLAY_APERTURE, &mut area, None).is_ok() {
        let a: MFVideoArea = std::ptr::read_unaligned(area.as_ptr() as *const MFVideoArea);
        let (x, y) = (a.OffsetX.value.max(0) as u32, a.OffsetY.value.max(0) as u32);
        let (w, h) = (a.Area.cx.max(0) as u32, a.Area.cy.max(0) as u32);
        if w > 0 && h > 0 && x + w <= width && y + h <= height { crop = Crop { x, y, w, h }; }
    }
    // The reader doesn't normally turn pictures; if it did (the size came back turned, or the turn was cleared),
    // don't turn them twice.
    let mut rotation = cur.GetUINT32(&MF_MT_VIDEO_ROTATION).unwrap_or(native_rotation) % 360;
    if rotation % 180 == 90 && native.0 != native.1 {
        let came_turned = (native.0 > native.1) != (width > height);
        if came_turned { rotation = 0; }
    }
    let target = maths::decode_size(crop.w, crop.h, rotation, max_width);
    Ok(Output {
        width,
        height,
        stride,
        stride_said: cur.GetUINT32(&MF_MT_DEFAULT_STRIDE).ok().map(|s| s as i32),
        crop,
        opaque: subtype != MFVideoFormat_ARGB32,
        rgba: subtype == MF_VIDEO_FORMAT_ABGR32,
        rotation,
        target,
    })
}

/// Unlocks a 2D buffer when dropped.
struct Locked2D<'a>(&'a IMF2DBuffer);
impl Drop for Locked2D<'_> {
    fn drop(&mut self) {
        // SAFETY: only made after a successful lock.
        let _ = unsafe { self.0.Unlock2D() };
    }
}

struct Locked<'a>(&'a IMFMediaBuffer);
impl Drop for Locked<'_> {
    fn drop(&mut self) {
        // SAFETY: only made after a successful lock.
        let _ = unsafe { self.0.Unlock() };
    }
}

/// The locked rows as tightly packed RGBA.
fn rows_to_rgba(bytes: &[u8], first_row: usize, pitch: isize, o: &Output) -> Option<Vec<u8>> {
    if o.rgba {
        pixels::copy_rgba(bytes, first_row, pitch, o.crop, o.opaque)
    } else {
        maths::bgra_to_rgba(bytes, first_row, pitch, o.crop, o.opaque)
    }
}

/// Copies the picture out of a locked buffer, whichever way the decoder lets it be locked.
unsafe fn copy_out(buffer: &IMFMediaBuffer, o: &Output) -> Option<Vec<u8>> {
    let row_bytes = o.width as usize * 4;
    let rows = o.height as usize;
    if let Ok(b2) = buffer.cast::<IMF2DBuffer2>() {
        let (mut scan0, mut pitch, mut start, mut len) = (std::ptr::null_mut(), 0i32, std::ptr::null_mut(), 0u32);
        if b2.Lock2DSize(MF2DBuffer_LockFlags_Read, &mut scan0, &mut pitch, &mut start, &mut len).is_ok() {
            let _unlock = Locked2D(&b2);
            if start.is_null() || scan0 < start { return None; }
            let bytes = std::slice::from_raw_parts(start as *const u8, len as usize);
            return rows_to_rgba(bytes, scan0.offset_from(start) as usize, pitch as isize, o);
        }
    }
    if let Ok(b2) = buffer.cast::<IMF2DBuffer>() {
        let (mut scan0, mut pitch) = (std::ptr::null_mut(), 0i32);
        if b2.Lock2D(&mut scan0, &mut pitch).is_ok() {
            let _unlock = Locked2D(&b2);
            if scan0.is_null() || (pitch.unsigned_abs() as usize) < row_bytes { return None; }
            let span = pitch.unsigned_abs() as usize * (rows - 1) + row_bytes;
            // The lowest address of the picture: the top row, or the bottom row when stored bottom-up.
            let (base, first_row) = if pitch >= 0 {
                (scan0 as *const u8, 0)
            } else {
                (scan0.offset(pitch as isize * (rows as isize - 1)) as *const u8, span - row_bytes)
            };
            let bytes = std::slice::from_raw_parts(base, span);
            return rows_to_rgba(bytes, first_row, pitch as isize, o);
        }
    }
    let mut data = std::ptr::null_mut();
    let mut len = 0u32;
    buffer.Lock(&mut data, None, Some(&mut len)).ok()?;
    let _unlock = Locked(buffer);
    if data.is_null() { return None; }
    let bytes = std::slice::from_raw_parts(data as *const u8, len as usize);
    let pitch = o.stride as isize;
    let first_row = if pitch < 0 { pitch.unsigned_abs() * (rows - 1) } else { 0 };
    rows_to_rgba(bytes, first_row, pitch, o)
}
