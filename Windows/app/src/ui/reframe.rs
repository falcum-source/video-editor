//! The Auto reframe card for the selected video clip: a toggle that makes the picture fill the project's frame and
//! pan to keep what matters in it (`analysis::reframe`), for a wide clip in a tall (9:16) or square (1:1) frame.
//! Turning it on finds the centre of interest on the clip's first frame and follows it through the clip in the
//! background, with progress and Cancel; the result is Position keyframes, one undo step, that can be edited like
//! any others. Turning it off puts the clip back centred.
//!
//! A clip with a Remove background cutout can follow its cutout instead (no video read). How calm the pan is and
//! an optional zoom (the subject fills a share of the frame's height: Scale keyframes) re-make it at once from what
//! was found. A clip whose shape matches the frame gets buttons to change the frame to 9:16, 1:1 or 4:5.

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{icons, theme, widgets};
use crate::analysis::reframe;
use crate::analysis::tracking::TrackedPath;
use crate::editor::Editor;
use editor_core::{Id, MediaKind};
use egui::RichText;

pub struct ReframePanel {
    job: JobSlot<TrackedPath>,
    job_clip: Option<Id>,
    problem: Option<(Id, String)>,
    /// What was found for each clip, so a new smoothness or zoom re-makes the pan without looking again.
    found: std::collections::HashMap<Id, TrackedPath>,
    settings: reframe::Settings,
    /// The share the zoom uses when it is turned on.
    share: f64,
    /// Follow the clip's cutout when it has one (else what draws the eye).
    use_cutout: bool,
}

impl Default for ReframePanel {
    fn default() -> Self {
        ReframePanel { job: Default::default(), job_clip: None, problem: None, found: Default::default(),
                       settings: Default::default(), share: 0.6, use_cutout: true }
    }
}

impl ReframePanel {
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    fn start(&mut self, editor: &mut Editor, clip: Id) {
        let Some(item) = editor.project().clip(clip).and_then(|c| editor.project().media_item(c.media_id)).cloned() else { return };
        editor.pause();
        let Some(c) = editor.project().clip(clip).cloned() else { return };
        let follow_cutout = self.use_cutout && has_cutout(&c);
        let job = if follow_cutout {
            let folder = editor.folder.clone();
            Ok(crate::analysis::job::Job::spawn("Auto reframe", move |_, _| {
                reframe::subject_from_cutout(&folder, &c)
                    .ok_or_else(|| crate::analysis::job::AnalysisError::Failed("The cutout has no subject to follow.".into()))
            }))
        } else { reframe::reframe_job(editor.project(), clip, editor.media_path(&item)) };
        match job {
            Ok(job) => {
                self.problem = None;
                self.job_clip = Some(clip);
                self.job.start("Finding what to keep in frame…", job);
            }
            Err(e) => self.problem = Some((clip, e.to_string())),
        }
    }

    /// Picks up a finished job (also while the card is hidden) and puts the pan in.
    pub fn poll(&mut self, editor: &mut Editor) {
        let Some(end) = self.job.poll() else { return };
        let Some(clip) = self.job_clip.take() else { return };
        match end {
            Finished::Done(path) => {
                let settings = self.settings;
                editor.apply_change("Auto reframe", |p| reframe::apply_with(p, &path, clip, settings));
                self.found.insert(clip, path);
            }
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some((clip, why)),
        }
    }
}

/// Whether the clip's Remove background names a cutout to follow.
fn has_cutout(clip: &editor_core::Clip) -> bool {
    crate::analysis::subject_masks::remove_background_effect(clip).and_then(crate::analysis::subject_masks::matte_of).is_some()
}

