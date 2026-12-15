//! How things move between two frames, in plain Rust: pyramids of grey pictures, corners worth following, the
//! Lucas–Kanade way of following a point (coarse to fine), a whole-picture shift found by search, and template
//! matching. Stabilisation and tracking are built on these (the iPad uses Apple's Vision for both).

use super::frames::Gray;

/// A picture and its smaller copies, each half the one before, with their slopes (for Lucas–Kanade).
pub struct Pyramid {
    pub levels: Vec<Level>,
}

pub struct Level {
    pub image: Gray,
    /// Left-to-right and top-to-bottom slopes of `image`.
    pub dx: Gray,
    pub dy: Gray,
}

impl Pyramid {
    /// Down to `max_levels` levels, stopping before a side would be shorter than 24 pixels.
    pub fn new(image: Gray, max_levels: usize) -> Pyramid {
        let mut levels = vec![];
        let mut current = image;
        loop {
            let next = (levels.len() + 1 < max_levels && current.width >= 48 && current.height >= 48).then(|| current.half());
            let (dx, dy) = slopes(&current);
            levels.push(Level { image: current, dx, dy });
            match next {
                Some(n) => current = n,
                None => break,
            }
        }
        Pyramid { levels }
    }

    pub fn base(&self) -> &Gray { &self.levels[0].image }
}

/// Central differences (halved), the edge pixels' own.
fn slopes(g: &Gray) -> (Gray, Gray) {
    let (w, h) = (g.width, g.height);
    let mut dx = Gray::new(w, h);
    let mut dy = Gray::new(w, h);
    for y in 0..h {
        for x in 0..w {
            let (l, r) = (x.saturating_sub(1), (x + 1).min(w - 1));
            let (u, d) = (y.saturating_sub(1), (y + 1).min(h - 1));
            dx.data[y * w + x] = (g.get(r, y) - g.get(l, y)) * 0.5;
            dy.data[y * w + x] = (g.get(x, d) - g.get(x, u)) * 0.5;
        }
    }
    (dx, dy)
}

/// Points worth following in a rectangle of the picture (x0, y0, x1, y1 in pixels): in each cell of a `cols` ×
/// `rows` grid, the pixel whose surroundings change most in every direction (the smaller eigenvalue of the
/// structure tensor, as Shi and Tomasi), if it is a corner at all.
pub fn corners(level: &Level, area: (f32, f32, f32, f32), cols: usize, rows: usize) -> Vec<(f32, f32)> {
    let (w, h) = (level.image.width as i32, level.image.height as i32);
    let r = 3i32;
    let x0 = (area.0.floor() as i32).max(r + 1);
    let y0 = (area.1.floor() as i32).max(r + 1);
    let x1 = (area.2.ceil() as i32).min(w - r - 2);
    let y1 = (area.3.ceil() as i32).min(h - r - 2);
    if x1 <= x0 || y1 <= y0 || cols == 0 || rows == 0 { return vec![]; }
    let mut best: Vec<(f32, f32, f32)> = vec![(0.0, 0.0, 0.0); cols * rows];
    // Every other pixel is enough to find a cell's best corner.
    for y in (y0..=y1).step_by(2) {
        for x in (x0..=x1).step_by(2) {
            let (mut a, mut b, mut c) = (0f32, 0f32, 0f32);
            for yy in (y - r)..=(y + r) {
                for xx in (x - r)..=(x + r) {
                    let i = yy as usize * w as usize + xx as usize;
                    let (gx, gy) = (level.dx.data[i], level.dy.data[i]);
                    a += gx * gx;
                    b += gx * gy;
                    c += gy * gy;
                }
            }
            let score = (a + c) * 0.5 - (((a - c) * 0.5).powi(2) + b * b).sqrt();
            let cx = (((x - x0) as usize * cols) / ((x1 - x0) as usize + 1)).min(cols - 1);
            let cy = (((y - y0) as usize * rows) / ((y1 - y0) as usize + 1)).min(rows - 1);
            let cell = &mut best[cy * cols + cx];
            if score > cell.2 { *cell = (x as f32, y as f32, score); }
        }
    }
    let strongest = best.iter().map(|c| c.2).fold(0.0f32, f32::max);
    // A corner at all: the window's pixels differ by a few levels in both directions.
    let floor = (strongest * 0.02).max(49.0 * 4.0);
    best.into_iter().filter(|c| c.2 > floor).map(|c| (c.0, c.1)).collect()
}

