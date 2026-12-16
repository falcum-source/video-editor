//! Radiant glow (`radiantGlow`): a very wide glow from the picture's bright parts, as a lens and the eye see a
//! bright light. The drawing rule (docs/effects-and-keyframes.md, "Radiant glow"), on linear-light premultiplied
//! pixels:
//!
//! 1. The bright part of each pixel: its brightness `b` (the largest channel, or the luma with "luminance only"),
//!    kept above `threshold` with a soft knee `k = smoothness × threshold` either side:
//!    `soft = clamp(b − t + k, 0, 2k)² / 4k`, `kept = max(soft, b − t) / b`; the colour × kept (grey `b` × kept with
//!    luminance only), × alpha.
//! 2. A chain of halvings (level 1 half the picture, level 2 a quarter…), each from the one before with the 13-tap
//!    filter (`DOWN_TAPS`); level 1 reads the picture and takes the bright part of each tap.
//! 3. The levels used: the widest is `J = round(log2(radius in picture pixels))` (at least 1, at most the last
//!    halving), the narrowest `j0 = max(1, J − quality + 1)`. Weights `q^(j − j0)` with `q = 2^(−2 × falloff)`,
//!    divided by their sum.
//! 4. Added from the widest down: `U_J = w_J L_J`, `U_j = up(U_(j+1)) + w_j L_j` (`up`: a 3 × 3 tent of bilinear
//!    reads, weights 1 2 1, one source pixel apart).
//! 5. The glow at a pixel: `U_1` read there (bilinear) × `2^exposure`; with chromatic aberration red is read at the point
//!    `1 − 0.05 × chromatic` of the way from the picture's centre and blue at `1 + 0.05 × chromatic`.
//! 6. Its colour: saturation about its luma, then mixed by `tintAmount` towards the tint (the hue at full
//!    saturation, scaled to the glow's luma).
//! 7. Laid over the picture: add (`p + g`) or screen (`p + g × (1 − min(p, 1))`), alpha `max(a, min(1, max(g)))`;
//!    glow only: the glow over opaque black.
//!
//! Positions: pixel middles at whole numbers; a level of size `dw × dh` made from one of `sw × sh` reads around
//! `((x + 0.5) × sw / dw − 0.5, …)`; reads outside the picture take the nearest edge pixel.

use super::image::Image;
use super::look::Effect;
use editor_core::Time;
use rayon::prelude::*;

/// The 13 reads of a halving, around the source point (in source pixels) and their weights (summing to 1).
pub const DOWN_TAPS: [(f32, f32, f32); 13] = [
    (0.0, 0.0, 0.125),
    (-1.0, -1.0, 0.125), (1.0, -1.0, 0.125), (-1.0, 1.0, 0.125), (1.0, 1.0, 0.125),
    (-2.0, -2.0, 0.03125), (2.0, -2.0, 0.03125), (-2.0, 2.0, 0.03125), (2.0, 2.0, 0.03125),
    (0.0, -2.0, 0.0625), (0.0, 2.0, 0.0625), (-2.0, 0.0, 0.0625), (2.0, 0.0, 0.0625),
];

/// The settings at one moment, in the picture's pixels.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Settings {
    pub radius: f32,
    pub gain: f32,
    pub threshold: f32,
    pub knee: f32,
    pub falloff: f32,
    pub tint: [f32; 3],
    pub tint_amount: f32,
    pub saturation: f32,
    pub chromatic: f32,
    pub luminance_only: bool,
    pub glow_only: bool,
    pub screen: bool,
    pub octaves: u32,
}

impl Settings {
    pub fn read(effect: &Effect, t: Time, pixel_scale: f32) -> Settings {
        let v = |k: &str| effect.value(k, t) as f32;
        let threshold = v("threshold");
        Settings {
            radius: (v("radius") * pixel_scale).max(1.0),
            gain: 2f32.powf(v("exposure")),
            threshold,
            knee: v("smoothness") * threshold,
            falloff: v("falloff"),
            tint: hue_colour(v("tintHue")),
            tint_amount: v("tintAmount"),
            saturation: v("saturation"),
            chromatic: v("chromatic"),
            luminance_only: v("luminanceOnly") >= 0.5,
            glow_only: v("glowOnly") >= 0.5,
            screen: v("blend") >= 0.5,
            octaves: v("quality").round().clamp(4.0, 12.0) as u32,
        }
    }

