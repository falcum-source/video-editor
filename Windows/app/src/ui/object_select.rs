//! Remove background's subject choosing, as Photoshop's Object Selection: a worker thread that decodes the frame under
//! the playhead and encodes it with SAM 2.1 once (the heavy part), then answers quick predictions from prompts on
//! it: the object under the pointer while hovering (at most ~15 a second, the newest only), a click, a box, a
//! lasso. And the picture laid over the Program monitor to show a selection: the rest dimmed, the chosen part clear
//! with a bright edge.

use crate::analysis::subject_masks as masks;
use cutout::backend::Prompt;
#[cfg(windows)]
use cutout::job::FrameSource as _;
use crossbeam_channel::{Receiver, Sender};
use editor_core::{Time, TimeRange};
use egui::Color32;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// How often the pointer's object is asked for while hovering.
pub const HOVER_EVERY: Duration = Duration::from_millis(66);

/// The frame the selection is on: the file, the part of it the clip plays, and the moment.
#[derive(Clone, Debug, PartialEq)]
pub struct FrameKey { pub path: PathBuf, pub range: TimeRange, pub time: Time }

enum Ask { Frame(FrameKey), Predict { id: u64, prompt: Prompt } }

/// What the worker sends back.
pub enum Answer {
    /// The frame is encoded: predictions can come; its size.
    Ready { key: FrameKey, size: (u32, u32) },
    /// A prediction: the coverage (0…1) at the frame's size.
    Mask { id: u64, coverage: Vec<f32>, size: (u32, u32) },
    /// The models can't run (not installed, not on Windows, the file unreadable), in words for the user.
    Failed(String),
}

/// The thread and the newest question asked of it.
pub struct Selector {
    tx: Sender<Ask>,
    rx: Receiver<Answer>,
    /// The frame asked for last, and whether it is ready.
    pub frame: Option<FrameKey>,
    pub ready: Option<(u32, u32)>,
    pub problem: Option<String>,
    next_id: u64,
    last_hover: Option<Instant>,
}

impl Selector {
    pub fn start() -> Selector {
        let (tx, ask_rx) = crossbeam_channel::unbounded::<Ask>();
        let (answer_tx, rx) = crossbeam_channel::unbounded::<Answer>();
        std::thread::Builder::new().name("object-select".into()).spawn(move || work(ask_rx, answer_tx)).ok();
        Selector { tx, rx, frame: None, ready: None, problem: None, next_id: 1, last_hover: None }
    }

    /// Encodes the frame (unless it is the one already asked for).
    pub fn show_frame(&mut self, key: FrameKey) {
        if self.frame.as_ref() == Some(&key) { return; }
        self.frame = Some(key.clone());
        self.ready = None;
        let _ = self.tx.send(Ask::Frame(key));
    }

    /// Asks for the subject a prompt picks; gives the answer's id.
    pub fn predict(&mut self, prompt: Prompt) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        let _ = self.tx.send(Ask::Predict { id, prompt });
        id
    }

    /// A hover's prediction, at most every [`HOVER_EVERY`]: None when it is too soon (or the frame isn't ready).
    pub fn hover(&mut self, prompt: Prompt) -> Option<u64> {
        self.ready?;
        if self.last_hover.is_some_and(|t| t.elapsed() < HOVER_EVERY) { return None; }
        self.last_hover = Some(Instant::now());
        Some(self.predict(prompt))
    }

    /// The answers that came in since last time.
    pub fn answers(&mut self) -> Vec<Answer> {
        let mut out = vec![];
        while let Ok(a) = self.rx.try_recv() {
            match &a {
                Answer::Ready { key, size } if self.frame.as_ref() == Some(key) => { self.ready = Some(*size); self.problem = None; }
                Answer::Failed(why) => self.problem = Some(why.clone()),
                _ => {}
            }
            out.push(a);
        }
        out
    }
}

/// The worker: frames encoded once, predictions on the newest frame; questions that a newer one replaced are
/// skipped (a hover outrun by the pointer isn't worth answering).
fn work(rx: Receiver<Ask>, tx: Sender<Answer>) {
    let mut model = Model::default();
    while let Ok(first) = rx.recv() {
        let mut frame = None;
        let mut predict = None;
        for ask in std::iter::once(first).chain(rx.try_iter()) {
            match ask { Ask::Frame(k) => { frame = Some(k); predict = None; } Ask::Predict { id, prompt } => predict = Some((id, prompt)) }
        }
        if let Some(key) = frame {
            match model.encode(&key) {
                Ok(size) => { let _ = tx.send(Answer::Ready { key, size }); }
                Err(why) => { let _ = tx.send(Answer::Failed(why)); continue; }
            }
        }
        if let Some((id, prompt)) = predict {
            match model.predict(&prompt) {
                Ok((coverage, size)) => { let _ = tx.send(Answer::Mask { id, coverage, size }); }
                Err(why) => { let _ = tx.send(Answer::Failed(why)); }
            }
        }
    }
}

