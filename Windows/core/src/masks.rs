//! Blend modes and masks, as in Core/Sources/EditorCore/Masks.swift (and `MaskMode` from Tracking.swift). A clip
//! keeps its masks as the JSON Swift writes (`Clip::masks`); `Mask` is one of them, read and written in that shape.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, Animatable, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashSet;

/// How a clip's picture is mixed with what is under it (the tracks below). `Normal` lays it over.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BlendMode {
    #[default]
    Normal,
    Multiply, Screen, Overlay, SoftLight, HardLight, Darken, Lighten, ColorDodge, ColorBurn,
    Difference, Exclusion, Add, Hue, Saturation, Color, Luminosity,
}

impl BlendMode {
    pub const ALL: [BlendMode; 17] = [
        BlendMode::Normal, BlendMode::Multiply, BlendMode::Screen, BlendMode::Overlay, BlendMode::SoftLight,
        BlendMode::HardLight, BlendMode::Darken, BlendMode::Lighten, BlendMode::ColorDodge, BlendMode::ColorBurn,
        BlendMode::Difference, BlendMode::Exclusion, BlendMode::Add, BlendMode::Hue, BlendMode::Saturation,
        BlendMode::Color, BlendMode::Luminosity,
    ];
    pub fn title(self) -> &'static str {
        match self {
            BlendMode::Normal => "Normal", BlendMode::Multiply => "Multiply", BlendMode::Screen => "Screen",
            BlendMode::Overlay => "Overlay", BlendMode::SoftLight => "Soft light", BlendMode::HardLight => "Hard light",
            BlendMode::Darken => "Darken", BlendMode::Lighten => "Lighten", BlendMode::ColorDodge => "Colour dodge",
            BlendMode::ColorBurn => "Colour burn", BlendMode::Difference => "Difference", BlendMode::Exclusion => "Exclusion",
            BlendMode::Add => "Add", BlendMode::Hue => "Hue", BlendMode::Saturation => "Saturation",
            BlendMode::Color => "Colour", BlendMode::Luminosity => "Luminosity",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MaskShape { Rectangle, Ellipse }

impl MaskShape {
    pub const ALL: [MaskShape; 2] = [MaskShape::Rectangle, MaskShape::Ellipse];
    pub fn title(self) -> &'static str { match self { MaskShape::Rectangle => "Rectangle", MaskShape::Ellipse => "Ellipse" } }
}

/// Cut (an ordinary mask), or blur / pixelate inside it; `Mask::amount` is their size.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MaskMode { #[default] Cut, Blur, Pixelate }

impl MaskMode {
    pub const ALL: [MaskMode; 3] = [MaskMode::Cut, MaskMode::Blur, MaskMode::Pixelate];
    pub fn title(self) -> &'static str { match self { MaskMode::Cut => "Mask", MaskMode::Blur => "Blur", MaskMode::Pixelate => "Pixelate" } }
}

/// The numbers of a mask that can be animated.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MaskParameter { CenterX, CenterY, Width, Height, Rotation, Feather, Roundness, Opacity }

impl MaskParameter {
    pub const ALL: [MaskParameter; 8] = [
        MaskParameter::CenterX, MaskParameter::CenterY, MaskParameter::Width, MaskParameter::Height,
        MaskParameter::Rotation, MaskParameter::Feather, MaskParameter::Roundness, MaskParameter::Opacity,
    ];
    pub const fn key(self) -> &'static str {
        match self {
            MaskParameter::CenterX => "centerX", MaskParameter::CenterY => "centerY", MaskParameter::Width => "width",
            MaskParameter::Height => "height", MaskParameter::Rotation => "rotation", MaskParameter::Feather => "feather",
            MaskParameter::Roundness => "roundness", MaskParameter::Opacity => "opacity",
        }
    }
    pub const fn title(self) -> &'static str {
        match self {
            MaskParameter::CenterX => "Position X", MaskParameter::CenterY => "Position Y", MaskParameter::Width => "Width",
            MaskParameter::Height => "Height", MaskParameter::Rotation => "Rotation", MaskParameter::Feather => "Feather",
            MaskParameter::Roundness => "Roundness", MaskParameter::Opacity => "Opacity",
        }
    }
    /// The values it can hold.
    pub const fn range(self) -> (f64, f64) {
        match self {
            MaskParameter::CenterX | MaskParameter::CenterY => (-2.0, 2.0),
            MaskParameter::Width | MaskParameter::Height => (0.0, 4.0),
            MaskParameter::Rotation => (-36_000.0, 36_000.0),
            MaskParameter::Feather => (0.0, 500.0),
            MaskParameter::Roundness | MaskParameter::Opacity => (0.0, 1.0),
        }
    }
    pub const fn default_value(self) -> f64 {
        match self {
            MaskParameter::CenterX | MaskParameter::CenterY | MaskParameter::Rotation | MaskParameter::Roundness => 0.0,
            MaskParameter::Width | MaskParameter::Height => 0.5,
            MaskParameter::Feather => 20.0,
            MaskParameter::Opacity => 1.0,
        }
    }
    /// "px" (pixels at a 1080-high frame, like effects), "°", or "" for a plain number.
    pub const fn unit(self) -> &'static str {
        match self { MaskParameter::Feather => "px", MaskParameter::Rotation => "°", _ => "" }
    }
    pub fn clamp(self, v: f64) -> f64 { let (a, b) = self.range(); clamp(v, a, b) }
}

