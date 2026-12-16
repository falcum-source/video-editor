//! Playing the project's sound through the default speakers (WASAPI, shared mode) and keeping the playback clock.
//!
//! Two threads: the sound thread wakes whenever the sound card wants more, mixes what's already decoded and hands
//! it over; it never touches the disk. The feeder thread opens and decodes the clips' files a little ahead of it,
//! into one lock-free ring per clip. The clock is what the sound card says it has played, so the picture follows
//! what is heard.

use super::com;
use super::sound_file::SoundFile;
use crate::media::audio_fx::{EffectChain, LoudnessMeter};
use crate::media::maths::{self, Gain, MeterAccumulator, Ring, TrackPeaks, Voice, VoiceEffects, VoiceFeed, VoiceKey};
use crate::media::lanes::{LaneMixer, RoutingPlan};
use crate::media::scrub_sound::ScrubFeed;
use crate::media::{AudioLevels, SoundClip, SoundMix};
use editor_core::Time;
use parking_lot::{Condvar, Mutex};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use windows::core::{w, Result};
use windows::Win32::Foundation::{CloseHandle, E_FAIL, HANDLE, WAIT_OBJECT_0};
use windows::Win32::Media::Audio::*;
use windows::Win32::Media::KernelStreaming::{KSDATAFORMAT_SUBTYPE_PCM, WAVE_FORMAT_EXTENSIBLE};
use windows::Win32::Media::Multimedia::{KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, WAVE_FORMAT_IEEE_FLOAT};
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_ALL};
use windows::Win32::System::Threading::{
    AvRevertMmThreadCharacteristics, AvSetMmThreadCharacteristicsW, CreateEventW, GetCurrentThread,
    SetThreadPriority, WaitForSingleObject, THREAD_PRIORITY_TIME_CRITICAL,
};

/// The sound card's buffer: long enough not to stutter when the computer is busy, short enough that edits are
/// heard at once. 100 ns units.
const BUFFER_HNS: i64 = 300_000;
/// Fade at start and stop, so neither clicks.
const RAMP_SECONDS: f32 = 0.005;
/// The feeder keeps this much sound decoded ahead of the sound thread…
const FILL_AHEAD_SECONDS: f64 = 0.75;
/// …in rings this long…
const RING_SECONDS: f64 = 1.5;
/// …and opens a clip's file this long before it is heard.
const OPEN_AHEAD_SECONDS: f64 = 2.0;
/// At most this long to wait for the first sound before starting anyway.
const READY_WAIT: Duration = Duration::from_millis(300);
/// The picture clock moves on smoothly between the sound card's reports, but never by more than this.
const MAX_GLIDE: Duration = Duration::from_millis(50);

struct Control {
    gen: u64,
    playing: bool,
    from: Time,
    clips: Vec<SoundClip>,
    routing: Option<Arc<RoutingPlan>>,
    version: u64,
    /// Scrubbing or shuttling: the sound comes from here, not from the clips, and the clock isn't moved.
    scrub: Option<Arc<ScrubFeed>>,
}

struct Mix {
    gen: u64,
    voices: Vec<(Arc<Voice>, Gain)>,
    /// With routing: the tracks' lanes. Only the sound thread runs it; the feeder locks it briefly to retune.
    lanes: Option<Arc<Mutex<LaneMixer>>>,
}

#[derive(Clone, Copy)]
enum Clock {
    Stopped,
    /// Asked to play; the sound card hasn't started yet.
    Starting { gen: u64, from: Time },
    /// `heard` past `from` had been played by the sound card at `at`.
    Device { gen: u64, from: Time, heard: Time, at: Instant },
    /// No sound card: the system clock from `base` at `at`.
    System { gen: u64, base: Time, at: Instant },
}

impl Clock {
    fn gen(&self) -> Option<u64> {
        match *self {
            Clock::Stopped => None,
            Clock::Starting { gen, .. } | Clock::Device { gen, .. } | Clock::System { gen, .. } => Some(gen),
        }
    }

    fn now(&self) -> Option<Time> {
        match *self {
            Clock::Stopped => None,
            Clock::Starting { from, .. } => Some(from),
            Clock::Device { from, heard, at, .. } => {
                let glide = at.elapsed().min(MAX_GLIDE);
                Some(from + heard + Time::seconds(glide.as_secs_f64()))
            }
            Clock::System { base, at, .. } => Some(base + Time::seconds(at.elapsed().as_secs_f64())),
        }
    }
}

