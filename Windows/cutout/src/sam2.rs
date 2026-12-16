//! SAM 2.1 (Meta, Apache 2.0) as a [`SegmentationBackend`]: one click (or a corrected mask) picks a subject, and a
//! tracker follows it through the video with SAM 2's memory of earlier frames. The loop is a port of
//! models/sam2_loop.py, which is checked against Meta's own video predictor (models/README.md); the graphs come
//! from models/export_sam2.py.

use crate::backend::{BackendError, CancelToken, Prompt, Segmentation, SegmentationBackend, Tracker};
use crate::image::RgbaImage;
use crate::matte::{Matte, Precision};
use crate::resample;
use crate::runtime::Runtime;
use editor_core::Time;
use ort::session::Session;
use ort::value::Tensor;
use parking::Lock;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

const SIZE: usize = 1024;
const MEM_SLOTS: usize = 7;
const PTR_SLOTS: usize = 16;
const NUM_MASKMEM: usize = 7;
const MAX_PTRS: usize = 16;
const MEM_LEN: usize = 64 * 64 * 64;

/// A tiny lock, so the crate needs nothing beyond std for it.
mod parking {
    pub struct Lock<T>(std::sync::Mutex<T>);
    impl<T> Lock<T> {
        pub fn new(v: T) -> Self { Lock(std::sync::Mutex::new(v)) }
        pub fn get(&self) -> std::sync::MutexGuard<'_, T> { self.0.lock().unwrap_or_else(|e| e.into_inner()) }
    }
}

struct Graphs {
    encoder: Session,
    no_memory: Session,
    multi: Session,
    single: Session,
    mask_pointer: Session,
    memory_encoder: Session,
    attention: Session,
    /// Optional: older model folders don't have it, and a click then takes SAM's own choice.
    candidates: Option<Session>,
}

/// Cloning shares the loaded graphs (the stacked backend and the interactive selection use the same ones).
#[derive(Clone)]
pub struct Sam2 {
    graphs: Arc<Lock<Graphs>>,
}

/// One frame encoded once (the heavy part), for any number of quick predictions from prompts on it (hovering,
/// clicking, a box, a lasso): only SAM's light mask decoder runs for each.
pub struct Embedding {
    features: Features,
    pix: Vec<f32>,
    pub width: u32,
    pub height: u32,
}

fn err(e: impl std::fmt::Display) -> BackendError { BackendError::Failed(format!("SAM 2: {e}")) }

