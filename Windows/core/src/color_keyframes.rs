//! The colour correction's numbers that can be animated (ColorKeyframes.swift): the basic correction, Lumetri's
//! tone, the creative section's vibrance, faded film and sharpen, and the grade's vignette. Their keyframes are in
//! `ColorAdjustment::keyframes` (source time), written only when there are some, so older files are unchanged. A
//! renderer draws `color.at(source_time)`, the correction with every animated number taken at that frame.

use crate::color::ColorAdjustment;
use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, keyframe_value, Keyframe, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// A number of a clip's colour that can have keyframes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ColorParameter {
    Exposure, Contrast, Saturation, Temperature, Tint,
    Highlights, Shadows, Whites, Blacks,
    Vibrance, FadedFilm, Sharpen,
    VignetteAmount, VignetteMidpoint, VignetteRoundness, VignetteFeather,
}

use ColorParameter as P;

impl ColorParameter {
    pub const ALL: [ColorParameter; 16] = [
        P::Exposure, P::Contrast, P::Saturation, P::Temperature, P::Tint, P::Highlights, P::Shadows, P::Whites, P::Blacks,
        P::Vibrance, P::FadedFilm, P::Sharpen, P::VignetteAmount, P::VignetteMidpoint, P::VignetteRoundness, P::VignetteFeather,
    ];

    pub fn title(self) -> &'static str {
        match self {
            P::Exposure => "Exposure", P::Contrast => "Contrast", P::Saturation => "Saturation",
            P::Temperature => "Temperature", P::Tint => "Tint", P::Highlights => "Highlights", P::Shadows => "Shadows",
            P::Whites => "Whites", P::Blacks => "Blacks", P::Vibrance => "Vibrance", P::FadedFilm => "Faded film",
            P::Sharpen => "Sharpen", P::VignetteAmount => "Vignette amount", P::VignetteMidpoint => "Vignette midpoint",
            P::VignetteRoundness => "Vignette roundness", P::VignetteFeather => "Vignette feather",
        }
    }

    /// The range its correction keeps it in.
    pub fn range(self) -> (f64, f64) {
        match self {
            P::Exposure => (-3.0, 3.0),
            P::Contrast | P::Saturation => (0.0, 2.0),
            P::FadedFilm | P::VignetteMidpoint | P::VignetteFeather => (0.0, 1.0),
            _ => (-1.0, 1.0),
        }
    }

    /// Its value without keyframes.
    pub fn value(self, c: &ColorAdjustment) -> f64 {
        let (t, k, v) = (&c.grade.tone, &c.grade.creative, &c.grade.vignette);
        match self {
            P::Exposure => c.exposure, P::Contrast => c.contrast, P::Saturation => c.saturation,
            P::Temperature => c.temperature, P::Tint => c.tint,
            P::Highlights => t.highlights, P::Shadows => t.shadows, P::Whites => t.whites, P::Blacks => t.blacks,
            P::Vibrance => k.vibrance, P::FadedFilm => k.faded_film, P::Sharpen => k.sharpen,
            P::VignetteAmount => v.amount, P::VignetteMidpoint => v.midpoint, P::VignetteRoundness => v.roundness,
            P::VignetteFeather => v.feather,
        }
    }

    pub fn set(self, value: f64, c: &mut ColorAdjustment) {
        let slot = match self {
            P::Exposure => &mut c.exposure, P::Contrast => &mut c.contrast, P::Saturation => &mut c.saturation,
            P::Temperature => &mut c.temperature, P::Tint => &mut c.tint,
            P::Highlights => &mut c.grade.tone.highlights, P::Shadows => &mut c.grade.tone.shadows,
            P::Whites => &mut c.grade.tone.whites, P::Blacks => &mut c.grade.tone.blacks,
            P::Vibrance => &mut c.grade.creative.vibrance, P::FadedFilm => &mut c.grade.creative.faded_film,
            P::Sharpen => &mut c.grade.creative.sharpen,
            P::VignetteAmount => &mut c.grade.vignette.amount, P::VignetteMidpoint => &mut c.grade.vignette.midpoint,
            P::VignetteRoundness => &mut c.grade.vignette.roundness, P::VignetteFeather => &mut c.grade.vignette.feather,
        };
        *slot = value;
    }

    fn keep(self, v: f64) -> f64 { let (low, high) = self.range(); clamp(v, low, high) }
}

/// The keyframes by name, as Swift reads them: a number this version doesn't know (from a newer app) is dropped, and
/// a list that can't be read leaves the whole set out.
pub(crate) fn lenient_color_keyframes<'de, D: serde::Deserializer<'de>>(d: D) -> Result<BTreeMap<ColorParameter, Vec<Keyframe>>, D::Error> {
    let named: Option<BTreeMap<String, serde_json::Value>> = Option::deserialize(d).unwrap_or(None);
    let Some(named) = named else { return Ok(BTreeMap::new()) };
    let mut out = BTreeMap::new();
    for (name, keys) in named {
        let Ok(keys) = serde_json::from_value::<Vec<Keyframe>>(keys) else { return Err(serde::de::Error::custom("colour keyframes")) };
        if let Ok(p) = serde_json::from_value::<ColorParameter>(serde_json::Value::String(name)) { out.insert(p, keys); }
    }
    Ok(out)
}

