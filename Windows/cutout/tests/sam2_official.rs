//! SAM 2.1 in Rust against Meta's own video predictor, on the video models/compare_with_official.py makes.
//! Needs the models and ONNX Runtime, so it runs only when told where they are:
//!   CUTOUT_ORT=…/libonnxruntime.so CUTOUT_MODELS=…/onnx CUTOUT_COMPARE=…/compare cargo test -p cutout --features onnx --release
#![cfg(feature = "onnx")]

use cutout::backend::{CancelToken, Prompt, SegmentationBackend};
use cutout::runtime::Runtime;
use cutout::sam2::Sam2;
use cutout::RgbaImage;
use editor_core::Time;
use std::path::PathBuf;

#[test]
fn follows_the_subject_as_the_official_predictor_does() {
    let (Ok(ort), Ok(models), Ok(work)) = (std::env::var("CUTOUT_ORT"), std::env::var("CUTOUT_MODELS"), std::env::var("CUTOUT_COMPARE")) else {
        eprintln!("skipped: set CUTOUT_ORT, CUTOUT_MODELS and CUTOUT_COMPARE");
        return;
    };
    let work = PathBuf::from(work);
    let info = std::fs::read_to_string(work.join("point.txt")).unwrap();
    let parts: Vec<&str> = info.split([' ', ',']).collect();
    let (w, h, n): (u32, u32, usize) = (parts[0].parse().unwrap(), parts[1].parse().unwrap(), parts[2].parse().unwrap());
    let (px, py): (f32, f32) = (parts[3].parse().unwrap(), parts[4].parse().unwrap());
    let raw = std::fs::read(work.join("frames.rgba")).unwrap();
    let size = (w * h * 4) as usize;
    let frames: Vec<RgbaImage> = (0..n).map(|i| RgbaImage { width: w, height: h, data: raw[i * size..(i + 1) * size].to_vec() }).collect();
    let logits = std::fs::read(work.join("official.f32")).unwrap();
    let plane = (w * h) as usize;
    let official = |i: usize| -> Vec<bool> {
        logits[i * plane * 4..(i + 1) * plane * 4].chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap()) > 0.0).collect()
    };

    let sam = Sam2::load(&Runtime::load(&PathBuf::from(ort)).unwrap(), &PathBuf::from(models)).unwrap();
    let prompt = Prompt { include: vec![(px / w as f32, py / h as f32)], ..Default::default() };
    let cancel = CancelToken::new();
    let started = std::time::Instant::now();
    let (mut tracker, first) = sam.start(&frames[0], Time(0), &prompt, false, &cancel).unwrap();
    let mut worst = 1.0f64;
    for i in 0..n {
        let seg = if i == 0 { first.clone() } else { tracker.next(&frames[i], Time(i as i64), &cancel).unwrap() };
        let mine: Vec<bool> = seg.matte.values.iter().map(|&v| v > 32767).collect();
        let theirs = official(i);
        let both = mine.iter().zip(&theirs).filter(|(a, b)| **a && **b).count();
        let either = mine.iter().zip(&theirs).filter(|(a, b)| **a || **b).count().max(1);
        let iou = both as f64 / either as f64;
        println!("frame {i:2}: IoU {iou:.4} ({} vs {} pixels), confidence {:.2}",
                 mine.iter().filter(|&&a| a).count(), theirs.iter().filter(|&&a| a).count(), seg.confidence);
        worst = worst.min(iou);
    }
    println!("{n} frames in {:.1} s on this machine (CPU)", started.elapsed().as_secs_f64());
    assert!(worst > 0.99, "worst IoU {worst}");
}
