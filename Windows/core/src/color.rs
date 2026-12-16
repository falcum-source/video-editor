//! A clip's colour, as in Core/Sources/EditorCore: the basic correction (`ColorAdjustment` in Looks.swift), the
//! creative look and the Lumetri-style grade (ColorGrade.swift), and their edits (ColorEdits.swift). A clip keeps its
//! colour as the JSON Swift writes (`Clip::color`); these types read and write it in that very shape, and keep
//! every value in range as Swift does. Drawing with them is the picture renderer's business.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{clamp, keyframe_value, Keyframe, KeyframeList};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

fn c(v: f64, low: f64, high: f64, normal: f64) -> f64 { if v.is_finite() { clamp(v, low, high) } else { normal } }

// MARK: Colour maths (ColorGrade.swift)

/// Rec. 709 luma of a colour 0…1.
#[inline]
pub fn luma(c: [f64; 3]) -> f64 { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }

/// Hue in degrees 0..<360, saturation and value 0…1 (HSV).
pub fn hsv_of(c: [f64; 3]) -> (f64, f64, f64) {
    let hi = c[0].max(c[1]).max(c[2]);
    let lo = c[0].min(c[1]).min(c[2]);
    let delta = hi - lo;
    let mut h = 0.0;
    if delta > 0.0 {
        // Swift's truncatingRemainder is Rust's %.
        h = if hi == c[0] { ((c[1] - c[2]) / delta) % 6.0 } else if hi == c[1] { (c[2] - c[0]) / delta + 2.0 } else { (c[0] - c[1]) / delta + 4.0 };
        h *= 60.0;
        if h < 0.0 { h += 360.0; }
    }
    (h, if hi > 0.0 { delta / hi } else { 0.0 }, hi)
}

/// The fully saturated, full-brightness colour of a hue (degrees).
pub fn hue_color(degrees: f64) -> [f64; 3] {
    let h = if degrees.is_finite() { degrees } else { 0.0 } / 60.0;
    let hh = h - 6.0 * (h / 6.0).floor();
    let ch = |n: f64| {
        let k = (n + hh) % 6.0;
        1.0 - k.min(4.0 - k).clamp(0.0, 1.0)
    };
    [ch(5.0), ch(3.0), ch(1.0)]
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

// MARK: Colour wheels and curves

/// One colour wheel (lift, gamma or gain): a push of each channel and of all three together, each −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ColorWheel { pub red: f64, pub green: f64, pub blue: f64, pub luma: f64 }

impl ColorWheel {
    pub const NEUTRAL: ColorWheel = ColorWheel { red: 0.0, green: 0.0, blue: 0.0, luma: 0.0 };
    pub fn is_neutral(&self) -> bool { *self == ColorWheel::NEUTRAL }
    /// The push of each channel, the luma included.
    pub fn offsets(&self) -> [f64; 3] { [self.red + self.luma, self.green + self.luma, self.blue + self.luma] }

    /// A puck position: towards a hue (degrees, 0 red, 120 green, 240 blue) by a strength (0 centre … 1 edge), with
    /// the brightness slider. The colour push keeps luma as it is, so moving the puck only changes the colour.
    pub fn from_puck(hue: f64, strength: f64, luma_value: f64) -> ColorWheel {
        let s = clamp(if strength.is_finite() { strength } else { 0.0 }, 0.0, 1.0);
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
    pub fn clamped(self) -> ColorWheel {
        let w = |v: f64| c(v, -1.0, 1.0, 0.0);
        ColorWheel { red: w(self.red), green: w(self.green), blue: w(self.blue), luma: w(self.luma) }
    }
}

/// A point of a curve, both 0…1.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct CurvePoint { pub x: f64, pub y: f64 }

pub const MAX_CURVE_POINTS: usize = 16;

/// Sorted, inside 0…1 (y inside `y_range`), finite, at most `MAX_CURVE_POINTS`; points at the same x keep the last.
fn tidy(points: &[CurvePoint], y_low: f64, y_high: f64, x_below_one: bool) -> Vec<CurvePoint> {
    let mut kept: Vec<(usize, CurvePoint)> = vec![];
    for p in points.iter().filter(|p| p.x.is_finite() && p.y.is_finite()) {
        let mut x = clamp(p.x, 0.0, 1.0);
        if x_below_one && x >= 1.0 { x = 0.0; }
        kept.push((kept.len(), CurvePoint { x, y: clamp(p.y, y_low, y_high) }));
    }
    // Of two points at the same x the later one in the list wins.
    kept.sort_by(|a, b| a.1.x.partial_cmp(&b.1.x).unwrap().then(a.0.cmp(&b.0)));
    let mut out: Vec<CurvePoint> = vec![];
    for (_, point) in kept {
        match out.last_mut() {
            Some(last) if last.x == point.x => *last = point,
            _ => out.push(point),
        }
    }
    out.truncate(MAX_CURVE_POINTS);
    out
}

/// A tone curve through control points: input 0…1 across, output 0…1 up. With no points (or only the two corners)
/// it changes nothing.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ToneCurve { pub points: Vec<CurvePoint> }

impl ToneCurve {
    pub fn is_identity(&self) -> bool {
        self.points.is_empty() || self.points == [CurvePoint { x: 0.0, y: 0.0 }, CurvePoint { x: 1.0, y: 1.0 }]
    }
    pub fn clamped(&self) -> ToneCurve { ToneCurve { points: tidy(&self.points, 0.0, 1.0, false) } }
    pub fn value(&self, x: f64) -> f64 {
        if self.is_identity() { return x; }
        MonotoneCubic::new(self.points.iter().map(|p| (p.x, p.y)).collect()).value(x)
    }
}

/// Hue vs saturation: x the hue in turns (0…1, wrapping round), y the saturation's multiplier 0…2.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct HueCurve { pub points: Vec<CurvePoint> }

impl HueCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.y == 1.0) }
    /// The saturation's multiplier at a hue in turns.
    pub fn value(&self, hue: f64) -> f64 {
        if self.is_identity() { return 1.0; }
        if self.points.len() == 1 { return self.points[0].y; }
        let h = hue - hue.floor();
        // One turn of points each side, so the spline runs smoothly across red.
        let ring = [-1.0, 0.0, 1.0].iter().flat_map(|&k| self.points.iter().map(move |p| (p.x + k, p.y))).collect();
        MonotoneCubic::new(ring).value(h)
    }
    pub fn clamped(&self) -> HueCurve {
        // Points at x = 1 are the same hue as x = 0.
        let wrapped: Vec<CurvePoint> = self.points.iter().map(|p| CurvePoint { x: if p.x == 1.0 { 0.0 } else { p.x }, y: p.y }).collect();
        HueCurve { points: tidy(&wrapped, 0.0, 2.0, true) }
    }
}

