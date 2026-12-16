//! Effects on a clip's sound, as in Core/Sources/EditorCore/AudioEffects.swift: the kinds and their settings, and
//! adding, removing, reordering, switching on and off and changing (also with keyframes) a clip's audio effects.
//! Saved in the clip's `audioEffects`, in Swift's shape (`{id, kind, enabled, parameters: {key: Animatable}}`, plus
//! `mood` for a sound mood, `voiceMic` for Enhance voice and `noiseProfile` once learned). How they sound is the
//! app's (Windows/app/src/media/audio_fx).

use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, Animatable, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashSet};

/// One setting of an audio effect.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AudioParam {
    pub key: &'static str,
    pub title: &'static str,
    pub min: f64,
    pub max: f64,
    pub default: f64,
    pub unit: &'static str,
}

impl AudioParam {
    pub fn clamp(&self, v: f64) -> f64 { clamp(v, self.min, self.max) }
}

/// A kind of audio effect: its saved name, its name to show and its settings in order.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AudioEffectKind {
    pub raw: &'static str,
    pub title: &'static str,
    pub params: &'static [AudioParam],
}

impl AudioEffectKind {
    pub fn param(&self, key: &str) -> Option<&'static AudioParam> { self.params.iter().find(|p| p.key == key) }
}

const fn ap(key: &'static str, title: &'static str, min: f64, max: f64, default: f64, unit: &'static str) -> AudioParam {
    AudioParam { key, title, min, max, default, unit }
}

/// Enhance voice's strength when added (`VoiceEnhancer.defaultStrength`).
pub const VOICE_STRENGTH: f64 = 0.7;

/// Every kind, in Swift's order. (Resonance's default is Swift's 0.7071 exactly, not 1/√2, so saved values match.)
#[allow(clippy::approx_constant)]
pub const AUDIO_EFFECTS: &[AudioEffectKind] = &[
    // Low shelf at 120 Hz, a bell at `midFrequency`, high shelf at 8 kHz.
    AudioEffectKind { raw: "equalizer", title: "Equalizer", params: &[
        ap("low", "Low", -24.0, 24.0, 0.0, "dB"), ap("mid", "Mid", -24.0, 24.0, 0.0, "dB"),
        ap("midFrequency", "Mid frequency", 200.0, 5000.0, 1000.0, "Hz"), ap("high", "High", -24.0, 24.0, 0.0, "dB")] },
    // Resonance is the filter's Q: 0.7071 flat, higher rings at the cutoff.
    AudioEffectKind { raw: "highPass", title: "High pass", params: &[
        ap("frequency", "Frequency", 20.0, 2000.0, 80.0, "Hz"), ap("resonance", "Resonance", 0.5, 10.0, 0.7071, "")] },
    AudioEffectKind { raw: "lowPass", title: "Low pass", params: &[
        ap("frequency", "Cutoff", 50.0, 20000.0, 8000.0, "Hz"), ap("resonance", "Resonance", 0.5, 10.0, 0.7071, "")] },
    AudioEffectKind { raw: "compressor", title: "Compressor", params: &[
        ap("threshold", "Threshold", -60.0, 0.0, -18.0, "dB"), ap("ratio", "Ratio", 1.0, 20.0, 4.0, ""),
        ap("attack", "Attack", 0.1, 200.0, 10.0, "ms"), ap("release", "Release", 10.0, 2000.0, 150.0, "ms"),
        ap("makeup", "Makeup gain", 0.0, 24.0, 0.0, "dB")] },
    AudioEffectKind { raw: "noiseGate", title: "Noise gate", params: &[ap("threshold", "Threshold", -90.0, 0.0, -50.0, "dB")] },
    AudioEffectKind { raw: "reverb", title: "Reverb", params: &[
        ap("mix", "Mix", 0.0, 1.0, 0.3, ""), ap("size", "Room size", 0.0, 1.0, 0.5, "")] },
    AudioEffectKind { raw: "delay", title: "Echo", params: &[
        ap("time", "Time", 1.0, 2000.0, 250.0, "ms"), ap("feedback", "Feedback", 0.0, 0.95, 0.35, ""),
        ap("mix", "Mix", 0.0, 1.0, 0.3, "")] },
    AudioEffectKind { raw: "pitch", title: "Pitch", params: &[ap("semitones", "Pitch", -12.0, 12.0, 0.0, "st")] },
    AudioEffectKind { raw: "voiceEnhance", title: "Voice enhance", params: &[ap("amount", "Amount", 0.0, 1.0, 0.5, "")] },
    AudioEffectKind { raw: "denoise", title: "Noise reduction", params: &[ap("amount", "Amount", 0.0, 1.0, 0.6, "")] },
    AudioEffectKind { raw: "deEss", title: "De-esser", params: &[
        ap("frequency", "Frequency", 2000.0, 12000.0, 6000.0, "Hz"), ap("threshold", "Threshold", -60.0, 0.0, -30.0, "dB"),
        ap("range", "Reduction", 0.0, 24.0, 8.0, "dB")] },
    AudioEffectKind { raw: "deHum", title: "Hum removal", params: &[
        ap("frequency", "Frequency", 45.0, 65.0, 50.0, "Hz"), ap("harmonics", "Harmonics", 1.0, 8.0, 4.0, ""),
        ap("amount", "Amount", 0.0, 1.0, 1.0, "")] },
    AudioEffectKind { raw: "limiter", title: "Limiter", params: &[
        ap("gain", "Input gain", 0.0, 24.0, 0.0, "dB"), ap("ceiling", "Ceiling", -24.0, 0.0, -1.0, "dB"),
        ap("release", "Release", 10.0, 1000.0, 100.0, "ms")] },
    AudioEffectKind { raw: "mood", title: "Sound mood", params: &[
        ap("amount", "Amount", 0.0, 1.0, 1.0, ""), ap("tone", "Tone", -1.0, 1.0, 0.0, ""),
        ap("space", "Space", 0.0, 2.0, 1.0, ""), ap("character", "Character", 0.0, 2.0, 1.0, "")] },
    AudioEffectKind { raw: "enhanceVoice", title: "Enhance voice", params: &[
        ap("strength", "Strength", 0.0, 1.0, VOICE_STRENGTH, "")] },
    // Mid/side: the side (left minus right) times `width`; 0 mono, 1 as it is, 2 twice as wide.
    AudioEffectKind { raw: "stereoWidth", title: "Stereo width", params: &[ap("width", "Width", 0.0, 2.0, 1.0, "")] },
];

