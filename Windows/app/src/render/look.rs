//! A clip's look, in the shapes the renderer draws from: colour correction and grade, effects, blend mode and
//! masks, and a title's animation. Each is read through the core's types (editor_core: color.rs, effects.rs,
//! masks.rs, title.rs), which read the JSON as Swift does and keep every value in range; a part that can't be read
//! at all is drawn as if it weren't there, so an odd file never stops an export.

use super::keyframes::{Animatable, ClipKeys, Keyframe};
use editor_core::color as core_color;
use editor_core::effects::{effect_parameters, EffectParameter};
use editor_core::masks::{self as core_masks, MaskParameter};
use editor_core::{Clip, Time};
use serde_json::Value;

/// Reads a part of the look with the core's type. A hand-made or damaged one that the core can't read whole is read
/// field by field over `base` (the core's defaults): a field that can't be read is taken as missing, so an odd file
/// never stops an export.
fn lenient<T: serde::de::DeserializeOwned>(base: Value, v: &Value) -> Option<T> {
    if let Ok(t) = serde_json::from_value(v.clone()) { return Some(t); }
    let mut out = base;
    for (k, x) in v.as_object()? {
        let mut trial = out.clone();
        trial[k.as_str()] = x.clone();
        if serde_json::from_value::<T>(trial.clone()).is_ok() { out = trial; }
    }
    serde_json::from_value(out).ok()
}

/// A stand-in id for a part saved without one (the renderer never needs it).
fn no_id() -> Value { Value::String("00000000-0000-0000-0000-000000000000".into()) }

/// A core animatable value in the renderer's shape.
fn animatable(a: &editor_core::Animatable) -> Animatable { Animatable { value: a.value, keys: a.keyframes.clone() } }

// MARK: Colour

/// One colour wheel (lift, gamma or gain): pushes of each channel and of all three, each −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Wheel { pub red: f64, pub green: f64, pub blue: f64, pub luma: f64 }

impl Wheel {
    fn from_core(w: &core_color::ColorWheel) -> Wheel { Wheel { red: w.red, green: w.green, blue: w.blue, luma: w.luma } }
    pub fn is_neutral(&self) -> bool { *self == Wheel::default() }
    /// The push of each channel, the luma included.
    pub fn offsets(&self) -> [f64; 3] { [self.red + self.luma, self.green + self.luma, self.blue + self.luma] }
}

/// A tone curve: input 0…1 across, output up. No points, or only the two corners: unchanged.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ToneCurve { pub points: Vec<(f64, f64)> }

impl ToneCurve {
    pub fn is_identity(&self) -> bool { self.points.is_empty() || self.points == [(0.0, 0.0), (1.0, 1.0)] }
}

/// Hue vs saturation: x the hue in turns, y the saturation's multiplier 0…2. All points at 1: unchanged.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct HueCurve { pub points: Vec<(f64, f64)> }

impl HueCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.1 == 1.0) }
}

/// Luma vs saturation and saturation vs saturation: x 0…1, y the saturation's multiplier 0…2, flat beyond the
/// ends. All points at 1 (or none): unchanged.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct LevelCurve { pub points: Vec<(f64, f64)> }

impl LevelCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.1 == 1.0) }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Curves {
    pub luma: ToneCurve,
    pub red: ToneCurve,
    pub green: ToneCurve,
    pub blue: ToneCurve,
    pub hue_vs_saturation: HueCurve,
    /// Turns each hue by (y − 1) × 180°.
    pub hue_vs_hue: HueCurve,
    /// Adds (y − 1) × 0.5 × saturation to each hue's brightness.
    pub hue_vs_luma: HueCurve,
    pub luma_vs_saturation: LevelCurve,
    pub saturation_vs_saturation: LevelCurve,
}

