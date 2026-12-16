//! A clip's colour as one colour function, and baked into a `.cube` table to use in another app (ColorExport.swift,
//! the grade's order from ColorGrade.swift). The basic correction works in linear light as the engines draw it
//! (exposure as a gain, Core Image's colour controls, a white balance from temperature and tint); the grade then
//! works on display values. What works on the whole picture (sharpen, the vignette, a secondary's blurred key) can't
//! be in a table and is left out.

use crate::color::{BuiltInLook, ColorAdjustment, ColorGrade, ColorMatch};
use crate::keyframes::clamp;
use crate::time::Time;

/// A 3D colour table over 0…1 (a `.cube` file's): `size`³ RGB triples, red changing fastest, then green, then blue.
#[derive(Clone, Debug, PartialEq)]
pub struct CubeTable {
    pub title: Option<String>,
    pub size: usize,
    pub values: Vec<f32>,
}

impl CubeTable {
    /// The size the built-in looks are baked at (BuiltInLook.cubeSize).
    pub const BUILT_IN_SIZE: usize = 33;
    /// The largest table made (CubeLUT.max3DSize).
    pub const MAX_SIZE: usize = 65;

    /// A table made by running a colour function over an even grid of 0…1 colours.
    pub fn generate(size: usize, title: Option<String>, f: impl Fn([f64; 3]) -> [f64; 3]) -> CubeTable {
        let n = size.max(2);
        let step = 1.0 / (n - 1) as f64;
        let mut values = Vec::with_capacity(n * n * n * 3);
        for b in 0..n {
            for g in 0..n {
                for r in 0..n {
                    let out = f([r as f64 * step, g as f64 * step, b as f64 * step]);
                    values.extend(out.map(|v| v as f32));
                }
            }
        }
        CubeTable { title, size: n, values }
    }

    /// The table's colour for an input colour, trilinear; inputs outside 0…1 take the nearest edge.
    pub fn apply(&self, rgb: [f64; 3]) -> [f64; 3] {
        let n = self.size;
        let p = rgb.map(|v| v.clamp(0.0, 1.0) * (n - 1) as f64);
        let i0 = p.map(|v| (v as usize).min(n - 2));
        let f = [p[0] - i0[0] as f64, p[1] - i0[1] as f64, p[2] - i0[2] as f64];
        let at = |r: usize, g: usize, b: usize| {
            let i = ((b * n + g) * n + r) * 3;
            [self.values[i] as f64, self.values[i + 1] as f64, self.values[i + 2] as f64]
        };
        let mix = |a: [f64; 3], b: [f64; 3], t: f64| [0, 1, 2].map(|k| a[k] + (b[k] - a[k]) * t);
        let (r0, g0, b0) = (i0[0], i0[1], i0[2]);
        let c00 = mix(at(r0, g0, b0), at(r0 + 1, g0, b0), f[0]);
        let c10 = mix(at(r0, g0 + 1, b0), at(r0 + 1, g0 + 1, b0), f[0]);
        let c01 = mix(at(r0, g0, b0 + 1), at(r0 + 1, g0, b0 + 1), f[0]);
        let c11 = mix(at(r0, g0 + 1, b0 + 1), at(r0 + 1, g0 + 1, b0 + 1), f[0]);
        mix(mix(c00, c10, f[1]), mix(c01, c11, f[1]), f[2])
    }

    /// The table as `.cube` text, as CubeLUT.cubeText writes it: the title, the size, one line per entry with six
    /// decimals.
    pub fn cube_text(&self) -> String {
        let mut text = String::new();
        if let Some(title) = &self.title { text += &format!("TITLE \"{}\"\n", title.replace('"', "'")); }
        text += &format!("LUT_3D_SIZE {}\n", self.size);
        let number = |v: f32| { let s = format!("{:.6}", v as f64); if s == "-0.000000" { "0.000000".to_string() } else { s } };
        for e in self.values.chunks(3) {
            text += &format!("{} {} {}\n", number(e[0]), number(e[1]), number(e[2]));
        }
        text
    }
}

impl BuiltInLook {
    /// The look baked into a table (BuiltInLook.cube).
    pub fn cube(self, size: usize) -> CubeTable { CubeTable::generate(size, Some(self.title().to_string()), |c| self.transform(c)) }
}

// MARK: Colour match (Lab, D65, display colours with the sRGB curve)

fn lab_linear(v: f64) -> f64 { if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) } }
fn lab_encoded(v: f64) -> f64 { if v <= 0.0031308 { v * 12.92 } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 } }
const WHITE: [f64; 3] = [0.95047, 1.0, 1.08883];

