//! How the preview's pictures get decoded: which decoding thread serves a request, when to seek and when to decode
//! on, how far to read ahead while playing, which requests are stale, and the numbers for the playback readout.
//!
//! The decoder itself sits behind `Decode` / `Open`, so this is built and tested on every machine with a pretend
//! decoder; on Windows, frames.rs plugs in Media Foundation.
//!
//! Each file can have a few decoding threads ("lanes"), each with its own decoder at its own place in the file:
//! the one following the playhead, and one getting the next clip ready before the playhead reaches it (often the same
//! file, cut up). A request goes to the lane that reaches it by decoding on; otherwise to a lane that isn't busy
//! playing.

use crate::media::maths::{self, FrameCache};
use crate::media::{Frame, MediaStats};
use crossbeam_channel::{Receiver, Sender, TryRecvError};
use editor_core::Time;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

/// Memory for preview pictures when nothing better is known (`set_budget` sets it from the computer's free memory).
/// A 1920-wide picture is 8 MB, so this is a few dozen of them: reading ahead while playing (`ahead_bytes`) and the
/// stretch just played or scrubbed over. Pictures on the graphics card (`FrameServer::send_to_card`) count at their
/// NV12 size.
pub const CACHE_BYTES: usize = 224 << 20;

/// The memory preview pictures may take now (the cache's limit).
static BUDGET: AtomicUsize = AtomicUsize::new(CACHE_BYTES);

pub fn budget() -> usize { BUDGET.load(Ordering::Relaxed) }

/// How much of it reading ahead while playing (or back, playing backwards) may fill: a little over half, so the
/// pictures just shown stay for scrubbing back over them.
fn ahead_bytes() -> usize { budget() * 4 / 7 }

/// The picture memory for a computer with `free_ram` bytes of free memory and, when pictures stay on the graphics
/// card, its memory (this app's use, and the budget Windows gives it): an eighth of the free memory, a third of
/// what is left of the card's budget, at least `CACHE_BYTES` and at most 1.5 GB (more doesn't play smoother).
pub fn budget_for(free_ram: u64, card: Option<(u64, u64)>) -> usize {
    const MOST: u64 = 1536 << 20;
    let least = CACHE_BYTES as u64;
    let mut b = (free_ram / 8).clamp(least, MOST);
    if let Some((used, budget)) = card { b = b.min((budget.saturating_sub(used) / 3).clamp(least, MOST)); }
    b as usize
}
/// At most this many decoding threads (over all files) at once; the least recently used is closed first.
const MAX_OPEN: usize = 12;
/// At most this many decoding threads for one file.
const LANES: usize = 3;
/// A thread not asked anything for this long is closed.
const IDLE: Duration = Duration::from_secs(20);
/// While playing, pictures are decoded this far ahead of the one being shown…
const AHEAD: Time = Time(Time::PER_SECOND * 3 / 4);
/// Asked times this far past where the decoder is are reached by decoding on rather than seeking (seeking lands on
/// a key frame and decodes on from there anyway).
const SCRUB_REACH: Time = Time(Time::PER_SECOND * 3 / 2);
const PLAY_REACH: Time = Time(Time::PER_SECOND * 3);
/// A lane still counts as near a time this far before its last request (the picture there is usually cached).
const NEAR_BEHIND: Time = Time(Time::PER_SECOND / 10);
/// A lane asked for a playing picture this recently is following the playhead and isn't given other work.
const BUSY: Duration = Duration::from_millis(150);
/// A lane following the playhead takes another playing request only this far from its last one: further off is
/// another layer of the same file (stacked clips at different moments), which gets a lane of its own rather than
/// pulling this one back and forth.
const BUSY_REACH: Time = Time(Time::PER_SECOND / 4);
/// After a file fails to decode, wait this long before trying it again.
pub const RETRY: Duration = Duration::from_secs(5);
/// A request still being made this long after it was sent is sent again.
const RESEND: Duration = Duration::from_secs(1);

/// Whether `req` goes to a lane whose last request was `last`: a new one does; the same one is sent once, but again
/// after `RESEND`, as a decode that failed (the file is then left alone for `RETRY`) or a request lost on the way
/// would otherwise leave that picture never asked for again.
fn should_send(last: Option<Request>, req: &Request) -> bool {
    last != Some(*req) || last.is_some_and(|l| req.asked.saturating_duration_since(l.asked) > RESEND)
}
/// When scrubbing lands more than this many frames after a key frame, the key frame is shown meanwhile.
const STAND_IN_AFTER: u32 = 2;

/// A preview picture this close to the asked time is shown as it is while scrubbing; one further away gives way
/// to a nearer timeline thumbnail until the decoder gets there.
pub const SCRUB_CLOSE: Time = Time(Time::PER_SECOND / 2);
/// After a scrub, while nothing else is asked, this many frames each side of the picture shown are decoded too,
/// so scrubbing back and forth over them shows them at once (`fill_around`).
const AROUND: i64 = 8;

/// While scrubbing (paused): what to show for `t` until its own picture is decoded. The preview's nearest picture
/// when it is close; otherwise whichever of it and the file's nearest timeline thumbnail is nearer in time (a small
/// picture of the right moment at once beats a sharp one of the wrong moment).
pub fn scrub_stand_in(found: Option<Arc<Frame>>, thumbnail: Option<Arc<Frame>>, t: Time) -> Option<Arc<Frame>> {
    let gap = |f: &Frame| (f.time - t).0.abs();
    if found.as_deref().is_some_and(|f| gap(f) <= SCRUB_CLOSE.0) { return found; }
    match (found, thumbnail) {
        (Some(f), Some(th)) => Some(if gap(&th) < gap(&f) { th } else { f }),
        (f, th) => f.or(th),
    }
}

/// Small pictures made through a file when it first shows (`FrameServer::warm`): this far apart at most…
const WARM_STEP: Time = Time(Time::PER_SECOND / 2);
/// …and at most this many per file (a long file gets them further apart).
const WARM_MOST: i64 = 120;
/// Their width: small enough to make quickly, big enough to stand in on the preview for a moment.
pub const WARM_WIDTH: u32 = 320;

/// Where in a file of `length` the warming pictures are: evenly spaced from the start, `WARM_STEP` apart or
/// further, at most `WARM_MOST`, in the order to make them (start, end, then filling in halves, so a part made
/// early is spread over the whole file).
pub fn warm_times(length: Time) -> Vec<Time> {
    if length <= Time::ZERO { return vec![Time::ZERO]; }
    let step = Time(WARM_STEP.0.max(length.0 / WARM_MOST));
    let n = (length.0 / step.0).clamp(0, WARM_MOST - 1) + 1;
    let at = |i: i64| Time(step.0 * i);
    // Coarse to fine: every 2^k-th first.
    let mut order: Vec<i64> = vec![];
    let mut stride = 1i64;
    while stride * 2 < n { stride *= 2; }
    let mut seen = vec![false; n as usize];
    loop {
        for i in (0..n).step_by(stride as usize) {
            if !seen[i as usize] { seen[i as usize] = true; order.push(i); }
        }
        if stride == 1 { break; }
        stride /= 2;
    }
    order.into_iter().map(at).collect()
}

/// What the screen asked of a file.
#[derive(Clone, Copy, Debug)]
pub struct Request {
    pub t: Time,
    pub playing: bool,
    pub max_width: u32,
    /// Getting a clip ready before the playhead reaches it: never takes a lane from playback.
    pub prefetch: bool,
    /// When it was asked: playback's speed is measured from these, not from when the decoder got to them.
    pub asked: Instant,
}

/// The same picture asked for again is the same request, whenever it was asked: a lane is sent it only once.
impl PartialEq for Request {
    fn eq(&self, o: &Self) -> bool {
        (self.t, self.playing, self.max_width, self.prefetch) == (o.t, o.playing, o.max_width, o.prefetch)
    }
}

/// A decoded picture not yet copied out of the decoder (most aren't: skipping them is what makes seeking quick).
pub trait Sample {
    fn time(&self) -> Time;
    fn duration(&self) -> Time;
    /// True when this is the picture showing at `t`, or a later one.
    fn covers(&self, t: Time) -> bool { t < self.time() + self.duration() }
}

/// One open video file.
pub trait Decode {
    type Sample: Sample;
    fn max_width(&self) -> u32;
    fn frame_len(&self) -> Time;
    /// Bytes of one picture as handed out.
    fn frame_bytes(&self) -> usize;
    /// Where the next sample starts (about).
    fn position(&self) -> Option<Time>;
    /// To the key frame at or before `t`.
    fn seek(&mut self, t: Time) -> Result<(), ()>;
    /// The next picture, None at the end of the file.
    fn read(&mut self) -> Result<Option<Self::Sample>, ()>;
    fn picture(&self, s: &Self::Sample) -> Result<Frame, ()>;
    /// Decoding on the graphics chip.
    fn hardware(&self) -> bool;
}

