//! The project's sound mixed away from the sound card, at 48 kHz stereo: for measuring loudness and for export.
//! The same rules as playback and the iPad: each heard clip's loudness (volume, keyframes, fades, transitions),
//! times its track's fader and the master (Mixer.swift), then its audio effects, then its track's pan; all added.
//! With a loudness target, the finished mix goes through a gain and the true-peak limiter (`FinishedMix`).

use super::audio_fx::{AudioEffect, EffectChain, Loudness, TruePeakLimiter, VolumeCurve};
use super::lanes::{LaneMixer, LanePlan, RoutingPlan, StagePlan};
use super::maths::{MAX_METERED_SENDS, MAX_METERED_SUBMIXES, SEND_METERS, SUBMIX_METERS};
use editor_core::mix::{MixRole, MixStrip};
use editor_core::{Clip, Id, Project, Time, TimeRange, Track, TrackKind};
use std::path::{Path, PathBuf};

/// The mix's sample rate.
pub const SAMPLE_RATE: u32 = 48_000;
/// Flicks per 48 kHz sample (exactly 14 700).
pub const FLICKS_PER_SAMPLE: i64 = Time::PER_SECOND / SAMPLE_RATE as i64;

/// The 48 kHz sample a time falls in (floored).
pub fn sample_index(t: Time) -> i64 { t.0.div_euclid(FLICKS_PER_SAMPLE) }

// ---------------------------------------------------------------------------------------------------------------
// The mixer (Mixer.swift)
// ---------------------------------------------------------------------------------------------------------------

// The mixer's rules are the core's (editor_core::mixer, as Mixer.swift); these name them for the screens and the
// mix.

/// What the mix does to a track's sound: its fader times the master, 0 when it isn't heard (muted, or soloed out).
pub fn mix_gain(project: &Project, track: &Track) -> f64 { project.mix_gain(track) }

/// The left and right gains of a pan, a balance with equal power: centred both are 1; turned right, the left side
/// fades out along a quarter cosine (and the other way round).
pub fn pan_gains(pan: f64) -> (f64, f64) { editor_core::mixer::pan_gains(pan) }

/// A linear gain in dB (−∞ for 0), and back.
pub fn decibels(gain: f64) -> f64 { editor_core::mixer::decibels(gain) }
pub fn gain_from_decibels(db: f64) -> f64 { editor_core::mixer::gain(db) }

/// Where a track sits in the mix.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TrackMix {
    /// Fader × master; 0 when muted or soloed out.
    pub gain: f64,
    /// −1…1.
    pub pan: f64,
}

impl TrackMix {
    pub const UNITY: TrackMix = TrackMix { gain: 1.0, pan: 0.0 };
    pub fn of(project: &Project, track: &Track) -> TrackMix { TrackMix { gain: mix_gain(project, track), pan: track.pan } }
}

// ---------------------------------------------------------------------------------------------------------------
// What is heard
// ---------------------------------------------------------------------------------------------------------------

/// The transitions that play on a track: (outgoing clip, incoming clip, window), as RenderPlan.swift (the same as
/// export/plan.rs's `played_transitions`).
pub fn played_transitions(project: &Project, track: usize) -> Vec<(usize, usize, TimeRange)> {
    let Some(t) = project.tracks.get(track) else { return vec![] };
    let clips = &t.clips;
    let rate = project.settings.frame_rate;
    let frame = rate.frame();
    let mut out: Vec<(usize, usize, TimeRange)> = vec![];
    for i in 1..clips.len() {
        let Some(transition) = clips[i].transition_in else { continue };
        if clips[i - 1].end() != clips[i].start { continue; }
        if !clips[i - 1].enabled || !clips[i].enabled { continue; }
        let free = clips[i].start - clips[i - 1].start.max(out.last().map(|p| p.2.end()).unwrap_or(Time::ZERO));
        let mut d = rate.floor(transition.duration.min(clips[i - 1].duration).min(clips[i].duration).min(Time(free.0 * 2 + 1)));
        while d > Time::ZERO && rate.floor(Time(d.0 / 2)) > free { d -= frame; }
        if d < frame { continue; }
        let start = clips[i].start - rate.floor(Time(d.0 / 2));
        out.push((i - 1, i, TimeRange::new(start, d)));
    }
    out
}

/// What is played: the project with every compound clip's content as tracks of its own
/// (`Project::flattened_for_playback`, as the iPad), and for each of its tracks the place in the timeline's own
/// tracks whose meter shows it (a compound clip's content: the track the compound clip is on).
pub struct Played {
    pub project: Project,
    pub meters: Vec<usize>,
}

/// Solo safe (as Premiere's): a track that stays heard when others are soloed. Kept on the track among the
/// fields the app keeps of its own (as its label colour), so it goes with the project.
const SOLO_SAFE: &str = "soloSafe";

pub fn solo_safe(track: &Track) -> bool { track.extra.get(SOLO_SAFE).and_then(|v| v.as_bool()) == Some(true) }

