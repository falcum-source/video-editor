//! Clip → Get the cutout models…: what Remove background needs, with each file's size and licence, downloaded only
//! when Download is pressed (analysis/model_download.rs), each checked against its SHA-256.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::model_download::{self as dl, DOWNLOADS};
use crate::editor::Editor;
use egui::{Align, Color32, Layout, RichText};

#[derive(Default)]
pub struct ModelDownload {
    open: bool,
    job: JobSlot<usize>,
}

impl ModelDownload {
    pub fn open(&mut self) { self.open = true; }
    pub fn is_open(&self) -> bool { self.open || self.job.is_running() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(0) => editor.show_message("The cutout models were already there."),
                Finished::Done(n) => editor.show_message(format!("{n} file(s) downloaded and checked: Remove background can find subjects \
                                                                  once SAM 2.1 is in the sam2 folder too.")),
                Finished::Cancelled => {}
                Finished::Failed(why) => editor.show_message(why),
            }
        }
        if !self.open { return; }
        let folder = dl::models_folder();
        let missing: Vec<_> = DOWNLOADS.iter().filter(|d| !dl::is_present(d, &folder)).collect();
        let total: u64 = missing.iter().map(|d| d.size).sum();
        let mb = |b: u64| format!("{:.0} MB", b as f64 / 1_000_000.0);
        let mut close = false;
        let modal = egui::Modal::new(egui::Id::new("model-download"))
            .frame(widgets::dialog_frame(ctx))
            .show(ctx, |ui| {
                ui.set_width(520.0);
                widgets::dialog_title(ui, "Get the cutout models", true);
                widgets::dialog_intro(ui, &format!("Remove background finds subjects with models that run on this computer. Nothing is downloaded \
                    until you press Download; each file is checked before it is kept, in {}.", folder.display()));
                widgets::dialog_heading(ui, "Models");
                for d in &DOWNLOADS {
                    widgets::dialog_row(ui, d.title, |ui| {
                        ui.label(if dl::is_present(d, &folder) { "already here".to_string() } else { mb(d.size) });
                        ui.label(RichText::new(d.licence).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                    });
                }
                self.job.progress_ui(ui);
                let can = !missing.is_empty() && !self.job.is_running();
                let label = if missing.is_empty() { "Download".to_string() } else { format!("Download {}", mb(total)) };
                let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some((&label, can)));
                if buttons.primary { self.job.start("Downloading…", dl::download_missing(folder.clone())); }
                if buttons.cancel { close = true; }
            });
        if close || modal.should_close() { self.open = false; }
    }
}
