//! A clip's look, read from the JSON the project keeps it in (the Rust model leaves these as `serde_json::Value`s):
//! colour correction and grade (Looks.swift, ColorGrade.swift), effects (Effects.swift), blend mode and masks
//! (Masks.swift, Tracking.swift's mask modes) and a title's animation (TitleAnimation.swift). Every field that is
//! missing, isn't a number or is out of range gets the iPad's default or is kept in range, so an odd file never
//! stops an export.

use super::keyframes::{read_keys, Animatable, ClipKeys, Keyframe};
use editor_core::effects::{effect_parameters, EffectParameter};
use editor_core::{Clip, Time};
use serde_json::Value;

fn num(v: &Value, key: &str, default: f64) -> f64 {
    v.get(key).and_then(Value::as_f64).filter(|n| n.is_finite()).unwrap_or(default)
}
fn ranged(v: &Value, key: &str, low: f64, high: f64, default: f64) -> f64 { num(v, key, default).clamp(low, high) }
fn flag(v: &Value, key: &str) -> bool { v.get(key).and_then(Value::as_bool).unwrap_or(false) }
fn present(v: &Value, key: &str) -> Option<Value> { v.get(key).filter(|x| !x.is_null()).cloned() }

// MARK: Colour

/// One colour wheel (lift, gamma or gain): pushes of each channel and of all three, each −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Wheel { pub red: f64, pub green: f64, pub blue: f64, pub luma: f64 }

impl Wheel {
    fn read(v: Option<&Value>) -> Wheel {
        let Some(v) = v else { return Wheel::default() };
        let c = |k| ranged(v, k, -1.0, 1.0, 0.0);
        Wheel { red: c("red"), green: c("green"), blue: c("blue"), luma: c("luma") }
    }
    pub fn is_neutral(&self) -> bool { *self == Wheel::default() }
    /// The push of each channel, the luma included.
    pub fn offsets(&self) -> [f64; 3] { [self.red + self.luma, self.green + self.luma, self.blue + self.luma] }
}

