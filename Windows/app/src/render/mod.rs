//! The picture renderer shared by the export (and the preview): a clip's look drawn on its picture as the iPad
//! draws it (Compositor.swift and the renderers it calls), on the processor's cores.
//!
//! Order, per clip, as in `Compositor.draw`:
//! 1. its effects, in order (`effects`), in linear light;
//! 2. the basic colour correction, in linear light, then the grade (colour match, look or LUT, curves, wheels, HSL
//!    secondary) on display values (`color`, `lut`);
//! 3. blurring and pixelating masks, then cutting masks (`masks`);
//! 4. placed in the frame by its (keyframed) settings, blurred along its own movement when it has a motion blur
//!    (`place`); a title's own in/out animation is drawn on its picture before step 1 (`title_motion`);
//! 5. a transition's movement (`transitions`), dip or wipe; its strength (opacity, fades, dissolve);
//! 6. mixed over what is under it by its blend mode (`blend`).
//!
//! Steps 1–3 are `process`, which the preview can call on a decoded frame (`process_rgba`). The export does all six
//! (export/driver.rs).
//!
//! Pictures here are linear-light, premultiplied floats (`Image`). Core Image's linear working space is assumed to
//! be Rec. 709's curve undone (the iPad's pictures are Rec. 709 video), which is also the curve used to write the
//! export: pictures go in and out unchanged when a clip has no look.
//!
//! Not drawn yet: stabilisation (it needs the analysis the iPad saves), a motion blur's movement inside the
//! picture (optical flow; only the clip's own movement is blurred) and titles' word-by-word animation. Remove
//! background draws where its saved cutout has a matte (analysis/subject_masks.rs, Windows/cutout); elsewhere the
//! picture is left as it is.

// Elsewhere than on Windows the export isn't built into the app, so most of this is only reached by the tests.
#![cfg_attr(not(windows), allow(dead_code))]

pub mod blend;
pub mod blur;
pub mod color;
pub mod effects;
pub mod flow;
pub mod hdr;
pub mod gpu;
pub mod image;
pub mod radiant_glow;
pub mod keyframes;
pub mod look;
pub mod lut;
pub mod masks;
pub mod place;
pub mod shapes;
pub mod caption_look;
pub mod title_motion;
pub mod transitions;

pub use image::Image;
pub use look::ClipLook;
pub use lut::LutLibrary;

use color::{to_display_fast, to_linear_fast, Basic, GradeOps};
use editor_core::{Clip, FitMode, Time};

/// The picture's pixels per pixel of a 1080-high frame where its fit mode puts it (`Compositor.pixelScale`): sizes
/// in effects and masks are given at 1080 and grow with the picture as if they were part of it. `src` and `frame`
/// are width and height; `original` as in `export::plan::placement`.
pub fn pixel_scale(src: (f64, f64), frame: (f64, f64), fit: FitMode, original: f64) -> f32 {
    if src.0 <= 0.0 || src.1 <= 0.0 || frame.1 <= 0.0 { return 1.0; }
    let up = crate::export::plan::base_scale(src, frame, fit, original).1;
    if up > 0.0 { (frame.1 / 1080.0 / up) as f32 } else { 1.0 }
}

/// Whether a look leaves a picture as it is (steps 1–3).
#[allow(dead_code)] // for the preview, which isn't hooked up yet
pub fn changes_nothing(look: &ClipLook) -> bool {
    !look.effects.iter().any(|e| e.enabled) && look.color.is_identity() && look.masks.is_empty() && look.hdr.is_none()
}

/// Steps 1–3 on a clip's own picture: effects, colour and grade, redaction, masks. `source_time`: where in the
/// clip's media the frame is (`clip.source_time(t)`), which effects' and masks' keyframes are read at.
pub fn process(img: &mut Image, look: &ClipLook, source_time: Time, pixel_scale: f32, luts: &LutLibrary) {
    if img.is_empty() { return; }
    if let Some(h) = &look.hdr { h.apply(img); }
    let ctx = effects::EffectContext { pixel_scale, source_time, subject: look.subject.as_ref().map(|s| &*s.0 as &dyn effects::SubjectMatte) };
    effects::apply_all(&look.effects, img, &ctx);
    // An HDR clip drawn for HDR keeps its light above white through the grade (hdr_math::grade_keeping_highlights).
    let keep_highlights = look.hdr.is_some_and(|h| h.mapping.is_none());
    // Animated colour numbers are taken at this frame (color_keyframes.rs).
    let color = look.color.at(source_time);
    adjust_keeping(img, &color, source_time, luts, keep_highlights);
    grade_on_picture(img, &color.grade, keep_highlights);
    if look.masks.iter().any(|m| m.mode != look::MaskMode::Cut) {
        masks::redact(img, &look.masks, pixel_scale, source_time);
    }
    masks::cut(img, &look.masks, pixel_scale, source_time);
}

