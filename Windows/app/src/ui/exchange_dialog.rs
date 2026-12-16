//! File → Export for other editors… (FCPXML for Final Cut Pro and DaVinci Resolve, Final Cut 7 XML for Premiere,
//! CMX 3600 EDL) and File → Export chapters… (YouTube chapter lines from the markers), as the iPad's
//! "Other editors" and chapters exports. The files are written by the core (editor_core::exchange, chapters);
//! copying the media beside them runs on a thread.

use super::{theme, widgets};
use crate::editor::Editor;
use crossbeam_channel::Receiver;
use editor_core::exchange::{self, package, ExchangeFormat, ExchangeOptions};
use editor_core::export_settings::ExportRange;
use editor_core::{Id, Project};
use egui::{Align, Color32, Layout, RichText};
use std::collections::HashMap;
use std::path::PathBuf;

/// What goes beside the exported file.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Media {
    /// A folder holding the file and a Media folder with copies of the files.
    Folder,
    /// The same as one zip.
    Zip,
    /// The file alone: the other editor relinks the media.
    FileOnly,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind { Editors, Chapters }

pub struct ExchangeDialog {
    kind: Option<Kind>,
    format: ExchangeFormat,
    media: Media,
    start_hour: i64,
    marked_only: bool,
    picking: Option<Receiver<Option<PathBuf>>>,
    running: Option<Receiver<Result<String, String>>>,
}

impl Default for ExchangeDialog {
    fn default() -> Self {
        ExchangeDialog { kind: None, format: ExchangeFormat::Fcpxml, media: Media::Folder, start_hour: 1, marked_only: false,
                         picking: None, running: None }
    }
}

