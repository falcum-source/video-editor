//! The audio track mixer past the faders, as in Core/Sources/EditorCore/MixRouting.swift: effects on tracks,
//! submixes (buses) and the master, where each track's sound goes, and sends. Like Premiere Pro's audio track mixer:
//!
//!   clip volume and fades → clip effects → track effects → track fader → track pan ─┬→ submix … → master
//!                                                                                   └→ sends (level) → submix …
//!   submix: its effects → its fader → its pan → its output (another submix or the master)
//!   master: its effects → the master fader
//!
//! Everything is kept in `Project::mix_store`, saved under "mix" only when something is set, so project files
//! without routing stay exactly as they were. Only the rules are here; the sound itself is played by the app.

use crate::audio_effects::{audio_effect_kind, AudioEffect, VOICE_MICS};
use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{Animatable, Keyframe, KeyframeList};
use crate::mixer::{clamp, pan_gains, VOLUME_MAX, VOLUME_MIN};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashSet;

/// A strip of the mixer: a track, a submix or the master. Names an effect chain and a meter.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MixStrip {
    Track(Id),
    Submix(Id),
    Master,
}

fn one() -> f64 { 1.0 }
fn submix_name() -> String { "Submix".into() }

/// Part of a track's sound sent to a submix as well as to its output (a reverb bus, say).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AudioSend {
    pub id: Id,
    /// The submix it goes to.
    pub submix: Id,
    /// Linear gain, 0…4 like a fader (1 = as the track sounds).
    #[serde(default = "one")]
    pub level: f64,
    /// Taken before the track's fader and pan (after its effects); false: after them, so the fader moves it too.
    #[serde(rename = "preFader", default)]
    pub pre_fader: bool,
    /// Fields a newer iPad app adds: kept as read.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl AudioSend {
    pub fn new(submix: Id, level: f64, pre_fader: bool) -> AudioSend {
        AudioSend { id: Id::new(), submix, level, pre_fader, extra: Map::new() }
    }
}

/// A track's place in the mix past its fader: its effects, its output and its sends.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TrackMix {
    #[serde(rename = "trackID")]
    pub track_id: Id,
    /// Run in order after the clips' own effects, before the fader. Keyframe times are timeline times.
    #[serde(default)]
    pub effects: Vec<AudioEffect>,
    /// The submix the track goes to; None: the master.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub output: Option<Id>,
    #[serde(default)]
    pub sends: Vec<AudioSend>,
    /// Set only on a project made for playing (`flattened_for_playback`): the content of a compound clip is metered
    /// as the track the compound clip is on. Never saved.
    #[serde(skip)]
    pub meter_track: Option<Id>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl TrackMix {
    pub fn new(track_id: Id) -> TrackMix {
        TrackMix { track_id, effects: vec![], output: None, sends: vec![], meter_track: None, extra: Map::new() }
    }

    /// Nothing set: the track goes straight to the master with no effects.
    pub fn is_default(&self) -> bool { self.effects.is_empty() && self.output.is_none() && self.sends.is_empty() && self.extra.is_empty() }
}

/// A submix (bus): tracks and sends go into it, and it goes on to another submix or the master.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Submix {
    pub id: Id,
    #[serde(default = "submix_name")]
    pub name: String,
    #[serde(default)]
    pub effects: Vec<AudioEffect>,
    /// Fader (0…4, 1) and pan (−1…1), as a track's.
    #[serde(default = "one")]
    pub volume: f64,
    #[serde(default)]
    pub pan: f64,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub solo: bool,
    /// Another submix; None: the master. Never a loop (`set_submix_output` refuses one).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub output: Option<Id>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Submix {
    pub fn new(name: &str) -> Submix {
        Submix { id: Id::new(), name: name.into(), effects: vec![], volume: 1.0, pan: 0.0, muted: false, solo: false,
                 output: None, extra: Map::new() }
    }
}

/// The routing of the whole mix (`Project::mix`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct MixRouting {
    /// In the mixer's order.
    #[serde(default)]
    pub submixes: Vec<Submix>,
    /// Only tracks with something set; a track without an entry goes to the master with no effects. An entry can
    /// outlive its track (a removed track comes back with its routing on undo) and is then ignored.
    #[serde(default)]
    pub tracks: Vec<TrackMix>,
    /// The master's effects, after every track and submix and before the master fader.
    #[serde(rename = "masterEffects", default)]
    pub master_effects: Vec<AudioEffect>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl MixRouting {
    pub fn is_empty(&self) -> bool {
        self.submixes.is_empty() && self.master_effects.is_empty() && self.tracks.iter().all(TrackMix::is_default) && self.extra.is_empty()
    }
    pub fn track(&self, id: Id) -> Option<&TrackMix> { self.tracks.iter().find(|t| t.track_id == id) }
    pub fn submix(&self, id: Id) -> Option<&Submix> { self.submixes.iter().find(|s| s.id == id) }
}

// MARK: What a track's sound goes through

/// What a stage of a path is: a strip, or a send's level (`AudioSend::id`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MixRole {
    Strip(MixStrip),
    Send(Id),
}

/// One step on the way from a track to the speakers: its effects (switched-on ones, in order), then `gain`, then
/// `pan` (an equal-power balance on the first two channels, `mixer::pan_gains`).
#[derive(Clone, Debug, PartialEq)]
pub struct MixStage {
    pub role: MixRole,
    pub effects: Vec<AudioEffect>,
    pub gain: f64,
    pub pan: f64,
    /// Whether the sound after this stage counts on the strip's meter. A track is metered on its own output only
    /// (not again through its sends); submixes and the master on every path into them.
    pub metered: bool,
}

impl MixStage {
    fn new(role: MixRole) -> MixStage { MixStage { role, effects: vec![], gain: 1.0, pan: 0.0, metered: false } }
    pub fn strip(&self) -> Option<MixStrip> { if let MixRole::Strip(s) = self.role { Some(s) } else { None } }
}

/// One way a track's sound reaches the master: its output, or one of its sends. Stages in order; the first is
/// always the track's own.
#[derive(Clone, Debug, PartialEq)]
pub struct MixPath {
    /// None: the track's output; else the send it goes through.
    pub send: Option<Id>,
    pub stages: Vec<MixStage>,
}

impl MixPath {
    /// All the stages' gains multiplied.
    pub fn gain(&self) -> f64 { self.stages.iter().fold(1.0, |g, s| g * s.gain) }
    pub fn has_effects(&self) -> bool { self.stages.iter().any(|s| !s.effects.is_empty()) }

    /// With no effects anywhere the order of gains doesn't matter: the path with every stage's gain at 1 and their
    /// product, to be put in the clips' volume curves instead. With effects, unchanged and 1.
    pub fn folding_gains(&self) -> (MixPath, f64) {
        if self.has_effects() { return (self.clone(), 1.0); }
        let mut out = self.clone();
        for s in out.stages.iter_mut() { s.gain = 1.0; }
        (out, self.gain())
    }

