//! The picture side of the engine: decoding threads for the preview (what each one does is decided in
//! scheduler.rs: read-ahead while playing, getting the next clip ready, dropping stale requests while scrubbing), one
//! low-priority thread for timeline thumbnails, and caches of recent pictures. Nothing here makes the caller wait.

use super::{card::CardShare, com, picture, video::VideoDecoder};
use crate::media::maths::{self, FrameCache};
use crate::media::scheduler::{self, Open, Previews, Shared, Stats, RETRY};
use crate::media::Frame;
use editor_core::Time;
use parking_lot::{Condvar, Mutex};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_MODE_BACKGROUND_BEGIN};

/// Memory for timeline thumbnails (a 160-wide one is about 60 kB).
const THUMB_BYTES: usize = 64 << 20;

/// Media Foundation for the preview's decoding threads (scheduler.rs decides what they do).
struct MediaFoundation {
    /// Set: decoders on the graphics chip leave their pictures there (`FrameServer::send_to_card`).
    card: Arc<Mutex<Option<Arc<CardShare>>>>,
}

impl Open for MediaFoundation {
    type Decoder = VideoDecoder;
    fn thread_start(&self) { com::ensure(); }
    fn video(&self, path: &Path, max_width: u32, gpu: bool) -> Option<VideoDecoder> {
        // DESTINOVA_DECODE=cpu: the processor decodes (to compare, and a way out of a bad graphics driver).
        let gpu = gpu && !std::env::var("DESTINOVA_DECODE").is_ok_and(|v| v == "cpu");
        let card = self.card.lock().clone();
        if let (true, Some(share)) = (gpu, card) {
            // Files the chip can't hand over as NV12 decode into memory as before.
            if let Ok(d) = VideoDecoder::open_for_card(path, max_width, share) { return Some(d); }
        }
        VideoDecoder::open_preview(path, max_width, gpu).ok()
    }
    fn picture(&self, path: &Path, max_width: u32) -> Option<Frame> { picture::decode(path, max_width).ok() }
}

pub struct FrameServer {
    previews: Previews<MediaFoundation>,
    thumbs: Arc<Thumbs>,
    card: Arc<Mutex<Option<Arc<CardShare>>>>,
}

impl FrameServer {
    pub fn new() -> FrameServer {
        let card: Arc<Mutex<Option<Arc<CardShare>>>> = Arc::default();
        let previews = Previews::new(MediaFoundation { card: card.clone() }, Stats::global());
        let thumbs = Arc::new(Thumbs {
            queue: Mutex::new(ThumbQueue::default()),
            wake: Condvar::new(),
            cache: Mutex::new(FrameCache::new(THUMB_BYTES)),
            quit: AtomicBool::new(false),
            shared: previews.shared.clone(),
        });
        let t = thumbs.clone();
        // If the thread can't start there are simply no thumbnails.
        let _ = std::thread::Builder::new().name("thumbnails".into()).spawn(move || t.run());
        let server = FrameServer { previews, thumbs, card };
        server.size_budget(false);
        server
    }

    /// Sizes the picture memory from the computer's free memory and, when pictures stay on the card, the card's.
    fn size_budget(&self, on_card: bool) {
        let card = if on_card { super::card::video_memory() } else { None };
        if let Some(free) = free_memory() { self.previews.shared.set_budget(scheduler::budget_for(free, card)); }
    }

    /// The memory preview pictures may take now, in bytes.
    pub fn budget(&self) -> usize { scheduler::budget() }

    pub fn frame(&self, path: &Path, t: Time, playing: bool, max_width: u32) -> Option<Arc<Frame>> {
        let found = self.previews.frame(path, t, playing, max_width);
        if playing || found.as_ref().is_some_and(|f| (f.time - t).0.abs() <= scheduler::SCRUB_CLOSE.0) { return found; }
        // Scrubbing far from anything decoded: a timeline thumbnail of the moment shows at once.
        let thumbnail = self.thumbs.cache.lock().nearest(path, t, 0);
        scheduler::scrub_stand_in(found, thumbnail, t)
    }

