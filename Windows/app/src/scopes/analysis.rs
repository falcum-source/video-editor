//! Measuring a frame's colour for "Auto" and "Match to" (ColorAnalysis in ColorScopes.swift), and the colour
//! maths both use (ColorGrade.swift): Rec. 709 luma, HSV and CIE Lab.

use super::{luma8, FramePixels};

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

/// CIE Lab (D65) of display colours (sRGB / Rec. 709 primaries, sRGB curve).
pub mod lab {
    const WHITE: [f64; 3] = [0.95047, 1.0, 1.08883];

    fn linear(v: f64) -> f64 { if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) } }
    #[cfg(test)]
    fn encoded(v: f64) -> f64 { if v <= 0.0031308 { v * 12.92 } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 } }

    pub fn from_rgb(c: [f64; 3]) -> [f64; 3] {
        let l = c.map(linear);
        let xyz = [
            (0.4124564 * l[0] + 0.3575761 * l[1] + 0.1804375 * l[2]) / WHITE[0],
            (0.2126729 * l[0] + 0.7151522 * l[1] + 0.0721750 * l[2]) / WHITE[1],
            (0.0193339 * l[0] + 0.1191920 * l[1] + 0.9503041 * l[2]) / WHITE[2],
        ];
        let f = |t: f64| if t > 216.0 / 24389.0 { t.cbrt() } else { (24389.0 / 27.0 * t + 16.0) / 116.0 };
        let (fx, fy, fz) = (f(xyz[0]), f(xyz[1]), f(xyz[2]));
        [116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz)]
    }

    #[cfg(test)]
    pub fn to_rgb(lab: [f64; 3]) -> [f64; 3] {
        let fy = (lab[0] + 16.0) / 116.0;
        let (fx, fz) = (fy + lab[1] / 500.0, fy - lab[2] / 200.0);
        let g = |t: f64| if t * t * t > 216.0 / 24389.0 { t * t * t } else { (116.0 * t - 16.0) / (24389.0 / 27.0) };
        let xyz = [g(fx) * WHITE[0], g(fy) * WHITE[1], g(fz) * WHITE[2]];
        let l = [
            3.2404542 * xyz[0] - 1.5371385 * xyz[1] - 0.4985314 * xyz[2],
            -0.9692660 * xyz[0] + 1.8760108 * xyz[1] + 0.0415560 * xyz[2],
            0.0556434 * xyz[0] - 0.2040259 * xyz[1] + 1.0572252 * xyz[2],
        ];
        l.map(|v| encoded(v.max(0.0)))
    }
}

/// The colour of a picture in Lab: each channel's mean and standard deviation (LabStats).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LabStats {
    pub mean: [f64; 3],
    pub deviation: [f64; 3],
}

/// The Lab mean and standard deviation of a frame (for "Match to").
pub fn lab_stats(pixels: &FramePixels) -> LabStats {
    let (mut sum, mut squares, mut n) = ([0.0; 3], [0.0; 3], 0.0);
    for (r, g, b) in pixels.pixels() {
        let lab = lab::from_rgb([r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0]);
        for i in 0..3 {
            sum[i] += lab[i];
            squares[i] += lab[i] * lab[i];
        }
        n += 1.0;
    }
    if n == 0.0 { return LabStats { mean: [50.0, 0.0, 0.0], deviation: [1.0; 3] }; }
    let mean = sum.map(|s| s / n);
    let deviation = [0, 1, 2].map(|i| (squares[i] / n - mean[i] * mean[i]).max(0.0).sqrt());
    LabStats { mean, deviation }
}

/// What "Auto" found in a frame and the correction it suggests (AutoColorResult).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AutoColor {
    /// Stops of exposure to add (the basic correction's `exposure`).
    pub exposure: f64,
    /// The gain wheel's red, green and blue that make the brightest areas neutral.
    pub gain: [f64; 3],
    /// The lift wheel's red, green and blue that make the darkest areas neutral.
    pub lift: [f64; 3],
    /// Average colour of the brightest and darkest areas, and the median luma, as measured (0…1).
    pub highlights: [f64; 3],
    pub shadows: [f64; 3],
    pub median_luma: f64,
}