/// Follows a point of `from` into `to` by Lucas–Kanade, coarse to fine, starting from the guess `guess` (a shift
/// in base pixels). The point's place in `to`, or None when it can't be followed (no texture, left the picture).
pub fn follow(from: &Pyramid, to: &Pyramid, point: (f32, f32), guess: (f32, f32)) -> Option<(f32, f32)> {
    let top = from.levels.len().min(to.levels.len()) - 1;
    let r = 6i32;
    let mut g = (guess.0 / (1 << top) as f32, guess.1 / (1 << top) as f32);
    for l in (0..=top).rev() {
        let scale = (1 << l) as f32;
        let (a, b) = (&from.levels[l], &to.levels[l]);
        let p = (point.0 / scale, point.1 / scale);
        let (w, h) = (a.image.width as f32, a.image.height as f32);
        if p.0 < 1.0 || p.1 < 1.0 || p.0 > w - 2.0 || p.1 > h - 2.0 {
            if l == 0 { return None; }
            g = (g.0 * 2.0, g.1 * 2.0);
            continue;
        }
        // The window's levels and slopes in `from` (fixed).
        let mut patch = Vec::with_capacity(((2 * r + 1) * (2 * r + 1)) as usize);
        let (mut gxx, mut gxy, mut gyy) = (0f32, 0f32, 0f32);
        for yy in -r..=r {
            for xx in -r..=r {
                let (x, y) = (p.0 + xx as f32, p.1 + yy as f32);
                let (v, ix, iy) = (a.image.sample(x, y), a.dx.sample(x, y), a.dy.sample(x, y));
                gxx += ix * ix;
                gxy += ix * iy;
                gyy += iy * iy;
                patch.push((xx as f32, yy as f32, v, ix, iy));
            }
        }
        let det = gxx * gyy - gxy * gxy;
        let min_eig = (gxx + gyy) * 0.5 - (((gxx - gyy) * 0.5).powi(2) + gxy * gxy).sqrt();
        if det.abs() < 1e-6 || min_eig < 1e-3 * patch.len() as f32 {
            if l == 0 { return None; }
            g = (g.0 * 2.0, g.1 * 2.0);
            continue;
        }
        let mut d = (0f32, 0f32);
        for _ in 0..20 {
            let (mut bx, mut by) = (0f32, 0f32);
            for &(xx, yy, v, ix, iy) in &patch {
                let e = v - b.image.sample(p.0 + xx + g.0 + d.0, p.1 + yy + g.1 + d.1);
                bx += e * ix;
                by += e * iy;
            }
            let eta = ((gyy * bx - gxy * by) / det, (gxx * by - gxy * bx) / det);
            d = (d.0 + eta.0, d.1 + eta.1);
            if eta.0 * eta.0 + eta.1 * eta.1 < 1e-4 { break; }
        }
        g = (g.0 + d.0, g.1 + d.1);
        if l > 0 { g = (g.0 * 2.0, g.1 * 2.0); }
    }
    let out = (point.0 + g.0, point.1 + g.1);
    let base = &to.levels[0].image;
    let inside = out.0 >= 0.0 && out.1 >= 0.0 && out.0 <= base.width as f32 - 1.0 && out.1 <= base.height as f32 - 1.0;
    (inside && out.0.is_finite() && out.1.is_finite()).then_some(out)
}

