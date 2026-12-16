//! Timing the card against the processor (`--benchmark`, src/benchmark.rs), and the processor reference the
//! tests compare the card with: the same layers drawn with the CPU renderer, as export/driver.rs draws them.

use super::*;
use crate::export::plan::placement;
use crate::render::{blend, place, transitions};
use editor_core::{ClipTransform, FitMode};
use serde_json::{json, Value};

// MARK: The reference: the same layers drawn on the processor, as export/driver.rs draws them.

pub(crate) fn cpu_layers(layers: &[LayerInput], canvas: &mut Image) {
    let size = (canvas.width, canvas.height);
    for l in layers {
        if l.strength <= 0.001 { continue; }
        let mut img = match &l.source {
            LayerSource::Linear(img) => (*img).clone(),
            LayerSource::Rgba8 { size, pixels, bgra: false, premultiplied: false } => Image::from_rgba(size.0 as usize, size.1 as usize, pixels),
            LayerSource::Rgba8 { size, pixels, bgra: true, premultiplied: true } =>
                Image::from_bgra_premultiplied(size.0 as usize, size.1 as usize, pixels),
            LayerSource::Rgba16 { size, pixels } => Image::from_rgba16(size.0 as usize, size.1 as usize, pixels),
            LayerSource::Canvas => canvas.clone(),
            LayerSource::Nested(inner) => {
                let mut content = Image::new(size.0, size.1);
                cpu_layers(inner, &mut content);
                content
            }
            _ => panic!("no reference for this source"),
        };
        if let Some(m) = l.title_motion {
            // The processor's own animation (it finds the words' middle itself).
            let state = crate::render::title_motion::TitleState { opacity: m.opacity as f64, scale: m.scale as f64, offset_y: m.offset_y as f64 };
            img = crate::render::title_motion::animate(&img, &state, 1.0);
        }
        super::super::process(&mut img, l.look, l.source_time, l.pixel_scale, l.luts);
        let mut placed = if l.placements.len() == 1 {
            place::place(&img, size, &l.placements[0])
        } else {
            let k = 1.0 / l.placements.len() as f32;
            let mut sum = Image::new(size.0, size.1);
            let mut bounds: Option<place::Rect> = None;
            for m in &l.placements {
                let p = place::place(&img, size, m);
                for (s, v) in sum.px.iter_mut().zip(&p.img.px) { for c in 0..4 { s[c] += v[c] * k; } }
                bounds = Some(bounds.map_or(p.bounds, |b| b.union(&p.bounds)));
            }
            place::Placed { img: sum, bounds: bounds.unwrap() }
        };
        if let Some(m) = l.moving {
            match transitions::apply(&placed, m.kind, m.incoming, m.progress, m.time) {
                Some(p) => placed = p,
                None => continue,
            }
        }
        if let Some((white, k, only)) = l.dip {
            // export/driver.rs `dip`.
            let (x0, y0, x1, y1) = placed.area();
            let k = k.clamp(0.0, 1.0);
            placed.img.map(|x, y, p| {
                if x < x0 || x >= x1 || y < y0 || y >= y1 { return p; }
                if only {
                    let a = p[3];
                    [white * k * a + p[0] * (1.0 - k), white * k * a + p[1] * (1.0 - k), white * k * a + p[2] * (1.0 - k), a]
                } else {
                    [white * k + p[0] * (1.0 - k), white * k + p[1] * (1.0 - k), white * k + p[2] * (1.0 - k), k + p[3] * (1.0 - k)]
                }
            });
        }
        if let Some((from, to)) = l.wipe {
            // export/driver.rs `wipe`.
            let w = placed.img.width as f64;
            let (a, b) = (from * w, to * w);
            placed.img.map(|x, _, p| { let c = x as f64 + 0.5; if c >= a && c < b { p } else { [0.0; 4] } });
            placed.bounds.x0 = placed.bounds.x0.max(a as f32);
            placed.bounds.x1 = placed.bounds.x1.min(b as f32);
        }
        if l.strength < 1.0 { placed.img.px.iter_mut().for_each(|p| *p = p.map(|v| v * l.strength)); }
        blend::blend_onto(canvas, &placed.img, l.look.blend, placed.area());
    }
}

pub(crate) fn cpu_frame(layers: &[LayerInput], size: (u32, u32)) -> Vec<u8> {
    let mut canvas = Image::new(size.0 as usize, size.1 as usize);
    canvas.px.iter_mut().for_each(|p| *p = [0.0, 0.0, 0.0, 1.0]);
    cpu_layers(layers, &mut canvas);
    let mut out = vec![0; (size.0 * size.1 * 4) as usize];
    canvas.write_bgra_premultiplied(&mut out);
    out
}

// MARK: Test pictures and layers

/// A picture with colour, detail and some see-through parts.
pub(crate) fn picture(w: usize, h: usize, seed: u32) -> Image {
    Image::generate(w, h, |x, y| {
        let (fx, fy) = (x as f32 / w as f32, y as f32 / h as f32);
        let checker = if ((x / 5) + (y / 7) + seed as usize).is_multiple_of(2) { 0.15 } else { 0.0 };
        let r = (fx * 0.9 + checker).min(1.0);
        let g = (fy * 0.7 + 0.1 * (seed as f32 % 3.0)).min(1.0);
        let b = ((1.0 - fx) * 0.8 + checker * 0.5).min(1.0);
        let a = if (x + 3 * y + seed as usize).is_multiple_of(11) { 0.5 } else { 1.0 };
        let lin = [r, g, b].map(crate::render::color::to_linear);
        [lin[0] * a, lin[1] * a, lin[2] * a, a]
    })
}

