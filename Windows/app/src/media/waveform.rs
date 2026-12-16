//! The shapes of the project's sounds, for drawing them on the timeline (and for ducking). The same format and
//! arithmetic as the iPad's `Waveform` (Core/Sources/EditorCore/Waveform.swift), so a waveform file made on one
//! machine reads on the other: the lowest and the highest sample of every 256 samples, and the same again for
//! stretches twice, four times… as long, until a level has at most 256 values.
//!
//! Reading a whole sound takes a moment, so `Waveforms` makes each in the background, once, and keeps it in memory
//! and on disk (%LOCALAPPDATA%\Destinova Studio\Waveforms), keyed by the file's path, size and change time.

use editor_core::{Time, TimeRange};
use parking_lot::{Condvar, Mutex};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// One zoom level: one value per stretch of `samples_per_peak` samples, as −127…127.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct WaveformLevel {
    pub samples_per_peak: u32,
    pub low: Vec<i8>,
    pub high: Vec<i8>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Waveform {
    pub sample_rate: f64,
    /// How many samples (per channel) the sound has.
    pub sample_count: u64,
    /// The finest level first; each next one covers twice as many samples per value.
    pub levels: Vec<WaveformLevel>,
}

const MAGIC: &[u8; 4] = b"WVF1";

impl Waveform {
    pub fn duration(&self) -> Time {
        if self.sample_rate > 0.0 { Time::seconds(self.sample_count as f64 / self.sample_rate) } else { Time::ZERO }
    }

    pub fn is_empty(&self) -> bool { self.sample_count == 0 }

    /// The sound between two times (of the file) as `count` columns: the lowest and highest value of each, −1…1.
    /// Columns outside the sound are silent.
    pub fn peaks(&self, range: TimeRange, count: usize) -> (Vec<f32>, Vec<f32>) {
        let mut low = vec![0.0f32; count];
        let mut high = vec![0.0f32; count];
        let Some(finest) = self.levels.first() else { return (low, high) };
        if count == 0 || self.sample_count == 0 || range.duration <= Time::ZERO { return (low, high); }
        let first = range.start.as_seconds() * self.sample_rate;
        let per_column = range.duration.as_seconds() * self.sample_rate / count as f64;
        // The coarsest level that still has at least one value per column.
        let mut level = finest;
        for candidate in &self.levels {
            if candidate.samples_per_peak as f64 <= per_column { level = candidate; }
        }
        let per = level.samples_per_peak as f64;
        for column in 0..count {
            let from = first + column as f64 * per_column;
            let to = from + per_column;
            if to <= 0.0 || from >= self.sample_count as f64 { continue; }
            let a = ((from / per).floor() as i64).max(0) as usize;
            let b = (level.low.len() as i64).min((a as i64 + 1).max((to / per).ceil() as i64)).max(0) as usize;
            if a >= b { continue; }
            let lowest = level.low[a..b].iter().copied().min().unwrap_or(0);
            let highest = level.high[a..b].iter().copied().max().unwrap_or(0);
            low[column] = lowest as f32 / 127.0;
            high[column] = highest as f32 / 127.0;
        }
        (low, high)
    }

    /// The loudest sample (0…1) between two times of the file, from the finest level (what ducking reads).
    pub fn peak(&self, range: TimeRange) -> f32 {
        let Some(level) = self.levels.first() else { return 0.0 };
        if self.sample_rate <= 0.0 || level.high.is_empty() || range.duration <= Time::ZERO { return 0.0; }
        let per = level.samples_per_peak as f64;
        let a = ((range.start.as_seconds() * self.sample_rate / per).floor() as i64).max(0);
        let b = (level.high.len() as i64).min((a + 1).max((range.end().as_seconds() * self.sample_rate / per).ceil() as i64));
        if a >= b { return 0.0; }
        let loudest = (a as usize..b as usize)
            .map(|i| (level.low[i] as i32).abs().max((level.high[i] as i32).abs()))
            .max()
            .unwrap_or(0);
        loudest as f32 / 127.0
    }