/// The sound moods, by the names they are saved under (SoundMoods.swift's `SoundMood`, in its order).
pub const SOUND_MOODS: [&str; 22] = [
    "behindWall", "nextRoom", "underwater", "muffled", "earRinging",
    "phoneCall", "walkieTalkie", "megaphone", "carRadio", "smallSpeaker",
    "farAway", "helmet", "smallRoom", "bigHall", "cave", "stadium",
    "slowed", "chipmunk", "deepVoice", "robot", "alien", "monster",
];

/// The microphones Enhance voice is tuned for (VoiceEnhance.swift's `VoiceMic`).
pub const VOICE_MICS: [&str; 5] = ["general", "headset", "deskMic", "laptop", "phone"];

pub fn audio_effect_kind(raw: &str) -> Option<&'static AudioEffectKind> { AUDIO_EFFECTS.iter().find(|k| k.raw == raw) }

/// An audio effect as saved. `extra` keeps `mood`, `voiceMic`, `noiseProfile` and anything a newer version adds.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawAudioEffect")]
pub struct AudioEffect {
    pub id: Id,
    pub kind: String,
    pub enabled: bool,
    pub parameters: BTreeMap<String, Animatable>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

fn on() -> bool { true }

#[derive(Deserialize)]
struct RawAudioEffect {
    id: Id,
    kind: String,
    #[serde(default = "on")]
    enabled: bool,
    #[serde(default)]
    parameters: Option<Value>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

impl From<RawAudioEffect> for AudioEffect {
    /// As Swift reads one: a setting missing opens at its default, one no longer used is dropped.
    fn from(r: RawAudioEffect) -> AudioEffect {
        let saved: BTreeMap<String, Animatable> = r.parameters.and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default();
        let parameters = match audio_effect_kind(&r.kind) {
            Some(kind) => kind.params.iter()
                .map(|p| (p.key.to_string(), saved.get(p.key).cloned().unwrap_or(Animatable::constant(p.default))))
                .collect(),
            None => saved,
        };
        AudioEffect { id: r.id, kind: r.kind, enabled: r.enabled, parameters, extra: r.extra }
    }
}

impl AudioEffect {
    /// At its defaults: a sound mood is "Behind a wall", Enhance voice is for a general microphone.
    pub fn new(kind: &AudioEffectKind) -> AudioEffect {
        let mut extra = Map::new();
        if kind.raw == "mood" { extra.insert("mood".into(), Value::from("behindWall")); }
        if kind.raw == "enhanceVoice" { extra.insert("voiceMic".into(), Value::from("general")); }
        AudioEffect {
            id: Id::new(), kind: kind.raw.into(), enabled: true,
            parameters: kind.params.iter().map(|p| (p.key.to_string(), Animatable::constant(p.default))).collect(), extra,
        }
    }