struct ClockState {
    clock: Clock,
    /// The last time given out, so the clock never steps back by the glide's small errors.
    shown: Option<Time>,
}

struct Shared {
    ctl: Mutex<Control>,
    wake: Condvar,
    mix: Mutex<Arc<Mix>>,
    clock: Mutex<ClockState>,
    /// Sound card rate and channels, once a sound card is open.
    format: Mutex<Option<(u32, usize)>>,
    /// The next output frame the sound thread will write, in session `cursor_gen`.
    cursor: AtomicI64,
    cursor_gen: AtomicU64,
    /// The session whose first sound the feeder has decoded.
    ready_gen: AtomicU64,
    levels: [AtomicU32; 2],
    /// What the meters gathered since they were last read; the sound thread only tries the lock.
    meters: Mutex<MeterAccumulator>,
    /// The highest peak since the last reset, linear.
    peak_hold: AtomicU32,
    /// How many tracks the meters report: up to the highest one with sound.
    track_count: AtomicU32,
    quit: AtomicBool,
}

impl Shared {
    fn set_clock(&self, gen: u64, clock: Clock) {
        let mut c = self.clock.lock();
        if c.clock.gen() == Some(gen) { c.clock = clock; }
    }
}

pub struct AudioPlayer {
    shared: Arc<Shared>,
    threads: Vec<JoinHandle<()>>,
}

impl AudioPlayer {
    pub fn new() -> AudioPlayer {
        let shared = Arc::new(Shared {
            ctl: Mutex::new(Control { gen: 0, playing: false, from: Time::ZERO, clips: Vec::new(), routing: None, version: 0, scrub: None }),
            wake: Condvar::new(),
            mix: Mutex::new(Arc::new(Mix { gen: 0, voices: Vec::new(), lanes: None })),
            clock: Mutex::new(ClockState { clock: Clock::Stopped, shown: None }),
            format: Mutex::new(None),
            cursor: AtomicI64::new(0),
            cursor_gen: AtomicU64::new(0),
            ready_gen: AtomicU64::new(0),
            levels: [AtomicU32::new(0), AtomicU32::new(0)],
            meters: Mutex::new(MeterAccumulator::new()),
            peak_hold: AtomicU32::new(0),
            track_count: AtomicU32::new(0),
            quit: AtomicBool::new(false),
        });
        AudioPlayer { shared, threads: Vec::new() }
    }

    /// The threads start with the first play, so an app that never plays never opens the sound card.
    fn start_threads(&mut self) -> bool {
        if !self.threads.is_empty() { return true; }
        let s = self.shared.clone();
        let out = std::thread::Builder::new().name("sound out".into()).spawn(move || out_thread(&s));
        let s = self.shared.clone();
        let feed = std::thread::Builder::new().name("sound feed".into()).spawn(move || feed_thread(&s));
        match (out, feed) {
            (Ok(a), Ok(b)) => {
                self.threads = vec![a, b];
                true
            }
            (a, b) => {
                // Couldn't start both: stop whichever did.
                self.shared.quit.store(true, Ordering::Release);
                self.shared.wake.notify_all();
                for t in [a.ok(), b.ok()].into_iter().flatten() { let _ = t.join(); }
                self.shared.quit.store(false, Ordering::Release);
                false
            }
        }
    }

    pub fn play(&mut self, mix: SoundMix, from: Time) {
        let threads = self.start_threads();
        self.count_tracks(&mix.clips);
        let mut ctl = self.shared.ctl.lock();
        ctl.gen += 1;
        ctl.playing = true;
        ctl.from = from;
        ctl.clips = mix.clips;
        ctl.routing = mix.routing;
        ctl.version += 1;
        ctl.scrub = None;
        let gen = ctl.gen;
        drop(ctl);
        let mut c = self.shared.clock.lock();
        c.shown = None;
        c.clock = if threads { Clock::Starting { gen, from } } else { Clock::System { gen, base: from, at: Instant::now() } };
        drop(c);
        self.shared.wake.notify_all();
    }

    pub fn update(&mut self, mix: SoundMix) {
        let mut ctl = self.shared.ctl.lock();
        if !ctl.playing { return; }
        self.count_tracks(&mix.clips);
        ctl.clips = mix.clips;
        ctl.routing = mix.routing;
        ctl.version += 1;
        drop(ctl);
        self.shared.wake.notify_all();
    }

