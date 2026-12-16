//! Choosing a subject on one frame, as Photoshop's Object Selection does: what the user did (points, a box, a lasso)
//! turned into SAM's prompt, a lasso turned into a mask by itself, selections added and taken away, and the outline
//! of a selection. Plain maths, no model: tested on its own.
//!
//! Points and shapes are fractions of the picture (0…1 across and down), as [`crate::backend::Prompt`] has them.

use crate::backend::Prompt;
use crate::matte::{Matte, Precision};

/// SAM's labels for its prompt points: a point on the subject, one off it, and a box's two corners.
pub const LABEL_ON: i32 = 1;
pub const LABEL_OFF: i32 = 0;
pub const LABEL_BOX_TOP_LEFT: i32 = 2;
pub const LABEL_BOX_BOTTOM_RIGHT: i32 = 3;

/// A prompt as SAM's decoder takes it: points in its input's pixels (`side` across, e.g. 1024) and their labels, the
/// box's corners first, then the points on the subject, then those off it.
pub fn sam_points(prompt: &Prompt, side: f32) -> (Vec<[f32; 2]>, Vec<i32>) {
    let mut points = Vec::new();
    let mut labels = Vec::new();
    if let Some([x0, y0, x1, y1]) = prompt.bbox {
        points.push([x0.min(x1) * side, y0.min(y1) * side]);
        labels.push(LABEL_BOX_TOP_LEFT);
        points.push([x0.max(x1) * side, y0.max(y1) * side]);
        labels.push(LABEL_BOX_BOTTOM_RIGHT);
    }
    for &(x, y) in &prompt.include { points.push([x * side, y * side]); labels.push(LABEL_ON); }
    for &(x, y) in &prompt.exclude { points.push([x * side, y * side]); labels.push(LABEL_OFF); }
    (points, labels)
}

/// The box around a shape (x0, y0, x1, y1), or None for no points.
pub fn bounds(shape: &[(f32, f32)]) -> Option<[f32; 4]> {
    let first = shape.first()?;
    let mut b = [first.0, first.1, first.0, first.1];
    for &(x, y) in shape {
        b[0] = b[0].min(x);
        b[1] = b[1].min(y);
        b[2] = b[2].max(x);
        b[3] = b[3].max(y);
    }
    Some(b)
}

/// Whether a point is inside a closed shape (even-odd rule).
pub fn inside(shape: &[(f32, f32)], p: (f32, f32)) -> bool {
    let mut inside = false;
    let n = shape.len();
    for i in 0..n {
        let (a, b) = (shape[i], shape[(i + n - 1) % n]);
        if (a.1 > p.1) != (b.1 > p.1) && p.0 < (b.0 - a.0) * (p.1 - a.1) / (b.1 - a.1) + a.0 { inside = !inside; }
    }
    inside
}

/// A lasso as SAM's prompt: the box around it, and up to `count` points spread inside it (on a grid, kept away
/// from its edge) as points on the subject. A lasso too small to hold any gives the box alone.
pub fn lasso_prompt(shape: &[(f32, f32)], count: usize) -> Prompt {
    let Some(b) = bounds(shape) else { return Prompt::default() };
    let mut include = Vec::new();
    let steps = 8;
    let (w, h) = (b[2] - b[0], b[3] - b[1]);
    let margin = 0.08 * w.min(h);
    let near_edge = |p: (f32, f32)| shape.iter().zip(shape.iter().cycle().skip(1)).any(|(a, c)| distance_to_segment(p, *a, *c) < margin);
    for j in 1..steps {
        for i in 1..steps {
            let p = (b[0] + w * i as f32 / steps as f32, b[1] + h * j as f32 / steps as f32);
            if inside(shape, p) && !near_edge(p) { include.push(p); }
        }
    }
    // Evenly thinned to `count`.
    if include.len() > count && count > 0 {
        let stride = include.len() as f32 / count as f32;
        include = (0..count).map(|k| include[(k as f32 * stride) as usize]).collect();
    }
    Prompt { include, bbox: Some(b), ..Default::default() }
}

