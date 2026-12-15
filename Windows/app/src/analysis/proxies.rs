//! Proxies: small copies of heavy video files that the preview plays instead of the originals (export always reads
//! the originals). Which files need one, their size and their names in the cache are the iPad's rules
//! (Core/Sources/EditorCore/Proxies.swift); `ProxyManager` makes them one at a time in the background, as the iPad's
//! MediaManager does, with Media Foundation (`windows/proxy.rs`): H.264, the same frame times, key frames about every
//! half second, no frame reordering, no sound (the preview plays the original's sound with it).
//!
//! The cache is one folder for the whole app (`%LOCALAPPDATA%\Destinova Studio\Proxies`), never part of a project.
//! A proxy is written as `….partial.mov` and renamed when done; a partial one found later was cut short. The files
//! keep the iPad's `.mov` names; inside they are MPEG-4, which Windows reads under either name.

use super::job::{AnalysisError, AnalysisResult, Cancel};
use editor_core::{Id, MediaItem, MediaKind};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};

/// When proxies are made and used. A setting of this PC, not of the project.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ProxyMode {
    /// None made by themselves, none used.
    Off,
    /// Made for heavy files (`is_heavy`) and used where ready.
    #[default]
    Auto,
    /// Made for every video larger than a proxy, and for heavy ones, and used where ready.
    Always,
}

impl ProxyMode {
    pub const ALL: [ProxyMode; 3] = [ProxyMode::Off, ProxyMode::Auto, ProxyMode::Always];
    pub fn title(self) -> &'static str {
        match self { ProxyMode::Off => "Off", ProxyMode::Auto => "Automatic", ProxyMode::Always => "Always" }
    }
    /// Whether the preview plays proxies that are ready.
    pub fn uses_proxies(self) -> bool { self != ProxyMode::Off }
}

/// Where a media item's proxy is.
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub enum ProxyStatus {
    /// No proxy, and none being made.
    #[default]
    None,
    /// Waiting for the proxies before it.
    Queued,
    /// Being made; progress 0…1.
    Making(f64),
    /// Made; the preview plays it while proxies are on.
    Ready,
    /// Making it failed; the preview plays the original.
    Failed,
}

impl ProxyStatus {
    pub fn is_ready(self) -> bool { self == ProxyStatus::Ready }
    /// Queued or being made.
    pub fn is_busy(self) -> bool { matches!(self, ProxyStatus::Queued | ProxyStatus::Making(_)) }
}

/// The video codec of a file, as far as proxies care.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum VideoCodecFamily { H264, Hevc, Prores, Other }

/// What is read of a video file to decide whether it needs a proxy.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VideoTraits {
    /// The encoded picture's size in pixels (either way up).
    pub width: u32,
    pub height: u32,
    /// The nominal frame rate (0: unknown).
    pub frames_per_second: f64,
    pub codec: VideoCodecFamily,
    /// Bits per colour component (8 for most phone video, 10 for HDR).
    pub bits_per_component: u32,
    /// The video's estimated data rate (0: unknown).
    pub bits_per_second: f64,
    /// Degrees the stored picture is turned clockwise to show it upright.
    pub rotation: u32,
}

impl VideoTraits {
    pub fn new(width: u32, height: u32, frames_per_second: f64, codec: VideoCodecFamily) -> VideoTraits {
        VideoTraits { width, height, frames_per_second, codec, bits_per_component: 8, bits_per_second: 0.0, rotation: 0 }
    }
    pub fn long_side(&self) -> u32 { self.width.max(self.height) }
    pub fn short_side(&self) -> u32 { self.width.min(self.height) }
}

pub struct ProxyPolicy;

impl ProxyPolicy {
    /// The long side of a proxy, in pixels: 1280 wide for landscape (1280 × 720 for 16:9).
    pub const LONG_SIDE: u32 = 1280;
    /// The smaller proxy size, for slower computers.
    pub const SMALL_LONG_SIDE: u32 = 960;
    /// HEVC above this data rate counts as heavy.
    pub const HEAVY_HEVC_BITS_PER_SECOND: f64 = 60_000_000.0;
    /// Any codec above this data rate counts as heavy.
    pub const HEAVY_BITS_PER_SECOND: f64 = 100_000_000.0;
    /// The version of how proxies are made; raising it makes every proxy anew.
    pub const VERSION: u32 = 1;

    /// Larger than 1080p (more than 1920 × 1080 on either side).
    pub fn is_above_1080p(t: &VideoTraits) -> bool { t.long_side() > 1920 || t.short_side() > 1080 }

