//! Blurs and the other filters made of many reads of a picture: Gaussian, along a line, zooming from a point,
//! turning around a point, and growing what a picture covers. Edges go on past the picture (Core Image's
//! `clampedToExtent`, which the iPad uses before each of these) unless said otherwise.

use super::image::{Image, ROWS};
use rayon::prelude::*;

/// A Gaussian blur with this standard deviation in pixels (`CIGaussianBlur`'s radius is its sigma). Exact for small
/// blurs; three box blurs for larger ones, which is within a percent or two of a Gaussian and doesn't slow down as
/// the blur grows.
pub fn gaussian(img: &Image, sigma: f32) -> Image {
    if img.is_empty() || sigma.is_nan() || sigma < 0.3 { return img.clone(); }
    let rows = blur_rows(img, sigma);
    blur_rows(&rows.transposed(), sigma).transposed()
}

/// One pass of a Gaussian along every row.
fn blur_rows(img: &Image, sigma: f32) -> Image {
    let mut out = Image::new(img.width, img.height);
    let w = img.width;
    if sigma <= 6.0 {
        let r = (sigma * 3.0).ceil() as isize;
        let weights: Vec<f32> = (-r..=r).map(|i| (-(i * i) as f32 / (2.0 * sigma * sigma)).exp()).collect();
        let total: f32 = weights.iter().sum();
        let weights: Vec<f32> = weights.iter().map(|v| v / total).collect();
        out.px.par_chunks_mut(w).zip(img.px.par_chunks(w)).for_each(|(dst, src)| {
            for (x, d) in dst.iter_mut().enumerate() {
                let mut acc = [0.0f32; 4];
                for (k, wt) in weights.iter().enumerate() {
                    let sx = (x as isize + k as isize - r).clamp(0, w as isize - 1) as usize;
                    for c in 0..4 { acc[c] += src[sx][c] * wt; }
                }
                *d = acc;
            }
        });
    } else {
        let radii = box_radii(sigma);
        out.px.par_chunks_mut(w).zip(img.px.par_chunks(w)).for_each(|(dst, src)| {
            let mut a = src.to_vec();
            let mut b = vec![[0.0f32; 4]; w];
            for r in radii {
                box_row(&a, &mut b, r);
                std::mem::swap(&mut a, &mut b);
            }
            dst.copy_from_slice(&a);
        });
    }
    out
}

/// The half-widths of three box blurs that together are close to a Gaussian of `sigma` (the usual recipe: boxes of
/// two sizes so their variances add up to sigma²).
fn box_radii(sigma: f32) -> [usize; 3] {
    let n = 3.0f32;
    let ideal = (12.0 * sigma * sigma / n + 1.0).sqrt();
    let mut wl = ideal.floor() as i32;
    if wl % 2 == 0 { wl -= 1; }
    let wu = wl + 2;
    let m = ((12.0 * sigma * sigma - n * (wl * wl) as f32 - 4.0 * n * wl as f32 - 3.0 * n) / (-4.0 * wl as f32 - 4.0)).round() as i32;
    std::array::from_fn(|i| (((if (i as i32) < m { wl } else { wu }) - 1) / 2).max(0) as usize)
}

/// The mean over `x − r … x + r` of a row, its ends going on past the row.
fn box_row(src: &[[f32; 4]], dst: &mut [[f32; 4]], r: usize) {
    let w = src.len() as isize;
    let r = r as isize;
    let at = |i: isize| src[i.clamp(0, w - 1) as usize];
    let mut acc = [0.0f32; 4];
    for i in -r..=r { let p = at(i); for c in 0..4 { acc[c] += p[c]; } }
    let k = 1.0 / (2 * r + 1) as f32;
    for x in 0..w {
        dst[x as usize] = acc.map(|v| v * k);
        let (add, sub) = (at(x + r + 1), at(x - r));
        for c in 0..4 { acc[c] += add[c] - sub[c]; }
    }
}

