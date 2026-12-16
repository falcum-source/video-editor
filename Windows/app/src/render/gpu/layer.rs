//! One layer's steps on the graphics card, each the twin of a CPU function (named in its comment), with the same
//! thresholds and the same order, so the two give the same pixels.

use super::engine::{Engine, Params, Tex};
use crate::export::plan::Affine;
use crate::render::color::{hue_value, white_balance, CreativeOps, MonotoneCubic, ToneOps};
use crate::render::effects::SubjectMatte;
use crate::render::effects::{crop_rect, hash21, hsb, motion, Affine2};
use crate::render::look::{ColorAdjustment, Effect, EffectKind, Grade, Mask, MaskMode, MaskShape, Secondary};
use crate::render::lut::{CubeLut, LutKind, LutLibrary};
use crate::render::place::Rect;
use editor_core::{Time, TransitionDirection, TransitionKind as K};
use std::sync::Arc;

/// Effects drawn on the processor even when the card draws the rest (none now; the mechanism stays for effects
/// the card can't draw alike). A layer with one of these has its own effects, colour and masks drawn on the
/// processor, then goes on on the card.
pub const CPU_ONLY: [EffectKind; 0] = [];

pub fn needs_cpu(effects: &[Effect]) -> bool { effects.iter().any(|e| e.enabled && CPU_ONLY.contains(&e.kind)) }

/// A picture on the card in the frame: its box (as `place::Placed`).
pub struct Placed { pub tex: Tex, pub bounds: Rect, pub size: (u32, u32) }

impl Placed {
    pub fn fills(&self) -> bool { self.bounds.grown(1.0).contains(&Rect::frame(self.size.0 as usize, self.size.1 as usize)) }
    pub fn area(&self) -> (usize, usize, usize, usize) { self.bounds.pixels(self.size.0 as usize, self.size.1 as usize) }
}

fn area_params(p: Params, at: usize, area: (usize, usize, usize, usize)) -> Params {
    p.i(at, area.0 as i32).i(at + 1, area.1 as i32).i(at + 2, area.2 as i32).i(at + 3, area.3 as i32)
}

// MARK: Blurs (render/blur.rs)

/// `blur::gaussian`; the input is kept.
/// In the preview, blurs wider than this (pixels) are made on a halved picture (`gaussian`).
const FAST_SIGMA: f32 = 3.0;

pub fn gaussian(e: &mut Engine, t: Tex, sigma: f32) -> Tex {
    let size = e.size(t);
    if sigma.is_nan() || sigma < 0.3 { return e.run("copy", Some(t), None, size, Params::new()); }
    if e.fast && sigma > FAST_SIGMA && size.0 >= 32 && size.1 >= 32 {
        // The preview: a large blur's cost grows with its reach, so it is done on a picture halved until the reach
        // is small, then stretched back (close to the exact one; the export keeps that).
        let (mut cur, mut s) = (t, sigma);
        while s > FAST_SIGMA {
            let (w, h) = e.size(cur);
            if w < 16 || h < 16 { break; }
            let half = e.run("halve", Some(cur), None, ((w / 2).max(1), (h / 2).max(1)), Params::new());
            if cur != t { e.release(cur); }
            s /= w as f32 / e.size(half).0 as f32;
            cur = half;
        }
        let blurred = gaussian(e, cur, s);
        if cur != t { e.release(cur); }
        let out = e.run("enlarge", Some(blurred), None, size, Params::new());
        e.release(blurred);
        return out;
    }
    if sigma <= 6.0 {
        let r = (sigma * 3.0).ceil() as i32;
        let weights: Vec<f32> = (-r..=r).map(|i| (-(i * i) as f32 / (2.0 * sigma * sigma)).exp()).collect();
        let total: f32 = weights.iter().sum();
        let weights: Vec<f32> = weights.iter().map(|v| v / total).collect();
        let off = e.push_data(&weights);
        let h = e.run("gauss", Some(t), None, size, Params::new().u(0, 0).i(1, r).u(2, off));
        return e.then("gauss", h, Params::new().u(0, 1).i(1, r).u(2, off));
    }
    // Three boxes along the rows, then three along the columns.
    let radii = box_radii(sigma);
    let mut cur = e.run("box_blur", Some(t), None, size, Params::new().u(0, 0).i(1, radii[0] as i32));
    for (dir, r) in [(0, radii[1]), (0, radii[2]), (1, radii[0]), (1, radii[1]), (1, radii[2])] {
        cur = e.then("box_blur", cur, Params::new().u(0, dir).i(1, r as i32));
    }
    cur
}

/// `blur::box_radii`.
fn box_radii(sigma: f32) -> [usize; 3] {
    let n = 3.0f32;
    let ideal = (12.0 * sigma * sigma / n + 1.0).sqrt();
    let mut wl = ideal.floor() as i32;
    if wl % 2 == 0 { wl -= 1; }
    let wu = wl + 2;
    let m = ((12.0 * sigma * sigma - n * (wl * wl) as f32 - 4.0 * n * wl as f32 - 3.0 * n) / (-4.0 * wl as f32 - 4.0)).round() as i32;
    std::array::from_fn(|i| (((if (i as i32) < m { wl } else { wu }) - 1) / 2).max(0) as usize)
}

/// Two combs of √n reads (`blur::along_line`, `blur::zoom`); the input is given back.
fn combs(e: &mut Engine, t: Tex, entry: &'static str, k: usize, step: f32, a: f32, b: f32) -> Tex {
    let p = |spacing: f32| Params::new().u(0, k as u32).f(1, spacing).f(2, a).f(3, b);
    let first = e.then(entry, t, p(step * k as f32));
    e.then(entry, first, p(step))
}

/// `blur::along_line`; consumes `t`.
pub fn along_line(e: &mut Engine, t: Tex, radius: f32, dx: f32, dy: f32) -> Tex {
    if radius.is_nan() || radius < 0.5 { return t; }
    let n = (2.0 * radius).ceil() as usize + 1;
    let k = (n as f32).sqrt().ceil().max(1.0) as usize;
    let total = k * k;
    let step = 2.0 * radius / (total - 1).max(1) as f32;
    combs(e, t, "comb_line", k, step, dx, dy)
}

