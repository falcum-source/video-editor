//! The editor, laid out like desktop editing software: the menu bar on top, the Project and Effects panel on the
//! left, the program monitor in the middle, Effect Controls on the right, the sequence (its toolbar and the
//! timeline) along the bottom and a status bar under it. Panels sit edge to edge with 1-pixel splitters that can be
//! dragged; their sizes and which of them show are remembered between runs (`layout`).
//!
//! Every command (menu item, toolbar button, key, right-click) is an `Action` carried out by `run`, and can be used
//! when `can` says so: the menus grey out what doesn't apply, the keys do nothing then.

use super::export_dialog::ExportDialog;
use super::inspector::Inspector;
use super::layout::{Layout, PreviewQuality};
use super::media_bin::MediaBin;
use super::menu::{self, Chosen, MenuState};
use super::preview::Preview;
use super::shortcuts::{self, Action};
use super::timeline::{Timeline, Tool};
use super::{effects, icons, theme, widgets, Go};
use crate::editor::{Editor, Waker};
use crate::media::{waveform::Waveforms, AudioPlayer, FrameServer};
use crossbeam_channel::Receiver;
use editor_core::{EditDirection, Project, Time, TrackKind, Transition, TransitionKind};
use egui::{Margin, RichText};
use std::path::PathBuf;
use std::sync::Arc;

/// The kinds of file the import dialog offers (anything can still be dropped on the window).
const MEDIA_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "mts", "m2ts", "webm", "3gp", "mp3", "m4a", "aac", "wav", "wma",
    "flac", "aiff", "aif", "jpg", "jpeg", "png", "heic", "heif", "bmp", "gif", "tif", "tiff", "webp",
];

#[derive(Clone, Copy, PartialEq, Eq)]
enum LeftTab { Project, Effects }

/// What a file dialog running on its own thread gives back.
enum Picked {
    Media(Vec<PathBuf>),
    Project(Option<PathBuf>),
}

pub struct EditorScreen {
    pub editor: Editor,
    timeline: Timeline,
    preview: Preview,
    bin: MediaBin,
    inspector: Inspector,
    voice: super::voice_over::VoiceOver,
    color: super::color::ColorPanel,
    name: String,
    /// A file dialog's answer, which runs on a thread of its own so the window keeps drawing.
    picked: Option<Receiver<Picked>>,
    export: ExportDialog,
    left_tab: LeftTab,
    layout: Layout,
    /// The layout as last written to disk.
    saved_layout: Layout,
    /// No layout was remembered: the first frame sizes the panels for the window.
    fresh_layout: bool,
    /// Changed by "Reset layout": the panels get new ids, so their remembered sizes are forgotten.
    generation: u32,
    /// The Speed window's value (percent) while it is open.
    speed: Option<f64>,
    show_shortcuts: bool,
    show_about: bool,
    /// What to ask the window for (open another project, go back to the start page…).
    go: Option<Go>,
}

impl EditorScreen {
    pub fn new(editor: Editor) -> EditorScreen {
        let name = editor.project().name.clone();
        let loaded = Layout::load();
        let fresh_layout = loaded.is_none();
        let layout = loaded.unwrap_or_default();
        EditorScreen {
            editor, timeline: Timeline::default(), preview: Preview::default(), bin: MediaBin::default(),
            inspector: Inspector::default(), voice: Default::default(), color: Default::default(), name, picked: None, export: ExportDialog::default(), left_tab: LeftTab::Project,
            layout, saved_layout: layout, fresh_layout, generation: 0, speed: None, show_shortcuts: false, show_about: false, go: None,
        }
    }

    pub fn close(self) -> AudioPlayer {
        if self.layout != self.saved_layout { self.layout.save(); }
        self.editor.close()
    }

