//! The picture the renderer works on: linear light, premultiplied RGBA in 32-bit floats, as Core Image's working
//! space is on the iPad. Rows run down. Conversions from and to the 8-bit pictures the decoders and the encoder use,
//! and the ways of reading a picture between its pixels.

use super::color::{encode_255, linear_table, to_linear};
use rayon::prelude::*;

/// Linear, premultiplied RGBA; `px[y * width + x]`, row 0 at the top.
#[derive(Clone, Debug, PartialEq)]
pub struct Image {
    pub width: usize,
    pub height: usize,
    pub px: Vec<[f32; 4]>,
}

/// Rows handed to each thread at a time: big enough that the threads don't fight over work.
pub(crate) const ROWS: usize = 8;

impl Image {
    /// All clear.
    pub fn new(width: usize, height: usize) -> Image { Image { width, height, px: vec![[0.0; 4]; width * height] } }

    #[cfg(test)]
    pub fn filled(width: usize, height: usize, c: [f32; 4]) -> Image { Image { width, height, px: vec![c; width * height] } }

    pub fn is_empty(&self) -> bool { self.width == 0 || self.height == 0 }

    #[inline]
    pub fn at(&self, x: usize, y: usize) -> [f32; 4] { self.px[y * self.width + x] }

    /// The pixel at whole coordinates, the nearest edge pixel outside the picture (Core Image's `clampedToExtent`).
    #[inline]
    pub fn clamped(&self, x: isize, y: isize) -> [f32; 4] {
        let x = x.clamp(0, self.width as isize - 1) as usize;
        let y = y.clamp(0, self.height as isize - 1) as usize;
        self.px[y * self.width + x]
    }

    /// The pixel at whole coordinates, clear outside the picture.
    #[inline]
    pub fn or_clear(&self, x: isize, y: isize) -> [f32; 4] {
        if x < 0 || y < 0 || x >= self.width as isize || y >= self.height as isize { return [0.0; 4]; }
        self.px[y as usize * self.width + x as usize]
    }

    /// Read between pixels (bilinear) at a position where pixel (i, j) covers i…i+1 and j…j+1, so its centre is at
    /// (i + 0.5, j + 0.5). Outside the picture its edge pixels go on.
    #[inline]
    pub fn sample(&self, x: f32, y: f32) -> [f32; 4] { self.bilinear(x, y, Image::clamped) }

    /// As `sample`, clear outside the picture (a placed picture's soft edge).
    #[inline]
    pub fn sample_clear(&self, x: f32, y: f32) -> [f32; 4] { self.bilinear(x, y, Image::or_clear) }

    /// `sample` at a point in Core Image's coordinates (y up from the bottom edge), for kernels ported as they are.
    #[inline]
    pub fn sample_ci(&self, x: f32, y: f32) -> [f32; 4] { self.sample(x, self.height as f32 - y) }

    #[inline]
    fn bilinear(&self, x: f32, y: f32, pick: fn(&Image, isize, isize) -> [f32; 4]) -> [f32; 4] {
        if self.is_empty() || !x.is_finite() || !y.is_finite() { return [0.0; 4]; }
        let (u, v) = (x - 0.5, y - 0.5);
        let (fx, fy) = (u.floor(), v.floor());
        let (tx, ty) = (u - fx, v - fy);
        let (ix, iy) = (fx as isize, fy as isize);
        let a = pick(self, ix, iy);
        let b = pick(self, ix + 1, iy);
        let c = pick(self, ix, iy + 1);
        let d = pick(self, ix + 1, iy + 1);
        std::array::from_fn(|k| {
            let top = a[k] + (b[k] - a[k]) * tx;
            let bottom = c[k] + (d[k] - c[k]) * tx;
            top + (bottom - top) * ty
        })
    }

    /// Every pixel changed by `f(x, y, pixel)`, rows on all cores.
    pub fn map(&mut self, f: impl Fn(usize, usize, [f32; 4]) -> [f32; 4] + Sync) {
        let w = self.width;
        if w == 0 { return; }
        self.px.par_chunks_mut(w * ROWS).enumerate().for_each(|(chunk, rows)| {
            for (i, p) in rows.iter_mut().enumerate() {
                let y = chunk * ROWS + i / w;
                *p = f(i % w, y, *p);
            }
        });
    }