/// A clip's colour (`Compositor.adjust`): the basic correction in linear light, then the grade on display values.
pub fn adjust(img: &mut Image, c: &look::ColorAdjustment, source_time: Time, luts: &LutLibrary) {
    adjust_keeping(img, c, source_time, luts, false)
}

/// `adjust`; with `keep_highlights` (an HDR picture drawn for HDR), the grade, made for 0…1, works on the light up
/// to white and what is above it is added back unchanged, as the iPad's `grade_keeping_highlights`.
pub fn adjust_keeping(img: &mut Image, c: &look::ColorAdjustment, source_time: Time, luts: &LutLibrary, keep_highlights: bool) {
    if c.is_identity() { return; }
    let basic = Basic::new(c);
    let grade = GradeOps::new(c, source_time, luts);
    let sharpen = c.grade.creative.sharpen as f32;
    let sharpen = if sharpen.is_finite() { sharpen.clamp(-1.0, 1.0) } else { 0.0 };
    let blurred_key = grade.as_ref().is_some_and(|g| g.secondaries().iter().any(|s| s.settings().blur_px(img.height) >= 0.3));
    if sharpen != 0.0 || blurred_key {
        // Sharpen works on the picture between the creative section and the curves, on display values, as the
        // iPad's ColorGradeRenderer does: the grade in two halves around it. A secondary whose key is blurred
        // needs the key of the whole picture, as the secondaries before it left it, before it is mixed: the
        // secondaries then go one at a time over the whole picture.
        let above: Option<Vec<[f32; 3]>> = keep_highlights.then(|| img.px.iter().map(|p| {
            if p[3] <= 0.0 { return [0.0; 3]; }
            let mut rgb = [p[0] / p[3], p[1] / p[3], p[2] / p[3]];
            if let Some(b) = &basic { rgb = b.apply(rgb); }
            rgb.map(|v| (v - 1.0).max(0.0))
        }).collect());
        img.map_colour(|mut rgb| {
            if let Some(b) = &basic { rgb = b.apply(rgb); }
            if keep_highlights { rgb = rgb.map(|v| v.min(1.0)); }
            let shown = rgb.map(to_display_fast);
            grade.as_ref().map_or(shown, |g| g.before_sharpen(shown))
        });
        if sharpen != 0.0 { grade_detail(img, sharpen); }
        let w = img.width;
        if blurred_key {
            let g = grade.as_ref().expect("a blurred key comes with a grade");
            img.map_colour(|shown| g.curves_and_wheels(shown));
            for s in g.secondaries() {
                let blur = s.settings().blur_px(img.height);
                if blur < 0.3 {
                    img.map_colour(|shown| s.apply_with(shown, s.mask(shown)));
                    continue;
                }
                let keyed = Image::generate(img.width, img.height, |x, y| {
                    let p = img.px[y * w + x];
                    let m = if p[3] > 0.0 { s.mask([p[0] / p[3], p[1] / p[3], p[2] / p[3]]) } else { 0.0 };
                    [m, m, m, m]
                });
                let key = blur::gaussian(&keyed, blur);
                img.map(|x, y, p| {
                    let a = p[3];
                    if a <= 0.0 { return p; }
                    let c = s.apply_with([p[0] / a, p[1] / a, p[2] / a], key.px[y * w + x][0].clamp(0.0, 1.0));
                    [c[0] * a, c[1] * a, c[2] * a, a]
                });
            }
        }
        img.map(|x, y, p| {
            let a = p[3];
            if a <= 0.0 { return p; }
            let shown = [p[0] / a, p[1] / a, p[2] / a];
            let shown = if blurred_key { shown } else { grade.as_ref().map_or(shown, |g| g.after_sharpen(shown)) };
            let up = above.as_ref().map_or([0.0; 3], |v| v[y * w + x]);
            let rgb: [f32; 3] = std::array::from_fn(|i| to_linear_fast(shown[i]) + up[i]);
            [rgb[0] * a, rgb[1] * a, rgb[2] * a, a]
        });
        return;
    }
    if basic.is_none() && grade.is_none() { return; }
    img.map_colour(|mut rgb| {
        if let Some(b) = &basic { rgb = b.apply(rgb); }
        if let Some(g) = &grade {
            let above = if keep_highlights { rgb.map(|v| (v - 1.0).max(0.0)) } else { [0.0; 3] };
            let base = if keep_highlights { rgb.map(|v| v.min(1.0)) } else { rgb };
            let shown = g.apply(base.map(to_display_fast));
            rgb = shown.map(to_linear_fast);
            for k in 0..3 { rgb[k] += above[k]; }
        }
        rgb
    });
}

