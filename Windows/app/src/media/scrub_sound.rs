//! Sound while scrubbing and shuttling, as in Premiere: dragging the playhead plays a short grain of sound at
//! wherever it is; J and L at 2×, 4× and 8× (and backwards, and K with J or L for slow motion) play the sound at
//! that speed, either sped up as it is (higher, like a tape) or with its pitch kept (short overlapping pieces of the
//! sound at normal speed, taken further apart); backwards plays it backwards.
//!
//! The timeline's sound around the playhead is mixed (as the export mixes it, `mix::OfflineMix`) into a window of
//! a few seconds on a thread of its own, ahead in the direction the playhead moves; the sound card's thread reads
//! the window at the speed asked (`Voice::fill`). Nothing here needs the sound card, so it is tested anywhere.

#![cfg_attr(not(windows), allow(dead_code))]

use super::mix::{OfflineMix, OpenSound, SoundSource, FLICKS_PER_SAMPLE, SAMPLE_RATE};
use editor_core::{Project, Time};
use parking_lot::{Condvar, Mutex};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// How shuttling at speeds other than 1× sounds (Preferences).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShuttleSound {
    /// Pieces of the sound at its own pitch.
    #[default]
    KeepPitch,
    /// Sped up as it is: higher when faster, lower when slower.
    Plain,
}

impl ShuttleSound {
    pub const ALL: [ShuttleSound; 2] = [ShuttleSound::KeepPitch, ShuttleSound::Plain];
    pub fn title(self) -> &'static str {
        match self { ShuttleSound::KeepPitch => "Keep the pitch", ShuttleSound::Plain => "Sped up (higher pitch)" }
    }
}

/// One scrub grain: about the length of Premiere's.
const GRAIN: f64 = 0.07;
/// Its fade in and out.
const GRAIN_FADE: f64 = 0.01;
/// The pieces pitch-kept shuttling is made of (overlapping by half).
const PIECE: f64 = 0.04;
/// The window of mixed sound, and how much of it is kept ahead of where the sound is read.
const WINDOW: f64 = 4.0;
const MARGIN: f64 = 1.0;

/// Mixed sound of the timeline from 48 kHz frame `start`, stereo.
pub struct Window {
    pub start: i64,
    pub samples: Vec<f32>,
}

impl Window {
    fn end(&self) -> i64 { self.start + (self.samples.len() / 2) as i64 }

    /// Whether frames `a..b` are inside it.
    fn covers(&self, a: f64, b: f64) -> bool { a >= self.start as f64 && b <= self.end() as f64 }

    /// The sound at fractional frame `f` (between two frames, a straight line between them); silence outside.
    fn at(&self, f: f64) -> (f32, f32) {
        let i = f.floor();
        let k = i as i64 - self.start;
        let n = (self.samples.len() / 2) as i64;
        if k < 0 || k >= n { return (0.0, 0.0); }
        let (l0, r0) = (self.samples[k as usize * 2], self.samples[k as usize * 2 + 1]);
        if k + 1 >= n { return (l0, r0); }
        let (l1, r1) = (self.samples[k as usize * 2 + 2], self.samples[k as usize * 2 + 3]);
        let x = (f - i) as f32;
        (l0 + (l1 - l0) * x, r0 + (r1 - r0) * x)
    }
}

/// A grain or piece being played: where in the timeline it started (48 kHz frames), how far it has gone (output
/// frames), its length (output frames) and which way it reads.
#[derive(Clone, Copy, Debug)]
struct Grain {
    from: f64,
    age: usize,
    len: usize,
    back: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Mode {
    Quiet,
    /// Scrubbing: a grain at `at` each time the playhead moves there.
    Scrub,
    Shuttle { rate: f64, sound: ShuttleSound },
}

/// What the sound card's thread plays: the state of scrubbing or shuttling.
pub struct Voice {
    mode: Mode,
    /// Where the sound is read now, in 48 kHz frames of the timeline.
    pos: f64,
    /// A grain asked for (scrubbing) and not started yet, and where the last one started.
    asked: Option<f64>,
    last: Option<f64>,
    grains: Vec<Grain>,
    /// Output frames until the next piece starts (pitch-kept shuttling).
    next_piece: usize,
}

impl Default for Voice {
    fn default() -> Self { Voice { mode: Mode::Quiet, pos: 0.0, asked: None, last: None, grains: vec![], next_piece: 0 } }
}

fn frame_of(t: Time) -> f64 { t.0 as f64 / FLICKS_PER_SAMPLE as f64 }

/// A raised-cosine fade over `fade` frames at both ends of `len`.
fn envelope(age: usize, len: usize, fade: usize) -> f32 {
    let fade = fade.max(1).min(len / 2);
    let edge = age.min(len.saturating_sub(age + 1));
    if edge >= fade { 1.0 } else { (0.5 - 0.5 * (std::f64::consts::PI * edge as f64 / fade as f64).cos()) as f32 }
}

impl Voice {
    /// A grain at `t` (dragging the playhead): played when the one before is half through, so dragging on plays
    /// grains one after another; the same place twice plays nothing new (the playhead stopped).
    pub fn scrub(&mut self, t: Time) {
        if self.mode != Mode::Scrub { self.grains.clear(); self.last = None; }
        self.mode = Mode::Scrub;
        let f = frame_of(t);
        if self.last.is_some_and(|l| (l - f).abs() < 1.0) { return; }
        self.asked = Some(f);
        self.pos = f;
    }

