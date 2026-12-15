//! The editor, laid out as cards like the iPad app: the header on top, the Project and Effects panel on the left,
//! the program monitor in the middle, Effect Controls on the right, the sequence (tools and timeline) along the
//! bottom and a line of hints under it.
//!
//! It fits windows from about 900×560 points up to 4K: the side panels shrink first, and below a width the left one
//! folds into a narrow strip (either can be folded or opened by hand; "Layout" puts everything back). The tools
//! lose their words, then move into a "…" menu, when there is no room for them; Export always stays.

use super::export_dialog::ExportDialog;
use super::inspector::Inspector;
use super::media_bin::MediaBin;
use super::preview::Preview;
use super::timeline::Timeline;
use super::{effects, icons, theme, widgets, Go};
use crate::editor::{Editor, Waker};
use crate::media::{AudioPlayer, FrameServer};
use crossbeam_channel::Receiver;
use editor_core::{Time, TrackKind};
use egui::{Key, Margin, Modifiers, RichText};
use std::path::PathBuf;
use std::sync::Arc;

/// The kinds of file the import dialog offers (anything can still be dropped on the window).
const MEDIA_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "mts", "m2ts", "webm", "3gp", "mp3", "m4a", "aac", "wav", "wma",
    "flac", "aiff", "aif", "jpg", "jpeg", "png", "heic", "heif", "bmp", "gif", "tif", "tiff", "webp",
];

/// Below this window width (in points) the left panel starts folded into a strip.
const FOLD_LEFT_BELOW: f32 = 1180.0;
/// Below this window height the sequence's header and its tools share one row.
const ONE_ROW_BELOW: f32 = 820.0;
const STRIP_WIDTH: f32 = 56.0;
const COMING_SOON: &str = "Coming soon on Windows";

#[derive(Clone, Copy, PartialEq, Eq)]
enum LeftTab { Project, Effects }

/// The sequence's tools, in the order they leave the bar for the "…" menu when it is too narrow (first the last).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Tool { Media, Split, Delete, Ripple, Track, Title, Voice }

impl Tool {
    const BY_IMPORTANCE: [Tool; 7] = [Tool::Media, Tool::Split, Tool::Delete, Tool::Ripple, Tool::Track, Tool::Title, Tool::Voice];
    /// The order in the bar.
    const IN_BAR: [Tool; 7] = [Tool::Media, Tool::Title, Tool::Split, Tool::Delete, Tool::Ripple, Tool::Track, Tool::Voice];

    fn icon(self) -> &'static str {
        match self {
            Tool::Media => icons::SQUARE_PLUS, Tool::Title => icons::TYPE, Tool::Split => icons::SCISSORS,
            Tool::Delete => icons::TRASH, Tool::Ripple => icons::RIPPLE, Tool::Track => icons::LAYERS, Tool::Voice => icons::MIC,
        }
    }
    fn word(self) -> &'static str {
        match self {
            Tool::Media => "Media", Tool::Title => "Title", Tool::Split => "Split", Tool::Delete => "Delete",
            Tool::Ripple => "Ripple", Tool::Track => "Track", Tool::Voice => "Voice",
        }
    }
    fn label(self) -> &'static str {
        match self {
            Tool::Media => "Import media (Ctrl+I)",
            Tool::Title => "Add a title",
            Tool::Split => "Split at the playhead (S)",
            Tool::Delete => "Delete the selected clip (Delete)",
            Tool::Ripple => "Delete the selected clip and close the gap (Shift+Delete)",
            Tool::Track => "Add a track",
            Tool::Voice => "Record a voice-over",
        }
    }
}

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
    left_tab: LeftTab,
    /// Opened or folded by hand; None follows the window's width.
    left_open: Option<bool>,
    right_open: Option<bool>,
    /// Changed by "Layout": the panels get new ids, so their remembered sizes are forgotten.
    layout: u32,
}