    /// Plays the sound of scrubbing or shuttling from `feed` until `play` or `stop`; the clock stays stopped (the
    /// picture follows the playhead, not this sound).
    pub fn scrub(&mut self, feed: Arc<ScrubFeed>) {
        let threads = self.start_threads();
        let mut ctl = self.shared.ctl.lock();
        if ctl.playing && ctl.scrub.as_ref().is_some_and(|f| Arc::ptr_eq(f, &feed)) { return; }
        ctl.gen += 1;
        ctl.playing = threads;
        ctl.clips = Vec::new();
        ctl.routing = None;
        ctl.version += 1;
        ctl.scrub = Some(feed);
        drop(ctl);
        *self.shared.clock.lock() = ClockState { clock: Clock::Stopped, shown: None };
        self.shared.wake.notify_all();
    }

    pub fn stop(&mut self) {
        let mut ctl = self.shared.ctl.lock();
        ctl.scrub = None;
        if ctl.playing {
            ctl.playing = false;
            ctl.gen += 1;
        }
        drop(ctl);
        *self.shared.clock.lock() = ClockState { clock: Clock::Stopped, shown: None };
        for l in &self.shared.levels { l.store(0, Ordering::Relaxed); }
        *self.shared.meters.lock() = MeterAccumulator::new();
        self.shared.wake.notify_all();
    }

    fn count_tracks(&self, clips: &[SoundClip]) {
        let n = clips.iter().map(|c| c.meter + 1).max().unwrap_or(0);
        self.shared.track_count.store(n as u32, Ordering::Relaxed);
    }

    pub fn meters(&self) -> AudioLevels {
        if matches!(self.shared.clock.lock().clock, Clock::Stopped) { return AudioLevels::silent(); }
        let n = self.shared.track_count.load(Ordering::Relaxed) as usize;
        self.shared.meters.lock().take(n)
    }

    pub fn peak_hold(&self) -> f64 {
        let p = f32::from_bits(self.shared.peak_hold.load(Ordering::Relaxed)) as f64;
        if p > 0.0 { (20.0 * p.log10()).max(AudioLevels::FLOOR) } else { AudioLevels::FLOOR }
    }

    pub fn reset_peak_hold(&self) { self.shared.peak_hold.store(0, Ordering::Relaxed); }

    pub fn position(&self) -> Option<Time> {
        let mut c = self.shared.clock.lock();
        let now = c.clock.now()?;
        let shown = c.shown.map_or(now, |s| s.max(now));
        c.shown = Some(shown);
        Some(shown)
    }

    pub fn levels(&self) -> (f32, f32) {
        if matches!(self.shared.clock.lock().clock, Clock::Stopped) { return (0.0, 0.0); }
        let l = |i: usize| f32::from_bits(self.shared.levels[i].load(Ordering::Relaxed));
        (l(0), l(1))
    }
}

