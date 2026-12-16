//! The card's pictures against the processor's: the same small synthetic frames drawn both ways and compared at
//! the 8-bit frame the export writes. They run on whatever adapter wgpu finds, Mesa's software Vulkan (lavapipe)
//! on a Linux machine without a graphics card; with none at all they are skipped with a note.

use super::*;
use super::bench::{clip_with, cpu_frame, effect, identity, key, layer, picture};
use crate::export::plan::placement;
use editor_core::{ClipTransform, FitMode};
use serde_json::json;

/// A renderer on the test run's one device, with the turn on it (`test_renderer`).
struct Card { _turn: parking_lot::MutexGuard<'static, ()>, r: GpuRenderer }

impl Card {
    fn lock(&mut self) -> &mut GpuRenderer { &mut self.r }
}

fn renderer() -> Option<Card> { test_renderer().map(|(_turn, r)| Card { _turn, r }) }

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
    let Some(mut r) = renderer() else { return };
    engine::trace(|| format!("check {name}"));
    let cpu = cpu_frame(layers, size);
    let gpu = gpu_frame(r.lock(), layers, size);
    let (worst, off) = difference(&cpu, &gpu);
    if off > share {
        // Where they differ most, for the message.
        let i = cpu.iter().zip(&gpu).enumerate().max_by_key(|(_, (a, b))| a.abs_diff(**b)).map(|(i, _)| i).unwrap();
        let px = i / 4;
        panic!("{name}: {:.3}% of values differ by more than 2 (largest {worst}); pixel ({}, {}) cpu {:?} gpu {:?}",
               off * 100.0, px % size.0 as usize, px / size.0 as usize, &cpu[px * 4..px * 4 + 4], &gpu[px * 4..px * 4 + 4]);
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
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 17);
    let look = ClipLook::read(&clip_with(vec![effect("invert", json!({"amount": 0.5}))], json!({}), vec![], "normal"));
    let kept = r.upload_still(&img);
    let mut l = layer(&img, &look, &luts, SIZE);
    l.source = LayerSource::Texture { texture: &kept, encoding: Encoding::Linear };
    let gpu = gpu_frame(r, &[l], SIZE);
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
        effect("crop", json!({"left": 0.2, "top": 0.1, "right": 0.15, "bottom": 0.3, "feather": 0.1})),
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
fn hdr_clips_are_read_and_tone_mapped_alike() {
    use crate::render::hdr::HdrSource;
    use editor_core::hdr::{ColorPrimariesKind, HdrToneMapping, TransferFunction};
    let luts = LutLibrary::new(None);
    // Code values across the whole range, so the highlights (PQ above 0.58, HLG above 0.75) are covered.
    let img = Image::generate(96, 64, |x, y| {
        let v = (x as f32 + 96.0 * (y % 4) as f32) / (96.0 * 4.0);
        let c = [v, (v * 0.8 + 0.1).min(1.0), 1.0 - v].map(crate::render::color::to_linear);
        [c[0], c[1], c[2], 1.0]
    });
    let cases = [
        (TransferFunction::Pq, ColorPrimariesKind::Rec2020, Some(HdrToneMapping::Natural)),
        (TransferFunction::Pq, ColorPrimariesKind::Rec2020, Some(HdrToneMapping::Highlights)),
        (TransferFunction::Pq, ColorPrimariesKind::P3, Some(HdrToneMapping::Clip)),
        (TransferFunction::Hlg, ColorPrimariesKind::Rec2020, Some(HdrToneMapping::Natural)),
        (TransferFunction::Hlg, ColorPrimariesKind::Rec2020, None),
    ];
    for (transfer, primaries, mapping) in cases {
        for look_json in [json!({}), json!({"exposure": -0.5, "saturation": 1.3})] {
            let base = ClipLook::read(&clip_with(vec![effect("vignette", json!({"intensity": 0.4, "radius": 1}))], look_json.clone(), vec![], "normal"));
            let look = ClipLook { hdr: Some(HdrSource::new(transfer, primaries, mapping)), ..base };
            check(&format!("{transfer:?} {primaries:?} {mapping:?} {look_json}"), &[layer(&img, &look, &luts, SIZE)], SIZE, 0.002);
        }
    }
}

/// An HDR video's frame read in 10 bits (16-bit RGBA in the file's coding) is drawn as the processor draws it, its
/// fine steps kept: a ramp's neighbouring 10-bit codes stay apart after the PQ reading.
#[test]
fn ten_bit_hdr_frames_are_read_alike() {
    use crate::render::hdr::HdrSource;
    use editor_core::hdr::{ColorPrimariesKind, HdrToneMapping, TransferFunction};
    let luts = LutLibrary::new(None);
    // 10-bit codes (shifted up to 16 bits as P010 is), a slow ramp across, a colour down.
    let (w, h) = SIZE;
    let pixels: Vec<u16> = (0..h).flat_map(|y| (0..w).flat_map(move |x| {
        let code = |v: u32| ((v.min(1023)) << 6) as u16 | ((v.min(1023)) >> 4) as u16;
        [code(300 + x * 4), code(200 + y * 6), code(700 - x * 3), 65535]
    })).collect();
    // Only its size is used: the layer's placing.
    let shape = Image::new(w as usize, h as usize);
    let mut steps = 0;
    for (transfer, mapping) in [(TransferFunction::Pq, Some(HdrToneMapping::Natural)), (TransferFunction::Hlg, None)] {
        for look_json in [json!({}), json!({"exposure": 0.4, "contrast": 1.2})] {
            let base = ClipLook::read(&clip_with(vec![], look_json.clone(), vec![], "normal"));
            let look = ClipLook { hdr: Some(HdrSource::new(transfer, ColorPrimariesKind::Rec2020, mapping)), ..base };
            let mut l = layer(&shape, &look, &luts, SIZE);
            l.source = LayerSource::Rgba16 { size: SIZE, pixels: &pixels };
            let frame = cpu_frame(std::slice::from_ref(&l), SIZE);
            // Not all one colour: the ramp shows.
            steps += frame.chunks(4).take(w as usize).collect::<std::collections::HashSet<_>>().len();
            check(&format!("16 bits {transfer:?} {look_json}"), &[l], SIZE, 0.002);
        }
    }
    assert!(steps > 40, "{steps}");
}

#[test]
fn titles_animate_on_the_card_alike() {
    use crate::render::title_motion::{words_centre, TitleState};
    let luts = LutLibrary::new(None);
    // Words: a block off the middle, on clear.
    let mut img = Image::new(96, 64);
    for y in 20..34 { for x in 30..80 { img.px[y * 96 + x] = [0.7, 0.6 * ((x % 7) as f32 / 7.0), 0.2, 1.0]; } }
    let look = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    for state in [TitleState { opacity: 0.6, scale: 1.0, offset_y: 0.0 }, TitleState { opacity: 1.0, scale: 0.55, offset_y: 0.0 },
                  TitleState { opacity: 0.8, scale: 1.3, offset_y: 0.7 }, TitleState { opacity: 1.0, scale: 1.0, offset_y: -1.2 }] {
        let mut l = layer(&img, &look, &luts, SIZE);
        l.title_motion = TitleMotion::new(&state, 10.0, words_centre(&img));
        assert!(l.title_motion.is_some());
        check(&format!("title {state:?}"), &[l], SIZE, 0.002);
    }
}

#[test]
fn ten_bit_frames_are_made_alike() {
    use crate::render::hdr::HdrSource;
    use editor_core::hdr::{ColorPrimariesKind, ProjectDynamicRange as R, TransferFunction};
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 21);
    for range in [R::Sdr, R::Pq, R::Hlg] {
        let base = ClipLook::read(&clip_with(vec![effect("vignette", json!({"intensity": 0.4, "radius": 1}))], json!({"saturation": 1.2}), vec![], "normal"));
        // For HDR, an HDR clip kept bright (above white), as an HDR export keeps it.
        let look = match range {
            R::Sdr => base,
            _ => ClipLook { hdr: Some(HdrSource::new(TransferFunction::Pq, ColorPrimariesKind::Rec2020, None)), ..base },
        };
        let layers = [layer(&img, &look, &luts, SIZE)];
        let mut canvas = Image::new(SIZE.0 as usize, SIZE.1 as usize);
        canvas.px.iter_mut().for_each(|p| *p = [0.0, 0.0, 0.0, 1.0]);
        super::bench::cpu_layers(&layers, &mut canvas);
        let mut cpu = vec![];
        if range == R::Sdr { crate::export::to_p010(&canvas, &mut cpu); } else { crate::export::to_p010_hdr(&canvas, &mut cpu, range); }
        r.render_frame(&layers, SIZE);
        let mut gpu = vec![];
        r.read_p010(range, &mut gpu);
        assert_eq!(gpu.len(), cpu.len());
        let worst = cpu.iter().zip(&gpu).map(|(a, b)| ((a >> 6) as i32 - (b >> 6) as i32).abs()).max().unwrap();
        let off = cpu.iter().zip(&gpu).filter(|(a, b)| ((**a >> 6) as i32 - (**b >> 6) as i32).abs() > 4).count();
        assert!(off * 500 < cpu.len() && worst <= 2, "{range:?}: {off} of {} values more than 4 of 1023 apart (largest {worst})", cpu.len());
        // Brighter than white survives in HDR.
        if range != R::Sdr { assert!(gpu[..(SIZE.0 * SIZE.1) as usize].iter().any(|v| (v >> 6) > 600), "{range:?}"); }
    }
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