    pub fn info(&self) -> Option<&'static AudioEffectKind> { audio_effect_kind(&self.kind) }

    /// A setting at a SOURCE time, inside its range; the default when missing.
    pub fn value(&self, key: &str, source: Time) -> f64 {
        let Some(p) = self.info().and_then(|k| k.param(key)) else { return 0.0 };
        match self.parameters.get(key).map(|a| a.value_at(source)) {
            Some(v) if v.is_finite() => p.clamp(v),
            _ => p.default,
        }
    }

    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("an audio effect always encodes") }
}

impl Clip {
    /// The clip's audio effects in order; None for one this app can't read (it is kept as it is).
    pub fn audio_effect_list(&self) -> Vec<Option<AudioEffect>> {
        self.audio_effects.iter().map(|v| serde_json::from_value(v.clone()).ok()).collect()
    }
}

impl Project {
    fn located_audio_effect(&self, effect_id: Id, clip_id: Id) -> EditResult<(usize, usize, usize, AudioEffect)> {
        let (t, c) = self.unlocked(clip_id)?;
        self.tracks[t].clips[c].audio_effects.iter().enumerate()
            .find_map(|(i, v)| serde_json::from_value::<AudioEffect>(v.clone()).ok().filter(|e| e.id == effect_id).map(|e| (t, c, i, e)))
            .ok_or(EditError::NoSuchEffect)
    }

    /// Writes an effect back, only when it changed (so a change to nothing is no undo step, as in Swift).
    fn put_audio_effect(&mut self, (t, c, i): (usize, usize, usize), effect: &AudioEffect) {
        let slot = &mut self.tracks[t].clips[c].audio_effects[i];
        if serde_json::from_value::<AudioEffect>(slot.clone()).ok().as_ref() != Some(effect) { *slot = effect.to_value(); }
    }

    /// Adds an audio effect at its defaults after the clip's others. Only for a clip that plays its own sound (a
    /// picture whose sound is a linked clip: the effect goes on that sound clip).
    pub fn add_audio_effect(&mut self, kind: &str, clip_id: Id) -> EditResult<AudioEffect> {
        let kind = audio_effect_kind(kind).ok_or(EditError::OutOfRange)?;
        let (t, c) = self.unlocked(clip_id)?;
        if !self.plays_own_sound(&self.tracks[t].clips[c]) { return Err(EditError::NoSound); }
        let effect = AudioEffect::new(kind);
        self.tracks[t].clips[c].audio_effects.push(effect.to_value());
        Ok(effect)
    }

    pub fn remove_audio_effect(&mut self, effect_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, _) = self.located_audio_effect(effect_id, clip_id)?;
        self.tracks[t].clips[c].audio_effects.remove(i);
        Ok(())
    }

    /// Puts an audio effect at another place in the clip's order (kept inside the list).
    pub fn move_audio_effect(&mut self, effect_id: Id, clip_id: Id, to: i64) -> EditResult<()> {
        let (t, c, i, _) = self.located_audio_effect(effect_id, clip_id)?;
        let list = &mut self.tracks[t].clips[c].audio_effects;
        let effect = list.remove(i);
        let to = to.clamp(0, list.len() as i64) as usize;
        list.insert(to, effect);
        Ok(())
    }