impl Curves {
    fn from_core(c: &core_color::ColorCurves) -> Curves {
        let points = |p: &[core_color::CurvePoint]| p.iter().map(|p| (p.x, p.y)).collect();
        let tone = |t: &core_color::ToneCurve| ToneCurve { points: points(&t.points) };
        Curves { luma: tone(&c.luma), red: tone(&c.red), green: tone(&c.green), blue: tone(&c.blue),
                 hue_vs_saturation: HueCurve { points: points(&c.hue_vs_saturation.points) },
                 hue_vs_hue: HueCurve { points: points(&c.hue_vs_hue.points) },
                 hue_vs_luma: HueCurve { points: points(&c.hue_vs_luma.points) },
                 luma_vs_saturation: LevelCurve { points: points(&c.luma_vs_saturation.points) },
                 saturation_vs_saturation: LevelCurve { points: points(&c.saturation_vs_saturation.points) } }
    }
    pub fn channels_identity(&self) -> bool { self.red.is_identity() && self.green.is_identity() && self.blue.is_identity() }
    /// Whether a hue or saturation curve is set (they read the colour after the RGB curves).
    pub fn colour_curves(&self) -> bool {
        !(self.hue_vs_saturation.is_identity() && self.hue_vs_hue.is_identity() && self.hue_vs_luma.is_identity()
          && self.luma_vs_saturation.is_identity() && self.saturation_vs_saturation.is_identity())
    }
    pub fn is_identity(&self) -> bool { self.luma.is_identity() && self.channels_identity() && !self.colour_curves() }
}

/// HSL secondary: a colour range picked by hue, saturation and luma, and a change made only inside it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Secondary {
    pub hue: f64,
    pub hue_range: f64,
    pub hue_softness: f64,
    pub saturation_low: f64,
    pub saturation_high: f64,
    pub saturation_softness: f64,
    pub luma_low: f64,
    pub luma_high: f64,
    pub luma_softness: f64,
    pub invert: bool,
    pub hue_shift: f64,
    pub saturation: f64,
    pub brightness: f64,
    pub show_mask: bool,
    /// How the key is shown with `show_mask`: 0 colour on grey, 1 colour on black, 2 white on black.
    pub preview: u32,
    /// The key softened in the picture: its mask blurred by `blur` × 2% of the picture's height.
    pub blur: f64,
    pub contrast: f64,
    pub temperature: f64,
    pub tint: f64,
}

impl Default for Secondary {
    fn default() -> Self {
        Secondary { hue: 30.0, hue_range: 25.0, hue_softness: 20.0, saturation_low: 0.1, saturation_high: 1.0,
                    saturation_softness: 0.1, luma_low: 0.0, luma_high: 1.0, luma_softness: 0.1, invert: false,
                    hue_shift: 0.0, saturation: 1.0, brightness: 0.0, show_mask: false, preview: 0, blur: 0.0, contrast: 0.0,
                    temperature: 0.0, tint: 0.0 }
    }
}

impl Secondary {
    fn from_core(c: &core_color::HslSecondary) -> Secondary {
        Secondary { hue: c.hue, hue_range: c.hue_range, hue_softness: c.hue_softness, saturation_low: c.saturation_low,
                    saturation_high: c.saturation_high, saturation_softness: c.saturation_softness, luma_low: c.luma_low,
                    luma_high: c.luma_high, luma_softness: c.luma_softness, invert: c.invert, hue_shift: c.hue_shift,
                    saturation: c.saturation, brightness: c.brightness, show_mask: c.show_mask,
                    preview: match c.mask_preview {
                        core_color::SecondaryPreview::ColorOnGray => 0,
                        core_color::SecondaryPreview::ColorOnBlack => 1,
                        core_color::SecondaryPreview::WhiteOnBlack => 2,
                    },
                    blur: c.blur, contrast: c.contrast, temperature: c.temperature, tint: c.tint }
    }
    /// Whether it changes the picture at all (the key's blur alone doesn't).
    pub fn is_identity(&self) -> bool {
        !self.show_mask && self.hue_shift == 0.0 && self.saturation == 1.0 && self.brightness == 0.0
            && self.contrast == 0.0 && self.temperature == 0.0 && self.tint == 0.0
    }
    /// Its key's blur in pixels for a picture `height` high; 0 for none.
    pub fn blur_px(&self, height: usize) -> f32 {
        if self.is_identity() || self.blur <= 0.0 { 0.0 } else { (self.blur * 0.02 * height as f64) as f32 }
    }
}

/// A picture's colour in Lab: each channel's mean and spread.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LabStats { pub mean: [f64; 3], pub deviation: [f64; 3] }

/// "Match to": this clip's Lab statistics moved onto a reference frame's (Reinhard's colour transfer).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ColorMatch { pub source: LabStats, pub target: LabStats, pub strength: f64, pub matches_lightness: bool }

