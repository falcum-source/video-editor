//! Sound effects, as in Core/Sources/EditorCore/AudioEffects.swift: each kind's settings and one effect in the
//! shape Swift writes it (`{"id", "kind", "enabled", "parameters", "noiseProfile"?, "mood"?, "voiceMic"?}`). The
//! mixer's strips keep these (mix.rs); clips still keep theirs as JSON (`Clip::audio_effects`).

use crate::effects::EffectParam;
use crate::keyframes::Animatable;
use crate::model::Id;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

const fn p(key: &'static str, title: &'static str, min: f64, max: f64, default: f64, unit: &'static str) -> EffectParam {
    EffectParam { key, title, min, max, default, unit }
}

/// How strong "Enhance voice" starts (`VoiceEnhancer.defaultStrength`).
pub const VOICE_DEFAULT_STRENGTH: f64 = 0.7;

/// A kind of sound effect (`AudioEffectKind`): its name in the project file, its name to show, its settings.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AudioEffectKind {
    pub raw: &'static str,
    pub title: &'static str,
    pub params: &'static [EffectParam],
}

impl AudioEffectKind {
    pub fn param(&self, key: &str) -> Option<&'static EffectParam> { self.params.iter().find(|p| p.key == key) }
    /// The noise reduction and "Enhance voice" can learn a noise profile.
    pub fn learns_noise(&self) -> bool { matches!(self.raw, "denoise" | "enhanceVoice") }
}

/// Every kind, in Swift's order. (0.7071 is Swift's own number for a flat filter, kept as it is.)
#[allow(clippy::approx_constant)]
pub static AUDIO_EFFECTS: &[AudioEffectKind] = &[
    AudioEffectKind { raw: "equalizer", title: "Equalizer", params: &[
        p("low", "Low", -24.0, 24.0, 0.0, "dB"), p("mid", "Mid", -24.0, 24.0, 0.0, "dB"),
        p("midFrequency", "Mid frequency", 200.0, 5000.0, 1000.0, "Hz"), p("high", "High", -24.0, 24.0, 0.0, "dB")] },
    AudioEffectKind { raw: "highPass", title: "High pass", params: &[
        p("frequency", "Frequency", 20.0, 2000.0, 80.0, "Hz"), p("resonance", "Resonance", 0.5, 10.0, 0.7071, "")] },
    AudioEffectKind { raw: "lowPass", title: "Low pass", params: &[
        p("frequency", "Cutoff", 50.0, 20000.0, 8000.0, "Hz"), p("resonance", "Resonance", 0.5, 10.0, 0.7071, "")] },
    AudioEffectKind { raw: "compressor", title: "Compressor", params: &[
        p("threshold", "Threshold", -60.0, 0.0, -18.0, "dB"), p("ratio", "Ratio", 1.0, 20.0, 4.0, ""),
        p("attack", "Attack", 0.1, 200.0, 10.0, "ms"), p("release", "Release", 10.0, 2000.0, 150.0, "ms"),
        p("makeup", "Makeup gain", 0.0, 24.0, 0.0, "dB")] },
    AudioEffectKind { raw: "noiseGate", title: "Noise gate", params: &[p("threshold", "Threshold", -90.0, 0.0, -50.0, "dB")] },
    AudioEffectKind { raw: "reverb", title: "Reverb", params: &[
        p("mix", "Mix", 0.0, 1.0, 0.3, ""), p("size", "Room size", 0.0, 1.0, 0.5, "")] },
    AudioEffectKind { raw: "delay", title: "Echo", params: &[
        p("time", "Time", 1.0, 2000.0, 250.0, "ms"), p("feedback", "Feedback", 0.0, 0.95, 0.35, ""),
        p("mix", "Mix", 0.0, 1.0, 0.3, "")] },
    AudioEffectKind { raw: "pitch", title: "Pitch", params: &[p("semitones", "Pitch", -12.0, 12.0, 0.0, "st")] },
    AudioEffectKind { raw: "voiceEnhance", title: "Voice enhance", params: &[p("amount", "Amount", 0.0, 1.0, 0.5, "")] },
    AudioEffectKind { raw: "denoise", title: "Noise reduction", params: &[p("amount", "Amount", 0.0, 1.0, 0.6, "")] },
    AudioEffectKind { raw: "deEss", title: "De-esser", params: &[
        p("frequency", "Frequency", 2000.0, 12000.0, 6000.0, "Hz"), p("threshold", "Threshold", -60.0, 0.0, -30.0, "dB"),
        p("range", "Reduction", 0.0, 24.0, 8.0, "dB")] },
    AudioEffectKind { raw: "deHum", title: "Hum removal", params: &[
        p("frequency", "Frequency", 45.0, 65.0, 50.0, "Hz"), p("harmonics", "Harmonics", 1.0, 8.0, 4.0, ""),
        p("amount", "Amount", 0.0, 1.0, 1.0, "")] },
    AudioEffectKind { raw: "limiter", title: "Limiter", params: &[
        p("gain", "Input gain", 0.0, 24.0, 0.0, "dB"), p("ceiling", "Ceiling", -24.0, 0.0, -1.0, "dB"),
        p("release", "Release", 10.0, 1000.0, 100.0, "ms")] },
    AudioEffectKind { raw: "mood", title: "Sound mood", params: &[
        p("amount", "Amount", 0.0, 1.0, 1.0, ""), p("tone", "Tone", -1.0, 1.0, 0.0, ""),
        p("space", "Space", 0.0, 2.0, 1.0, ""), p("character", "Character", 0.0, 2.0, 1.0, "")] },
    AudioEffectKind { raw: "enhanceVoice", title: "Enhance voice", params: &[
        p("strength", "Strength", 0.0, 1.0, VOICE_DEFAULT_STRENGTH, "")] },
];

