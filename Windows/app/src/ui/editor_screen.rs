//! The editor: toolbar on top, media on the left, the preview in the middle, the inspector on the right and the
//! timeline along the bottom, as in Premiere or DaVinci Resolve.

use super::export_dialog::{self, ExportDialog};
use super::inspector::Inspector;
use super::media_bin::MediaBin;
use super::preview::Preview;
use super::timeline::Timeline;
use super::{theme, widgets, Go};
use crate::editor::{Editor, Waker};
use crate::media::{AudioPlayer, FrameServer};
use crossbeam_channel::Receiver;
use editor_core::{Time, TrackKind};
use egui::{Key, Modifiers, RichText};
use std::path::PathBuf;
use std::sync::Arc;

/// The kinds of file the import dialog offers (anything can still be dropped on the window).
const MEDIA_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "mts", "m2ts", "webm", "3gp", "mp3", "m4a", "aac", "wav", "wma",
    "flac", "aiff", "aif", "jpg", "jpeg", "png", "heic", "heif", "bmp", "gif", "tif", "tiff", "webp",
];

pub struct EditorScreen {
    pub editor: Editor,
    timeline: Timeline,
    preview: Preview,
    bin: MediaBin,
    inspector: Inspector,
    name: String,
    /// Files chosen in the import dialog, which runs on a thread of its own so the window keeps drawing.
    picked: Option<Receiver<Vec<PathBuf>>>,
    export: ExportDialog,
}

impl EditorScreen {
    pub fn new(editor: Editor) -> EditorScreen {
        let name = editor.project().name.clone();
        EditorScreen {
            editor, timeline: Timeline::default(), preview: Preview::default(), bin: MediaBin::default(),
            inspector: Inspector, name, picked: None, export: ExportDialog::default(),
        }
    }

    pub fn close(self) -> AudioPlayer { self.editor.close() }