pub fn set_solo_safe(p: &mut Project, track: Id, on: bool) -> Result<(), editor_core::EditError> {
    let t = p.tracks.iter_mut().find(|t| t.id == track).ok_or(editor_core::EditError::NoSuchTrack)?;
    if on { t.extra.insert(SOLO_SAFE.into(), serde_json::Value::Bool(true)); } else { t.extra.remove(SOLO_SAFE); }
    Ok(())
}

/// The project as heard: while anything is soloed, a solo-safe track counts as soloed too.
pub fn with_solo_safe(project: &Project) -> std::borrow::Cow<'_, Project> {
    if !project.has_solo() || !project.tracks.iter().any(|t| solo_safe(t) && !t.solo) { return std::borrow::Cow::Borrowed(project); }
    let mut p = project.clone();
    for t in p.tracks.iter_mut().filter(|t| solo_safe(t)) { t.solo = true; }
    std::borrow::Cow::Owned(p)
}

impl Played {
    pub fn of(project: &Project) -> Played {
        let heard = with_solo_safe(project);
        let flat = heard.flattened_for_playback();
        let index_of = |id| project.tracks.iter().position(|t| t.id == id);
        let meters = flat
            .tracks
            .iter()
            .enumerate()
            .map(|(i, t)| {
                let host = flat.mix_store.as_ref().and_then(|m| m.track(t.id)).and_then(|m| m.meter_track).unwrap_or(t.id);
                index_of(host).or_else(|| index_of(t.id)).unwrap_or(i)
            })
            .collect();
        Played { project: flat, meters }
    }

    /// Whether this needs more than each clip's own gain and pan: routing, or compound clips (their content is
    /// only heard through the flattened project).
    pub fn needs_mix(project: &Project) -> bool {
        is_routed(project) || project.tracks.iter().any(|t| t.clips.iter().any(|c| project.is_compound_clip(c)))
    }

    fn meter(&self, track: usize) -> usize { self.meters.get(track).copied().unwrap_or(track) }
}

/// One clip that is heard.
#[derive(Clone, Debug)]
pub struct HeardClip {
    /// Its place in the played project.
    pub track: usize,
    pub clip: usize,
    pub loudness: Loudness,
    pub mix: TrackMix,
    /// The timeline track whose meter shows it.
    pub meter: usize,
}

/// Every clip that is heard, earliest first: audio clips and video clips that play their own sound, not muted, on
/// tracks that are heard (mute and solo), with their loudness and their track's place in the mix.
pub fn heard_clips(played: &Played) -> Vec<HeardClip> {
    let project = &played.project;
    let meter_of = |track: usize| played.meter(track);
    let mut out = vec![];
    let routed = is_routed(project);
    for (ti, track) in project.tracks.iter().enumerate() {
        // With routing the lanes give fader, pan and master (`routing_plan`); the clips only their own loudness.
        let mix = if routed { TrackMix::UNITY } else { TrackMix::of(project, track) };
        let heard = if routed { !project.mix_paths(track).is_empty() } else { mix.gain > 0.0 };
        if !heard { continue; }
        let played = played_transitions(project, ti);
        for (ci, clip) in track.clips.iter().enumerate() {
            // A compound clip is heard through its content (tracks of their own in the played project).
            if clip.muted || !clip.enabled || project.is_compound_clip(clip) { continue; }
            // On an audio track a clip is heard if its media has sound; on a video track only if no linked clip on
            // an audio track plays that sound instead.
            let own = match track.kind {
                TrackKind::Audio => project.has_sound(clip),
                TrackKind::Video => project.plays_own_sound(clip),
            };
            if !own { continue; }
            let into = played.iter().find(|p| p.1 == ci).map(|p| p.2);
            let out_of = played.iter().find(|p| p.0 == ci).map(|p| p.2);
            if let Some(loudness) = Loudness::new(clip, into, out_of) {
                out.push(HeardClip { track: ti, clip: ci, loudness, mix, meter: meter_of(ti) });
            }
        }
    }
    out.sort_by_key(|h| h.loudness.first);
    out
}

// ---------------------------------------------------------------------------------------------------------------
// Routing (MixRouting.swift)
// ---------------------------------------------------------------------------------------------------------------

/// Every send of the mix in the order of their meters: the tracks' entries in order, each one's sends in order
/// (a send shared by a compound clip's content and its track counts once).
pub fn send_order(project: &Project) -> Vec<Id> {
    let mut out: Vec<Id> = vec![];
    for t in project.mix().tracks { for s in t.sends { if !out.contains(&s.id) { out.push(s.id); } } }
    out
}

/// Whether the project has anything past the faders: track or master effects, submixes or sends. Without, the
/// faders go straight into the clips' gains (and sound exactly as before routing existed).
pub fn is_routed(project: &Project) -> bool { project.mix_store.as_ref().is_some_and(|m| !m.is_empty()) }