/// A curve of a multiplier over a level that doesn't wrap (luma vs saturation, saturation vs saturation): x 0…1,
/// y the multiplier 0…2 (1 unchanged), flat beyond the first and last point. No points: unchanged.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct LevelCurve { pub points: Vec<CurvePoint> }

impl LevelCurve {
    pub fn is_identity(&self) -> bool { self.points.iter().all(|p| p.y == 1.0) }
    pub fn value(&self, x: f64) -> f64 {
        if self.is_identity() { return 1.0; }
        MonotoneCubic::new(self.points.iter().map(|p| (p.x, p.y)).collect()).value(x)
    }
    pub fn clamped(&self) -> LevelCurve { LevelCurve { points: tidy(&self.points, 0.0, 2.0, false) } }
}

/// The curves section: a luma curve, one curve per channel, and Lumetri's hue and saturation curves.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ColorCurves {
    pub luma: ToneCurve,
    pub red: ToneCurve,
    pub green: ToneCurve,
    pub blue: ToneCurve,
    pub hue_vs_saturation: HueCurve,
    /// Turns each hue by (y − 1) × 180°. Written only when set, as Swift does.
    #[serde(skip_serializing_if = "HueCurve::is_default")]
    pub hue_vs_hue: HueCurve,
    /// Brightens or darkens each hue by (y − 1) × 0.5, in proportion to the colour's saturation.
    #[serde(skip_serializing_if = "HueCurve::is_default")]
    pub hue_vs_luma: HueCurve,
    /// Multiplies saturation by the colour's luma.
    #[serde(skip_serializing_if = "LevelCurve::is_default")]
    pub luma_vs_saturation: LevelCurve,
    /// Multiplies saturation by the colour's own saturation.
    #[serde(skip_serializing_if = "LevelCurve::is_default")]
    pub saturation_vs_saturation: LevelCurve,
}

impl HueCurve { fn is_default(&self) -> bool { self.points.is_empty() } }
impl LevelCurve { fn is_default(&self) -> bool { self.points.is_empty() } }

impl ColorCurves {
    pub fn is_identity(&self) -> bool {
        self.luma.is_identity() && self.red.is_identity() && self.green.is_identity() && self.blue.is_identity()
            && !self.has_color_curves()
    }
    /// Whether any hue or saturation curve is set.
    fn has_color_curves(&self) -> bool {
        !(self.hue_vs_saturation.is_identity() && self.hue_vs_hue.is_identity() && self.hue_vs_luma.is_identity()
          && self.luma_vs_saturation.is_identity() && self.saturation_vs_saturation.is_identity())
    }
    pub fn clamped(&self) -> ColorCurves {
        ColorCurves { luma: self.luma.clamped(), red: self.red.clamped(), green: self.green.clamped(), blue: self.blue.clamped(),
                      hue_vs_saturation: self.hue_vs_saturation.clamped(), hue_vs_hue: self.hue_vs_hue.clamped(),
                      hue_vs_luma: self.hue_vs_luma.clamped(), luma_vs_saturation: self.luma_vs_saturation.clamped(),
                      saturation_vs_saturation: self.saturation_vs_saturation.clamped() }
    }

    /// The reference for the curves kernels (ColorCurves.apply): luma, the channels, then the hue and saturation
    /// curves, which all read the colour as it comes out of the RGB curves (saturation, then hue, then brightness).
    pub fn apply(&self, c: [f64; 3]) -> [f64; 3] {
        let mut out = c;
        if !self.luma.is_identity() {
            let y = luma(out);
            let d = self.luma.value(clamp(y, 0.0, 1.0)) - y;
            out = out.map(|v| v + d);
        }
        if !self.red.is_identity() { out[0] = self.red.value(out[0]); }
        if !self.green.is_identity() { out[1] = self.green.value(out[1]); }
        if !self.blue.is_identity() { out[2] = self.blue.value(out[2]); }
        if self.has_color_curves() {
            let (hue, sat, _) = hsv_of(out);
            let (y, h) = (luma(out), hue / 360.0);
            let mut k = 1.0;
            if !self.hue_vs_saturation.is_identity() { k *= self.hue_vs_saturation.value(h); }
            if !self.luma_vs_saturation.is_identity() { k *= self.luma_vs_saturation.value(clamp(y, 0.0, 1.0)); }
            if !self.saturation_vs_saturation.is_identity() { k *= self.saturation_vs_saturation.value(clamp(sat, 0.0, 1.0)); }
            if k != 1.0 { out = out.map(|v| y + (v - y) * k); }
            if !self.hue_vs_hue.is_identity() { out = rotate_hue(out, (self.hue_vs_hue.value(h) - 1.0) * 180.0); }
            if !self.hue_vs_luma.is_identity() {
                let d = (self.hue_vs_luma.value(h) - 1.0) * 0.5 * clamp(sat, 0.0, 1.0);
                out = out.map(|v| v + d);
            }
        }
        out
    }
}

/// Turns a colour's hue round the grey axis (Rodrigues' rotation about (1, 1, 1) / √3).
pub fn rotate_hue(c: [f64; 3], degrees: f64) -> [f64; 3] {
    if degrees == 0.0 { return c; }
    let a = degrees * std::f64::consts::PI / 180.0;
    let (cos_a, sin_a) = (a.cos(), a.sin());
    let (k, s) = (1.0 / 3.0, (1.0f64 / 3.0).sqrt());
    let m0 = [cos_a + (1.0 - cos_a) * k, k * (1.0 - cos_a) - s * sin_a, k * (1.0 - cos_a) + s * sin_a];
    let m1 = [k * (1.0 - cos_a) + s * sin_a, cos_a + k * (1.0 - cos_a), k * (1.0 - cos_a) - s * sin_a];
    let m2 = [k * (1.0 - cos_a) - s * sin_a, k * (1.0 - cos_a) + s * sin_a, cos_a + k * (1.0 - cos_a)];
    let dot = |m: [f64; 3]| m[0] * c[0] + m[1] * c[1] + m[2] * c[2];
    [dot(m0), dot(m1), dot(m2)]
}