        // Lumetri's tone, creative section, sharpen and vignette (editor_core::color).
        json!({"grade": {"tone": {"highlights": -0.6, "shadows": 0.5, "whites": 0.3, "blacks": -0.4}}}),
        json!({"grade": {"creative": {"vibrance": 0.8, "fadedFilm": 0.4, "shadowTintHue": 210, "shadowTintAmount": 0.7,
                                      "highlightTintHue": 30, "highlightTintAmount": 0.6, "tintBalance": 0.3}},
               "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.5}}),
        json!({"grade": {"creative": {"sharpen": 0.8}}}),
        json!({"grade": {"creative": {"sharpen": -0.7}}}),
        json!({"grade": {"vignette": {"amount": -0.8, "midpoint": 0.3, "roundness": 0.6, "feather": 0.5}}}),
        // The hue and saturation curves, and the secondary's new parts (editor_core::color).
        json!({"grade": {"curves": {"hueVsHue": pts(&[(0.0, 1.3), (0.4, 0.8), (0.8, 1.0)]), "hueVsLuma": pts(&[(0.1, 1.4), (0.6, 0.7)]),
                                     "lumaVsSaturation": pts(&[(0.0, 0.4), (0.5, 1.5), (1.0, 0.9)]),
                                     "saturationVsSaturation": pts(&[(0.0, 1.6), (1.0, 0.6)])}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 40, "hueSoftness": 20, "hueShift": 30, "saturation": 1.2,
                                        "contrast": 0.5, "temperature": -0.6, "tint": 0.4}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 60, "hueSoftness": 20, "showMask": true, "maskPreview": "colorOnBlack"}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 60, "hueSoftness": 20, "showMask": true, "maskPreview": "whiteOnBlack"}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 50, "hueSoftness": 10, "saturation": 0.2, "blur": 0.8}}}),
        json!({"grade": {"secondary": {"hue": 20, "hueRange": 50, "hueSoftness": 10, "brightness": 0.2, "blur": 1.0},
                         "creative": {"sharpen": 0.4}}}),
        // Several secondaries, each keyed on what the ones before it left; a blurred key in the middle.
        json!({"grade": {"secondaries": [
            {"hue": 20, "hueRange": 40, "hueSoftness": 20, "hueShift": 120, "saturation": 1.3},
            {"hue": 140, "hueRange": 40, "hueSoftness": 20, "brightness": -0.1, "invert": true},
            {"hue": 200, "hueRange": 60, "hueSoftness": 20, "saturation": 0.3, "contrast": 0.4}]}}),
        json!({"grade": {"secondaries": [
            {"hue": 20, "hueRange": 40, "hueSoftness": 20, "hueShift": 120},
            {"hue": 140, "hueRange": 50, "hueSoftness": 10, "saturation": 0.2, "blur": 0.8},
            {"hue": 200, "hueRange": 60, "hueSoftness": 20, "temperature": 0.5, "tint": -0.3}],
                         "creative": {"sharpen": 0.3}}}),
        json!({"grade": {"secondaries": [
            {"hue": 20, "hueRange": 50, "hueSoftness": 10, "brightness": 0.2, "blur": 0.6},
            {"hue": 200, "hueRange": 60, "hueSoftness": 20, "showMask": true, "maskPreview": "colorOnGray"}]}}),
        json!({"grade": {"vignette": {"amount": 0.6, "midpoint": 0.5, "roundness": -0.8, "feather": 0.2},
                         "tone": {"shadows": 0.3}, "creative": {"vibrance": -0.5, "sharpen": 0.4}}}),
    ];
    for (i, c) in cases.into_iter().enumerate() {
        let look = ClipLook::read(&clip_with(vec![], c.clone(), vec![], "normal"));
        assert!(!look.color.is_identity(), "case {i} was read as no change: {c}");
        check(&format!("colour {i}"), &[layer(&img, &look, &luts, SIZE)], SIZE, 0.002);
    }
    // An HDR clip drawn for HDR keeps its light above white through the grade and the vignette.
    use crate::render::hdr::HdrSource;
    use editor_core::hdr::{ColorPrimariesKind, TransferFunction};
    let bright = Image::generate(96, 64, |x, y| { let v = 0.2 + 3.0 * x as f32 / 96.0 + y as f32 / 64.0; [v, v * 0.8, v * 0.6, 1.0] });
    let base = ClipLook::read(&clip_with(vec![], json!({"grade": {"tone": {"highlights": -0.4},
        "vignette": {"amount": -0.5, "midpoint": 0.4}}}), vec![], "normal"));
    let look = ClipLook { hdr: Some(HdrSource::new(TransferFunction::Pq, ColorPrimariesKind::Rec2020, None)), ..base };
    check("colour, HDR kept", &[layer(&bright, &look, &luts, SIZE)], SIZE, 0.002);
}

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
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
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
    let back = gpu_frame(r, &[l], (w, h));
    // Colour is kept at half the size, so sharp colour edges soften: compared on average.
    let mean: f64 = back.iter().zip(&cpu).map(|(a, b)| a.abs_diff(*b) as f64).sum::<f64>() / back.len() as f64;
    assert!(mean < 6.0, "{mean}");
}