/// How much the shape of the picture and of the frame differ: 1 for the same shape.
fn shape_ratio(picture: (i64, i64), frame: (i64, i64)) -> f64 {
    let (a, b) = (picture.0.max(1) as f64 / picture.1.max(1) as f64, frame.0.max(1) as f64 / frame.1.max(1) as f64);
    a.max(b) / a.min(b)
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut ReframePanel) {
    state.poll(editor);
    widgets::section(ui, "Auto reframe");
    let Some(clip) = editor.selected_clip().cloned() else { hint(ui, "Select a video clip to keep its subject in frame."); return };
    let Some(item) = editor.project().media_item(clip.media_id).filter(|m| m.kind == MediaKind::Video).cloned() else {
        hint(ui, "Only video clips can be reframed.");
        return;
    };
    let id = clip.id;
    let locked = editor.project().locate(id).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    let working = state.job.is_running() && state.job_clip == Some(id);
    let settings = editor.project().settings;
    let same_shape = shape_ratio((item.width, item.height), (settings.width, settings.height)) < 1.15;

    let mut on = reframe::is_on(&clip) || working;
    let r = ui.add_enabled(!locked && !(state.job.is_running() && !working) && (!same_shape || on), egui::Checkbox::new(&mut on, "Keep the subject in frame"))
        .on_hover_text("The picture fills the frame and pans to follow what the eye goes to (found on the first frame, then followed).");
    if r.changed() {
        if on {
            state.start(editor, id);
        } else {
            if working { state.job.cancel(); }
            if reframe::is_on(&clip) { editor.apply_change("Auto reframe off", |p| reframe::remove(p, id)); }
        }
    }
    if same_shape && !reframe::is_on(&clip) {
        hint(ui, "The frame is the same shape as this picture. Change the frame to reframe it:");
        ui.horizontal(|ui| {
            for shape in reframe::Shape::ALL {
                let b = ui.add_enabled(!locked, egui::Button::new(shape.short()).min_size(egui::vec2(56.0, theme::CONTROL)))
                    .on_hover_text(format!("Make the project's frame {} ({}×{})", shape.title(), shape.size().0, shape.size().1));
                if b.clicked() {
                    editor.apply_change("Frame shape", |p| p.change_settings(Some(shape.size()), None).map_err(|e| e.to_string()));
                }
            }
        });
    }
    // How it follows, how calm it is, and the zoom.
    let mut remake = false;
    ui.add_enabled_ui(!working && !locked, |ui| {
        if has_cutout(&clip) {
            ui.horizontal(|ui| {
                ui.label(RichText::new("Follow").color(theme::TEXT_DIM));
                if ui.radio_value(&mut state.use_cutout, true, "Its cutout").on_hover_text("The subject Remove background cut out, frame by frame").changed()
                    | ui.radio_value(&mut state.use_cutout, false, "What draws the eye").on_hover_text("Found on the first frame, then followed").changed()
                    && reframe::is_on(&clip) {
                    state.found.remove(&id);
                    state.start(editor, id);
                }
            });
        }
        let calm = ui.add(egui::Slider::new(&mut state.settings.smoothness, 0.0..=100.0).text("Calm").show_value(false))
            .on_hover_text("Left follows every move; right pans slowly and steadily");
        remake |= calm.drag_stopped() || (calm.changed() && !calm.dragged());
        let mut zoom = state.settings.zoom.is_some();
        ui.horizontal(|ui| {
            if ui.checkbox(&mut zoom, "Zoom to the subject").on_hover_text("Scale the picture so the subject fills a share of the frame's height").changed() {
                state.settings.zoom = zoom.then_some(state.share);
                remake = true;
            }
            if zoom {
                let mut percent = state.share * 100.0;
                let r = ui.add(egui::Slider::new(&mut percent, 20.0..=90.0).suffix(" % tall").show_value(true));
                state.share = percent / 100.0;
                state.settings.zoom = Some(state.share);
                remake |= r.drag_stopped() || (r.changed() && !r.dragged());
            }
        });
    });
    if remake && reframe::is_on(&clip) {
        match state.found.get(&id).cloned() {
            Some(path) => { let settings = state.settings; editor.apply_change("Auto reframe", |p| reframe::apply_with(p, &path, id, settings)); }
            // Found before this session: look again.
            None => state.start(editor, id),
        }
    }
    if working { state.job.progress_ui(ui); }
    if let Some((for_clip, problem)) = &state.problem {
        if *for_clip == id { ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER)); }
    }
    if reframe::is_on(&clip) {
        hint(ui, if state.settings.zoom.is_some() { "Its Position and Scale keyframes now follow the subject: change them as usual." }
                 else { "Its Position keyframes now follow the subject: change them as usual." });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shapes_are_compared_whichever_way_round() {
        assert!((shape_ratio((1920, 1080), (1080, 1920)) - 3.16).abs() < 0.01);
        assert!(shape_ratio((1920, 1080), (1920, 1080)) < 1.001);
        assert!(shape_ratio((1920, 1080), (1080, 1080)) > 1.7);
    }
}