/// `blur::zoom`; consumes `t`.
pub fn zoom(e: &mut Engine, t: Tex, centre: (f32, f32), amount: f32) -> Tex {
    if amount.is_nan() || amount < 0.5 { return t; }
    let (w, h) = e.size(t);
    let half_diagonal = 0.5 * (w as f32).hypot(h as f32);
    let share = (amount / half_diagonal).min(1.0);
    let n = amount.ceil() as usize + 1;
    let k = (n as f32).sqrt().ceil().max(1.0) as usize;
    let total = k * k;
    let step = share / (total - 1).max(1) as f32;
    combs(e, t, "comb_zoom", k, step, centre.0, centre.1)
}

/// `blur::spin`; consumes `t`.
pub fn spin(e: &mut Engine, t: Tex, centre: (f32, f32), angle: f32, taps: usize, clear: bool) -> Tex {
    let n = taps.clamp(1, 32) as u32;
    e.then("spin", t, Params::new().u(0, n).f(1, centre.0).f(2, centre.1).b(3, clear).f(4, angle))
}

/// `blur::grow`; consumes `t`.
fn grow(e: &mut Engine, t: Tex, radius: usize) -> Tex {
    if radius == 0 { return t; }
    let rows = e.then("grow", t, Params::new().u(0, 0).i(1, radius as i32));
    e.then("grow", rows, Params::new().u(0, 1).i(1, radius as i32))
}

/// `blur::bloom`; consumes `t`.
pub fn bloom(e: &mut Engine, t: Tex, radius: f32, intensity: f32) -> Tex {
    let blurred = gaussian(e, t, radius);
    let out = e.run("bloom", Some(t), Some(blurred), e.size(t), Params::new().f(0, intensity));
    e.release(t);
    e.release(blurred);
    out
}

/// `Affine2::warp`; consumes `t`.
pub fn warp(e: &mut Engine, t: Tex, m: &Affine2, clear: bool) -> Tex {
    let det = m.a * m.d - m.b * m.c;
    if !det.is_finite() || det.abs() < 1e-12 { return e.then("scale", t, Params::new().f(0, 0.0)); }
    let (ia, ib, ic, id) = (m.d / det, -m.b / det, -m.c / det, m.a / det);
    e.then("warp", t, Params::new().f(0, ia).f(1, ib).f(2, ic).f(3, id).f(4, m.tx).f(5, m.ty).b(6, clear))
}

/// `effects::pixelate`; consumes `t`.
fn pixelate(e: &mut Engine, t: Tex, size: f32, origin: (f32, f32)) -> Tex {
    e.then("pixelate", t, Params::new().f(0, size).f(1, origin.0).f(2, origin.1))
}

/// `effects::glitch`, its random numbers worked out here; consumes `t`.
#[allow(clippy::too_many_arguments)]
pub fn glitch(e: &mut Engine, t: Tex, seed: f32, intensity: f32, block: f32, block_shift: f32, slice_shift: f32, jitter: f32) -> Tex {
    let (w, h) = e.size(t);
    let (wf, hf) = (w as f32, h as f32);
    let band_height = (hf * (0.02 + (0.12 - 0.02) * hash21(3.0, 1.0, seed))).max(4.0);
    // Pixel centres in Core Image's coordinates run from 0.5 to h − 0.5.
    let bands = ((hf - 0.5) / band_height).floor() as usize + 1;
    let mut band_table = Vec::with_capacity(bands * 3);
    for i in 0..bands {
        let band = i as f32;
        band_table.extend([hash21(band, 7.0, seed), hash21(band, 13.0, seed), hash21(band, 41.0, seed)]);
    }
    let b = block.max(1.0);
    let (across, down) = (((wf - 0.5) / b).floor() as usize + 1, ((hf - 0.5) / b).floor() as usize + 1);
    let mut cells = vec![0f32; across * down * 3];
    use rayon::prelude::*;
    cells.par_chunks_mut(across * 3).enumerate().for_each(|(cy, row)| {
        let cy = cy as f32;
        for (cx, c) in row.chunks_exact_mut(3).enumerate() {
            let cx = cx as f32;
            c[0] = hash21(cx, cy, seed + 3.1);
            c[1] = hash21(cx + 17.0, cy + 17.0, seed);
            c[2] = hash21(cx + 29.0, cy + 29.0, seed);
        }
    });
    let bo = e.push_data(&band_table);
    let co = e.push_data(&cells);
    e.then("glitch", t, Params::new().f(0, band_height).f(1, block).f(2, intensity).f(3, slice_shift).f(4, block_shift)
        .f(5, jitter).u(6, bo).u(7, bands as u32).u(8, co).u(9, across as u32).u(10, down as u32))
}

// MARK: Effects (render/effects.rs)

/// Every switched-on effect, in order (`effects::apply_all`); consumes `t`.
pub fn effects(e: &mut Engine, mut t: Tex, effects: &[Effect], pixel_scale: f32, source_time: Time,
               subject: Option<&dyn SubjectMatte>) -> Tex {
    for fx in effects.iter().filter(|f| f.enabled) { t = effect(e, t, fx, pixel_scale, source_time, subject); }
    t
}

