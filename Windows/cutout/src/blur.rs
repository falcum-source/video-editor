//! Gaussian blur of one or more float channels, edges clamped (as Core Image's `clampedToExtent` then blur).
//!
//! Small radii use a true Gaussian kernel. Large ones (background blur reaches a sigma of 100 px or more at 4K) use
//! three box blurs of matched widths, which is within a few percent of a Gaussian and costs the same at any radius.
//! Both are plain arithmetic on f32 in a fixed order, so the result is the same on every machine.

/// Above this sigma, three box blurs take the place of the kernel.
const KERNEL_LIMIT: f32 = 4.0;

/// Blurs `channels` interleaved planes of `width` × `height` in place.
pub fn gaussian(data: &mut [f32], width: usize, height: usize, channels: usize, sigma: f32) {
    if !(sigma > 0.0) || width == 0 || height == 0 { return; }
    assert_eq!(data.len(), width * height * channels);
    if sigma <= KERNEL_LIMIT {
        let kernel = kernel(sigma);
        pass_kernel(data, width, height, channels, &kernel, true);
        pass_kernel(data, width, height, channels, &kernel, false);
    } else {
        for radius in box_radii(sigma) {
            pass_box(data, width, height, channels, radius, true);
            pass_box(data, width, height, channels, radius, false);
        }
    }
}

fn kernel(sigma: f32) -> Vec<f32> {
    let radius = (sigma * 3.0).ceil() as usize;
    let mut k: Vec<f32> = (0..=2 * radius)
        .map(|i| { let x = i as f32 - radius as f32; (-(x * x) / (2.0 * sigma * sigma)).exp() })
        .collect();
    let sum: f32 = k.iter().sum();
    for v in &mut k { *v /= sum; }
    k
}

/// The three box radii whose repeated blur best matches a Gaussian of `sigma` (W. Jarosz, "Fast image convolutions").
fn box_radii(sigma: f32) -> [usize; 3] {
    let n = 3.0f32;
    let ideal = (12.0 * sigma * sigma / n + 1.0).sqrt();
    let mut wl = ideal.floor() as i64;
    if wl % 2 == 0 { wl -= 1; }
    let wu = wl + 2;
    let wlf = wl as f32;
    let m = ((12.0 * sigma * sigma - n * wlf * wlf - 4.0 * n * wlf - 3.0 * n) / (-4.0 * wlf - 4.0)).round() as i64;
    let mut out = [0usize; 3];
    for (i, r) in out.iter_mut().enumerate() {
        let w = if (i as i64) < m { wl } else { wu };
        *r = ((w - 1) / 2).max(0) as usize;
    }
    out
}

fn pass_kernel(data: &mut [f32], width: usize, height: usize, channels: usize, kernel: &[f32], horizontal: bool) {
    let radius = kernel.len() / 2;
    let (lines, length) = if horizontal { (height, width) } else { (width, height) };
    let mut line = vec![0f32; length * channels];
    for l in 0..lines {
        let at = |i: usize| if horizontal { (l * width + i) * channels } else { (i * width + l) * channels };
        for i in 0..length { for c in 0..channels { line[i * channels + c] = data[at(i) + c]; } }
        for i in 0..length {
            for c in 0..channels {
                let mut sum = 0f32;
                for (k, w) in kernel.iter().enumerate() {
                    let j = (i as i64 + k as i64 - radius as i64).clamp(0, length as i64 - 1) as usize;
                    sum += w * line[j * channels + c];
                }
                data[at(i) + c] = sum;
            }
        }
    }
}

fn pass_box(data: &mut [f32], width: usize, height: usize, channels: usize, radius: usize, horizontal: bool) {
    if radius == 0 { return; }
    let (lines, length) = if horizontal { (height, width) } else { (width, height) };
    let span = (2 * radius + 1) as f32;
    let mut line = vec![0f32; length * channels];
    let last = length as i64 - 1;
    for l in 0..lines {
        let at = |i: usize| if horizontal { (l * width + i) * channels } else { (i * width + l) * channels };
        for i in 0..length { for c in 0..channels { line[i * channels + c] = data[at(i) + c]; } }
        let get = |line: &[f32], i: i64, c: usize| line[i.clamp(0, last) as usize * channels + c];
        for c in 0..channels {
            // A running sum, kept in f64 so a long line doesn't drift.
            let mut sum: f64 = (-(radius as i64)..=radius as i64).map(|i| get(&line, i, c) as f64).sum();
            for i in 0..length {
                data[at(i) + c] = (sum / span as f64) as f32;
                let i = i as i64;
                sum += get(&line, i + radius as i64 + 1, c) as f64 - get(&line, i - radius as i64, c) as f64;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_a_flat_picture_and_its_total() {
        for sigma in [0.5f32, 2.0, 9.0, 40.0] {
            let mut flat = vec![0.25f32; 31 * 17];
            gaussian(&mut flat, 31, 17, 1, sigma);
            assert!(flat.iter().all(|v| (v - 0.25).abs() < 1e-5), "sigma {sigma}");
        }
    }

    #[test]
    fn box_approximation_spreads_like_a_gaussian() {
        // One bright pixel in a long line: the blurred spread (its standard deviation) should be about sigma.
        for sigma in [6.0f32, 15.0, 33.0] {
            let n = 801;
            let mut line = vec![0f32; n];
            line[n / 2] = 1.0;
            gaussian(&mut line, n, 1, 1, sigma);
            let total: f32 = line.iter().sum();
            let var: f32 = line.iter().enumerate().map(|(i, v)| v * (i as f32 - (n / 2) as f32).powi(2)).sum::<f32>() / total;
            assert!((total - 1.0).abs() < 1e-3);
            assert!((var.sqrt() - sigma).abs() / sigma < 0.06, "sigma {sigma} got {}", var.sqrt());
        }
    }
}