impl ExchangeDialog {
    pub fn open_editors(&mut self) { if self.running.is_none() { self.kind = Some(Kind::Editors); } }
    pub fn open_chapters(&mut self, editor: &Editor) {
        self.marked_only = editor.root_project().marked_range().is_some();
        self.kind = Some(Kind::Chapters);
    }
    pub fn is_open(&self) -> bool { self.kind.is_some() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(kind) = self.kind else { return };
        let project = editor.root_project().clone();
        let mut close = false;
        if let Some(rx) = &self.running {
            if let Ok(result) = rx.try_recv() {
                self.running = None;
                close = true;
                match result { Ok(t) | Err(t) => editor.show_message(t) }
            }
        }
        let mut dest = None;
        if let Some(rx) = &self.picking {
            if let Ok(picked) = rx.try_recv() { self.picking = None; dest = picked; }
        }
        let busy = self.running.is_some() || self.picking.is_some();
        let modal = egui::Modal::new(egui::Id::new("exchange-dialog"))
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(14).corner_radius(4))
            .show(ctx, |ui| {
                ui.set_width(460.0);
                match kind {
                    Kind::Editors => self.editors_ui(ui, ctx, &project, busy, &mut close),
                    Kind::Chapters => self.chapters_ui(ui, ctx, &project, &mut close),
                }
            });
        if let Some(path) = dest { self.start(ctx, editor, &project, kind, path); }
        if close || (modal.should_close() && !busy) { self.kind = None; }
    }

    fn editors_ui(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, project: &Project, busy: bool, close: &mut bool) {
        ui.label(RichText::new("Export for other editors").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
        ui.label(RichText::new("The main timeline as a file another editing app opens: cuts, tracks, speed, transitions and markers.")
            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        ui.add_space(8.0);
        ui.add_enabled_ui(!busy, |ui| {
            egui::Grid::new("exchange-grid").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
                ui.label("Format");
                egui::ComboBox::from_id_salt("exchange-format").selected_text(self.format.title()).width(280.0).show_ui(ui, |ui| {
                    for f in ExchangeFormat::ALL { ui.selectable_value(&mut self.format, f, f.title()); }
                });
                ui.end_row();
                ui.label("Media");
                ui.vertical(|ui| {
                    ui.radio_value(&mut self.media, Media::Folder, "A folder with copies of the media");
                    ui.radio_value(&mut self.media, Media::Zip, "One zip with the media");
                    ui.radio_value(&mut self.media, Media::FileOnly, "The file only (relink the media there)");
                });
                ui.end_row();
                if self.format != ExchangeFormat::Fcpxml {
                    ui.label("Starts at");
                    ui.add(egui::DragValue::new(&mut self.start_hour).range(0..=23).prefix("hour ").suffix(":00:00:00"))
                        .on_hover_text("The timecode the timeline starts at in the file (hour 1 is usual)");
                    ui.end_row();
                }
            });
        });
        // The warnings of this format, before choosing where to save.
        let preview = exchange::export(project, self.format, &ExchangeOptions::new("Media", None, self.start_hour));
        if !preview.warnings.is_empty() {
            ui.add_space(6.0);
            for w in preview.warnings.iter().take(6) { ui.label(RichText::new(format!("• {w}")).size(theme::SMALL_SIZE).color(theme::AMBER)); }
        }
        ui.add_space(10.0);
        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
            if widgets::accent_button(ui, "Export…", "Choose where to save, then export", !busy && !project.is_empty()).clicked() {
                let (tx, rx) = crossbeam_channel::bounded(1);
                let (ctx2, media, ext, name) = (ctx.clone(), self.media, self.format.file_extension(), preview.file_name.clone());
                std::thread::spawn(move || {
                    let dialog = rfd::FileDialog::new().set_directory(dirs::document_dir().unwrap_or_default());
                    let file = match media {
                        Media::Folder => dialog.set_title("Choose the folder to export into").pick_folder(),
                        Media::Zip => dialog.set_title("Export for other editors").add_filter("Zip", &["zip"])
                            .set_file_name(format!("{}.zip", name.rsplit_once('.').map_or(name.as_str(), |n| n.0))).save_file(),
                        Media::FileOnly => dialog.set_title("Export for other editors").add_filter("Timeline", &[ext]).set_file_name(&name).save_file(),
                    };
                    let _ = tx.send(file);
                    ctx2.request_repaint();
                });
                self.picking = Some(rx);
            }
            if widgets::plain_button(ui, "Close", "Close without exporting", !busy).clicked() { *close = true; }
            if busy { ui.spinner(); }
        });
    }

    fn chapters_ui(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, project: &Project, close: &mut bool) {
        ui.label(RichText::new("Export chapters").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
        ui.label(RichText::new("Chapter lines for a YouTube description, from the markers (each marker starts a chapter).")
            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        ui.add_space(6.0);
        if project.marked_range().is_some() {
            ui.horizontal(|ui| {
                ui.radio_value(&mut self.marked_only, false, "All of the timeline");
                ui.radio_value(&mut self.marked_only, true, "In to out (as an export of that part)");
            });
        }
        let range = match project.marked_range() { Some(r) if self.marked_only => ExportRange::Range(r), _ => ExportRange::Whole };
        let (text, warnings) = project.youtube_chapters(range);
        let mut shown = text.clone();
        ui.add(egui::TextEdit::multiline(&mut shown).desired_rows(8).desired_width(f32::INFINITY).font(egui::TextStyle::Monospace).interactive(true));
        for w in &warnings { ui.label(RichText::new(format!("• {}", w.message())).size(theme::SMALL_SIZE).color(theme::AMBER)); }
        ui.add_space(10.0);
        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
            if widgets::accent_button(ui, "Save…", "Save the chapter lines as a text file", !text.is_empty()).clicked() {
                let (tx, rx) = crossbeam_channel::bounded(1);
                let (ctx2, name) = (ctx.clone(), format!("{} chapters.txt", project.name));
                std::thread::spawn(move || {
                    let file = rfd::FileDialog::new().set_title("Export chapters").add_filter("Text", &["txt"]).set_file_name(&name)
                        .set_directory(dirs::document_dir().unwrap_or_default()).save_file();
                    let _ = tx.send(file);
                    ctx2.request_repaint();
                });
                self.picking = Some(rx);
            }
            if widgets::plain_button(ui, "Copy", "Copy the chapter lines, to paste into YouTube", !text.is_empty()).clicked() {
                ctx.copy_text(text.clone());
            }
            if widgets::plain_button(ui, "Close", "Close", true).clicked() { *close = true; }
        });
    }

    fn start(&mut self, ctx: &egui::Context, editor: &mut Editor, project: &Project, kind: Kind, dest: PathBuf) {
        if kind == Kind::Chapters {
            let range = match project.marked_range() { Some(r) if self.marked_only => ExportRange::Range(r), _ => ExportRange::Whole };
            let (text, _) = project.youtube_chapters(range);
            let dest = if dest.extension().is_none() { dest.with_extension("txt") } else { dest };
            match std::fs::write(&dest, text) {
                Ok(()) => editor.show_message(format!("Saved the chapters to {}.", dest.display())),
                Err(e) => editor.show_message(crate::store::friendly("Couldn't save the chapters", &e)),
            }
            self.kind = None;
            return;
        }
        editor.save_now();
        let (format, media, hour) = (self.format, self.media, self.start_hour);
        let media_folder = editor.media_folder();
        let project = project.clone();
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx2 = ctx.clone();
        std::thread::spawn(move || {
            let options = ExchangeOptions::new("Media", None, hour);
            let done = exchange::export(&project, format, &options);
            let files: HashMap<Id, PathBuf> = done.media.iter().filter(|m| !m.project_file_name.is_empty())
                .map(|m| (m.media_id, media_folder.join(&m.project_file_name))).collect();
            let result = match media {
                Media::Folder => package::write_folder(&done, &files, &dest, &options)
                    .map(|f| format!("Exported to {}.", f.display())).map_err(|e| crate::store::friendly("Couldn't export", &e)),
                Media::Zip => {
                    let dest = if dest.extension().is_none() { dest.with_extension("zip") } else { dest };
                    package::write_zip(&done, &files, &dest, &options, Some(Box::new(crate::archive::Deflate)))
                        .map(|_| format!("Exported to {}.", dest.display())).map_err(|e| format!("Couldn't export: {e:?}"))
                }
                Media::FileOnly => {
                    let dest = if dest.extension().is_none() { dest.with_extension(format.file_extension()) } else { dest };
                    std::fs::write(&dest, &done.data).map(|_| format!("Exported to {} (relink the media in the other editor).", dest.display()))
                        .map_err(|e| crate::store::friendly("Couldn't export", &e))
                }
            };
            let result = result.map(|t| if done.warnings.is_empty() { t } else { format!("{t} {}", done.warnings.join(" ")) });
            let _ = tx.send(result);
            ctx2.request_repaint();
        });
        self.running = Some(rx);
    }
}