#[test]
fn one_nv12_texture_in() {
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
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
    assert_eq!(gpu_frame(r, &[a], (w, h)).len(), (w * h * 4) as usize);
    // The same texture as bytes (the preview's slow-motion neighbours): read without validation errors.
    let mut rgba = vec![];
    r.nv12_to_rgba(&texture, &mut rgba);
    assert_eq!(rgba.len(), (w * h * 4) as usize);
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
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 16);
    let look = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 8}))], json!({"exposure": 0.2}), vec![], "normal"));
    let first = gpu_frame(r, &[layer(&img, &look, &luts, SIZE)], SIZE);
    // The second frame settles the pool: the last frame's canvas is kept (for a 10-bit read) while the next is drawn.
    assert_eq!(gpu_frame(r, &[layer(&img, &look, &luts, SIZE)], SIZE), first);
    let pictures = r.engine.slots_alive();
    for _ in 0..5 { assert_eq!(gpu_frame(r, &[layer(&img, &look, &luts, SIZE)], SIZE), first); }
    assert_eq!(r.engine.slots_alive(), pictures);
}

/// CPU against GPU on synthetic 1080p frames (`bench::synthetic`, as `--benchmark` runs it). Run with
/// `cargo test -p destinova-studio --release benchmark -- --ignored --nocapture`.
#[test]
#[ignore]
fn benchmark_1080p_three_layers() {
    let Some(mut r) = renderer() else { return };
    let line = super::bench::synthetic(r.lock(), (1920, 1080), 5);
    eprintln!("{line}");
}

