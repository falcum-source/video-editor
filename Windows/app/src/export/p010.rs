//! HDR video read in 10 bits: Media Foundation hands an HDR file's pictures over as P010 (a full-size plane of
//! brightness, then a half-size plane of colour pairs, each value in the top 10 bits of 16), which this turns into
//! the file's own R′G′B′ (still PQ or HLG coded) in 16 bits a channel, so render/hdr.rs reads 1024 levels where 8-bit
//! BGRA would give it 256 (which band in smooth skies).

use super::picture::Picture;

/// One P010 picture's planes: `y(row)` gives `width` brightness values of a row, `uv(row / 2)` its `width` colour
/// values (Cb, Cr pairs).
pub struct P010Rows<Y, C> {
    pub width: usize,
    pub height: usize,
    pub y: Y,
    pub uv: C,
}

/// BT.2020 Y′CbCr, video range (brightness 64…940, colour 64…960), to R′G′B′ 0…65535, row by row, as RGBA with
/// alpha 65535. Colour is read from the nearest pair (P010 has one per 2 × 2 pixels).
pub fn to_rgba16<'a, Y, C>(p: &P010Rows<Y, C>) -> Vec<[u16; 4]>
where Y: Fn(usize) -> &'a [u16], C: Fn(usize) -> &'a [u16] {
    let mut out = Vec::with_capacity(p.width * p.height);
    for row in 0..p.height {
        let (ys, uvs) = ((p.y)(row), (p.uv)(row / 2));
        for (x, &yv) in ys[..p.width].iter().enumerate() {
            let level = |v: u16| (v >> 6) as f32;
            let luma = (level(yv) - 64.0) / 876.0;
            let pair = (x / 2) * 2;
            let cb = (level(uvs[pair]) - 512.0) / 896.0;
            let cr = (level(uvs[pair + 1]) - 512.0) / 896.0;
            let r = luma + 1.4746 * cr;
            let b = luma + 1.8814 * cb;
            let g = (luma - 0.2627 * r - 0.0593 * b) / 0.6780;
            let q = |v: f32| (v.clamp(0.0, 1.0) * 65535.0).round() as u16;
            out.push([q(r), q(g), q(b), 65535]);
        }
    }
    out
}

/// Turns a picture by an EXIF orientation of whole quarter turns (1 as it is, 3 half a turn, 6 a quarter turn
/// clockwise, 8 anticlockwise), as `picture::reorient` does for 8-bit pictures. Gives the new width and height.
pub fn reorient(px: Vec<[u16; 4]>, width: usize, height: usize, orientation: u16) -> (Vec<[u16; 4]>, usize, usize) {
    if !matches!(orientation, 3 | 6 | 8) { return (px, width, height); }
    let turned = orientation != 3;
    let (ow, oh) = if turned { (height, width) } else { (width, height) };
    let mut out = vec![[0u16; 4]; px.len()];
    let (w1, h1) = (width.saturating_sub(1), height.saturating_sub(1));
    for y in 0..height {
        for x in 0..width {
            let (ox, oy) = match orientation { 3 => (w1 - x, h1 - y), 6 => (h1 - y, x), _ => (y, w1 - x) };
            out[oy * ow + ox] = px[y * width + x];
        }
    }
    (out, ow, oh)
}

/// The 16-bit picture as the export's 8-bit `Picture` (BGRA, opaque), which every other step reads, with the 16
/// bits kept in `deep` for the clip's HDR reading.
pub fn into_picture(px: Vec<[u16; 4]>, width: usize, height: usize, out: &mut Picture) {
    out.width = width as u32;
    out.height = height as u32;
    out.bgra.clear();
    out.bgra.reserve(px.len() * 4);
    let byte = |v: u16| ((v as u32 + 128) / 257).min(255) as u8;
    for p in &px { out.bgra.extend_from_slice(&[byte(p[2]), byte(p[1]), byte(p[0]), 255]); }
    out.deep = Some(px.into_iter().flatten().collect());
}

