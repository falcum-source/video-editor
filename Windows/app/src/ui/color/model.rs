//! A clip's colour (`clip.color`) as the Swift core has it (ColorAdjustment in Looks.swift, ColorGrade.swift,
//! BuiltInLooks.swift), read from and written back to the project's JSON exactly as Swift writes it, values kept in
//! range the way Swift's `clamped()` keeps them. Also the colour edits of ColorEdits.swift (the look's intensity
//! and its keyframes), each a change to one clip that the screen makes one undo step.

use crate::editor::looks::{self, Keyframe};
use crate::scopes::analysis::{hsv_of, hue_color, luma, LabStats};
use editor_core::{Clip, Easing, EditError, Id, Project, Time};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

type EditResult<T> = Result<T, EditError>;

fn zero() -> f64 { 0.0 }
fn one() -> f64 { 1.0 }
fn finite(v: f64, low: f64, high: f64, normal: f64) -> f64 { if v.is_finite() { v.clamp(low, high) } else { normal } }

// MARK: The basic correction and what comes after it

/// A clip's colour correction. The default changes nothing.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ColorAdjustment {
    /// Stops of light, −3…3.
    #[serde(default = "zero")]
    pub exposure: f64,
    /// 0…2, 1 unchanged.
    #[serde(default = "one")]
    pub contrast: f64,
    /// 0 (grey)…2, 1 unchanged.
    #[serde(default = "one")]
    pub saturation: f64,
    /// −1 (cooler, bluer)…1 (warmer).
    #[serde(default = "zero")]
    pub temperature: f64,
    /// −1 (greener)…1 (more magenta).
    #[serde(default = "zero")]
    pub tint: f64,
    /// A creative look (a `.cube` table or a built-in look), applied after the basic correction.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lut: Option<LutReference>,
    /// Swift writes the grade only when it isn't exactly the identity.
    #[serde(default, skip_serializing_if = "ColorGrade::is_default")]
    pub grade: ColorGrade,
    /// Anything a newer iPad version keeps here: written back as it was read.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for ColorAdjustment {
    fn default() -> Self {
        ColorAdjustment { exposure: 0.0, contrast: 1.0, saturation: 1.0, temperature: 0.0, tint: 0.0, lut: None,
                          grade: ColorGrade::default(), extra: Map::new() }
    }
}

impl ColorAdjustment {
    /// A clip's colour; what can't be read (a damaged file) is taken as no colour change.
    pub fn read(v: &Value) -> ColorAdjustment { serde_json::from_value(v.clone()).unwrap_or_default() }
    pub fn of(clip: &Clip) -> ColorAdjustment { ColorAdjustment::read(&clip.color) }
    pub fn encode(&self) -> Value { serde_json::to_value(self).unwrap_or(Value::Null) }

    /// The basic correction at its defaults (the look and the grade aside).
    pub fn basic_is_default(&self) -> bool {
        let d = ColorAdjustment::default();
        [self.exposure, self.contrast, self.saturation, self.temperature, self.tint] == [d.exposure, d.contrast, d.saturation, d.temperature, d.tint]
    }

    pub fn clamped(&self) -> ColorAdjustment {
        ColorAdjustment {
            exposure: finite(self.exposure, -3.0, 3.0, 0.0),
            contrast: finite(self.contrast, 0.0, 2.0, 1.0),
            saturation: finite(self.saturation, 0.0, 2.0, 1.0),
            temperature: finite(self.temperature, -1.0, 1.0, 0.0),
            tint: finite(self.tint, -1.0, 1.0, 0.0),
            lut: self.lut.as_ref().map(LutReference::clamped),
            grade: self.grade.clamped(),
            extra: self.extra.clone(),
        }
    }
}

/// One colour wheel (lift, gamma or gain): a push of each channel and of all three together, each −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ColorWheel {
    #[serde(default)]
    pub red: f64,
    #[serde(default)]
    pub green: f64,
    #[serde(default)]
    pub blue: f64,
    /// Added to all three channels.
    #[serde(default)]
    pub luma: f64,
}

impl ColorWheel {
    pub fn is_neutral(&self) -> bool { *self == ColorWheel::default() }

    /// A puck position: towards a hue (degrees, 0 red, 120 green, 240 blue) by a strength (0 centre … 1 edge), with
    /// the brightness slider. The colour push keeps luma as it is, so moving the puck only changes the colour.
    pub fn from_puck(hue: f64, strength: f64, luma_value: f64) -> ColorWheel {
        let s = if strength.is_finite() { strength } else { 0.0 }.clamp(0.0, 1.0);
        let full = hue_color(hue);
        let y = luma(full);
        // The scale makes the edge of the wheel a strong but usable push.
        let push = full.map(|v| (v - y) * (0.5 * s));
        ColorWheel { red: push[0], green: push[1], blue: push[2], luma: luma_value }
    }

