//! Slow motion's in-between frames: when a clip plays slower than its media's frames, the picture between two of
//! them is made by frame blending (the two mixed) or by optical flow (both moved along the motion between them, to
//! where that moment would have them, then mixed), as the iPad does (`SlowMotion` in TimeRemapRenderer.swift).
//!
//! The motion is found on a small grey copy of the frames (at most `WORK_WIDTH` wide) by block matching in a
//! pyramid: each 8 × 8 block of the first frame looks for its best match in the second, first in the smallest
//! level, then around twice that answer in each larger one, with a 3 × 3 median after each level against stray
//! matches. All of it is in whole numbers, so the card (`gpu::flow`) finds exactly the same motion as this file.
//! Where the frames don't match well enough (a cut, a flash), the frames are blended instead.

use rayon::prelude::*;

/// The grey copy's largest width.
pub const WORK_WIDTH: usize = 480;
/// A block's side, in the grey copy's pixels.
pub const BLOCK: usize = 8;
/// How far a block looks around in the smallest level, and around the larger level's guess in the others.
pub const COARSE_RADIUS: i32 = 4;
pub const FINE_RADIUS: i32 = 2;
/// A match's cost per pixel of movement (sideways plus up and down), so flat areas keep still rather than
/// wander to any equally good match.
pub const LENGTH_COST: i32 = 4;
pub const MAX_LEVELS: usize = 3;
/// The pyramid stops before a level narrower or shorter than this.
const SMALLEST: usize = 32;
/// The average difference per pixel (of 255) the matched blocks may keep; more and the frames are blended.
pub const TRUSTED: f64 = 24.0;

/// How the in-between frame was made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Made { Blended, FlowOnProcessor, FlowOnCard }

impl Made {
    pub fn title(self) -> &'static str {
        match self { Made::Blended => "frame blending", Made::FlowOnProcessor => "optical flow on the processor", Made::FlowOnCard => "optical flow on the graphics card" }
    }
}

/// A grey picture, 0…255 a pixel.
#[derive(Clone, Debug, PartialEq)]
pub struct Luma { pub w: usize, pub h: usize, pub v: Vec<u32> }

impl Luma {
    fn at(&self, x: i32, y: i32) -> i32 {
        let x = x.clamp(0, self.w as i32 - 1) as usize;
        let y = y.clamp(0, self.h as i32 - 1) as usize;
        self.v[y * self.w + x] as i32
    }

    /// Half the size, each pixel the average of four.
    pub fn half(&self) -> Luma {
        let (w, h) = (self.w / 2, self.h / 2);
        let mut v = vec![0; w * h];
        for y in 0..h {
            for x in 0..w {
                let s = self.v[2 * y * self.w + 2 * x] + self.v[2 * y * self.w + 2 * x + 1]
                    + self.v[(2 * y + 1) * self.w + 2 * x] + self.v[(2 * y + 1) * self.w + 2 * x + 1];
                v[y * w + x] = (s + 2) / 4;
            }
        }
        Luma { w, h, v }
    }
}

/// How many picture pixels make one grey pixel each way.
pub fn work_step(width: usize) -> usize { width.div_ceil(WORK_WIDTH).max(1) }

/// The grey copy of a BGRA picture (premultiplied; the alpha is left out), each pixel the average of a
/// `step` × `step` square.
pub fn luma_bgra(bgra: &[u8], width: usize, height: usize, step: usize) -> Luma {
    let (w, h) = ((width / step).max(1), (height / step).max(1));
    let mut v = vec![0u32; w * h];
    v.par_chunks_mut(w).enumerate().for_each(|(y, row)| {
        for (x, out) in row.iter_mut().enumerate() {
            let mut sum = 0u32;
            let mut n = 0u32;
            for sy in y * step..((y + 1) * step).min(height) {
                for sx in x * step..((x + 1) * step).min(width) {
                    let p = &bgra[(sy * width + sx) * 4..][..4];
                    sum += (19 * p[0] as u32 + 183 * p[1] as u32 + 54 * p[2] as u32 + 128) >> 8;
                    n += 1;
                }
            }
            *out = (sum + n / 2).checked_div(n).unwrap_or(0);
        }
    });
    Luma { w, h, v }
}

/// The grey copy and its smaller levels, largest first.
pub fn pyramid(base: Luma) -> Vec<Luma> {
    let mut levels = vec![base];
    while levels.len() < MAX_LEVELS {
        let last = levels.last().expect("one level");
        if last.w / 2 < SMALLEST || last.h / 2 < SMALLEST { break; }
        let next = last.half();
        levels.push(next);
    }
    levels
}