    /// The path run on planar sound: per stage the effects (`effect` does one, in place), the gain, the pan, then
    /// the meter. The order the iPad's engine plays it in.
    pub fn render(&self, channels: &mut [Vec<f32>], mut effect: impl FnMut(&AudioEffect, &mut [Vec<f32>]),
                  mut meter: impl FnMut(MixStrip, &[Vec<f32>])) {
        for stage in &self.stages {
            for e in &stage.effects { effect(e, channels); }
            if stage.gain != 1.0 {
                let g = stage.gain as f32;
                for c in channels.iter_mut() { for x in c.iter_mut() { *x *= g; } }
            }
            if stage.pan != 0.0 && channels.len() >= 2 {
                let (l, r) = pan_gains(stage.pan);
                for x in channels[0].iter_mut() { *x *= l as f32; }
                for x in channels[1].iter_mut() { *x *= r as f32; }
            }
            if let (true, Some(strip)) = (stage.metered, stage.strip()) { meter(strip, channels); }
        }
    }
}

pub(crate) fn clamp_pan(pan: f64) -> f64 { if pan.is_finite() { pan.clamp(-1.0, 1.0) } else { 0.0 } }

/// Whether a noise profile (as saved) holds usable numbers, as `NoiseProfile.isSound` in Swift.
fn noise_profile_is_sound(v: &Value) -> bool {
    let rate = v.get("sampleRate").and_then(Value::as_f64).unwrap_or(0.0);
    let size = v.get("frameSize").and_then(Value::as_i64).unwrap_or(0);
    let Some(power) = v.get("power").and_then(Value::as_array) else { return false };
    rate > 0.0 && size >= 4 && size & (size - 1) == 0 && power.len() as i64 == size / 2 + 1
        && power.iter().all(|p| p.as_f64().is_some_and(|p| p.is_finite() && p >= 0.0))
}

/// Noise reduction and Enhance voice take a learned noise profile.
fn learns_noise(kind: &str) -> bool { kind == "denoise" || kind == "enhanceVoice" }

impl Project {
    /// The mix's routing (an empty one when nothing is set).
    pub fn mix(&self) -> MixRouting { self.mix_store.clone().unwrap_or_default() }
    /// Setting one with nothing in it stores nothing.
    pub fn set_mix(&mut self, routing: MixRouting) { self.mix_store = if routing.is_empty() { None } else { Some(routing) }; }

    /// A track's entry (a default one when nothing is set).
    pub fn track_mix(&self, track_id: Id) -> TrackMix {
        self.mix_store.as_ref().and_then(|m| m.track(track_id)).cloned().unwrap_or_else(|| TrackMix::new(track_id))
    }
    pub fn submix(&self, id: Id) -> Option<&Submix> { self.mix_store.as_ref().and_then(|m| m.submix(id)) }

    /// A strip's effects, in order (none for a strip that isn't there).
    pub fn mix_effects(&self, strip: MixStrip) -> Vec<AudioEffect> {
        let Some(m) = &self.mix_store else { return vec![] };
        match strip {
            MixStrip::Master => m.master_effects.clone(),
            MixStrip::Track(id) => m.track(id).map(|t| t.effects.clone()).unwrap_or_default(),
            MixStrip::Submix(id) => m.submix(id).map(|s| s.effects.clone()).unwrap_or_default(),
        }
    }

    /// The submixes from an output on to the master, in order (a loop, never made by the edits, is cut).
    pub fn submix_chain(&self, output: Option<Id>) -> Vec<&Submix> {
        let (mut out, mut seen, mut next) = (vec![], HashSet::new(), output);
        while let Some(id) = next {
            let Some(s) = self.submix(id) else { break };
            if !seen.insert(id) { break; }
            out.push(s);
            next = s.output;
        }
        out
    }

    /// Whether sound from a track through these submixes is heard: nothing on the way muted, and, when anything
    /// is soloed, the track or one of the submixes soloed.
    pub(crate) fn audible_through(track: &Track, chain: &[&Submix], solo: bool) -> bool {
        if track.muted || chain.iter().any(|s| s.muted) { return false; }
        !solo || track.solo || chain.iter().any(|s| s.solo)
    }

    /// Every way a heard track's sound reaches the master: its output first (when heard), then its heard sends.
    /// None for a track that isn't heard at all. A path with a fader at 0 on the way is left out.
    pub fn mix_paths(&self, track: &Track) -> Vec<MixPath> {
        if track.muted { return vec![]; }
        let entry = self.track_mix(track.id);
        let solo = self.has_solo();
        let effects: Vec<AudioEffect> = entry.effects.iter().filter(|e| e.enabled).cloned().collect();
        let strip = MixRole::Strip(MixStrip::Track(entry.meter_track.unwrap_or(track.id)));
        let master_effects = self.mix_store.as_ref().map(|m| m.master_effects.iter().filter(|e| e.enabled).cloned().collect())
            .unwrap_or_default();
        let master = MixStage { effects: master_effects, gain: clamp(self.master_volume), metered: true, ..MixStage::new(MixRole::Strip(MixStrip::Master)) };
        let tail = |chain: &[&Submix]| -> Vec<MixStage> {
            chain.iter().map(|s| MixStage {
                role: MixRole::Strip(MixStrip::Submix(s.id)), effects: s.effects.iter().filter(|e| e.enabled).cloned().collect(),
                gain: clamp(s.volume), pan: clamp_pan(s.pan), metered: true,
            }).chain([master.clone()]).collect()
        };
        let own = MixStage { effects: effects.clone(), gain: clamp(track.volume), pan: clamp_pan(track.pan), ..MixStage::new(strip) };
        let mut out = vec![];
        let main = self.submix_chain(entry.output);
        if Self::audible_through(track, &main, solo) {
            let mut stages = vec![MixStage { metered: true, ..own.clone() }];
            stages.extend(tail(&main));
            out.push(MixPath { send: None, stages });
        }
        for send in entry.sends.iter().filter(|s| self.submix(s.submix).is_some()) {
            let level = clamp(send.level);
            let chain = self.submix_chain(Some(send.submix));
            if level <= 0.0 || !Self::audible_through(track, &chain, solo) { continue; }
            let first = if send.pre_fader { MixStage { effects: effects.clone(), ..MixStage::new(strip) } } else { own.clone() };
            let mut stages = vec![first, MixStage { gain: level, ..MixStage::new(MixRole::Send(send.id)) }];
            stages.extend(tail(&chain));
            out.push(MixPath { send: Some(send.id), stages });
        }
        // A fader down to nothing on the way: nothing to play there.
        out.retain(|p| p.gain() > 0.0);
        out
    }

    // Routing edits are allowed on locked tracks, like the faders: they change the mix, not the edit.

    /// Changes a track's entry, dropping it again when it ends up with nothing set.
    fn change_track_mix<T>(&mut self, track_id: Id, body: impl FnOnce(&mut TrackMix) -> EditResult<T>) -> EditResult<T> {
        self.track_index(track_id)?;
        let mut routing = self.mix();
        let mut entry = routing.track(track_id).cloned().unwrap_or_else(|| TrackMix::new(track_id));
        let result = body(&mut entry)?;
        // Taken out and put back at the end, as Swift does: the order of entries is part of the file.
        routing.tracks.retain(|t| t.track_id != track_id);
        if !entry.is_default() { routing.tracks.push(entry); }
        self.set_mix(routing);
        Ok(result)
    }

