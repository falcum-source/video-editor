//! Rendering cache units in the background, one after another, most wanted first (`plan::queue`). Each unit is
//! drawn by the export (the same picture path, so a cached stretch looks exactly as exported) to a small H.264
//! file without sound at the cache's size, with a key frame every half second so the preview can start anywhere
//! in it quickly. A unit whose media couldn't all be read isn't kept (it would keep showing black after the file
//! is found again).

use super::plan::{CacheSettings, Unit};
use super::store::CacheStore;
use crate::export::{EncodeOptions, ExportJob, ExportSettings, Quality, VideoSound};
use editor_core::Project;
use parking_lot::Mutex;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

/// How far the rendering has got.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Progress {
    /// Units finished (rendered or failed) and asked for.
    pub done: usize,
    pub total: usize,
    /// The unit being rendered now, and how far into it (0…1).
    pub current: Option<String>,
    pub current_progress: f32,
    /// Why units weren't rendered, in words.
    pub failures: Vec<String>,
    /// The queue is over (all done, or cancelled).
    pub finished: bool,
}

impl Progress {
    /// 0…1 over the whole queue.
    pub fn fraction(&self) -> f32 {
        if self.total == 0 { return 1.0; }
        ((self.done as f32 + if self.current.is_some() { self.current_progress } else { 0.0 }) / self.total as f32).clamp(0.0, 1.0)
    }
}

#[derive(Default)]
struct State {
    cancel: AtomicBool,
    progress: Mutex<Progress>,
}

/// Renders one unit to `out`: Ok when the file is whole. `report` takes 0…1; `cancelled` is asked as it goes.
pub(crate) type RenderOne = Box<dyn FnMut(&Unit, &Path, &mut dyn FnMut(f32), &dyn Fn() -> bool) -> Result<(), String> + Send>;

pub struct Renderer {
    state: Arc<State>,
    thread: Option<JoinHandle<()>>,
}

impl Renderer {
    /// Starts rendering `queue` (from `plan::queue`) of `project`, whose media files are in `media_folder`.
    pub fn start(project: Project, media_folder: PathBuf, store: CacheStore, settings: CacheSettings, queue: Vec<Unit>) -> Renderer {
        Renderer::start_with(store, queue, export_unit(project, media_folder, settings))
    }

    pub(crate) fn start_with(store: CacheStore, queue: Vec<Unit>, mut render: RenderOne) -> Renderer {
        let state = Arc::new(State::default());
        state.progress.lock().total = queue.len();
        let s = state.clone();
        let thread = std::thread::Builder::new().name("render cache".into()).spawn(move || {
            if let Err(e) = store.prepare() {
                let mut p = s.progress.lock();
                p.failures.push(e);
                p.finished = true;
                return;
            }
            for unit in queue {
                if s.cancel.load(Ordering::Relaxed) { break; }
                if store.file(&unit.hash).exists() {
                    s.progress.lock().done += 1;
                    continue;
                }
                {
                    let mut p = s.progress.lock();
                    p.current = Some(unit.hash.clone());
                    p.current_progress = 0.0;
                }
                let partial = store.partial(&unit.hash);
                let cancelled = || s.cancel.load(Ordering::Relaxed);
                let result = render(&unit, &partial, &mut |x| s.progress.lock().current_progress = x.clamp(0.0, 1.0), &cancelled)
                    .and_then(|()| store.finish(&unit.hash));
                if result.is_err() { let _ = std::fs::remove_file(&partial); }
                let mut p = s.progress.lock();
                p.current = None;
                p.done += 1;
                if let Err(e) = result {
                    if !cancelled() { p.failures.push(e); }
                }
            }
            s.progress.lock().finished = true;
        });
        match thread {
            Ok(t) => Renderer { state, thread: Some(t) },
            Err(e) => {
                let mut p = state.progress.lock();
                p.failures.push(format!("Couldn't start rendering: {e}"));
                p.finished = true;
                drop(p);
                Renderer { state, thread: None }
            }
        }
    }

    pub fn progress(&self) -> Progress { self.state.progress.lock().clone() }

    /// The unit being rendered, for the bar's "rendering" colour.
    pub fn rendering(&self) -> HashSet<String> { self.state.progress.lock().current.iter().cloned().collect() }

    pub fn is_finished(&self) -> bool { self.state.progress.lock().finished }

    /// Stops after the unit being rendered is abandoned (its partial file is deleted).
    pub fn cancel(&self) { self.state.cancel.store(true, Ordering::SeqCst); }
}

