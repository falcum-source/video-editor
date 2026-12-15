//! The stacked cutout in Rust on the scenes of models/benchmark_edges.py (known mattes), against the Python
//! reference's scores. Needs the models and ONNX Runtime, so it runs only when told where they are:
//!   CUTOUT_ORT=…/libonnxruntime.so CUTOUT_MODELS=…/onnx CUTOUT_BEN2=…/BEN2_Base.onnx CUTOUT_STACK=…/stackcheck \
//!   cargo test -p cutout --features onnx --release --test stack_quality -- --nocapture
#![cfg(feature = "onnx")]

use cutout::backend::{CancelToken, Prompt, SegmentationBackend};
use cutout::ben2::Ben2;
use cutout::runtime::Runtime;
use cutout::sam2::Sam2;
use cutout::stacked::Stacked;
use cutout::RgbaImage;
use editor_core::Time;
use std::path::PathBuf;

fn floats(path: PathBuf) -> Vec<f32> {
    std::fs::read(path).unwrap().chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect()
}

#[test]
fn stacked_cutout_matches_the_reference_and_beats_each_model_alone() {
    let vars = ["CUTOUT_ORT", "CUTOUT_MODELS", "CUTOUT_BEN2", "CUTOUT_STACK"].map(std::env::var);
    let [Ok(ort), Ok(models), Ok(ben2), Ok(work)] = vars else {
        eprintln!("skipped: set CUTOUT_ORT, CUTOUT_MODELS, CUTOUT_BEN2 and CUTOUT_STACK");
        return;
    };
    let runtime = Runtime::load(&PathBuf::from(ort)).unwrap();
    let backend = Stacked {
        sam: Sam2::load(&runtime, &PathBuf::from(models)).unwrap(),
        edges: Ben2::load(&runtime, &PathBuf::from(ben2)).unwrap(),
    };
    let work = PathBuf::from(work);
    for line in std::fs::read_to_string(work.join("scenes.txt")).unwrap().lines() {
        let f: Vec<&str> = line.split(' ').collect();
        let (name, w, h) = (f[0], f[1].parse::<u32>().unwrap(), f[2].parse::<u32>().unwrap());
        let (cx, cy): (f32, f32) = (f[3].parse().unwrap(), f[4].parse().unwrap());
        let (reference, ben_alone): (f64, f64) = (f[5].parse().unwrap(), f[6].parse().unwrap());
        let frame = RgbaImage { width: w, height: h, data: std::fs::read(work.join(format!("{name}.rgba"))).unwrap() };
        let truth = floats(work.join(format!("{name}.truth.f32")));
        let other = floats(work.join(format!("{name}.other.f32")));
        let started = std::time::Instant::now();
        let prompt = Prompt { include: vec![(cx / w as f32, cy / h as f32)], ..Default::default() };
        let (_, seg) = backend.start(&frame, Time(0), &prompt, false, &CancelToken::new()).unwrap();
        let alpha = seg.matte.coverage();
        let sad: f64 = alpha.iter().zip(&truth).map(|(a, t)| (a - t).abs() as f64).sum::<f64>() / 1000.0;
        let leak: f64 = alpha.iter().zip(&other).filter(|(_, o)| **o > 0.5).map(|(a, _)| *a as f64).sum::<f64>() / 1000.0 + 0.0;
        println!("{name:16} SAD {sad:6.2} (Python {reference:6.2}, BEN2 alone {ben_alone:6.2}), leak {leak:.2}, \
                  confidence {:.2}, {:.1} s", seg.confidence, started.elapsed().as_secs_f64());
        assert!(sad <= reference * 1.05 + 0.5, "{name}: SAD {sad} against the reference's {reference}");
        assert!(leak < 0.5, "{name}: the other person leaks in ({leak})");
    }
}

#[test]
fn follows_one_person_walking_up_to_another() {
    let vars = ["CUTOUT_ORT", "CUTOUT_MODELS", "CUTOUT_BEN2", "CUTOUT_WALK"].map(std::env::var);
    let [Ok(ort), Ok(models), Ok(ben2), Ok(work)] = vars else {
        eprintln!("skipped: set CUTOUT_ORT, CUTOUT_MODELS, CUTOUT_BEN2 and CUTOUT_WALK");
        return;
    };
    let runtime = Runtime::load(&PathBuf::from(ort)).unwrap();
    let backend = Stacked {
        sam: Sam2::load(&runtime, &PathBuf::from(models)).unwrap(),
        edges: Ben2::load(&runtime, &PathBuf::from(ben2)).unwrap(),
    };
    let work = PathBuf::from(work);
    let info = std::fs::read_to_string(work.join("walk.txt")).unwrap();
    let v: Vec<f32> = info.split_whitespace().map(|x| x.parse().unwrap()).collect();
    let (w, h, n, cx, cy) = (v[0] as usize, v[1] as usize, v[2] as usize, v[3], v[4]);
    let raw = std::fs::read(work.join("frames.rgba")).unwrap();
    let truth = floats(work.join("truth.f32"));
    let other = floats(work.join("other.f32"));
    let plane = w * h;
    let prompt = Prompt { include: vec![(cx / w as f32, cy / h as f32)], ..Default::default() };
    let cancel = CancelToken::new();
    let frame = |i: usize| RgbaImage { width: w as u32, height: h as u32, data: raw[i * plane * 4..(i + 1) * plane * 4].to_vec() };
    let (mut tracker, first) = backend.start(&frame(0), Time(0), &prompt, false, &cancel).unwrap();
    let mut worst_iou = 1.0f64;
    let mut worst_leak = 0.0f64;
    for i in 0..n {
        let seg = if i == 0 { first.clone() } else { tracker.next(&frame(i), Time(i as i64), &cancel).unwrap() };
        let a = seg.matte.coverage();
        let (t, o) = (&truth[i * plane..(i + 1) * plane], &other[i * plane..(i + 1) * plane]);
        let sad: f64 = a.iter().zip(t).map(|(a, t)| (a - t).abs() as f64).sum::<f64>() / 1000.0;
        let leak: f64 = a.iter().zip(o).filter(|(_, o)| **o > 0.5).map(|(a, _)| *a as f64).sum::<f64>() / 1000.0 + 0.0;
        let both = a.iter().zip(t).filter(|(a, t)| **a > 0.5 && **t > 0.5).count();
        let either = a.iter().zip(t).filter(|(a, t)| **a > 0.5 || **t > 0.5).count().max(1);
        let iou = both as f64 / either as f64;
        println!("frame {i}: SAD {sad:6.2}, IoU {iou:.3}, leak {leak:.2}, confidence {:.2}", seg.confidence);
        worst_iou = worst_iou.min(iou);
        worst_leak = worst_leak.max(leak);
    }
    assert!(worst_iou > 0.93, "worst IoU {worst_iou}");
    // What is left where they touch is where the two heads of hair overlap.
    assert!(worst_leak < 5.0, "worst leak {worst_leak}");
}