    /// The bright part of a straight colour (step 1), not yet × alpha.
    pub fn bright(&self, c: [f32; 3]) -> [f32; 3] {
        let b = if self.luminance_only { luma(c) } else { c[0].max(c[1]).max(c[2]) };
        if b <= 1e-5 { return [0.0; 3]; }
        let (t, k) = (self.threshold, self.knee);
        let soft = if k > 0.0 { let s = (b - t + k).clamp(0.0, 2.0 * k); s * s / (4.0 * k) } else { 0.0 };
        let kept = soft.max(b - t) / b;
        if self.luminance_only { [b * kept; 3] } else { c.map(|v| v.max(0.0) * kept) }
    }

    /// The glow's colour (step 6).
    pub fn colour(&self, g: [f32; 3]) -> [f32; 3] {
        let y = luma(g);
        let mut g = g.map(|v| y + (v - y) * self.saturation);
        if self.tint_amount > 0.0 {
            let ty = luma(self.tint).max(1e-5);
            for (i, v) in g.iter_mut().enumerate() { *v += (y * self.tint[i] / ty - *v) * self.tint_amount; }
        }
        g.map(|v| v.max(0.0))
    }

    /// The glow laid over a premultiplied pixel (step 7).
    pub fn over(&self, p: [f32; 4], g: [f32; 3]) -> [f32; 4] {
        if self.glow_only { return [g[0], g[1], g[2], 1.0]; }
        let a = p[3].max(g[0].max(g[1]).max(g[2]).min(1.0));
        let c = |i: usize| if self.screen { p[i] + g[i] * (1.0 - p[i].min(1.0)) } else { p[i] + g[i] };
        [c(0), c(1), c(2), a]
    }
}

/// Which levels are used and their weights (step 3), for a picture whose halvings go down to `last`.
pub fn plan(s: &Settings, last: u32) -> (u32, Vec<f32>) {
    let top = (s.radius.log2().round() as i64).clamp(1, last.max(1) as i64) as u32;
    let first = top.saturating_sub(s.octaves - 1).max(1);
    let q = 2f32.powf(-2.0 * s.falloff);
    let raw: Vec<f32> = (first..=top).map(|j| q.powi((j - first) as i32)).collect();
    let sum: f32 = raw.iter().sum();
    (first, raw.into_iter().map(|w| w / sum).collect())
}

/// How many halvings a picture has: each at least 2 pixels on its shorter side.
pub fn halvings(w: u32, h: u32) -> u32 {
    let (mut w, mut h, mut n) = (w, h, 0);
    while w.min(h) >= 4 { w /= 2; h /= 2; n += 1; }
    n.max(1)
}

pub fn half(n: u32) -> u32 { (n / 2).max(1) }

pub fn luma(c: [f32; 3]) -> f32 { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }

/// A hue at full saturation and brightness.
pub fn hue_colour(deg: f32) -> [f32; 3] {
    let h = (deg.rem_euclid(360.0)) / 60.0;
    let x = 1.0 - ((h % 2.0) - 1.0).abs();
    match h as u32 { 0 => [1.0, x, 0.0], 1 => [x, 1.0, 0.0], 2 => [0.0, 1.0, x], 3 => [0.0, x, 1.0], 4 => [x, 0.0, 1.0], _ => [1.0, 0.0, x] }
}

/// A plain 4-channel picture for the chain.
struct Level { w: u32, h: u32, px: Vec<[f32; 4]> }

impl Level {
    /// A bilinear read at a point (pixel middles at whole numbers), edges held.
    fn read(&self, x: f32, y: f32) -> [f32; 4] { bilinear(&self.px, self.w, self.h, x, y) }
}

fn bilinear(px: &[[f32; 4]], w: u32, h: u32, x: f32, y: f32) -> [f32; 4] {
    let (fx, fy) = (x.floor(), y.floor());
    let (tx, ty) = (x - fx, y - fy);
    let at = |i: i64, j: i64| px[(j.clamp(0, h as i64 - 1) * w as i64 + i.clamp(0, w as i64 - 1)) as usize];
    let (i, j) = (fx as i64, fy as i64);
    let (a, b, c, d) = (at(i, j), at(i + 1, j), at(i, j + 1), at(i + 1, j + 1));
    std::array::from_fn(|k| { let top = a[k] + (b[k] - a[k]) * tx; let bottom = c[k] + (d[k] - c[k]) * tx; top + (bottom - top) * ty })
}

/// The source point of a destination pixel.
pub fn source_point(x: u32, dw: u32, sw: u32) -> f32 { (x as f32 + 0.5) * sw as f32 / dw as f32 - 0.5 }

