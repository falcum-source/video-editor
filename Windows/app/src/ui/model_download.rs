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
            .frame(egui::Frame::popup(&ctx.style()).fill(*theme::PANEL).inner_margin(14).corner_radius(crate::ui::theme::corner(4)))
            .show(ctx, |ui| {
                ui.set_width(560.0);
                ui.label(RichText::new("Get the cutout models").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
                ui.label(RichText::new(format!("Remove background finds subjects with models that run on this computer. Nothing is downloaded \
                    until you press Download; each file is checked before it is kept, in {}.", folder.display()))
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(8.0);
                egui::Grid::new("model-files").num_columns(3).spacing([12.0, 6.0]).show(ui, |ui| {
                    for d in &DOWNLOADS {
                        ui.label(d.title);
                        ui.label(if dl::is_present(d, &folder) { "already here".to_string() } else { mb(d.size) });
                        ui.label(RichText::new(d.licence).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        ui.end_row();
                    }
                });
                ui.add_space(6.0);
                ui.label(RichText::new(dl::SAM2_NOTE).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(8.0);
                self.job.progress_ui(ui);
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    let can = !missing.is_empty() && !self.job.is_running();
                    let label = if missing.is_empty() { "Download".to_string() } else { format!("Download {}", mb(total)) };
                    if widgets::accent_button(ui, &label, "Download the files listed, checking each one", can).clicked() {
                        self.job.start("Downloading…", dl::download_missing(folder.clone()));
                    }
                    if widgets::plain_button(ui, "Close", "Close (a download carries on)", true).clicked() { close = true; }
                });
            });
        if close || modal.should_close() { self.open = false; }
    }
}