impl Drop for AudioPlayer {
    fn drop(&mut self) {
        self.shared.ctl.lock().playing = false;
        self.shared.quit.store(true, Ordering::Release);
        self.shared.wake.notify_all();
        for t in self.threads.drain(..) { let _ = t.join(); }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The sound thread
// ---------------------------------------------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq)]
enum SampleFormat { F32, I16, I32 }

/// The open sound card.
struct Device {
    client: IAudioClient,
    render: IAudioRenderClient,
    clock: IAudioClock,
    clock_hz: u64,
    event: HANDLE,
    buffer_frames: u32,
    rate: u32,
    channels: usize,
    block: usize,
    format: SampleFormat,
}

impl Drop for Device {
    fn drop(&mut self) {
        // SAFETY: stopping a client we own (harmless if already stopped) and closing our own event.
        unsafe {
            let _ = self.client.Stop();
            let _ = CloseHandle(self.event);
        }
    }
}

/// Frees the mix format Windows allocated.
struct TaskMem(*mut WAVEFORMATEX);
impl Drop for TaskMem {
    fn drop(&mut self) {
        // SAFETY: the pointer came from GetMixFormat, which allocates with CoTaskMemAlloc.
        unsafe { CoTaskMemFree(Some(self.0 as *const _)) }
    }
}

/// Set when the speakers chosen in Preferences change.
static OUTPUT_CHANGED: AtomicBool = AtomicBool::new(false);

/// Tells the player to open the speakers Preferences now names, when playback next starts.
pub fn output_changed() { OUTPUT_CHANGED.store(true, Ordering::Release); }

impl Device {
    fn open() -> Result<Device> {
        com::ensure();
        // SAFETY: standard WASAPI set-up; the mix format is read without assuming alignment and freed after use.
        unsafe {
            let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            // The speakers chosen in Preferences; the default ones when none is chosen or it isn't there any more.
            let chosen = crate::prefs::get().audio_output.filter(|id| !id.is_empty());
            let endpoint = match chosen.and_then(|id| {
                let wide: Vec<u16> = id.encode_utf16().chain(Some(0)).collect();
                devices.GetDevice(windows::core::PCWSTR(wide.as_ptr())).ok()
            }) {
                Some(device) => device,
                None => devices.GetDefaultAudioEndpoint(eRender, eConsole)?,
            };
            let client: IAudioClient = endpoint.Activate(CLSCTX_ALL, None)?;
            let mix = TaskMem(client.GetMixFormat()?);
            if mix.0.is_null() { return Err(E_FAIL.into()); }
            let wf: WAVEFORMATEX = std::ptr::read_unaligned(mix.0);
            let (tag, channels, rate, bits, block, extra) =
                (wf.wFormatTag as u32, wf.nChannels as usize, wf.nSamplesPerSec, wf.wBitsPerSample, wf.nBlockAlign as usize, wf.cbSize);
            let (float, pcm) = if tag == WAVE_FORMAT_EXTENSIBLE && extra >= 22 {
                let ext: WAVEFORMATEXTENSIBLE = std::ptr::read_unaligned(mix.0 as *const WAVEFORMATEXTENSIBLE);
                let sub = ext.SubFormat;
                (sub == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, sub == KSDATAFORMAT_SUBTYPE_PCM)
            } else {
                (tag == WAVE_FORMAT_IEEE_FLOAT, tag == WAVE_FORMAT_PCM)
            };
            let format = match (float, pcm, bits) {
                (true, _, 32) => SampleFormat::F32,
                (_, true, 16) => SampleFormat::I16,
                (_, true, 32) => SampleFormat::I32,
                _ => return Err(E_FAIL.into()),
            };
            let bytes = (bits / 8) as usize;
            if channels == 0 || rate == 0 || block < channels * bytes { return Err(E_FAIL.into()); }
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, BUFFER_HNS, 0, mix.0, None)?;
            let event = CreateEventW(None, false, false, None)?;
            let device = (|| -> Result<(IAudioRenderClient, IAudioClock, u64, u32)> {
                client.SetEventHandle(event)?;
                let buffer_frames = client.GetBufferSize()?;
                let render: IAudioRenderClient = client.GetService()?;
                let clock: IAudioClock = client.GetService()?;
                let clock_hz = clock.GetFrequency()?.max(1);
                Ok((render, clock, clock_hz, buffer_frames))
            })();
            match device {
                Ok((render, clock, clock_hz, buffer_frames)) => Ok(Device {
                    client,
                    render,
                    clock,
                    clock_hz,
                    event,
                    buffer_frames,
                    rate,
                    channels,
                    block,
                    format,
                }),
                Err(e) => {
                    let _ = CloseHandle(event);
                    Err(e)
                }
            }
        }
    }

    /// Output frames the sound card has played since the last reset.
    fn heard_frames(&self, written: i64) -> i64 {
        let mut pos = 0u64;
        // SAFETY: plain getter with a live out-pointer.
        match unsafe { self.clock.GetPosition(&mut pos, None) } {
            Ok(()) => (pos as u128 * self.rate as u128 / self.clock_hz as u128) as i64,
            // Fall back on what was written minus what's still queued.
            Err(_) => written - unsafe { self.client.GetCurrentPadding() }.unwrap_or(0) as i64,
        }
    }

    /// Hands `samples` (interleaved floats, `channels` per frame) to the sound card.
    fn write(&self, samples: &[f32]) -> Result<()> {
        let frames = samples.len() / self.channels;
        if frames == 0 { return Ok(()); }
        // SAFETY: the sound card's buffer holds `frames * block` bytes until ReleaseBuffer.
        unsafe {
            let ptr = self.render.GetBuffer(frames as u32)?;
            if ptr.is_null() { return Err(E_FAIL.into()); }
            let out = std::slice::from_raw_parts_mut(ptr, frames * self.block);
            for (f, frame) in samples.chunks_exact(self.channels).enumerate() {
                let o = &mut out[f * self.block..(f + 1) * self.block];
                for (c, &s) in frame.iter().enumerate() {
                    match self.format {
                        SampleFormat::F32 => o[c * 4..c * 4 + 4].copy_from_slice(&s.to_le_bytes()),
                        SampleFormat::I16 => {
                            let v = (s.clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                            o[c * 2..c * 2 + 2].copy_from_slice(&v.to_le_bytes());
                        }
                        SampleFormat::I32 => {
                            let v = (s.clamp(-1.0, 1.0) as f64 * i32::MAX as f64) as i32;
                            o[c * 4..c * 4 + 4].copy_from_slice(&v.to_le_bytes());
                        }
                    }
                }
            }
            self.render.ReleaseBuffer(frames as u32, 0)
        }
    }
}

/// Asks Windows to treat this thread as real-time sound work (fewer gaps when the computer is busy).
struct ProAudio(Option<HANDLE>);
impl ProAudio {
    fn enter() -> ProAudio {
        let mut index = 0u32;
        // SAFETY: MMCSS registration of the current thread; reverted on drop.
        let h = unsafe { AvSetMmThreadCharacteristicsW(w!("Pro Audio"), &mut index) }.ok();
        if h.is_none() {
            // SAFETY: plain priority change of the current thread.
            let _ = unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL) };
        }
        ProAudio(h)
    }
}
impl Drop for ProAudio {
    fn drop(&mut self) {
        if let Some(h) = self.0 {
            // SAFETY: reverts the registration made in `enter`.
            let _ = unsafe { AvRevertMmThreadCharacteristics(h) };
        }
    }
}

