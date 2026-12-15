//! The card's pictures against the processor's: the same small synthetic frames drawn both ways and compared at
//! the 8-bit frame the export writes. They run on whatever adapter wgpu finds, Mesa's software Vulkan (lavapipe)
//! on a Linux machine without a graphics card; with none at all they are skipped with a note.

use super::*;
use crate::export::plan::placement;
use crate::render::{blend, place, transitions};
use editor_core::{ClipTransform, FitMode};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::sync::OnceLock;

fn renderer() -> Option<&'static Mutex<GpuRenderer>> {
    static R: OnceLock<Option<Mutex<GpuRenderer>>> = OnceLock::new();
    R.get_or_init(|| {
        match headless(true) {
            Ok(r) => {
                eprintln!("GPU renderer tests on {:?}", r.adapter.as_ref().map(|a| a.name.clone()));
                Some(Mutex::new(r))
            }
            Err(e) => { eprintln!("GPU renderer tests skipped: {e}. On Linux, install Mesa's lavapipe (mesa-vulkan-drivers)."); None }
        }
    }).as_ref()
}

// MARK: The reference: the same layers drawn on the processor, as export/driver.rs draws them.

fn cpu_layers(layers: &[LayerInput], canvas: &mut Image) {
    let size = (canvas.width, canvas.height);
    for l in layers {
        if l.strength <= 0.001 { continue; }
        let mut img = match &l.source {
            LayerSource::Linear(img) => (*img).clone(),
            LayerSource::Rgba8 { size, pixels, bgra: false, premultiplied: false } => Image::from_rgba(size.0 as usize, size.1 as usize, pixels),
            LayerSource::Rgba8 { size, pixels, bgra: true, premultiplied: true } =>
                Image::from_bgra_premultiplied(size.0 as usize, size.1 as usize, pixels),
            LayerSource::Canvas => canvas.clone(),
            LayerSource::Nested(inner) => {
                let mut content = Image::new(size.0, size.1);
                cpu_layers(inner, &mut content);
                content
            }
            _ => panic!("no reference for this source"),
        };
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

fn cpu_frame(layers: &[LayerInput], size: (u32, u32)) -> Vec<u8> {
    let mut canvas = Image::new(size.0 as usize, size.1 as usize);
    canvas.px.iter_mut().for_each(|p| *p = [0.0, 0.0, 0.0, 1.0]);
    cpu_layers(layers, &mut canvas);
    let mut out = vec![0; (size.0 * size.1 * 4) as usize];
    canvas.write_bgra_premultiplied(&mut out);
    out
}

fn gpu_frame(r: &mut GpuRenderer, layers: &[LayerInput], size: (u32, u32)) -> Vec<u8> {
    let frame = r.render_frame(layers, size);
    let mut out = vec![];
    r.read_bgra(&frame, &mut out);
    out
}

/// How far apart two 8-bit frames are: the largest difference, and the share of values more than 2 apart.
fn difference(a: &[u8], b: &[u8]) -> (u8, f64) {
    assert_eq!(a.len(), b.len());
    let mut worst = 0u8;
    let mut off = 0usize;
    for (x, y) in a.iter().zip(b) {
        let d = x.abs_diff(*y);
        worst = worst.max(d);
        if d > 2 { off += 1; }
    }
    (worst, off as f64 / a.len() as f64)
}

/// Both ways, compared: no more than `share` of the values more than 2 apart.
fn check(name: &str, layers: &[LayerInput], size: (u32, u32), share: f64) {
    let Some(r) = renderer() else { return };
    let cpu = cpu_frame(layers, size);
    let gpu = gpu_frame(&mut r.lock(), layers, size);
    let (worst, off) = difference(&cpu, &gpu);
    if off > share {
        // Where they differ most, for the message.
        let i = cpu.iter().zip(&gpu).enumerate().max_by_key(|(_, (a, b))| a.abs_diff(**b)).map(|(i, _)| i).unwrap();
        let px = i / 4;
        panic!("{name}: {:.3}% of values differ by more than 2 (largest {worst}); pixel ({}, {}) cpu {:?} gpu {:?}",
               off * 100.0, px % size.0 as usize, px / size.0 as usize, &cpu[px * 4..px * 4 + 4], &gpu[px * 4..px * 4 + 4]);
    }
}

// MARK: Test pictures and layers

/// A picture with colour, detail and some see-through parts.
fn picture(w: usize, h: usize, seed: u32) -> Image {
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

fn clip_with(effects: Vec<Value>, color: Value, masks: Vec<Value>, blend: &str) -> Clip {
    let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(4.0));
    clip.effects = effects;
    clip.color = color;
    clip.masks = masks;
    clip.blend_mode = json!(blend);
    clip
}

fn effect(kind: &str, values: Value) -> Value {
    let mut parameters = serde_json::Map::new();
    for (k, v) in values.as_object().unwrap() { parameters.insert(k.clone(), json!({"value": v, "keyframes": []})); }
    json!({"kind": kind, "parameters": parameters})
}

fn identity(size: (u32, u32), src: &Image) -> Vec<Affine> {
    let t = ClipTransform { x: 0.0, y: 0.0, scale: 1.0, rotation: 0.0, fit: FitMode::Fit };
    vec![placement((src.width as f64, src.height as f64), (size.0 as f64, size.1 as f64), &t, 0.0)]
}

fn layer<'a>(img: &'a Image, look: &'a ClipLook, luts: &'a LutLibrary, size: (u32, u32)) -> LayerInput<'a> {
    LayerInput {
        source: LayerSource::Linear(img), look, luts, source_time: Time::seconds(1.25), pixel_scale: size.1 as f32 / 1080.0 * 8.0,
        placements: identity(size, img), moving: None, dip: None, wipe: None, strength: 1.0,
    }
}