/// Curve points, sorted by x with no x twice (the later wins), inside their ranges, at most 16.
fn read_points(v: Option<&Value>, y_high: f64, hue: bool) -> Vec<(f64, f64)> {
    let list = v.and_then(|c| c.get("points")).and_then(Value::as_array).cloned().unwrap_or_default();
    let mut kept: Vec<(f64, f64)> = list.iter().filter_map(|p| {
        let (x, y) = (p.get("x")?.as_f64()?, p.get("y")?.as_f64()?);
        if !x.is_finite() || !y.is_finite() { return None; }
        let mut x = x.clamp(0.0, 1.0);
        if hue && x >= 1.0 { x = 0.0; }
        Some((x, y.clamp(0.0, y_high)))
    }).collect();
    kept.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut out: Vec<(f64, f64)> = vec![];
    for p in kept {
        match out.last_mut() {
            Some(last) if last.0 == p.0 => *last = p,
            _ => out.push(p),
        }
    }
    out.truncate(16);
    out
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

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Curves {
    pub luma: ToneCurve,
    pub red: ToneCurve,
    pub green: ToneCurve,
    pub blue: ToneCurve,
    pub hue_vs_saturation: HueCurve,
}

impl Curves {
    fn read(v: Option<&Value>) -> Curves {
        let Some(v) = v else { return Curves::default() };
        let tone = |k| ToneCurve { points: read_points(v.get(k), 1.0, false) };
        Curves { luma: tone("luma"), red: tone("red"), green: tone("green"), blue: tone("blue"),
                 hue_vs_saturation: HueCurve { points: read_points(v.get("hueVsSaturation"), 2.0, true) } }
    }
    pub fn channels_identity(&self) -> bool { self.red.is_identity() && self.green.is_identity() && self.blue.is_identity() }
    pub fn is_identity(&self) -> bool {
        self.luma.is_identity() && self.channels_identity() && self.hue_vs_saturation.is_identity()
    }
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
}

impl Default for Secondary {
    fn default() -> Self {
        Secondary { hue: 30.0, hue_range: 25.0, hue_softness: 20.0, saturation_low: 0.1, saturation_high: 1.0,
                    saturation_softness: 0.1, luma_low: 0.0, luma_high: 1.0, luma_softness: 0.1, invert: false,
                    hue_shift: 0.0, saturation: 1.0, brightness: 0.0, show_mask: false }
    }
}

impl Secondary {
    fn read(v: &Value) -> Secondary {
        let d = Secondary::default();
        let hue = num(v, "hue", d.hue);
        let mut s = Secondary {
            hue: hue - 360.0 * (hue / 360.0).floor(),
            hue_range: ranged(v, "hueRange", 0.0, 180.0, d.hue_range),
            hue_softness: ranged(v, "hueSoftness", 0.0, 180.0, d.hue_softness),
            saturation_low: ranged(v, "saturationLow", 0.0, 1.0, d.saturation_low),
            saturation_high: ranged(v, "saturationHigh", 0.0, 1.0, d.saturation_high),
            saturation_softness: ranged(v, "saturationSoftness", 0.0, 1.0, d.saturation_softness),
            luma_low: ranged(v, "lumaLow", 0.0, 1.0, d.luma_low),
            luma_high: ranged(v, "lumaHigh", 0.0, 1.0, d.luma_high),
            luma_softness: ranged(v, "lumaSoftness", 0.0, 1.0, d.luma_softness),
            invert: flag(v, "invert"),
            hue_shift: ranged(v, "hueShift", -180.0, 180.0, 0.0),
            saturation: ranged(v, "saturation", 0.0, 2.0, 1.0),
            brightness: ranged(v, "brightness", -1.0, 1.0, 0.0),
            show_mask: flag(v, "showMask"),
        };
        if s.saturation_low > s.saturation_high { std::mem::swap(&mut s.saturation_low, &mut s.saturation_high); }
        if s.luma_low > s.luma_high { std::mem::swap(&mut s.luma_low, &mut s.luma_high); }
        s
    }
    /// Whether it changes the picture at all.
    pub fn is_identity(&self) -> bool {
        !self.show_mask && self.hue_shift == 0.0 && self.saturation == 1.0 && self.brightness == 0.0
    }
}

/// A picture's colour in Lab: each channel's mean and spread.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LabStats { pub mean: [f64; 3], pub deviation: [f64; 3] }

/// "Match to": this clip's Lab statistics moved onto a reference frame's (Reinhard's colour transfer).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ColorMatch { pub source: LabStats, pub target: LabStats, pub strength: f64, pub matches_lightness: bool }

fn triple(v: Option<&Value>) -> Option<[f64; 3]> {
    let a = v?.as_array()?;
    if a.len() != 3 { return None; }
    let n = |i: usize| a[i].as_f64().filter(|x| x.is_finite());
    Some([n(0)?, n(1)?, n(2)?])
}

impl ColorMatch {
    fn read(v: &Value) -> Option<ColorMatch> {
        let stats = |s: &Value| Some(LabStats { mean: triple(s.get("mean"))?, deviation: triple(s.get("deviation"))? });
        Some(ColorMatch {
            source: stats(v.get("source")?)?,
            target: stats(v.get("target")?)?,
            strength: ranged(v, "strength", 0.0, 1.0, 1.0),
            matches_lightness: v.get("matchesLightness").and_then(Value::as_bool).unwrap_or(true),
        })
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

/// Lumetri-style grading after the basic correction: match, look, curves, wheels, secondary.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Grade {
    pub color_match: Option<ColorMatch>,
    pub curves: Curves,
    pub lift: Wheel,
    pub gamma: Wheel,
    pub gain: Wheel,
    pub secondary: Option<Secondary>,
}

impl Grade {
    pub fn wheels_neutral(&self) -> bool { self.lift.is_neutral() && self.gamma.is_neutral() && self.gain.is_neutral() }
    pub fn is_identity(&self) -> bool {
        self.color_match.is_none() && self.curves.is_identity() && self.wheels_neutral()
            && self.secondary.is_none_or(|s| s.is_identity())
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
}

impl Default for ColorAdjustment {
    fn default() -> Self {
        ColorAdjustment { exposure: 0.0, contrast: 1.0, saturation: 1.0, temperature: 0.0, tint: 0.0, lut: None,
                          grade: Grade::default() }
    }
}

impl ColorAdjustment {
    pub fn read(v: &Value) -> ColorAdjustment {
        let lut = v.get("lut").and_then(|l| {
            let id = l.get("id")?.as_str()?.to_string();
            Some(LutRef { id, intensity: ranged(l, "intensity", 0.0, 1.0, 1.0),
                          intensity_keys: read_keys(l.get("intensityKeyframes")) })
        });
        let g = v.get("grade").cloned().unwrap_or(Value::Null);
        let grade = Grade {
            color_match: present(&g, "match").and_then(|m| ColorMatch::read(&m)),
            curves: Curves::read(g.get("curves")),
            lift: Wheel::read(g.get("lift")),
            gamma: Wheel::read(g.get("gamma")),
            gain: Wheel::read(g.get("gain")),
            secondary: present(&g, "secondary").map(|s| Secondary::read(&s)),
        };
        ColorAdjustment {
            exposure: ranged(v, "exposure", -3.0, 3.0, 0.0),
            contrast: ranged(v, "contrast", 0.0, 2.0, 1.0),
            saturation: ranged(v, "saturation", 0.0, 2.0, 1.0),
            temperature: ranged(v, "temperature", -1.0, 1.0, 0.0),
            tint: ranged(v, "tint", -1.0, 1.0, 0.0),
            lut,
            grade,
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
    MotionBlur, GaussianBlur, DirectionalBlur, Sharpen, Vignette, Glow, ChromaKey, FilmGrain, Pixelate,
    CameraShake, RgbSplit, Glitch, ZoomPunch, Flash, Vhs, RadialBlur, Mirror, Kaleidoscope, OutlineGlow,
    LensDistortion, Posterize, Invert, Letterbox, RemoveBackground,
}

const KINDS: [(&str, EffectKind); 24] = [
    ("motionBlur", EffectKind::MotionBlur), ("gaussianBlur", EffectKind::GaussianBlur),
    ("directionalBlur", EffectKind::DirectionalBlur), ("sharpen", EffectKind::Sharpen),
    ("vignette", EffectKind::Vignette), ("glow", EffectKind::Glow), ("chromaKey", EffectKind::ChromaKey),
    ("filmGrain", EffectKind::FilmGrain), ("pixelate", EffectKind::Pixelate),
    ("cameraShake", EffectKind::CameraShake), ("rgbSplit", EffectKind::RgbSplit), ("glitch", EffectKind::Glitch),
    ("zoomPunch", EffectKind::ZoomPunch), ("flash", EffectKind::Flash), ("vhs", EffectKind::Vhs),
    ("radialBlur", EffectKind::RadialBlur), ("mirror", EffectKind::Mirror), ("kaleidoscope", EffectKind::Kaleidoscope),
    ("outlineGlow", EffectKind::OutlineGlow), ("lensDistortion", EffectKind::LensDistortion),
    ("posterize", EffectKind::Posterize), ("invert", EffectKind::Invert), ("letterbox", EffectKind::Letterbox),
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
        let kind = EffectKind::read(v.get("kind")?.as_str()?)?;
        let saved = v.get("parameters");
        let values = kind.parameters().iter()
            .map(|p| Animatable::read(saved.and_then(|s| s.get(p.key)), p.default)).collect();
        Some(Effect { kind, enabled: v.get("enabled").and_then(Value::as_bool).unwrap_or(true), values })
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
        match v.as_str().unwrap_or("normal") {
            "multiply" => BlendMode::Multiply,
            "screen" => BlendMode::Screen,
            "overlay" => BlendMode::Overlay,
            "softLight" => BlendMode::SoftLight,
            "hardLight" => BlendMode::HardLight,
            "darken" => BlendMode::Darken,
            "lighten" => BlendMode::Lighten,
            "colorDodge" => BlendMode::ColorDodge,
            "colorBurn" => BlendMode::ColorBurn,
            "difference" => BlendMode::Difference,
            "exclusion" => BlendMode::Exclusion,
            "add" => BlendMode::Add,
            "hue" => BlendMode::Hue,
            "saturation" => BlendMode::Saturation,
            "color" => BlendMode::Color,
            "luminosity" => BlendMode::Luminosity,
            _ => BlendMode::Normal,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskShape { Rectangle, Ellipse }

/// Cut (an ordinary mask), or blur / pixelate what it covers (a redaction).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MaskMode { Cut, Blur, Pixelate }

const fn p(key: &'static str, min: f64, max: f64, default: f64) -> EffectParameter { EffectParameter { key, min, max, default } }

/// A mask's animatable numbers, in the order of `Mask::values`: key, range, default.
pub const MASK_PARAMETERS: [EffectParameter; 8] = [
    p("centerX", -2.0, 2.0, 0.0), p("centerY", -2.0, 2.0, 0.0), p("width", 0.0, 4.0, 0.5), p("height", 0.0, 4.0, 0.5),
    p("rotation", -36_000.0, 36_000.0, 0.0), p("feather", 0.0, 500.0, 20.0), p("roundness", 0.0, 1.0, 0.0),
    p("opacity", 0.0, 1.0, 1.0),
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
    pub fn read(v: &Value) -> Option<Mask> {
        let shape = match v.get("shape")?.as_str()? {
            "ellipse" => MaskShape::Ellipse,
            "rectangle" => MaskShape::Rectangle,
            _ => return None,
        };
        let mode = match v.get("mode").and_then(Value::as_str) {
            Some("blur") => MaskMode::Blur,
            Some("pixelate") => MaskMode::Pixelate,
            _ => MaskMode::Cut,
        };
        let values = MASK_PARAMETERS.each_ref().map(|p| Animatable::read(v.get(p.key), p.default));
        Some(Mask { shape, inverted: flag(v, "inverted"), mode, amount: ranged(v, "amount", 1.0, 200.0, 40.0), values })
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
pub enum TitleIn { None, Fade, Pop, ScaleUp, SlideUp, Bounce, Typewriter, WordPop, Karaoke, Punch }

impl TitleIn {
    pub fn is_per_word(self) -> bool { matches!(self, TitleIn::Typewriter | TitleIn::WordPop | TitleIn::Karaoke | TitleIn::Punch) }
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
        let d = TitleAnimation::default();
        let Some(a) = title.and_then(|t| t.get("animation")) else { return d };
        let in_style = match a.get("inStyle").and_then(Value::as_str) {
            Some("fade") => TitleIn::Fade,
            Some("pop") => TitleIn::Pop,
            Some("scaleUp") => TitleIn::ScaleUp,
            Some("slideUp") => TitleIn::SlideUp,
            Some("bounce") => TitleIn::Bounce,
            Some("typewriter") => TitleIn::Typewriter,
            Some("wordPop") => TitleIn::WordPop,
            Some("karaoke") => TitleIn::Karaoke,
            Some("punch") => TitleIn::Punch,
            _ => TitleIn::None,
        };
        let out_style = match a.get("outStyle").and_then(Value::as_str) {
            Some("fade") => TitleOut::Fade,
            Some("pop") => TitleOut::Pop,
            Some("slideDown") => TitleOut::SlideDown,
            _ => TitleOut::None,
        };
        let ten = Time::seconds(10.0);
        let time = |k: &str, d: Time| a.get(k).and_then(Value::as_i64).map(Time).unwrap_or(d).clamped(Time::ZERO, ten);
        TitleAnimation { in_style, out_style, in_duration: time("inDuration", d.in_duration),
                         out_duration: time("outDuration", d.out_duration) }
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
        }
    }

    /// `read`, with the clip's HDR picture brought into a project or export drawn in `output`.
    pub fn read_for(project: &editor_core::Project, clip: &Clip, output: editor_core::hdr::ProjectDynamicRange) -> ClipLook {
        ClipLook { hdr: super::hdr::HdrSource::for_clip(project, clip, output), ..ClipLook::read(clip) }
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
        let s = c.grade.secondary.unwrap();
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
