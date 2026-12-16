//! The render cache on screen (crate::render_cache): its units worked out again after each edit, the bar over the
//! ruler, the rendered file the preview plays at the playhead, the Sequence menu's Render in to out / Render all /
//! Delete render files, and a line in the status bar while it renders.

use crate::editor::Editor;
use crate::render_cache::{BarSegment, Cached, RenderCache, RenderStatus, Unit, Which};
use editor_core::{Project, Time};
use std::time::{Duration, Instant};

/// After an edit, units are worked out again once the project has stayed the same this long (not during a drag).
const SETTLE: Duration = Duration::from_millis(300);

/// The heavy (red) stretches are rendered in the background once the app has been idle this long: not playing, no
/// edits, no drag.
const IDLE: Duration = Duration::from_secs(5);

/// The bar is worked out again at most this often (the finished files are looked at once a second anyway).
const BAR_EVERY: Duration = Duration::from_millis(250);

#[derive(Default)]
pub struct CacheUi {
    cache: RenderCache,
    units: Vec<Unit>,
    /// The units are for the project as it is now (false from an edit until it settles).
    fresh: bool,
    /// When the project was last seen to change.
    changed_at: Option<Instant>,
    /// The last project seen, to tell when it changes (compared once a frame).
    seen: Option<Project>,
    bar: Option<(Instant, Vec<BarSegment>)>,
    /// Counts the project's changes, so units worked out for an older one are thrown away.
    generation: u64,
    /// Units being worked out on a thread of their own (hashing every clip takes tens of ms on a long project),
    /// for the generation given.
    working: Option<(u64, crossbeam_channel::Receiver<Vec<Unit>>)>,
    /// When the app was last busy (playing, an edit, a drag), for rendering while idle.
    busy_at: Option<Instant>,
    /// The render going on was started while idle (and stops when play starts).
    auto: bool,
}

impl CacheUi {
    /// The cache covers the main timeline; inside a compound clip's timeline there is none.
    fn on_main_timeline(editor: &Editor) -> bool { std::ptr::eq(editor.project(), editor.root_project()) }

    /// Called every frame: notes edits and works the units out again once the project has settled.
    pub fn tick(&mut self, editor: &Editor, ctx: &egui::Context) {
        self.render_while_idle(editor, ctx);
        let project = editor.root_project();
        if self.seen.as_ref() != Some(project) {
            // A project just opened is worked out at once; an edit waits until it settles.
            if self.seen.is_some() { self.changed_at = Some(Instant::now()); }
            self.seen = Some(project.clone());
            self.fresh = false;
            self.bar = None;
            self.generation += 1;
        }
        if self.fresh { return; }
        if let Some((generation, rx)) = &self.working {
            match rx.try_recv() {
                Ok(units) => {
                    let current = *generation == self.generation;
                    self.working = None;
                    if current {
                        self.units = units;
                        self.fresh = true;
                        self.bar = None;
                        return;
                    }
                }
                Err(crossbeam_channel::TryRecvError::Empty) => return,
                Err(crossbeam_channel::TryRecvError::Disconnected) => self.working = None,
            }
        }
        let settled = self.changed_at.is_none_or(|t| t.elapsed() >= SETTLE);
        if settled && !editor.is_dragging() {
            let (tx, rx) = crossbeam_channel::bounded(1);
            let (p, ctx) = (project.clone(), ctx.clone());
            let units = move || {
                let _ = tx.send(crate::render_cache::plan::units(&p, &crate::render_cache::CacheSettings::for_project(&p), None));
                ctx.request_repaint();
            };
            if std::thread::Builder::new().name("render-cache-units".into()).spawn(units).is_ok() {
                self.working = Some((self.generation, rx));
            }
        } else {
            ctx.request_repaint_after(SETTLE);
        }
    }

    /// Renders the heavy (red) stretches in the background once the app has been idle for `IDLE`, nearest the
    /// playhead first, as Premiere's background rendering does; such a render stops when play starts (a render
    /// asked for from the menu doesn't).
    fn render_while_idle(&mut self, editor: &Editor, ctx: &egui::Context) {
        if !crate::prefs::render_while_idle() { return; }
        let busy = editor.is_playing() || editor.is_dragging() || !self.fresh;
        if busy {
            self.busy_at = Some(Instant::now());
            if editor.is_playing() && self.auto && self.cache.is_rendering() { self.cache.cancel(); self.auto = false; }
            return;
        }
        let idle_for = self.busy_at.map_or(IDLE, |t| t.elapsed());
        if idle_for < IDLE {
            ctx.request_repaint_after(IDLE - idle_for);
            return;
        }
        if self.cache.is_rendering() || !self.usable(editor) { return; }
        let waiting = self.cache.bar(&self.units).iter().any(|b| b.status == RenderStatus::Unrendered);
        if !waiting { return; }
        let project = editor.root_project();
        if self.cache.render(project, editor.media_folder(), &self.units, editor.playhead(), None, Which::Heavy) > 0 {
            self.auto = true;
            self.bar = None;
        }
        // Not again until something changes (a render that found nothing to do, or failed, isn't retried each frame).
        self.busy_at = Some(Instant::now() + Duration::from_secs(3600));
    }

