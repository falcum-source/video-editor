//! ONNX Runtime from its library file, on the graphics card when it can be, with a tiny model (tests/data/tiny.onnx:
//! a 3 × 3 edge filter and a logistic) whose answer is known. Runs when CUTOUT_ORT names the library. With
//! CUTOUT_EXPECT_DIRECTML=1 (the Windows check, which installs the DirectML build) the library must support it.
#![cfg(feature = "onnx")]

use cutout::runtime::{Device, Preference, Runtime};
use ort::value::Tensor;
use std::path::PathBuf;

fn run(runtime: &Runtime) -> Vec<f32> {
    let model = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/data/tiny.onnx");
    let mut session = runtime.open(&model, "tiny").unwrap();
    let x: Vec<f32> = (0..64).map(|i| i as f32 / 64.0).collect();
    let outputs = session.run(vec![("x", Tensor::from_array((vec![1usize, 1, 8, 8], x)).unwrap().into_dyn())]).unwrap();
    outputs[0].try_extract_tensor::<f32>().unwrap().1.to_vec()
}

#[test]
fn runs_a_model_on_the_best_device_and_on_the_processor() {
    let Ok(library) = std::env::var("CUTOUT_ORT") else {
        eprintln!("skipped: set CUTOUT_ORT");
        return;
    };
    let fastest = Runtime::load(&PathBuf::from(library.clone())).unwrap();
    println!("DirectML in this library: {}", fastest.supports_graphics_card());
    if std::env::var("CUTOUT_EXPECT_DIRECTML").as_deref() == Ok("1") {
        assert!(fastest.supports_graphics_card(), "the DirectML build of ONNX Runtime was expected");
    }
    let y = run(&fastest);
    println!("ran on {:?}", fastest.device());
    // From ONNX Runtime in Python on the same input.
    let close = |a: f32, b: f32| (a - b).abs() < 1e-4;
    assert!(close(y[0], 0.535_098_4) && close(y[1], 0.527_316_5) && close(y[3 * 8 + 3], 0.5));
    assert!(close(y.iter().sum(), 28.475_811));

    let processor = Runtime::load_with(&PathBuf::from(library), Preference::ProcessorOnly).unwrap();
    let z = run(&processor);
    assert_eq!(processor.device(), Some(Device::Processor));
    assert!(y.iter().zip(&z).all(|(a, b)| close(*a, *b)));
}
