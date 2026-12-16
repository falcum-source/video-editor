//! Making mattes off the UI thread: from the frame the user clicked or corrected, forwards and/or backwards
//! through the clip, with progress, cancellation, a memory cap, and a stop (or flag) where the subject is unsure,
//! lost or the scene changes. A result names what it was made for ([`JobKey`]); one made for an older revision or
//! another file is thrown away by [`JobResult::is_current`] instead of being saved.

use crate::backend::{BackendError, CancelToken, Prompt, SegmentationBackend};
use crate::dmat::{encode_frame, EncodedFrame, FrameEntry, FrameFlags};
use crate::image::RgbaImage;
use crate::matte::{Matte, Precision};
use editor_core::{Id, Time};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::sync::Arc;

/// Gives the source's frames: decoded on the job's thread, one at a time, so only one is ever held.
pub trait FrameSource: Send {
    /// Every frame's presentation time and duration, in media time, in order.
    fn frames(&self) -> Vec<(Time, Time)>;
    fn frame(&mut self, index: usize) -> Result<RgbaImage, String>;
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JobKey {
    pub media_id: Id,
    pub source_revision: String,
    pub correction_revision: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Propagation { Forward, Backward, Both }

#[derive(Clone, Debug)]
pub struct JobRequest {
    pub key: JobKey,
    /// The frame the prompt is on.
    pub start: usize,
    pub prompt: Prompt,
    /// More prompts on other frames (the user's corrections): where the job reaches one, the subject is found
    /// afresh from it and followed on from there. Frame index and prompt.
    pub corrections: Vec<(usize, Prompt)>,
    pub propagation: Propagation,
    /// Don't go past these frames (inclusive), e.g. the clip's used range.
    pub first: usize,
    pub last: usize,
    pub precision: Precision,
    /// Below this confidence a frame is marked unsure; below `stop_confidence` propagation stops there.
    pub unsure_confidence: f32,
    pub stop_confidence: f32,
    /// Stop a direction at a scene change (else only mark it).
    pub stop_at_scene_cut: bool,
    /// The compressed frames kept may not pass this many bytes; the job stops there with what it has.
    pub memory_cap: usize,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Stop {
    Done,
    Cancelled,
    MemoryCap,
    /// Where a direction stopped early: the frame index, and why.
    Early(Vec<(usize, StopReason)>),
    Failed(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StopReason { SceneCut, Lost }

#[derive(Debug)]
pub struct JobResult {
    pub key: JobKey,
    /// Sorted by time.
    pub frames: Vec<EncodedFrame>,
    pub stop: Stop,
}

impl JobResult {
    pub fn is_current(&self, now: &JobKey) -> bool { &self.key == now }
}

pub struct JobHandle {
    pub cancel: CancelToken,
    done: Arc<AtomicUsize>,
    pub total: usize,
    receiver: mpsc::Receiver<JobResult>,
}

impl JobHandle {
    /// Frames finished so far, out of `total`.
    pub fn progress(&self) -> (usize, usize) { (self.done.load(Ordering::Relaxed), self.total) }
    /// The result, once it's ready (never blocks).
    pub fn try_result(&self) -> Option<JobResult> { self.receiver.try_recv().ok() }
    /// Waits for the result (tests, export).
    pub fn wait(self) -> JobResult { self.receiver.recv().expect("the job thread ended without a result") }
}

/// Starts the job on its own thread.
pub fn start(backend: Arc<dyn SegmentationBackend>, mut source: Box<dyn FrameSource>, request: JobRequest) -> JobHandle {
    let cancel = CancelToken::new();
    let done = Arc::new(AtomicUsize::new(0));
    let (tx, rx) = mpsc::channel();
    let list = source.frames();
    let last = request.last.min(list.len().saturating_sub(1));
    let total = match request.propagation {
        Propagation::Forward => last.saturating_sub(request.start) + 1,
        Propagation::Backward => request.start.saturating_sub(request.first) + 1,
        Propagation::Both => last.saturating_sub(request.first) + 1,
    };
    let (c, d) = (cancel.clone(), done.clone());
    std::thread::Builder::new()
        .name("cutout".into())
        .spawn(move || {
            let result = run(&*backend, &mut *source, &list, &request, &c, &d);
            let _ = tx.send(result);
        })
        .expect("can't start the cutout thread");
    JobHandle { cancel, done, total, receiver: rx }
}

/// The job itself, on the calling thread.
pub fn run(backend: &dyn SegmentationBackend, source: &mut dyn FrameSource, list: &[(Time, Time)], request: &JobRequest,
           cancel: &CancelToken, done: &AtomicUsize) -> JobResult {
    let mut frames: Vec<EncodedFrame> = Vec::new();
    let mut bytes = 0usize;
    let mut early = Vec::new();
    let last = request.last.min(list.len().saturating_sub(1));
    let mut stop = Stop::Done;
    let finish = |mut frames: Vec<EncodedFrame>, stop: Stop| {
        frames.sort_by_key(|f| f.entry.time);
        frames.dedup_by_key(|f| f.entry.time);
        JobResult { key: request.key.clone(), frames, stop }
    };
    if list.is_empty() || request.start > last || request.start < request.first {
        return finish(frames, Stop::Failed("the chosen frame isn't in the clip".into()));
    }

    let directions: &[i64] = match request.propagation {
        Propagation::Forward => &[1],
        Propagation::Backward => &[-1],
        Propagation::Both => &[1, -1],
    };
    'directions: for &step in directions {
        // Each direction starts its own tracker on the prompted frame; going back after going forward, that
        // frame's result is already kept.
        let start_done = frames.iter().any(|f| f.entry.time == list[request.start].0);
        let mut tracker: Option<Box<dyn crate::backend::Tracker>> = None;
        let mut previous_histogram: Option<[f32; 16]> = None;
        let mut index = request.start as i64;
        while index >= request.first as i64 && index <= last as i64 {
            if cancel.is_cancelled() { stop = Stop::Cancelled; break 'directions; }
            let i = index as usize;
            let image = match source.frame(i) {
                Ok(image) => image,
                Err(e) => { stop = Stop::Failed(e); break 'directions; }
            };
            let histogram = luma_histogram(&image);
            let cut = previous_histogram.map_or(false, |p| histogram_distance(&p, &histogram) > 0.5);
            previous_histogram = Some(histogram);
            if cut && request.stop_at_scene_cut { early.push((i, StopReason::SceneCut)); break; }
            let is_start = i == request.start;
            // A correction on this frame (the first one's included) starts the subject afresh from it.
            let correction = request.corrections.iter().find(|(at, _)| *at == i).map(|(_, p)| p);
            if correction.is_some() { tracker = None; }
            let prompt = correction.unwrap_or(&request.prompt);
            let result = match tracker.as_mut() {
                None => backend.start(&image, list[i].0, prompt, step < 0, cancel).map(|(t, seg)| {
                    tracker = Some(t);
                    seg
                }),
                Some(t) => t.next(&image, list[i].0, cancel),
            };
            let seg = match result {
                Ok(seg) => seg,
                Err(BackendError::Cancelled) => { stop = Stop::Cancelled; break 'directions; }
                Err(e) => { stop = Stop::Failed(e.to_string()); break 'directions; }
            };
            index += step;
            if is_start && start_done { continue; }
            let matte = to_precision(seg.matte, request.precision);
            let empty = matte.values.iter().all(|&v| v == 0);
            let mut flags = FrameFlags::default();
            if (is_start && request.prompt.corrected.is_some()) || correction.is_some() {
                flags = flags.with(FrameFlags::CORRECTED);
            }
            if cut { flags = flags.with(FrameFlags::SCENE_CUT); }
            if empty { flags = flags.with(FrameFlags::LOST); }
            // A lost frame is already flagged as lost; "unsure" is for a subject found with low confidence.
            if !empty && seg.confidence < request.unsure_confidence { flags = flags.with(FrameFlags::UNCERTAIN); }
            let entry = FrameEntry {
                time: list[i].0, duration: list[i].1, flags,
                confidence: (seg.confidence.clamp(0.0, 1.0) * 255.0).round() as u8,
            };
            let encoded = encode_frame(&matte, entry);
            if bytes + encoded.payload.len() > request.memory_cap { stop = Stop::MemoryCap; break 'directions; }
            bytes += encoded.payload.len();
            frames.push(encoded);
            done.fetch_add(1, Ordering::Relaxed);
            if !is_start && correction.is_none() && (empty || seg.confidence < request.stop_confidence) {
                early.push((i, StopReason::Lost));
                break;
            }
        }
    }
    if stop == Stop::Done && !early.is_empty() { stop = Stop::Early(early); }
    finish(frames, stop)
}

/// A cutout's frames with a stretch made again (`made`, from a correction): the frames `made` covers, from its first
/// frame's time to its last frame's end, are replaced; the ones before and after are kept as they were.
pub fn merge(kept: Vec<EncodedFrame>, made: Vec<EncodedFrame>) -> Vec<EncodedFrame> {
    let (Some(first), Some(last)) = (made.first(), made.last()) else { return kept };
    let (from, to) = (first.entry.time, last.entry.time + last.entry.duration);
    let mut out: Vec<EncodedFrame> = kept.into_iter().filter(|f| f.entry.time < from || f.entry.time >= to).collect();
    out.extend(made);
    out.sort_by_key(|f| f.entry.time);
    out.dedup_by_key(|f| f.entry.time);
    out
}

fn to_precision(mut matte: Matte, precision: Precision) -> Matte {
    if matte.precision != precision {
        let c = matte.coverage();
        matte = Matte::from_coverage(matte.width, matte.height, precision, &c);
    }
    matte
}

/// A coarse brightness histogram (16 bins, adding to 1), for noticing scene changes.
pub fn luma_histogram(image: &RgbaImage) -> [f32; 16] {
    let mut h = [0f32; 16];
    let n = image.len_pixels().max(1) as f32;
    for px in image.data.chunks_exact(4) {
        let y = (px[0] as u32 * 54 + px[1] as u32 * 183 + px[2] as u32 * 19) >> 8;
        h[(y >> 4) as usize] += 1.0;
    }
    for v in &mut h { *v /= n; }
    h
}

/// Half the L1 distance: 0 the same, 1 nothing in common.
pub fn histogram_distance(a: &[f32; 16], b: &[f32; 16]) -> f32 {
    a.iter().zip(b).map(|(x, y)| (x - y).abs()).sum::<f32>() / 2.0
}