/// The creative section's sharpen (the iPad's `gradeDetail`) on premultiplied display values: each pixel plus
/// `amount` of how it differs from the mean of itself (four times) and its four neighbours, that mean taken at the
/// pixel's own coverage so a cut-out's edge gets no dark halo. Edges repeat; below 0 it softens.
pub fn grade_detail(img: &mut Image, amount: f32) {
    let (w, h) = (img.width, img.height);
    if w == 0 || h == 0 { return; }
    let src = img.clone();
    img.map(|x, y, s| {
        if s[3] <= 0.0 { return s; }
        let at = |x: usize, y: usize| src.px[y * w + x];
        let (l, r, u, d) = (at(x.saturating_sub(1), y), at((x + 1).min(w - 1), y), at(x, y.saturating_sub(1)), at(x, (y + 1).min(h - 1)));
        let sum: [f32; 4] = std::array::from_fn(|k| 4.0 * s[k] + l[k] + r[k] + u[k] + d[k]);
        let k = s[3] / sum[3];
        [s[0] + amount * (s[0] - sum[0] * k), s[1] + amount * (s[1] - sum[1] * k), s[2] + amount * (s[2] - sum[2] * k), s[3]]
    });
}

/// The grade's last step, which works on the picture rather than one colour: the vignette, on display values, over
/// the clip's picture (the iPad's `gradeVignette`). Sharpen is drawn inside the grade (`adjust_keeping`).
pub fn grade_on_picture(img: &mut Image, g: &look::Grade, keep_highlights: bool) {
    let v = g.vignette;
    if v.is_identity() || img.is_empty() { return; }
    let (w, h) = (img.width as f64, img.height as f64);
    img.map(|x, y, p| {
        let a = p[3];
        if a <= 0.0 { return p; }
        let k = (v.strength((x as f64 + 0.5) / w - 0.5, (y as f64 + 0.5) / h - 0.5, w / h) * v.amount) as f32;
        if k == 0.0 { return p; }
        let rgb = [p[0] / a, p[1] / a, p[2] / a];
        let above = if keep_highlights { rgb.map(|c| (c - 1.0).max(0.0)) } else { [0.0; 3] };
        let base = if keep_highlights { rgb.map(|c| c.min(1.0)) } else { rgb };
        let shown = base.map(to_display_fast);
        let out = if k < 0.0 { shown.map(|c| c * (1.0 + k)) } else { shown.map(|c| c + (1.0 - c) * k) };
        let lin: [f32; 3] = std::array::from_fn(|i| to_linear_fast(out[i]) + above[i]);
        [lin[0] * a, lin[1] * a, lin[2] * a, a]
    });
}

/// For the preview: a decoded frame (straight 8-bit RGBA in Rec. 709's curve, `width` × `height`) with the clip's
/// effects, colour and masks drawn on it in place, as the export draws them. `time` is the timeline time; `frame`
/// the size of the frame it is shown in (for sizes given at 1080); `original` as in `export::plan::placement`.
/// Returns false, leaving the pixels alone, when the clip has nothing to draw. Placing, opacity, transitions and
/// blend modes are the caller's (`keyframes::transform_at`, `keyframes::opacity_at`, `look.blend`).
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)] // the preview's hook; the preview isn't hooked up yet
pub fn process_rgba(rgba: &mut [u8], width: u32, height: u32, clip: &Clip, time: Time, frame: (u32, u32), original: f64,
                    luts: &LutLibrary) -> bool {
    process_rgba_hdr(rgba, width, height, clip, None, None, time, frame, original, luts)
}