/// The whole picture's shift from `from` to `to` in base pixels, found by trying every shift of the smallest level
/// within `reach` of its pixels (the sum of differences of a sparse grid) and refining on the level below.
pub fn global_shift(from: &Pyramid, to: &Pyramid, reach: i32) -> (f32, f32) {
    let top = from.levels.len().min(to.levels.len()) - 1;
    let (a, b) = (&from.levels[top].image, &to.levels[top].image);
    let margin = reach + 1;
    let (w, h) = (a.width as i32, a.height as i32);
    if w <= 2 * margin + 4 || h <= 2 * margin + 4 { return (0.0, 0.0); }
    let cost = |sx: i32, sy: i32| -> f32 {
        let mut sum = 0f32;
        for y in (margin..h - margin).step_by(2) {
            for x in (margin..w - margin).step_by(2) {
                sum += (a.get(x as usize, y as usize) - b.get((x + sx) as usize, (y + sy) as usize)).abs();
            }
        }
        sum
    };
    let mut best = (0, 0, cost(0, 0));
    for sy in -reach..=reach {
        for sx in -reach..=reach {
            let c = cost(sx, sy);
            // Ties keep the smaller move.
            if c < best.2 - 1e-3 || (c <= best.2 + 1e-3 && sx * sx + sy * sy < best.0 * best.0 + best.1 * best.1) { best = (sx, sy, c); }
        }
    }
    let scale = (1 << top) as f32;
    (best.0 as f32 * scale, best.1 as f32 * scale)
}

/// Where a template (a box of `from`, centre `centre` and half size `half` in base pixels) is best found in `to`
/// near `guess`, scaled by `scale`: searched coarse to fine by zero-mean normalised correlation, then to a fraction
/// of a pixel. The centre found and how alike the two are (−1…1; 1 the same up to brightness and contrast).
pub fn match_template(from: &Pyramid, to: &Pyramid, centre: (f32, f32), half: (f32, f32), scale: f32,
                      guess: (f32, f32), reach: f32) -> ((f32, f32), f32) {
    let levels = from.levels.len().min(to.levels.len());
    // The coarsest level where the box is still at least 8 pixels across and the reach a few steps.
    let mut top = 0;
    while top + 1 < levels && half.0.min(half.1) / (1 << (top + 1)) as f32 >= 4.0 && reach / (1 << (top + 1)) as f32 >= 2.0 {
        top += 1;
    }
    let mut at = guess;
    for l in (0..=top).rev() {
        let s = (1 << l) as f32;
        let (a, b) = (&from.levels[l].image, &to.levels[l].image);
        // The template's samples: at most 24 × 24, spread over the box.
        let n = 24usize;
        let (hx, hy) = (half.0 / s, half.1 / s);
        let (cx, cy) = (centre.0 / s, centre.1 / s);
        let mut offsets = Vec::with_capacity(n * n);
        let mut values = Vec::with_capacity(n * n);
        let (nx, ny) = (((2.0 * hx).ceil() as usize).clamp(2, n), ((2.0 * hy).ceil() as usize).clamp(2, n));
        for j in 0..ny {
            for i in 0..nx {
                let ox = -hx + 2.0 * hx * (i as f32 + 0.5) / nx as f32;
                let oy = -hy + 2.0 * hy * (j as f32 + 0.5) / ny as f32;
                offsets.push((ox * scale, oy * scale));
                values.push(a.sample(cx + ox, cy + oy));
            }
        }
        let mean = values.iter().sum::<f32>() / values.len() as f32;
        let centred: Vec<f32> = values.iter().map(|v| v - mean).collect();
        let energy = centred.iter().map(|v| v * v).sum::<f32>();
        let score = |px: f32, py: f32| -> f32 {
            let got: Vec<f32> = offsets.iter().map(|o| b.sample(px + o.0, py + o.1)).collect();
            let m = got.iter().sum::<f32>() / got.len() as f32;
            if energy < 1e-3 * centred.len() as f32 {
                // A flat template: alike when the levels are the same.
                let diff = got.iter().zip(&values).map(|(g, v)| (g - v).abs()).sum::<f32>() / got.len() as f32;
                return 1.0 - (diff / 32.0).min(2.0);
            }
            let (mut num, mut e2) = (0f32, 0f32);
            for (g, c) in got.iter().zip(&centred) {
                num += (g - m) * c;
                e2 += (g - m) * (g - m);
            }
            if e2 <= 1e-6 { return 0.0; }
            num / (energy * e2).sqrt()
        };
        let steps = if l == top { (reach / s).ceil().max(2.0) as i32 } else { 2 };
        let (gx, gy) = (at.0 / s, at.1 / s);
        let mut best = (gx, gy, score(gx, gy));
        for sy in -steps..=steps {
            for sx in -steps..=steps {
                let (px, py) = (gx + sx as f32, gy + sy as f32);
                let v = score(px, py);
                if v > best.2 + 1e-6 { best = (px, py, v); }
            }
        }
        // To a fraction of a pixel: a parabola through the best and its neighbours, each way.
        let (bx, by, bv) = best;
        let para = |m: f32, c: f32, p: f32| { let d = m - 2.0 * c + p; if d.abs() > 1e-6 { (0.5 * (m - p) / d).clamp(-0.5, 0.5) } else { 0.0 } };
        let fx = para(score(bx - 1.0, by), bv, score(bx + 1.0, by));
        let fy = para(score(bx, by - 1.0), bv, score(bx, by + 1.0));
        at = ((bx + fx) * s, (by + fy) * s);
        if l == 0 { return (at, score(bx + fx, by + fy).max(bv)); }
    }
    (at, -1.0)
}