/// What the renderer costs at the start and in memory (item 23). Run with
/// `cargo test -p destinova-studio --release memory_and_start -- --ignored --nocapture`.
#[test]
#[ignore]
fn memory_and_start() {
    let start = std::time::Instant::now();
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    eprintln!("renderer made in {:?}", start.elapsed());
    eprintln!("every pipeline compiled in {:?}", r.engine.warm_up());
    for size in [(1920u32, 1080u32), (3840, 2160), (1920, 1080)] {
        eprintln!("{}", super::bench::synthetic(r, size, 4));
        let (bytes, count) = r.engine.pool_bytes();
        eprintln!("  pool after: {count} pictures, {:.0} MB: {}", bytes as f64 / 1e6, r.engine.pool_kinds());
    }
    r.trim();
    eprintln!("  after trim: {:?}", r.engine.pool_bytes());
}

/// Pictures of a size the frames stopped using go after a few frames, not a second; `trim` lets go of the rest.
#[test]
fn unused_sizes_are_let_go() {
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    r.trim();
    // The app compiles the pipelines on a thread of its own while frames are drawn; the tests otherwise don't.
    r.engine.compile_the_rest();
    let luts = LutLibrary::new(None);
    let look = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 6}))], json!({}), vec![], "normal"));
    let big = picture(64, 48, 1);
    let small = picture(32, 24, 2);
    r.render_frame(&[layer(&big, &look, &luts, (64, 48))], (64, 48));
    let kinds = |r: &GpuRenderer| r.engine.pool_kinds();
    assert!(kinds(r).contains("64x48"));
    for _ in 0..5 { r.render_frame(&[layer(&small, &look, &luts, (32, 24))], (32, 24)); }
    assert!(!kinds(r).contains("64x48"), "{}", kinds(r));
    r.trim();
    assert_eq!(r.engine.slots_alive(), 1, "only the last frame's canvas is kept: {}", kinds(r));
    // A budget for idle pictures: the longest unused go first, what is in use stays.
    for _ in 0..2 { r.render_frame(&[layer(&big, &look, &luts, (64, 48))], (64, 48)); }
    let (before, _) = r.engine.pool_bytes();
    r.engine.keep_within(0);
    let (after, count) = r.engine.pool_bytes();
    assert!(after < before && count == 1, "{before} → {after} bytes, {count} left: {}", kinds(r));
}

