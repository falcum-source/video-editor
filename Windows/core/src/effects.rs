//! Picture effects as far as the rules here need them: each kind's settings (Core/Sources/EditorCore/Effects.swift
//! and GamingEffects.swift), the ready-made presets (EffectPresets.swift) and putting a preset on a clip. A clip's
//! effects stay JSON values (`Clip::effects`), written in the iPad app's shape:
//! `{"id", "kind", "enabled", "parameters": {key: {"value", "keyframes": [{"time", "value", "easing"}]}}}`.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use serde_json::{json, Map, Value};

/// One setting of an effect: its key, the values it takes, its default.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EffectParameter { pub key: &'static str, pub min: f64, pub max: f64, pub default: f64 }

impl EffectParameter {
    pub fn clamp(&self, v: f64) -> f64 { v.max(self.min).min(self.max) }
}

const fn p(key: &'static str, min: f64, max: f64, default: f64) -> EffectParameter { EffectParameter { key, min, max, default } }

/// Every effect kind that can be added, in the order to offer them, with its settings.
pub const EFFECT_KINDS: &[(&str, &[EffectParameter])] = &[
    ("motionBlur", &[p("shutterAngle", 0.0, 720.0, 180.0), p("quality", 1.0, 3.0, 2.0)]),
    ("gaussianBlur", &[p("radius", 0.0, 100.0, 10.0)]),
    ("directionalBlur", &[p("radius", 0.0, 200.0, 20.0), p("angle", 0.0, 360.0, 0.0)]),
    ("sharpen", &[p("amount", 0.0, 2.0, 0.4)]),
    ("vignette", &[p("intensity", 0.0, 2.0, 0.8), p("radius", 0.0, 2.0, 1.0)]),
    ("glow", &[p("intensity", 0.0, 2.0, 0.6), p("radius", 0.0, 100.0, 20.0)]),
    ("chromaKey", &[p("hue", 0.0, 360.0, 120.0), p("tolerance", 0.0, 1.0, 0.25), p("softness", 0.0, 1.0, 0.1),
                    p("spill", 0.0, 1.0, 0.5)]),
    ("filmGrain", &[p("amount", 0.0, 1.0, 0.3), p("size", 0.5, 4.0, 1.0)]),
    ("pixelate", &[p("size", 1.0, 200.0, 20.0)]),
    ("cameraShake", &[p("amount", 0.0, 200.0, 24.0), p("frequency", 0.5, 30.0, 12.0), p("rotation", 0.0, 15.0, 1.5),
                      p("seed", 0.0, 999.0, 1.0)]),
    ("rgbSplit", &[p("amount", 0.0, 100.0, 8.0), p("angle", 0.0, 360.0, 0.0)]),
    ("glitch", &[p("intensity", 0.0, 1.0, 0.5), p("blockSize", 4.0, 200.0, 48.0), p("blockShift", 0.0, 200.0, 40.0),
                 p("sliceShift", 0.0, 400.0, 60.0), p("colorJitter", 0.0, 60.0, 10.0), p("rate", 1.0, 30.0, 12.0),
                 p("seed", 0.0, 999.0, 1.0)]),
    ("zoomPunch", &[p("amount", 0.0, 1.0, 0.2), p("rate", 0.0, 8.0, 2.0), p("decay", 1.0, 30.0, 8.0), p("blur", 0.0, 1.0, 0.5)]),
    ("flash", &[p("amount", 0.0, 2.0, 1.0), p("rate", 0.0, 8.0, 1.0), p("decay", 1.0, 40.0, 12.0), p("bloom", 0.0, 1.0, 0.5)]),
    ("vhs", &[p("amount", 0.0, 1.0, 0.6), p("scanlines", 0.0, 1.0, 0.5), p("lines", 60.0, 1080.0, 270.0),
              p("bleed", 0.0, 20.0, 4.0), p("noise", 0.0, 1.0, 0.3)]),
    ("radialBlur", &[p("amount", 0.0, 200.0, 30.0), p("centerX", -0.5, 0.5, 0.0), p("centerY", -0.5, 0.5, 0.0)]),
    ("mirror", &[p("mode", 0.0, 4.0, 0.0)]),
    ("kaleidoscope", &[p("segments", 2.0, 16.0, 6.0), p("angle", 0.0, 360.0, 0.0)]),
    ("outlineGlow", &[p("width", 0.0, 40.0, 6.0), p("glow", 0.0, 100.0, 24.0), p("intensity", 0.0, 2.0, 1.0),
                      p("hue", 0.0, 360.0, 190.0), p("saturation", 0.0, 1.0, 0.9), p("brightness", 0.0, 1.0, 1.0)]),
    ("lensDistortion", &[p("amount", -1.0, 1.0, 0.35), p("zoom", 0.5, 2.0, 1.1)]),
    ("posterize", &[p("levels", 2.0, 32.0, 6.0)]),
    ("invert", &[p("amount", 0.0, 1.0, 1.0)]),
    ("letterbox", &[p("ratio", 1.0, 4.0, 2.39), p("opacity", 0.0, 1.0, 1.0)]),
    ("removeBackground", &[p("subject", 0.0, 1.0, 0.0), p("feather", 0.0, 50.0, 3.0), p("background", 0.0, 2.0, 0.0),
                           p("blur", 0.0, 100.0, 30.0), p("hue", 0.0, 360.0, 120.0), p("saturation", 0.0, 1.0, 1.0),
                           p("brightness", 0.0, 1.0, 0.8)]),
];

/// A kind's settings; None for a kind this version doesn't know.
pub fn effect_parameters(kind: &str) -> Option<&'static [EffectParameter]> {
    EFFECT_KINDS.iter().find(|(k, _)| *k == kind).map(|(_, ps)| *ps)
}

