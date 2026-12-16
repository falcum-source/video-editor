//! File → Export frame… and File → Export GIF…, as the iPad's still and animated exports: the frame at the
//! playhead as a PNG or JPEG, and the timeline (or the part between the in and out marks) as an animated GIF. The
//! drawing and writing are export/stills.rs's, on a thread of their own.

use super::{theme, widgets};
use crate::editor::Editor;
use crate::export::stills;
use crossbeam_channel::Receiver;
use editor_core::export_settings::{ExportRange, ExportResolution};
use editor_core::still_export::{AnimatedColorQuality, AnimatedExportSettings, StillExportSettings, StillImageFormat};
use egui::{Align, Layout, RichText};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind { Frame, Gif }

struct Running {
    progress: Arc<AtomicU64>,
    cancel: Arc<AtomicBool>,
    done: Receiver<Result<String, String>>,
}

#[derive(Default)]
pub struct StillsDialog {
    kind: Option<Kind>,
    still: StillExportSettings,
    /// Frame: at the project's size, or this width.
    still_width: Option<i64>,
    gif: AnimatedExportSettings,
    marked_only: bool,
    picking: Option<Receiver<Option<PathBuf>>>,
    running: Option<Running>,
}

impl StillsDialog {
    pub fn open_frame(&mut self) { if self.running.is_none() { self.kind = Some(Kind::Frame); } }
    pub fn open_gif(&mut self, editor: &Editor) {
        if self.running.is_some() { return; }
        self.marked_only = editor.root_project().marked_range().is_some();
        self.kind = Some(Kind::Gif);
    }
    pub fn is_open(&self) -> bool { self.kind.is_some() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(kind) = self.kind else { return };
        let project = editor.root_project().clone();
        let mut close = false;
        if let Some(r) = &self.running {
            if let Ok(result) = r.done.try_recv() {
                self.running = None;
                close = true;
                match result { Ok(text) | Err(text) => editor.show_message(text) }
            }
        }
        let mut dest = None;
        if let Some(rx) = &self.picking {
            if let Ok(picked) = rx.try_recv() { self.picking = None; dest = picked; }
        }
        let busy = self.running.is_some() || self.picking.is_some();
        let modal = egui::Modal::new(egui::Id::new("stills-dialog"))
            .frame(super::widgets::dialog_frame(ctx))
            .show(ctx, |ui| {
                ui.set_width(480.0);
                let title = if kind == Kind::Frame { "Export frame" } else { "Export GIF" };
                super::widgets::dialog_title(ui, title, true);
                ui.add_enabled_ui(!busy, |ui| match kind {
                    Kind::Frame => self.frame_options(ui, &project),
                    Kind::Gif => self.gif_options(ui, &project),
                });
                if let Some(r) = &self.running {
                    ui.add_space(6.0);
                    ui.add(egui::ProgressBar::new(f64::from_bits(r.progress.load(Ordering::Relaxed)) as f32).show_percentage());
                }
                let running = self.running.is_some();
                let buttons = widgets::dialog_buttons(ui, |_| {}, if running { "Cancel" } else { "Close" },
                    if running { None } else { Some(("Export…", !busy && !project.is_empty())) });
                if buttons.primary { self.ask_where(ctx, kind, &project.name); }
                if buttons.cancel {
                    if let Some(r) = &self.running { r.cancel.store(true, Ordering::Relaxed); } else if !busy { close = true; }
                }
            });
        if let Some(path) = dest { self.start(ctx, editor, kind, path); }
        if close || (modal.should_close() && !busy) { self.kind = None; }
    }

    fn frame_options(&mut self, ui: &mut egui::Ui, project: &editor_core::Project) {
        widgets::dialog_heading(ui, "Picture");
        widgets::dialog_row(ui, "Format", |ui| {
            for f in [StillImageFormat::Png, StillImageFormat::Jpeg] { ui.radio_value(&mut self.still.format, f, f.title()); }
        });
        if self.still.format == StillImageFormat::Jpeg {
            widgets::dialog_row(ui, "Quality", |ui| { ui.add(egui::Slider::new(&mut self.still.quality, 0.3..=1.0).show_value(false)); });
        }
        widgets::dialog_row(ui, "Size", |ui| {
            let mut custom = self.still_width.is_some();
            ui.radio_value(&mut custom, false, format!("Project ({} × {})", project.settings.width, project.settings.height));
            ui.radio_value(&mut custom, true, "Width");
            if custom != self.still_width.is_some() { self.still_width = custom.then_some(1280); }
            if let Some(w) = &mut self.still_width { widgets::scrub(ui, egui::DragValue::new(w).range(16..=8192).suffix(" px")); }
        });
        widgets::dialog_hint(ui, "The frame at the playhead, as the export draws it.");
    }

