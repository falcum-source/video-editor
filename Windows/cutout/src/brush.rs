//! Brush corrections: strokes painted on a frame to keep (add to the subject) or remove (take away from it), as
//! saved in a cutout (`asset::CorrectionStroke`), laid onto that frame's matte. The corrected matte is then the
//! prompt the subject is followed from (`backend::Prompt::corrected`).

use crate::asset::{CorrectionStroke, StrokeMode};
use crate::matte::Matte;

/// How far a point is from the stroke's path (a line through its points), in pixels.
fn distance(points: &[(f64, f64)], x: f64, y: f64) -> f64 {
    match points {
        [] => f64::INFINITY,
        [p] => ((x - p.0).powi(2) + (y - p.1).powi(2)).sqrt(),
        _ => points.windows(2).map(|w| {
            let (a, b) = (w[0], w[1]);
            let (dx, dy) = (b.0 - a.0, b.1 - a.1);
            let len = dx * dx + dy * dy;
            let t = if len > 0.0 { (((x - a.0) * dx + (y - a.1) * dy) / len).clamp(0.0, 1.0) } else { 0.0 };
            ((x - a.0 - t * dx).powi(2) + (y - a.1 - t * dy).powi(2)).sqrt()
        }).fold(f64::INFINITY, f64::min),
    }
}

/// The matte with the strokes painted on it, in order: inside a stroke's radius it is fully kept (or removed),
/// with a one-pixel soft edge. Points are fractions of the picture; the radius a fraction of its height.
pub fn apply(matte: &Matte, strokes: &[CorrectionStroke]) -> Matte {
    let mut out = matte.clone();
    let (w, h) = (matte.width as usize, matte.height as usize);
    for s in strokes {
        let radius = (s.radius * h as f64).max(0.5);
        let points: Vec<(f64, f64)> = s.points.iter().map(|p| (p[0] * w as f64, p[1] * h as f64)).collect();
        if points.is_empty() { continue; }
        // Only the pixels near the stroke are looked at.
        let (mut x0, mut y0, mut x1, mut y1) = (f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY);
        for p in &points { x0 = x0.min(p.0); y0 = y0.min(p.1); x1 = x1.max(p.0); y1 = y1.max(p.1); }
        let clampx = |v: f64| (v.floor().max(0.0) as usize).min(w);
        let clampy = |v: f64| (v.floor().max(0.0) as usize).min(h);
        for y in clampy(y0 - radius - 1.0)..clampy(y1 + radius + 2.0) {
            for x in clampx(x0 - radius - 1.0)..clampx(x1 + radius + 2.0) {
                let d = distance(&points, x as f64 + 0.5, y as f64 + 0.5);
                let strength = (radius + 0.5 - d).clamp(0.0, 1.0);
                if strength <= 0.0 { continue; }
                let v = &mut out.values[y * w + x];
                let target = match s.mode { StrokeMode::Add => 65535.0, StrokeMode::Subtract => 0.0 };
                *v = (*v as f64 + (target - *v as f64) * strength).round() as u16;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::matte::Precision;
    use editor_core::Time;

    fn stroke(mode: StrokeMode, radius: f64, points: &[[f64; 2]]) -> CorrectionStroke {
        CorrectionStroke { time: Time::ZERO, mode, radius, points: points.to_vec() }
    }

    #[test]
    fn keep_and_remove_paint_where_the_stroke_went() {
        let m = Matte::from_coverage(20, 10, Precision::Bits8, &[0.5; 200]);
        // Keep along the top row's middle, then remove a dot at the bottom right.
        let out = apply(&m, &[stroke(StrokeMode::Add, 0.1, &[[0.25, 0.15], [0.75, 0.15]]),
                              stroke(StrokeMode::Subtract, 0.15, &[[0.9, 0.8]])]);
        let at = |x: usize, y: usize| out.values[y * 20 + x];
        assert_eq!(at(10, 1), 65535);
        assert_eq!(at(5, 1), 65535);
        assert_eq!(at(18, 8), 0);
        // Away from both, unchanged.
        assert_eq!(at(2, 6), m.values[0]);
        assert_eq!(at(10, 6), m.values[0]);
    }

    #[test]
    fn strokes_apply_in_order_and_stay_inside_the_picture() {
        let m = Matte::empty(8, 8, Precision::Bits8);
        let out = apply(&m, &[stroke(StrokeMode::Add, 2.0, &[[0.5, 0.5]]), stroke(StrokeMode::Subtract, 0.25, &[[0.5, 0.5]])]);
        assert_eq!(out.values[4 * 8 + 4], 0, "removed last");
        assert_eq!(out.values[0], 65535, "the big keep covered the corner");
        assert_eq!(apply(&m, &[stroke(StrokeMode::Add, 0.1, &[])]), m);
    }
}
