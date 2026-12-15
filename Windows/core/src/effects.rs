//! Picture effects, as in Core/Sources/EditorCore/Effects.swift and GamingEffects.swift: each kind's settings, a
//! clip's effect stack and its edits (add, remove, move, turn on and off, set a setting or its keyframes), the
//! ready-made presets (EffectPresets.swift) and putting a preset on a clip. A clip keeps its effects as the JSON
//! Swift writes (`Clip::effects`); `Effect` is one of them, read and written in that very shape:
//! `{"id", "kind", "enabled", "parameters": {key: {"value", "keyframes": [{"time", "value", "easing"}]}}}`.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, Animatable, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashSet};

/// One setting of an effect: its key, the values it takes, its default (what the picture renderer reads).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EffectParameter { pub key: &'static str, pub min: f64, pub max: f64, pub default: f64 }

impl EffectParameter {
    pub fn clamp(&self, v: f64) -> f64 { clamp(v, self.min, self.max) }
}

/// One setting of an effect with its name to show (`EffectParameter` in Swift).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EffectParam {
    pub key: &'static str,
    pub title: &'static str,
    pub min: f64,
    pub max: f64,
    pub default: f64,
    /// "px" (pixels at a 1080-high frame), "°", or "" for a plain number.
    pub unit: &'static str,
}

impl EffectParam {
    pub fn clamp(&self, v: f64) -> f64 { clamp(v, self.min, self.max) }
}

/// A kind of effect (`EffectKind`): its name in the project file, its name to show, its settings.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EffectKind {
    pub raw: &'static str,
    pub title: &'static str,
    pub params: &'static [EffectParam],
}

impl EffectKind {
    pub fn param(&self, key: &str) -> Option<&'static EffectParam> { self.params.iter().find(|p| p.key == key) }
    /// The names of a setting's whole-number choices (a mirror's direction…), None for a plain number.
    pub fn options(&self, key: &str) -> Option<&'static [&'static str]> {
        match (self.raw, key) {
            ("mirror", "mode") => Some(&["Left to right", "Right to left", "Top to bottom", "Bottom to top", "Four ways"]),
            ("removeBackground", "subject") => Some(&["People", "Any subject"]),
            ("removeBackground", "background") => Some(&["See-through", "Blur", "Colour"]),
            _ => None,
        }
    }
}

// Both tables come from one list, so the names and the numbers can't drift apart.
macro_rules! effect_tables {
    ($( $raw:literal $title:literal [ $( ($key:literal, $ptitle:literal, $min:expr, $max:expr, $def:expr, $unit:literal) ),* $(,)? ] )*) => {
        /// Every effect kind that can be added, in the order to offer them (`EffectKind.allCases`).
        pub const EFFECTS: &[EffectKind] = &[ $( EffectKind { raw: $raw, title: $title, params: &[
            $( EffectParam { key: $key, title: $ptitle, min: $min, max: $max, default: $def, unit: $unit } ),*
        ] } ),* ];
        /// The same, as the picture renderer reads it: each kind's name and settings.
        pub const EFFECT_KINDS: &[(&str, &[EffectParameter])] = &[ $( ($raw, &[
            $( EffectParameter { key: $key, min: $min, max: $max, default: $def } ),*
        ]) ),* ];
    };
}

