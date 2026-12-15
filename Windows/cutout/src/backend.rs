//! The local segmentation interface: whatever finds the subject (a model on the graphics card, a system service,
//! or mattes the user brought in) sits behind [`SegmentationBackend`], so the renderer, the saved format and the
//! correction tools never depend on which one it is.

use crate::image::RgbaImage;
use crate::matte::Matte;
use editor_core::Time;
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// Asked to stop; checked by backends between steps and by the job runner between frames.
#[derive(Clone, Default, Debug)]
pub struct CancelToken(Arc<AtomicBool>);

impl CancelToken {
    pub fn new() -> CancelToken { CancelToken::default() }
    pub fn cancel(&self) { self.0.store(true, Ordering::SeqCst) }
    pub fn is_cancelled(&self) -> bool { self.0.load(Ordering::SeqCst) }
}

/// What the user said about the subject on one frame. Points are fractions of the shown picture.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Prompt {
    /// Points on the subject (a click chooses one subject).
    pub include: Vec<(f32, f32)>,
    /// Points that aren't the subject.
    pub exclude: Vec<(f32, f32)>,
    /// A hand-corrected matte for this frame, when there is one: the backend should keep to it.
    pub corrected: Option<Matte>,
}

/// One frame's result.
#[derive(Clone, Debug, PartialEq)]
pub struct Segmentation {
    pub matte: Matte,
    /// 0…1: how sure the backend is that this is the chosen subject.
    pub confidence: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub enum BackendError {
    Cancelled,
    /// The backend can't run here (no model installed, no suitable graphics card, …), in words for the user.
    Unavailable(String),
    Failed(String),
}

impl std::fmt::Display for BackendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BackendError::Cancelled => write!(f, "cancelled"),
            BackendError::Unavailable(why) | BackendError::Failed(why) => write!(f, "{why}"),
        }
    }
}

pub trait SegmentationBackend: Send + Sync {
    /// For the saved asset's record.
    fn name(&self) -> &str;
    fn version(&self) -> &str;
    /// Whether real subject extraction is done (false: the backend only passes on mattes it was given).
    fn extracts_subjects(&self) -> bool;
    /// The subject on `frame` (at media time `time`). `previous` is the result for the neighbouring frame in the
    /// direction of travel, when propagating; `prompt` is set on the frame the user clicked or corrected.
    fn segment(&self, frame: &RgbaImage, time: Time, prompt: Option<&Prompt>, previous: Option<&Segmentation>,
               cancel: &CancelToken) -> Result<Segmentation, BackendError>;
}

/// Mattes the user supplied (made elsewhere, or a test's known answer), handed back by time. It finds nothing by
/// itself: the cutout it gives is only as good as what it was given. A frame it has nothing for comes back empty
/// with confidence 0, so the job runner marks it lost.
pub struct SuppliedMattes {
    mattes: BTreeMap<Time, Matte>,
    width: u32,
    height: u32,
}

impl SuppliedMattes {
    pub fn new(width: u32, height: u32, mattes: impl IntoIterator<Item = (Time, Matte)>) -> SuppliedMattes {
        SuppliedMattes { mattes: mattes.into_iter().collect(), width, height }
    }
}

impl SegmentationBackend for SuppliedMattes {
    fn name(&self) -> &str { "Supplied mattes" }
    fn version(&self) -> &str { "1" }
    fn extracts_subjects(&self) -> bool { false }
    fn segment(&self, _: &RgbaImage, time: Time, prompt: Option<&Prompt>, _: Option<&Segmentation>,
               cancel: &CancelToken) -> Result<Segmentation, BackendError> {
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        if let Some(m) = prompt.and_then(|p| p.corrected.clone()) { return Ok(Segmentation { matte: m, confidence: 1.0 }); }
        Ok(match self.mattes.get(&time) {
            Some(m) => Segmentation { matte: m.clone(), confidence: 1.0 },
            None => Segmentation { matte: Matte::empty(self.width, self.height, crate::Precision::Bits8), confidence: 0.0 },
        })
    }
}