    /// A new picture of the same size whose pixel (x, y) is `f(x, y)`, rows on all cores.
    pub fn generate(width: usize, height: usize, f: impl Fn(usize, usize) -> [f32; 4] + Sync) -> Image {
        let mut out = Image::new(width, height);
        out.map(|x, y, _| f(x, y));
        out
    }

    /// The colours, unpremultiplied, changed by `f`; alpha kept. Fully clear pixels are left alone.
    pub fn map_colour(&mut self, f: impl Fn([f32; 3]) -> [f32; 3] + Sync) {
        self.map(|_, _, p| {
            let a = p[3];
            if a <= 0.0 { return p; }
            let c = f([p[0] / a, p[1] / a, p[2] / a]);
            [c[0] * a, c[1] * a, c[2] * a, a]
        });
    }

    /// Half the size each way (each pixel the mean of four), for drawing a picture much smaller without it shimmering.
    pub fn halved(&self) -> Image {
        let (w, h) = ((self.width / 2).max(1), (self.height / 2).max(1));
        Image::generate(w, h, |x, y| {
            let (x0, y0) = ((2 * x).min(self.width - 1), (2 * y).min(self.height - 1));
            let (x1, y1) = ((2 * x + 1).min(self.width - 1), (2 * y + 1).min(self.height - 1));
            let (a, b, c, d) = (self.at(x0, y0), self.at(x1, y0), self.at(x0, y1), self.at(x1, y1));
            std::array::from_fn(|k| (a[k] + b[k] + c[k] + d[k]) * 0.25)
        })
    }

    /// Rows become columns (for running a pass along columns as fast as along rows).
    pub fn transposed(&self) -> Image {
        Image::generate(self.height, self.width, |x, y| self.at(y, x))
    }

    // MARK: From and to 8-bit pictures

    /// From premultiplied 8-bit BGRA in Rec. 709's curve (what the export's decoders give).
    pub fn from_bgra_premultiplied(width: usize, height: usize, bgra: &[u8]) -> Image {
        Image::from_bytes(width, height, bgra, [2, 1, 0], true)
    }

    /// From straight (not premultiplied) 8-bit RGBA in Rec. 709's curve (what the preview's decoder gives).
    #[allow(dead_code)] // the preview's (process_rgba)
    pub fn from_rgba(width: usize, height: usize, rgba: &[u8]) -> Image {
        Image::from_bytes(width, height, rgba, [0, 1, 2], false)
    }

    /// From opaque 16-bit RGBA in Rec. 709's curve (an HDR video's frame read in 10 bits, export/p010.rs; its HDR
    /// coding is read by render/hdr.rs as for 8-bit pictures).
    pub fn from_rgba16(width: usize, height: usize, rgba: &[u16]) -> Image {
        let mut out = Image::new(width, height);
        if width == 0 || rgba.len() < width * height * 4 { return out; }
        out.px.par_chunks_mut(width * ROWS).zip(rgba.par_chunks(width * 4 * ROWS)).for_each(|(dst, src)| {
            for (d, s) in dst.iter_mut().zip(src.as_chunks::<4>().0) {
                let lin = |v: u16| super::color::to_linear_fast(v as f32 / 65535.0);
                *d = [lin(s[0]), lin(s[1]), lin(s[2]), 1.0];
            }
        });
        out
    }

    fn from_bytes(width: usize, height: usize, bytes: &[u8], order: [usize; 3], premultiplied: bool) -> Image {
        let table = linear_table();
        let mut out = Image::new(width, height);
        if width == 0 || bytes.len() < width * height * 4 { return out; }
        out.px.par_chunks_mut(width * ROWS).zip(bytes.par_chunks(width * 4 * ROWS)).for_each(|(dst, src)| {
            for (d, s) in dst.iter_mut().zip(src.as_chunks::<4>().0) {
                let a8 = s[3];
                if a8 == 255 {
                    *d = [table[s[order[0]] as usize], table[s[order[1]] as usize], table[s[order[2]] as usize], 1.0];
                } else if a8 != 0 {
                    let a = a8 as f32 / 255.0;
                    let lin = |v: u8| if premultiplied { to_linear((v as f32 / 255.0 / a).min(1.0)) } else { table[v as usize] };
                    *d = [lin(s[order[0]]) * a, lin(s[order[1]]) * a, lin(s[order[2]]) * a, a];
                }
            }
        });
        out
    }

