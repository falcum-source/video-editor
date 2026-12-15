//! Frames and sound handed to the analyses, from a decoder (`open_video`, `open_sound`: Media Foundation on
//! Windows) or, in tests, made up. Also the picture arithmetic they share: grey levels, shrinking, turning and the
//! NV12 the video encoders take.

use super::job::{AnalysisError, AnalysisResult, Cancel};
use editor_core::{Time, TimeRange};
use std::path::Path;

/// A decoded picture: RGBA, 8 bits each, rows top to bottom, no padding, with its media time.
#[derive(Clone, Debug, PartialEq)]
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
    /// The media time it is shown from.
    pub time: Time,
    /// How long it is shown.
    pub duration: Time,
}

/// What a source hands out.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SourceInfo {
    /// The size of the pictures handed out.
    pub width: u32,
    pub height: u32,
    /// The upright picture's width over its height (as the clip is shown).
    pub aspect: f64,
    /// Degrees the stored picture is turned clockwise to show it upright (0 when the source turns it already).
    pub rotation: u32,
    /// The file's usual frame length.
    pub frame_len: Time,
    /// The file's length (zero when unknown).
    pub duration: Time,
}

/// Where pictures come from, one after another in time order from a place sought to.
pub trait FrameSource: Send {
    fn info(&self) -> SourceInfo;
    /// The next `next_frame` starts at or before `t` (decoders go back to a key frame).
    fn seek(&mut self, t: Time) -> AnalysisResult<()>;
    /// The next picture, or None at the end.
    fn next_frame(&mut self) -> AnalysisResult<Option<Picture>>;
}

/// How pictures should be handed out.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FrameRequest {
    /// The longer side of the pictures handed out at most (None: the file's size). Never larger than the file.
    pub long_side: Option<u32>,
    /// An exact size (before turning), for proxies; wins over `long_side`.
    pub exact: Option<(u32, u32)>,
    /// Turned upright (for analysis) or as stored with `rotation` left to the player (for copies of the file).
    pub upright: bool,
}

impl FrameRequest {
    /// Small upright frames for analysis.
    pub fn analysis(long_side: u32) -> FrameRequest { FrameRequest { long_side: Some(long_side), exact: None, upright: true } }
}

/// Opens a video file's pictures. On Windows: Media Foundation, on the graphics chip when it can.
pub fn open_video(path: &Path, request: FrameRequest) -> AnalysisResult<Box<dyn FrameSource>> {
    #[cfg(windows)]
    {
        super::windows::reader::MfFrameSource::open(path, request).map(|s| Box::new(s) as Box<dyn FrameSource>)
    }
    #[cfg(not(windows))]
    {
        let _ = request;
        Err(AnalysisError::NotAvailable(format!("Reading {} needs Windows.", path.display())))
    }
}

/// Every frame from `range.start` until `range.end`, in order. `each` returns false to stop early. A decoder can
/// hand over a frame from just before the range (the one shown at its start): those are skipped.
pub fn for_each_frame(source: &mut dyn FrameSource, range: TimeRange, cancel: &Cancel,
                      mut each: impl FnMut(Picture) -> AnalysisResult<bool>) -> AnalysisResult<()> {
    source.seek(range.start)?;
    let slack = Time::seconds(0.001);
    while let Some(frame) = source.next_frame()? {
        cancel.check()?;
        if frame.time >= range.end() { break; }
        if frame.time + slack < range.start { continue; }
        if !each(frame)? { break; }
    }
    Ok(())
}

/// The frames of a stretch from its end back to its start, read forwards a `piece` at a time so only one piece is
/// held at once.
pub fn for_each_frame_backwards(source: &mut dyn FrameSource, range: TimeRange, piece: Time, cancel: &Cancel,
                                mut each: impl FnMut(Picture) -> AnalysisResult<bool>) -> AnalysisResult<()> {
    let piece = piece.max(Time(1));
    let mut end = range.end();
    while end > range.start {
        let start = range.start.max(end - piece);
        let mut frames = vec![];
        for_each_frame(source, TimeRange::new(start, end - start), cancel, |f| { frames.push(f); Ok(true) })?;
        for frame in frames.into_iter().rev() {
            cancel.check()?;
            if !each(frame)? { return Ok(()); }
        }
        end = start;
    }
    Ok(())
}