pub(crate) fn clip_with(effects: Vec<Value>, color: Value, masks: Vec<Value>, blend: &str) -> Clip {
    let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(4.0));
    clip.effects = effects;
    clip.color = color;
    clip.masks = masks;
    clip.blend_mode = json!(blend);
    clip
}

pub(crate) fn effect(kind: &str, values: Value) -> Value {
    let mut parameters = serde_json::Map::new();
    for (k, v) in values.as_object().unwrap() { parameters.insert(k.clone(), json!({"value": v, "keyframes": []})); }
    json!({"kind": kind, "parameters": parameters})
}

pub(crate) fn identity(size: (u32, u32), src: &Image) -> Vec<Affine> {
    let t = ClipTransform { x: 0.0, y: 0.0, scale: 1.0, rotation: 0.0, fit: FitMode::Fit };
    vec![placement((src.width as f64, src.height as f64), (size.0 as f64, size.1 as f64), &t, 0.0)]
}

pub(crate) fn layer<'a>(img: &'a Image, look: &'a ClipLook, luts: &'a LutLibrary, size: (u32, u32)) -> LayerInput<'a> {
    LayerInput {
        source: LayerSource::Linear(img), look, luts, source_time: Time::seconds(1.25), pixel_scale: size.1 as f32 / 1080.0 * 8.0,
        placements: identity(size, img), moving: None, dip: None, wipe: None, strength: 1.0, title_motion: None,
    }
}

pub(crate) fn key(v: f64) -> Value { json!({"value": v, "keyframes": []}) }


/// A frame of three layers with a few effects each (a graded full-frame clip; a blurred, grained, masked one
/// screened over it at 60 %; a sharpened picture in picture), drawn `frames` times by each renderer. One line:
/// milliseconds a frame each way, and how far apart the two frames are.
pub(crate) fn synthetic(r: &mut GpuRenderer, size: (u32, u32), frames: usize) -> String {
    let (cpu, card, worst) = measure(r, size, frames);
    format!("{}×{}, three layers with effects: processor {cpu:.1} ms a frame, graphics card {card:.1} ms ({:.1}× as fast); \
             largest difference {worst} of 255", size.0, size.1, cpu / card.max(0.001))
}

/// `synthetic`'s numbers: milliseconds a frame on the processor and on the card, and the largest difference.
pub(crate) fn measure(r: &mut GpuRenderer, size: (u32, u32), frames: usize) -> (f64, f64, u8) {
    let luts = LutLibrary::new(None);
    let (w, h) = (size.0 as usize, size.1 as usize);
    let a = picture(w, h, 1);
    let b = picture(w, h, 2);
    let c = picture(w * 2 / 3, h * 2 / 3, 3);
    let mut bgra = vec![0; w * h * 4];
    b.write_bgra_premultiplied(&mut bgra);
    let base = ClipLook::read(&clip_with(vec![effect("vignette", json!({"intensity": 0.5, "radius": 1}))],
                                         json!({"exposure": 0.3, "contrast": 1.1, "saturation": 1.2,
                                                "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.7}}),
                                         vec![], "normal"));
    let middle = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 6})), effect("filmGrain", json!({"amount": 0.3, "size": 1.5}))],
                                           json!({"temperature": 0.3}),
                                           vec![json!({"shape": "ellipse", "width": key(0.8), "height": key(0.8), "feather": key(40.0)})],
                                           "screen"));
    let top = ClipLook::read(&clip_with(vec![effect("sharpen", json!({"amount": 0.5})), effect("rgbSplit", json!({"amount": 4, "angle": 0}))],
                                        json!({"grade": {"gain": {"red": 0.1, "green": 0, "blue": 0, "luma": 0}}}), vec![], "normal"));
    let mut l0 = layer(&a, &base, &luts, size);
    l0.pixel_scale = 1.0;
    let mut l1 = layer(&a, &middle, &luts, size);
    l1.source = LayerSource::Rgba8 { size, pixels: &bgra, bgra: true, premultiplied: true };
    l1.strength = 0.6;
    l1.pixel_scale = 1.0;
    let mut l2 = layer(&c, &top, &luts, size);
    l2.placements = vec![placement((c.width as f64, c.height as f64), (size.0 as f64, size.1 as f64),
                                   &ClipTransform { x: 0.25, y: 0.25, scale: 0.6, rotation: 3.0, fit: FitMode::Fit }, 0.0)];
    l2.pixel_scale = 1.0;
    let layers = [l0, l1, l2];
    let time = |f: &mut dyn FnMut()| {
        f();
        let start = std::time::Instant::now();
        for _ in 0..frames.max(1) { f(); }
        start.elapsed().as_secs_f64() * 1000.0 / frames.max(1) as f64
    };
    let mut cpu_out = vec![];
    let cpu = time(&mut || cpu_out = cpu_frame(&layers, size));
    let mut out = vec![];
    let card = time(&mut || { let f = r.render_frame(&layers, size); r.read_bgra(&f, &mut out); });
    let worst = if out.len() == cpu_out.len() { cpu_out.iter().zip(&out).map(|(x, y)| x.abs_diff(*y)).max().unwrap_or(0) } else { 255 };
    (cpu, card, worst)
}