effect_tables! {
    // Quality: 1 the clip's own movement only, 2 also movement in the picture at 1/4 size, 3 at 1/2 size.
    "motionBlur" "Motion blur" [("shutterAngle", "Shutter angle", 0.0, 720.0, 180.0, "°"), ("quality", "Quality", 1.0, 3.0, 2.0, "")]
    "gaussianBlur" "Blur" [("radius", "Radius", 0.0, 100.0, 10.0, "px")]
    "directionalBlur" "Directional blur" [("radius", "Radius", 0.0, 200.0, 20.0, "px"), ("angle", "Angle", 0.0, 360.0, 0.0, "°")]
    "sharpen" "Sharpen" [("amount", "Amount", 0.0, 2.0, 0.4, "")]
    "vignette" "Vignette" [("intensity", "Intensity", 0.0, 2.0, 0.8, ""), ("radius", "Radius", 0.0, 2.0, 1.0, "")]
    "glow" "Glow" [("intensity", "Intensity", 0.0, 2.0, 0.6, ""), ("radius", "Radius", 0.0, 100.0, 20.0, "px")]
    // Hue 120 is green, 240 blue.
    "chromaKey" "Chroma key" [("hue", "Key colour", 0.0, 360.0, 120.0, "°"), ("tolerance", "Tolerance", 0.0, 1.0, 0.25, ""),
                              ("softness", "Softness", 0.0, 1.0, 0.1, ""), ("spill", "Spill", 0.0, 1.0, 0.5, "")]
    "filmGrain" "Film grain" [("amount", "Amount", 0.0, 1.0, 0.3, ""), ("size", "Size", 0.5, 4.0, 1.0, "")]
    "pixelate" "Pixelate" [("size", "Size", 1.0, 200.0, 20.0, "px")]
    "cameraShake" "Camera shake" [("amount", "Amount", 0.0, 200.0, 24.0, "px"), ("frequency", "Speed", 0.5, 30.0, 12.0, ""),
                                  ("rotation", "Rotation", 0.0, 15.0, 1.5, "°"), ("seed", "Seed", 0.0, 999.0, 1.0, "")]
    "rgbSplit" "RGB split" [("amount", "Amount", 0.0, 100.0, 8.0, "px"), ("angle", "Angle", 0.0, 360.0, 0.0, "°")]
    "glitch" "Glitch" [("intensity", "Intensity", 0.0, 1.0, 0.5, ""), ("blockSize", "Block size", 4.0, 200.0, 48.0, "px"),
                       ("blockShift", "Block displacement", 0.0, 200.0, 40.0, "px"), ("sliceShift", "Slice offset", 0.0, 400.0, 60.0, "px"),
                       ("colorJitter", "Colour jitter", 0.0, 60.0, 10.0, "px"), ("rate", "Speed", 1.0, 30.0, 12.0, ""),
                       ("seed", "Seed", 0.0, 999.0, 1.0, "")]
    "zoomPunch" "Zoom punch" [("amount", "Amount", 0.0, 1.0, 0.2, ""), ("rate", "Pulses per second", 0.0, 8.0, 2.0, ""),
                              ("decay", "Decay", 1.0, 30.0, 8.0, ""), ("blur", "Speed blur", 0.0, 1.0, 0.5, "")]
    "flash" "Flash" [("amount", "Amount", 0.0, 2.0, 1.0, ""), ("rate", "Flashes per second", 0.0, 8.0, 1.0, ""),
                     ("decay", "Decay", 1.0, 40.0, 12.0, ""), ("bloom", "Bloom", 0.0, 1.0, 0.5, "")]
    "vhs" "VHS" [("amount", "Amount", 0.0, 1.0, 0.6, ""), ("scanlines", "Scanlines", 0.0, 1.0, 0.5, ""),
                 ("lines", "Lines", 60.0, 1080.0, 270.0, ""), ("bleed", "Colour bleed", 0.0, 20.0, 4.0, "px"),
                 ("noise", "Noise", 0.0, 1.0, 0.3, "")]
    "radialBlur" "Radial blur" [("amount", "Amount", 0.0, 200.0, 30.0, "px"), ("centerX", "Centre X", -0.5, 0.5, 0.0, ""),
                                ("centerY", "Centre Y", -0.5, 0.5, 0.0, "")]
    "mirror" "Mirror" [("mode", "Mode", 0.0, 4.0, 0.0, "")]
    "kaleidoscope" "Kaleidoscope" [("segments", "Segments", 2.0, 16.0, 6.0, ""), ("angle", "Angle", 0.0, 360.0, 0.0, "°")]
    "outlineGlow" "Outline glow" [("width", "Width", 0.0, 40.0, 6.0, "px"), ("glow", "Glow", 0.0, 100.0, 24.0, "px"),
                                  ("intensity", "Intensity", 0.0, 2.0, 1.0, ""), ("hue", "Colour", 0.0, 360.0, 190.0, "°"),
                                  ("saturation", "Saturation", 0.0, 1.0, 0.9, ""), ("brightness", "Brightness", 0.0, 1.0, 1.0, "")]
    "lensDistortion" "Lens distortion" [("amount", "Amount", -1.0, 1.0, 0.35, ""), ("zoom", "Zoom", 0.5, 2.0, 1.1, "")]
    "posterize" "Posterize" [("levels", "Levels", 2.0, 32.0, 6.0, "")]
    "invert" "Invert" [("amount", "Amount", 0.0, 1.0, 1.0, "")]
    "letterbox" "Letterbox" [("ratio", "Shape", 1.0, 4.0, 2.39, ""), ("opacity", "Opacity", 0.0, 1.0, 1.0, "")]
    "removeBackground" "Remove background" [
        ("subject", "Subject", 0.0, 1.0, 0.0, ""), ("feather", "Edge feather", 0.0, 50.0, 3.0, "px"),
        ("background", "Background", 0.0, 2.0, 0.0, ""), ("blur", "Background blur", 0.0, 100.0, 30.0, "px"),
        ("hue", "Background colour", 0.0, 360.0, 120.0, "°"), ("saturation", "Background saturation", 0.0, 1.0, 1.0, ""),
        ("brightness", "Background brightness", 0.0, 1.0, 0.8, "")]
}