/// Remove background with made masks: see-through, a blurred copy and a colour behind, feathered or not.
#[test]
fn remove_background_is_drawn_alike() {
    use crate::render::effects::SubjectMatte;
    use crate::render::look::SubjectRef;
    use cutout::matte::Matte;
    use std::sync::Arc;
    #[derive(Debug)]
    struct Known(Arc<Matte>);
    impl SubjectMatte for Known {
        fn at(&self, t: Time) -> Option<Arc<Matte>> { (t >= Time::seconds(1.25) && t < Time::seconds(1.3)).then(|| self.0.clone()) }
    }
    let luts = LutLibrary::new(None);
    let img = picture(96, 64, 2);
    // A 12 × 8 mask: an oval subject, shown at the layer's time (1.25 s).
    let mask: Vec<u8> = (0..8).flat_map(|y| (0..12).map(move |x| {
        let (dx, dy) = ((x as f32 - 5.5) / 4.0, (y as f32 - 3.5) / 3.0);
        if dx * dx + dy * dy < 1.0 { 255 } else if dx * dx + dy * dy < 1.4 { 128 } else { 0 }
    })).collect();
    let masks: Arc<dyn SubjectMatte + Send> = Arc::new(Known(Arc::new(Matte::from_gray8(12, 8, &mask))));
    let cases = [
        json!({"feather": 0}),
        json!({"feather": 6}),
        json!({"feather": 3, "background": 1, "blur": 8}),
        json!({"feather": 4, "background": 2, "hue": 200, "saturation": 0.8, "brightness": 0.9}),
    ];
    for values in cases {
        let name = format!("removeBackground {values}");
        let mut look = ClipLook::read(&clip_with(vec![effect("removeBackground", values)], json!({}), vec![], "normal"));
        look.subject = Some(SubjectRef(masks.clone()));
        let mut l = layer(&img, &look, &luts, SIZE);
        l.pixel_scale = 1.0;
        let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
        let mut untouched = layer(&img, &plain, &luts, SIZE);
        untouched.pixel_scale = 1.0;
        assert!(difference(&cpu_frame(&[untouched], SIZE), &cpu_frame(std::slice::from_ref(&l), SIZE)).0 > 4, "{name} changed nothing");
        check(&name, &[l], SIZE, 0.0);
    }
}

