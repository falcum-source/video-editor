//! File > Project settings…: change the frame size, the frame rate and the dynamic range of the open project. What
//! happens to the clips is worked out on a copy first and written under the fields (how many clips and markers
//! move, whether any was shortened), so nothing is a surprise. Save is one undo step (`Project::change_settings`).

use super::projects::{RATES, SIZES};
use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::hdr::ProjectDynamicRange;
use editor_core::{FrameRate, Project};
use egui::{Align, Layout, RichText};

#[derive(Default)]
pub struct ProjectSettingsWindow {
    open: bool,
    width: i64,
    height: i64,
    rate: Option<FrameRate>,
    range: Option<ProjectDynamicRange>,
}

/// What a change would do to the timeline, counted on a copy of the project.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Effect {
    /// Clips whose start or length is not the same after (on the new rate's frames).
    pub clips_moved: usize,
    pub markers_moved: usize,
    /// Clips that ended up shorter (a frame lost to the nearest-frame rounding).
    pub clips_shorter: usize,
    pub size_changes: bool,
    pub rate_changes: bool,
}

/// Applies a change to a copy and says what moved. None: the change is refused (a size that is not positive).
pub fn effect_of(p: &Project, size: (i64, i64), rate: FrameRate) -> Option<Effect> {
    let mut copy = p.clone();
    let rate_changes = rate != p.settings.frame_rate;
    let size_changes = size != (p.settings.width, p.settings.height);
    copy.change_settings(Some(size), Some(rate)).ok()?;
    let clips = |p: &Project| p.tracks.iter().flat_map(|t| t.clips.iter().map(|c| (c.id, c.start, c.duration))).collect::<Vec<_>>();
    let (before, after) = (clips(p), clips(&copy));
    let mut effect = Effect { size_changes, rate_changes, ..Default::default() };
    for (id, start, duration) in &before {
        if let Some((_, s, d)) = after.iter().find(|(i, _, _)| i == id) {
            if s != start || d != duration { effect.clips_moved += 1; }
            if d < duration { effect.clips_shorter += 1; }
        }
    }
    effect.markers_moved = p.markers.iter().zip(&copy.markers).filter(|(a, b)| a.time != b.time).count();
    Some(effect)
}

impl ProjectSettingsWindow {

    pub fn open(&mut self, p: &Project) {
        *self = ProjectSettingsWindow { open: true, width: p.settings.width, height: p.settings.height, rate: Some(p.settings.frame_rate),
            range: Some(p.settings.dynamic_range) };
    }

    /// For the build's screenshot (DESTINOVA_DEMO_SCENE "project-settings"): a size and rate already chosen.
    pub fn preview(&mut self, _p: &Project, size: (i64, i64), rate: FrameRate) { (self.width, self.height, self.rate) = (size.0, size.1, Some(rate)); }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.open { return; }
        let p = editor.project().clone();
        let rate = self.rate.unwrap_or(p.settings.frame_rate);
        let range = self.range.unwrap_or(p.settings.dynamic_range);
        let effect = effect_of(&p, (self.width, self.height), rate);
        let dynamic_changes = range != p.settings.dynamic_range;
        let changed = effect.as_ref().is_some_and(|e| e.size_changes || e.rate_changes) || dynamic_changes;
        let (mut save, mut close) = (false, false);
        let modal = egui::Modal::new(egui::Id::new("editor-project-settings")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(420.0);
            super::widgets::dialog_title(ui, "Project settings", true);
            ui.label(RichText::new(&p.name).color(theme::TEXT_DIM));
            ui.add_space(8.0);
            egui::Grid::new("editor-project-settings-grid").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
                ui.label("Canvas");
                let preset = SIZES.iter().find(|(w, h, _)| (*w, *h) == (self.width, self.height)).map(|s| s.2).unwrap_or("Custom");
                egui::ComboBox::from_id_salt("eps-canvas").selected_text(preset).width(220.0).show_ui(ui, |ui| {
                    for (w, h, name) in SIZES {
                        if ui.selectable_label((w, h) == (self.width, self.height), format!("{name}  ({w}×{h})")).clicked() { self.width = w; self.height = h; }
                    }
                });
                ui.end_row();
                ui.label("Size");
                ui.horizontal(|ui| {
                    ui.add(egui::DragValue::new(&mut self.width).range(16..=8192).suffix(" px"));
                    ui.label("×");
                    ui.add(egui::DragValue::new(&mut self.height).range(16..=8192).suffix(" px"));
                });
                ui.end_row();
                ui.label("Frame rate");
                let name = RATES.iter().find(|(r, _)| *r == rate).map(|r| r.1.to_string()).unwrap_or_else(|| widgets::rate_text(rate));
                egui::ComboBox::from_id_salt("eps-rate").selected_text(name).width(220.0).show_ui(ui, |ui| {
                    for (r, name) in RATES { if ui.selectable_label(r == rate, name).clicked() { self.rate = Some(r); } }
                });
                ui.end_row();
                ui.label("Dynamic range");
                egui::ComboBox::from_id_salt("eps-range").selected_text(range.title()).width(220.0).show_ui(ui, |ui| {
                    for r in ProjectDynamicRange::ALL { if ui.selectable_label(r == range, r.title()).clicked() { self.range = Some(r); } }
                });
                ui.end_row();
                // As on the iPad: the HDR the first video was recorded in, one click away.
                if let Some(suggested) = p.suggested_dynamic_range(p.settings.dynamic_range, p.settings.dynamic_range_chosen).filter(|s| *s != range) {
                    ui.label("");
                    if widgets::plain_button(ui, &format!("Match HDR footage · {}", suggested.title()), "Use the dynamic range the first video was recorded in", true).clicked() {
                        self.range = Some(suggested);
                    }
                    ui.end_row();
                }
                ui.label("Sound");
                ui.label(RichText::new("48 kHz, stereo (every project)").color(theme::TEXT_DIM));
                ui.end_row();
            });
            ui.add_space(8.0);
            for line in explain(&effect, dynamic_changes) { ui.label(RichText::new(line).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)); }
            ui.add_space(10.0);
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if widgets::accent_button(ui, "Apply", "Change the project (one undo step)", changed && effect.is_some()).clicked() { save = true; }
                if widgets::plain_button(ui, "Cancel", "Keep the settings", true).clicked() { close = true; }
            });
        });
        if save {
            let size = (self.width, self.height);
            if editor.edit("Project settings", |p| {
                p.change_settings(Some(size), Some(rate))?;
                if range != p.settings.dynamic_range { p.set_dynamic_range(range); }
                Ok(())
            }) {
                // The playhead goes to a frame of the new rate.
                let t = editor.project().settings.frame_rate.floor(editor.playhead());
                editor.seek(t);
            }
            close = true;
        }
        if close || modal.should_close() { self.open = false; }
    }
}

