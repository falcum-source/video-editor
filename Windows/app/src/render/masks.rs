//! A clip's masks on its own picture (MaskRenderer.swift, `maskStep` in EffectKernels.metal, and
//! `AnalysisRenderer.redact`): the shapes it shows, the holes inverted ones cut, and the parts blurred or pixelated
//! to hide them. Masks are cut before the picture is placed, so they move with the clip.

use super::blur;
use super::effects::pixelate;
use super::image::Image;
use super::look::{Mask, MaskAt, MaskMode, MaskShape};
use editor_core::Time;

/// How much of one mask's shape covers the point (x, y) of a `width` × `height` picture (y down, pixel centres at
/// half steps), 0…1, its opacity included. `soft`: the feather's width in pixels (at least 1).
pub fn coverage(m: &MaskAt, width: f32, height: f32, soft: f32, x: f32, y: f32) -> f32 {
    // The kernel works with y up; the core's centre is from the picture's middle with y down.
    let (cx, cy) = (width / 2.0 + m.center_x as f32 * width, height / 2.0 + m.center_y as f32 * height);
    let (dx, dy) = (x - cx, -(y - cy));
    let (hx, hy) = (m.width as f32 * width / 2.0, m.height as f32 * height / 2.0);
    let (sin, cos) = (m.rotation as f32).to_radians().sin_cos();
    // Into the shape's own axes (undoing a clockwise turn with y up).
    let (px, py) = (dx * cos - dy * sin, dx * sin + dy * cos);
    let distance = if hx <= 0.0 || hy <= 0.0 {
        1.0e6
    } else if m.shape == MaskShape::Ellipse {
        // A close estimate of the distance to an ellipse's edge.
        let k0 = (px / hx).hypot(py / hy);
        let k1 = (px / (hx * hx)).hypot(py / (hy * hy));
        if k1 > 0.0 { k0 * (k0 - 1.0) / k1 } else { -hx.min(hy) }
    } else {
        let r = m.roundness as f32 * hx.min(hy);
        let (qx, qy) = (px.abs() - (hx - r), py.abs() - (hy - r));
        qx.max(0.0).hypot(qy.max(0.0)) + qx.max(qy).min(0.0) - r
    };
    let t = ((distance + soft * 0.5) / soft).clamp(0.0, 1.0);
    (1.0 - t * t * (3.0 - 2.0 * t)) * m.opacity as f32
}

/// What a set of masks shows at every pixel, 0…1 (rows down): the shown shapes united, then the inverted ones
/// cutting their holes. With only inverted masks, everything but their holes shows.
pub fn shown(masks: &[&Mask], width: usize, height: usize, pixel_scale: f32, t: Time) -> Vec<f32> {
    let mut ordered: Vec<(MaskAt, f32)> = vec![];
    for m in masks.iter().filter(|m| !m.inverted).chain(masks.iter().filter(|m| m.inverted)) {
        let at = m.at(t);
        ordered.push((at, (at.feather as f32 * pixel_scale).max(1.0)));
    }
    let start = if masks.iter().any(|m| !m.inverted) { 0.0 } else { 1.0 };
    let (w, h) = (width as f32, height as f32);
    let mut out = vec![start; width * height];
    use rayon::prelude::*;
    out.par_chunks_mut(width.max(1)).enumerate().for_each(|(y, row)| {
        for (x, a) in row.iter_mut().enumerate() {
            for (m, soft) in &ordered {
                let cover = coverage(m, w, h, *soft, x as f32 + 0.5, y as f32 + 0.5);
                *a = if m.inverted { *a * (1.0 - cover) } else { a.max(cover) };
            }
        }
    });
    out
}

/// The picture cut down to what its cutting masks show (`MaskRenderer.apply`).
pub fn cut(img: &mut Image, masks: &[Mask], pixel_scale: f32, t: Time) {
    let cutting: Vec<&Mask> = masks.iter().filter(|m| m.mode == MaskMode::Cut).collect();
    if cutting.is_empty() || img.is_empty() { return; }
    let a = shown(&cutting, img.width, img.height, pixel_scale, t);
    let w = img.width;
    img.map(|x, y, p| { let k = a[y * w + x]; p.map(|v| v * k) });
}