fn d_center() -> Animatable { Animatable::constant(0.0) }
fn d_size() -> Animatable { Animatable::constant(0.5) }
fn d_feather() -> Animatable { Animatable::constant(20.0) }
fn d_one() -> Animatable { Animatable::constant(1.0) }
fn d_amount() -> f64 { Mask::DEFAULT_AMOUNT }

/// A shape that cuts out part of a clip's picture, in the clip's own picture (before its transform). Its numbers
/// are `Animatable`s, keyframed in the clip's source time like effect settings.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mask {
    pub id: Id,
    pub shape: MaskShape,
    #[serde(default)]
    pub inverted: bool,
    #[serde(default = "d_center")]
    pub center_x: Animatable,
    #[serde(default = "d_center")]
    pub center_y: Animatable,
    #[serde(default = "d_size")]
    pub width: Animatable,
    #[serde(default = "d_size")]
    pub height: Animatable,
    #[serde(default = "d_center")]
    pub rotation: Animatable,
    #[serde(default = "d_feather")]
    pub feather: Animatable,
    #[serde(default = "d_center")]
    pub roundness: Animatable,
    #[serde(default = "d_one")]
    pub opacity: Animatable,
    #[serde(default)]
    pub mode: MaskMode,
    #[serde(default = "d_amount")]
    pub amount: f64,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Mask {
    pub const AMOUNT_RANGE: (f64, f64) = (1.0, 200.0);
    pub const DEFAULT_AMOUNT: f64 = 40.0;

    /// Every number at its default: a shape half the picture's size in the middle.
    pub fn new(shape: MaskShape) -> Mask {
        Mask {
            id: Id::new(), shape, inverted: false, center_x: d_center(), center_y: d_center(), width: d_size(),
            height: d_size(), rotation: d_center(), feather: d_feather(), roundness: d_center(), opacity: d_one(),
            mode: MaskMode::Cut, amount: Mask::DEFAULT_AMOUNT, extra: Map::new(),
        }
    }
    pub fn get(&self, p: MaskParameter) -> &Animatable {
        match p {
            MaskParameter::CenterX => &self.center_x, MaskParameter::CenterY => &self.center_y,
            MaskParameter::Width => &self.width, MaskParameter::Height => &self.height,
            MaskParameter::Rotation => &self.rotation, MaskParameter::Feather => &self.feather,
            MaskParameter::Roundness => &self.roundness, MaskParameter::Opacity => &self.opacity,
        }
    }
    pub fn get_mut(&mut self, p: MaskParameter) -> &mut Animatable {
        match p {
            MaskParameter::CenterX => &mut self.center_x, MaskParameter::CenterY => &mut self.center_y,
            MaskParameter::Width => &mut self.width, MaskParameter::Height => &mut self.height,
            MaskParameter::Rotation => &mut self.rotation, MaskParameter::Feather => &mut self.feather,
            MaskParameter::Roundness => &mut self.roundness, MaskParameter::Opacity => &mut self.opacity,
        }
    }
    /// A number at a SOURCE time, inside its range; the default when not a number.
    pub fn value(&self, p: MaskParameter, source: Time) -> f64 {
        let v = self.get(p).value_at(source);
        if v.is_finite() { p.clamp(v) } else { p.default_value() }
    }
    pub fn is_animated(&self) -> bool { MaskParameter::ALL.iter().any(|&p| self.get(p).is_animated()) }
    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("a mask always encodes") }

    /// Every number finite and inside its range, for `update_mask`; its id and keyframes stay the old one's.
    fn clamped(mut self, old: &Mask) -> Mask {
        self.id = old.id;
        for p in MaskParameter::ALL {
            let a = self.get_mut(p);
            a.value = if a.value.is_finite() { p.clamp(a.value) } else { old.get(p).value };
            // Keyframes go through the keyframe edits; a change here can't break their order.
            a.keyframes = old.get(p).keyframes.clone();
        }
        let (low, high) = Mask::AMOUNT_RANGE;
        self.amount = if self.amount.is_finite() { clamp(self.amount, low, high) } else { old.amount };
        self
    }
}