/// The preview's shortcut (`shrink_before_effects`): a big picture drawn small is halved before its effects, which
/// are scaled to match, so the frame looks as the export's does (close, not to the pixel) for less work.
#[test]
fn the_preview_shrinks_before_effects_and_looks_the_same() {
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let img = picture(384, 256, 4);
    let look = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 6})), effect("vignette", json!({"intensity": 0.6, "radius": 1}))],
                                         json!({"exposure": 0.2, "grade": {"creative": {"sharpen": 0.5}}}), vec![], "normal"));
    let mut l = layer(&img, &look, &luts, SIZE);
    // 384 wide into a 96-wide frame: a quarter of its size, halved twice first.
    l.pixel_scale = 1.0;
    let exact = gpu_frame(r, std::slice::from_ref(&l), SIZE);
    r.shrink_before_effects = true;
    let start = std::time::Instant::now();
    let quick = gpu_frame(r, std::slice::from_ref(&l), SIZE);
    eprintln!("shrunk first: {:?}", start.elapsed());
    r.shrink_before_effects = false;
    let (worst, share) = difference(&exact, &quick);
    let mean = exact.iter().zip(&quick).map(|(a, b)| (*a as i32 - *b as i32).abs() as f64).sum::<f64>() / exact.len() as f64;
    assert!(mean < 2.0 && worst < 40, "worst {worst}, {share:.3} of pixels differ, mean {mean:.2}");
    assert_ne!(exact, quick, "the shortcut was taken");
    // A large blur in the preview is made on a smaller picture: close to the exact one.
    let big = ClipLook::read(&clip_with(vec![effect("gaussianBlur", json!({"radius": 30}))], json!({}), vec![], "normal"));
    let img = picture(96, 64, 5);
    let mut l = layer(&img, &big, &luts, SIZE);
    l.pixel_scale = 1.0;
    let exact = gpu_frame(r, std::slice::from_ref(&l), SIZE);
    r.shrink_before_effects = true;
    let quick = gpu_frame(r, std::slice::from_ref(&l), SIZE);
    r.shrink_before_effects = false;
    let mean = exact.iter().zip(&quick).map(|(a, b)| (*a as i32 - *b as i32).abs() as f64).sum::<f64>() / exact.len() as f64;
    let worst = exact.iter().zip(&quick).map(|(a, b)| a.abs_diff(*b)).max().unwrap_or(0);
    assert!(mean < 2.5 && worst < 12, "a large blur, made small: mean {mean:.2}, worst {worst}");
    assert_ne!(exact, quick, "the large blur's shortcut was taken");
}

/// NV12 laid out for a copy into a texture's planes (rows padded to 256 bytes, the colour plane at a 512-byte
/// boundary) holds the same bytes as the NV12 read back for the encoder.
#[test]
fn padded_nv12_is_the_same_nv12() {
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let (w, h) = (98u32, 66u32);
    let img = picture(w as usize, h as usize, 6);
    let look = ClipLook::read(&clip_with(vec![], json!({"saturation": 1.3}), vec![], "normal"));
    let frame = r.render_frame(&[layer(&img, &look, &luts, (w, h))], (w, h));
    let mut tight = vec![];
    r.read_nv12(&frame, &mut tight);
    let pitch = w.div_ceil(256) * 256;
    let chroma = (pitch * h).div_ceil(512) * 512;
    let size = (chroma + pitch * (h / 2)).div_ceil(4) as u64 * 4;
    let buffer = r.device().create_buffer(&wgpu::BufferDescriptor {
        label: None, size, usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC, mapped_at_creation: false,
    });
    r.nv12_into(&frame, &buffer, pitch, chroma);
    let padded = r.engine.read_buffer_now(&buffer, size);
    let (w, h, pitch, chroma) = (w as usize, h as usize, pitch as usize, chroma as usize);
    let mut unpacked = vec![];
    for y in 0..h { unpacked.extend_from_slice(&padded[y * pitch..y * pitch + w]); }
    for y in 0..h / 2 { unpacked.extend_from_slice(&padded[chroma + y * pitch..chroma + y * pitch + w]); }
    assert_eq!(unpacked.len(), tight.len());
    assert!(unpacked == tight, "the padded NV12 differs");
}

/// The scopes counted on the card are the processor's (crate::scopes) of the same frame, shrunk the same way.
#[test]
fn scopes_counted_on_the_card_are_the_processors() {
    use crate::scopes::{FramePixels, ScopeAnalysis, ScopeKind, SCOPE_WIDTH};
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    for (w, h) in [(96u32, 64u32), (700, 300)] {
        let img = picture(w as usize, h as usize, 7);
        let look = ClipLook::read(&clip_with(vec![], json!({"saturation": 1.4, "temperature": 0.3}), vec![], "normal"));
        let frame = r.render_frame(&[layer(&img, &look, &luts, (w, h))], (w, h));
        let mut rgba = vec![];
        r.read_rgba(&frame, &mut rgba);
        let small = FramePixels::shrink(w as usize, h as usize, &rgba, SCOPE_WIDTH);
        let kinds = ScopeKind::ALL;
        let cpu = ScopeAnalysis::analyse(&small, &kinds, 128, 128);
        let card = r.scopes(&frame, &kinds, SCOPE_WIDTH, 128, 128);
        assert_eq!(card.waveform, cpu.waveform, "{w}×{h} waveform");
        assert_eq!(card.parade, cpu.parade, "{w}×{h} parade");
        assert_eq!(card.histogram, cpu.histogram, "{w}×{h} histogram");
        // The vectorscope's cells are worked out in single precision on the card: a pixel may land next door.
        let (a, b) = (card.vectorscope.unwrap(), cpu.vectorscope.unwrap());
        let total: u32 = b.counts.iter().sum();
        let moved: u32 = a.counts.iter().zip(&b.counts).map(|(x, y)| x.abs_diff(*y)).sum::<u32>() / 2;
        assert_eq!(a.counts.iter().sum::<u32>(), total);
        assert!(moved * 100 <= total, "{w}×{h}: {moved} of {total} vectorscope pixels moved");
    }
}