    pub fn prefetch(&self, path: &Path, t: Time, max_width: u32) { self.previews.prefetch(path, t, max_width) }

    pub fn cached(&self, path: &Path, t: Time, max_width: u32) -> Option<Arc<Frame>> { self.previews.cached(path, t, max_width) }

    /// As `send_to_card` with a device, with why not when the pictures can't stay on it.
    pub fn send_to_card_or_why(&self, device: &wgpu::Device) -> Result<(), String> {
        com::ensure();
        let share = CardShare::try_new(device).map(Arc::new)?;
        *self.card.lock() = Some(share);
        self.size_budget(true);
        Ok(())
    }

    pub fn send_to_card(&self, device: Option<&wgpu::Device>) -> bool {
        com::ensure();
        let share = device.and_then(CardShare::new).map(Arc::new);
        let on = share.is_some();
        *self.card.lock() = share;
        self.size_budget(on);
        on || device.is_none()
    }

    pub fn thumbnail(&self, path: &Path, t: Time, width: u32) -> Option<Arc<Frame>> { self.thumbs.get(path, t, width) }

    pub fn warm(&self, path: &Path, length: Time) {
        if maths::is_picture_path(path) { return; }
        for t in scheduler::warm_times(length) { self.thumbs.ask_later(path, t, scheduler::WARM_WIDTH); }
    }

    pub fn take_news(&self) -> bool { self.previews.shared.take_news() }

    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { self.previews.shared.set_waker(waker) }
}

impl Drop for FrameServer {
    fn drop(&mut self) {
        // The preview's threads end when `previews` goes; the thumbnail thread when told.
        self.thumbs.quit.store(true, Ordering::Release);
        self.thumbs.wake.notify_all();
    }
}

impl scheduler::Sample for super::video::Decoded {
    fn time(&self) -> Time { self.time }
    fn duration(&self) -> Time { self.duration }
}

impl scheduler::Decode for VideoDecoder {
    type Sample = super::video::Decoded;
    fn max_width(&self) -> u32 { self.max_width }
    fn frame_len(&self) -> Time { self.frame_len }
    fn frame_bytes(&self) -> usize { VideoDecoder::frame_bytes(self) }
    fn position(&self) -> Option<Time> { self.position }
    fn seek(&mut self, t: Time) -> Result<(), ()> { VideoDecoder::seek(self, t).map_err(|_| ()) }
    fn read(&mut self) -> Result<Option<Self::Sample>, ()> { VideoDecoder::read(self).map_err(|_| ()) }
    fn picture(&self, s: &Self::Sample) -> Result<Frame, ()> { VideoDecoder::picture(self, s).map_err(|_| ()) }
    fn hardware(&self) -> bool { self.hardware }
}

// ---------------------------------------------------------------------------------------------------------------
// Thumbnails
// ---------------------------------------------------------------------------------------------------------------

type ThumbKey = (PathBuf, u32, i64);

#[derive(Default)]
struct ThumbQueue {
    /// Newest last: the latest asked are most likely on screen.
    items: Vec<ThumbKey>,
    waiting: HashSet<ThumbKey>,
    failed: HashMap<PathBuf, Instant>,
}

/// Most thumbnails waiting; older requests are dropped (they have scrolled away).
const MAX_WAITING: usize = 256;
/// Decoders kept open by the thumbnail thread.
const THUMB_DECODERS: usize = 3;

struct Thumbs {
    queue: Mutex<ThumbQueue>,
    wake: Condvar,
    cache: Mutex<FrameCache>,
    quit: AtomicBool,
    shared: Arc<Shared>,
}

impl Thumbs {
    /// Asks for a thumbnail behind everything asked for already (thumbnails asked for later are made first).
    fn ask_later(&self, path: &Path, t: Time, width: u32) {
        let width = maths::width_step(width.clamp(16, 1024));
        let t = t.max(Time::ZERO);
        if self.cache.lock().exact(path, t, width).is_some() { return; }
        let key = (path.to_path_buf(), width, t.0);
        let mut q = self.queue.lock();
        if q.waiting.len() >= MAX_WAITING || !q.waiting.insert(key.clone()) { return; }
        q.items.insert(0, key);
        self.wake.notify_one();
    }