impl Drop for Renderer {
    fn drop(&mut self) {
        self.cancel();
        if let Some(t) = self.thread.take() { let _ = t.join(); }
    }
}

/// Renders a unit with the export: the cache's size, the project's frame rate, high quality H.264, no sound.
fn export_unit(project: Project, media_folder: PathBuf, settings: CacheSettings) -> RenderOne {
    Box::new(move |unit, out, report, cancelled| {
        let mut s = ExportSettings::for_project(&project);
        (s.width, s.height) = (settings.width, settings.height);
        s.quality = Quality::High;
        s.codec = crate::export::Codec::H264;
        s.range = Some(unit.range);
        let options = EncodeOptions { sound: VideoSound::Off, keyframe_seconds: 0.5, ..EncodeOptions::default() };
        let job = ExportJob::start_with(project.clone(), media_folder.clone(), out.to_path_buf(), s, options);
        loop {
            if let Some(result) = job.is_done() {
                result?;
                let missing = job.missing_files();
                if !missing.is_empty() {
                    return Err(format!("Not rendered: {} couldn't be read.", missing.join(", ")));
                }
                return Ok(());
            }
            if cancelled() { job.cancel(); }
            report(job.progress());
            std::thread::sleep(Duration::from_millis(30));
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Time, TimeRange};

    fn unit(n: u8) -> Unit {
        Unit { range: TimeRange::new(Time::seconds(n as f64), Time::seconds(1.0)), hash: format!("{n:x}").repeat(64), cost: 5.0, empty: false }
    }

    fn temp(name: &str) -> CacheStore {
        let dir = std::env::temp_dir().join(format!("renderer-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        CacheStore::new(dir)
    }

    fn wait(r: &Renderer) -> Progress {
        while !r.is_finished() { std::thread::sleep(Duration::from_millis(2)); }
        r.progress()
    }

    #[test]
    fn renders_in_order_keeps_whole_files_and_says_why_not() {
        let store = temp("order");
        let order = Arc::new(Mutex::new(vec![]));
        let o = order.clone();
        let render: RenderOne = Box::new(move |u, out, report, _| {
            o.lock().push(u.range.start.as_seconds() as u8);
            report(0.5);
            std::fs::write(out, b"video").unwrap();
            if u.hash.starts_with('2') { Err("no encoder".into()) } else { Ok(()) }
        });
        let r = Renderer::start_with(store.clone(), vec![unit(3), unit(1), unit(2)], render);
        let p = wait(&r);
        assert_eq!(*order.lock(), vec![3, 1, 2]);
        assert_eq!((p.done, p.total, p.current.clone()), (3, 3, None));
        assert_eq!(p.failures, vec!["no encoder".to_string()]);
        assert_eq!(store.rendered(), [unit(3).hash, unit(1).hash].into());
        // The failed one's partial file is gone.
        assert!(!store.partial(&unit(2).hash).exists());
        assert_eq!(p.fraction(), 1.0);

        // Already rendered: skipped.
        let calls = Arc::new(Mutex::new(0));
        let c = calls.clone();
        let r = Renderer::start_with(store.clone(), vec![unit(1), unit(3)], Box::new(move |_, _, _, _| { *c.lock() += 1; Ok(()) }));
        assert_eq!(wait(&r).done, 2);
        assert_eq!(*calls.lock(), 0);
        let _ = std::fs::remove_dir_all(store.folder());
    }

    #[test]
    fn cancelling_stops_and_keeps_nothing_half_done() {
        let store = temp("cancel");
        let render: RenderOne = Box::new(move |_, out, _, cancelled| {
            std::fs::write(out, b"part").unwrap();
            while !cancelled() { std::thread::sleep(Duration::from_millis(1)); }
            Err("cancelled".into())
        });
        let r = Renderer::start_with(store.clone(), vec![unit(1), unit(2)], render);
        while r.rendering().is_empty() { std::thread::sleep(Duration::from_millis(1)); }
        assert_eq!(r.rendering(), [unit(1).hash].into());
        r.cancel();
        let p = wait(&r);
        assert_eq!(p.done, 1);
        assert!(p.failures.is_empty(), "a cancel isn't a failure");
        assert!(store.rendered().is_empty());
        assert!(!store.partial(&unit(1).hash).exists());
        let _ = std::fs::remove_dir_all(store.folder());
    }
}
