//! Drawing the export's frames on the processor: pictures placed, turned, faded and dissolved over each other, then
//! turned into the NV12 the video encoder takes. Every frame is split into bands of rows drawn on all the
//! processor's cores at once; nothing is allocated per pixel.

use super::plan::Affine;
use std::borrow::Cow;

/// Blue, green, red, alpha, 8 bits each, colours already multiplied by alpha; rows top to bottom, no padding.
/// That is the order Windows decodes into, and premultiplied colours blend and resample without dark fringes.
#[derive(Clone, Debug, PartialEq)]
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub bgra: Vec<u8>,
}

impl Picture {
    pub fn new(width: u32, height: u32) -> Picture {
        Picture { width, height, bgra: vec![0; width as usize * height as usize * 4] }
    }

    pub fn fill(&mut self, bgra: [u8; 4]) {
        for px in self.bgra.as_chunks_mut::<4>().0 { *px = bgra; }
    }
}

/// What a frame's transition and fades do to one layer.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Look {
    /// Opacity, fades and dissolves together, 0…1.
    pub strength: f32,
    /// A colour washed over the picture (0 black … 1 white) and how much of it.
    pub dip: Option<(f32, f32)>,
    /// Only the part between these two fractions of the frame's width is drawn.
    pub wipe: Option<(f64, f64)>,
}

/// How many bands a frame is split into: one per core.
pub fn threads() -> usize { std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(1, 32) }

/// Draws `picture` over `canvas`, placed by `m` (picture pixels to canvas pixels). A picture shrunk to less than
/// half its size is halved first, so it is averaged rather than sampled sparsely (which would shimmer).
pub fn draw(canvas: &mut Picture, picture: &Picture, m: &Affine, look: &Look, threads: usize) {
    let mut picture: Cow<Picture> = Cow::Borrowed(picture);
    let mut m = *m;
    loop {
        let (kx, ky) = m.scales();
        if kx.min(ky) >= 0.5 || picture.width < 2 || picture.height < 2 { break; }
        picture = Cow::Owned(halve(&picture));
        m = m.for_smaller(2.0);
    }
    draw_sampled(canvas, &picture, &m, look, threads);
}

fn draw_sampled(canvas: &mut Picture, pic: &Picture, m: &Affine, look: &Look, threads: usize) {
    if look.strength <= 0.001 || pic.width == 0 || pic.height == 0 || canvas.width == 0 { return; }
    let Some(inv) = m.inverse() else { return };
    let (cw, ch) = (canvas.width as f64, canvas.height as f64);
    let (pw, ph) = (pic.width as f64, pic.height as f64);
    // The canvas rectangle the picture covers (plus a pixel for its soft edge), within the canvas and the wipe.
    let corners = [m.apply(0.0, 0.0), m.apply(pw, 0.0), m.apply(0.0, ph), m.apply(pw, ph)];
    let (mut x0, mut x1, mut y0, mut y1) = (f64::MAX, f64::MIN, f64::MAX, f64::MIN);
    for (x, y) in corners {
        x0 = x0.min(x); x1 = x1.max(x); y0 = y0.min(y); y1 = y1.max(y);
    }
    let (mut x0, mut x1) = ((x0 - 1.0).floor().max(0.0), (x1 + 1.0).ceil().min(cw));
    let (y0, y1) = ((y0 - 1.0).floor().max(0.0) as usize, (y1 + 1.0).ceil().min(ch) as usize);
    if let Some((from, to)) = look.wipe {
        x0 = x0.max((from * cw - 0.5).ceil());
        x1 = x1.min((to * cw - 0.5).ceil());
    }
    if x1.is_nan() || x1 <= x0 || y1 <= y0 { return; }
    let (x0, x1) = (x0 as usize, x1 as usize);
    let (kx, ky) = m.scales();
    let job = Job { pic, inv, kx, ky, look: *look, x0, x1 };

    let row_bytes = canvas.width as usize * 4;
    let rows = &mut canvas.bgra[y0 * row_bytes..y1 * row_bytes];
    let n = y1 - y0;
    let bands = if n * (x1 - x0) < 65_536 { 1 } else { threads.clamp(1, n) };
    if bands == 1 {
        job.rows(rows, y0, row_bytes);
        return;
    }
    let per = n.div_ceil(bands);
    std::thread::scope(|scope| {
        for (i, band) in rows.chunks_mut(per * row_bytes).enumerate() {
            let job = &job;
            scope.spawn(move || job.rows(band, y0 + i * per, row_bytes));
        }
    });
}