fn effect(e: &mut Engine, t: Tex, effect: &Effect, ps: f32, st: Time, subject: Option<&dyn SubjectMatte>) -> Tex {
    let v = |key: &str| effect.value(key, st);
    let px = |key: &str| v(key) as f32 * ps;
    let (wu, hu) = e.size(t);
    let (w, h) = (wu as f32, hu as f32);
    match effect.kind {
        EffectKind::MotionBlur => t,
        EffectKind::RemoveBackground => {
            // Without masks the picture is left as it is, as on the processor.
            let Some(matte) = subject.and_then(|m| m.at(st)) else { return t };
            let (mw, mh) = (matte.width, matte.height);
            if mw == 0 || mh == 0 || matte.values.len() < (mw * mh) as usize { return t; }
            // The saved matte is 16-bit: sent as it is where the card takes 16-bit textures, else rounded to 8 bits.
            let n = (mw * mh) as usize;
            let small = if e.device.features().contains(wgpu::Features::TEXTURE_FORMAT_16BIT_NORM) {
                let bytes: Vec<u8> = matte.values[..n].iter().flat_map(|v| v.to_le_bytes()).collect();
                e.upload((mw, mh), wgpu::TextureFormat::R16Unorm, &bytes, mw * 2)
            } else {
                let mask: Vec<u8> = matte.values[..n].iter().map(|&v| ((v as u32 + 128) / 257) as u8).collect();
                e.upload((mw, mh), wgpu::TextureFormat::R8Unorm, &mask, mw)
            };
            let mut m = e.run("subject_stretch", None, Some(small), (wu, hu), Params::new());
            e.release(small);
            let feather = px("feather");
            if feather >= 0.3 { let soft = gaussian(e, m, feather / 2.0); e.release(m); m = soft; }
            let background = v("background").round() as i32;
            let blur = px("blur");
            let back = (background == 1).then(|| if blur >= 0.3 { gaussian(e, t, blur) } else { t });
            let fill = if background == 2 {
                let c = hsb(v("hue"), v("saturation"), v("brightness"));
                [c[0], c[1], c[2], 1.0]
            } else { [0.0; 4] };
            let out = e.acquire((wu, hu));
            e.pass3("subject_mix", t, m, back, out, Params::new().u(0, back.is_some() as u32)
                .f(1, fill[0]).f(2, fill[1]).f(3, fill[2]).f(4, fill[3]));
            e.release(m);
            if let Some(b) = back.filter(|b| *b != t) { e.release(b); }
            e.release(t);
            out
        }
        EffectKind::Vhs => {
            let seed = crate::render::effects::vhs_seed(st);
            let t = e.then("vhs", t, Params::new().f(0, v("amount") as f32).f(1, v("scanlines") as f32).f(2, v("lines") as f32)
                .f(3, px("bleed")).f(4, v("noise") as f32).u(5, seed));
            // A little softness, as tape had.
            let soft = 0.8 * ps * v("amount") as f32;
            if soft >= 0.3 { let out = gaussian(e, t, soft); e.release(t); out } else { t }
        }
        EffectKind::GaussianBlur => {
            let r = px("radius");
            if r >= 0.3 { let out = gaussian(e, t, r); e.release(t); out } else { t }
        }
        EffectKind::DirectionalBlur => {
            let r = px("radius");
            if r < 0.5 { return t; }
            let (sin, cos) = (v("angle") as f32).to_radians().sin_cos();
            along_line(e, t, r, cos, sin)
        }
        EffectKind::Sharpen => {
            let amount = v("amount") as f32;
            if amount <= 0.001 { return t; }
            let blurred = gaussian(e, t, (2.5 * ps).max(0.5));
            let out = e.run("sharpen", Some(t), Some(blurred), (wu, hu), Params::new().f(0, amount));
            e.release(t);
            e.release(blurred);
            out
        }
        EffectKind::Vignette => {
            let intensity = v("intensity") as f32;
            if intensity <= 0.001 { return t; }
            let reach = (v("radius") as f32).max(0.0001) * 0.5 * w.hypot(h);
            e.then("vignette", t, Params::new().f(0, intensity).f(1, reach))
        }
        EffectKind::Glow => {
            let (intensity, r) = (v("intensity") as f32, px("radius"));
            if intensity > 0.001 && r >= 0.5 { bloom(e, t, r, intensity) } else { t }
        }
        EffectKind::RadiantGlow => radiant_glow(e, t, &crate::render::radiant_glow::Settings::read(effect, st, ps)),
        EffectKind::ChromaKey => {
            let p = Params::new().f(0, (v("hue") / 360.0) as f32).f(1, v("tolerance") as f32).f(2, v("softness") as f32)
                .f(3, v("spill") as f32);
            e.then("chroma_key", t, p)
        }
        EffectKind::FilmGrain => {
            let amount = v("amount") as f32;
            if amount <= 0.001 { return t; }
            let size = v("size") as f32 * ps;
            let mut hsh = (st.0 as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15);
            hsh ^= hsh >> 29;
            let (dx, dy) = ((hsh % 4096) as f32, ((hsh >> 20) % 4096) as f32);
            e.then("grain", t, Params::new().f(0, amount).f(1, size.max(1.0)).f(2, dx).f(3, dy))
        }
        EffectKind::Pixelate => {
            let size = px("size");
            if size >= 1.5 { pixelate(e, t, size, (0.0, h)) } else { t }
        }
        EffectKind::CameraShake => {
            let amount = v("amount");
            if amount <= 0.01 { return t; }
            let (sx, sy, degrees) = motion::shake(st, amount, v("frequency"), v("rotation"), v("seed"));
            let reach = amount as f32 * ps;
            let turn = (v("rotation") as f32).to_radians();
            let smallest = w.min(h);
            let cover = 1.0 + 2.0 * reach / smallest + turn.sin().abs() * (w + h) / smallest;
            let m = Affine2::around((w / 2.0, h / 2.0), cover, (degrees as f32).to_radians())
                .then_move(sx as f32 * ps, sy as f32 * ps);
            warp(e, t, &m, false)
        }
        EffectKind::RgbSplit => {
            let amount = px("amount");
            if amount < 0.3 { return t; }
            let angle = (v("angle") as f32).to_radians();
            e.then("rgb_split", t, Params::new().f(0, amount * angle.cos()).f(1, -amount * angle.sin()))
        }
        EffectKind::Glitch => {
            let intensity = v("intensity") as f32;
            if intensity <= 0.001 { return t; }
            let step = motion::glitch_step(st, v("rate"), v("seed"));
            let seed = (step % 100_003) as f32 / 100.0;
            glitch(e, t, seed, intensity, px("blockSize").max(2.0), px("blockShift") * intensity,
                   px("sliceShift") * intensity, px("colorJitter"))
        }
        EffectKind::ZoomPunch => {
            let scale = |at: Time| 1.0 + effect.value("amount", at) * motion::pulse(at, effect.value("rate", at), effect.value("decay", at));
            let now = scale(st);
            if now <= 1.0005 { return t; }
            let centre = (w / 2.0, h / 2.0);
            let t = warp(e, t, &Affine2::around(centre, now as f32, 0.0), false);
            let before = scale(st - Time::seconds(1.0 / 60.0));
            let speed = (now - before).abs() as f32;
            let amount = (v("blur") as f32 * speed * 0.5 * w.hypot(h)).min(150.0 * ps);
            if amount >= 1.0 { zoom(e, t, centre, amount) } else { t }
        }
        EffectKind::Flash => {
            let k = (v("amount") * motion::pulse(st, v("rate"), v("decay"))) as f32;
            if k <= 0.002 { return t; }
            let t = e.then("flash", t, Params::new().f(0, k));
            let strength = v("bloom") as f32 * k.min(1.5);
            if strength > 0.01 { bloom(e, t, 24.0 * ps, strength) } else { t }
        }
        EffectKind::RadialBlur => {
            let amount = px("amount");
            if amount < 0.5 { return t; }
            let centre = (w / 2.0 + v("centerX") as f32 * w, h / 2.0 + v("centerY") as f32 * h);
            zoom(e, t, centre, amount)
        }
        EffectKind::Mirror => e.then("mirror", t, Params::new().i(0, v("mode").round() as i32)),
        EffectKind::Kaleidoscope => {
            let count = v("segments").round().max(2.0) as f32;
            let start = -(v("angle") as f32).to_radians();
            e.then("kaleidoscope", t, Params::new().f(0, start).f(1, std::f32::consts::TAU / count))
        }
        EffectKind::OutlineGlow => {
            let colour = hsb(v("hue"), v("saturation"), v("brightness"));
            outline(e, t, px("width"), px("glow"), v("intensity") as f32, colour)
        }
        EffectKind::LensDistortion => {
            let (amount, zoom_by) = (v("amount") as f32, v("zoom") as f32);
            if amount.abs() <= 0.001 && (zoom_by - 1.0).abs() <= 0.001 { return t; }
            e.then("lens", t, Params::new().f(0, -amount * 0.5).f(1, zoom_by).f(2, 0.5 * w.hypot(h)))
        }
        EffectKind::Posterize => e.then("posterize", t, Params::new().f(0, v("levels").round().max(2.0) as f32)),
        EffectKind::Invert => {
            let amount = v("amount") as f32;
            if amount > 0.001 { e.then("invert", t, Params::new().f(0, amount)) } else { t }
        }
        EffectKind::Crop => {
            let Some(c) = crop_rect(&v, w, h) else { return t };
            e.then("crop", t, Params::new().f(0, c.left).f(1, c.right).f(2, c.top).f(3, c.bottom).f(4, c.feather))
        }
        EffectKind::Letterbox => {
            let (ratio, opacity) = (v("ratio") as f32, v("opacity") as f32);
            if opacity <= 0.001 { return t; }
            let band = w / ratio;
            if band >= h - 0.5 { return t; }
            e.then("letterbox", t, Params::new().f(0, h / 2.0 - band / 2.0).f(1, h / 2.0 + band / 2.0).f(2, opacity))
        }
    }
}