/// Inputs in a graph's order; names a graph doesn't take are left out (the exporter drops unused ones).
fn run(session: &mut Session, feeds: Vec<(&'static str, ort::value::DynValue)>) -> Result<Vec<(Vec<i64>, Vec<f32>)>, BackendError> {
    let wanted: Vec<String> = session.inputs().iter().map(|i| i.name().to_string()).collect();
    let inputs: Vec<(String, ort::value::DynValue)> =
        feeds.into_iter().filter(|(n, _)| wanted.iter().any(|w| w == n)).map(|(n, v)| (n.to_string(), v)).collect();
    let outputs = session.run(inputs).map_err(err)?;
    let mut out = Vec::new();
    for i in 0..outputs.len() {
        let (shape, data) = outputs[i].try_extract_tensor::<f32>().map_err(err)?;
        out.push((shape.iter().copied().collect(), data.to_vec()));
    }
    Ok(out)
}

fn f32t(shape: &[usize], data: Vec<f32>) -> Result<ort::value::DynValue, BackendError> {
    Ok(Tensor::from_array((shape.to_vec(), data)).map_err(err)?.into_dyn())
}

fn i32t(shape: &[usize], data: Vec<i32>) -> Result<ort::value::DynValue, BackendError> {
    Ok(Tensor::from_array((shape.to_vec(), data)).map_err(err)?.into_dyn())
}

fn i64t(shape: &[usize], data: Vec<i64>) -> Result<ort::value::DynValue, BackendError> {
    Ok(Tensor::from_array((shape.to_vec(), data)).map_err(err)?.into_dyn())
}

impl Sam2 {
    /// Loads the graphs from `folder`.
    pub fn load(runtime: &Runtime, folder: &Path) -> Result<Sam2, BackendError> {
        let open = |name: &str| runtime.open(&folder.join(format!("{name}.onnx")), name);
        let graphs = Graphs {
            encoder: open("sam2_encoder")?, no_memory: open("sam2_no_memory")?, multi: open("sam2_decoder_multi")?,
            single: open("sam2_decoder_single")?, mask_pointer: open("sam2_mask_pointer")?,
            memory_encoder: open("sam2_memory_encoder")?, attention: open("sam2_memory_attention")?,
            candidates: open("sam2_decoder_candidates").ok(),
        };
        Ok(Sam2 { graphs: Arc::new(Lock::new(graphs)) })
    }

    /// Encodes a frame for [`Sam2::predict`]: run once per frame.
    pub fn embed(&self, frame: &RgbaImage) -> Result<Embedding, BackendError> {
        let mut g = self.graphs.get();
        let features = encode(&mut g, frame)?;
        let pix = run(&mut g.no_memory, vec![("vision", f32t(&[1, 256, 64, 64], features.vision.clone())?)])?.remove(0).1;
        Ok(Embedding { features, pix, width: frame.width, height: frame.height })
    }

    /// The subject a prompt (points, a box) picks on an encoded frame: its coverage at `size` (width, height), as
    /// probabilities 0…1, and SAM's confidence. Only the decoder runs: quick enough to follow the pointer.
    pub fn predict(&self, e: &Embedding, prompt: &Prompt, size: (u32, u32)) -> Result<(Vec<f32>, f32), BackendError> {
        let (points, labels) = crate::select::sam_points(prompt, SIZE as f32);
        if points.is_empty() { return Ok((vec![0.0; size.0 as usize * size.1 as usize], 0.0)); }
        let mut g = self.graphs.get();
        let graphs = &mut *g;
        let session = if points.len() <= 1 { &mut graphs.multi } else { &mut graphs.single };
        let d = decode(session, e.pix.clone(), &e.features, &points, &labels)?;
        let up = resample::bilinear(&d.low, 256, 256, size.0 as usize, size.1 as usize);
        Ok((up.into_iter().map(|l| 1.0 / (1.0 + (-l.clamp(-32.0, 32.0)).exp())).collect(), confidence(d.iou, d.score)))
    }

    /// A click's three candidate masks (SAM's part / larger part / whole) at the frame's size, as probabilities,
    /// with SAM's predicted IoU for each. `point` is a fraction of the frame.
    pub fn candidates(&self, frame: &RgbaImage, point: (f32, f32)) -> Result<(Vec<Vec<f32>>, Vec<f32>), BackendError> {
        let mut g = self.graphs.get();
        if g.candidates.is_none() { return Err(BackendError::Unavailable("the cutout model sam2_decoder_candidates isn't installed".into())); }
        let f = encode(&mut g, frame)?;
        let pix = run(&mut g.no_memory, vec![("vision", f32t(&[1, 256, 64, 64], f.vision.clone())?)])?.remove(0).1;
        let session = g.candidates.as_mut().unwrap();
        let o = run(session, vec![
            ("pix_feat", f32t(&[1, 256, 64, 64], pix)?),
            ("feat0", f32t(&[1, 32, 256, 256], f.feat0.clone())?),
            ("feat1", f32t(&[1, 64, 128, 128], f.feat1.clone())?),
            ("points", f32t(&[1, 1, 2], vec![point.0 * SIZE as f32, point.1 * SIZE as f32])?),
            ("labels", i32t(&[1, 1], vec![1])?),
        ])?;
        let plane = 256 * 256;
        let masks = (0..3).map(|k| {
            resample::bilinear(&o[0].1[k * plane..(k + 1) * plane], 256, 256, frame.width as usize, frame.height as usize)
                .into_iter().map(|l| 1.0 / (1.0 + (-l.clamp(-32.0, 32.0)).exp())).collect()
        }).collect();
        Ok((masks, o[1].1.clone()))
    }
}

/// A frame as the encoder wants it: RGB 0…1, planar, 1024 × 1024, resized as SAM 2's predictor does.
fn prepare(frame: &RgbaImage) -> Vec<f32> {
    let rgb = resample::pillow_bicubic_rgb(frame, SIZE, SIZE);
    let mut planar = vec![0f32; 3 * SIZE * SIZE];
    for (i, px) in rgb.chunks_exact(3).enumerate() {
        for c in 0..3 { planar[c * SIZE * SIZE + i] = px[c] as f32 / 255.0; }
    }
    planar
}

struct Features { feat0: Vec<f32>, feat1: Vec<f32>, vision: Vec<f32>, vision_pos: Vec<f32> }

fn encode(g: &mut Graphs, frame: &RgbaImage) -> Result<Features, BackendError> {
    let mut o = run(&mut g.encoder, vec![("image", f32t(&[1, 3, SIZE, SIZE], prepare(frame))?)])?.into_iter();
    let mut next = || o.next().map(|x| x.1).unwrap_or_default();
    Ok(Features { feat0: next(), feat1: next(), vision: next(), vision_pos: next() })
}

#[derive(Clone)]
struct Memory { mem: Vec<f32>, pos: Vec<f32>, ptr: Vec<f32> }

struct Decoded { low: Vec<f32>, high: Vec<f32>, iou: f32, ptr: Vec<f32>, score: f32 }

fn decode(session: &mut Session, pix: Vec<f32>, f: &Features, points: &[[f32; 2]], labels: &[i32]) -> Result<Decoded, BackendError> {
    let n = points.len();
    let o = run(session, vec![
        ("pix_feat", f32t(&[1, 256, 64, 64], pix)?),
        ("feat0", f32t(&[1, 32, 256, 256], f.feat0.clone())?),
        ("feat1", f32t(&[1, 64, 128, 128], f.feat1.clone())?),
        ("points", f32t(&[1, n, 2], points.iter().flatten().copied().collect())?),
        ("labels", i32t(&[1, n], labels.to_vec())?),
    ])?;
    Ok(Decoded { low: o[0].1.clone(), high: o[1].1.clone(), iou: o[2].1[0], ptr: o[3].1.clone(), score: o[4].1[0] })
}

fn encode_memory(g: &mut Graphs, f: &Features, high: Vec<f32>, score: f32, binarize: bool) -> Result<(Vec<f32>, Vec<f32>), BackendError> {
    let o = run(&mut g.memory_encoder, vec![
        ("vision", f32t(&[1, 256, 64, 64], f.vision.clone())?),
        ("high_res", f32t(&[1, 1, SIZE, SIZE], high)?),
        ("object_score", f32t(&[1, 1], vec![score])?),
        ("binarize", f32t(&[], vec![if binarize { 1.0 } else { 0.0 }])?),
    ])?;
    Ok((o[0].1.clone(), o[1].1.clone()))
}

/// The low-res logits (256 × 256) as a matte at the frame's size: bilinear, then the logistic.
fn to_matte(low: &[f32], width: u32, height: u32) -> Matte {
    let up = resample::bilinear(low, 256, 256, width as usize, height as usize);
    let cov: Vec<f32> = up.iter().map(|&l| 1.0 / (1.0 + (-l.clamp(-32.0, 32.0)).exp())).collect();
    Matte::from_coverage(width, height, Precision::Bits16, &cov)
}

fn confidence(iou: f32, score: f32) -> f32 { if score > 0.0 { iou.clamp(0.0, 1.0) } else { 0.0 } }

impl SegmentationBackend for Sam2 {
    fn name(&self) -> &str { "SAM 2.1 Hiera Tiny" }
    fn version(&self) -> &str { "2.1-tiny-onnx-1" }
    fn extracts_subjects(&self) -> bool { true }

    fn start(&self, frame: &RgbaImage, _time: Time, prompt: &Prompt, reverse: bool, cancel: &CancelToken)
             -> Result<(Box<dyn Tracker>, Segmentation), BackendError> {
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        let mut g = self.graphs.get();
        let f = encode(&mut g, frame)?;
        let (memory, segmentation) = if let Some(corrected) = &prompt.corrected {
            // A hand-corrected matte is taken as the answer on this frame (SAM 2's "mask as output").
            let cov = corrected.coverage_at_size(SIZE as u32, SIZE as u32);
            let mask: Vec<f32> = cov.iter().map(|&c| if c >= 0.5 { 1.0 } else { 0.0 }).collect();
            let o = run(&mut g.mask_pointer, vec![
                ("vision", f32t(&[1, 256, 64, 64], f.vision.clone())?),
                ("mask", f32t(&[1, 1, SIZE, SIZE], mask.clone())?),
            ])?;
            let (ptr, score) = (o[0].1.clone(), o[1].1[0]);
            let high: Vec<f32> = mask.iter().map(|m| m * 20.0 - 10.0).collect();
            let (mem, pos) = encode_memory(&mut g, &f, high, score, false)?;
            (Memory { mem, pos, ptr }, Segmentation { matte: corrected.clone(), confidence: 1.0 })
        } else {
            // Points on and off the subject, and a box round it (its corners as SAM's labels 2 and 3).
            let (points, labels) = crate::select::sam_points(prompt, SIZE as f32);
            if points.is_empty() { return Err(BackendError::Failed("click on the subject first".into())); }
            let pix = run(&mut g.no_memory, vec![("vision", f32t(&[1, 256, 64, 64], f.vision.clone())?)])?.remove(0).1;
            let graphs = &mut *g;
            let session = if points.len() <= 1 { &mut graphs.multi } else { &mut graphs.single };
            let d = decode(session, pix, &f, &points, &labels)?;
            // The predictor makes the first memory from the low-res mask brought back to 1024, binarised.
            let high = resample::bilinear(&d.low, 256, 256, SIZE, SIZE);
            let (mem, pos) = encode_memory(graphs, &f, high, d.score, true)?;
            let seg = Segmentation { matte: to_matte(&d.low, frame.width, frame.height), confidence: confidence(d.iou, d.score) };
            (Memory { mem, pos, ptr: d.ptr }, seg)
        };
        let tracker = Sam2Tracker { graphs: self.graphs.clone(), cond: memory, history: BTreeMap::new(), step: 0, reverse };
        Ok((Box::new(tracker), segmentation))
    }
}

struct Sam2Tracker {
    graphs: Arc<Lock<Graphs>>,
    cond: Memory,
    /// By frames from the start (1, 2, …).
    history: BTreeMap<usize, Memory>,
    step: usize,
    #[allow(dead_code)]
    reverse: bool,
}

impl Tracker for Sam2Tracker {
    fn next(&mut self, frame: &RgbaImage, _time: Time, cancel: &CancelToken) -> Result<Segmentation, BackendError> {
        if cancel.is_cancelled() { return Err(BackendError::Cancelled); }
        self.step += 1;
        let k = self.step;
        let mut g = self.graphs.get();
        let f = encode(&mut g, frame)?;

        // Memories: the starting frame (temporal index 6), then the 6 frames just before this one.
        let mut mems = vec![0f32; MEM_SLOTS * MEM_LEN];
        let mut poss = vec![0f32; MEM_SLOTS * MEM_LEN];
        let mut tpos = vec![0i64; MEM_SLOTS];
        let mut mvalid = vec![0f32; MEM_SLOTS];
        let mut slot = 0;
        let mut add = |m: &Memory, t_pos: usize, slot: &mut usize| {
            mems[*slot * MEM_LEN..(*slot + 1) * MEM_LEN].copy_from_slice(&m.mem);
            poss[*slot * MEM_LEN..(*slot + 1) * MEM_LEN].copy_from_slice(&m.pos);
            tpos[*slot] = (NUM_MASKMEM - t_pos - 1) as i64;
            mvalid[*slot] = 1.0;
            *slot += 1;
        };
        add(&self.cond, 0, &mut slot);
        for t_pos in 1..NUM_MASKMEM {
            let back = NUM_MASKMEM - t_pos;
            if back > k { continue; }
            if let Some(m) = (k - back > 0).then(|| self.history.get(&(k - back))).flatten() { add(m, t_pos, &mut slot); }
        }
        // Object pointers: the starting frame's at its distance, then up to 15 frames just before.
        let t_diff_max = (MAX_PTRS - 1) as f32;
        let mut ptrs = vec![0f32; PTR_SLOTS * 256];
        let mut ppos = vec![0f32; PTR_SLOTS];
        let mut pvalid = vec![0f32; PTR_SLOTS];
        let mut list: Vec<(f32, &Vec<f32>)> = vec![(k as f32, &self.cond.ptr)];
        for t_diff in 1..MAX_PTRS {
            if t_diff > k { break; }
            if let Some(m) = self.history.get(&(k - t_diff)) { list.push((t_diff as f32, &m.ptr)); }
        }
        for (i, (d, p)) in list.iter().enumerate() {
            ptrs[i * 256..(i + 1) * 256].copy_from_slice(p);
            ppos[i] = d / t_diff_max;
            pvalid[i] = 1.0;
        }
        let pix = run(&mut g.attention, vec![
            ("vision", f32t(&[1, 256, 64, 64], f.vision.clone())?),
            ("vision_pos", f32t(&[1, 256, 64, 64], f.vision_pos.clone())?),
            ("mem", f32t(&[MEM_SLOTS, 64, 64, 64], mems)?),
            ("mem_pos", f32t(&[MEM_SLOTS, 64, 64, 64], poss)?),
            ("mem_tpos", i64t(&[MEM_SLOTS], tpos)?),
            ("mem_valid", f32t(&[MEM_SLOTS], mvalid)?),
            ("ptrs", f32t(&[PTR_SLOTS, 256], ptrs)?),
            ("ptr_pos", f32t(&[PTR_SLOTS], ppos)?),
            ("ptr_valid", f32t(&[PTR_SLOTS], pvalid)?),
        ])?.remove(0).1;
        let graphs = &mut *g;
        let d = decode(&mut graphs.multi, pix, &f, &[[0.0, 0.0]], &[-1])?;
        let (mem, pos) = encode_memory(graphs, &f, d.high.clone(), d.score, false)?;
        self.history.insert(k, Memory { mem, pos, ptr: d.ptr.clone() });
        // Keep what later frames can still use: memories for 6 frames, pointers for 15.
        let keep_from = k.saturating_sub(MAX_PTRS - 1);
        self.history.retain(|&j, _| j >= keep_from);
        for (&j, m) in self.history.iter_mut() {
            if j + (NUM_MASKMEM - 1) <= k { m.mem = Vec::new(); m.pos = Vec::new(); }
        }
        Ok(Segmentation { matte: to_matte(&d.low, frame.width, frame.height), confidence: confidence(d.iou, d.score) })
    }
}