/// The lanes and paths of a routed project; None without routing.
pub fn routing_plan(played: &Played) -> Option<RoutingPlan> {
    let project = &played.project;
    if !is_routed(project) { return None; }
    let submixes: Vec<Id> = project.mix().submixes.iter().map(|s| s.id).collect();
    let sends = send_order(project);
    let lanes = project
        .tracks
        .iter()
        .enumerate()
        .filter_map(|(ti, track)| {
            let paths: Vec<Vec<StagePlan>> = project
                .mix_paths(track)
                .iter()
                .map(|path| {
                    path.stages
                        .iter()
                        .map(|stage| StagePlan {
                            effects: stage
                                .effects
                                .iter()
                                .filter_map(|e| serde_json::to_value(e).ok())
                                .filter_map(|v| AudioEffect::from_json(&v))
                                .filter(|e| e.enabled)
                                .collect(),
                            gain: if stage.gain.is_finite() { stage.gain.max(0.0) as f32 } else { 1.0 },
                            pan: stage.pan,
                            // A track on its own output only (sends don't count twice on its meter); a submix on
                            // every path into it.
                            meter: match stage.role {
                                // What a send takes to its submix, on the send's own meter (whatever `metered` says).
                                MixRole::Send(id) => sends.iter().position(|s| *s == id)
                                    .filter(|&k| k < MAX_METERED_SENDS).map(|k| SEND_METERS + k),
                                _ if !stage.metered => None,
                                MixRole::Strip(MixStrip::Track(_)) => Some(played.meter(ti)),
                                MixRole::Strip(MixStrip::Submix(id)) => submixes.iter().position(|s| *s == id)
                                    .filter(|&k| k < MAX_METERED_SUBMIXES).map(|k| SUBMIX_METERS + k),
                                _ => None,
                            },
                            gain_keys: stage.gain_keyframes.clone(),
                            pan_keys: stage.pan_keyframes.clone(),
                        })
                        .collect()
                })
                .collect();
            (!paths.is_empty()).then_some(LanePlan { track: ti, meter: played.meter(ti), paths })
        })
        .collect();
    Some(RoutingPlan { lanes })
}

// ---------------------------------------------------------------------------------------------------------------
// One clip's sound
// ---------------------------------------------------------------------------------------------------------------

/// A file's sound, decoded in order.
pub trait SoundSource {
    /// Samples per second of what `read` gives.
    fn rate(&self) -> u32;
    /// The next piece: the index of its first sample (from the file's start, at `rate`) and its samples, stereo,
    /// left and right in turn. None at the end (or on a read error, taken as the end).
    fn read(&mut self) -> Option<(i64, Vec<f32>)>;
}

/// How loud a clip is at a timeline time.
pub enum GainShape {
    Loudness(Loudness),
    /// Anything else (export/sound.rs's envelope).
    Custom(Box<dyn Fn(Time) -> f64 + Send>),
}

impl GainShape {
    fn at(&self, t: Time) -> f64 {
        match self {
            GainShape::Loudness(l) => l.gain(t),
            GainShape::Custom(f) => f(t),
        }
    }
}

/// One clip's sound being mixed: its file read in order, played at its speed (resampled to 48 kHz by straight
/// lines between samples), shaped by its loudness and track fader, through its effects and pan.
pub struct ClipVoice {
    source: Box<dyn SoundSource>,
    rate: f64,
    buffer: Vec<f32>,
    buffer_start: i64,
    ended: bool,
    shape: GainShape,
    /// The timeline stretch it sounds in.
    first: Time,
    last: Time,
    clip: Clip,
    speed: f64,
    mix: TrackMix,
    effects: EffectChain,
    scratch: Vec<f32>,
    /// The censored words of the sound track it plays.
    censors: Vec<super::maths::CensorSpan>,
}

impl ClipVoice {
    pub fn new(source: Box<dyn SoundSource>, clip: &Clip, first: Time, last: Time, shape: GainShape, mix: TrackMix) -> ClipVoice {
        let rate = source.rate().max(1) as f64;
        ClipVoice {
            source, rate, buffer: vec![], buffer_start: 0, ended: false, shape, first, last,
            clip: clip.clone(),
            speed: if clip.speed > 0.0 && clip.speed.is_finite() { clip.speed } else { 1.0 },
            mix,
            effects: EffectChain::new(&AudioEffect::of_clip(clip), SAMPLE_RATE, 2),
            scratch: vec![],
            censors: vec![],
        }
    }

    /// For the sound track `stream` of the clip: its censored words are covered.
    pub fn with_censors_of(mut self, stream: i64) -> ClipVoice {
        self.censors = super::maths::CensorSpan::of_clip(&self.clip, stream);
        self
    }

    /// Done with: nothing of it is heard from this 48 kHz sample on.
    pub fn finished_by(&self, sample: i64) -> bool { sample * FLICKS_PER_SAMPLE >= self.last.0 }

    fn buffer_end(&self) -> i64 { self.buffer_start + (self.buffer.len() / 2) as i64 }

    /// How many samples it holds decoded (what was played is let go as it goes).
    pub fn buffered(&self) -> usize { self.buffer.len() }