const SIZE: (u32, u32) = (96, 64);

// MARK: Tests

#[test]
fn half_floats() {
    assert_eq!(half_to_f32(0x3c00), 1.0);
    assert_eq!(half_to_f32(0xc000), -2.0);
    assert_eq!(half_to_f32(0x0001), 2f32.powi(-24));
    assert_eq!(half_to_f32(0x3555), 0.333_251_95);
    for v in [0.0f32, 1.0, -2.0, 0.333_333, 1e-6, 6.0e-5, 65504.0, 1e9, 0.1, 2.0e-8] {
        let back = half_to_f32(f32_to_half(v));
        let expected = if v > 65504.0 { f32::INFINITY } else { v };
        assert!(back == expected || (back - expected).abs() <= expected.abs() * 1e-3 + 6e-8, "{v} {back}");
    }
    // Ties go to even.
    assert_eq!(f32_to_half(1.0 + 1.0 / 2048.0), 0x3c00);
    assert_eq!(f32_to_half(1.0 + 3.0 / 2048.0), 0x3c02);
}

#[test]
fn stills_kept_on_the_card() {
    let Some(r) = renderer() else { return };
    let mut r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 17);
    let look = ClipLook::read(&clip_with(vec![effect("invert", json!({"amount": 0.5}))], json!({}), vec![], "normal"));
    let kept = r.upload_still(&img);
    let mut l = layer(&img, &look, &luts, SIZE);
    l.source = LayerSource::Texture { texture: &kept, encoding: Encoding::Linear };
    let gpu = gpu_frame(&mut r, &[l], SIZE);
    assert!(difference(&cpu_frame(&[layer(&img, &look, &luts, SIZE)], SIZE), &gpu).0 <= 2);
}

#[test]
fn a_plain_layer_is_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 1);
    let look = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    check("plain", &[layer(&img, &look, &luts, SIZE)], SIZE, 0.0);
}