    fn gif_options(&mut self, ui: &mut egui::Ui, project: &editor_core::Project) {
        let g = &mut self.gif;
        widgets::dialog_heading(ui, "Picture");
        widgets::dialog_row(ui, "Width", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut g.width).range(AnimatedExportSettings::WIDTH_RANGE.0..=AnimatedExportSettings::WIDTH_RANGE.1).suffix(" px"));
        });
        widgets::dialog_row(ui, "Frames a second", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut g.fps).range(AnimatedExportSettings::FPS_RANGE.0..=AnimatedExportSettings::FPS_RANGE.1));
        });
        widgets::dialog_row(ui, "Colours", |ui| { for q in AnimatedColorQuality::ALL { ui.radio_value(&mut g.color_quality, q, q.title()); } });
        widgets::dialog_row(ui, "Dither", |ui| { ui.checkbox(&mut g.dithering, "Smooth gradients"); });
        widgets::dialog_hint(ui, "Fewer bands in skies and shadows; a larger file.");
        widgets::dialog_heading(ui, "Playing");
        widgets::dialog_row(ui, "Plays", |ui| {
            let mut forever = g.loop_count == 0;
            ui.radio_value(&mut forever, true, "For ever");
            ui.radio_value(&mut forever, false, "Times");
            if forever { g.loop_count = 0; } else {
                if g.loop_count == 0 { g.loop_count = 1; }
                widgets::scrub(ui, egui::DragValue::new(&mut g.loop_count).range(1..=100));
            }
        });
        widgets::dialog_row(ui, "Part", |ui| {
            ui.radio_value(&mut self.marked_only, false, "All of it");
            ui.add_enabled(project.marked_range().is_some(), egui::RadioButton::new(self.marked_only, "In to out"))
                .clicked().then(|| self.marked_only = true);
        });
        g.range = match project.marked_range() { Some(r) if self.marked_only => ExportRange::Range(r), _ => ExportRange::Whole };
        let (w, h) = g.size(&project.settings);
        let frames = g.frames(project).len();
        let mb = g.estimated_file_size(project) as f64 / 1e6;
        widgets::dialog_hint(ui, &format!("{w} × {h}, {frames} frames, about {mb:.1} MB"));
    }

    fn ask_where(&mut self, ctx: &egui::Context, kind: Kind, name: &str) {
        let (title, ext, filter) = match kind {
            Kind::Frame => ("Export frame", self.still.format.file_extension(), self.still.format.title()),
            Kind::Gif => ("Export GIF", "gif", "GIF animation"),
        };
        let (tx, rx) = crossbeam_channel::bounded(1);
        let (file_name, ctx2, ext) = (format!("{name}.{ext}"), ctx.clone(), ext.to_string());
        let filter = filter.to_string();
        std::thread::spawn(move || {
            let file = rfd::FileDialog::new().set_title(title).set_file_name(&file_name).add_filter(&filter, &[ext.as_str()])
                .set_directory(dirs::picture_dir().unwrap_or_default()).save_file();
            let _ = tx.send(file);
            ctx2.request_repaint();
        });
        self.picking = Some(rx);
    }

    fn start(&mut self, ctx: &egui::Context, editor: &mut Editor, kind: Kind, mut dest: PathBuf) {
        let ext = if kind == Kind::Gif { "gif" } else { self.still.format.file_extension() };
        if dest.extension().is_none() { dest.set_extension(ext); }
        let project = editor.root_project().clone();
        let folder = editor.media_folder();
        let t = editor.playhead();
        let mut still = self.still;
        still.resolution = match self.still_width { Some(w) => ExportResolution::Custom { width: w, height: 0 }, None => ExportResolution::Project };
        let gif = self.gif;
        let (progress, cancel) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicBool::new(false)));
        let (tx, done) = crossbeam_channel::bounded(1);
        let (p, c, ctx2) = (progress.clone(), cancel.clone(), ctx.clone());
        std::thread::spawn(move || {
            let result = (|| -> Result<String, String> {
                let mut media = crate::export::system_media()?;
                match kind {
                    Kind::Frame => {
                        stills::export_still(&project, &folder, t, &still, &dest, media.as_mut())?;
                        Ok(format!("Saved the frame to {}.", dest.display()))
                    }
                    Kind::Gif => {
                        let mut report = |f: f64| { p.store(f.to_bits(), Ordering::Relaxed); ctx2.request_repaint(); };
                        let n = stills::export_gif(&project, &folder, &gif, &dest, media.as_mut(), &c, &mut report)?;
                        Ok(format!("Saved a GIF of {n} frames to {}.", dest.display()))
                    }
                }
            })();
            let _ = tx.send(result);
            ctx2.request_repaint();
        });
        self.running = Some(Running { progress, cancel, done });
    }
}