/// The mean of the picture along a line through each pixel, `radius` pixels each way, in the direction (dx, dy)
/// (a unit vector, y down): `CIMotionBlur`. Done as two passes of √n reads each (a coarse comb, then a fine one),
/// which together read n evenly spaced points, so a long blur stays quick.
pub fn along_line(img: &Image, radius: f32, dx: f32, dy: f32) -> Image {
    if img.is_empty() || radius.is_nan() || radius < 0.5 { return img.clone(); }
    let n = (2.0 * radius).ceil() as usize + 1;
    let k = (n as f32).sqrt().ceil().max(1.0) as usize;
    let total = k * k;
    let step = 2.0 * radius / (total - 1).max(1) as f32;
    let comb = |src: &Image, spacing: f32| -> Image {
        let mid = (k as f32 - 1.0) / 2.0;
        Image::generate(src.width, src.height, |x, y| {
            let (cx, cy) = (x as f32 + 0.5, y as f32 + 0.5);
            let mut acc = [0.0f32; 4];
            for i in 0..k {
                let o = (i as f32 - mid) * spacing;
                let p = src.sample(cx + o * dx, cy + o * dy);
                for c in 0..4 { acc[c] += p[c]; }
            }
            acc.map(|v| v / k as f32)
        })
    };
    comb(&comb(img, step * k as f32), step)
}

/// A blur along lines from each pixel towards `centre` (x, y down): `CIZoomBlur`. A pixel at the corners of the
/// picture is blurred over `amount` pixels, nearer the centre over less. Two passes, like `along_line`.
pub fn zoom(img: &Image, centre: (f32, f32), amount: f32) -> Image {
    if img.is_empty() || amount.is_nan() || amount < 0.5 { return img.clone(); }
    let half_diagonal = 0.5 * (img.width as f32).hypot(img.height as f32);
    // The share of its distance to the centre a pixel is blurred over.
    let share = (amount / half_diagonal).min(1.0);
    let n = amount.ceil() as usize + 1;
    let k = (n as f32).sqrt().ceil().max(1.0) as usize;
    let total = k * k;
    let step = share / (total - 1).max(1) as f32;
    let comb = |src: &Image, spacing: f32| -> Image {
        Image::generate(src.width, src.height, |x, y| {
            let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
            let (vx, vy) = (centre.0 - px, centre.1 - py);
            let mut acc = [0.0f32; 4];
            for i in 0..k {
                let s = i as f32 * spacing;
                let p = src.sample(px + vx * s, py + vy * s);
                for c in 0..4 { acc[c] += p[c]; }
            }
            acc.map(|v| v / k as f32)
        })
    };
    comb(&comb(img, step * k as f32), step)
}

/// A blur turning around `centre` (x, y down) by `angle` radians in all, `taps` reads: GamingKernels' `spinBlur`.
/// `sample` says how the picture is read outside its edges.
pub fn spin(img: &Image, centre: (f32, f32), angle: f32, taps: usize, sample: fn(&Image, f32, f32) -> [f32; 4]) -> Image {
    let n = taps.clamp(1, 32);
    let turns: Vec<(f32, f32)> = (0..n).map(|i| {
        let t = if n == 1 { 0.0 } else { i as f32 / (n - 1) as f32 - 0.5 } * angle;
        (t.cos(), t.sin())
    }).collect();
    Image::generate(img.width, img.height, |x, y| {
        // The kernel turns in Core Image's y-up space; with y down the same turn is the other way.
        let (dx, dy) = (x as f32 + 0.5 - centre.0, -(y as f32 + 0.5 - centre.1));
        let mut acc = [0.0f32; 4];
        for (c, s) in &turns {
            let (rx, ry) = (dx * c - dy * s, dx * s + dy * c);
            let p = sample(img, centre.0 + rx, centre.1 - ry);
            for k in 0..4 { acc[k] += p[k]; }
        }
        acc.map(|v| v / n as f32)
    })
}

/// Each pixel the largest within `radius` pixels (`CIMorphologyMaximum`, here over a square rather than a
/// circle), clear outside the picture: grows what the picture covers.
pub fn grow(img: &Image, radius: usize) -> Image {
    if img.is_empty() || radius == 0 { return img.clone(); }
    let pass = |src: &Image| -> Image {
        let w = src.width;
        let mut out = Image::new(src.width, src.height);
        out.px.par_chunks_mut(w * ROWS).zip(src.px.par_chunks(w * ROWS)).for_each(|(dst, rows)| {
            for (d_row, s_row) in dst.chunks_mut(w).zip(rows.chunks(w)) {
                for (x, d) in d_row.iter_mut().enumerate() {
                    let (a, b) = (x.saturating_sub(radius), (x + radius).min(w - 1));
                    let mut m = [0.0f32; 4];
                    for p in &s_row[a..=b] { for c in 0..4 { m[c] = m[c].max(p[c]); } }
                    *d = m;
                }
            }
        });
        out
    };
    pass(&pass(img).transposed()).transposed()
}

