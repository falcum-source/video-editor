//! The Auto reframe card for the selected video clip: a toggle that makes the picture fill the project's frame and
//! pan to keep what matters in it (`analysis::reframe`), for a wide clip in a tall (9:16) or square (1:1) frame.
//! Turning it on finds the centre of interest on the clip's first frame and follows it through the clip in the
//! background, with progress and Cancel; the result is Position keyframes, one undo step, that can be edited like
//! any others. Turning it off puts the clip back centred.

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{icons, theme, widgets};
use crate::analysis::reframe;
use crate::analysis::tracking::TrackedPath;
use crate::editor::Editor;
use editor_core::{Id, MediaKind};
use egui::RichText;

#[derive(Default)]
pub struct ReframePanel {
    job: JobSlot<TrackedPath>,
    job_clip: Option<Id>,
    problem: Option<(Id, String)>,
}

impl ReframePanel {
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    fn start(&mut self, editor: &mut Editor, clip: Id) {
        let Some(item) = editor.project().clip(clip).and_then(|c| editor.project().media_item(c.media_id)).cloned() else { return };
        editor.pause();
        match reframe::reframe_job(editor.project(), clip, editor.media_path(&item)) {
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
            Finished::Done(path) => { editor.apply_change("Auto reframe", |p| reframe::apply(p, &path, clip)); }
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some((clip, why)),
        }
    }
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
        hint(ui, "The frame is the same shape as this picture. Set the project's frame to 9:16 or 1:1 (File ▸ Project settings) to reframe.");
    }
    if working { state.job.progress_ui(ui); }
    if let Some((for_clip, problem)) = &state.problem {
        if *for_clip == id { ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER)); }
    }
    if reframe::is_on(&clip) { hint(ui, "Its Position keyframes now follow the subject: change them as usual."); }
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
