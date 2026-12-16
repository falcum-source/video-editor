//! The audio track mixer past the faders, as in Core/Sources/EditorCore/MixRouting.swift: effects on tracks,
//! submixes (buses) and the master, where each track's sound goes, and sends.
//!
//!   clip volume and fades → clip effects → track effects → track fader → track pan ─┬→ submix … → master
//!                                                                                   └→ sends (level) → submix …
//!   submix: its effects → its fader → its pan → its output (another submix or the master)
//!   master: its effects → the master fader
//!
//! Kept in `Project::mix_store`, saved under "mix" only when something is set.

use crate::audio_effects::{audio_effect_kind, AudioEffect};
use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{Keyframe, KeyframeList, Animatable};
use crate::mixer::{clamp, VOLUME_MAX, VOLUME_MIN};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashSet;

/// A strip of the mixer: a track, a submix or the master. Names an effect chain and a meter.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum MixStrip { Track(Id), Submix(Id), Master }

fn one() -> f64 { 1.0 }

/// The microphones "Enhance voice" is tuned for (`VoiceMic`).
pub const VOICE_MICS: &[&str] = &["general", "headset", "deskMic", "laptop", "phone"];

/// Part of a track's sound sent to a submix as well as to its output (a reverb bus, say).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AudioSend {
    pub id: Id,
    /// The submix it goes to.
    pub submix: Id,
    /// Linear gain, 0…4 like a fader.
    #[serde(default = "one")]
    pub level: f64,
    /// Taken before the track's fader and pan (after its effects); false: after them.
    #[serde(rename = "preFader", default)]
    pub pre_fader: bool,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<Id>,
    #[serde(default)]
    pub sends: Vec<AudioSend>,
    /// Only on a project made for playing: the content of a compound clip is metered as the track the compound
    /// clip is on. Never saved.
    #[serde(skip)]
    pub meter_track: Option<Id>,
}

impl TrackMix {
    pub fn new(track_id: Id) -> TrackMix { TrackMix { track_id, effects: vec![], output: None, sends: vec![], meter_track: None } }
    /// Nothing set: the track goes straight to the master with no effects.
    pub fn is_default(&self) -> bool { self.effects.is_empty() && self.output.is_none() && self.sends.is_empty() }
}

fn submix_name() -> String { "Submix".into() }

/// A submix (bus): tracks and sends go into it, and it goes on to another submix or the master.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Submix {
    pub id: Id,
    #[serde(default = "submix_name")]
    pub name: String,
    #[serde(default)]
    pub effects: Vec<AudioEffect>,
    #[serde(default = "one")]
    pub volume: f64,
    #[serde(default)]
    pub pan: f64,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub solo: bool,
    /// Another submix; None: the master. Never a loop.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<Id>,
}

impl Submix {
    pub fn new(name: String) -> Submix {
        Submix { id: Id::new(), name, effects: vec![], volume: 1.0, pan: 0.0, muted: false, solo: false, output: None }
    }
}

/// The routing of the whole mix.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct MixRouting {
    /// In the mixer's order.
    #[serde(default)]
    pub submixes: Vec<Submix>,
    /// Only tracks with something set. An entry can outlive its track (it comes back on undo) and is then ignored.
    #[serde(default)]
    pub tracks: Vec<TrackMix>,
    /// After every track and submix, before the master fader.
    #[serde(rename = "masterEffects", default)]
    pub master_effects: Vec<AudioEffect>,
}

impl MixRouting {
    pub fn is_empty(&self) -> bool {
        self.submixes.is_empty() && self.master_effects.is_empty() && self.tracks.iter().all(TrackMix::is_default)
    }
    pub fn track(&self, id: Id) -> Option<&TrackMix> { self.tracks.iter().find(|t| t.track_id == id) }
    pub fn submix(&self, id: Id) -> Option<&Submix> { self.submixes.iter().find(|s| s.id == id) }
}

/// What a step on the way to the speakers is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MixRole {
    Strip(MixStrip),
    /// A send's level (`AudioSend::id`).
    Send(Id),
}

/// One step on the way from a track to the speakers: its effects (switched-on ones), then `gain`, then `pan`.
#[derive(Clone, Debug, PartialEq)]
pub struct MixStage {
    pub role: MixRole,
    pub effects: Vec<AudioEffect>,
    pub gain: f64,
    pub pan: f64,
    /// Whether the sound after this stage counts on the strip's meter.
    pub metered: bool,
}

