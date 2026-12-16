//! Colour: the light curve pictures are stored in, the basic correction (exposure, contrast, saturation, white
//! balance), the grade (colour match, creative look, curves, colour wheels, HSL secondary) and the built-in looks.
//!
//! How the iPad does it (Compositor.adjust, ColorGradeRenderer, ColorKernels.metal), and so how this does it:
//! - Core Image works in linear light. Pictures are decoded from Rec. 709 into linear light, corrected there, and
//!   encoded back when drawn. So exposure, contrast, saturation and white balance work on linear values:
//!   exposure multiplies by 2^stops (CIExposureAdjust); contrast and saturation are CIColorControls'
//!   `(c − 0.5)·contrast + 0.5` and a mix towards luma; white balance (CITemperatureAndTint) adapts the picture
//!   from a white at 6500 K + 3000 K × temperature, tint 100 × tint, to one at 6500 K.
//! - The grade works on display colours (Rec. 709 encoded, 0…1), as colourists' tools and `.cube` files expect:
//!   ColorGradeRenderer converts to that space, grades, and converts back. The maths is ColorGrade.swift's.

use super::look::{ColorAdjustment, ColorMatch, Curves, Grade, HueCurve, Secondary, Wheel};
use super::lut::{CubeLut, LutLibrary};
use editor_core::Time;
use std::sync::{Arc, OnceLock};

// MARK: Light

/// Rec. 709's curve undone: a stored value (0…1) to linear light. Below 0 and above 1 it is extended (mirrored
/// below 0), as Core Image's extended range is.
#[inline]
pub fn to_linear(v: f32) -> f32 {
    let a = v.abs();
    let l = if a < 0.081 { a / 4.5 } else { ((a + 0.099) / 1.099).powf(1.0 / 0.45) };
    l.copysign(v)
}

/// Linear light to Rec. 709's stored value.
#[inline]
pub fn to_display(l: f32) -> f32 {
    let a = l.abs();
    let v = if a < 0.018 { a * 4.5 } else { 1.099 * a.powf(0.45) - 0.099 };
    v.copysign(l)
}

/// Every 8-bit stored value in linear light.
pub fn linear_table() -> &'static [f32; 256] {
    static TABLE: OnceLock<[f32; 256]> = OnceLock::new();
    TABLE.get_or_init(|| std::array::from_fn(|i| to_linear(i as f32 / 255.0)))
}

const ENCODE_STEPS: usize = 8192;

/// Linear light 0…1 to an 8-bit stored value (0…255 as a float, not rounded), from a fine table: far quicker
/// than the power and within a hundredth of a step of it.
#[inline]
pub fn encode_255(l: f32) -> f32 {
    let table = encode_table();
    // The steepest part of the curve (near black) is straight, so the table is exact there.
    if l.is_nan() || l <= 0.0 { return 0.0; }
    if l >= 1.0 { return 255.0; }
    let x = l * ENCODE_STEPS as f32;
    let i = (x as usize).min(ENCODE_STEPS - 1);
    let f = x - i as f32;
    table[i] + (table[i + 1] - table[i]) * f
}

fn encode_table() -> &'static [f32; ENCODE_STEPS + 1] {
    static TABLE: OnceLock<Box<[f32; ENCODE_STEPS + 1]>> = OnceLock::new();
    TABLE.get_or_init(|| Box::new(std::array::from_fn(|i| to_display(i as f32 / ENCODE_STEPS as f32) * 255.0)))
}

/// `to_display` by the same table for 0…1 (the grade runs this for every pixel), exactly outside it.
#[inline]
pub fn to_display_fast(l: f32) -> f32 {
    if (0.0..=1.0).contains(&l) { encode_255(l) / 255.0 } else { to_display(l) }
}

const DECODE_STEPS: usize = 4096;

/// `to_linear` from a fine table for 0…1, exactly outside it.
#[inline]
pub fn to_linear_fast(v: f32) -> f32 {
    static TABLE: OnceLock<Box<[f32; DECODE_STEPS + 1]>> = OnceLock::new();
    if !(0.0..=1.0).contains(&v) { return to_linear(v); }
    let table = TABLE.get_or_init(|| Box::new(std::array::from_fn(|i| to_linear(i as f32 / DECODE_STEPS as f32))));
    let x = v * DECODE_STEPS as f32;
    let i = (x as usize).min(DECODE_STEPS - 1);
    table[i] + (table[i + 1] - table[i]) * (x - i as f32)
}

/// Rec. 709 luma weights (the grade's).
pub const LUMA: [f32; 3] = [0.2126, 0.7152, 0.0722];
#[inline]
pub fn luma(c: [f32; 3]) -> f32 { c[0] * LUMA[0] + c[1] * LUMA[1] + c[2] * LUMA[2] }
fn luma64(c: [f64; 3]) -> f64 { c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722 }

// MARK: The basic correction

/// Exposure, contrast and saturation, and white balance, on linear unpremultiplied colours, in the iPad's order.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Basic {
    gain: f32,
    contrast: f32,
    saturation: f32,
    controls: bool,
    white: Option<[[f32; 3]; 3]>,
}

impl Basic {
    /// None when it changes nothing.
    pub fn new(c: &ColorAdjustment) -> Option<Basic> {
        let controls = c.contrast != 1.0 || c.saturation != 1.0;
        let white = (c.temperature != 0.0 || c.tint != 0.0).then(|| white_balance(c.temperature, c.tint));
        if c.exposure == 0.0 && !controls && white.is_none() { return None; }
        Some(Basic { gain: (2f64).powf(c.exposure) as f32, contrast: c.contrast as f32, saturation: c.saturation as f32,
                     controls, white })
    }

    #[inline]
    pub fn apply(&self, mut c: [f32; 3]) -> [f32; 3] {
        if self.gain != 1.0 { for v in &mut c { *v *= self.gain; } }
        if self.controls {
            // CIColorControls' own luma weights.
            let y = c[0] * 0.2125 + c[1] * 0.7154 + c[2] * 0.0721;
            for v in &mut c { *v = ((y + (*v - y) * self.saturation) - 0.5) * self.contrast + 0.5; }
        }
        if let Some(m) = &self.white {
            c = [m[0][0] * c[0] + m[0][1] * c[1] + m[0][2] * c[2],
                 m[1][0] * c[0] + m[1][1] * c[1] + m[1][2] * c[2],
                 m[2][0] * c[0] + m[2][1] * c[1] + m[2][2] * c[2]];
        }
        c
    }
}