#[test]
fn every_effect_is_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 2);
    let cases = [
        effect("gaussianBlur", json!({"radius": 3})),
        effect("gaussianBlur", json!({"radius": 9})),
        effect("directionalBlur", json!({"radius": 10, "angle": 30})),
        effect("sharpen", json!({"amount": 0.8})),
        effect("vignette", json!({"intensity": 0.8, "radius": 0.9})),
        effect("glow", json!({"intensity": 0.6, "radius": 4})),
        effect("chromaKey", json!({"hue": 120, "tolerance": 0.2, "softness": 0.1, "spill": 0.5})),
        effect("filmGrain", json!({"amount": 0.6, "size": 2})),
        effect("pixelate", json!({"size": 6})),
        effect("cameraShake", json!({"amount": 20, "rotation": 2, "frequency": 8, "seed": 3})),
        effect("rgbSplit", json!({"amount": 3, "angle": 20})),
        effect("glitch", json!({"intensity": 0.8, "rate": 12, "seed": 2, "blockSize": 16, "blockShift": 12,
                                "sliceShift": 20, "colorJitter": 6})),
        effect("zoomPunch", json!({"amount": 0.3, "rate": 2, "decay": 6, "blur": 1})),
        effect("flash", json!({"amount": 0.7, "rate": 0, "bloom": 0.5})),
        effect("radialBlur", json!({"amount": 12, "centerX": 0.1, "centerY": -0.1})),
        effect("mirror", json!({"mode": 0})),
        effect("mirror", json!({"mode": 4})),
        effect("kaleidoscope", json!({"segments": 6, "angle": 15})),
        effect("outlineGlow", json!({"width": 3, "glow": 6, "intensity": 0.8, "hue": 200, "saturation": 1, "brightness": 1})),
        effect("lensDistortion", json!({"amount": 0.5, "zoom": 1.2})),
        effect("posterize", json!({"levels": 4})),
        effect("invert", json!({"amount": 0.7})),
        effect("letterbox", json!({"ratio": 2.4, "opacity": 0.9})),
    ];
    for e in cases {
        let name = e["kind"].as_str().unwrap().to_string();
        let look = ClipLook::read(&clip_with(vec![e], json!({}), vec![], "normal"));
        let mut l = layer(&img, &look, &luts, SIZE);
        l.pixel_scale = 1.0;
        // Each case changes the picture (so agreeing means something).
        let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
        let mut untouched = layer(&img, &plain, &luts, SIZE);
        untouched.pixel_scale = 1.0;
        assert!(difference(&cpu_frame(&[untouched], SIZE), &cpu_frame(std::slice::from_ref(&l), SIZE)).0 > 4, "{name} changed nothing");
        // Hard edges (pixelate's blocks, posterize's steps, the glitch's bands) may fall a rounding either way.
        check(&name, &[l], SIZE, 0.01);
    }
}

#[test]
fn cut_outs_get_their_outline() {
    let luts = LutLibrary::new(None);
    let mut img = Image::new(64, 64);
    for y in 20..44 { for x in 16..40 { img.px[y * 64 + x] = [0.6, 0.3, 0.1, 1.0]; } }
    let look = ClipLook::read(&clip_with(vec![effect("outlineGlow", json!({"width": 2, "glow": 5, "intensity": 1.5,
        "hue": 90, "saturation": 1, "brightness": 1}))], json!({}), vec![], "normal"));
    let mut l = layer(&img, &look, &luts, (64, 64));
    l.pixel_scale = 1.0;
    check("outline", &[l], (64, 64), 0.002);
}

#[test]
fn colour_is_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 3);
    let pts = |p: &[(f64, f64)]| json!({"points": p.iter().map(|(x, y)| json!({"x": x, "y": y})).collect::<Vec<_>>()});
    let curve = pts(&[(0.0, 0.0), (0.3, 0.2), (0.7, 0.85), (1.0, 1.0)]);
    let cases = [
        json!({"exposure": 0.7, "contrast": 1.3, "saturation": 0.6}),
        json!({"temperature": 0.5, "tint": -0.3}),
        json!({"lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.8}}),
        json!({"lut": {"id": "builtin.blackAndWhite", "name": "B&W", "intensity": 1}, "exposure": -0.5}),
        json!({"grade": {"curves": {"luma": curve, "red": pts(&[(0.0, 0.1), (1.0, 0.9)]),
                                     "hueVsSaturation": pts(&[(0.0, 1.5), (0.5, 0.5)])}}}),
        json!({"grade": {"lift": {"red": 0.05, "green": 0, "blue": -0.03, "luma": 0.02},
                         "gamma": {"red": 0, "green": 0.1, "blue": 0, "luma": 0},
                         "gain": {"red": 0, "green": 0, "blue": 0.2, "luma": -0.1}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 40, "hueSoftness": 20, "hueShift": 60, "saturation": 1.4,
                                        "brightness": 0.05}}}),
        json!({"grade": {"match": {"source": {"mean": [50, 5, 10], "deviation": [20, 10, 12]},
                                         "target": {"mean": [60, -5, 0], "deviation": [25, 8, 10]}, "strength": 0.8,
                                         "matchesLightness": true}}}),
    ];
    for (i, c) in cases.into_iter().enumerate() {
        let look = ClipLook::read(&clip_with(vec![], c.clone(), vec![], "normal"));
        assert!(!look.color.is_identity(), "case {i} was read as no change: {c}");
        check(&format!("colour {i}"), &[layer(&img, &look, &luts, SIZE)], SIZE, 0.002);
    }
}

