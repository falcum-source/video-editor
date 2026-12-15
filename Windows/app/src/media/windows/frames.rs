//! The picture side of the engine: a decoding thread per open file for the preview, one low-priority thread for
//! timeline thumbnails, and caches of recent pictures. Nothing here makes the caller wait.

use super::{com, picture, video::VideoDecoder};
use crate::media::maths::{self, FrameCache};
use crate::media::Frame;
use crossbeam_channel::{Receiver, Sender, TryRecvError};
use editor_core::Time;
use parking_lot::{Condvar, Mutex};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_MODE_BACKGROUND_BEGIN};

/// Memory for preview pictures. A 1920-wide picture is 8 MB, so this is a few dozen of them.
const CACHE_BYTES: usize = 300 << 20;
/// Memory for timeline thumbnails (a 160-wide one is about 60 kB).
const THUMB_BYTES: usize = 64 << 20;
/// At most this many files have a decoder open at once; the least recently used is closed first.
const MAX_OPEN: usize = 12;
/// A file not asked about for this long has its decoder closed.
const IDLE: Duration = Duration::from_secs(20);
/// While playing, pictures are decoded this far ahead of the one being shown…
const AHEAD: Time = Time(Time::PER_SECOND / 2);
/// …using at most this much memory.
const AHEAD_BYTES: usize = 96 << 20;
/// Asked times this far past what's decoded are reached by decoding on rather than seeking (seeking lands on a
/// key frame and decodes on from there anyway).
const SCRUB_REACH: Time = Time(Time::PER_SECOND * 3 / 2);
const PLAY_REACH: Time = Time(Time::PER_SECOND * 3);
/// After a file fails to decode, wait this long before trying it again.
const RETRY: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, PartialEq)]
struct Request {
    t: Time,
    playing: bool,
    max_width: u32,
}

struct Shared {
    cache: Mutex<FrameCache>,
    news: AtomicBool,
    waker: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl Shared {
    /// Something new was decoded: flag it and wake the app.
    fn tell(&self) {
        self.news.store(true, Ordering::Release);
        let waker = self.waker.lock().clone();
        if let Some(w) = waker { w(); }
    }
}

struct FileWorker {
    tx: Sender<Request>,
    last: Option<Request>,
    used: Instant,
}

pub struct FrameServer {
    shared: Arc<Shared>,
    files: Mutex<HashMap<PathBuf, FileWorker>>,
    thumbs: Arc<Thumbs>,
}

impl FrameServer {
    pub fn new() -> FrameServer {
        let shared = Arc::new(Shared {
            cache: Mutex::new(FrameCache::new(CACHE_BYTES)),
            news: AtomicBool::new(false),
            waker: Mutex::new(None),
        });
        let thumbs = Arc::new(Thumbs {
            queue: Mutex::new(ThumbQueue::default()),
            wake: Condvar::new(),
            cache: Mutex::new(FrameCache::new(THUMB_BYTES)),
            quit: AtomicBool::new(false),
            shared: shared.clone(),
        });
        let t = thumbs.clone();
        // If the thread can't start there are simply no thumbnails.
        let _ = std::thread::Builder::new().name("thumbnails".into()).spawn(move || t.run());
        FrameServer { shared, files: Mutex::new(HashMap::new()), thumbs }
    }

    pub fn frame(&self, path: &Path, t: Time, playing: bool, max_width: u32) -> Option<Arc<Frame>> {
        let max_width = maths::width_step(max_width.clamp(16, 8192));
        let t = if maths::is_picture_path(path) { Time::ZERO } else { t.max(Time::ZERO) };
        let (found, exact) = {
            let mut cache = self.shared.cache.lock();
            match cache.exact(path, t, max_width) {
                Some(f) => (Some(f), true),
                None => (cache.nearest(path, t, max_width), false),
            }
        };
        // Nothing to do when the picture is there and nothing needs reading ahead.
        if !exact || playing { self.ask(path, Request { t, playing, max_width }); }
        found
    }