/// Where pictures go to be encoded: Media Foundation's H.264 writer on Windows (`windows/writer.rs`), a list in
/// tests.
pub trait VideoSink: Send {
    /// One picture, shown from `time` for `duration` (times of the new file). Pictures come in time order.
    fn write(&mut self, picture: &Picture, time: Time, duration: Time) -> AnalysisResult<()>;
    /// Ends the file at `end`; nothing is written after.
    fn finish(&mut self, end: Time) -> AnalysisResult<()>;
}

/// What a video encoder is asked to make.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VideoSettings {
    /// Encoded size (even sides).
    pub width: u32,
    pub height: u32,
    pub frames_per_second: f64,
    pub bits_per_second: u32,
    /// Frames between key frames at most.
    pub key_frame_interval: u32,
    /// Degrees clockwise the player turns the stored picture to show it upright (kept from the original).
    pub rotation: u32,
}

/// Opens an H.264 writer to a new file (MPEG-4 inside, whatever the name). On Windows only.
pub fn create_video(path: &Path, settings: VideoSettings) -> AnalysisResult<Box<dyn VideoSink>> {
    #[cfg(windows)]
    {
        super::windows::writer::MfVideoWriter::create(path, settings).map(|w| Box::new(w) as Box<dyn VideoSink>)
    }
    #[cfg(not(windows))]
    {
        let _ = settings;
        Err(AnalysisError::NotAvailable(format!("Writing {} needs Windows.", path.display())))
    }
}

/// Every frame of a source written again with the same times (for proxies: the source hands out smaller pictures).
/// The new file is as long as the source's frames.
pub fn copy_frames(source: &mut dyn FrameSource, sink: &mut dyn VideoSink, cancel: &Cancel,
                   progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
    let info = source.info();
    source.seek(Time::ZERO)?;
    let mut end = Time::ZERO;
    let mut any = false;
    while let Some(frame) = source.next_frame()? {
        cancel.check()?;
        // A frame starting before the previous one ended (a decoder's rounding) is moved to after it.
        let time = frame.time.max(end);
        let duration = if frame.duration > Time::ZERO { frame.duration } else { info.frame_len.max(Time(1)) };
        sink.write(&frame, time, duration)?;
        end = time + duration;
        any = true;
        if info.duration > Time::ZERO { progress(fraction(end, TimeRange::new(Time::ZERO, info.duration))); }
    }
    if !any { return Err(AnalysisError::NoVideo); }
    sink.finish(end)?;
    progress(1.0);
    Ok(())
}

/// How far along a range a time is, 0…1.
pub fn fraction(time: Time, range: TimeRange) -> f64 {
    if range.duration <= Time::ZERO { return 1.0; }
    ((time - range.start).0 as f64 / range.duration.0 as f64).clamp(0.0, 1.0)
}

// MARK: Sound

/// A decoded stretch of sound: interleaved samples from `start` on.
#[derive(Clone, Debug, PartialEq)]
pub struct SoundChunk {
    pub start: Time,
    pub samples: Vec<f32>,
}

/// Where sound comes from, in time order from a place sought to.
pub trait SoundSource: Send {
    fn rate(&self) -> u32;
    fn channels(&self) -> usize;
    fn seek(&mut self, t: Time) -> AnalysisResult<()>;
    fn next_chunk(&mut self) -> AnalysisResult<Option<SoundChunk>>;
}

/// Opens a file's first sound, as 32-bit float samples at the file's own rate and channels.
pub fn open_sound(path: &Path) -> AnalysisResult<Box<dyn SoundSource>> {
    #[cfg(windows)]
    {
        super::windows::reader::MfSoundSource::open(path).map(|s| Box::new(s) as Box<dyn SoundSource>)
    }
    #[cfg(not(windows))]
    {
        Err(AnalysisError::NotAvailable(format!("Reading {} needs Windows.", path.display())))
    }
}