    /// The compact form kept on disk, byte for byte the iPad's.
    pub fn encoded(&self) -> Vec<u8> {
        let mut data = MAGIC.to_vec();
        data.extend_from_slice(&self.sample_rate.to_bits().to_le_bytes());
        data.extend_from_slice(&self.sample_count.to_le_bytes());
        data.extend_from_slice(&(self.levels.len() as u32).to_le_bytes());
        for level in &self.levels {
            data.extend_from_slice(&level.samples_per_peak.to_le_bytes());
            data.extend_from_slice(&(level.low.len() as u32).to_le_bytes());
            data.extend(level.low.iter().map(|&v| v as u8));
            data.extend(level.high.iter().map(|&v| v as u8));
        }
        data
    }

    /// None when the bytes aren't a waveform saved by `encoded` (it is then simply made again).
    pub fn decode(bytes: &[u8]) -> Option<Waveform> {
        let mut at = 4usize;
        if bytes.len() < 4 || &bytes[..4] != MAGIC { return None; }
        let mut take = |n: usize| -> Option<&[u8]> {
            let s = bytes.get(at..at + n)?;
            at += n;
            Some(s)
        };
        let rate = u64::from_le_bytes(take(8)?.try_into().ok()?);
        let samples = u64::from_le_bytes(take(8)?.try_into().ok()?);
        let count = u32::from_le_bytes(take(4)?.try_into().ok()?);
        if count > 64 || samples > i32::MAX as u64 * 64 { return None; }
        let mut levels = Vec::with_capacity(count as usize);
        for _ in 0..count {
            let per = u32::from_le_bytes(take(4)?.try_into().ok()?);
            if per == 0 { return None; }
            let n = u32::from_le_bytes(take(4)?.try_into().ok()?) as usize;
            let low = take(n)?.iter().map(|&b| b as i8).collect();
            let high = take(n)?.iter().map(|&b| b as i8).collect();
            levels.push(WaveformLevel { samples_per_peak: per, low, high });
        }
        let sample_rate = f64::from_bits(rate);
        if !sample_rate.is_finite() || sample_rate < 0.0 { return None; }
        Some(Waveform { sample_rate, sample_count: samples, levels })
    }
}

/// Makes a waveform from a sound fed in pieces, as it is read from the file.
pub struct WaveformBuilder {
    pub sample_rate: f64,
    pub channels: usize,
    pub samples_per_peak: u32,
    low: Vec<i8>,
    high: Vec<i8>,
    current_low: f32,
    current_high: f32,
    filled: u32,
    frames: u64,
    /// A frame cut in two by the end of a piece.
    carry: Vec<f32>,
}

impl WaveformBuilder {
    /// 256 samples per value at the finest level (about 6 ms at 44.1 kHz), as the iPad.
    pub fn new(sample_rate: f64, channels: usize) -> WaveformBuilder { Self::with_samples_per_peak(sample_rate, channels, 256) }

    pub fn with_samples_per_peak(sample_rate: f64, channels: usize, samples_per_peak: u32) -> WaveformBuilder {
        WaveformBuilder {
            sample_rate,
            channels: channels.max(1),
            samples_per_peak: samples_per_peak.max(1),
            low: Vec::new(),
            high: Vec::new(),
            current_low: 0.0,
            current_high: 0.0,
            filled: 0,
            frames: 0,
            carry: Vec::new(),
        }
    }

    /// The next piece of the sound: samples −1…1, the channels interleaved.
    pub fn append(&mut self, samples: &[f32]) {
        let mut index = 0;
        if !self.carry.is_empty() {
            while self.carry.len() < self.channels && index < samples.len() {
                self.carry.push(samples[index]);
                index += 1;
            }
            if self.carry.len() < self.channels { return; }
            let frame = std::mem::take(&mut self.carry);
            self.add(&frame);
        }
        while index + self.channels <= samples.len() {
            self.add_at(samples, index);
            index += self.channels;
        }
        self.carry.extend_from_slice(&samples[index..]);
    }