/// "Auto": exposure from the median luma (towards `target_midtone`, without pushing the highlights past white),
/// white balance from the average of the brightest `share` of pixels (made neutral with gain) and black balance
/// from the darkest (made neutral with lift). Pixels clipped in any channel don't count as highlights.
pub fn auto_color(pixels: &FramePixels, share: f64, target_midtone: f64) -> AutoColor {
    let mut bins = [0usize; 256];
    let mut count = 0usize;
    for (r, g, b) in pixels.pixels() {
        bins[luma8(r, g, b)] += 1;
        count += 1;
    }
    if count == 0 {
        return AutoColor { exposure: 0.0, gain: [0.0; 3], lift: [0.0; 3], highlights: [1.0; 3], shadows: [0.0; 3], median_luma: 0.5 };
    }
    let want = ((count as f64 * share.clamp(0.001, 0.5)) as usize).max(1);
    let level = |start: i64, step: i64, reaching: usize| -> i64 {
        let (mut seen, mut i) = (0, start);
        while (0..256).contains(&i) {
            seen += bins[i as usize];
            if seen >= reaching { return i; }
            i += step;
        }
        (i - step).clamp(0, 255)
    };
    let dark_limit = level(0, 1, want) as usize;
    let bright_limit = level(255, -1, want) as usize;
    let median_level = level(0, 1, count.div_ceil(2));

    let (mut bright, mut bright_n, mut dark, mut dark_n) = ([0.0; 3], 0.0, [0.0; 3], 0.0);
    for (r, g, b) in pixels.pixels() {
        let y = luma8(r, g, b);
        let c = [r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0];
        if y >= bright_limit && r.max(g).max(b) < 250 {
            for i in 0..3 { bright[i] += c[i]; }
            bright_n += 1.0;
        }
        if y <= dark_limit {
            for i in 0..3 { dark[i] += c[i]; }
            dark_n += 1.0;
        }
    }
    let highlights = if bright_n > 0.0 { bright.map(|v| v / bright_n) } else { [bright_limit as f64 / 255.0; 3] };
    let shadows = if dark_n > 0.0 { dark.map(|v| v / dark_n) } else { [dark_limit as f64 / 255.0; 3] };
    let median = median_level as f64 / 255.0;

    // Exposure works on linear light: about 2.2 stops of display value per doubling.
    let mut ev = if median > 0.01 { 2.2 * (target_midtone / median).log2() } else { 0.0 };
    let bright_y = luma(highlights);
    if bright_y > 0.01 { ev = ev.min(2.2 * (0.97 / bright_y).log2()); }
    ev = ev.clamp(-2.0, 2.0);
    // A small change isn't worth making.
    if ev.abs() < 0.05 { ev = 0.0; }
    let scale = 2f64.powf(ev / 2.2);

    let mut gain = [0.0; 3];
    let h = highlights.map(|v| v * scale);
    let hy = luma(h);
    // Only highlights bright and close enough to grey are taken as white (not a red wall).
    if hy > 0.25 && hsv_of(h).1 < 0.35 {
        gain = h.map(|v| (hy / v.clamp(0.01, 10.0) - 1.0).clamp(-0.3, 0.3));
    }
    let mut lift = [0.0; 3];
    let d = [0, 1, 2].map(|i| shadows[i] * scale * (1.0 + gain[i]));
    let dy = luma(d);
    if dy < 0.25 && hsv_of(d).1 < 0.6 {
        lift = d.map(|v| if v < 1.0 { ((dy - v) / (1.0 - v)).clamp(-0.1, 0.1) } else { 0.0 });
    }
    AutoColor { exposure: ev, gain, lift, highlights, shadows, median_luma: median }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{close, fixture, frame};
    use super::*;

    fn same(a: [f64; 3], b: &serde_json::Value, e: f64) -> bool { (0..3).all(|i| close(a[i], &b[i], e)) }

    #[test]
    fn auto_and_lab_match_swift() {
        let f = fixture();
        for name in ["a", "b", "c"] {
            let want = &f[name];
            let stats = lab_stats(&frame(name));
            assert!(same(stats.mean, &want["labMean"], 1e-9) && same(stats.deviation, &want["labDev"], 1e-9), "lab of {name}");
            let auto = auto_color(&frame(name), 0.02, 0.42);
            assert!(close(auto.exposure, &want["autoExposure"], 1e-12), "exposure of {name}: {}", auto.exposure);
            assert!(same(auto.gain, &want["autoGain"], 1e-12) && same(auto.lift, &want["autoLift"], 1e-12), "wheels of {name}: {auto:?}");
            assert!(same(auto.highlights, &want["autoHighlights"], 1e-12) && same(auto.shadows, &want["autoShadows"], 1e-12));
            assert!(close(auto.median_luma, &want["autoMedian"], 1e-12));
        }
        let m = &f["match"];
        let (s, t) = (lab_stats(&frame("a")), lab_stats(&frame("c")));
        assert!(same(s.mean, &m["source"][0], 1e-9) && same(t.deviation, &m["target"][1], 1e-9));
    }

    #[test]
    fn lab_goes_there_and_back() {
        for c in [[0.0, 0.0, 0.0], [1.0, 1.0, 1.0], [0.2, 0.5, 0.8], [0.9, 0.1, 0.3]] {
            let back = lab::to_rgb(lab::from_rgb(c));
            assert!((0..3).all(|i| (back[i] - c[i]).abs() < 1e-6), "{c:?} → {back:?}");
        }
        assert_eq!(lab_stats(&FramePixels::rgba(0, 0, vec![])).mean, [50.0, 0.0, 0.0]);
        let empty = auto_color(&FramePixels::rgba(0, 0, vec![]), 0.02, 0.42);
        assert_eq!((empty.exposure, empty.median_luma), (0.0, 0.5));
    }

    #[test]
    fn hues() {
        assert_eq!(hue_color(0.0), [1.0, 0.0, 0.0]);
        assert_eq!(hue_color(120.0), [0.0, 1.0, 0.0]);
        assert_eq!(hue_color(-120.0), [0.0, 0.0, 1.0]);
        assert_eq!(hsv_of([1.0, 0.0, 1.0]).0, 300.0);
        assert_eq!(hsv_of([0.2, 0.2, 0.2]), (0.0, 0.0, 0.2));
    }
}