    /// Shuttling at `rate` (negative: backwards) from about `t`: the sound goes on from where it is read unless
    /// the playhead is somewhere else (a jump, or drift of more than a few frames).
    pub fn shuttle(&mut self, rate: f64, sound: ShuttleSound, t: Time) {
        let f = frame_of(t);
        let mode = Mode::Shuttle { rate, sound };
        if self.mode != mode {
            self.grains.clear();
            self.next_piece = 0;
            self.pos = f;
        } else if (self.pos - f).abs() > 0.15 * SAMPLE_RATE as f64 {
            self.pos = f;
        }
        self.mode = mode;
    }

    pub fn quiet(&mut self) { *self = Voice::default(); }

    /// Where it reads now (the window is kept around it), and which way it is going.
    fn reading(&self) -> Option<(f64, f64)> {
        match self.mode {
            Mode::Quiet => None,
            Mode::Scrub => Some((self.pos, 0.0)),
            Mode::Shuttle { rate, .. } => Some((self.pos, rate)),
        }
    }

    /// Fills `out` (interleaved, `ch` channels, `out_rate` frames a second) from `window`; silence where it has none.
    pub fn fill(&mut self, window: Option<&Window>, out: &mut [f32], ch: usize, out_rate: u32) {
        out.iter_mut().for_each(|s| *s = 0.0);
        let ch = ch.max(1);
        let step = SAMPLE_RATE as f64 / out_rate.max(1) as f64;
        let per_second = out_rate.max(1) as f64;
        let empty = Window { start: 0, samples: vec![] };
        let w = window.unwrap_or(&empty);
        for frame in out.chunks_mut(ch) {
            let (l, r) = match self.mode {
                Mode::Quiet => (0.0, 0.0),
                Mode::Scrub => {
                    // A new grain once the last is half through (or there is none).
                    if let Some(at) = self.asked {
                        if self.grains.iter().all(|g| g.age * 2 >= g.len) {
                            self.grains.push(Grain { from: at, age: 0, len: (GRAIN * per_second) as usize, back: false });
                            self.last = Some(at);
                            self.asked = None;
                        }
                    }
                    self.grains_out(w, step, (GRAIN_FADE * per_second) as usize, false)
                }
                Mode::Shuttle { rate, sound: ShuttleSound::Plain } => {
                    // Read at `rate`, averaging the frames passed over (so 8× doesn't whistle).
                    let n = rate.abs().round().max(1.0) as usize;
                    let (mut l, mut r) = (0.0, 0.0);
                    for j in 0..n {
                        let (a, b) = w.at(self.pos - rate.signum() * j as f64);
                        l += a;
                        r += b;
                    }
                    self.pos += rate * step;
                    (l / n as f32, r / n as f32)
                }
                Mode::Shuttle { rate, sound: ShuttleSound::KeepPitch } => {
                    // Pieces at normal speed (backwards when going back), half overlapping, started where the
                    // playhead has got to: the sound keeps its pitch and skips (or repeats, when slow) in between.
                    let len = (PIECE * per_second) as usize;
                    if self.next_piece == 0 {
                        self.grains.push(Grain { from: self.pos, age: 0, len, back: rate < 0.0 });
                        self.next_piece = len / 2;
                    }
                    self.next_piece -= 1;
                    self.pos += rate * step;
                    self.grains_out(w, step, 0, true)
                }
            };
            frame[0] = l;
            if ch > 1 { frame[1] = r; }
        }
    }