    /// The demo opens with a clip selected and the playhead where the title and a picture overlap.
    pub fn set_up_demo(&mut self) {
        let p = self.editor.project();
        let with_transition = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.transition_in.is_some()).map(|c| c.id);
        self.editor.selection = with_transition;
        self.editor.seek(Time::seconds(3.0));
    }

    /// Opens the Export window (also for the build's screenshot of it).
    pub fn open_export(&mut self) { self.export.open(&mut self.editor); }

    pub fn ui(&mut self, ctx: &egui::Context, frames: &FrameServer) -> Go {
        let mut go = Go::Stay;
        let wake = self.editor.tick();
        if let Some(w) = wake { ctx.request_repaint_after(w); }
        if self.editor.is_playing() { ctx.request_repaint(); }
        if let Some(rx) = &self.picked {
            if let Ok(files) = rx.try_recv() {
                self.picked = None;
                self.editor.import(files);
            }
        }
        // While the Export window is open the project stays as it is: no dropped files, no shortcuts.
        let exporting = self.export.is_open();
        let dropped: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().filter_map(|f| f.path.clone()).collect());
        if !dropped.is_empty() && !exporting { self.editor.import(dropped); }
        if !ctx.wants_keyboard_input() && !exporting { self.keys(ctx); }
        if self.editor.project().name != self.name && !ctx.wants_keyboard_input() {
            self.name = self.editor.project().name.clone();
        }

        egui::TopBottomPanel::top("editor-top")
            .frame(egui::Frame::new().fill(theme::PANEL).inner_margin(egui::Margin::symmetric(10, 6)))
            .show(ctx, |ui| { if self.toolbar(ui, ctx) { go = Go::BackToProjects; } });
        egui::TopBottomPanel::bottom("editor-status")
            .exact_height(26.0)
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin::symmetric(12, 4)))
            .show(ctx, |ui| self.status(ui));
        let full = ctx.content_rect().height();
        egui::TopBottomPanel::bottom("editor-timeline")
            .resizable(true)
            .default_height((full * 0.42).max(220.0))
            .height_range(160.0..=(full * 0.75).max(200.0))
            .frame(egui::Frame::new().fill(theme::BG))
            .show(ctx, |ui| self.timeline.ui(ui, &mut self.editor, frames));
        egui::SidePanel::left("editor-bin")
            .resizable(true)
            .default_width(250.0)
            .width_range(180.0..=420.0)
            .frame(egui::Frame::new().fill(theme::PANEL).inner_margin(10))
            .show(ctx, |ui| {
                if self.bin.ui(ui, &mut self.editor) { self.ask_for_files(ctx); }
            });
        egui::SidePanel::right("editor-inspector")
            .resizable(true)
            .default_width(300.0)
            .width_range(240.0..=440.0)
            .frame(egui::Frame::new().fill(theme::PANEL).inner_margin(12))
            .show(ctx, |ui| self.inspector.ui(ui, &mut self.editor));
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(8))
            .show(ctx, |ui| self.preview.ui(ui, &mut self.editor, frames));

        self.export.ui(ctx, &mut self.editor);
        if ctx.input(|i| !i.raw.hovered_files.is_empty()) && !exporting { drop_hint(ctx); }
        go
    }

    /// True when "back to projects" was pressed.
    fn toolbar(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) -> bool {
        let mut back = false;
        // Export stays at the right end; the other tools scroll if the window is too narrow for them all.
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let empty = self.editor.project().is_empty();
            let export = export_dialog::accent_button(ui, "⬆  Export", "Export the video (Ctrl+E)", !empty)
                .on_hover_text("Export the video (Ctrl+E)")
                .on_disabled_hover_text("Put something on the timeline to export it");
            if export.clicked() { self.open_export(); }
            ui.separator();
            egui::ScrollArea::horizontal().auto_shrink([false, true]).scroll_bar_visibility(egui::scroll_area::ScrollBarVisibility::AlwaysHidden).show(ui, |ui| {
                ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                    back = widgets::tool_button(ui, "⬅", "Projects", "Back to the projects", true).clicked();
                    let name = ui.add(egui::TextEdit::singleline(&mut self.name).desired_width(200.0).font(egui::TextStyle::Heading)
                        .hint_text("Project name").margin(egui::vec2(8.0, 10.0)));
                    name.widget_info(|| egui::WidgetInfo::text_edit(true, self.name.clone(), "", "Project name"));
                    if name.lost_focus() {
                        self.editor.rename_project(&self.name);
                        self.name = self.editor.project().name.clone();
                    }
                    ui.separator();
                    if widgets::tool_button(ui, "⬇", "Import", "Import media (Ctrl+I)", true).on_hover_text("Import media (Ctrl+I)").clicked() {
                        self.ask_for_files(ctx);
                    }
                    ui.separator();
                    let undo_tip = self.editor.undo_name().map(|n| format!("Undo {n} (Ctrl+Z)")).unwrap_or_else(|| "Nothing to undo".into());
                    if widgets::icon_button(ui, "⟲", &undo_tip, self.editor.can_undo()).clicked() { self.editor.undo(); }
                    let redo_tip = self.editor.redo_name().map(|n| format!("Redo {n} (Ctrl+Shift+Z)")).unwrap_or_else(|| "Nothing to redo".into());
                    if widgets::icon_button(ui, "⟳", &redo_tip, self.editor.can_redo()).clicked() { self.editor.redo(); }
                    ui.separator();
                    if widgets::tool_button(ui, "✂", "Split", "Split at the playhead (S)", true).on_hover_text("Split at the playhead (S)").clicked() {
                        self.editor.split_at_playhead();
                    }
                    let has = self.editor.selection.is_some();
                    if widgets::tool_button(ui, "🗑", "Delete", "Delete the selected clip (Delete)", has).on_hover_text("Delete the selected clip (Delete)").clicked() {
                        self.editor.delete_selection(false);
                    }
                    if widgets::tool_button(ui, "⚑", "Marker", "Add a marker at the playhead (M)", true).on_hover_text("Add a marker at the playhead (M)").clicked() {
                        self.editor.add_marker();
                    }
                    ui.separator();
                    if widgets::tool_button(ui, "+", "Video track", "Add a video track", true).clicked() { self.editor.add_track(TrackKind::Video); }
                    if widgets::tool_button(ui, "+", "Audio track", "Add an audio track", true).clicked() { self.editor.add_track(TrackKind::Audio); }
                });
            });
        });
        back
    }

    fn status(&mut self, ui: &mut egui::Ui) {
        ui.horizontal_centered(|ui| {
            if self.editor.importing() > 0 {
                ui.spinner();
                let n = self.editor.importing();
                ui.label(format!("Importing {n} file{}…", if n == 1 { "" } else { "s" }));
            }
            if let Some(m) = self.editor.message() {
                ui.label(RichText::new(&m.text).color(egui::Color32::from_rgb(255, 196, 92)));
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let s = &self.editor.project().settings;
                ui.label(RichText::new(format!("{}×{}  ·  {}", s.width, s.height, widgets::rate_text(s.frame_rate))).color(theme::TEXT_DIM).size(12.0));
            });
        });
    }

    fn ask_for_files(&mut self, ctx: &egui::Context) {
        if self.picked.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        std::thread::spawn(move || {
            let files = rfd::FileDialog::new()
                .set_title("Import media")
                .add_filter("Videos, sounds and pictures", MEDIA_EXTENSIONS)
                .add_filter("All files", &["*"])
                .pick_files()
                .unwrap_or_default();
            let _ = tx.send(files);
            waker();
        });
        self.picked = Some(rx);
    }

    fn keys(&mut self, ctx: &egui::Context) {
        let e = &mut self.editor;
        let mut import = false;
        let mut export = false;
        let mut zoom = 0.0f32;
        ctx.input_mut(|i| {
            let none = Modifiers::NONE;
            let shift = Modifiers::SHIFT;
            let cmd = Modifiers::COMMAND;
            let cmd_shift = Modifiers::COMMAND | Modifiers::SHIFT;
            // Escape gives up a drag; otherwise it is left for menus and dialogs to close themselves.
            if e.is_dragging() && i.consume_key(none, Key::Escape) { e.cancel_drag(); }
            if i.consume_key(cmd_shift, Key::Z) || i.consume_key(cmd, Key::Y) { e.redo(); }
            if i.consume_key(cmd, Key::Z) { e.undo(); }
            if i.consume_key(cmd, Key::K) { e.split_at_playhead(); }
            if i.consume_key(cmd, Key::I) { import = true; }
            if i.consume_key(cmd, Key::E) { export = true; }
            if i.consume_key(none, Key::Space) { e.toggle_play(); }
            // J, K and L: back, stop, play. The sound player plays forwards at normal speed only for now.
            if i.consume_key(none, Key::J) {
                let t = e.playhead() - Time(Time::PER_SECOND);
                e.seek(t);
            }
            if i.consume_key(none, Key::K) { e.pause(); }
            if i.consume_key(none, Key::L) && !e.is_playing() { e.play(); }
            if i.consume_key(shift, Key::ArrowLeft) { e.step_frames(-10); }
            if i.consume_key(shift, Key::ArrowRight) { e.step_frames(10); }
            if i.consume_key(none, Key::ArrowLeft) { e.step_frames(-1); }
            if i.consume_key(none, Key::ArrowRight) { e.step_frames(1); }
            if i.consume_key(none, Key::Home) { e.seek(Time::ZERO); }
            if i.consume_key(none, Key::End) { let end = e.project().duration(); e.pause(); e.seek(end); }
            if i.consume_key(none, Key::S) { e.split_at_playhead(); }
            if i.consume_key(shift, Key::Delete) || i.consume_key(shift, Key::Backspace) { e.delete_selection(true); }
            if i.consume_key(none, Key::Delete) || i.consume_key(none, Key::Backspace) { e.delete_selection(false); }
            if i.consume_key(none, Key::M) { e.add_marker(); }
            if i.consume_key(none, Key::Plus) || i.consume_key(none, Key::Equals) { zoom = 1.5; }
            if i.consume_key(none, Key::Minus) { zoom = 1.0 / 1.5; }
        });
        if import { self.ask_for_files(ctx); }
        if export { self.open_export(); }
        if zoom != 0.0 { self.timeline.zoom_around_playhead(zoom, self.editor.playhead()); }
    }
}

/// While files are dragged over the window.
fn drop_hint(ctx: &egui::Context) {
    let rect = ctx.content_rect();
    let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::new("drop-hint")));
    painter.rect_filled(rect, 0, egui::Color32::from_black_alpha(170));
    painter.rect_stroke(rect.shrink(12.0), 12, egui::Stroke::new(3.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
    painter.text(rect.center(), egui::Align2::CENTER_CENTER, "Drop to import into the project", egui::FontId::proportional(26.0), egui::Color32::WHITE);
}
