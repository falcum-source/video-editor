//! The Stabilise card for the selected video clip, as the iPad's (EditorModel+Tracking.swift, MotionOverlay.swift):
//! turning it on measures the clip's motion in the background (with progress and Cancel; an earlier analysis of the
//! same file is reused at once), then smooths it. Smoothness, mode, auto-scale and zoom change without a new
//! analysis; a slider drag is one undo step. A clip trimmed longer than its analysis offers to analyse again.

// The editor screen shows these panels once they are hooked in; until then most of this is used only by tests.
#![allow(dead_code)]

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{icons, theme, widgets};
use crate::analysis::stabilize::{self, MotionAnalysis, Stabilization, StabilizationLibrary, StabilizationMode};
use crate::editor::Editor;
use editor_core::{EditError, Id, MediaKind, Project};
use egui::RichText;
use std::path::PathBuf;

#[derive(Default)]
pub struct StabilizePanel {
    job: JobSlot<MotionAnalysis>,
    /// The clip the running analysis is for.
    job_clip: Option<Id>,
    /// The project folder whose analyses the library knows.
    registered: Option<PathBuf>,
    /// The undo step a slider drag keeps open.
    dragging: Option<&'static str>,
    problem: Option<(Id, String)>,
}

/// The stabilisation a finished analysis gives a clip: the settings it had kept (mode, smoothness, zoom limit,
/// auto-scale, zoom) on the new analysis, else the usual ones.
pub fn finished_stabilization(analysis: &MotionAnalysis, clip_id: Id, before: Option<Stabilization>) -> Stabilization {
    match before {
        None => stabilize::stabilization_for(analysis, clip_id, StabilizationMode::Smooth, Stabilization::DEFAULT_SMOOTHNESS),
        Some(old) => {
            let fresh = stabilize::stabilization_for(analysis, clip_id, old.mode, old.smoothness);
            stabilize::adjusted(fresh, |s| {
                s.auto_scale = old.auto_scale;
                s.max_zoom = old.max_zoom;
                if !old.auto_scale { s.crop = old.crop; }
            })
        }
    }
}

/// A change to a clip's stabilisation settings, as `stabilize::adjusted` keeps them (in range, zoom following).
fn change_settings(p: &mut Project, clip: Id, change: impl FnOnce(&mut Stabilization)) -> Result<(), EditError> {
    let s = p.clip(clip).and_then(Stabilization::of).ok_or(EditError::NoSuchClip)?;
    stabilize::set_stabilization(p, Some(stabilize::adjusted(s, change)), clip)
}

impl StabilizePanel {
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    fn start(&mut self, editor: &mut Editor, clip: Id) {
        let Some(item) = editor.project().clip(clip).and_then(|c| editor.project().media_item(c.media_id)).cloned() else { return };
        let folder = StabilizationLibrary::folder(&editor.folder);
        match stabilize::stabilize_job(editor.project(), clip, editor.media_path(&item), folder) {
            Ok(job) => {
                self.problem = None;
                self.job_clip = Some(clip);
                self.job.start("Analysing motion…", job);
            }
            Err(e) => self.problem = Some((clip, e.to_string())),
        }
    }