impl MixStage {
    fn new(role: MixRole, effects: Vec<AudioEffect>, gain: f64, pan: f64, metered: bool) -> MixStage {
        MixStage { role, effects, gain, pan, metered }
    }
    pub fn strip(&self) -> Option<MixStrip> { if let MixRole::Strip(s) = self.role { Some(s) } else { None } }
}

/// One way a track's sound reaches the master: its output, or one of its sends.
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
    /// With no effects anywhere the order of gains doesn't matter: the path with every gain at 1 and their
    /// product, to be put in the clips' volume. With effects, unchanged and 1.
    pub fn folding_gains(&self) -> (MixPath, f64) {
        if self.has_effects() { return (self.clone(), 1.0); }
        let mut out = self.clone();
        for s in out.stages.iter_mut() { s.gain = 1.0; }
        (out, self.gain())
    }
}

pub fn clamp_pan(pan: f64) -> f64 { if pan.is_finite() { pan.clamp(-1.0, 1.0) } else { 0.0 } }

fn enabled(effects: &[AudioEffect]) -> Vec<AudioEffect> { effects.iter().filter(|e| e.enabled).cloned().collect() }

impl Project {
    /// The mix's routing (an empty one when nothing is set).
    pub fn mix(&self) -> MixRouting { self.mix_store.clone().unwrap_or_default() }
    /// Sets the routing; one with nothing in it stores nothing.
    pub fn set_mix(&mut self, routing: MixRouting) { self.mix_store = if routing.is_empty() { None } else { Some(routing) }; }

    /// A track's entry (a default one when nothing is set).
    pub fn track_mix(&self, track_id: Id) -> TrackMix {
        self.mix_store.as_ref().and_then(|m| m.track(track_id)).cloned().unwrap_or_else(|| TrackMix::new(track_id))
    }
    pub fn submix(&self, id: Id) -> Option<&Submix> { self.mix_store.as_ref().and_then(|m| m.submix(id)) }

    /// A strip's effects, in order ([] for a strip that isn't there).
    pub fn mix_effects(&self, strip: MixStrip) -> Vec<AudioEffect> {
        let Some(m) = &self.mix_store else { return vec![] };
        match strip {
            MixStrip::Master => m.master_effects.clone(),
            MixStrip::Track(id) => m.track(id).map(|t| t.effects.clone()).unwrap_or_default(),
            MixStrip::Submix(id) => m.submix(id).map(|s| s.effects.clone()).unwrap_or_default(),
        }
    }

    /// The submixes from an output on to the master, in order (a loop, never made by the edits, is cut).
    pub fn submix_chain(&self, output: Option<Id>) -> Vec<Submix> {
        let (mut out, mut seen, mut next) = (vec![], HashSet::new(), output);
        while let Some(id) = next {
            let Some(s) = self.submix(id) else { break };
            if !seen.insert(id) { break; }
            out.push(s.clone());
            next = s.output;
        }
        out
    }

    pub(crate) fn is_audible_through(&self, track: &Track, chain: &[Submix], solo: bool) -> bool {
        if track.muted || chain.iter().any(|s| s.muted) { return false; }
        !solo || track.solo || chain.iter().any(|s| s.solo)
    }

    /// Every way a heard track's sound reaches the master: its output first (when heard), then its heard sends.
    /// A path with a fader at 0 on the way is left out.
    pub fn mix_paths(&self, track: &Track) -> Vec<MixPath> {
        if track.muted { return vec![]; }
        let routing = self.mix();
        let entry = routing.track(track.id).cloned().unwrap_or_else(|| TrackMix::new(track.id));
        let solo = self.has_solo();
        let effects = enabled(&entry.effects);
        let strip = MixStrip::Track(entry.meter_track.unwrap_or(track.id));
        let master = MixStage::new(MixRole::Strip(MixStrip::Master), enabled(&routing.master_effects), clamp(self.master_volume), 0.0, true);
        let tail = |chain: &[Submix]| -> Vec<MixStage> {
            let mut out: Vec<MixStage> = chain.iter().map(|s| MixStage::new(MixRole::Strip(MixStrip::Submix(s.id)), enabled(&s.effects),
                clamp(s.volume), clamp_pan(s.pan), true)).collect();
            out.push(master.clone());
            out
        };
        let mut out = vec![];
        let main = self.submix_chain(entry.output);
        if self.is_audible_through(track, &main, solo) {
            let mut stages = vec![MixStage::new(MixRole::Strip(strip), effects.clone(), clamp(track.volume), clamp_pan(track.pan), true)];
            stages.extend(tail(&main));
            out.push(MixPath { send: None, stages });
        }
        for send in entry.sends.iter().filter(|s| routing.submix(s.submix).is_some()) {
            let level = clamp(send.level);
            let chain = self.submix_chain(Some(send.submix));
            if level <= 0.0 || !self.is_audible_through(track, &chain, solo) { continue; }
            let own = if send.pre_fader {
                MixStage::new(MixRole::Strip(strip), effects.clone(), 1.0, 0.0, false)
            } else {
                MixStage::new(MixRole::Strip(strip), effects.clone(), clamp(track.volume), clamp_pan(track.pan), false)
            };
            let mut stages = vec![own, MixStage::new(MixRole::Send(send.id), vec![], level, 0.0, false)];
            stages.extend(tail(&chain));
            out.push(MixPath { send: Some(send.id), stages });
        }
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
        let submix = Submix::new(if given.is_empty() { format!("Submix {n}") } else { given.to_string() });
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
        self.change_submix(id, |s| { s.name = trimmed.to_string(); Ok(()) })
    }