impl EditorScreen {
    pub fn new(editor: Editor) -> EditorScreen {
        let name = editor.project().name.clone();
        EditorScreen {
            editor, timeline: Timeline::default(), preview: Preview::default(), bin: MediaBin::default(),
            inspector: Inspector, name, picked: None, export: ExportDialog::default(), left_tab: LeftTab::Project,
            left_open: None, right_open: None, layout: 0,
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

        let screen = ctx.content_rect();
        let (w, h) = (screen.width(), screen.height());
        let half = (theme::GAP / 2.0) as i8;
        let edge = theme::GAP as i8;
        let gen = self.layout;

        egui::TopBottomPanel::top("editor-top")
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(Margin { left: 12, right: 12, top: 6, bottom: 4 }))
            .show_separator_line(false)
            .show(ctx, |ui| { if self.header(ui) { go = Go::BackToProjects; } });
        egui::TopBottomPanel::bottom("editor-status")
            .exact_height(30.0)
            .show_separator_line(false)
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(Margin::symmetric(14, 4)))
            .show(ctx, |ui| self.status(ui));
        let one_row = h < ONE_ROW_BELOW;
        egui::TopBottomPanel::bottom(egui::Id::new(("editor-sequence", gen)))
            .resizable(true)
            .show_separator_line(false)
            // Short windows give the picture a little more of the height.
            .default_height((h * if h < 720.0 { 0.40 } else { 0.44 }).max(210.0))
            .height_range(190.0..=(h * 0.7).max(240.0))
            .frame(widgets::panel_frame(Margin { left: edge, right: edge, top: half, bottom: half }).inner_margin(Margin { left: 10, right: 10, top: 0, bottom: 4 }))
            .show(ctx, |ui| self.sequence(ui, ctx, frames, one_row));

        let left_open = self.left_open.unwrap_or(w >= FOLD_LEFT_BELOW);
        let left_frame = widgets::panel_frame(Margin { left: edge, right: half, top: half, bottom: half });
        if left_open {
            egui::SidePanel::left(egui::Id::new(("editor-left", gen)))
                .resizable(true)
                .show_separator_line(false)
                .default_width((w * 0.24).clamp(230.0, 380.0))
                .width_range(200.0..=(w * 0.28).clamp(240.0, 460.0))
                .frame(left_frame.inner_margin(Margin { left: 10, right: 10, top: 0, bottom: 8 }))
                .show(ctx, |ui| self.left_panel(ui, ctx));
        } else {
            egui::SidePanel::left(egui::Id::new(("editor-left-strip", gen)))
                .resizable(false)
                .show_separator_line(false)
                .exact_width(STRIP_WIDTH)
                .frame(left_frame.inner_margin(Margin::symmetric(2, 6)))
                .show(ctx, |ui| self.left_strip(ui, ctx));
        }
        let right_open = self.right_open.unwrap_or(true);
        let right_frame = widgets::panel_frame(Margin { left: half, right: edge, top: half, bottom: half });
        if right_open {
            egui::SidePanel::right(egui::Id::new(("editor-right", gen)))
                .resizable(true)
                .show_separator_line(false)
                .default_width((w * 0.24).clamp(260.0, 400.0))
                .width_range(240.0..=(w * 0.3).clamp(280.0, 480.0))
                .frame(right_frame.inner_margin(Margin { left: 10, right: 10, top: 0, bottom: 8 }))
                .show(ctx, |ui| {
                    let (_, close) = widgets::panel_header(ui, &[("", "Effect Controls")], 0, |ui| {
                        widgets::sized_icon_button(ui, icons::CLOSE, "Close Effect Controls", true, 32.0, 16.0).clicked()
                    });
                    if close { self.right_open = Some(false); }
                    self.inspector.ui(ui, &mut self.editor);
                });
        } else {
            egui::SidePanel::right(egui::Id::new(("editor-right-strip", gen)))
                .resizable(false)
                .show_separator_line(false)
                .exact_width(STRIP_WIDTH)
                .frame(right_frame.inner_margin(Margin::symmetric(2, 6)))
                .show(ctx, |ui| {
                    ui.vertical_centered(|ui| {
                        if widgets::sized_icon_button(ui, icons::PANEL_RIGHT_OPEN, "Show Effect Controls", true, theme::TOUCH, 18.0).clicked() {
                            self.right_open = Some(true);
                        }
                    });
                });
        }
        let title = format!("Program · {}", self.editor.project().name);
        egui::CentralPanel::default()
            .frame(widgets::panel_frame(Margin::same(half)).inner_margin(Margin { left: 10, right: 10, top: 0, bottom: 4 }))
            .show(ctx, |ui| {
                widgets::panel_header(ui, &[("", &title)], 0, |_| {});
                self.preview.ui(ui, &mut self.editor, frames);
            });