fn distance_to_segment(p: (f32, f32), a: (f32, f32), b: (f32, f32)) -> f32 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let len = dx * dx + dy * dy;
    let t = if len > 0.0 { (((p.0 - a.0) * dx + (p.1 - a.1) * dy) / len).clamp(0.0, 1.0) } else { 0.0 };
    let (x, y) = (a.0 + t * dx - p.0, a.1 + t * dy - p.1);
    (x * x + y * y).sqrt()
}

/// "Use the lasso exactly": the drawn shape itself as the selection, `width` × `height`, its edge softened over
/// `feather` pixels (each side of the line).
pub fn lasso_matte(shape: &[(f32, f32)], width: u32, height: u32, feather: f32) -> Matte {
    let (w, h) = (width as usize, height as usize);
    let pixels: Vec<(f32, f32)> = shape.iter().map(|&(x, y)| (x * width as f32, y * height as f32)).collect();
    let mut coverage = vec![0f32; w * h];
    if pixels.len() >= 3 {
        let b = bounds(&pixels).unwrap_or([0.0; 4]);
        let pad = feather.max(0.0) + 1.0;
        let (x0, y0) = (((b[0] - pad).floor().max(0.0)) as usize, ((b[1] - pad).floor().max(0.0)) as usize);
        let (x1, y1) = (((b[2] + pad).ceil() as usize).min(w), ((b[3] + pad).ceil() as usize).min(h));
        for y in y0..y1 {
            for x in x0..x1 {
                let p = (x as f32 + 0.5, y as f32 + 0.5);
                let d = pixels.iter().zip(pixels.iter().cycle().skip(1)).map(|(a, c)| distance_to_segment(p, *a, *c)).fold(f32::MAX, f32::min);
                let signed = if inside(&pixels, p) { d } else { -d };
                coverage[y * w + x] = if feather > 0.0 { (0.5 + signed / (2.0 * feather)).clamp(0.0, 1.0) } else if signed >= 0.0 { 1.0 } else { 0.0 };
            }
        }
    }
    Matte::from_coverage(width, height, Precision::Bits16, &coverage)
}

/// How a new selection meets the one there is.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Combine {
    /// The new one instead.
    #[default]
    Replace,
    /// Both (the larger coverage of each pixel).
    Add,
    /// What there was, less the new one.
    Subtract,
}

/// Two coverages (0…1, the same size) put together as `how` says.
pub fn combine(old: &[f32], new: &[f32], how: Combine) -> Vec<f32> {
    match how {
        Combine::Replace => new.to_vec(),
        Combine::Add => old.iter().zip(new).map(|(a, b)| a.max(*b)).collect(),
        Combine::Subtract => old.iter().zip(new).map(|(a, b)| (a * (1.0 - b)).clamp(0.0, 1.0)).collect(),
    }
}

/// The pixels on a selection's edge (inside it, with a neighbour outside), for drawing its outline.
pub fn edge(coverage: &[f32], width: usize, height: usize) -> Vec<bool> {
    let on = |x: usize, y: usize| coverage[y * width + x] >= 0.5;
    let mut out = vec![false; width * height];
    for y in 0..height {
        for x in 0..width {
            if !on(x, y) { continue; }
            let off = |dx: i32, dy: i32| {
                let (nx, ny) = (x as i32 + dx, y as i32 + dy);
                nx < 0 || ny < 0 || nx >= width as i32 || ny >= height as i32 || !on(nx as usize, ny as usize)
            };
            out[y * width + x] = off(-1, 0) || off(1, 0) || off(0, -1) || off(0, 1);
        }
    }
    out
}