/// A 3 × 3 tent of bilinear reads around a point of `l`.
fn tent(l: &Level, x: f32, y: f32) -> [f32; 4] {
    let mut out = [0.0; 4];
    for (dy, wy) in [(-1.0, 0.25), (0.0, 0.5), (1.0, 0.25)] {
        for (dx, wx) in [(-1.0, 0.25), (0.0, 0.5), (1.0, 0.25)] {
            let p = l.read(x + dx, y + dy);
            for k in 0..4 { out[k] += p[k] * wx * wy; }
        }
    }
    out
}

fn make(w: u32, h: u32, f: impl Fn(u32, u32) -> [f32; 4] + Sync) -> Level {
    let mut px = vec![[0.0; 4]; (w * h) as usize];
    px.par_chunks_mut(w as usize).enumerate().for_each(|(y, row)| for (x, p) in row.iter_mut().enumerate() { *p = f(x as u32, y as u32); });
    Level { w, h, px }
}

/// The glow of `img` (steps 1–5, before its colour), a function of the picture's pixels: what the card draws.
fn chain(img: &Image, s: &Settings) -> (Level, f32) {
    let (w, h) = (img.width as u32, img.height as u32);
    let last = halvings(w, h);
    let (first, weights) = plan(s, last);
    let top = first + weights.len() as u32 - 1;
    // The picture's bright parts, read as level 0.
    let bright = |x: f32, y: f32| {
        let p = bilinear(&img.px, w, h, x, y);
        if p[3] <= 0.0 { return [0.0; 4]; }
        let c = s.bright([p[0] / p[3], p[1] / p[3], p[2] / p[3]]);
        [c[0] * p[3], c[1] * p[3], c[2] * p[3], 0.0]
    };
    let down = |read: &(dyn Fn(f32, f32) -> [f32; 4] + Sync), sw: u32, sh: u32| {
        let (dw, dh) = (half(sw), half(sh));
        make(dw, dh, |x, y| {
            let (cx, cy) = (source_point(x, dw, sw), source_point(y, dh, sh));
            let mut out = [0.0; 4];
            for (ox, oy, wt) in DOWN_TAPS {
                let p = read(cx + ox, cy + oy);
                for k in 0..4 { out[k] += p[k] * wt; }
            }
            out
        })
    };
    let mut levels = vec![down(&bright, w, h)];
    for _ in 1..top {
        let prev = levels.last().expect("one at least");
        let next = down(&|x, y| prev.read(x, y), prev.w, prev.h);
        levels.push(next);
    }
    // From the widest down (levels[j − 1] is level j).
    let weight = |j: u32| if j >= first { weights[(j - first) as usize] } else { 0.0 };
    let mut acc = { let l = &levels[top as usize - 1]; Level { w: l.w, h: l.h, px: l.px.iter().map(|p| p.map(|v| v * weight(top))).collect() } };
    for j in (1..top).rev() {
        let l = &levels[j as usize - 1];
        let wj = weight(j);
        acc = make(l.w, l.h, |x, y| {
            let u = tent(&acc, source_point(x, l.w, acc.w), source_point(y, l.h, acc.h));
            let own = l.px[(y * l.w + x) as usize];
            std::array::from_fn(|k| u[k] + own[k] * wj)
        });
    }
    (acc, s.gain)
}