    /// Moves a submix to another place in the mixer (kept inside the list).
    pub fn move_submix(&mut self, id: Id, index: i64) -> EditResult<()> {
        let mut routing = self.mix();
        let i = routing.submixes.iter().position(|s| s.id == id).ok_or(EditError::NoSuchTrack)?;
        let s = routing.submixes.remove(i);
        let at = index.clamp(0, routing.submixes.len() as i64) as usize;
        routing.submixes.insert(at, s);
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
        let mut p = self.clone();
        if exclusive && solo { p.clear_solos(); }
        p.change_submix(id, |s| { s.solo = solo; Ok(()) })?;
        *self = p;
        Ok(())
    }

    /// Every track's and submix's solo off.
    pub(crate) fn clear_solos(&mut self) {
        for t in self.tracks.iter_mut() { t.solo = false; }
        if self.mix_store.is_none() { return; }
        let mut routing = self.mix();
        for s in routing.submixes.iter_mut() { s.solo = false; }
        self.set_mix(routing);
    }

    /// Where a submix goes: another submix, or None for the master. A loop is refused with `OutOfRange`.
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
        if let Some(o) = output { if self.submix(o).is_none() { return Err(EditError::NoSuchTrack); } }
        self.change_track_mix(track_id, |t| { t.output = output; Ok(()) })
    }

    /// A new send from a track to a submix (a track may send to the same submix more than once).
    pub fn add_send(&mut self, track_id: Id, submix_id: Id, level: f64, pre_fader: bool) -> EditResult<AudioSend> {
        if !level.is_finite() { return Err(EditError::OutOfRange); }
        if self.submix(submix_id).is_none() { return Err(EditError::NoSuchTrack); }
        let send = AudioSend { id: Id::new(), submix: submix_id, level: clamp(level), pre_fader };
        let copy = send.clone();
        self.change_track_mix(track_id, |t| { t.sends.push(copy); Ok(()) })?;
        Ok(send)
    }

    pub fn remove_send(&mut self, send_id: Id, track_id: Id) -> EditResult<()> {
        self.change_track_mix(track_id, |t| {
            if !t.sends.iter().any(|s| s.id == send_id) { return Err(EditError::NoSuchEffect); }
            t.sends.retain(|s| s.id != send_id);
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

    fn change_send(&mut self, send_id: Id, track_id: Id, body: impl FnOnce(&mut AudioSend)) -> EditResult<()> {
        self.change_track_mix(track_id, |t| {
            let s = t.sends.iter_mut().find(|s| s.id == send_id).ok_or(EditError::NoSuchEffect)?;
            body(s);
            Ok(())
        })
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
            MixStrip::Track(id) => self.change_track_mix(id, |t| body(&mut t.effects)),
            MixStrip::Submix(id) => self.change_submix(id, |s| body(&mut s.effects)),
        }
    }

    fn change_mix_effect<T>(&mut self, effect_id: Id, strip: MixStrip, body: impl FnOnce(&mut AudioEffect) -> EditResult<T>) -> EditResult<T> {
        self.change_mix_effects(strip, |effects| {
            let e = effects.iter_mut().find(|e| e.id == effect_id).ok_or(EditError::NoSuchEffect)?;
            body(e)
        })
    }

    /// Adds an effect at its defaults after the strip's other effects.
    pub fn add_mix_effect(&mut self, kind: &str, strip: MixStrip) -> EditResult<AudioEffect> {
        let kind = audio_effect_kind(kind).ok_or(EditError::OutOfRange)?;
        let effect = AudioEffect::new(kind);
        let copy = effect.clone();
        self.change_mix_effects(strip, |list| { list.push(copy); Ok(()) })?;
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
            let at = index.clamp(0, list.len() as i64) as usize;
            list.insert(at, e);
            Ok(())
        })
    }

    /// Off: bypassed (kept, with its settings, but not heard).
    pub fn set_mix_effect_enabled(&mut self, effect_id: Id, strip: MixStrip, on: bool) -> EditResult<()> {
        self.change_mix_effect(effect_id, strip, |e| { e.enabled = on; Ok(()) })
    }

    fn mix_keyframe_tolerance(&self) -> Time { Clip::keyframe_tolerance(self.frame(), 1.0) }

    /// A timeline time for a strip keyframe: on a frame, not before the start.
    fn mix_keyframe_time(&self, time: Time) -> EditResult<Time> {
        let t = self.settings.frame_rate.snap(time);
        if t < Time::ZERO { return Err(EditError::OutOfRange); }
        Ok(t)
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets the keyframe at `time`,
    /// which must then be given. Kept inside the range.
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
                let t = t.ok_or(EditError::OutOfRange)?;
                a.keyframes.set_key(t, v, None, tolerance);
            }
            effect.parameters.insert(key.to_string(), a);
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
                a.keyframes = vec![];
            }
            effect.parameters.insert(key.to_string(), a);
            Ok(())
        })
    }

    /// Changes how a strip effect's setting goes on from its keyframe at `time` (if there is one there).
    pub fn set_mix_effect_keyframe_easing(&mut self, easing: Easing, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> EditResult<()> {
        let tolerance = self.mix_keyframe_tolerance();
        let t = self.settings.frame_rate.snap(time);
        self.change_mix_effect(effect_id, strip, |effect| {
            let a = effect.parameters.get_mut(key).ok_or(EditError::OutOfRange)?;
            a.keyframes.set_key_easing(easing, t, tolerance);
            Ok(())
        })
    }

    /// Removes a strip effect's keyframe at `time`, if there is one. The last one going turns animation off at
    /// its value.
    pub fn remove_mix_effect_keyframe(&mut self, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> EditResult<()> {
        let tolerance = self.mix_keyframe_tolerance();
        let t = self.settings.frame_rate.snap(time);
        self.change_mix_effect(effect_id, strip, |effect| {
            let a = effect.parameters.get_mut(key).ok_or(EditError::OutOfRange)?;
            let last = (a.keyframes.len() == 1).then(|| a.keyframes[0].value);
            a.keyframes.remove_key(t, tolerance);
            if a.keyframes.is_empty() { if let Some(v) = last { a.value = v; } }
            Ok(())
        })
    }

    /// Whether a strip effect's setting has a keyframe at a timeline time (within half a frame).
    pub fn has_mix_keyframe(&self, key: &str, effect_id: Id, strip: MixStrip, time: Time) -> bool {
        let effects = self.mix_effects(strip);
        let Some(a) = effects.iter().find(|e| e.id == effect_id).and_then(|e| e.parameters.get(key)) else { return false };
        let (t, tolerance) = (self.settings.frame_rate.snap(time), self.mix_keyframe_tolerance());
        a.keyframes.iter().any(|k| (k.time - t).0.abs() < tolerance.0)
    }

    /// A learned noise profile (kept as saved) on a strip's noise reduction or "Enhance voice"; None: back to
    /// following the noise as it plays.
    pub fn set_mix_noise_profile(&mut self, profile: Option<Value>, effect_id: Id, strip: MixStrip) -> EditResult<()> {
        self.change_mix_effect(effect_id, strip, |e| {
            if !matches!(e.kind.as_str(), "denoise" | "enhanceVoice") { return Err(EditError::OutOfRange); }
            match profile {
                Some(v) => { e.extra.insert("noiseProfile".into(), v); }
                None => { e.extra.remove("noiseProfile"); }
            }
            Ok(())
        })
    }

    /// Which microphone a strip's "Enhance voice" is tuned for.
    pub fn set_mix_voice_mic(&mut self, mic: &str, effect_id: Id, strip: MixStrip) -> EditResult<()> {
        if !VOICE_MICS.contains(&mic) { return Err(EditError::OutOfRange); }
        self.change_mix_effect(effect_id, strip, |e| {
            if e.kind != "enhanceVoice" { return Err(EditError::OutOfRange); }
            e.extra.insert("voiceMic".into(), Value::from(mic));
            Ok(())
        })
    }

    /// For `flattened_for_playback`: each compound clip's content track goes where the track the compound clip
    /// is on goes, with its effects and sends, and is metered as that track. `pairs` (child, host) in the order
    /// they were made (outer before inner).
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

    /// For `problems`.
    pub(crate) fn mix_routing_problems(&self) -> Vec<String> {
        let Some(routing) = &self.mix_store else { return vec![] };
        if self.focused_sequence.is_some() { return vec![]; }
        let mut out = vec![];
        let (mut ids, mut effect_ids) = (HashSet::new(), HashSet::new());
        let submix_ids: HashSet<Id> = routing.submixes.iter().map(|s| s.id).collect();
        let in_range = |v: f64, low: f64, high: f64| v.is_finite() && v >= low && v <= high;
        let mut check = |effects: &[AudioEffect], place: &str, out: &mut Vec<String>| {
            for effect in effects {
                if !effect_ids.insert(effect.id) { out.push("mix effect id used twice".into()); }
                let Some(kind) = effect.info() else { continue };
                let keys: HashSet<&str> = effect.parameters.keys().map(String::as_str).collect();
                if keys != kind.params.iter().map(|p| p.key).collect::<HashSet<_>>() {
                    out.push(format!("mix effect {} with the wrong settings on {place}", effect.kind));
                }
                if (effect.kind == "enhanceVoice") != effect.extra.contains_key("voiceMic") {
                    out.push(format!("mix effect {} with the wrong microphone on {place}", effect.kind));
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
            if let Some(o) = s.output { if !submix_ids.contains(&o) { out.push(format!("{} goes to a submix that isn't there", s.name)); } }
            if self.submix_chain(s.output).iter().any(|c| c.id == s.id) || s.output == Some(s.id) {
                out.push(format!("{} goes round in a loop", s.name));
            }
            check(&s.effects, &s.name, &mut out);
        }
        let mut track_ids = HashSet::new();
        for t in &routing.tracks {
            if !track_ids.insert(t.track_id) { out.push("track mix entry used twice".into()); }
            if t.is_default() { out.push("empty track mix entry".into()); }
            if let Some(o) = t.output { if !submix_ids.contains(&o) { out.push("a track goes to a submix that isn't there".into()); } }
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

    #[test]
    fn a_track_through_a_submix_takes_its_fader_and_a_loop_is_refused() {
        let mut p = Project::new("Mix");
        let track = p.tracks[1].id;
        let a = p.add_submix(None);
        let b = p.add_submix(Some("  Music "));
        assert_eq!((a.name.as_str(), b.name.as_str()), ("Submix 1", "Music"));
        p.set_track_output(track, Some(a.id)).unwrap();
        p.set_submix_volume(a.id, 0.5).unwrap();
        p.set_submix_output(a.id, Some(b.id)).unwrap();
        assert_eq!(p.set_submix_output(b.id, Some(a.id)), Err(EditError::OutOfRange));
        assert_eq!(p.mix_gain(&p.tracks[1].clone()), 0.5);
        // Taking `a` out sends the track where `a` went.
        p.remove_submix(a.id).unwrap();
        assert_eq!(p.track_mix(track).output, Some(b.id));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_soloed_submix_silences_the_tracks_outside_it_but_not_their_sends() {
        let mut p = Project::new("Mix");
        let (video, audio) = (p.tracks[0].id, p.tracks[1].id);
        let bus = p.add_submix(None);
        p.add_send(video, bus.id, 0.5, true).unwrap();
        p.set_submix_solo(bus.id, true, false).unwrap();
        assert!(!p.is_audible(&p.tracks[1].clone()));
        let paths = p.mix_paths(&p.tracks[0].clone());
        assert_eq!(paths.len(), 1, "only the send is heard");
        assert_eq!(paths[0].gain(), 0.5);
        p.set_track_solo(audio, true, true).unwrap();
        assert!(!p.submix(bus.id).unwrap().solo, "an exclusive solo turns the submix's off");
    }

    #[test]
    fn nothing_set_stores_nothing_and_strip_keyframes_keep_their_value() {
        let mut p = Project::new("Mix");
        let e = p.add_mix_effect("limiter", MixStrip::Master).unwrap();
        p.set_mix_effect_keyframing(true, "ceiling", e.id, MixStrip::Master, Time::ZERO).unwrap();
        p.set_mix_effect_parameter("ceiling", e.id, MixStrip::Master, -6.0, Some(Time::ZERO)).unwrap();
        p.remove_mix_effect_keyframe("ceiling", e.id, MixStrip::Master, Time::ZERO).unwrap();
        assert_eq!(p.mix_effects(MixStrip::Master)[0].parameters["ceiling"], Animatable::constant(-6.0));
        p.remove_mix_effect(e.id, MixStrip::Master).unwrap();
        assert!(p.mix_store.is_none());
        assert!(serde_json::to_value(&p).unwrap().get("mix").is_none());
    }
}