    fn add_at(&mut self, samples: &[f32], index: usize) {
        let mut lowest = f32::INFINITY;
        let mut highest = f32::NEG_INFINITY;
        for &v in &samples[index..index + self.channels] {
            // A damaged sample is silence, not a spike.
            let v = if v.is_finite() { v } else { 0.0 };
            lowest = lowest.min(v);
            highest = highest.max(v);
        }
        if self.filled == 0 {
            self.current_low = lowest;
            self.current_high = highest;
        } else {
            self.current_low = self.current_low.min(lowest);
            self.current_high = self.current_high.max(highest);
        }
        self.filled += 1;
        self.frames += 1;
        if self.filled == self.samples_per_peak { self.flush(); }
    }

    /// One moment of the sound, all its channels: the waveform shows the widest of them.
    fn add(&mut self, frame: &[f32]) { self.add_at(frame, 0) }

    fn flush(&mut self) {
        if self.filled == 0 { return; }
        self.low.push(quantize(self.current_low));
        self.high.push(quantize(self.current_high));
        self.filled = 0;
    }

    /// The waveform of everything fed so far.
    pub fn finish(mut self) -> Waveform {
        self.flush();
        let mut levels = vec![WaveformLevel { samples_per_peak: self.samples_per_peak, low: self.low, high: self.high }];
        // Halve until a level is small enough to draw a whole long sound from (a few hundred values).
        while let Some(last) = levels.last().filter(|l| l.low.len() > 256) {
            let count = last.low.len().div_ceil(2);
            let mut low = vec![0i8; count];
            let mut high = vec![0i8; count];
            for i in 0..count {
                let (a, b) = (2 * i, (2 * i + 1).min(last.low.len() - 1));
                low[i] = last.low[a].min(last.low[b]);
                high[i] = last.high[a].max(last.high[b]);
            }
            let per = last.samples_per_peak * 2;
            levels.push(WaveformLevel { samples_per_peak: per, low, high });
        }
        Waveform { sample_rate: self.sample_rate, sample_count: self.frames, levels }
    }
}

fn quantize(v: f32) -> i8 {
    if !v.is_finite() { return 0; }
    (v.clamp(-1.0, 1.0) * 127.0).round() as i8
}

// ---------------------------------------------------------------------------------------------------------------
// The cache
// ---------------------------------------------------------------------------------------------------------------

/// FNV-1a, 64 bits: stable between runs and versions (unlike Rust's own hasher), so disk names stay valid.
pub fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// The name a file's waveform is kept under: its path, size and change time, so a changed file is read again.
pub fn cache_name(path: &Path, size: u64, modified_nanos: u128) -> String {
    let mut key = path.to_string_lossy().into_owned().into_bytes();
    key.push(0);
    key.extend_from_slice(&size.to_le_bytes());
    key.extend_from_slice(&modified_nanos.to_le_bytes());
    format!("{:016x}.waveform", fnv1a(&key))
}

fn cache_name_of(path: &Path) -> Option<String> {
    // A later sound track of a file ("file?stream=2") is cached by its own name, from the file's size and date.
    let meta = std::fs::metadata(super::maths::split_stream_path(path).0).ok()?;
    let modified = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    Some(cache_name(path, meta.len(), modified))
}

/// %LOCALAPPDATA%\Destinova Studio\Waveforms (or the platform's equivalent).
pub fn default_folder() -> Option<PathBuf> { dirs::data_local_dir().map(|d| d.join("Destinova Studio").join("Waveforms")) }

/// Reads a whole file's sound into a waveform (Err: no sound, or it can't be read).
pub type Decoder = dyn Fn(&Path) -> Result<Waveform, String> + Send + Sync;