    pub fn set_audio_effect_enabled(&mut self, effect_id: Id, clip_id: Id, enabled: bool) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_audio_effect(effect_id, clip_id)?;
        effect.enabled = enabled;
        self.put_audio_effect((t, c, i), &effect);
        Ok(())
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    pub fn set_audio_effect_parameter(&mut self, key: &str, effect_id: Id, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_audio_effect(effect_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let param = effect.info().and_then(|k| k.param(key)).filter(|_| value.is_finite()).ok_or(EditError::OutOfRange)?;
        let v = param.clamp(value);
        let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(param.default));
        if a.keyframes.is_empty() {
            a.value = v;
        } else {
            let time = time.ok_or(EditError::OutOfRange)?;
            let at = self.keyframe_time(&clip, time)?;
            a.keyframes.set_key(at, v, None, self.tolerance_for(&clip));
        }
        effect.parameters.insert(key.into(), a);
        self.put_audio_effect((t, c, i), &effect);
        Ok(())
    }

    /// Turns animation of a setting on (a first keyframe at `time` with its value now) or off (it keeps the value
    /// it has at `time`).
    pub fn set_audio_effect_keyframing(&mut self, on: bool, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_audio_effect(effect_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let param = effect.info().and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
        let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(param.default));
        if on == a.is_animated() { return Ok(()); }
        if on {
            let at = self.keyframe_time(&clip, time)?;
            a.keyframes = vec![crate::keyframes::Keyframe::new(at, param.clamp(a.value), crate::easing::Easing::Linear)];
        } else {
            // Turning it off works anywhere: a time outside the clip counts as its nearest end.
            let at = self.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
            a.value = effect.value(key, clip.source_time(at));
            a.keyframes.clear();
        }
        effect.parameters.insert(key.into(), a);
        self.put_audio_effect((t, c, i), &effect);
        Ok(())
    }

    /// Changes which mood a sound mood effect is (its settings stay). Only for effects of kind `mood`.
    pub fn set_sound_mood(&mut self, mood: &str, effect_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_audio_effect(effect_id, clip_id)?;
        if effect.kind != "mood" || !SOUND_MOODS.contains(&mood) { return Err(EditError::OutOfRange); }
        effect.extra.insert("mood".into(), Value::from(mood));
        self.put_audio_effect((t, c, i), &effect);
        Ok(())
    }

    /// Changes which microphone an Enhance voice effect is tuned for (its strength and keyframes stay).
    pub fn set_voice_mic(&mut self, mic: &str, effect_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_audio_effect(effect_id, clip_id)?;
        if effect.kind != "enhanceVoice" || !VOICE_MICS.contains(&mic) { return Err(EditError::OutOfRange); }
        effect.extra.insert("voiceMic".into(), Value::from(mic));
        self.put_audio_effect((t, c, i), &effect);
        Ok(())
    }