    /// For the build's screenshot: the selected video clip stabilised (with no analysis behind it).
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        let Some(clip) = editor.selected_clip().cloned() else { return };
        let mut s = Stabilization::new(Id::new(), clip.id, clip.source_range());
        s.crop = 1.12;
        editor.edit("Stabilise", |p| stabilize::set_stabilization(p, Some(s), clip.id));
    }

    /// Picks up a finished analysis (also while the card is hidden).
    pub fn poll(&mut self, editor: &mut Editor) {
        if editor.is_dragging() && self.dragging.is_none() { return; }
        let folder = editor.folder.clone();
        if self.registered.as_ref() != Some(&folder) {
            StabilizationLibrary::shared().register(&StabilizationLibrary::folder(&folder));
            self.registered = Some(folder);
        }
        let Some(end) = self.job.poll() else { return };
        let Some(clip) = self.job_clip.take() else { return };
        match end {
            Finished::Done(analysis) => {
                let before = editor.project().clip(clip).and_then(Stabilization::of);
                let s = finished_stabilization(&analysis, clip, before);
                editor.edit("Stabilise", |p| stabilize::set_stabilization(p, Some(s), clip));
            }
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some((clip, why)),
        }
    }

    /// A slider's change: a drag is one undo step, from its start to letting go.
    #[allow(clippy::too_many_arguments)]
    fn slider(&mut self, ui: &mut egui::Ui, editor: &mut Editor, clip: Id, name: &'static str, value: f64, range: (f64, f64),
              enabled: bool, show: impl Fn(f64) -> String, set: impl Fn(&mut Stabilization, f64) + Copy) {
        let mut v = value;
        ui.horizontal(|ui| {
            ui.set_min_height(theme::ROW);
            ui.add_enabled(enabled, egui::Label::new(name));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.add_enabled(enabled, egui::Label::new(RichText::new(show(v)).monospace().color(theme::ACCENT)));
                let r = ui.add_enabled(enabled, egui::Slider::new(&mut v, range.0..=range.1).show_value(false));
                r.widget_info(|| egui::WidgetInfo::slider(enabled, v, name));
                if r.drag_started() { editor.begin_drag(); self.dragging = Some(name); }
                if r.changed() {
                    if self.dragging.is_some() {
                        let _ = editor.drag_update(|p| change_settings(p, clip, |s| set(s, v)));
                    } else {
                        editor.edit(name, |p| change_settings(p, clip, |s| set(s, v)));
                    }
                }
                if r.drag_stopped() {
                    if let Some(step) = self.dragging.take() { editor.end_drag(step); }
                }
            });
        });
    }
}