    fn change_submix<T>(&mut self, id: Id, body: impl FnOnce(&mut Submix) -> EditResult<T>) -> EditResult<T> {
        let mut routing = self.mix();
        let i = routing.submixes.iter().position(|s| s.id == id).ok_or(EditError::NoSuchTrack)?;
        let result = body(&mut routing.submixes[i])?;
        self.set_mix(routing);
        Ok(result)
    }

    /// A new submix at the end of the mixer, going to the master. Named "Submix 1", "Submix 2"… when no name is
    /// given.
    pub fn add_submix(&mut self, name: Option<&str>) -> Submix {
        let mut routing = self.mix();
        let given = name.map(str::trim).unwrap_or("");
        let mut n = routing.submixes.len() + 1;
        while given.is_empty() && routing.submixes.iter().any(|s| s.name == format!("Submix {n}")) { n += 1; }
        let submix = Submix::new(&if given.is_empty() { format!("Submix {n}") } else { given.to_string() });
        routing.submixes.push(submix.clone());
        self.set_mix(routing);
        submix
    }

    /// Takes a submix out. What went into it goes where it went instead; sends to it are removed.
    pub fn remove_submix(&mut self, id: Id) -> EditResult<()> {
        let mut routing = self.mix();
        let gone = routing.submix(id).cloned().ok_or(EditError::NoSuchTrack)?;
        routing.submixes.retain(|s| s.id != id);
        for s in routing.submixes.iter_mut().filter(|s| s.output == Some(id)) { s.output = gone.output; }
        for t in routing.tracks.iter_mut() {
            if t.output == Some(id) { t.output = gone.output; }
            t.sends.retain(|s| s.submix != id);
        }
        routing.tracks.retain(|t| !t.is_default());
        self.set_mix(routing);
        Ok(())
    }

    pub fn rename_submix(&mut self, id: Id, name: &str) -> EditResult<()> {
        let trimmed = name.trim();
        if trimmed.is_empty() { return Err(EditError::OutOfRange); }
        self.change_submix(id, |s| { s.name = trimmed.into(); Ok(()) })
    }

    /// Moves a submix to another place in the mixer (kept inside the list).
    pub fn move_submix(&mut self, id: Id, index: i64) -> EditResult<()> {
        let mut routing = self.mix();
        let i = routing.submixes.iter().position(|s| s.id == id).ok_or(EditError::NoSuchTrack)?;
        let s = routing.submixes.remove(i);
        let to = index.clamp(0, routing.submixes.len() as i64) as usize;
        routing.submixes.insert(to, s);
        self.set_mix(routing);
        Ok(())
    }

    pub fn set_submix_volume(&mut self, id: Id, volume: f64) -> EditResult<()> {
        if !volume.is_finite() { return Err(EditError::OutOfRange); }
        self.change_submix(id, |s| { s.volume = clamp(volume); Ok(()) })
    }

    pub fn set_submix_pan(&mut self, id: Id, pan: f64) -> EditResult<()> {
        if !pan.is_finite() { return Err(EditError::OutOfRange); }
        self.change_submix(id, |s| { s.pan = clamp_pan(pan); Ok(()) })
    }

    pub fn set_submix_muted(&mut self, id: Id, muted: bool) -> EditResult<()> {
        self.change_submix(id, |s| { s.muted = muted; Ok(()) })
    }

    /// `exclusive`: every other solo (tracks' and submixes') goes off.
    pub fn set_submix_solo(&mut self, id: Id, solo: bool, exclusive: bool) -> EditResult<()> {
        if self.submix(id).is_none() { return Err(EditError::NoSuchTrack); }
        if exclusive && solo { self.clear_solos(); }
        self.change_submix(id, |s| { s.solo = solo; Ok(()) })
    }

    /// Every track's and submix's solo off.
    pub(crate) fn clear_solos(&mut self) {
        for t in self.tracks.iter_mut() { t.solo = false; }
        if self.mix_store.is_none() { return; }
        let mut routing = self.mix();
        for s in routing.submixes.iter_mut() { s.solo = false; }
        self.set_mix(routing);
    }

    /// Where a submix goes: another submix, or None for the master. A loop (into itself, or into one that already
    /// goes into it) is refused with `OutOfRange`.
    pub fn set_submix_output(&mut self, id: Id, output: Option<Id>) -> EditResult<()> {
        if self.submix(id).is_none() { return Err(EditError::NoSuchTrack); }
        if let Some(o) = output {
            if self.submix(o).is_none() { return Err(EditError::NoSuchTrack); }
            if o == id || self.submix_chain(Some(o)).iter().any(|s| s.id == id) { return Err(EditError::OutOfRange); }
        }
        self.change_submix(id, |s| { s.output = output; Ok(()) })
    }

    /// Where a track goes: a submix, or None for the master.
    pub fn set_track_output(&mut self, track_id: Id, output: Option<Id>) -> EditResult<()> {
        if output.is_some_and(|o| self.submix(o).is_none()) { return Err(EditError::NoSuchTrack); }
        self.change_track_mix(track_id, |e| { e.output = output; Ok(()) })
    }

    /// A new send from a track to a submix (a track may send to the same submix more than once).
    pub fn add_send(&mut self, track_id: Id, submix_id: Id, level: f64, pre_fader: bool) -> EditResult<AudioSend> {
        if !level.is_finite() { return Err(EditError::OutOfRange); }
        if self.submix(submix_id).is_none() { return Err(EditError::NoSuchTrack); }
        let send = AudioSend::new(submix_id, clamp(level), pre_fader);
        self.change_track_mix(track_id, |e| { e.sends.push(send.clone()); Ok(()) })?;
        Ok(send)
    }

    pub fn remove_send(&mut self, send_id: Id, track_id: Id) -> EditResult<()> {
        self.change_track_mix(track_id, |e| {
            if !e.sends.iter().any(|s| s.id == send_id) { return Err(EditError::NoSuchEffect); }
            e.sends.retain(|s| s.id != send_id);
            Ok(())
        })
    }

    fn change_send(&mut self, send_id: Id, track_id: Id, body: impl FnOnce(&mut AudioSend)) -> EditResult<()> {
        self.change_track_mix(track_id, |e| {
            let send = e.sends.iter_mut().find(|s| s.id == send_id).ok_or(EditError::NoSuchEffect)?;
            body(send);
            Ok(())
        })
    }

    pub fn set_send_level(&mut self, send_id: Id, track_id: Id, level: f64) -> EditResult<()> {
        if !level.is_finite() { return Err(EditError::OutOfRange); }
        self.change_send(send_id, track_id, |s| s.level = clamp(level))
    }

    pub fn set_send_pre_fader(&mut self, send_id: Id, track_id: Id, pre_fader: bool) -> EditResult<()> {
        self.change_send(send_id, track_id, |s| s.pre_fader = pre_fader)
    }