    /// Where the puck is: the hue it pushes towards (degrees) and how far (0…1, as `from_puck`).
    pub fn puck(&self) -> (f64, f64) {
        let c = [self.red, self.green, self.blue];
        let y = luma(c);
        let chroma = c.map(|v| v - y);
        let low = chroma[0].min(chroma[1]).min(chroma[2]);
        let (h, _, _) = hsv_of(chroma.map(|v| v - low));
        let full = hue_color(h);
        let fy = luma(full);
        let length = chroma.iter().map(|v| v * v).sum::<f64>().sqrt();
        let full_length = full.iter().map(|v| (v - fy) * (v - fy)).sum::<f64>().sqrt() * 0.5;
        (h, if full_length > 0.0 { (length / full_length).min(1.0) } else { 0.0 })
    }

    fn clamped(&self) -> ColorWheel {
        let c = |v: f64| finite(v, -1.0, 1.0, 0.0);
        ColorWheel { red: c(self.red), green: c(self.green), blue: c(self.blue), luma: c(self.luma) }
    }
}

/// A point of a curve, both 0…1 (hue vs saturation: y 0…2).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct CurvePoint { pub x: f64, pub y: f64 }

/// The most points a curve keeps.
pub const MAX_POINTS: usize = 16;

/// A tone curve through control points: input across, output up. No points (or only the two corners): unchanged.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ToneCurve {
    #[serde(default)]
    pub points: Vec<CurvePoint>,
}

impl ToneCurve {
    pub fn is_identity(&self) -> bool {
        self.points.is_empty() || self.points == [CurvePoint { x: 0.0, y: 0.0 }, CurvePoint { x: 1.0, y: 1.0 }]
    }
    pub fn value(&self, x: f64) -> f64 {
        if self.is_identity() { return x; }
        MonotoneCubic::new(self.points.iter().map(|p| (p.x, p.y)).collect()).value(x)
    }
    fn clamped(&self) -> ToneCurve { ToneCurve { points: tidy(&self.points, (0.0, 1.0), false) } }
}

/// Hue vs saturation: x is the hue in turns (0…1, wrapping round), y the saturation's multiplier 0…2.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct HueCurve {
    #[serde(default)]
    pub points: Vec<CurvePoint>,
}

impl HueCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.y == 1.0) }
    pub fn value(&self, hue: f64) -> f64 {
        if self.is_identity() { return 1.0; }
        if self.points.len() == 1 { return self.points[0].y; }
        let h = hue - hue.floor();
        // One turn of points each side, so the spline runs smoothly across red.
        let ring = [-1.0, 0.0, 1.0].iter().flat_map(|&k| self.points.iter().map(move |p| (p.x + k, p.y))).collect();
        MonotoneCubic::new(ring).value(h)
    }
    fn clamped(&self) -> HueCurve {
        // Points at x = 1 are the same hue as x = 0.
        let wrapped: Vec<CurvePoint> = self.points.iter().map(|p| CurvePoint { x: if p.x == 1.0 { 0.0 } else { p.x }, y: p.y }).collect();
        HueCurve { points: tidy(&wrapped, (0.0, 2.0), true) }
    }
}

/// Sorted, inside the ranges, finite, at most `MAX_POINTS`; of points at the same x the later one in the list wins.
fn tidy(points: &[CurvePoint], (y_low, y_high): (f64, f64), x_below_one: bool) -> Vec<CurvePoint> {
    let mut kept: Vec<CurvePoint> = points.iter().filter(|p| p.x.is_finite() && p.y.is_finite()).map(|p| {
        let mut x = p.x.clamp(0.0, 1.0);
        if x_below_one && x >= 1.0 { x = 0.0; }
        CurvePoint { x, y: p.y.clamp(y_low, y_high) }
    }).collect();
    // Stable, as Swift's sort by (x, place in the list).
    kept.sort_by(|a, b| a.x.total_cmp(&b.x));
    let mut out: Vec<CurvePoint> = vec![];
    for p in kept {
        match out.last_mut() {
            Some(last) if last.x == p.x => *last = p,
            _ => out.push(p),
        }
    }
    out.truncate(MAX_POINTS);
    out
}

/// Monotone cubic Hermite interpolation (Fritsch–Carlson): through every point, never overshooting between two.
struct MonotoneCubic { xs: Vec<f64>, ys: Vec<f64>, tangents: Vec<f64> }

impl MonotoneCubic {
    fn new(points: Vec<(f64, f64)>) -> MonotoneCubic {
        let xs: Vec<f64> = points.iter().map(|p| p.0).collect();
        let ys: Vec<f64> = points.iter().map(|p| p.1).collect();
        let n = xs.len();
        if n < 2 { return MonotoneCubic { xs, ys, tangents: vec![0.0; n] }; }
        let slopes: Vec<f64> = (0..n - 1).map(|i| {
            let dx = xs[i + 1] - xs[i];
            if dx > 0.0 { (ys[i + 1] - ys[i]) / dx } else { 0.0 }
        }).collect();
        let mut m = vec![0.0; n];
        m[0] = slopes[0];
        m[n - 1] = slopes[n - 2];
        for i in 1..n - 1 {
            // A point at a peak or a trough is flat, so the curve doesn't swing past it.
            m[i] = if slopes[i - 1] * slopes[i] <= 0.0 { 0.0 } else { (slopes[i - 1] + slopes[i]) / 2.0 };
        }
        for i in 0..n - 1 {
            if slopes[i] == 0.0 { m[i] = 0.0; m[i + 1] = 0.0; continue; }
            let (a, b) = (m[i] / slopes[i], m[i + 1] / slopes[i]);
            let s = a * a + b * b;
            if s > 9.0 {
                let t = 3.0 / s.sqrt();
                m[i] = t * a * slopes[i];
                m[i + 1] = t * b * slopes[i];
            }
        }
        MonotoneCubic { xs, ys, tangents: m }
    }

