//! Resizing as the models' own Python tools do it, so the Rust pipeline sees the same pixels:
//! - [`pillow_bicubic_rgb`]: Pillow's `Image.resize` with its default bicubic filter (how SAM 2's video predictor
//!   brings frames to 1024 × 1024): antialiased when shrinking, fixed-point weights, horizontal pass first with the
//!   intermediate rounded to 8 bits, exactly as Pillow's Resample.c.
//! - [`bilinear`]: PyTorch's `F.interpolate(mode="bilinear", align_corners=False)` without antialiasing, used to bring
//!   mask logits back to the video's size.

use crate::image::RgbaImage;

const PRECISION_BITS: u32 = 32 - 8 - 2;

/// Pillow's resampling filters used by the models' own preprocessing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Filter {
    /// `Image.BICUBIC` (support 2): SAM 2.
    Bicubic,
    /// `Image.LANCZOS` (support 3): BEN2.
    Lanczos,
}

impl Filter {
    fn support(self) -> f64 { match self { Filter::Bicubic => 2.0, Filter::Lanczos => 3.0 } }
    fn weight(self, x: f64) -> f64 { match self { Filter::Bicubic => bicubic(x), Filter::Lanczos => lanczos(x) } }
}

fn sinc(x: f64) -> f64 {
    if x == 0.0 { return 1.0; }
    let x = x * std::f64::consts::PI;
    x.sin() / x
}

fn lanczos(x: f64) -> f64 { if -3.0 <= x && x < 3.0 { sinc(x) * sinc(x / 3.0) } else { 0.0 } }

fn bicubic(x: f64) -> f64 {
    let a = -0.5;
    let x = x.abs();
    if x < 1.0 { ((a + 2.0) * x - (a + 3.0)) * x * x + 1.0 }
    else if x < 2.0 { (((x - 5.0) * x + 8.0) * x - 4.0) * a }
    else { 0.0 }
}

/// Per output pixel: first input pixel and fixed-point weights.
fn coefficients(in_size: usize, out_size: usize, filter: Filter) -> Vec<(usize, Vec<i32>)> {
    let scale = in_size as f64 / out_size as f64;
    let filterscale = scale.max(1.0);
    let support = filter.support() * filterscale;
    let ss = 1.0 / filterscale;
    (0..out_size).map(|xx| {
        let center = (xx as f64 + 0.5) * scale;
        let xmin = ((center - support + 0.5) as i64).max(0) as usize;
        let xmax = ((center + support + 0.5) as i64).min(in_size as i64) as usize;
        let mut k: Vec<f64> = (xmin..xmax).map(|x| filter.weight((x as f64 - center + 0.5) * ss)).collect();
        let total: f64 = k.iter().sum();
        if total != 0.0 { for w in &mut k { *w /= total; } }
        let fixed = k.iter().map(|&w| {
            let v = w * (1u32 << PRECISION_BITS) as f64;
            (if w < 0.0 { v - 0.5 } else { v + 0.5 }) as i32
        }).collect();
        (xmin, fixed)
    }).collect()
}

fn clip8(v: i64) -> u8 { (v >> PRECISION_BITS).clamp(0, 255) as u8 }

/// RGB of `image` resized to `width` × `height` with Pillow's bicubic filter, 3 bytes a pixel (alpha ignored, as
/// `convert("RGB")`).
pub fn pillow_bicubic_rgb(image: &RgbaImage, width: usize, height: usize) -> Vec<u8> {
    pillow_rgb(image, width, height, Filter::Bicubic)
}

/// RGB of `image` resized to `width` × `height` as Pillow's `Image.resize` does with `filter`.
pub fn pillow_rgb(image: &RgbaImage, width: usize, height: usize, filter: Filter) -> Vec<u8> {
    let (iw, ih) = (image.width as usize, image.height as usize);
    let half = 1i64 << (PRECISION_BITS - 1);
    // Horizontal pass (skipped when the width doesn't change, as Pillow does).
    let horizontal: Vec<u8> = if iw == width {
        image.data.chunks_exact(4).flat_map(|p| [p[0], p[1], p[2]]).collect()
    } else {
        let coeffs = coefficients(iw, width, filter);
        let mut out = vec![0u8; width * ih * 3];
        for y in 0..ih {
            let row = &image.data[y * iw * 4..(y + 1) * iw * 4];
            for (x, (start, k)) in coeffs.iter().enumerate() {
                for c in 0..3 {
                    let mut sum = half;
                    for (j, &w) in k.iter().enumerate() { sum += row[(start + j) * 4 + c] as i64 * w as i64; }
                    out[(y * width + x) * 3 + c] = clip8(sum);
                }
            }
        }
        out
    };
    if ih == height { return horizontal; }
    let coeffs = coefficients(ih, height, filter);
    let mut out = vec![0u8; width * height * 3];
    for (y, (start, k)) in coeffs.iter().enumerate() {
        for x in 0..width {
            for c in 0..3 {
                let mut sum = half;
                for (j, &w) in k.iter().enumerate() { sum += horizontal[((start + j) * width + x) * 3 + c] as i64 * w as i64; }
                out[(y * width + x) * 3 + c] = clip8(sum);
            }
        }
    }
    out
}