/// A stretch of a file's sound mixed down to one channel at `rate` (for the speech recogniser), as 16-bit samples,
/// silence where the file has none.
pub fn mono_samples(source: &mut dyn SoundSource, range: TimeRange, rate: u32, cancel: &Cancel,
                    progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<i16>> {
    let (src_rate, channels) = (source.rate().max(1), source.channels().max(1));
    let want = (range.duration.as_seconds() * src_rate as f64).floor().max(0.0) as usize;
    let mut mono = vec![0f32; want];
    source.seek(range.start)?;
    while let Some(chunk) = source.next_chunk()? {
        cancel.check()?;
        let first = ((chunk.start - range.start).as_seconds() * src_rate as f64).round() as i64;
        if first >= want as i64 { break; }
        for (k, frame) in chunk.samples.chunks_exact(channels).enumerate() {
            let at = first + k as i64;
            if at < 0 { continue; }
            if at >= want as i64 { break; }
            mono[at as usize] = frame.iter().sum::<f32>() / channels as f32;
        }
        progress(((first.max(0) as f64) / want.max(1) as f64).min(1.0));
    }
    Ok(resample(&mono, src_rate, rate).into_iter().map(|v| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16).collect())
}

/// One channel of sound at another rate: each output sample the average of the input it covers when shrinking (so
/// high sounds don't fold down), straight lines between samples when growing.
pub fn resample(input: &[f32], from: u32, to: u32) -> Vec<f32> {
    if from == to || input.is_empty() || from == 0 || to == 0 { return input.to_vec(); }
    let step = from as f64 / to as f64;
    let count = ((input.len() as f64) / step).floor() as usize;
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let a = i as f64 * step;
        if step > 1.0 {
            let (lo, hi) = (a.floor() as usize, ((a + step).ceil() as usize).min(input.len()));
            let span = &input[lo.min(hi.saturating_sub(1))..hi];
            out.push(span.iter().sum::<f32>() / span.len().max(1) as f32);
        } else {
            let lo = (a.floor() as usize).min(input.len() - 1);
            let hi = (lo + 1).min(input.len() - 1);
            let f = (a - lo as f64) as f32;
            out.push(input[lo] * (1.0 - f) + input[hi] * f);
        }
    }
    out
}

// MARK: Picture arithmetic

/// A picture's brightness, 0…255 per pixel, rows top to bottom.
#[derive(Clone, Debug, PartialEq)]
pub struct Gray {
    pub width: usize,
    pub height: usize,
    pub data: Vec<f32>,
}

impl Gray {
    pub fn new(width: usize, height: usize) -> Gray { Gray { width, height, data: vec![0.0; width * height] } }

    /// Rec. 709 luma of an RGBA picture.
    pub fn from_rgba(width: u32, height: u32, rgba: &[u8]) -> Gray {
        let data = rgba.as_chunks::<4>().0.iter().map(|p| 0.2126 * p[0] as f32 + 0.7152 * p[1] as f32 + 0.0722 * p[2] as f32).collect();
        Gray { width: width as usize, height: height as usize, data }
    }

    pub fn from_picture(p: &Picture) -> Gray { Gray::from_rgba(p.width, p.height, &p.rgba) }

    #[inline]
    pub fn get(&self, x: usize, y: usize) -> f32 { self.data[y * self.width + x] }

    /// The level at a point between pixels (pixel centres at whole numbers), the edge pixels outside.
    #[inline]
    pub fn sample(&self, x: f32, y: f32) -> f32 {
        let (w, h) = (self.width as f32, self.height as f32);
        let x = x.clamp(0.0, w - 1.0);
        let y = y.clamp(0.0, h - 1.0);
        let (x0, y0) = (x.floor() as usize, y.floor() as usize);
        let (x1, y1) = ((x0 + 1).min(self.width - 1), (y0 + 1).min(self.height - 1));
        let (fx, fy) = (x - x0 as f32, y - y0 as f32);
        let top = self.get(x0, y0) * (1.0 - fx) + self.get(x1, y0) * fx;
        let bottom = self.get(x0, y1) * (1.0 - fx) + self.get(x1, y1) * fx;
        top * (1.0 - fy) + bottom * fy
    }

