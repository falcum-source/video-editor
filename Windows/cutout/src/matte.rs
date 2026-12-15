use crate::blur;

/// How finely a saved matte keeps coverage. 8 bits is enough for most cutouts; 16 keeps very soft edges (motion
/// blur, fine hair over a long feather) free of banding.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Precision { Bits8, Bits16 }

impl Precision {
    pub fn bits(self) -> u16 { match self { Precision::Bits8 => 8, Precision::Bits16 => 16 } }
    pub fn from_bits(bits: u16) -> Option<Precision> {
        match bits { 8 => Some(Precision::Bits8), 16 => Some(Precision::Bits16), _ => None }
    }
    pub fn bytes_per_sample(self) -> usize { self.bits() as usize / 8 }
}

/// How much of each pixel belongs to the subject, rows top to bottom in the source's *displayed* orientation (as
/// the picture is shown, after its rotation flag). Values are kept as 0…65535 whatever the precision; an 8-bit
/// matte holds only multiples of 257, so it reads and writes back exactly.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Matte {
    pub width: u32,
    pub height: u32,
    pub precision: Precision,
    pub values: Vec<u16>,
}

impl Matte {
    pub fn empty(width: u32, height: u32, precision: Precision) -> Matte {
        Matte { width, height, precision, values: vec![0; width as usize * height as usize] }
    }

    /// From 8-bit coverage (0…255), as a grayscale picture holds it.
    pub fn from_gray8(width: u32, height: u32, gray: &[u8]) -> Matte {
        assert_eq!(gray.len(), width as usize * height as usize);
        Matte { width, height, precision: Precision::Bits8, values: gray.iter().map(|&g| g as u16 * 257).collect() }
    }

    /// From coverage 0…1 (clamped), rounded to the precision.
    pub fn from_coverage(width: u32, height: u32, precision: Precision, coverage: &[f32]) -> Matte {
        assert_eq!(coverage.len(), width as usize * height as usize);
        let values = coverage.iter().map(|&c| quantize(c, precision)).collect();
        Matte { width, height, precision, values }
    }

    pub fn at(&self, x: u32, y: u32) -> f32 { self.values[y as usize * self.width as usize + x as usize] as f32 / 65535.0 }

    pub fn coverage(&self) -> Vec<f32> { self.values.iter().map(|&v| v as f32 / 65535.0).collect() }

    pub fn bytes(&self) -> usize { self.values.len() * 2 }

    /// Coverage at a point given as a fraction of the width and height (0…1 each; pixel centres at (i + 0.5) / n),
    /// bilinear between pixel centres, edges clamped.
    pub fn sample(&self, u: f32, v: f32) -> f32 {
        if self.width == 0 || self.height == 0 { return 0.0; }
        let x = (u * self.width as f32 - 0.5).clamp(0.0, (self.width - 1) as f32);
        let y = (v * self.height as f32 - 0.5).clamp(0.0, (self.height - 1) as f32);
        let (x0, y0) = (x.floor() as u32, y.floor() as u32);
        let (x1, y1) = ((x0 + 1).min(self.width - 1), (y0 + 1).min(self.height - 1));
        let (fx, fy) = (x - x0 as f32, y - y0 as f32);
        let top = self.at(x0, y0) * (1.0 - fx) + self.at(x1, y0) * fx;
        let bottom = self.at(x0, y1) * (1.0 - fx) + self.at(x1, y1) * fx;
        top * (1.0 - fy) + bottom * fy
    }