    /// Hard to decode smoothly while editing: larger than 1080p, 1080p above 60 fps, ProRes, 10-bit or more, or a
    /// high data rate.
    pub fn is_heavy(t: &VideoTraits) -> bool {
        if Self::is_above_1080p(t) { return true; }
        if t.frames_per_second > 60.5 && t.long_side() > 1280 { return true; }
        if t.codec == VideoCodecFamily::Prores || t.bits_per_component > 8 { return true; }
        if t.codec == VideoCodecFamily::Hevc && t.bits_per_second > Self::HEAVY_HEVC_BITS_PER_SECOND { return true; }
        t.bits_per_second > Self::HEAVY_BITS_PER_SECOND
    }

    /// Whether a video with these traits gets a proxy by itself under `mode`.
    pub fn wants_proxy(t: &VideoTraits, mode: ProxyMode) -> bool {
        if t.width == 0 || t.height == 0 { return false; }
        match mode {
            ProxyMode::Off => false,
            ProxyMode::Auto => Self::is_heavy(t),
            ProxyMode::Always => Self::is_heavy(t) || t.long_side() > Self::LONG_SIDE,
        }
    }

    /// The proxy's encoded size: the long side at most `long_side`, the same shape, even sides, never larger than
    /// the file.
    pub fn proxy_size(width: u32, height: u32, long_side: u32) -> (u32, u32) {
        if width == 0 || height == 0 { return (0, 0); }
        let long = width.max(height) as f64;
        let scale = (long_side.max(2) as f64 / long).min(1.0);
        let side = |v: u32| (((v as f64 * scale / 2.0).round() as u32) * 2).max(2);
        (side(width).min(width + width % 2), side(height).min(height + height % 2))
    }

    /// The data rate a proxy is made at: about 0.1 bits per pixel per frame, at least 2 and at most 12 Mbit/s.
    pub fn proxy_bits_per_second(width: u32, height: u32, frames_per_second: f64) -> u32 {
        let fps = if frames_per_second > 0.0 { frames_per_second.min(240.0) } else { 30.0 };
        (width as f64 * height as f64 * fps * 0.1).clamp(2_000_000.0, 12_000_000.0) as u32
    }

    /// Frames between key frames in a proxy: about every half second, so scrubbing lands quickly.
    pub fn key_frame_interval(frames_per_second: f64) -> u32 {
        let fps = if frames_per_second > 0.0 { frames_per_second } else { 30.0 };
        ((fps / 2.0).round() as u32).max(1)
    }
}

/// Names of the files in the proxy cache (the iPad's).
pub struct ProxyCacheKey;

impl ProxyCacheKey {
    /// The proxy's file name for a media item: its id, a short fingerprint of its file (name and size: a replaced
    /// file gets a new proxy) and how it was made. `byte_count` is the original file's size.
    pub fn file_name(media_id: Id, file_name: &str, byte_count: u64, long_side: u32) -> String {
        let print = Self::fingerprint(&format!("{file_name}|{byte_count}"));
        format!("{media_id}-{print}-v{}-{long_side}.mov", ProxyPolicy::VERSION)
    }

    /// The name a proxy has while it is being made; one left behind was cut short.
    pub fn partial_name(finished: &str) -> String {
        match finished.strip_suffix(".mov") { Some(base) => format!("{base}.partial.mov"), None => format!("{finished}.partial.mov") }
    }

    /// Whether a cache file belongs to a media item (any fingerprint or version, finished or not).
    pub fn belongs(cache_file_name: &str, media_id: Id) -> bool { cache_file_name.starts_with(&format!("{media_id}-")) }

    /// The media id a cache file is for, if it is a proxy's.
    pub fn media_id(cache_file_name: &str) -> Option<Id> {
        if cache_file_name.chars().count() <= 36 { return None; }
        Id::parse(&cache_file_name.chars().take(36).collect::<String>())
    }

    pub fn is_partial(cache_file_name: &str) -> bool { cache_file_name.ends_with(".partial.mov") }