impl ColorAdjustment {
    /// A number's value at a source time (its keyframes, else its value), inside its range.
    pub fn value_of(&self, p: ColorParameter, source: Time) -> f64 {
        let keys = self.keyframes.get(&p).map(Vec::as_slice).unwrap_or(&[]);
        p.keep(keyframe_value(keys, source, p.value(self)))
    }

    /// The correction at a source time: every animated number at its value there, and no keyframes.
    pub fn at(&self, source: Time) -> ColorAdjustment {
        if self.keyframes.is_empty() { return self.clone(); }
        let mut out = self.clone();
        out.keyframes.clear();
        for (p, keys) in &self.keyframes {
            if !keys.is_empty() { p.set(self.value_of(*p, source), &mut out); }
        }
        out
    }

    /// Keyframes kept in their ranges, sorted with no time twice; empty lists left out.
    pub(crate) fn clamped_keyframes(all: &BTreeMap<ColorParameter, Vec<Keyframe>>) -> BTreeMap<ColorParameter, Vec<Keyframe>> {
        let mut out = BTreeMap::new();
        for (p, list) in all {
            let mut keys: Vec<Keyframe> = list.iter().filter(|k| k.value.is_finite())
                .map(|k| Keyframe { value: p.keep(k.value), easing: k.easing.normalized(), ..*k }).collect();
            keys.sort_by_key(|k| k.time);
            let mut unique: Vec<Keyframe> = vec![];
            for k in keys {
                match unique.last_mut() {
                    Some(last) if last.time == k.time => *last = k,
                    _ => unique.push(k),
                }
            }
            if !unique.is_empty() { out.insert(*p, unique); }
        }
        out
    }
}

impl Project {
    /// Sets a colour number. Without keyframes it sets the value; with keyframes it sets (adds or replaces) the
    /// keyframe at `time` (a timeline time inside the clip). Kept inside its range.
    pub fn set_color_value(&mut self, p: ColorParameter, value: f64, clip_id: Id, time: Option<Time>) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if !value.is_finite() { return Err(EditError::OutOfRange); }
            let v = p.keep(value);
            match color.keyframes.get_mut(&p).filter(|k| !k.is_empty()) {
                Some(keys) => {
                    let time = time.ok_or(EditError::OutOfRange)?;
                    keys.set_key(project.keyframe_time(clip, time)?, v, None, project.tolerance_for(clip));
                }
                None => p.set(v, color),
            }
            Ok(())
        })
    }

    /// Turns animation of a colour number on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    pub fn set_color_keyframing(&mut self, p: ColorParameter, on: bool, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let animated = color.keyframes.get(&p).is_some_and(|k| !k.is_empty());
            if on == animated { return Ok(()); }
            if on {
                color.keyframes.insert(p, vec![Keyframe::new(project.keyframe_time(clip, time)?, p.value(color), Easing::Linear)]);
            } else {
                let at = project.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
                let v = color.value_of(p, clip.source_time(at));
                p.set(v, color);
                color.keyframes.remove(&p);
            }
            Ok(())
        })
    }

    /// Changes how a colour number goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    pub fn set_color_keyframe_easing(&mut self, p: ColorParameter, easing: Easing, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if let Some(keys) = color.keyframes.get_mut(&p) {
                keys.set_key_easing(easing, clip.source_time(project.settings.frame_rate.snap(time)), project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Removes a colour number's keyframe at a timeline time (if there is one there). Taking the last one away leaves
    /// the number at that keyframe's value.
    pub fn remove_color_keyframe(&mut self, p: ColorParameter, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let Some(keys) = color.keyframes.get_mut(&p) else { return Ok(()) };
            let last = (keys.len() == 1).then(|| keys[0].value);
            keys.remove_key(clip.source_time(project.settings.frame_rate.snap(time)), project.tolerance_for(clip));
            if keys.is_empty() {
                color.keyframes.remove(&p);
                if let Some(v) = last { p.set(v, color); }
            }
            Ok(())
        })
    }

    /// What is wrong with a clip's colour keyframes, for `problems()`.
    pub(crate) fn color_keyframe_problems(clip: &Clip, track: &Track) -> Vec<String> {
        let mut out = vec![];
        for (p, keys) in &clip.color_adjustment().keyframes {
            let (low, high) = p.range();
            if keys.is_empty() || !keys.is_sound(low, high) {
                out.push(format!("{} colour keyframes empty, out of order or out of range on {}", serde_json::to_value(p).unwrap_or_default().as_str().unwrap_or(""), track.name));
            }
        }
        out
    }
}