impl ColorMatch {
    fn from_core(m: &core_color::ColorMatch) -> ColorMatch {
        let stats = |s: &core_color::LabStats| LabStats { mean: s.mean, deviation: s.deviation };
        ColorMatch { source: stats(&m.source), target: stats(&m.target), strength: m.strength, matches_lightness: m.matches_lightness }
    }
    /// A key that is the same for the same match (for the baked table's cache).
    pub fn cache_key(&self) -> String { format!("match:{self:?}") }
}

/// A creative look (a built-in look or an imported `.cube` file), by id, mixed in by its (animated) intensity.
#[derive(Clone, Debug, PartialEq)]
pub struct LutRef {
    /// `builtin.<name>` or an imported table's id.
    pub id: String,
    pub intensity: f64,
    pub intensity_keys: Vec<Keyframe>,
}

impl LutRef {
    pub fn intensity_at(&self, source_time: Time) -> f64 {
        let v = super::keyframes::value_at(&self.intensity_keys, source_time, self.intensity);
        if v.is_finite() { v.clamp(0.0, 1.0) } else { 1.0 }
    }
}

/// Lumetri-style grading after the basic correction: tone, match, look, creative, curves, wheels, secondary, then
/// sharpen and the vignette on the picture. Switched-off sections are already reset (`ColorGrade::active`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Grade {
    pub tone: core_color::ColorTone,
    pub creative: core_color::CreativeLook,
    pub vignette: core_color::GradeVignette,
    pub color_match: Option<ColorMatch>,
    pub curves: Curves,
    pub lift: Wheel,
    pub gamma: Wheel,
    pub gain: Wheel,
    /// The HSL secondaries, drawn in order, each keyed on the colour the ones before it gave.
    pub secondaries: Vec<Secondary>,
}

impl Grade {
    pub fn wheels_neutral(&self) -> bool { self.lift.is_neutral() && self.gamma.is_neutral() && self.gain.is_neutral() }
    pub fn is_identity(&self) -> bool {
        self.color_match.is_none() && self.curves.is_identity() && self.wheels_neutral()
            && self.secondaries.iter().all(|s| s.is_identity())
            && self.tone.is_identity() && self.creative.is_identity() && self.vignette.is_identity()
    }
}

/// A clip's colour correction (ColorAdjustment). The default changes nothing.
#[derive(Clone, Debug, PartialEq)]
pub struct ColorAdjustment {
    /// Stops, −3…3.
    pub exposure: f64,
    /// 0…2, 1 unchanged.
    pub contrast: f64,
    pub saturation: f64,
    /// −1 cooler … 1 warmer.
    pub temperature: f64,
    /// −1 greener … 1 more magenta.
    pub tint: f64,
    pub lut: Option<LutRef>,
    pub grade: Grade,
    /// The core's colour when some of its numbers are animated (color_keyframes.rs): `at` takes them at a frame.
    pub animated: Option<Box<core_color::ColorAdjustment>>,
}

impl Default for ColorAdjustment {
    fn default() -> Self {
        ColorAdjustment { exposure: 0.0, contrast: 1.0, saturation: 1.0, temperature: 0.0, tint: 0.0, lut: None,
                          grade: Grade::default(), animated: None }
    }
}

impl ColorAdjustment {
    /// A clip's colour as the core reads it (kept in range); one that can't be read changes nothing.
    pub fn read(v: &Value) -> ColorAdjustment {
        let c = lenient::<core_color::ColorAdjustment>(serde_json::json!({}), v).unwrap_or_default().clamped();
        let mut out = ColorAdjustment::from_core(&c);
        if !c.keyframes.is_empty() { out.animated = Some(Box::new(c)); }
        out
    }

    /// The colour at a source time: its animated numbers taken there (itself when none is animated).
    pub fn at(&self, source_time: Time) -> std::borrow::Cow<'_, ColorAdjustment> {
        match &self.animated {
            Some(c) => std::borrow::Cow::Owned(ColorAdjustment::from_core(&c.at(source_time))),
            None => std::borrow::Cow::Borrowed(self),
        }
    }

    fn from_core(c: &core_color::ColorAdjustment) -> ColorAdjustment {
        // What is drawn: switched-off sections reset.
        let g = &c.grade.active();
        ColorAdjustment {
            exposure: c.exposure, contrast: c.contrast, saturation: c.saturation, temperature: c.temperature, tint: c.tint,
            lut: c.lut.as_ref().map(|l| LutRef { id: l.id.clone(), intensity: l.intensity, intensity_keys: l.intensity_keyframes.clone() }),
            grade: Grade {
                tone: g.tone, creative: g.creative, vignette: g.vignette,
                color_match: g.color_match.as_ref().map(ColorMatch::from_core),
                curves: Curves::from_core(&g.curves),
                lift: Wheel::from_core(&g.lift), gamma: Wheel::from_core(&g.gamma), gain: Wheel::from_core(&g.gain),
                secondaries: g.secondaries.iter().map(Secondary::from_core).collect(),
            },
            animated: None,
        }
    }
    /// Only the basic correction (exposure … tint) is set.
    pub fn is_basic_only(&self) -> bool { self.lut.is_none() && self.grade.is_identity() }
    pub fn is_identity(&self) -> bool { *self == ColorAdjustment::default() }
}

