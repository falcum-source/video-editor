//! Clip → Get the cutout models…: what Remove background needs, with each file's size and licence, downloaded only
//! when Download is pressed (analysis/model_download.rs), each checked against its SHA-256.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::model_download::{self as dl, Set};
use crate::editor::Editor;
use egui::{Align, Color32, Layout, RichText};

#[derive(Default)]
pub struct ModelDownload {
    open: bool,
    job: JobSlot<usize>,
    /// Which models the window offers (the cutout's, or Whisper for captions).
    set: Set,
}

impl ModelDownload {
    pub fn open(&mut self) { self.open_for(Set::Cutout) }

    pub fn open_for(&mut self, set: Set) {
        if !self.job.is_running() { self.set = set; }
        self.open = true;
    }
    pub fn is_open(&self) -> bool { self.open || self.job.is_running() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(0) => editor.show_message("The models were already there."),
                Finished::Done(n) if self.set == Set::Speech => editor.show_message(format!("{n} file(s) downloaded and checked: automatic captions \
                                                                  now use Whisper.")),
                Finished::Done(n) => editor.show_message(format!("{n} file(s) downloaded and checked: Remove background can find subjects \
                                                                  once SAM 2.1 is in the sam2 folder too.")),
                Finished::Cancelled => {}
                Finished::Failed(why) => editor.show_message(why),
            }
        }
        if !self.open { return; }
        let folder = dl::models_folder();
        let set = self.set;
        let missing: Vec<_> = set.downloads().iter().filter(|d| !dl::is_present(d, &folder)).collect();
        let total: u64 = missing.iter().map(|d| d.size).sum();
        let mb = |b: u64| format!("{:.0} MB", b as f64 / 1_000_000.0);
        let mut close = false;
        let modal = egui::Modal::new(egui::Id::new("model-download"))
            .frame(egui::Frame::popup(&ctx.style()).fill(*theme::PANEL).inner_margin(14).corner_radius(crate::ui::theme::corner(4)))
            .show(ctx, |ui| {
                ui.set_width(560.0);
                ui.label(RichText::new(set.title()).font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
                let what = match set {
                    Set::Cutout => "Remove background finds subjects with models that run on this computer.",
                    Set::Speech => "Automatic captions hear speech far better (game audio, music, many languages) with Whisper, which runs on \
                                    this computer. Without it, Windows' own speech recognition is used.",
                };
                ui.label(RichText::new(format!("{what} Nothing is downloaded until you press Download; each file is checked before it is \
                    kept, in {}.", folder.display()))
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(8.0);
                egui::Grid::new("model-files").num_columns(3).spacing([12.0, 6.0]).show(ui, |ui| {
                    for d in set.downloads() {
                        ui.label(d.title);
                        ui.label(if dl::is_present(d, &folder) { "already here".to_string() } else { mb(d.size) });
                        ui.label(RichText::new(d.licence).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        ui.end_row();
                    }
                });
                ui.add_space(6.0);
                ui.add_space(8.0);
                self.job.progress_ui(ui);
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    let can = !missing.is_empty() && !self.job.is_running();
                    let label = if missing.is_empty() { "Download".to_string() } else { format!("Download {}", mb(total)) };
                    if widgets::accent_button(ui, &label, "Download the files listed, checking each one", can).clicked() {
                        self.job.start("Downloading…", dl::download_missing(folder.clone(), set));
                    }
                    if widgets::plain_button(ui, "Close", "Close (a download carries on)", true).clicked() { close = true; }
                });
            });
        if close || modal.should_close() { self.open = false; }
    }
}