/// What the window says under the fields.
fn explain(effect: &Option<Effect>, dynamic_changes: bool) -> Vec<String> {
    let Some(e) = effect else { return vec!["That size can't be used.".into()] };
    let mut out = vec![];
    if e.size_changes {
        out.push("Existing clips will be fitted to the new frame: nothing on the timeline moves, and every clip keeps its Fit setting, so pictures are fitted again (bars where the shapes differ).".into());
    }
    if e.rate_changes {
        out.push(format!("A new frame rate: every clip and marker moves to the nearest frame of it ({} clip{} and {} marker{} here). Clips keep their order and never overlap; \
                          a clip may lose or gain a frame, never less than one frame. Media files, keyframes, fades and transitions stay as they are, on the new frames.",
            e.clips_moved, plural(e.clips_moved), e.markers_moved, plural(e.markers_moved)));
        if e.clips_shorter > 0 {
            out.push(format!("{} clip{} will be a frame shorter.", e.clips_shorter, plural(e.clips_shorter)));
        }
    }
    if dynamic_changes { out.push("A new dynamic range changes how HDR clips are kept in exports; the preview is shown in SDR.".into()); }
    if out.is_empty() { out.push("Change a setting to see what it does to the project. Apply is one step you can undo.".into()); }
    out
}

fn plural(n: usize) -> &'static str { if n == 1 { "" } else { "s" } }

#[cfg(test)]
mod tests {
    use super::*;

    fn project() -> Project { crate::store::demo_project().unwrap() }

    #[test]
    fn a_new_size_moves_nothing() {
        let p = project();
        let e = effect_of(&p, (1080, 1920), p.settings.frame_rate).unwrap();
        assert_eq!(e, Effect { size_changes: true, ..Default::default() });
    }

    #[test]
    fn a_new_rate_counts_what_moves_and_the_copy_stays_valid() {
        let p = project();
        let e = effect_of(&p, (p.settings.width, p.settings.height), FrameRate::FPS25).unwrap();
        assert!(e.rate_changes && !e.size_changes);
        let mut c = p.clone();
        c.change_settings(None, Some(FrameRate::FPS25)).unwrap();
        assert!(c.problems().is_empty(), "{:?}", c.problems());
        assert_eq!(effect_of(&p, (p.settings.width, p.settings.height), p.settings.frame_rate).unwrap(), Effect::default());
    }

    #[test]
    fn a_bad_size_is_refused() {
        let p = project();
        assert!(effect_of(&p, (0, 1080), p.settings.frame_rate).is_none());
        assert_eq!(explain(&None, false), vec!["That size can't be used.".to_string()]);
    }

    #[test]
    fn saving_is_one_undo_step() {
        let mut e = crate::editor::Editor::new(std::env::temp_dir().join(format!("destinova-ps-{}", editor_core::Id::new())), project(),
            crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let before = e.project().clone();
        assert!(e.edit("Project settings", |p| p.change_settings(Some((1280, 720)), Some(FrameRate::FPS24))));
        assert_eq!((e.project().settings.width, e.project().settings.frame_rate), (1280, FrameRate::FPS24));
        assert!(e.project().problems().is_empty());
        e.undo();
        assert_eq!(e.project().settings, before.settings);
    }
}