    /// FNV-1a, 64 bits, as 16 hex digits: the same on every run and device.
    pub fn fingerprint(text: &str) -> String {
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        for byte in text.bytes() {
            hash ^= byte as u64;
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        format!("{hash:016x}")
    }
}

// MARK: - Making them

/// What reads a file's traits and writes its proxy. Media Foundation on Windows (`platform_maker`); tests give
/// their own.
pub trait ProxyMaker: Send + Sync {
    fn traits(&self, source: &Path) -> AnalysisResult<VideoTraits>;
    /// Writes the proxy of `source` to `destination` (replaced if there). Blocks until done; `progress` 0…1.
    fn make(&self, source: &Path, traits: &VideoTraits, long_side: u32, destination: &Path, cancel: &Cancel,
            progress: &mut dyn FnMut(f64)) -> AnalysisResult<()>;
}

/// This PC's proxy maker: Media Foundation on Windows; elsewhere one that says it needs Windows.
pub fn platform_maker() -> Arc<dyn ProxyMaker> {
    #[cfg(windows)]
    { Arc::new(super::windows::proxy::MfProxyMaker) }
    #[cfg(not(windows))]
    { Arc::new(NoProxies) }
}

#[cfg(not(windows))]
struct NoProxies;

#[cfg(not(windows))]
impl ProxyMaker for NoProxies {
    fn traits(&self, source: &Path) -> AnalysisResult<VideoTraits> {
        Err(AnalysisError::NotAvailable(format!("Reading {} needs Windows.", source.display())))
    }
    fn make(&self, _: &Path, _: &VideoTraits, _: u32, _: &Path, _: &Cancel, _: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
        Err(AnalysisError::NotAvailable("Making proxies needs Windows.".into()))
    }
}

/// One video of the open project, as the manager follows it.
#[derive(Clone, Debug, PartialEq)]
pub struct ProxySource {
    pub id: Id,
    pub file_name: String,
    /// Where the original file is.
    pub path: PathBuf,
}

impl ProxySource {
    /// The project's videos with their files (`file_of` gives a media item's path).
    pub fn of_project(media: &[MediaItem], file_of: impl Fn(&MediaItem) -> PathBuf) -> Vec<ProxySource> {
        media.iter().filter(|m| m.kind == MediaKind::Video).map(|m| ProxySource { id: m.id, file_name: m.file_name.clone(), path: file_of(m) }).collect()
    }
}

/// The open project's proxies: finds those made before, queues what the mode wants, makes them one at a time on a
/// background thread (making several at once only slows editing), and tells the preview which file to read. Safe to
/// use from the screen's thread: nothing here waits for a proxy.
pub struct ProxyManager {
    shared: Arc<Shared>,
    worker: Option<std::thread::JoinHandle<()>>,
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    maker: Arc<dyn ProxyMaker>,
    cache: PathBuf,
}

#[derive(Default)]
struct State {
    mode: ProxyMode,
    long_side: u32,
    sources: HashMap<Id, ProxySource>,
    statuses: HashMap<Id, ProxyStatus>,
    traits: HashMap<Id, VideoTraits>,
    /// Ready proxies' files.
    ready: HashMap<Id, PathBuf>,
    /// Items whose original file is missing but whose proxy was found: the preview plays the proxy, export can't.
    offline: std::collections::HashSet<Id>,
    /// Waiting to be looked at: traits read, a finished proxy found, queued if the mode wants it.
    to_consider: Vec<Id>,
    queue: Vec<Id>,
    running: Option<(Id, Cancel)>,
    stop: bool,
    /// Bumped on every change the screen should see.
    changes: u64,
    waker: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl ProxyManager {
    /// The app's shared cache folder.
    pub fn default_cache_folder() -> PathBuf {
        dirs::cache_dir().unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Proxies")
    }

    pub fn new(cache: PathBuf, maker: Arc<dyn ProxyMaker>, mode: ProxyMode) -> ProxyManager {
        let shared = Arc::new(Shared { state: Mutex::new(State { mode, long_side: ProxyPolicy::LONG_SIDE, ..State::default() }),
            wake: Condvar::new(), maker, cache });
        let s = shared.clone();
        let worker = std::thread::Builder::new().name("Proxies".into()).spawn(move || work(&s)).ok();
        ProxyManager { shared, worker }
    }

    /// Called whenever a status changes, from the background thread (to ask for a repaint).
    pub fn set_waker(&self, waker: Arc<dyn Fn() + Send + Sync>) { self.shared.state.lock().unwrap().waker = Some(waker); }

    /// The project's videos, at opening and after every change to its media: new ones are looked at (a finished
    /// proxy found, else queued if the mode wants one; a partial one left behind is made again); gone ones, or ones
    /// whose file changed, are forgotten (their proxy stops being made).
    pub fn set_sources(&self, sources: Vec<ProxySource>) {
        let partials: Vec<Id> = cache_files(&self.shared.cache).iter().filter(|n| ProxyCacheKey::is_partial(n)).filter_map(|n| ProxyCacheKey::media_id(n)).collect();
        let mut s = self.shared.state.lock().unwrap();
        let now: HashMap<Id, ProxySource> = sources.into_iter().map(|x| (x.id, x)).collect();
        let gone: Vec<Id> = s.sources.iter().filter(|(id, old)| now.get(id).is_none_or(|new| new.file_name != old.file_name || new.path != old.path)).map(|(id, _)| *id).collect();
        for id in gone { forget(&mut s, id); }
        for (id, src) in now {
            if s.sources.contains_key(&id) { continue; }
            s.sources.insert(id, src);
            if partials.contains(&id) {
                // Cut short last time: removed, and made again if proxies are on.
                for name in cache_files(&self.shared.cache).iter().filter(|n| ProxyCacheKey::belongs(n, id) && ProxyCacheKey::is_partial(n)) {
                    let _ = std::fs::remove_file(self.shared.cache.join(name));
                }
            }
            s.to_consider.push(id);
        }
        s.changes += 1;
        drop(s);
        self.shared.wake.notify_all();
    }

    pub fn mode(&self) -> ProxyMode { self.shared.state.lock().unwrap().mode }

    /// The setting changed: what the new mode wants is queued; off drops what was waiting and stops the one being
    /// made.
    pub fn set_mode(&self, mode: ProxyMode) {
        let mut s = self.shared.state.lock().unwrap();
        s.mode = mode;
        if mode == ProxyMode::Off {
            for id in std::mem::take(&mut s.queue) { s.statuses.remove(&id); }
            if let Some((_, c)) = &s.running { c.cancel(); }
        } else {
            let wanted: Vec<Id> = s.traits.iter().filter(|(id, t)| ProxyPolicy::wants_proxy(t, mode) && s.status(**id) == ProxyStatus::None).map(|(id, _)| *id).collect();
            for id in wanted { enqueue(&mut s, id); }
        }
        s.changes += 1;
        drop(s);
        self.shared.wake.notify_all();
    }

    /// Queues proxies for these items (videos with none, not being made), whatever the mode.
    pub fn make(&self, ids: &[Id]) {
        let mut s = self.shared.state.lock().unwrap();
        for id in ids {
            if s.sources.contains_key(id) && matches!(s.status(*id), ProxyStatus::None | ProxyStatus::Failed) { enqueue(&mut s, *id); }
        }
        drop(s);
        self.shared.wake.notify_all();
    }

    pub fn status(&self, id: Id) -> ProxyStatus { self.shared.state.lock().unwrap().status(id) }
    pub fn statuses(&self) -> HashMap<Id, ProxyStatus> { self.shared.state.lock().unwrap().statuses.clone() }
    /// What was read of an item's file (once looked at).
    pub fn traits(&self, id: Id) -> Option<VideoTraits> { self.shared.state.lock().unwrap().traits.get(&id).copied() }
    /// Looks at items again (an offline original that came back): their proxies are found for the file as it is now.
    pub fn recheck(&self, ids: &[Id]) {
        let mut s = self.shared.state.lock().unwrap();
        for id in ids {
            if s.sources.contains_key(id) && !s.to_consider.contains(id) && !s.status(*id).is_busy() { s.to_consider.push(*id); }
        }
        drop(s);
        self.shared.wake.notify_all();
    }

    /// Whether an item's original file is missing and its proxy stands in for it.
    pub fn is_offline(&self, id: Id) -> bool { self.shared.state.lock().unwrap().offline.contains(&id) }
    /// Goes up whenever something the screen shows changed.
    pub fn changes(&self) -> u64 { self.shared.state.lock().unwrap().changes }

    /// The file the preview reads for an item: its proxy when one is ready and proxies are on.
    pub fn preview_file(&self, id: Id) -> Option<PathBuf> {
        let s = self.shared.state.lock().unwrap();
        if !s.mode.uses_proxies() { return None; }
        s.ready.get(&id).cloned()
    }

    /// An item's finished proxy, whatever the mode (for an offline original, which only its proxy can show).
    pub fn ready_file(&self, id: Id) -> Option<PathBuf> { self.shared.state.lock().unwrap().ready.get(&id).cloned() }

    /// Stops the one being made and everything waiting.
    pub fn cancel_all(&self) {
        let mut s = self.shared.state.lock().unwrap();
        for id in std::mem::take(&mut s.queue) { s.statuses.remove(&id); }
        if let Some((_, c)) = &s.running { c.cancel(); }
        s.changes += 1;
    }

    /// Stops one item's proxy (waiting or being made).
    pub fn cancel(&self, id: Id) {
        let mut s = self.shared.state.lock().unwrap();
        if let Some(i) = s.queue.iter().position(|q| *q == id) { s.queue.remove(i); s.statuses.remove(&id); }
        if let Some((r, c)) = &s.running { if *r == id { c.cancel(); } }
        s.changes += 1;
    }

    /// Stops making and removes every proxy of the project's media.
    pub fn delete_proxies(&self) {
        self.cancel_all();
        let mut s = self.shared.state.lock().unwrap();
        let ids: Vec<Id> = s.sources.keys().copied().collect();
        for id in ids {
            for name in cache_files(&self.shared.cache).iter().filter(|n| ProxyCacheKey::belongs(n, id)) {
                let _ = std::fs::remove_file(self.shared.cache.join(name));
            }
        }
        s.ready.clear();
        s.offline.clear();
        s.statuses.clear();
        s.changes += 1;
    }

    /// Waits until nothing is waiting or being made (for tests and for closing).
    pub fn wait_idle(&self) {
        let mut s = self.shared.state.lock().unwrap();
        while s.running.is_some() || !s.queue.is_empty() || !s.to_consider.is_empty() {
            s = self.shared.wake.wait(s).unwrap();
        }
    }
}

impl Drop for ProxyManager {
    fn drop(&mut self) {
        {
            let mut s = self.shared.state.lock().unwrap();
            s.stop = true;
            if let Some((_, c)) = &s.running { c.cancel(); }
        }
        self.shared.wake.notify_all();
        if let Some(w) = self.worker.take() { let _ = w.join(); }
    }
}

impl State {
    fn status(&self, id: Id) -> ProxyStatus { self.statuses.get(&id).copied().unwrap_or_default() }
}

fn enqueue(s: &mut State, id: Id) {
    if s.queue.contains(&id) || s.running.as_ref().is_some_and(|r| r.0 == id) { return; }
    s.queue.push(id);
    s.statuses.insert(id, ProxyStatus::Queued);
}

fn forget(s: &mut State, id: Id) {
    s.queue.retain(|q| *q != id);
    s.to_consider.retain(|q| *q != id);
    if let Some((r, c)) = &s.running { if *r == id { c.cancel(); } }
    s.sources.remove(&id);
    s.statuses.remove(&id);
    s.traits.remove(&id);
    s.ready.remove(&id);
    s.offline.remove(&id);
}

fn cache_files(folder: &Path) -> Vec<String> {
    std::fs::read_dir(folder).map(|d| d.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect()).unwrap_or_default()
}

fn notify(shared: &Shared, s: &mut State) {
    s.changes += 1;
    if let Some(w) = s.waker.clone() { w(); }
    shared.wake.notify_all();
}

/// The background thread: looks at new items, then makes queued proxies one at a time.
fn work(shared: &Shared) {
    loop {
        let mut s = shared.state.lock().unwrap();
        while !s.stop && s.to_consider.is_empty() && (s.queue.is_empty() || s.running.is_some()) {
            s = shared.wake.wait(s).unwrap();
        }
        if s.stop { return; }
        if let Some(id) = s.to_consider.first().copied() {
            let Some(src) = s.sources.get(&id).cloned() else { s.to_consider.remove(0); continue };
            let long_side = s.long_side;
            drop(s);
            let traits = shared.maker.traits(&src.path);
            let original = std::fs::metadata(&src.path).ok();
            let missing = original.is_none();
            let finished = match original {
                Some(m) => Some(shared.cache.join(ProxyCacheKey::file_name(id, &src.file_name, m.len(), long_side))).filter(|p| p.is_file()),
                // The original is offline (moved, on a drive not plugged in): a finished proxy made of it stands in,
                // so editing goes on; relinking the original finds this same proxy again (same name and size).
                None => cache_files(&shared.cache).into_iter()
                    .filter(|n| ProxyCacheKey::belongs(n, id) && !ProxyCacheKey::is_partial(n) && n.ends_with(&format!("-v{}-{long_side}.mov", ProxyPolicy::VERSION)))
                    .map(|n| shared.cache.join(n)).next(),
            };
            let mut s = shared.state.lock().unwrap();
            s.to_consider.retain(|q| *q != id);
            // Still the same file?
            if s.sources.get(&id) != Some(&src) { notify(shared, &mut s); continue; }
            if let Ok(t) = traits { s.traits.insert(id, t); }
            if let Some(path) = finished {
                s.ready.insert(id, path);
                s.statuses.insert(id, ProxyStatus::Ready);
                if missing { s.offline.insert(id); } else { s.offline.remove(&id); }
            } else if traits.is_ok_and(|t| ProxyPolicy::wants_proxy(&t, s.mode)) {
                enqueue(&mut s, id);
            }
            notify(shared, &mut s);
            continue;
        }
        let id = s.queue.remove(0);
        let Some(src) = s.sources.get(&id).cloned() else { s.statuses.remove(&id); continue };
        let cancel = Cancel::new();
        s.running = Some((id, cancel.clone()));
        s.statuses.insert(id, ProxyStatus::Making(0.0));
        let known = s.traits.get(&id).copied();
        let long_side = s.long_side;
        notify(shared, &mut s);
        drop(s);

        let outcome = make_one(shared, id, &src, known, long_side, &cancel);
        let mut s = shared.state.lock().unwrap();
        if s.running.as_ref().is_some_and(|r| r.0 == id) { s.running = None; }
        let still_here = s.sources.get(&id) == Some(&src);
        match outcome {
            Ok(path) if still_here && !cancel.is_cancelled() => {
                s.ready.insert(id, path);
                s.statuses.insert(id, ProxyStatus::Ready);
            }
            Err(e) if still_here && !cancel.is_cancelled() && e != AnalysisError::Cancelled => { s.statuses.insert(id, ProxyStatus::Failed); }
            _ => { if s.status(id).is_busy() { s.statuses.remove(&id); } }
        }
        notify(shared, &mut s);
    }
}

/// Makes one proxy as `….partial.mov`, then gives it its finished name.
fn make_one(shared: &Shared, id: Id, src: &ProxySource, known: Option<VideoTraits>, long_side: u32, cancel: &Cancel) -> AnalysisResult<PathBuf> {
    let traits = match known { Some(t) => t, None => shared.maker.traits(&src.path)? };
    let bytes = std::fs::metadata(&src.path).map_err(|e| AnalysisError::Unreadable(e.to_string()))?.len();
    let finished = shared.cache.join(ProxyCacheKey::file_name(id, &src.file_name, bytes, long_side));
    let partial = shared.cache.join(ProxyCacheKey::partial_name(&ProxyCacheKey::file_name(id, &src.file_name, bytes, long_side)));
    std::fs::create_dir_all(&shared.cache).map_err(|e| AnalysisError::Failed(e.to_string()))?;
    let mut last = 0.0;
    let made = shared.maker.make(&src.path, &traits, long_side, &partial, cancel, &mut |p| {
        // At most a hundred updates a proxy.
        if p - last >= 0.01 || p >= 1.0 {
            last = p;
            let mut s = shared.state.lock().unwrap();
            if s.running.as_ref().is_some_and(|r| r.0 == id) && !cancel.is_cancelled() {
                s.statuses.insert(id, ProxyStatus::Making(p.clamp(0.0, 1.0)));
                notify(shared, &mut s);
            }
        }
    });
    if let Err(e) = made {
        let _ = std::fs::remove_file(&partial);
        return Err(e);
    }
    if cancel.is_cancelled() {
        let _ = std::fs::remove_file(&partial);
        return Err(AnalysisError::Cancelled);
    }
    let _ = std::fs::remove_file(&finished);
    std::fs::rename(&partial, &finished).map_err(|e| { let _ = std::fs::remove_file(&partial); AnalysisError::Failed(e.to_string()) })?;
    Ok(finished)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    // The Swift tests (Core/Tests/EditorCoreTests/ProxyTests.swift), with the same numbers.

    #[test]
    fn which_media_need_proxies() {
        let t = |w, h, fps, codec, bits: u32, rate: f64| VideoTraits { bits_per_component: bits, bits_per_second: rate, ..VideoTraits::new(w, h, fps, codec) };
        use VideoCodecFamily::*;
        let hd = t(1920, 1080, 30.0, H264, 8, 16e6);
        let hd_portrait = t(1080, 1920, 60.0, Hevc, 8, 20e6);
        let uhd = t(3840, 2160, 30.0, Hevc, 8, 40e6);
        let hd120 = t(1920, 1080, 120.0, Hevc, 8, 0.0);
        let hdr = t(1920, 1080, 30.0, Hevc, 10, 0.0);
        let prores = t(1920, 1080, 25.0, Prores, 8, 0.0);
        let fat_hevc = t(1920, 1080, 30.0, Hevc, 8, 80e6);
        let small = t(1280, 720, 30.0, H264, 8, 0.0);
        let hfr720 = t(1280, 720, 120.0, H264, 8, 0.0);
        assert!(!ProxyPolicy::is_heavy(&hd));
        assert!(!ProxyPolicy::is_heavy(&hd_portrait));
        for heavy in [uhd, hd120, hdr, prores, fat_hevc] { assert!(ProxyPolicy::is_heavy(&heavy), "{heavy:?}"); }
        assert!(!ProxyPolicy::is_heavy(&hfr720));
        for x in [hd, uhd, hdr, small] { assert!(!ProxyPolicy::wants_proxy(&x, ProxyMode::Off)); }
        assert!(ProxyPolicy::wants_proxy(&uhd, ProxyMode::Auto));
        assert!(!ProxyPolicy::wants_proxy(&hd, ProxyMode::Auto));
        assert!(ProxyPolicy::wants_proxy(&hd, ProxyMode::Always));
        assert!(!ProxyPolicy::wants_proxy(&small, ProxyMode::Always));
        assert!(!ProxyPolicy::wants_proxy(&VideoTraits::new(0, 0, 30.0, H264), ProxyMode::Always));
        assert!(ProxyMode::Auto.uses_proxies() && !ProxyMode::Off.uses_proxies());
    }

    #[test]
    fn proxy_size_keeps_shape_and_is_even() {
        assert_eq!(ProxyPolicy::proxy_size(3840, 2160, 1280), (1280, 720));
        assert_eq!(ProxyPolicy::proxy_size(2160, 3840, 1280), (720, 1280));
        assert_eq!(ProxyPolicy::proxy_size(3840, 2160, 960), (960, 540));
        let dci = ProxyPolicy::proxy_size(4096, 2160, 1280);
        assert_eq!(dci.0, 1280);
        assert_eq!(dci.1 % 2, 0);
        assert!((dci.0 as f64 / dci.1 as f64 - 4096.0 / 2160.0).abs() < 0.01);
        assert_eq!(ProxyPolicy::proxy_size(640, 480, 1280), (640, 480));
        assert_eq!(ProxyPolicy::proxy_size(0, 480, 1280), (0, 0));
        assert_eq!(ProxyPolicy::key_frame_interval(30.0), 15);
        assert_eq!(ProxyPolicy::key_frame_interval(0.0), 15);
        assert_eq!(ProxyPolicy::key_frame_interval(1.0), 1);
        assert!((2_000_000..=12_000_000).contains(&ProxyPolicy::proxy_bits_per_second(1280, 720, 30.0)));
        assert_eq!(ProxyPolicy::proxy_bits_per_second(1280, 720, 240.0), 12_000_000);
    }

    #[test]
    fn cache_keys() {
        let id = Id::parse("11111111-2222-3333-4444-555555555555").unwrap();
        let name = ProxyCacheKey::file_name(id, "A.mov", 1000, 1280);
        assert_eq!(name, ProxyCacheKey::file_name(id, "A.mov", 1000, 1280));
        assert_eq!(ProxyCacheKey::fingerprint(""), "cbf29ce484222325");
        assert_eq!(ProxyCacheKey::fingerprint("a"), "af63dc4c8601ec8c");
        assert!(name.starts_with("11111111-2222-3333-4444-555555555555-"));
        assert!(name.ends_with("-v1-1280.mov"));
        // The same name the iPad gives the same file.
        assert_eq!(name, format!("11111111-2222-3333-4444-555555555555-{}-v1-1280.mov", ProxyCacheKey::fingerprint("A.mov|1000")));
        assert_ne!(name, ProxyCacheKey::file_name(id, "B.mov", 1000, 1280));
        assert_ne!(name, ProxyCacheKey::file_name(id, "A.mov", 1001, 1280));
        assert_ne!(name, ProxyCacheKey::file_name(id, "A.mov", 1000, 960));
        assert_ne!(name, ProxyCacheKey::file_name(Id::new(), "A.mov", 1000, 1280));
        let partial = ProxyCacheKey::partial_name(&name);
        assert!(ProxyCacheKey::is_partial(&partial) && !ProxyCacheKey::is_partial(&name));
        assert!(ProxyCacheKey::belongs(&partial, id) && !ProxyCacheKey::belongs(&name, Id::new()));
        assert_eq!(ProxyCacheKey::media_id(&name), Some(id));
        assert_eq!(ProxyCacheKey::media_id(&partial), Some(id));
        assert_eq!(ProxyCacheKey::media_id("thumbs.db"), None);
        assert_eq!(serde_json::to_value(ProxyMode::Always).unwrap(), "always");
    }

    /// Writes a small file for each proxy, slowly enough to be cancelled; files named "bad" fail.
    struct FakeMaker { made: AtomicUsize, delay_ms: u64 }

    impl ProxyMaker for FakeMaker {
        fn traits(&self, source: &Path) -> AnalysisResult<VideoTraits> {
            let big = source.to_string_lossy().contains("4k");
            Ok(VideoTraits::new(if big { 3840 } else { 1920 }, if big { 2160 } else { 1080 }, 30.0, VideoCodecFamily::Hevc))
        }
        fn make(&self, source: &Path, _: &VideoTraits, _: u32, destination: &Path, cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
            if source.to_string_lossy().contains("bad") { return Err(AnalysisError::Unreadable("bad".into())); }
            std::fs::write(destination, b"partial").unwrap();
            for i in 0..10 {
                cancel.check()?;
                std::thread::sleep(std::time::Duration::from_millis(self.delay_ms));
                progress(i as f64 / 10.0);
            }
            self.made.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }

    fn folder(name: &str) -> PathBuf {
        let f = std::env::temp_dir().join(format!("destinova-proxies-{name}-{}", Id::new()));
        std::fs::create_dir_all(&f).unwrap();
        f
    }

    #[test]
    fn the_manager_makes_heavy_ones_one_at_a_time_and_finds_them_again() {
        let media = folder("media");
        let cache = folder("cache");
        let mut sources = vec![];
        for name in ["4k-a.mov", "hd.mov", "4k-b.mov", "4k-bad.mov"] {
            std::fs::write(media.join(name), name.as_bytes()).unwrap();
            sources.push(ProxySource { id: Id::new(), file_name: name.into(), path: media.join(name) });
        }
        let maker = Arc::new(FakeMaker { made: AtomicUsize::new(0), delay_ms: 1 });
        let manager = ProxyManager::new(cache.clone(), maker.clone(), ProxyMode::Auto);
        let woken = Arc::new(AtomicUsize::new(0));
        let w = woken.clone();
        manager.set_waker(Arc::new(move || { w.fetch_add(1, Ordering::SeqCst); }));
        manager.set_sources(sources.clone());
        manager.wait_idle();
        assert_eq!(maker.made.load(Ordering::SeqCst), 2);
        assert!(manager.status(sources[0].id).is_ready() && manager.status(sources[2].id).is_ready());
        assert_eq!(manager.status(sources[1].id), ProxyStatus::None, "1920 × 1080 isn't heavy");
        assert_eq!(manager.status(sources[3].id), ProxyStatus::Failed);
        assert!(woken.load(Ordering::SeqCst) > 0);
        let file = manager.preview_file(sources[0].id).unwrap();
        assert_eq!(file.file_name().unwrap().to_string_lossy(), ProxyCacheKey::file_name(sources[0].id, "4k-a.mov", 8, 1280));
        assert!(!cache_files(&cache).iter().any(|n| ProxyCacheKey::is_partial(n)));
        // Off: the preview reads the originals.
        manager.set_mode(ProxyMode::Off);
        assert_eq!(manager.preview_file(sources[0].id), None);
        // "Always" wants the HD one too.
        manager.set_mode(ProxyMode::Always);
        manager.wait_idle();
        assert!(manager.status(sources[1].id).is_ready());
        drop(manager);

        // Opened again: the finished ones are found, nothing is made again.
        let again = ProxyManager::new(cache.clone(), maker.clone(), ProxyMode::Auto);
        again.set_sources(sources.clone());
        again.wait_idle();
        assert_eq!(maker.made.load(Ordering::SeqCst), 3);
        assert!(again.status(sources[0].id).is_ready() && again.status(sources[1].id).is_ready());
        // Removed from the project: forgotten.
        again.set_sources(sources[1..].to_vec());
        assert_eq!(again.status(sources[0].id), ProxyStatus::None);
        // Deleting removes the project's proxies (a forgotten item's proxy stays for the cache's own clean-up).
        again.delete_proxies();
        let left = cache_files(&cache);
        assert!(!left.iter().any(|n| sources[1..].iter().any(|s| ProxyCacheKey::belongs(n, s.id))));
        assert!(left.iter().all(|n| ProxyCacheKey::belongs(n, sources[0].id)));
        let _ = std::fs::remove_dir_all(&media);
        let _ = std::fs::remove_dir_all(&cache);
    }

    #[test]
    fn cancelling_leaves_no_partial_file() {
        let media = folder("media");
        let cache = folder("cache");
        std::fs::write(media.join("4k.mov"), b"x").unwrap();
        let src = ProxySource { id: Id::new(), file_name: "4k.mov".into(), path: media.join("4k.mov") };
        let maker = Arc::new(FakeMaker { made: AtomicUsize::new(0), delay_ms: 30 });
        let manager = ProxyManager::new(cache.clone(), maker, ProxyMode::Auto);
        manager.set_sources(vec![src.clone()]);
        let start = std::time::Instant::now();
        while !matches!(manager.status(src.id), ProxyStatus::Making(_)) && start.elapsed().as_secs() < 5 { std::thread::sleep(std::time::Duration::from_millis(2)); }
        manager.cancel(src.id);
        manager.wait_idle();
        assert_eq!(manager.status(src.id), ProxyStatus::None);
        assert!(cache_files(&cache).is_empty());
        // A partial file left by a closed app is removed and made again.
        let name = ProxyCacheKey::partial_name(&ProxyCacheKey::file_name(src.id, "4k.mov", 1, 1280));
        std::fs::write(cache.join(&name), b"cut short").unwrap();
        drop(manager);
        let maker = Arc::new(FakeMaker { made: AtomicUsize::new(0), delay_ms: 0 });
        let manager = ProxyManager::new(cache.clone(), maker.clone(), ProxyMode::Auto);
        manager.set_sources(vec![src.clone()]);
        manager.wait_idle();
        assert!(manager.status(src.id).is_ready());
        assert!(!cache.join(&name).exists());
        let _ = std::fs::remove_dir_all(&media);
        let _ = std::fs::remove_dir_all(&cache);
    }
}