    /// Coverage resampled to another size, as floats (for compositing). Shrinking by more than half averages the
    /// pixels each output pixel covers, so thin hair isn't lost or aliased in a small preview.
    pub fn coverage_at_size(&self, width: u32, height: u32) -> Vec<f32> {
        if width == self.width && height == self.height { return self.coverage(); }
        let shrink_x = self.width as f32 / width.max(1) as f32;
        let shrink_y = self.height as f32 / height.max(1) as f32;
        let mut out = Vec::with_capacity(width as usize * height as usize);
        if shrink_x >= 2.0 || shrink_y >= 2.0 {
            for y in 0..height {
                let (sy0, sy1) = span(y, shrink_y, self.height);
                for x in 0..width {
                    let (sx0, sx1) = span(x, shrink_x, self.width);
                    let mut sum = 0u64;
                    for sy in sy0..sy1 {
                        let row = sy as usize * self.width as usize;
                        for sx in sx0..sx1 { sum += self.values[row + sx as usize] as u64; }
                    }
                    let n = ((sy1 - sy0) * (sx1 - sx0)).max(1) as u64;
                    out.push(sum as f32 / n as f32 / 65535.0);
                }
            }
        } else {
            for y in 0..height {
                let v = (y as f32 + 0.5) / height as f32;
                for x in 0..width { out.push(self.sample((x as f32 + 0.5) / width as f32, v)); }
            }
        }
        out
    }

    /// A smaller copy for the preview while something is being dragged: the longest side at most `longest`.
    pub fn reduced(&self, longest: u32) -> Matte {
        let side = self.width.max(self.height);
        if side <= longest || longest == 0 { return self.clone(); }
        let w = ((self.width as u64 * longest as u64 + side as u64 / 2) / side as u64).max(1) as u32;
        let h = ((self.height as u64 * longest as u64 + side as u64 / 2) / side as u64).max(1) as u32;
        Matte::from_coverage(w, h, self.precision, &self.coverage_at_size(w, h))
    }

    /// The matte with its edge softened: a Gaussian blur of `sigma` pixels.
    pub fn feathered(&self, sigma: f32) -> Matte {
        let mut c = self.coverage();
        blur::gaussian(&mut c, self.width as usize, self.height as usize, 1, sigma);
        Matte::from_coverage(self.width, self.height, self.precision, &c)
    }
}

pub(crate) fn quantize(c: f32, precision: Precision) -> u16 {
    let c = if c.is_finite() { c.clamp(0.0, 1.0) } else { 0.0 };
    match precision {
        Precision::Bits8 => (c * 255.0).round() as u16 * 257,
        Precision::Bits16 => (c * 65535.0).round() as u16,
    }
}

/// The source pixels [start, end) an output pixel covers when shrinking by `factor`.
fn span(i: u32, factor: f32, limit: u32) -> (u32, u32) {
    let start = ((i as f32 * factor).floor() as u32).min(limit.saturating_sub(1));
    let end = (((i + 1) as f32 * factor).ceil() as u32).clamp(start + 1, limit);
    (start, end)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eight_bit_values_round_trip() {
        let gray: Vec<u8> = (0..=255).collect();
        let m = Matte::from_gray8(16, 16, &gray);
        let back = Matte::from_coverage(16, 16, Precision::Bits8, &m.coverage());
        assert_eq!(m, back);
    }

    #[test]
    fn reduced_keeps_thin_lines_as_partial_coverage() {
        // A one-pixel line in a 64×64 matte shrunk 4 times stays visible at about a quarter.
        let mut m = Matte::empty(64, 64, Precision::Bits16);
        for y in 0..64 { m.values[y * 64 + 33] = 65535; }
        let small = m.reduced(16);
        assert_eq!((small.width, small.height), (16, 16));
        let col: Vec<f32> = (0..16).map(|x| small.at(x, 8)).collect();
        assert!((col[8] - 0.25).abs() < 0.01, "{col:?}");
        assert!(col.iter().enumerate().all(|(x, &v)| x == 8 || v == 0.0));
    }

    #[test]
    fn sample_is_exact_at_pixel_centres() {
        let m = Matte::from_gray8(2, 1, &[0, 255]);
        assert_eq!(m.sample(0.25, 0.5), 0.0);
        assert_eq!(m.sample(0.75, 0.5), 1.0);
        assert!((m.sample(0.5, 0.5) - 0.5).abs() < 1e-6);
    }
}