    // Strip effects (track, submix and master inserts). Keyframe times are timeline times.

    fn change_mix_effects<T>(&mut self, strip: MixStrip, body: impl FnOnce(&mut Vec<AudioEffect>) -> EditResult<T>) -> EditResult<T> {
        match strip {
            MixStrip::Master => {
                let mut routing = self.mix();
                let result = body(&mut routing.master_effects)?;
                self.set_mix(routing);
                Ok(result)
            }
            MixStrip::Track(id) => self.change_track_mix(id, |e| body(&mut e.effects)),
            MixStrip::Submix(id) => self.change_submix(id, |s| body(&mut s.effects)),
        }
    }

    fn change_mix_effect<T>(&mut self, effect_id: Id, strip: MixStrip, body: impl FnOnce(&mut AudioEffect) -> EditResult<T>) -> EditResult<T> {
        self.change_mix_effects(strip, |effects| {
            let effect = effects.iter_mut().find(|e| e.id == effect_id).ok_or(EditError::NoSuchEffect)?;
            body(effect)
        })
    }

    /// Adds an effect of a kind (its saved name) at its defaults after the strip's other effects.
    pub fn add_mix_effect(&mut self, kind: &str, strip: MixStrip) -> EditResult<AudioEffect> {
        let kind = audio_effect_kind(kind).ok_or(EditError::OutOfRange)?;
        let effect = AudioEffect::new(kind);
        self.change_mix_effects(strip, |list| { list.push(effect.clone()); Ok(()) })?;
        Ok(effect)
    }

    pub fn remove_mix_effect(&mut self, effect_id: Id, strip: MixStrip) -> EditResult<()> {
        self.change_mix_effects(strip, |list| {
            if !list.iter().any(|e| e.id == effect_id) { return Err(EditError::NoSuchEffect); }
            list.retain(|e| e.id != effect_id);
            Ok(())
        })
    }

    /// Puts an effect at another place in the strip's order (kept inside the list).
    pub fn move_mix_effect(&mut self, effect_id: Id, strip: MixStrip, index: i64) -> EditResult<()> {
        self.change_mix_effects(strip, |list| {
            let i = list.iter().position(|e| e.id == effect_id).ok_or(EditError::NoSuchEffect)?;
            let e = list.remove(i);
            list.insert(index.clamp(0, list.len() as i64) as usize, e);
            Ok(())
        })
    }

    /// Off: bypassed (kept, with its settings, but not heard).
    pub fn set_mix_effect_enabled(&mut self, effect_id: Id, strip: MixStrip, enabled: bool) -> EditResult<()> {
        self.change_mix_effect(effect_id, strip, |e| { e.enabled = enabled; Ok(()) })
    }

    /// Strip keyframes are on the timeline, so half a frame at normal speed.
    fn mix_keyframe_tolerance(&self) -> Time { Clip::keyframe_tolerance(self.frame(), 1.0) }