/// One block's movement from the first frame to the second, in its level's pixels, and the difference left
/// (the sum over the block's 64 pixels). Laid out as the card's `vec4<i32>`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Vector { pub dx: i32, pub dy: i32, pub sad: i32, pub pad: i32 }

/// The movement of every block of a level.
#[derive(Clone, Debug, PartialEq)]
pub struct Field { pub bw: usize, pub bh: usize, pub v: Vec<Vector> }

impl Field {
    pub fn zero(bw: usize, bh: usize) -> Field { Field { bw, bh, v: vec![Vector::default(); bw * bh] } }

    fn get(&self, bx: usize, by: usize) -> Vector { self.v[by.min(self.bh - 1) * self.bw + bx.min(self.bw - 1)] }

    /// The average difference per pixel the matches left: how well the frames match.
    pub fn mean_difference(&self) -> f64 {
        if self.v.is_empty() { return 0.0; }
        self.v.iter().map(|v| v.sad as f64).sum::<f64>() / (self.v.len() * BLOCK * BLOCK) as f64
    }
}

/// The blocks of a level, each way.
pub fn blocks(l: &Luma) -> (usize, usize) { (l.w.div_ceil(BLOCK), l.h.div_ceil(BLOCK)) }

/// Each block's best match within `radius` of twice the smaller level's answer (`prior`), or of no movement.
/// Ties go to the first found, row by row from the top left (as on the card).
pub fn search(a: &Luma, b: &Luma, prior: Option<&Field>, radius: i32) -> Field {
    let (bw, bh) = blocks(a);
    let mut v = vec![Vector::default(); bw * bh];
    v.par_chunks_mut(bw).enumerate().for_each(|(by, row)| {
        for (bx, out) in row.iter_mut().enumerate() {
            let p = prior.map_or(Vector::default(), |f| f.get(bx / 2, by / 2));
            let (px, py) = (p.dx * 2, p.dy * 2);
            let (x0, y0) = ((bx * BLOCK) as i32, (by * BLOCK) as i32);
            let mut best = Vector { dx: 0, dy: 0, sad: 0, pad: i32::MAX };
            for oy in -radius..=radius {
                for ox in -radius..=radius {
                    let (dx, dy) = (px + ox, py + oy);
                    let mut sad = 0;
                    for j in 0..BLOCK as i32 {
                        for i in 0..BLOCK as i32 {
                            sad += (a.at(x0 + i, y0 + j) - b.at(x0 + i + dx, y0 + j + dy)).abs();
                        }
                    }
                    let cost = sad + LENGTH_COST * (dx.abs() + dy.abs());
                    if cost < best.pad { best = Vector { dx, dy, sad, pad: cost }; }
                }
            }
            best.pad = 0;
            *out = best;
        }
    });
    Field { bw, bh, v }
}

/// Each block's movement the median of its 3 × 3 neighbourhood's (each way on its own); its difference kept.
pub fn median(f: &Field) -> Field {
    let mut v = f.v.clone();
    for by in 0..f.bh {
        for bx in 0..f.bw {
            let mut xs = [0i32; 9];
            let mut ys = [0i32; 9];
            let mut n = 0;
            for j in -1i32..=1 {
                for i in -1i32..=1 {
                    let x = (bx as i32 + i).clamp(0, f.bw as i32 - 1) as usize;
                    let y = (by as i32 + j).clamp(0, f.bh as i32 - 1) as usize;
                    let q = f.v[y * f.bw + x];
                    xs[n] = q.dx;
                    ys[n] = q.dy;
                    n += 1;
                }
            }
            xs.sort_unstable();
            ys.sort_unstable();
            let c = &mut v[by * f.bw + bx];
            c.dx = xs[4];
            c.dy = ys[4];
        }
    }
    Field { bw: f.bw, bh: f.bh, v }
}

/// The movement from the first frame to the second, for the largest level's blocks.
pub fn flow(a: &[Luma], b: &[Luma]) -> Field {
    let mut field: Option<Field> = None;
    for level in (0..a.len()).rev() {
        let radius = if field.is_none() { COARSE_RADIUS } else { FINE_RADIUS };
        let found = search(&a[level], &b[level], field.as_ref(), radius);
        // Only the largest level is smoothed: in the smaller ones a block covers so much that a median would
        // wipe out anything moving that is smaller than two blocks.
        field = Some(if level == 0 { median(&found) } else { found });
    }
    field.expect("at least one level")
}