/// `effects::outline`; consumes `t`.
fn outline(e: &mut Engine, t: Tex, width: f32, glow: f32, intensity: f32, colour: [f32; 3]) -> Tex {
    if intensity <= 0.001 || (width < 0.5 && glow < 0.5) { return t; }
    let (w, h) = e.size(t);
    let pad = (width + glow).ceil() as u32 + 2;
    let padded = e.run("pad", Some(t), None, (w + 2 * pad, h + 2 * pad), Params::new().i(0, pad as i32));
    let grown = if width >= 0.5 { grow(e, padded, width.round().max(1.0) as usize) } else { padded };
    let line = e.then("colourise", grown, Params::new().f(0, colour[0]).f(1, colour[1]).f(2, colour[2]));
    let haze = (glow >= 0.5).then(|| gaussian(e, line, glow / 2.0));
    let under = e.run("outline_under", Some(line), haze, e.size(line),
                      Params::new().f(0, intensity.min(2.0)).f(1, intensity).b(2, haze.is_some()));
    e.release(line);
    if let Some(hz) = haze { e.release(hz); }
    let out = e.run("outline_over", Some(t), Some(under), (w, h), Params::new().i(0, pad as i32));
    e.release(t);
    e.release(under);
    out
}

// MARK: Titles (render/title_motion.rs)

/// `title_motion::animate`: scaled around the words' middle, slid, faded; consumes `t`.
pub fn title_motion(e: &mut Engine, t: Tex, m: &super::TitleMotion) -> Tex {
    if m.opacity <= 0.001 || m.scale <= 0.001 { return e.then("scale", t, Params::new().f(0, 0.0)); }
    if m.centre == (0.0, 0.0) { return t; }
    let (mx, my) = m.centre;
    let k = m.scale;
    // Picture pixel p goes to k·(p − middle) + middle + (0, slide).
    let warp_by = Affine2 { a: k, b: 0.0, c: 0.0, d: k, tx: mx - k * mx, ty: my - k * my + m.offset_y };
    let moved = warp(e, t, &warp_by, true);
    if m.opacity < 1.0 { e.then("scale", moved, Params::new().f(0, m.opacity)) } else { moved }
}

// MARK: HDR (render/hdr.rs)

/// An HDR file's picture read as what it is (`HdrSource::apply`), before anything else; consumes `t`.
pub fn hdr(e: &mut Engine, t: Tex, h: &crate::render::hdr::HdrSource) -> Tex {
    use editor_core::hdr::TransferFunction;
    let transfer = match h.transfer { TransferFunction::Sdr => 0, TransferFunction::Pq => 1, TransferFunction::Hlg => 2 };
    let mut p = Params::new().u(0, transfer).b(1, h.mapping.is_some())
        .f(2, h.mapping.map_or(1.0, |m| m.drawn().knee() as f32));
    for (r, row) in h.to_709.iter().enumerate() {
        for (k, v) in row.iter().enumerate() { p = p.f(4 + r * 4 + k, *v); }
    }
    e.then("hdr_in", t, p)
}

// MARK: Colour (render/color.rs, render::adjust)

const TABLE: usize = 1024;

fn tone_table(points: &[(f64, f64)]) -> Vec<f32> {
    let c = MonotoneCubic::new(points);
    (0..TABLE).map(|i| c.value(i as f64 / (TABLE - 1) as f64) as f32).collect()
}

/// A table's place in the colour pass's numbers: size, domain, and where its values are when it is 1D.
fn lut_params(e: &mut Engine, p: Params, at: usize, table: &Arc<CubeLut>) -> (Params, Option<super::engine::Lut3>) {
    let mut p = p.u(at, table.size as u32);
    for c in 0..3 {
        p = p.f(at + 1 + c, table.domain_min[c]).f(at + 4 + c, table.domain_max[c]);
    }
    if table.kind == LutKind::OneD {
        let off = e.push_data(&table.values);
        return (p.u(at + 7, off), None);
    }
    (p.u(at + 7, u32::MAX), e.lut(table))
}

