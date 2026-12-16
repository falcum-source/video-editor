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
    /// A box around the subject (x0, y0, x1, y1), from a box or a lasso drawn round it.
    pub bbox: Option<[f32; 4]>,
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
    /// Finds the subject on the frame the user clicked or corrected, and returns a tracker that follows it from
    /// there frame by frame: forwards in time, or backwards when `reverse`.
    fn start(&self, frame: &RgbaImage, time: Time, prompt: &Prompt, reverse: bool, cancel: &CancelToken)
             -> Result<(Box<dyn Tracker>, Segmentation), BackendError>;
}

/// Follows one subject through consecutive frames (each call the next frame in the tracker's direction). It keeps
/// whatever memory of earlier frames its model needs.
pub trait Tracker: Send {
    fn next(&mut self, frame: &RgbaImage, time: Time, cancel: &CancelToken) -> Result<Segmentation, BackendError>;
}

/// Mattes the user supplied (made elsewhere, or a test's known answer), handed back by time. It finds nothing by
/// itself: the cutout it gives is only as good as what it was given. A frame it has nothing for comes back empty
/// with confidence 0, so the job runner marks it lost.
pub struct SuppliedMattes {
    mattes: Arc<BTreeMap<Time, Matte>>,
    width: u32,
    height: u32,
}

impl SuppliedMattes {
    pub fn new(width: u32, height: u32, mattes: impl IntoIterator<Item = (Time, Matte)>) -> SuppliedMattes {
        SuppliedMattes { mattes: Arc::new(mattes.into_iter().collect()), width, height }
    }

    fn lookup(&self, time: Time) -> Segmentation {
        lookup(&self.mattes, self.width, self.height, time)
    }
}

fn lookup(mattes: &BTreeMap<Time, Matte>, width: u32, height: u32, time: Time) -> Segmentation {
    match mattes.get(&time) {
        Some(m) => Segmentation { matte: m.clone(), confidence: 1.0 },
        None => Segmentation { matte: Matte::empty(width, height, crate::Precision::Bits8), confidence: 0.0 },
    }
}

struct SuppliedTracker { mattes: Arc<BTreeMap<Time, Matte>>, width: u32, height: u32 }

impl Tracker for SuppliedTracker {
    fn next(&mut self, _: &RgbaImage, time: Time, cancel: &CancelToken) -> Result<Segmentation, BackendError> {
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        Ok(lookup(&self.mattes, self.width, self.height, time))
    }
}

impl SegmentationBackend for SuppliedMattes {
    fn name(&self) -> &str { "Supplied mattes" }
    fn version(&self) -> &str { "1" }
    fn extracts_subjects(&self) -> bool { false }
    fn start(&self, _: &RgbaImage, time: Time, prompt: &Prompt, _: bool, cancel: &CancelToken)
             -> Result<(Box<dyn Tracker>, Segmentation), BackendError> {
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        let first = match &prompt.corrected {
            Some(m) => Segmentation { matte: m.clone(), confidence: 1.0 },
            None => self.lookup(time),
        };
        let tracker = SuppliedTracker { mattes: self.mattes.clone(), width: self.width, height: self.height };
        Ok((Box::new(tracker), first))
    }
}