    /// To premultiplied 8-bit BGRA in Rec. 709's curve, clamped to 0…1.
    pub fn write_bgra_premultiplied(&self, out: &mut [u8]) { self.write_bytes(out, [2, 1, 0], true) }

    /// To straight 8-bit RGBA in Rec. 709's curve, clamped to 0…1.
    #[allow(dead_code)] // the preview's (process_rgba)
    pub fn write_rgba(&self, out: &mut [u8]) { self.write_bytes(out, [0, 1, 2], false) }

    fn write_bytes(&self, out: &mut [u8], order: [usize; 3], premultiplied: bool) {
        let w = self.width;
        if w == 0 || out.len() < self.px.len() * 4 { return; }
        out[..self.px.len() * 4].par_chunks_mut(w * 4 * ROWS).zip(self.px.par_chunks(w * ROWS)).for_each(|(bytes, px)| {
            for (d, p) in bytes.as_chunks_mut::<4>().0.iter_mut().zip(px) {
                let a = p[3].clamp(0.0, 1.0);
                if a <= 0.0 {
                    d.copy_from_slice(&[0, 0, 0, 0]);
                    continue;
                }
                if a >= 1.0 {
                    for k in 0..3 { d[order[k]] = (encode_255(p[k]) + 0.5) as u8; }
                    d[3] = 255;
                    continue;
                }
                for k in 0..3 {
                    let v = encode_255((p[k] / a).clamp(0.0, 1.0));
                    d[order[k]] = (if premultiplied { v * a } else { v } + 0.5) as u8;
                }
                d[3] = (a * 255.0 + 0.5) as u8;
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eight_bit_round_trips() {
        let bgra: Vec<u8> = vec![0, 128, 255, 255, 10, 20, 30, 128, 0, 0, 0, 0, 255, 255, 255, 255];
        let img = Image::from_bgra_premultiplied(2, 2, &bgra);
        // Opaque mid grey is about 0.2 in linear light.
        assert!((img.at(0, 0)[1] - to_linear(128.0 / 255.0)).abs() < 1e-6);
        assert_eq!(img.at(0, 1), [0.0; 4]);
        let mut back = vec![0u8; 16];
        img.write_bgra_premultiplied(&mut back);
        for (a, b) in bgra.iter().zip(&back) { assert!((*a as i32 - *b as i32).abs() <= 1, "{bgra:?} {back:?}"); }

        let rgba: Vec<u8> = vec![200, 100, 50, 128];
        let img = Image::from_rgba(1, 1, &rgba);
        assert!((img.at(0, 0)[3] - 128.0 / 255.0).abs() < 1e-6);
        let mut back = vec![0u8; 4];
        img.write_rgba(&mut back);
        for (a, b) in rgba.iter().zip(&back) { assert!((*a as i32 - *b as i32).abs() <= 1); }
    }

    #[test]
    fn reading_between_pixels() {
        let mut img = Image::new(2, 1);
        img.px[1] = [1.0; 4];
        // Pixel centres are at 0.5 and 1.5.
        assert_eq!(img.sample(0.5, 0.5), [0.0; 4]);
        assert_eq!(img.sample(1.0, 0.5), [0.5; 4]);
        // Past the edge the edge pixel goes on, or it is clear.
        assert_eq!(img.sample(5.0, -3.0), [1.0; 4]);
        assert_eq!(img.sample_clear(2.0, 0.5), [0.5; 4]);
        // Core Image's y points up.
        let mut tall = Image::new(1, 2);
        tall.px[0] = [1.0; 4];
        assert_eq!(tall.sample_ci(0.5, 1.5), [1.0; 4]);
        assert_eq!(tall.halved().at(0, 0), [0.5; 4]);
        assert_eq!(tall.transposed().at(0, 0), [1.0; 4]);
        assert_eq!(tall.transposed().width, 2);
    }
}