    /// Reads until the file's sample `index` is decoded (or the file ends).
    fn fill_to(&mut self, index: i64) {
        while !self.ended && self.buffer_end() <= index {
            let Some((first, samples)) = self.source.read() else { self.ended = true; break };
            let usable = samples.len() & !1;
            if self.buffer.is_empty() {
                self.buffer_start = first;
                self.buffer.extend_from_slice(&samples[..usable]);
                continue;
            }
            let end = self.buffer_end();
            // A piece that starts later leaves silence; one that overlaps what is there loses its overlap.
            if first > end { self.buffer.resize(self.buffer.len() + 2 * (first - end) as usize, 0.0); }
            let skip = ((end - first).max(0) as usize * 2).min(usable);
            self.buffer.extend_from_slice(&samples[skip..usable]);
        }
    }

    fn sample(&self, index: i64) -> (f32, f32) {
        if index < self.buffer_start || index >= self.buffer_end() { return (0.0, 0.0); }
        let i = (index - self.buffer_start) as usize * 2;
        (self.buffer[i], self.buffer[i + 1])
    }

    /// Adds this clip's sound to `out` (stereo), whose first sample is the timeline's 48 kHz sample `first`.
    pub fn mix_into(&mut self, out: &mut [f32], first: i64) {
        let frames = out.len() / 2;
        // The part of the block where it sounds.
        let a = (sample_index(self.first) - first).clamp(0, frames as i64) as usize;
        let b = (sample_index(self.last) + 1 - first).clamp(0, frames as i64) as usize;
        if a >= b { return; }
        let mut scratch = std::mem::take(&mut self.scratch);
        scratch.clear();
        scratch.resize((b - a) * 2, 0.0);
        let mut lowest = i64::MAX;
        for (k, pair) in scratch.as_chunks_mut::<2>().0.iter_mut().enumerate() {
            let t = Time((first + (a + k) as i64) * FLICKS_PER_SAMPLE);
            let gain = (self.shape.at(t) * self.mix.gain) as f32;
            if gain <= 0.0 { continue; }
            // Where in the file this sample falls, in the file's samples.
            let pos = (self.clip.source_start.0 as f64 + (t - self.clip.start).0 as f64 * self.speed) / Time::PER_SECOND as f64 * self.rate;
            if pos < 0.0 { continue; }
            let index = pos.floor() as i64;
            let frac = (pos - index as f64) as f32;
            self.fill_to(index + 1);
            lowest = lowest.min(index);
            let (l0, r0) = self.sample(index);
            let (l1, r1) = self.sample(index + 1);
            pair[0] = (l0 + (l1 - l0) * frac) * gain;
            pair[1] = (r0 + (r1 - r0) * frac) * gain;
            if !self.censors.is_empty() { super::maths::CensorSpan::cover(&self.censors, t, pair, gain); }
        }
        // After the volume, as the iPad (its effects sit after the mix's volume): the effects, then the pan.
        let start = Time((first + a as i64) * FLICKS_PER_SAMPLE);
        self.effects.run_clip(&mut scratch, &self.clip, start, FLICKS_PER_SAMPLE as f64);
        let (pl, pr) = pan_gains(self.mix.pan);
        for (o, s) in out[a * 2..b * 2].as_chunks_mut::<2>().0.iter_mut().zip(scratch.as_chunks::<2>().0) {
            o[0] += s[0] * pl as f32;
            o[1] += s[1] * pr as f32;
        }
        self.scratch = scratch;
        // What has been played won't be needed again.
        if lowest != i64::MAX {
            let drop = (lowest - 1 - self.buffer_start).clamp(0, (self.buffer.len() / 2) as i64) as usize;
            if drop > 4096 {
                self.buffer.drain(..drop * 2);
                self.buffer_start += drop as i64;
            }
        }
    }
}