pub fn audio_effect_kind(raw: &str) -> Option<&'static AudioEffectKind> { AUDIO_EFFECTS.iter().find(|k| k.raw == raw) }

/// The sound moods (`SoundMood`), in the order to offer them.
pub const SOUND_MOODS: &[&str] = &["behindWall", "nextRoom", "underwater", "muffled", "earRinging", "phoneCall",
    "walkieTalkie", "megaphone", "carRadio", "smallSpeaker", "farAway", "helmet", "smallRoom", "bigHall", "cave",
    "stadium", "slowed", "chipmunk", "deepVoice", "robot", "alien", "monster"];

/// The microphones "Enhance voice" is tuned for (`VoiceMic`).
pub const VOICE_MICS: &[&str] = &["general", "headset", "deskMic", "laptop", "phone"];

/// An effect on a sound.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawAudioEffect")]
pub struct AudioEffect {
    pub id: Id,
    pub kind: String,
    pub enabled: bool,
    /// Every key of its kind's settings, nothing else (for a kind this version knows).
    pub parameters: BTreeMap<String, Animatable>,
    /// For the noise reduction and "Enhance voice": the learned noise, kept as saved.
    #[serde(rename = "noiseProfile", skip_serializing_if = "Option::is_none")]
    pub noise_profile: Option<Value>,
    /// For `mood` only: which mood.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mood: Option<String>,
    /// For `enhanceVoice` only: the microphone.
    #[serde(rename = "voiceMic", skip_serializing_if = "Option::is_none")]
    pub voice_mic: Option<String>,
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
    #[serde(rename = "noiseProfile", default)]
    noise_profile: Option<Value>,
    #[serde(default)]
    mood: Option<Value>,
    #[serde(rename = "voiceMic", default)]
    voice_mic: Option<Value>,
}

impl From<RawAudioEffect> for AudioEffect {
    // As Swift reads it: a setting added later opens at its default, one no longer used is dropped; a mood or a
    // microphone this version doesn't know opens as the first one.
    fn from(r: RawAudioEffect) -> AudioEffect {
        let saved: BTreeMap<String, Animatable> = r.parameters.and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default();
        let parameters = match audio_effect_kind(&r.kind) {
            Some(kind) => kind.params.iter()
                .map(|p| (p.key.to_string(), saved.get(p.key).cloned().unwrap_or(Animatable::constant(p.default))))
                .collect(),
            None => saved,
        };
        let known = |v: Option<Value>, list: &[&str]| -> String {
            v.and_then(|v| v.as_str().map(str::to_string)).filter(|s| list.contains(&s.as_str())).unwrap_or(list[0].to_string())
        };
        let mood = (r.kind == "mood").then(|| known(r.mood, SOUND_MOODS));
        let voice_mic = (r.kind == "enhanceVoice").then(|| known(r.voice_mic, VOICE_MICS));
        AudioEffect { id: r.id, kind: r.kind, enabled: r.enabled, parameters, noise_profile: r.noise_profile.filter(|v| !v.is_null()),
                      mood, voice_mic }
    }
}

impl AudioEffect {
    /// Every setting at its default (a mood is "Behind a wall", "Enhance voice" is for a general microphone).
    pub fn new(kind: &AudioEffectKind) -> AudioEffect {
        AudioEffect {
            id: Id::new(), kind: kind.raw.into(), enabled: true, noise_profile: None,
            parameters: kind.params.iter().map(|p| (p.key.to_string(), Animatable::constant(p.default))).collect(),
            mood: (kind.raw == "mood").then(|| SOUND_MOODS[0].to_string()),
            voice_mic: (kind.raw == "enhanceVoice").then(|| VOICE_MICS[0].to_string()),
        }
    }
    /// Its kind; None for one from a newer version.
    pub fn info(&self) -> Option<&'static AudioEffectKind> { audio_effect_kind(&self.kind) }
    /// A setting at a time, inside its range; its default when missing (0 for a key the kind hasn't).
    pub fn value(&self, key: &str, time: Time) -> f64 {
        let Some(p) = self.info().and_then(|k| k.param(key)) else { return 0.0 };
        match self.parameters.get(key).map(|a| a.value_at(time)) {
            Some(v) if v.is_finite() => p.clamp(v),
            _ => p.default,
        }
    }
}