struct Job<'a> {
    pic: &'a Picture,
    /// Canvas pixels to picture pixels.
    inv: Affine,
    /// Canvas pixels per picture pixel along the picture's width and height (for the soft edge).
    kx: f64,
    ky: f64,
    look: Look,
    x0: usize,
    x1: usize,
}

impl Job<'_> {
    fn rows(&self, band: &mut [u8], first_row: usize, row_bytes: usize) {
        let (pw, ph) = (self.pic.width as f64, self.pic.height as f64);
        let (wmax, hmax) = (pw - 1.0, ph - 1.0);
        let stride = self.pic.width as usize * 4;
        let src = &self.pic.bgra;
        let inv = &self.inv;
        let strength = self.look.strength.clamp(0.0, 1.0);
        let (dip_level, dip) = self.look.dip.map(|(c, a)| (c * 255.0, a.clamp(0.0, 1.0))).unwrap_or((0.0, 0.0));
        for (r, row) in band.chunks_exact_mut(row_bytes).enumerate() {
            let oy = (first_row + r) as f64 + 0.5;
            let ox = self.x0 as f64 + 0.5;
            let mut u = inv.a * ox + inv.b * oy + inv.tx;
            let mut v = inv.c * ox + inv.d * oy + inv.ty;
            for px in row[self.x0 * 4..self.x1 * 4].as_chunks_mut::<4>().0 {
                let (cu, cv) = (u, v);
                u += inv.a;
                v += inv.c;
                // How much of this canvas pixel the picture covers: whole inside, a soft one-pixel edge where it is
                // turned, none outside. An edge on a pixel boundary stays sharp.
                let cover_x = ((cu.min(pw - cu)) * self.kx + 0.5).clamp(0.0, 1.0);
                let cover_y = ((cv.min(ph - cv)) * self.ky + 0.5).clamp(0.0, 1.0);
                let cover = (cover_x * cover_y) as f32;
                if cover <= 0.0 { continue; }
                // Bilinear, between the four nearest picture pixels' centres.
                let fx = (cu - 0.5).clamp(0.0, wmax);
                let fy = (cv - 0.5).clamp(0.0, hmax);
                let (ix, iy) = (fx as usize, fy as usize);
                let (tx, ty) = ((fx - ix as f64) as f32, (fy - iy as f64) as f32);
                let ix1 = if tx > 0.0 { ix + 1 } else { ix };
                let iy1 = if ty > 0.0 { iy + 1 } else { iy };
                let (p00, p10) = (iy * stride + ix * 4, iy * stride + ix1 * 4);
                let (p01, p11) = (iy1 * stride + ix * 4, iy1 * stride + ix1 * 4);
                let mut s = [0f32; 4];
                for (k, out) in s.iter_mut().enumerate() {
                    let top = src[p00 + k] as f32 + (src[p10 + k] as f32 - src[p00 + k] as f32) * tx;
                    let bottom = src[p01 + k] as f32 + (src[p11 + k] as f32 - src[p01 + k] as f32) * tx;
                    *out = top + (bottom - top) * ty;
                }
                if dip > 0.0 {
                    for c in &mut s[..3] { *c = dip_level * dip + *c * (1.0 - dip); }
                    s[3] = 255.0 * dip + s[3] * (1.0 - dip);
                }
                let a = cover * strength;
                let keep = 1.0 - s[3] * a / 255.0;
                for k in 0..4 {
                    px[k] = (s[k] * a + px[k] as f32 * keep + 0.5).min(255.0) as u8;
                }
            }
        }
    }
}