/// Opens files; shared by every decoding thread.
pub trait Open: Send + Sync + 'static {
    type Decoder: Decode;
    /// Run first on each new decoding thread.
    fn thread_start(&self) {}
    /// With `gpu`, decoding runs on the graphics chip, or the call fails.
    fn video(&self, path: &Path, max_width: u32, gpu: bool) -> Option<Self::Decoder>;
    fn picture(&self, path: &Path, max_width: u32) -> Option<Frame>;
}

// ---------------------------------------------------------------------------------------------------------------
// Numbers for the readout
// ---------------------------------------------------------------------------------------------------------------

/// Where the time of the last scrub went, in ms from when the decoding thread took it up: the jump to the key
/// frame (`seek_ms`), the first picture out of the decoder, the stand-in shown (0: none was), the asked picture
/// ready; and how many pictures were decoded for it.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ScrubTiming {
    pub seek_ms: f32,
    pub first_sample_ms: f32,
    pub stand_in_ms: f32,
    pub exact_ms: f32,
    pub samples: u32,
}

/// Counters the decoding threads add to; `snapshot` turns them into rates.
pub struct Stats {
    scrub: Mutex<Option<ScrubTiming>>,
    decoded: AtomicU64,
    ready: AtomicU64,
    dropped: AtomicU64,
    seeks: AtomicU64,
    hardware: AtomicUsize,
    software: AtomicUsize,
    buffered: AtomicUsize,
    /// Time spent decoding (`read`) and copying out or handing over (`picture`), and how many of each.
    read_ns: AtomicU64,
    reads: AtomicU64,
    picture_ns: AtomicU64,
    pictures: AtomicU64,
    rate: Mutex<Rate>,
}

struct Rate {
    at: Instant,
    decoded: u64,
    ready: u64,
    decode_fps: f64,
    ready_fps: f64,
    /// The time counters when the window began, and the milliseconds each took over it.
    read_ns: u64,
    reads: u64,
    picture_ns: u64,
    pictures: u64,
    read_ms: f64,
    picture_ms: f64,
}

impl Default for Stats {
    fn default() -> Stats { Stats::new() }
}

/// Rates are worked out over at least this long, so they don't jump about.
const RATE_WINDOW: Duration = Duration::from_millis(500);

impl Stats {
    pub fn new() -> Stats {
        Stats {
            scrub: Mutex::new(None),
            decoded: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
            seeks: AtomicU64::new(0),
            hardware: AtomicUsize::new(0),
            software: AtomicUsize::new(0),
            buffered: AtomicUsize::new(0),
            read_ns: AtomicU64::new(0),
            reads: AtomicU64::new(0),
            picture_ns: AtomicU64::new(0),
            pictures: AtomicU64::new(0),
            rate: Mutex::new(Rate { at: Instant::now(), decoded: 0, ready: 0, decode_fps: 0.0, ready_fps: 0.0, read_ns: 0, reads: 0,
                                    picture_ns: 0, pictures: 0, read_ms: 0.0, picture_ms: 0.0 }),
        }
    }

    /// The app's own (`media::stats`).
    pub fn global() -> Arc<Stats> {
        static GLOBAL: OnceLock<Arc<Stats>> = OnceLock::new();
        GLOBAL.get_or_init(|| Arc::new(Stats::new())).clone()
    }

    /// Times a decode (`read`) for the readout.
    fn read<T>(&self, f: impl FnOnce() -> T) -> T { Self::timed(&self.read_ns, &self.reads, f) }

    /// Times copying a picture out or handing it over (`picture`) for the readout.
    fn picture<T>(&self, f: impl FnOnce() -> T) -> T { Self::timed(&self.picture_ns, &self.pictures, f) }

    fn timed<T>(ns: &AtomicU64, n: &AtomicU64, f: impl FnOnce() -> T) -> T {
        let started = Instant::now();
        let out = f();
        ns.fetch_add(started.elapsed().as_nanos() as u64, Ordering::Relaxed);
        n.fetch_add(1, Ordering::Relaxed);
        out
    }

    pub fn snapshot(&self) -> MediaStats {
        let decoded = self.decoded.load(Ordering::Relaxed);
        let ready = self.ready.load(Ordering::Relaxed);
        let (read_ns, reads) = (self.read_ns.load(Ordering::Relaxed), self.reads.load(Ordering::Relaxed));
        let (picture_ns, pictures) = (self.picture_ns.load(Ordering::Relaxed), self.pictures.load(Ordering::Relaxed));
        let mut r = self.rate.lock();
        let dt = r.at.elapsed();
        if dt >= RATE_WINDOW {
            let secs = dt.as_secs_f64();
            r.decode_fps = (decoded - r.decoded) as f64 / secs;
            r.ready_fps = (ready - r.ready) as f64 / secs;
            let each = |ns: u64, n: u64| if n > 0 { ns as f64 / n as f64 / 1e6 } else { 0.0 };
            r.read_ms = each(read_ns - r.read_ns, reads - r.reads);
            r.picture_ms = each(picture_ns - r.picture_ns, pictures - r.pictures);
            *r = Rate { at: Instant::now(), decoded, ready, read_ns, reads, picture_ns, pictures, ..*r };
        }
        MediaStats {
            decode_fps: r.decode_fps,
            ready_fps: r.ready_fps,
            frames_decoded: decoded,
            frames_dropped: self.dropped.load(Ordering::Relaxed),
            seeks: self.seeks.load(Ordering::Relaxed),
            buffered: self.buffered.load(Ordering::Relaxed),
            gpu_decoders: self.hardware.load(Ordering::Relaxed),
            cpu_decoders: self.software.load(Ordering::Relaxed),
            last_scrub: *self.scrub.lock(),
            read_ms: r.read_ms,
            picture_ms: r.picture_ms,
        }
    }
}

/// An open decoder, counted in the stats while it is open.
struct Counted<D: Decode> {
    d: D,
    hardware: bool,
    stats: Arc<Stats>,
}

impl<D: Decode> Counted<D> {
    fn new(d: D, stats: Arc<Stats>) -> Counted<D> {
        let hardware = d.hardware();
        let n = if hardware { &stats.hardware } else { &stats.software };
        n.fetch_add(1, Ordering::Relaxed);
        Counted { d, hardware, stats }
    }
}