fn key(v: f64) -> Value { json!({"value": v, "keyframes": []}) }

#[test]
fn masks_are_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 4);
    let masks = vec![
        json!({"shape": "ellipse", "width": key(0.6), "height": key(0.7), "feather": key(4.0), "centerX": key(-0.1)}),
        json!({"shape": "rectangle", "inverted": true, "width": key(0.2), "height": key(0.2), "rotation": key(30.0),
               "roundness": key(0.3), "feather": key(1.0)}),
        json!({"shape": "rectangle", "mode": "blur", "amount": 6, "width": key(0.3), "height": key(0.5), "centerX": key(0.3)}),
        json!({"shape": "rectangle", "mode": "pixelate", "amount": 5, "width": key(0.3), "height": key(0.3), "centerY": key(0.3)}),
    ];
    let look = ClipLook::read(&clip_with(vec![], json!({}), masks, "normal"));
    assert_eq!(look.masks.len(), 4);
    let mut l = layer(&img, &look, &luts, SIZE);
    l.pixel_scale = 1.0;
    check("masks", &[l], SIZE, 0.01);
}

#[test]
fn placing_is_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = picture(80, 60, 5);
    let big = picture(400, 300, 6);
    let look = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    let at = |src: &Image, x, y, scale, rotation| {
        let t = ClipTransform { x, y, scale, rotation, fit: FitMode::Fit };
        placement((src.width as f64, src.height as f64), (SIZE.0 as f64, SIZE.1 as f64), &t, 0.0)
    };
    for (name, src, m) in [("moved", &img, at(&img, 0.25, -0.1, 0.5, 0.0)), ("turned", &img, at(&img, 0.1, 0.1, 0.7, 33.0)),
                           ("much smaller", &big, at(&big, -0.2, 0.0, 0.3, 10.0))] {
        let mut l = layer(src, &look, &luts, SIZE);
        l.placements = vec![m];
        check(name, &[l], SIZE, 0.005);
    }
    // Motion blur: the clip moving across the frame, copies over the shutter.
    let moving = |t: Time| ClipTransform { x: t.as_seconds() - 0.5, y: 0.0, scale: 0.4, rotation: 20.0 * t.as_seconds(), fit: FitMode::Fit };
    let copies = placements((80.0, 60.0), SIZE, Time::seconds(0.5), Some((Time::seconds(0.1), 180.0)), moving, 0.0);
    assert!(copies.len() > 1);
    let mut l = layer(&img, &look, &luts, SIZE);
    l.placements = copies;
    check("motion blur", &[l], SIZE, 0.005);
}

#[test]
fn transitions_are_drawn_alike() {
    let luts = LutLibrary::new(None);
    let a = picture(96, 64, 7);
    let b = picture(96, 64, 8);
    let small = picture(40, 30, 9);
    let look = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    use TransitionKind as K;
    let kinds = [K::ZoomIn, K::ZoomOut, K::Spin, K::WhipPanLeft, K::WhipPanUp, K::SlideRight, K::PushDown, K::Glitch,
                 K::Flash, K::LightLeak, K::LumaFade];
    for kind in kinds {
        for progress in [0.3, 0.52, 0.7] {
            let mut out = layer(&a, &look, &luts, SIZE);
            out.moving = Some(Moving { kind, incoming: false, progress, time: Time::seconds(2.0) });
            let mut inc = layer(&b, &look, &luts, SIZE);
            inc.moving = Some(Moving { kind, incoming: true, progress, time: Time::seconds(2.0) });
            check(&format!("{kind:?} at {progress}"), &[out, inc], SIZE, 0.01);
        }
        // A picture in picture keeps its own edges.
        let mut pip = layer(&small, &look, &luts, SIZE);
        pip.placements = identity(SIZE, &small).into_iter()
            .map(|_| placement((40.0, 30.0), (96.0, 64.0), &ClipTransform { x: 0.1, y: 0.0, scale: 0.5, rotation: 0.0, fit: FitMode::Fit }, 0.0))
            .collect();
        pip.moving = Some(Moving { kind, incoming: true, progress: 0.6, time: Time::seconds(2.0) });
        check(&format!("{kind:?} picture in picture"), &[pip], SIZE, 0.01);
    }
    // Dips, wipes and dissolves.
    let mut d = layer(&a, &look, &luts, SIZE);
    d.dip = Some((1.0, 0.4, false));
    d.strength = 0.7;
    check("dip", &[d], SIZE, 0.0);
    let mut w = layer(&b, &look, &luts, SIZE);
    w.wipe = Some((0.2, 0.65));
    check("wipe", &[layer(&a, &look, &luts, SIZE), w], SIZE, 0.0);
}