/// The field's movement at a picture pixel, in picture pixels: the blocks' movements (at their middles) mixed
/// by distance. `step`: picture pixels per grey pixel.
pub fn vector_at(f: &Field, step: f32, x: f32, y: f32) -> (f32, f32) {
    let half = BLOCK as f32 / 2.0;
    let u = (((x + 0.5) / step - half) / BLOCK as f32).clamp(0.0, (f.bw - 1) as f32);
    let v = (((y + 0.5) / step - half) / BLOCK as f32).clamp(0.0, (f.bh - 1) as f32);
    let (i0, j0) = (u.floor() as usize, v.floor() as usize);
    let (i1, j1) = ((i0 + 1).min(f.bw - 1), (j0 + 1).min(f.bh - 1));
    let (tu, tv) = (u - i0 as f32, v - j0 as f32);
    let at = |i: usize, j: usize| { let q = f.v[j * f.bw + i]; (q.dx as f32, q.dy as f32) };
    let (a, b, c, d) = (at(i0, j0), at(i1, j0), at(i0, j1), at(i1, j1));
    let top = (a.0 + (b.0 - a.0) * tu, a.1 + (b.1 - a.1) * tu);
    let bottom = (c.0 + (d.0 - c.0) * tu, c.1 + (d.1 - c.1) * tu);
    ((top.0 + (bottom.0 - top.0) * tv) * step, (top.1 + (bottom.1 - top.1) * tv) * step)
}

/// A pixel's 4 values at a point between pixels (pixel middles at whole numbers), mixed from the 4 nearest.
fn sample<T: Copy>(px: &[T], w: usize, h: usize, x: f32, y: f32, value: impl Fn(T) -> f32) -> [f32; 4] {
    let x = x.clamp(0.0, (w - 1) as f32);
    let y = y.clamp(0.0, (h - 1) as f32);
    let (x0, y0) = (x.floor() as usize, y.floor() as usize);
    let (x1, y1) = ((x0 + 1).min(w - 1), (y0 + 1).min(h - 1));
    let (tx, ty) = (x - x0 as f32, y - y0 as f32);
    let mut out = [0.0; 4];
    for (c, o) in out.iter_mut().enumerate() {
        let p = |xx: usize, yy: usize| value(px[(yy * w + xx) * 4 + c]);
        let top = p(x0, y0) + (p(x1, y0) - p(x0, y0)) * tx;
        let bottom = p(x0, y1) + (p(x1, y1) - p(x0, y1)) * tx;
        *o = top + (bottom - top) * ty;
    }
    out
}

/// The moment `mix` of the way from `a` to `b` (4 values a pixel): each frame moved along `field` (None: still,
/// which is frame blending) to that moment, then mixed.
#[allow(clippy::too_many_arguments)]
pub fn warp<T: Copy + Send + Sync + Default>(a: &[T], b: &[T], w: usize, h: usize, field: Option<(&Field, f32)>, mix: f32,
                                             value: impl Fn(T) -> f32 + Sync, back: impl Fn(f32) -> T + Sync) -> Vec<T> {
    let mut out = vec![T::default(); w * h * 4];
    out.par_chunks_mut(w * 4).enumerate().for_each(|(y, row)| {
        for x in 0..w {
            let (vx, vy) = field.map_or((0.0, 0.0), |(f, step)| vector_at(f, step, x as f32, y as f32));
            let (fx, fy) = (x as f32, y as f32);
            let pa = sample(a, w, h, fx - mix * vx, fy - mix * vy, &value);
            let pb = sample(b, w, h, fx + (1.0 - mix) * vx, fy + (1.0 - mix) * vy, &value);
            for c in 0..4 { row[x * 4 + c] = back(pa[c] + (pb[c] - pa[c]) * mix); }
        }
    });
    out
}

pub fn byte(v: f32) -> u8 { (v + 0.5).floor().clamp(0.0, 255.0) as u8 }
pub fn word(v: f32) -> u16 { (v + 0.5).floor().clamp(0.0, 65535.0) as u16 }

/// The motion between two BGRA frames, in the grey copy's blocks, and the grey copy's step; None when the
/// frames don't match well enough to move them (they are blended then).
pub fn motion(a: &[u8], b: &[u8], w: usize, h: usize) -> Option<(Field, usize)> {
    let step = work_step(w);
    let (pa, pb) = (pyramid(luma_bgra(a, w, h, step)), pyramid(luma_bgra(b, w, h, step)));
    let field = flow(&pa, &pb);
    (field.mean_difference() <= TRUSTED).then_some((field, step))
}

