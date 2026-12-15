//! Mixing a placed picture with what is under it by the clip's blend mode (`MaskRenderer.blend`): Core Image's
//! blend filters, which follow the W3C compositing formulas and work on linear, premultiplied pixels. A layer that
//! is partly see-through (opacity, fades, a dissolve) blends only that much.

use super::image::{Image, ROWS};
use super::look::BlendMode;
use rayon::prelude::*;

/// A pixel `s` (the layer) mixed over `b` (what is under it), both premultiplied.
#[inline]
pub fn blend_pixel(s: [f32; 4], b: [f32; 4], mode: BlendMode) -> [f32; 4] {
    let (sa, ba) = (s[3], b[3]);
    match mode {
        BlendMode::Normal => {
            let k = 1.0 - sa;
            [s[0] + b[0] * k, s[1] + b[1] * k, s[2] + b[2] * k, sa + ba * k]
        }
        // CIAdditionCompositing: everything added, alpha too.
        BlendMode::Add => [s[0] + b[0], s[1] + b[1], s[2] + b[2], (sa + ba).min(1.0)],
        _ => {
            if sa <= 0.0 { return b; }
            if ba <= 0.0 { return s; }
            let cs = [s[0] / sa, s[1] / sa, s[2] / sa].map(|v| v.clamp(0.0, 1.0));
            let cb = [b[0] / ba, b[1] / ba, b[2] / ba].map(|v| v.clamp(0.0, 1.0));
            let mixed = mix(cs, cb, mode);
            let both = sa * ba;
            let mut out = [0.0; 4];
            for k in 0..3 { out[k] = (1.0 - ba) * s[k] + (1.0 - sa) * b[k] + both * mixed[k]; }
            out[3] = sa + ba - both;
            out
        }
    }
}

/// The blend of two unpremultiplied colours, `cs` over `cb` (W3C's B(Cb, Cs)).
fn mix(cs: [f32; 3], cb: [f32; 3], mode: BlendMode) -> [f32; 3] {
    let sep = |f: fn(f32, f32) -> f32| [f(cs[0], cb[0]), f(cs[1], cb[1]), f(cs[2], cb[2])];
    match mode {
        BlendMode::Normal | BlendMode::Add => cs,
        BlendMode::Multiply => sep(|s, b| s * b),
        BlendMode::Screen => sep(|s, b| s + b - s * b),
        BlendMode::Overlay => sep(|s, b| hard_light(b, s)),
        BlendMode::HardLight => sep(hard_light),
        BlendMode::SoftLight => sep(|s, b| {
            if s <= 0.5 {
                b - (1.0 - 2.0 * s) * b * (1.0 - b)
            } else {
                let d = if b <= 0.25 { ((16.0 * b - 12.0) * b + 4.0) * b } else { b.sqrt() };
                b + (2.0 * s - 1.0) * (d - b)
            }
        }),
        BlendMode::Darken => sep(f32::min),
        BlendMode::Lighten => sep(f32::max),
        BlendMode::ColorDodge => sep(|s, b| if b <= 0.0 { 0.0 } else if s >= 1.0 { 1.0 } else { (b / (1.0 - s)).min(1.0) }),
        BlendMode::ColorBurn => sep(|s, b| if b >= 1.0 { 1.0 } else if s <= 0.0 { 0.0 } else { 1.0 - ((1.0 - b) / s).min(1.0) }),
        BlendMode::Difference => sep(|s, b| (s - b).abs()),
        BlendMode::Exclusion => sep(|s, b| s + b - 2.0 * s * b),
        BlendMode::Hue => set_lum(set_sat(cs, sat(cb)), lum(cb)),
        BlendMode::Saturation => set_lum(set_sat(cb, sat(cs)), lum(cb)),
        BlendMode::Color => set_lum(cs, lum(cb)),
        BlendMode::Luminosity => set_lum(cb, lum(cs)),
    }
}

fn hard_light(s: f32, b: f32) -> f32 {
    if s <= 0.5 { b * 2.0 * s } else { let t = 2.0 * s - 1.0; b + t - b * t }
}

// The non-separable modes' helpers, with W3C's luminosity weights.
fn lum(c: [f32; 3]) -> f32 { 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2] }

fn clip_colour(c: [f32; 3]) -> [f32; 3] {
    let l = lum(c);
    let n = c[0].min(c[1]).min(c[2]);
    let x = c[0].max(c[1]).max(c[2]);
    let mut out = c;
    if n < 0.0 && l - n > 0.0 { out = out.map(|v| l + (v - l) * l / (l - n)); }
    if x > 1.0 && x - l > 0.0 { out = out.map(|v| l + (v - l) * (1.0 - l) / (x - l)); }
    out
}

fn set_lum(c: [f32; 3], l: f32) -> [f32; 3] {
    let d = l - lum(c);
    clip_colour(c.map(|v| v + d))
}

fn sat(c: [f32; 3]) -> f32 { c[0].max(c[1]).max(c[2]) - c[0].min(c[1]).min(c[2]) }

fn set_sat(c: [f32; 3], s: f32) -> [f32; 3] {
    let (max, min) = (c[0].max(c[1]).max(c[2]), c[0].min(c[1]).min(c[2]));
    if max <= min { return [0.0; 3]; }
    c.map(|v| (v - min) * s / (max - min))
}