// MARK: Effects

/// Every effect kind this app draws (Effects.swift and GamingEffects.swift). Their settings, ranges and defaults
/// are the core's (`editor_core::effects::EFFECT_KINDS`), so the two can't drift apart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EffectKind {
    MotionBlur, GaussianBlur, DirectionalBlur, Sharpen, Vignette, Glow, RadiantGlow, ChromaKey, FilmGrain, Pixelate,
    CameraShake, RgbSplit, Glitch, ZoomPunch, Flash, Vhs, RadialBlur, Mirror, Kaleidoscope, OutlineGlow,
    LensDistortion, Posterize, Invert, Letterbox, Crop, RemoveBackground,
}

const KINDS: [(&str, EffectKind); 26] = [
    ("motionBlur", EffectKind::MotionBlur), ("gaussianBlur", EffectKind::GaussianBlur),
    ("directionalBlur", EffectKind::DirectionalBlur), ("sharpen", EffectKind::Sharpen),
    ("vignette", EffectKind::Vignette), ("glow", EffectKind::Glow), ("radiantGlow", EffectKind::RadiantGlow),
    ("chromaKey", EffectKind::ChromaKey),
    ("filmGrain", EffectKind::FilmGrain), ("pixelate", EffectKind::Pixelate),
    ("cameraShake", EffectKind::CameraShake), ("rgbSplit", EffectKind::RgbSplit), ("glitch", EffectKind::Glitch),
    ("zoomPunch", EffectKind::ZoomPunch), ("flash", EffectKind::Flash), ("vhs", EffectKind::Vhs),
    ("radialBlur", EffectKind::RadialBlur), ("mirror", EffectKind::Mirror), ("kaleidoscope", EffectKind::Kaleidoscope),
    ("outlineGlow", EffectKind::OutlineGlow), ("lensDistortion", EffectKind::LensDistortion),
    ("posterize", EffectKind::Posterize), ("invert", EffectKind::Invert), ("letterbox", EffectKind::Letterbox),
    ("crop", EffectKind::Crop),
    ("removeBackground", EffectKind::RemoveBackground),
];

impl EffectKind {
    fn read(name: &str) -> Option<EffectKind> { KINDS.iter().find(|k| k.0 == name).map(|k| k.1) }

    pub fn raw(self) -> &'static str { KINDS.iter().find(|k| k.1 == self).map(|k| k.0).unwrap_or("") }

    pub fn parameters(self) -> &'static [EffectParameter] { effect_parameters(self.raw()).unwrap_or(&[]) }
}

/// An effect on a clip's picture; a clip's effects run in order.
#[derive(Clone, Debug, PartialEq)]
pub struct Effect {
    pub kind: EffectKind,
    pub enabled: bool,
    /// In the order of `kind.parameters()`.
    pub values: Vec<Animatable>,
}

impl Effect {
    /// None for an effect kind this app doesn't know (a newer iPad's): it is skipped, as the iPad skips
    /// `.unsupported`.
    pub fn read(v: &Value) -> Option<Effect> {
        let e: editor_core::Effect = lenient(serde_json::json!({"id": no_id(), "kind": v.get("kind")?}), v)?;
        let kind = EffectKind::read(&e.kind)?;
        // The core keeps every setting of the kind, a missing one at its default.
        let values = kind.parameters().iter()
            .map(|p| e.parameters.get(p.key).map_or(Animatable::constant(p.default), animatable)).collect();
        Some(Effect { kind, enabled: e.enabled, values })
    }