/// The clip's colour (`render::adjust`); consumes `t`.
pub fn colour(e: &mut Engine, t: Tex, c: &ColorAdjustment, source_time: Time, luts: &LutLibrary, keep_highlights: bool) -> Tex {
    if c.is_identity() { return t; }
    let mut flags = 0u32;
    let mut p = Params::new();
    // The basic correction (`color::Basic`).
    let controls = c.contrast != 1.0 || c.saturation != 1.0;
    if c.exposure != 0.0 { flags |= 1; p = p.f(1, 2f64.powf(c.exposure) as f32); }
    if controls { flags |= 2; p = p.f(2, c.contrast as f32).f(3, c.saturation as f32); }
    if c.temperature != 0.0 || c.tint != 0.0 {
        flags |= 4;
        let m = white_balance(c.temperature, c.tint);
        for (r, row) in m.iter().enumerate() {
            for (k, v) in row.iter().enumerate() { p = p.f(4 + r * 4 + k, *v); }
        }
    }
    // The grade (`color::GradeOps`).
    let (mut l0, mut l1) = (None, None);
    if !c.is_basic_only() {
        let g = &c.grade;
        let mut grade = 0u32;
        if keep_highlights { grade |= 32768; }
        if !g.tone.is_identity() {
            let t = ToneOps::new(&g.tone);
            p = p.u(16, e.push_data(&[t.highlights, t.shadows, t.whites, t.blacks]));
            grade |= 8192;
        }
        if let Some(k) = CreativeOps::new(&g.creative) {
            let mut v = vec![k.vibrance, k.faded_film];
            v.extend(k.shadow);
            v.extend(k.highlight);
            v.push(k.pivot);
            p = p.u(17, e.push_data(&v));
            grade |= 16384;
        }
        if let Some(m) = &g.color_match {
            let table = luts.match_table(m);
            let (q, l) = lut_params(e, p, 48, &table);
            p = q;
            l0 = l;
            grade |= 16;
        }
        if let Some(l) = c.lut.as_ref() {
            let k = l.intensity_at(source_time);
            if k > 0.001 {
                if let Some(table) = luts.table(l) {
                    let (q, lut) = lut_params(e, p, 56, &table);
                    p = q.f(15, if k >= 0.999 { 1.0 } else { k as f32 });
                    l1 = lut;
                    grade |= 32;
                }
            }
        }
        let cv = &g.curves;
        if !cv.is_identity() {
            let mut tables = vec![0f32; TABLE * 9];
            if !cv.luma.is_identity() { tables[..TABLE].copy_from_slice(&tone_table(&cv.luma.points)); grade |= 64; }
            if !cv.channels_identity() {
                let t = |pts: &[(f64, f64)]| if pts.is_empty() || pts == [(0.0, 0.0), (1.0, 1.0)] {
                    tone_table(&[(0.0, 0.0), (1.0, 1.0)])
                } else { tone_table(pts) };
                tables[TABLE..2 * TABLE].copy_from_slice(&t(&cv.red.points));
                tables[2 * TABLE..3 * TABLE].copy_from_slice(&t(&cv.green.points));
                tables[3 * TABLE..4 * TABLE].copy_from_slice(&t(&cv.blue.points));
                grade |= 128;
            }
            if !cv.hue_vs_saturation.is_identity() {
                for i in 0..TABLE {
                    tables[4 * TABLE + i] = hue_value(&cv.hue_vs_saturation.points, i as f64 / TABLE as f64) as f32;
                }
                grade |= 256;
            }
            let hue_curve = |tables: &mut Vec<f32>, at: usize, c: &crate::render::look::HueCurve| {
                for i in 0..TABLE { tables[at * TABLE + i] = hue_value(&c.points, i as f64 / TABLE as f64) as f32; }
            };
            if !cv.hue_vs_hue.is_identity() { hue_curve(&mut tables, 5, &cv.hue_vs_hue); grade |= 65536; }
            if !cv.hue_vs_luma.is_identity() { hue_curve(&mut tables, 6, &cv.hue_vs_luma); grade |= 131072; }
            if !cv.luma_vs_saturation.is_identity() {
                tables[7 * TABLE..8 * TABLE].copy_from_slice(&tone_table(&cv.luma_vs_saturation.points));
                grade |= 262144;
            }
            if !cv.saturation_vs_saturation.is_identity() {
                tables[8 * TABLE..9 * TABLE].copy_from_slice(&tone_table(&cv.saturation_vs_saturation.points));
                grade |= 524288;
            }
            let off = e.push_data(&tables);
            p = p.u(7, off);
        }
        if !g.wheels_neutral() {
            grade |= 512;
            for (i, w) in [&g.lift, &g.gamma, &g.gain].iter().enumerate() {
                let o = w.offsets();
                for (k, v) in o.iter().enumerate() { p = p.f(20 + i * 4 + k, *v as f32); }
            }
        }
        let secondaries: Vec<&Secondary> = g.secondaries.iter().filter(|s| !s.is_identity()).collect();
        if !secondaries.is_empty() {
            grade |= 1024;
            p = p.u(32, e.push_data(&secondary_table(&secondaries))).u(33, secondaries.len() as u32);
        }
        // Keeping the light above white alone draws nothing.
        if grade & !32768 != 0 { flags |= 8 | grade; }
    }
    let sharpen = c.grade.creative.sharpen as f32;
    let sharpen = if sharpen.is_finite() && sharpen != 0.0 { sharpen.clamp(-1.0, 1.0) } else { 0.0 };
    let height = e.size(t).1 as usize;
    let secondaries: Vec<&Secondary> = c.grade.secondaries.iter().filter(|s| !s.is_identity()).collect();
    let blur_key = flags & 1024 != 0 && secondaries.iter().any(|s| s.blur_px(height) >= 0.3);
    if sharpen != 0.0 || blur_key {
        // Sharpen sits between the creative section and the curves, on display values (as `render::adjust_keeping`):
        // the colour pass in two halves around it.
        flags |= 8;
        if keep_highlights { flags |= 32768; }
        let size = e.size(t);
        let first = e.acquire(size);
        e.pass_luts("colour", Some(t), None, first, p.u(0, flags).u(18, 1), l0, l1);
        let detailed = if sharpen != 0.0 {
            let d = e.run("grade_detail", Some(first), None, size, Params::new().f(0, sharpen));
            e.release(first);
            d
        } else { first };
        let out = e.acquire(size);
        if blur_key {
            // A secondary whose key is blurred needs the key of the whole picture as the secondaries before it left
            // it: curves and wheels, then the secondaries one at a time, then back to light.
            let mut shown = e.run("colour", Some(detailed), None, size, p.u(0, flags).u(18, 3));
            e.release(detailed);
            for (i, s) in secondaries.iter().enumerate() {
                let one = p.u(0, flags).u(34, i as u32);
                let blur = s.blur_px(height);
                let next = if blur < 0.3 {
                    e.run("colour", Some(shown), None, size, one.u(18, 5).u(35, 0))
                } else {
                    let key = e.run("colour", Some(shown), None, size, one.u(18, 4));
                    let soft = gaussian(e, key, blur);
                    e.release(key);
                    let n = e.run("colour", Some(shown), Some(soft), size, one.u(18, 5).u(35, 1));
                    e.release(soft);
                    n
                };
                e.release(shown);
                shown = next;
            }
            e.pass_luts("colour", Some(shown), Some(t), out, p.u(0, flags).u(18, 6), l0, l1);
            e.release(shown);
        } else {
            e.pass_luts("colour", Some(detailed), Some(t), out, p.u(0, flags).u(18, 2), l0, l1);
            e.release(detailed);
        }
        e.release(t);
        return out;
    }
    if flags == 0 { return t; }
    let out = e.acquire(e.size(t));
    e.pass_luts("colour", Some(t), None, out, p.u(0, flags), l0, l1);
    e.release(t);
    out
}