#[test]
fn blend_modes_are_drawn_alike() {
    let luts = LutLibrary::new(None);
    let under = picture(96, 64, 10);
    let over = picture(64, 48, 11);
    for mode in ["normal", "multiply", "screen", "overlay", "softLight", "hardLight", "darken", "lighten", "colorDodge",
                 "colorBurn", "difference", "exclusion", "add", "hue", "saturation", "color", "luminosity"] {
        let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
        let look = ClipLook::read(&clip_with(vec![], json!({}), vec![], mode));
        let mut top = layer(&over, &look, &luts, SIZE);
        top.placements = vec![placement((64.0, 48.0), (96.0, 64.0),
                                        &ClipTransform { x: 0.1, y: 0.05, scale: 0.8, rotation: 0.0, fit: FitMode::Fit }, 0.0)];
        top.strength = 0.8;
        check(mode, &[layer(&under, &plain, &luts, SIZE), top], SIZE, 0.002);
    }
}

#[test]
fn adjustment_layers_and_compound_clips() {
    let luts = LutLibrary::new(None);
    let a = picture(96, 64, 12);
    let b = picture(50, 40, 13);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    let graded = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 2}))],
                                           json!({"saturation": 0.2, "exposure": 0.5}),
                                           vec![json!({"shape": "ellipse", "width": key(0.7), "height": key(0.7)})], "normal"));
    let mut adjust = layer(&a, &graded, &luts, SIZE);
    adjust.source = LayerSource::Canvas;
    adjust.pixel_scale = 1.0;
    let mut pip = layer(&b, &plain, &luts, SIZE);
    pip.placements = vec![placement((50.0, 40.0), (96.0, 64.0),
                                    &ClipTransform { x: -0.2, y: 0.1, scale: 0.5, rotation: 0.0, fit: FitMode::Fit }, 0.0)];
    check("adjustment", &[layer(&a, &plain, &luts, SIZE), pip, adjust], SIZE, 0.002);

    let inner = vec![layer(&a, &plain, &luts, SIZE), {
        let mut l = layer(&b, &plain, &luts, SIZE);
        l.placements = vec![placement((50.0, 40.0), (96.0, 64.0), &ClipTransform { x: 0.2, y: 0.0, scale: 0.4, rotation: 0.0, fit: FitMode::Fit }, 0.0)];
        l
    }];
    let mut compound = layer(&a, &graded, &luts, SIZE);
    compound.source = LayerSource::Nested(inner);
    compound.placements = vec![placement((96.0, 64.0), (96.0, 64.0), &ClipTransform { x: 0.1, y: 0.0, scale: 0.7, rotation: 5.0, fit: FitMode::Fit }, 0.0)];
    compound.pixel_scale = 1.0;
    check("compound", &[layer(&b, &plain, &luts, SIZE), compound], SIZE, 0.002);
}

#[test]
fn eight_bit_pictures_in() {
    let luts = LutLibrary::new(None);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    let (w, h) = (24u32, 16u32);
    let rgba: Vec<u8> = (0..w * h).flat_map(|i| [(i * 7 % 256) as u8, (i * 13 % 256) as u8, (255 - i % 256) as u8,
                                                  if i % 5 == 0 { 100 } else { 255 }]).collect();
    // Premultiplied BGRA: no colour above its alpha.
    let bgra: Vec<u8> = rgba.chunks(4).flat_map(|p| { let a = p[3] as u32; [(p[2] as u32 * a / 255) as u8, (p[1] as u32 * a / 255) as u8, (p[0] as u32 * a / 255) as u8, p[3]] }).collect();
    let tmp = Image::new(w as usize, h as usize);
    for (pixels, is_bgra) in [(&rgba, false), (&bgra, true)] {
        let mut l = layer(&tmp, &plain, &luts, (w, h));
        l.source = LayerSource::Rgba8 { size: (w, h), pixels, bgra: is_bgra, premultiplied: is_bgra };
        check(if is_bgra { "bgra in" } else { "rgba in" }, &[l], (w, h), 0.0);
    }
}

