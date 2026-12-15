//! A frame and its matte made into the cut-out picture: the subject kept, the rest see-through, blurred or a
//! colour. The settings and their meaning are those of the Remove background effect
//! (Core/Sources/EditorCore/GamingEffects.swift), and the steps those of the iPad's renderer
//! (App/Sources/Engine/Effects/BackgroundRemoval.swift): the matte is stretched over the picture, feathered by a
//! Gaussian of sigma `feather / 2`, and the picture blended over the background by it, premultiplied as Core Image
//! does. Pixel sizes are "at a 1080-high frame": `pixel_scale` is the picture's height / 1080.

use crate::blur;
use crate::image::RgbaImage;
use crate::matte::Matte;
use std::collections::HashMap;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Background {
    /// The tracks below show through.
    SeeThrough,
    /// The picture itself, blurred by this sigma (px at 1080).
    Blur { radius: f32 },
    /// One colour, opaque (RGB 0…1).
    Colour([f32; 3]),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CutoutLook {
    /// px at 1080.
    pub feather: f32,
    pub background: Background,
}

impl Default for CutoutLook {
    fn default() -> Self { CutoutLook { feather: 3.0, background: Background::SeeThrough } }
}

impl CutoutLook {
    /// From the effect's settings at one moment (`subject` isn't used here: it chose how the matte was made).
    /// Missing settings take the effect's defaults; values are kept inside the effect's ranges.
    pub fn from_parameters(values: &HashMap<String, f64>) -> CutoutLook {
        let get = |key: &str, default: f64, lo: f64, hi: f64| {
            values.get(key).copied().filter(|v| v.is_finite()).unwrap_or(default).clamp(lo, hi)
        };
        let feather = get("feather", 3.0, 0.0, 50.0) as f32;
        let background = match get("background", 0.0, 0.0, 2.0).round() as i64 {
            1 => Background::Blur { radius: get("blur", 30.0, 0.0, 100.0) as f32 },
            2 => Background::Colour(hsb(get("hue", 120.0, 0.0, 360.0), get("saturation", 1.0, 0.0, 1.0),
                                        get("brightness", 0.8, 0.0, 1.0))),
            _ => Background::SeeThrough,
        };
        CutoutLook { feather, background }
    }
}

/// Hue (degrees), saturation and brightness to RGB, exactly as `GamingEffectRenderer.hsb` on iPad.
pub fn hsb(hue: f64, saturation: f64, brightness: f64) -> [f32; 3] {
    let h = ((hue % 360.0) + 360.0) % 360.0 / 60.0;
    let c = brightness * saturation;
    let x = c * (1.0 - ((h % 2.0) - 1.0).abs());
    let m = brightness - c;
    let (r, g, b) = match h as i64 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    [(r + m) as f32, (g + m) as f32, (b + m) as f32]
}

/// The cut-out picture. `matte` may be any size: it covers the whole frame. `pixel_scale` is frame height / 1080.
pub fn composite(frame: &RgbaImage, matte: &Matte, look: &CutoutLook, pixel_scale: f32) -> RgbaImage {
    let (w, h) = (frame.width as usize, frame.height as usize);
    let mut mask = matte.coverage_at_size(frame.width, frame.height);
    let feather = look.feather * pixel_scale;
    if feather >= 0.3 { blur::gaussian(&mut mask, w, h, 1, feather / 2.0); }

    // The picture, premultiplied, 0…1.
    let mut fg: Vec<f32> = Vec::with_capacity(w * h * 4);
    for px in frame.data.chunks_exact(4) {
        let a = px[3] as f32 / 255.0;
        fg.extend_from_slice(&[px[0] as f32 / 255.0 * a, px[1] as f32 / 255.0 * a, px[2] as f32 / 255.0 * a, a]);
    }
    let bg: Option<Vec<f32>> = match look.background {
        Background::SeeThrough => None,
        Background::Blur { radius } => {
            let mut b = fg.clone();
            let sigma = radius * pixel_scale;
            if sigma >= 0.3 { blur::gaussian(&mut b, w, h, 4, sigma); }
            Some(b)
        }
        Background::Colour(_) => None,
    };
    let colour = match look.background { Background::Colour(c) => Some(c), _ => None };

    let mut out = RgbaImage::new(frame.width, frame.height);
    for i in 0..w * h {
        let m = mask[i].clamp(0.0, 1.0);
        let mut p = [0f32; 4];
        for c in 0..4 {
            let back = match (&bg, colour) {
                (Some(b), _) => b[i * 4 + c],
                (None, Some(rgb)) => if c == 3 { 1.0 } else { rgb[c] },
                (None, None) => 0.0,
            };
            p[c] = fg[i * 4 + c] * m + back * (1.0 - m);
        }
        let a = p[3];
        let px = if a <= 0.0 {
            [0, 0, 0, 0]
        } else {
            let un = |v: f32| ((v / a).clamp(0.0, 1.0) * 255.0).round() as u8;
            [un(p[0]), un(p[1]), un(p[2]), (a.clamp(0.0, 1.0) * 255.0).round() as u8]
        };
        out.data[i * 4..i * 4 + 4].copy_from_slice(&px);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hsb_matches_the_ipad_formula() {
        assert_eq!(hsb(0.0, 1.0, 1.0), [1.0, 0.0, 0.0]);
        let g = hsb(120.0, 1.0, 0.8);
        assert!((g[0]).abs() < 1e-6 && (g[1] - 0.8).abs() < 1e-6 && g[2].abs() < 1e-6);
        assert_eq!(hsb(360.0, 1.0, 1.0), hsb(0.0, 1.0, 1.0));
        assert_eq!(hsb(-120.0, 1.0, 1.0), hsb(240.0, 1.0, 1.0));
    }

    #[test]
    fn settings_follow_the_effect() {
        let mut v = HashMap::new();
        assert_eq!(CutoutLook::from_parameters(&v), CutoutLook::default());
        v.insert("background".into(), 1.4);
        v.insert("blur".into(), 400.0);
        assert_eq!(CutoutLook::from_parameters(&v).background, Background::Blur { radius: 100.0 });
        v.insert("background".into(), 2.0);
        v.insert("feather".into(), f64::NAN);
        let look = CutoutLook::from_parameters(&v);
        assert_eq!(look.feather, 3.0);
        assert_eq!(look.background, Background::Colour(hsb(120.0, 1.0, 0.8)));
    }

    #[test]
    fn see_through_keeps_only_the_subject() {
        let frame = RgbaImage::filled(4, 1, [200, 100, 50, 255]);
        let matte = Matte::from_gray8(4, 1, &[0, 64, 191, 255]);
        let look = CutoutLook { feather: 0.0, background: Background::SeeThrough };
        let out = composite(&frame, &matte, &look, 1.0);
        assert_eq!(out.pixel(0, 0), [0, 0, 0, 0]);
        assert_eq!(out.pixel(1, 0), [200, 100, 50, 64]);
        assert_eq!(out.pixel(2, 0), [200, 100, 50, 191]);
        assert_eq!(out.pixel(3, 0), [200, 100, 50, 255]);
    }

    #[test]
    fn colour_background_is_opaque_and_mixed_by_coverage() {
        let frame = RgbaImage::filled(3, 1, [255, 255, 255, 255]);
        let matte = Matte::from_gray8(3, 1, &[0, 128, 255]);
        let look = CutoutLook { feather: 0.0, background: Background::Colour([0.0, 0.0, 0.0]) };
        let out = composite(&frame, &matte, &look, 1.0);
        assert_eq!(out.pixel(0, 0), [0, 0, 0, 255]);
        assert_eq!(out.pixel(1, 0), [128, 128, 128, 255]);
        assert_eq!(out.pixel(2, 0), [255, 255, 255, 255]);
    }
}
