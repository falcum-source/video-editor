//! Sequence → Auto reframe sequence…, as Premiere's: a new copy of the project with its frame set to 9:16, 1:1 or
//! 4:5 and every picture clip reframed (`analysis::reframe`), so the phone presets don't letterbox. It runs in the
//! background with progress and Cancel; the copy is saved next to the project and opened when it is done, and the
//! original isn't touched.

use super::analysis_jobs::JobSlot;
use super::{icons, theme, widgets};
use crate::analysis::reframe::{self, Shape};
use crate::editor::Editor;
use egui::RichText;
use std::path::PathBuf;

pub struct ReframeCopy {
    open: bool,
    shape: Shape,
    job: JobSlot<(PathBuf, usize)>,
    problem: Option<String>,
}

impl Default for ReframeCopy {
    fn default() -> Self { ReframeCopy { open: false, shape: Shape::Vertical, job: JobSlot::default(), problem: None } }
}

impl ReframeCopy {
    pub fn open(&mut self) { self.open = true; self.problem = None; }
    pub fn is_open(&self) -> bool { self.open }
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    /// The window while it is open. Gives the copy's folder once it is made, for the app to open.
    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) -> Option<PathBuf> {
        let mut made = None;
        if let Some(end) = self.job.poll() {
            match end {
                super::analysis_jobs::Finished::Done((folder, skipped)) => {
                    if skipped > 0 {
                        editor.show_message(format!("Reframed copy made; {skipped} clip{} couldn't be followed and just fit the frame.", if skipped == 1 { "" } else { "s" }));
                    }
                    self.open = false;
                    made = Some(folder);
                }
                super::analysis_jobs::Finished::Cancelled => {}
                super::analysis_jobs::Finished::Failed(why) => self.problem = Some(why),
            }
        }
        if !self.open { return made; }
        let (mut close, mut start) = (false, false);
        let running = self.job.is_running();
        let modal = egui::Modal::new(egui::Id::new("reframe-copy")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(480.0);
            super::widgets::dialog_title(ui, "Auto reframe sequence", true);
            widgets::dialog_intro(ui, "Makes a copy of this project in a tall or square frame, with each clip panned to keep what matters in it. The original stays as it is.");
            widgets::dialog_heading(ui, "Frame");
            ui.add_enabled_ui(!running, |ui| {
                widgets::dialog_row(ui, "Shape", |ui| {
                    egui::ComboBox::from_id_salt("reframe-shape").selected_text(self.shape.title()).width(260.0).show_ui(ui, |ui| {
                        for s in Shape::ALL { ui.selectable_value(&mut self.shape, s, s.title()); }
                    });
                });
            });
            let (w, h) = self.shape.size();
            widgets::dialog_hint(ui, &format!("{w}×{h}. Clips of titles, pictures and nested sequences keep their own place."));
            if running { ui.add_space(6.0); self.job.progress_ui(ui); }
            if let Some(p) = &self.problem { ui.label(RichText::new(format!("{} {p}", icons::ALERT)).color(theme::DANGER)); }
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Make copy", !running)));
            if buttons.primary { start = true; }
            if buttons.cancel && !running { close = true; }
        });
        if modal.should_close() && !running { close = true; }
        if start {
            editor.save_now();
            let (folder, project) = (editor.folder.clone(), editor.root_project().clone());
            self.problem = None;
            self.job.start("Reframing the sequence…", reframe::reframe_copy_job(folder, project, self.shape));
        }
        if close { self.open = false; }
        made
    }
}