/// `CIBloom`: the picture brightened by a blurred copy of itself, screened over it, `intensity` strong. The blur
/// is a Gaussian of `radius`.
pub fn bloom(img: &Image, radius: f32, intensity: f32) -> Image {
    let blurred = gaussian(img, radius);
    let mut out = img.clone();
    out.px.par_iter_mut().zip(blurred.px.par_iter()).for_each(|(p, b)| {
        let a = p[3];
        for c in 0..3 {
            let glow = (b[c] * intensity).max(0.0);
            // Screen, premultiplied: brightens towards the pixel's own alpha, never past it where it is opaque.
            p[c] += glow * (a - p[c]).max(0.0);
        }
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dot(w: usize, h: usize) -> Image {
        let mut img = Image::new(w, h);
        img.px[(h / 2) * w + w / 2] = [1.0; 4];
        img
    }

    fn total(img: &Image) -> f32 { img.px.iter().map(|p| p[0]).sum() }

    #[test]
    fn gaussian_keeps_light_and_spreads_it() {
        for sigma in [0.0, 1.0, 4.0, 12.0] {
            let img = dot(81, 81);
            let out = gaussian(&img, sigma);
            assert!((total(&out) - 1.0).abs() < 1e-3, "sigma {sigma}: {}", total(&out));
            if sigma == 0.0 { assert_eq!(out, img); continue; }
            // Spread evenly both ways.
            assert!((out.at(40, 30)[0] - out.at(30, 40)[0]).abs() < 1e-5);
            assert!((out.at(40, 30)[0] - out.at(40, 50)[0]).abs() < 1e-5);
            // About as wide as asked: the share within one sigma of the middle row.
            let row: f32 = (0..81).map(|x| out.at(x, 40)[0]).sum();
            let col: f32 = (0..81).map(|y| out.at(40, y)[0]).sum();
            let peak = out.at(40, 40)[0];
            assert!((peak - row * col).abs() < 1e-3 * (1.0 + peak), "separable");
            let expected = 1.0 / (2.0 * std::f32::consts::PI * sigma * sigma);
            assert!((peak - expected).abs() / expected < 0.15, "sigma {sigma}: {peak} vs {expected}");
        }
        // A flat picture stays flat, edges included (they go on past the picture).
        let flat = Image::filled(20, 10, [0.3, 0.3, 0.3, 1.0]);
        for p in &gaussian(&flat, 9.0).px { assert!((p[0] - 0.3).abs() < 1e-5 && (p[3] - 1.0).abs() < 1e-5); }
    }

    #[test]
    fn line_zoom_and_spin_blurs() {
        let img = dot(41, 41);
        let out = along_line(&img, 10.0, 1.0, 0.0);
        assert!((total(&out) - 1.0).abs() < 1e-3);
        // Only along the row, about evenly.
        assert!(out.at(20, 19)[0].abs() < 1e-6);
        assert!(out.at(15, 20)[0] > 0.02 && (out.at(15, 20)[0] - out.at(25, 20)[0]).abs() < 1e-4);
        assert!(out.at(35, 20)[0] < 1e-6);
        assert_eq!(along_line(&img, 0.2, 1.0, 0.0), img);

        // A zoom blur leaves the centre alone and smears the rest towards it.
        let mut ring = Image::new(41, 41);
        ring.px[20 * 41 + 30] = [1.0; 4];
        let z = zoom(&ring, (20.5, 20.5), 20.0);
        // Pixels further out read in towards the centre, so the light streaks outwards.
        assert!(z.at(25, 20)[0] < 1e-6 && z.at(35, 20)[0] > 0.0 && z.at(30, 20)[0] < 1.0);
        let flat = Image::filled(9, 9, [0.5; 4]);
        for p in &zoom(&flat, (4.5, 4.5), 6.0).px { assert!((p[0] - 0.5).abs() < 1e-5); }

        // Turning by nothing changes nothing.
        let s = spin(&img, (20.5, 20.5), 0.0, 16, Image::sample);
        assert!((s.at(20, 20)[0] - 1.0).abs() < 1e-5);
    }

    #[test]
    fn growing_and_bloom() {
        let img = dot(9, 9);
        let g = grow(&img, 2);
        assert_eq!(g.at(2, 2), [1.0; 4]);
        assert_eq!(g.at(1, 4), [0.0; 4]);
        // Bloom brightens, never past white.
        let grey = Image::filled(8, 8, [0.5, 0.5, 0.5, 1.0]);
        let b = bloom(&grey, 3.0, 1.0);
        assert!((b.at(4, 4)[0] - 0.75).abs() < 1e-4);
        let white = Image::filled(8, 8, [1.0; 4]);
        assert_eq!(bloom(&white, 3.0, 2.0).at(3, 3), [1.0; 4]);
    }
}
