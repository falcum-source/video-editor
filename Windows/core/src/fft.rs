//! A plain radix-2 FFT, as `RadixTwoFFT` in Core/Sources/EditorCore/SpectralDenoise.swift, for the sound analysis
//! (beats, sync). The sums are done in the same order as the Swift one, so both give the same numbers.

/// A real FFT of `size` points (a power of two, at least 4): the real input in the real part of a complex one.
#[derive(Clone, Debug)]
pub struct RadixTwoFft {
    size: usize,
    cosines: Vec<f32>,
    sines: Vec<f32>,
    reversed: Vec<usize>,
    work_re: Vec<f32>,
    work_im: Vec<f32>,
}

impl RadixTwoFft {
    /// `size` is rounded up to a power of two (at least 4).
    pub fn new(size: usize) -> RadixTwoFft {
        let mut n = 4;
        while n < size { n <<= 1; }
        let mut cosines = Vec::with_capacity(n / 2);
        let mut sines = Vec::with_capacity(n / 2);
        for k in 0..n / 2 {
            let a = -2.0 * std::f64::consts::PI * k as f64 / n as f64;
            cosines.push(a.cos() as f32);
            sines.push(a.sin() as f32);
        }
        let bits = n.trailing_zeros();
        let reversed = (0..n)
            .map(|i| {
                let (mut r, mut v) = (0usize, i);
                for _ in 0..bits { r = (r << 1) | (v & 1); v >>= 1; }
                r
            })
            .collect();
        RadixTwoFft { size: n, cosines, sines, reversed, work_re: vec![0.0; n], work_im: vec![0.0; n] }
    }

    pub fn size(&self) -> usize { self.size }

    /// In place on the work arrays; `forward` true for the forward transform (unscaled either way).
    fn transform(&mut self, forward: bool) {
        let n = self.size;
        let (re, im) = (&mut self.work_re, &mut self.work_im);
        let mut length = 2;
        while length <= n {
            let half = length / 2;
            let step = n / length;
            let mut start = 0;
            while start < n {
                for j in 0..half {
                    let wr = self.cosines[j * step];
                    let wi = if forward { self.sines[j * step] } else { -self.sines[j * step] };
                    let a = start + j;
                    let b = a + half;
                    let tr = re[b] * wr - im[b] * wi;
                    let ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
                start += length;
            }
            length <<= 1;
        }
    }

    /// `size` samples → bins 0…size/2 (`size/2 + 1` values each in `re` and `im`), unscaled.
    pub fn forward(&mut self, input: &[f32], re: &mut [f32], im: &mut [f32]) {
        for (&r, &x) in self.reversed.iter().zip(input) {
            self.work_re[r] = x;
            self.work_im[r] = 0.0;
        }
        self.transform(true);
        let bins = self.size / 2 + 1;
        re[..bins].copy_from_slice(&self.work_re[..bins]);
        im[..bins].copy_from_slice(&self.work_im[..bins]);
    }

    /// Bins 0…size/2 → `size` samples, so that `inverse(forward(x)) == x`.
    pub fn inverse(&mut self, re: &[f32], im: &[f32], output: &mut [f32]) {
        // The full spectrum of a real signal: the upper half mirrors the lower, conjugated.
        let n = self.size;
        for k in 0..n {
            let (r, i) = if k <= n / 2 { (re[k], im[k]) } else { (re[n - k], -im[n - k]) };
            self.work_re[self.reversed[k]] = r;
            self.work_im[self.reversed[k]] = i;
        }
        self.work_im[self.reversed[0]] = 0.0;
        self.work_im[self.reversed[n / 2]] = 0.0;
        self.transform(false);
        let scale = 1.0 / n as f32;
        for (o, &v) in output.iter_mut().zip(&self.work_re) { *o = v * scale; }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inverse_undoes_forward_and_a_sine_lands_in_its_bin() {
        let mut fft = RadixTwoFft::new(60);
        assert_eq!(fft.size(), 64);
        let x: Vec<f32> = (0..64).map(|i| (2.0 * std::f32::consts::PI * 5.0 * i as f32 / 64.0).sin()).collect();
        let (mut re, mut im) = (vec![0.0; 33], vec![0.0; 33]);
        fft.forward(&x, &mut re, &mut im);
        assert!((im[5] + 32.0).abs() < 1e-3, "{}", im[5]);
        let mut back = vec![0.0; 64];
        fft.inverse(&re, &im, &mut back);
        for (a, b) in x.iter().zip(&back) { assert!((a - b).abs() < 1e-5); }
    }
}