/// A kind by its name in the project file; None for one this version doesn't know.
pub fn effect_kind(raw: &str) -> Option<&'static EffectKind> { EFFECTS.iter().find(|k| k.raw == raw) }

/// A kind's settings; None for a kind this version doesn't know.
pub fn effect_parameters(kind: &str) -> Option<&'static [EffectParameter]> {
    EFFECT_KINDS.iter().find(|(k, _)| *k == kind).map(|(_, ps)| *ps)
}

/// An effect on a clip's picture. A clip's effects are applied in order, before its transform.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawEffect")]
pub struct Effect {
    pub id: Id,
    /// Its kind's name; one this version doesn't know is kept as saved (with its settings) and changes nothing.
    pub kind: String,
    pub enabled: bool,
    /// Every setting of its kind, nothing else (for a kind this version knows).
    pub parameters: BTreeMap<String, Animatable>,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

fn on() -> bool { true }

#[derive(Deserialize)]
struct RawEffect {
    id: Id,
    kind: String,
    #[serde(default = "on")]
    enabled: bool,
    #[serde(default)]
    parameters: Option<Value>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

impl From<RawEffect> for Effect {
    // As Swift reads it: a setting added to a kind later opens at its default, one no longer used is dropped; a
    // kind from a newer version keeps the settings that can be read (none when one of them can't).
    fn from(r: RawEffect) -> Effect {
        let saved: BTreeMap<String, Animatable> = r.parameters.and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default();
        let parameters = match effect_kind(&r.kind) {
            Some(kind) => kind.params.iter()
                .map(|p| (p.key.to_string(), saved.get(p.key).cloned().unwrap_or(Animatable::constant(p.default))))
                .collect(),
            None => saved,
        };
        Effect { id: r.id, kind: r.kind, enabled: r.enabled, parameters, extra: r.extra }
    }
}

/// A new effect of kind `kind` at its default settings, as stored on a clip (None for an unknown kind).
pub fn new_effect(kind: &str) -> Option<Value> { effect_kind(kind).map(|k| Effect::new(k).to_value()) }

impl Effect {
    /// A new effect of a kind with every setting at its default.
    pub fn new(kind: &EffectKind) -> Effect {
        Effect { id: Id::new(), kind: kind.raw.into(), enabled: true, extra: Map::new(),
                 parameters: kind.params.iter().map(|p| (p.key.to_string(), Animatable::constant(p.default))).collect() }
    }
    /// Its kind; None for one from a newer version.
    pub fn info(&self) -> Option<&'static EffectKind> { effect_kind(&self.kind) }
    /// A setting at a SOURCE time, inside its range; its default when missing (0 for a key the kind hasn't).
    pub fn value(&self, key: &str, source: Time) -> f64 {
        let Some(p) = self.info().and_then(|k| k.param(key)) else { return 0.0 };
        match self.parameters.get(key).map(|a| a.value_at(source)) {
            Some(v) if v.is_finite() => p.clamp(v),
            _ => p.default,
        }
    }
    pub fn keys(&self, key: &str) -> &[crate::keyframes::Keyframe] { self.parameters.get(key).map_or(&[], |a| &a.keyframes) }
    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("an effect always encodes") }
}

impl Clip {
    /// The clip's effects in order; None for one this app can't read (it is kept as it is).
    pub fn effect_list(&self) -> Vec<Option<Effect>> {
        self.effects.iter().map(|v| serde_json::from_value::<Effect>(v.clone()).ok()).collect()
    }
}

impl Project {
    /// Where an effect is: track, clip and its place in the clip's effects, with the effect as read. Locked tracks
    /// are refused.
    fn located_effect(&self, effect_id: Id, clip_id: Id) -> EditResult<(usize, usize, usize, Effect)> {
        let (t, c) = self.unlocked(clip_id)?;
        self.tracks[t].clips[c].effects.iter().enumerate()
            .find_map(|(i, v)| serde_json::from_value::<Effect>(v.clone()).ok().filter(|e| e.id == effect_id).map(|e| (t, c, i, e)))
            .ok_or(EditError::NoSuchEffect)
    }