/// The picture at half the size, each pixel the average of four.
pub fn halve(p: &Picture) -> Picture {
    let (w, h) = (p.width as usize, p.height as usize);
    let (nw, nh) = (w.div_ceil(2), h.div_ceil(2));
    let mut out = Picture::new(nw as u32, nh as u32);
    for y in 0..nh {
        let (ya, yb) = (2 * y, (2 * y + 1).min(h - 1));
        for x in 0..nw {
            let (xa, xb) = (2 * x, (2 * x + 1).min(w - 1));
            for k in 0..4 {
                let sum = p.bgra[(ya * w + xa) * 4 + k] as u32 + p.bgra[(ya * w + xb) * 4 + k] as u32
                    + p.bgra[(yb * w + xa) * 4 + k] as u32 + p.bgra[(yb * w + xb) * 4 + k] as u32;
                out.bgra[(y * nw + x) * 4 + k] = ((sum + 2) / 4) as u8;
            }
        }
    }
    out
}

/// Copies a picture into `out` the right way up, by its EXIF orientation (1 as it is, 3 half a turn, 6 a quarter
/// turn clockwise, 8 a quarter turn anticlockwise; 2, 4, 5 and 7 mirrored). `row(y)` gives each source row of
/// `width` BGRA pixels. `opaque` sets every alpha to 255 (decoded video leaves it undefined).
pub fn reorient<'a>(width: usize, height: usize, orientation: u16, opaque: bool, row: impl Fn(usize) -> &'a [u8],
                    out: &mut Picture) {
    let turned = matches!(orientation, 5..=8);
    let (ow, oh) = if turned { (height, width) } else { (width, height) };
    if out.width as usize != ow || out.height as usize != oh || out.bgra.len() != ow * oh * 4 {
        *out = Picture::new(ow as u32, oh as u32);
    }
    let (w1, h1) = (width.saturating_sub(1), height.saturating_sub(1));
    for y in 0..height {
        let src = &row(y)[..width * 4];
        if orientation <= 1 || orientation > 8 {
            out.bgra[y * ow * 4..(y + 1) * ow * 4].copy_from_slice(src);
            if opaque { for px in out.bgra[y * ow * 4..(y + 1) * ow * 4].as_chunks_mut::<4>().0 { px[3] = 255; } }
            continue;
        }
        for x in 0..width {
            let (ox, oy) = match orientation {
                2 => (w1 - x, y),
                3 => (w1 - x, h1 - y),
                4 => (x, h1 - y),
                5 => (y, x),
                6 => (h1 - y, x),
                7 => (h1 - y, w1 - x),
                _ => (y, w1 - x),
            };
            let d = (oy * ow + ox) * 4;
            out.bgra[d..d + 4].copy_from_slice(&src[x * 4..x * 4 + 4]);
            if opaque { out.bgra[d + 3] = 255; }
        }
    }
}

/// The EXIF orientation that turns a picture clockwise by a number of quarter turns.
pub fn quarter_turns(turns: u32) -> u16 {
    match turns % 4 { 1 => 6, 2 => 3, 3 => 8, _ => 1 }
}

/// The canvas as NV12 (a full-size brightness plane, then a half-size plane of colour pairs), BT.709 video range:
/// what every H.264 and HEVC encoder takes. The width and height must be even.
pub fn to_nv12(canvas: &Picture, out: &mut Vec<u8>, threads: usize) {
    let (w, h) = (canvas.width as usize, canvas.height as usize);
    out.resize(w * h * 3 / 2, 0);
    let (luma, chroma) = out.split_at_mut(w * h);
    let pairs = h / 2;
    if pairs == 0 { return; }
    let per = pairs.div_ceil(threads.clamp(1, pairs));
    std::thread::scope(|scope| {
        for (i, (y_band, uv_band)) in luma.chunks_mut(per * 2 * w).zip(chroma.chunks_mut(per * w)).enumerate() {
            scope.spawn(move || {
                for (p, (y_rows, uv_row)) in y_band.chunks_exact_mut(2 * w).zip(uv_band.chunks_exact_mut(w)).enumerate() {
                    let top = (i * per + p) * 2;
                    nv12_pair(&canvas.bgra[top * w * 4..(top + 2) * w * 4], y_rows, uv_row, w);
                }
            });
        }
    });
}

