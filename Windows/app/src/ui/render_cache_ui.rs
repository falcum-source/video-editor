//! The render cache on screen (crate::render_cache): its units worked out again after each edit, the bar over the
//! ruler, the rendered file the preview plays at the playhead, the Sequence menu's Render in to out / Render all /
//! Delete render files, and a line in the status bar while it renders.

use crate::editor::Editor;
use crate::render_cache::{BarSegment, Cached, RenderCache, Unit};
use editor_core::{Project, Time};
use std::time::{Duration, Instant};

/// After an edit, units are worked out again once the project has stayed the same this long (not during a drag).
const SETTLE: Duration = Duration::from_millis(300);

#[derive(Default)]
pub struct CacheUi {
    cache: RenderCache,
    units: Vec<Unit>,
    /// The project the units were worked out for.
    worked_out: Option<Project>,
    /// When the project was last seen to change.
    changed_at: Option<Instant>,
    /// The last project seen, to tell when it changes.
    seen: Option<Project>,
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
        }
        if self.worked_out.as_ref() == Some(project) { return; }
        let settled = self.changed_at.is_none_or(|t| t.elapsed() >= SETTLE);
        if settled && !editor.is_dragging() {
            self.units = self.cache.units(project);
            self.worked_out = Some(project.clone());
        } else {
            ctx.request_repaint_after(SETTLE);
        }
    }

    /// The units as they are now: none while an edit hasn't settled (an old unit could show an old picture).
    fn current(&self, editor: &Editor) -> Option<&[Unit]> {
        (Self::on_main_timeline(editor) && self.worked_out.as_ref() == Some(editor.root_project())).then_some(&self.units[..])
    }

    /// The bar over the ruler.
    pub fn bar(&mut self, editor: &Editor) -> Vec<BarSegment> {
        let Some(units) = self.current(editor).map(<[Unit]>::to_vec) else { return vec![] };
        self.cache.bar(&units)
    }

    /// The rendered file that shows the playhead's time, if there is one.
    pub fn cached_at(&mut self, editor: &Editor, t: Time) -> Option<Cached> {
        let units = self.current(editor)?.to_vec();
        self.cache.cached_at(&units, t)
    }

    /// Render in to out (`in_to_out`) or Render all: what to say in the status bar.
    pub fn render(&mut self, editor: &Editor, in_to_out: bool) -> String {
        let Some(units) = self.current(editor).map(<[Unit]>::to_vec) else {
            return "Rendering works on the main timeline, once an edit has finished.".into();
        };
        let project = editor.root_project();
        let within = if in_to_out { project.marked_range() } else { None };
        if in_to_out && within.is_none() { return "Mark an in and an out point first (I and O).".into(); }
        let n = self.cache.render(project, editor.media_folder(), &units, editor.playhead(), within, !in_to_out);
        match n {
            0 => "Nothing there needs rendering.".into(),
            1 => "Rendering 1 part of the timeline…".into(),
            n => format!("Rendering {n} parts of the timeline…"),
        }
    }

    pub fn delete_all(&mut self) -> String {
        let n = self.cache.delete_all();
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