/// Robertson's isotemperature lines (mired, u, v, slope), as the DNG specification gives them.
const ROBERTSON: [[f64; 4]; 31] = [
    [0.0, 0.18006, 0.26352, -0.24341], [10.0, 0.18066, 0.26589, -0.25479], [20.0, 0.18133, 0.26846, -0.26876],
    [30.0, 0.18208, 0.27119, -0.28539], [40.0, 0.18293, 0.27407, -0.30470], [50.0, 0.18388, 0.27709, -0.32675],
    [60.0, 0.18494, 0.28021, -0.35156], [70.0, 0.18611, 0.28342, -0.37915], [80.0, 0.18740, 0.28668, -0.40955],
    [90.0, 0.18880, 0.28997, -0.44278], [100.0, 0.19032, 0.29326, -0.47888], [125.0, 0.19462, 0.30141, -0.58204],
    [150.0, 0.19962, 0.30921, -0.70471], [175.0, 0.20525, 0.31647, -0.84901], [200.0, 0.21142, 0.32312, -1.0182],
    [225.0, 0.21807, 0.32909, -1.2168], [250.0, 0.22511, 0.33439, -1.4512], [275.0, 0.23247, 0.33904, -1.7298],
    [300.0, 0.24010, 0.34308, -2.0637], [325.0, 0.24702, 0.34655, -2.4681], [350.0, 0.25591, 0.34951, -2.9641],
    [375.0, 0.26400, 0.35200, -3.5814], [400.0, 0.27218, 0.35407, -4.3633], [425.0, 0.28039, 0.35577, -5.3762],
    [450.0, 0.28863, 0.35714, -6.7262], [475.0, 0.29685, 0.35823, -8.5955], [500.0, 0.30505, 0.35907, -11.324],
    [525.0, 0.31320, 0.35968, -15.628], [550.0, 0.32129, 0.36011, -23.325], [575.0, 0.32931, 0.36038, -40.770],
    [600.0, 0.33724, 0.36051, -116.45],
];

/// The chromaticity (x, y) of a white at a colour temperature (kelvin) and tint, as the DNG SDK works it out:
/// along the Planckian locus, then the tint across it (−150…150 green…magenta).
pub fn white_xy(kelvin: f64, tint: f64) -> (f64, f64) {
    let r = 1.0e6 / kelvin.max(1000.0);
    let offset = tint * (1.0 / -3000.0);
    for i in 0..30 {
        if r < ROBERTSON[i + 1][0] || i == 29 {
            let (a, b) = (ROBERTSON[i], ROBERTSON[i + 1]);
            let f = (b[0] - r) / (b[0] - a[0]);
            let mut u = a[1] * f + b[1] * (1.0 - f);
            let mut v = a[2] * f + b[2] * (1.0 - f);
            let (len1, len2) = ((1.0 + a[3] * a[3]).sqrt(), (1.0 + b[3] * b[3]).sqrt());
            let (uu1, vv1, uu2, vv2) = (1.0 / len1, a[3] / len1, 1.0 / len2, b[3] / len2);
            let (mut uu3, mut vv3) = (uu1 * f + uu2 * (1.0 - f), vv1 * f + vv2 * (1.0 - f));
            let len3 = (uu3 * uu3 + vv3 * vv3).sqrt();
            uu3 /= len3;
            vv3 /= len3;
            u += uu3 * offset;
            v += vv3 * offset;
            let d = u - 4.0 * v + 2.0;
            return (1.5 * u / d, v / d);
        }
    }
    unreachable!()
}

type M3 = [[f64; 3]; 3];
fn mul(a: &M3, b: &M3) -> M3 { std::array::from_fn(|i| std::array::from_fn(|j| (0..3).map(|k| a[i][k] * b[k][j]).sum())) }
fn mulv(a: &M3, v: [f64; 3]) -> [f64; 3] { std::array::from_fn(|i| (0..3).map(|k| a[i][k] * v[k]).sum()) }

const RGB_TO_XYZ: M3 = [[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]];
const XYZ_TO_RGB: M3 = [[3.2404542, -1.5371385, -0.4985314], [-0.9692660, 1.8760108, 0.0415560], [0.0556434, -0.2040259, 1.0572252]];
const BRADFORD: M3 = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]];
const BRADFORD_INV: M3 = [[0.9869929, -0.1470543, 0.1599627], [0.4323053, 0.5183603, 0.0492912], [-0.0085287, 0.0400428, 0.9684867]];

/// The white balance as a matrix on linear Rec. 709: the picture is taken as lit by a white at
/// 6500 + 3000 × temperature kelvin and tint 100 × tint, and adapted (Bradford) to a white at 6500 K. A bluer light
/// assumed makes the result warmer, a greener one makes it more magenta.
pub fn white_balance(temperature: f64, tint: f64) -> [[f32; 3]; 3] {
    let cone = |(x, y): (f64, f64)| mulv(&BRADFORD, [x / y, 1.0, (1.0 - x - y) / y]);
    let from = cone(white_xy(6500.0 + 3000.0 * temperature, 100.0 * tint));
    let to = cone(white_xy(6500.0, 0.0));
    let scale = [[to[0] / from[0], 0.0, 0.0], [0.0, to[1] / from[1], 0.0], [0.0, 0.0, to[2] / from[2]]];
    let m = mul(&XYZ_TO_RGB, &mul(&BRADFORD_INV, &mul(&scale, &mul(&BRADFORD, &RGB_TO_XYZ))));
    std::array::from_fn(|i| std::array::from_fn(|j| m[i][j] as f32))
}

// MARK: The grade

/// Monotone cubic interpolation (Fritsch–Carlson): through every point, never overshooting between two; flat
/// beyond the first and last.
pub struct MonotoneCubic { xs: Vec<f64>, ys: Vec<f64>, tangents: Vec<f64> }