/// `cargo test -p destinova-studio --release scope_timings -- --ignored --nocapture`: a scope of the program frame,
/// as before (the frame read back, shrunk and counted on the processor) and on the card (only counts read back).
#[test]
#[ignore]
fn scope_timings() {
    use crate::scopes::{FramePixels, ScopeAnalysis, ScopeKind, SCOPE_LEVELS, SCOPE_VECTOR, SCOPE_WIDTH};
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    for (w, h) in [(1920u32, 1080u32), (3840, 2160)] {
        let img = picture(w as usize, h as usize, 8);
        let frame = r.render_frame(&[layer(&img, &plain, &luts, (w, h))], (w, h));
        for kind in ScopeKind::ALL {
            let time = |f: &mut dyn FnMut()| { f(); let s = std::time::Instant::now(); for _ in 0..5 { f(); } s.elapsed().as_secs_f64() * 200.0 };
            let before = time(&mut || {
                let mut rgba = vec![];
                r.read_rgba(&frame, &mut rgba);
                let small = FramePixels::shrink(w as usize, h as usize, &rgba, SCOPE_WIDTH);
                let _ = ScopeAnalysis::analyse(&small, &[kind], SCOPE_LEVELS, SCOPE_VECTOR);
            });
            let after = time(&mut || { let _ = r.scopes(&frame, &[kind], SCOPE_WIDTH, SCOPE_LEVELS, SCOPE_VECTOR); });
            eprintln!("scope {:?} {w}×{h}: before {before:.1} ms (read back, shrink, count), on the card {after:.1} ms", kind);
        }
    }
}