    /// Writes an effect back, only when it changed (so a change to nothing is no undo step, as in Swift).
    fn put_effect(&mut self, (t, c, i): (usize, usize, usize), effect: &Effect) {
        let slot = &mut self.tracks[t].clips[c].effects[i];
        if serde_json::from_value::<Effect>(slot.clone()).ok().as_ref() != Some(effect) { *slot = effect.to_value(); }
    }

    /// Adds an effect at its defaults after the clip's other effects. Only for clips that show a picture.
    pub fn add_effect(&mut self, kind: &str, clip_id: Id) -> EditResult<Effect> {
        let (t, c) = self.unlocked(clip_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let kind = effect_kind(kind).ok_or(EditError::OutOfRange)?;
        let effect = Effect::new(kind);
        self.tracks[t].clips[c].effects.push(effect.to_value());
        Ok(effect)
    }

    pub fn remove_effect(&mut self, effect_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, _) = self.located_effect(effect_id, clip_id)?;
        self.tracks[t].clips[c].effects.remove(i);
        Ok(())
    }

    /// Puts an effect at another place in the clip's order (kept inside the list).
    pub fn move_effect(&mut self, effect_id: Id, clip_id: Id, to: i64) -> EditResult<()> {
        let (t, c, i, _) = self.located_effect(effect_id, clip_id)?;
        let list = &mut self.tracks[t].clips[c].effects;
        let effect = list.remove(i);
        let to = to.clamp(0, list.len() as i64) as usize;
        list.insert(to, effect);
        Ok(())
    }

    pub fn set_effect_enabled(&mut self, effect_id: Id, clip_id: Id, enabled: bool) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_effect(effect_id, clip_id)?;
        effect.enabled = enabled;
        self.put_effect((t, c, i), &effect);
        Ok(())
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    pub fn set_effect_parameter(&mut self, key: &str, effect_id: Id, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_effect(effect_id, clip_id)?;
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
        self.put_effect((t, c, i), &effect);
        Ok(())
    }