impl MonotoneCubic {
    pub fn new(points: &[(f64, f64)]) -> MonotoneCubic {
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

    pub fn value(&self, x: f64) -> f64 {
        let (Some(&first), Some(&last)) = (self.xs.first(), self.xs.last()) else { return x };
        if self.xs.len() == 1 || x <= first { return self.ys[0]; }
        if x >= last { return self.ys[self.ys.len() - 1]; }
        let high = self.xs.partition_point(|&v| v <= x).min(self.xs.len() - 1);
        let low = high - 1;
        let h = self.xs[high] - self.xs[low];
        if h <= 0.0 { return self.ys[high]; }
        let t = (x - self.xs[low]) / h;
        let (t2, t3) = (t * t, t * t * t);
        (2.0 * t3 - 3.0 * t2 + 1.0) * self.ys[low] + (t3 - 2.0 * t2 + t) * h * self.tangents[low]
            + (-2.0 * t3 + 3.0 * t2) * self.ys[high] + (t3 - t2) * h * self.tangents[high]
    }
}

/// A tone curve's value at x (the reference, `ToneCurve.value(at:)`), for the tests of the fast curve.
#[cfg(test)]
pub fn tone_value(points: &[(f64, f64)], x: f64) -> f64 {
    if points.is_empty() || points == [(0.0, 0.0), (1.0, 1.0)] { return x; }
    MonotoneCubic::new(points).value(x)
}

/// Hue vs saturation's multiplier at a hue in turns (`HueCurve.value(atHue:)`): wraps round.
pub fn hue_value(points: &[(f64, f64)], hue: f64) -> f64 {
    if points.iter().all(|p| p.1 == 1.0) { return 1.0; }
    if points.len() == 1 { return points[0].1; }
    let h = hue - hue.floor();
    let ring: Vec<(f64, f64)> = points.iter().map(|p| (p.0 - 1.0, p.1))
        .chain(points.iter().copied()).chain(points.iter().map(|p| (p.0 + 1.0, p.1))).collect();
    MonotoneCubic::new(&ring).value(h)
}

const TABLE: usize = 1024;

/// A curve baked into a table, read with linear steps between entries.
struct Table(Vec<f32>);

impl Table {
    fn tone(points: &[(f64, f64)]) -> Table {
        let c = MonotoneCubic::new(points);
        Table((0..TABLE).map(|i| c.value(i as f64 / (TABLE - 1) as f64) as f32).collect())
    }
    /// For 0…1 (clamped).
    #[inline]
    fn at(&self, x: f32) -> f32 {
        let x = if x.is_nan() { 0.0 } else { x.clamp(0.0, 1.0) } * (TABLE - 1) as f32;
        let i = (x as usize).min(TABLE - 2);
        let f = x - i as f32;
        self.0[i] + (self.0[i + 1] - self.0[i]) * f
    }
}

/// Hue in degrees 0..<360 and saturation, HSV (the kernels' `gradeHueSat`).
#[inline]
pub fn hue_sat(c: [f32; 3]) -> (f32, f32) {
    let hi = c[0].max(c[1]).max(c[2]);
    let lo = c[0].min(c[1]).min(c[2]);
    let delta = hi - lo;
    let mut hue = 0.0;
    if delta > 0.0 {
        hue = if hi == c[0] { ((c[1] - c[2]) / delta + 6.0) % 6.0 }
              else if hi == c[1] { (c[2] - c[0]) / delta + 2.0 }
              else { (c[0] - c[1]) / delta + 4.0 };
        hue *= 60.0;
    }
    (hue, if hi > 0.0 { delta / hi } else { 0.0 })
}

/// 0 at or below a, 1 at or above b, smooth between; a step at a when the two meet.
#[inline]
pub fn ramp(x: f32, a: f32, b: f32) -> f32 {
    if b <= a { return if x >= a { 1.0 } else { 0.0 }; }
    let t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

struct CurveOps {
    luma: Option<Table>,
    channels: Option<[Table; 3]>,
    /// Hue vs saturation, hue vs hue, hue vs luma: entry i is hue i / TABLE, wrapping.
    hue: Option<Vec<f32>>,
    hue_hue: Option<Vec<f32>>,
    hue_luma: Option<Vec<f32>>,
    luma_sat: Option<Table>,
    sat_sat: Option<Table>,
}

/// A hue curve's table read at a hue in degrees (wrapping).
#[inline]
fn hue_at(t: &[f32], degrees: f32) -> f32 {
    let h = degrees / 360.0 * TABLE as f32;
    let i0 = (h as usize).min(TABLE - 1);
    let f = h - i0 as f32;
    let i1 = if i0 + 1 >= TABLE { 0 } else { i0 + 1 };
    t[i0] + (t[i1] - t[i0]) * f
}

/// Turns a colour's hue round the grey axis (`editor_core::color::rotate_hue`).
#[inline]
pub fn rotate_hue(c: [f32; 3], cos: f32, sin: f32) -> [f32; 3] {
    let k = 1.0 / 3.0f32;
    let r3 = k.sqrt();
    let m0 = [cos + (1.0 - cos) * k, k * (1.0 - cos) - r3 * sin, k * (1.0 - cos) + r3 * sin];
    let m1 = [k * (1.0 - cos) + r3 * sin, cos + k * (1.0 - cos), k * (1.0 - cos) - r3 * sin];
    let m2 = [k * (1.0 - cos) - r3 * sin, k * (1.0 - cos) + r3 * sin, cos + k * (1.0 - cos)];
    let dot = |a: [f32; 3]| a[0] * c[0] + a[1] * c[1] + a[2] * c[2];
    [dot(m0), dot(m1), dot(m2)]
}

impl CurveOps {
    fn new(c: &Curves) -> CurveOps {
        CurveOps {
            luma: (!c.luma.is_identity()).then(|| Table::tone(&c.luma.points)),
            channels: (!c.channels_identity()).then(|| {
                let t = |p: &[(f64, f64)]| if p.is_empty() || p == [(0.0, 0.0), (1.0, 1.0)] {
                    Table::tone(&[(0.0, 0.0), (1.0, 1.0)])
                } else { Table::tone(p) };
                [t(&c.red.points), t(&c.green.points), t(&c.blue.points)]
            }),
            // Entry i is hue i / TABLE; the table wraps.
            hue: hue_table(&c.hue_vs_saturation),
            hue_hue: hue_table(&c.hue_vs_hue),
            hue_luma: hue_table(&c.hue_vs_luma),
            luma_sat: (!c.luma_vs_saturation.is_identity()).then(|| Table::tone(&c.luma_vs_saturation.points)),
            sat_sat: (!c.saturation_vs_saturation.is_identity()).then(|| Table::tone(&c.saturation_vs_saturation.points)),
        }
    }

    #[inline]
    fn apply(&self, mut c: [f32; 3]) -> [f32; 3] {
        if let Some(t) = &self.luma {
            let y = luma(c);
            let d = t.at(y) - y;
            for v in &mut c { *v += d; }
        }
        if let Some([r, g, b]) = &self.channels { c = [r.at(c[0]), g.at(c[1]), b.at(c[2])]; }
        // The hue and saturation curves all read the colour as it comes out of the RGB curves
        // (`editor_core::color::ColorCurves::apply`): saturation, then hue, then brightness.
        if self.hue.is_some() || self.hue_hue.is_some() || self.hue_luma.is_some() || self.luma_sat.is_some() || self.sat_sat.is_some() {
            let (h, sat) = hue_sat(c);
            let y = luma(c);
            let mut k = 1.0;
            if let Some(t) = &self.hue { k *= hue_at(t, h); }
            if let Some(t) = &self.luma_sat { k *= t.at(y); }
            if let Some(t) = &self.sat_sat { k *= t.at(sat); }
            if k != 1.0 { for v in &mut c { *v = y + (*v - y) * k; } }
            if let Some(t) = &self.hue_hue {
                let turn = ((hue_at(t, h) - 1.0) * 180.0).to_radians();
                if turn != 0.0 { c = rotate_hue(c, turn.cos(), turn.sin()); }
            }
            if let Some(t) = &self.hue_luma {
                let d = (hue_at(t, h) - 1.0) * 0.5 * sat.clamp(0.0, 1.0);
                for v in &mut c { *v += d; }
            }
        }
        c
    }
}

/// A hue curve's table, None when it changes nothing.
fn hue_table(c: &HueCurve) -> Option<Vec<f32>> {
    (!c.is_identity()).then(|| (0..TABLE).map(|i| hue_value(&c.points, i as f64 / TABLE as f64) as f32).collect())
}

/// The colour wheels: per channel x·(1 + gain), then + lift·(1 − x), then x^(2^−gamma), the sign kept below 0.
#[inline]
pub fn wheels(c: [f32; 3], lift: [f32; 3], gamma: [f32; 3], gain: [f32; 3]) -> [f32; 3] {
    std::array::from_fn(|i| {
        let mut x = c[i] * (1.0 + gain[i]);
        x += lift[i] * (1.0 - x);
        let p = (-gamma[i]).exp2();
        if x < 0.0 { -(-x).powf(p) } else { x.powf(p) }
    })
}

/// HSL secondary, ready to draw (the kernel's `gradeSecondary`).
pub struct SecondaryOps { s: Secondary, cos: f32, sin: f32 }

impl SecondaryOps {
    pub fn new(s: Secondary) -> SecondaryOps {
        let turn = s.hue_shift.to_radians();
        SecondaryOps { s, cos: turn.cos() as f32, sin: turn.sin() as f32 }
    }

    pub fn settings(&self) -> &Secondary { &self.s }

    #[inline]
    fn apply(&self, c: [f32; 3]) -> [f32; 3] { self.apply_with(c, self.mask(c)) }

    /// How much a colour is picked, 0…1 (`HslSecondary::mask`).
    #[inline]
    pub fn mask(&self, c: [f32; 3]) -> f32 {
        let s = &self.s;
        let (h, sat) = hue_sat(c);
        let mut d = (h - s.hue as f32).abs() % 360.0;
        d = d.min(360.0 - d);
        let (range, soft) = (s.hue_range as f32, s.hue_softness as f32);
        let mh = 1.0 - ramp(d, range, range + soft);
        let (sl, shi, ss) = (s.saturation_low as f32, s.saturation_high as f32, s.saturation_softness as f32);
        let ms = ramp(sat, sl - ss, sl) * (1.0 - ramp(sat, shi, shi + ss));
        let y = luma(c);
        let (ll, lh, ls) = (s.luma_low as f32, s.luma_high as f32, s.luma_softness as f32);
        let ml = ramp(y, ll - ls, ll) * (1.0 - ramp(y, lh, lh + ls));
        let m = mh * ms * ml;
        if s.invert { 1.0 - m } else { m }
    }

    /// The secondary with its key `m` given (a blurred one: `Secondary::blur`), as `HslSecondary::apply`.
    #[inline]
    pub fn apply_with(&self, c: [f32; 3], m: f32) -> [f32; 3] {
        let s = &self.s;
        if s.show_mask {
            let y = luma(c);
            return match s.preview { 1 => c.map(|v| v * m), 2 => [m; 3], _ => c.map(|v| y + (v - y) * m) };
        }
        let t = rotate_hue(c, self.cos, self.sin);
        let y2 = luma(t);
        let (sat_k, bright) = (s.saturation as f32, s.brightness as f32);
        let mut out: [f32; 3] = std::array::from_fn(|i| y2 + (t[i] - y2) * sat_k + bright);
        if s.contrast != 0.0 { out = out.map(|v| (v - 0.5) * (1.0 + s.contrast as f32) + 0.5); }
        if s.temperature != 0.0 || s.tint != 0.0 {
            let (t, n) = (s.temperature as f32, s.tint as f32);
            out = [out[0] + 0.1 * t + 0.05 * n, out[1] - 0.1 * n, out[2] - 0.1 * t + 0.05 * n];
        }
        std::array::from_fn(|i| c[i] + (out[i] - c[i]) * m)
    }
}

/// Everything after the basic correction, ready to draw at one moment: match, look (by its intensity), curves,
/// wheels, secondary. Works on display (encoded) colours.
pub struct GradeOps {
    tone: Option<ToneOps>,
    creative: Option<CreativeOps>,
    color_match: Option<Arc<CubeLut>>,
    look: Option<(Arc<CubeLut>, f32)>,
    curves: Option<CurveOps>,
    wheels: Option<([f32; 3], [f32; 3], [f32; 3])>,
    secondaries: Vec<SecondaryOps>,
}

impl GradeOps {
    /// None when the grade changes nothing at this moment (a look missing or mixed in at 0 counts as none).
    pub fn new(c: &ColorAdjustment, source_time: Time, luts: &LutLibrary) -> Option<GradeOps> {
        if c.is_basic_only() { return None; }
        let g: &Grade = &c.grade;
        let look = c.lut.as_ref().and_then(|l| {
            let k = l.intensity_at(source_time);
            if k <= 0.001 { return None; }
            luts.table(l).map(|t| (t, if k >= 0.999 { 1.0 } else { k as f32 }))
        });
        let w = |w: &Wheel| w.offsets().map(|v| v as f32);
        let ops = GradeOps {
            tone: (!g.tone.is_identity()).then(|| ToneOps::new(&g.tone)),
            creative: CreativeOps::new(&g.creative),
            color_match: g.color_match.as_ref().map(|m| luts.match_table(m)),
            look,
            curves: (!g.curves.is_identity()).then(|| CurveOps::new(&g.curves)),
            wheels: (!g.wheels_neutral()).then(|| (w(&g.lift), w(&g.gamma), w(&g.gain))),
            secondaries: g.secondaries.iter().filter(|s| !s.is_identity()).map(|&s| SecondaryOps::new(s)).collect(),
        };
        let nothing = ops.tone.is_none() && ops.creative.is_none() && ops.color_match.is_none() && ops.look.is_none() && ops.curves.is_none() && ops.wheels.is_none()
            && ops.secondaries.is_empty();
        (!nothing).then_some(ops)
    }

    #[inline]
    pub fn apply(&self, c: [f32; 3]) -> [f32; 3] { self.after_sharpen(self.before_sharpen(c)) }

    /// Tone, match, look, creative: the part before the creative section's sharpen (`ColorGradeRenderer`).
    #[inline]
    pub fn before_sharpen(&self, mut c: [f32; 3]) -> [f32; 3] {
        if let Some(t) = &self.tone { c = t.apply(c); }
        if let Some(t) = &self.color_match { c = t.apply(c); }
        if let Some((t, k)) = &self.look {
            let looked = t.apply(c);
            c = std::array::from_fn(|i| c[i] + (looked[i] - c[i]) * k);
        }
        if let Some(cr) = &self.creative { c = cr.apply(c); }
        c
    }

    /// Curves, wheels, secondary: the part after sharpen.
    #[inline]
    pub fn after_sharpen(&self, c: [f32; 3]) -> [f32; 3] {
        let mut c = self.curves_and_wheels(c);
        for s in &self.secondaries { c = s.apply(c); }
        c
    }

    /// The secondaries that change something, in the order they are drawn.
    pub fn secondaries(&self) -> &[SecondaryOps] { &self.secondaries }

    /// Curves and wheels (before the secondary).
    #[inline]
    pub fn curves_and_wheels(&self, mut c: [f32; 3]) -> [f32; 3] {
        if let Some(curves) = &self.curves { c = curves.apply(c); }
        if let Some((l, g, e)) = &self.wheels { c = wheels(c, *l, *g, *e); }
        c
    }
}

// MARK: Lumetri's tone and creative section (editor_core::color, LumetriTone.swift)

/// `ColorTone::apply` in single precision: one push on all three channels, by where the luma is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ToneOps { pub highlights: f32, pub shadows: f32, pub whites: f32, pub blacks: f32 }

impl ToneOps {
    pub fn new(t: &editor_core::color::ColorTone) -> ToneOps {
        ToneOps { highlights: t.highlights as f32, shadows: t.shadows as f32, whites: t.whites as f32, blacks: t.blacks as f32 }
    }
    #[inline]
    pub fn apply(&self, c: [f32; 3]) -> [f32; 3] {
        let y = luma(c).clamp(0.0, 1.0);
        let (s, h) = (1.0 - ramp(y, 0.0, 0.6), ramp(y, 0.4, 1.0));
        let (b, w) = (1.0 - ramp(y, 0.0, 0.25), ramp(y, 0.75, 1.0));
        let push = 0.25 * (self.shadows * s + self.highlights * h) + 0.15 * (self.blacks * b + self.whites * w);
        c.map(|v| v + push)
    }
}

/// `CreativeLook::apply` in single precision, the tints' colours worked out once. Sharpen is drawn on the picture.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CreativeOps {
    pub vibrance: f32,
    pub faded_film: f32,
    /// Each tint's colour less its luma, already times 0.3 × its amount.
    pub shadow: [f32; 3],
    pub highlight: [f32; 3],
    /// Where shadows end and highlights begin (0.5 + 0.25 × balance).
    pub pivot: f32,
}

impl CreativeOps {
    /// None when it changes no colour (sharpen alone, or nothing).
    pub fn new(c: &editor_core::color::CreativeLook) -> Option<CreativeOps> {
        if c.vibrance == 0.0 && c.faded_film == 0.0 && c.shadow_tint_amount == 0.0 && c.highlight_tint_amount == 0.0 { return None; }
        let tint = |hue: f64, amount: f64| {
            let h = editor_core::color::hue_color(hue);
            let l = editor_core::color::luma(h);
            h.map(|v| ((v - l) * 0.3 * amount) as f32)
        };
        Some(CreativeOps {
            vibrance: c.vibrance as f32, faded_film: c.faded_film as f32,
            shadow: tint(c.shadow_tint_hue, c.shadow_tint_amount), highlight: tint(c.highlight_tint_hue, c.highlight_tint_amount),
            pivot: (0.5 + 0.25 * c.tint_balance) as f32,
        })
    }
    #[inline]
    pub fn apply(&self, mut c: [f32; 3]) -> [f32; 3] {
        if self.vibrance != 0.0 {
            let y = luma(c);
            let k = (1.0 + self.vibrance * (1.0 - hue_sat(c).1)).max(0.0);
            c = c.map(|v| y + (v - y) * k);
        }
        if self.faded_film != 0.0 { c = c.map(|v| v + (0.12 + v * 0.82 - v) * self.faded_film); }
        if self.shadow != [0.0; 3] || self.highlight != [0.0; 3] {
            let y = luma(c).clamp(0.0, 1.0);
            let (s, h) = (1.0 - ramp(y, 0.0, 2.0 * self.pivot), ramp(y, 2.0 * self.pivot - 1.0, 1.0));
            c = std::array::from_fn(|i| c[i] + (self.shadow[i] * s + self.highlight[i] * h));
        }
        c
    }
}

// MARK: Colour match (Lab)

fn srgb_linear(v: f64) -> f64 { if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) } }
fn srgb_encoded(v: f64) -> f64 { if v <= 0.0031308 { v * 12.92 } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 } }
const D65: [f64; 3] = [0.95047, 1.0, 1.08883];