    /// Half the size, each pixel the average of the 2 × 2 it covers (a slight blur first keeps edges from stepping).
    pub fn half(&self) -> Gray {
        let (w, h) = ((self.width / 2).max(1), (self.height / 2).max(1));
        let mut out = Gray::new(w, h);
        for y in 0..h {
            for x in 0..w {
                let (sx, sy) = (x * 2, y * 2);
                let (sx1, sy1) = ((sx + 1).min(self.width - 1), (sy + 1).min(self.height - 1));
                out.data[y * w + x] = (self.get(sx, sy) + self.get(sx1, sy) + self.get(sx, sy1) + self.get(sx1, sy1)) * 0.25;
            }
        }
        out
    }
}

/// The size of a picture shrunk so its longer side is at most `long_side` (even sides, never larger).
pub fn fitted_size(width: u32, height: u32, long_side: u32) -> (u32, u32) {
    if width == 0 || height == 0 { return (0, 0); }
    let scale = (long_side.max(2) as f64 / width.max(height) as f64).min(1.0);
    let side = |v: u32| ((((v as f64 * scale) / 2.0).round() as u32) * 2).max(2);
    (side(width).min(width + width % 2), side(height).min(height + height % 2))
}

/// An RGBA picture at another size: each output pixel the average of the input pixels it covers (shrinking) or
/// between its neighbours (growing).
pub fn scale_rgba(rgba: &[u8], w: u32, h: u32, nw: u32, nh: u32) -> Vec<u8> {
    let (w, h, nw, nh) = (w as usize, h as usize, nw.max(1) as usize, nh.max(1) as usize);
    if w == nw && h == nh { return rgba.to_vec(); }
    let mut out = vec![0u8; nw * nh * 4];
    let (sx, sy) = (w as f64 / nw as f64, h as f64 / nh as f64);
    for y in 0..nh {
        let (y0, y1) = ((y as f64 * sy) as usize, (((y + 1) as f64 * sy).ceil() as usize).clamp(1, h));
        for x in 0..nw {
            let (x0, x1) = ((x as f64 * sx) as usize, (((x + 1) as f64 * sx).ceil() as usize).clamp(1, w));
            let mut sum = [0u32; 4];
            let mut n = 0u32;
            for yy in y0.min(y1 - 1)..y1 {
                for xx in x0.min(x1 - 1)..x1 {
                    let p = (yy * w + xx) * 4;
                    for c in 0..4 { sum[c] += rgba[p + c] as u32; }
                    n += 1;
                }
            }
            let o = (y * nw + x) * 4;
            for c in 0..4 { out[o + c] = (sum[c] / n.max(1)) as u8; }
        }
    }
    out
}

/// An RGBA picture turned clockwise by 90, 180 or 270 degrees; the new width and height.
pub fn rotate_rgba(rgba: Vec<u8>, w: u32, h: u32, degrees: u32) -> (Vec<u8>, u32, u32) {
    let (wu, hu) = (w as usize, h as usize);
    match degrees % 360 {
        90 | 270 => {
            let mut out = vec![0u8; rgba.len()];
            for y in 0..hu {
                for x in 0..wu {
                    // Clockwise: (x, y) goes to (h-1-y, x); anticlockwise: (y, w-1-x). The new width is h.
                    let (nx, ny) = if degrees % 360 == 90 { (hu - 1 - y, x) } else { (y, wu - 1 - x) };
                    let (s, d) = ((y * wu + x) * 4, (ny * hu + nx) * 4);
                    out[d..d + 4].copy_from_slice(&rgba[s..s + 4]);
                }
            }
            (out, h, w)
        }
        180 => {
            let mut out = rgba;
            let px: &mut [[u8; 4]] = bytemuck_pixels(&mut out);
            px.reverse();
            (out, w, h)
        }
        _ => (rgba, w, h),
    }
}