    fn ask(&self, path: &Path, req: Request) {
        let now = Instant::now();
        let mut files = self.files.lock();
        // Close decoders that haven't been asked for in a while (dropping the sender ends the thread).
        files.retain(|p, w| p == path || now.duration_since(w.used) < IDLE);
        if !files.contains_key(path) {
            if files.len() >= MAX_OPEN {
                if let Some(oldest) = files.iter().min_by_key(|(_, w)| w.used).map(|(p, _)| p.clone()) {
                    files.remove(&oldest);
                }
            }
            let (tx, rx) = crossbeam_channel::unbounded();
            let (p, shared) = (path.to_path_buf(), self.shared.clone());
            let spawned = std::thread::Builder::new()
                .name("decoder".into())
                .spawn(move || FileDecoder::new(p, shared).run(rx));
            if spawned.is_err() { return; }
            files.insert(path.to_path_buf(), FileWorker { tx, last: None, used: now });
        }
        let Some(w) = files.get_mut(path) else { return };
        w.used = now;
        if w.last != Some(req) {
            if w.tx.send(req).is_err() {
                files.remove(path);
                return;
            }
            w.last = Some(req);
        }
    }

    pub fn thumbnail(&self, path: &Path, t: Time, width: u32) -> Option<Arc<Frame>> { self.thumbs.get(path, t, width) }

    pub fn take_news(&self) -> bool { self.shared.news.swap(false, Ordering::AcqRel) }

    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { *self.shared.waker.lock() = Some(Arc::from(waker)); }
}

impl Drop for FrameServer {
    fn drop(&mut self) {
        // Decoder threads end when their senders go; the thumbnail thread when told.
        self.files.lock().clear();
        self.thumbs.quit.store(true, Ordering::Release);
        self.thumbs.wake.notify_all();
    }
}

/// What came of serving a request.
enum Step {
    Done,
    /// A newer request arrived that the current decoding can't serve on the way.
    Newer(Request),
    /// The server went away.
    Closed,
}

/// The newest of the waiting requests (only the latest asked time matters), or None.
fn newest(rx: &Receiver<Request>) -> Result<Option<Request>, ()> {
    let mut latest = None;
    loop {
        match rx.try_recv() {
            Ok(r) => latest = Some(r),
            Err(TryRecvError::Empty) => return Ok(latest),
            Err(TryRecvError::Disconnected) => return if latest.is_some() { Ok(latest) } else { Err(()) },
        }
    }
}

/// One file's decoding thread.
struct FileDecoder {
    path: PathBuf,
    shared: Arc<Shared>,
    picture: bool,
    decoder: Option<VideoDecoder>,
    gpu: bool,
    failed_at: Option<(Instant, u32)>,
}

impl FileDecoder {
    fn new(path: PathBuf, shared: Arc<Shared>) -> FileDecoder {
        let picture = maths::is_picture_path(&path);
        FileDecoder { path, shared, picture, decoder: None, gpu: true, failed_at: None }
    }

    fn run(mut self, rx: Receiver<Request>) {
        com::ensure();
        let mut next: Option<Request> = None;
        loop {
            let req = match next.take() {
                Some(r) => r,
                None => match rx.recv() {
                    Ok(r) => r,
                    Err(_) => return,
                },
            };
            let req = match newest(&rx) {
                Ok(n) => n.unwrap_or(req),
                Err(()) => return,
            };
            match self.serve(req, &rx) {
                Step::Done => {}
                Step::Newer(r) => next = Some(r),
                Step::Closed => return,
            }
        }
    }

    fn cached(&self, t: Time, max_width: u32) -> bool { self.shared.cache.lock().exact(&self.path, t, max_width).is_some() }

    fn publish(&self, frame: Frame, duration: Time, max_width: u32) {
        self.shared.cache.lock().insert(&self.path, max_width, Arc::new(frame), duration);
        self.shared.tell();
    }

    fn serve(&mut self, req: Request, rx: &Receiver<Request>) -> Step {
        if let Some((at, w)) = self.failed_at {
            if w == req.max_width && at.elapsed() < RETRY { return Step::Done; }
        }
        if self.picture {
            if !self.cached(Time::ZERO, req.max_width) {
                match picture::decode(&self.path, req.max_width) {
                    // A still picture shows for ever.
                    Ok(f) => self.publish(f, Time(i64::MAX / 4), req.max_width),
                    Err(_) => self.failed_at = Some((Instant::now(), req.max_width)),
                }
            }
            return Step::Done;
        }
        if !req.playing && self.cached(req.t, req.max_width) { return Step::Done; }
        if self.decoder.as_ref().is_none_or(|d| d.max_width != req.max_width) {
            self.decoder = None;
            let opened = if self.gpu { VideoDecoder::open(&self.path, req.max_width, true).ok() } else { None };
            self.decoder = opened.or_else(|| {
                self.gpu = false;
                VideoDecoder::open(&self.path, req.max_width, false).ok()
            });
            if self.decoder.is_none() {
                self.failed_at = Some((Instant::now(), req.max_width));
                return Step::Done;
            }
        }
        self.failed_at = None;
        self.decode(req, rx)
    }

