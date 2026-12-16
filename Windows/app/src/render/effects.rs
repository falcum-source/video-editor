//! A clip's effects on its own picture, in the clip's order, before colour and masks: EffectRenderer.swift and
//! GamingEffectRenderer.swift with their kernels (EffectKernels.metal, GamingKernels.metal). Everything works on
//! linear, premultiplied pixels, as Core Image does. Kernels written for Core Image's coordinates (y up) are
//! ported as they are and read the picture through `Image::sample_ci`.
//!
//! Where the iPad uses a built-in Core Image filter whose exact maths Apple doesn't publish (CIVignette, CIBloom,
//! CIMotionBlur, CIZoomBlur, CIKaleidoscope, CIColorPosterize, CIRandomGenerator, CIMorphologyMaximum), the filter
//! is redone from what it is documented to do: the look is the same, single pixels may differ a little.

use super::blur;
use super::color::to_linear;
use super::image::Image;
use super::look::{Effect, EffectKind};
use cutout::matte::Matte;
use std::sync::Arc;
use editor_core::Time;

/// What effects need besides the picture.
#[derive(Clone, Copy, Debug)]
pub struct EffectContext<'a> {
    /// The picture's pixels per pixel of a 1080-high frame: sizes in effects are given at 1080.
    pub pixel_scale: f32,
    /// Where in the clip's media the frame is: effect values are keyframed in source time.
    pub source_time: Time,
    /// Remove background's saved cutout, when the clip names one (analysis/subject_masks.rs).
    pub subject: Option<&'a dyn SubjectMatte>,
}

/// Where Remove background's matte for a moment comes from (a clip's saved cutout; a known one in tests).
pub trait SubjectMatte: std::fmt::Debug + Sync {
    /// The matte at a media time; None where there is none.
    fn at(&self, source_time: Time) -> Option<Arc<Matte>>;
}

/// The kept rectangle of a Crop, in pixels (x: left to right, y: top to bottom) and its feather's width.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CropRect { pub left: f32, pub right: f32, pub top: f32, pub bottom: f32, pub feather: f32 }

/// What a Crop keeps of a `w` x `h` picture; None when it cuts nothing.
pub fn crop_rect(v: &impl Fn(&str) -> f64, w: f32, h: f32) -> Option<CropRect> {
    let (l, r, t, b) = (v("left") as f32, v("right") as f32, v("top") as f32, v("bottom") as f32);
    if l <= 0.0005 && r <= 0.0005 && t <= 0.0005 && b <= 0.0005 { return None; }
    Some(CropRect { left: l * w, right: w - r * w, top: t * h, bottom: h - b * h, feather: v("feather") as f32 * h })
}