    fn value(&self, x: f64) -> f64 {
        let (Some(&first), Some(&last)) = (self.xs.first(), self.xs.last()) else { return x };
        if self.xs.len() == 1 || x <= first { return self.ys[0]; }
        if x >= last { return self.ys[self.ys.len() - 1]; }
        let (mut low, mut high) = (0, self.xs.len() - 1);
        while high - low > 1 {
            let mid = (low + high) / 2;
            if self.xs[mid] <= x { low = mid } else { high = mid }
        }
        let h = self.xs[high] - self.xs[low];
        if h <= 0.0 { return self.ys[high]; }
        let t = (x - self.xs[low]) / h;
        let (t2, t3) = (t * t, t * t * t);
        (2.0 * t3 - 3.0 * t2 + 1.0) * self.ys[low] + (t3 - 2.0 * t2 + t) * h * self.tangents[low]
            + (-2.0 * t3 + 3.0 * t2) * self.ys[high] + (t3 - t2) * h * self.tangents[high]
    }
}

/// The curves section: a luma curve, one curve per channel and hue vs saturation.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorCurves {
    #[serde(default)]
    pub luma: ToneCurve,
    #[serde(default)]
    pub red: ToneCurve,
    #[serde(default)]
    pub green: ToneCurve,
    #[serde(default)]
    pub blue: ToneCurve,
    #[serde(default)]
    pub hue_vs_saturation: HueCurve,
}

impl ColorCurves {
    pub fn is_identity(&self) -> bool {
        self.luma.is_identity() && self.red.is_identity() && self.green.is_identity() && self.blue.is_identity()
            && self.hue_vs_saturation.is_identity()
    }
    fn clamped(&self) -> ColorCurves {
        ColorCurves { luma: self.luma.clamped(), red: self.red.clamped(), green: self.green.clamped(),
                      blue: self.blue.clamped(), hue_vs_saturation: self.hue_vs_saturation.clamped() }
    }
}

/// A colour range picked by hue, saturation and luma, with soft edges, and a change made only inside it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HslSecondary {
    /// The picked hue's centre, degrees.
    pub hue: f64,
    /// How far either side of the centre is fully picked, degrees 0…180.
    pub hue_range: f64,
    /// How far beyond that it fades out, degrees 0…180.
    pub hue_softness: f64,
    pub saturation_low: f64,
    pub saturation_high: f64,
    pub saturation_softness: f64,
    pub luma_low: f64,
    pub luma_high: f64,
    pub luma_softness: f64,
    /// Changes everything except the picked range.
    pub invert: bool,
    /// Turns hues inside the range, degrees −180…180.
    pub hue_shift: f64,
    /// Multiplies saturation inside the range, 0…2.
    pub saturation: f64,
    /// Added to the brightness inside the range, −1…1.
    pub brightness: f64,
    /// Shows the picked range (in colour, the rest grey) instead of the change. It shows in exports too.
    pub show_mask: bool,
}

impl Default for HslSecondary {
    fn default() -> Self {
        HslSecondary {
            hue: 30.0, hue_range: 25.0, hue_softness: 20.0, saturation_low: 0.1, saturation_high: 1.0,
            saturation_softness: 0.1, luma_low: 0.0, luma_high: 1.0, luma_softness: 0.1, invert: false, hue_shift: 0.0,
            saturation: 1.0, brightness: 0.0, show_mask: false,
        }
    }
}

impl HslSecondary {
    pub fn is_identity(&self) -> bool { !self.show_mask && self.hue_shift == 0.0 && self.saturation == 1.0 && self.brightness == 0.0 }

    fn clamped(&self) -> HslSecondary {
        let mut s = *self;
        s.hue = if self.hue.is_finite() { self.hue - 360.0 * (self.hue / 360.0).floor() } else { 30.0 };
        s.hue_range = finite(self.hue_range, 0.0, 180.0, 25.0);
        s.hue_softness = finite(self.hue_softness, 0.0, 180.0, 20.0);
        s.saturation_low = finite(self.saturation_low, 0.0, 1.0, 0.0);
        s.saturation_high = finite(self.saturation_high, 0.0, 1.0, 1.0);
        s.saturation_softness = finite(self.saturation_softness, 0.0, 1.0, 0.1);
        s.luma_low = finite(self.luma_low, 0.0, 1.0, 0.0);
        s.luma_high = finite(self.luma_high, 0.0, 1.0, 1.0);
        s.luma_softness = finite(self.luma_softness, 0.0, 1.0, 0.1);
        if s.saturation_low > s.saturation_high { std::mem::swap(&mut s.saturation_low, &mut s.saturation_high); }
        if s.luma_low > s.luma_high { std::mem::swap(&mut s.luma_low, &mut s.luma_high); }
        s.hue_shift = finite(self.hue_shift, -180.0, 180.0, 0.0);
        s.saturation = finite(self.saturation, 0.0, 2.0, 1.0);
        s.brightness = finite(self.brightness, -1.0, 1.0, 0.0);
        s
    }
}