    /// Turns animation of an effect setting on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    pub fn set_effect_keyframing(&mut self, on: bool, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_effect(effect_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let param = effect.info().and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
        let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(param.default));
        if on == a.is_animated() { return Ok(()); }
        if on {
            let at = self.keyframe_time(&clip, time)?;
            a.keyframes = vec![crate::keyframes::Keyframe::new(at, param.clamp(a.value), Easing::Linear)];
        } else {
            // Turning it off works anywhere: a time outside the clip counts as its nearest end.
            let at = self.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
            a.value = effect.value(key, clip.source_time(at));
            a.keyframes.clear();
        }
        effect.parameters.insert(key.into(), a);
        self.put_effect((t, c, i), &effect);
        Ok(())
    }

    /// Changes how an effect setting goes on from its keyframe at a timeline time (if there is one there).
    pub fn set_effect_keyframe_easing(&mut self, easing: Easing, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_effect(effect_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let tolerance = self.tolerance_for(&clip);
        let at = clip.source_time(self.settings.frame_rate.snap(time));
        let Some(a) = effect.parameters.get_mut(key) else { return Err(EditError::OutOfRange) };
        if !a.keyframes.set_key_easing(easing, at, tolerance) { return Ok(()); }
        self.put_effect((t, c, i), &effect);
        Ok(())
    }

    /// Removes an effect setting's keyframe at a timeline time, if there is one. The last one going turns
    /// animation off at its value.
    pub fn remove_effect_keyframe(&mut self, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = self.located_effect(effect_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let tolerance = self.tolerance_for(&clip);
        let at = clip.source_time(self.settings.frame_rate.snap(time));
        let Some(a) = effect.parameters.get_mut(key) else { return Err(EditError::OutOfRange) };
        let last = if a.keyframes.len() == 1 { Some(a.keyframes[0].value) } else { None };
        a.keyframes.remove_key(at, tolerance);
        if let (true, Some(last)) = (a.keyframes.is_empty(), last) { a.value = last; }
        self.put_effect((t, c, i), &effect);
        Ok(())
    }

    /// What is wrong with a clip's effects, for `problems()`.
    pub(crate) fn effect_problems(clip: &Clip, track: &Track, seen: &mut HashSet<Id>) -> Vec<String> {
        let mut out = vec![];
        if track.kind == TrackKind::Audio && !clip.effects.is_empty() { out.push(format!("effects on a sound clip on {}", track.name)); }
        for effect in clip.effect_list() {
            let Some(effect) = effect else { out.push(format!("an effect that can't be read on {}", track.name)); continue };
            if !seen.insert(effect.id) { out.push("effect id used twice".into()); }
            // Kept as a newer version saved it; its settings are that version's business.
            let Some(kind) = effect.info() else { continue };
            let keys: HashSet<&str> = effect.parameters.keys().map(|k| k.as_str()).collect();
            if keys != kind.params.iter().map(|p| p.key).collect::<HashSet<_>>() {
                out.push(format!("effect {} with the wrong settings on {}", effect.kind, track.name));
            }
            for p in kind.params {
                let Some(a) = effect.parameters.get(p.key) else { continue };
                if !a.value.is_finite() || a.value < p.min || a.value > p.max || !a.keyframes.is_sound(p.min, p.max) {
                    out.push(format!("effect setting {} out of range or keyframes out of order on {}", p.key, track.name));
                }
            }
        }
        out
    }
}

/// A keyframe of a preset setting, `offset` after the moment the preset is put at.
#[derive(Clone, Debug, PartialEq)]
pub struct PresetKey { pub offset: Time, pub value: f64, pub easing: Easing }

/// One effect of a preset: settings not named keep their defaults.
#[derive(Clone, Debug, PartialEq)]
pub struct PresetItem { pub kind: &'static str, pub values: Vec<(&'static str, f64)>, pub keyframes: Vec<(&'static str, Vec<PresetKey>)> }

/// A ready-made set of effects with their settings, some of them animated from where the preset is put.
#[derive(Clone, Debug, PartialEq)]
pub struct EffectPreset { pub id: &'static str, pub name: &'static str, pub items: Vec<PresetItem> }

impl EffectPreset {
    /// Whether any setting is animated (then where the preset is put matters: the playhead).
    pub fn is_timed(&self) -> bool { self.items.iter().any(|i| !i.keyframes.is_empty()) }

    /// The presets that come with the app, in the order to offer them.
    pub fn built_in() -> Vec<EffectPreset> {
        fn k(seconds: f64, value: f64, easing: Easing) -> PresetKey { PresetKey { offset: Time::seconds(seconds), value, easing } }
        fn item(kind: &'static str, values: &[(&'static str, f64)], keyframes: Vec<(&'static str, Vec<PresetKey>)>) -> PresetItem {
            PresetItem { kind, values: values.to_vec(), keyframes }
        }
        use Easing::{EaseIn, EaseOut, Linear};
        let preset = |id, name, items| EffectPreset { id, name, items };
        vec![
            preset("hitShake", "Hit shake", vec![
                item("cameraShake", &[("frequency", 18.0), ("rotation", 3.0)],
                     vec![("amount", vec![k(0.0, 60.0, EaseOut), k(0.35, 0.0, Linear)])]),
            ]),
            preset("glitchHit", "Glitch hit", vec![
                item("glitch", &[("rate", 20.0)], vec![("intensity", vec![k(0.0, 1.0, EaseIn), k(0.3, 0.0, Linear)])]),
                item("rgbSplit", &[], vec![("amount", vec![k(0.0, 24.0, EaseOut), k(0.3, 0.0, Linear)])]),
            ]),
            preset("velocityPunch", "Velocity punch", vec![
                item("zoomPunch", &[("rate", 0.0), ("blur", 0.8)], vec![("amount", vec![k(0.0, 0.35, EaseOut), k(0.4, 0.0, Linear)])]),
                item("flash", &[("rate", 0.0), ("bloom", 0.6)], vec![("amount", vec![k(0.0, 0.8, EaseOut), k(0.2, 0.0, Linear)])]),
            ]),
            preset("flashHit", "Flash hit", vec![
                item("flash", &[("rate", 0.0), ("bloom", 0.8)], vec![("amount", vec![k(0.0, 1.5, EaseOut), k(0.25, 0.0, Linear)])]),
            ]),
            preset("beatPulse", "Beat pulse", vec![
                item("zoomPunch", &[("amount", 0.08), ("rate", 2.0), ("decay", 10.0), ("blur", 0.3)], vec![]),
            ]),
            preset("cinematicBars", "Cinematic bars", vec![item("letterbox", &[("ratio", 2.39)], vec![])]),
            preset("vhsTape", "VHS tape", vec![item("vhs", &[], vec![]), item("filmGrain", &[("amount", 0.2)], vec![])]),
            preset("fisheyeCam", "Fisheye cam", vec![
                item("lensDistortion", &[("amount", 0.5), ("zoom", 1.15)], vec![]),
                item("vignette", &[("intensity", 0.6)], vec![]),
            ]),
            preset("neonCutout", "Neon cut-out", vec![
                item("removeBackground", &[("background", 1.0), ("blur", 40.0)], vec![]),
                item("outlineGlow", &[("width", 5.0), ("glow", 30.0), ("hue", 300.0)], vec![]),
            ]),
        ]
    }

    pub fn built_in_named(id: &str) -> Option<EffectPreset> { Self::built_in().into_iter().find(|p| p.id == id) }
}


impl Project {
    /// Adds a preset's effects after the clip's own. Animated settings get their keyframes from `time` (a timeline
    /// time; one outside the clip counts as the clip's nearest end), on the project's frames; keyframes that would
    /// fall past the clip's end are left out, the last one kept at the end. Values are kept in range. Gives the
    /// effects added.
    pub fn apply_effect_preset(&mut self, preset: &EffectPreset, clip_id: Id, time: Time) -> EditResult<Vec<Effect>> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if preset.items.is_empty() || preset.items.iter().any(|i| effect_kind(i.kind).is_none()) {
            return Err(EditError::OutOfRange);
        }
        let clip = &self.tracks[t].clips[c];
        let rate = self.settings.frame_rate;
        let start = rate.snap(time).clamped(clip.start, clip.end());
        let tolerance = self.tolerance_for(clip);
        let mut made = vec![];
        for item in &preset.items {
            let kind = effect_kind(item.kind).unwrap();
            let mut effect = Effect::new(kind);
            for &(key, value) in &item.values {
                let Some(p) = kind.param(key) else { continue };
                if !value.is_finite() { continue; }
                effect.parameters.insert(key.into(), Animatable::constant(p.clamp(value)));
            }
            for (key, keys) in &item.keyframes {
                let Some(p) = kind.param(key) else { continue };
                if keys.is_empty() { continue; }
                let mut sorted: Vec<&PresetKey> = keys.iter().collect();
                sorted.sort_by_key(|k| k.offset);
                let mut list: Vec<crate::keyframes::Keyframe> = vec![];
                for k in sorted.into_iter().filter(|k| k.value.is_finite()) {
                    let at = rate.snap(start + k.offset.max(Time::ZERO));
                    let placed = at.min(clip.end());
                    list.set_key(clip.source_time(placed), p.clamp(k.value), Some(k.easing), tolerance);
                    if at >= clip.end() { break; }
                }
                if list.is_empty() { continue; }
                effect.parameters.insert((*key).into(), Animatable { value: list[0].value, keyframes: list });
            }
            made.push(effect);
        }
        self.tracks[t].clips[c].effects.extend(made.iter().map(Effect::to_value));
        Ok(made)
    }
}