    fn get(&self, path: &Path, t: Time, width: u32) -> Option<Arc<Frame>> {
        let width = maths::width_step(width.clamp(16, 1024));
        let t = if maths::is_picture_path(path) { Time::ZERO } else { t.max(Time::ZERO) };
        {
            let mut cache = self.cache.lock();
            if let Some(f) = cache.exact(path, t, width) { return Some(f); }
        }
        let key = (path.to_path_buf(), width, t.0);
        {
            let mut q = self.queue.lock();
            if q.failed.get(path).is_some_and(|at| at.elapsed() < RETRY) { return None; }
            if q.waiting.insert(key.clone()) {
                q.items.push(key);
                if q.items.len() > MAX_WAITING {
                    let old = q.items.remove(0);
                    q.waiting.remove(&old);
                }
                self.wake.notify_one();
            }
        }
        // Meanwhile, the closest thumbnail of this file stands in.
        self.cache.lock().nearest(path, t, width)
    }

    fn run(&self) {
        com::ensure();
        // SAFETY: lowers this thread's CPU and disk priority so thumbnails never slow playback.
        let _ = unsafe { SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_BEGIN) };
        let mut decoders: Vec<(PathBuf, VideoDecoder)> = Vec::new();
        loop {
            let key = {
                let mut q = self.queue.lock();
                loop {
                    if self.quit.load(Ordering::Acquire) { return; }
                    if let Some(k) = q.items.pop() {
                        q.waiting.remove(&k);
                        break k;
                    }
                    self.wake.wait_for(&mut q, Duration::from_secs(1));
                }
            };
            let (path, width, t) = (&key.0, key.1, Time(key.2));
            if self.cache.lock().exact(path, t, width).is_some() { continue; }
            match self.make(&mut decoders, path, width, t) {
                Some(mut f) => {
                    f.time = t;
                    self.cache.lock().insert(path, width, Arc::new(f), Time(1));
                    self.shared.tell();
                }
                None => {
                    self.queue.lock().failed.insert(path.clone(), Instant::now());
                }
            }
        }
    }

    fn make(&self, decoders: &mut Vec<(PathBuf, VideoDecoder)>, path: &Path, width: u32, t: Time) -> Option<Frame> {
        if maths::is_picture_path(path) { return picture::decode(path, width).ok(); }
        let i = match decoders.iter().position(|(p, d)| p == path && d.max_width == width) {
            Some(i) => i,
            None => {
                let d = VideoDecoder::open(path, width, true).or_else(|_| VideoDecoder::open(path, width, false)).ok()?;
                if decoders.len() >= THUMB_DECODERS { decoders.remove(0); }
                decoders.push((path.to_path_buf(), d));
                decoders.len() - 1
            }
        };
        // Most recently used last.
        let entry = decoders.remove(i);
        decoders.push(entry);
        let dec = &mut decoders.last_mut()?.1;
        let result = (|| {
            dec.seek(t).ok()?;
            let mut last = None;
            // A thumbnail needn't be exact: stop decoding on after a while and take what there is.
            for _ in 0..30 {
                match dec.read().ok()? {
                    Some(s) if s.covers(t) => return dec.picture(&s).ok(),
                    Some(s) => last = Some(s),
                    None => break,
                }
            }
            last.and_then(|s| dec.picture(&s).ok())
        })();
        if result.is_none() { decoders.pop(); }
        result
    }
}

/// The computer's free memory, in bytes.
fn free_memory() -> Option<u64> {
    use windows::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut m = MEMORYSTATUSEX { dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32, ..Default::default() };
    // SAFETY: a sized struct for Windows to fill.
    unsafe { GlobalMemoryStatusEx(&mut m) }.ok()?;
    Some(m.ullAvailPhys)
}