/// The parts the blurring and pixelating masks cover hidden, each mask in turn (`AnalysisRenderer.redact`).
pub fn redact(img: &mut Image, masks: &[Mask], pixel_scale: f32, t: Time) {
    for mask in masks.iter().filter(|m| m.mode != MaskMode::Cut) {
        if img.is_empty() { return; }
        let cover = shown(&[mask], img.width, img.height, pixel_scale, t);
        let amount = (mask.amount as f32 * pixel_scale).max(1.0);
        let hidden = match mask.mode {
            MaskMode::Blur => blur::gaussian(img, amount),
            // Blocks centred on the picture's middle.
            MaskMode::Pixelate => pixelate(img, amount.max(1.0), (img.width as f32 / 2.0, img.height as f32 / 2.0)),
            MaskMode::Cut => continue,
        };
        let w = img.width;
        img.map(|x, y, p| {
            let k = cover[y * w + x];
            let h = hidden.at(x, y);
            std::array::from_fn(|c| h[c] * k + p[c] * (1.0 - k))
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// A mask from its saved form, a rectangle unless it says otherwise.
    fn mask(mut v: serde_json::Value) -> Mask {
        if v.get("shape").is_none() { v["shape"] = json!("rectangle"); }
        Mask::read(&v).unwrap()
    }

    #[test]
    fn shapes_cover_their_inside() {
        // A rectangle half the picture, in the middle, with the narrowest feather.
        let m = mask(json!({"shape": "rectangle", "feather": {"value": 0, "keyframes": []}})).at(Time::ZERO);
        let c = |x, y| coverage(&m, 100.0, 100.0, 1.0, x, y);
        assert_eq!(c(50.0, 50.0), 1.0);
        assert_eq!(c(10.0, 50.0), 0.0);
        // Half on its edge.
        assert!((c(25.0, 50.0) - 0.5).abs() < 1e-5);
        // Moved right and down (the core's y points down).
        let m = mask(json!({"shape": "ellipse", "centerX": {"value": 0.25, "keyframes": []},
                            "centerY": {"value": 0.25, "keyframes": []}, "width": {"value": 0.2, "keyframes": []},
                            "height": {"value": 0.2, "keyframes": []}})).at(Time::ZERO);
        let c = |x, y| coverage(&m, 100.0, 100.0, 1.0, x, y);
        assert_eq!(c(75.0, 75.0), 1.0);
        assert_eq!(c(75.0, 25.0), 0.0);
        assert!((c(85.0, 75.0) - 0.5).abs() < 1e-4);
        // A thin rectangle turned a quarter is tall instead of wide.
        let m = mask(json!({"width": {"value": 0.8, "keyframes": []}, "height": {"value": 0.1, "keyframes": []},
                            "rotation": {"value": 90, "keyframes": []}})).at(Time::ZERO);
        let c = |x, y| coverage(&m, 100.0, 100.0, 1.0, x, y);
        assert_eq!((c(50.0, 15.0), c(15.0, 50.0)), (1.0, 0.0));
        // Opacity and an empty shape.
        let m = mask(json!({"opacity": {"value": 0.5, "keyframes": []}, "width": {"value": 0, "keyframes": []}})).at(Time::ZERO);
        assert_eq!(coverage(&m, 10.0, 10.0, 1.0, 5.0, 5.0), 0.0);
    }

    #[test]
    fn masks_unite_and_inverted_ones_cut_holes() {
        let left = mask(json!({"centerX": {"value": -0.25, "keyframes": []}, "width": {"value": 0.4, "keyframes": []},
                               "height": {"value": 1, "keyframes": []}, "feather": {"value": 0, "keyframes": []}}));
        let right = mask(json!({"centerX": {"value": 0.25, "keyframes": []}, "width": {"value": 0.4, "keyframes": []},
                                "height": {"value": 1, "keyframes": []}, "feather": {"value": 0, "keyframes": []}}));
        let hole = mask(json!({"inverted": true, "centerX": {"value": 0.25, "keyframes": []},
                               "width": {"value": 0.1, "keyframes": []}, "height": {"value": 0.1, "keyframes": []},
                               "feather": {"value": 0, "keyframes": []}}));
        let a = shown(&[&hole, &left, &right], 100, 100, 1.0, Time::ZERO);
        assert_eq!((a[50 * 100 + 25], a[50 * 100 + 50], a[10 * 100 + 70], a[50 * 100 + 75]), (1.0, 0.0, 1.0, 0.0));
        // Only inverted: all but the hole.
        let a = shown(&[&hole], 100, 100, 1.0, Time::ZERO);
        assert_eq!((a[0], a[50 * 100 + 75]), (1.0, 0.0));

        let mut img = Image::filled(100, 100, [1.0; 4]);
        cut(&mut img, &[left], 1.0, Time::ZERO);
        assert_eq!((img.at(25, 50), img.at(75, 50)), ([1.0; 4], [0.0; 4]));
        // No cutting masks: nothing changes.
        let mut img = Image::filled(4, 4, [1.0; 4]);
        cut(&mut img, &[], 1.0, Time::ZERO);
        assert_eq!(img.at(0, 0), [1.0; 4]);
    }

    #[test]
    fn redaction_hides_only_what_it_covers() {
        let mut img = Image::new(40, 40);
        for (i, p) in img.px.iter_mut().enumerate() { let v = ((i % 40 + i / 40) % 2) as f32; *p = [v, v, v, 1.0]; }
        let blur = mask(json!({"mode": "blur", "amount": 8, "centerX": {"value": -0.25, "keyframes": []},
                               "width": {"value": 0.4, "keyframes": []}, "height": {"value": 1, "keyframes": []},
                               "feather": {"value": 0, "keyframes": []}}));
        let before = img.clone();
        redact(&mut img, &[blur], 1.0, Time::ZERO);
        // The left part is smoothed to grey, the right part kept.
        assert!((img.at(10, 20)[0] - 0.5).abs() < 0.05);
        assert_eq!(img.at(30, 20), before.at(30, 20));
    }
}