/// SAM 2.1 and the frame it encoded.
#[derive(Default)]
struct Model {
    #[cfg(windows)]
    sam: Option<cutout::sam2::Sam2>,
    #[cfg(windows)]
    embedding: Option<cutout::sam2::Embedding>,
}

impl Model {
    /// The frame at the key's time, decoded as the cutout job decodes it, and encoded: its size.
    fn encode(&mut self, key: &FrameKey) -> Result<(u32, u32), String> {
        #[cfg(windows)]
        {
            if self.sam.is_none() { self.sam = Some(masks::selector().map_err(|e| e.to_string())?); }
            let mut frames = masks::ClipFrames::open(&key.path, key.range)?;
            let list = frames.frames();
            if list.is_empty() { return Err("The clip has no frames to look at.".into()); }
            let image = frames.frame(masks::frame_index(&list, key.time))?;
            let size = (image.width, image.height);
            self.embedding = Some(self.sam.as_ref().expect("loaded").embed(&image).map_err(|e| e.to_string())?);
            Ok(size)
        }
        #[cfg(not(windows))]
        {
            let _ = (key, masks::WORKING_SIDE);
            Err("Choosing the subject by hovering runs on Windows, with the cutout models.".into())
        }
    }

    fn predict(&mut self, prompt: &Prompt) -> Result<(Vec<f32>, (u32, u32)), String> {
        #[cfg(windows)]
        {
            let (Some(sam), Some(e)) = (self.sam.as_ref(), self.embedding.as_ref()) else { return Err("The frame isn't ready yet.".into()) };
            let size = (e.width, e.height);
            let (coverage, _confidence) = sam.predict(e, prompt, size).map_err(|e| e.to_string())?;
            Ok((coverage, size))
        }
        #[cfg(not(windows))]
        {
            let _ = prompt;
            Err("Choosing the subject by hovering runs on Windows, with the cutout models.".into())
        }
    }
}

/// How a selection is shown over the picture.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Look {
    /// Chosen: the rest dimmed, the chosen part clear, a bright edge.
    Chosen,
    /// Under the pointer: a light blue wash over it and its edge, the rest as it is.
    Hover,
}

/// A selection (coverage at `size`) as a picture to lay over the frame, at most 640 pixels wide.
pub fn overlay_image(coverage: &[f32], size: (u32, u32), look: Look) -> egui::ColorImage {
    let (fw, fh) = (size.0 as usize, size.1 as usize);
    let step = fw.div_ceil(640).max(1);
    let (w, h) = ((fw / step).max(1), (fh / step).max(1));
    let small: Vec<f32> = (0..w * h).map(|i| {
        let (x, y) = ((i % w) * step, (i / w) * step);
        coverage.get(y.min(fh - 1) * fw + x.min(fw - 1)).copied().unwrap_or(0.0)
    }).collect();
    let edge = cutout::select::edge(&small, w, h);
    let pixels = small.iter().zip(&edge).map(|(&c, &e)| match (look, e) {
        (Look::Chosen, true) => Color32::from_rgb(110, 230, 255),
        (Look::Chosen, false) => Color32::from_black_alpha(((1.0 - c) * 150.0) as u8),
        (Look::Hover, true) => Color32::from_rgba_unmultiplied(140, 210, 255, 230),
        (Look::Hover, false) => Color32::from_rgba_unmultiplied(70, 150, 255, (c * 70.0) as u8),
    }).collect();
    egui::ColorImage { size: [w, h], source_size: egui::vec2(w as f32, h as f32), pixels }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_overlay_dims_the_rest_and_lights_the_edge() {
        // A 4×4 picture whose middle 2×2 is chosen.
        let mut c = vec![0f32; 16];
        for y in 1..3 { for x in 1..3 { c[y * 4 + x] = 1.0; } }
        let img = overlay_image(&c, (4, 4), Look::Chosen);
        assert_eq!(img.size, [4, 4]);
        assert_eq!(img.pixels[0], Color32::from_black_alpha(150), "outside: dimmed");
        assert_eq!(img.pixels[5], Color32::from_rgb(110, 230, 255), "the chosen part's edge");
        let hover = overlay_image(&c, (4, 4), Look::Hover);
        assert_eq!(hover.pixels[0].a(), 0, "hovering leaves the rest as it is");
        // A wide frame is shown at most 640 across.
        assert_eq!(overlay_image(&vec![0.0; 1920 * 2], (1920, 2), Look::Hover).size[0], 640);
    }
}
