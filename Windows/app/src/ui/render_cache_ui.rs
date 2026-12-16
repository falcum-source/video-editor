//! The render cache on screen (crate::render_cache): its units worked out again after each edit, the bar over the
//! ruler, the rendered file the preview plays at the playhead, the Sequence menu's Render in to out / Render all /
//! Delete render files, and a line in the status bar while it renders.

use crate::editor::Editor;
use crate::render_cache::{BarSegment, Cached, RenderCache, Unit};
use editor_core::{Project, Time};
use std::time::{Duration, Instant};

/// After an edit, units are worked out again once the project has stayed the same this long (not during a drag).
const SETTLE: Duration = Duration::from_millis(300);

/// Render in background waits this long after the last thing done (an edit, a key, the pointer moving).
const IDLE: Duration = Duration::from_secs(3);

/// Whether a background render should start now: switched on, the units fresh, nothing playing or being dragged, no
/// render going, quiet for a while, and not already tried for this state of the project.
pub fn should_start(on: bool, usable: bool, busy: bool, rendering: bool, quiet: bool, tried: bool) -> bool {
    on && usable && !busy && !rendering && quiet && !tried
}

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
    /// Rendering in the background (Sequence > Render in background), for that generation of the project.
    background: Option<u64>,
    /// The generation a background render was last started or found nothing to do for: not tried again until the
    /// project changes (None: try again, after playing stopped one).
    tried: Option<u64>,
    /// When the person last did something (an edit, a key, the pointer).
    last_activity: Option<Instant>,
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

    /// Render in background: called every frame after `tick`. Once nothing has happened for `IDLE`, nothing plays and
    /// no render is going, the heavy parts of in to out (of the whole timeline when there are no marks) are rendered;
    /// playing, an edit, or the setting turned off stops it (what was finished is kept), and it starts again once
    /// idle. A render asked for from the menu is never stopped here.
    pub fn background_tick(&mut self, editor: &Editor, ctx: &egui::Context, on: bool) {
        if ctx.input(|i| !i.events.is_empty() || i.pointer.is_moving()) || self.changed_at.is_some_and(|t| t.elapsed() < IDLE) {
            self.last_activity = Some(Instant::now());
        }
        if let Some(generation) = self.background {
            if !self.cache.is_rendering() { self.background = None; }
            else if !on || editor.is_playing() || generation != self.generation {
                self.cache.cancel();
                self.background = None;
                self.tried = None;
                self.bar = None;
            }
            return;
        }
        let quiet = self.last_activity.is_none_or(|t| t.elapsed() >= IDLE);
        let wanted = should_start(on, self.usable(editor), editor.is_playing() || editor.is_dragging(), self.cache.is_rendering(),
            quiet, self.tried == Some(self.generation));
        if !wanted {
            if on && !quiet { ctx.request_repaint_after(IDLE); }
            return;
        }
        self.tried = Some(self.generation);
        let project = editor.root_project();
        let within = project.marked_range();
        let n = self.cache.render(project, editor.media_folder(), &self.units, editor.playhead(), within, within.is_none());
        if n > 0 {
            self.background = Some(self.generation);
            self.bar = None;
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
        let n = self.cache.render(project, editor.media_folder(), &self.units, editor.playhead(), within, !in_to_out && !selection);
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
        let what = if self.background.is_some() { "Rendering in background" } else { "Rendering" };
        Some(format!("{what} {} of {} ({:.0}%)", (p.done + 1).min(p.total), p.total, share * 100.0))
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

#[cfg(test)]
mod tests {
    use super::should_start;

    #[test]
    fn a_background_render_waits_for_quiet_and_runs_once_per_change() {
        assert!(should_start(true, true, false, false, true, false));
        assert!(!should_start(false, true, false, false, true, false), "switched off");
        assert!(!should_start(true, false, false, false, true, false), "units not worked out yet");
        assert!(!should_start(true, true, true, false, true, false), "playing or dragging");
        assert!(!should_start(true, true, false, true, true, false), "a render is going");
        assert!(!should_start(true, true, false, false, false, false), "something happened just now");
        assert!(!should_start(true, true, false, false, true, true), "already tried for this project");
    }
}