    /// A timeline time for a strip keyframe: on a frame, not before the start.
    fn mix_keyframe_time(&self, time: Time) -> EditResult<Time> {
        let t = self.settings.frame_rate.snap(time);
        if t < Time::ZERO { return Err(EditError::OutOfRange); }
        Ok(t)
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time`, which must then be given. Kept inside the range.
    pub fn set_mix_effect_parameter(&mut self, key: &str, effect_id: Id, strip: MixStrip, value: f64, time: Option<Time>) -> EditResult<()> {
        let tolerance = self.mix_keyframe_tolerance();
        let t = time.map(|t| self.mix_keyframe_time(t)).transpose()?;
        self.change_mix_effect(effect_id, strip, |effect| {
            let p = effect.info().and_then(|k| k.param(key)).filter(|_| value.is_finite()).ok_or(EditError::OutOfRange)?;
            let v = p.clamp(value);
            let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
            if a.keyframes.is_empty() {
                a.value = v;
            } else {
                a.keyframes.set_key(t.ok_or(EditError::OutOfRange)?, v, None, tolerance);
            }
            effect.parameters.insert(key.into(), a);
            Ok(())
        })
    }

    /// Turns animation of a strip effect's setting on (a first keyframe at `time` with its value now) or off (it
    /// keeps the value it has at `time`).
    pub fn set_mix_effect_keyframing(&mut self, on: bool, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> EditResult<()> {
        let t = if on { self.mix_keyframe_time(time)? } else { self.settings.frame_rate.snap(time).max(Time::ZERO) };
        self.change_mix_effect(effect_id, strip, |effect| {
            let p = effect.info().and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
            let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
            if on == a.is_animated() { return Ok(()); }
            if on {
                a.keyframes = vec![Keyframe::new(t, p.clamp(a.value), Easing::Linear)];
            } else {
                a.value = effect.value(key, t);
                a.keyframes.clear();
            }
            effect.parameters.insert(key.into(), a);
            Ok(())
        })
    }

    /// Changes how a strip effect's setting goes on from its keyframe at `time` (if there is one there).
    pub fn set_mix_effect_keyframe_easing(&mut self, easing: Easing, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> EditResult<()> {
        let (tolerance, t) = (self.mix_keyframe_tolerance(), self.settings.frame_rate.snap(time));
        self.change_mix_effect(effect_id, strip, |effect| {
            let a = effect.parameters.get_mut(key).ok_or(EditError::OutOfRange)?;
            a.keyframes.set_key_easing(easing, t, tolerance);
            Ok(())
        })
    }

    /// Removes a strip effect's keyframe at `time`, if there is one. The last one going turns animation off at its
    /// value.
    pub fn remove_mix_effect_keyframe(&mut self, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> EditResult<()> {
        let (tolerance, t) = (self.mix_keyframe_tolerance(), self.settings.frame_rate.snap(time));
        self.change_mix_effect(effect_id, strip, |effect| {
            let a = effect.parameters.get_mut(key).ok_or(EditError::OutOfRange)?;
            let last = if a.keyframes.len() == 1 { Some(a.keyframes[0].value) } else { None };
            a.keyframes.remove_key(t, tolerance);
            if let (true, Some(v)) = (a.keyframes.is_empty(), last) { a.value = v; }
            Ok(())
        })
    }

    /// Whether a strip effect's setting has a keyframe at a timeline time (within half a frame), for a filled
    /// keyframe button.
    pub fn has_mix_keyframe(&self, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> bool {
        let (tolerance, t) = (self.mix_keyframe_tolerance(), self.settings.frame_rate.snap(time));
        self.mix_effects(strip).iter().find(|e| e.id == effect_id).and_then(|e| e.parameters.get(key))
            .is_some_and(|a| a.keyframes.iter().any(|k| (k.time - t).0.abs() < tolerance.0))
    }

    /// A learned noise profile (as saved: sampleRate, frameSize, power) on a strip's noise reduction or Enhance
    /// voice; None: back to following the noise as it plays.
    pub fn set_mix_noise_profile(&mut self, profile: Option<Value>, effect_id: Id, strip: MixStrip) -> EditResult<()> {
        if profile.as_ref().is_some_and(|p| !noise_profile_is_sound(p)) { return Err(EditError::OutOfRange); }
        self.change_mix_effect(effect_id, strip, |effect| {
            if !learns_noise(&effect.kind) { return Err(EditError::OutOfRange); }
            match profile {
                Some(p) => { effect.extra.insert("noiseProfile".into(), p); }
                None => { effect.extra.remove("noiseProfile"); }
            }
            Ok(())
        })
    }

    /// Which microphone a strip's Enhance voice is tuned for (`audio_effects::VOICE_MICS`).
    pub fn set_mix_voice_mic(&mut self, mic: &str, effect_id: Id, strip: MixStrip) -> EditResult<()> {
        if !VOICE_MICS.contains(&mic) { return Err(EditError::OutOfRange); }
        self.change_mix_effect(effect_id, strip, |effect| {
            if effect.kind != "enhanceVoice" { return Err(EditError::OutOfRange); }
            effect.extra.insert("voiceMic".into(), Value::from(mic));
            Ok(())
        })
    }

    /// For `flattened_for_playback`: each compound clip's content track goes where the track the compound clip is
    /// on goes, with its effects and sends, and is metered as that track. `pairs` (content track, host track) in
    /// the order they were made (outer before inner, so a content track's host already has its entry).
    pub(crate) fn inherit_mix(&mut self, pairs: &[(Id, Id)]) {
        if pairs.is_empty() { return; }
        let mut routing = self.mix();
        for &(child, host) in pairs {
            let mut entry = routing.track(host).cloned().unwrap_or_else(|| TrackMix::new(host));
            entry.meter_track = entry.meter_track.or(Some(host));
            entry.track_id = child;
            routing.tracks.retain(|t| t.track_id != child);
            routing.tracks.push(entry);
        }
        // Stored as it is (`set_mix` would drop entries that only carry `meter_track`): never saved.
        self.mix_store = Some(routing);
    }

    /// For `problems()`.
    pub(crate) fn mix_routing_problems(&self) -> Vec<String> {
        let Some(routing) = &self.mix_store else { return vec![] };
        if self.focused_sequence.is_some() { return vec![]; }
        let mut out: Vec<String> = vec![];
        let (mut ids, mut effect_ids) = (HashSet::new(), HashSet::new());
        let submix_ids: HashSet<Id> = routing.submixes.iter().map(|s| s.id).collect();
        let in_range = |v: f64, low: f64, high: f64| v.is_finite() && v >= low && v <= high;
        let mut check = |effects: &[AudioEffect], place: &str, out: &mut Vec<String>| {
            for effect in effects {
                if !effect_ids.insert(effect.id) { out.push("mix effect id used twice".into()); }
                // A kind this app doesn't know (a newer iPad's) is kept as read.
                let Some(kind) = effect.info() else { continue };
                let keys: HashSet<&str> = effect.parameters.keys().map(String::as_str).collect();
                if keys != kind.params.iter().map(|p| p.key).collect() {
                    out.push(format!("mix effect {} with the wrong settings on {place}", kind.raw));
                }
                if (kind.raw == "enhanceVoice") != effect.extra.get("voiceMic").is_some_and(|m| !m.is_null()) {
                    out.push(format!("mix effect {} with the wrong microphone on {place}", kind.raw));
                }
                for p in kind.params {
                    let Some(a) = effect.parameters.get(p.key) else { continue };
                    if !in_range(a.value, p.min, p.max) || !a.keyframes.is_sound(p.min, p.max) {
                        out.push(format!("mix effect setting {} out of range or keyframes out of order on {place}", p.key));
                    }
                }
            }
        };
        for s in &routing.submixes {
            if !ids.insert(s.id) { out.push("submix id used twice".into()); }
            if s.name.is_empty() { out.push("submix without a name".into()); }
            if !in_range(s.volume, VOLUME_MIN, VOLUME_MAX) { out.push(format!("volume out of range on {}", s.name)); }
            if !in_range(s.pan, -1.0, 1.0) { out.push(format!("pan out of range on {}", s.name)); }
            if s.output.is_some_and(|o| !submix_ids.contains(&o)) { out.push(format!("{} goes to a submix that isn't there", s.name)); }
            if s.output == Some(s.id) || self.submix_chain(s.output).iter().any(|c| c.id == s.id) {
                out.push(format!("{} goes round in a loop", s.name));
            }
            check(&s.effects, &s.name, &mut out);
        }
        let mut track_ids = HashSet::new();
        for t in &routing.tracks {
            if !track_ids.insert(t.track_id) { out.push("track mix entry used twice".into()); }
            if t.is_default() { out.push("empty track mix entry".into()); }
            if t.output.is_some_and(|o| !submix_ids.contains(&o)) { out.push("a track goes to a submix that isn't there".into()); }
            let mut send_ids = HashSet::new();
            for send in &t.sends {
                if !send_ids.insert(send.id) { out.push("send id used twice".into()); }
                if !submix_ids.contains(&send.submix) { out.push("a send goes to a submix that isn't there".into()); }
                if !in_range(send.level, VOLUME_MIN, VOLUME_MAX) { out.push("send level out of range".into()); }
            }
            check(&t.effects, "a track's mix", &mut out);
        }
        check(&routing.master_effects, "the master", &mut out);
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edits::PlaceMode;

    fn s(seconds: f64) -> Time { Time::seconds(seconds) }

    /// A project with its V1 and A1 tracks' ids.
    fn project() -> (Project, Id, Id) {
        let p = Project::new("t");
        let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
        (p, v1, a1)
    }

    fn track(p: &Project, id: Id) -> Track { p.track(id).unwrap().clone() }

    #[test]
    fn no_routing_saves_nothing_and_old_files_open() {
        let (mut p, _, a1) = project();
        let plain = p.encode();
        assert!(!plain.contains("\"mix\""));
        let fx = p.add_mix_effect("equalizer", MixStrip::Track(a1)).unwrap();
        assert!(p.encode().contains("\"mix\""));
        p.remove_mix_effect(fx.id, MixStrip::Track(a1)).unwrap();
        assert!(p.mix_store.is_none());
        assert_eq!(p.encode(), plain);
        let reopened = Project::decode(&plain).unwrap();
        assert!(reopened.mix().is_empty());
        assert_eq!(reopened.mix_paths(&track(&reopened, a1)).len(), 1);
    }

    #[test]
    fn routing_round_trips_and_tolerates_missing_keys() {
        let (mut p, v1, a1) = project();
        let bus = p.add_submix(Some("Dialogue"));
        let verb = p.add_submix(None);
        assert_eq!(verb.name, "Submix 2");
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.add_send(v1, verb.id, 0.5, true).unwrap();
        let comp = p.add_mix_effect("compressor", MixStrip::Submix(bus.id)).unwrap();
        p.add_mix_effect("limiter", MixStrip::Master).unwrap();
        p.set_mix_effect_keyframing(true, "threshold", comp.id, MixStrip::Submix(bus.id), s(1.0)).unwrap();
        p.set_mix_effect_parameter("threshold", comp.id, MixStrip::Submix(bus.id), -30.0, Some(s(3.0))).unwrap();
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        let reopened = Project::decode(&p.encode()).unwrap();
        assert_eq!(reopened, p);
        assert!(reopened.extra.is_empty());

        // Entries written by a later app with only some keys still open.
        let (id, t) = (Id::new(), Id::new());
        let json = format!(r#"{{"submixes": [{{"id": "{id}"}}], "tracks": [{{"trackID": "{t}", "output": "{id}",
            "sends": [{{"id": "{}", "submix": "{id}"}}]}}]}}"#, Id::new());
        let routing: MixRouting = serde_json::from_str(&json).unwrap();
        assert_eq!(routing.submixes[0].volume, 1.0);
        assert_eq!(routing.submixes[0].name, "Submix");
        assert_eq!(routing.tracks[0].sends[0].level, 1.0);
        assert!(!routing.tracks[0].sends[0].pre_fader);
        assert!(routing.tracks[0].effects.is_empty() && routing.master_effects.is_empty());
        // What Swift writes: no output key for the master, no meter track.
        let written = serde_json::to_value(&routing).unwrap();
        assert!(written["submixes"][0].get("output").is_none() && written["tracks"][0].get("meterTrack").is_none());
    }

    #[test]
    fn loops_are_refused() {
        let (mut p, _, _) = project();
        let (a, b, c) = (p.add_submix(None), p.add_submix(None), p.add_submix(None));
        p.set_submix_output(a.id, Some(b.id)).unwrap();
        p.set_submix_output(b.id, Some(c.id)).unwrap();
        let before = p.clone();
        assert_eq!(p.set_submix_output(c.id, Some(a.id)), Err(EditError::OutOfRange));
        assert!(p.set_submix_output(a.id, Some(a.id)).is_err());
        assert_eq!(p.set_submix_output(a.id, Some(Id::new())), Err(EditError::NoSuchTrack));
        assert_eq!(p, before);
        assert_eq!(p.submix_chain(Some(a.id)).iter().map(|s| s.id).collect::<Vec<_>>(), vec![a.id, b.id, c.id]);
        p.set_submix_output(c.id, None).unwrap();
        assert!(p.problems().is_empty());

        // A loop in a file (never made by the edits) is reported, and following it ends.
        let mut bad = p.clone();
        let mut routing = bad.mix();
        routing.submixes[2].output = Some(a.id);
        bad.set_mix(routing);
        assert!(bad.problems().iter().any(|m| m.contains("loop")));
        assert_eq!(bad.submix_chain(Some(a.id)).len(), 3);
    }

    #[test]
    fn removing_a_submix_reroutes_what_went_into_it() {
        let (mut p, v1, a1) = project();
        let (top, mid, other) = (p.add_submix(Some("Top")), p.add_submix(Some("Mid")), p.add_submix(Some("Other")));
        p.set_submix_output(mid.id, Some(top.id)).unwrap();
        p.set_submix_output(other.id, Some(mid.id)).unwrap();
        p.set_track_output(a1, Some(mid.id)).unwrap();
        p.add_send(v1, mid.id, 1.0, false).unwrap();
        p.remove_submix(mid.id).unwrap();
        assert_eq!(p.track_mix(a1).output, Some(top.id));
        assert_eq!(p.submix(other.id).unwrap().output, Some(top.id));
        assert!(p.mix().track(v1).is_none(), "an entry left with nothing is dropped");
        assert!(p.problems().is_empty());
        assert!(p.remove_submix(mid.id).is_err());
        assert!(p.set_track_output(a1, Some(mid.id)).is_err());
        assert!(p.add_send(a1, mid.id, 1.0, false).is_err());
    }

    #[test]
    fn paths_have_their_stages_in_order() {
        let (mut p, _, a1) = project();
        let (bus, verb) = (p.add_submix(Some("Bus")), p.add_submix(Some("Verb")));
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.set_track_volume(a1, 0.5).unwrap();
        p.set_track_pan(a1, 0.25).unwrap();
        p.set_submix_volume(bus.id, 2.0).unwrap();
        p.set_submix_pan(bus.id, -0.5).unwrap();
        p.set_master_volume(0.8).unwrap();
        let eq = p.add_mix_effect("equalizer", MixStrip::Track(a1)).unwrap();
        let off = p.add_mix_effect("delay", MixStrip::Track(a1)).unwrap();
        p.set_mix_effect_enabled(off.id, MixStrip::Track(a1), false).unwrap();
        let bus_fx = p.add_mix_effect("compressor", MixStrip::Submix(bus.id)).unwrap();
        let master_fx = p.add_mix_effect("limiter", MixStrip::Master).unwrap();
        let post = p.add_send(a1, verb.id, 0.25, false).unwrap();
        let pre = p.add_send(a1, verb.id, 2.0, true).unwrap();

        let paths = p.mix_paths(&track(&p, a1));
        assert_eq!(paths.iter().map(|p| p.send).collect::<Vec<_>>(), vec![None, Some(post.id), Some(pre.id)]);
        let main = &paths[0];
        assert_eq!(main.stages.iter().map(|s| s.role).collect::<Vec<_>>(),
                   vec![MixRole::Strip(MixStrip::Track(a1)), MixRole::Strip(MixStrip::Submix(bus.id)), MixRole::Strip(MixStrip::Master)]);
        let ids = |s: &MixStage| s.effects.iter().map(|e| e.id).collect::<Vec<_>>();
        assert_eq!(main.stages.iter().map(ids).collect::<Vec<_>>(), vec![vec![eq.id], vec![bus_fx.id], vec![master_fx.id]], "bypassed effects left out");
        assert_eq!(main.stages.iter().map(|s| s.gain).collect::<Vec<_>>(), vec![0.5, 2.0, 0.8]);
        assert_eq!(main.stages.iter().map(|s| s.pan).collect::<Vec<_>>(), vec![0.25, -0.5, 0.0]);
        assert!((main.gain() - 0.8).abs() < 1e-12);
        assert!((p.mix_gain(&track(&p, a1)) - 0.8).abs() < 1e-12);
        assert!(main.stages.iter().all(|s| s.metered));

        // Post-fader: the fader and pan, then the level. Pre-fader: effects only, then the level.
        assert_eq!(paths[1].stages.iter().map(|s| s.role).collect::<Vec<_>>(),
                   vec![MixRole::Strip(MixStrip::Track(a1)), MixRole::Send(post.id), MixRole::Strip(MixStrip::Submix(verb.id)), MixRole::Strip(MixStrip::Master)]);
        assert_eq!(paths[1].stages.iter().map(|s| s.gain).collect::<Vec<_>>(), vec![0.5, 0.25, 1.0, 0.8]);
        assert_eq!(paths[1].stages[0].pan, 0.25);
        assert_eq!(paths[2].stages.iter().map(|s| s.gain).collect::<Vec<_>>(), vec![1.0, 2.0, 1.0, 0.8]);
        assert_eq!(paths[2].stages[0].pan, 0.0);
        assert_eq!(ids(&paths[2].stages[0]), vec![eq.id]);
        // The track's meter counts its own output only.
        assert_eq!(paths[1].stages.iter().map(|s| s.metered).collect::<Vec<_>>(), vec![false, false, true, true]);
    }

    #[test]
    fn mute_and_solo_go_through_submixes() {
        let (mut p, v1, a1) = project();
        let a2 = p.add_track(TrackKind::Audio);
        let (bus, verb) = (p.add_submix(None), p.add_submix(None));
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.add_send(a2, verb.id, 1.0, false).unwrap();
        let heard = |p: &Project, id: Id| p.mix_paths(&track(p, id)).iter().map(|p| p.send).collect::<Vec<_>>();

        // A muted submix silences what goes into it, not the tracks' sends elsewhere.
        p.set_submix_muted(bus.id, true).unwrap();
        assert!(!p.is_audible(&track(&p, a1)));
        assert_eq!(p.mix_gain(&track(&p, a1)), 0.0);
        p.set_submix_muted(bus.id, false).unwrap();
        p.set_submix_muted(verb.id, true).unwrap();
        assert_eq!(heard(&p, a2).len(), 1);
        p.set_submix_muted(verb.id, false).unwrap();
        assert_eq!(heard(&p, a2).len(), 2);

        // Soloing a submix: what goes into it is heard, the rest isn't.
        p.set_submix_solo(bus.id, true, false).unwrap();
        assert!(p.has_solo());
        assert!(p.is_audible(&track(&p, a1)));
        assert!(!p.is_audible(&track(&p, v1)));
        assert!(heard(&p, a2).is_empty());
        p.set_submix_solo(verb.id, true, false).unwrap();
        assert_eq!(heard(&p, a2).len(), 1);
        assert!(heard(&p, a2)[0].is_some());
        // Exclusive solo of a track clears the submixes' solos, and the other way round.
        p.set_track_solo(v1, true, true).unwrap();
        assert!(!p.mix().submixes.iter().any(|s| s.solo));
        assert!(p.is_audible(&track(&p, v1)) && !p.is_audible(&track(&p, a1)));
        p.set_submix_solo(verb.id, true, true).unwrap();
        assert!(!p.tracks.iter().any(|t| t.solo));
        // A muted track isn't heard through its sends either.
        p.set_track_muted(a2, true).unwrap();
        assert!(heard(&p, a2).is_empty());
        assert!(p.problems().is_empty());
    }

    #[test]
    fn strip_effect_edits_and_keyframes() {
        let (mut p, _, a1) = project();
        p.settings.frame_rate = crate::time::FrameRate::new(30000, 1001);
        let strip = MixStrip::Track(a1);
        let a = p.add_mix_effect("highPass", strip).unwrap();
        let b = p.add_mix_effect("reverb", strip).unwrap();
        let order = |p: &Project| p.mix_effects(strip).iter().map(|e| e.id).collect::<Vec<_>>();
        p.move_mix_effect(b.id, strip, -5).unwrap();
        assert_eq!(order(&p), vec![b.id, a.id]);
        p.move_mix_effect(b.id, strip, 99).unwrap();
        assert_eq!(order(&p), vec![a.id, b.id]);

        // A plain value, clamped.
        p.set_mix_effect_parameter("frequency", a.id, strip, 99_999.0, None).unwrap();
        assert_eq!(p.mix_effects(strip)[0].value("frequency", Time::ZERO), 2000.0);
        // Keyframes in timeline time, on frames.
        p.set_mix_effect_keyframing(true, "frequency", a.id, strip, s(2.0)).unwrap();
        assert!(p.set_mix_effect_parameter("frequency", a.id, strip, 100.0, None).is_err());
        p.set_mix_effect_parameter("frequency", a.id, strip, 100.0, Some(s(4.0))).unwrap();
        let keys = p.mix_effects(strip)[0].parameters["frequency"].keyframes.clone();
        assert_eq!(keys.len(), 2);
        assert!(keys.iter().all(|k| p.settings.frame_rate.snap(k.time) == k.time));
        assert!((p.mix_effects(strip)[0].value("frequency", s(3.0)) - 1050.0).abs() < 5.0);
        assert!(p.has_mix_keyframe("frequency", a.id, strip, s(4.0)));
        assert!(!p.has_mix_keyframe("frequency", a.id, strip, s(5.0)));
        p.set_mix_effect_keyframe_easing(Easing::EaseInOut, "frequency", a.id, strip, s(2.0)).unwrap();
        assert_eq!(p.mix_effects(strip)[0].parameters["frequency"].keyframes[0].easing, Easing::EaseInOut);
        assert!(p.set_mix_effect_parameter("frequency", a.id, strip, 100.0, Some(s(-1.0))).is_err());
        // Removing keyframes: the last one leaves its value.
        p.remove_mix_effect_keyframe("frequency", a.id, strip, s(2.0)).unwrap();
        p.remove_mix_effect_keyframe("frequency", a.id, strip, s(4.0)).unwrap();
        let f = &p.mix_effects(strip)[0].parameters["frequency"];
        assert!(!f.is_animated() && f.value == 100.0);

        // Off keeps the value at that time.
        p.set_mix_effect_keyframing(true, "mix", b.id, strip, Time::ZERO).unwrap();
        p.set_mix_effect_parameter("mix", b.id, strip, 1.0, Some(s(10.0))).unwrap();
        p.set_mix_effect_keyframing(false, "mix", b.id, strip, s(5.0)).unwrap();
        assert!((p.mix_effects(strip)[1].parameters["mix"].value - 0.65).abs() < 0.01);

        // Bypass, unknown settings and effects, noise profiles.
        p.set_mix_effect_enabled(b.id, strip, false).unwrap();
        assert_eq!(p.mix_paths(&track(&p, a1))[0].stages[0].effects.iter().map(|e| e.id).collect::<Vec<_>>(), vec![a.id]);
        let before = p.clone();
        assert!(p.set_mix_effect_parameter("nope", a.id, strip, 1.0, None).is_err());
        assert!(p.set_mix_effect_parameter("frequency", a.id, strip, f64::NAN, None).is_err());
        assert_eq!(p.remove_mix_effect(Id::new(), strip), Err(EditError::NoSuchEffect));
        assert_eq!(p.add_mix_effect("equalizer", MixStrip::Track(Id::new())).unwrap_err(), EditError::NoSuchTrack);
        assert!(p.add_mix_effect("equalizer", MixStrip::Submix(Id::new())).is_err());
        assert!(p.add_mix_effect("nonsense", strip).is_err());
        assert!(p.set_mix_noise_profile(None, a.id, strip).is_err());
        assert_eq!(p, before);
        let dn = p.add_mix_effect("denoise", MixStrip::Master).unwrap();
        let profile = serde_json::json!({"sampleRate": 48000.0, "frameSize": 8, "power": [1, 1, 1, 1, 1]});
        assert!(p.set_mix_noise_profile(Some(serde_json::json!({"sampleRate": 48000.0, "frameSize": 6, "power": [1]})), dn.id, MixStrip::Master).is_err());
        p.set_mix_noise_profile(Some(profile.clone()), dn.id, MixStrip::Master).unwrap();
        assert_eq!(p.mix_effects(MixStrip::Master)[0].extra.get("noiseProfile"), Some(&profile));
        let voice = p.add_mix_effect("enhanceVoice", MixStrip::Master).unwrap();
        p.set_mix_voice_mic("headset", voice.id, MixStrip::Master).unwrap();
        assert!(p.set_mix_voice_mic("headset", dn.id, MixStrip::Master).is_err());
        assert!(p.set_mix_voice_mic("tin can", voice.id, MixStrip::Master).is_err());
        assert!(p.problems().is_empty(), "{:?}", p.problems());

        // Allowed on a locked track, like the faders.
        p.tracks[1].locked = true;
        p.add_mix_effect("deEss", strip).unwrap();
    }

    #[test]
    fn send_edits() {
        let (mut p, _, a1) = project();
        let verb = p.add_submix(None);
        let send = p.add_send(a1, verb.id, 9.0, false).unwrap();
        assert_eq!(p.track_mix(a1).sends[0].level, 4.0);
        p.set_send_level(send.id, a1, 0.3).unwrap();
        p.set_send_pre_fader(send.id, a1, true).unwrap();
        let got = &p.track_mix(a1).sends[0];
        assert!(got.id == send.id && got.submix == verb.id && got.level == 0.3 && got.pre_fader);
        assert!(p.set_send_level(send.id, a1, f64::NAN).is_err());
        assert!(p.set_send_level(Id::new(), a1, 1.0).is_err());
        assert!(p.add_send(Id::new(), verb.id, 1.0, false).is_err());
        // A send at 0 isn't played.
        p.set_send_level(send.id, a1, 0.0).unwrap();
        assert_eq!(p.mix_paths(&track(&p, a1)).len(), 1);
        p.remove_send(send.id, a1).unwrap();
        assert!(p.mix().track(a1).is_none());
        assert!(p.remove_send(send.id, a1).is_err());
        assert!(p.problems().is_empty());
    }

    #[test]
    fn an_entry_moves_to_the_end_when_changed() {
        // As in Swift, a changed entry goes to the end of the list (the order is part of the file).
        let (mut p, v1, a1) = project();
        let bus = p.add_submix(None);
        p.set_track_output(v1, Some(bus.id)).unwrap();
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.set_track_output(v1, Some(bus.id)).unwrap();
        assert_eq!(p.mix().tracks.iter().map(|t| t.track_id).collect::<Vec<_>>(), vec![a1, v1]);
    }

    #[test]
    fn folding_gains_only_without_effects() {
        let (mut p, _, a1) = project();
        let bus = p.add_submix(None);
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.set_track_volume(a1, 0.5).unwrap();
        p.set_submix_volume(bus.id, 3.0).unwrap();
        p.set_submix_pan(bus.id, 1.0).unwrap();
        let path = p.mix_paths(&track(&p, a1))[0].clone();
        let (folded, gain) = path.folding_gains();
        assert!((gain - 1.5).abs() < 1e-12);
        assert!(folded.stages.iter().all(|s| s.gain == 1.0));
        assert_eq!(folded.stages[1].pan, 1.0, "pans stay");
        p.add_mix_effect("compressor", MixStrip::Master).unwrap();
        let with_fx = p.mix_paths(&track(&p, a1))[0].clone();
        assert_eq!(with_fx.folding_gains(), (with_fx.clone(), 1.0));
    }

    #[test]
    fn render_runs_the_chain_in_order() {
        let (mut p, _, a1) = project();
        let bus = p.add_submix(None);
        p.set_track_output(a1, Some(bus.id)).unwrap();
        p.add_mix_effect("highPass", MixStrip::Track(a1)).unwrap();
        p.add_mix_effect("lowPass", MixStrip::Submix(bus.id)).unwrap();
        p.add_mix_effect("limiter", MixStrip::Master).unwrap();
        p.set_track_volume(a1, 2.0).unwrap();
        p.set_track_pan(a1, 1.0).unwrap();
        p.set_submix_volume(bus.id, 0.5).unwrap();
        p.set_master_volume(3.0).unwrap();
        let path = p.mix_paths(&track(&p, a1))[0].clone();
        let mut log = vec![];
        let mut metered = std::collections::HashMap::new();
        let mut sound = vec![vec![1.0f32, 1.0], vec![1.0, 1.0]];
        path.render(&mut sound, |e, ch| {
            // A stand-in for each effect: records what it got, then adds 1 (not linear, so the order shows).
            log.push(format!("{} {}", e.kind, ch[1][0]));
            for c in ch.iter_mut() { for x in c.iter_mut() { *x += 1.0; } }
        }, |strip, ch| { metered.insert(strip, ch[1][0]); });
        assert_eq!(log, vec!["highPass 1", "lowPass 4", "limiter 2.5"]);
        assert_eq!(sound[1], vec![10.5, 10.5]);
        assert!((sound[0][0] - 4.5).abs() < 1e-5);
        assert_eq!(metered[&MixStrip::Track(a1)], 4.0);
        assert_eq!(metered[&MixStrip::Submix(bus.id)], 2.5);
        assert_eq!(metered[&MixStrip::Master], 10.5);
    }

    #[test]
    fn compound_clip_content_goes_where_its_track_goes() {
        let (mut p, _, a1) = project();
        let item = MediaItem { id: Id::new(), name: "s".into(), kind: MediaKind::Audio, file_name: "s.m4a".into(),
            duration: s(4.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let clip = p.insert(item.id, a1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        let bus = p.add_submix(None);
        p.set_track_output(a1, Some(bus.id)).unwrap();
        let fx = p.add_mix_effect("equalizer", MixStrip::Track(a1)).unwrap();
        p.nest(&[clip.id], None).unwrap();
        let flat = p.flattened_for_playback();
        assert!(flat.tracks.len() > p.tracks.len(), "no content tracks");
        let inner = flat.tracks.last().unwrap();
        let paths = flat.mix_paths(inner);
        assert_eq!(paths[0].stages[0].role, MixRole::Strip(MixStrip::Track(a1)), "metered as the compound clip's track");
        assert_eq!(paths[0].stages[0].effects.iter().map(|e| e.id).collect::<Vec<_>>(), vec![fx.id]);
        assert_eq!(paths[0].stages[1].role, MixRole::Strip(MixStrip::Submix(bus.id)));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_fader_at_zero_leaves_its_path_out() {
        let (mut p, _, a1) = project();
        let verb = p.add_submix(None);
        p.add_send(a1, verb.id, 1.0, true).unwrap();
        p.set_track_volume(a1, 0.0).unwrap();
        // The output is silent, the pre-fader send still heard.
        assert_eq!(p.mix_paths(&track(&p, a1)).iter().map(|p| p.send).collect::<Vec<_>>(), vec![Some(p.track_mix(a1).sends[0].id)]);
        assert_eq!(p.mix_gain(&track(&p, a1)), 0.0);
        p.set_master_volume(0.0).unwrap();
        assert!(p.mix_paths(&track(&p, a1)).is_empty());
    }
}