    /// Whether the units can be used now: none while an edit hasn't settled (an old unit could show an old picture).
    fn usable(&self, editor: &Editor) -> bool { self.fresh && Self::on_main_timeline(editor) }

    /// The bar over the ruler.
    pub fn bar(&mut self, editor: &Editor) -> Vec<BarSegment> {
        if !self.usable(editor) { return vec![]; }
        if let Some((at, bar)) = &self.bar {
            if at.elapsed() < BAR_EVERY { return bar.clone(); }
        }
        let bar = self.cache.bar(&self.units);
        self.bar = Some((Instant::now(), bar.clone()));
        bar
    }

    /// The rendered file that shows the playhead's time, if there is one.
    pub fn cached_at(&mut self, editor: &Editor, t: Time) -> Option<Cached> {
        if !self.usable(editor) { return None; }
        self.cache.cached_at(&self.units, t)
    }

    /// Render in to out (`in_to_out`) or Render all: what to say in the status bar.
    pub fn render(&mut self, editor: &Editor, in_to_out: bool) -> String { self.render_for(editor, in_to_out, false) }

    /// As `render`, for the stretch the selected clips cover (Sequence → Render selection).
    pub fn render_selection(&mut self, editor: &Editor) -> String { self.render_for(editor, false, true) }

    fn render_for(&mut self, editor: &Editor, in_to_out: bool, selection: bool) -> String {
        // Asked for while the units are still being worked out (or an edit hasn't settled): worked out now, since
        // the render needs them and was asked for.
        if !self.fresh && Self::on_main_timeline(editor) && !editor.is_dragging() {
            let project = editor.root_project();
            self.units = self.cache.units(project);
            self.seen = Some(project.clone());
            self.fresh = true;
            self.working = None;
            self.bar = None;
        }
        if !self.usable(editor) { return "Only the main timeline can be rendered (not inside a compound clip).".into(); }
        let project = editor.root_project();
        let within = if in_to_out { project.marked_range() } else if selection { selected_span(editor) } else { None };
        if in_to_out && within.is_none() { return "Mark an in and an out point first (I and O).".into(); }
        if selection && within.is_none() { return "Select a clip first.".into(); }
        let which = if in_to_out || selection { Which::Effects } else { Which::All };
        let n = self.cache.render(project, editor.media_folder(), &self.units, editor.playhead(), within, which);
        self.auto = false;
        self.bar = None;
        match n {
            0 => "Nothing there needs rendering.".into(),
            1 => "Rendering 1 part of the timeline…".into(),
            n => format!("Rendering {n} parts of the timeline…"),
        }
    }

    pub fn delete_all(&mut self) -> String {
        let n = self.cache.delete_all();
        self.bar = None;
        match n {
            0 => "There were no render files.".into(),
            1 => "Deleted 1 render file.".into(),
            n => format!("Deleted {n} render files."),
        }
    }

    /// The status bar's line while rendering (and its spinner); None when not rendering.
    pub fn status(&self) -> Option<String> {
        if !self.cache.is_rendering() { return None; }
        let p = self.cache.progress()?;
        let share = if p.total > 0 { (p.done as f32 + p.current_progress) / p.total as f32 } else { 0.0 };
        Some(format!("Rendering {} of {} ({:.0}%)", (p.done + 1).min(p.total), p.total, share * 100.0))
    }
}

/// The time the selected clips cover, from the earliest start to the latest end.
fn selected_span(editor: &Editor) -> Option<editor_core::TimeRange> {
    let p = editor.root_project();
    let (mut a, mut b) = (None, None);
    for c in editor.selected_ids().iter().filter_map(|&id| p.clip(id)) {
        a = Some(a.map_or(c.start, |x: editor_core::Time| x.min(c.start)));
        b = Some(b.map_or(c.end(), |x: editor_core::Time| x.max(c.end())));
    }
    Some(editor_core::TimeRange::new(a?, b? - a?))
}