fn lab_from(c: [f64; 3]) -> [f64; 3] {
    let l = c.map(lab_linear);
    let xyz = [(0.4124564 * l[0] + 0.3575761 * l[1] + 0.1804375 * l[2]) / WHITE[0],
               (0.2126729 * l[0] + 0.7151522 * l[1] + 0.0721750 * l[2]) / WHITE[1],
               (0.0193339 * l[0] + 0.1191920 * l[1] + 0.9503041 * l[2]) / WHITE[2]];
    let f = |t: f64| if t > 216.0 / 24389.0 { t.cbrt() } else { (24389.0 / 27.0 * t + 16.0) / 116.0 };
    let (fx, fy, fz) = (f(xyz[0]), f(xyz[1]), f(xyz[2]));
    [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
}

fn lab_to_rgb(lab: [f64; 3]) -> [f64; 3] {
    let fy = (lab[0] + 16.0) / 116.0;
    let (fx, fz) = (fy + lab[1] / 500.0, fy - lab[2] / 200.0);
    let g = |t: f64| if t * t * t > 216.0 / 24389.0 { t * t * t } else { (116.0 * t - 16.0) / (24389.0 / 27.0) };
    let xyz = [g(fx) * WHITE[0], g(fy) * WHITE[1], g(fz) * WHITE[2]];
    let l = [3.2404542 * xyz[0] - 1.5371385 * xyz[1] - 0.4985314 * xyz[2],
             -0.9692660 * xyz[0] + 1.8760108 * xyz[1] + 0.0415560 * xyz[2],
             0.0556434 * xyz[0] - 0.2040259 * xyz[1] + 1.0572252 * xyz[2]];
    l.map(|v| lab_encoded(v.max(0.0)))
}

impl ColorMatch {
    /// The reference for the match (ColorMatch.apply): each Lab channel's spread and mean moved onto the reference's.
    pub fn apply(&self, c: [f64; 3]) -> [f64; 3] {
        let mut lab = lab_from(c);
        for (i, v) in lab.iter_mut().enumerate() {
            if i == 0 && !self.matches_lightness { continue; }
            // Far-off ratios (a flat grey frame) would blow the picture up.
            let ratio = if self.source.deviation[i] > 1e-6 { (self.target.deviation[i] / self.source.deviation[i]).clamp(0.25, 4.0) } else { 1.0 };
            *v = (*v - self.source.mean[i]) * ratio + self.target.mean[i];
        }
        let matched = lab_to_rgb(lab);
        let k = self.strength.clamp(0.0, 1.0);
        [0, 1, 2].map(|i| c[i] + (matched[i] - c[i]) * k)
    }
}

impl ColorGrade {
    /// The colour wheels: per channel x·(1 + gain), then + lift·(1 − x), then x^(2^−gamma), sign kept below 0.
    pub fn apply_wheels(&self, c: [f64; 3]) -> [f64; 3] {
        let (l, g, e) = (self.lift.offsets(), self.gain.offsets(), self.gamma.offsets());
        [0, 1, 2].map(|i| {
            let mut x = c[i] * (1.0 + g[i]);
            x += l[i] * (1.0 - x);
            let p = 2f64.powf(-e[i]);
            if x < 0.0 { -(-x).powf(p) } else { x.powf(p) }
        })
    }

    /// Curves, wheels, then the secondaries in order (ColorGrade.applyAfterLook).
    pub fn apply_after_look(&self, c: [f64; 3]) -> [f64; 3] {
        let mut out = self.curves.apply(c);
        if !self.wheels_are_neutral() { out = self.apply_wheels(out); }
        for s in self.secondaries.iter().filter(|s| !s.is_identity()) { out = s.apply(out); }
        out
    }
}

/// Rec. 709's curve undone: a stored value to linear light, extended (mirrored) below 0 and above 1.
pub fn to_linear(v: f64) -> f64 {
    let a = v.abs();
    let l = if a < 0.081 { a / 4.5 } else { ((a + 0.099) / 1.099).powf(1.0 / 0.45) };
    if v < 0.0 { -l } else { l }
}

/// Linear light to Rec. 709's stored value, extended as `to_linear`.
pub fn to_display(l: f64) -> f64 {
    let a = l.abs();
    let v = if a < 0.018 { a * 4.5 } else { 1.099 * a.powf(0.45) - 0.099 };
    if l < 0.0 { -v } else { v }
}

impl ColorAdjustment {
    /// Everything after the basic correction (ColorAdjustment.applyGrade): the tone, the match, the look (`table`,
    /// mixed by `intensity`, else the look's own), the creative section, curves, wheels, secondaries; the sections
    /// switched off left out.
    pub fn apply_grade(&self, c: [f64; 3], table: Option<&CubeTable>, intensity: Option<f64>) -> [f64; 3] {
        let grade = self.grade.active();
        let mut out = if grade.tone.is_identity() { c } else { grade.tone.apply(c) };
        if let Some(m) = &grade.color_match { out = m.apply(out); }
        if let (Some(table), Some(lut)) = (table, &self.lut) {
            let k = clamp(intensity.unwrap_or(lut.intensity), 0.0, 1.0);
            let looked = table.apply(out);
            out = [0, 1, 2].map(|i| out[i] + (looked[i] - out[i]) * k);
        }
        if !grade.creative.is_identity() { out = grade.creative.apply(out); }
        grade.apply_after_look(out)
    }

    /// The basic correction on a display colour (ColorAdjustment.applyBasic): to linear light; ×2^exposure;
    /// saturation and contrast as Core Image's colour controls; the white balance; back.
    pub fn apply_basic(&self, c: [f64; 3]) -> [f64; 3] {
        let mut l = c.map(to_linear);
        if self.exposure != 0.0 { let k = 2f64.powf(self.exposure); l = l.map(|v| v * k); }
        if self.contrast != 1.0 || self.saturation != 1.0 {
            let y = l[0] * 0.2125 + l[1] * 0.7154 + l[2] * 0.0721;
            l = l.map(|v| (y + (v - y) * self.saturation - 0.5) * self.contrast + 0.5);
        }
        if self.temperature != 0.0 || self.tint != 0.0 {
            let m = white_balance(self.temperature, self.tint);
            l = [0, 1, 2].map(|i| m[i][0] * l[0] + m[i][1] * l[1] + m[i][2] * l[2]);
        }
        l.map(to_display)
    }

    /// The whole colour on one display colour: the basic correction, then the grade.
    pub fn color_function(&self, c: [f64; 3], table: Option<&CubeTable>, intensity: Option<f64>) -> [f64; 3] {
        self.apply_grade(self.apply_basic(c), table, intensity)
    }

    /// The colour baked into a 3D table (ColorAdjustment.exportedLUT), each entry kept in 0…1; at `source`,
    /// animated numbers and the look's intensity taken there. A look whose table isn't given is left out.
    pub fn exported_lut(&self, size: usize, table: Option<&CubeTable>, source: Option<Time>, title: Option<String>) -> CubeTable {
        let color = match source { Some(t) => self.at(t), None => self.clone() };
        let intensity = source.and_then(|t| self.lut.as_ref().map(|l| l.intensity_at(t)));
        CubeTable::generate(size.clamp(2, CubeTable::MAX_SIZE), title, |c| {
            color.color_function(c, table, intensity).map(|v| v.clamp(0.0, 1.0))
        })
    }
}

// MARK: White balance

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

/// The chromaticity (x, y) of a white at a colour temperature (kelvin) and tint, as the DNG SDK works it out.
pub fn white_xy(kelvin: f64, tint: f64) -> (f64, f64) {
    let r = 1.0e6 / kelvin.max(1000.0);
    let offset = tint * (1.0 / -3000.0);
    let mut i = 0;
    while i < 29 && r >= ROBERTSON[i + 1][0] { i += 1; }
    let (a, b) = (ROBERTSON[i], ROBERTSON[i + 1]);
    let f = (b[0] - r) / (b[0] - a[0]);
    let mut u = a[1] * f + b[1] * (1.0 - f);
    let mut v = a[2] * f + b[2] * (1.0 - f);
    let (len1, len2) = ((1.0 + a[3] * a[3]).sqrt(), (1.0 + b[3] * b[3]).sqrt());
    let mut uu = (1.0 / len1) * f + (1.0 / len2) * (1.0 - f);
    let mut vv = (a[3] / len1) * f + (b[3] / len2) * (1.0 - f);
    let len3 = (uu * uu + vv * vv).sqrt();
    uu /= len3;
    vv /= len3;
    u += uu * offset;
    v += vv * offset;
    let d = u - 4.0 * v + 2.0;
    (1.5 * u / d, v / d)
}

type M3 = [[f64; 3]; 3];
fn mul(a: &M3, b: &M3) -> M3 { std::array::from_fn(|i| std::array::from_fn(|j| (0..3).map(|k| a[i][k] * b[k][j]).sum())) }
fn mulv(a: &M3, v: [f64; 3]) -> [f64; 3] { std::array::from_fn(|i| (0..3).map(|k| a[i][k] * v[k]).sum()) }
const RGB_TO_XYZ: M3 = [[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]];
const XYZ_TO_RGB: M3 = [[3.2404542, -1.5371385, -0.4985314], [-0.9692660, 1.8760108, 0.0415560], [0.0556434, -0.2040259, 1.0572252]];
const BRADFORD: M3 = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]];
const BRADFORD_INV: M3 = [[0.9869929, -0.1470543, 0.1599627], [0.4323053, 0.5183603, 0.0492912], [-0.0085287, 0.0400428, 0.9684867]];

/// The white balance as a matrix on linear Rec. 709: the picture is taken as lit by a white at
/// 6500 + 3000 × temperature kelvin and tint 100 × tint, and adapted (Bradford) to a white at 6500 K.
pub fn white_balance(temperature: f64, tint: f64) -> M3 {
    let cone = |(x, y): (f64, f64)| mulv(&BRADFORD, [x / y, 1.0, (1.0 - x - y) / y]);
    let from = cone(white_xy(6500.0 + 3000.0 * temperature, 100.0 * tint));
    let to = cone(white_xy(6500.0, 0.0));
    let scale = [[to[0] / from[0], 0.0, 0.0], [0.0, to[1] / from[1], 0.0], [0.0, 0.0, to[2] / from[2]]];
    mul(&XYZ_TO_RGB, &mul(&BRADFORD_INV, &mul(&scale, &mul(&BRADFORD, &RGB_TO_XYZ))))
}