struct State {
    ready: HashMap<PathBuf, Arc<Waveform>>,
    /// Files without sound, or whose sound can't be read: not tried again (until `forget`).
    missing: HashSet<PathBuf>,
    queue: VecDeque<PathBuf>,
    asked: HashSet<PathBuf>,
}

struct Inner {
    state: Mutex<State>,
    wake: Condvar,
    news: AtomicBool,
    quit: AtomicBool,
    waker: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    folder: Option<PathBuf>,
    decode: Arc<Decoder>,
}

/// Makes and keeps waveforms in the background. Ask with `waveform` or `peaks`: None while being made (the
/// waker is called and `take_news` turns true when it is ready) or when the file has no sound.
pub struct Waveforms {
    inner: Arc<Inner>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Waveforms {
    /// Reads files with the platform's decoder (Media Foundation; elsewhere nothing has sound) and keeps the
    /// waveforms in `default_folder()`.
    pub fn new() -> Waveforms {
        Self::with_decoder(default_folder(), Arc::new(|p: &Path| super::imp::read_waveform(p)))
    }

    /// `folder`: where made waveforms are kept on disk (None: memory only).
    pub fn with_decoder(folder: Option<PathBuf>, decode: Arc<Decoder>) -> Waveforms {
        let inner = Arc::new(Inner {
            state: Mutex::new(State { ready: HashMap::new(), missing: HashSet::new(), queue: VecDeque::new(), asked: HashSet::new() }),
            wake: Condvar::new(),
            news: AtomicBool::new(false),
            quit: AtomicBool::new(false),
            waker: Mutex::new(None),
            folder,
            decode,
        });
        let i = inner.clone();
        // If the thread can't start there are simply no waveforms.
        let thread = std::thread::Builder::new().name("waveforms".into()).spawn(move || work(&i)).ok();
        Waveforms { inner, thread }
    }

    /// The waveform of a file, if made; otherwise None and it is made in the background.
    pub fn waveform(&self, path: &Path) -> Option<Arc<Waveform>> {
        let mut s = self.inner.state.lock();
        if let Some(w) = s.ready.get(path) { return Some(w.clone()); }
        if s.missing.contains(path) || s.asked.contains(path) { return None; }
        s.asked.insert(path.to_path_buf());
        s.queue.push_back(path.to_path_buf());
        drop(s);
        self.inner.wake.notify_all();
        None
    }

    /// The file's sound between two of its times as `buckets` columns (lowest, highest; −1…1). None while it is
    /// being made, or when it has no sound.
    pub fn peaks(&self, path: &Path, range: TimeRange, buckets: usize) -> Option<(Vec<f32>, Vec<f32>)> {
        self.waveform(path).map(|w| w.peaks(range, buckets))
    }

    /// True once since a waveform was made (or found to be missing).
    pub fn take_news(&self) -> bool { self.inner.news.swap(false, Ordering::AcqRel) }

    /// Called from the background thread when a waveform is ready (to ask the screen to draw again).
    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { *self.inner.waker.lock() = Some(Arc::from(waker)); }

    /// Lets a file be read again (after it was replaced, or a recording finished).
    pub fn forget(&self, path: &Path) {
        let mut s = self.inner.state.lock();
        s.ready.remove(path);
        s.missing.remove(path);
    }

    /// Puts a waveform made elsewhere (while recording, say) in the cache, and on disk.
    pub fn insert(&self, path: &Path, waveform: Waveform) {
        save(&self.inner, path, &waveform);
        let mut s = self.inner.state.lock();
        s.missing.remove(path);
        s.ready.insert(path.to_path_buf(), Arc::new(waveform));
        drop(s);
        tell(&self.inner);
    }
}

impl Default for Waveforms {
    fn default() -> Self { Self::new() }
}

impl Drop for Waveforms {
    fn drop(&mut self) {
        self.inner.quit.store(true, Ordering::Release);
        self.inner.wake.notify_all();
        if let Some(t) = self.thread.take() { let _ = t.join(); }
    }
}

fn tell(inner: &Inner) {
    inner.news.store(true, Ordering::Release);
    let waker = inner.waker.lock().clone();
    if let Some(w) = waker { w(); }
}

fn save(inner: &Inner, path: &Path, waveform: &Waveform) {
    let (Some(folder), Some(name)) = (inner.folder.as_ref(), cache_name_of(path)) else { return };
    if std::fs::create_dir_all(folder).is_err() { return; }
    // Written beside and renamed, so a half-written file is never read.
    let tmp = folder.join(format!("{name}.part"));
    if std::fs::write(&tmp, waveform.encoded()).is_ok() && std::fs::rename(&tmp, folder.join(&name)).is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
}

fn load(inner: &Inner, path: &Path) -> Option<Waveform> {
    let file = inner.folder.as_ref()?.join(cache_name_of(path)?);
    Waveform::decode(&std::fs::read(file).ok()?)
}

fn work(inner: &Inner) {
    loop {
        let path = {
            let mut s = inner.state.lock();
            loop {
                if inner.quit.load(Ordering::Acquire) { return; }
                if let Some(p) = s.queue.pop_front() { break p; }
                inner.wake.wait(&mut s);
            }
        };
        let made = match load(inner, &path) {
            Some(w) => Some(w),
            None => match (inner.decode)(&path) {
                Ok(w) => {
                    save(inner, &path, &w);
                    Some(w)
                }
                Err(_) => None,
            },
        };
        let mut s = inner.state.lock();
        s.asked.remove(&path);
        match made {
            Some(w) => { s.ready.insert(path, Arc::new(w)); }
            None => { s.missing.insert(path); }
        }
        drop(s);
        tell(inner);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(n: usize, ch: usize) -> Vec<f32> {
        (0..n).flat_map(|i| {
            let v = (i as f32 * 0.01).sin() * 0.5;
            (0..ch).map(move |c| if c == 0 { v } else { -v * 0.5 })
        }).collect()
    }

    #[test]
    fn levels_halve_to_256() {
        let mut b = WaveformBuilder::new(48000.0, 1);
        b.append(&vec![0.5; 256 * 1000 + 10]);
        let w = b.finish();
        assert_eq!(w.sample_count, 256 * 1000 + 10);
        assert_eq!(w.levels[0].low.len(), 1001);
        let counts: Vec<usize> = w.levels.iter().map(|l| l.low.len()).collect();
        assert_eq!(counts, vec![1001, 501, 251]);
        assert_eq!(w.levels[2].samples_per_peak, 1024);
        assert!(w.levels.iter().all(|l| l.high.iter().all(|&v| v == 64)));
    }

    #[test]
    fn widest_channel_and_odd_pieces() {
        // Fed in pieces that cut frames in two gives the same as all at once.
        let s = tone(10_000, 3);
        let mut whole = WaveformBuilder::new(44100.0, 3);
        whole.append(&s);
        let mut parts = WaveformBuilder::new(44100.0, 3);
        for c in s.chunks(77) { parts.append(c); }
        assert_eq!(whole.finish(), parts.finish());
        let mut b = WaveformBuilder::with_samples_per_peak(10.0, 2, 2);
        b.append(&[0.1, -0.9, 0.2, 0.3, f32::NAN, 1.5]);
        let w = b.finish();
        assert_eq!(w.levels[0].low, vec![-114, 0]);
        assert_eq!(w.levels[0].high, vec![38, 127]);
    }

    #[test]
    fn peaks_pick_columns_and_silence_outside() {
        let mut b = WaveformBuilder::with_samples_per_peak(100.0, 1, 10);
        let mut s = vec![0.0f32; 100];
        s[25] = 1.0;
        s[70] = -0.5;
        b.append(&s);
        let w = b.finish();
        // Two seconds over four columns: the second half of the sound and beyond it are columns 1, 2 and 3.
        let (low, high) = w.peaks(TimeRange::new(Time::ZERO, Time::seconds(2.0)), 4);
        assert_eq!(high, vec![1.0, 0.0, 0.0, 0.0]);
        assert_eq!(low, vec![0.0, -64.0 / 127.0, 0.0, 0.0]);
        assert_eq!(w.peaks(TimeRange::new(Time::ZERO, Time::ZERO), 3), (vec![0.0; 3], vec![0.0; 3]));
        assert!((w.peak(TimeRange::new(Time::seconds(0.6), Time::seconds(0.2))) - 0.504).abs() < 0.01);
        assert_eq!(w.peak(TimeRange::new(Time::seconds(0.0), Time::seconds(0.1))), 0.0);
        assert_eq!(WaveformBuilder::new(48000.0, 2).finish().peaks(TimeRange::new(Time::ZERO, Time::seconds(1.0)), 2).1, vec![0.0; 2]);
    }

    #[test]
    fn encoding_round_trips_and_rejects_damage() {
        let mut b = WaveformBuilder::new(44100.0, 2);
        b.append(&tone(200_000, 2));
        let w = b.finish();
        let bytes = w.encoded();
        assert_eq!(&bytes[..4], b"WVF1");
        assert_eq!(&bytes[4..12], &44100.0f64.to_bits().to_le_bytes());
        assert_eq!(Waveform::decode(&bytes), Some(w));
        assert_eq!(Waveform::decode(&bytes[..bytes.len() - 1]), None);
        assert_eq!(Waveform::decode(b"WVF2"), None);
        let mut many = bytes.clone();
        many[20..24].copy_from_slice(&65u32.to_le_bytes());
        assert_eq!(Waveform::decode(&many), None);
    }

    #[test]
    fn cache_names_are_stable_and_change_with_the_file() {
        assert_eq!(fnv1a(b""), 0xcbf29ce484222325);
        assert_eq!(fnv1a(b"a"), 0xaf63dc4c8601ec8c);
        let p = Path::new("C:/m/a.wav");
        let a = cache_name(p, 10, 5);
        assert_eq!(a, cache_name(p, 10, 5));
        assert!(a.ends_with(".waveform") && a.len() == 16 + 9);
        assert_ne!(a, cache_name(p, 11, 5));
        assert_ne!(a, cache_name(p, 10, 6));
        assert_ne!(a, cache_name(Path::new("C:/m/b.wav"), 10, 5));
    }

    #[test]
    fn made_in_the_background_and_kept_on_disk() {
        let dir = std::env::temp_dir().join(format!("destinova-wf-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("a.wav");
        std::fs::write(&file, b"sound").unwrap();
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let c = calls.clone();
        let decode: Arc<Decoder> = Arc::new(move |p: &Path| {
            c.fetch_add(1, Ordering::SeqCst);
            if p.ends_with("a.wav") {
                let mut b = WaveformBuilder::new(48000.0, 1);
                b.append(&[0.25; 5000]);
                Ok(b.finish())
            } else {
                Err("no sound".into())
            }
        });
        let wait = |w: &Waveforms, p: &Path| {
            for _ in 0..500 {
                if w.take_news() { return; }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            panic!("never made {}", p.display());
        };
        let cache = dir.join("cache");
        let w = Waveforms::with_decoder(Some(cache.clone()), decode.clone());
        let range = TimeRange::new(Time::ZERO, Time::seconds(0.1));
        assert!(w.peaks(&file, range, 2).is_none());
        wait(&w, &file);
        assert_eq!(w.peaks(&file, range, 2).unwrap().1, vec![32.0 / 127.0; 2]);
        let none = dir.join("b.wav");
        assert!(w.waveform(&none).is_none());
        wait(&w, &none);
        assert!(w.waveform(&none).is_none());
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        drop(w);
        // A new cache reads the disk instead of the file.
        let w = Waveforms::with_decoder(Some(cache), decode);
        assert!(w.waveform(&file).is_none());
        wait(&w, &file);
        assert!(w.waveform(&file).is_some());
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