/// How an HSL secondary's picked range is shown while its mask is on (Lumetri's key preview).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SecondaryPreview {
    /// The picked colours in colour, the rest grey.
    #[default]
    ColorOnGray,
    /// The picked colours in colour, the rest black.
    ColorOnBlack,
    /// The key itself: white where picked, black elsewhere.
    WhiteOnBlack,
}

impl SecondaryPreview {
    pub const ALL: [SecondaryPreview; 3] = [SecondaryPreview::ColorOnGray, SecondaryPreview::ColorOnBlack, SecondaryPreview::WhiteOnBlack];
    pub fn title(self) -> &'static str {
        match self {
            SecondaryPreview::ColorOnGray => "Colour / grey",
            SecondaryPreview::ColorOnBlack => "Colour / black",
            SecondaryPreview::WhiteOnBlack => "White / black",
        }
    }
    fn is_default(&self) -> bool { *self == SecondaryPreview::ColorOnGray }
}

/// A preview style from a newer version is shown as the plain one.
fn lenient_preview<'de, D: serde::Deserializer<'de>>(d: D) -> Result<SecondaryPreview, D::Error> {
    let v: Value = Deserialize::deserialize(d)?;
    Ok(serde_json::from_value(v).unwrap_or_default())
}

fn is_zero(v: &f64) -> bool { *v == 0.0 }

/// A colour range picked by hue, saturation and luma, with soft edges, and a change made only inside it.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HslSecondary {
    /// The picked hue's centre, degrees.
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
    /// Turns hues inside the range, degrees −180…180.
    pub hue_shift: f64,
    /// Multiplies saturation inside the range, 0…2.
    pub saturation: f64,
    /// Added to the brightness inside the range, −1…1.
    pub brightness: f64,
    /// Shows the picked range (in colour, the rest grey) instead of the change.
    pub show_mask: bool,
    /// How the picked range is shown while `show_mask` is on. The newer settings are written only when set.
    #[serde(skip_serializing_if = "SecondaryPreview::is_default", deserialize_with = "lenient_preview")]
    pub mask_preview: SecondaryPreview,
    /// Softens the key's edges in the picture, 0…1 (the renderer blurs the mask; 1 is about 2% of the frame's height).
    #[serde(skip_serializing_if = "is_zero")]
    pub blur: f64,
    /// Warmer (1) or cooler (−1) inside the range.
    #[serde(skip_serializing_if = "is_zero")]
    pub temperature: f64,
    /// More magenta (1) or greener (−1) inside the range.
    #[serde(skip_serializing_if = "is_zero")]
    pub tint: f64,
    /// More (1) or less (−1) contrast inside the range, around middle grey.
    #[serde(skip_serializing_if = "is_zero")]
    pub contrast: f64,
}

impl Default for HslSecondary {
    fn default() -> Self {
        HslSecondary { hue: 30.0, hue_range: 25.0, hue_softness: 20.0, saturation_low: 0.1, saturation_high: 1.0,
            saturation_softness: 0.1, luma_low: 0.0, luma_high: 1.0, luma_softness: 0.1, invert: false, hue_shift: 0.0,
            saturation: 1.0, brightness: 0.0, show_mask: false, mask_preview: SecondaryPreview::ColorOnGray, blur: 0.0,
            temperature: 0.0, tint: 0.0, contrast: 0.0 }
    }
}

impl HslSecondary {
    /// Whether it changes the picture at all (the key's blur alone doesn't).
    pub fn is_identity(&self) -> bool {
        !self.show_mask && self.hue_shift == 0.0 && self.saturation == 1.0 && self.brightness == 0.0
            && self.temperature == 0.0 && self.tint == 0.0 && self.contrast == 0.0
    }

    /// How much a colour is picked, 0…1 (inverted already).
    pub fn mask(&self, c: [f64; 3]) -> f64 {
        let (h, s, _) = hsv_of(c);
        let mut d = (h - self.hue).abs() % 360.0;
        d = d.min(360.0 - d);
        let mh = 1.0 - ramp(d, self.hue_range, self.hue_range + self.hue_softness);
        let ms = ramp(s, self.saturation_low - self.saturation_softness, self.saturation_low)
            * (1.0 - ramp(s, self.saturation_high, self.saturation_high + self.saturation_softness));
        let y = luma(c);
        let ml = ramp(y, self.luma_low - self.luma_softness, self.luma_low) * (1.0 - ramp(y, self.luma_high, self.luma_high + self.luma_softness));
        let m = mh * ms * ml;
        if self.invert { 1.0 - m } else { m }
    }

    /// The reference for the secondary kernel (HSLSecondary.apply).
    pub fn apply(&self, c: [f64; 3]) -> [f64; 3] {
        let m = self.mask(c);
        let y = luma(c);
        if self.show_mask {
            return match self.mask_preview {
                SecondaryPreview::ColorOnGray => c.map(|v| y + (v - y) * m),
                SecondaryPreview::ColorOnBlack => c.map(|v| v * m),
                SecondaryPreview::WhiteOnBlack => [m; 3],
            };
        }
        let mut out = rotate_hue(c, self.hue_shift);
        let y2 = luma(out);
        out = out.map(|v| y2 + (v - y2) * self.saturation + self.brightness);
        if self.contrast != 0.0 { out = out.map(|v| (v - 0.5) * (1.0 + self.contrast) + 0.5); }
        if self.temperature != 0.0 || self.tint != 0.0 {
            let (t, n) = (self.temperature, self.tint);
            out = [out[0] + 0.1 * t + 0.05 * n, out[1] - 0.1 * n, out[2] - 0.1 * t + 0.05 * n];
        }
        [0, 1, 2].map(|i| c[i] + (out[i] - c[i]) * m)
    }