impl Clip {
    /// The clip's masks in order; None for one this app can't read (it is kept as it is).
    pub fn mask_list(&self) -> Vec<Option<Mask>> {
        self.masks.iter().map(|v| serde_json::from_value::<Mask>(v.clone()).ok()).collect()
    }
    /// How its picture mixes with the tracks under it (normal when it can't be read).
    pub fn blend(&self) -> BlendMode { serde_json::from_value(self.blend_mode.clone()).unwrap_or_default() }
}

impl Project {
    fn located_mask(&self, mask_id: Id, clip_id: Id) -> EditResult<(usize, usize, usize, Mask)> {
        let (t, c) = self.unlocked(clip_id)?;
        self.tracks[t].clips[c].masks.iter().enumerate()
            .find_map(|(i, v)| serde_json::from_value::<Mask>(v.clone()).ok().filter(|m| m.id == mask_id).map(|m| (t, c, i, m)))
            .ok_or(EditError::NoSuchMask)
    }

    fn change_mask<T>(&mut self, mask_id: Id, clip_id: Id, change: impl FnOnce(&Project, &Clip, &mut Mask) -> EditResult<T>) -> EditResult<T> {
        let (t, c, i, before) = self.located_mask(mask_id, clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let mut mask = before.clone();
        let out = change(self, &clip, &mut mask)?;
        // Written back only when it changed, so a change to nothing is no undo step (as in Swift).
        if mask != before { self.tracks[t].clips[c].masks[i] = mask.to_value(); }
        Ok(out)
    }

    /// How a clip's picture mixes with the tracks under it. Only for clips that show a picture.
    pub fn set_blend_mode(&mut self, mode: BlendMode, clip_id: Id) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].clips[c].blend() != mode {
            self.tracks[t].clips[c].blend_mode = serde_json::to_value(mode).expect("a blend mode always encodes");
        }
        Ok(())
    }

    /// Adds a mask at its defaults after the clip's other masks. Only for clips that show a picture.
    pub fn add_mask(&mut self, shape: MaskShape, clip_id: Id) -> EditResult<Mask> {
        let (t, c) = self.unlocked(clip_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let mask = Mask::new(shape);
        self.tracks[t].clips[c].masks.push(mask.to_value());
        Ok(mask)
    }

    pub fn remove_mask(&mut self, mask_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, _) = self.located_mask(mask_id, clip_id)?;
        self.tracks[t].clips[c].masks.remove(i);
        Ok(())
    }

    /// Changes a mask's shape, `inverted`, mode, amount and plain (not keyframed) numbers. Numbers are kept inside
    /// their ranges; its id and keyframes can't be changed this way.
    pub fn update_mask(&mut self, mask_id: Id, clip_id: Id, change: impl FnOnce(&mut Mask)) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |_, _, mask| {
            let old = mask.clone();
            change(mask);
            *mask = mask.clone().clamped(&old);
            Ok(())
        })
    }

    /// Without keyframes: sets the number (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    pub fn set_mask_parameter(&mut self, p: MaskParameter, mask_id: Id, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |project, clip, mask| {
            if !value.is_finite() { return Err(EditError::OutOfRange); }
            let a = mask.get_mut(p);
            if a.keyframes.is_empty() {
                a.value = p.clamp(value);
            } else {
                let time = time.ok_or(EditError::OutOfRange)?;
                a.keyframes.set_key(project.keyframe_time(clip, time)?, p.clamp(value), None, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Sets (adds or replaces) a keyframe of a mask's number at a timeline time inside the clip, which starts
    /// animating it. The value is kept inside the range.
    pub fn set_mask_keyframe(&mut self, p: MaskParameter, mask_id: Id, clip_id: Id, time: Time, value: f64, easing: Easing) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |project, clip, mask| {
            if !value.is_finite() { return Err(EditError::OutOfRange); }
            let at = project.keyframe_time(clip, time)?;
            mask.get_mut(p).keyframes.set_key(at, p.clamp(value), Some(easing), project.tolerance_for(clip));
            Ok(())
        })
    }

    /// Changes how a mask's number goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    pub fn set_mask_keyframe_easing(&mut self, easing: Easing, p: MaskParameter, mask_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |project, clip, mask| {
            let at = clip.source_time(project.settings.frame_rate.snap(time));
            mask.get_mut(p).keyframes.set_key_easing(easing, at, project.tolerance_for(clip));
            Ok(())
        })
    }

    /// Removes a mask number's keyframe at a timeline time, if there is one. The last one going stops the animation
    /// at its value.
    pub fn remove_mask_keyframe(&mut self, p: MaskParameter, mask_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |project, clip, mask| {
            let at = clip.source_time(project.settings.frame_rate.snap(time));
            let tolerance = project.tolerance_for(clip);
            let a = mask.get_mut(p);
            let last = if a.keyframes.len() == 1 { Some(a.keyframes[0].value) } else { None };
            a.keyframes.remove_key(at, tolerance);
            if let (true, Some(last)) = (a.keyframes.is_empty(), last) { a.value = last; }
            Ok(())
        })
    }

    /// Stops animating a mask's number: it goes back to its plain value.
    pub fn clear_mask_keyframes(&mut self, p: MaskParameter, mask_id: Id, clip_id: Id) -> EditResult<()> {
        self.change_mask(mask_id, clip_id, |_, _, mask| { mask.get_mut(p).keyframes.clear(); Ok(()) })
    }

    /// What is wrong with a clip's blend mode and masks, for `problems()`.
    pub(crate) fn mask_problems(clip: &Clip, track: &Track, seen: &mut HashSet<Id>) -> Vec<String> {
        let mut out = vec![];
        if track.kind == TrackKind::Audio && !clip.masks.is_empty() { out.push(format!("masks on a sound clip on {}", track.name)); }
        if track.kind == TrackKind::Audio && clip.blend() != BlendMode::Normal { out.push(format!("blend mode on a sound clip on {}", track.name)); }
        for mask in clip.mask_list() {
            let Some(mask) = mask else { out.push(format!("a mask that can't be read on {}", track.name)); continue };
            if !seen.insert(mask.id) { out.push("mask id used twice".into()); }
            for p in MaskParameter::ALL {
                let a = mask.get(p);
                let (low, high) = p.range();
                if !a.value.is_finite() || a.value < low || a.value > high || !a.keyframes.is_sound(low, high) {
                    out.push(format!("mask {} out of range or keyframes out of order on {}", p.key(), track.name));
                }
            }
            let (low, high) = Mask::AMOUNT_RANGE;
            if !mask.amount.is_finite() || mask.amount < low || mask.amount > high {
                out.push(format!("mask amount out of range on {}", track.name));
            }
        }
        out
    }
}