fn bytemuck_pixels(bytes: &mut [u8]) -> &mut [[u8; 4]] { bytes.as_chunks_mut::<4>().0 }

/// RGBA (or BGRA with `bgr`) as NV12, BT.709 video range: a plane of brightness, then a half-size plane of
/// interleaved colour. Even sizes only (odd ones lose their last row or column of colour detail).
pub fn rgba_to_nv12(rgba: &[u8], width: u32, height: u32, bgr: bool) -> Vec<u8> {
    let (w, h) = (width as usize, height as usize);
    let (cw, ch) = (w.div_ceil(2), h.div_ceil(2));
    let mut out = vec![0u8; w * h + cw * ch * 2];
    let rgb = |p: usize| -> (f32, f32, f32) {
        let (r, g, b) = (rgba[p] as f32, rgba[p + 1] as f32, rgba[p + 2] as f32);
        if bgr { (b, g, r) } else { (r, g, b) }
    };
    for y in 0..h {
        for x in 0..w {
            let (r, g, b) = rgb((y * w + x) * 4);
            out[y * w + x] = (16.0 + (0.1826 * r + 0.6142 * g + 0.0620 * b)).round().clamp(16.0, 235.0) as u8;
        }
    }
    let uv = &mut out[w * h..];
    for cy in 0..ch {
        for cx in 0..cw {
            let (mut r, mut g, mut b, mut n) = (0f32, 0f32, 0f32, 0f32);
            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                let (x, y) = (cx * 2 + dx, cy * 2 + dy);
                if x < w && y < h {
                    let p = rgb((y * w + x) * 4);
                    r += p.0; g += p.1; b += p.2; n += 1.0;
                }
            }
            let (r, g, b) = (r / n, g / n, b / n);
            let u = 128.0 + (-0.1006 * r - 0.3386 * g + 0.4392 * b);
            let v = 128.0 + (0.4392 * r - 0.3989 * g - 0.0403 * b);
            uv[(cy * cw + cx) * 2] = u.round().clamp(16.0, 240.0) as u8;
            uv[(cy * cw + cx) * 2 + 1] = v.round().clamp(16.0, 240.0) as u8;
        }
    }
    out
}

// MARK: Made-up sources for tests

/// Frames given in advance, as a decoder would hand them out.
#[cfg(test)]
pub struct VecSource {
    pub frames: Vec<Picture>,
    pub info: SourceInfo,
    pub next: usize,
}

#[cfg(test)]
impl VecSource {
    pub fn new(frames: Vec<Picture>) -> VecSource {
        let (w, h) = frames.first().map(|f| (f.width, f.height)).unwrap_or((0, 0));
        let frame_len = frames.first().map(|f| f.duration).unwrap_or(Time(Time::PER_SECOND / 30));
        let duration = frames.last().map(|f| f.time + f.duration).unwrap_or(Time::ZERO);
        let info = SourceInfo { width: w, height: h, aspect: w as f64 / h.max(1) as f64, rotation: 0, frame_len, duration };
        VecSource { frames, info, next: 0 }
    }
}

#[cfg(test)]
impl FrameSource for VecSource {
    fn info(&self) -> SourceInfo { self.info }
    fn seek(&mut self, t: Time) -> AnalysisResult<()> {
        // Like a decoder: the frame showing at `t`.
        self.next = self.frames.iter().rposition(|f| f.time <= t).unwrap_or(0);
        Ok(())
    }
    fn next_frame(&mut self) -> AnalysisResult<Option<Picture>> {
        let f = self.frames.get(self.next).cloned();
        self.next += 1;
        Ok(f)
    }
}

/// Pictures kept in a list, with the times they were given.
#[cfg(test)]
#[derive(Default)]
pub struct VecSink {
    pub written: Vec<(Picture, Time, Time)>,
    pub end: Option<Time>,
}