        self.export.ui(ctx, &mut self.editor);
        if ctx.input(|i| !i.raw.hovered_files.is_empty()) && !exporting { drop_hint(ctx); }
        go
    }

    /// The app's name and the project's (which can be renamed in place), then Projects and Layout. True when
    /// "Projects" was pressed.
    fn header(&mut self, ui: &mut egui::Ui) -> bool {
        let mut back = false;
        ui.horizontal(|ui| {
            ui.set_min_height(theme::TOUCH);
            app_tile(ui);
            let right_width = 2.0 * 96.0;
            ui.vertical(|ui| {
                ui.spacing_mut().item_spacing.y = 0.0;
                ui.add_space(2.0);
                ui.label(RichText::new("Destinova Studio").font(theme::bold(17.0)).color(egui::Color32::WHITE));
                let width = (ui.available_width() - right_width).clamp(80.0, 360.0);
                let name = ui.add(egui::TextEdit::singleline(&mut self.name).frame(false).desired_width(width)
                    .font(egui::FontId::proportional(13.0)).text_color(theme::TEXT_DIM).margin(egui::vec2(0.0, 1.0))
                    .hint_text("Project name"));
                name.widget_info(|| egui::WidgetInfo::text_edit(true, self.name.clone(), "", "Project name"));
                let name = name.on_hover_text("Click to rename the project");
                if name.lost_focus() {
                    self.editor.rename_project(&self.name);
                    self.name = self.editor.project().name.clone();
                }
            });
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let layout = widgets::plain_button(ui, &format!("{}  Layout", icons::LAYOUT), "Put the panels back to their usual sizes", true)
                    .on_hover_text("Put the panels back to their usual sizes");
                if layout.clicked() {
                    self.layout += 1;
                    self.left_open = None;
                    self.right_open = None;
                }
                back = widgets::plain_button(ui, &format!("{}  Projects", icons::FOLDER), "Back to the projects", true).clicked();
            });
        });
        back
    }

    fn left_panel(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let active = match self.left_tab { LeftTab::Project => 0, LeftTab::Effects => 1 };
        let (clicked, fold) = widgets::panel_header(ui, &[("", "Project"), ("", "Effects")], active, |ui| {
            widgets::sized_icon_button(ui, icons::PANEL_LEFT_CLOSE, "Fold this panel", true, 32.0, 16.0).clicked()
        });
        match clicked {
            Some(0) => self.left_tab = LeftTab::Project,
            Some(_) => self.left_tab = LeftTab::Effects,
            None => {}
        }
        if fold { self.left_open = Some(false); }
        match self.left_tab {
            LeftTab::Project => if self.bin.ui(ui, &mut self.editor) { self.ask_for_files(ctx); },
            LeftTab::Effects => effects::ui(ui, &mut self.editor),
        }
    }

    /// The left panel folded: buttons to open it on either tab, and Import.
    fn left_strip(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.vertical_centered(|ui| {
            let b = |ui: &mut egui::Ui, icon, label| widgets::sized_icon_button(ui, icon, label, true, theme::TOUCH, 18.0).clicked();
            if b(ui, icons::PANEL_LEFT_OPEN, "Show the Project and Effects panel") { self.left_open = Some(true); }
            if b(ui, icons::FILM, "Project media") { self.left_open = Some(true); self.left_tab = LeftTab::Project; }
            if b(ui, icons::SPARKLES, "Effects and transitions") { self.left_open = Some(true); self.left_tab = LeftTab::Effects; }
            if b(ui, icons::DOWNLOAD, "Import media (Ctrl+I)") { self.ask_for_files(ctx); }
        });
    }

    /// The sequence panel: its header (with Marker and the zoom), the tools, and the timeline.
    fn sequence(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, frames: &FrameServer, one_row: bool) {
        let full = ui.max_rect();
        let row = ui.horizontal(|ui| {
            ui.set_min_height(widgets::HEADER_HEIGHT);
            ui.label(RichText::new(icons::GRIP).size(16.0).color(theme::TEXT_DIM));
            ui.add_space(4.0);
            sequence_tab(ui);
            let marker = widgets::flat_tool(ui, icons::BOOKMARK_PLUS, "Marker", "Add a marker at the playhead (M)", true, true, Some(theme::AMBER));
            if marker.clicked() { self.editor.add_marker(); }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if one_row { self.export_button(ui); }
                self.zoom(ui);
                if one_row {
                    ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                        ui.add_space(4.0);
                        ui.separator();
                        self.tools(ui, ctx);
                    });
                }
            });
        });
        let y = row.response.rect.max.y;
        ui.painter().hline(full.x_range(), y, egui::Stroke::new(1.0_f32, theme::LINE));
        if !one_row {
            let row = ui.horizontal(|ui| {
                ui.set_min_height(theme::TOUCH);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    self.export_button(ui);
                    ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| self.tools(ui, ctx));
                });
            });
            ui.painter().hline(full.x_range(), row.response.rect.max.y, egui::Stroke::new(1.0_f32, theme::LINE));
        }
        ui.add_space(1.0);
        // The timeline reaches the panel's sides.
        let mut rect = ui.available_rect_before_wrap();
        rect.min.x = full.min.x - 9.0;
        rect.max.x = full.max.x + 9.0;
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
        self.timeline.ui(&mut child, &mut self.editor, frames);
        ui.advance_cursor_after_rect(rect);
    }

    fn export_button(&mut self, ui: &mut egui::Ui) {
        let empty = self.editor.project().is_empty();
        let r = widgets::flat_tool(ui, icons::SHARE, "Export", "Export the video (Ctrl+E)", !empty, true, Some(theme::ACCENT))
            .on_hover_text("Export the video (Ctrl+E)")
            .on_disabled_hover_text("Put something on the timeline to export it");
        if r.clicked() { self.open_export(); }
    }

    /// − 50% +: the zoom, 100% showing the whole project.
    fn zoom(&mut self, ui: &mut egui::Ui) {
        let playhead = self.editor.playhead();
        if widgets::sized_icon_button(ui, icons::PLUS, "Zoom in (+)", true, 36.0, 16.0).clicked() { self.timeline.zoom_around_playhead(1.5, playhead); }
        let percent = self.timeline.zoom_percent();
        ui.label(RichText::new(format!("{percent:.0}%")).size(13.0).color(theme::TEXT_DIM))
            .on_hover_text("How far the timeline is zoomed in: 100% shows the whole project");
        if widgets::sized_icon_button(ui, icons::MINUS, "Zoom out (−)", true, 36.0, 16.0).clicked() { self.timeline.zoom_around_playhead(1.0 / 1.5, playhead); }
    }

    /// The tools, as many with words as fit, then as icons, then the rest in a "…" menu.
    fn tools(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let room = ui.available_width() - 8.0;
        let gap = ui.spacing().item_spacing.x;
        let width = |ui: &egui::Ui, tools: &[Tool], words: bool, more: bool| -> f32 {
            let w: f32 = tools.iter().map(|t| widgets::flat_tool_width(ui, t.icon(), t.word(), words) + gap).sum();
            w + if more { theme::ROW + gap } else { 0.0 }
        };
        // Try every tool with words, then as icons; then leave out the least important, one at a time.
        let mut fit = (Tool::BY_IMPORTANCE.len(), false);
        'search: for n in (0..=Tool::BY_IMPORTANCE.len()).rev() {
            let kept: Vec<Tool> = Tool::IN_BAR.iter().copied().filter(|t| Tool::BY_IMPORTANCE[..n].contains(t)).collect();
            for words in [true, false] {
                if width(ui, &kept, words, n < Tool::BY_IMPORTANCE.len()) <= room { fit = (n, words); break 'search; }
            }
            fit = (n, false);
        }
        let (n, words) = fit;
        let mut pressed: Option<(Tool, Option<TrackKind>)> = None;
        for tool in Tool::IN_BAR.iter().copied().filter(|t| Tool::BY_IMPORTANCE[..n].contains(t)) {
            let (enabled, why) = self.tool_state(tool);
            if tool == Tool::Track {
                let caption = if words { format!("{}  {}", tool.icon(), tool.word()) } else { tool.icon().to_string() };
                let button = egui::Button::new(RichText::new(caption).size(14.0)).frame_when_inactive(false).min_size(egui::vec2(theme::ROW, theme::ROW));
                let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
                    if let Some(kind) = track_menu(ui) { pressed = Some((Tool::Track, Some(kind))); }
                });
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, tool.label()));
                r.on_hover_text(tool.label());
                continue;
            }
            let r = widgets::flat_tool(ui, tool.icon(), tool.word(), tool.label(), enabled, words, None);
            let r = if let Some(why) = why { r.on_disabled_hover_text(why) } else { r };
            if r.clicked() { pressed = Some((tool, None)); }
        }
        if n < Tool::BY_IMPORTANCE.len() {
            let more = egui::Button::new(RichText::new(icons::MORE).size(16.0)).frame_when_inactive(false).min_size(egui::vec2(theme::ROW, theme::ROW));
            let (r, _) = egui::containers::menu::MenuButton::from_button(more).ui(ui, |ui| {
                ui.set_min_width(220.0);
                for tool in Tool::IN_BAR.iter().copied().filter(|t| !Tool::BY_IMPORTANCE[..n].contains(t)) {
                    if tool == Tool::Track {
                        if let Some(kind) = track_menu(ui) { pressed = Some((Tool::Track, Some(kind))); }
                        continue;
                    }
                    let (enabled, why) = self.tool_state(tool);
                    let r = ui.add_enabled(enabled, egui::Button::new(format!("{}  {}", tool.icon(), tool.label())));
                    let r = if let Some(why) = why { r.on_disabled_hover_text(why) } else { r };
                    if r.clicked() { pressed = Some((tool, None)); }
                }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "More tools"));
            r.on_hover_text("More tools");
        }
        match pressed {
            Some((Tool::Media, _)) => self.ask_for_files(ctx),
            Some((Tool::Split, _)) => self.editor.split_at_playhead(),
            Some((Tool::Delete, _)) => self.editor.delete_selection(false),
            Some((Tool::Ripple, _)) => self.editor.delete_selection(true),
            Some((Tool::Track, Some(kind))) => self.editor.add_track(kind),
            _ => {}
        }
    }

    /// Whether a tool can be used now, and why not.
    fn tool_state(&self, tool: Tool) -> (bool, Option<&'static str>) {
        let has = self.editor.selection.is_some();
        match tool {
            Tool::Delete | Tool::Ripple if !has => (false, Some("Select a clip first")),
            // Titles can't be added here yet, and voice-overs need the sound recorder.
            Tool::Title | Tool::Voice => (false, Some(COMING_SOON)),
            _ => (true, None),
        }
    }

    fn status(&mut self, ui: &mut egui::Ui) {
        ui.horizontal_centered(|ui| {
            if self.editor.importing() > 0 {
                ui.spinner();
                let n = self.editor.importing();
                ui.label(format!("Importing {n} file{}…", if n == 1 { "" } else { "s" }));
            }
            match self.editor.message() {
                Some(m) => { ui.add(egui::Label::new(RichText::new(&m.text).color(theme::AMBER)).truncate()); }
                None => {
                    let hint = if self.editor.project().is_empty() {
                        "Import videos, sounds and pictures, or drop them on the window."
                    } else {
                        "Press Space to play. Drag clips to move them, their edges to trim."
                    };
                    ui.add(egui::Label::new(RichText::new(hint).color(theme::TEXT_DIM).size(13.0)).truncate());
                }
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

/// The app's icon: a film strip on a small rounded tile.
pub fn app_tile(ui: &mut egui::Ui) {
    let (rect, _) = ui.allocate_exact_size(egui::vec2(40.0, 40.0), egui::Sense::hover());
    let p = ui.painter();
    p.rect(rect, 10, theme::RAISED, egui::Stroke::new(1.0_f32, egui::Color32::from_rgb(60, 80, 110)), egui::StrokeKind::Inside);
    p.text(rect.center(), egui::Align2::CENTER_CENTER, icons::FILM, egui::FontId::proportional(20.0), theme::ACCENT);
}

/// "Main sequence": the one tab of the sequence panel, underlined.
fn sequence_tab(ui: &mut egui::Ui) {
    let font = theme::bold(14.0);
    let galley = ui.painter().layout_no_wrap("Main sequence".into(), font, egui::Color32::WHITE);
    let size = egui::vec2(galley.size().x + 26.0 + 20.0, widgets::HEADER_HEIGHT);
    let (rect, r) = ui.allocate_exact_size(size, egui::Sense::hover());
    let p = ui.painter();
    p.text(egui::pos2(rect.min.x + 10.0, rect.center().y), egui::Align2::LEFT_CENTER, icons::FILM, egui::FontId::proportional(17.0), theme::ACCENT);
    p.galley(egui::pos2(rect.min.x + 36.0, rect.center().y - galley.size().y / 2.0), galley, egui::Color32::WHITE);
    p.rect_filled(egui::Rect::from_min_max(egui::pos2(rect.min.x, rect.max.y - 2.0), rect.max), 1, theme::ACCENT);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, true, "Main sequence"));
}

fn track_menu(ui: &mut egui::Ui) -> Option<TrackKind> {
    let mut kind = None;
    if ui.button(format!("{}  Add a video track", icons::FILM)).clicked() { kind = Some(TrackKind::Video); }
    if ui.button(format!("{}  Add an audio track", icons::WAVEFORM)).clicked() { kind = Some(TrackKind::Audio); }
    kind
}

/// While files are dragged over the window.
fn drop_hint(ctx: &egui::Context) {
    let rect = ctx.content_rect();
    let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::new("drop-hint")));
    painter.rect_filled(rect, 0, egui::Color32::from_black_alpha(170));
    painter.rect_stroke(rect.shrink(12.0), 12, egui::Stroke::new(3.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
    painter.text(rect.center(), egui::Align2::CENTER_CENTER, "Drop to import into the project", egui::FontId::proportional(26.0), egui::Color32::WHITE);
}