/// The in-between BGRA frame on the processor: by optical flow when `flow` (and the frames match), else blended.
pub fn in_between_bgra(a: &[u8], b: &[u8], w: usize, h: usize, mix: f32, flow: bool) -> (Vec<u8>, Made) {
    let found = if flow { motion(a, b, w, h) } else { None };
    let made = if found.is_some() { Made::FlowOnProcessor } else { Made::Blended };
    let field = found.as_ref().map(|(f, s)| (f, *s as f32));
    (warp(a, b, w, h, field, mix, |v: u8| v as f32, byte), made)
}

/// The same for a 16-bit picture (an HDR frame's `deep` copy), moved by the motion found in its 8-bit copy.
pub fn in_between_deep(a: &[u16], b: &[u16], w: usize, h: usize, mix: f32, field: Option<(&Field, usize)>) -> Vec<u16> {
    warp(a, b, w, h, field.map(|(f, s)| (f, s as f32)), mix, |v: u16| v as f32, word)
}

/// Motion blur along the movement inside the picture (`flowBlur` on the iPad): each pixel averaged along its
/// motion vector, centred on itself. `scale` turns a vector of the measured motion (one media frame) into the
/// shutter's travel; a smear is at most `max_len` pixels, in one read every 1.5 pixels, at most `max_taps`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Smear { pub scale: f32, pub max_len: f32, pub max_taps: u32 }

impl Smear {
    /// The iPad's numbers: at most 15 % of the picture's longer side, 16 reads (32 at quality 3).
    pub fn new(scale: f32, w: usize, h: usize, quality: u32) -> Smear {
        Smear { scale, max_len: w.max(h) as f32 * 0.15, max_taps: if quality >= 3 { 32 } else { 16 } }
    }

    /// A pixel's smear: its vector and how many reads (1: none).
    pub fn of(&self, v: (f32, f32)) -> ((f32, f32), u32) {
        let (mut x, mut y) = (v.0 * self.scale, v.1 * self.scale);
        let len = (x * x + y * y).sqrt();
        if len > self.max_len { let k = self.max_len / len; x *= k; y *= k; }
        let len = len.min(self.max_len);
        ((x, y), ((len / 1.5).ceil() as u32).clamp(1, self.max_taps.max(1)))
    }
}

/// The grey copy's step for motion blur: at most `WORK_WIDTH` wide (a quarter of 1080p, as the iPad's quality 2),
/// twice that for quality 3 (half of 1080p). A small picture (the preview while playing) keeps its detail.
pub fn blur_step(width: usize, quality: u32) -> usize {
    if quality >= 3 { width.div_ceil(2 * WORK_WIDTH).max(1) } else { work_step(width) }
}

/// The motion from frame `a` to frame `b` (BGRA) measured with the grey copy at `step`; None when they don't match
/// well enough (a cut, a flash).
pub fn motion_at(a: &[u8], b: &[u8], w: usize, h: usize, step: usize) -> Option<(Field, usize)> {
    let (pa, pb) = (pyramid(luma_bgra(a, w, h, step)), pyramid(luma_bgra(b, w, h, step)));
    let field = flow(&pa, &pb);
    (field.mean_difference() <= TRUSTED).then_some((field, step))
}

/// A picture (4 values a pixel) smeared along `field` (`Smear`).
pub fn smear<T: Copy + Send + Sync + Default>(px: &[T], w: usize, h: usize, field: (&Field, f32), s: Smear,
                                              value: impl Fn(T) -> f32 + Sync, back: impl Fn(f32) -> T + Sync) -> Vec<T> {
    let mut out = vec![T::default(); w * h * 4];
    out.par_chunks_mut(w * 4).enumerate().for_each(|(y, row)| {
        for x in 0..w {
            let ((vx, vy), taps) = s.of(vector_at(field.0, field.1, x as f32, y as f32));
            if taps <= 1 {
                row[x * 4..x * 4 + 4].copy_from_slice(&px[(y * w + x) * 4..(y * w + x) * 4 + 4]);
                continue;
            }
            let mut sum = [0.0f32; 4];
            for i in 0..taps {
                let t = (i as f32 + 0.5) / taps as f32 - 0.5;
                let p = sample(px, w, h, x as f32 + vx * t, y as f32 + vy * t, &value);
                for c in 0..4 { sum[c] += p[c]; }
            }
            for c in 0..4 { row[x * 4 + c] = back(sum[c] / taps as f32); }
        }
    });
    out
}