    /// The grains playing now, mixed, each a frame on; finished ones go. `hann`: the fade is the whole piece (so
    /// half-overlapping pieces add up to a steady level).
    fn grains_out(&mut self, w: &Window, step: f64, fade: usize, hann: bool) -> (f32, f32) {
        let (mut l, mut r) = (0.0, 0.0);
        for g in &mut self.grains {
            let gain = if hann { (0.5 - 0.5 * (2.0 * std::f64::consts::PI * g.age as f64 / g.len as f64).cos()) as f32 } else { envelope(g.age, g.len, fade) };
            let f = if g.back { g.from - g.age as f64 * step } else { g.from + g.age as f64 * step };
            let (a, b) = w.at(f);
            l += a * gain;
            r += b * gain;
            g.age += 1;
        }
        self.grains.retain(|g| g.age < g.len);
        (l, r)
    }
}

/// Opens a file's sound from a time of it (media::open_sound_source, or a test's).
pub type Opener = dyn Fn(&Path, Time) -> Result<Box<dyn SoundSource>, String> + Send + Sync;

struct State {
    project: Arc<Project>,
    folder: PathBuf,
    voice: Voice,
    window: Option<Arc<Window>>,
    /// A window wanted around this frame, going this way (0: either).
    want: Option<(f64, f64)>,
    quit: bool,
}

/// The sound of scrubbing and shuttling for one project: what the sound card's thread reads (`fill`), and the
/// thread that mixes the window. Made again when the project changes.
pub struct ScrubFeed {
    state: Mutex<State>,
    wake: Condvar,
}

impl ScrubFeed {
    pub fn new(project: Arc<Project>, folder: PathBuf, open: Arc<Opener>) -> Arc<ScrubFeed> {
        let feed = Arc::new(ScrubFeed {
            state: Mutex::new(State { project, folder, voice: Voice::default(), window: None, want: None, quit: false }),
            wake: Condvar::new(),
        });
        let f = feed.clone();
        let _ = std::thread::Builder::new().name("scrub sound".into()).spawn(move || f.mix_windows(&*open));
        feed
    }

    pub fn scrub(&self, t: Time) { self.with_voice(|v| v.scrub(t)); }
    pub fn shuttle(&self, rate: f64, sound: ShuttleSound, t: Time) { self.with_voice(|v| v.shuttle(rate, sound, t)); }
    pub fn quiet(&self) { self.with_voice(Voice::quiet); }

    fn with_voice(&self, f: impl FnOnce(&mut Voice)) {
        let mut s = self.state.lock();
        f(&mut s.voice);
        Self::ask_window(&mut s);
        drop(s);
        self.wake.notify_all();
    }

    /// Asks for a new window when the sound is read near its edge (or outside it).
    fn ask_window(s: &mut State) {
        let Some((pos, rate)) = s.voice.reading() else { return };
        let margin = MARGIN * SAMPLE_RATE as f64;
        let fine = s.window.as_ref().is_some_and(|w| w.covers(pos - if rate < 0.0 { margin } else { 0.1 * margin },
                                                               pos + if rate > 0.0 { margin } else { 0.1 * margin }));
        if !fine { s.want = Some((pos, rate)); }
    }

    /// For the sound card's thread: `out` (interleaved, `ch` channels at `rate`) filled with what is playing.
    pub fn fill(&self, out: &mut [f32], ch: usize, rate: u32) {
        let mut s = self.state.lock();
        let window = s.window.clone();
        s.voice.fill(window.as_deref(), out, ch, rate);
        let before = s.want;
        Self::ask_window(&mut s);
        let asked = s.want.is_some() && before.is_none();
        drop(s);
        if asked { self.wake.notify_all(); }
    }

    /// Ends the window thread (the feed is let go when its last user is).
    pub fn close(&self) {
        self.state.lock().quit = true;
        self.wake.notify_all();
    }