/// `export::picture::to_nv12` (private to the export), as it is.
fn to_nv12(bgra: &[u8], w: usize, h: usize) -> Vec<u8> {
    fn luma(b: i32, g: i32, r: i32) -> u8 { ((47 * r + 157 * g + 16 * b + 128) / 256 + 16).clamp(0, 255) as u8 }
    let mut out = vec![0u8; w * h * 3 / 2];
    let (y_plane, uv_plane) = out.split_at_mut(w * h);
    for pair in 0..h / 2 {
        for x in (0..w).step_by(2) {
            let (mut sb, mut sg, mut sr) = (0i32, 0i32, 0i32);
            for dy in 0..2 {
                for dx in 0..2 {
                    let (yy, xx) = (pair * 2 + dy, x + dx);
                    let i = (yy * w + xx) * 4;
                    let (b, g, r) = (bgra[i] as i32, bgra[i + 1] as i32, bgra[i + 2] as i32);
                    y_plane[yy * w + xx] = luma(b, g, r);
                    sb += b; sg += g; sr += r;
                }
            }
            let (b, g, r) = ((sb + 2) / 4, (sg + 2) / 4, (sr + 2) / 4);
            uv_plane[pair * w + x] = ((-26 * r - 86 * g + 112 * b + 128 * 256 + 128) / 256).clamp(0, 255) as u8;
            uv_plane[pair * w + x + 1] = ((112 * r - 102 * g - 10 * b + 128 * 256 + 128) / 256).clamp(0, 255) as u8;
        }
    }
    out
}

#[test]
fn nv12_in_and_out() {
    let Some(r) = renderer() else { return };
    let mut r = r.lock();
    let luts = LutLibrary::new(None);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    // A frame turned into NV12 by the export's own code, then read back in: close to where it started.
    let (w, h) = (32u32, 16u32);
    let img = picture(w as usize, h as usize, 14);
    let opaque = Image::generate(w as usize, h as usize, |x, y| { let p = img.at(x, y); [p[0] / p[3], p[1] / p[3], p[2] / p[3], 1.0] });
    let cpu = cpu_frame(&[layer(&opaque, &plain, &luts, (w, h))], (w, h));
    // The card's NV12 of its frame is what the export would make of that frame, byte for byte.
    let frame = r.render_frame(&[layer(&opaque, &plain, &luts, (w, h))], (w, h));
    let mut gpu_bgra = vec![];
    r.read_bgra(&frame, &mut gpu_bgra);
    let mut gpu_nv12 = vec![];
    r.read_nv12(&frame, &mut gpu_nv12);
    assert_eq!(gpu_nv12, to_nv12(&gpu_bgra, w as usize, h as usize));
    let nv12 = to_nv12(&cpu, w as usize, h as usize);

    let (luma, chroma) = nv12.split_at((w * h) as usize);
    let mut l = layer(&opaque, &plain, &luts, (w, h));
    l.source = LayerSource::Nv12 { size: (w, h), luma, luma_stride: w, chroma, chroma_stride: w, yuv: Yuv::default() };
    let back = gpu_frame(&mut r, &[l], (w, h));
    // Colour is kept at half the size, so sharp colour edges soften: compared on average.
    let mean: f64 = back.iter().zip(&cpu).map(|(a, b)| a.abs_diff(*b) as f64).sum::<f64>() / back.len() as f64;
    assert!(mean < 6.0, "{mean}");
}

#[test]
fn one_nv12_texture_in() {
    let Some(r) = renderer() else { return };
    let mut r = r.lock();
    if !r.device().features().contains(wgpu::Features::TEXTURE_FORMAT_NV12) {
        eprintln!("skipped: this adapter has no NV12 textures");
        return;
    }
    // wgpu can't write into an NV12 texture (only a decoder can), so this checks that its two planes are read
    // without validation errors; the conversion itself is `in_nv12`, checked with planes in memory above.
    let luts = LutLibrary::new(None);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    let (w, h) = (32u32, 16u32);
    let texture = r.device().create_texture(&wgpu::TextureDescriptor {
        label: None, size: wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 }, mip_level_count: 1,
        sample_count: 1, dimension: wgpu::TextureDimension::D2, format: wgpu::TextureFormat::NV12,
        usage: wgpu::TextureUsages::TEXTURE_BINDING, view_formats: &[],
    });
    let tmp = Image::new(w as usize, h as usize);
    let mut a = layer(&tmp, &plain, &luts, (w, h));
    a.source = LayerSource::Nv12Texture { texture: &texture, yuv: Yuv::default() };
    assert_eq!(gpu_frame(&mut r, &[a], (w, h)).len(), (w * h * 4) as usize);
}