    /// The range picked from colours sampled in the picture (the eyedropper): the hue centred on the samples'
    /// (weighted by how saturated each is), wide enough for all of them, and the saturation and luma ranges around
    /// them. Everything else is kept from `self`. None for no samples.
    pub fn picked(&self, samples: &[[f64; 3]]) -> Option<HslSecondary> {
        let samples: Vec<[f64; 3]> = samples.iter().filter(|c| c.iter().all(|v| v.is_finite()))
            .map(|c| c.map(|v| clamp(v, 0.0, 1.0))).collect();
        if samples.is_empty() { return None; }
        let mut s = *self;
        let hsv: Vec<(f64, f64, f64)> = samples.iter().map(|&c| hsv_of(c)).collect();
        let (mut sx, mut sy) = (0.0, 0.0);
        for &(h, sat, _) in hsv.iter().filter(|c| c.1 > 0.05) {
            sx += sat * (h * std::f64::consts::PI / 180.0).cos();
            sy += sat * (h * std::f64::consts::PI / 180.0).sin();
        }
        if (sx * sx + sy * sy).sqrt() > 1e-9 {
            let mut centre = sy.atan2(sx) * 180.0 / std::f64::consts::PI;
            if centre < 0.0 { centre += 360.0; }
            let mut widest: f64 = 0.0;
            for &(h, _, _) in hsv.iter().filter(|c| c.1 > 0.05) {
                let mut d = (h - centre).abs() % 360.0;
                d = d.min(360.0 - d);
                widest = widest.max(d);
            }
            s.hue = centre;
            s.hue_range = (widest + 5.0).min(180.0);
        } else {
            // Only greys: every hue.
            s.hue_range = 180.0;
        }
        let fold = |vals: &mut dyn Iterator<Item = f64>| vals.fold((f64::INFINITY, f64::NEG_INFINITY), |(lo, hi), v| (lo.min(v), hi.max(v)));
        let (s_lo, s_hi) = fold(&mut hsv.iter().map(|c| c.1));
        let (y_lo, y_hi) = fold(&mut samples.iter().map(|&c| luma(c)));
        s.saturation_low = (s_lo - 0.05).max(0.0);
        s.saturation_high = (s_hi + 0.05).min(1.0);
        s.luma_low = (y_lo - 0.05).max(0.0);
        s.luma_high = (y_hi + 0.05).min(1.0);
        Some(s.clamped())
    }
    pub fn clamped(&self) -> HslSecondary {
        let mut s = *self;
        s.hue = if self.hue.is_finite() { self.hue - 360.0 * (self.hue / 360.0).floor() } else { 30.0 };
        s.hue_range = c(self.hue_range, 0.0, 180.0, 25.0);
        s.hue_softness = c(self.hue_softness, 0.0, 180.0, 20.0);
        s.saturation_low = c(self.saturation_low, 0.0, 1.0, 0.0);
        s.saturation_high = c(self.saturation_high, 0.0, 1.0, 1.0);
        s.saturation_softness = c(self.saturation_softness, 0.0, 1.0, 0.1);
        s.luma_low = c(self.luma_low, 0.0, 1.0, 0.0);
        s.luma_high = c(self.luma_high, 0.0, 1.0, 1.0);
        s.luma_softness = c(self.luma_softness, 0.0, 1.0, 0.1);
        if s.saturation_low > s.saturation_high { std::mem::swap(&mut s.saturation_low, &mut s.saturation_high); }
        if s.luma_low > s.luma_high { std::mem::swap(&mut s.luma_low, &mut s.luma_high); }
        s.hue_shift = c(self.hue_shift, -180.0, 180.0, 0.0);
        s.saturation = c(self.saturation, 0.0, 2.0, 1.0);
        s.brightness = c(self.brightness, -1.0, 1.0, 0.0);
        s.blur = c(self.blur, 0.0, 1.0, 0.0);
        s.temperature = c(self.temperature, -1.0, 1.0, 0.0);
        s.tint = c(self.tint, -1.0, 1.0, 0.0);
        s.contrast = c(self.contrast, -1.0, 1.0, 0.0);
        s
    }
}

/// The colour of a picture in Lab: each channel's mean and standard deviation.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct LabStats { pub mean: [f64; 3], pub deviation: [f64; 3] }

/// "Match to": moves this clip's colour statistics onto a reference frame's.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ColorMatch {
    pub source: LabStats,
    pub target: LabStats,
    /// 0 (no change) … 1 (full match).
    pub strength: f64,
    /// Matches the lightness too (else only colour).
    pub matches_lightness: bool,
}

impl ColorMatch {
    pub fn new(source: impl Into<LabStats>, target: impl Into<LabStats>, strength: f64) -> ColorMatch {
        ColorMatch { source: source.into(), target: target.into(), strength, matches_lightness: true }
    }
    pub fn clamped(&self) -> ColorMatch {
        let mut m = *self;
        m.strength = c(self.strength, 0.0, 1.0, 1.0);
        m
    }
}

/// A part of the grade that can be switched off without losing its settings (Lumetri's per-section switch).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GradeSection { Tone, Creative, Curves, Wheels, Secondary, Vignette }

impl GradeSection {
    pub const ALL: [GradeSection; 6] = [GradeSection::Tone, GradeSection::Creative, GradeSection::Curves,
                                        GradeSection::Wheels, GradeSection::Secondary, GradeSection::Vignette];
}

/// Sections in `GradeSection::ALL` order, each once; a name this version doesn't know (from a newer app) is dropped
/// rather than failing the file.
fn lenient_sections<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Vec<GradeSection>, D::Error> {
    let names: Option<Vec<Value>> = Option::deserialize(d)?;
    let names: Vec<GradeSection> = names.unwrap_or_default().into_iter()
        .filter_map(|v| serde_json::from_value(v).ok()).collect();
    Ok(GradeSection::ALL.into_iter().filter(|s| names.contains(s)).collect())
}

