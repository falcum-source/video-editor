//! The media engine's plain arithmetic: time units, picture sizes, pixel copying, the frame cache and the sound
//! mixer's sums. None of it touches Windows, so it is compiled and tested on every machine; the Windows engine
//! (windows_impl.rs) is built on top of it.

use super::audio_fx::{EffectChain, Loudness};
use super::{AudioLevels, ChannelLevel, ClipEffects, Frame, SoundClip};
use editor_core::censor::WordCensor;
use editor_core::{Clip, FrameRate, Time, TimeRange};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;

// ---------------------------------------------------------------------------------------------------------------
// Time and packed numbers
// ---------------------------------------------------------------------------------------------------------------

/// Media Foundation counts time in 100-nanosecond units ("hns"): 10 000 000 a second against our 705 600 000
/// flicks, so one hns is 70.56 flicks, or 1764/25.
const HNS_TO_FLICKS: (i128, i128) = (1764, 25);

/// Our time in Media Foundation's units, rounded down (seeking a little early is safe, a little late is not).
pub fn hns_from_time(t: Time) -> i64 {
    (t.0 as i128 * HNS_TO_FLICKS.1).div_euclid(HNS_TO_FLICKS.0) as i64
}

/// A sample's time put back on its file's frame grid. Media Foundation's 100 ns stamps are a few flicks off the
/// exact frame times (a 30000/1001 frame starts 24 flicks late), which would make asking for frame k show frame
/// k-1. Times clearly off the grid (variable frame rate) are left alone.
pub fn snap_to_frames(t: Time, frame: Time) -> Time {
    if frame.0 <= 0 { return t; }
    let k = (t.0 as f64 / frame.0 as f64).round() as i64;
    let snapped = Time(k * frame.0);
    if (snapped.0 - t.0).abs() <= frame.0 / 8 { snapped } else { t }
}

/// Media Foundation's time in flicks, to the nearest flick.
pub fn time_from_hns(hns: i64) -> Time {
    let f = (hns as i128 * HNS_TO_FLICKS.0 * 2 + HNS_TO_FLICKS.1).div_euclid(HNS_TO_FLICKS.1 * 2);
    Time(f.clamp(i64::MIN as i128, i64::MAX as i128) as i64)
}

/// A video codec's name for people, from the first four bytes of Media Foundation's subtype (a FourCC such as "H264").
/// Unknown ones show their four letters when those are plain, so a rare codec is still named; None otherwise.
pub fn video_codec_name(fourcc: u32) -> Option<String> {
    let code = fourcc.to_le_bytes();
    let name = match &code {
        b"H264" | b"h264" | b"avc1" | b"AVC1" | b"X264" | b"x264" => "H.264",
        b"HEVC" | b"hevc" | b"hvc1" | b"HVC1" | b"hev1" | b"HEVS" => "HEVC",
        b"AV01" | b"av01" => "AV1",
        b"VP90" | b"vp09" => "VP9",
        b"VP80" | b"vp08" => "VP8",
        b"apch" | b"apcn" | b"apcs" | b"apco" | b"ap4h" | b"ap4x" => "ProRes",
        b"MJPG" | b"mjpg" => "MJPEG",
        b"MP4V" | b"mp4v" | b"MP4S" | b"M4S2" | b"XVID" | b"DIVX" | b"FMP4" => "MPEG-4",
        b"MPG1" | b"mpg1" => "MPEG-1",
        b"MPG2" | b"mpg2" | b"MP2V" => "MPEG-2",
        b"WMV1" | b"WMV2" | b"WMV3" | b"WVC1" | b"WMVA" | b"WMVP" => "WMV",
        b"dvsd" | b"dvhd" | b"dv25" | b"dv50" | b"DVSD" => "DV",
        b"H263" | b"h263" | b"s263" => "H.263",
        _ => {
            return code.iter().all(|b| b.is_ascii_alphanumeric() || *b == b' ')
                .then(|| String::from_utf8_lossy(&code).trim().to_string()).filter(|n| !n.is_empty());
        }
    };
    Some(name.to_string())
}

/// A sound codec's name, from the first four bytes of Media Foundation's audio subtype (the wave format tag).
pub fn audio_codec_name(tag: u32) -> Option<String> {
    Some(match tag {
        0x0001 | 0x0003 | 0xFFFE => "PCM",
        0x0055 => "MP3",
        0x1610 | 0x00FF => "AAC",
        0x2000 | 0xE06D_802C => "AC-3",
        0xA7FB_87AF => "E-AC-3",
        0xF1AC => "FLAC",
        0x704F => "Opus",
        0x6C61 => "ALAC",
        0x0160 | 0x0161 | 0x0162 | 0x0163 => "WMA",
        _ => return None,
    }.to_string())
}


/// Media Foundation stores pairs (width and height, frame-rate numerator and denominator) in one 64-bit number,
/// the first in the high half.
pub fn pack_pair(high: u32, low: u32) -> u64 { ((high as u64) << 32) | low as u64 }

pub fn unpack_pair(v: u64) -> (u32, u32) { ((v >> 32) as u32, v as u32) }

/// A file's frame rate as the project wants it: the standard rates exactly (files often say 2997/100 or
/// 29970029/1000000 for 30000/1001), anything else reduced.
pub fn frame_rate_from_ratio(numerator: u32, denominator: u32) -> Option<FrameRate> {
    if numerator == 0 || denominator == 0 { return None; }
    let fps = numerator as f64 / denominator as f64;
    if !(0.5..=1000.0).contains(&fps) { return None; }
    if let Some(r) = FrameRate::STANDARD.iter().find(|r| ((r.per_second() - fps) / fps).abs() < 0.0005) {
        return Some(*r);
    }
    let g = gcd(numerator as u64, denominator as u64).max(1);
    Some(FrameRate::new((numerator as u64 / g) as i64, (denominator as u64 / g) as i64))
}

fn gcd(mut a: u64, mut b: u64) -> u64 {
    while b != 0 { (a, b) = (b, a % b); }
    a
}

// ---------------------------------------------------------------------------------------------------------------
// Sizes and kinds of files
// ---------------------------------------------------------------------------------------------------------------

/// The size to decode a `w`×`h` picture at so it is no wider than `max_width`, keeping its shape. Never enlarges.
/// Even numbers, because video scalers refuse odd sizes for most formats.
pub fn fit_width(w: u32, h: u32, max_width: u32) -> (u32, u32) {
    if w == 0 || h == 0 { return (0, 0); }
    if w <= max_width.max(2) { return (w, h); }
    let max = (max_width & !1).max(2);
    let nh = ((h as u64 * max as u64 + w as u64 / 2) / w as u64) as u32;
    (max, ((nh + 1) & !1).max(2))
}

/// The decoding width for a picture to be shown `w` pixels wide: one of a few steps at or above it, so that
/// resizing the window doesn't make every file's decoder start again at each new width.
pub fn width_step(w: u32) -> u32 {
    const STEPS: [u32; 14] = [64, 96, 128, 160, 192, 256, 320, 480, 640, 960, 1280, 1920, 2560, 3840];
    STEPS.iter().copied().find(|&s| s >= w).unwrap_or_else(|| w.div_ceil(512) * 512)
}

/// The size a picture is seen at once turned by `rotation` degrees.
pub fn upright_size(w: u32, h: u32, rotation: u32) -> (u32, u32) {
    if rotation % 180 == 90 { (h, w) } else { (w, h) }
}

/// The size to ask the decoder for, before turning: chosen so that the picture is no wider than `max_width` once
/// it stands upright.
pub fn decode_size(native_w: u32, native_h: u32, rotation: u32, max_width: u32) -> (u32, u32) {
    let (uw, uh) = upright_size(native_w, native_h, rotation);
    let (fw, fh) = fit_width(uw, uh, max_width);
    upright_size(fw, fh, rotation)
}

/// Picture files are read with Windows' picture decoders (WIC), everything else with Media Foundation.
/// A file's sound track other than the first, as a path the sound readers understand: "clip.mkv?stream=2" is the
/// third sound track of clip.mkv (a file name can't hold a question mark, so it can't be a real file). Track 0 is
/// the plain path.
pub fn stream_path(path: &Path, stream: usize) -> PathBuf {
    if stream == 0 { path.to_path_buf() } else { PathBuf::from(format!("{}?stream={stream}", path.display())) }
}