/// A test frame (for the tests and the self-test): a grey textured background, and a bright checked square `side` wide with its left edge at
/// `left`, in BGRA.
pub fn pattern(w: usize, h: usize, left: usize, top: usize, side: usize) -> Vec<u8> {
    let mut px = vec![0u8; w * h * 4];
    for y in 0..h {
        for x in 0..w {
            // Low, uneven texture, the same in both frames: the background keeps still.
            let n = ((x * 7919 + y * 104729) ^ (x * y * 31)) % 41;
            let mut v = 60 + n as u8;
            if (left..left + side).contains(&x) && (top..top + side).contains(&y) {
                v = if ((x - left) / 4 + (y - top) / 4).is_multiple_of(2) { 255 } else { 205 };
            }
            px[(y * w + x) * 4..][..4].copy_from_slice(&[v, v, v, 255]);
        }
    }
    px
}

/// The middle of the bright pixels (> 180) along x, and how many there are.
pub fn bright(px: &[u8], w: usize) -> (f64, usize) {
    let (mut sum, mut n) = (0.0, 0);
    for (i, p) in px.chunks(4).enumerate() {
        if p[1] > 180 { sum += (i % w) as f64; n += 1; }
    }
    (if n > 0 { sum / n as f64 } else { -1.0 }, n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_square_is_found_moving() {
        let (w, h) = (320, 180);
        let (a, b) = (pattern(w, h, 100, 70, 32), pattern(w, h, 116, 70, 32));
        let (field, step) = motion(&a, &b, w, h).expect("the frames match");
        assert_eq!(step, 1);
        let (vx, vy) = vector_at(&field, 1.0, 116.0, 86.0);
        assert!((vx - 16.0).abs() < 0.5 && vy.abs() < 0.5, "{vx} {vy}");
        // Far from the square, the background keeps still.
        assert_eq!(vector_at(&field, 1.0, 20.0, 20.0), (0.0, 0.0));
    }

    #[test]
    fn the_in_between_frame_lands_between_the_two() {
        let (w, h) = (320, 180);
        let (a, b) = (pattern(w, h, 100, 70, 32), pattern(w, h, 116, 70, 32));
        let (mid, made) = in_between_bgra(&a, &b, w, h, 0.5, true);
        assert_eq!(made, Made::FlowOnProcessor);
        let (x, n) = bright(&mid, w);
        assert!((x - 123.5).abs() < 1.0, "square's middle at {x}");
        assert!(n > 32 * 32 * 8 / 10, "one whole square ({n} bright pixels)");
        // Blended, the square is two faint copies, bright only where they overlap (half of it).
        let (mixed, made) = in_between_bgra(&a, &b, w, h, 0.5, false);
        assert_eq!(made, Made::Blended);
        assert!(bright(&mixed, w).1 <= 32 * 32 / 2);
    }

    #[test]
    fn the_self_tests_frame_lands_between_the_two() {
        // As the self-test makes it: 1280 wide, so matched on a grey copy a third the size.
        let (w, h, side) = (1280, 720, 96);
        let (a, b) = (pattern(w, h, 400, 300, side), pattern(w, h, 432, 300, side));
        let (mid, made) = in_between_bgra(&a, &b, w, h, 0.5, true);
        assert_eq!(made, Made::FlowOnProcessor);
        let (x, n) = bright(&mid, w);
        assert!((x - 463.5).abs() < 2.0, "{x}");
        assert!(n >= side * side * 8 / 10, "{n}");
    }

    #[test]
    fn unrelated_frames_are_blended() {
        let (w, h) = (160, 96);
        let a = pattern(w, h, 10, 10, 32);
        let b: Vec<u8> = a.iter().enumerate().map(|(i, v)| if i % 4 == 3 { 255 } else { 255 - v }).collect();
        let (_, made) = in_between_bgra(&a, &b, w, h, 0.5, true);
        assert_eq!(made, Made::Blended);
    }

    #[test]
    fn at_the_ends_the_frames_themselves() {
        let (w, h) = (128, 72);
        let (a, b) = (pattern(w, h, 30, 20, 24), pattern(w, h, 38, 20, 24));
        assert_eq!(in_between_bgra(&a, &b, w, h, 0.0, true).0, a);
        assert_eq!(in_between_bgra(&a, &b, w, h, 1.0, true).0, b);
    }

    #[test]
    fn a_wide_picture_is_matched_on_a_smaller_grey_copy() {
        assert_eq!(work_step(480), 1);
        assert_eq!(work_step(1920), 4);
        assert_eq!(work_step(3840), 8);
        let l = luma_bgra(&[10, 20, 30, 255, 10, 20, 30, 255, 0, 0, 0, 255, 0, 0, 0, 255], 2, 2, 2);
        assert_eq!((l.w, l.h), (1, 1));
        // Two pixels of grey 21 and two of 0: (21 + 21 + 0 + 0 + 2) / 4.
        assert_eq!(l.v[0], 11);
    }
}