/// A grade as files have it: one secondary as `secondary` (files from before several), and when there are more, the
/// list as `secondaries` too (its first also as `secondary`, for older apps).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
struct GradeFile {
    #[serde(rename = "match", skip_serializing_if = "Option::is_none")]
    pub color_match: Option<ColorMatch>,
    pub curves: ColorCurves,
    /// Shadows.
    pub lift: ColorWheel,
    /// Midtones.
    pub gamma: ColorWheel,
    /// Highlights.
    pub gain: ColorWheel,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secondary: Option<HslSecondary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secondaries: Option<Vec<HslSecondary>>,
    /// Lumetri's Basic tone: highlights, shadows, whites and blacks. Written only when set, as Swift does.
    #[serde(skip_serializing_if = "ColorTone::is_default")]
    pub tone: ColorTone,
    /// Lumetri's Creative section: vibrance, faded film, sharpen and the tints.
    #[serde(skip_serializing_if = "CreativeLook::is_default")]
    pub creative: CreativeLook,
    /// Lumetri's vignette, over the whole frame.
    #[serde(skip_serializing_if = "GradeVignette::is_default")]
    pub vignette: GradeVignette,
    /// Sections switched off: kept, but not drawn. In `GradeSection::ALL` order, each once.
    #[serde(skip_serializing_if = "Vec::is_empty", deserialize_with = "lenient_sections")]
    pub off: Vec<GradeSection>,
}

/// Everything Lumetri-style a clip has on top of its basic correction and creative look.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(from = "GradeFile", into = "GradeFile")]
pub struct ColorGrade {
    pub color_match: Option<ColorMatch>,
    pub curves: ColorCurves,
    /// Shadows.
    pub lift: ColorWheel,
    /// Midtones.
    pub gamma: ColorWheel,
    /// Highlights.
    pub gain: ColorWheel,
    /// HSL secondaries, applied in order, each keyed on the colour the one before gave.
    pub secondaries: Vec<HslSecondary>,
    /// Lumetri's Basic tone: highlights, shadows, whites and blacks. Written only when set, as Swift does.
    pub tone: ColorTone,
    /// Lumetri's Creative section: vibrance, faded film, sharpen and the tints.
    pub creative: CreativeLook,
    /// Lumetri's vignette, over the whole frame.
    pub vignette: GradeVignette,
    /// Sections switched off: kept, but not drawn. In `GradeSection::ALL` order, each once.
    pub off: Vec<GradeSection>,
}

impl From<GradeFile> for ColorGrade {
    fn from(f: GradeFile) -> ColorGrade {
        ColorGrade { color_match: f.color_match, curves: f.curves, lift: f.lift, gamma: f.gamma, gain: f.gain,
                     secondaries: f.secondaries.unwrap_or_else(|| f.secondary.into_iter().collect()),
                     tone: f.tone, creative: f.creative, vignette: f.vignette, off: f.off }
    }
}

impl From<ColorGrade> for GradeFile {
    fn from(g: ColorGrade) -> GradeFile {
        let more = (g.secondaries.len() > 1).then(|| g.secondaries.clone());
        GradeFile { color_match: g.color_match, curves: g.curves, lift: g.lift, gamma: g.gamma, gain: g.gain,
                    secondary: g.secondaries.first().copied(), secondaries: more, tone: g.tone, creative: g.creative,
                    vignette: g.vignette, off: g.off }
    }
}

impl ColorGrade {
    /// The most secondaries a grade keeps.
    pub const MAX_SECONDARIES: usize = 8;
    /// The first secondary, for code that knows only one.
    pub fn secondary(&self) -> Option<HslSecondary> { self.secondaries.first().copied() }
    /// Changes nothing (how Swift decides to leave it out of the file is `==` the default: see `ColorAdjustment`).
    pub fn is_identity(&self) -> bool {
        self.color_match.is_none() && self.curves.is_identity() && self.wheels_are_neutral()
            && self.secondaries.iter().all(|s| s.is_identity())
            && self.tone.is_identity() && self.creative.is_identity() && self.vignette.is_identity() && self.off.is_empty()
    }
    pub fn is_on(&self, section: GradeSection) -> bool { !self.off.contains(&section) }
    /// What is drawn: the grade with its switched-off sections reset. Renderers draw this, not the grade itself.
    pub fn active(&self) -> ColorGrade {
        let mut g = self.clone();
        for section in std::mem::take(&mut g.off) {
            match section {
                GradeSection::Tone => g.tone = ColorTone::default(),
                GradeSection::Creative => g.creative = CreativeLook::default(),
                GradeSection::Curves => g.curves = ColorCurves::default(),
                GradeSection::Wheels => { g.lift = ColorWheel::default(); g.gamma = ColorWheel::default(); g.gain = ColorWheel::default(); }
                GradeSection::Secondary => g.secondaries.clear(),
                GradeSection::Vignette => g.vignette = GradeVignette::default(),
            }
        }
        g
    }
    pub fn wheels_are_neutral(&self) -> bool { self.lift.is_neutral() && self.gamma.is_neutral() && self.gain.is_neutral() }
    pub fn clamped(&self) -> ColorGrade {
        ColorGrade { color_match: self.color_match.map(|m| m.clamped()), curves: self.curves.clamped(), lift: self.lift.clamped(),
                     gamma: self.gamma.clamped(), gain: self.gain.clamped(), secondaries: self.secondaries.iter().take(ColorGrade::MAX_SECONDARIES).map(|s| s.clamped()).collect(),
                     tone: self.tone.clamped(), creative: self.creative.clamped(), vignette: self.vignette.clamped(),
                     off: GradeSection::ALL.into_iter().filter(|s| self.off.contains(s)).collect() }
    }
}

// MARK: Lumetri's tone, creative section and vignette (LumetriTone.swift)

/// Highlights, shadows, whites and blacks: each pushes one part of the tonal range up or down, −1…1.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ColorTone { pub highlights: f64, pub shadows: f64, pub whites: f64, pub blacks: f64 }

impl ColorTone {
    pub fn is_default(&self) -> bool { *self == ColorTone::default() }
    pub fn is_identity(&self) -> bool { self.is_default() }
    pub fn clamped(&self) -> ColorTone {
        let c = |v: f64| c(v, -1.0, 1.0, 0.0);
        ColorTone { highlights: c(self.highlights), shadows: c(self.shadows), whites: c(self.whites), blacks: c(self.blacks) }
    }
    /// The same push added to each channel (so the colour keeps its hue), weighted by where the colour's luma is.
    pub fn apply(&self, x: [f64; 3]) -> [f64; 3] {
        let y = clamp(luma(x), 0.0, 1.0);
        let (s, h) = (1.0 - ramp(y, 0.0, 0.6), ramp(y, 0.4, 1.0));
        let (b, w) = (1.0 - ramp(y, 0.0, 0.25), ramp(y, 0.75, 1.0));
        let push = 0.25 * (self.shadows * s + self.highlights * h) + 0.15 * (self.blacks * b + self.whites * w);
        x.map(|v| v + push)
    }
}