/// `process_rgba` for a clip of an HDR file, read as `hdr` says (render/hdr.rs), and with its Remove background's
/// saved cutout (`subject`, analysis/subject_masks.rs).
#[allow(clippy::too_many_arguments)]
pub fn process_rgba_hdr(rgba: &mut [u8], width: u32, height: u32, clip: &Clip, hdr: Option<hdr::HdrSource>,
                        subject: Option<look::SubjectRef>, time: Time,
                        frame: (u32, u32), original: f64, luts: &LutLibrary) -> bool {
    let look = ClipLook { hdr, subject, ..ClipLook::read(clip) };
    if changes_nothing(&look) || width == 0 || height == 0 || rgba.len() < (width * height * 4) as usize { return false; }
    let (w, h) = (width as usize, height as usize);
    let mut img = Image::from_rgba(w, h, rgba);
    let scale = pixel_scale((w as f64, h as f64), (frame.0 as f64, frame.1 as f64), clip.transform.fit, original);
    process(&mut img, &look, clip.source_time(time), scale, luts);
    img.write_rgba(rgba);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The grade's vignette over the clip's picture, as the core's `GradeVignette::apply` on display values; switched
    /// off, it is not drawn; sharpen below 0 softens.
    #[test]
    fn the_grade_vignette_and_sharpen_on_the_picture() {
        use editor_core::color::{GradeSection, GradeVignette};
        let v = GradeVignette { amount: -0.7, midpoint: 0.3, roundness: 0.5, feather: 0.6 };
        let mut g = look::Grade { vignette: v, ..Default::default() };
        let grey = color::to_linear(0.6);
        let mut img = Image::generate(64, 36, |_, _| [grey, grey, grey, 1.0]);
        grade_on_picture(&mut img, &g, false);
        for (x, y) in [(0, 0), (32, 18), (60, 5), (10, 30)] {
            let want = v.apply([0.6; 3], (x as f64 + 0.5) / 64.0 - 0.5, (y as f64 + 0.5) / 36.0 - 0.5, 64.0 / 36.0)[0];
            let got = color::to_display(img.at(x, y)[0]);
            assert!((got as f64 - want).abs() < 2e-3, "({x}, {y}): {got} against {want}");
        }
        assert!(color::to_display(img.at(0, 0)[0]) < 0.3 && (color::to_display(img.at(32, 18)[0]) - 0.6).abs() < 1e-3);
        // Switched off in the saved grade: what is read has no vignette.
        let saved = editor_core::color::ColorAdjustment {
            grade: editor_core::color::ColorGrade { vignette: v, off: vec![GradeSection::Vignette], ..Default::default() },
            ..Default::default()
        };
        let read = look::ColorAdjustment::read(&serde_json::to_value(&saved).unwrap());
        assert!(read.grade.vignette.is_identity() && read.is_identity());
        // Sharpen below 0 softens an edge; above 0 it overshoots.
        g.vignette = GradeVignette::default();
        let luts = LutLibrary::new(None);
        let edge = |s: f64| {
            let mut img = Image::generate(16, 4, |x, _| if x < 8 { [0.2, 0.2, 0.2, 1.0] } else { [0.8, 0.8, 0.8, 1.0] });
            let mut c = look::ColorAdjustment::default();
            c.grade.creative.sharpen = s;
            adjust(&mut img, &c, Time::ZERO, &luts);
            (img.at(7, 1)[0], img.at(2, 1)[0])
        };
        // Away from the edge nothing changes; at it, sharpened darker, softened lighter.
        assert!(edge(-1.0).0 > 0.2 + 0.01 && edge(1.0).0 < 0.2 - 0.01 && edge(0.0).0 == 0.2);
        assert!((edge(1.0).1 - 0.2).abs() < 1e-5);
        // The iPad's gradeDetail on display values: s + amount·(s − mean), the mean of 4·s and the four neighbours.
        let (dark, light) = (color::to_display(0.2), color::to_display(0.8));
        let want = dark + 0.5 * (dark - (4.0 * dark + 2.0 * dark + dark + light) / 8.0);
        let mut c = look::ColorAdjustment::default();
        c.grade.creative.sharpen = 0.5;
        let mut img = Image::generate(16, 4, |x, _| if x < 8 { [0.2, 0.2, 0.2, 1.0] } else { [0.8, 0.8, 0.8, 1.0] });
        adjust(&mut img, &c, Time::ZERO, &luts);
        assert!((color::to_display(img.at(7, 1)[0]) - want).abs() < 1e-3);
    }
    use serde_json::json;

    fn grey_ramp() -> Vec<u8> { (0..64u32).flat_map(|i| [(i * 4) as u8, (255 - i * 4) as u8, 128, 255]).collect() }

    #[test]
    fn a_clip_without_a_look_is_left_alone() {
        let clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        let mut px = grey_ramp();
        let before = px.clone();
        assert!(!process_rgba(&mut px, 8, 8, &clip, Time::ZERO, (1920, 1080), 0.0, &LutLibrary::new(None)));
        assert_eq!(px, before);
        // Going through the renderer with an identity look changes no 8-bit value either.
        let mut img = Image::from_rgba(8, 8, &px);
        process(&mut img, &ClipLook::read(&clip), Time::ZERO, 1.0, &LutLibrary::new(None));
        let mut back = vec![0; px.len()];
        img.write_rgba(&mut back);
        assert_eq!(back, before);
    }

    #[test]
    fn the_preview_hook_draws_the_look() {
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.effects.push(json!({"kind": "invert", "parameters": {"amount": {"value": 1, "keyframes": []}}}));
        let mut px = vec![255, 0, 0, 255, 0, 0, 0, 255];
        assert!(process_rgba(&mut px, 2, 1, &clip, Time::ZERO, (1920, 1080), 0.0, &LutLibrary::new(None)));
        assert_eq!(px, vec![0, 255, 255, 255, 255, 255, 255, 255]);
        // Exposure +1 doubles linear light: a mid grey of 0.2 linear becomes 0.4.
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.color = json!({"exposure": 1});
        let v = (color::to_display(0.2) * 255.0).round() as u8;
        let mut px = vec![v, v, v, 255];
        process_rgba(&mut px, 1, 1, &clip, Time::ZERO, (1920, 1080), 0.0, &LutLibrary::new(None));
        let expected = color::to_display(2.0 * color::to_linear(v as f32 / 255.0)) * 255.0;
        assert!((px[0] as f32 - expected).abs() <= 1.0, "{} vs {expected}", px[0]);
        // A built-in look at full strength is the look's own colour.
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.color = json!({"lut": {"id": "builtin.blackAndWhite", "name": "B&W", "intensity": 1}});
        let mut px = vec![200, 40, 40, 255];
        process_rgba(&mut px, 1, 1, &clip, Time::ZERO, (1920, 1080), 0.0, &LutLibrary::new(None));
        assert!(px[0] == px[1] && px[1] == px[2], "{px:?}");
    }

    #[test]
    fn sizes_follow_the_frame() {
        // A 1080p picture fitted into a 4K frame: effects twice as big; into a 720p frame, two thirds.
        assert_eq!(pixel_scale((1920.0, 1080.0), (3840.0, 2160.0), FitMode::Fit, 0.0), 1.0);
        assert!((pixel_scale((3840.0, 2160.0), (1920.0, 1080.0), FitMode::Fit, 0.0) - 2.0).abs() < 1e-6);
        assert!((pixel_scale((1280.0, 720.0), (1280.0, 720.0), FitMode::Fit, 0.0) - 720.0 / 1080.0).abs() < 1e-6);
        assert_eq!(pixel_scale((0.0, 10.0), (100.0, 100.0), FitMode::Fit, 0.0), 1.0);
    }

    #[test]
    fn hdr_highlights_pass_through_the_grade() {
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.color = json!({"lut": {"id": "builtin.blackAndWhite", "name": "B&W", "intensity": 1}});
        let look = ClipLook::read(&clip);
        let luts = LutLibrary::new(None);
        let mut kept = Image { width: 1, height: 1, px: vec![[3.0, 0.5, 0.2, 1.0]] };
        adjust_keeping(&mut kept, &look.color, Time::ZERO, &luts, true);
        let mut plain = Image { width: 1, height: 1, px: vec![[1.0, 0.5, 0.2, 1.0]] };
        adjust_keeping(&mut plain, &look.color, Time::ZERO, &luts, false);
        // The part up to white is graded as an SDR picture is; the 2 above it stays, on red only.
        for k in 0..3 { assert!((kept.px[0][k] - plain.px[0][k] - if k == 0 { 2.0 } else { 0.0 }).abs() < 1e-4, "{:?} {:?}", kept.px, plain.px); }
    }

    #[test]
    fn the_order_is_effects_then_colour_then_masks() {
        // A mask cut after a colour change: what is cut stays clear whatever the colour does.
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.color = json!({"exposure": 2});
        clip.masks.push(json!({"shape": "rectangle", "inverted": true, "width": {"value": 4, "keyframes": []},
                               "height": {"value": 4, "keyframes": []}, "feather": {"value": 0, "keyframes": []}}));
        let look = ClipLook::read(&clip);
        let mut img = Image::filled(4, 4, [0.1, 0.1, 0.1, 1.0]);
        process(&mut img, &look, Time::ZERO, 1.0, &LutLibrary::new(None));
        assert!(img.px.iter().all(|p| p[3] < 1e-6));
        // Effects before colour: an invert then exposure differs from exposure then invert.
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        clip.color = json!({"exposure": 1});
        clip.effects.push(json!({"kind": "invert"}));
        let mut img = Image::filled(1, 1, [0.25, 0.25, 0.25, 1.0]);
        process(&mut img, &ClipLook::read(&clip), Time::ZERO, 1.0, &LutLibrary::new(None));
        assert!((img.at(0, 0)[0] - 1.5).abs() < 1e-5);
    }
}