fn out_thread(shared: &Shared) {
    com::ensure();
    let _pro = ProAudio::enter();
    let mut device: Option<Device> = None;
    let mut failed_at: Option<Instant> = None;
    loop {
        // Wait for something to play.
        let (gen, from, scrub) = {
            let mut ctl = shared.ctl.lock();
            loop {
                if shared.quit.load(Ordering::Acquire) { return; }
                if ctl.playing { break (ctl.gen, ctl.from, ctl.scrub.clone()); }
                shared.wake.wait_for(&mut ctl, Duration::from_secs(1));
            }
        };
        // New speakers chosen in Preferences: the old ones are let go and the new ones opened for this playback.
        if OUTPUT_CHANGED.swap(false, Ordering::AcqRel) { device = None; failed_at = None; }
        if device.is_none() && failed_at.is_none_or(|at| at.elapsed() > Duration::from_secs(2)) {
            device = Device::open().ok();
            if device.is_none() { failed_at = Some(Instant::now()); }
            *shared.format.lock() = device.as_ref().map(|d| (d.rate, d.channels));
        }
        let lost_at = match device.as_ref() {
            Some(d) => match play_session(shared, d, gen, from, scrub.as_deref()) {
                Ok(()) => continue,
                Err(_) => {
                    // The sound card went away (unplugged, switched): carry on with the system clock.
                    device = None;
                    *shared.format.lock() = None;
                    failed_at = Some(Instant::now());
                    shared.clock.lock().clock.now().unwrap_or(from)
                }
            },
            None => from,
        };
        if scrub.is_none() { shared.set_clock(gen, Clock::System { gen, base: lost_at, at: Instant::now() }); }
        // Without sound, wait for the next play or stop.
        let mut ctl = shared.ctl.lock();
        while ctl.gen == gen && !shared.quit.load(Ordering::Acquire) {
            shared.wake.wait_for(&mut ctl, Duration::from_millis(500));
        }
    }
}