/// A picture's Lab statistics as the project keeps them.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct LabStatsValue { pub mean: [f64; 3], pub deviation: [f64; 3] }

impl From<LabStats> for LabStatsValue {
    fn from(s: LabStats) -> Self { LabStatsValue { mean: s.mean, deviation: s.deviation } }
}

/// "Match to": moves this clip's colour statistics onto a reference frame's, per Lab channel.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorMatch {
    pub source: LabStatsValue,
    pub target: LabStatsValue,
    /// 0 (no change) … 1 (full match).
    pub strength: f64,
    /// Matches the lightness too (else only colour).
    pub matches_lightness: bool,
}

impl ColorMatch {
    pub fn new(source: LabStats, target: LabStats, strength: f64) -> ColorMatch {
        ColorMatch { source: source.into(), target: target.into(), strength, matches_lightness: true }
    }
    fn clamped(&self) -> ColorMatch { ColorMatch { strength: finite(self.strength, 0.0, 1.0, 1.0), ..*self } }
}

/// Everything Lumetri-style a clip has on top of its basic correction and creative look.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ColorGrade {
    #[serde(rename = "match", default, skip_serializing_if = "Option::is_none")]
    pub color_match: Option<ColorMatch>,
    #[serde(default)]
    pub curves: ColorCurves,
    /// Shadows: moves blacks most and leaves white where it is.
    #[serde(default)]
    pub lift: ColorWheel,
    /// Midtones.
    #[serde(default)]
    pub gamma: ColorWheel,
    /// Highlights.
    #[serde(default)]
    pub gain: ColorWheel,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary: Option<HslSecondary>,
}

impl ColorGrade {
    fn is_default(&self) -> bool { *self == ColorGrade::default() }
    pub fn is_identity(&self) -> bool {
        self.color_match.is_none() && self.curves.is_identity() && self.lift.is_neutral() && self.gamma.is_neutral()
            && self.gain.is_neutral() && self.secondary.is_none_or(|s| s.is_identity())
    }
    fn clamped(&self) -> ColorGrade {
        ColorGrade {
            color_match: self.color_match.map(|m| m.clamped()), curves: self.curves.clamped(),
            lift: self.lift.clamped(), gamma: self.gamma.clamped(), gain: self.gain.clamped(),
            secondary: self.secondary.map(|s| s.clamped()),
        }
    }
}

// MARK: Creative looks

/// A creative look on a clip, by id: `builtin.<name>` or an imported table's id (its file
/// `<project>/LUTs/<id>.cube`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LutReference {
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// How much of the look is mixed in, 0…1.
    #[serde(default = "one")]
    pub intensity: f64,
    /// Animation of the intensity, in the clip's source time; empty: not animated.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub intensity_keyframes: Vec<Keyframe>,
}

impl LutReference {
    pub fn built_in(look: BuiltInLook) -> LutReference {
        LutReference { id: format!("builtin.{}", look.raw()), name: look.title().into(), intensity: 1.0, intensity_keyframes: vec![] }
    }
    pub fn built_in_look(&self) -> Option<BuiltInLook> { self.id.strip_prefix("builtin.").and_then(BuiltInLook::read) }

    /// The intensity at a source time (animated when it has keyframes).
    pub fn intensity_at(&self, source: Time) -> f64 { looks::keyframe_value(&self.intensity_keyframes, source, self.intensity).clamp(0.0, 1.0) }

    fn clamped(&self) -> LutReference {
        let mut keys: Vec<Keyframe> = self.intensity_keyframes.iter().filter(|k| k.value.is_finite())
            .map(|k| Keyframe { time: k.time, value: k.value.clamp(0.0, 1.0), easing: k.easing.normalized() }).collect();
        keys.sort_by_key(|k| k.time);
        let mut unique: Vec<Keyframe> = vec![];
        for k in keys {
            match unique.last_mut() {
                Some(last) if last.time == k.time => *last = k,
                _ => unique.push(k),
            }
        }
        LutReference { intensity: finite(self.intensity, 0.0, 1.0, 1.0), intensity_keyframes: unique, ..self.clone() }
    }
}

/// The creative looks that come with the app, made in code (BuiltInLooks.swift).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuiltInLook { TealOrange, WarmFilm, CoolNight, BleachBypass, VividGaming, BlackAndWhite }

impl BuiltInLook {
    pub const ALL: [BuiltInLook; 6] = [BuiltInLook::TealOrange, BuiltInLook::WarmFilm, BuiltInLook::CoolNight,
                                       BuiltInLook::BleachBypass, BuiltInLook::VividGaming, BuiltInLook::BlackAndWhite];