/// The file and the sound track a path from `stream_path` stands for (a plain path: track 0).
pub fn split_stream_path(path: &Path) -> (PathBuf, usize) {
    let text = path.to_string_lossy();
    match text.rsplit_once("?stream=").and_then(|(file, n)| n.parse::<usize>().ok().map(|n| (file, n))) {
        Some((file, n)) => (PathBuf::from(file), n),
        None => (path.to_path_buf(), 0),
    }
}

pub fn is_picture_path(path: &Path) -> bool {
    let ext = path.extension().and_then(|e| e.to_str()).map(|e| e.to_ascii_lowercase()).unwrap_or_default();
    matches!(
        ext.as_str(),
        "jpg" | "jpeg" | "jpe" | "jfif" | "png" | "bmp" | "dib" | "gif" | "tif" | "tiff" | "heic" | "heif" | "hif"
            | "webp" | "jxr" | "wdp" | "ico" | "avif" | "dng"
    )
}

/// A message for the owner when a file can't be read, from Windows' error number.
pub fn friendly_error(code: u32, file_name: &str) -> String {
    match code {
        0x8007_0002 | 0x8007_0003 => format!("“{file_name}” can't be found. It may have been moved or deleted."),
        0x8007_0005 => format!("Windows won't let the app read “{file_name}” (no permission)."),
        0x8007_0020 | 0x8007_0021 => format!("“{file_name}” is being used by another program. Close it and try again."),
        // Missing decoder, a type the decoder refuses, a decoder that couldn't be set up.
        0xC00D_5212 | 0xC00D_36B4 | 0xC00D_36B9 | 0xC00D_36B3 | 0xC00D_6D60 => format!(
            "“{file_name}” uses a format this computer can't decode. For HEVC (H.265) videos, install “HEVC Video \
             Extensions” from the Microsoft Store; for AV1, “AV1 Video Extension”."
        ),
        0xC00D_36C4 | 0xC00D_36E6 | 0xC00D_3E8C => {
            format!("“{file_name}” isn't a video, sound or picture file Windows can read.")
        }
        0x8876_0B59 | 0x88982F50 | 0x88982F61 | 0x88982F44 => {
            format!("“{file_name}” is a picture format this computer can't decode, or the file is damaged.")
        }
        _ => format!("“{file_name}” can't be opened (Windows error {code:08X}). The file may be damaged or of a kind the app doesn't read."),
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Pixels
// ---------------------------------------------------------------------------------------------------------------

/// The part of a decoded picture to keep (decoders often pad 1080 lines to 1088).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Crop { pub x: u32, pub y: u32, pub w: u32, pub h: u32 }

/// Copies the `crop` part of a BGRA picture into tightly packed RGBA. `first_row` is where the picture's top row
/// starts in `src` and `pitch` the signed distance from one row to the next (negative when the picture is stored
/// bottom-up). With `opaque` the fourth byte becomes 255: plain RGB32 video leaves it undefined. None if the rows
/// would fall outside `src`.
pub fn bgra_to_rgba(src: &[u8], first_row: usize, pitch: isize, crop: Crop, opaque: bool) -> Option<Vec<u8>> {
    let (w, h) = (crop.w as usize, crop.h as usize);
    if w == 0 || h == 0 { return None; }
    let mut out = vec![0u8; w * h * 4];
    let alpha = if opaque { 0xFF00_0000u32 } else { 0 };
    for (y, drow) in out.chunks_exact_mut(w * 4).enumerate() {
        let start = first_row as isize + (y as isize + crop.y as isize) * pitch + crop.x as isize * 4;
        if start < 0 { return None; }
        let start = start as usize;
        let srow = src.get(start..start + w * 4)?;
        for (d, s) in drow.as_chunks_mut::<4>().0.iter_mut().zip(srow.as_chunks::<4>().0) {
            let v = u32::from_le_bytes(*s);
            // Swap the first and third bytes (blue and red), keep green and alpha.
            let swapped = (v & 0xFF00_FF00) | ((v >> 16) & 0xFF) | ((v & 0xFF) << 16) | alpha;
            d.copy_from_slice(&swapped.to_le_bytes());
        }
    }
    Some(out)
}

fn pixels(rgba: &[u8]) -> Vec<u32> {
    rgba.as_chunks::<4>().0.iter().map(|p| u32::from_ne_bytes(*p)).collect()
}

fn bytes(px: Vec<u32>) -> Vec<u8> { px.into_iter().flat_map(u32::to_ne_bytes).collect() }

/// Turns an RGBA picture clockwise by 90, 180 or 270 degrees; other values leave it as it is.
pub fn rotate_rgba(rgba: Vec<u8>, w: u32, h: u32, degrees: u32) -> (Vec<u8>, u32, u32) {
    let (wu, hu) = (w as usize, h as usize);
    if rgba.len() != wu * hu * 4 { return (rgba, w, h); }
    match degrees % 360 {
        90 => {
            let src = pixels(&rgba);
            let mut dst = vec![0u32; src.len()];
            // The new picture is h wide: source (x, y) lands at (h-1-y, x).
            for y in 0..hu {
                for x in 0..wu { dst[x * hu + (hu - 1 - y)] = src[y * wu + x]; }
            }
            (bytes(dst), h, w)
        }
        180 => {
            let mut px = pixels(&rgba);
            px.reverse();
            (bytes(px), w, h)
        }
        270 => {
            let src = pixels(&rgba);
            let mut dst = vec![0u32; src.len()];
            // Source (x, y) lands at (y, w-1-x).
            for y in 0..hu {
                for x in 0..wu { dst[(wu - 1 - x) * hu + y] = src[y * wu + x]; }
            }
            (bytes(dst), h, w)
        }
        _ => (rgba, w, h),
    }
}

/// Mirrors an RGBA picture left to right.
pub fn flip_horizontal(rgba: Vec<u8>, w: u32, h: u32) -> Vec<u8> {
    let mut px = pixels(&rgba);
    if px.len() != (w * h) as usize { return rgba; }
    for row in px.chunks_exact_mut(w as usize) { row.reverse(); }
    bytes(px)
}

/// Turns a photo upright from its EXIF orientation (1–8, as cameras write it).
pub fn orient_exif(rgba: Vec<u8>, w: u32, h: u32, orientation: u16) -> (Vec<u8>, u32, u32) {
    match orientation {
        2 => (flip_horizontal(rgba, w, h), w, h),
        3 => rotate_rgba(rgba, w, h, 180),
        4 => {
            let (r, w, h) = rotate_rgba(rgba, w, h, 180);
            (flip_horizontal(r, w, h), w, h)
        }
        5 => {
            let (r, w, h) = rotate_rgba(rgba, w, h, 90);
            (flip_horizontal(r, w, h), w, h)
        }
        6 => rotate_rgba(rgba, w, h, 90),
        7 => {
            let (r, w, h) = rotate_rgba(rgba, w, h, 270);
            (flip_horizontal(r, w, h), w, h)
        }
        8 => rotate_rgba(rgba, w, h, 270),
        _ => (rgba, w, h),
    }
}

/// Upright size of a photo with this EXIF orientation.
pub fn exif_upright_size(w: u32, h: u32, orientation: u16) -> (u32, u32) {
    if (5..=8).contains(&orientation) { (h, w) } else { (w, h) }
}

/// Shrinks an RGBA picture by averaging the source pixels under each new one (enlarging repeats pixels).
pub fn scale_rgba(rgba: &[u8], w: u32, h: u32, dw: u32, dh: u32) -> Vec<u8> {
    let (w, h, dw, dh) = (w as usize, h as usize, dw.max(1) as usize, dh.max(1) as usize);
    let mut out = vec![0u8; dw * dh * 4];
    if w == 0 || h == 0 || rgba.len() < w * h * 4 { return out; }
    // Column ranges are the same for every row: work them out once.
    let cols: Vec<(usize, usize)> = (0..dw)
        .map(|x| {
            let a = x * w / dw;
            (a, ((x + 1) * w / dw).max(a + 1).min(w))
        })
        .collect();
    let mut sums = vec![[0u32; 4]; dw];
    for y in 0..dh {
        let y0 = y * h / dh;
        let y1 = ((y + 1) * h / dh).max(y0 + 1).min(h);
        sums.iter_mut().for_each(|s| *s = [0; 4]);
        for sy in y0..y1 {
            let row = &rgba[sy * w * 4..(sy + 1) * w * 4];
            for (s, &(x0, x1)) in sums.iter_mut().zip(&cols) {
                for p in row[x0 * 4..x1 * 4].as_chunks::<4>().0 {
                    s[0] += p[0] as u32;
                    s[1] += p[1] as u32;
                    s[2] += p[2] as u32;
                    s[3] += p[3] as u32;
                }
            }
        }
        for (x, (s, &(x0, x1))) in sums.iter().zip(&cols).enumerate() {
            let n = ((x1 - x0) * (y1 - y0)) as u32;
            let o = (y * dw + x) * 4;
            for c in 0..4 { out[o + c] = ((s[c] + n / 2) / n) as u8; }
        }
    }
    out
}

// ---------------------------------------------------------------------------------------------------------------
// Frame cache
// ---------------------------------------------------------------------------------------------------------------

struct Cached {
    frame: Arc<Frame>,
    /// The width the picture was asked for (`max_width`), so a request at another size is decoded again.
    size_key: u32,
    /// How long the picture is shown, in flicks.
    duration: i64,
    used: u64,
    bytes: usize,
}

/// Recent decoded pictures of every file, with a memory limit: the least recently used go first.
pub struct FrameCache {
    files: HashMap<PathBuf, BTreeMap<i64, Cached>>,
    bytes: usize,
    budget: usize,
    clock: u64,
}

impl FrameCache {
    pub fn new(budget_bytes: usize) -> FrameCache {
        FrameCache { files: HashMap::new(), bytes: 0, budget: budget_bytes, clock: 0 }
    }

    #[cfg(test)]
    pub fn bytes(&self) -> usize { self.bytes }

    /// A new memory limit; pictures over it go at once, the least recently used first.
    pub fn set_budget(&mut self, bytes: usize) {
        self.budget = bytes;
        self.evict();
    }

    pub fn insert(&mut self, path: &Path, size_key: u32, frame: Arc<Frame>, duration: Time) {
        self.clock += 1;
        // A picture on the card counts as its NV12 bytes: card memory is limited too.
        let card = frame.card.as_ref().map_or(0, |_| frame.width as usize * frame.height as usize * 3 / 2);
        let deep = frame.deep.as_ref().map_or(0, |d| d.len() * 2);
        let bytes = frame.rgba.len() + card + deep + 64;
        let entry = Cached { size_key, duration: duration.0.max(1), used: self.clock, bytes, frame };
        let t = entry.frame.time.0;
        let file = self.files.entry(path.to_path_buf()).or_default();
        if let Some(old) = file.insert(t, entry) { self.bytes -= old.bytes; }
        self.bytes += bytes;
        self.evict();
    }

    /// The picture showing at `t` at this size, if it was decoded.
    pub fn exact(&mut self, path: &Path, t: Time, size_key: u32) -> Option<Arc<Frame>> {
        self.clock += 1;
        let clock = self.clock;
        let file = self.files.get_mut(path)?;
        let (_, c) = file.range_mut(..=t.0).next_back()?;
        if c.size_key == size_key && t.0 < c.frame.time.0 + c.duration {
            c.used = clock;
            Some(c.frame.clone())
        } else {
            None
        }
    }

    /// The best picture there is for `t`: the one showing at `t` at this size; otherwise the latest one at or
    /// before `t` (this size first, then any), otherwise the first after it.
    pub fn nearest(&mut self, path: &Path, t: Time, size_key: u32) -> Option<Arc<Frame>> {
        if let Some(f) = self.exact(path, t, size_key) { return Some(f); }
        let clock = self.clock;
        let file = self.files.get_mut(path)?;
        let before_same = file.range(..=t.0).rev().find(|(_, c)| c.size_key == size_key).map(|(k, _)| *k);
        let key = before_same
            .or_else(|| file.range(..=t.0).next_back().map(|(k, _)| *k))
            .or_else(|| file.range(t.0 + 1..).next().map(|(k, _)| *k))?;
        let c = file.get_mut(&key)?;
        c.used = clock;
        Some(c.frame.clone())
    }

    /// Pictures of this file at this size from `t` on (for reading ahead while playing).
    pub fn count_from(&self, path: &Path, t: Time, size_key: u32) -> usize {
        self.files.get(path).map_or(0, |f| f.range(t.0..).filter(|(_, c)| c.size_key == size_key).count())
    }

    /// Forgets this file's pictures that ended before `t` (already played).
    pub fn drop_before(&mut self, path: &Path, t: Time) {
        let Some(file) = self.files.get_mut(path) else { return };
        let old: Vec<i64> = file.iter().filter(|(_, c)| c.frame.time.0 + c.duration <= t.0).map(|(k, _)| *k).collect();
        for k in old {
            if let Some(c) = file.remove(&k) { self.bytes -= c.bytes; }
        }
    }

    fn evict(&mut self) {
        while self.bytes > self.budget {
            let oldest = self
                .files
                .iter()
                .flat_map(|(p, f)| f.iter().map(move |(k, c)| (c.used, p, *k)))
                .min_by_key(|(used, _, _)| *used)
                .map(|(_, p, k)| (p.clone(), k));
            let Some((p, k)) = oldest else { break };
            if let Some(file) = self.files.get_mut(&p) {
                if let Some(c) = file.remove(&k) { self.bytes -= c.bytes; }
                if file.is_empty() { self.files.remove(&p); }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Sound: timing, gain, channels, rate, the ring buffer and the mix
// ---------------------------------------------------------------------------------------------------------------

/// Timeline time of output frame `k` when frame 0 is heard at `from`.
pub fn time_of_frame(from: Time, k: i64, rate: u32) -> Time {
    Time(from.0 + (k as i128 * Time::PER_SECOND as i128).div_euclid(rate.max(1) as i128) as i64)
}

/// The first output frame heard at or after timeline time `t`.
pub fn frame_at_or_after(from: Time, t: Time, rate: u32) -> i64 {
    let num = (t.0 - from.0) as i128 * rate.max(1) as i128;
    let den = Time::PER_SECOND as i128;
    (-((-num).div_euclid(den))) as i64
}

/// How loud a clip is at a moment: its loudness (volume or volume keyframes, fades or transitions) times its
/// track's fader and the master; and its pan.
#[derive(Clone, Debug, PartialEq)]
pub struct Gain {
    pub start: Time,
    pub duration: Time,
    pub fade_in: Time,
    pub fade_out: Time,
    pub volume: f32,
    pub loudness: Option<Arc<Loudness>>,
    /// Fader × master.
    pub mix: f32,
    /// Left and right gains of the track's pan.
    pub pan: (f32, f32),
    /// Its track in the played project, for its lane.
    pub track: usize,
    /// The timeline track whose meter shows it.
    pub meter: usize,
}

impl Gain {
    pub fn of(clip: &SoundClip) -> Gain {
        let volume = if clip.volume.is_finite() { clip.volume.clamp(0.0, 4.0) as f32 } else { 1.0 };
        let (l, r) = super::mix::pan_gains(clip.mix.pan);
        Gain {
            start: clip.start, duration: clip.duration, fade_in: clip.fade_in, fade_out: clip.fade_out, volume,
            loudness: clip.loudness.clone(),
            mix: if clip.mix.gain.is_finite() { clip.mix.gain.max(0.0) as f32 } else { 1.0 },
            pan: (l as f32, r as f32),
            track: clip.track,
            meter: clip.meter,
        }
    }

    pub fn at(&self, t: Time) -> f32 {
        if let Some(l) = &self.loudness { return (l.gain(t) * self.mix as f64) as f32; }
        let end = self.start + self.duration;
        if t < self.start || t >= end { return 0.0; }
        let mut g = self.volume * self.mix;
        let since = (t - self.start).0 as f64;
        let until = (end - t).0 as f64;
        if self.fade_in.0 > 0 && since < self.fade_in.0 as f64 { g *= (since / self.fade_in.0 as f64) as f32; }
        if self.fade_out.0 > 0 && until < self.fade_out.0 as f64 { g *= (until / self.fade_out.0 as f64) as f32; }
        g
    }
}

/// What makes two clips sound the same apart from volume and fades: such a clip keeps its decoded sound when the
/// mix changes, so turning a volume up while playing has no gap.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct VoiceKey { path: PathBuf, start: i64, duration: i64, source_start: i64, speed_bits: u64, heard: (i64, i64), censors: Vec<(i64, i64)> }

impl VoiceKey {
    pub fn of(clip: &SoundClip) -> VoiceKey {
        let (a, b) = clip.heard();
        VoiceKey {
            path: clip.path.clone(),
            start: clip.start.0,
            duration: clip.duration.0,
            source_start: clip.source_start.0,
            speed_bits: clip.speed.to_bits(),
            heard: (a.0, b.0),
            censors: clip.censors.iter().map(|c| (c.timeline.start.0, c.timeline.duration.0)).collect(),
        }
    }
}

/// A usable playing speed (reverse isn't supported yet: it plays forwards).
pub fn safe_speed(speed: f64) -> f64 {
    if speed.is_finite() { speed.abs().clamp(0.01, 100.0) } else { 1.0 }
}

/// The output frames `[first, end)` during which a clip sounds, counted from `from` (past its edges under
/// transitions).
pub fn clip_frames(clip: &SoundClip, from: Time, rate: u32) -> (i64, i64) {
    let (a, b) = clip.heard();
    (frame_at_or_after(from, a, rate), frame_at_or_after(from, b, rate))
}

/// Where in the file (seconds) the sound heard at timeline time `t` comes from.
pub fn source_seconds_at(clip: &SoundClip, t: Time) -> f64 {
    clip.source_start.as_seconds() + (t - clip.start).as_seconds() * safe_speed(clip.speed)
}

/// Converts interleaved samples from `src_ch` channels to `dst_ch`, appending to `out`. Mono goes to both
/// speakers; surround folds into stereo (centre and surrounds mixed in at -3 dB, the low-frequency channel left
/// out); extra output channels stay silent.
pub fn remix(src: &[f32], src_ch: usize, dst_ch: usize, out: &mut Vec<f32>) {
    if src_ch == 0 || dst_ch == 0 { return; }
    let frames = src.len() / src_ch;
    out.reserve(frames * dst_ch);
    if src_ch == dst_ch {
        out.extend_from_slice(&src[..frames * src_ch]);
        return;
    }
    const M3DB: f32 = std::f32::consts::FRAC_1_SQRT_2;
    for f in src.chunks_exact(src_ch) {
        let (l, r) = match src_ch {
            1 => (f[0], f[0]),
            2 => (f[0], f[1]),
            _ => {
                // WAVE order: front left, front right, centre, low frequency, then pairs of surrounds.
                let c = f[2];
                let (mut sl, mut sr, mut pairs) = (0.0, 0.0, 0.0);
                let mut i = 4;
                while i + 1 < src_ch {
                    sl += f[i];
                    sr += f[i + 1];
                    pairs += 1.0;
                    i += 2;
                }
                let norm = 1.0 / (1.0 + M3DB + M3DB * pairs);
                ((f[0] + M3DB * c + M3DB * sl) * norm, (f[1] + M3DB * c + M3DB * sr) * norm)
            }
        };
        match dst_ch {
            1 => out.push(if src_ch == 1 { l } else { 0.5 * (l + r) }),
            _ if src_ch > 2 && dst_ch > 2 => {
                let n = src_ch.min(dst_ch);
                out.extend_from_slice(&f[..n]);
                out.extend(std::iter::repeat_n(0.0, dst_ch - n));
            }
            _ => {
                out.push(l);
                out.push(r);
                out.extend(std::iter::repeat_n(0.0, dst_ch - 2));
            }
        }
    }
}

/// Changes the sample rate (and the speed) by straight-line interpolation between neighbouring samples. `step` is
/// how many input frames one output frame moves on: below 1 stretches, above 1 squeezes.
pub struct Resampler {
    channels: usize,
    step: f64,
    /// Position of the next output frame in `pending`, in input frames.
    pos: f64,
    pending: Vec<f32>,
}

impl Resampler {
    pub fn new(channels: usize, step: f64) -> Resampler {
        Resampler { channels: channels.max(1), step: if step > 0.0 && step.is_finite() { step } else { 1.0 }, pos: 0.0, pending: Vec::new() }
    }

    pub fn set_fraction(&mut self, f: f64) { self.pos = f.clamp(0.0, 0.999_999); }

    pub fn push(&mut self, frames: &[f32]) { self.pending.extend_from_slice(frames); }

    /// Makes up to `max_frames` frames, appended to `out`. Returns how many.
    pub fn pull(&mut self, out: &mut Vec<f32>, max_frames: usize) -> usize {
        let ch = self.channels;
        let n = self.pending.len() / ch;
        let mut made = 0;
        while made < max_frames {
            let i = self.pos as usize;
            if i + 1 >= n { break; }
            let f = (self.pos - i as f64) as f32;
            let (a, b) = (&self.pending[i * ch..(i + 1) * ch], &self.pending[(i + 1) * ch..(i + 2) * ch]);
            out.extend(a.iter().zip(b).map(|(a, b)| a + (b - a) * f));
            self.pos += self.step;
            made += 1;
        }
        let used = (self.pos as usize).min(n);
        self.pending.drain(..used * ch);
        self.pos -= used as f64;
        made
    }
}

/// Turns one clip's decoded sound into output frames: lines the first one up with the right moment of the file,
/// converts channels and rate, applies speed and stops at the clip's end. Volume and fades are applied later, in
/// the mix, so they can change while playing.
pub struct VoiceFeed {
    out_ch: usize,
    out_rate: u32,
    speed: f64,
    /// Seconds into the file of the first output frame.
    target: f64,
    aligned: bool,
    resampler: Option<Resampler>,
    scratch: Vec<f32>,
    remaining: i64,
}

impl VoiceFeed {
    pub fn new(out_ch: usize, out_rate: u32, speed: f64, source_seconds: f64, frames: i64) -> VoiceFeed {
        VoiceFeed {
            out_ch: out_ch.max(1),
            out_rate: out_rate.max(1),
            speed: safe_speed(speed),
            target: source_seconds,
            aligned: false,
            resampler: None,
            scratch: Vec::new(),
            remaining: frames.max(0),
        }
    }

    /// Adds a decoded chunk that starts `chunk_seconds` into the file.
    pub fn push(&mut self, chunk_seconds: f64, samples: &[f32], src_ch: usize, src_rate: u32) {
        if src_ch == 0 || src_rate == 0 { return; }
        let out_ch = self.out_ch;
        let step = self.speed * src_rate as f64 / self.out_rate as f64;
        let rs = self.resampler.get_or_insert_with(|| Resampler::new(out_ch, step));
        self.scratch.clear();
        remix(samples, src_ch, out_ch, &mut self.scratch);
        let frames = self.scratch.len() / out_ch;
        if !self.aligned {
            let offset = (self.target - chunk_seconds) * src_rate as f64;
            if offset >= frames as f64 { return; } // all of it is before the start: skip
            if offset >= 0.0 {
                let skip = offset.floor() as usize;
                rs.push(&self.scratch[skip * out_ch..]);
                rs.set_fraction(offset - skip as f64);
            } else {
                // The file's sound starts later than asked: silence until it does.
                let pad = (-offset).round() as usize;
                rs.push(&vec![0.0; pad * out_ch]);
                rs.push(&self.scratch);
            }
            self.aligned = true;
        } else {
            rs.push(&self.scratch);
        }
    }

    /// Up to `max_frames` output frames appended to `out`.
    pub fn pull(&mut self, out: &mut Vec<f32>, max_frames: usize) -> usize {
        let Some(rs) = self.resampler.as_mut() else { return 0 };
        let want = (max_frames as i64).min(self.remaining).max(0) as usize;
        let made = rs.pull(out, want);
        self.remaining -= made as i64;
        made
    }

    pub fn finished(&self) -> bool { self.remaining <= 0 }
}

/// A fixed-size queue of interleaved samples between one writer thread (the decoder) and one reader thread (the
/// sound card's), without locks, so the sound thread never waits.
pub struct Ring {
    channels: usize,
    capacity: usize,
    data: Box<[AtomicU32]>,
    written: AtomicU64,
    read: AtomicU64,
}

impl Ring {
    pub fn new(channels: usize, capacity_frames: usize) -> Ring {
        let channels = channels.max(1);
        let capacity = capacity_frames.max(1);
        Ring {
            channels,
            capacity,
            data: (0..channels * capacity).map(|_| AtomicU32::new(0)).collect(),
            written: AtomicU64::new(0),
            read: AtomicU64::new(0),
        }
    }

    pub fn written(&self) -> u64 { self.written.load(Ordering::Acquire) }
    pub fn read_count(&self) -> u64 { self.read.load(Ordering::Acquire) }
    pub fn available(&self) -> usize { (self.written() - self.read_count()) as usize }
    pub fn free(&self) -> usize { self.capacity - self.available() }

    /// Writer side. Returns how many frames fitted.
    pub fn push(&self, samples: &[f32]) -> usize {
        let ch = self.channels;
        let frames = (samples.len() / ch).min(self.free());
        let w = self.written.load(Ordering::Relaxed) as usize;
        for f in 0..frames {
            let slot = (w + f) % self.capacity;
            for c in 0..ch { self.data[slot * ch + c].store(samples[f * ch + c].to_bits(), Ordering::Relaxed); }
        }
        self.written.store((w + frames) as u64, Ordering::Release);
        frames
    }

    /// Reader side: up to `frames` frames into `out`. Returns how many.
    pub fn pop(&self, out: &mut [f32], frames: usize) -> usize {
        let ch = self.channels;
        let n = frames.min(self.available()).min(out.len() / ch);
        let r = self.read.load(Ordering::Relaxed) as usize;
        for f in 0..n {
            let slot = (r + f) % self.capacity;
            for c in 0..ch { out[f * ch + c] = f32::from_bits(self.data[slot * ch + c].load(Ordering::Relaxed)); }
        }
        self.read.store((r + n) as u64, Ordering::Release);
        n
    }

    /// Reader side: throws away up to `frames` frames (sound that arrived too late to be heard).
    pub fn skip(&self, frames: usize) -> usize {
        let n = frames.min(self.available());
        self.read.fetch_add(n as u64, Ordering::Release);
        n
    }
}

/// One censored word as the mixer plays it: where it is heard on the timeline, how it is covered, and the
/// replacement's samples (decoded once).
#[derive(Clone, Debug, PartialEq)]
pub struct CensorSpan {
    pub timeline: TimeRange,
    pub censor: WordCensor,
    pub samples: Vec<f32>,
}

impl CensorSpan {
    /// The censors of a clip on one of its sound tracks, with where each is heard (those the clip doesn't play are
    /// left out).
    pub fn of_clip(clip: &Clip, stream: i64) -> Vec<CensorSpan> {
        clip.censors().into_iter().filter(|c| c.stream == stream).filter_map(|c| {
            let timeline = c.interval(clip)?;
            (timeline.duration > Time::ZERO).then(|| { let samples = c.decoded(); CensorSpan { timeline, censor: c, samples } })
        }).collect()
    }

    /// One frame of sound heard at timeline time `t`, covered if the word is being said: the original is faded
    /// out and the bleep (or the replacement) put in, at `gain` (the clip's loudness then).
    pub fn cover(spans: &[CensorSpan], t: Time, frame: &mut [f32], gain: f32) {
        for s in spans {
            if t < s.timeline.start || t >= s.timeline.end() { continue; }
            let (keep, put) = s.censor.gains((t - s.timeline.start).as_seconds(), s.timeline.duration.as_seconds(), &s.samples);
            for v in frame.iter_mut() { *v = *v * keep + put * gain; }
            return;
        }
    }
}

/// A clip's audio effects while it plays: made by the feeder (it allocates), run by the sound thread.
pub struct VoiceEffects {
    pub chain: EffectChain,
    pub clip: Arc<ClipEffects>,
}

/// One clip's sound, ready to be mixed: the output frames it covers and the decoded samples for them.
pub struct Voice {
    /// The output frame the ring's first sample belongs to.
    pub start_frame: i64,
    pub end_frame: i64,
    pub ring: Ring,
    /// Its effects; the sound thread only ever tries the lock (the feeder holds it briefly after an edit).
    pub effects: parking_lot::Mutex<Option<VoiceEffects>>,
    /// The words of the clip that are covered (bleeped or silenced).
    pub censors: Vec<CensorSpan>,
}

impl Voice {
    /// The output frame the decoder will write next.
    pub fn fed_until(&self) -> i64 { self.start_frame + self.ring.written() as i64 }
}

/// Each track's loudest sample (left, right) in the blocks mixed since the last reading, by the track's place in
/// the project; then each submix's, by its place in the mixer (from `SUBMIX_METERS`). Fixed size, so the sound
/// thread never allocates; tracks and submixes past the end aren't metered.
pub struct TrackPeaks(pub [[f32; 2]; METER_SLOTS]);
pub const MAX_METERED_TRACKS: usize = 64;
pub const MAX_METERED_SUBMIXES: usize = 16;
/// The slot of the first submix's meter.
pub const SUBMIX_METERS: usize = MAX_METERED_TRACKS;
/// Then each send's (by `mix::send_order`), for the mixer's Sends menu.
pub const MAX_METERED_SENDS: usize = 32;
pub const SEND_METERS: usize = SUBMIX_METERS + MAX_METERED_SUBMIXES;
const METER_SLOTS: usize = SEND_METERS + MAX_METERED_SENDS;

impl TrackPeaks {
    pub fn new() -> TrackPeaks { TrackPeaks([[0.0; 2]; METER_SLOTS]) }
}

impl Default for TrackPeaks {
    fn default() -> Self { Self::new() }
}

/// Mixes output frames `first..first + out.len()/ch` (counted from `from`) of every voice into `out`, with each
/// clip's loudness, fader and master, then its effects, then its pan (the iPad's order). Sound that isn't decoded
/// yet is silence; sound that arrives late is skipped so the clip stays in time with the picture. Each voice's
/// loudest sample goes into `peaks`.
#[allow(clippy::too_many_arguments)]
pub fn mix_block(
    voices: &[(Arc<Voice>, Gain)], from: Time, rate: u32, ch: usize, first: i64, out: &mut [f32],
    scratch: &mut Vec<f32>, peaks: &mut TrackPeaks, mut lanes: Option<&mut super::lanes::LaneMixer>,
) {
    out.iter_mut().for_each(|s| *s = 0.0);
    let n = (out.len() / ch.max(1)) as i64;
    let flicks_per_frame = Time::PER_SECOND as f64 / rate.max(1) as f64;
    if let Some(l) = lanes.as_deref_mut() { l.begin(n as usize); }
    for (voice, gain) in voices {
        let a = first.max(voice.start_frame);
        let b = (first + n).min(voice.end_frame);
        if a >= b { continue; }
        let mut at = voice.start_frame + voice.ring.read_count() as i64;
        if at < a { at += voice.ring.skip((a - at) as usize) as i64; }
        if at < a || at >= b { continue; } // not decoded this far yet, or already ahead
        scratch.resize(((b - at) as usize) * ch, 0.0);
        let got = voice.ring.pop(scratch, (b - at) as usize);
        let heard = &mut scratch[..got * ch];
        for (i, frame) in heard.chunks_exact_mut(ch).enumerate() {
            let t = time_of_frame(from, at + i as i64, rate);
            let g = gain.at(t);
            frame.iter_mut().for_each(|s| *s *= g);
            if !voice.censors.is_empty() { CensorSpan::cover(&voice.censors, t, frame, g); }
        }
        if let Some(mut fx) = voice.effects.try_lock() {
            if let Some(fx) = fx.as_mut() {
                let VoiceEffects { chain, clip } = fx;
                chain.run_clip(heard, &clip.clip, time_of_frame(from, at, rate), flicks_per_frame);
            }
        }
        let o = ((at - first) as usize) * ch;
        // With routing the clip goes into its track's lane; the lane's paths give it fader, pan and meter.
        if let Some(l) = lanes.as_deref_mut() {
            if let Some(lane) = l.lane(gain.track) {
                for (d, s) in lane[o..o + heard.len()].iter_mut().zip(heard.iter()) { *d += s; }
            }
            continue;
        }
        let (pl, pr) = gain.pan;
        let mut peak = [0.0f32; 2];
        for (i, frame) in heard.chunks_exact(ch).enumerate() {
            let dst = &mut out[o + i * ch..o + (i + 1) * ch];
            for c in 0..ch {
                let v = frame[c] * if ch >= 2 && c == 0 { pl } else if ch >= 2 && c == 1 { pr } else { 1.0 };
                dst[c] += v;
                if c < 2 { peak[c] = peak[c].max(v.abs()); }
            }
        }
        if ch == 1 { peak[1] = peak[0]; }
        if let Some(slot) = peaks.0.get_mut(gain.meter) {
            slot[0] = slot[0].max(peak[0]);
            slot[1] = slot[1].max(peak[1]);
        }
    }
    if let Some(l) = lanes { l.finish(out, time_of_frame(from, first, rate), flicks_per_frame, Some(peaks)); }
}

/// What the meters gather on the sound thread between readings (the iPad's `AudioMeterBus`).
pub struct MeterAccumulator {
    pub peak: [f32; 2],
    pub squares: [f64; 2],
    pub frames: usize,
    /// The weighted mean square of the last 400 ms.
    pub momentary_power: f64,
    pub tracks: TrackPeaks,
}

impl Default for MeterAccumulator {
    fn default() -> Self { Self::new() }
}

impl MeterAccumulator {
    pub fn new() -> MeterAccumulator {
        MeterAccumulator { peak: [0.0; 2], squares: [0.0; 2], frames: 0, momentary_power: 0.0, tracks: TrackPeaks::new() }
    }

    /// One block of output (`ch` channels; one channel counts on both sides) and its tracks' peaks.
    pub fn add(&mut self, out: &[f32], ch: usize, momentary_power: f64, tracks: &TrackPeaks) {
        let ch = ch.max(1);
        for frame in out.chunks_exact(ch) {
            for side in 0..2 {
                let v = frame[side.min(ch - 1)];
                self.peak[side] = self.peak[side].max(v.abs());
                self.squares[side] += (v * v) as f64;
            }
        }
        self.frames += out.len() / ch;
        self.momentary_power = momentary_power;
        for (a, b) in self.tracks.0.iter_mut().zip(&tracks.0) {
            a[0] = a[0].max(b[0]);
            a[1] = a[1].max(b[1]);
        }
    }

    /// The levels gathered, `track_count` tracks long, and starts again. Nothing gathered: silent.
    pub fn take(&mut self, track_count: usize) -> AudioLevels {
        let db = |linear: f64| if linear > 0.0 { (20.0 * linear.log10()).max(AudioLevels::FLOOR) } else { AudioLevels::FLOOR };
        let taken = std::mem::take(self);
        if taken.frames == 0 { return AudioLevels::silent(); }
        let level = |side: usize| ChannelLevel {
            peak: db(taken.peak[side] as f64),
            rms: db((taken.squares[side] / taken.frames as f64).sqrt()),
        };
        AudioLevels {
            channels: [level(0), level(1)],
            momentary: (taken.momentary_power > 0.0)
                .then(|| super::audio_fx::meter::lufs(taken.momentary_power).max(AudioLevels::FLOOR)),
            tracks: taken.tracks.0.iter().take(track_count.min(MAX_METERED_TRACKS))
                .map(|p| [db(p[0] as f64), db(p[1] as f64)]).collect(),
            submixes: taken.tracks.0[SUBMIX_METERS..SEND_METERS].iter().map(|p| [db(p[0] as f64), db(p[1] as f64)]).collect(),
            sends: taken.tracks.0[SEND_METERS..].iter().map(|p| [db(p[0] as f64), db(p[1] as f64)]).collect(),
        }
    }
}

/// Moves the overall loudness towards `target` by `step` per frame (a few milliseconds from silent to full), so
/// starting and stopping never click.
pub fn apply_ramp(out: &mut [f32], ch: usize, level: &mut f32, target: f32, step: f32) {
    for frame in out.chunks_exact_mut(ch.max(1)) {
        if *level < target { *level = (*level + step).min(target); } else if *level > target { *level = (*level - step).max(target); }
        if *level != 1.0 { frame.iter_mut().for_each(|s| *s *= *level); }
    }
}

/// The loudest sample of the first two channels (one channel counts for both).
pub fn peaks(out: &[f32], ch: usize) -> (f32, f32) {
    let ch = ch.max(1);
    let (mut l, mut r) = (0.0f32, 0.0f32);
    for f in out.chunks_exact(ch) {
        l = l.max(f[0].abs());
        r = r.max(f[if ch > 1 { 1 } else { 0 }].abs());
    }
    (l.min(1.0), r.min(1.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clip(start: f64, duration: f64) -> SoundClip {
        SoundClip::plain(PathBuf::from("a.wav"), Time::seconds(start), Time::seconds(duration), Time::ZERO, 1.0, 1.0)
    }

    #[test]
    fn time_units() {
        assert_eq!(hns_from_time(Time(Time::PER_SECOND)), 10_000_000);
        assert_eq!(time_from_hns(10_000_000), Time(Time::PER_SECOND));
        assert_eq!(hns_from_time(Time(70)), 0);
        assert_eq!(hns_from_time(Time(71)), 1);
        assert_eq!(hns_from_time(Time(-1)), -1);
        assert_eq!(time_from_hns(1), Time(71));
        assert_eq!(time_from_hns(25), Time(1764));
        // A 30000/1001 frame's stamp comes back to the frame.
        assert_eq!(time_from_hns(333_667), Time(23_543_544));
        assert_eq!(time_from_hns(i64::MAX).0, i64::MAX);
        let ntsc = FrameRate::NTSC30.frame();
        assert_eq!(snap_to_frames(time_from_hns(333_667), ntsc), ntsc);
        assert_eq!(snap_to_frames(Time(ntsc.0 / 2), ntsc), Time(ntsc.0 / 2));
        assert_eq!(snap_to_frames(Time(5), Time::ZERO), Time(5));
        assert_eq!(unpack_pair(pack_pair(1920, 1080)), (1920, 1080));
        assert_eq!(pack_pair(1920, 1080), (1920u64 << 32) | 1080);
    }

    #[test]
    fn frame_rates() {
        assert_eq!(frame_rate_from_ratio(30000, 1001), Some(FrameRate::NTSC30));
        assert_eq!(frame_rate_from_ratio(2997, 100), Some(FrameRate::NTSC30));
        assert_eq!(frame_rate_from_ratio(29_970_029, 1_000_000), Some(FrameRate::NTSC30));
        assert_eq!(frame_rate_from_ratio(25, 1), Some(FrameRate::FPS25));
        assert_eq!(frame_rate_from_ratio(240, 2), Some(FrameRate::new(120, 1)));
        assert_eq!(frame_rate_from_ratio(0, 1), None);
        assert_eq!(frame_rate_from_ratio(1, 0), None);
    }

    #[test]
    fn sizes() {
        assert_eq!(fit_width(3840, 2160, 1280), (1280, 720));
        assert_eq!(fit_width(1280, 720, 3840), (1280, 720));
        assert_eq!(fit_width(1920, 1080, 101), (100, 56));
        assert_eq!(fit_width(0, 10, 100), (0, 0));
        // Phone video stored 1920×1080, turned a quarter: upright 1080×1920, at most 540 wide.
        assert_eq!(decode_size(1920, 1080, 90, 540), (960, 540));
        assert_eq!(upright_size(1920, 1080, 270), (1080, 1920));
        assert_eq!(upright_size(1920, 1080, 180), (1920, 1080));
        assert_eq!(width_step(1), 64);
        assert_eq!(width_step(1280), 1280);
        assert_eq!(width_step(1281), 1920);
        assert_eq!(width_step(4000), 4096);
        assert!(is_picture_path(Path::new("C:/a/B.JPG")));
        assert!(!is_picture_path(Path::new("a.mp4")));
        assert!(!is_picture_path(Path::new("noext")));
        assert!(friendly_error(0xC00D_5212, "a.mov").contains("HEVC"));
        assert!(friendly_error(0x8007_0002, "a.mov").contains("can't be found"));
    }

    #[test]
    fn bgra_copy_with_stride_crop_and_bottom_up() {
        // 2×2 picture, rows padded to 12 bytes. Pixel bytes are B, G, R, A.
        let mut src = vec![0u8; 24];
        src[0..8].copy_from_slice(&[1, 2, 3, 0, 4, 5, 6, 0]);
        src[12..20].copy_from_slice(&[7, 8, 9, 0, 10, 11, 12, 0]);
        let full = Crop { x: 0, y: 0, w: 2, h: 2 };
        let out = bgra_to_rgba(&src, 0, 12, full, true).unwrap();
        assert_eq!(out, vec![3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255, 12, 11, 10, 255]);
        // Stored bottom-up: the top row is the second one in memory.
        let out = bgra_to_rgba(&src, 12, -12, full, false).unwrap();
        assert_eq!(&out[..8], &[9, 8, 7, 0, 12, 11, 10, 0]);
        let out = bgra_to_rgba(&src, 0, 12, Crop { x: 1, y: 1, w: 1, h: 1 }, true).unwrap();
        assert_eq!(out, vec![12, 11, 10, 255]);
        assert!(bgra_to_rgba(&src, 0, 12, Crop { x: 0, y: 0, w: 2, h: 3 }, true).is_none());
        assert!(bgra_to_rgba(&src, 0, -12, full, true).is_none());
    }

    fn px(v: u8) -> [u8; 4] { [v, v, v, 255] }

    fn picture(values: &[u8]) -> Vec<u8> { values.iter().flat_map(|&v| px(v)).collect() }

    fn values(rgba: &[u8]) -> Vec<u8> { rgba.as_chunks::<4>().0.iter().map(|p| p[0]).collect() }

    #[test]
    fn rotations() {
        // 3×2:  1 2 3
        //       4 5 6
        let src = picture(&[1, 2, 3, 4, 5, 6]);
        let (r, w, h) = rotate_rgba(src.clone(), 3, 2, 90);
        assert_eq!((w, h), (2, 3));
        assert_eq!(values(&r), vec![4, 1, 5, 2, 6, 3]);
        let (r, w, h) = rotate_rgba(src.clone(), 3, 2, 270);
        assert_eq!((w, h), (2, 3));
        assert_eq!(values(&r), vec![3, 6, 2, 5, 1, 4]);
        let (r, _, _) = rotate_rgba(src.clone(), 3, 2, 180);
        assert_eq!(values(&r), vec![6, 5, 4, 3, 2, 1]);
        assert_eq!(values(&flip_horizontal(src.clone(), 3, 2)), vec![3, 2, 1, 6, 5, 4]);
        // EXIF 5 is a transpose, 7 the other diagonal.
        let (r, w, _) = orient_exif(src.clone(), 3, 2, 5);
        assert_eq!(w, 2);
        assert_eq!(values(&r), vec![1, 4, 2, 5, 3, 6]);
        let (r, _, _) = orient_exif(src.clone(), 3, 2, 7);
        assert_eq!(values(&r), vec![6, 3, 5, 2, 4, 1]);
        let (r, _, _) = orient_exif(src.clone(), 3, 2, 4);
        assert_eq!(values(&r), vec![4, 5, 6, 1, 2, 3]);
        assert_eq!(exif_upright_size(3, 2, 6), (2, 3));
    }

    #[test]
    fn scaling_averages() {
        let src = picture(&[0, 100, 200, 100, 0, 100, 200, 100]); // 4×2
        let out = scale_rgba(&src, 4, 2, 2, 1);
        assert_eq!(values(&out), vec![50, 150]);
        let out = scale_rgba(&src, 4, 2, 4, 2);
        assert_eq!(out, src);
        let out = scale_rgba(&picture(&[7]), 1, 1, 2, 2);
        assert_eq!(values(&out), vec![7, 7, 7, 7]);
    }

    fn frame(t: f64, w: u32) -> Arc<Frame> {
        Arc::new(Frame { width: w, height: 1, rgba: vec![0; (w * 4) as usize], card: None, deep: None, time: Time::seconds(t) })
    }

    #[test]
    fn cache_finds_and_forgets() {
        let p = Path::new("a.mp4");
        let fd = Time::seconds(0.1);
        let mut c = FrameCache::new(10_000);
        assert!(c.nearest(p, Time::ZERO, 10).is_none());
        c.insert(p, 10, frame(1.0, 10), fd);
        c.insert(p, 10, frame(1.1, 10), fd);
        assert_eq!(c.exact(p, Time::seconds(1.05), 10).unwrap().time, Time::seconds(1.0));
        assert!(c.exact(p, Time::seconds(1.25), 10).is_none());
        assert!(c.exact(p, Time::seconds(1.05), 20).is_none());
        assert_eq!(c.nearest(p, Time::seconds(5.0), 20).unwrap().time, Time::seconds(1.1));
        assert_eq!(c.nearest(p, Time::seconds(0.5), 10).unwrap().time, Time::seconds(1.0));
        assert_eq!(c.count_from(p, Time::seconds(1.05), 10), 1);
        c.drop_before(p, Time::seconds(1.1));
        assert!(c.exact(p, Time::seconds(1.0), 10).is_none());
        // Over budget: the least recently used picture goes.
        let mut c = FrameCache::new(2 * (400 + 64));
        c.insert(p, 100, frame(0.0, 100), fd);
        c.insert(p, 100, frame(1.0, 100), fd);
        c.exact(p, Time::ZERO, 100);
        c.insert(p, 100, frame(2.0, 100), fd);
        assert!(c.exact(p, Time::ZERO, 100).is_some());
        assert!(c.exact(p, Time::seconds(1.0), 100).is_none());
        assert_eq!(c.bytes(), 2 * (400 + 64));
    }

    #[test]
    fn audio_frames_and_time() {
        let from = Time::seconds(10.0);
        assert_eq!(time_of_frame(from, 48_000, 48_000), Time::seconds(11.0));
        assert_eq!(frame_at_or_after(from, Time::seconds(11.0), 48_000), 48_000);
        assert_eq!(frame_at_or_after(from, Time(Time::seconds(11.0).0 + 1), 48_000), 48_001);
        assert_eq!(frame_at_or_after(from, Time::seconds(9.0), 48_000), -48_000);
        assert_eq!(frame_at_or_after(from, Time(Time::seconds(9.0).0 + 1), 48_000), -47_999);
        assert_eq!(frame_at_or_after(from, Time::seconds(10.5), 44_100), 22_050);
        let c = clip(10.5, 1.0);
        assert_eq!(clip_frames(&c, from, 48_000), (24_000, 72_000));
        let mut fast = c.clone();
        fast.speed = 2.0;
        fast.source_start = Time::seconds(3.0);
        assert!((source_seconds_at(&fast, Time::seconds(11.0)) - 4.0).abs() < 1e-9);
    }

    #[test]
    fn gains_and_fades() {
        let mut c = clip(1.0, 2.0);
        c.volume = 2.0;
        c.fade_in = Time::seconds(0.5);
        c.fade_out = Time::seconds(1.0);
        let g = Gain::of(&c);
        assert_eq!(g.at(Time::seconds(0.9)), 0.0);
        assert_eq!(g.at(Time::seconds(1.0)), 0.0);
        assert!((g.at(Time::seconds(1.25)) - 1.0).abs() < 1e-6);
        assert!((g.at(Time::seconds(1.75)) - 2.0).abs() < 1e-6);
        assert!((g.at(Time::seconds(2.5)) - 1.0).abs() < 1e-6);
        assert_eq!(g.at(Time::seconds(3.0)), 0.0);
        c.volume = 9.0;
        assert_eq!(Gain::of(&c).volume, 4.0);
        c.volume = f64::NAN;
        assert_eq!(Gain::of(&c).volume, 1.0);
    }

    #[test]
    fn channel_conversion() {
        let mut out = Vec::new();
        remix(&[0.5, -0.5], 1, 2, &mut out);
        assert_eq!(out, vec![0.5, 0.5, -0.5, -0.5]);
        out.clear();
        remix(&[1.0, 0.0], 2, 1, &mut out);
        assert_eq!(out, vec![0.5]);
        out.clear();
        remix(&[0.1, 0.2], 2, 6, &mut out);
        assert_eq!(out, vec![0.1, 0.2, 0.0, 0.0, 0.0, 0.0]);
        out.clear();
        // 5.1 with only the centre speaker: dialogue comes out of both sides equally.
        remix(&[0.0, 0.0, 1.0, 1.0, 0.0, 0.0], 6, 2, &mut out);
        assert_eq!(out.len(), 2);
        assert!(out[0] > 0.2 && (out[0] - out[1]).abs() < 1e-6);
    }

    #[test]
    fn resampling() {
        let mut r = Resampler::new(1, 1.0);
        r.push(&[0.0, 1.0, 2.0]);
        let mut out = Vec::new();
        assert_eq!(r.pull(&mut out, 10), 2); // the last sample waits for its neighbour
        r.push(&[3.0]);
        r.pull(&mut out, 10);
        assert_eq!(out, vec![0.0, 1.0, 2.0]);
        // Half speed (or 24 kHz to 48 kHz): every other sample is in between.
        let mut r = Resampler::new(1, 0.5);
        r.push(&[0.0, 1.0, 2.0]);
        let mut out = Vec::new();
        r.pull(&mut out, 10);
        assert_eq!(out, vec![0.0, 0.5, 1.0, 1.5]);
        // Double: every other sample, carried over chunk boundaries.
        let mut r = Resampler::new(2, 2.0);
        r.push(&[0.0, 0.0, 1.0, 1.0, 2.0, 2.0]);
        let mut out = Vec::new();
        r.pull(&mut out, 10);
        r.push(&[3.0, 3.0, 4.0, 4.0, 5.0, 5.0]);
        r.pull(&mut out, 10);
        assert_eq!(out, vec![0.0, 0.0, 2.0, 2.0, 4.0, 4.0]);
    }

    #[test]
    fn voice_feed_lines_up_and_stops() {
        // Mono 10 Hz source (sample value = its index), out at 10 Hz, starting 0.35 s into the file, 3 frames long.
        let mut v = VoiceFeed::new(1, 10, 1.0, 0.35, 3);
        let src: Vec<f32> = (0..10).map(|i| i as f32).collect();
        v.push(0.0, &src[..2], 1, 10); // entirely before the start
        v.push(0.2, &src[2..10], 1, 10);
        let mut out = Vec::new();
        assert_eq!(v.pull(&mut out, 100), 3);
        assert!(v.finished());
        for (o, want) in out.iter().zip([3.5, 4.5, 5.5]) { assert!((o - want).abs() < 1e-4, "{out:?}"); }
        // Sound that starts later in the file than asked is preceded by silence.
        let mut v = VoiceFeed::new(1, 10, 1.0, 0.0, 4);
        v.push(0.2, &[1.0, 1.0, 1.0, 1.0], 1, 10);
        let mut out = Vec::new();
        v.pull(&mut out, 10);
        assert_eq!(out, vec![0.0, 0.0, 1.0, 1.0]);
        // Twice as fast from a 20 Hz file into 10 Hz: 4 source samples per output frame.
        let mut v = VoiceFeed::new(1, 10, 2.0, 0.0, 2);
        let src: Vec<f32> = (0..12).map(|i| i as f32).collect();
        v.push(0.0, &src, 1, 20);
        let mut out = Vec::new();
        v.pull(&mut out, 10);
        assert_eq!(out, vec![0.0, 4.0]);
    }

    #[test]
    fn ring_wraps() {
        let r = Ring::new(2, 3);
        assert_eq!(r.push(&[1.0, 1.0, 2.0, 2.0]), 2);
        assert_eq!(r.push(&[3.0, 3.0, 4.0, 4.0]), 1);
        let mut out = [0.0; 4];
        assert_eq!(r.pop(&mut out, 2), 2);
        assert_eq!(out, [1.0, 1.0, 2.0, 2.0]);
        assert_eq!(r.push(&[5.0, 5.0, 6.0, 6.0]), 2);
        assert_eq!(r.skip(1), 1);
        assert_eq!(r.pop(&mut out, 2), 2);
        assert_eq!(out, [5.0, 5.0, 6.0, 6.0]);
        assert_eq!(r.available(), 0);
    }

    #[test]
    fn mixing_in_time() {
        let rate = 10;
        let from = Time::ZERO;
        let mut c = clip(0.2, 0.5); // frames 2..7
        c.volume = 0.5;
        let voice = Arc::new(Voice { start_frame: 2, end_frame: 7, ring: Ring::new(1, 16), effects: Default::default(), censors: vec![] });
        voice.ring.push(&[1.0; 5]);
        let voices = vec![(voice.clone(), Gain::of(&c))];
        let mut out = vec![0.0; 4];
        let mut scratch = Vec::new();
        mix_block(&voices, from, rate, 1, 0, &mut out, &mut scratch, &mut TrackPeaks::new(), None);
        assert_eq!(out, vec![0.0, 0.0, 0.5, 0.5]);
        mix_block(&voices, from, rate, 1, 4, &mut out, &mut scratch, &mut TrackPeaks::new(), None);
        assert_eq!(out, vec![0.5, 0.5, 0.5, 0.0]);
        // A voice whose sound arrives late is skipped forward to the right frame.
        let late = Arc::new(Voice { start_frame: 0, end_frame: 10, ring: Ring::new(1, 16), effects: Default::default(), censors: vec![] });
        let voices = vec![(late.clone(), Gain::of(&clip(0.0, 1.0)))];
        mix_block(&voices, from, rate, 1, 0, &mut out, &mut scratch, &mut TrackPeaks::new(), None); // nothing decoded yet: silence
        assert_eq!(out, vec![0.0; 4]);
        late.ring.push(&[0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0]);
        mix_block(&voices, from, rate, 1, 4, &mut out, &mut scratch, &mut TrackPeaks::new(), None);
        assert_eq!(out, vec![4.0, 5.0, 6.0, 0.0]);
    }

    #[test]
    fn ramps_and_peaks() {
        let mut out = vec![1.0; 8];
        let mut level = 0.0;
        apply_ramp(&mut out, 2, &mut level, 1.0, 0.5);
        assert_eq!(out, vec![0.5, 0.5, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0]);
        apply_ramp(&mut out, 2, &mut level, 0.0, 0.5);
        assert_eq!(&out[..4], &[0.25, 0.25, 0.0, 0.0]);
        assert_eq!(peaks(&[0.1, -0.7, 0.3, 0.2], 2), (0.3, 0.7));
        assert_eq!(peaks(&[0.4], 1), (0.4, 0.4));
    }

    #[test]
    fn sound_tracks_travel_in_the_path_and_come_back_out() {
        let p = Path::new("C:\\Media\\game.mkv");
        assert_eq!(stream_path(p, 0), p);
        let third = stream_path(p, 2);
        assert_eq!(split_stream_path(&third), (p.to_path_buf(), 2));
        assert_eq!(split_stream_path(p), (p.to_path_buf(), 0));
        // Something that only looks alike is left alone.
        assert_eq!(split_stream_path(Path::new("a?stream=x")), (PathBuf::from("a?stream=x"), 0));
    }

    #[test]
    fn a_censored_word_is_covered_and_the_rest_is_left_alone() {
        use editor_core::censor::CensorSound;
        let span = |sound| CensorSpan {
            timeline: TimeRange::new(Time::seconds(1.0), Time::seconds(0.5)),
            censor: WordCensor { source: TimeRange::new(Time::seconds(1.0), Time::seconds(0.5)), stream: 0, sound, pitch: 1000.0, level: 1.0, replacement: None },
            samples: vec![],
        };
        // Outside the word nothing changes.
        let mut frame = [0.5f32, 0.5];
        CensorSpan::cover(&[span(CensorSound::Mute)], Time::seconds(0.9), &mut frame, 1.0);
        assert_eq!(frame, [0.5, 0.5]);
        // Silence, in the middle of the word.
        let mut frame = [0.5f32, 0.5];
        CensorSpan::cover(&[span(CensorSound::Mute)], Time::seconds(1.25), &mut frame, 1.0);
        assert_eq!(frame, [0.0, 0.0]);
        // A bleep takes the original's place: not the original any more, and not silent (a quarter second in, at
        // 1000 Hz, the sine is at its start).
        let mut frame = [0.5f32, 0.5];
        CensorSpan::cover(&[span(CensorSound::Bleep)], Time::seconds(1.2503), &mut frame, 1.0);
        assert!(frame[0] != 0.5 && frame[0].abs() > 0.1, "{frame:?}");
        // The ends fade, so there is no click: right at the start most of the original is still there.
        let mut frame = [0.5f32, 0.5];
        CensorSpan::cover(&[span(CensorSound::Mute)], Time::seconds(1.0), &mut frame, 1.0);
        assert!(frame[0] > 0.4, "{frame:?}");
    }

    #[test]
    fn codec_names_for_people() {
        let four = |b: &[u8; 4]| u32::from_le_bytes(*b);
        assert_eq!(video_codec_name(four(b"H264")).as_deref(), Some("H.264"));
        assert_eq!(video_codec_name(four(b"avc1")).as_deref(), Some("H.264"));
        assert_eq!(video_codec_name(four(b"HEVC")).as_deref(), Some("HEVC"));
        assert_eq!(video_codec_name(four(b"hvc1")).as_deref(), Some("HEVC"));
        assert_eq!(video_codec_name(four(b"AV01")).as_deref(), Some("AV1"));
        assert_eq!(video_codec_name(four(b"VP90")).as_deref(), Some("VP9"));
        assert_eq!(video_codec_name(four(b"apch")).as_deref(), Some("ProRes"));
        assert_eq!(video_codec_name(four(b"ap4h")).as_deref(), Some("ProRes"));
        // A codec not in the list shows its letters; unprintable bytes name nothing.
        assert_eq!(video_codec_name(four(b"FOO2")).as_deref(), Some("FOO2"));
        assert_eq!(video_codec_name(0x0000_0001), None);
        assert_eq!(video_codec_name(0), None);
    }

    #[test]
    fn audio_codec_names_for_people() {
        assert_eq!(audio_codec_name(0x1610).as_deref(), Some("AAC"));
        assert_eq!(audio_codec_name(0x55).as_deref(), Some("MP3"));
        assert_eq!(audio_codec_name(1).as_deref(), Some("PCM"));
        assert_eq!(audio_codec_name(3).as_deref(), Some("PCM"));
        assert_eq!(audio_codec_name(0xF1AC).as_deref(), Some("FLAC"));
        assert_eq!(audio_codec_name(0x9999), None);
    }
}