/// Plays one session (from a play to the next play or stop). Err when the sound card stops working.
fn play_session(shared: &Shared, dev: &Device, gen: u64, from: Time, scrub: Option<&ScrubFeed>) -> Result<()> {
    let ch = dev.channels;
    // Give the feeder a moment to decode the first sound, so playback doesn't start with a gap. The clock waits
    // at `from` meanwhile, and so does the picture.
    let asked = Instant::now();
    while scrub.is_none() && shared.ready_gen.load(Ordering::Acquire) != gen && asked.elapsed() < READY_WAIT {
        if shared.ctl.lock().gen != gen || shared.quit.load(Ordering::Acquire) { return Ok(()); }
        std::thread::sleep(Duration::from_millis(2));
    }
    shared.cursor.store(0, Ordering::Release);
    shared.cursor_gen.store(gen, Ordering::Release);
    // SAFETY: the client is stopped here; Reset clears what an earlier session left queued.
    unsafe { dev.client.Reset()? };
    let step = 1.0 / (dev.rate as f32 * RAMP_SECONDS);
    let decay_per_frame = (-1.0 / (dev.rate as f64 * 0.3)).exp();
    let mut level = 0.0f32;
    let mut target = 1.0f32;
    let mut cursor = 0i64;
    let mut mix = Arc::new(Mix { gen, voices: Vec::new(), lanes: None });
    let mut buf: Vec<f32> = Vec::new();
    let mut scratch: Vec<f32> = Vec::new();
    // The momentary loudness, measured on what is played (no history, no true peak: cheap enough for this thread).
    let mut loudness = LoudnessMeter::new(dev.rate as f64, ch, false, false);
    let mut started = false;
    let mut ending: Option<Instant> = None;
    loop {
        if let Some(m) = shared.mix.try_lock() {
            if m.gen == gen { mix = m.clone(); }
        }
        {
            let ctl = shared.ctl.lock();
            if ctl.gen != gen || !ctl.playing || shared.quit.load(Ordering::Acquire) { target = 0.0; }
        }
        // SAFETY: plain getter.
        let padding = unsafe { dev.client.GetCurrentPadding()? };
        if target == 0.0 && level == 0.0 {
            // The fade-out is queued: let it play out (briefly), then stop.
            let at = *ending.get_or_insert_with(Instant::now);
            if padding == 0 || at.elapsed() > Duration::from_millis(80) {
                // SAFETY: stopping our own client.
                unsafe { dev.client.Stop()? };
                return Ok(());
            }
        }
        let free = dev.buffer_frames.saturating_sub(padding) as usize;
        if free > 0 {
            buf.clear();
            buf.resize(free * ch, 0.0);
            let mut track_peaks = TrackPeaks::new();
            if let Some(feed) = scrub {
                feed.fill(&mut buf, ch, dev.rate);
            } else {
                let mut lanes = mix.lanes.as_ref().map(|l| l.lock());
                maths::mix_block(&mix.voices, from, dev.rate, ch, cursor, &mut buf, &mut scratch, &mut track_peaks, lanes.as_deref_mut());
                drop(lanes);
            }
            maths::apply_ramp(&mut buf, ch, &mut level, target, step);
            loudness.process(&buf);
            if let Some(mut m) = shared.meters.try_lock() { m.add(&buf, ch, loudness.momentary_power(), &track_peaks); }
            dev.write(&buf)?;
            cursor += free as i64;
            shared.cursor.store(cursor, Ordering::Release);
            let (l, r) = maths::peaks(&buf, ch);
            let decay = decay_per_frame.powi(free as i32) as f32;
            for (slot, peak) in shared.levels.iter().zip([l, r]) {
                let old = f32::from_bits(slot.load(Ordering::Relaxed));
                slot.store(peak.max(old * decay).to_bits(), Ordering::Relaxed);
            }
            let held = f32::from_bits(shared.peak_hold.load(Ordering::Relaxed));
            if l.max(r) > held { shared.peak_hold.store(l.max(r).to_bits(), Ordering::Relaxed); }
        }
        if !started {
            // SAFETY: starting our own client after its buffer was filled.
            unsafe { dev.client.Start()? };
            started = true;
        }
        if target > 0.0 && scrub.is_none() {
            let heard = maths::time_of_frame(Time::ZERO, dev.heard_frames(cursor), dev.rate);
            shared.set_clock(gen, Clock::Device { gen, from, heard, at: Instant::now() });
        }
        // SAFETY: waiting on our own event; the timeout keeps the thread responsive if the card goes quiet.
        let woke = unsafe { WaitForSingleObject(dev.event, 200) };
        if woke != WAIT_OBJECT_0 && started {
            // No call from the sound card for 200 ms: check that it still answers.
            unsafe { dev.client.GetCurrentPadding()? };
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The feeder thread
// ---------------------------------------------------------------------------------------------------------------

/// A clip of the current session.
struct Plan {
    clip: SoundClip,
    key: VoiceKey,
    gain: Gain,
    first: i64,
    end: i64,
    voice: Option<Feeding>,
    /// Its file couldn't be opened: stays silent.
    failed: bool,
}

struct Feeding {
    voice: Arc<Voice>,
    feed: VoiceFeed,
    file: SoundFile,
    ended: bool,
}

impl Plan {
    fn new(clip: SoundClip, from: Time, rate: u32) -> Plan {
        let (first, end) = maths::clip_frames(&clip, from, rate);
        Plan { key: VoiceKey::of(&clip), gain: Gain::of(&clip), first, end, clip, voice: None, failed: false }
    }

    /// Opens the clip's file and lines it up with output frame `start`.
    fn begin(&mut self, start: i64, from: Time, rate: u32, ch: usize) {
        let start = start.max(self.first);
        let source = maths::source_seconds_at(&self.clip, maths::time_of_frame(from, start, rate));
        let opened = SoundFile::open(&self.clip.path, rate, ch).and_then(|mut f| {
            if source > 0.01 { f.seek(source)?; }
            Ok(f)
        });
        match opened {
            Ok(file) => {
                let ring = Ring::new(ch, (rate as f64 * RING_SECONDS) as usize);
                let effects = parking_lot::Mutex::new(effects_for(&self.clip, rate, ch));
                self.voice = Some(Feeding {
                    voice: Arc::new(Voice { start_frame: start, end_frame: self.end, ring, effects, censors: self.clip.censors.to_vec() }),
                    feed: VoiceFeed::new(ch, rate, self.clip.speed, source, self.end - start),
                    file,
                    ended: false,
                });
            }
            Err(_) => self.failed = true,
        }
    }

    /// Decodes until the ring holds sound up to `until`.
    fn fill(&mut self, until: i64, tmp: &mut Vec<f32>) {
        let Some(f) = self.voice.as_mut() else { return };
        for _ in 0..256 {
            let fed = f.voice.fed_until();
            let room = f.voice.ring.free();
            if fed >= until || room == 0 || f.feed.finished() { return; }
            tmp.clear();
            let made = f.feed.pull(tmp, room.min((until - fed) as usize));
            if made > 0 {
                f.voice.ring.push(tmp);
                continue;
            }
            if f.ended { return; }
            match f.file.read() {
                Ok(Some(chunk)) => f.feed.push(chunk.seconds, &chunk.samples, f.file.channels, f.file.rate),
                // The end of the file, or a damaged part: the rest of the clip is silent.
                Ok(None) | Err(_) => f.ended = true,
            }
        }
    }
}

/// A clip's effect chain at the sound card's rate (None without effects). Made here, off the sound thread,
/// because it allocates.
fn effects_for(clip: &SoundClip, rate: u32, ch: usize) -> Option<VoiceEffects> {
    let fx = clip.effects.as_ref()?;
    Some(VoiceEffects { chain: EffectChain::new(&fx.effects, rate, ch), clip: fx.clone() })
}

/// After an edit while playing: new settings go into the running chain (keeping its reverb tails and filter
/// memory); a change of effects makes a new one.
fn refresh_effects(plan: &Plan, rate: u32, ch: usize) {
    let Some(f) = plan.voice.as_ref() else { return };
    let mut slot = f.voice.effects.lock();
    if let (Some(old), Some(new)) = (slot.as_mut(), plan.clip.effects.as_ref()) {
        if Arc::ptr_eq(&old.clip, new) { return; }
        if old.chain.retune(&new.effects) {
            old.clip = new.clone();
            return;
        }
    }
    *slot = effects_for(&plan.clip, rate, ch);
}

fn publish(shared: &Shared, gen: u64, plans: &[Plan], lanes: &Option<Arc<Mutex<LaneMixer>>>) {
    let voices = plans.iter().filter_map(|p| p.voice.as_ref().map(|f| (f.voice.clone(), p.gain.clone()))).collect();
    *shared.mix.lock() = Arc::new(Mix { gen, voices, lanes: lanes.clone() });
}

/// The lanes for a new routing: the running ones retuned when only settings changed (keeping reverb tails), else
/// new ones. Made here, off the sound thread. The sound card's buffer is far under a second.
fn lanes_for(old: &Option<Arc<Mutex<LaneMixer>>>, plan: Option<Arc<RoutingPlan>>, rate: u32, ch: usize) -> Option<Arc<Mutex<LaneMixer>>> {
    let plan = plan?;
    if let Some(old) = old {
        let mut m = old.lock();
        if Arc::ptr_eq(m.plan(), &plan) || **m.plan() == *plan || m.retune(plan.clone()) { return Some(old.clone()); }
    }
    Some(Arc::new(Mutex::new(LaneMixer::new(plan, rate, ch, rate as usize))))
}

fn feed_thread(shared: &Shared) {
    com::ensure();
    let mut plans: Vec<Plan> = Vec::new();
    let mut lanes: Option<Arc<Mutex<LaneMixer>>> = None;
    let (mut my_gen, mut my_version) = (0u64, 0u64);
    let mut tmp = Vec::new();
    loop {
        if shared.quit.load(Ordering::Acquire) { return; }
        let format = *shared.format.lock();
        let (gen, playing, from, version, clips, routing) = {
            let mut ctl = shared.ctl.lock();
            if !ctl.playing || format.is_none() || ctl.scrub.is_some() {
                if !plans.is_empty() {
                    plans.clear();
                    lanes = None;
                    publish(shared, ctl.gen, &plans, &lanes);
                }
                my_gen = 0;
                // Wait for a play (or, while playing without a sound card yet, check again soon).
                let wait = if ctl.playing && ctl.scrub.is_none() { Duration::from_millis(10) } else { Duration::from_secs(1) };
                shared.wake.wait_for(&mut ctl, wait);
                continue;
            }
            let changed = ctl.gen != my_gen || ctl.version != my_version;
            let routing = ctl.routing.clone();
            (ctl.gen, ctl.playing, ctl.from, ctl.version, if changed { Some(ctl.clips.clone()) } else { None }, routing)
        };
        let Some((rate, ch)) = format else { continue };
        if !playing { continue; }
        let mut changed = false;
        if gen != my_gen {
            plans = clips.unwrap_or_default().into_iter().map(|c| Plan::new(c, from, rate)).collect();
            // A new start: fresh lanes, so no reverb tail from before the jump.
            lanes = lanes_for(&None, routing, rate, ch);
            (my_gen, my_version) = (gen, version);
            changed = true;
        } else if let Some(new) = clips {
            // An edit while playing: keep the clips whose sound is unchanged (their volume and fades may change),
            // drop the removed ones, add the new ones.
            let mut old: Vec<Option<Plan>> = std::mem::take(&mut plans).into_iter().map(Some).collect();
            for c in new {
                let key = VoiceKey::of(&c);
                let kept = old.iter_mut().find(|p| p.as_ref().is_some_and(|p| p.key == key)).and_then(Option::take);
                plans.push(match kept {
                    Some(mut p) => {
                        p.gain = Gain::of(&c);
                        p.clip = c;
                        refresh_effects(&p, rate, ch);
                        p
                    }
                    None => Plan::new(c, from, rate),
                });
            }
            lanes = lanes_for(&lanes, routing, rate, ch);
            my_version = version;
            changed = true;
        }
        let cursor = if shared.cursor_gen.load(Ordering::Acquire) == gen { shared.cursor.load(Ordering::Acquire) } else { 0 };
        let open_ahead = (rate as f64 * OPEN_AHEAD_SECONDS) as i64;
        let fill_until = cursor + (rate as f64 * FILL_AHEAD_SECONDS) as i64;
        for p in plans.iter_mut() {
            if p.end <= cursor || p.failed || p.first > cursor + open_ahead { continue; }
            if p.voice.is_none() {
                p.begin(cursor, from, rate, ch);
                changed = true;
            }
            p.fill(fill_until, &mut tmp);
        }
        // Clips already heard to the end are let go.
        let before = plans.len();
        plans.retain(|p| p.end > cursor);
        changed |= plans.len() != before;
        if changed { publish(shared, gen, &plans, &lanes); }
        shared.ready_gen.store(gen, Ordering::Release);
        let mut ctl = shared.ctl.lock();
        if ctl.gen == my_gen && ctl.version == my_version { shared.wake.wait_for(&mut ctl, Duration::from_millis(5)); }
    }
}
