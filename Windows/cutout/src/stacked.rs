//! The cutout as shipped: SAM 2 chooses the subject and follows it through the video; on every frame BEN2 draws
//! its edge (hair, blur) and [`crate::stack`] keeps BEN2's foreground that belongs to SAM's subject. Measured
//! against known mattes in models/benchmark_edges.py ("stack (crop)").

use crate::backend::{BackendError, CancelToken, Prompt, Segmentation, SegmentationBackend, Tracker};
use crate::ben2::{self, Ben2};
use crate::image::RgbaImage;
use crate::matte::{Matte, Precision};
use crate::sam2::Sam2;
use crate::stack;
use editor_core::Time;

pub struct Stacked {
    pub sam: Sam2,
    pub edges: Ben2,
}

/// SAM's probability plane refined by BEN2: a first pass over the whole frame finds how far the subject reaches
/// (stray hair, a blur trail), then BEN2 looks again at a square around it, where it sees the edge in more detail.
fn refine(edges: &Ben2, frame: &RgbaImage, sam: &[f32], whole: Option<Vec<f32>>, following: bool) -> Result<Vec<f32>, BackendError> {
    let (w, h) = (frame.width as usize, frame.height as usize);
    let whole = match whole { Some(p) => p, None => edges.alpha_at_size(frame)? };
    let first = stack::stack(sam, &whole, w, h, following);
    let reach: Vec<bool> = first.iter().zip(sam).map(|(&a, &p)| a > 0.05 || p > 0.5).collect();
    let b = stack::crop_box(&reach, w, h);
    let close = edges.alpha_at_size(&ben2::crop(frame, b))?;
    let mut cropped = vec![0f32; w * h];
    let cw = b.2 - b.0;
    for y in b.1..b.3 {
        cropped[y * w + b.0..y * w + b.2].copy_from_slice(&close[(y - b.1) * cw..(y - b.1 + 1) * cw]);
    }
    Ok(stack::stack(sam, &cropped, w, h, following))
}

fn matte(frame: &RgbaImage, plane: &[f32]) -> Matte { Matte::from_coverage(frame.width, frame.height, Precision::Bits16, plane) }

impl SegmentationBackend for Stacked {
    fn name(&self) -> &str { "SAM 2.1 Hiera Tiny + BEN2 Base" }
    fn version(&self) -> &str { "stack-1" }
    fn extracts_subjects(&self) -> bool { true }

    fn start(&self, frame: &RgbaImage, time: Time, prompt: &Prompt, reverse: bool, cancel: &CancelToken)
             -> Result<(Box<dyn Tracker>, Segmentation), BackendError> {
        if prompt.corrected.is_some() {
            // The user's own matte is the answer on this frame; SAM follows it from here.
            let (inner, seg) = self.sam.start(frame, time, prompt, reverse, cancel)?;
            return Ok((Box::new(StackedTracker { inner, edges: self.edges.clone() }), seg));
        }
        let single = prompt.include.len() == 1 && prompt.exclude.is_empty();
        let chosen = if single { self.sam.candidates(frame, prompt.include[0]).ok() } else { None };
        let (inner, seg) = if let Some((candidates, ious)) = chosen {
            // One click: of SAM's three readings (part, larger part, whole), the one matching BEN2's object under
            // the click, refined, becomes the matte SAM follows.
            if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
            let (w, h) = (frame.width as usize, frame.height as usize);
            let whole = self.edges.alpha_at_size(frame)?;
            let (x, y) = prompt.include[0];
            let pick = stack::select_subject(&candidates, &ious, &whole, w, h, (x * w as f32) as usize, (y * h as f32) as usize);
            if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
            let refined = refine(&self.edges, frame, &candidates[pick], Some(whole), false)?;
            let start = Prompt { corrected: Some(matte(frame, &refined)), ..prompt.clone() };
            let (inner, _) = self.sam.start(frame, time, &start, reverse, cancel)?;
            // SAM scores its "whole" reading low even when it's right, so the click's confidence is its best reading's.
            let sure = ious.iter().copied().fold(0.0f32, f32::max).clamp(0.0, 1.0);
            (inner, Segmentation { matte: matte(frame, &refined), confidence: sure })
        } else {
            let (inner, seg) = self.sam.start(frame, time, prompt, reverse, cancel)?;
            let refined = refine(&self.edges, frame, &seg.matte.coverage(), None, false)?;
            (inner, Segmentation { matte: matte(frame, &refined), confidence: seg.confidence })
        };
        Ok((Box::new(StackedTracker { inner, edges: self.edges.clone() }), seg))
    }
}

struct StackedTracker {
    inner: Box<dyn Tracker>,
    edges: Ben2,
}

impl Tracker for StackedTracker {
    fn next(&mut self, frame: &RgbaImage, time: Time, cancel: &CancelToken) -> Result<Segmentation, BackendError> {
        let seg = self.inner.next(frame, time, cancel)?;
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        let refined = refine(&self.edges, frame, &seg.matte.coverage(), None, true)?;
        Ok(Segmentation { matte: matte(frame, &refined), confidence: seg.confidence })
    }
}
