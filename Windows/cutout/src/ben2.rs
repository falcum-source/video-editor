//! BEN2 Base (PramaLLC, MIT) as an edge model: given a picture, how much of each pixel is foreground, with hair and
//! motion blur drawn softly. It doesn't know which subject the user means; [`crate::stack`] combines it with SAM 2.
//! Preprocessing as BEN2's own code does it (Pillow's Lanczos to 1024 × 1024, ImageNet mean and spread), but
//! without its per-picture stretch of the result to 0…1, which would make the matte flicker from frame to frame.

use crate::backend::BackendError;
use crate::image::RgbaImage;
use crate::resample::{self, Filter};
use crate::runtime::Runtime;
use ort::session::Session;
use ort::value::Tensor;
use std::path::Path;
use std::sync::{Arc, Mutex};

const SIZE: usize = 1024;
const MEAN: [f32; 3] = [0.485, 0.456, 0.406];
const SPREAD: [f32; 3] = [0.229, 0.224, 0.225];

#[derive(Clone)]
pub struct Ben2 {
    session: Arc<Mutex<Session>>,
}

fn err(e: impl std::fmt::Display) -> BackendError { BackendError::Failed(format!("BEN2: {e}")) }

impl Ben2 {
    pub fn load(runtime: &Runtime, file: &Path) -> Result<Ben2, BackendError> {
        Ok(Ben2 { session: Arc::new(Mutex::new(runtime.open(file, "BEN2_Base")?)) })
    }

    /// Foreground coverage of `picture`, 1024 × 1024.
    pub fn alpha(&self, picture: &RgbaImage) -> Result<Vec<f32>, BackendError> {
        let rgb = resample::pillow_rgb(picture, SIZE, SIZE, Filter::Lanczos);
        let mut planar = vec![0f32; 3 * SIZE * SIZE];
        for (i, px) in rgb.chunks_exact(3).enumerate() {
            for c in 0..3 { planar[c * SIZE * SIZE + i] = (px[c] as f32 / 255.0 - MEAN[c]) / SPREAD[c]; }
        }
        let input = Tensor::from_array((vec![1usize, 3, SIZE, SIZE], planar)).map_err(err)?;
        let mut session = self.session.lock().unwrap_or_else(|e| e.into_inner());
        let name = session.inputs()[0].name().to_string();
        let outputs = session.run(vec![(name, input.into_dyn())]).map_err(err)?;
        let out = &outputs[0];
        if let Ok((_, data)) = out.try_extract_tensor::<f32>() { return Ok(data.to_vec()); }
        let (_, data) = out.try_extract_tensor::<half::f16>().map_err(err)?;
        Ok(data.iter().map(|v| v.to_f32()).collect())
    }

    /// Foreground coverage at `picture`'s own size (bilinear, as the benchmark).
    pub fn alpha_at_size(&self, picture: &RgbaImage) -> Result<Vec<f32>, BackendError> {
        let a = self.alpha(picture)?;
        Ok(resample::bilinear(&a, SIZE, SIZE, picture.width as usize, picture.height as usize))
    }
}

/// The part of `frame` inside (x0, y0, x1, y1).
pub fn crop(frame: &RgbaImage, (x0, y0, x1, y1): (usize, usize, usize, usize)) -> RgbaImage {
    let w = frame.width as usize;
    let mut data = Vec::with_capacity((x1 - x0) * (y1 - y0) * 4);
    for y in y0..y1 { data.extend_from_slice(&frame.data[(y * w + x0) * 4..(y * w + x1) * 4]); }
    RgbaImage { width: (x1 - x0) as u32, height: (y1 - y0) as u32, data }
}