/// Two rows of BGRA into two rows of brightness and one of colour (each colour from the average of 2×2 pixels).
fn nv12_pair(src: &[u8], y_rows: &mut [u8], uv_row: &mut [u8], w: usize) {
    // BT.709 in 8-bit fixed point (×256), video range: brightness 16…235, colour 16…240.
    fn luma(b: i32, g: i32, r: i32) -> u8 { ((47 * r + 157 * g + 16 * b + 128) / 256 + 16).clamp(0, 255) as u8 }
    for x in (0..w).step_by(2) {
        let (mut sb, mut sg, mut sr) = (0i32, 0i32, 0i32);
        for (row, dy) in [(0usize, 0usize), (1, w)] {
            for dx in 0..2 {
                let i = (row * w + x + dx) * 4;
                let (b, g, r) = (src[i] as i32, src[i + 1] as i32, src[i + 2] as i32);
                y_rows[dy + x + dx] = luma(b, g, r);
                sb += b; sg += g; sr += r;
            }
        }
        let (b, g, r) = ((sb + 2) / 4, (sg + 2) / 4, (sr + 2) / 4);
        uv_row[x] = ((-26 * r - 86 * g + 112 * b + 128 * 256 + 128) / 256).clamp(0, 255) as u8;
        uv_row[x + 1] = ((112 * r - 102 * g - 10 * b + 128 * 256 + 128) / 256).clamp(0, 255) as u8;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::plan::placement;
    use editor_core::ClipTransform;

    fn solid(w: u32, h: u32, bgra: [u8; 4]) -> Picture {
        let mut p = Picture::new(w, h);
        p.fill(bgra);
        p
    }
    fn at(p: &Picture, x: usize, y: usize) -> [u8; 4] {
        let i = (y * p.width as usize + x) * 4;
        [p.bgra[i], p.bgra[i + 1], p.bgra[i + 2], p.bgra[i + 3]]
    }
    const PLAIN: Look = Look { strength: 1.0, dip: None, wipe: None };

    #[test]
    fn a_fitted_picture_is_letterboxed_with_sharp_edges() {
        let mut canvas = solid(160, 90, [0, 0, 0, 255]);
        let pic = solid(40, 40, [10, 200, 30, 255]);
        let m = placement((40.0, 40.0), (160.0, 90.0), &ClipTransform::default(), 0.0);
        draw(&mut canvas, &pic, &m, &PLAIN, 4);
        // 90 high, centred: from x = 35 to 125.
        assert_eq!(at(&canvas, 34, 45), [0, 0, 0, 255]);
        assert_eq!(at(&canvas, 35, 45), [10, 200, 30, 255]);
        assert_eq!(at(&canvas, 124, 0), [10, 200, 30, 255]);
        assert_eq!(at(&canvas, 125, 89), [0, 0, 0, 255]);
    }

    #[test]
    fn strength_and_dips_blend() {
        let mut canvas = solid(4, 4, [0, 0, 0, 255]);
        let pic = solid(4, 4, [200, 100, 50, 255]);
        let m = placement((4.0, 4.0), (4.0, 4.0), &ClipTransform::default(), 0.0);
        draw(&mut canvas, &pic, &m, &Look { strength: 0.5, ..PLAIN }, 1);
        assert_eq!(at(&canvas, 1, 1), [100, 50, 25, 255]);
        let mut canvas = solid(4, 4, [0, 0, 0, 255]);
        draw(&mut canvas, &pic, &m, &Look { dip: Some((1.0, 1.0)), ..PLAIN }, 1);
        assert_eq!(at(&canvas, 2, 2), [255, 255, 255, 255]);
        // A half-transparent picture (premultiplied) lets half the canvas through.
        let mut canvas = solid(4, 4, [0, 0, 200, 255]);
        draw(&mut canvas, &solid(4, 4, [100, 0, 0, 128]), &m, &PLAIN, 1);
        assert_eq!(at(&canvas, 0, 0), [100, 0, 100, 255]);
    }

    #[test]
    fn wipes_cut_the_picture() {
        let mut canvas = solid(10, 2, [0, 0, 0, 255]);
        let pic = solid(10, 2, [255, 255, 255, 255]);
        let m = placement((10.0, 2.0), (10.0, 2.0), &ClipTransform::default(), 0.0);
        draw(&mut canvas, &pic, &m, &Look { wipe: Some((0.7, 1.0)), ..PLAIN }, 1);
        assert_eq!(at(&canvas, 6, 0), [0, 0, 0, 255]);
        assert_eq!(at(&canvas, 7, 0), [255, 255, 255, 255]);
        assert_eq!(at(&canvas, 9, 1), [255, 255, 255, 255]);
    }

    #[test]
    fn bands_draw_the_same_as_one() {
        let mut pic = Picture::new(300, 200);
        for (i, b) in pic.bgra.iter_mut().enumerate() { *b = (i * 7 % 251) as u8; }
        let t = ClipTransform { rotation: 17.0, scale: 0.8, x: 0.05, ..ClipTransform::default() };
        let m = placement((300.0, 200.0), (640.0, 360.0), &t, 0.0);
        let mut one = solid(640, 360, [0, 0, 0, 255]);
        let mut many = one.clone();
        draw(&mut one, &pic, &m, &PLAIN, 1);
        draw(&mut many, &pic, &m, &PLAIN, 7);
        assert!(one == many);
    }

    #[test]
    fn halving_and_shrinking() {
        let mut p = Picture::new(3, 2);
        for (i, b) in p.bgra.iter_mut().enumerate() { *b = if (i / 4) % 2 == 0 { 0 } else { 200 }; }
        let h = halve(&p);
        assert_eq!((h.width, h.height), (2, 1));
        assert_eq!(at(&h, 0, 0), [100, 100, 100, 100]);
        // A big picture drawn small is averaged: a fine checkerboard becomes grey.
        let mut checker = Picture::new(64, 64);
        for y in 0..64 { for x in 0..64 {
            let v = if (x + y) % 2 == 0 { 255 } else { 0 };
            checker.bgra[(y * 64 + x) * 4..(y * 64 + x) * 4 + 4].copy_from_slice(&[v, v, v, 255]);
        } }
        let mut canvas = solid(8, 8, [0, 0, 0, 255]);
        let m = placement((64.0, 64.0), (8.0, 8.0), &ClipTransform::default(), 0.0);
        draw(&mut canvas, &checker, &m, &PLAIN, 1);
        let g = at(&canvas, 3, 3)[0];
        assert!((120..=136).contains(&g), "{g}");
    }

    #[test]
    fn orientations() {
        // 2×1: a red pixel, then a blue one.
        let src = [0u8, 0, 255, 0, 255, 0, 0, 0];
        let mut out = Picture::new(1, 1);
        reorient(2, 1, 1, true, |_| &src[..], &mut out);
        assert_eq!(out.bgra, vec![0, 0, 255, 255, 255, 0, 0, 255]);
        // A quarter turn clockwise: red on top.
        reorient(2, 1, quarter_turns(1), true, |_| &src[..], &mut out);
        assert_eq!((out.width, out.height), (1, 2));
        assert_eq!(at(&out, 0, 0), [0, 0, 255, 255]);
        reorient(2, 1, quarter_turns(3), false, |_| &src[..], &mut out);
        assert_eq!(at(&out, 0, 0), [255, 0, 0, 0]);
        reorient(2, 1, 3, false, |_| &src[..], &mut out);
        assert_eq!((out.width, out.height), (2, 1));
        assert_eq!(at(&out, 0, 0), [255, 0, 0, 0]);
        reorient(2, 1, 2, false, |_| &src[..], &mut out);
        assert_eq!(at(&out, 1, 0), [0, 0, 255, 0]);
    }

    #[test]
    fn nv12_levels() {
        let mut out = vec![];
        to_nv12(&solid(4, 4, [255, 255, 255, 255]), &mut out, 3);
        assert_eq!(out.len(), 24);
        assert!(out[..16].iter().all(|&y| y == 235));
        assert!(out[16..].iter().all(|&c| c == 128));
        to_nv12(&solid(4, 4, [0, 0, 0, 255]), &mut out, 2);
        assert!(out[..16].iter().all(|&y| y == 16));
        // Pure red: low brightness, colour pair (Cb below the middle, Cr at the top).
        to_nv12(&solid(2, 2, [0, 0, 255, 255]), &mut out, 1);
        assert_eq!(out[0], 63);
        assert_eq!((out[4], out[5]), (102, 240));
    }
}