/// Numbers per secondary in the data table (`colour` in passes.wgsl reads them at 32 + 20 × its index).
const SECONDARY_FLOATS: usize = 20;

/// The secondaries' settings, `SECONDARY_FLOATS` each, in drawing order.
fn secondary_table(list: &[&Secondary]) -> Vec<f32> {
    let mut out = Vec::with_capacity(list.len() * SECONDARY_FLOATS);
    for s in list {
        let turn = s.hue_shift.to_radians();
        let row = [s.hue, s.hue_range, s.hue_softness, s.saturation_low, s.saturation_high, s.saturation_softness,
                   s.luma_low, s.luma_high, s.luma_softness, turn.cos(), turn.sin(), s.saturation, s.brightness,
                   s.contrast, s.temperature, s.tint, if s.invert { 1.0 } else { 0.0 },
                   if s.show_mask { 1.0 } else { 0.0 }, s.preview as f64, 0.0];
        out.extend(row.map(|v| v as f32));
    }
    out
}

/// Radiant glow (`render::radiant_glow`, the same steps): the chain of halvings, summed back up with their weights,
/// laid over the picture; consumes `t`.
fn radiant_glow(e: &mut Engine, t: Tex, s: &crate::render::radiant_glow::Settings) -> Tex {
    use crate::render::radiant_glow::{half, halvings, plan};
    let (w, h) = e.size(t);
    if w < 2 || h < 2 { return t; }
    let (first, weights) = plan(s, halvings(w, h));
    let top = first + weights.len() as u32 - 1;
    let weight = |j: u32| if j >= first { weights[(j - first) as usize] } else { 0.0 };
    let mut levels = Vec::with_capacity(top as usize);
    let (mut src, mut size) = (t, (w, h));
    for j in 1..=top {
        size = (half(size.0), half(size.1));
        let p = Params::new().u(0, (j == 1) as u32).f(1, s.threshold).f(2, s.knee).u(3, s.luminance_only as u32);
        let l = e.run("rg_down", Some(src), None, size, p);
        levels.push(l);
        src = l;
    }
    let widest = levels[top as usize - 1];
    let mut acc = e.run("rg_scale", Some(widest), None, e.size(widest), Params::new().f(0, weight(top)));
    for j in (1..top).rev() {
        let l = levels[j as usize - 1];
        let next = e.run("rg_up", Some(acc), Some(l), e.size(l), Params::new().f(0, weight(j)));
        e.release(acc);
        acc = next;
    }
    for l in levels { e.release(l); }
    let p = Params::new().f(0, s.gain).f(1, s.chromatic).f(2, s.saturation).f(3, s.tint[0]).f(4, s.tint[1]).f(5, s.tint[2])
        .f(6, s.tint_amount).u(7, s.glow_only as u32).u(8, s.screen as u32);
    let out = e.run("rg_compose", Some(t), Some(acc), (w, h), p);
    e.release(acc);
    e.release(t);
    out
}

/// The grade's vignette (`render::grade_on_picture`); consumes `t`.
pub fn grade_on_picture(e: &mut Engine, t: Tex, g: &Grade, keep_highlights: bool) -> Tex {
    let size = e.size(t);
    let v = g.vignette;
    if v.is_identity() { return t; }
    e.then("grade_vignette", t, Params::new().f(0, v.amount as f32).f(1, v.midpoint as f32).f(2, v.roundness as f32)
        .f(3, v.feather as f32).f(4, size.0 as f32 / size.1.max(1) as f32).b(5, keep_highlights))
}

// MARK: Masks (render/masks.rs)

/// Masks' numbers into the batch's table, shown ones first (`masks::shown`). (start, count, value before).
fn mask_table(e: &mut Engine, masks: &[&Mask], size: (u32, u32), pixel_scale: f32, t: Time) -> (u32, u32, f32) {
    let (w, h) = (size.0 as f32, size.1 as f32);
    let mut values = vec![];
    for m in masks.iter().filter(|m| !m.inverted).chain(masks.iter().filter(|m| m.inverted)) {
        let at = m.at(t);
        let soft = (at.feather as f32 * pixel_scale).max(1.0);
        let (sin, cos) = (at.rotation as f32).to_radians().sin_cos();
        values.extend([
            if at.shape == MaskShape::Ellipse { 1.0 } else { 0.0 }, if at.inverted { 1.0 } else { 0.0 },
            w / 2.0 + at.center_x as f32 * w, h / 2.0 + at.center_y as f32 * h,
            at.width as f32 * w / 2.0, at.height as f32 * h / 2.0, sin, cos, soft, at.roundness as f32, at.opacity as f32, 0.0,
        ]);
    }
    let start = if masks.iter().any(|m| !m.inverted) { 0.0 } else { 1.0 };
    (e.push_data(&values), masks.len() as u32, start)
}

/// Redaction then cutting (`masks::redact`, `masks::cut`); consumes `t`.
pub fn masks(e: &mut Engine, mut t: Tex, masks: &[Mask], pixel_scale: f32, time: Time) -> Tex {
    let size = e.size(t);
    for mask in masks.iter().filter(|m| m.mode != MaskMode::Cut) {
        let (off, _, start) = mask_table(e, &[mask], size, pixel_scale, time);
        let amount = (mask.amount as f32 * pixel_scale).max(1.0);
        let hidden = match mask.mode {
            MaskMode::Blur => gaussian(e, t, amount),
            MaskMode::Pixelate => {
                let copy = e.run("copy", Some(t), None, size, Params::new());
                pixelate(e, copy, amount.max(1.0), (size.0 as f32 / 2.0, size.1 as f32 / 2.0))
            }
            MaskMode::Cut => continue,
        };
        let out = e.run("mask_redact", Some(t), Some(hidden), size, Params::new().u(0, off).f(2, start));
        e.release(t);
        e.release(hidden);
        t = out;
    }
    let cutting: Vec<&Mask> = masks.iter().filter(|m| m.mode == MaskMode::Cut).collect();
    if cutting.is_empty() { return t; }
    let (off, count, start) = mask_table(e, &cutting, size, pixel_scale, time);
    e.then("mask_cut", t, Params::new().u(0, off).u(1, count).f(2, start))
}