/// The loudness of a clip as export/plan.rs's `Envelope` gives it (volume with fades or transitions), with the
/// clip's volume keyframes followed: the envelope's shape times the keyframed volume instead of the plain one.
pub fn keyframed_envelope(clip: &Clip, envelope: impl Fn(Time) -> f64 + Send + 'static) -> GainShape {
    match VolumeCurve::of(clip) {
        None => GainShape::Custom(Box::new(envelope)),
        Some(curve) => {
            let plain = if clip.volume.is_finite() { clip.volume.clamp(0.0, 4.0) } else { 0.0 };
            GainShape::Custom(Box::new(move |t| if plain > 0.0 { envelope(t) / plain * curve.at(t) } else { 0.0 }))
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// The whole mix
// ---------------------------------------------------------------------------------------------------------------

/// Opens a file's sound from a time of it (one seek, then read in order).
pub type OpenSound<'a> = dyn FnMut(&Path, Time) -> Result<Box<dyn SoundSource>, String> + 'a;

/// The project's mix, rendered in order from any sample on.
pub struct OfflineMix<'a> {
    played: Played,
    folder: PathBuf,
    heard: Vec<HeardClip>,
    next: usize,
    playing: Vec<ClipVoice>,
    open: Box<OpenSound<'a>>,
    /// With routing: the tracks' lanes.
    lanes: Option<LaneMixer>,
    /// The track of each playing voice.
    playing_tracks: Vec<usize>,
    /// Files that couldn't be read (their clips are silent).
    pub missing: Vec<String>,
}

impl<'a> OfflineMix<'a> {
    /// `folder`: where the project's media files are.
    pub fn new(project: &Project, folder: &Path, open: Box<OpenSound<'a>>) -> OfflineMix<'a> {
        let played = Played::of(project);
        let lanes = routing_plan(&played).map(|p| LaneMixer::new(std::sync::Arc::new(p), SAMPLE_RATE, 2, SAMPLE_RATE as usize));
        OfflineMix {
            heard: heard_clips(&played), played, folder: folder.to_path_buf(), next: 0, playing: vec![], open, lanes,
            playing_tracks: vec![], missing: vec![],
        }
    }

    /// Samples `s0..s1` of the mix (stereo) into `out`. Blocks must follow each other (or start later).
    pub fn render(&mut self, s0: i64, s1: i64, out: &mut Vec<f32>) {
        out.clear();
        out.resize((s1 - s0).max(0) as usize * 2, 0.0);
        let until = Time(s1 * FLICKS_PER_SAMPLE);
        while self.next < self.heard.len() && self.heard[self.next].loudness.first < until {
            let h = self.heard[self.next].clone();
            self.next += 1;
            if h.loudness.last.0 < s0 * FLICKS_PER_SAMPLE { continue; } // over before this block
            let clip = &self.played.project.tracks[h.track].clips[h.clip];
            let Some(item) = self.played.project.media_item(clip.media_id) else { continue };
            let from_time = h.loudness.first.max(Time(s0 * FLICKS_PER_SAMPLE));
            let from = clip.source_time(from_time).max(Time::ZERO);
            let path = self.folder.join(&item.file_name);
            // A clip plays one sound track of its file, or all of them mixed: one voice for each.
            let mut streams = self.played.project.audio_streams_of(clip);
            if streams.is_empty() { streams.push(0); }
            for stream in streams {
                match (self.open)(&crate::media::maths::stream_path(&path, stream.max(0) as usize), from) {
                    Ok(source) => {
                        let (first, last) = (h.loudness.first, h.loudness.last);
                        self.playing.push(ClipVoice::new(source, clip, first, last, GainShape::Loudness(h.loudness.clone()), h.mix).with_censors_of(stream));
                        self.playing_tracks.push(h.track);
                    }
                    // A video file that is there but has no sound isn't missing.
                    Err(_) if path.exists() => {}
                    Err(_) => {
                        if !self.missing.contains(&item.file_name) { self.missing.push(item.file_name.clone()); }
                    }
                }
            }
        }
        match self.lanes.as_mut() {
            None => for v in &mut self.playing { v.mix_into(out, s0); },
            Some(lanes) => {
                // In blocks the lanes were made for (a second): each clip into its track's lane, then the paths.
                let mut at = s0;
                while at < s1 {
                    let end = (at + SAMPLE_RATE as i64).min(s1);
                    lanes.begin((end - at) as usize);
                    for (v, h) in self.playing.iter_mut().zip(&self.playing_tracks) {
                        if let Some(lane) = lanes.lane(*h) { v.mix_into(lane, at); }
                    }
                    let (o, e) = ((at - s0) as usize * 2, (end - s0) as usize * 2);
                    lanes.finish(&mut out[o..e], Time(at * FLICKS_PER_SAMPLE), FLICKS_PER_SAMPLE as f64, None);
                    at = end;
                }
            }
        }
        let mut k = 0;
        let tracks = &mut self.playing_tracks;
        self.playing.retain(|v| {
            let keep = !v.finished_by(s1);
            if !keep { tracks.remove(k); } else { k += 1; }
            keep
        });
    }
}

/// The finished mix of an export with a loudness target: the mix times `gain_db`, through the true-peak limiter
/// under `ceiling` dBTP. The limiter's delay is taken out by reading ahead, so sample s of the output is sample s
/// of the mix.
pub struct FinishedMix<'a> {
    mix: OfflineMix<'a>,
    limiter: TruePeakLimiter,
    gain: f32,
    /// The next mix sample to go into the limiter, and the output waiting (its first sample's index).
    fed: Option<i64>,
    queue: Vec<f32>,
    queue_start: i64,
    block: Vec<f32>,
}

impl<'a> FinishedMix<'a> {
    pub fn new(mix: OfflineMix<'a>, gain_db: f64, ceiling: f64) -> FinishedMix<'a> {
        FinishedMix {
            mix, limiter: TruePeakLimiter::new(SAMPLE_RATE as f64, 2, ceiling),
            gain: gain_from_decibels(if gain_db.is_finite() { gain_db } else { 0.0 }) as f32,
            fed: None, queue: vec![], queue_start: 0, block: vec![],
        }
    }

    pub fn missing(&self) -> &[String] { &self.mix.missing }

    /// The deepest the limiter went so far (linear gain).
    pub fn deepest_gain(&self) -> f64 { self.limiter.deepest_gain }

    /// Samples `s0..s1` of the finished mix. Blocks must follow each other.
    pub fn render(&mut self, s0: i64, s1: i64, out: &mut Vec<f32>) {
        let latency = self.limiter.latency as i64;
        let fed = *self.fed.get_or_insert_with(|| {
            // The limiter's first `latency` frames out stand for the time before s0.
            self.queue_start = s0 - latency;
            s0
        });
        let want = s1 + latency;
        if want > fed {
            self.mix.render(fed, want, &mut self.block);
            self.limiter.process(&mut self.block, self.gain);
            self.queue.extend_from_slice(&self.block);
            self.fed = Some(want);
        }
        // Drop what is before s0, hand out s0..s1.
        let skip = ((s0 - self.queue_start).max(0) as usize * 2).min(self.queue.len());
        self.queue.drain(..skip);
        self.queue_start += (skip / 2) as i64;
        let n = (((s1 - s0).max(0)) as usize * 2).min(self.queue.len());
        out.clear();
        out.extend(self.queue.drain(..n));
        out.resize((s1 - s0).max(0) as usize * 2, 0.0);
        self.queue_start += (n / 2) as i64;
    }
}

/// Measures the loudness of the project's mix over `range` (EBU R128, with true peak). `progress` gets 0…1 now and
/// then; `cancelled` is asked as it goes (then it gives Err). Reads every file of the stretch: run it off the
/// screen's thread.
pub fn measure(project: &Project, folder: &Path, open: Box<OpenSound<'_>>, range: TimeRange,
               progress: &mut dyn FnMut(f64), cancelled: &dyn Fn() -> bool) -> Result<super::audio_fx::LoudnessReport, String> {
    let mut meter = super::audio_fx::LoudnessMeter::new(SAMPLE_RATE as f64, 2, true, true);
    if range.duration <= Time::ZERO { return Ok(meter.report()); }
    let mut mix = OfflineMix::new(project, folder, open);
    let (s0, s1) = (sample_index(range.start), sample_index(range.end()));
    let mut block = vec![];
    let step = SAMPLE_RATE as i64 / 10;
    let mut at = s0;
    let mut reported = 0.0;
    while at < s1 {
        if cancelled() { return Err("The measurement was cancelled.".into()); }
        let end = (at + step).min(s1);
        mix.render(at, end, &mut block);
        meter.process(&block);
        at = end;
        let done = (at - s0) as f64 / (s1 - s0) as f64;
        if done - reported >= 0.01 {
            reported = done;
            progress(done);
        }
    }
    progress(1.0);
    Ok(meter.report())
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, MediaKind};

    /// A file that holds one steady value on both channels.
    struct Steady { level: f32, next: i64, end: i64 }
    impl SoundSource for Steady {
        fn rate(&self) -> u32 { SAMPLE_RATE }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> {
            if self.next >= self.end { return None; }
            let first = self.next;
            let n = 1000.min(self.end - first);
            self.next += n;
            Some((first, (0..n).flat_map(|_| [self.level, self.level]).collect()))
        }
    }

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn project(tracks: &[(f64, f64)]) -> Project {
        let mut p = Project::new("Mix");
        p.tracks.clear();
        let item = MediaItem { id: Default::default(), name: "a".into(), kind: MediaKind::Audio, file_name: "a.wav".into(),
            duration: s(100.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        for &(start, len) in tracks {
            let mut t = Track::new(TrackKind::Audio, "A".into());
            t.clips.push(Clip::new(item.id, s(start), s(len)));
            p.tracks.push(t);
        }
        p.media.push(item);
        p
    }

    fn open_steady(level: f32) -> Box<OpenSound<'static>> {
        Box::new(move |_: &Path, from: Time| -> Result<Box<dyn SoundSource>, String> {
            Ok(Box::new(Steady { level, next: sample_index(from), end: 48_000 * 200 }))
        })
    }

    #[test]
    fn mixer_rules() {
        let mut p = project(&[(0.0, 1.0), (0.0, 1.0)]);
        assert_eq!(mix_gain(&p, &p.tracks[0]), 1.0);
        p.tracks[0].volume = 2.0;
        p.master_volume = 0.5;
        assert_eq!(mix_gain(&p, &p.tracks[0]), 1.0);
        p.tracks[1].solo = true;
        assert_eq!(mix_gain(&p, &p.tracks[0]), 0.0, "soloed out");
        assert_eq!(mix_gain(&p, &p.tracks[1]), 0.5);
        p.tracks[1].muted = true;
        assert_eq!(mix_gain(&p, &p.tracks[1]), 0.0, "muted wins over solo");
        p.tracks[1].muted = false;
        p.tracks[1].volume = 99.0;
        assert_eq!(mix_gain(&p, &p.tracks[1]), 2.0, "faders stop at +12 dB");
        assert_eq!(pan_gains(0.0), (1.0, 1.0));
        let (l, r) = pan_gains(1.0);
        assert!(l.abs() < 1e-12 && r == 1.0);
        let (l, r) = pan_gains(-0.5);
        assert!(l == 1.0 && (r - std::f64::consts::FRAC_1_SQRT_2).abs() < 1e-12);
        assert_eq!(pan_gains(f64::NAN), (1.0, 1.0));
        assert!((decibels(gain_from_decibels(-6.0)) + 6.0).abs() < 1e-12);
    }

    #[test]
    fn mixes_tracks_with_fader_and_pan() {
        let mut p = project(&[(0.0, 1.0), (0.5, 1.0)]);
        p.tracks[1].pan = 1.0;
        p.tracks[1].volume = 0.5;
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.25));
        let mut out = vec![];
        mix.render(0, 48_000 * 2, &mut out);
        let at = |sec: f64| (out[(sec * 48_000.0) as usize * 2], out[(sec * 48_000.0) as usize * 2 + 1]);
        assert_eq!(at(0.25), (0.25, 0.25));
        let (l, r) = at(0.75);
        assert!((l - 0.25).abs() < 1e-6 && (r - 0.375).abs() < 1e-6, "{l} {r}");
        let (l, r) = at(1.25);
        assert!(l.abs() < 1e-6 && (r - 0.125).abs() < 1e-6);
        assert_eq!(at(1.75), (0.0, 0.0));
    }

    #[test]
    fn routed_tracks_go_through_their_submix_and_sends() {
        // Track 0 goes to a submix at -6 dB panned left; track 1 to the master, with a post-fader send to the
        // submix at half level. Master at 0.5. The same sums as Project::mix_paths, run on the lanes.
        let mut p = project(&[(0.0, 2.0), (0.0, 2.0)]);
        let bus = p.add_submix(Some("Bus")).id;
        let (a, b) = (p.tracks[0].id, p.tracks[1].id);
        p.set_submix_volume(bus, 0.5).unwrap();
        p.set_submix_pan(bus, -1.0).unwrap();
        p.set_track_output(a, Some(bus)).unwrap();
        p.add_send(b, bus, 0.5, false).unwrap();
        p.set_track_volume(b, 0.8).unwrap();
        p.set_master_volume(0.5).unwrap();
        assert!(is_routed(&p));
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.25));
        let mut out = vec![];
        mix.render(0, 48_000, &mut out);
        let (l, r) = (out[2000], out[2001]);
        // Left: a 0.25·0.5·0.5 + b 0.25·0.8·0.5 + b's send 0.25·0.8·0.5·0.5·0.5; right: only b's own path.
        let left = 0.25 * 0.5 * 0.5 + 0.25 * 0.8 * 0.5 + 0.25 * 0.8 * 0.5 * 0.5 * 0.5;
        assert!((l - left).abs() < 1e-6, "{l} {left}");
        assert!((r - 0.25 * 0.8 * 0.5).abs() < 1e-6, "{r}");
        drop(mix);
        // Muting the submix leaves only b's own path.
        p.set_submix_muted(bus, true).unwrap();
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.25));
        mix.render(0, 48_000, &mut out);
        assert!((out[2000] - 0.1).abs() < 1e-6 && (out[2001] - 0.1).abs() < 1e-6, "{:?}", &out[2000..2002]);
    }

    #[test]
    fn a_compound_clips_content_is_heard_through_its_track() {
        // Track 1's clip nested into a compound clip on track 1: heard once, with track 1's fader, on its meter.
        let mut p = project(&[(0.0, 2.0), (0.0, 2.0)]);
        let inner = p.tracks[1].clips[0].id;
        p.nest(&[inner], Some("Nest")).unwrap();
        assert!(p.tracks.iter().any(|t| t.clips.iter().any(|c| p.is_compound_clip(c))));
        p.set_track_volume(p.tracks[1].id, 0.5).unwrap();
        let played = Played::of(&p);
        let heard = heard_clips(&played);
        assert_eq!(heard.len(), 2, "the plain clip and the content, not the compound clip itself");
        assert!(heard.iter().all(|h| h.meter < p.tracks.len()));
        assert!(heard.iter().any(|h| h.meter == 1 && h.track != 1), "the content is metered as its host track");
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.25));
        let mut out = vec![];
        mix.render(0, 48_000, &mut out);
        assert!((out[2000] - (0.25 + 0.125)).abs() < 1e-6, "{}", out[2000]);
        assert!(mix.missing.is_empty(), "{:?}", mix.missing);
    }

    #[test]
    fn a_compound_clips_content_takes_its_tracks_routing() {
        let mut p = project(&[(0.0, 2.0)]);
        let inner = p.tracks[0].clips[0].id;
        p.nest(&[inner], Some("Nest")).unwrap();
        let bus = p.add_submix(Some("Left")).id;
        p.set_submix_pan(bus, -1.0).unwrap();
        p.set_track_output(p.tracks[0].id, Some(bus)).unwrap();
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.25));
        let mut out = vec![];
        mix.render(0, 48_000, &mut out);
        assert!((out[2000] - 0.25).abs() < 1e-6 && out[2001].abs() < 1e-6, "{:?}", &out[2000..2002]);
    }

    #[test]
    fn tracks_and_submixes_each_have_a_meter_slot() {
        let mut p = project(&[(0.0, 2.0), (0.0, 2.0)]);
        let (_, second) = (p.add_submix(Some("A")).id, p.add_submix(Some("B")).id);
        p.set_track_output(p.tracks[1].id, Some(second)).unwrap();
        let plan = routing_plan(&Played::of(&p)).unwrap();
        let lane = plan.lanes.iter().find(|l| l.track == 1).unwrap();
        let meters: Vec<Option<usize>> = lane.paths[0].iter().map(|s| s.meter).collect();
        // Its own stage on its track's meter, then the second submix's slot; the master has its own meter.
        assert_eq!(meters, vec![Some(1), Some(SUBMIX_METERS + 1), None]);
    }

    #[test]
    fn each_send_has_a_meter_slot_of_its_own() {
        let mut p = project(&[(0.0, 2.0), (0.0, 2.0)]);
        let bus = p.add_submix(Some("Bus")).id;
        let (a, b) = (p.tracks[0].id, p.tracks[1].id);
        let first = p.add_send(a, bus, 0.5, false).unwrap().id;
        let second = p.add_send(b, bus, 0.5, true).unwrap().id;
        assert_eq!(send_order(&p), vec![first, second]);
        let plan = routing_plan(&Played::of(&p)).unwrap();
        let send_meter = |track: usize| plan.lanes.iter().find(|l| l.track == track).unwrap().paths[1][1].meter;
        assert_eq!(send_meter(0), Some(SEND_METERS));
        assert_eq!(send_meter(1), Some(SEND_METERS + 1), "pre-fader too");
    }

    #[test]
    fn a_solo_safe_track_stays_heard_when_another_is_soloed() {
        let mut p = project(&[(0.0, 2.0), (0.0, 2.0), (0.0, 2.0)]);
        let (a, b) = (p.tracks[0].id, p.tracks[1].id);
        set_solo_safe(&mut p, b, true).unwrap();
        assert!(solo_safe(&p.tracks[1]) && !solo_safe(&p.tracks[0]));
        // Nothing soloed: all heard, the project untouched.
        assert!(matches!(with_solo_safe(&p), std::borrow::Cow::Borrowed(_)));
        assert_eq!(heard_clips(&Played::of(&p)).len(), 3);
        p.set_track_solo(a, true, false).unwrap();
        let heard: Vec<usize> = heard_clips(&Played::of(&p)).iter().map(|h| h.track).collect();
        assert_eq!(heard, vec![0, 1], "the soloed track and the solo-safe one");
        // A muted solo-safe track stays muted.
        p.tracks[1].muted = true;
        assert_eq!(heard_clips(&Played::of(&p)).len(), 1);
        set_solo_safe(&mut p, b, false).unwrap();
        assert!(!p.tracks[1].extra.contains_key("soloSafe"));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_master_limiter_holds_the_routed_mix_down() {
        let mut p = project(&[(0.0, 2.0)]);
        let fx = p.add_mix_effect("limiter", editor_core::mix::MixStrip::Master).unwrap();
        p.set_mix_effect_parameter("ceiling", fx.id, editor_core::mix::MixStrip::Master, -12.0, None).unwrap();
        let mut mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.9));
        let mut out = vec![];
        mix.render(0, 48_000, &mut out);
        let ceiling = 10f32.powf(-12.0 / 20.0);
        assert!(out[24_000..].iter().all(|s| s.abs() <= ceiling + 1e-4), "{}", out[48_000]);
    }

    #[test]
    fn measures_and_normalises() {
        let p = project(&[(0.0, 10.0)]);
        let mut seen = vec![];
        let r = measure(&p, Path::new("/m"), open_steady(0.1), TimeRange::new(Time::ZERO, s(10.0)), &mut |x| seen.push(x), &|| false)
            .unwrap();
        assert!((r.seconds - 10.0).abs() < 1e-6);
        assert!((r.sample_peak.unwrap() - decibels(0.1)).abs() < 1e-3);
        assert_eq!(seen.last(), Some(&1.0));
        assert!(measure(&p, Path::new("/m"), open_steady(0.1), TimeRange::new(Time::ZERO, s(1.0)), &mut |_| {}, &|| true).is_err());
        // The finished mix: gain and limiter, delay taken out.
        let mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.5));
        let mut f = FinishedMix::new(mix, 6.0, -1.0);
        let mut out = vec![];
        let mut all = vec![];
        for k in 0..20 {
            f.render(k * 1600, (k + 1) * 1600, &mut out);
            assert_eq!(out.len(), 3200);
            all.extend_from_slice(&out);
        }
        let ceiling = gain_from_decibels(-1.0) as f32;
        assert!(all.iter().all(|s| s.abs() <= ceiling + 1e-6));
        assert!(all[10_000] > 0.8, "{}", all[10_000]);
        // Quiet: just the gain, and in place.
        let mix = OfflineMix::new(&p, Path::new("/m"), open_steady(0.1));
        let mut f = FinishedMix::new(mix, -6.0, -1.0);
        f.render(0, 1000, &mut out);
        assert!((out[0] - 0.1 * gain_from_decibels(-6.0) as f32).abs() < 1e-6);
    }

    #[test]
    fn missing_files_are_listed() {
        let p = project(&[(0.0, 1.0)]);
        let mut mix = OfflineMix::new(&p, Path::new("/nowhere"), Box::new(|_: &Path, _| Err("no".to_string())));
        let mut out = vec![];
        mix.render(0, 4800, &mut out);
        assert_eq!(mix.missing, vec!["a.wav".to_string()]);
        assert!(out.iter().all(|&s| s == 0.0));
    }
}