#[test]
fn vhs_is_drawn_alike_noise_included() {
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 15);
    // Strong noise and no softening, so any difference in the random numbers would show.
    let look = ClipLook::read(&clip_with(vec![effect("vhs", json!({"amount": 0.9, "noise": 1.0, "scanlines": 0.6, "lines": 40, "bleed": 2})),
                                              effect("invert", json!({"amount": 0.3}))],
                                         json!({"exposure": 0.3}), vec![], "normal"));
    assert!(!needs_cpu(&look.effects));
    for t in [0.0, 1.25, 7.7] {
        let mut l = layer(&img, &look, &luts, SIZE);
        l.pixel_scale = 0.3;
        l.source_time = Time::seconds(t);
        check(&format!("vhs at {t}"), &[l], SIZE, 0.002);
    }
}

#[test]
fn frames_one_after_another_reuse_pictures() {
    let Some(r) = renderer() else { return };
    let mut r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 16);
    let look = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 8}))], json!({"exposure": 0.2}), vec![], "normal"));
    let first = gpu_frame(&mut r, &[layer(&img, &look, &luts, SIZE)], SIZE);
    let pictures = r.engine.slots_alive();
    for _ in 0..5 { assert_eq!(gpu_frame(&mut r, &[layer(&img, &look, &luts, SIZE)], SIZE), first); }
    assert_eq!(r.engine.slots_alive(), pictures);
}

/// CPU against GPU on a 1080p frame of three layers with a few effects. Run with
/// `cargo test -p destinova-studio --release benchmark -- --ignored --nocapture`.
#[test]
#[ignore]
fn benchmark_1080p_three_layers() {
    let Some(r) = renderer() else { return };
    let mut r = r.lock();
    let luts = LutLibrary::new(None);
    let size = (1920u32, 1080u32);
    let a = picture(1920, 1080, 1);
    let b = picture(1920, 1080, 2);
    let c = picture(1280, 720, 3);
    let bgra: Vec<u8> = {
        let mut v = vec![0; 1920 * 1080 * 4];
        b.write_bgra_premultiplied(&mut v);
        v
    };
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
    let make = || {
        let l0 = layer(&a, &base, &luts, size);
        let mut l1 = layer(&a, &middle, &luts, size);
        l1.source = LayerSource::Rgba8 { size, pixels: &bgra, bgra: true, premultiplied: true };
        l1.strength = 0.6;
        let mut l2 = layer(&c, &top, &luts, size);
        l2.placements = vec![placement((1280.0, 720.0), (1920.0, 1080.0),
                                       &ClipTransform { x: 0.25, y: 0.25, scale: 0.4, rotation: 3.0, fit: FitMode::Fit }, 0.0)];
        for l in [&mut l1, &mut l2] { l.pixel_scale = 1.0; }
        vec![l0, l1, l2]
    };
    let layers = make();
    let time = |f: &mut dyn FnMut()| {
        f();
        let start = std::time::Instant::now();
        let n = 5;
        for _ in 0..n { f(); }
        start.elapsed().as_secs_f64() * 1000.0 / n as f64
    };
    let cpu = time(&mut || { std::hint::black_box(cpu_frame(&layers, size)); });
    let mut out = vec![];
    let gpu = time(&mut || {
        let frame = r.render_frame(&layers, size);
        r.read_bgra(&frame, &mut out);
    });
    let gpu_nv12 = time(&mut || {
        let frame = r.render_frame(&layers, size);
        r.read_nv12(&frame, &mut out);
    });
    let gpu_only = time(&mut || {
        r.render_frame(&layers, size);
        let _ = r.device().poll(wgpu::PollType::wait_indefinitely());
    });
    eprintln!("1080p, three layers: CPU {cpu:.1} ms; GPU {gpu_only:.1} ms drawn, {gpu:.1} ms with BGRA read back, \
               {gpu_nv12:.1} ms with NV12 read back");
    let (worst, off) = difference(&cpu_frame(&layers, size), &{ let f = r.render_frame(&layers, size); let mut v = vec![]; r.read_bgra(&f, &mut v); v });
    eprintln!("difference: largest {worst}, {:.4}% of values more than 2 apart", off * 100.0);
}