// MARK: Placing (render/place.rs)

/// The picture drawn into a clear frame by each placement, the copies added up and divided by their number
/// (`place::place`, `place::motion_blurred`); consumes `src`.
pub fn place(e: &mut Engine, src: Tex, copies: &[Affine], size: (u32, u32)) -> Placed {
    let (w, h) = e.size(src);
    let weight = if copies.len() > 1 { 1.0 / copies.len() as f32 } else { 1.0 };
    let mut bounds: Option<Rect> = None;
    // The picture halved as often as the smallest copy needs, each made once.
    let mut levels = vec![src];
    let mut out: Option<Tex> = None;
    for m in copies {
        let r = Rect::of(m, w as f64, h as f64);
        bounds = Some(bounds.map_or(r, |b| b.union(&r)));
        let (mut level, mut m) = (0usize, *m);
        loop {
            let (sx, sy) = m.scales();
            let (pw, ph) = e.size(levels[level]);
            if sx.min(sy) >= 0.5 || pw < 4 || ph < 4 { break; }
            if levels.len() == level + 1 {
                let half = e.run("halve", Some(levels[level]), None, ((pw / 2).max(1), (ph / 2).max(1)), Params::new());
                levels.push(half);
            }
            let hw = e.size(levels[level + 1]).0;
            m = m.for_smaller(pw as f64 / hw as f64);
            level += 1;
        }
        let picture = levels[level];
        let (pw, ph) = e.size(picture);
        let whole = |v: f64| (v - v.round()).abs() < 1e-9;
        let mut p = Params::new().f(1, weight).b(2, out.is_some());
        if m.a == 1.0 && m.d == 1.0 && m.b == 0.0 && m.c == 0.0 && whole(m.tx) && whole(m.ty) {
            p = p.u(0, 1).i(3, m.tx.round() as i32).i(11, m.ty.round() as i32);
        } else {
            let Some(inv) = m.inverse() else { continue };
            let area = Rect::of(&m, pw as f64, ph as f64).grown(1.0).pixels(size.0 as usize, size.1 as usize);
            if area.0 >= area.2 || area.1 >= area.3 { continue; }
            p = p.u(0, 0).f(4, inv.a as f32).f(5, inv.b as f32).f(6, inv.c as f32).f(7, inv.d as f32)
                .f(8, inv.tx as f32).f(9, inv.ty as f32);
            p = area_params(p, 12, area);
        }
        let dst = e.run("place", Some(picture), out, size, p);
        if let Some(o) = out { e.release(o); }
        out = Some(dst);
    }
    for l in levels { e.release(l); }
    let tex = out.unwrap_or_else(|| e.run("fill", None, None, size, Params::new()));
    Placed { tex, bounds: bounds.unwrap_or(Rect::frame(0, 0)), size }
}

/// The placements a clip is drawn by at `time` (`place::motion_blurred`): one, or up to 16 copies spread over the
/// open shutter when its place is animated and it has a motion blur.
pub fn placements(src: (f64, f64), size: (u32, u32), time: Time, shutter: Option<(Time, f64)>,
                  transform: impl Fn(Time) -> editor_core::ClipTransform, original: f64) -> Vec<Affine> {
    use crate::export::plan::placement;
    let frame = (size.0 as f64, size.1 as f64);
    let place_at = |t: &editor_core::ClipTransform| placement(src, frame, t, original);
    let still = place_at(&transform(time));
    let Some((frame_len, angle)) = shutter.filter(|s| s.1 > 0.0) else { return vec![still] };
    if src.0 < 1.0 || src.1 < 1.0 { return vec![still]; }
    let open = frame_len.scaled(angle / 360.0);
    let first = time - open.scaled(0.5);
    let at = |share: f64| place_at(&transform(first + open.scaled(share)));
    let (a, mid, b) = (at(0.0), at(0.5), at(1.0));
    let (w, h) = src;
    let mut travel = 0.0f64;
    for (x, y) in [(0.0, 0.0), (w, 0.0), (0.0, h), (w, h)] {
        let (pa, pm, pb) = (a.apply(x, y), mid.apply(x, y), b.apply(x, y));
        travel = travel.max((pm.0 - pa.0).hypot(pm.1 - pa.1) + (pb.0 - pm.0).hypot(pb.1 - pm.1));
    }
    let count = 16usize.min((travel / 2.0).ceil() as usize);
    if count <= 1 { return vec![still]; }
    (0..count).map(|i| at((i as f64 + 0.5) / count as f64)).collect()
}

// MARK: Transitions (render/transitions.rs)