    /// The window thread: mixes the window asked for, ahead in the direction of travel.
    fn mix_windows(&self, open: &Opener) {
        loop {
            let (project, folder, (pos, rate)) = {
                let mut s = self.state.lock();
                loop {
                    if s.quit { return; }
                    if let Some(w) = s.want.take() { break (s.project.clone(), s.folder.clone(), w); }
                    self.wake.wait_for(&mut s, std::time::Duration::from_millis(500));
                }
            };
            let total = (WINDOW * SAMPLE_RATE as f64) as i64;
            // Most of it ahead of where the sound goes: all but a quarter, or half each side while scrubbing.
            let behind = if rate > 0.0 { total / 4 } else if rate < 0.0 { total * 3 / 4 } else { total / 2 };
            let start = (pos as i64 - behind).max(0);
            let window = render(&project, &folder, open, start, start + total);
            self.state.lock().window = Some(Arc::new(window));
        }
    }
}

/// The owner's hold on a feed: letting it go ends the feed's window thread (which holds the feed itself).
pub struct FeedHandle(pub Arc<ScrubFeed>);

impl Drop for FeedHandle {
    fn drop(&mut self) { self.0.close(); }
}

/// The project's mix from frame `start` to `end` (48 kHz, stereo).
pub fn render(project: &Project, folder: &Path, open: &Opener, start: i64, end: i64) -> Window {
    let mut opener = |p: &Path, t: Time| open(p, t);
    let open_box: Box<OpenSound> = Box::new(&mut opener);
    let mut mix = OfflineMix::new(project, folder, open_box);
    let mut samples = vec![];
    mix.render(start, end, &mut samples);
    Window { start, samples }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A window of a rising ramp: frame i's left is i / 1000, right its negative.
    fn ramp(start: i64, n: i64) -> Window {
        Window { start, samples: (start..start + n).flat_map(|i| [i as f32 / 1000.0, -(i as f32) / 1000.0]).collect() }
    }

    /// A window of a sine at `hz`.
    fn sine(n: i64, hz: f64) -> Window {
        Window { start: 0, samples: (0..n).flat_map(|i| { let v = (2.0 * std::f64::consts::PI * hz * i as f64 / SAMPLE_RATE as f64).sin() as f32; [v, v] }).collect() }
    }

    fn at(frame: i64) -> Time { Time(frame * FLICKS_PER_SAMPLE) }

    /// Zero crossings a second of the left channel (twice the frequency).
    fn crossings(out: &[f32], ch: usize, rate: u32) -> f64 {
        let left: Vec<f32> = out.chunks(ch).map(|f| f[0]).filter(|v| v.abs() > 1e-4).collect();
        let n = left.windows(2).filter(|w| (w[0] < 0.0) != (w[1] < 0.0)).count();
        n as f64 / (left.len() as f64 / rate as f64)
    }

    #[test]
    fn a_scrub_plays_a_short_faded_grain_and_nothing_while_the_playhead_stands() {
        let w = ramp(0, 48_000);
        let mut v = Voice::default();
        v.scrub(at(10_000));
        let mut out = vec![0.0; 48_000 / 10 * 2];
        v.fill(Some(&w), &mut out, 2, 48_000);
        let len = (GRAIN * 48_000.0) as usize;
        // Starts silent (faded in), reads forward from the playhead at normal speed, then is quiet.
        assert_eq!(out[0], 0.0);
        let mid = len / 2;
        assert!((out[mid * 2] - (10_000 + mid) as f32 / 1000.0).abs() < 1e-3, "{}", out[mid * 2]);
        assert!((out[mid * 2 + 1] + out[mid * 2]).abs() < 1e-6);
        assert!(out[len * 2..].iter().all(|s| *s == 0.0));
        // The same place again: nothing new.
        v.scrub(at(10_000));
        v.fill(Some(&w), &mut out, 2, 48_000);
        assert!(out.iter().all(|s| *s == 0.0));
        // Dragged on: a grain there.
        v.scrub(at(20_000));
        v.fill(Some(&w), &mut out, 2, 48_000);
        assert!((out[mid * 2] - (20_000 + mid) as f32 / 1000.0).abs() < 1e-3);
    }

    #[test]
    fn plain_shuttling_reads_at_the_speed_and_raises_the_pitch() {
        let w = sine(48_000 * 3, 440.0);
        for rate in [2.0, 4.0] {
            let mut v = Voice::default();
            v.shuttle(rate, ShuttleSound::Plain, at(1000));
            let mut out = vec![0.0; 4800 * 2];
            v.fill(Some(&w), &mut out, 2, 48_000);
            let hz = crossings(&out, 2, 48_000) / 2.0;
            assert!((hz - 440.0 * rate).abs() < 440.0 * rate * 0.05, "at {rate}×: {hz} Hz");
            assert!((v.pos - (1000.0 + 4800.0 * rate)).abs() < 1.0);
        }
        // Backwards: reads back from the playhead.
        let w = ramp(0, 48_000);
        let mut v = Voice::default();
        v.shuttle(-1.0, ShuttleSound::Plain, at(30_000));
        let mut out = vec![0.0; 100 * 2];
        v.fill(Some(&w), &mut out, 2, 48_000);
        assert!((out[0] - 30.0).abs() < 1e-3 && (out[99 * 2] - 29.901).abs() < 1e-3, "{} {}", out[0], out[99 * 2]);
    }

    #[test]
    fn pitch_kept_shuttling_keeps_the_pitch_and_moves_at_the_speed() {
        let w = sine(48_000 * 4, 440.0);
        for rate in [2.0, 4.0, 8.0, -4.0, 0.25] {
            let mut v = Voice::default();
            let from = if rate < 0.0 { 150_000 } else { 1000 };
            v.shuttle(rate, ShuttleSound::KeepPitch, at(from));
            let mut out = vec![0.0; 9600 * 2];
            v.fill(Some(&w), &mut out, 2, 48_000);
            let hz = crossings(&out[4800..], 2, 48_000) / 2.0;
            assert!((hz - 440.0).abs() < 440.0 * 0.1, "at {rate}×: {hz} Hz");
            assert!((v.pos - (from as f64 + 9600.0 * rate)).abs() < 1.0);
            // Steady: half-overlapping pieces add up to the sound's own level.
            let peak = out[4800..].iter().fold(0.0f32, |m, s| m.max(s.abs()));
            assert!(peak > 0.8 && peak < 1.25, "at {rate}×: peak {peak}");
        }
    }

    #[test]
    fn the_sound_card_s_rate_and_channels_are_followed() {
        let w = ramp(0, 48_000);
        let mut v = Voice::default();
        v.shuttle(1.0, ShuttleSound::Plain, at(0));
        // 44.1 kHz, one channel: 441 frames cover 480 of the window.
        let mut out = vec![0.0; 441];
        v.fill(Some(&w), &mut out, 1, 44_100);
        assert!((v.pos - 480.0).abs() < 0.5);
        assert!((out[440] - 0.479).abs() < 1e-3);
        // Six channels: the rest stay silent.
        let mut out = vec![1.0; 6 * 10];
        v.fill(Some(&w), &mut out, 6, 48_000);
        assert!(out.chunks(6).all(|f| f[2..].iter().all(|s| *s == 0.0)));
        // No window yet: silence.
        let mut out = vec![1.0; 20];
        v.fill(None, &mut out, 2, 48_000);
        assert!(out.iter().all(|s| *s == 0.0));
    }

    #[test]
    fn a_window_is_asked_for_ahead_of_the_sound_and_mixed() {
        // A project with one sound clip of a fake source that gives a ramp.
        struct Ramp(i64);
        impl SoundSource for Ramp {
            fn rate(&self) -> u32 { SAMPLE_RATE }
            fn read(&mut self) -> Option<(i64, Vec<f32>)> {
                if self.0 > 10 * SAMPLE_RATE as i64 { return None; }
                let start = self.0;
                self.0 += 4800;
                Some((start, (start..start + 4800).flat_map(|i| [i as f32 / 1e6, i as f32 / 1e6]).collect()))
            }
        }
        use editor_core::{Clip, MediaItem, MediaKind, TrackKind};
        let mut p = Project::new("Sound");
        let item = MediaItem { id: Default::default(), name: "a".into(), kind: MediaKind::Audio, file_name: "a.wav".into(),
            duration: Time::seconds(10.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        let track = p.tracks.iter().position(|t| t.kind == TrackKind::Audio).unwrap();
        p.tracks[track].clips.push(Clip::new(item.id, Time::ZERO, Time::seconds(10.0)));
        p.media.push(item);
        let open: Arc<Opener> = Arc::new(|_: &Path, from: Time| Ok(Box::new(Ramp(from.0 / FLICKS_PER_SAMPLE)) as Box<dyn SoundSource>));
        let feed = ScrubFeed::new(Arc::new(p), PathBuf::from("m"), open);
        feed.shuttle(2.0, ShuttleSound::Plain, Time::seconds(3.0));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while feed.state.lock().window.is_none() {
            assert!(std::time::Instant::now() < deadline, "no window");
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let w = feed.state.lock().window.clone().unwrap();
        // Mostly ahead of 3 s going forwards.
        assert_eq!(w.start, 3 * 48_000 - (WINDOW * 48_000.0) as i64 / 4);
        let mut out = vec![0.0; 960];
        feed.fill(&mut out, 2, 48_000);
        assert!(out.iter().any(|s| *s != 0.0));
        feed.close();
    }
}