impl<D: Decode> Drop for Counted<D> {
    fn drop(&mut self) {
        let n = if self.hardware { &self.stats.hardware } else { &self.stats.software };
        n.fetch_sub(1, Ordering::Relaxed);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The cache and waking the screen
// ---------------------------------------------------------------------------------------------------------------

pub struct Shared {
    pub cache: Mutex<FrameCache>,
    news: AtomicBool,
    waker: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    pub stats: Arc<Stats>,
}

impl Shared {
    pub fn new(stats: Arc<Stats>) -> Shared {
        Shared { cache: Mutex::new(FrameCache::new(budget())), news: AtomicBool::new(false), waker: Mutex::new(None), stats }
    }

    /// The picture memory from now on (`budget_for`): this cache's limit, what reading ahead may fill, and the
    /// card's pool of shared pictures.
    pub fn set_budget(&self, bytes: usize) {
        BUDGET.store(bytes, Ordering::Relaxed);
        self.cache.lock().set_budget(bytes);
    }

    /// Something new was decoded: flag it and wake the app.
    pub fn tell(&self) {
        self.news.store(true, Ordering::Release);
        let waker = self.waker.lock().clone();
        if let Some(w) = waker { w(); }
    }

    pub fn take_news(&self) -> bool { self.news.swap(false, Ordering::AcqRel) }

    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { *self.waker.lock() = Some(Arc::from(waker)); }
}

/// How many pictures in a row, from `t` on, are cached (stopping at `limit`).
fn ready_from(cache: &mut FrameCache, path: &Path, t: Time, size: u32, frame_len: Time, limit: usize) -> usize {
    let mut n = 0;
    let mut at = t;
    while n < limit {
        let Some(f) = cache.exact(path, at, size) else { break };
        n += 1;
        let next = f.time + frame_len;
        at = if next > at { next } else { at + frame_len };
    }
    n
}

/// How many pictures in a row are cached at `t`, `t + step`, `t + 2·step`… (`step` may be negative: playing
/// backwards), stopping at `limit` or before time zero.
fn ready_stride(cache: &mut FrameCache, path: &Path, t: Time, size: u32, step: Time, limit: usize) -> usize {
    let mut n = 0;
    while n < limit {
        let at = t + Time(step.0 * n as i64);
        if at < Time::ZERO || cache.exact(path, at, size).is_none() { break; }
        n += 1;
    }
    n
}

/// How playback is moving through a file: pictures per request (the preview asks once a frame), negative when
/// playing backwards; 1 when not playing or after a jump. Measured as media time per wall-clock time over a
/// short window, not from the gap between two requests: while the decoder is busy several requests arrive and
/// only the newest is handled, so at 1× the gaps it sees are often 3 or 4 frames.
#[derive(Clone, Copy, Debug)]
struct Motion {
    /// Where the window started: the request's time and when it came.
    anchor: Option<(Time, Instant)>,
    last: Option<Time>,
    stride: i64,
}

impl Default for Motion {
    fn default() -> Self { Motion { anchor: None, last: None, stride: 1 } }
}

/// Further than this between two playing requests (beyond what the fastest speed covers) is a jump.
const JUMP: Time = Time(Time::PER_SECOND * 2);
/// The fastest speed (pictures per frame) handled as a speed: 16×.
const MAX_STRIDE: i64 = 16;
/// How long playback is watched before its speed is taken.
const MOTION_WINDOW: Duration = Duration::from_millis(300);

impl Motion {
    /// Takes a request in: the stride to use for it (never 0).
    fn note(&mut self, req: &Request) -> i64 {
        let now = req.asked;
        if !req.playing {
            *self = Motion::default();
            return 1;
        }
        let Some((t0, w0)) = self.anchor else {
            self.anchor = Some((req.t, now));
            self.last = Some(req.t);
            return self.stride;
        };
        let wall = now.saturating_duration_since(w0).as_secs_f64();
        let d = req.t - t0;
        let reach = JUMP.0 as f64 + MAX_STRIDE as f64 * wall * Time::PER_SECOND as f64;
        let back = self.last.is_some_and(|l| req.t < l);
        let on = self.last.is_some_and(|l| req.t > l);
        if d.0.abs() as f64 > reach {
            // A jump: start measuring again from here.
            *self = Motion { anchor: Some((req.t, now)), last: Some(req.t), stride: 1 };
            return 1;
        }
        if (back && self.stride > 0) || (on && self.stride < 0) {
            // The direction changed: that shows at once; the speed is measured again.
            self.stride = if back { -1 } else { 1 };
            self.anchor = Some((req.t, now));
        } else if wall >= MOTION_WINDOW.as_secs_f64() {
            // Pictures per output frame, taking the file's frame rate as the output's. Only a speed close to a
            // whole one skips pictures; at any other every picture is kept (a stride that doesn't divide the
            // pictures asked for would pass over most of them).
            let speed = d.as_seconds() / wall;
            let a = speed.abs();
            let whole = if (a - a.round()).abs() < 0.2 { a.round() } else { 1.0 };
            let s = (whole as i64).clamp(1, MAX_STRIDE);
            self.stride = if speed < 0.0 { -s } else { s };
            self.anchor = Some((req.t, now));
        }
        self.last = Some(req.t);
        self.stride
    }
}

/// The clock playback speed is measured with; tests move it on a frame per request.
#[cfg(not(test))]
fn motion_now() -> Instant { Instant::now() }

#[cfg(test)]
thread_local! {
    static TEST_CLOCK: std::cell::Cell<Option<Instant>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn motion_now() -> Instant {
    TEST_CLOCK.with(|c| {
        let t = c.get().map_or_else(Instant::now, |t| t + Duration::from_nanos(1_000_000_000 / 30));
        c.set(Some(t));
        t
    })
}

// ---------------------------------------------------------------------------------------------------------------
// Choosing a lane
// ---------------------------------------------------------------------------------------------------------------

/// What the server knows of one decoding thread.
#[derive(Clone, Copy, Debug)]
pub struct LaneInfo {
    pub last: Option<Request>,
    pub used: Instant,
    /// When it was last asked for a picture while playing.
    pub played: Option<Instant>,
}

impl LaneInfo {
    fn busy(&self, now: Instant) -> bool { self.played.is_some_and(|p| now.duration_since(p) < BUSY) }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Pick {
    Lane(usize),
    New,
    /// Nothing to do (a prefetch that playback reaches anyway, or no lane to spare).
    Skip,
}

pub fn pick_lane(lanes: &[LaneInfo], req: &Request, now: Instant) -> Pick {
    let reach = if req.playing { PLAY_REACH } else { SCRUB_REACH };
    // How far a lane's decoder has to decode on to get there, if it reaches it that way.
    let distance = |l: &LaneInfo, reach: Time| {
        let last = l.last.filter(|last| last.max_width == req.max_width)?;
        let d = req.t - last.t;
        // Playing backwards (a reversed clip) steps back from the lane's last picture: still that lane's.
        let mut behind = if req.playing && last.playing { PLAY_REACH } else { NEAR_BEHIND };
        let mut reach = reach;
        if req.playing && l.busy(now) {
            // Busy playing: only the next pictures of what it is playing, forwards or backwards (fast).
            behind = BUSY_REACH;
            reach = reach.min(BUSY_REACH);
        }
        (d >= -behind && d <= reach).then_some(d.0.abs())
    };
    if req.prefetch && lanes.iter().any(|l| l.busy(now) && distance(l, PLAY_REACH).is_some()) {
        // Playback reads ahead into it anyway.
        return Pick::Skip;
    }
    let near = lanes
        .iter()
        .enumerate()
        .filter(|(_, l)| !(req.prefetch && l.busy(now)))
        .filter_map(|(i, l)| distance(l, reach).map(|d| (d, i)))
        .min();
    if let Some((_, i)) = near { return Pick::Lane(i); }
    let idle = lanes.iter().enumerate().filter(|(_, l)| !l.busy(now)).min_by_key(|(_, l)| l.used).map(|(i, _)| i);
    if let Some(i) = idle { return Pick::Lane(i); }
    if lanes.len() < LANES { return Pick::New; }
    if req.prefetch { return Pick::Skip; }
    // Every lane is playing and there's no room: the playhead jumped; take the one used longest ago.
    match lanes.iter().enumerate().min_by_key(|(_, l)| l.used) {
        Some((i, _)) => Pick::Lane(i),
        None => Pick::New,
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The server
// ---------------------------------------------------------------------------------------------------------------

struct Lane {
    tx: Sender<Request>,
    info: LaneInfo,
}

/// The preview's decoding threads and their shared cache.
pub struct Previews<O: Open> {
    pub shared: Arc<Shared>,
    opener: Arc<O>,
    files: Mutex<HashMap<PathBuf, Vec<Lane>>>,
}

impl<O: Open> Previews<O> {
    pub fn new(opener: O, stats: Arc<Stats>) -> Previews<O> {
        Previews { shared: Arc::new(Shared::new(stats)), opener: Arc::new(opener), files: Mutex::new(HashMap::new()) }
    }

    fn normalise(path: &Path, t: Time, max_width: u32) -> (Time, u32) {
        let max_width = maths::width_step(max_width.clamp(16, 8192));
        let t = if maths::is_picture_path(path) { Time::ZERO } else { t.max(Time::ZERO) };
        (t, max_width)
    }

    pub fn frame(&self, path: &Path, t: Time, playing: bool, max_width: u32) -> Option<Arc<Frame>> {
        let (t, max_width) = Self::normalise(path, t, max_width);
        let (found, exact) = {
            let mut cache = self.shared.cache.lock();
            match cache.exact(path, t, max_width) {
                Some(f) => (Some(f), true),
                None => (cache.nearest(path, t, max_width), false),
            }
        };
        // Nothing to do when the picture is there and nothing needs reading ahead.
        if !exact || playing { self.ask(path, Request { t, playing, max_width, prefetch: false, asked: motion_now() }); }
        found
    }

    /// The picture at `t` if it is decoded at this size already; asks for nothing.
    pub fn cached(&self, path: &Path, t: Time, max_width: u32) -> Option<Arc<Frame>> {
        let (t, max_width) = Self::normalise(path, t, max_width);
        self.shared.cache.lock().exact(path, t, max_width)
    }

    /// Gets the picture at `t` decoded before it is needed (the next clip while playing), on a thread of its own
    /// so playback isn't disturbed.
    pub fn prefetch(&self, path: &Path, t: Time, max_width: u32) {
        let (t, max_width) = Self::normalise(path, t, max_width);
        if self.shared.cache.lock().exact(path, t, max_width).is_some() { return; }
        self.ask(path, Request { t, playing: false, max_width, prefetch: true, asked: motion_now() });
    }

    fn ask(&self, path: &Path, req: Request) {
        let now = Instant::now();
        let mut files = self.files.lock();
        // Close threads that haven't been asked anything in a while (dropping the sender ends the thread).
        for lanes in files.values_mut() { lanes.retain(|l| now.duration_since(l.info.used) < IDLE); }
        files.retain(|_, lanes| !lanes.is_empty());
        let infos: Vec<LaneInfo> = files.get(path).map(|ls| ls.iter().map(|l| l.info).collect()).unwrap_or_default();
        let i = match pick_lane(&infos, &req, now) {
            Pick::Skip => return,
            Pick::Lane(i) => i,
            Pick::New => {
                if files.values().map(Vec::len).sum::<usize>() >= MAX_OPEN {
                    let oldest = files
                        .iter()
                        .flat_map(|(p, ls)| ls.iter().enumerate().map(move |(i, l)| (l.info.used, p, i)))
                        .min_by_key(|(used, _, _)| *used)
                        .map(|(_, p, i)| (p.clone(), i));
                    if let Some((p, i)) = oldest {
                        if let Some(ls) = files.get_mut(&p) { ls.remove(i); }
                    }
                }
                let (tx, rx) = crossbeam_channel::unbounded();
                let (p, shared, opener) = (path.to_path_buf(), self.shared.clone(), self.opener.clone());
                let spawned = std::thread::Builder::new()
                    .name("decoder".into())
                    .spawn(move || FileDecoder::new(p, shared, opener).run(rx));
                if spawned.is_err() { return; }
                let lanes = files.entry(path.to_path_buf()).or_default();
                lanes.push(Lane { tx, info: LaneInfo { last: None, used: now, played: None } });
                lanes.len() - 1
            }
        };
        let Some(lanes) = files.get_mut(path) else { return };
        let Some(lane) = lanes.get_mut(i) else { return };
        lane.info.used = now;
        if req.playing { lane.info.played = Some(now); }
        if should_send(lane.info.last, &req) {
            if lane.tx.send(req).is_err() {
                lanes.remove(i);
                return;
            }
            lane.info.last = Some(req);
        }
    }

    /// Decoding threads open now (for tests and the readout).
    #[cfg(test)]
    fn lanes(&self, path: &Path) -> usize { self.files.lock().get(path).map_or(0, Vec::len) }
}

impl<O: Open> Drop for Previews<O> {
    fn drop(&mut self) {
        // The threads end when their senders go.
        self.files.lock().clear();
    }
}

// ---------------------------------------------------------------------------------------------------------------
// One decoding thread
// ---------------------------------------------------------------------------------------------------------------

/// What came of serving a request.
enum Step {
    Done,
    /// A newer request arrived that the current decoding can't serve on the way.
    Newer(Request),
    /// The server went away.
    Closed,
}

/// The newest of the waiting requests (only the latest asked time matters), or None. Err when the server is gone.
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

/// Counts a playing request whose picture wasn't ready in time, once per picture.
fn note_late(late_until: &mut Time, shared: &Shared, path: &Path, req: &Request, frame_len: Time) {
    if !req.playing || req.t < *late_until { return; }
    if shared.cache.lock().exact(path, req.t, req.max_width).is_some() { return; }
    shared.stats.dropped.fetch_add(1, Ordering::Relaxed);
    *late_until = req.t + frame_len;
}

struct FileDecoder<O: Open> {
    path: PathBuf,
    shared: Arc<Shared>,
    opener: Arc<O>,
    picture: bool,
    decoder: Option<Counted<O::Decoder>>,
    gpu: bool,
    failed_at: Option<(Instant, u32)>,
    late_until: Time,
    motion: Motion,
    /// The last scrub, to fill around when the thread has nothing else to do.
    around: Option<Request>,
}

impl<O: Open> FileDecoder<O> {
    fn new(path: PathBuf, shared: Arc<Shared>, opener: Arc<O>) -> FileDecoder<O> {
        let picture = maths::is_picture_path(&path);
        FileDecoder { path, shared, opener, picture, decoder: None, gpu: true, failed_at: None, late_until: Time::ZERO, motion: Motion::default(), around: None }
    }

    fn run(mut self, rx: Receiver<Request>) {
        self.opener.thread_start();
        let mut next: Option<Request> = None;
        loop {
            let req = match next.take() {
                Some(r) => r,
                None => {
                    // Nothing asked: fill in around the last scrub, until something is.
                    if let Some(a) = self.around.take() {
                        match self.fill_around(a, &rx) {
                            Step::Done => {}
                            Step::Newer(r) => next = Some(r),
                            Step::Closed => return,
                        }
                        continue;
                    }
                    match rx.recv() {
                        Ok(r) => r,
                        Err(_) => return,
                    }
                }
            };
            let req = match newest(&rx) {
                Ok(n) => n.unwrap_or(req),
                Err(()) => return,
            };
            match self.serve(req, &rx) {
                Step::Done => self.around = (!req.playing && !req.prefetch).then_some(req),
                Step::Newer(r) => {
                    self.around = None;
                    next = Some(r);
                }
                Step::Closed => return,
            }
        }
    }

    fn cached(&self, t: Time, max_width: u32) -> bool { self.shared.cache.lock().exact(&self.path, t, max_width).is_some() }

    fn publish(&self, frame: Frame, duration: Time, max_width: u32) {
        self.shared.cache.lock().insert(&self.path, max_width, Arc::new(frame), duration);
        self.shared.stats.ready.fetch_add(1, Ordering::Relaxed);
        self.shared.tell();
    }

    fn serve(&mut self, req: Request, rx: &Receiver<Request>) -> Step {
        if let Some((at, w)) = self.failed_at {
            if w == req.max_width && at.elapsed() < RETRY { return Step::Done; }
        }
        if self.picture {
            if !self.cached(Time::ZERO, req.max_width) {
                match self.opener.picture(&self.path, req.max_width) {
                    // A still picture shows for ever.
                    Some(f) => self.publish(f, Time(i64::MAX / 4), req.max_width),
                    None => self.failed_at = Some((Instant::now(), req.max_width)),
                }
            }
            return Step::Done;
        }
        if !req.playing && self.cached(req.t, req.max_width) { return Step::Done; }
        if self.decoder.as_ref().is_none_or(|d| d.d.max_width() != req.max_width) {
            self.decoder = None;
            let opened = if self.gpu { self.opener.video(&self.path, req.max_width, true) } else { None };
            let opened = opened.or_else(|| {
                self.gpu = false;
                self.opener.video(&self.path, req.max_width, false)
            });
            match opened {
                Some(d) => self.decoder = Some(Counted::new(d, self.shared.stats.clone())),
                None => {
                    self.failed_at = Some((Instant::now(), req.max_width));
                    return Step::Done;
                }
            }
        }
        self.failed_at = None;
        self.decode(req, rx)
    }

    /// Decodes on (seeking first when that's quicker) until the picture at the asked time is there, and while
    /// playing, a little further.
    fn decode(&mut self, mut req: Request, rx: &Receiver<Request>) -> Step {
        let Some(frame_len) = self.decoder.as_ref().map(|d| d.d.frame_len().max(Time(1))) else { return Step::Done };
        // Played backwards (a reversed clip) or fast (a speed ramp): only every `stride`-th picture is shown.
        let stride = self.motion.note(&req);
        if req.playing && stride < 0 { return self.decode_backwards(req, rx, -stride); }
        let step = Time(frame_len.0 * stride.max(1));
        let Some(counted) = self.decoder.as_mut() else { return Step::Done };
        let dec = &mut counted.d;
        let path = self.path.as_path();
        let shared = &*self.shared;
        let stats = &shared.stats;
        let ahead_frames = ((AHEAD.0 / frame_len.0) as usize).max(2).min((ahead_bytes() / dec.frame_bytes().max(1)).max(3));
        let ready = |req: &Request| {
            let mut cache = shared.cache.lock();
            let n = if step == frame_len {
                ready_from(&mut cache, path, req.t, req.max_width, frame_len, ahead_frames)
            } else {
                ready_stride(&mut cache, path, req.t, req.max_width, step, ahead_frames)
            };
            if req.playing { stats.buffered.store(n, Ordering::Relaxed); }
            n
        };
        note_late(&mut self.late_until, shared, path, &req, frame_len);
        let reach = if req.playing { PLAY_REACH } else { SCRUB_REACH };
        let have = ready(&req);
        if req.playing && have >= ahead_frames { return Step::Done; }
        // The first picture that's missing: decode on to it unless the decoder is past it or far before it.
        let want = req.t + Time(step.0 * have as i64);
        let p = dec.position().unwrap_or(Time::ZERO);
        let begun = std::time::Instant::now();
        let mut seek_tries = 0u32;
        let mut just_sought = false;
        if want < p || want > p + reach {
            if dec.seek(want).is_err() { return self.lost(req); }
            stats.seeks.fetch_add(1, Ordering::Relaxed);
            just_sought = true;
        }
        let mut last: Option<<O::Decoder as Decode>::Sample> = None;
        let mut skipped = 0u32;
        // Where the time of a scrub goes (for the readout and the self-test).
        let scrub = !req.playing && !req.prefetch;
        let mut timing = ScrubTiming { seek_ms: begun.elapsed().as_secs_f32() * 1000.0, ..Default::default() };
        loop {
            // Follow the newest request if decoding on reaches it; otherwise start again from it.
            match newest(rx) {
                Err(()) => return Step::Closed,
                Ok(Some(n)) => {
                    let p = dec.position().unwrap_or(req.t);
                    let behind = if n.playing { n.t < req.t } else { n.t + frame_len < p };
                    if n.max_width != req.max_width || n.playing != req.playing || behind || n.t > p + reach {
                        return Step::Newer(n);
                    }
                    note_late(&mut self.late_until, shared, path, &n, frame_len);
                    req = n;
                }
                Ok(None) => {}
            }
            let sample = match shared.stats.read(|| dec.read()) {
                Ok(Some(s)) => s,
                Ok(None) => {
                    // Asked past the last picture: show the last one there is.
                    if let Some(s) = last.take() {
                        if let Ok(f) = shared.stats.picture(|| dec.picture(&s)) {
                            let d = (req.t - s.time()).max(s.duration()) + frame_len;
                            shared.cache.lock().insert(path, req.max_width, Arc::new(f), d);
                            stats.ready.fetch_add(1, Ordering::Relaxed);
                            shared.tell();
                        }
                    }
                    return Step::Done;
                }
                Err(()) => return self.lost(req),
            };
            stats.decoded.fetch_add(1, Ordering::Relaxed);
            timing.samples += 1;
            if timing.samples == 1 { timing.first_sample_ms = begun.elapsed().as_secs_f32() * 1000.0; }
            // Some files seek to the key frame after the asked time: go back further and try again.
            if just_sought && sample.time() > want + frame_len && want > Time::ZERO && seek_tries < 3 {
                let back = [1.0, 4.0, 15.0][seek_tries as usize];
                seek_tries += 1;
                if dec.seek(want - Time::seconds(back)).is_err() { return self.lost(req); }
                stats.seeks.fetch_add(1, Ordering::Relaxed);
                continue;
            }
            just_sought = false;
            // Pictures before the asked time are passed over without being copied out (the expensive part)…
            if !sample.covers(req.t) {
                skipped += 1;
                // …except that a long way from a key frame, the first one (the key frame just sought to) is shown
                // meanwhile, so scrubbing answers at once instead of after decoding up to the asked picture.
                let far = req.t - sample.time() > Time(frame_len.0 * STAND_IN_AFTER as i64);
                if skipped == 1 && far && scrub {
                    if let Ok(f) = shared.stats.picture(|| dec.picture(&sample)) {
                        shared.cache.lock().insert(path, req.max_width, Arc::new(f), sample.duration());
                        stats.ready.fetch_add(1, Ordering::Relaxed);
                        shared.tell();
                        timing.stand_in_ms = begun.elapsed().as_secs_f32() * 1000.0;
                    }
                }
                last = Some(sample);
                continue;
            }
            // Fast: only the pictures that will be shown are copied out (the others are decoded on the way).
            if req.playing && step > frame_len {
                let k = ((sample.time() - req.t).0.max(0) as u64).div_ceil(step.0 as u64) as i64;
                if !sample.covers(req.t + Time(step.0 * k)) { last = Some(sample); continue; }
            }
            let have = shared.cache.lock().exact(path, sample.time(), req.max_width).is_some();
            if !have {
                match shared.stats.picture(|| dec.picture(&sample)) {
                    Ok(f) => {
                        shared.cache.lock().insert(path, req.max_width, Arc::new(f), sample.duration());
                        stats.ready.fetch_add(1, Ordering::Relaxed);
                        shared.tell();
                    }
                    Err(()) => return self.lost(req),
                }
            }
            if scrub {
                timing.exact_ms = begun.elapsed().as_secs_f32() * 1000.0;
                *stats.scrub.lock() = Some(timing);
            }
            if !req.playing || ready(&req) >= ahead_frames { return Step::Done; }
            last = Some(sample);
        }
    }

    /// Playing backwards, `stride` pictures a frame: the pictures before the playhead are decoded forwards in
    /// stretches (from the key frame before each stretch) and kept, then shown from the cache as the playhead goes
    /// back over them. A stretch is half of what reading ahead keeps.
    fn decode_backwards(&mut self, req: Request, rx: &Receiver<Request>, stride: i64) -> Step {
        let Some(counted) = self.decoder.as_mut() else { return Step::Done };
        let dec = &mut counted.d;
        let path = self.path.as_path();
        let shared = &*self.shared;
        let stats = &shared.stats;
        let frame_len = dec.frame_len().max(Time(1));
        let step = Time(frame_len.0 * stride);
        let ahead_frames = ((AHEAD.0 / frame_len.0) as usize).max(2).min((ahead_bytes() / dec.frame_bytes().max(1)).max(3));
        note_late(&mut self.late_until, shared, path, &req, frame_len);
        let have = ready_stride(&mut shared.cache.lock(), path, req.t, req.max_width, -step, ahead_frames);
        stats.buffered.store(have, Ordering::Relaxed);
        // Half of what reading ahead keeps is one stretch, decoded while the other half is played back over: the
        // picture shown next in a stretch is the last one decoded in it, so a stretch must be ready before the one
        // above it runs out. (A whole stretch, started with half left, needed twice the decoding speed.)
        let stretch = (ahead_frames / 2).max(2);
        if have > ahead_frames - stretch { return Step::Done; }
        // The latest picture missing below the playhead, and a stretch down from it.
        let top = req.t - Time(step.0 * have as i64);
        if top < Time::ZERO { return Step::Done; }
        let bottom = (top - Time(step.0 * stretch as i64 - frame_len.0)).max(Time::ZERO);
        if dec.seek(bottom).is_err() { return self.lost(req); }
        stats.seeks.fetch_add(1, Ordering::Relaxed);
        loop {
            match newest(rx) {
                Err(()) => return Step::Closed,
                // Still going back through this stretch: carry on filling it; anything else starts again.
                Ok(Some(n)) if !(n.playing && n.max_width == req.max_width && n.t >= bottom && n.t <= req.t) => return Step::Newer(n),
                _ => {}
            }
            let sample = match shared.stats.read(|| dec.read()) {
                Ok(Some(s)) => s,
                Ok(None) => return Step::Done,
                Err(()) => return self.lost(req),
            };
            stats.decoded.fetch_add(1, Ordering::Relaxed);
            if sample.time() > top { return Step::Done; }
            // The shown time this picture covers, if any: req.t − k·step for some k.
            let k = ((req.t - (sample.time() + sample.duration() - Time(1))).0.max(0) as u64).div_ceil(step.0 as u64) as i64;
            let shown = req.t - Time(step.0 * k);
            if shown < bottom || !sample.covers(shown) || shown < sample.time() { continue; }
            if shared.cache.lock().exact(path, sample.time(), req.max_width).is_some() { continue; }
            match shared.stats.picture(|| dec.picture(&sample)) {
                Ok(f) => {
                    shared.cache.lock().insert(path, req.max_width, Arc::new(f), sample.duration());
                    stats.ready.fetch_add(1, Ordering::Relaxed);
                    shared.tell();
                }
                Err(()) => return self.lost(req),
            }
        }
    }

    /// Decodes the pictures around a scrubbed one, `AROUND` frames each side, that aren't decoded yet: after it
    /// first (the decoder is there already), then before it (from the key frame before them). Stops as soon as
    /// anything is asked.
    fn fill_around(&mut self, a: Request, rx: &Receiver<Request>) -> Step {
        let Some(counted) = self.decoder.as_mut() else { return Step::Done };
        let dec = &mut counted.d;
        if dec.max_width() != a.max_width { return Step::Done; }
        let path = self.path.as_path();
        let shared = &*self.shared;
        let frame_len = dec.frame_len().max(Time(1));
        let span = Time(frame_len.0 * AROUND);
        for (from, to) in [(a.t + frame_len, a.t + span), ((a.t - span).max(Time::ZERO), a.t - frame_len)] {
            if to < from { continue; }
            let missing = {
                let mut cache = shared.cache.lock();
                (0..=AROUND).map(|k| from + Time(frame_len.0 * k)).take_while(|t| *t <= to)
                    .any(|t| cache.exact(path, t, a.max_width).is_none())
            };
            if !missing { continue; }
            let p = dec.position().unwrap_or(Time::ZERO);
            if from < p || from > p + SCRUB_REACH {
                if dec.seek(from).is_err() { return Step::Done; }
                shared.stats.seeks.fetch_add(1, Ordering::Relaxed);
            }
            loop {
                match newest(rx) {
                    Err(()) => return Step::Closed,
                    Ok(Some(n)) => return Step::Newer(n),
                    Ok(None) => {}
                }
                let sample = match shared.stats.read(|| dec.read()) {
                    Ok(Some(s)) => s,
                    Ok(None) | Err(()) => break,
                };
                shared.stats.decoded.fetch_add(1, Ordering::Relaxed);
                if sample.time() > to { break; }
                if sample.time() + sample.duration() <= from { continue; }
                if shared.cache.lock().exact(path, sample.time(), a.max_width).is_some() { continue; }
                let Ok(f) = shared.stats.picture(|| dec.picture(&sample)) else { break };
                shared.cache.lock().insert(path, a.max_width, Arc::new(f), sample.duration());
                shared.stats.ready.fetch_add(1, Ordering::Relaxed);
            }
        }
        Step::Done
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    const FPS: i64 = 30;
    const FL: Time = Time(Time::PER_SECOND / FPS);

    fn at(frame: i64) -> Time { Time(FL.0 * frame) }

    #[derive(Default)]
    struct Log {
        opens: AtomicUsize,
        seeks: AtomicUsize,
        reads: AtomicUsize,
        pictures: AtomicUsize,
    }

    struct FakeSample(i64);
    impl Sample for FakeSample {
        fn time(&self) -> Time { at(self.0) }
        fn duration(&self) -> Time { FL }
    }

    /// A pretend video: `len` frames, a key frame every `gop`.
    struct Fake {
        len: i64,
        gop: i64,
        next: i64,
        width: u32,
        hardware: bool,
        log: Arc<Log>,
    }

    impl Decode for Fake {
        type Sample = FakeSample;
        fn max_width(&self) -> u32 { self.width }
        fn frame_len(&self) -> Time { FL }
        fn frame_bytes(&self) -> usize { 8 }
        fn position(&self) -> Option<Time> { Some(at(self.next)) }
        fn seek(&mut self, t: Time) -> Result<(), ()> {
            self.log.seeks.fetch_add(1, Ordering::Relaxed);
            let k = (t.0.max(0) / FL.0).min(self.len - 1);
            self.next = k / self.gop * self.gop;
            Ok(())
        }
        fn read(&mut self) -> Result<Option<FakeSample>, ()> {
            if self.next >= self.len { return Ok(None); }
            self.log.reads.fetch_add(1, Ordering::Relaxed);
            self.next += 1;
            Ok(Some(FakeSample(self.next - 1)))
        }
        fn picture(&self, s: &FakeSample) -> Result<Frame, ()> {
            self.log.pictures.fetch_add(1, Ordering::Relaxed);
            Ok(Frame { width: 2, height: 1, rgba: vec![0; 8], card: None, deep: None, time: s.time() })
        }
        fn hardware(&self) -> bool { self.hardware }
    }

    struct FakeOpener {
        len: i64,
        gop: i64,
        gpu_works: bool,
        log: Arc<Log>,
    }

    impl Open for FakeOpener {
        type Decoder = Fake;
        fn video(&self, _: &Path, max_width: u32, gpu: bool) -> Option<Fake> {
            if gpu && !self.gpu_works { return None; }
            self.log.opens.fetch_add(1, Ordering::Relaxed);
            Some(Fake { len: self.len, gop: self.gop, next: 0, width: max_width, hardware: gpu, log: self.log.clone() })
        }
        fn picture(&self, _: &Path, _: u32) -> Option<Frame> { None }
    }

    struct Rig {
        log: Arc<Log>,
        shared: Arc<Shared>,
        dec: FileDecoder<FakeOpener>,
        tx: Sender<Request>,
        rx: Receiver<Request>,
    }

    fn rig(gop: i64, gpu_works: bool) -> Rig {
        let log = Arc::new(Log::default());
        let shared = Arc::new(Shared::new(Arc::new(Stats::new())));
        let opener = Arc::new(FakeOpener { len: 3000, gop, gpu_works, log: log.clone() });
        let dec = FileDecoder::new(PathBuf::from("clip.mp4"), shared.clone(), opener);
        let (tx, rx) = crossbeam_channel::unbounded();
        Rig { log, shared, dec, tx, rx }
    }

    fn scrub(frame: i64) -> Request { Request { t: at(frame), playing: false, max_width: 640, prefetch: false, asked: motion_now() } }
    fn play(frame: i64) -> Request { Request { playing: true, ..scrub(frame) } }

    impl Rig {
        fn serve(&mut self, r: Request) {
            let mut r = r;
            loop {
                match self.dec.serve(r, &self.rx) {
                    Step::Newer(n) => r = n,
                    _ => return,
                }
            }
        }
        fn cached(&self, frame: i64) -> bool { self.shared.cache.lock().exact(Path::new("clip.mp4"), at(frame), 640).is_some() }
        fn n(&self, c: &AtomicUsize) -> usize { c.load(Ordering::Relaxed) }
    }

    #[test]
    fn scrubbing_seeks_to_the_key_frame_and_copies_out_only_the_key_frame_and_the_asked_picture() {
        let mut r = rig(15, true);
        r.serve(scrub(100));
        assert_eq!(r.n(&r.log.seeks), 1);
        // From the key frame at 90 to 100: the key frame shown at once, the frames between passed over.
        assert_eq!(r.n(&r.log.reads), 11);
        assert_eq!(r.n(&r.log.pictures), 2);
        assert!(r.cached(90) && r.cached(100) && !r.cached(99) && !r.cached(101));
        // Asked again: already there, nothing decoded.
        r.serve(scrub(100));
        assert_eq!(r.n(&r.log.reads), 11);
        // A little later: decodes on without seeking (the first picture on the way stands in).
        r.serve(scrub(105));
        assert_eq!((r.n(&r.log.seeks), r.n(&r.log.reads), r.n(&r.log.pictures)), (1, 16, 4));
        // Back before where the decoder is: seeks again.
        r.serve(scrub(95));
        assert_eq!(r.n(&r.log.seeks), 2);
        assert!(r.cached(95));
    }

    #[test]
    fn stale_requests_are_dropped() {
        let r = rig(15, true);
        // Ten requests are waiting by the time the thread looks: only the newest is decoded.
        for f in (100..=190).step_by(10) { r.tx.send(scrub(f)).unwrap(); }
        let Rig { dec, rx, tx, log, shared } = r;
        let thread = std::thread::spawn(move || dec.run(rx));
        let deadline = Instant::now() + Duration::from_secs(5);
        // The last picture filled in around it (before it, done after those after it).
        while shared.cache.lock().exact(Path::new("clip.mp4"), at(190 - 1), 640).is_none() {
            assert!(Instant::now() < deadline, "picture never came");
            std::thread::sleep(Duration::from_millis(2));
        }
        drop(tx);
        thread.join().unwrap();
        // The newest's key frame (a stand-in) and the newest, then (nothing else asked) the pictures around it;
        // none of the others.
        assert_eq!(log.pictures.load(Ordering::Relaxed), 2 + 2 * AROUND as usize);
        let mut cache = shared.cache.lock();
        assert!(cache.exact(Path::new("clip.mp4"), at(190), 640).is_some());
        assert!(cache.exact(Path::new("clip.mp4"), at(100), 640).is_none());
    }

    #[test]
    fn a_newer_request_far_away_interrupts_decoding() {
        let mut r = rig(300, true);
        // The decoder has to decode 250 pictures to reach 250; a newer request waits behind it.
        r.tx.send(scrub(2900)).unwrap();
        match r.dec.serve(scrub(250), &r.rx) {
            Step::Newer(n) => assert_eq!(n.t, at(2900)),
            _ => panic!("should have given way to the newer request"),
        }
        assert!(r.n(&r.log.reads) <= 1);
    }

    #[test]
    fn playing_reads_ahead_and_keeps_going_without_seeking() {
        let mut r = rig(15, true);
        r.serve(play(100));
        let ahead = AHEAD.0 / FL.0;
        assert!((100..100 + ahead).all(|f| r.cached(f)));
        assert_eq!(r.n(&r.log.seeks), 1);
        // Everything up to `ahead` was copied out: nothing skipped after the key frame's run-up.
        assert_eq!(r.n(&r.log.pictures) as i64, ahead);
        // The playhead moves on, a frame at a time: reads further ahead from where it is.
        for f in 101..=110 { r.serve(play(f)); }
        assert!((110..110 + ahead).all(|f| r.cached(f)));
        assert_eq!(r.n(&r.log.seeks), 1);
        assert_eq!(r.n(&r.log.pictures) as i64, ahead + 10);
        assert!(r.shared.stats.snapshot().buffered >= ahead as usize);
    }

    #[test]
    fn playing_backwards_decodes_stretches_forwards_and_shows_them_back() {
        let mut r = rig(15, true);
        let ahead = AHEAD.0 / FL.0;
        // A reversed clip: the playhead goes back a frame at a time from 600.
        for f in (450..=600).rev() {
            r.serve(play(f));
            assert!(r.cached(f), "frame {f} not ready when shown");
        }
        // One seek per stretch, not one per frame.
        let stretches = (150 / (ahead / 2)) as usize + 2;
        assert!(r.n(&r.log.seeks) <= stretches + 1, "{} seeks for {stretches} stretches", r.n(&r.log.seeks));
        // Each shown picture copied out once, plus what the first request read ahead (the direction shows from the
        // second) and the last stretch's pictures below where the test stops.
        assert!(r.n(&r.log.pictures) <= 151 + 2 * ahead as usize + 4, "{} pictures", r.n(&r.log.pictures));
    }

    #[test]
    fn playing_fast_copies_out_only_the_pictures_shown() {
        let mut r = rig(15, true);
        // Four times as fast: every fourth picture is asked for.
        for k in 0..40 {
            let f = 100 + 4 * k;
            r.serve(play(f));
            assert!(r.cached(f), "frame {f} not ready when shown");
        }
        // Every picture decoded on the way, but only the shown ones (and those read ahead) copied out.
        assert!(r.n(&r.log.reads) >= 160);
        // (Until the speed shows, after MOTION_WINDOW, reading ahead copies out every picture.)
        let window = (MOTION_WINDOW.as_millis() as usize * 30).div_ceil(1000) * 4;
        assert!(r.n(&r.log.pictures) <= 40 + window + 2 * (AHEAD.0 / FL.0) as usize + 4, "{} pictures", r.n(&r.log.pictures));
        assert!(r.n(&r.log.pictures) * 2 < r.n(&r.log.reads));
        assert!(!r.cached(201) && !r.cached(202));
        // Backwards and fast together.
        let mut r = rig(15, true);
        for k in 0..30 {
            let f = 900 - 3 * k;
            r.serve(play(f));
            assert!(r.cached(f), "frame {f} not ready when shown");
        }
        assert!(!r.cached(899));
    }

    #[test]
    fn speed_is_measured_against_the_clock_not_from_the_gaps_between_requests() {
        let start = Instant::now();
        let ms = |n: u64| start + Duration::from_millis(n);
        // 1×, but the decoder only gets to every third or fourth request: still one picture a frame.
        let mut m = Motion::default();
        let mut t = 0u64;
        for gap in [3, 4, 3, 3, 4, 4, 3, 4, 3, 3, 4, 3] {
            t += gap * 33;
            assert_eq!(m.note(&Request { asked: ms(t), ..play((t / 33) as i64) }), 1, "at {t} ms");
        }
        // 4×, measured the same way.
        let mut m = Motion::default();
        let mut s = 0;
        for k in 0..20u64 { s = m.note(&Request { asked: ms(k * 100), ..play(4 * k as i64 * 3) }); }
        assert_eq!(s, 4);
        // Backwards shows at once; 1.5× keeps every picture (no shown picture passed over).
        assert_eq!(m.note(&Request { asked: ms(2100), ..play(200) }), -1);
        let mut m = Motion::default();
        for k in 0..20u64 { s = m.note(&Request { asked: ms(k * 33), ..play((k * 3 / 2) as i64) }); }
        assert_eq!(s, 1);
        // A jump starts again at 1; stopping too.
        assert_eq!(m.note(&Request { asked: ms(700), ..play(5000) }), 1);
        assert_eq!(m.note(&Request { asked: ms(733), ..scrub(10) }), 1);
    }

    #[test]
    fn a_request_asked_again_later_is_the_same_request() {
        let a = play(10);
        let b = Request { asked: a.asked + Duration::from_millis(500), ..a };
        assert_eq!(a, b);
        assert_ne!(a, play(11));
    }

    #[test]
    fn after_a_scrub_the_pictures_around_it_are_decoded_while_nothing_else_is_asked() {
        let mut r = rig(15, true);
        r.serve(scrub(500));
        assert!(r.cached(500));
        assert!(!r.cached(501) && !r.cached(499));
        assert!(matches!(r.dec.fill_around(scrub(500), &r.rx), Step::Done));
        for f in (500 - AROUND)..=(500 + AROUND) { assert!(r.cached(f), "frame {f} not decoded around the scrub"); }
        assert!(!r.cached(500 + AROUND + 1));
        // Scrubbing back and forth over them decodes nothing more.
        let decoded = r.n(&r.log.reads);
        for f in [503, 497, 506, 494, 500] { r.serve(scrub(f)); }
        assert_eq!(r.n(&r.log.reads), decoded);
        // Anything asked stops it at once.
        let mut r = rig(15, true);
        r.serve(scrub(800));
        r.tx.send(scrub(10)).unwrap();
        assert!(matches!(r.dec.fill_around(scrub(800), &r.rx), Step::Newer(n) if n.t == at(10)));
        assert!(!r.cached(801));
    }

    #[test]
    fn the_picture_memory_follows_the_free_memory_and_the_cards() {
        let mb = |n: u64| n << 20;
        // An eighth of the free memory, between the old fixed size and 1.5 GB.
        assert_eq!(budget_for(mb(4096), None), mb(512) as usize);
        assert_eq!(budget_for(mb(512), None), CACHE_BYTES);
        assert_eq!(budget_for(mb(64 << 10), None), mb(1536) as usize);
        // Pictures on the card: no more than a third of what is left of its budget.
        assert_eq!(budget_for(mb(16 << 10), Some((mb(1024), mb(2048)))), (mb(1024) / 3) as usize);
        assert_eq!(budget_for(mb(16 << 10), Some((mb(2000), mb(2048)))), CACHE_BYTES);
    }

    #[test]
    fn a_picture_still_asked_for_a_while_later_is_asked_again() {
        let first = scrub(10);
        let at = |ms: u64| Request { asked: first.asked + Duration::from_millis(ms), ..first };
        assert!(should_send(None, &first));
        assert!(should_send(Some(first), &scrub(11)));
        assert!(!should_send(Some(first), &at(200)));
        assert!(should_send(Some(first), &at(RESEND.as_millis() as u64 + 1)));
    }

    #[test]
    fn playing_counts_each_late_picture_once() {
        let mut r = rig(15, true);
        r.serve(play(100));
        assert_eq!(r.shared.stats.snapshot().frames_dropped, 1);
        // The same picture asked again (a faster screen), then later ones that were read ahead: not late.
        r.serve(play(100));
        r.serve(play(101));
        assert_eq!(r.shared.stats.snapshot().frames_dropped, 1);
        // A jump: late again.
        r.serve(play(1000));
        let s = r.shared.stats.snapshot();
        assert_eq!(s.frames_dropped, 2);
        assert_eq!(s.seeks, 2);
        assert!(s.frames_decoded >= (AHEAD.0 / FL.0) as u64 * 2);
    }

    #[test]
    fn scrubbing_far_from_a_key_frame_shows_a_stand_in_first() {
        let mut r = rig(300, true);
        r.serve(scrub(250));
        // The stand-in and the asked picture.
        assert_eq!(r.n(&r.log.pictures), 2);
        assert!(r.cached(0) && r.cached(250));
        // Not while playing.
        let mut r = rig(300, true);
        r.serve(play(250));
        assert!(!r.cached(0));
    }

    #[test]
    fn without_the_graphics_chip_it_decodes_on_the_processor() {
        let mut r = rig(15, false);
        r.serve(scrub(10));
        let s = r.shared.stats.snapshot();
        assert_eq!((s.gpu_decoders, s.cpu_decoders), (0, 1));
        assert!(r.cached(10));
        let mut g = rig(15, true);
        g.serve(scrub(10));
        assert_eq!(g.shared.stats.snapshot().gpu_decoders, 1);
        drop(g.dec);
        assert_eq!(g.shared.stats.snapshot().gpu_decoders, 0);
    }

    #[test]
    fn a_new_size_opens_a_new_decoder() {
        let mut r = rig(15, true);
        r.serve(scrub(10));
        r.serve(Request { max_width: 1280, ..scrub(10) });
        assert_eq!(r.n(&r.log.opens), 2);
        assert_eq!(r.shared.stats.snapshot().gpu_decoders, 1);
    }

    #[test]
    fn asking_past_the_end_shows_the_last_picture() {
        let mut r = rig(15, true);
        r.serve(scrub(5000));
        assert!(r.cached(2999));
        let f = r.shared.cache.lock().exact(Path::new("clip.mp4"), at(5000), 640).unwrap();
        assert_eq!(f.time, at(2999));
    }

    fn lane(last: Option<Request>, used_ago: u64, played_ago: Option<u64>, now: Instant) -> LaneInfo {
        let ago = |ms: u64| now - Duration::from_millis(ms);
        LaneInfo { last, used: ago(used_ago), played: played_ago.map(ago) }
    }

    #[test]
    fn requests_go_to_the_lane_that_reaches_them() {
        let now = Instant::now();
        // Nothing open yet.
        assert_eq!(pick_lane(&[], &scrub(10), now), Pick::New);
        let lanes = [lane(Some(scrub(10)), 0, None, now), lane(Some(scrub(500)), 0, None, now)];
        assert_eq!(pick_lane(&lanes, &scrub(20), now), Pick::Lane(0));
        assert_eq!(pick_lane(&lanes, &scrub(505), now), Pick::Lane(1));
        // Slightly behind still counts as near.
        assert_eq!(pick_lane(&lanes, &scrub(499), now), Pick::Lane(1));
        // Far from both: the least recently used idle one.
        let lanes = [lane(Some(scrub(10)), 50, None, now), lane(Some(scrub(500)), 900, None, now)];
        assert_eq!(pick_lane(&lanes, &scrub(2000), now), Pick::Lane(1));
        // Another size isn't near.
        assert_eq!(pick_lane(&lanes, &Request { max_width: 1280, ..scrub(11) }, now), Pick::Lane(1));
    }

    #[test]
    fn prefetching_never_takes_the_lane_that_is_playing() {
        let now = Instant::now();
        let playing = [lane(Some(play(100)), 10, Some(10), now)];
        let pre = |f| Request { prefetch: true, ..scrub(f) };
        // The next clip from the same file, far away: a thread of its own.
        assert_eq!(pick_lane(&playing, &pre(2000), now), Pick::New);
        // Close ahead: playback reads into it anyway.
        assert_eq!(pick_lane(&playing, &pre(120), now), Pick::Skip);
        // No room for another thread: left alone.
        let full = [
            lane(Some(play(100)), 10, Some(10), now),
            lane(Some(play(900)), 10, Some(10), now),
            lane(Some(play(1500)), 10, Some(10), now),
        ];
        assert_eq!(pick_lane(&full, &pre(2000), now), Pick::Skip);
        // Once the prefetched lane is there, playback reaching that time goes to it.
        let both = [lane(Some(play(1990)), 10, Some(10), now), lane(Some(pre(2000)), 500, None, now)];
        assert_eq!(pick_lane(&both, &play(2000), now), Pick::Lane(1));
        // A lane that stopped playing a while ago is free for prefetching.
        let stopped = [lane(Some(play(100)), 2000, Some(2000), now)];
        assert_eq!(pick_lane(&stopped, &pre(2000), now), Pick::Lane(0));
    }

    #[test]
    fn a_playhead_jump_while_playing_opens_or_reuses_a_lane() {
        let now = Instant::now();
        let playing = [lane(Some(play(100)), 10, Some(10), now)];
        assert_eq!(pick_lane(&playing, &play(2000), now), Pick::New);
        let full = [
            lane(Some(play(100)), 30, Some(30), now),
            lane(Some(play(900)), 10, Some(10), now),
            lane(Some(play(1500)), 20, Some(20), now),
        ];
        assert_eq!(pick_lane(&full, &play(2500), now), Pick::Lane(0));
        // Playing on goes to the lane that's there.
        assert_eq!(pick_lane(&full, &play(905), now), Pick::Lane(1));
    }

    #[test]
    fn stacked_layers_of_one_file_each_get_a_lane() {
        // Three layers of one file, a second (30 pictures) apart, asked for in turn at each screen refresh: each
        // gets a lane of its own and keeps it, rather than one decoder jumping between them.
        let now = Instant::now();
        let mut lanes: Vec<LaneInfo> = vec![];
        for frame in 0..4 {
            for layer in 0..3i64 {
                let req = play(layer * 30 + frame);
                let i = match pick_lane(&lanes, &req, now) {
                    Pick::New => { lanes.push(lane(None, 0, None, now)); lanes.len() - 1 }
                    Pick::Lane(i) => i,
                    Pick::Skip => panic!("skipped"),
                };
                assert_eq!(i as i64, layer, "picture {frame} of layer {layer}");
                lanes[i] = lane(Some(req), 0, Some(0), now);
            }
        }
        // Played backwards fast (a reversed clip at 8×, four pictures a refresh) it keeps its lane too.
        let back = [lane(Some(play(300)), 0, Some(0), now)];
        assert_eq!(pick_lane(&back, &play(296), now), Pick::Lane(0));
    }

    #[test]
    fn scrubbing_shows_a_nearer_thumbnail_until_the_picture_comes() {
        let s = Time::seconds;
        let pic = |t: f64, w: u32| Arc::new(Frame { width: w, height: 1, rgba: vec![0; w as usize * 4], card: None, deep: None, time: s(t) });
        // The preview's picture is close: it stays.
        assert_eq!(scrub_stand_in(Some(pic(9.8, 1920)), Some(pic(10.0, 160)), s(10.0)).unwrap().width, 1920);
        // Far from the asked time: a thumbnail of the right moment instead.
        assert_eq!(scrub_stand_in(Some(pic(2.0, 1920)), Some(pic(9.9, 160)), s(10.0)).unwrap().width, 160);
        // Unless the thumbnail is further still.
        assert_eq!(scrub_stand_in(Some(pic(8.0, 1920)), Some(pic(1.0, 160)), s(10.0)).unwrap().width, 1920);
        assert_eq!(scrub_stand_in(None, Some(pic(1.0, 160)), s(10.0)).unwrap().width, 160);
        assert!(scrub_stand_in(None, None, s(10.0)).is_none());
    }

    #[test]
    fn warming_pictures_spread_over_the_file_coarse_first() {
        let s = Time::seconds;
        let t = warm_times(s(4.0));
        assert_eq!(t.len(), 9);
        assert_eq!(t[0], s(0.0));
        // The first few already cover the whole file.
        assert!(t[..3].contains(&s(4.0)) || t[..3].contains(&s(2.0)));
        let mut sorted = t.clone();
        sorted.sort();
        sorted.dedup();
        assert_eq!(sorted.len(), 9);
        assert_eq!(*sorted.last().unwrap(), s(4.0));
        // A long file: at most WARM_MOST, further apart.
        let long = warm_times(s(3600.0));
        assert_eq!(long.len() as i64, WARM_MOST);
        assert_eq!(warm_times(Time::ZERO), vec![Time::ZERO]);
    }

    #[test]
    fn rates_are_worked_out_over_a_window() {
        let s = Stats::new();
        s.decoded.fetch_add(30, Ordering::Relaxed);
        s.rate.lock().at = Instant::now() - Duration::from_secs(1);
        let snap = s.snapshot();
        assert!((snap.decode_fps - 30.0).abs() < 2.0, "{}", snap.decode_fps);
        // Asked again at once: the rate stays.
        assert_eq!(s.snapshot().decode_fps, snap.decode_fps);
    }

    #[test]
    fn the_server_decodes_on_its_threads_and_wakes_the_screen() {
        let log = Arc::new(Log::default());
        let previews = Previews::new(FakeOpener { len: 3000, gop: 15, gpu_works: true, log: log.clone() }, Arc::new(Stats::new()));
        let woken = Arc::new(AtomicUsize::new(0));
        let w = woken.clone();
        previews.shared.set_waker(Box::new(move || { w.fetch_add(1, Ordering::Relaxed); }));
        let path = Path::new("clip.mp4");
        let wait_for = |t: Time, playing: bool| {
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                if let Some(f) = previews.frame(path, t, playing, 640) {
                    if f.time == t { return; }
                }
                assert!(Instant::now() < deadline, "picture never came");
                std::thread::sleep(Duration::from_millis(2));
            }
        };
        wait_for(at(100), false);
        assert!(woken.load(Ordering::Relaxed) >= 1);
        assert!(previews.shared.take_news());
        // Playing, then getting another part of the same file ready: a second thread.
        wait_for(at(200), true);
        previews.prefetch(path, at(2000), 640);
        assert_eq!(previews.lanes(path), 2);
        let deadline = Instant::now() + Duration::from_secs(5);
        while previews.shared.cache.lock().exact(path, at(2000), 640).is_none() {
            assert!(Instant::now() < deadline, "prefetch never came");
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}
