//! The export's 8-bit pictures: what the decoders give (turned the right way up) and the finished frame turned
//! into the NV12 the video encoder takes, split into bands of rows on all the processor's cores. Placing, looks and
//! mixing are the renderer's (src/render), on linear-light pictures.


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

    #[cfg(test)]
    pub fn fill(&mut self, bgra: [u8; 4]) {
        for px in self.bgra.as_chunks_mut::<4>().0 { *px = bgra; }
    }
}

/// How many bands a frame is split into: one per core.
pub fn threads() -> usize { std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(1, 32) }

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

    fn solid(w: u32, h: u32, bgra: [u8; 4]) -> Picture {
        let mut p = Picture::new(w, h);
        p.fill(bgra);
        p
    }
    fn at(p: &Picture, x: usize, y: usize) -> [u8; 4] {
        let i = (y * p.width as usize + x) * 4;
        [p.bgra[i], p.bgra[i + 1], p.bgra[i + 2], p.bgra[i + 3]]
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