#[cfg(test)]
impl VideoSink for VecSink {
    fn write(&mut self, picture: &Picture, time: Time, duration: Time) -> AnalysisResult<()> {
        assert!(self.end.is_none());
        self.written.push((picture.clone(), time, duration));
        Ok(())
    }
    fn finish(&mut self, end: Time) -> AnalysisResult<()> { self.end = Some(end); Ok(()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pic(time: Time) -> Picture {
        Picture { width: 2, height: 2, rgba: vec![0; 16], time, duration: Time(Time::PER_SECOND / 30) }
    }

    #[test]
    fn frames_forwards_and_backwards() {
        let gap = Time(Time::PER_SECOND / 30);
        let frames: Vec<Picture> = (0..30).map(|i| pic(Time(gap.0 * i))).collect();
        let mut src = VecSource::new(frames);
        let range = TimeRange::new(Time(gap.0 * 5), Time(gap.0 * 10));
        let mut seen = vec![];
        for_each_frame(&mut src, range, &Cancel::new(), |f| { seen.push(f.time.0 / gap.0); Ok(true) }).unwrap();
        assert_eq!(seen, (5..15).collect::<Vec<_>>());
        let mut back = vec![];
        for_each_frame_backwards(&mut src, range, Time(gap.0 * 3), &Cancel::new(), |f| { back.push(f.time.0 / gap.0); Ok(true) }).unwrap();
        assert_eq!(back, (5..15).rev().collect::<Vec<_>>());
        let cancel = Cancel::new();
        cancel.cancel();
        assert_eq!(for_each_frame(&mut src, range, &cancel, |_| Ok(true)), Err(AnalysisError::Cancelled));
    }

    #[test]
    fn picture_arithmetic() {
        assert_eq!(fitted_size(3840, 2160, 480), (480, 270));
        assert_eq!(fitted_size(1080, 1920, 480), (270, 480));
        assert_eq!(fitted_size(320, 240, 480), (320, 240));
        // A 2 × 1 picture turned clockwise is 1 × 2 with the left pixel on top.
        let px = vec![1, 1, 1, 255, 2, 2, 2, 255];
        let (out, w, h) = rotate_rgba(px.clone(), 2, 1, 90);
        assert_eq!((w, h), (1, 2));
        assert_eq!(out[0], 1);
        let (out, _, _) = rotate_rgba(px.clone(), 2, 1, 270);
        assert_eq!(out[0], 2);
        let (out, _, _) = rotate_rgba(px, 2, 1, 180);
        assert_eq!(out[0], 2);
        // Shrinking averages.
        let four = vec![0, 0, 0, 255, 100, 100, 100, 255, 100, 100, 100, 255, 200, 200, 200, 255];
        assert_eq!(scale_rgba(&four, 2, 2, 1, 1), vec![100, 100, 100, 255]);
        // White and black in NV12, video range.
        let white = vec![255u8; 2 * 2 * 4];
        let nv12 = rgba_to_nv12(&white, 2, 2, false);
        assert_eq!(nv12.len(), 6);
        assert_eq!(&nv12[..4], &[235, 235, 235, 235]);
        assert_eq!(&nv12[4..], &[128, 128]);
        let black = vec![0u8; 16];
        assert_eq!(&rgba_to_nv12(&black, 2, 2, true)[..4], &[16, 16, 16, 16]);
        // Halving and sampling grey.
        let g = Gray { width: 2, height: 2, data: vec![0.0, 10.0, 20.0, 30.0] };
        assert_eq!(g.half().data, vec![15.0]);
        assert_eq!(g.sample(0.5, 0.5), 15.0);
        assert_eq!(g.sample(-5.0, 0.0), 0.0);
    }

    #[test]
    fn resampling_keeps_length_and_level() {
        let tone: Vec<f32> = (0..48_000).map(|i| (i as f32 * 0.01).sin() * 0.5).collect();
        let down = resample(&tone, 48_000, 16_000);
        assert_eq!(down.len(), 16_000);
        assert!((down[1000] - tone[3000]).abs() < 0.02);
        let flat = vec![0.25f32; 100];
        assert!(resample(&flat, 8_000, 16_000).iter().all(|v| (v - 0.25).abs() < 1e-6));
    }
}