/// Vibrance, faded film, sharpen and split tints.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct CreativeLook {
    /// Saturation that grows the dull colours most, −1…1.
    pub vibrance: f64,
    /// Lifted blacks and softer contrast, 0…1.
    pub faded_film: f64,
    /// Edge contrast, −1…1; drawn by the renderer.
    pub sharpen: f64,
    pub shadow_tint_hue: f64,
    pub shadow_tint_amount: f64,
    pub highlight_tint_hue: f64,
    pub highlight_tint_amount: f64,
    /// Where shadows end and highlights begin, −1…1.
    pub tint_balance: f64,
}

impl CreativeLook {
    pub fn is_default(&self) -> bool { *self == CreativeLook::default() }
    /// Whether it changes anything (a tint's hue alone, or the balance, doesn't).
    pub fn is_identity(&self) -> bool {
        self.vibrance == 0.0 && self.faded_film == 0.0 && self.sharpen == 0.0 && self.shadow_tint_amount == 0.0
            && self.highlight_tint_amount == 0.0
    }
    pub fn clamped(&self) -> CreativeLook {
        let r = |v: f64, low: f64, high: f64| c(v, low, high, 0.0);
        let hue = |v: f64| if v.is_finite() { v - 360.0 * (v / 360.0).floor() } else { 0.0 };
        CreativeLook {
            vibrance: r(self.vibrance, -1.0, 1.0), faded_film: r(self.faded_film, 0.0, 1.0), sharpen: r(self.sharpen, -1.0, 1.0),
            shadow_tint_hue: hue(self.shadow_tint_hue), shadow_tint_amount: r(self.shadow_tint_amount, 0.0, 1.0),
            highlight_tint_hue: hue(self.highlight_tint_hue), highlight_tint_amount: r(self.highlight_tint_amount, 0.0, 1.0),
            tint_balance: r(self.tint_balance, -1.0, 1.0),
        }
    }
    /// Vibrance, faded film, then the tints (sharpen is the renderer's).
    pub fn apply(&self, x: [f64; 3]) -> [f64; 3] {
        let mut out = x;
        if self.vibrance != 0.0 {
            let (y, s) = (luma(out), hsv_of(out).1);
            let k = (1.0 + self.vibrance * (1.0 - s)).max(0.0);
            out = out.map(|v| y + (v - y) * k);
        }
        if self.faded_film != 0.0 {
            // Blacks lifted and contrast softened: towards a flatter line through dark grey.
            out = out.map(|v| v + (0.12 + v * 0.82 - v) * self.faded_film);
        }
        if self.shadow_tint_amount != 0.0 || self.highlight_tint_amount != 0.0 {
            let y = clamp(luma(out), 0.0, 1.0);
            let pivot = 0.5 + 0.25 * self.tint_balance;
            let (shadow, highlight) = (1.0 - ramp(y, 0.0, 2.0 * pivot), ramp(y, 2.0 * pivot - 1.0, 1.0));
            let chroma = |hue: f64| { let h = hue_color(hue); let l = luma(h); h.map(|v| v - l) };
            let (cs, ch) = (chroma(self.shadow_tint_hue), chroma(self.highlight_tint_hue));
            let (ks, kh) = (0.3 * self.shadow_tint_amount * shadow, 0.3 * self.highlight_tint_amount * highlight);
            out = [0, 1, 2].map(|i| out[i] + (cs[i] * ks + ch[i] * kh));
        }
        out
    }
}

/// Lumetri's vignette over the whole frame.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct GradeVignette {
    /// −1 (darker edges) … 1 (lighter edges).
    pub amount: f64,
    /// How far from the middle it starts, 0…1.
    pub midpoint: f64,
    /// −1 (towards the frame's rectangle) … 1 (a circle).
    pub roundness: f64,
    /// How soft its edge is, 0…1.
    pub feather: f64,
}

impl Default for GradeVignette {
    fn default() -> Self { GradeVignette { amount: 0.0, midpoint: 0.5, roundness: 0.0, feather: 0.5 } }
}

impl GradeVignette {
    pub fn is_default(&self) -> bool { *self == GradeVignette::default() }
    pub fn is_identity(&self) -> bool { self.amount == 0.0 }
    pub fn clamped(&self) -> GradeVignette {
        GradeVignette { amount: c(self.amount, -1.0, 1.0, 0.0), midpoint: c(self.midpoint, 0.0, 1.0, 0.5),
                        roundness: c(self.roundness, -1.0, 1.0, 0.0), feather: c(self.feather, 0.0, 1.0, 0.5) }
    }
    /// How much of the vignette is at a point of the frame, 0…1: `x`, `y` from the frame's centre in frame widths and
    /// heights (−0.5…0.5), `aspect` the frame's width over its height.
    pub fn strength(&self, x: f64, y: f64, aspect: f64) -> f64 {
        let a = if aspect.is_finite() && aspect > 0.0 { aspect } else { 1.0 };
        // Rounder: x measured more in frame heights (a circle at 1); squarer: a higher power (a rectangle at −1).
        let xs = x.abs() * 2.0 * (1.0 + (a - 1.0) * self.roundness.max(0.0));
        let ys = y.abs() * 2.0;
        let p = 2.0 * 4f64.powf((-self.roundness).max(0.0));
        let d = (xs.powf(p) + ys.powf(p)).powf(1.0 / p);
        let (r, soft) = (0.3 + 0.7 * self.midpoint, self.feather.max(0.01));
        ramp(d, r - soft / 2.0, r + soft / 2.0)
    }
    /// A colour at a point with the vignette: darker edges multiply towards black, lighter ones mix towards white.
    pub fn apply(&self, x: [f64; 3], px: f64, py: f64, aspect: f64) -> [f64; 3] {
        let m = self.strength(px, py, aspect) * self.amount;
        if m < 0.0 { x.map(|v| v * (1.0 + m)) } else { x.map(|v| v + (1.0 - v) * m) }
    }
}

