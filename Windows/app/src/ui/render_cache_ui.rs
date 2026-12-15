//! The render cache on screen (crate::render_cache): its units worked out again after each edit, the bar over the
//! ruler, the rendered file the preview plays at the playhead, the Sequence menu's Render in to out / Render all /
//! Delete render files, and a line in the status bar while it renders.

use crate::editor::Editor;
use crate::render_cache::{BarSegment, Cached, RenderCache, Unit};
use editor_core::{Project, Time};
use std::time::{Duration, Instant};

/// After an edit, units are worked out again once the project has stayed the same this long (not during a drag).
const SETTLE: Duration = Duration::from_millis(300);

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
}

impl CacheUi {
    /// The cache covers the main timeline; inside a compound clip's timeline there is none.
    fn on_main_timeline(editor: &Editor) -> bool { std::ptr::eq(editor.project(), editor.root_project()) }

    /// Called every frame: notes edits and works the units out again once the project has settled.
    pub fn tick(&mut self, editor: &Editor, ctx: &egui::Context) {
        let project = editor.root_project();
        if self.seen.as_ref() != Some(project) {
            // A project just opened is worked out at once; an edit waits until it settles.
            if self.seen.is_some() { self.changed_at = Some(Instant::now()); }
            self.seen = Some(project.clone());
            self.fresh = false;
            self.bar = None;
        }
        if self.fresh { return; }
        let settled = self.changed_at.is_none_or(|t| t.elapsed() >= SETTLE);
        if settled && !editor.is_dragging() {
            self.units = self.cache.units(project);
            self.fresh = true;
            self.bar = None;
        } else {
            ctx.request_repaint_after(SETTLE);
        }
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
    pub fn render(&mut self, editor: &Editor, in_to_out: bool) -> String {
        if !self.usable(editor) { return "Rendering works on the main timeline, once an edit has finished.".into(); }
        let project = editor.root_project();
        let within = if in_to_out { project.marked_range() } else { None };
        if in_to_out && within.is_none() { return "Mark an in and an out point first (I and O).".into(); }
        let n = self.cache.render(project, editor.media_folder(), &self.units, editor.playhead(), within, !in_to_out);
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