/// A plain SDR video shows with the grey levels it has, whichever way its pictures reach the renderer: a grey ramp
/// as NV12 (video range and full range; in memory and as the card's planes), as 8-bit Rec. 709 (bytes and a
/// texture), through the colour pass with next to no change, and on the processor. Each frame's values are the
/// ramp's within 2 (the owner's game footage showed far too dark; this rules the decoding and drawing out).
#[test]
fn a_grey_ramp_keeps_its_values_on_every_path() {
    let Some(mut r) = renderer() else { return };
    let r = r.lock();
    let luts = LutLibrary::new(None);
    let (w, h) = (256u32, 4u32);
    let plain = ClipLook::read(&clip_with(vec![], json!({}), vec![], "normal"));
    // An exposure too small to see sends the picture through the colour pass.
    let nearly = ClipLook::read(&clip_with(vec![], json!({"exposure": 0.0001}), vec![], "normal"));
    assert!(!nearly.color.is_identity());
    let want: Vec<u8> = (0..w * h).map(|i| (i % w) as u8).collect();
    let rgba: Vec<u8> = want.iter().flat_map(|&v| [v, v, v, 255]).collect();
    let nv12 = |full: bool| -> Vec<u8> {
        let mut out: Vec<u8> = want.iter().map(|&v| if full { v } else { (16.0 + v as f64 * 219.0 / 255.0).round() as u8 }).collect();
        out.extend(std::iter::repeat_n(128u8, (w * h / 2) as usize));
        out
    };
    let compare = |name: &str, got: &[u8]| {
        let worst = got.chunks(4).zip(&want).map(|(p, &v)| (0..3).map(|k| p[k].abs_diff(v)).max().unwrap()).max().unwrap();
        let mid = got[(128 + w as usize) * 4];
        assert!(worst <= 2, "{name}: off by up to {worst}; 128 came out as {mid}");
    };
    let tmp = Image::new(w as usize, h as usize);
    fn with<'a>(source: LayerSource<'a>, img: &'a Image, look: &'a ClipLook, luts: &'a LutLibrary, size: (u32, u32)) -> LayerInput<'a> {
        let mut l = layer(img, look, luts, size);
        l.source = source;
        l
    }
    for full in [false, true] {
        let bytes = nv12(full);
        let (luma, chroma) = bytes.split_at((w * h) as usize);
        let yuv = Yuv { bt601: false, full_range: full };
        let range = if full { "full" } else { "video" };
        for look in [&plain, &nearly] {
            let src = LayerSource::Nv12 { size: (w, h), luma, luma_stride: w, chroma, chroma_stride: w, yuv };
            compare(&format!("NV12 in memory, {range} range, colour {}", !look.color.is_identity()), &gpu_frame(r, &[with(src, &tmp, look, &luts, (w, h))], (w, h)));
        }
        // The planes as textures, as a hardware decoder's are read.
        let plane = |format, size: (u32, u32), data: &[u8], bpp: u32| {
            let t = r.device().create_texture(&wgpu::TextureDescriptor {
                label: None, size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 }, mip_level_count: 1,
                sample_count: 1, dimension: wgpu::TextureDimension::D2, format,
                usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST, view_formats: &[],
            });
            r.queue().write_texture(t.as_image_copy(), data,
                wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(size.0 * bpp), rows_per_image: Some(size.1) },
                wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 });
            t
        };
        let y = plane(wgpu::TextureFormat::R8Unorm, (w, h), luma, 1);
        let uv = plane(wgpu::TextureFormat::Rg8Unorm, (w / 2, h / 2), chroma, 2);
        let src = LayerSource::Nv12Textures { luma: &y, chroma: &uv, yuv };
        compare(&format!("NV12 planes on the card, {range} range"), &gpu_frame(r, &[with(src, &tmp, &plain, &luts, (w, h))], (w, h)));
    }
    let src = LayerSource::Rgba8 { size: (w, h), pixels: &rgba, bgra: false, premultiplied: false };
    compare("8-bit bytes", &gpu_frame(r, &[with(src, &tmp, &plain, &luts, (w, h))], (w, h)));
    let t = r.device().create_texture(&wgpu::TextureDescriptor {
        label: None, size: wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 }, mip_level_count: 1,
        sample_count: 1, dimension: wgpu::TextureDimension::D2, format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST, view_formats: &[],
    });
    r.queue().write_texture(t.as_image_copy(), &rgba,
        wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(w * 4), rows_per_image: Some(h) },
        wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 });
    let src = LayerSource::Texture { texture: &t, encoding: Encoding::Rec709 { premultiplied: false } };
    compare("Rec. 709 texture", &gpu_frame(r, &[with(src, &tmp, &plain, &luts, (w, h))], (w, h)));
    // The processor, from the same bytes.
    let img = Image::from_rgba(w as usize, h as usize, &rgba);
    for look in [&plain, &nearly] {
        compare(&format!("processor, colour {}", !look.color.is_identity()), &cpu_frame(&[layer(&img, look, &luts, (w, h))], (w, h)));
    }
}

/// Radiant glow on the card draws what the processor draws: a few bright spots and a gradient, with each of its
/// switches.
#[test]
fn radiant_glow_is_drawn_alike() {
    let luts = LutLibrary::new(None);
    let img = Image::generate(160, 90, |x, y| {
        let spot = [(40, 30), (120, 60), (80, 45)].iter().any(|&(sx, sy): &(usize, usize)| x.abs_diff(sx) <= 1 && y.abs_diff(sy) <= 1);
        let v = if spot { 6.0 } else { x as f32 / 160.0 * 0.8 };
        [v, v * 0.7, v * 0.4, 1.0]
    });
    for params in [
        json!({}),
        json!({"radius": 400, "exposure": 1.5, "falloff": 0.2, "quality": 12}),
        json!({"threshold": 0.3, "smoothness": 1.0, "tintAmount": 0.7, "tintHue": 200, "saturation": 1.6, "chromatic": 0.8}),
        json!({"luminanceOnly": 1, "blend": 1, "radius": 20, "quality": 4}),
        json!({"glowOnly": 1, "radius": 60}),
    ] {
        let look = ClipLook::read(&clip_with(vec![effect("radiantGlow", params.clone())], json!({}), vec![], "normal"));
        let mut l = layer(&img, &look, &luts, (160, 90));
        l.pixel_scale = 0.2;
        check(&format!("radiant glow {params}"), &[l], (160, 90), 0.01);
    }
}