/// CIE Lab (D65) of a display colour (sRGB primaries and curve), as ColorGrade.swift's `Lab`.
pub fn lab_from(c: [f64; 3]) -> [f64; 3] {
    let l = c.map(srgb_linear);
    let xyz = mulv(&RGB_TO_XYZ, l);
    let f = |t: f64| if t > 216.0 / 24389.0 { t.cbrt() } else { (24389.0 / 27.0 * t + 16.0) / 116.0 };
    let (fx, fy, fz) = (f(xyz[0] / D65[0]), f(xyz[1] / D65[1]), f(xyz[2] / D65[2]));
    [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
}

pub fn lab_to_rgb(lab: [f64; 3]) -> [f64; 3] {
    let fy = (lab[0] + 16.0) / 116.0;
    let (fx, fz) = (fy + lab[1] / 500.0, fy - lab[2] / 200.0);
    let g = |t: f64| if t * t * t > 216.0 / 24389.0 { t * t * t } else { (116.0 * t - 16.0) / (24389.0 / 27.0) };
    let xyz = [g(fx) * D65[0], g(fy) * D65[1], g(fz) * D65[2]];
    mulv(&XYZ_TO_RGB, xyz).map(|v| srgb_encoded(v.max(0.0)))
}

/// `ColorMatch.apply`: each Lab channel's statistics moved onto the target's, mixed in by the strength.
pub fn apply_match(m: &ColorMatch, c: [f64; 3]) -> [f64; 3] {
    let mut lab = lab_from(c);
    for i in 0..3 {
        if i == 0 && !m.matches_lightness { continue; }
        // Far-off ratios (a flat grey frame) would blow the picture up.
        let ratio = if m.source.deviation[i] > 1e-6 { (m.target.deviation[i] / m.source.deviation[i]).clamp(0.25, 4.0) } else { 1.0 };
        lab[i] = (lab[i] - m.source.mean[i]) * ratio + m.target.mean[i];
    }
    let matched = lab_to_rgb(lab);
    let k = m.strength.clamp(0.0, 1.0);
    std::array::from_fn(|i| c[i] + (matched[i] - c[i]) * k)
}

// MARK: Built-in looks (BuiltInLooks.swift)

/// The creative looks that come with the app: the core's (editor_core::color).
pub use editor_core::color::BuiltInLook;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::render::look::{HueCurve, LabStats, LutRef, ToneCurve};

    fn close(a: [f32; 3], b: [f32; 3], e: f32) -> bool { (0..3).all(|i| (a[i] - b[i]).abs() <= e) }

    #[test]
    fn the_light_curve_goes_both_ways() {
        for v in [0.0f32, 0.01, 0.05, 0.081, 0.2, 0.5, 0.9, 1.0, 1.3, -0.2] {
            // Rec. 709's two pieces meet only to a few ten-thousandths (its constants are rounded).
            assert!((to_display(to_linear(v)) - v).abs() < 5e-4, "{v}");
        }
        assert!((to_linear(0.5) - 0.2596).abs() < 1e-3);
        for i in 0..=1000 {
            let v = i as f32 / 1000.0;
            assert!((to_display_fast(v) - to_display(v)).abs() < 2e-4 && (to_linear_fast(v) - to_linear(v)).abs() < 2e-4, "{v}");
        }
        assert_eq!((to_display_fast(1.5), to_linear_fast(-0.5)), (to_display(1.5), to_linear(-0.5)));
        for i in 0..=255u8 {
            let l = linear_table()[i as usize];
            assert!((encode_255(l) - i as f32).abs() < 0.02, "{i}");
        }
        assert_eq!(encode_255(-1.0), 0.0);
        assert_eq!(encode_255(5.0), 255.0);
        assert_eq!(encode_255(f32::NAN), 0.0);
    }

    #[test]
    fn the_identity_changes_nothing() {
        assert!(Basic::new(&ColorAdjustment::default()).is_none());
        let luts = LutLibrary::new(None);
        assert!(GradeOps::new(&ColorAdjustment::default(), Time::ZERO, &luts).is_none());
        // A look at intensity 0, or one that can't be found, does nothing either.
        let mut c = ColorAdjustment {
            lut: Some(LutRef { id: "builtin.warmFilm".into(), intensity: 0.0, intensity_keys: vec![] }),
            ..Default::default()
        };
        assert!(GradeOps::new(&c, Time::ZERO, &luts).is_none());
        c.lut = Some(LutRef { id: "C0FFEE00-0000-4000-8000-000000000000".into(), intensity: 1.0, intensity_keys: vec![] });
        assert!(GradeOps::new(&c, Time::ZERO, &luts).is_none());
    }

    #[test]
    fn exposure_contrast_saturation() {
        let c = ColorAdjustment { exposure: 1.0, ..Default::default() };
        assert!(close(Basic::new(&c).unwrap().apply([0.1, 0.2, 0.4]), [0.2, 0.4, 0.8], 1e-6));
        let c = ColorAdjustment { exposure: -3.0, ..Default::default() };
        assert!(close(Basic::new(&c).unwrap().apply([0.8, 0.8, 0.8]), [0.1, 0.1, 0.1], 1e-6));
        // Contrast 2 doubles the distance from mid grey; 0 makes everything mid grey.
        let c = ColorAdjustment { contrast: 2.0, ..Default::default() };
        assert!(close(Basic::new(&c).unwrap().apply([0.3, 0.5, 0.7]), [0.1, 0.5, 0.9], 1e-6));
        let c = ColorAdjustment { contrast: 0.0, ..Default::default() };
        assert!(close(Basic::new(&c).unwrap().apply([0.0, 0.2, 1.0]), [0.5; 3], 1e-6));
        // Saturation 0 is grey at the colour's luma; 2 pushes away from it.
        let c = ColorAdjustment { saturation: 0.0, ..Default::default() };
        let y = 0.2125 * 0.9 + 0.7154 * 0.1 + 0.0721 * 0.3;
        assert!(close(Basic::new(&c).unwrap().apply([0.9, 0.1, 0.3]), [y; 3], 1e-6));
        let c = ColorAdjustment { saturation: 2.0, ..Default::default() };
        let out = Basic::new(&c).unwrap().apply([0.9, 0.1, 0.3]);
        assert!((out[0] - (2.0 * 0.9 - y)).abs() < 1e-6);
        // Greys stay grey whatever the saturation.
        assert!(close(Basic::new(&c).unwrap().apply([0.4; 3]), [0.4; 3], 1e-6));
    }

    #[test]
    fn white_balance_directions() {
        // At the target white the matrix changes nothing.
        let m = white_balance(0.0, 0.0);
        for (i, row) in m.iter().enumerate() {
            for (j, v) in row.iter().enumerate() { assert!((v - if i == j { 1.0 } else { 0.0 }).abs() < 1e-6); }
        }
        let grey = [0.5f32; 3];
        let apply = |m: [[f32; 3]; 3]| -> [f32; 3] { std::array::from_fn(|i| (0..3).map(|k| m[i][k] * grey[k]).sum()) };
        let warm = apply(white_balance(1.0, 0.0));
        assert!(warm[0] > grey[0] && warm[2] < grey[2], "{warm:?}");
        let cool = apply(white_balance(-1.0, 0.0));
        assert!(cool[0] < grey[0] && cool[2] > grey[2], "{cool:?}");
        let magenta = apply(white_balance(0.0, 1.0));
        assert!(magenta[1] < magenta[0] && magenta[1] < magenta[2], "{magenta:?}");
        let green = apply(white_balance(0.0, -1.0));
        assert!(green[1] > green[0] && green[1] > green[2], "{green:?}");
        // The DNG locus: 6500 K is close to D65.
        let (x, y) = white_xy(6500.0, 0.0);
        assert!((x - 0.3135).abs() < 0.002 && (y - 0.3237).abs() < 0.002, "{x} {y}");
    }

    #[test]
    fn curves_follow_their_points() {
        let points = [(0.0, 0.0), (0.5, 0.7), (1.0, 1.0)];
        assert!((tone_value(&points, 0.5) - 0.7).abs() < 1e-12);
        assert_eq!(tone_value(&[], 0.3), 0.3);
        // Flat beyond the ends.
        assert_eq!(tone_value(&[(0.2, 0.1), (0.8, 0.9)], 0.0), 0.1);
        assert_eq!(tone_value(&[(0.2, 0.1), (0.8, 0.9)], 1.0), 0.9);
        // Never overshoots between points.
        let steep = [(0.0, 0.0), (0.4, 0.05), (0.5, 0.95), (1.0, 1.0)];
        for i in 0..=100 { let v = tone_value(&steep, i as f64 / 100.0); assert!((-1e-9..=1.0 + 1e-9).contains(&v)); }

        let curves = Curves { red: ToneCurve { points: vec![(0.0, 1.0), (1.0, 0.0)] }, ..Default::default() };
        let ops = CurveOps::new(&curves);
        assert!(close(ops.apply([0.25, 0.5, 0.75]), [0.75, 0.5, 0.75], 1e-4));
        // The luma curve moves every channel by the same amount.
        let curves = Curves { luma: ToneCurve { points: vec![(0.0, 0.1), (1.0, 1.1)] }, ..Default::default() };
        let out = CurveOps::new(&curves).apply([0.2, 0.4, 0.6]);
        assert!(close(out, [0.3, 0.5, 0.7], 1e-4), "{out:?}");
        // Hue vs saturation: red's saturation doubled, green's left.
        let curves = Curves { hue_vs_saturation: HueCurve { points: vec![(0.0, 0.0)] }, ..Default::default() };
        let red = CurveOps::new(&curves).apply([0.8, 0.2, 0.2]);
        let y = luma([0.8, 0.2, 0.2]);
        assert!(close(red, [y; 3], 1e-5));
        assert!((hue_value(&[(0.0, 2.0), (0.5, 1.0)], 0.0) - 2.0).abs() < 1e-12);
        assert!((hue_value(&[(0.0, 2.0), (0.5, 1.0)], 1.0) - 2.0).abs() < 1e-12);
    }

    #[test]
    fn colour_wheels() {
        let none = [0.0; 3];
        assert!(close(wheels([0.2, 0.5, 0.9], none, none, none), [0.2, 0.5, 0.9], 1e-6));
        // Gain scales (white moves most), lift moves black most and leaves white, gamma bends the middle.
        assert!(close(wheels([0.5, 1.0, 0.0], none, none, [0.5; 3]), [0.75, 1.5, 0.0], 1e-6));
        assert!(close(wheels([0.0, 1.0, 0.5], [0.2; 3], none, none), [0.2, 1.0, 0.6], 1e-6));
        let g = wheels([0.0, 0.25, 1.0], none, [1.0; 3], none);
        assert!(close(g, [0.0, 0.5, 1.0], 1e-6));
        // Below zero the sign is kept.
        assert!(close(wheels([-0.25, 0.0, 0.0], none, [1.0; 3], none), [-0.5, 0.0, 0.0], 1e-6));
    }

    #[test]
    fn hsl_secondary() {
        let s = Secondary { hue: 0.0, hue_range: 20.0, hue_softness: 10.0, saturation: 0.0, ..Default::default() };
        let ops = SecondaryOps { s, cos: 1.0, sin: 0.0 };
        // A strong red is picked and made grey; a green is left alone.
        let red = ops.apply([0.9, 0.1, 0.1]);
        assert!(close(red, [luma([0.9, 0.1, 0.1]); 3], 1e-5), "{red:?}");
        assert!(close(ops.apply([0.1, 0.9, 0.1]), [0.1, 0.9, 0.1], 1e-6));
        // Inverted: the other way round.
        let ops = SecondaryOps { s: Secondary { invert: true, ..s }, cos: 1.0, sin: 0.0 };
        assert!(close(ops.apply([0.9, 0.1, 0.1]), [0.9, 0.1, 0.1], 1e-6));
        // Turning a hue by 120° about the grey axis takes red to green.
        let turn = 120f32.to_radians();
        let ops = SecondaryOps { s: Secondary { hue: 0.0, hue_range: 180.0, saturation_low: 0.0, luma_low: 0.0,
                                                 hue_shift: 120.0, ..Default::default() }, cos: turn.cos(), sin: turn.sin() };
        assert!(close(ops.apply([1.0, 0.0, 0.0]), [0.0, 1.0, 0.0], 1e-5));
        // Show mask: picked parts in colour, the rest grey.
        let ops = SecondaryOps { s: Secondary { show_mask: true, ..s }, cos: 1.0, sin: 0.0 };
        assert!(close(ops.apply([0.1, 0.9, 0.1]), [luma([0.1, 0.9, 0.1]); 3], 1e-5));
        assert_eq!(ramp(0.5, 0.5, 0.5), 1.0);
        assert_eq!(ramp(0.49, 0.5, 0.5), 0.0);
    }

    #[test]
    fn lab_and_colour_match() {
        for c in [[0.0, 0.0, 0.0], [1.0, 1.0, 1.0], [0.2, 0.5, 0.8], [0.9, 0.1, 0.4]] {
            let back = lab_to_rgb(lab_from(c));
            for i in 0..3 { assert!((back[i] - c[i]).abs() < 1e-6, "{c:?} {back:?}"); }
        }
        let white = lab_from([1.0, 1.0, 1.0]);
        assert!((white[0] - 100.0).abs() < 1e-3 && white[1].abs() < 1e-2 && white[2].abs() < 1e-2);
        let same = LabStats { mean: [50.0, 0.0, 0.0], deviation: [20.0, 10.0, 10.0] };
        let m = ColorMatch { source: same, target: same, strength: 1.0, matches_lightness: true };
        let c = [0.3, 0.6, 0.2];
        let out = apply_match(&m, c);
        for i in 0..3 { assert!((out[i] - c[i]).abs() < 1e-6); }
        // Moving the mean lightness up brightens; at strength 0 nothing happens.
        let brighter = ColorMatch { target: LabStats { mean: [60.0, 0.0, 0.0], ..same }, ..m };
        assert!(apply_match(&brighter, c)[1] > c[1]);
        let off = ColorMatch { strength: 0.0, ..brighter };
        assert_eq!(apply_match(&off, c), c);
        let colour_only = ColorMatch { matches_lightness: false, ..brighter };
        let out = apply_match(&colour_only, c);
        for i in 0..3 { assert!((out[i] - c[i]).abs() < 1e-6); }
    }

    #[test]
    fn built_in_looks() {
        // Black and white: every colour grey; black and white stay.
        let bw = BuiltInLook::BlackAndWhite;
        let g = bw.transform([0.9, 0.2, 0.4]);
        assert!((g[0] - g[1]).abs() < 1e-12 && (g[1] - g[2]).abs() < 1e-12);
        assert_eq!(bw.transform([0.0; 3]), [0.0; 3]);
        assert!((bw.transform([1.0; 3])[0] - 1.0).abs() < 1e-12);
        // Warm film warms a grey and lifts black.
        let w = BuiltInLook::WarmFilm.transform([0.5; 3]);
        assert!(w[0] > w[2]);
        assert!(BuiltInLook::WarmFilm.transform([0.0; 3])[0] > 0.0);
        // Cool night is bluer and darker.
        let n = BuiltInLook::CoolNight.transform([0.5; 3]);
        assert!(n[2] > n[0] && n[0] < 0.5);
        // Bleach bypass desaturates; vivid gaming saturates.
        let c = [0.8, 0.3, 0.2];
        let sat = |c: [f64; 3]| c[0].max(c[1]).max(c[2]) - c[0].min(c[1]).min(c[2]);
        assert!(sat(BuiltInLook::BleachBypass.transform(c)) < sat(c));
        assert!(sat(BuiltInLook::VividGaming.transform(c)) > sat(c));
        // Teal and orange: shadows teal, highlights orange.
        let dark = BuiltInLook::TealOrange.transform([0.1; 3]);
        assert!(dark[2] > dark[0]);
        let light = BuiltInLook::TealOrange.transform([0.9; 3]);
        assert!(light[0] > light[2]);
        assert!(BuiltInLook::read("tealOrange").is_some() && BuiltInLook::read("x").is_none());
    }

    /// Lumetri's tone and creative section agree with the core's (double precision) maths, and come in the order
    /// the core gives: tone before the match and look, creative after.
    #[test]
    fn tone_and_creative_as_the_core_does_them() {
        use editor_core::color::{ColorTone, CreativeLook};
        let tone = ColorTone { highlights: -0.6, shadows: 0.4, whites: 0.3, blacks: -0.5 };
        let creative = CreativeLook { vibrance: 0.7, faded_film: 0.4, sharpen: 0.5, shadow_tint_hue: 200.0, shadow_tint_amount: 0.6,
                                      highlight_tint_hue: 35.0, highlight_tint_amount: 0.8, tint_balance: -0.3 };
        let (t, c) = (ToneOps::new(&tone), CreativeOps::new(&creative).unwrap());
        for i in 0..200 {
            let x = [(i % 7) as f64 / 6.0, (i % 11) as f64 / 10.0, (i % 13) as f64 / 12.0];
            let want = creative.apply(tone.apply(x));
            let got = c.apply(t.apply(x.map(|v| v as f32)));
            for k in 0..3 { assert!((got[k] as f64 - want[k]).abs() < 1e-5, "{x:?}: {got:?} against {want:?}"); }
        }
        // Sharpen alone changes no colour; a tint's hue alone changes nothing.
        assert!(CreativeOps::new(&CreativeLook { sharpen: 1.0, shadow_tint_hue: 90.0, ..Default::default() }).is_none());
        let mut a = ColorAdjustment::default();
        a.grade.tone = tone;
        a.grade.creative = creative;
        let luts = LutLibrary::new(None);
        let ops = GradeOps::new(&a, Time::ZERO, &luts).unwrap();
        let x = [0.3f32, 0.5, 0.7];
        let want = creative.apply(tone.apply(x.map(|v| v as f64)));
        let got = ops.apply(x);
        for k in 0..3 { assert!((got[k] as f64 - want[k]).abs() < 1e-5); }
    }

    /// Several secondaries are drawn in order, each keyed on the colour the ones before it gave, as the core's
    /// `ColorGrade::apply_after_look`.
    #[test]
    fn secondaries_in_order_as_the_core_does_them() {
        use editor_core::color as core;
        let mut adj = core::ColorAdjustment::default();
        adj.grade.secondaries = vec![
            core::HslSecondary { hue: 20.0, hue_range: 40.0, hue_shift: 120.0, saturation: 1.3, ..Default::default() },
            // Picks what the first one turned green.
            core::HslSecondary { hue: 140.0, hue_range: 40.0, brightness: -0.2, contrast: 0.3, ..Default::default() },
            core::HslSecondary::default(),
            core::HslSecondary { hue: 200.0, hue_range: 60.0, invert: true, saturation: 0.4, temperature: 0.4, ..Default::default() },
        ];
        let read = ColorAdjustment::read(&serde_json::to_value(&adj).unwrap());
        assert_eq!(read.grade.secondaries.len(), 4);
        let ops = GradeOps::new(&read, Time::ZERO, &LutLibrary::new(None)).unwrap();
        assert_eq!(ops.secondaries().len(), 3, "the one that changes nothing is left out");
        let mut moved = 0;
        for i in 0..400 {
            let x = [(i % 7) as f64 / 6.0, (i % 11) as f64 / 10.0, (i % 13) as f64 / 12.0];
            let want = adj.grade.apply_after_look(x);
            let first_only = adj.grade.secondaries[0].apply(x);
            if (0..3).any(|k| (want[k] - first_only[k]).abs() > 0.01) { moved += 1; }
            let got = ops.after_sharpen(x.map(|v| v as f32));
            for k in 0..3 { assert!((got[k] as f64 - want[k]).abs() < 1e-4, "{x:?}: {got:?} against {want:?}"); }
        }
        assert!(moved > 20, "the later secondaries changed little ({moved})");
    }

    /// The hue and saturation curves and the secondary's new parts agree with the core's reference maths
    /// (`ColorCurves::apply`, `HslSecondary::apply`), which is checked against Swift's.
    #[test]
    fn new_curves_and_secondary_as_the_core_does_them() {
        use editor_core::color as core;
        let pts = |p: &[(f64, f64)]| p.iter().map(|&(x, y)| core::CurvePoint { x, y }).collect::<Vec<_>>();
        let curves = core::ColorCurves {
            red: core::ToneCurve { points: pts(&[(0.0, 0.05), (1.0, 0.95)]) },
            hue_vs_saturation: core::HueCurve { points: pts(&[(0.0, 1.4), (0.5, 0.6)]) },
            hue_vs_hue: core::HueCurve { points: pts(&[(0.0, 1.2), (0.3, 0.9), (0.7, 1.0)]) },
            hue_vs_luma: core::HueCurve { points: pts(&[(0.1, 1.3), (0.6, 0.8)]) },
            luma_vs_saturation: core::LevelCurve { points: pts(&[(0.0, 0.5), (0.5, 1.2), (1.0, 0.8)]) },
            saturation_vs_saturation: core::LevelCurve { points: pts(&[(0.0, 1.5), (1.0, 0.7)]) },
            ..Default::default()
        };
        let mut adj = core::ColorAdjustment::default();
        adj.grade.curves = curves.clone();
        let read = ColorAdjustment::read(&serde_json::to_value(&adj).unwrap());
        let ops = CurveOps::new(&read.grade.curves);
        let mut worst: f64 = 0.0;
        for i in 0..300 {
            let x = [(i % 7) as f64 / 6.0, (i % 11) as f64 / 10.0, (i % 13) as f64 / 12.0];
            let want = curves.apply(x);
            let got = ops.apply(x.map(|v| v as f32));
            for k in 0..3 { worst = worst.max((got[k] as f64 - want[k]).abs()); }
        }
        // The curves are baked into 1024-entry tables here.
        assert!(worst < 2e-3, "curves differ by {worst}");
        for preview in [core::SecondaryPreview::ColorOnGray, core::SecondaryPreview::ColorOnBlack, core::SecondaryPreview::WhiteOnBlack] {
            for show in [false, true] {
                let sec = core::HslSecondary { hue: 200.0, hue_range: 40.0, hue_shift: 30.0, saturation: 1.3, brightness: 0.05,
                    contrast: 0.4, temperature: -0.5, tint: 0.3, show_mask: show, mask_preview: preview, ..Default::default() };
                let mut adj = core::ColorAdjustment::default();
                adj.grade.secondaries = vec![sec];
                let read = ColorAdjustment::read(&serde_json::to_value(&adj).unwrap());
                let ops = SecondaryOps::new(read.grade.secondaries[0]);
                for i in 0..300 {
                    let x = [(i % 7) as f64 / 6.0, (i % 11) as f64 / 10.0, (i % 13) as f64 / 12.0];
                    let want = sec.apply(x);
                    let got = ops.apply(x.map(|v| v as f32));
                    for k in 0..3 { assert!((got[k] as f64 - want[k]).abs() < 1e-4, "{preview:?} {show}: {x:?} {got:?} against {want:?}"); }
                }
            }
        }
    }

    #[test]
    fn the_grade_in_order() {
        let luts = LutLibrary::new(None);
        // A built-in look at half intensity is halfway between.
        let mut c = ColorAdjustment {
            lut: Some(LutRef { id: "builtin.blackAndWhite".into(), intensity: 0.5, intensity_keys: vec![] }),
            ..Default::default()
        };
        let ops = GradeOps::new(&c, Time::ZERO, &luts).unwrap();
        let input = [0.8f32, 0.2, 0.4];
        let full = BuiltInLook::BlackAndWhite.transform([0.8, 0.2, 0.4]);
        let out = ops.apply(input);
        for i in 0..3 { assert!((out[i] - (input[i] + (full[i] as f32 - input[i]) * 0.5)).abs() < 2e-3, "{out:?}"); }
        // Wheels after the look: gain on top of the black and white.
        c.lut.as_mut().unwrap().intensity = 1.0;
        c.grade.gain = Wheel { red: 0.0, green: 0.0, blue: 0.0, luma: 0.5 };
        let out = GradeOps::new(&c, Time::ZERO, &luts).unwrap().apply(input);
        assert!((out[0] - full[0] as f32 * 1.5).abs() < 3e-3, "{out:?}");
    }
}