/// A single-channel plane resized bilinearly, PyTorch's `align_corners=False` rule (no antialiasing).
pub fn bilinear(data: &[f32], width: usize, height: usize, out_w: usize, out_h: usize) -> Vec<f32> {
    let axis = |i: usize, in_size: usize, out_size: usize| {
        let scale = in_size as f32 / out_size as f32;
        let src = ((i as f32 + 0.5) * scale - 0.5).max(0.0);
        let i0 = (src.floor() as usize).min(in_size - 1);
        let i1 = (i0 + 1).min(in_size - 1);
        (i0, i1, src - i0 as f32)
    };
    let xs: Vec<_> = (0..out_w).map(|x| axis(x, width, out_w)).collect();
    let mut out = Vec::with_capacity(out_w * out_h);
    for y in 0..out_h {
        let (y0, y1, fy) = axis(y, height, out_h);
        for &(x0, x1, fx) in &xs {
            let top = data[y0 * width + x0] * (1.0 - fx) + data[y0 * width + x1] * fx;
            let bottom = data[y1 * width + x0] * (1.0 - fx) + data[y1 * width + x1] * fx;
            out.push(top * (1.0 - fy) + bottom * fy);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn same_size_is_unchanged_and_flat_stays_flat() {
        let mut img = RgbaImage::new(7, 5);
        for (i, v) in img.data.iter_mut().enumerate() { *v = (i * 13 % 256) as u8; }
        let same = pillow_bicubic_rgb(&img, 7, 5);
        assert_eq!(same, img.data.chunks_exact(4).flat_map(|p| [p[0], p[1], p[2]]).collect::<Vec<_>>());
        let flat = RgbaImage::filled(33, 21, [90, 140, 200, 255]);
        let big = pillow_bicubic_rgb(&flat, 64, 64);
        assert!(big.chunks_exact(3).all(|p| p == [90, 140, 200]));
    }

    #[test]
    fn lanczos_matches_pillow() {
        // Values from Pillow: Image.fromarray(a).resize(size, Image.LANCZOS) for the 9 × 6 picture below.
        let mut img = RgbaImage::new(9, 6);
        for i in 0..54 { for c in 0..3 { img.data[i * 4 + c] = ((i * 13 + c * 7) % 256) as u8; } }
        let small = pillow_rgb(&img, 4, 3, Filter::Lanczos);
        assert_eq!(small, [78, 85, 75, 79, 90, 94, 116, 123, 131, 144, 151, 158, 175, 183, 140, 101, 93, 92, 101, 108,
                           117, 133, 140, 147, 145, 154, 170, 156, 110, 118, 86, 90, 97, 122, 130, 137]);
        let big = pillow_rgb(&img, 15, 11, Filter::Lanczos);
        let sum: u64 = big.iter().map(|&v| v as u64).sum();
        let weighted: u64 = big.iter().enumerate().map(|(i, &v)| i as u64 * v as u64).sum::<u64>() % 1_000_003;
        assert_eq!((sum, weighted), (58857, 445242));
    }

    #[test]
    fn bilinear_matches_pytorch_on_a_small_case() {
        // F.interpolate([[0, 1], [2, 3]], size=(4, 4), bilinear, align_corners=False) first row:
        // [0, 0.25, 0.75, 1].
        let out = bilinear(&[0.0, 1.0, 2.0, 3.0], 2, 2, 4, 4);
        assert_eq!(&out[0..4], &[0.0, 0.25, 0.75, 1.0]);
        assert_eq!(&out[12..16], &[2.0, 2.25, 2.75, 3.0]);
    }
}