/// A layer mixed onto the canvas within `area` (x0, y0, x1, y1; the layer is clear outside it). Same sizes.
pub fn blend_onto(canvas: &mut Image, layer: &Image, mode: BlendMode, area: (usize, usize, usize, usize)) {
    let w = canvas.width;
    if w == 0 || layer.width != w || layer.height != canvas.height { return; }
    let (x0, y0, x1, y1) = (area.0.min(w), area.1.min(canvas.height), area.2.min(w), area.3.min(canvas.height));
    if x0 >= x1 || y0 >= y1 { return; }
    canvas.px.par_chunks_mut(w * ROWS).enumerate().for_each(|(chunk, rows)| {
        for (i, row) in rows.chunks_mut(w).enumerate() {
            let y = chunk * ROWS + i;
            if y < y0 || y >= y1 { continue; }
            let src = &layer.px[y * w..(y + 1) * w];
            for x in x0..x1 {
                let s = src[x];
                if s[3] <= 0.0 && mode != BlendMode::Add { continue; }
                row[x] = blend_pixel(s, row[x], mode);
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL: [BlendMode; 17] = [
        BlendMode::Normal, BlendMode::Multiply, BlendMode::Screen, BlendMode::Overlay, BlendMode::SoftLight,
        BlendMode::HardLight, BlendMode::Darken, BlendMode::Lighten, BlendMode::ColorDodge, BlendMode::ColorBurn,
        BlendMode::Difference, BlendMode::Exclusion, BlendMode::Add, BlendMode::Hue, BlendMode::Saturation,
        BlendMode::Color, BlendMode::Luminosity,
    ];

    fn close(a: [f32; 4], b: [f32; 4]) -> bool { a.iter().zip(&b).all(|(x, y)| (x - y).abs() < 1e-5) }

    #[test]
    fn opaque_formulas() {
        let s = [0.8, 0.4, 0.2, 1.0];
        let b = [0.5, 0.5, 0.25, 1.0];
        let expect = |mode, rgb: [f32; 3]| assert!(close(blend_pixel(s, b, mode), [rgb[0], rgb[1], rgb[2], 1.0]),
                                                   "{mode:?}: {:?}", blend_pixel(s, b, mode));
        expect(BlendMode::Normal, [0.8, 0.4, 0.2]);
        expect(BlendMode::Multiply, [0.4, 0.2, 0.05]);
        expect(BlendMode::Screen, [0.9, 0.7, 0.4]);
        expect(BlendMode::Darken, [0.5, 0.4, 0.2]);
        expect(BlendMode::Lighten, [0.8, 0.5, 0.25]);
        expect(BlendMode::Difference, [0.3, 0.1, 0.05]);
        expect(BlendMode::Exclusion, [0.5, 0.5, 0.35]);
        // Overlay is hard light with the two swapped: the backdrop 0.5 gives 2·s·b on 0.5's edge.
        expect(BlendMode::Overlay, [0.8, 0.4, 0.1]);
        expect(BlendMode::HardLight, [0.8, 0.4, 0.1]);
        expect(BlendMode::ColorDodge, [1.0, 0.5 / 0.6, 0.25 / 0.8]);
        expect(BlendMode::ColorBurn, [1.0 - 0.5 / 0.8, 1.0 - 0.5 / 0.4, 0.0].map(|v: f32| v.max(0.0)));
        let soft = blend_pixel(s, b, BlendMode::SoftLight);
        assert!((soft[0] - (0.5 + 0.6 * (0.5f32.sqrt() - 0.5))).abs() < 1e-5);
        assert!((soft[1] - (0.5 - 0.2 * 0.25)).abs() < 1e-5);
        assert!(close(blend_pixel(s, b, BlendMode::Add), [1.3, 0.9, 0.45, 1.0]));
        // The non-separable modes keep the backdrop's luminosity, or take the layer's.
        let c = blend_pixel(s, b, BlendMode::Color);
        assert!((lum([c[0], c[1], c[2]]) - lum([0.5, 0.5, 0.25])).abs() < 1e-5);
        let l = blend_pixel(s, b, BlendMode::Luminosity);
        assert!((lum([l[0], l[1], l[2]]) - lum([0.8, 0.4, 0.2])).abs() < 1e-5);
        // A grey layer in saturation mode greys the backdrop.
        let g = blend_pixel([0.5, 0.5, 0.5, 1.0], b, BlendMode::Saturation);
        assert!((g[0] - g[2]).abs() < 1e-5);
        let h = blend_pixel(s, [0.5, 0.5, 0.5, 1.0], BlendMode::Hue);
        assert!((h[0] - 0.5).abs() < 1e-5 && (h[1] - 0.5).abs() < 1e-5);
    }

    #[test]
    fn see_through_layers_blend_only_that_much() {
        let b = [0.5, 0.5, 0.25, 1.0];
        for mode in ALL {
            // A clear layer changes nothing; a layer on nothing is itself (Add aside, which adds).
            assert!(close(blend_pixel([0.0; 4], b, mode), b), "{mode:?}");
            if mode != BlendMode::Add { assert!(close(blend_pixel([0.4, 0.2, 0.1, 0.5], [0.0; 4], mode), [0.4, 0.2, 0.1, 0.5])); }
            // Half strength lands halfway between the backdrop and the full blend.
            let full = blend_pixel([0.8, 0.4, 0.2, 1.0], b, mode);
            let half = blend_pixel([0.4, 0.2, 0.1, 0.5], b, mode);
            if mode != BlendMode::Add {
                for k in 0..4 { assert!((half[k] - (b[k] + full[k]) / 2.0).abs() < 1e-5, "{mode:?}"); }
            }
        }
        let mut canvas = Image::filled(4, 2, b);
        let mut layer = Image::new(4, 2);
        layer.px[1] = [1.0, 0.0, 0.0, 1.0];
        layer.px[6] = [1.0, 0.0, 0.0, 1.0];
        blend_onto(&mut canvas, &layer, BlendMode::Multiply, (0, 0, 4, 1));
        assert!(close(canvas.at(1, 0), [0.5, 0.0, 0.0, 1.0]));
        // Outside the area nothing is drawn.
        assert_eq!(canvas.at(2, 1), b);
    }
}