/// Shrinks a 16-bit picture to `dw` × `dh` by averaging the pixels each one covers, as `maths::scale_rgba` does
/// for 8-bit pictures (the preview decodes at its own size).
pub fn shrink(px: &[[u16; 4]], w: usize, h: usize, dw: usize, dh: usize) -> Vec<[u16; 4]> {
    let (dw, dh) = (dw.max(1), dh.max(1));
    let mut out = vec![[0u16; 4]; dw * dh];
    if w == 0 || h == 0 || px.len() < w * h { return out; }
    let cols: Vec<(usize, usize)> = (0..dw).map(|x| {
        let a = x * w / dw;
        (a, ((x + 1) * w / dw).max(a + 1).min(w))
    }).collect();
    for (y, row_out) in out.chunks_mut(dw).enumerate() {
        let y0 = y * h / dh;
        let y1 = ((y + 1) * h / dh).max(y0 + 1).min(h);
        for (o, &(x0, x1)) in row_out.iter_mut().zip(&cols) {
            let mut s = [0u64; 4];
            for row in px[y0 * w..y1 * w].chunks(w) {
                for p in &row[x0..x1] { for c in 0..4 { s[c] += p[c] as u64; } }
            }
            let n = ((x1 - x0) * (y1 - y0)) as u64;
            *o = std::array::from_fn(|c| ((s[c] + n / 2) / n) as u16);
        }
    }
    out
}

/// The 16-bit picture's 8-bit copy, RGBA, opaque.
pub fn to_rgba8(px: &[[u16; 4]]) -> Vec<u8> {
    let byte = |v: u16| ((v as u32 + 128) / 257).min(255) as u8;
    px.iter().flat_map(|p| [byte(p[0]), byte(p[1]), byte(p[2]), 255]).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shrinking_averages_and_keeps_the_fine_steps() {
        // 4 × 2 into 2 × 1: each out pixel is its 2 × 2 block's average, to the 16-bit step.
        let px: Vec<[u16; 4]> = (0..8u16).map(|i| [i * 1000, 64 + i, 65535 - i, 65535]).collect();
        let out = shrink(&px, 4, 2, 2, 1);
        assert_eq!(out, vec![[2500, 67, 65533, 65535], [4500, 69, 65531, 65535]]);
        assert_eq!(shrink(&px, 4, 2, 4, 2), px);
        assert_eq!(to_rgba8(&[[65535, 32768, 0, 65535]]), vec![255, 128, 0, 255]);
    }

    fn p010(v: u16) -> u16 { v << 6 }

    #[test]
    fn levels_become_full_range_rgb() {
        // 2 × 2: black, white, and a grey with no colour; then a red-ish pixel pair.
        let y = [vec![p010(64), p010(940)], vec![p010(502), p010(502)]];
        let uv = [vec![p010(512), p010(512)]];
        let rows = P010Rows { width: 2, height: 2, y: |r: usize| y[r].as_slice(), uv: |r: usize| uv[r].as_slice() };
        let px = to_rgba16(&rows);
        assert_eq!(px[0], [0, 0, 0, 65535]);
        assert_eq!(px[1], [65535, 65535, 65535, 65535]);
        assert!(px[2][0] == px[2][1] && px[2][1] == px[2][2] && (px[2][0] as i32 - 32768).abs() < 64, "{:?}", px[2]);
        // Cr up: red rises, blue stays at the grey.
        let warm = [vec![p010(512), p010(700)]];
        let rows = P010Rows { width: 2, height: 2, y: |r: usize| y[r].as_slice(), uv: |r: usize| warm[r].as_slice() };
        let px = to_rgba16(&rows);
        assert!(px[2][0] > px[2][2] && px[2][2] > px[2][1], "{:?}", px[2]);
    }

    #[test]
    fn turning_and_the_eight_bit_copy() {
        let px: Vec<[u16; 4]> = (0..6).map(|i| [i * 1000, 0, 0, 65535]).collect();
        let (t, w, h) = reorient(px.clone(), 3, 2, 6);
        assert_eq!((w, h), (2, 3));
        // A quarter turn clockwise: the bottom-left pixel (3) comes to the top left.
        assert_eq!(t[0][0], 3000);
        assert_eq!(t[1][0], 0);
        let (same, ..) = reorient(px.clone(), 3, 2, 1);
        assert_eq!(same, px);
        let mut pic = Picture::new(0, 0);
        into_picture(vec![[65535, 32896, 0, 65535]], 1, 1, &mut pic);
        assert_eq!(pic.bgra, vec![0, 128, 255, 255]);
        assert_eq!(pic.deep.as_deref(), Some(&[65535u16, 32896, 0, 65535][..]));
    }
}