    pub fn raw(self) -> &'static str {
        match self {
            BuiltInLook::TealOrange => "tealOrange", BuiltInLook::WarmFilm => "warmFilm", BuiltInLook::CoolNight => "coolNight",
            BuiltInLook::BleachBypass => "bleachBypass", BuiltInLook::VividGaming => "vividGaming",
            BuiltInLook::BlackAndWhite => "blackAndWhite",
        }
    }
    pub fn read(raw: &str) -> Option<BuiltInLook> { BuiltInLook::ALL.into_iter().find(|l| l.raw() == raw) }
    pub fn title(self) -> &'static str {
        match self {
            BuiltInLook::TealOrange => "Teal & orange", BuiltInLook::WarmFilm => "Warm film", BuiltInLook::CoolNight => "Cool night",
            BuiltInLook::BleachBypass => "Bleach bypass", BuiltInLook::VividGaming => "Vivid gaming",
            BuiltInLook::BlackAndWhite => "Black & white",
        }
    }

    /// The look's colour function on display colours 0…1 (for the browser's samples).
    pub fn transform(self, input: [f64; 3]) -> [f64; 3] {
        let c = input.map(|v| v.clamp(0.0, 1.0));
        let y = luma(c);
        let add = |a: [f64; 3], b: [f64; 3], k: f64| [a[0] + b[0] * k, a[1] + b[1] * k, a[2] + b[2] * k];
        match self {
            BuiltInLook::TealOrange => {
                let (teal, orange) = ([-0.06, 0.02, 0.05], [0.07, 0.01, -0.07]);
                let w = smooth(y);
                let mut out = add(add(c, teal, 1.0 - w), orange, w);
                let (h, s, _) = hsv_of(c);
                let warm = 1.0 - ramp((h - 30.0).abs().min(360.0 - (h - 30.0).abs()), 20.0, 70.0);
                out = add(out, orange, 0.6 * warm * s);
                saturate(s_curve(out, 0.2), 1.1)
            }
            BuiltInLook::WarmFilm => {
                let out = c.map(|v| v * 0.94 + 0.035);
                let out = s_curve([out[0] * 1.04 + 0.01, out[1], out[2] * 0.92], 0.15);
                saturate(out.map(roll_off), 0.88)
            }
            BuiltInLook::CoolNight => {
                let out = [c[0].powf(1.25), c[1].powf(1.2), c[2].powf(1.05)];
                let out = saturate([out[0] * 0.85, out[1] * 0.95, out[2] * 1.08 + 0.02], 0.7);
                add(out, [-0.01, 0.015, 0.02], smooth(y))
            }
            BuiltInLook::BleachBypass => {
                let desat = saturate(c, 0.4);
                let over = desat.map(|v| overlay(v, y));
                [0, 1, 2].map(|i| desat[i] + (over[i] - desat[i]) * 0.7)
            }
            BuiltInLook::VividGaming => {
                let (_, s, _) = hsv_of(c);
                let out = saturate(c, 1.25 + 0.35 * (1.0 - s));
                s_curve(out.map(|v| (v - 0.025) / 0.975), 0.35)
            }
            BuiltInLook::BlackAndWhite => {
                let g = c[0] * 0.32 + c[1] * 0.6 + c[2] * 0.08;
                s_curve([g; 3], 0.15)
            }
        }
    }
}

fn smooth(x: f64) -> f64 { let t = x.clamp(0.0, 1.0); t * t * (3.0 - 2.0 * t) }
fn ramp(x: f64, a: f64, b: f64) -> f64 {
    if b <= a { return if x >= a { 1.0 } else { 0.0 }; }
    smooth((x - a) / (b - a))
}
fn saturate(c: [f64; 3], amount: f64) -> [f64; 3] { let y = luma(c); c.map(|v| y + (v - y) * amount) }
fn s_curve(c: [f64; 3], amount: f64) -> [f64; 3] { c.map(|x| { let t = x.clamp(0.0, 1.0); t + (smooth(t) - t) * amount * 2.0 }) }
fn roll_off(x: f64) -> f64 { if x < 0.8 { x } else { 0.8 + 0.2 * (1.0 - (-(x - 0.8) / 0.2).exp()) } }
fn overlay(base: f64, blend: f64) -> f64 { if base < 0.5 { 2.0 * base * blend } else { 1.0 - 2.0 * (1.0 - base) * (1.0 - blend) } }

// MARK: Edits

/// Where a clip is, refused on a locked track.
fn unlocked(project: &Project, clip_id: Id) -> EditResult<(usize, usize)> {
    let (t, c) = project.locate(clip_id).ok_or(EditError::NoSuchClip)?;
    if project.tracks[t].locked { return Err(EditError::TrackLocked); }
    Ok((t, c))
}

/// Gives a clip a new colour, kept in range as Swift keeps it.
pub fn set_color(project: &mut Project, clip_id: Id, color: &ColorAdjustment) -> EditResult<()> {
    let (t, c) = unlocked(project, clip_id)?;
    project.tracks[t].clips[c].color = color.clamped().encode();
    Ok(())
}

/// The clip's source time for a timeline time put on the frame grid; refused outside the clip.
fn keyframe_time(project: &Project, clip: &Clip, time: Time) -> EditResult<Time> {
    let t = project.settings.frame_rate.snap(time);
    if t < clip.start || t > clip.end() { return Err(EditError::OutOfRange); }
    Ok(clip.source_time(t))
}