    /// What is wrong with a clip's audio effects, for `problems()` (effect ids are shared with picture effects).
    pub(crate) fn audio_effect_problems(&self, clip: &Clip, track: &Track, seen: &mut HashSet<Id>) -> Vec<String> {
        if clip.audio_effects.is_empty() { return vec![]; }
        let mut out = vec![];
        if !self.has_sound(clip) { out.push(format!("audio effects on a clip without sound on {}", track.name)); }
        for effect in clip.audio_effect_list() {
            let Some(effect) = effect else { out.push(format!("an audio effect that can't be read on {}", track.name)); continue };
            if !seen.insert(effect.id) { out.push("effect id used twice".into()); }
            let Some(kind) = effect.info() else { continue };
            if (kind.raw == "mood") != effect.extra.get("mood").is_some_and(|m| !m.is_null()) {
                out.push(format!("audio effect {} with the wrong mood on {}", kind.raw, track.name));
            }
            if (kind.raw == "enhanceVoice") != effect.extra.get("voiceMic").is_some_and(|m| !m.is_null()) {
                out.push(format!("audio effect {} with the wrong microphone on {}", kind.raw, track.name));
            }
            for p in kind.params {
                let Some(a) = effect.parameters.get(p.key) else { continue };
                if !a.value.is_finite() || a.value < p.min || a.value > p.max || !a.keyframes.is_sound(p.min, p.max) {
                    out.push(format!("audio effect setting {} out of range or keyframes out of order on {}", p.key, track.name));
                }
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project() -> (Project, Id) {
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "s".into(), kind: MediaKind::Audio, file_name: "s.m4a".into(),
            duration: Time::seconds(10.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let a = p.tracks.iter().position(|t| t.kind == TrackKind::Audio).unwrap();
        let clip = Clip::new(item.id, Time::ZERO, Time::seconds(4.0));
        let id = clip.id;
        p.tracks[a].clips.push(clip);
        (p, id)
    }

    #[test]
    fn add_change_move_and_remove() {
        let (mut p, clip) = project();
        let eq = p.add_audio_effect("equalizer", clip).unwrap();
        let rev = p.add_audio_effect("reverb", clip).unwrap();
        assert!(p.add_audio_effect("nonsense", clip).is_err());
        p.set_audio_effect_parameter("low", eq.id, clip, 99.0, None).unwrap();
        let read = p.clip(clip).unwrap().audio_effect_list()[0].clone().unwrap();
        assert_eq!(read.value("low", Time::ZERO), 24.0);
        p.move_audio_effect(rev.id, clip, -5).unwrap();
        assert_eq!(p.clip(clip).unwrap().audio_effect_list()[0].as_ref().unwrap().id, rev.id);
        p.set_audio_effect_enabled(rev.id, clip, false).unwrap();
        assert!(!p.clip(clip).unwrap().audio_effect_list()[0].as_ref().unwrap().enabled);
        p.remove_audio_effect(eq.id, clip).unwrap();
        assert_eq!(p.clip(clip).unwrap().audio_effects.len(), 1);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
    }

    #[test]
    fn moods_and_voices_get_their_extra_setting() {
        let (mut p, clip) = project();
        let mood = p.add_audio_effect("mood", clip).unwrap();
        assert_eq!(mood.extra.get("mood"), Some(&Value::from("behindWall")));
        let voice = p.add_audio_effect("enhanceVoice", clip).unwrap();
        assert_eq!(voice.extra.get("voiceMic"), Some(&Value::from("general")));
        assert_eq!(voice.parameters["strength"].value, VOICE_STRENGTH);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
    }

    #[test]
    fn keyframes_go_on_and_off() {
        let (mut p, clip) = project();
        let comp = p.add_audio_effect("compressor", clip).unwrap();
        p.set_audio_effect_keyframing(true, "threshold", comp.id, clip, Time::seconds(1.0)).unwrap();
        assert!(p.set_audio_effect_parameter("threshold", comp.id, clip, -30.0, None).is_err());
        p.set_audio_effect_parameter("threshold", comp.id, clip, -30.0, Some(Time::seconds(3.0))).unwrap();
        let e = p.clip(clip).unwrap().audio_effect_list()[0].clone().unwrap();
        assert_eq!(e.parameters["threshold"].keyframes.len(), 2);
        p.set_audio_effect_keyframing(false, "threshold", comp.id, clip, Time::seconds(3.0)).unwrap();
        let e = p.clip(clip).unwrap().audio_effect_list()[0].clone().unwrap();
        assert!(e.parameters["threshold"].keyframes.is_empty());
        assert_eq!(e.parameters["threshold"].value, -30.0);
    }

    #[test]
    fn silent_clips_and_locked_tracks_refuse() {
        let (mut p, clip) = project();
        let t = p.locate(clip).unwrap().0;
        p.tracks[t].locked = true;
        assert_eq!(p.add_audio_effect("reverb", clip).unwrap_err(), EditError::TrackLocked);
        let mut q = Project::new("t");
        let pic = MediaItem { id: Id::new(), name: "p".into(), kind: MediaKind::Image, file_name: "p.png".into(),
            duration: Time::ZERO, width: 10, height: 10, frame_rate: None, has_audio: false, extra: Default::default() };
        q.media.push(pic.clone());
        let v = q.tracks.iter().position(|t| t.kind == TrackKind::Video).unwrap();
        let c = Clip::new(pic.id, Time::ZERO, Time::seconds(2.0));
        let cid = c.id;
        q.tracks[v].clips.push(c);
        assert_eq!(q.add_audio_effect("reverb", cid).unwrap_err(), EditError::NoSound);
    }
}