    /// The demo opens with a clip selected and the playhead where the title and a picture overlap.
    pub fn set_up_demo(&mut self) {
        let p = self.editor.project();
        let with_transition = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.transition_in.is_some()).map(|c| c.id);
        self.editor.selection = with_transition;
        self.editor.seek(Time::seconds(3.0));
        // The build's screenshots always show the usual layout, whatever this machine remembers.
        self.layout = Layout::default();
        self.saved_layout = self.layout;
        self.fresh_layout = true;
        self.color.set_up_demo();
        // DESTINOVA_DEMO_SCENE sets up a screen for a screenshot (demo_scene.rs).
        let scene = super::demo_scene::apply(&mut self.editor);
        if scene.effects_tab { self.left_tab = LeftTab::Effects; }
        if let Some(marker) = scene.marker { self.timeline.open_marker(&self.editor, marker); }
    }

    /// Shows the Color tab of the right panel (also for the build's screenshot of it).
    pub fn open_color(&mut self) {
        self.layout.right_open = true;
        self.color.active = true;
    }

    /// Opens the Export window (also for the build's screenshot of it).
    pub fn open_export(&mut self) { self.export.open(&mut self.editor); }

    pub fn ui(&mut self, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms) -> Go {
        let wake = self.editor.tick();
        if let Some(w) = wake { ctx.request_repaint_after(w); }
        if self.editor.is_playing() { ctx.request_repaint(); }
        if let Some(rx) = &self.picked {
            if let Ok(answer) = rx.try_recv() {
                self.picked = None;
                match answer {
                    Picked::Media(files) => self.editor.import(files),
                    Picked::Project(Some(file)) => {
                        let folder = if file.is_dir() { file } else { file.parent().map(PathBuf::from).unwrap_or(file) };
                        self.go = Some(Go::Open(folder));
                    }
                    Picked::Project(None) => {}
                }
            }
        }
        // While the Export window (or another window that takes the keyboard) is open, the project stays as it is.
        let busy = self.export.is_open() || self.speed.is_some();
        self.dropped_files(ctx, busy);
        let used = shortcuts::pressed(&ctx.input(|i| i.events.clone()), ctx.wants_keyboard_input() || busy);
        shortcuts::consume(ctx, &used);
        if self.editor.is_dragging() && ctx.input_mut(|i| i.consume_key(egui::Modifiers::NONE, egui::Key::Escape)) { self.editor.cancel_drag(); }
        for s in used {
            if self.can(s.action) { self.run(s.action, ctx); }
        }
        if self.editor.project().name != self.name && !ctx.wants_keyboard_input() {
            self.name = self.editor.project().name.clone();
        }

        let screen = ctx.content_rect();
        let (w, h) = (screen.width(), screen.height() - theme::MENU_HEIGHT - theme::STATUS_HEIGHT);
        let ranges = Layout::ranges(w, h);
        if std::mem::take(&mut self.fresh_layout) {
            self.layout = Layout { preview_quality: self.layout.preview_quality, playback_stats: self.layout.playback_stats, ..Layout::for_window(w, h) };
        }
        self.layout = self.layout.clamped(w, h);
        let gen = self.generation;
        let pad = theme::PANEL_PAD;

        let state = self.menu_state();
        egui::TopBottomPanel::top("menu-bar").exact_height(theme::MENU_HEIGHT).show_separator_line(true).frame(menu::frame())
            .show(ctx, |ui| {
                // The project's name at the right first, then the menus in the room left of it.
                let chosen = ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    self.rename_field(ui);
                    ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| menu::bar(ui, &state)).inner
                }).inner;
                {
                    match chosen {
                        Some(Chosen::Action(a)) => self.run(a, ctx),
                        Some(Chosen::Quality(q)) => self.layout.preview_quality = q,
                        None => {}
                    }
                }
            });
        egui::TopBottomPanel::bottom("editor-status")
            .exact_height(theme::STATUS_HEIGHT)
            .show_separator_line(true)
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(Margin::symmetric(8, 0)))
            .show(ctx, |ui| self.status(ui));
        let sequence = egui::TopBottomPanel::bottom(egui::Id::new(("editor-sequence", gen)))
            .resizable(true)
            .show_separator_line(true)
            .default_height(self.layout.timeline_height)
            .height_range(ranges.timeline.clone())
            .frame(widgets::panel_frame(Margin::ZERO).inner_margin(Margin { left: pad, right: pad, top: 0, bottom: 0 }))
            .show(ctx, |ui| self.sequence(ui, ctx, frames, waveforms));
        self.layout.timeline_height = sequence.response.rect.height();

        if self.layout.left_open {
            let left = egui::SidePanel::left(egui::Id::new(("editor-left", gen)))
                .resizable(true)
                .show_separator_line(true)
                .default_width(self.layout.left_width)
                .width_range(ranges.left.clone())
                .frame(widgets::panel_frame(Margin::ZERO).inner_margin(Margin { left: pad, right: pad, top: 0, bottom: 4 }))
                .show(ctx, |ui| self.left_panel(ui, ctx));
            self.layout.left_width = left.response.rect.width();
        }
        if self.layout.right_open {
            let right = egui::SidePanel::right(egui::Id::new(("editor-right", gen)))
                .resizable(true)
                .show_separator_line(true)
                .default_width(self.layout.right_width)
                .width_range(ranges.right.clone())
                .frame(widgets::panel_frame(Margin::ZERO).inner_margin(Margin { left: pad, right: pad, top: 0, bottom: 4 }))
                .show(ctx, |ui| {
                    let (tab, close) = widgets::panel_header(ui, &[("", "Effect Controls"), ("", "Color")], self.color.active as usize, |ui| {
                        widgets::icon_button(ui, icons::CLOSE, "Close Effect Controls", true).clicked()
                    });
                    if let Some(t) = tab { self.color.active = t == 1; }
                    if close { self.layout.right_open = false; }
                    if self.color.active {
                        self.color.ui(ui, &mut self.editor, frames, self.preview.shown_frame());
                    } else {
                        self.inspector.ui(ui, &mut self.editor);
                    }
                });
            self.layout.right_width = right.response.rect.width();
        }
        let title = format!("Program: {}", self.editor.project().name);
        egui::CentralPanel::default()
            .frame(widgets::panel_frame(Margin::ZERO).inner_margin(Margin { left: pad, right: pad, top: 0, bottom: 0 }))
            .show(ctx, |ui| {
                let quality = &mut self.layout.preview_quality;
                let stats = &mut self.layout.playback_stats;
                widgets::panel_header(ui, &[("", &title)], 0, |ui| {
                    let on = *stats;
                    if widgets::tool_toggle(ui, icons::GAUGE, "Playback statistics: frames a second and dropped frames", on).clicked() { *stats = !on; }
                    let combo = egui::ComboBox::from_id_salt("preview-quality").selected_text(format!("Quality: {}", quality.title())).width(108.0)
                        .show_ui(ui, |ui| {
                            for q in PreviewQuality::ALL { ui.selectable_value(quality, q, q.title()); }
                        });
                    combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Preview quality"));
                    combo.response.on_hover_text("How sharp the preview is drawn: lower plays more smoothly on slow computers. Exports are always full quality.");
                });
                self.preview.quality = self.layout.preview_quality;
                self.preview.show_stats = self.layout.playback_stats;
                // The monitor reaches the panel's sides.
                let mut rect = ui.available_rect_before_wrap();
                rect.min.x -= pad as f32;
                rect.max.x += pad as f32;
                let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
                self.preview.ui(&mut child, &mut self.editor, frames);
                ui.advance_cursor_after_rect(rect);
            });

        self.export.ui(ctx, &mut self.editor);
        self.speed_window(ctx);
        menu::shortcuts_window(ctx, &mut self.show_shortcuts);
        menu::about_window(ctx, &mut self.show_about);
        if ctx.input(|i| !i.raw.hovered_files.is_empty()) && !busy { self.drop_hint(ctx); }
        for a in std::mem::take(&mut self.timeline.asks) { if self.can(a) { self.run(a, ctx); } }
        if std::mem::take(&mut self.timeline.wants_controls) { self.layout.right_open = true; }
        self.remember_layout(ctx);
        self.go.take().unwrap_or(Go::Stay)
    }

    /// Writes the layout when it changed and no button is held (not on every pixel of a splitter's drag).
    fn remember_layout(&mut self, ctx: &egui::Context) {
        if self.layout == self.saved_layout || ctx.input(|i| i.pointer.any_down()) { return; }
        // Sizes are kept to whole points, so the file isn't written again for a fraction of a pixel.
        let rounded = |v: f32| v.round();
        let close = |a: &Layout, b: &Layout| rounded(a.left_width) == rounded(b.left_width) && rounded(a.right_width) == rounded(b.right_width)
            && rounded(a.timeline_height) == rounded(b.timeline_height) && a.left_open == b.left_open && a.right_open == b.right_open
            && a.preview_quality == b.preview_quality && a.playback_stats == b.playback_stats;
        if close(&self.layout, &self.saved_layout) { return; }
        self.layout.save();
        self.saved_layout = self.layout;
    }

    /// The project's name in the menu bar, right of the menus; click to rename it.
    fn rename_field(&mut self, ui: &mut egui::Ui) {
        ui.scope(|ui| {
            // As wide as the name (while typing too), within reason.
            let font = egui::FontId::proportional(theme::TEXT_SIZE);
            let text_width = ui.painter().layout_no_wrap(self.name.clone(), font.clone(), theme::TEXT).size().x;
            let width = (text_width + 12.0).clamp(80.0, 300.0);
            let name = ui.add(egui::TextEdit::singleline(&mut self.name).frame(false).desired_width(width)
                .font(font).text_color(theme::TEXT_DIM).margin(egui::vec2(2.0, 1.0)).hint_text("Project name"));
            name.widget_info(|| egui::WidgetInfo::text_edit(true, self.name.clone(), "", "Project name"));
            let name = name.on_hover_text("The project's name: click to rename it");
            if name.lost_focus() {
                self.editor.rename_project(&self.name);
                self.name = self.editor.project().name.clone();
            }
            ui.label(RichText::new(icons::FILM).size(theme::ICON_SIZE).color(theme::ACCENT));
        });
    }

    fn left_panel(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let active = match self.left_tab { LeftTab::Project => 0, LeftTab::Effects => 1 };
        let (clicked, close) = widgets::panel_header(ui, &[("", "Project"), ("", "Effects")], active, |ui| {
            widgets::icon_button(ui, icons::CLOSE, "Close this panel (View menu brings it back)", true).clicked()
        });
        match clicked {
            Some(0) => self.left_tab = LeftTab::Project,
            Some(_) => self.left_tab = LeftTab::Effects,
            None => {}
        }
        if close { self.layout.left_open = false; }
        match self.left_tab {
            LeftTab::Project => if self.bin.ui(ui, &mut self.editor) { self.ask_for_media(ctx); },
            LeftTab::Effects => if effects::ui(ui, &mut self.editor) { self.layout.right_open = true; },
        }
    }

    /// The sequence panel: its toolbar (tab, tools, edits, zoom, Export) and the timeline.
    fn sequence(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms) {
        let full = ui.max_rect();
        let strip = egui::Rect::from_min_size(egui::pos2(full.min.x - theme::PANEL_PAD as f32, full.min.y),
            egui::vec2(full.width() + 2.0 * theme::PANEL_PAD as f32, widgets::HEADER_HEIGHT));
        ui.painter().rect_filled(strip, 0, theme::BG);
        let row = ui.horizontal(|ui| {
            ui.set_min_height(widgets::HEADER_HEIGHT);
            ui.add_space(-(theme::PANEL_PAD as f32));
            ui.spacing_mut().item_spacing.x = 0.0;
            widgets::tab(ui, icons::FILM, "Main sequence", true, false);
            ui.spacing_mut().item_spacing.x = 2.0;
            ui.add_space(6.0);
            for tool in Tool::ALL {
                let label = format!("{} ({}): {}", tool.action().title(), shortcuts::text(tool.action()), tool.hint());
                if widgets::tool_toggle(ui, tool.icon(), &label, self.timeline.tool == tool).clicked() { self.timeline.tool = tool; }
            }
            ui.add_space(2.0);
            ui.separator();
            let mut pressed = None;
            let tools: [(Action, &str, Option<egui::Color32>); 6] = [
                (Action::Import, icons::SQUARE_PLUS, None), (Action::AddTitle, icons::TYPE, None), (Action::Split, icons::SCISSORS, None),
                (Action::Delete, icons::TRASH, None), (Action::RippleDelete, icons::RIPPLE, None), (Action::AddMarker, icons::BOOKMARK_PLUS, Some(theme::AMBER)),
            ];
            for (action, icon, colour) in tools {
                let keys = shortcuts::text(action);
                let label = if keys.is_empty() { action.title().to_string() } else { format!("{} ({keys})", action.title()) };
                if widgets::flat_tool(ui, icon, "", &label, self.can(action), false, colour).clicked() { pressed = Some(action); }
            }
            let button = egui::Button::new(RichText::new(icons::LAYERS).size(theme::TEXT_SIZE)).frame_when_inactive(false).min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
            let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
                if widgets::menu_item(ui, "Add video track", "", true) { pressed = Some(Action::AddVideoTrack); }
                if widgets::menu_item(ui, "Add audio track", "", true) { pressed = Some(Action::AddAudioTrack); }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Add a track"));
            r.on_hover_text("Add a track");
            self.voice.ui(ui, &mut self.editor, waveforms);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.add_space(2.0);
                let empty = self.editor.project().is_empty();
                let export = widgets::flat_tool(ui, icons::SHARE, "Export", &format!("Export the video ({})", shortcuts::text(Action::Export)), !empty, true, Some(theme::ACCENT))
                    .on_disabled_hover_text("Put something on the timeline to export it");
                if export.clicked() { pressed = Some(Action::Export); }
                ui.separator();
                for (action, icon) in [(Action::ZoomIn, icons::ZOOM_IN), (Action::ZoomFit, icons::FIT), (Action::ZoomOut, icons::ZOOM_OUT)] {
                    let label = format!("{} ({})", action.title(), shortcuts::text(action));
                    if widgets::icon_button(ui, icon, &label, true).clicked() { pressed = Some(action); }
                }
                ui.label(RichText::new(format!("{:.0}%", self.timeline.zoom_percent())).monospace().size(theme::SMALL_SIZE).color(theme::TEXT_DIM))
                    .on_hover_text("How far the timeline is zoomed in: 100% shows the whole sequence");
            });
            pressed
        });
        ui.painter().hline(strip.x_range(), row.response.rect.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        if let Some(a) = row.inner { if self.can(a) { self.run(a, ctx); } }
        // The timeline reaches the panel's sides.
        let mut rect = ui.available_rect_before_wrap();
        rect.min.x = full.min.x - theme::PANEL_PAD as f32;
        rect.max.x = full.max.x + theme::PANEL_PAD as f32;
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
        self.timeline.ui(&mut child, &mut self.editor, frames, waveforms);
        ui.advance_cursor_after_rect(rect);
    }

    fn status(&mut self, ui: &mut egui::Ui) {
        ui.horizontal_centered(|ui| {
            ui.spacing_mut().item_spacing.x = 10.0;
            if self.editor.importing() > 0 {
                ui.spinner();
                let n = self.editor.importing();
                ui.label(RichText::new(format!("Importing {n} file{}…", if n == 1 { "" } else { "s" })).size(theme::SMALL_SIZE));
            }
            let right = |ui: &mut egui::Ui, this: &Self| {
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let s = &this.editor.project().settings;
                    let dim = |t: String| RichText::new(t).color(theme::TEXT_DIM).size(theme::SMALL_SIZE);
                    ui.label(dim(format!("Zoom {:.0}%", this.timeline.zoom_percent())));
                    ui.separator();
                    ui.label(dim(widgets::rate_text(s.frame_rate)));
                    ui.separator();
                    ui.label(dim(format!("{} × {}", s.width, s.height)));
                    ui.separator();
                    ui.label(dim(this.timeline.tool.action().title().to_string()));
                });
            };
            match self.editor.message() {
                Some(m) => {
                    let text = m.text.clone();
                    ui.add(egui::Label::new(RichText::new(text).color(theme::AMBER).size(theme::SMALL_SIZE)).truncate());
                }
                None => {
                    let hint = if self.editor.project().is_empty() {
                        "Import videos, sounds and pictures (Ctrl+I), or drop them on the window."
                    } else {
                        match self.timeline.tool {
                            Tool::Select => "Space plays. Drag clips to move them, their edges to trim; Alt+drag an end to ripple. Right-click for more.",
                            t => t.hint(),
                        }
                    };
                    ui.add(egui::Label::new(RichText::new(hint).color(theme::TEXT_DIM).size(theme::SMALL_SIZE)).truncate());
                }
            }
            right(ui, self);
        });
    }

    // MARK: Commands

    /// Whether an action can be used now.
    fn can(&self, a: Action) -> bool {
        use Action::*;
        let p = self.editor.project();
        let clip = self.editor.selected_clip();
        let track = clip.and_then(|c| p.locate(c.id)).map(|(t, _)| &p.tracks[t]);
        let unlocked = track.is_some_and(|t| !t.locked);
        match a {
            Undo => self.editor.can_undo(),
            Redo => self.editor.can_redo(),
            Delete | RippleDelete | Duplicate | Speed => unlocked,
            Deselect => clip.is_some(),
            Split | Export | NextEdit | PreviousEdit => !p.is_empty(),
            DetachAudio => unlocked && clip.is_some_and(|c| c.link_id.is_none() && p.plays_own_sound(c))
                && track.is_some_and(|t| t.kind == TrackKind::Video),
            Unlink => unlocked && clip.is_some_and(|c| c.link_id.is_some()),
            AddTransition => unlocked && clip.is_some_and(|c| p.can_have_transition(c.id)),
            NextMarker | PreviousMarker => !p.markers.is_empty(),
            ClearInOut => p.in_point.is_some() || p.out_point.is_some(),
            PlayPause | ShuttleForward => p.duration() > Time::ZERO,
            _ => true,
        }
    }

    fn menu_state(&self) -> MenuState {
        let mut s = MenuState::default();
        for a in Action::ALL { s.enabled.insert(a, self.can(a)); }
        s.checked.insert(Action::ToggleProjectPanel, self.layout.left_open);
        s.checked.insert(Action::ToggleControlsPanel, self.layout.right_open);
        s.checked.insert(Action::TogglePlaybackStats, self.layout.playback_stats);
        for tool in Tool::ALL { s.checked.insert(tool.action(), self.timeline.tool == tool); }
        if let Some(n) = self.editor.undo_name().filter(|n| !n.is_empty()) { s.labels.insert(Action::Undo, format!("Undo {n}")); }
        if let Some(n) = self.editor.redo_name().filter(|n| !n.is_empty()) { s.labels.insert(Action::Redo, format!("Redo {n}")); }
        s.quality = Some(self.layout.preview_quality);
        s
    }

    /// Carries out an action (from a menu, a button, a key or a right-click menu).
    fn run(&mut self, a: Action, ctx: &egui::Context) {
        use Action::*;
        let e = &mut self.editor;
        let playhead = e.playhead();
        match a {
            NewProject => self.go = Some(Go::NewProject),
            OpenProject => self.ask_for_project(ctx),
            Save => {
                let wrote = e.save_now();
                e.show_message(if wrote { "Saved." } else { "Everything is saved: Destinova Studio saves each change as you make it." });
            }
            Import => self.ask_for_media(ctx),
            Export => self.open_export(),
            CloseProject => self.go = Some(Go::BackToProjects),
            Exit => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
            Undo => e.undo(),
            Redo => e.redo(),
            Delete => e.delete_selection(false),
            RippleDelete => e.delete_selection(true),
            Deselect => e.selection = None,
            Split => e.split_at_playhead(),
            Speed => self.speed = e.selected_clip().map(|c| c.speed * 100.0),
            DetachAudio | Unlink => e.detach_or_unlink_selection(),
            Duplicate => e.duplicate_selection(),
            AddTransition => {
                if let Some(c) = e.selected_clip() {
                    let (id, length) = (c.id, Time::seconds(1.0).min(c.duration));
                    let length = e.project().settings.frame_rate.snap(length).max(e.project().frame());
                    e.set_transition(id, Some(Transition::new(TransitionKind::CrossDissolve, length)));
                }
            }
            AddTitle => e.add_title(),
            AddVideoTrack => e.add_track(TrackKind::Video),
            AddAudioTrack => e.add_track(TrackKind::Audio),
            AddMarker => e.add_marker(),
            NextEdit | PreviousEdit => {
                let direction = if a == NextEdit { EditDirection::Next } else { EditDirection::Previous };
                if let Some(t) = e.project().edit_point(direction, playhead) { e.pause(); e.seek(t); }
            }
            NextMarker => e.go_to_marker(true),
            PreviousMarker => e.go_to_marker(false),
            MarkIn => { e.edit("Mark in", |p: &mut Project| { p.set_in_point(Some(playhead)); Ok::<_, editor_core::EditError>(()) }); }
            MarkOut => { e.edit("Mark out", |p: &mut Project| { p.set_out_point(Some(playhead)); Ok::<_, editor_core::EditError>(()) }); }
            ClearInOut => {
                e.edit("Clear in and out", |p: &mut Project| { p.set_in_point(None); p.set_out_point(None); Ok::<_, editor_core::EditError>(()) });
            }
            ZoomIn => self.timeline.zoom_around_playhead(1.5, playhead),
            ZoomOut => self.timeline.zoom_around_playhead(1.0 / 1.5, playhead),
            ZoomFit => self.timeline.zoom_to_fit(e.project().duration()),
            PlayPause => e.toggle_play(),
            // The sound player plays forwards at normal speed only, so J steps back and L plays.
            ShuttleBack => { e.pause(); e.seek(playhead - Time(Time::PER_SECOND)); }
            Stop => e.pause(),
            ShuttleForward => if !e.is_playing() { e.play() },
            FrameBack => e.step_frames(-1),
            FrameForward => e.step_frames(1),
            TenFramesBack => e.step_frames(-10),
            TenFramesForward => e.step_frames(10),
            GoToStart => { e.pause(); e.seek(Time::ZERO); }
            GoToEnd => { let end = e.project().duration(); e.pause(); e.seek(end); }
            ToolSelect => self.timeline.tool = Tool::Select,
            ToolRazor => self.timeline.tool = Tool::Razor,
            ToolRipple => self.timeline.tool = Tool::Ripple,
            ToolRoll => self.timeline.tool = Tool::Roll,
            ToolSlip => self.timeline.tool = Tool::Slip,
            ToolSlide => self.timeline.tool = Tool::Slide,
            ToggleProjectPanel => self.layout.left_open = !self.layout.left_open,
            ToggleControlsPanel => self.layout.right_open = !self.layout.right_open,
            TogglePlaybackStats => self.layout.playback_stats = !self.layout.playback_stats,
            ResetLayout => {
                let screen = ctx.content_rect();
                self.layout = Layout { preview_quality: self.layout.preview_quality, ..Layout::for_window(screen.width(), screen.height()) };
                self.generation += 1;
            }
            FullScreen => {
                let full = ctx.input(|i| i.viewport().fullscreen.unwrap_or(false));
                ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(!full));
            }
            Shortcuts => self.show_shortcuts = true,
            About => self.show_about = true,
        }
    }

    /// Clip → Speed…: the speed as a percentage, a few common ones, OK and Cancel.
    fn speed_window(&mut self, ctx: &egui::Context) {
        let Some(mut value) = self.speed else { return };
        let mut close = false;
        let mut apply = false;
        let modal = egui::Modal::new(egui::Id::new("speed-dialog")).show(ctx, |ui| {
            ui.set_width(300.0);
            ui.label(RichText::new("Clip speed").font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                ui.label("Speed");
                let r = ui.add(egui::DragValue::new(&mut value).range(Project::SPEED_MIN * 100.0..=Project::SPEED_MAX * 100.0).suffix(" %").speed(1.0));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, "Speed in percent"));
                if r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) { apply = true; }
            });
            ui.horizontal(|ui| {
                for (v, name) in [(25.0, "25%"), (50.0, "50%"), (100.0, "100%"), (200.0, "200%"), (400.0, "400%")] {
                    if ui.add(egui::Button::new(name).selected((value - v).abs() < 1e-6)).clicked() { value = v; }
                }
            });
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if widgets::accent_button(ui, "OK", "Change the speed", true).clicked() { apply = true; }
                    if widgets::plain_button(ui, "Cancel", "Keep the speed", true).clicked() { close = true; }
                });
            });
        });
        if apply { self.editor.set_speed(value / 100.0); close = true; }
        self.speed = if close || modal.should_close() { None } else { Some(value) };
    }

    // MARK: Files

    /// Files dropped from Explorer: imported; over the timeline, the playhead moves to where they were let go, so
    /// they are placed there.
    fn dropped_files(&mut self, ctx: &egui::Context, busy: bool) {
        let dropped: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().filter_map(|f| f.path.clone()).collect());
        if dropped.is_empty() || busy { return; }
        if let Some(pos) = ctx.input(|i| i.pointer.latest_pos()) {
            if let Some(t) = self.timeline.drop_time(pos, self.editor.project()) {
                self.editor.pause();
                self.editor.seek(t);
            }
        }
        self.editor.import(dropped);
    }

    fn ask_for_media(&mut self, ctx: &egui::Context) {
        self.ask(ctx, |tx| {
            let files = rfd::FileDialog::new()
                .set_title("Import media")
                .add_filter("Videos, sounds and pictures", MEDIA_EXTENSIONS)
                .add_filter("All files", &["*"])
                .pick_files()
                .unwrap_or_default();
            let _ = tx.send(Picked::Media(files));
        });
    }

    fn ask_for_project(&mut self, ctx: &egui::Context) {
        let root = crate::store::Store::in_documents().root;
        self.ask(ctx, move |tx| {
            let file = rfd::FileDialog::new().set_title("Open project").add_filter("Destinova Studio project", &["json"])
                .set_directory(root).pick_file();
            let _ = tx.send(Picked::Project(file));
        });
    }

    /// Runs a file dialog on a thread of its own; its answer is picked up when the window next draws.
    fn ask(&mut self, ctx: &egui::Context, dialog: impl FnOnce(crossbeam_channel::Sender<Picked>) + Send + 'static) {
        if self.picked.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        std::thread::spawn(move || {
            dialog(tx);
            waker();
        });
        self.picked = Some(rx);
    }

    /// While files are dragged over the window: where they will go.
    fn drop_hint(&self, ctx: &egui::Context) {
        let rect = ctx.content_rect();
        let over_timeline = ctx.input(|i| i.pointer.latest_pos()).and_then(|p| self.timeline.drop_time(p, self.editor.project()));
        let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::new("drop-hint")));
        painter.rect_filled(rect, 0, egui::Color32::from_black_alpha(120));
        painter.rect_stroke(rect.shrink(4.0), 3, egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
        let text = match over_timeline {
            Some(t) => format!("Drop to import and place at {}", self.editor.project().settings.frame_rate.timecode(t)),
            None => "Drop to import into the project".to_string(),
        };
        painter.text(rect.center(), egui::Align2::CENTER_CENTER, text, egui::FontId::proportional(18.0), egui::Color32::WHITE);
    }
}