fn near(a: Time, b: Time, tolerance: Time) -> bool { (a - b).0.abs() < tolerance.0 }

/// Changes the look of a clip, refusing one without a look.
fn change_lut(project: &mut Project, clip_id: Id, change: impl FnOnce(&Project, &Clip, &mut LutReference) -> EditResult<()>) -> EditResult<()> {
    let (t, c) = unlocked(project, clip_id)?;
    let clip = project.tracks[t].clips[c].clone();
    let mut color = ColorAdjustment::of(&clip);
    let Some(mut lut) = color.lut.clone() else { return Err(EditError::OutOfRange) };
    change(project, &clip, &mut lut)?;
    color.lut = Some(lut);
    set_color(project, clip_id, &color)
}

/// Sets the look's intensity. Without keyframes it sets the value; with keyframes it sets (adds or replaces) the
/// keyframe at `time` (a timeline time inside the clip).
pub fn set_lut_intensity(project: &mut Project, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
    if !value.is_finite() { return Err(EditError::OutOfRange); }
    let v = value.clamp(0.0, 1.0);
    change_lut(project, clip_id, |p, clip, lut| {
        if lut.intensity_keyframes.is_empty() {
            lut.intensity = v;
            return Ok(());
        }
        let at = keyframe_time(p, clip, time.ok_or(EditError::OutOfRange)?)?;
        let tolerance = looks::tolerance(p, clip);
        match lut.intensity_keyframes.iter_mut().find(|k| near(k.time, at, tolerance)) {
            Some(k) => k.value = v,
            None => {
                lut.intensity_keyframes.push(Keyframe { time: at, value: v, easing: Easing::Linear });
                lut.intensity_keyframes.sort_by_key(|k| k.time);
            }
        }
        Ok(())
    })
}

/// Turns animation of the look's intensity on (a first keyframe at `time` with its value now) or off (it keeps the
/// value it has at `time`).
pub fn set_lut_keyframing(project: &mut Project, clip_id: Id, on: bool, time: Time) -> EditResult<()> {
    change_lut(project, clip_id, |p, clip, lut| {
        if on == !lut.intensity_keyframes.is_empty() { return Ok(()); }
        if on {
            lut.intensity_keyframes = vec![Keyframe { time: keyframe_time(p, clip, time)?, value: lut.intensity, easing: Easing::Linear }];
        } else {
            let t = p.settings.frame_rate.snap(time).max(clip.start).min(clip.end());
            lut.intensity = lut.intensity_at(clip.source_time(t));
            lut.intensity_keyframes.clear();
        }
        Ok(())
    })
}

/// Removes the look's intensity keyframe at a timeline time (if there is one there).
pub fn remove_lut_keyframe(project: &mut Project, clip_id: Id, time: Time) -> EditResult<()> {
    change_lut(project, clip_id, |p, clip, lut| {
        let at = clip.source_time(p.settings.frame_rate.snap(time));
        let tolerance = looks::tolerance(p, clip);
        lut.intensity_keyframes.retain(|k| !near(k.time, at, tolerance));
        Ok(())
    })
}

/// How the look's intensity goes on from its keyframe at a timeline time, keeping its value.
pub fn set_lut_keyframe_easing(project: &mut Project, clip_id: Id, easing: Easing, time: Time) -> EditResult<()> {
    change_lut(project, clip_id, |p, clip, lut| {
        let at = clip.source_time(p.settings.frame_rate.snap(time));
        let tolerance = looks::tolerance(p, clip);
        if let Some(k) = lut.intensity_keyframes.iter_mut().find(|k| near(k.time, at, tolerance)) { k.easing = easing.normalized(); }
        Ok(())
    })
}

