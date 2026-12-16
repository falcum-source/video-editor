//! Draws clips' looks (effects, colour and grade, masks) on the preview's pictures with the export's renderer
//! (`render::process_rgba`), on a thread of its own so the window never waits for it. Finished pictures are kept
//! by clip, picture and look, so a paused or scrubbed frame isn't drawn twice.

use crate::media::Frame;
use crate::render::{self, ClipLook, LutLibrary};
use crossbeam_channel::{Receiver, Sender};
use editor_core::{Clip, Time};
use parking_lot::Mutex;
use std::collections::{HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::sync::Arc;

/// Finished pictures kept: enough for scrubbing back and forth over a few frames.
const KEEP: usize = 24;

/// What a finished picture was made from.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
struct Key {
    /// The decoded picture (its place in memory: the frame server hands out each picture once).
    picture: usize,
    /// The clip's look and where in it the picture is (keyframes are read there).
    look: u64,
    source: Time,
}

struct Job {
    key: Key,
    frame: Arc<Frame>,
    clip: Clip,
    hdr: Option<crate::render::hdr::HdrSource>,
    subject: Option<crate::render::look::SubjectRef>,
    time: Time,
    size: (u32, u32),
    original: f64,
    media_folder: PathBuf,
}

#[derive(Default)]
struct Done {
    pictures: HashMap<Key, Arc<Frame>>,
    order: VecDeque<Key>,
}

/// What `look_of` has for a picture.
pub enum Looked {
    /// The clip has no look: show the picture as it is.
    Plain,
    Ready(Arc<Frame>),
    /// Being drawn; the window is woken when it is ready.
    Drawing,
}

pub struct LookWorker {
    tx: Sender<Job>,
    done: Arc<Mutex<Done>>,
    /// The last job sent, so it isn't sent again every frame while it is drawn.
    asked: Option<Key>,
}

impl LookWorker {
    pub fn new(wake: Arc<dyn Fn() + Send + Sync>) -> LookWorker {
        let (tx, rx) = crossbeam_channel::unbounded::<Job>();
        let done: Arc<Mutex<Done>> = Default::default();
        let out = done.clone();
        std::thread::Builder::new().name("preview-look".into()).spawn(move || work(rx, out, wake)).ok();
        LookWorker { tx, done, asked: None }
    }

    /// `frame` (decoded for `clip` at timeline time `time`) with the clip's look drawn on it. `size`: the project's
    /// frame size; `original`: the file's width at one pixel per project pixel, in frame widths.
    #[cfg(test)]
    pub fn look_of(&mut self, clip: &Clip, frame: &Arc<Frame>, time: Time, size: (u32, u32), original: f64,
                   media_folder: &std::path::Path) -> Looked {
        self.look_of_hdr(clip, None, None, frame, time, size, original, media_folder)
    }

    /// `look_of` for a clip of an HDR file, its picture read as `hdr` says (render/hdr.rs).
    #[allow(clippy::too_many_arguments)]
    pub fn look_of_hdr(&mut self, clip: &Clip, hdr: Option<crate::render::hdr::HdrSource>,
                       subject: Option<crate::render::look::SubjectRef>, frame: &Arc<Frame>, time: Time,
                       size: (u32, u32), original: f64, media_folder: &std::path::Path) -> Looked {
        // A picture left on the graphics card has no bytes to draw on here (the card renderer draws those).
        if (hdr.is_none() && render::changes_nothing(&ClipLook::read(clip))) || frame.card.is_some() { return Looked::Plain; }
        // A cutout saved for Remove background since the picture was drawn draws it again.
        let masks = subject.as_ref().and_then(|m| m.0.at(clip.source_time(time))).map_or(0, |m| Arc::as_ptr(&m) as u64);
        let key = Key { picture: Arc::as_ptr(frame) as usize, look: look_hash(clip) ^ hdr.is_some() as u64 ^ masks.rotate_left(17), source: clip.source_time(time) };
        if let Some(found) = self.done.lock().pictures.get(&key) { return Looked::Ready(found.clone()); }
        if self.asked != Some(key) {
            self.asked = Some(key);
            let _ = self.tx.send(Job { key, frame: frame.clone(), clip: clip.clone(), hdr, subject, time, size, original,
                media_folder: media_folder.to_path_buf() });
        }
        Looked::Drawing
    }
}

/// What in a clip changes how its picture looks (not where it is on the timeline).
fn look_hash(clip: &Clip) -> u64 {
    let mut c = clip.clone();
    // Where it is, how strongly it shows and how loud it is are drawn elsewhere: changing them redraws nothing.
    c.start = Time::ZERO;
    c.transition_in = None;
    c.opacity = 1.0;
    c.fade_in = Time::ZERO;
    c.fade_out = Time::ZERO;
    c.transform = Default::default();
    c.volume = 1.0;
    let mut h = std::collections::hash_map::DefaultHasher::new();
    serde_json::to_string(&c).unwrap_or_default().hash(&mut h);
    h.finish()
}

fn work(rx: Receiver<Job>, done: Arc<Mutex<Done>>, wake: Arc<dyn Fn() + Send + Sync>) {
    let mut luts: Option<(PathBuf, LutLibrary)> = None;
    while let Ok(mut job) = rx.recv() {
        // Only the newest picture matters: the ones asked for meanwhile have been scrubbed past.
        while let Ok(newer) = rx.try_recv() { job = newer; }
        if done.lock().pictures.contains_key(&job.key) { continue; }
        if luts.as_ref().is_none_or(|(f, _)| *f != job.media_folder) {
            luts = Some((job.media_folder.clone(), LutLibrary::for_media_folder(&job.media_folder)));
        }
        let Some((_, library)) = &luts else { continue };
        let mut rgba = job.frame.rgba.clone();
        let (w, h) = (job.frame.width, job.frame.height);
        let drawn = render::process_rgba_hdr(&mut rgba, w, h, &job.clip, job.hdr, job.subject, job.time, job.size, job.original, library);
        let picture = if drawn { Arc::new(Frame { width: w, height: h, rgba, card: None, deep: None, time: job.frame.time }) } else { job.frame.clone() };
        {
            let mut d = done.lock();
            d.pictures.insert(job.key, picture);
            d.order.push_back(job.key);
            while d.order.len() > KEEP {
                if let Some(old) = d.order.pop_front() { d.pictures.remove(&old); }
            }
        }
        wake();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_look_is_drawn_once_on_its_thread_and_kept() {
        let (tx, rx) = crossbeam_channel::unbounded();
        let mut worker = LookWorker::new(Arc::new(move || { let _ = tx.send(()); }));
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(1.0));
        let frame = Arc::new(Frame { width: 2, height: 1, rgba: vec![255, 0, 0, 255, 0, 0, 0, 255], card: None, deep: None, time: Time::ZERO });
        let folder = std::env::temp_dir();
        assert!(matches!(worker.look_of(&clip, &frame, Time::ZERO, (1920, 1080), 0.0, &folder), Looked::Plain));
        clip.effects.push(json!({"kind": "invert", "parameters": {"amount": {"value": 1, "keyframes": []}}}));
        assert!(matches!(worker.look_of(&clip, &frame, Time::ZERO, (1920, 1080), 0.0, &folder), Looked::Drawing));
        rx.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
        let Looked::Ready(done) = worker.look_of(&clip, &frame, Time::ZERO, (1920, 1080), 0.0, &folder) else { panic!("not kept") };
        assert_eq!(done.rgba, vec![0, 255, 255, 255, 255, 255, 255, 255]);
        // Moving the clip on the timeline keeps the picture; changing its look draws it again.
        let mut moved = clip.clone();
        moved.start = Time::seconds(5.0);
        assert!(matches!(worker.look_of(&moved, &frame, Time::seconds(5.0), (1920, 1080), 0.0, &folder), Looked::Ready(_)));
        clip.opacity = 0.5;
        assert!(matches!(worker.look_of(&clip, &frame, Time::ZERO, (1920, 1080), 0.0, &folder), Looked::Ready(_)));
        clip.effects.push(json!({"kind": "invert", "parameters": {"amount": {"value": 1, "keyframes": []}}}));
        assert!(matches!(worker.look_of(&clip, &frame, Time::ZERO, (1920, 1080), 0.0, &folder), Looked::Drawing));
    }
}