/// A new effect of a kind with every setting at its default (None for a kind this version doesn't know).
pub fn new_effect(kind: &str) -> Option<Value> {
    let ps = effect_parameters(kind)?;
    let parameters: Map<String, Value> = ps.iter().map(|p| (p.key.to_string(), json!({"value": p.default, "keyframes": []}))).collect();
    Some(json!({"id": Id::new(), "kind": kind, "enabled": true, "parameters": parameters}))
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

impl Clip {
    /// The speed keyframe tolerances are measured at: the clip's speed, or its fastest with a ramp.
    pub fn keyframe_speed(&self) -> f64 { if self.speed_ramp.is_none() { self.speed } else { self.speed_bounds().1 } }

    /// Keyframes closer than this in source time count as the same one: half a timeline frame.
    pub fn keyframe_tolerance(frame: Time, speed: f64) -> Time { Time(frame.scaled(speed / 2.0).0.max(1)) }
}

/// Sets the keyframe at a time in a sorted list: one closer than `tolerance` is changed in place (keeping its time),
/// else a new one is added.
fn set_keyframe(list: &mut Vec<(Time, f64, Easing)>, time: Time, value: f64, easing: Easing, tolerance: Time) {
    if let Some(k) = list.iter_mut().find(|k| (k.0 - time).0.abs() < tolerance.0) {
        k.1 = value;
        k.2 = easing;
    } else {
        list.push((time, value, easing));
        list.sort_by_key(|k| k.0);
    }
}

impl Project {
    /// Adds a preset's effects after the clip's own. Animated settings get their keyframes from `time` (a timeline
    /// time; one outside the clip counts as the clip's nearest end), on the project's frames; keyframes that would
    /// fall past the clip's end are left out, the last one kept at the end. Values are kept in range. Gives the
    /// effects added.
    pub fn apply_effect_preset(&mut self, preset: &EffectPreset, clip_id: Id, time: Time) -> EditResult<Vec<Value>> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if preset.items.is_empty() || preset.items.iter().any(|i| effect_parameters(i.kind).is_none()) {
            return Err(EditError::OutOfRange);
        }
        let clip = &self.tracks[t].clips[c];
        let rate = self.settings.frame_rate;
        let start = rate.snap(time).clamped(clip.start, clip.end());
        let tolerance = Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed());
        let mut made = vec![];
        for item in &preset.items {
            let ps = effect_parameters(item.kind).unwrap();
            let mut effect = new_effect(item.kind).unwrap();
            for &(key, value) in &item.values {
                let Some(p) = ps.iter().find(|p| p.key == key) else { continue };
                if !value.is_finite() { continue; }
                effect["parameters"][key] = json!({"value": p.clamp(value), "keyframes": []});
            }
            for (key, keys) in &item.keyframes {
                let Some(p) = ps.iter().find(|p| p.key == *key) else { continue };
                if keys.is_empty() { continue; }
                let mut sorted: Vec<&PresetKey> = keys.iter().collect();
                sorted.sort_by_key(|k| k.offset);
                let mut list = vec![];
                for k in sorted.into_iter().filter(|k| k.value.is_finite()) {
                    let at = rate.snap(start + k.offset.max(Time::ZERO));
                    let placed = at.min(clip.end());
                    set_keyframe(&mut list, clip.source_time(placed), p.clamp(k.value), k.easing.normalized(), tolerance);
                    if at >= clip.end() { break; }
                }
                if list.is_empty() { continue; }
                let keyframes: Vec<Value> = list.iter().map(|(time, value, easing)| json!({"time": time, "value": value, "easing": easing})).collect();
                effect["parameters"][*key] = json!({"value": list[0].1, "keyframes": keyframes});
            }
            made.push(effect);
        }
        self.tracks[t].clips[c].effects.extend(made.iter().cloned());
        Ok(made)
    }
}