// MARK: The creative look

fn d_intensity() -> f64 { 1.0 }

/// A creative look (`.cube` file or a built-in look) on a clip, by id.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LutReference {
    /// A built-in look's `"builtin.<name>"`, or an imported table's id.
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// How much of the look is mixed in, 0…1.
    #[serde(default = "d_intensity")]
    pub intensity: f64,
    /// Animation of the intensity, in the clip's source time; empty: not animated.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub intensity_keyframes: Vec<Keyframe>,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl LutReference {
    pub fn new(id: &str, name: &str, intensity: f64) -> LutReference {
        LutReference { id: id.into(), name: name.into(), intensity, intensity_keyframes: vec![], extra: Map::new() }
    }
    /// A built-in look at full strength.
    pub fn built_in(look: BuiltInLook) -> LutReference {
        LutReference::new(&format!("builtin.{}", look.raw()), look.title(), 1.0)
    }
    pub fn built_in_look(&self) -> Option<BuiltInLook> { self.id.strip_prefix("builtin.").and_then(BuiltInLook::read) }
    /// The intensity at a source time (animated when it has keyframes).
    pub fn intensity_at(&self, source: Time) -> f64 { clamp(keyframe_value(&self.intensity_keyframes, source, self.intensity), 0.0, 1.0) }
    pub fn clamped(&self) -> LutReference {
        let mut r = self.clone();
        r.intensity = c(self.intensity, 0.0, 1.0, 1.0);
        let mut keys: Vec<Keyframe> = self.intensity_keyframes.iter().filter(|k| k.value.is_finite())
            .map(|k| Keyframe { value: clamp(k.value, 0.0, 1.0), easing: k.easing.normalized(), ..*k }).collect();
        // Stable, as Swift's sort keeps equal times in order here (they are then merged, the last one kept).
        keys.sort_by_key(|k| k.time);
        let mut unique: Vec<Keyframe> = vec![];
        for k in keys {
            match unique.last_mut() {
                Some(last) if last.time == k.time => *last = k,
                _ => unique.push(k),
            }
        }
        r.intensity_keyframes = unique;
        r
    }
}

// MARK: The basic correction

fn zero() -> f64 { 0.0 }
fn one() -> f64 { 1.0 }

/// A clip's colour correction. The identity changes nothing.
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
    /// −1 (cooler)…1 (warmer).
    #[serde(default = "zero")]
    pub temperature: f64,
    /// −1 (greener)…1 (more magenta).
    #[serde(default = "zero")]
    pub tint: f64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub lut: Option<LutReference>,
    // Written only when it isn't the default, as Swift does.
    #[serde(skip_serializing_if = "is_default_grade", default)]
    pub grade: ColorGrade,
    /// Keyframes of the numbers that are animated (color_keyframes.rs), in source time; written only when there are
    /// some, as Swift does.
    #[serde(skip_serializing_if = "BTreeMap::is_empty", default, deserialize_with = "crate::color_keyframes::lenient_color_keyframes")]
    pub keyframes: BTreeMap<crate::color_keyframes::ColorParameter, Vec<Keyframe>>,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

fn is_default_grade(g: &ColorGrade) -> bool { *g == ColorGrade::default() }

impl Default for ColorAdjustment {
    fn default() -> Self {
        ColorAdjustment { exposure: 0.0, contrast: 1.0, saturation: 1.0, temperature: 0.0, tint: 0.0, lut: None,
                          grade: ColorGrade::default(), keyframes: BTreeMap::new(), extra: Map::new() }
    }
}

impl ColorAdjustment {
    pub fn identity() -> ColorAdjustment { ColorAdjustment::default() }
    /// A clip's colour as saved; what can't be read (a damaged file) is taken as no colour change.
    pub fn read(v: &Value) -> ColorAdjustment { serde_json::from_value(v.clone()).unwrap_or_default() }
    pub fn of(clip: &Clip) -> ColorAdjustment { ColorAdjustment::read(&clip.color) }
    pub fn encode(&self) -> Value { self.to_value() }
    /// The basic correction at its defaults (the look and the grade aside).
    pub fn basic_is_default(&self) -> bool {
        let d = ColorAdjustment::default();
        [self.exposure, self.contrast, self.saturation, self.temperature, self.tint] == [d.exposure, d.contrast, d.saturation, d.temperature, d.tint]
    }
    pub fn is_identity(&self) -> bool { *self == ColorAdjustment::default() }
    /// Only the basic correction (exposure … tint) is set.
    pub fn is_basic_only(&self) -> bool { self.lut.is_none() && self.grade.is_identity() }
    pub fn clamped(&self) -> ColorAdjustment {
        ColorAdjustment {
            exposure: c(self.exposure, -3.0, 3.0, 0.0), contrast: c(self.contrast, 0.0, 2.0, 1.0),
            saturation: c(self.saturation, 0.0, 2.0, 1.0), temperature: c(self.temperature, -1.0, 1.0, 0.0),
            tint: c(self.tint, -1.0, 1.0, 0.0), lut: self.lut.as_ref().map(|l| l.clamped()), grade: self.grade.clamped(),
            keyframes: ColorAdjustment::clamped_keyframes(&self.keyframes), extra: self.extra.clone(),
        }
    }
    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("a colour always encodes") }
}

// MARK: Built-in looks (BuiltInLooks.swift)

/// The creative looks that come with the app, made in code.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuiltInLook { TealOrange, WarmFilm, CoolNight, BleachBypass, VividGaming, BlackAndWhite }

fn smooth(x: f64) -> f64 { let t = x.clamp(0.0, 1.0); t * t * (3.0 - 2.0 * t) }
fn ramp(x: f64, a: f64, b: f64) -> f64 {
    if b <= a { return if x >= a { 1.0 } else { 0.0 }; }
    smooth((x - a) / (b - a))
}
fn saturate(c: [f64; 3], amount: f64) -> [f64; 3] { let y = luma(c); c.map(|v| y + (v - y) * amount) }
fn s_curve(c: [f64; 3], amount: f64) -> [f64; 3] { c.map(|x| { let t = x.clamp(0.0, 1.0); t + (smooth(t) - t) * amount * 2.0 }) }
fn roll_off(x: f64) -> f64 { if x < 0.8 { x } else { 0.8 + 0.2 * (1.0 - (-(x - 0.8) / 0.2).exp()) } }
fn overlay(base: f64, blend: f64) -> f64 { if base < 0.5 { 2.0 * base * blend } else { 1.0 - 2.0 * (1.0 - base) * (1.0 - blend) } }