/// Radiant glow on a linear-light premultiplied picture (the processor's; the card's is `gpu::layer`).
pub fn apply(img: &mut Image, s: &Settings) {
    if img.width < 2 || img.height < 2 { return; }
    let (u1, gain) = chain(img, s);
    let (w, h) = (img.width as u32, img.height as u32);
    let (cx, cy) = ((w as f32 - 1.0) / 2.0, (h as f32 - 1.0) / 2.0);
    let ks = [1.0 - 0.05 * s.chromatic, 1.0, 1.0 + 0.05 * s.chromatic];
    let src = std::mem::take(&mut img.px);
    let out = make(w, h, |x, y| {
        let g: [f32; 3] = if s.chromatic > 0.0 {
            std::array::from_fn(|c| {
                let (px, py) = (cx + (x as f32 - cx) * ks[c], cy + (y as f32 - cy) * ks[c]);
                // The point in full-size pixels, then in level 1's.
                let (sx, sy) = ((px + 0.5) * u1.w as f32 / w as f32 - 0.5, (py + 0.5) * u1.h as f32 / h as f32 - 0.5);
                u1.read(sx, sy)[c] * gain
            })
        } else {
            let t = u1.read(source_point(x, w, u1.w), source_point(y, h, u1.h));
            [t[0] * gain, t[1] * gain, t[2] * gain]
        };
        s.over(src[(y * w + x) as usize], s.colour(g))
    });
    img.px = out.px;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn settings() -> Settings {
        Settings { radius: 200.0, gain: 1.0, threshold: 0.6, knee: 0.15, falloff: 0.5, tint: [1.0, 0.5, 0.0], tint_amount: 0.0,
                   saturation: 1.0, chromatic: 0.0, luminance_only: false, glow_only: false, screen: false, octaves: 9 }
    }

    /// A dark picture with one bright pixel in the middle.
    fn spot(w: usize, h: usize, level: f32, dark: f32) -> Image {
        Image::generate(w, h, |x, y| if (x, y) == (w / 2, h / 2) { [level, level, level, 1.0] } else { [dark, dark, dark, 1.0] })
    }

    fn total(img: &Image, base: f32) -> f32 { img.px.iter().map(|p| p[1] - base).sum() }

    #[test]
    fn a_bright_pixel_glows_far_and_more_with_exposure() {
        let (w, h) = (256, 144);
        let base = spot(w, h, 50.0, 0.0);
        let mut one = base.clone();
        apply(&mut one, &settings());
        // Wide: light far from the pixel, falling off with distance.
        let at = |img: &Image, dx: usize| img.px[(h / 2) * w + w / 2 + dx][1];
        assert!(at(&one, 10) > at(&one, 40) && at(&one, 40) > at(&one, 80) && at(&one, 80) > 0.0,
                "{} {} {}", at(&one, 10), at(&one, 40), at(&one, 80));
        // Its energy is about the bright part's (the weights add up to one), and doubles a stop up.
        let e1 = total(&one, 0.0) - 50.0;
        assert!(e1 > 0.7 * 49.4 && e1 < 1.3 * 49.4, "{e1}");
        let mut two = base.clone();
        apply(&mut two, &Settings { gain: 2.0, ..settings() });
        let e2 = total(&two, 0.0) - 50.0;
        assert!((e2 / e1 - 2.0).abs() < 0.05, "{e1} {e2}");
        // A smaller radius keeps it nearer.
        let mut near = base.clone();
        apply(&mut near, &Settings { radius: 8.0, ..settings() });
        assert!(at(&near, 40) < at(&one, 40) * 0.5);
    }

    #[test]
    fn the_threshold_keeps_dark_parts_clean_and_glow_only_shows_only_the_glow() {
        let (w, h) = (128, 72);
        // Everything under the threshold: nothing changes.
        let dim = Image::generate(w, h, |x, _| { let v = x as f32 / w as f32 * 0.4; [v, v, v, 1.0] });
        let mut out = dim.clone();
        apply(&mut out, &settings());
        assert!(out.px.iter().zip(&dim.px).all(|(a, b)| (a[0] - b[0]).abs() < 1e-6), "a dim picture glowed");
        // Glow only: the dim picture disappears, the bright pixel's glow stays.
        let mut only = spot(w, h, 20.0, 0.3);
        apply(&mut only, &Settings { glow_only: true, ..settings() });
        assert!(only.px[0][1] < 1e-4, "the dark background shows: {}", only.px[0][1]);
        assert!(only.px[(h / 2) * w + w / 2 + 4][1] > 0.01);
        // Screen never takes a pixel past white where it was white.
        let mut white = spot(w, h, 20.0, 1.0);
        apply(&mut white, &Settings { screen: true, ..settings() });
        assert!((white.px[5][1] - 1.0).abs() < 1e-5);
    }

    #[test]
    fn the_plan_follows_radius_quality_and_falloff() {
        let s = settings();
        // 200 px: about 2^8; nine octaves from level 1 (capped by the picture's halvings).
        assert_eq!(plan(&s, 7).0, 1);
        let (first, w) = plan(&Settings { octaves: 4, ..s }, 10);
        assert_eq!((first, w.len()), (5, 4));
        assert!((w.iter().sum::<f32>() - 1.0).abs() < 1e-5);
        assert!(w[0] > w[3], "the wider sizes fade");
        let (_, flat) = plan(&Settings { falloff: 0.0, octaves: 4, ..s }, 10);
        assert!(flat.iter().all(|v| (v - 0.25).abs() < 1e-6));
        assert_eq!(halvings(1920, 1080), 9);
    }
}