    /// A setting at a source time, inside its range; its default when unknown.
    pub fn value(&self, key: &str, t: Time) -> f64 {
        let params = self.kind.parameters();
        let Some(i) = params.iter().position(|p| p.key == key) else { return 0.0 };
        let p = &params[i];
        self.values[i].at(t, (p.min, p.max), p.default)
    }
}

// MARK: Blend modes and masks

/// How a clip's picture mixes with what is under it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum BlendMode {
    #[default]
    Normal,
    Multiply, Screen, Overlay, SoftLight, HardLight, Darken, Lighten, ColorDodge, ColorBurn,
    Difference, Exclusion, Add, Hue, Saturation, Color, Luminosity,
}

impl BlendMode {
    pub fn read(v: &Value) -> BlendMode {
        use core_masks::BlendMode as B;
        match serde_json::from_value::<B>(v.clone()).unwrap_or_default() {
            B::Normal => BlendMode::Normal, B::Multiply => BlendMode::Multiply, B::Screen => BlendMode::Screen,
            B::Overlay => BlendMode::Overlay, B::SoftLight => BlendMode::SoftLight, B::HardLight => BlendMode::HardLight,
            B::Darken => BlendMode::Darken, B::Lighten => BlendMode::Lighten, B::ColorDodge => BlendMode::ColorDodge,
            B::ColorBurn => BlendMode::ColorBurn, B::Difference => BlendMode::Difference, B::Exclusion => BlendMode::Exclusion,
            B::Add => BlendMode::Add, B::Hue => BlendMode::Hue, B::Saturation => BlendMode::Saturation,
            B::Color => BlendMode::Color, B::Luminosity => BlendMode::Luminosity,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskShape { Rectangle, Ellipse }

/// Cut (an ordinary mask), or blur / pixelate what it covers (a redaction).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskMode { Cut, Blur, Pixelate }

const fn p(m: MaskParameter) -> EffectParameter {
    EffectParameter { key: m.key(), min: m.range().0, max: m.range().1, default: m.default_value() }
}

/// A mask's animatable numbers, in the order of `Mask::values`: key, range, default (the core's `MaskParameter`).
pub const MASK_PARAMETERS: [EffectParameter; 8] = [
    p(MaskParameter::CenterX), p(MaskParameter::CenterY), p(MaskParameter::Width), p(MaskParameter::Height),
    p(MaskParameter::Rotation), p(MaskParameter::Feather), p(MaskParameter::Roundness), p(MaskParameter::Opacity),
];

/// A shape in the clip's own picture (it moves with the clip).
#[derive(Clone, Debug, PartialEq)]
pub struct Mask {
    pub shape: MaskShape,
    pub inverted: bool,
    pub mode: MaskMode,
    /// The blur's or the blocks' size for a redaction, 1…200 (pixels at a 1080-high frame).
    pub amount: f64,
    /// centerX, centerY, width, height, rotation, feather, roundness, opacity.
    pub values: [Animatable; 8],
}

/// A mask's numbers at one moment.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MaskAt {
    pub shape: MaskShape,
    pub inverted: bool,
    pub center_x: f64,
    pub center_y: f64,
    pub width: f64,
    pub height: f64,
    pub rotation: f64,
    pub feather: f64,
    pub roundness: f64,
    pub opacity: f64,
}

impl Mask {
    /// None for a mask that can't be read (it is drawn as if it weren't there).
    pub fn read(v: &Value) -> Option<Mask> {
        let m: core_masks::Mask = lenient(serde_json::json!({"id": no_id(), "shape": v.get("shape")?}), v)?;
        let shape = match m.shape { core_masks::MaskShape::Ellipse => MaskShape::Ellipse, core_masks::MaskShape::Rectangle => MaskShape::Rectangle };
        let mode = match m.mode {
            core_masks::MaskMode::Cut => MaskMode::Cut, core_masks::MaskMode::Blur => MaskMode::Blur,
            core_masks::MaskMode::Pixelate => MaskMode::Pixelate,
        };
        let (low, high) = core_masks::Mask::AMOUNT_RANGE;
        let amount = if m.amount.is_finite() { m.amount.clamp(low, high) } else { core_masks::Mask::DEFAULT_AMOUNT };
        let values = MaskParameter::ALL.map(|p| animatable(m.get(p)));
        Some(Mask { shape, inverted: m.inverted, mode, amount, values })
    }

    pub fn at(&self, t: Time) -> MaskAt {
        let v = |i: usize| {
            let p = &MASK_PARAMETERS[i];
            self.values[i].at(t, (p.min, p.max), p.default)
        };
        MaskAt { shape: self.shape, inverted: self.inverted, center_x: v(0), center_y: v(1), width: v(2), height: v(3),
                 rotation: v(4), feather: v(5), roundness: v(6), opacity: v(7) }
    }
}

// MARK: Titles

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TitleIn { None, Fade, Pop, ScaleUp, SlideUp, Bounce, Typewriter, WordPop, Karaoke, Punch, Snap, WordSnap }

impl TitleIn {
    pub fn is_per_word(self) -> bool {
        matches!(self, TitleIn::Typewriter | TitleIn::WordPop | TitleIn::Karaoke | TitleIn::Punch | TitleIn::WordSnap)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TitleOut { None, Fade, Pop, SlideDown }

/// How a title comes in and goes out (TitleAnimation).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TitleAnimation { pub in_style: TitleIn, pub out_style: TitleOut, pub in_duration: Time, pub out_duration: Time }

impl Default for TitleAnimation {
    fn default() -> Self {
        TitleAnimation { in_style: TitleIn::None, out_style: TitleOut::None, in_duration: Time::seconds(0.3),
                         out_duration: Time::seconds(0.2) }
    }
}

impl TitleAnimation {
    pub fn read(title: Option<&Value>) -> TitleAnimation {
        use editor_core::title::{TextAnimationStyle as In, TextOutStyle as Out};
        let base = serde_json::to_value(editor_core::TitleAnimation::default()).unwrap_or_default();
        let Some(a) = title.and_then(|t| t.get("animation"))
            .and_then(|a| lenient::<editor_core::TitleAnimation>(base, a)) else { return TitleAnimation::default() };
        let a = a.clamped();
        let in_style = match a.in_style {
            In::None => TitleIn::None, In::Fade => TitleIn::Fade, In::Pop => TitleIn::Pop, In::ScaleUp => TitleIn::ScaleUp,
            In::SlideUp => TitleIn::SlideUp, In::Bounce => TitleIn::Bounce, In::Typewriter => TitleIn::Typewriter,
            In::WordPop => TitleIn::WordPop, In::Karaoke => TitleIn::Karaoke, In::Punch => TitleIn::Punch,
            In::Snap => TitleIn::Snap, In::WordSnap => TitleIn::WordSnap,
        };
        let out_style = match a.out_style {
            Out::None => TitleOut::None, Out::Fade => TitleOut::Fade, Out::Pop => TitleOut::Pop, Out::SlideDown => TitleOut::SlideDown,
        };
        TitleAnimation { in_style, out_style, in_duration: a.in_duration, out_duration: a.out_duration }
    }
}

// MARK: The whole look

/// Everything about a clip's picture that is drawn beyond placing it: read once per clip.
#[derive(Clone, Debug, PartialEq)]
pub struct ClipLook {
    pub color: ColorAdjustment,
    pub effects: Vec<Effect>,
    pub keys: ClipKeys,
    pub blend: BlendMode,
    pub masks: Vec<Mask>,
    /// For title clips.
    pub title_animation: TitleAnimation,
    /// Whether the title has word timing (`words`) as many as its words; typewriter without it types over the
    /// in-time. Only the count is kept.
    pub title_word_count: usize,
    /// For a clip of an HDR file: how its picture is read (render/hdr.rs). Set by `with_hdr`; `read` leaves it out.
    pub hdr: Option<super::hdr::HdrSource>,
    /// Remove background's saved cutout, when the clip names one (analysis/subject_masks.rs). Set by `read_for`;
    /// `read` leaves it out.
    pub subject: Option<SubjectRef>,
}

/// Where a look's Remove background gets its matte; two looks are alike when they hold the same one.
#[derive(Clone)]
pub struct SubjectRef(pub std::sync::Arc<dyn super::effects::SubjectMatte + Send>);
impl PartialEq for SubjectRef {
    fn eq(&self, other: &Self) -> bool { std::sync::Arc::ptr_eq(&self.0, &other.0) }
}
impl std::fmt::Debug for SubjectRef {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "{:?}", self.0) }
}
impl SubjectRef {
    /// A clip's saved cutout, when it names one in the open project.
    pub fn for_clip(project: &editor_core::Project, clip: &Clip) -> Option<SubjectRef> {
        crate::analysis::subject_masks::ClipMatte::for_clip(project, clip).map(|m| SubjectRef(std::sync::Arc::new(m)))
    }
}

impl ClipLook {
    pub fn read(clip: &Clip) -> ClipLook {
        ClipLook {
            color: ColorAdjustment::read(&clip.color),
            effects: clip.effects.iter().filter_map(Effect::read).collect(),
            keys: ClipKeys::read(clip),
            blend: BlendMode::read(&clip.blend_mode),
            masks: clip.masks.iter().filter_map(Mask::read).collect(),
            title_animation: TitleAnimation::read(clip.title.as_ref()),
            title_word_count: clip.title.as_ref().and_then(|t| t.get("words")).and_then(Value::as_array).map_or(0, Vec::len),
            hdr: None,
            subject: None,
        }
    }

    /// `read`, with the clip's HDR picture brought into a project or export drawn in `output`.
    pub fn read_for(project: &editor_core::Project, clip: &Clip, output: editor_core::hdr::ProjectDynamicRange) -> ClipLook {
        let look = ClipLook::read(clip);
        ClipLook { hdr: super::hdr::HdrSource::for_clip(project, clip, output), subject: SubjectRef::for_clip(project, clip), ..look }
    }

    /// The first switched-on motion blur's shutter angle (degrees) at a source time; 0 for none.
    pub fn shutter_angle(&self, source_time: Time) -> f64 {
        self.effects.iter().find(|e| e.enabled && e.kind == EffectKind::MotionBlur)
            .map_or(0.0, |e| e.value("shutterAngle", source_time))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn animated_colour_is_taken_at_the_frame() {
        let second = Time::PER_SECOND;
        let c = ColorAdjustment::read(&json!({"exposure": 0.5, "keyframes": {"exposure": [
            {"time": 0, "value": 0, "easing": "linear"}, {"time": 2 * second, "value": 2, "easing": "linear"}]}}));
        assert!(!c.is_identity());
        assert_eq!(c.at(Time(0)).exposure, 0.0);
        assert!((c.at(Time(second)).exposure - 1.0).abs() < 1e-9);
        assert_eq!(c.at(Time(5 * second)).exposure, 2.0);
        assert!(c.at(Time(second)).animated.is_none());
        // Not animated: the same colour, not a copy.
        let plain = ColorAdjustment::read(&json!({"exposure": 0.5}));
        assert!(matches!(plain.at(Time(second)), std::borrow::Cow::Borrowed(_)));
    }

    #[test]
    fn a_new_clip_has_no_look() {
        let clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        let look = ClipLook::read(&clip);
        assert!(look.color.is_identity());
        assert!(look.color.is_basic_only());
        assert!(look.effects.is_empty() && look.masks.is_empty());
        assert_eq!(look.blend, BlendMode::Normal);
        assert_eq!(look.title_animation, TitleAnimation::default());
        // An empty object reads as the identity too.
        assert!(ColorAdjustment::read(&json!({})).is_identity());
    }

    #[test]
    fn colour_reads_with_defaults_and_ranges() {
        let c = ColorAdjustment::read(&json!({"exposure": 9, "contrast": "x", "saturation": 0.5, "tint": -4,
            "lut": {"id": "builtin.warmFilm", "name": "Warm film", "intensity": 0.5},
            "grade": {"lift": {"red": 0.2, "green": 0, "blue": 0, "luma": 3},
                      "curves": {"luma": {"points": [{"x": 1, "y": 1}, {"x": 0, "y": 0.1}, {"x": 0, "y": 0.2}]},
                                 "hueVsSaturation": {"points": [{"x": 1, "y": 5}]}},
                      "secondary": {"hue": -30, "saturationLow": 0.9, "saturationHigh": 0.2, "brightness": 0.1},
                      "match": {"source": {"mean": [50, 0, 0], "deviation": [10, 5, 5]},
                                "target": {"mean": [60, 2, 2], "deviation": [12, 5, 5]}, "strength": 0.7,
                                "matchesLightness": false}}}));
        assert_eq!((c.exposure, c.contrast, c.saturation, c.tint), (3.0, 1.0, 0.5, -1.0));
        let lut = c.lut.clone().unwrap();
        assert_eq!((lut.id.as_str(), lut.intensity), ("builtin.warmFilm", 0.5));
        assert_eq!(lut.intensity_at(Time::ZERO), 0.5);
        assert_eq!(c.grade.lift, Wheel { red: 0.2, green: 0.0, blue: 0.0, luma: 1.0 });
        assert_eq!(c.grade.curves.luma.points, vec![(0.0, 0.2), (1.0, 1.0)]);
        // A hue point at 1 is the same hue as 0.
        assert_eq!(c.grade.curves.hue_vs_saturation.points, vec![(0.0, 2.0)]);
        let s = c.grade.secondaries[0];
        assert_eq!((s.hue, s.saturation_low, s.saturation_high), (330.0, 0.2, 0.9));
        let m = c.grade.color_match.unwrap();
        assert_eq!((m.strength, m.matches_lightness, m.target.mean[0]), (0.7, false, 60.0));
        assert!(!c.is_basic_only());
    }

    #[test]
    fn curves_identity() {
        assert!(ToneCurve { points: vec![(0.0, 0.0), (1.0, 1.0)] }.is_identity());
        assert!(!ToneCurve { points: vec![(0.0, 0.1), (1.0, 1.0)] }.is_identity());
        assert!(HueCurve { points: vec![(0.2, 1.0)] }.is_identity());
        assert!(!HueCurve { points: vec![(0.2, 1.2)] }.is_identity());
    }

    #[test]
    fn effects_masks_and_blend_modes() {
        let e = Effect::read(&json!({"id": "A", "kind": "gaussianBlur", "enabled": false,
                                     "parameters": {"radius": {"value": 500, "keyframes": []}}})).unwrap();
        assert!(!e.enabled);
        assert_eq!(e.value("radius", Time::ZERO), 100.0);
        assert_eq!(e.value("nothing", Time::ZERO), 0.0);
        let e = Effect::read(&json!({"kind": "chromaKey"})).unwrap();
        assert_eq!(e.value("hue", Time::ZERO), 120.0);
        assert!(e.enabled);
        assert!(Effect::read(&json!({"kind": "sparkles"})).is_none());
        // The gaming kinds, with the core's settings and defaults.
        let vhs = Effect::read(&json!({"kind": "vhs"})).unwrap();
        assert_eq!((vhs.kind, vhs.value("lines", Time::ZERO), vhs.value("bleed", Time::ZERO)), (EffectKind::Vhs, 270.0, 4.0));
        for (name, _) in editor_core::effects::EFFECT_KINDS {
            let e = Effect::read(&json!({"kind": name})).unwrap();
            assert_eq!(e.kind.raw(), *name);
            assert_eq!(e.values.len(), e.kind.parameters().len());
        }

        let m = Mask::read(&json!({"id": "B", "shape": "ellipse", "inverted": true, "mode": "pixelate",
                                   "width": {"value": 9, "keyframes": []}})).unwrap();
        let at = m.at(Time::ZERO);
        assert_eq!((at.shape, at.inverted, at.width, at.height, at.feather, at.opacity),
                   (MaskShape::Ellipse, true, 4.0, 0.5, 20.0, 1.0));
        assert_eq!((m.mode, m.amount), (MaskMode::Pixelate, 40.0));
        assert!(Mask::read(&json!({"shape": "star"})).is_none());

        assert_eq!(BlendMode::read(&json!("colorDodge")), BlendMode::ColorDodge);
        assert_eq!(BlendMode::read(&json!("luminosity")), BlendMode::Luminosity);
        assert_eq!(BlendMode::read(&json!("newMode")), BlendMode::Normal);
    }

    #[test]
    fn title_animation() {
        let a = TitleAnimation::read(Some(&json!({"animation": {"inStyle": "pop", "outStyle": "slideDown",
            "inDuration": Time::seconds(50.0).0}})));
        assert_eq!((a.in_style, a.out_style, a.in_duration, a.out_duration),
                   (TitleIn::Pop, TitleOut::SlideDown, Time::seconds(10.0), Time::seconds(0.2)));
        assert!(TitleIn::Karaoke.is_per_word() && !TitleIn::Bounce.is_per_word());
    }

    #[test]
    fn motion_blur_shutter() {
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.effects.push(json!({"kind": "motionBlur", "enabled": false}));
        assert_eq!(ClipLook::read(&clip).shutter_angle(Time::ZERO), 0.0);
        clip.effects.push(json!({"kind": "motionBlur", "parameters": {"shutterAngle": {"value": 90, "keyframes": []}}}));
        assert_eq!(ClipLook::read(&clip).shutter_angle(Time::ZERO), 90.0);
    }
}