impl BuiltInLook {
    pub const ALL: [BuiltInLook; 6] = [BuiltInLook::TealOrange, BuiltInLook::WarmFilm, BuiltInLook::CoolNight,
                                       BuiltInLook::BleachBypass, BuiltInLook::VividGaming, BuiltInLook::BlackAndWhite];
    /// The size of the tables made from them: as on the iPad.
    pub const CUBE_SIZE: usize = 33;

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

    /// The look's colour function on display colours 0…1.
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
                let d = (h - 30.0).abs();
                let warm = 1.0 - ramp(d.min(360.0 - d), 20.0, 70.0);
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
                [0, 1, 2].map(|i| desat[i] + (overlay(desat[i], y) - desat[i]) * 0.7)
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

/// What "Auto" found: exposure to add, and the gain and lift that make the brightest and darkest areas neutral.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AutoColorResult { pub exposure: f64, pub gain: ColorWheel, pub lift: ColorWheel }

impl Clip {
    /// The clip's colour (the identity when it can't be read).
    pub fn color_adjustment(&self) -> ColorAdjustment { serde_json::from_value(self.color.clone()).unwrap_or_default() }
    pub fn set_color_adjustment(&mut self, color: &ColorAdjustment) { self.color = color.to_value(); }
}

// MARK: Edits

impl Project {
    pub(crate) fn change_color<T>(&mut self, clip_id: Id, change: impl FnOnce(&Project, &Clip, &mut ColorAdjustment) -> EditResult<T>) -> EditResult<T> {
        let (t, c) = self.unlocked(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let before = clip.color_adjustment();
        let mut color = before.clone();
        let out = change(self, &clip, &mut color)?;
        // Written back only when it changed, so a change to nothing is no undo step (as in Swift).
        if color != before { self.tracks[t].clips[c].set_color_adjustment(&color); }
        Ok(out)
    }

    /// Gives a clip a creative look (None takes it away). Its intensity is the reference's, 0…1.
    pub fn set_lut(&mut self, lut: Option<&LutReference>, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| {
            if lut.is_some_and(|l| l.id.is_empty() || !l.intensity.is_finite()) { return Err(EditError::OutOfRange); }
            color.lut = lut.map(|l| l.clamped());
            Ok(())
        })
    }

    /// Sets the look's intensity. Without keyframes it sets the value; with keyframes it sets (adds or replaces)
    /// the keyframe at `time` (a timeline time inside the clip).
    pub fn set_lut_intensity(&mut self, value: f64, clip_id: Id, time: Option<Time>) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let Some(lut) = color.lut.as_mut().filter(|_| value.is_finite()) else { return Err(EditError::OutOfRange) };
            let v = clamp(value, 0.0, 1.0);
            if lut.intensity_keyframes.is_empty() {
                lut.intensity = v;
            } else {
                let time = time.ok_or(EditError::OutOfRange)?;
                lut.intensity_keyframes.set_key(project.keyframe_time(clip, time)?, v, None, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Turns animation of the look's intensity on (a first keyframe at `time` with its value now) or off (it keeps
    /// the value it has at `time`).
    pub fn set_lut_intensity_keyframing(&mut self, on: bool, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            let Some(lut) = color.lut.as_mut() else { return Err(EditError::OutOfRange) };
            if on == !lut.intensity_keyframes.is_empty() { return Ok(()); }
            if on {
                lut.intensity_keyframes = vec![Keyframe::new(project.keyframe_time(clip, time)?, lut.intensity, Easing::Linear)];
            } else {
                let at = project.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
                lut.intensity = lut.intensity_at(clip.source_time(at));
                lut.intensity_keyframes.clear();
            }
            Ok(())
        })
    }

    /// Changes how the look's intensity goes on from its keyframe at a timeline time, keeping its value. Nothing
    /// happens when there is no keyframe there (or no look).
    pub fn set_lut_intensity_keyframe_easing(&mut self, easing: Easing, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if let Some(lut) = color.lut.as_mut() {
                let at = clip.source_time(project.settings.frame_rate.snap(time));
                lut.intensity_keyframes.set_key_easing(easing, at, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Removes the look's intensity keyframe at a timeline time (if there is one there).
    pub fn remove_lut_intensity_keyframe(&mut self, clip_id: Id, time: Time) -> EditResult<()> {
        self.change_color(clip_id, |project, clip, color| {
            if let Some(lut) = color.lut.as_mut() {
                let at = clip.source_time(project.settings.frame_rate.snap(time));
                lut.intensity_keyframes.remove_key(at, project.tolerance_for(clip));
            }
            Ok(())
        })
    }

    /// Replaces a clip's grade (kept in range).
    pub fn set_grade(&mut self, grade: &ColorGrade, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| { color.grade = grade.clamped(); Ok(()) })
    }

    /// Applies what "Auto" found: exposure is set, the gain and lift wheels' colour (not their luma) are replaced.
    pub fn apply_auto_color(&mut self, result: &AutoColorResult, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| {
            color.exposure = result.exposure;
            color.grade.gain = ColorWheel { luma: color.grade.gain.luma, ..result.gain };
            color.grade.lift = ColorWheel { luma: color.grade.lift.luma, ..result.lift };
            *color = color.clamped();
            Ok(())
        })
    }

    /// Sets (or with None removes) a clip's colour match.
    pub fn set_color_match(&mut self, color_match: Option<&ColorMatch>, clip_id: Id) -> EditResult<()> {
        self.change_color(clip_id, |_, _, color| { color.grade.color_match = color_match.map(|m| m.clamped()); Ok(()) })
    }

    /// The clips that use a look, by its id (to warn before an imported table is deleted).
    pub fn clips_using_lut(&self, id: &str) -> Vec<Id> {
        self.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.color_adjustment().lut.is_some_and(|l| l.id == id)).map(|c| c.id).collect()
    }
}