/// The share of the picture a selection covers (0…1): nothing found reads as 0.
pub fn share(coverage: &[f32]) -> f32 {
    if coverage.is_empty() { return 0.0; }
    coverage.iter().filter(|c| **c >= 0.5).count() as f32 / coverage.len() as f32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompts_put_the_box_first_then_points_on_and_off() {
        let p = Prompt { include: vec![(0.5, 0.5)], exclude: vec![(0.9, 0.1)], bbox: Some([0.6, 0.8, 0.2, 0.1]), ..Default::default() };
        let (points, labels) = sam_points(&p, 1000.0);
        assert_eq!(labels, vec![LABEL_BOX_TOP_LEFT, LABEL_BOX_BOTTOM_RIGHT, LABEL_ON, LABEL_OFF]);
        // The box's corners are put in order whichever way it was drawn.
        assert_eq!(points[0], [200.0, 100.0]);
        assert_eq!(points[1], [600.0, 800.0]);
        assert_eq!(points[2], [500.0, 500.0]);
        assert_eq!(points[3], [900.0, 100.0]);
        assert_eq!(sam_points(&Prompt::default(), 1024.0), (vec![], vec![]));
    }

    #[test]
    fn a_lasso_is_its_box_and_points_well_inside() {
        // A square from 0.2 to 0.6.
        let square = vec![(0.2, 0.2), (0.6, 0.2), (0.6, 0.6), (0.2, 0.6)];
        let p = lasso_prompt(&square, 5);
        assert_eq!(p.bbox, Some([0.2, 0.2, 0.6, 0.6]));
        assert!(!p.include.is_empty() && p.include.len() <= 5);
        for q in &p.include { assert!(q.0 > 0.21 && q.0 < 0.59 && q.1 > 0.21 && q.1 < 0.59, "{q:?}"); }
        // An L shape: none of its points fall in the missing corner.
        let l = vec![(0.0, 0.0), (1.0, 0.0), (1.0, 0.4), (0.4, 0.4), (0.4, 1.0), (0.0, 1.0)];
        for q in lasso_prompt(&l, 20).include { assert!(inside(&l, q) && !(q.0 > 0.4 && q.1 > 0.4), "{q:?}"); }
        assert_eq!(lasso_prompt(&[], 5), Prompt::default());
    }

    #[test]
    fn the_exact_lasso_fills_the_shape_with_a_soft_edge() {
        let square = vec![(0.25, 0.25), (0.75, 0.25), (0.75, 0.75), (0.25, 0.75)];
        let m = lasso_matte(&square, 40, 40, 2.0);
        assert!(m.at(20, 20) > 0.99, "the middle is in");
        assert!(m.at(2, 2) < 0.01, "the corner is out");
        let edge = m.at(10, 20);
        assert!(edge > 0.2 && edge < 0.8, "the edge is soft: {edge}");
        let hard = lasso_matte(&square, 40, 40, 0.0);
        assert!(hard.coverage().iter().all(|c| *c == 0.0 || *c == 1.0));
        assert!((share(&hard.coverage()) - 0.25).abs() < 0.02);
    }

    #[test]
    fn selections_add_and_subtract_and_have_an_edge() {
        let a = vec![1.0, 1.0, 0.0, 0.0];
        let b = vec![0.0, 1.0, 1.0, 0.0];
        assert_eq!(combine(&a, &b, Combine::Add), vec![1.0, 1.0, 1.0, 0.0]);
        assert_eq!(combine(&a, &b, Combine::Subtract), vec![1.0, 0.0, 0.0, 0.0]);
        assert_eq!(combine(&a, &b, Combine::Replace), b);
        // A 3×3 block in a 5×5: its ring is the edge, its middle isn't.
        let mut c = vec![0f32; 25];
        for y in 1..4 { for x in 1..4 { c[y * 5 + x] = 1.0; } }
        let e = edge(&c, 5, 5);
        assert!(e[5 + 1] && e[3 * 5 + 3] && !e[2 * 5 + 2] && !e[0]);
    }
}