/// How much of a pixel (its centre at `x`, `y`) a Crop keeps: 1 well inside, 0 outside, a smooth ramp over the
/// feather's width inwards from each edge (and over one pixel at a hard edge, so it isn't jagged).
pub fn crop_coverage(c: &CropRect, x: f32, y: f32) -> f32 {
    let d = (x - c.left).min(c.right - x).min(y - c.top).min(c.bottom - y);
    let t = ((d + 0.5) / c.feather.max(1.0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// Every switched-on effect, in order.
pub fn apply_all(effects: &[Effect], img: &mut Image, c: &EffectContext) {
    for e in effects.iter().filter(|e| e.enabled) {
        if img.is_empty() { return; }
        apply(e, img, c);
    }
}

/// One effect.
pub fn apply(effect: &Effect, img: &mut Image, c: &EffectContext) {
    let v = |key: &str| effect.value(key, c.source_time);
    let px = |key: &str| v(key) as f32 * c.pixel_scale;
    let (w, h) = (img.width as f32, img.height as f32);
    match effect.kind {
        // The clip's own movement is blurred where it is placed (`place::motion_blurred`); the movement inside the
        // picture (quality 2 or 3) when its frames are read, from the frame before (`export::flow_blur`).
        EffectKind::MotionBlur => {}

        EffectKind::GaussianBlur => {
            let r = px("radius");
            if r >= 0.3 { *img = blur::gaussian(img, r); }
        }

        EffectKind::DirectionalBlur => {
            let r = px("radius");
            if r >= 0.5 {
                // The editor's angles turn clockwise, which with y down is the usual way round.
                let (sin, cos) = (v("angle") as f32).to_radians().sin_cos();
                *img = blur::along_line(img, r, cos, sin);
            }
        }

        EffectKind::Sharpen => {
            let amount = v("amount") as f32;
            if amount > 0.001 {
                // CIUnsharpMask: the picture plus `amount` of what a blur takes away.
                let blurred = blur::gaussian(img, (2.5 * c.pixel_scale).max(0.5));
                img.px.iter_mut().zip(&blurred.px).for_each(|(p, b)| {
                    for k in 0..4 { p[k] += amount * (p[k] - b[k]); }
                    p[3] = p[3].clamp(0.0, 1.0);
                });
            }
        }

        EffectKind::Vignette => {
            let intensity = v("intensity") as f32;
            if intensity > 0.001 {
                // CIVignette: darker towards the corners, from `radius` (a share of the half diagonal) out.
                let reach = (v("radius") as f32).max(0.0001) * 0.5 * w.hypot(h);
                img.map(|x, y, p| {
                    let d = (x as f32 + 0.5 - w / 2.0).hypot(y as f32 + 0.5 - h / 2.0);
                    let s = (d / reach).min(1.0);
                    let k = (1.0 - intensity * s * s).clamp(0.0, 1.0);
                    [p[0] * k, p[1] * k, p[2] * k, p[3]]
                });
            }
        }

        EffectKind::Glow => {
            let (intensity, r) = (v("intensity") as f32, px("radius"));
            if intensity > 0.001 && r >= 0.5 { *img = blur::bloom(img, r, intensity); }
        }

        EffectKind::RadiantGlow => super::radiant_glow::apply(img, &super::radiant_glow::Settings::read(effect, c.source_time, c.pixel_scale)),

        EffectKind::ChromaKey => {
            let (hue, tol, soft, spill) = ((v("hue") / 360.0) as f32, v("tolerance") as f32, v("softness") as f32, v("spill") as f32);
            img.map(|_, _, s| chroma_key(s, hue, tol, soft, spill));
        }

        EffectKind::FilmGrain => {
            let amount = v("amount") as f32;
            if amount > 0.001 { grain(img, amount, v("size") as f32 * c.pixel_scale, c.source_time); }
        }

        EffectKind::Pixelate => {
            let size = px("size");
            // Blocks start at the picture's bottom-left corner, as on the iPad (Core Image's origin).
            if size >= 1.5 { *img = pixelate(img, size, (0.0, h)); }
        }

        EffectKind::CameraShake => {
            let amount = v("amount");
            if amount <= 0.01 { return; }
            let (sx, sy, degrees) = motion::shake(c.source_time, amount, v("frequency"), v("rotation"), v("seed"));
            // Zoomed just enough (for the most the shake can reach, so it doesn't breathe) that no edge shows.
            let reach = amount as f32 * c.pixel_scale;
            let turn = (v("rotation") as f32).to_radians();
            let smallest = w.min(h);
            let cover = 1.0 + 2.0 * reach / smallest + turn.sin().abs() * (w + h) / smallest;
            // With y down, the editor's clockwise turn and downward offset are as they are.
            let m = Affine2::around((w / 2.0, h / 2.0), cover, (degrees as f32).to_radians())
                .then_move(sx as f32 * c.pixel_scale, sy as f32 * c.pixel_scale);
            *img = m.warp(img, Image::sample);
        }

        EffectKind::RgbSplit => {
            let amount = px("amount");
            if amount < 0.3 { return; }
            let angle = (v("angle") as f32).to_radians();
            // In Core Image's coordinates, as the kernel is.
            let (ox, oy) = (amount * angle.cos(), -amount * angle.sin());
            let src = img.clone();
            img.map(|x, y, _| {
                let (px, py) = ci(x, y, h);
                let r = src.sample_ci(px + ox, py + oy);
                let g = src.sample_ci(px, py);
                let b = src.sample_ci(px - ox, py - oy);
                [r[0], g[1], b[2], g[3].max(r[3]).max(b[3])]
            });
        }

        EffectKind::Glitch => {
            let intensity = v("intensity") as f32;
            if intensity <= 0.001 { return; }
            let step = motion::glitch_step(c.source_time, v("rate"), v("seed"));
            let seed = (step % 100_003) as f32 / 100.0;
            *img = glitch(img, seed, intensity, px("blockSize").max(2.0), px("blockShift") * intensity,
                          px("sliceShift") * intensity, px("colorJitter"));
        }

        EffectKind::ZoomPunch => {
            let scale = |t: Time| 1.0 + effect.value("amount", t) * motion::pulse(t, effect.value("rate", t), effect.value("decay", t));
            let now = scale(c.source_time);
            if now <= 1.0005 { return; }
            let centre = (w / 2.0, h / 2.0);
            *img = Affine2::around(centre, now as f32, 0.0).warp(img, Image::sample);
            // Blurred along the zoom by how fast it changes (over a sixtieth of a second).
            let before = scale(c.source_time - Time::seconds(1.0 / 60.0));
            let speed = (now - before).abs() as f32;
            let amount = (v("blur") as f32 * speed * 0.5 * w.hypot(h)).min(150.0 * c.pixel_scale);
            if amount >= 1.0 { *img = blur::zoom(img, centre, amount); }
        }

        EffectKind::Flash => {
            let k = (v("amount") * motion::pulse(c.source_time, v("rate"), v("decay"))) as f32;
            if k <= 0.002 { return; }
            img.map(|_, _, s| flash(s, k));
            let bloom = v("bloom") as f32 * k.min(1.5);
            if bloom > 0.01 { *img = blur::bloom(img, 24.0 * c.pixel_scale, bloom); }
        }

        EffectKind::Vhs => {
            // The tracking band and the noise move on with the media's time: 30 changes a second.
            let seed = vhs_seed(c.source_time);
            *img = vhs(img, seed, v("amount") as f32, v("scanlines") as f32, v("lines") as f32, px("bleed"), v("noise") as f32);
            // A little softness, as tape had.
            let soft = 0.8 * c.pixel_scale * v("amount") as f32;
            if soft >= 0.3 { *img = blur::gaussian(img, soft); }
        }

        EffectKind::RadialBlur => {
            let amount = px("amount");
            if amount < 0.5 { return; }
            let centre = (w / 2.0 + v("centerX") as f32 * w, h / 2.0 + v("centerY") as f32 * h);
            *img = blur::zoom(img, centre, amount);
        }

        EffectKind::Mirror => {
            let mode = v("mode").round() as i32;
            let src = img.clone();
            img.map(|x, y, _| {
                let (mut qx, mut qy) = ci(x, y, h);
                // Core Image's y points up: "top" is the high y.
                if mode == 0 && qx > w * 0.5 { qx = w - qx; }
                if mode == 1 && qx < w * 0.5 { qx = w - qx; }
                if mode == 2 && qy < h * 0.5 { qy = h - qy; }
                if mode == 3 && qy > h * 0.5 { qy = h - qy; }
                if mode == 4 {
                    if qx > w * 0.5 { qx = w - qx; }
                    if qy < h * 0.5 { qy = h - qy; }
                }
                src.sample_ci(qx, qy)
            });
        }

        EffectKind::Kaleidoscope => {
            // CIKaleidoscope: one wedge of the picture repeated round the centre, mirrored at its sides.
            let count = v("segments").round().max(2.0) as f32;
            let start = -(v("angle") as f32).to_radians();
            let wedge = std::f32::consts::TAU / count;
            let src = img.clone();
            img.map(|x, y, _| {
                let (px, py) = ci(x, y, h);
                let (dx, dy) = (px - w / 2.0, py - h / 2.0);
                let r = dx.hypot(dy);
                let mut a = (dy.atan2(dx) - start).rem_euclid(wedge);
                if a > wedge / 2.0 { a = wedge - a; }
                let a = a + start;
                src.sample_ci(w / 2.0 + r * a.cos(), h / 2.0 + r * a.sin())
            });
        }

        EffectKind::OutlineGlow => {
            let colour = hsb(v("hue"), v("saturation"), v("brightness"));
            *img = outline(img, px("width"), px("glow"), v("intensity") as f32, colour);
        }

        EffectKind::LensDistortion => {
            let (amount, zoom) = (v("amount") as f32, v("zoom") as f32);
            if amount.abs() <= 0.001 && (zoom - 1.0).abs() <= 0.001 { return; }
            let half_diagonal = 0.5 * w.hypot(h);
            let k = -amount * 0.5;
            let src = img.clone();
            img.map(|x, y, _| {
                let (px, py) = (x as f32 + 0.5 - w / 2.0, y as f32 + 0.5 - h / 2.0);
                let (dx, dy) = (px / half_diagonal, py / half_diagonal);
                let r2 = dx * dx + dy * dy;
                let s = (1.0 + k * r2 + k * 0.5 * r2 * r2) / zoom.max(0.01);
                src.sample(w / 2.0 + dx * s * half_diagonal, h / 2.0 + dy * s * half_diagonal)
            });
        }

        EffectKind::Posterize => {
            // CIColorPosterize: each channel to one of `levels` steps.
            let levels = v("levels").round().max(2.0) as f32;
            img.map_colour(|c| c.map(|v| (v.clamp(0.0, 1.0) * (levels - 1.0)).round() / (levels - 1.0)));
        }

        EffectKind::Invert => {
            let amount = v("amount") as f32;
            if amount > 0.001 {
                img.map(|_, _, s| {
                    let a = s[3];
                    [s[0] + (a - s[0] - s[0]) * amount, s[1] + (a - s[1] - s[1]) * amount, s[2] + (a - s[2] - s[2]) * amount, a]
                });
            }
        }

        EffectKind::Letterbox => {
            let (ratio, opacity) = (v("ratio") as f32, v("opacity") as f32);
            if opacity <= 0.001 { return; }
            // Only when the picture is taller than the shape asked for.
            let band = w / ratio;
            if band >= h - 0.5 { return; }
            let (top, bottom) = (h / 2.0 - band / 2.0, h / 2.0 + band / 2.0);
            img.map(|_, y, s| {
                let yc = y as f32 + 0.5;
                if yc >= top && yc <= bottom { return s; }
                let black = [0.0, 0.0, 0.0, 1.0];
                std::array::from_fn(|k| s[k] + (black[k] - s[k]) * opacity)
            });
        }

        EffectKind::Crop => {
            let c = crop_rect(&v, w, h);
            if let Some(c) = c {
                img.map(|x, y, s| {
                    let k = crop_coverage(&c, x as f32 + 0.5, y as f32 + 0.5);
                    [s[0] * k, s[1] * k, s[2] * k, s[3] * k]
                });
            }
        }

        // The iPad finds the subject with Apple's Vision as it draws; Windows reads the clip's saved cutout (made
        // once by the cutout models). Without one the picture is left as it is, as the iPad does when Vision finds
        // nothing.
        EffectKind::RemoveBackground => {
            let Some(matte) = c.subject.and_then(|m| m.at(c.source_time)) else { return };
            remove_background(img, &matte, px("feather"), v("background").round() as i32, px("blur"),
                              hsb(v("hue"), v("saturation"), v("brightness")));
        }
    }
}

/// Core Image's coordinates (y up) of the centre of pixel (x, y) of a picture `h` high.
#[inline]
/// Remove background with a made mask (`BackgroundRemoval.apply`): the mask stretched over the picture, softened by
/// `feather`, and what it leaves out see-through (`background` 0), the picture blurred by `blur_px` (1) or `colour`
/// (2), mixed as CIBlendWithMask does.
pub fn remove_background(img: &mut Image, matte: &Matte, feather: f32, background: i32, blur_px: f32, colour: [f32; 3]) {
    let (w, h) = (img.width as f32, img.height as f32);
    let mut m = Image::generate(img.width, img.height, |x, y| {
        let k = matte.sample((x as f32 + 0.5) / w, (y as f32 + 0.5) / h);
        [k, k, k, k]
    });
    if feather >= 0.3 { m = blur::gaussian(&m, feather / 2.0); }
    let back: Option<Image> = match background {
        1 if blur_px >= 0.3 => Some(blur::gaussian(img, blur_px)),
        1 => Some(img.clone()),
        _ => None,
    };
    // See-through: clear; else the colour, covering.
    let fill = if background == 2 { [colour[0], colour[1], colour[2], 1.0] } else { [0.0; 4] };
    img.map(|x, y, p| {
        let k = m.at(x, y)[3].clamp(0.0, 1.0);
        let b = back.as_ref().map_or(fill, |b| b.at(x, y));
        std::array::from_fn(|i| p[i] * k + b[i] * (1.0 - k))
    });
}

fn ci(x: usize, y: usize, h: f32) -> (f32, f32) { (x as f32 + 0.5, h - (y as f32 + 0.5)) }

// MARK: Kernels

/// GamingKernels' `hash21`: a number in 0…1 for a point and a seed.
#[inline]
pub fn hash21(px: f32, py: f32, seed: f32) -> f32 {
    let v = ((px * 127.1 + py * 311.7) + seed * 74.7).sin() * 43758.545;
    v - v.floor()
}

fn smoothstep(a: f32, b: f32, x: f32) -> f32 {
    let t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// EffectKernels' `chromaKey`.
pub fn chroma_key(s: [f32; 4], key_hue: f32, tolerance: f32, softness: f32, spill: f32) -> [f32; 4] {
    if s[3] <= 0.0 { return s; }
    let mut c = [s[0] / s[3], s[1] / s[3], s[2] / s[3]];
    let hi = c[0].max(c[1]).max(c[2]);
    let lo = c[0].min(c[1]).min(c[2]);
    let delta = hi - lo;
    let sat = if hi > 0.0 { delta / hi } else { 0.0 };
    let mut hue = 0.0;
    if delta > 0.0 {
        hue = if hi == c[0] { ((c[1] - c[2]) / delta + 6.0) % 6.0 }
            else if hi == c[1] { (c[2] - c[0]) / delta + 2.0 }
            else { (c[0] - c[1]) / delta + 4.0 };
        hue /= 6.0;
    }
    let d = (hue - key_hue).abs();
    let d = d.min(1.0 - d) * 2.0;
    // Greys, blacks and pale colours are never keyed, whatever their hue.
    let colourful = smoothstep(0.08, 0.25, sat) * smoothstep(0.03, 0.15, hi);
    let key = (1.0 - smoothstep(tolerance, tolerance + softness + 0.0001, d)) * colourful;
    let near = (1.0 - smoothstep(tolerance, tolerance + softness + 0.2, d)) * colourful;
    let grey = c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722;
    let m = (spill * near).clamp(0.0, 1.0);
    for v in &mut c { *v += (grey - *v) * m; }
    let a = s[3] * (1.0 - key);
    [c[0] * a, c[1] * a, c[2] * a, a]
}

/// GamingKernels' `flashKernel`.
fn flash(s: [f32; 4], k: f32) -> [f32; 4] {
    let a = s[3];
    let m = (k * 0.6).clamp(0.0, 1.0);
    let f = |v: f32| (v + (a - v) * m + v * k * 0.4).min(a);
    [f(s[0]), f(s[1]), f(s[2]), a]
}

/// `CIPixellate`: blocks of `size` pixels, each the colour at its middle, laid from `origin` (x, y down).
pub fn pixelate(img: &Image, size: f32, origin: (f32, f32)) -> Image {
    let src = img;
    Image::generate(img.width, img.height, |x, y| {
        let bx = ((x as f32 + 0.5 - origin.0) / size).floor();
        let by = ((y as f32 + 0.5 - origin.1) / size).floor();
        src.sample(origin.0 + (bx + 0.5) * size, origin.1 + (by + 0.5) * size)
    })
}

/// Film grain that changes every frame: each colour multiplied by 1 ± amount / 2, so clear parts stay clear. The
/// noise is random values on a grid of `size`-pixel cells, read between them, at a place in the noise picked by
/// the media's time (the iPad's `grain`, with its own random picture in place of CIRandomGenerator's).
fn grain(img: &mut Image, amount: f32, size: f32, seed: Time) {
    let mut hsh = (seed.0 as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    hsh ^= hsh >> 29;
    let (dx, dy) = ((hsh % 4096) as f32, ((hsh >> 20) % 4096) as f32);
    let cell = size.max(1.0);
    let h = img.height as f32;
    let noise = |ix: i64, iy: i64| -> f32 {
        let mut v = (ix as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ (iy as u64).wrapping_mul(0xC2B2_AE3D_27D4_EB4F);
        v = motion::hash(v);
        (v >> 40) as f32 / (1u64 << 24) as f32
    };
    img.map(|x, y, p| {
        // The noise is laid from the picture's bottom-left corner, as on the iPad.
        let (u, v) = ((x as f32 + 0.5) / cell + dx - 0.5, (h - y as f32 - 0.5) / cell + dy - 0.5);
        let (fu, fv) = (u.floor(), v.floor());
        let (tu, tv) = (u - fu, v - fv);
        let (iu, iv) = (fu as i64, fv as i64);
        let top = noise(iu, iv) + (noise(iu + 1, iv) - noise(iu, iv)) * tu;
        let bottom = noise(iu, iv + 1) + (noise(iu + 1, iv + 1) - noise(iu, iv + 1)) * tu;
        let n = top + (bottom - top) * tv;
        let k = 1.0 - amount / 2.0 + amount * n;
        [p[0] * k, p[1] * k, p[2] * k, p[3]]
    });
}

/// GamingKernels' `glitch` (the picture's edges going on past it).
pub fn glitch(img: &Image, seed: f32, intensity: f32, block: f32, block_shift: f32, slice_shift: f32, jitter: f32) -> Image {
    let h = img.height as f32;
    Image::generate(img.width, img.height, |x, y| {
        let (mut px, mut py) = ci(x, y, h);
        let (qx, qy) = (px, py);
        // Slices: bands of rows of a height that changes with the seed, some of them slid sideways.
        let band_height = (h * (0.02 + (0.12 - 0.02) * hash21(3.0, 1.0, seed))).max(4.0);
        let band = (qy / band_height).floor();
        let slid = if hash21(band, 7.0, seed) >= 1.0 - intensity * 0.55 { 1.0 } else { 0.0 };
        px += (hash21(band, 13.0, seed) - 0.5) * 2.0 * slice_shift * slid;
        // Blocks: a few squares show another part of the picture.
        let b = block.max(1.0);
        let (cx, cy) = ((qx / b).floor(), (qy / b).floor());
        let moved = if hash21(cx, cy, seed + 3.1) >= 1.0 - intensity * 0.3 { 1.0 } else { 0.0 };
        let shift = (hash21(cx + 17.0, cy + 17.0, seed) - 0.5, hash21(cx + 29.0, cy + 29.0, seed) - 0.5);
        px += shift.0 * 2.0 * block_shift * moved;
        py += shift.1 * 2.0 * block_shift * moved;
        // Colours pulled apart sideways, more in the moved parts.
        let j = jitter * intensity * (0.4 + 0.6 * f32::max(slid, moved));
        let jx = (hash21(band, 41.0, seed) - 0.5) * 2.0 * j;
        let r = img.sample_ci(px + jx, py);
        let g = img.sample_ci(px, py);
        let bl = img.sample_ci(px - jx, py);
        [r[0], g[1], bl[2], g[3].max(r[3]).max(bl[3])]
    })
}

/// The VHS look's random numbers change 30 times a second of the media.
pub fn vhs_seed(t: Time) -> u32 { (t.0.div_euclid(Time::PER_SECOND / 30) % 100_000) as u32 }

/// A number in 0…1 from three whole numbers: PCG's output step, chained. Whole-number arithmetic only, so the
/// graphics card's shader (render/gpu, `hash3`) gives exactly the same numbers.
#[inline]
pub fn hash3(a: u32, b: u32, c: u32) -> f32 {
    fn pcg(v: u32) -> u32 {
        let s = v.wrapping_mul(747_796_405).wrapping_add(2_891_336_453);
        let w = ((s >> ((s >> 28) + 4)) ^ s).wrapping_mul(277_803_737);
        (w >> 22) ^ w
    }
    (pcg(a ^ pcg(b ^ pcg(c))) >> 8) as f32 / 16_777_216.0
}

/// GamingKernels' `vhs`, with its random numbers from `hash3` on whole pixels instead of the kernel's `sin` hash
/// (which no two machines work out alike): the same look, but not the iPad's exact pixels.
fn vhs(img: &Image, seed: u32, amount: f32, scan: f32, lines: f32, bleed: f32, noise: f32) -> Image {
    let h = img.height as f32;
    let rows = img.height as u32;
    Image::generate(img.width, img.height, |x, y| {
        let (mut px, qy) = ci(x, y, h);
        let py = qy;
        // The row counted from the bottom, as Core Image counts.
        let (ix, iy) = (x as u32, rows - 1 - y as u32);
        let v = qy / h.max(1.0);
        // Rows wobble a little, more in the tracking band that rolls up the picture.
        let band_centre = { let b = seed as f32 * 0.0137; b - b.floor() };
        let in_band = 1.0 - smoothstep(0.0, 0.06, (v - band_centre).abs());
        let wobble = (hash3(iy / 2, 3, seed) - 0.5) * (1.5 + 18.0 * in_band) * amount;
        px += wobble;
        let c = img.sample_ci(px, py);
        let r = img.sample_ci(px + bleed, py);
        let b = img.sample_ci(px - bleed, py);
        let mut colour = [r[0], c[1], b[2]];
        // Softer, a little washed out and warm.
        let grey = colour[0] * 0.299 + colour[1] * 0.587 + colour[2] * 0.114;
        let warm = [1.04, 1.0, 0.94];
        for k in 0..3 {
            let washed = (grey + (colour[k] - grey) * 0.75) * warm[k];
            colour[k] += (washed - colour[k]) * amount;
        }
        let line_length = (h / lines.max(1.0)).max(1.0);
        let wave = 0.5 + 0.5 * (std::f32::consts::TAU * qy / line_length).cos();
        let n = (hash3(ix, iy, seed) - 0.5) * noise * 0.35 + in_band * noise * 0.25 * hash3(iy, ix, seed.wrapping_add(1));
        let a = c[3].max(r[3]).max(b[3]);
        let mut out = [0.0; 4];
        for k in 0..3 { out[k] = (colour[k] * (1.0 - scan * 0.45 * wave) + n * c[3]).clamp(0.0, a); }
        out[3] = a;
        out
    })
}

/// A colour from hue (degrees), saturation and brightness, in linear light (`GamingEffectRenderer.hsb`; the iPad
/// gives it as a display colour, which Core Image takes into linear light).
pub fn hsb(hue: f64, saturation: f64, brightness: f64) -> [f32; 3] {
    let h = (hue % 360.0 + 360.0) % 360.0 / 60.0;
    let c = brightness * saturation;
    let x = c * (1.0 - (h % 2.0 - 1.0).abs());
    let m = brightness - c;
    let (r, g, b) = match h as i32 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    [to_linear((r + m) as f32), to_linear((g + m) as f32), to_linear((b + m) as f32)]
}

/// A line and a glow around what the picture covers (its alpha), drawn under the picture so only the outside of a
/// cut-out shows them (`GamingEffectRenderer.outline`). A picture that covers all of itself gets nothing.
pub fn outline(img: &Image, width: f32, glow: f32, intensity: f32, colour: [f32; 3]) -> Image {
    if intensity <= 0.001 || (width < 0.5 && glow < 0.5) { return img.clone(); }
    // Worked out on a picture padded with clear, so the line goes round the picture's own edges too.
    let pad = (width + glow).ceil() as usize + 2;
    let (pw, ph) = (img.width + 2 * pad, img.height + 2 * pad);
    let mut padded = Image::new(pw, ph);
    for y in 0..img.height {
        let row = &img.px[y * img.width..(y + 1) * img.width];
        padded.px[(y + pad) * pw + pad..][..img.width].copy_from_slice(row);
    }
    let grown = if width >= 0.5 { blur::grow(&padded, width.round().max(1.0) as usize) } else { padded };
    let mut line = grown;
    line.map(|_, _, p| [colour[0] * p[3], colour[1] * p[3], colour[2] * p[3], p[3]]);
    let mut under = line.clone();
    if glow >= 0.5 {
        let mut haze = blur::gaussian(&line, glow / 2.0);
        // Core Image's colour matrix works on unpremultiplied colours: scaling colour and alpha by k scales the
        // premultiplied colour by k².
        let k = intensity.min(2.0);
        haze.map(|_, _, p| {
            let a = (p[3] * k).min(1.0);
            if p[3] <= 0.0 { return [0.0; 4]; }
            let s = a / p[3] * k;
            [p[0] * s, p[1] * s, p[2] * s, a]
        });
        under.px.iter_mut().zip(&haze.px).for_each(|(l, hz)| {
            let k = 1.0 - l[3];
            for c in 0..4 { l[c] += hz[c] * k; }
        });
    }
    if intensity < 1.0 { under.px.iter_mut().for_each(|p| *p = p.map(|v| v * intensity)); }
    Image::generate(img.width, img.height, |x, y| {
        let s = img.at(x, y);
        let u = under.at(x + pad, y + pad);
        let k = 1.0 - s[3];
        std::array::from_fn(|c| s[c] + u[c] * k)
    })
}

/// x' = a·x + c·y + tx, y' = b·x + d·y + ty, in pixels with y down: how an effect moves a picture inside itself.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Affine2 { pub a: f32, pub b: f32, pub c: f32, pub d: f32, pub tx: f32, pub ty: f32 }

impl Affine2 {
    /// Scaled by `scale` and turned clockwise by `angle` radians around `centre`.
    pub fn around(centre: (f32, f32), scale: f32, angle: f32) -> Affine2 {
        let (sin, cos) = angle.sin_cos();
        let (a, b, c, d) = (cos * scale, sin * scale, -sin * scale, cos * scale);
        Affine2 { a, b, c, d, tx: centre.0 - (a * centre.0 + c * centre.1), ty: centre.1 - (b * centre.0 + d * centre.1) }
    }

    pub fn then_move(self, dx: f32, dy: f32) -> Affine2 { Affine2 { tx: self.tx + dx, ty: self.ty + dy, ..self } }

    /// The picture moved by this, read through `sample` (which says what is outside its edges).
    pub fn warp(&self, img: &Image, sample: fn(&Image, f32, f32) -> [f32; 4]) -> Image {
        let det = self.a * self.d - self.b * self.c;
        if !det.is_finite() || det.abs() < 1e-12 { return Image::new(img.width, img.height); }
        let (ia, ib, ic, id) = (self.d / det, -self.b / det, -self.c / det, self.a / det);
        let (tx, ty) = (self.tx, self.ty);
        Image::generate(img.width, img.height, |x, y| {
            let (px, py) = (x as f32 + 0.5 - tx, y as f32 + 0.5 - ty);
            sample(img, ia * px + ic * py, ib * px + id * py)
        })
    }
}

/// Movement worked out from the media's own time (EditorCore's `EffectMotion`), so every frame is the same each
/// time it is drawn.
pub mod motion {
    use editor_core::Time;

    /// A pulse that starts at every beat (`rate` a second, from source time 0) and dies away: 1 on the beat, then
    /// e^(−decay × seconds since). With `rate` 0 it is 1 all the time.
    pub fn pulse(t: Time, rate: f64, decay: f64) -> f64 {
        if rate <= 0.0001 { return 1.0; }
        let period = 1.0 / rate;
        let mut since = t.as_seconds() % period;
        if since < 0.0 { since += period; }
        (-decay.max(0.0) * since).exp()
    }

    /// Camera shake: an offset in pixels (x right, y down) and a turn in degrees.
    pub fn shake(t: Time, amount: f64, frequency: f64, rotation: f64, seed: f64) -> (f64, f64, f64) {
        let x = t.as_seconds() * frequency.max(0.0);
        let s = seed.round() as i64;
        (amount * noise(x, s.wrapping_mul(3).wrapping_add(1)), amount * noise(x, s.wrapping_mul(3).wrapping_add(2)),
         rotation * noise(x, s.wrapping_mul(3).wrapping_add(3)))
    }

    /// Smooth noise in −1…1 along a line (gradient noise with random slopes at whole numbers).
    pub fn noise(x: f64, seed: i64) -> f64 {
        if !x.is_finite() { return 0.0; }
        let i = x.floor();
        let f = x - i;
        let (a, b) = (slope(i as i64, seed), slope(i as i64 + 1, seed));
        let u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
        (2.0 * (a * f + u * (b * (f - 1.0) - a * f))).clamp(-1.0, 1.0)
    }

    /// A number in −1…1 for a whole number and a seed.
    pub fn slope(i: i64, seed: i64) -> f64 {
        let v = (i as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ (seed as u64).wrapping_mul(0xC2B2_AE3D_27D4_EB4F);
        (hash(v) % 20001) as f64 / 10000.0 - 1.0
    }

    /// The step a glitch is at (it changes `rate` times a second), mixed with its seed.
    pub fn glitch_step(t: Time, rate: f64, seed: f64) -> u64 {
        let step = (t.as_seconds() * rate.max(0.0001)).floor() as i64;
        hash((step as u64).wrapping_add((seed.round() as i64 as u64).wrapping_mul(0x1_0000_01B3)))
    }

    pub fn hash(v: u64) -> u64 {
        let mut x = v;
        x ^= x >> 33;
        x = x.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
        x ^= x >> 33;
        x = x.wrapping_mul(0xC4CE_B9FE_1A85_EC53);
        x ^= x >> 33;
        x
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn effect(kind: &str, values: serde_json::Value) -> Effect {
        let mut parameters = serde_json::Map::new();
        for (k, v) in values.as_object().unwrap() { parameters.insert(k.clone(), json!({"value": v, "keyframes": []})); }
        Effect::read(&json!({"kind": kind, "parameters": parameters})).unwrap()
    }

    fn ctx() -> EffectContext<'static> { EffectContext { pixel_scale: 1.0, source_time: Time::seconds(1.25), subject: None } }

    fn gradient(w: usize, h: usize) -> Image {
        Image::generate(w, h, |x, y| { let v = (x + y) as f32 / (w + h) as f32; [v, v * 0.5, 1.0 - v, 1.0] })
    }

    /// Effects at settings that do nothing leave the picture as it is.
    #[test]
    fn effects_at_nothing_change_nothing() {
        let img = gradient(16, 12);
        let none = [
            ("gaussianBlur", json!({"radius": 0})), ("directionalBlur", json!({"radius": 0})), ("sharpen", json!({"amount": 0})),
            ("vignette", json!({"intensity": 0})), ("glow", json!({"intensity": 0})), ("filmGrain", json!({"amount": 0})),
            ("pixelate", json!({"size": 1})), ("cameraShake", json!({"amount": 0})), ("rgbSplit", json!({"amount": 0})),
            ("glitch", json!({"intensity": 0})), ("zoomPunch", json!({"amount": 0})), ("flash", json!({"amount": 0})),
            ("radialBlur", json!({"amount": 0})), ("outlineGlow", json!({"intensity": 0})),
            ("lensDistortion", json!({"amount": 0, "zoom": 1})), ("invert", json!({"amount": 0})),
            ("letterbox", json!({"opacity": 0})), ("crop", json!({})), ("motionBlur", json!({})), ("removeBackground", json!({})),
        ];
        for (kind, values) in none {
            let mut out = img.clone();
            apply(&effect(kind, values), &mut out, &ctx());
            for (a, b) in out.px.iter().zip(&img.px) {
                for k in 0..4 { assert!((a[k] - b[k]).abs() < 1e-5, "{kind}: {a:?} vs {b:?}"); }
            }
        }
        // A switched-off effect is skipped.
        let mut out = img.clone();
        let mut e = effect("invert", json!({"amount": 1}));
        e.enabled = false;
        apply_all(&[e], &mut out, &ctx());
        assert_eq!(out, img);
    }

    #[test]
    fn colour_effects() {
        // Invert: towards alpha minus the colour.
        let mut img = Image::filled(2, 2, [0.2, 0.4, 0.0, 0.5]);
        apply(&effect("invert", json!({"amount": 1})), &mut img, &ctx());
        assert!((img.at(0, 0)[0] - 0.3).abs() < 1e-6 && (img.at(0, 0)[2] - 0.5).abs() < 1e-6 && img.at(0, 0)[3] == 0.5);
        // Posterize to two steps.
        let mut img = Image::filled(1, 1, [0.3, 0.7, 1.0, 1.0]);
        apply(&effect("posterize", json!({"levels": 2})), &mut img, &ctx());
        assert_eq!(img.at(0, 0), [0.0, 1.0, 1.0, 1.0]);
        // Flash: brighter, never past alpha.
        assert_eq!(flash([0.5, 0.5, 0.5, 1.0], 1.0), [1.0, 1.0, 1.0, 1.0]);
        let f = flash([0.5, 0.0, 0.0, 1.0], 0.5);
        assert!((f[0] - (0.5 + 0.5 * 0.3 + 0.5 * 0.2)).abs() < 1e-6 && (f[1] - 0.3).abs() < 1e-6);
        // Vignette darkens the corners, not the middle.
        let mut img = Image::filled(21, 21, [1.0; 4]);
        apply(&effect("vignette", json!({"intensity": 1, "radius": 1})), &mut img, &ctx());
        assert!((img.at(10, 10)[0] - 1.0).abs() < 1e-3 && img.at(0, 0)[0] < 0.1 && img.at(0, 0)[3] == 1.0);
        // Crop: only the kept rectangle stays, the rest turns see-through; a feather softens the edges inwards.
        let mut img = Image::filled(40, 20, [1.0; 4]);
        apply(&effect("crop", json!({"left": 0.25, "right": 0.25, "top": 0.5})), &mut img, &ctx());
        assert_eq!(img.at(20, 15)[3], 1.0);
        assert_eq!((img.at(5, 15)[3], img.at(35, 15)[3], img.at(20, 3)[3]), (0.0, 0.0, 0.0));
        let mut img = Image::filled(40, 20, [1.0; 4]);
        apply(&effect("crop", json!({"left": 0.5, "feather": 0.2})), &mut img, &ctx());
        let (a, b, c) = (img.at(20, 10)[3], img.at(22, 10)[3], img.at(30, 10)[3]);
        assert!(a > 0.0 && a < b && b < c && c == 1.0, "{a} {b} {c}");
        assert_eq!(img.at(10, 10)[3], 0.0);
        // Everything cropped away leaves nothing.
        let mut img = Image::filled(8, 8, [1.0; 4]);
        apply(&effect("crop", json!({"left": 0.6, "right": 0.6})), &mut img, &ctx());
        assert!(img.px.iter().all(|p| p[3] == 0.0));
        // Letterbox: black bars above and below a wide band.
        let mut img = Image::filled(40, 40, [1.0; 4]);
        apply(&effect("letterbox", json!({"ratio": 2, "opacity": 1})), &mut img, &ctx());
        assert_eq!((img.at(5, 2), img.at(5, 20), img.at(5, 37)), ([0.0, 0.0, 0.0, 1.0], [1.0; 4], [0.0, 0.0, 0.0, 1.0]));
        // Grain changes colours around their value, not alpha, and differs between frames.
        let mut a = Image::filled(32, 32, [0.5, 0.5, 0.5, 1.0]);
        let mut b = a.clone();
        let e = effect("filmGrain", json!({"amount": 1, "size": 1}));
        apply(&e, &mut a, &ctx());
        apply(&e, &mut b, &EffectContext { source_time: Time::seconds(2.0), ..ctx() });
        let mean: f32 = a.px.iter().map(|p| p[0]).sum::<f32>() / 1024.0;
        assert!((mean - 0.5).abs() < 0.05, "{mean}");
        assert!(a.px.iter().all(|p| p[3] == 1.0 && p[0] >= 0.25 && p[0] <= 0.75));
        assert_ne!(a, b);
    }

    #[test]
    fn remove_background_uses_the_made_masks() {
        // A 4 × 2 matte: the left half is the subject, shown from 1.25 s for a frame.
        #[derive(Debug)]
        struct Known(Arc<Matte>);
        impl SubjectMatte for Known {
            fn at(&self, t: Time) -> Option<Arc<Matte>> { (t >= Time::seconds(1.25) && t < Time::seconds(1.3)).then(|| self.0.clone()) }
        }
        let masks = Known(Arc::new(Matte::from_gray8(4, 2, &[255, 255, 0, 0, 255, 255, 0, 0])));
        let masks: &dyn SubjectMatte = &masks;
        let picture = Image::generate(8, 4, |_, _| [0.5, 0.25, 0.125, 1.0]);
        let with = |values: serde_json::Value, subject: Option<&dyn SubjectMatte>| {
            let mut img = picture.clone();
            apply(&effect("removeBackground", values), &mut img, &EffectContext { subject, ..ctx() });
            img
        };
        // No masks: nothing changes, as on the iPad when Vision finds nothing.
        assert_eq!(with(json!({}), None).px, picture.px);
        // See-through: the subject kept, the rest clear.
        let out = with(json!({"feather": 0}), Some(masks));
        assert_eq!(out.at(0, 0), picture.at(0, 0));
        assert_eq!(out.at(7, 3), [0.0; 4]);
        // A colour behind.
        let out = with(json!({"feather": 0, "background": 2, "hue": 0, "saturation": 1, "brightness": 1}), Some(masks));
        assert_eq!(out.at(7, 0), [1.0, 0.0, 0.0, 1.0]);
        assert_eq!(out.at(1, 0), picture.at(1, 0));
        // Feathered: the edge goes over gradually.
        let out = with(json!({"feather": 6}), Some(masks));
        let a: Vec<f32> = (0..8).map(|x| out.at(x, 1)[3]).collect();
        assert!(a.windows(2).all(|w| w[0] >= w[1] - 1e-6) && a[3] < 1.0 && a[4] > 0.0, "{a:?}");
        // Another moment than the masks': nothing changes.
        let mut img = picture.clone();
        apply(&effect("removeBackground", json!({})), &mut img, &EffectContext { subject: Some(masks), source_time: Time::seconds(3.0), ..ctx() });
        assert_eq!(img.px, picture.px);
    }

    #[test]
    fn chroma_key_removes_green_only() {
        let green = chroma_key([0.1, 0.8, 0.1, 1.0], 120.0 / 360.0, 0.25, 0.1, 0.5);
        assert!(green[3] < 1e-4);
        let red = chroma_key([0.8, 0.1, 0.1, 1.0], 120.0 / 360.0, 0.25, 0.1, 0.5);
        assert_eq!(red, [0.8, 0.1, 0.1, 1.0]);
        let grey = chroma_key([0.5, 0.5, 0.5, 1.0], 120.0 / 360.0, 1.0, 0.1, 1.0);
        assert_eq!(grey, [0.5, 0.5, 0.5, 1.0]);
        // A yellow-green near the key loses some green to grey (spill) but stays.
        let near = chroma_key([0.6, 0.8, 0.1, 1.0], 120.0 / 360.0, 0.1, 0.05, 1.0);
        assert!(near[3] > 0.99 && near[1] < 0.8);
        assert_eq!(chroma_key([0.0; 4], 0.3, 0.2, 0.1, 0.5), [0.0; 4]);
    }

    #[test]
    fn moving_effects() {
        // Mirror mode 0 shows the left half again on the right.
        let img = gradient(10, 4);
        let mut out = img.clone();
        apply(&effect("mirror", json!({"mode": 0})), &mut out, &ctx());
        assert_eq!(out.at(9, 1), img.at(0, 1));
        assert_eq!(out.at(2, 1), img.at(2, 1));
        // Mode 2 ("bottom" in Core Image's terms, y up): the top half shown again, flipped, at the bottom.
        let mut out = img.clone();
        apply(&effect("mirror", json!({"mode": 2})), &mut out, &ctx());
        assert_eq!(out.at(3, 3), img.at(3, 0));
        // RGB split moves red one way and blue the other.
        let mut dot = Image::new(21, 5);
        dot.px[2 * 21 + 10] = [1.0; 4];
        apply(&effect("rgbSplit", json!({"amount": 4, "angle": 0})), &mut dot, &ctx());
        assert_eq!((dot.at(6, 2)[0], dot.at(14, 2)[2], dot.at(10, 2)[1]), (1.0, 1.0, 1.0));
        // Pixelate: blocks from the bottom-left corner, each the colour at its middle.
        let img = gradient(8, 8);
        let mut out = img.clone();
        apply(&effect("pixelate", json!({"size": 4})), &mut out, &ctx());
        assert_eq!(out.at(0, 4), out.at(3, 7));
        assert_ne!(out.at(0, 3), out.at(0, 4));
        // Lens distortion with zoom 2 and no bending shows the middle half.
        let img = gradient(8, 8);
        let mut out = img.clone();
        apply(&effect("lensDistortion", json!({"amount": 0, "zoom": 2})), &mut out, &ctx());
        let expected = img.sample(2.25, 2.25);
        assert!(out.at(0, 0).iter().zip(expected).all(|(a, b)| (a - b).abs() < 1e-5));
        // Camera shake keeps the picture covering the frame.
        let mut out = Image::filled(30, 20, [1.0; 4]);
        apply(&effect("cameraShake", json!({"amount": 24, "rotation": 2})), &mut out, &ctx());
        assert!(out.px.iter().all(|p| (p[3] - 1.0).abs() < 1e-5));
        // Glitch, VHS, kaleidoscope, radial blur, outline: keep a full picture full and stay in range.
        for (kind, values) in [("glitch", json!({"intensity": 1})), ("vhs", json!({})), ("kaleidoscope", json!({"segments": 6})),
                               ("radialBlur", json!({"amount": 20})), ("zoomPunch", json!({"amount": 0.5, "rate": 0})),
                               ("flash", json!({"amount": 1, "rate": 0})), ("outlineGlow", json!({}))] {
            let mut out = gradient(24, 16);
            apply(&effect(kind, values), &mut out, &ctx());
            assert!(out.px.iter().all(|p| (p[3] - 1.0).abs() < 1e-4 && p[0] >= -1e-4 && p[0] <= 1.0 + 1e-4), "{kind}");
        }
    }

    #[test]
    fn outline_goes_round_a_cut_out() {
        let mut img = Image::new(20, 20);
        for y in 8..12 { for x in 8..12 { img.px[y * 20 + x] = [1.0; 4]; } }
        let out = outline(&img, 2.0, 0.0, 1.0, [0.0, 1.0, 0.0]);
        // The picture stays on top; a green line around it; nothing further out.
        assert_eq!(out.at(9, 9), [1.0; 4]);
        assert_eq!(out.at(7, 9), [0.0, 1.0, 0.0, 1.0]);
        assert_eq!(out.at(3, 3), [0.0; 4]);
        // Colours from hue, saturation and brightness.
        assert_eq!(hsb(120.0, 1.0, 1.0), [0.0, 1.0, 0.0]);
        assert_eq!(hsb(-120.0, 1.0, 1.0), [0.0, 0.0, 1.0]);
    }

    #[test]
    fn vhs_random_numbers() {
        // PCG's output step on 0 is 0's hash chained: fixed values, so the card's shader can be checked against
        // them, and spread evenly over 0…1.
        let a = hash3(0, 0, 0);
        assert_eq!(a, hash3(0, 0, 0));
        assert_ne!(a, hash3(1, 0, 0));
        let n = 20_000;
        let mean: f32 = (0..n).map(|i| hash3(i, 7, 3)).sum::<f32>() / n as f32;
        assert!((mean - 0.5).abs() < 0.01, "{mean}");
        assert!((0..n).all(|i| (0.0..1.0).contains(&hash3(i, i * 3, 11))));
        assert_eq!(vhs_seed(Time::seconds(1.0)), 30);
    }

    /// EffectMotion's numbers, worked out by hand from GamingEffects.swift.
    #[test]
    fn motion_is_the_same_as_the_ipad() {
        assert_eq!(motion::pulse(Time::seconds(3.0), 0.0, 8.0), 1.0);
        assert!((motion::pulse(Time::seconds(0.75), 2.0, 8.0) - (-8.0f64 * 0.25).exp()).abs() < 1e-9);
        assert!((motion::pulse(Time::seconds(-0.25), 2.0, 4.0) - (-1.0f64).exp()).abs() < 1e-9);
        // Noise is 0 at whole numbers and within −1…1 between.
        assert_eq!(motion::noise(3.0, 7), 0.0);
        for i in 0..200 { let n = motion::noise(i as f64 * 0.37, 2); assert!((-1.0..=1.0).contains(&n)); }
        assert_eq!(motion::hash(0), 0);
        let h1 = {
            let mut x: u64 = 1;
            x ^= x >> 33; x = x.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
            x ^= x >> 33; x = x.wrapping_mul(0xC4CE_B9FE_1A85_EC53);
            x ^ (x >> 33)
        };
        assert_eq!(motion::hash(1), h1);
        // hash(0) is 0, so slope 0 is the bottom of its range.
        assert_eq!(motion::slope(0, 0), -1.0);
        // The glitch step changes `rate` times a second.
        assert_eq!(motion::glitch_step(Time::seconds(1.01), 12.0, 1.0), motion::glitch_step(Time::seconds(1.05), 12.0, 1.0));
        assert_ne!(motion::glitch_step(Time::seconds(1.01), 12.0, 1.0), motion::glitch_step(Time::seconds(1.1), 12.0, 1.0));
        let (x, y, d) = motion::shake(Time::ZERO, 24.0, 12.0, 1.5, 1.0);
        assert_eq!((x, y, d), (0.0, 0.0, 0.0));
        let (x, _, _) = motion::shake(Time::seconds(0.04), 24.0, 12.0, 1.5, 1.0);
        assert!(x.abs() <= 24.0 && x != 0.0);
    }
}