/// The Stabilise card, for the selected clip (a hint when it isn't a video clip).
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut StabilizePanel) {
    state.poll(editor);
    widgets::section(ui, "Stabilise");
    let Some(clip) = editor.selected_clip().cloned() else { hint(ui, "Select a video clip to steady it."); return };
    if editor.project().media_item(clip.media_id).is_none_or(|m| m.kind != MediaKind::Video) {
        hint(ui, "Only video clips can be stabilised.");
        return;
    }
    let id = clip.id;
    let locked = editor.project().locate(id).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    let current = Stabilization::of(&clip);
    let analysing = state.job.is_running() && state.job_clip == Some(id);

    let mut on = current.is_some() || analysing;
    let r = ui.add_enabled(!locked && !(state.job.is_running() && !analysing), egui::Checkbox::new(&mut on, "Stabilise this clip"))
        .on_hover_text("Smooths the camera's shake. The first time, the clip's motion is analysed (this can take a while).");
    if r.changed() {
        if on {
            state.start(editor, id);
        } else {
            if analysing { state.job.cancel(); }
            if current.is_some() { editor.edit("Stabilise off", |p| stabilize::set_stabilization(p, None, id)); }
        }
    }
    if analysing { state.job.progress_ui(ui); }
    if let Some((for_clip, problem)) = &state.problem {
        if *for_clip == id { ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER)); }
    }
    let Some(s) = current else { return };
    let enabled = !locked && !analysing;

    if stabilize::stabilization_needs_analysis(editor.project(), id) && !analysing {
        ui.horizontal_wrapped(|ui| {
            ui.label(RichText::new(format!("{} The clip is longer than its analysis.", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER));
            if ui.add_enabled(enabled, egui::Button::new("Analyse again")).clicked() { state.start(editor, id); }
        });
    }

    ui.horizontal(|ui| {
        ui.set_min_height(theme::ROW);
        ui.add_enabled(enabled, egui::Label::new("Mode"));
        let mut mode = s.mode;
        let r = ui.add_enabled_ui(enabled, |ui| egui::ComboBox::from_id_salt("stabilise-mode").selected_text(mode.title()).show_ui(ui, |ui| {
            for m in StabilizationMode::ALL { ui.selectable_value(&mut mode, m, m.title()); }
        })).inner;
        r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, enabled, "Stabilisation mode"));
        if mode != s.mode { editor.edit("Stabilisation mode", |p| change_settings(p, id, |s| s.mode = mode)); }
    });
    let (lo, hi) = Stabilization::SMOOTHNESS_RANGE;
    state.slider(ui, editor, id, "Smoothness", s.smoothness, (lo, hi), enabled && s.mode == StabilizationMode::Smooth,
        |v| format!("{v:.0}"), |s, v| s.smoothness = v);
    let mut auto = s.auto_scale;
    if ui.add_enabled(enabled, egui::Checkbox::new(&mut auto, "Zoom to hide the edges")).changed() {
        editor.edit("Auto zoom", |p| change_settings(p, id, |s| s.auto_scale = auto));
    }
    if s.auto_scale {
        state.slider(ui, editor, id, "Zoom limit", s.max_zoom, Stabilization::MAX_ZOOM_RANGE, enabled, |v| format!("{:.0}%", v * 100.0), |s, v| s.max_zoom = v);
        hint(ui, &format!("Zoomed to {:.0}%.", s.crop * 100.0));
    } else {
        state.slider(ui, editor, id, "Zoom", s.crop, Stabilization::CROP_RANGE, enabled, |v| format!("{:.0}%", v * 100.0), |s, v| s.crop = v);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::stabilize::CameraPose;
    use editor_core::{MediaItem, PlaceMode, Time, TimeRange};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn shaky(media: Id) -> MotionAnalysis {
        let times: Vec<Time> = (0..60).map(|i| Time(Time::PER_SECOND * i / 30)).collect();
        let steps = (0..60).map(|i| if i == 0 { CameraPose::IDENTITY } else { CameraPose::shift(if i % 2 == 0 { 0.01 } else { -0.01 }, 0.0) }).collect();
        MotionAnalysis { id: Id::new(), media_id: media, source_range: TimeRange::new(Time::ZERO, s(2.0)), aspect: 16.0 / 9.0, times, steps }
    }

    fn with_clip() -> (Project, Id, Id) {
        let mut p = Project::new("Stabilise");
        let item = MediaItem { id: Id::new(), name: "Clip".into(), kind: MediaKind::Video, file_name: "a.mov".into(),
            duration: s(2.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        (p, clip.id, item.id)
    }

    #[test]
    fn a_first_analysis_gets_the_usual_settings() {
        let (_, clip, media) = with_clip();
        let a = shaky(media);
        let st = finished_stabilization(&a, clip, None);
        assert_eq!((st.analysis_id, st.clip_id, st.mode), (a.id, clip, StabilizationMode::Smooth));
        assert_eq!(st.smoothness, Stabilization::DEFAULT_SMOOTHNESS);
        assert!(st.auto_scale && st.is_sound());
    }

    #[test]
    fn a_new_analysis_keeps_the_settings_chosen() {
        let (_, clip, media) = with_clip();
        let a = shaky(media);
        let mut old = finished_stabilization(&a, clip, None);
        old.mode = StabilizationMode::NoMotion;
        old.smoothness = 80.0;
        old.auto_scale = false;
        old.crop = 1.3;
        let b = shaky(media);
        let st = finished_stabilization(&b, clip, Some(old));
        assert_eq!(st.analysis_id, b.id);
        assert_eq!((st.mode, st.smoothness, st.auto_scale, st.crop), (StabilizationMode::NoMotion, 80.0, false, 1.3));
    }

    #[test]
    fn settings_change_in_range_in_the_project_file() {
        let (mut p, clip, media) = with_clip();
        let a = shaky(media);
        stabilize::set_stabilization(&mut p, Some(finished_stabilization(&a, clip, None)), clip).unwrap();
        change_settings(&mut p, clip, |s| { s.auto_scale = false; s.crop = 9.0; s.smoothness = 30.0 }).unwrap();
        let json = p.clip(clip).unwrap().stabilization.clone().unwrap();
        assert_eq!(json["crop"], serde_json::json!(4.0));
        assert_eq!(json["smoothness"], serde_json::json!(30.0));
        assert_eq!(json["autoScale"], serde_json::json!(false));
        assert!(change_settings(&mut p, Id::new(), |_| {}).is_err());
        stabilize::set_stabilization(&mut p, None, clip).unwrap();
        assert_eq!(change_settings(&mut p, clip, |_| {}), Err(EditError::NoSuchClip));
    }
}