/// The clips that use a look, by its id (to refuse deleting an imported table they still use).
pub fn clips_using_lut(project: &Project, id: &str) -> usize {
    project.tracks.iter().flat_map(|t| &t.clips)
        .filter(|c| c.color.get("lut").and_then(|l| l.get("id")).and_then(Value::as_str) == Some(id)).count()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scopes::tests::{close, fixture};
    use serde_json::json;

    #[test]
    fn wheels_curves_and_looks_match_swift() {
        let f = fixture();
        for (i, p) in [[0.0, 0.5, 0.1], [30.0, 1.0, -0.2], [200.0, 0.25, 0.0], [359.0, 0.8, 1.0], [120.0, 0.0, 0.3]].iter().enumerate() {
            let w = ColorWheel::from_puck(p[0], p[1], p[2]);
            let want = &f["wheels"][i];
            let (h, s) = w.puck();
            for (k, v) in [w.red, w.green, w.blue, w.luma, h, s].iter().enumerate() {
                assert!(close(*v, &want[k], 1e-9), "wheel {i} part {k}: {v} vs {}", want[k]);
            }
        }
        let tone = ToneCurve { points: [(0.0, 0.05), (0.3, 0.2), (0.6, 0.75), (1.0, 0.95)].map(|(x, y)| CurvePoint { x, y }).to_vec() };
        let hue = HueCurve { points: [(0.0, 1.0), (0.2, 1.6), (0.5, 0.4), (0.8, 1.2)].map(|(x, y)| CurvePoint { x, y }).to_vec() };
        for i in 0..=20 {
            assert!(close(tone.value(i as f64 / 20.0), &f["tone"][i], 1e-12));
            assert!(close(hue.value(i as f64 / 20.0), &f["hue"][i], 1e-12));
        }
        let samples = [[0.0, 0.0, 0.0], [1.0, 1.0, 1.0], [0.2, 0.5, 0.8], [0.9, 0.4, 0.1], [0.5, 0.5, 0.5], [0.13, 0.35, 0.61], [1.0, 0.6, 0.25]];
        for (i, look) in BuiltInLook::ALL.iter().enumerate() {
            assert_eq!(f["lookNames"][i], look.raw());
            for (j, c) in samples.iter().enumerate() {
                let out = look.transform(*c);
                for k in 0..3 { assert!(close(out[k], &f["looks"][i][j * 3 + k], 1e-12), "{look:?} on {c:?}"); }
            }
        }
    }

    #[test]
    fn written_as_swift_writes_it() {
        // An identity colour: the five numbers only.
        assert_eq!(ColorAdjustment::default().encode(), json!({"exposure": 0.0, "contrast": 1.0, "saturation": 1.0, "temperature": 0.0, "tint": 0.0}));
        // Older files (and Windows' own new clips) read as the identity.
        assert_eq!(ColorAdjustment::read(&json!({"exposure": 0, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0})), ColorAdjustment::default());
        assert_eq!(ColorAdjustment::read(&json!("nonsense")), ColorAdjustment::default());
        let mut c = ColorAdjustment::default();
        c.grade.secondary = Some(HslSecondary::default());
        c.lut = Some(LutReference::built_in(BuiltInLook::WarmFilm));
        let v = c.encode();
        // A grade that isn't exactly the identity is written whole, even when it changes nothing.
        assert_eq!(v["grade"]["curves"]["hueVsSaturation"], json!({"points": []}));
        assert_eq!(v["grade"]["secondary"]["saturationLow"], json!(0.1));
        assert!(v["grade"].get("match").is_none());
        assert_eq!(v["lut"], json!({"id": "builtin.warmFilm", "name": "Warm film", "intensity": 1.0}));
        assert_eq!(ColorAdjustment::read(&v), c);
        // What a newer version keeps is kept.
        let newer = json!({"exposure": 1, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0, "film": {"grain": 2}});
        assert_eq!(ColorAdjustment::read(&newer).encode()["film"], json!({"grain": 2}));
    }

    /// The colour of a clip after Swift's setClip, beside ours: both kept in range the same way.
    #[test]
    fn kept_in_range_as_swift_keeps_it() {
        let messy = json!({
            "exposure": 7.5, "contrast": -1, "saturation": 1.4, "temperature": -3, "tint": 0.25,
            "lut": {"id": "builtin.coolNight", "name": "Cool night", "intensity": 1.7, "intensityKeyframes": [
                {"time": 2000, "value": 2, "easing": "easeIn"}, {"time": 1000, "value": -1, "easing": "linear"},
                {"time": 2000, "value": 0.5, "easing": "hold"}]},
            "grade": {
                "match": {"source": {"mean": [50, 1, 2], "deviation": [10, 3, 4]}, "target": {"mean": [60, -1, 0], "deviation": [12, 2, 5]},
                          "strength": 3, "matchesLightness": false},
                "curves": {"luma": {"points": [{"x": 0.7, "y": 1.4}, {"x": -0.2, "y": 0.1}, {"x": 0.7, "y": 0.6}, {"x": 0.3, "y": 0.2}]},
                           "red": {"points": []}, "green": {"points": [{"x": 0, "y": 0}, {"x": 1, "y": 1}]}, "blue": {"points": []},
                           "hueVsSaturation": {"points": [{"x": 1, "y": 2.5}, {"x": 0.4, "y": -1}, {"x": 1.5, "y": 1.2}]}},
                "lift": {"red": 2, "green": -0.1, "blue": 0, "luma": -4},
                "gamma": {"red": 0, "green": 0, "blue": 0, "luma": 0.3},
                "gain": {"red": 0.1, "green": 0.2, "blue": -0.3, "luma": 0},
                "secondary": {"hue": -30, "hueRange": 200, "hueSoftness": 10, "saturationLow": 0.9, "saturationHigh": 0.2,
                              "saturationSoftness": 0.1, "lumaLow": 0, "lumaHigh": 1, "lumaSoftness": 0.1, "invert": true,
                              "hueShift": 270, "saturation": 3, "brightness": -2, "showMask": false}
            }
        });
        let ours = ColorAdjustment::read(&messy).clamped();
        assert_eq!(ours.exposure, 3.0);
        assert_eq!(ours.grade.curves.luma.points.len(), 3);
        assert_eq!(ours.grade.secondary.unwrap().hue, 330.0);
        let Some(swift_color) = swift_set_clip(&messy) else { return };
        assert!(same_numbers(&ours.encode(), &swift_color), "ours {}\nSwift's {}", ours.encode(), swift_color);
    }

    /// Whether two JSON values are the same, numbers compared as numbers (Swift writes 3, serde 3.0).
    fn same_numbers(a: &Value, b: &Value) -> bool {
        match (a, b) {
            (Value::Number(x), Value::Number(y)) => (x.as_f64().unwrap() - y.as_f64().unwrap()).abs() < 1e-12,
            (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(a, b)| same_numbers(a, b)),
            (Value::Object(x), Value::Object(y)) => x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same_numbers(v, w))),
            _ => a == b,
        }
    }

    /// Sends a project with one clip to the Swift helper (EditorService), then the clip with this colour through
    /// `setClip`, and gives the colour Swift keeps. None (skipped) without the helper.
    fn swift_set_clip(color: &Value) -> Option<Value> {
        use std::io::{BufRead, BufReader, Write};
        let path = std::env::var("SWIFT_EDITOR_SERVICE").map(std::path::PathBuf::from).unwrap_or_else(|_| {
            std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/.build/debug/EditorService")
        });
        if !path.exists() {
            assert!(std::env::var("REQUIRE_SWIFT").is_err(), "no Swift helper at {}", path.display());
            eprintln!("Skipped: no Swift helper at {}", path.display());
            return None;
        }
        let mut child = std::process::Command::new(path).stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped()).spawn().ok()?;
        let mut input = child.stdin.take()?;
        let mut output = BufReader::new(child.stdout.take()?);
        let mut send = |request: Value| -> Value {
            writeln!(input, "{request}").unwrap();
            input.flush().unwrap();
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            serde_json::from_str(&line).unwrap()
        };
        let mut project = Project::new("Colour");
        let item = editor_core::MediaItem {
            id: Id::new(), name: "Shot".into(), kind: editor_core::MediaKind::Video, file_name: "Shot.mp4".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: Some(editor_core::FrameRate::FPS30),
            has_audio: false, extra: Default::default(),
        };
        project.media.push(item.clone());
        project.place_all(&[item], Time::ZERO);
        let opened = send(json!({"op": "open", "file": project.encode()}));
        assert_eq!(opened["ok"], true, "{opened}");
        let mut clip = serde_json::to_value(&project.tracks[0].clips[0]).unwrap();
        clip["color"] = color.clone();
        let answer = send(json!({"op": "setClip", "name": "Colour", "clip": clip}));
        assert_eq!(answer["ok"], true, "{answer}");
        let _ = child.kill();
        Some(answer["state"]["project"]["tracks"][0]["clips"][0]["color"].clone())
    }

    fn project_with_clip() -> (Project, Id) {
        let mut project = Project::new("Colour");
        let item = editor_core::MediaItem {
            id: Id::new(), name: "Shot".into(), kind: editor_core::MediaKind::Video, file_name: "Shot.mp4".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: Some(editor_core::FrameRate::FPS30),
            has_audio: false, extra: Default::default(),
        };
        project.media.push(item.clone());
        project.place_all(&[item], Time::ZERO);
        let id = project.tracks[0].clips[0].id;
        (project, id)
    }

    #[test]
    fn look_intensity_and_its_keyframes() {
        let (mut p, id) = project_with_clip();
        let lut = |p: &Project| ColorAdjustment::of(p.clip(id).unwrap()).lut;
        // No look yet: nothing to set.
        assert_eq!(set_lut_intensity(&mut p, id, 0.5, None), Err(EditError::OutOfRange));
        let mut c = ColorAdjustment::default();
        c.lut = Some(LutReference::built_in(BuiltInLook::TealOrange));
        set_color(&mut p, id, &c).unwrap();
        set_lut_intensity(&mut p, id, 1.5, None).unwrap();
        assert_eq!(lut(&p).unwrap().intensity, 1.0);
        set_lut_intensity(&mut p, id, 0.4, None).unwrap();
        // Animating starts from the value it has.
        set_lut_keyframing(&mut p, id, true, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_keyframes.len(), 1);
        assert_eq!(lut(&p).unwrap().intensity_keyframes[0].value, 0.4);
        set_lut_intensity(&mut p, id, 0.9, Some(Time::seconds(3.0))).unwrap();
        // Outside the clip: refused.
        assert!(set_lut_intensity(&mut p, id, 0.9, Some(Time::seconds(30.0))).is_err());
        let l = lut(&p).unwrap();
        assert_eq!(l.intensity_keyframes.iter().map(|k| k.value).collect::<Vec<_>>(), vec![0.4, 0.9]);
        assert!((l.intensity_at(Time::seconds(2.0)) - 0.65).abs() < 1e-9);
        set_lut_keyframe_easing(&mut p, id, Easing::Hold, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_at(Time::seconds(2.0)), 0.4);
        remove_lut_keyframe(&mut p, id, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_keyframes.len(), 1);
        // Stopping keeps the value at the playhead.
        set_lut_keyframing(&mut p, id, false, Time::seconds(5.0)).unwrap();
        assert_eq!((lut(&p).unwrap().intensity, lut(&p).unwrap().intensity_keyframes.len()), (0.9, 0));
        assert_eq!(clips_using_lut(&p, "builtin.tealOrange"), 1);
        assert!(p.problems().is_empty());
        // A locked track refuses.
        p.tracks[0].locked = true;
        assert_eq!(set_color(&mut p, id, &ColorAdjustment::default()), Err(EditError::TrackLocked));
    }
}