fn smoothstep(a: f64, b: f64, x: f64) -> f64 {
    let t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn faded(e: &mut Engine, mut p: Placed, alpha: f64) -> Placed {
    if alpha < 0.999 { p.tex = e.then("scale", p.tex, Params::new().f(0, alpha as f32)); }
    p
}

fn vector(d: TransitionDirection) -> (f32, f32) {
    match d {
        TransitionDirection::Left => (-1.0, 0.0),
        TransitionDirection::Right => (1.0, 0.0),
        TransitionDirection::Up => (0.0, -1.0),
        TransitionDirection::Down => (0.0, 1.0),
    }
}

/// `transitions::apply`; consumes the picture. None: not drawn now (its picture is given back).
pub fn transition(e: &mut Engine, p: Placed, kind: K, incoming: bool, ep: f64, time: Time) -> Option<Placed> {
    let (w, h) = p.size;
    let (wf, hf) = (w as f32, h as f32);
    let frame = Rect::frame(w as usize, h as usize);
    let pixel_scale = hf / 1080.0;
    let bump = 1.0 - (2.0 * ep - 1.0).abs();
    let fills = p.fills();
    let clear_edges = !fills;
    let centre = (wf / 2.0, hf / 2.0);
    let change_over = || -> Option<f64> {
        if incoming { return Some(smoothstep(0.45, 0.55, ep)); }
        if ep < 0.55 { Some(1.0) } else { None }
    };
    let moved_bounds = |m: &Affine2| {
        let b = p.bounds;
        let corners = [(b.x0, b.y0), (b.x1, b.y0), (b.x0, b.y1), (b.x1, b.y1)];
        let mut r: Option<Rect> = None;
        for (x, y) in corners {
            let (nx, ny) = (m.a * x + m.c * y + m.tx, m.b * x + m.d * y + m.ty);
            let c = Rect { x0: nx, y0: ny, x1: nx, y1: ny };
            r = Some(r.map_or(c, |r| r.union(&c)));
        }
        if fills { frame } else { r.unwrap_or(frame) }
    };
    let drop = |e: &mut Engine, p: Placed| { e.release(p.tex); None };
    match kind {
        K::ZoomIn | K::ZoomOut => {
            let Some(alpha) = change_over().filter(|a| *a > 0.001) else { return drop(e, p) };
            let exponent = if incoming { 2.0 * (1.0 - ep) } else { -2.0 * ep };
            let scale = 2f64.powf(if kind == K::ZoomIn { -exponent } else { exponent }) as f32;
            let m = Affine2::around(centre, scale, 0.0);
            let bounds = moved_bounds(&m);
            let mut tex = warp(e, p.tex, &m, clear_edges);
            let amount = 70.0 * bump as f32 * pixel_scale;
            if amount >= 0.5 { tex = zoom(e, tex, centre, amount); }
            Some(faded(e, Placed { tex, bounds, size: p.size }, alpha))
        }
        K::Spin => {
            let Some(alpha) = change_over().filter(|a| *a > 0.001) else { return drop(e, p) };
            let angle = ((if incoming { ep - 1.0 } else { ep }) * std::f64::consts::PI) as f32;
            let scale = (1.0 + 0.6 * bump) as f32;
            let m = Affine2::around(centre, scale, angle);
            let bounds = if fills { frame } else { moved_bounds(&m).grown(8.0) };
            let mut tex = warp(e, p.tex, &m, clear_edges);
            if bump > 0.02 { tex = spin(e, tex, centre, 0.5 * bump as f32, 16, clear_edges); }
            Some(faded(e, Placed { tex, bounds, size: p.size }, alpha))
        }
        K::WhipPanLeft | K::WhipPanRight | K::WhipPanUp | K::WhipPanDown | K::SlideLeft | K::SlideRight | K::SlideUp
        | K::SlideDown | K::PushLeft | K::PushRight | K::PushUp | K::PushDown => {
            let Some(direction) = kind.direction() else { return Some(p) };
            let is_slide = matches!(kind, K::SlideLeft | K::SlideRight | K::SlideUp | K::SlideDown);
            if is_slide && !incoming { return Some(p); }
            let (sx, sy) = vector(direction);
            let distance = if sx != 0.0 { wf } else { hf };
            let along = (if incoming { ep - 1.0 } else { ep }) as f32 * distance;
            let m = Affine2::around(centre, 1.0, 0.0).then_move(sx * along, sy * along);
            let b = p.bounds;
            let mut bounds = Rect { x0: b.x0 + sx * along, y0: b.y0 + sy * along, x1: b.x1 + sx * along, y1: b.y1 + sy * along };
            let mut tex = warp(e, p.tex, &m, true);
            if matches!(kind, K::WhipPanLeft | K::WhipPanRight | K::WhipPanUp | K::WhipPanDown) {
                let radius = 120.0 * bump as f32 * pixel_scale;
                if radius >= 0.5 {
                    tex = if sx != 0.0 { along_line(e, tex, radius, 1.0, 0.0) } else { along_line(e, tex, radius, 0.0, 1.0) };
                    bounds = bounds.grown(radius);
                }
            }
            Some(Placed { tex, bounds, size: p.size })
        }
        K::Glitch => {
            if if incoming { ep < 0.5 } else { ep >= 0.5 } { return drop(e, p); }
            let strength = bump.powf(0.7) as f32;
            if strength <= 0.02 { return Some(p); }
            let step = motion::glitch_step(time, 24.0, 3.0);
            let seed = (step % 100_003) as f32 / 100.0;
            let shift = 80.0 * pixel_scale;
            let tex = glitch(e, p.tex, seed, strength, 64.0 * pixel_scale, shift * strength, 1.5 * shift * strength, 24.0 * pixel_scale);
            let amount = 24.0 * pixel_scale * strength;
            let tex = e.then("rgb_apart", tex, Params::new().f(0, amount).b(1, clear_edges));
            Some(Placed { tex, bounds: if fills { frame } else { p.bounds }, size: p.size })
        }
        K::Flash => {
            if if incoming { ep < 0.5 } else { ep >= 0.5 } { return drop(e, p); }
            let k = (bump * bump) as f32;
            let mut out = p;
            if k > 0.01 {
                let t = bloom(e, out.tex, 30.0 * pixel_scale, 1.2 * k);
                out.tex = e.then("whiten", t, Params::new().f(0, k));
            }
            Some(out)
        }
        K::LightLeak => {
            let strength = bump.clamp(0.0, 1.0) as f32;
            let reach = wf.max(hf);
            let pe = ep as f32;
            let lights = [((-0.2 + 1.3 * pe, 0.75 - 0.3 * pe), 0.7f32, [1.0f32, 0.55, 0.15]),
                          ((1.2 - 1.1 * pe, 0.2 + 0.4 * pe), 0.55, [1.0, 0.3, 0.45])];
            let mut q = Params::new().f(0, strength).f(1, reach);
            for (i, l) in lights.iter().enumerate() {
                let b = 4 + i * 8;
                let colour = l.2.map(|v| crate::render::color::to_linear(v * strength));
                q = q.f(b, l.0 .0 * wf).f(b + 1, hf - l.0 .1 * hf).f(b + 2, l.1)
                    .f(b + 4, colour[0]).f(b + 5, colour[1]).f(b + 6, colour[2]);
            }
            let tex = e.then("light_leak", p.tex, q);
            let out = Placed { tex, ..p };
            Some(if incoming { faded(e, out, ep) } else { out })
        }
        K::LumaFade => {
            if !incoming { return Some(p); }
            let tex = e.then("luma_fade", p.tex, Params::new().f(0, ep as f32).f(1, 0.2));
            Some(Placed { tex, ..p })
        }
        K::CrossDissolve | K::DipToBlack | K::DipToWhite | K::WipeLeft | K::WipeRight => Some(p),
    }
}