    /// Decodes on (seeking first when that's quicker) until the picture at the asked time is there, and while
    /// playing, a little further.
    fn decode(&mut self, mut req: Request, rx: &Receiver<Request>) -> Step {
        let Some(dec) = self.decoder.as_mut() else { return Step::Done };
        let path = self.path.as_path();
        let shared = &self.shared;
        let max_ahead = (AHEAD_BYTES / dec.frame_bytes().max(1)).clamp(3, 16);
        // While playing: is the picture at the asked time there, and enough after it?
        let ahead_enough = |req: &Request, decoded_to: Time| {
            let mut cache = shared.cache.lock();
            cache.exact(path, req.t, req.max_width).is_some()
                && (decoded_to >= req.t + AHEAD || cache.count_from(path, req.t, req.max_width) >= max_ahead)
        };
        let reach = if req.playing { PLAY_REACH } else { SCRUB_REACH };
        let p = dec.position.unwrap_or(Time::ZERO);
        let needs_seek = if req.playing {
            // Pictures already shown are no longer needed.
            shared.cache.lock().drop_before(path, req.t - AHEAD);
            if ahead_enough(&req, p) { return Step::Done; }
            let cached = shared.cache.lock().exact(path, req.t, req.max_width).is_some();
            // Carry on reading ahead from where the decoder is, unless it's far from the asked time.
            if cached { p + reach < req.t } else { req.t + dec.frame_len < p || req.t > p + reach }
        } else {
            req.t + dec.frame_len < p || req.t > p + reach
        };
        let mut seek_tries = 0u32;
        let mut just_sought = false;
        if needs_seek {
            if dec.seek(req.t).is_err() { return self.lost(req); }
            just_sought = true;
        }
        let mut last: Option<super::video::Decoded> = None;
        loop {
            // Follow the newest request if decoding on reaches it; otherwise start again from it.
            match newest(rx) {
                Err(()) => return Step::Closed,
                Ok(Some(n)) => {
                    let p = dec.position.unwrap_or(req.t);
                    let behind = if n.playing { n.t < req.t } else { n.t + dec.frame_len < p };
                    if n.max_width != req.max_width || n.playing != req.playing || behind || n.t > p + reach {
                        return Step::Newer(n);
                    }
                    req = n;
                }
                Ok(None) => {}
            }
            let sample = match dec.read() {
                Ok(Some(s)) => s,
                Ok(None) => {
                    // Asked past the last picture: show the last one there is.
                    if let Some(s) = last.take() {
                        if let Ok(f) = dec.picture(&s) {
                            let d = (req.t - s.time).max(s.duration) + dec.frame_len;
                            self.publish(f, d, req.max_width);
                        }
                    }
                    return Step::Done;
                }
                Err(_) => return self.lost(req),
            };
            // Some files seek to the key frame after the asked time: go back further and try again.
            if just_sought && sample.time > req.t + dec.frame_len && req.t > Time::ZERO && seek_tries < 3 {
                let back = [1.0, 4.0, 15.0][seek_tries as usize];
                seek_tries += 1;
                if dec.seek(req.t - Time::seconds(back)).is_err() { return self.lost(req); }
                continue;
            }
            just_sought = false;
            // Pictures before the asked time are passed over without being copied out (the expensive part).
            if !sample.covers(req.t) {
                last = Some(sample);
                continue;
            }
            let have = shared.cache.lock().exact(path, sample.time, req.max_width).is_some();
            if !have {
                match dec.picture(&sample) {
                    Ok(f) => {
                        shared.cache.lock().insert(path, req.max_width, Arc::new(f), sample.duration);
                        shared.tell();
                    }
                    Err(_) => return self.lost(req),
                }
            }
            if !req.playing || ahead_enough(&req, sample.time + sample.duration) { return Step::Done; }
            last = Some(sample);
        }
    }

    /// The decoder stopped working (a graphics driver reset, a file that went away): close it and try once more
    /// without the graphics chip.
    fn lost(&mut self, req: Request) -> Step {
        self.decoder = None;
        if self.gpu {
            self.gpu = false;
            Step::Newer(req)
        } else {
            self.failed_at = Some((Instant::now(), req.max_width));
            Step::Done
        }
    }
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