/// The median of some numbers (None for none).
pub fn median(values: &mut [f32]) -> Option<f32> {
    if values.is_empty() { return None; }
    values.sort_by(|a, b| a.total_cmp(b));
    Some(values[values.len() / 2])
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// A smooth made-up texture with detail at several sizes, defined everywhere (so it can be moved by fractions of
    /// a pixel exactly).
    pub fn texture(x: f64, y: f64) -> f64 {
        let mut v = 0.0;
        for (k, (fx, fy, p)) in [(0.11, 0.07, 0.3), (0.05, 0.13, 1.7), (0.23, 0.19, 2.9), (0.031, 0.017, 4.1), (0.17, 0.29, 0.8)].iter().enumerate() {
            v += (x * fx + y * fy + p).sin() * (y * fy * 0.7 - x * fx * 0.9 + p * 1.3).cos() / (1.0 + k as f64 * 0.3);
        }
        128.0 + 40.0 * v
    }

    pub fn gray(w: usize, h: usize, f: impl Fn(f64, f64) -> f64) -> Gray {
        let mut g = Gray::new(w, h);
        for y in 0..h {
            for x in 0..w { g.data[y * w + x] = f(x as f64, y as f64).clamp(0.0, 255.0) as f32; }
        }
        g
    }

    #[test]
    fn points_are_followed_to_a_fraction_of_a_pixel() {
        let (dx, dy) = (5.3, -3.6);
        let a = Pyramid::new(gray(320, 180, texture), 4);
        let b = Pyramid::new(gray(320, 180, |x, y| texture(x - dx, y - dy)), 4);
        let pts = corners(&a.levels[0], (20.0, 20.0, 300.0, 160.0), 6, 4);
        assert!(pts.len() >= 12, "found {} corners", pts.len());
        let shift = global_shift(&a, &b, 3);
        assert!((shift.0 - dx as f32).abs() <= 8.0 && (shift.1 - dy as f32).abs() <= 8.0);
        let mut good = 0;
        for p in &pts {
            if let Some(q) = follow(&a, &b, *p, shift) {
                assert!((q.0 - p.0 - dx as f32).abs() < 0.15, "x {:?} -> {:?}", p, q);
                assert!((q.1 - p.1 - dy as f32).abs() < 0.15, "y {:?} -> {:?}", p, q);
                good += 1;
            }
        }
        assert!(good * 10 >= pts.len() * 8);
        // A flat picture has nothing to follow.
        let flat = Pyramid::new(gray(100, 100, |_, _| 50.0), 3);
        assert!(corners(&flat.levels[0], (0.0, 0.0, 100.0, 100.0), 4, 4).is_empty());
        assert_eq!(follow(&flat, &flat, (50.0, 50.0), (0.0, 0.0)), None);
    }

    #[test]
    fn templates_are_found() {
        let (dx, dy) = (12.4, 7.7);
        let a = Pyramid::new(gray(320, 180, texture), 4);
        let b = Pyramid::new(gray(320, 180, |x, y| texture(x - dx, y - dy)), 4);
        let ((x, y), alike) = match_template(&a, &b, (150.0, 90.0), (25.0, 20.0), 1.0, (150.0, 90.0), 24.0);
        assert!((x - 150.0 - dx as f32).abs() < 0.3 && (y - 90.0 - dy as f32).abs() < 0.3, "{x} {y}");
        assert!(alike > 0.95);
        let mut v = [3.0, 1.0, 2.0];
        assert_eq!(median(&mut v), Some(2.0));
        assert_eq!(median(&mut []), None);
    }
}
