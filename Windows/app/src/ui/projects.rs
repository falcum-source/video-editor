//! The start page: a welcome with big New project, Open… and Import project… buttons, then the recent projects as a
//! grid of cards (name, length, format, date modified, size on disk), newest first. Double-click a card (or press
//! Enter) to open a project; right-click it to open, rename,
//! duplicate, change its canvas size and frame rate, open its folder in Explorer, pin it to the top, take it off the
//! list (its files stay) or delete it.

use super::recent::{self, RecentPrefs};
use super::shortcuts::{self, Action};
use super::{icons, menu, theme, widgets, Go};
use crate::store::{self, ProjectSummary, Store};
use crossbeam_channel::Receiver;
use editor_core::{FrameRate, Time};
use egui::{Align, Layout, RichText, Sense};
use std::path::PathBuf;
use std::time::{Duration, SystemTime};

/// A project in the table: what the list says, and what reading its file adds.
#[derive(Clone)]
struct Entry {
    summary: ProjectSummary,
    length: Option<Time>,
    rate: Option<FrameRate>,
    size: Option<(i64, i64)>,
    clips: usize,
    bytes: u64,
}

impl Entry {
    fn read(summary: ProjectSummary) -> Entry {
        let project = summary.problem.is_none().then(|| store::open(&summary.folder).ok()).flatten();
        Entry {
            length: project.as_ref().map(|p| p.duration()),
            rate: project.as_ref().map(|p| p.settings.frame_rate),
            size: project.as_ref().map(|p| (p.settings.width, p.settings.height)),
            clips: project.as_ref().map_or(0, |p| p.tracks.iter().map(|t| t.clips.len()).sum()),
            bytes: store::folder_size(&summary.folder),
            summary,
        }
    }
}

/// The Project settings window's values while it is open.
struct SettingsDraft {
    folder: PathBuf,
    name: String,
    width: i64,
    height: i64,
    rate: FrameRate,
    original_rate: FrameRate,
    /// Clips or markers would have to move to the new frame rate's frames.
    range: editor_core::hdr::ProjectDynamicRange,
    original_range: editor_core::hdr::ProjectDynamicRange,
}

pub struct ProjectsScreen {
    projects: Vec<Entry>,
    selected: Option<PathBuf>,
    /// The project being renamed and the name typed so far.
    renaming: Option<(PathBuf, String)>,
    /// The project waiting for "Delete" to be confirmed.
    deleting: Option<ProjectSummary>,
    settings: Option<SettingsDraft>,
    error: Option<String>,
    picked: Option<Receiver<Option<PathBuf>>>,
    show_about: bool,
    /// Pinned and removed projects, remembered between runs (recent.rs).
    prefs: RecentPrefs,
    /// The project that was open when the app last stopped without closing properly (crate::autosave).
    recovery: Option<Recovery>,
    /// The crash report window's text while it is open.
    crash_log: Option<String>,
    /// The thumbnails read so far, by project folder (None: it has none, so the card shows initials).
    thumbs: std::collections::HashMap<PathBuf, Option<egui::TextureHandle>>,
    /// File → Open archive…
    opener: super::archive_dialog::ArchiveOpener,
    /// The list being read on a thread of its own (`new_lazy`): reading every project file and measuring every project
    /// folder takes seconds on a PC with many big projects, and the start page shouldn't wait for it.
    loading: Option<Receiver<(RecentPrefs, Vec<Entry>)>>,
    /// The words typed in the search box over the projects.
    query: String,
}

/// What the start page offers after a crash.
struct Recovery {
    folder: PathBuf,
    name: String,
    /// The newest backup copies (up to five), newest first.
    backups: Vec<crate::autosave::Backup>,
    /// When the project was last changed on disk, for the dialog's words.
    saved: Option<SystemTime>,
}

/// A project's card in the grid: its smallest width (cards stretch to fill a row), the gap between cards, and the
/// height of the words under its picture.
const CARD_MIN_WIDTH: f32 = 230.0;
const CARD_GAP: f32 = 16.0;
const CARD_TEXT: f32 = 66.0;

/// Frame rates offered in Project settings.
pub(super) const RATES: [(FrameRate, &str); 8] = [
    (FrameRate::NTSC24, "23.976 fps"), (FrameRate::FPS24, "24 fps"), (FrameRate::FPS25, "25 fps"), (FrameRate::NTSC30, "29.97 fps"),
    (FrameRate::FPS30, "30 fps"), (FrameRate::FPS50, "50 fps"), (FrameRate::NTSC60, "59.94 fps"), (FrameRate::FPS60, "60 fps"),
];
/// Canvas sizes offered in Project settings.
pub(super) const SIZES: [(i64, i64, &str); 6] = [
    (1920, 1080, "1080p HD"), (3840, 2160, "4K UHD"), (1280, 720, "720p"), (1080, 1920, "Vertical 1080×1920"),
    (1080, 1080, "Square 1080"), (1080, 1350, "Portrait 4:5"),
];

/// The remembered pins and removals, and every project of the store as a table row: pinned ones first, each group
/// newest first. Slow with many projects (it reads each one), so the start page runs it on a thread.
fn load_all(store: &Store) -> (RecentPrefs, Vec<Entry>) {
    let prefs = RecentPrefs::load(store);
    let mut all: Vec<ProjectSummary> = store.list().into_iter().filter(|s| !prefs.is_removed(&s.folder)).collect();
    all.sort_by_key(|s| !prefs.is_pinned(&s.folder));
    let projects = all.into_iter().map(Entry::read).collect();
    (prefs, projects)
}

impl ProjectsScreen {
    pub fn new(store: &Store) -> ProjectsScreen {
        let mut s = ProjectsScreen::empty();
        s.reload(store);
        s.selected = s.projects.first().map(|e| e.summary.folder.clone());
        s
    }

    /// The start page at once, its list filled in from a thread when that has read the projects.
    pub fn new_lazy(store: &Store) -> ProjectsScreen {
        let mut s = ProjectsScreen::empty();
        let (tx, rx) = crossbeam_channel::bounded(1);
        let root = store.root.clone();
        std::thread::spawn(move || { let _ = tx.send(load_all(&Store { root })); });
        s.loading = Some(rx);
        s
    }

    /// Takes the list when the thread has it (draws again soon until then).
    fn take_loaded(&mut self, ctx: &egui::Context) {
        let Some(rx) = &self.loading else { return };
        match rx.try_recv() {
            Ok((prefs, projects)) => {
                self.loading = None;
                self.prefs = prefs;
                self.projects = projects;
                if self.selected.is_none() { self.selected = self.projects.first().map(|e| e.summary.folder.clone()); }
            }
            Err(crossbeam_channel::TryRecvError::Empty) => ctx.request_repaint_after(Duration::from_millis(30)),
            Err(_) => self.loading = None,
        }
    }

    /// A placeholder while the screens change over.
    pub fn empty() -> ProjectsScreen {
        ProjectsScreen { projects: vec![], selected: None, renaming: None, deleting: None, settings: None, error: None,
            picked: None, show_about: false, prefs: RecentPrefs::default(), recovery: None, crash_log: None, thumbs: Default::default(), opener: Default::default(), loading: None, query: String::new() }
    }

    /// After a crash: offers to reopen the project that was open, or to go back to its newest backup copy.
    /// For the build's screenshots ("projects-search", "recovery").
    pub fn set_up_demo(&mut self, scene: &str) {
        match scene {
            "projects-search" => self.query = "tri".into(),
            "recovery" => if let Some(p) = store::Store::in_documents().list().into_iter().next() { self.offer_recovery(p.folder); },
            _ => {}
        }
    }

    pub fn offer_recovery(&mut self, folder: PathBuf) {
        let name = crate::store::open(&folder).map(|p| p.name)
            .unwrap_or_else(|_| folder.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
        let backups: Vec<_> = crate::autosave::backups(&folder).into_iter().take(5).collect();
        let saved = std::fs::metadata(folder.join(store::PROJECT_FILE)).and_then(|m| m.modified()).ok();
        self.recovery = Some(Recovery { folder, name, backups, saved });
    }

    pub fn show_error(&mut self, e: String) { self.error = Some(e); }

    /// The app was started with a `.destinova` file: it is unpacked as a new project and opened.
    pub fn open_archive_file(&mut self, file: PathBuf) { self.opener.open_file(file); }

    /// An archive is being unpacked.
    pub fn is_opening(&self) -> bool { self.opener.is_busy() }

    /// The window offered after a crash: reopen the project as it was saved (it is saved moments after every change),
    /// or go back to one of its backup copies. Gives what to open.
    fn recovery_bar(&mut self, ctx: &egui::Context) -> Option<Go> {
        let r = self.recovery.as_ref()?;
        let mut go = None;
        let (mut close, mut failed, mut crash_log) = (false, None, None);
        let modal = egui::Modal::new(egui::Id::new("recovery")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(420.0);
            ui.horizontal(|ui| {
                ui.label(RichText::new(icons::ALERT).size(20.0).color(theme::AMBER));
                ui.label(RichText::new("Recover your project?").font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
            });
            ui.add_space(4.0);
            ui.label(format!("Destinova Studio closed unexpectedly while “{}” was open.", r.name));
            ui.label(RichText::new(match r.saved {
                Some(t) => format!("The project was last saved {}. It is saved moments after every change, so little or nothing is lost.", crate::autosave::ago(t)),
                None => "It is saved moments after every change, so little or nothing is lost.".to_string(),
            }).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            ui.add_space(8.0);
            if widgets::accent_button(ui, "Reopen the project", "Open the project as it was last saved", true).clicked() { go = Some(Go::Open(r.folder.clone())); }
            if !r.backups.is_empty() {
                ui.add_space(8.0);
                ui.label(RichText::new("Or go back to a backup copy (the project as it is now is kept as a copy too):").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                for b in &r.backups {
                    let label = format!("The backup from {}", crate::autosave::ago(b.made));
                    if widgets::plain_button(ui, &label, "Open this backup copy instead", true).clicked() {
                        match crate::autosave::restore(&r.folder, &b.file) {
                            Ok(()) => go = Some(Go::Open(r.folder.clone())),
                            Err(e) => failed = Some(e),
                        }
                    }
                }
            }
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if widgets::plain_button(ui, "What happened?", "The app's log from that run, to see (or send) what went wrong", true).clicked() {
                    crash_log = Some(crate::applog::previous(400).unwrap_or_else(|| "No log was kept of that run.".into()));
                }
                if widgets::plain_button(ui, "Not now", "Close this and look at the other projects", true).clicked() { close = true; }
            });
        });
        if modal.should_close() { close = true; }
        if crash_log.is_some() { self.crash_log = crash_log; }
        if let Some(e) = failed { self.error = Some(e); }
        if close || go.is_some() { self.recovery = None; }
        go
    }

    /// The crash report: the last lines of the log of the run that ended unexpectedly, to read, copy or find.
    fn crash_window(&mut self, ctx: &egui::Context) {
        let Some(text) = self.crash_log.as_ref() else { return };
        let mut open = true;
        egui::Window::new("What happened").open(&mut open).default_size([720.0, 460.0]).collapsible(false).show(ctx, |ui| {
            ui.label(RichText::new("The end of the app's log from the run that closed unexpectedly. If it happens again, copying this into a message helps find the cause.")
                .color(theme::TEXT_DIM));
            ui.horizontal(|ui| {
                if widgets::plain_button(ui, "Copy", "Copy the log", true).clicked() { ui.ctx().copy_text(text.clone()); }
                if widgets::plain_button(ui, "Open the logs folder", "Show the log files in File Explorer", true).clicked() {
                    if let Some(dir) = crate::applog::folder() { let _ = std::process::Command::new(if cfg!(windows) { "explorer" } else { "xdg-open" }).arg(dir).spawn(); }
                }
            });
            ui.separator();
            egui::ScrollArea::both().auto_shrink([false, false]).stick_to_bottom(true).show(ui, |ui| {
                ui.add(egui::Label::new(RichText::new(text.as_str()).monospace().size(theme::SMALL_SIZE)).wrap_mode(egui::TextWrapMode::Extend));
            });
        });
        if !open { self.crash_log = None; }
    }

    /// Reads the list again: projects taken off it are left out, pinned ones come first (each group newest first).
    fn reload(&mut self, store: &Store) {
        self.thumbs.clear();
        self.loading = None;
        (self.prefs, self.projects) = load_all(store);
    }

    fn pin(&mut self, store: &Store, folder: &std::path::Path, pinned: bool) {
        self.prefs.set_pinned(folder, pinned);
        self.prefs.save(store);
        self.reload(store);
    }

    pub fn ui(&mut self, ctx: &egui::Context, store: &Store, blocked: bool) -> Go {
        let mut go = Go::Stay;
        self.take_loaded(ctx);
        if let Some(rx) = &self.picked {
            if let Ok(answer) = rx.try_recv() {
                self.picked = None;
                if let Some(file) = answer {
                    go = Go::Open(if file.is_dir() { file } else { file.parent().map(PathBuf::from).unwrap_or(file) });
                }
            }
        }
        let modal = self.deleting.is_some() || self.settings.is_some();
        let used = shortcuts::pressed(&shortcuts::current(), &ctx.input(|i| i.events.clone()), ctx.wants_keyboard_input() || modal || blocked);
        let used: Vec<_> = used.into_iter().filter(|s| matches!(s.action, Action::NewProject | Action::OpenProject | Action::FullScreen
            | Action::Shortcuts | Action::Exit)).collect();
        shortcuts::consume(ctx, &used);
        let mut actions: Vec<Action> = used.iter().map(|s| s.action).collect();
        egui::TopBottomPanel::top("projects-menu").exact_height(theme::MENU_HEIGHT).show_separator_line(false).frame(menu::frame())
            .show(ctx, |ui| { ui.horizontal_centered(|ui| { if let Some(a) = menu::start_bar(ui) { actions.push(a); } }); });
        if let Some(g) = self.recovery_bar(ctx) { go = g; }
        self.crash_window(ctx);
        for a in actions {
            match a {
                Action::NewProject => go = Go::NewProject,
                Action::OpenProject => self.ask_for_project(ctx, store),
                Action::Exit => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
                Action::FullScreen => {
                    let full = ctx.input(|i| i.viewport().fullscreen.unwrap_or(false));
                    ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(!full));
                }
                Action::ImportProject => go = Go::ImportProject,
                Action::OpenArchive => self.opener.ask(ctx),
                Action::Shortcuts => go = Go::ShowShortcuts,
                Action::GettingStarted => go = Go::ShowWelcome,
                Action::CheckUpdates => crate::update::open_check_window(),
                Action::About => self.show_about = true,
                _ => {}
            }
        }
        egui::TopBottomPanel::bottom("projects-status").exact_height(theme::STATUS_HEIGHT).show_separator_line(false)
            .frame(egui::Frame::new().fill(*theme::BG).inner_margin(egui::Margin::symmetric(10, 0)))
            .show(ctx, |ui| {
                ui.horizontal_centered(|ui| {
                    let n = self.projects.len();
                    ui.label(RichText::new(format!("{n} project{}  ·  {}", if n == 1 { "" } else { "s" }, store.root.display()))
                        .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                    let removed = self.prefs.removed.iter().filter(|f| f.is_dir()).count();
                    if removed > 0 && ui.link(RichText::new(format!("Show {removed} removed")).size(theme::SMALL_SIZE))
                        .on_hover_text("Put the projects taken off this list back (their files were never touched)").clicked() {
                        self.prefs.restore_all();
                        self.prefs.save(store);
                        self.reload(store);
                    }
                    // Which build this is, in the corner; click it to check for updates.
                    ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                        let build = crate::update::build_label(crate::update::current_build());
                        let label = RichText::new(build).size(theme::SMALL_SIZE).color(theme::TEXT_DIM);
                        if ui.add(egui::Label::new(label).sense(Sense::click())).on_hover_text("Check for updates").clicked() {
                            crate::update::open_check_window();
                        }
                    });
                });
            });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(*theme::BG).inner_margin(egui::Margin::symmetric(32, 20)))
            .show(ctx, |ui| {
                let full = ui.available_rect_before_wrap();
                let width = full.width().min(1100.0);
                let rect = egui::Rect::from_min_size(egui::pos2(full.center().x - width / 2.0, full.min.y), egui::vec2(width, full.height()));
                let mut page = ui.new_child(egui::UiBuilder::new().max_rect(rect));
                if let Some(g) = self.page(&mut page, ctx, store) { go = g; }
            });
        match self.opener.poll(ctx, store.root.clone()) {
            Some(Ok((folder, notes))) => {
                if !notes.is_empty() { self.error = Some(notes.join(" ")); }
                go = Go::Open(folder);
            }
            Some(Err(e)) => self.error = Some(e),
            None => {}
        }
        self.opener.progress_ui(ctx);
        self.confirm_delete(ctx, store);
        self.settings_window(ctx, store);
        menu::about_window(ctx, &mut self.show_about);
        go
    }

    fn page(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, store: &Store) -> Option<Go> {
        let mut go = None;
        // The welcome: the app's mark and name.
        ui.add_space(14.0);
        ui.horizontal(|ui| {
            let (mark, _) = ui.allocate_exact_size(egui::vec2(52.0, 52.0), Sense::hover());
            let p = ui.painter();
            widgets::gradient_rect(p, mark, 12.0, egui::Color32::from_rgb(44, 86, 138), egui::Color32::from_rgb(22, 44, 76));
            p.rect_stroke(mark, crate::ui::theme::corner(12), egui::Stroke::new(1.0_f32, egui::Color32::from_rgb(70, 116, 170)), egui::StrokeKind::Inside);
            p.text(mark.center(), egui::Align2::CENTER_CENTER, icons::FILM, egui::FontId::proportional(24.0), theme::ACCENT);
            ui.add_space(8.0);
            ui.vertical(|ui| {
                ui.spacing_mut().item_spacing.y = 2.0;
                ui.add_space(4.0);
                ui.label(RichText::new("Destinova Studio").font(theme::bold(24.0)).color(egui::Color32::WHITE));
                ui.label(RichText::new("Start something new, or pick up where you left off.").size(theme::TEXT_SIZE).color(theme::TEXT_DIM));
            });
        });
        ui.add_space(22.0);
        // The three ways in, as big buttons.
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 12.0;
            let w = ((ui.available_width() - 36.0) / 4.0).clamp(160.0, 300.0);
            if big_action(ui, w, icons::PLUS, "New project", "An empty project to fill", true)
                .on_hover_text(shortcuts::tip("A new, empty project", Action::NewProject)).clicked() {
                go = Some(Go::NewProject);
            }
            if big_action(ui, w, icons::FOLDER, "Open…", "A project file on this computer", false)
                .on_hover_text(shortcuts::tip("Open a project file", Action::OpenProject)).clicked() {
                self.ask_for_project(ctx, store);
            }
            if big_action(ui, w, icons::SQUARE_PLUS, "Import project…", "Final Cut Pro, Premiere or EDL", false)
                .on_hover_text("Bring in a timeline from Final Cut Pro (FCPXML), Premiere (XML) or an EDL as a new project").clicked() {
                go = Some(Go::ImportProject);
            }
            if big_action(ui, w, icons::FOLDER, "Open archive…", "A .destinova file from elsewhere", false)
                .on_hover_text("Open a .destinova project file (from another computer or an iPad) as a new project").clicked()
                && !self.opener.is_busy() {
                self.opener.ask(ctx);
            }
        });
        ui.add_space(26.0);
        if let Some(e) = &self.error {
            egui::Frame::new().fill(egui::Color32::from_rgb(52, 26, 28)).stroke(egui::Stroke::new(1.0_f32, theme::DANGER.gamma_multiply(0.5)))
                .corner_radius(theme::RADIUS + 1).inner_margin(egui::Margin::symmetric(10, 6)).show(ui, |ui| {
                    ui.colored_label(theme::DANGER, format!("{}  {e}", icons::ALERT));
                });
            ui.add_space(10.0);
        }
        ui.horizontal(|ui| {
            ui.label(RichText::new("Recent projects").font(theme::bold(theme::HEADING_SIZE)).color(theme::TEXT));
            if !self.projects.is_empty() {
                let n = if self.query.trim().is_empty() { self.projects.len().to_string() } else { format!("{} of {}", self.visible().len(), self.projects.len()) };
                let g = ui.painter().layout_no_wrap(n, theme::bold(theme::SMALL_SIZE), *theme::TEXT_DIM);
                let (chip, _) = ui.allocate_exact_size(g.size() + egui::vec2(12.0, 4.0), Sense::hover());
                ui.painter().rect_filled(chip, crate::ui::theme::corner(9), theme::RAISED);
                ui.painter().galley(chip.center() - g.size() / 2.0, g, *theme::TEXT_DIM);
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    let r = ui.add(egui::TextEdit::singleline(&mut self.query).hint_text(RichText::new(format!("{}  Search projects", icons::SEARCH)).color(theme::TEXT_FAINT))
                        .desired_width(240.0).margin(egui::vec2(8.0, 4.0)));
                    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Search the projects"));
                    if !self.query.is_empty() && widgets::icon_button(ui, icons::CLOSE, "Clear the search", true).clicked() { self.query.clear(); }
                });
            }
        });
        ui.add_space(10.0);
        if self.projects.is_empty() && self.loading.is_some() {
            ui.label(RichText::new("Looking for your projects…").color(theme::TEXT_DIM));
            return go;
        }
        if self.projects.is_empty() {
            egui::Frame::new().fill(*theme::PANEL).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::PANEL_RADIUS).show(ui, |ui| {
                ui.set_min_size(egui::vec2(ui.available_width(), 220.0_f32.min(ui.available_height())));
                widgets::empty_state(ui, icons::FILM, "No projects yet", "Make one with New project, then import your videos, sounds and pictures.");
            });
            return go;
        }
        if !self.query.trim().is_empty() && self.visible().is_empty() {
            ui.label(RichText::new(format!("No project matches “{}”.", self.query.trim())).color(theme::TEXT_DIM));
            return go;
        }
        if let Some(g) = self.table(ui, store) { go = Some(g); }
        go
    }

    /// The projects the search leaves: every one whose name has all the words typed (any case, accents folded).
    fn visible(&self) -> Vec<Entry> {
        self.projects.iter().filter(|e| matches_search(&e.summary.name, &self.query)).cloned().collect()
    }

    /// The grid of projects. Keys: Enter opens the selected one, F2 renames it, Delete deletes it (after asking), Up
    /// and Down move the selection.
    fn table(&mut self, ui: &mut egui::Ui, store: &Store) -> Option<Go> {
        let mut go = None;
        if !ui.ctx().wants_keyboard_input() && self.renaming.is_none() && self.deleting.is_none() && self.settings.is_none() {
            let (enter, f2, delete, up, down) = ui.input(|i| (i.key_pressed(egui::Key::Enter), i.key_pressed(egui::Key::F2),
                i.key_pressed(egui::Key::Delete), i.key_pressed(egui::Key::ArrowUp), i.key_pressed(egui::Key::ArrowDown)));
            let index = self.selected.as_ref().and_then(|s| self.projects.iter().position(|e| &e.summary.folder == s));
            if let Some(i) = index {
                let e = &self.projects[i].summary;
                if enter && e.problem.is_none() { go = Some(Go::Open(e.folder.clone())); }
                if f2 && e.problem.is_none() { self.renaming = Some((e.folder.clone(), e.name.clone())); }
                if delete { self.deleting = Some(e.clone()); }
            }
            let visible = self.visible();
            let n = visible.len();
            let index = self.selected.as_ref().and_then(|s| visible.iter().position(|e| &e.summary.folder == s));
            let moved = match index { Some(i) if up && i > 0 => Some(i - 1), Some(i) if down && i + 1 < n => Some(i + 1), None if down || up => Some(0), _ => None };
            if let Some(i) = moved { self.selected = Some(visible[i].summary.folder.clone()); }
        }
        let now = SystemTime::now();
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            let width = ui.available_width() - 2.0;
            let columns = (((width + CARD_GAP) / (CARD_MIN_WIDTH + CARD_GAP)).floor() as usize).max(1);
            let card_w = (width - CARD_GAP * (columns - 1) as f32) / columns as f32;
            let card = egui::vec2(card_w, card_w * 9.0 / 16.0 + CARD_TEXT);
            let entries = self.visible();
            for (row, chunk) in entries.chunks(columns).enumerate() {
                let (line, _) = ui.allocate_exact_size(egui::vec2(width, card.y), Sense::hover());
                for (col, e) in chunk.iter().enumerate() {
                    let rect = egui::Rect::from_min_size(line.min + egui::vec2(col as f32 * (card_w + CARD_GAP), 0.0), card);
                    if let Some(g) = self.row(ui, e, rect, now, store) { go = Some(g); }
                }
                if row + 1 < entries.len().div_ceil(columns) { ui.add_space(CARD_GAP); }
            }
            ui.add_space(8.0);
        });
        go
    }

    /// One project's card at `rect`: a picture with its initials, its name, then its length and format, and when it
    /// changed and its size.
    fn row(&mut self, ui: &mut egui::Ui, e: &Entry, rect: egui::Rect, now: SystemTime, store: &Store) -> Option<Go> {
        let mut go = None;
        let p = &e.summary;
        let r = ui.interact(rect, ui.id().with(("project", &p.folder)), Sense::click());
        let selected = self.selected.as_ref() == Some(&p.folder);
        let painter = ui.painter().clone();
        let radius = theme::PANEL_RADIUS;
        // The card, lifted a little on hover.
        if r.hovered() { painter.add(egui::Shape::from(egui::epaint::RectShape::filled(rect.translate(egui::vec2(0.0, 4.0)), radius, egui::Color32::from_black_alpha(120))
            .with_blur_width(14.0))); }
        painter.rect_filled(rect, radius, if r.hovered() { theme::SURFACE } else { theme::PANEL });
        let picture = egui::Rect::from_min_size(rect.min, egui::vec2(rect.width(), rect.width() * 9.0 / 16.0));
        // The project's first frame when it has one, its initials on its colour otherwise.
        let ctx = ui.ctx().clone();
        let thumb = self.thumbs.entry(p.folder.clone()).or_insert_with(|| {
            recent::load_thumbnail(&p.folder).map(|image| ctx.load_texture(format!("thumb-{}", p.folder.display()), image, egui::TextureOptions::LINEAR))
        });
        match thumb {
            Some(texture) if p.problem.is_none() => recent::paint_thumbnail(&painter, picture, texture),
            _ => recent::paint_card(&painter, picture, &p.folder, &p.name, p.problem.is_some()),
        }
        painter.hline(picture.x_range(), picture.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        let edge = if selected { egui::Stroke::new(2.0_f32, theme::ACCENT) } else if r.hovered() { egui::Stroke::new(1.0_f32, theme::LINE_STRONG) } else { egui::Stroke::new(1.0_f32, theme::LINE) };
        painter.rect_stroke(rect, radius, edge, egui::StrokeKind::Inside);

        let renaming_this = self.renaming.as_ref().is_some_and(|(f, _)| f == &p.folder);
        let text_x = rect.min.x + 12.0;
        let text_w = rect.width() - 24.0;
        let name_y = picture.max.y + 10.0;
        if renaming_this {
            let field = egui::Rect::from_min_size(egui::pos2(text_x - 4.0, name_y - 3.0), egui::vec2(text_w + 8.0, 24.0));
            let mut child = ui.new_child(egui::UiBuilder::new().max_rect(field));
            let (_, name) = self.renaming.as_mut().expect("checked");
            let edit = child.add(egui::TextEdit::singleline(name).desired_width(field.width()).hint_text("Project name"));
            edit.widget_info(|| egui::WidgetInfo::text_edit(true, name.clone(), "", "New name for the project"));
            edit.request_focus();
            let enter = edit.lost_focus() && child.input(|i| i.key_pressed(egui::Key::Enter));
            let escape = child.input(|i| i.key_pressed(egui::Key::Escape));
            if enter {
                let (folder, name) = self.renaming.take().expect("checked");
                if !name.trim().is_empty() {
                    if let Err(e) = store.rename(&folder, name.trim()) { self.error = Some(e); }
                }
                self.reload(store);
            } else if escape || edit.lost_focus() {
                self.renaming = None;
            }
        } else {
            let mut job = egui::text::LayoutJob::simple_singleline(p.name.clone(), theme::bold(theme::TEXT_SIZE + 1.0), egui::Color32::WHITE);
            job.wrap = egui::text::TextWrapping::truncate_at_width(text_w);
            let galley = painter.layout_job(job);
            painter.galley(egui::pos2(text_x, name_y), galley, egui::Color32::WHITE);
        }
        let line = |y: f32, s: String, colour: egui::Color32, font: egui::FontId| {
            let mut job = egui::text::LayoutJob::simple_singleline(s, font, colour);
            job.wrap = egui::text::TextWrapping::truncate_at_width(text_w);
            painter.galley(egui::pos2(text_x, y), painter.layout_job(job), colour);
        };
        let (y1, y2) = (name_y + 22.0, name_y + 38.0);
        match &p.problem {
            Some(problem) => line(y1, format!("{}  {problem}", icons::ALERT), theme::DANGER, egui::FontId::proportional(theme::SMALL_SIZE)),
            None => {
                let length = match (e.length, e.rate) { (Some(l), Some(r)) => crate::ui::widgets::time_text(r, l), _ => "—".into() };
                let format = match (e.size, e.rate) { (Some((w, h)), Some(r)) => format!("{w}×{h} · {}", widgets::rate_text(r)), _ => "—".into() };
                let mut job = egui::text::LayoutJob::default();
                job.append(&length, 0.0, egui::text::TextFormat { font_id: theme::timecode(theme::SMALL_SIZE), color: theme::ACCENT, ..Default::default() });
                job.append(&format!("   {format}"), 0.0, egui::text::TextFormat { font_id: egui::FontId::proportional(theme::SMALL_SIZE), color: *theme::TEXT_DIM, ..Default::default() });
                job.wrap = egui::text::TextWrapping::truncate_at_width(text_w);
                painter.galley(egui::pos2(text_x, y1), painter.layout_job(job), *theme::TEXT_DIM);
            }
        }
        line(y2, format!("{}  ·  {}", store::describe_time(p.modified, now), bytes_text(e.bytes)), *theme::TEXT_FAINT, egui::FontId::proportional(theme::SMALL_SIZE));

        // The pin: a round button on the picture's corner, shown when pinned, or while the card is hovered.
        let pinned = self.prefs.is_pinned(&p.folder);
        let pin = egui::Rect::from_center_size(egui::pos2(picture.max.x - 18.0, picture.min.y + 18.0), egui::vec2(26.0, 26.0));
        let pin_response = ui.interact(pin, ui.id().with(("pin", &p.folder)), Sense::click());
        if pinned || r.hovered() || pin_response.hovered() {
            let colour = if pinned { theme::AMBER } else if pin_response.hovered() { egui::Color32::WHITE } else { *theme::TEXT };
            painter.circle_filled(pin.center(), 13.0, egui::Color32::from_black_alpha(if pin_response.hovered() { 170 } else { 120 }));
            painter.text(pin.center(), egui::Align2::CENTER_CENTER, recent::PIN_ICON, egui::FontId::proportional(theme::ICON_SIZE), colour);
        }
        let pin_label = if pinned { format!("Unpin {}", p.name) } else { format!("Pin {}", p.name) };
        pin_response.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, pinned, &pin_label));
        if pin_response.on_hover_text(if pinned { "Unpin" } else { "Pin to the top" }).clicked() { self.pin(store, &p.folder, !pinned); }

        let tip = format!("{} clip{}  ·  {}", e.clips, if e.clips == 1 { "" } else { "s" }, p.folder.display());
        r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, selected, &p.name));
        let r = r.on_hover_text(tip);
        if r.clicked() || r.secondary_clicked() { self.selected = Some(p.folder.clone()); }
        if r.double_clicked() && p.problem.is_none() { go = Some(Go::Open(p.folder.clone())); }
        let ok = p.problem.is_none();
        r.context_menu(|ui| {
            ui.set_min_width(190.0);
            if widgets::menu_item(ui, "Open", "Enter", ok) { go = Some(Go::Open(p.folder.clone())); }
            ui.separator();
            if widgets::menu_item(ui, "Rename", "F2", ok) { self.renaming = Some((p.folder.clone(), p.name.clone())); }
            if widgets::menu_item(ui, "Duplicate", "", ok) {
                let names: Vec<String> = self.projects.iter().map(|e| e.summary.name.clone()).collect();
                match store.duplicate(&p.folder, &copy_name(&p.name, &names)) {
                    Ok(copy) => { self.reload(store); self.selected = Some(copy); }
                    Err(err) => self.error = Some(err),
                }
            }
            if widgets::menu_item(ui, "Project settings…", "", ok) { self.open_settings(e); }
            if widgets::menu_item(ui, if pinned { "Unpin" } else { "Pin to the top" }, "", true) { self.pin(store, &p.folder, !pinned); }
            if cfg!(windows) && widgets::menu_item(ui, "Open containing folder", "", true) { recent::show_in_explorer(&p.folder); }
            if widgets::menu_item(ui, "Remove from list", "", true) {
                self.prefs.remove(&p.folder);
                self.prefs.save(store);
                self.reload(store);
            }
            ui.separator();
            if widgets::menu_item(ui, "Delete…", "Delete", true) { self.deleting = Some(p.clone()); }
        });
        go
    }

    fn open_settings(&mut self, e: &Entry) {
        let Ok(project) = store::open(&e.summary.folder) else { return };
        self.settings = Some(SettingsDraft {
            folder: e.summary.folder.clone(), name: project.name.clone(), width: project.settings.width, height: project.settings.height,
            rate: project.settings.frame_rate, original_rate: project.settings.frame_rate,
            range: project.settings.dynamic_range, original_range: project.settings.dynamic_range,
        });
    }

    /// Project settings: the canvas size and the frame rate, saved into the project file.
    fn settings_window(&mut self, ctx: &egui::Context, store: &Store) {
        let Some(d) = &mut self.settings else { return };
        let mut close = false;
        let mut save = false;
        let modal = egui::Modal::new(egui::Id::new("project-settings")).frame(super::widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(360.0);
            super::widgets::dialog_title(ui, "Project settings", true);
            ui.label(RichText::new(&d.name).color(theme::TEXT_DIM));
            ui.add_space(8.0);
            egui::Grid::new("project-settings-grid").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
                ui.label("Canvas");
                let preset = SIZES.iter().find(|(w, h, _)| (*w, *h) == (d.width, d.height)).map(|s| s.2).unwrap_or("Custom");
                egui::ComboBox::from_id_salt("canvas-preset").selected_text(preset).width(200.0).show_ui(ui, |ui| {
                    for (w, h, name) in SIZES {
                        if ui.selectable_label((w, h) == (d.width, d.height), format!("{name}  ({w}×{h})")).clicked() { d.width = w; d.height = h; }
                    }
                });
                ui.end_row();
                ui.label("Size");
                ui.horizontal(|ui| {
                    ui.add(egui::DragValue::new(&mut d.width).range(16..=8192).suffix(" px"));
                    ui.label("×");
                    ui.add(egui::DragValue::new(&mut d.height).range(16..=8192).suffix(" px"));
                });
                ui.end_row();
                ui.label("Frame rate");
                ui.add_enabled_ui(true, |ui| {
                    let name = RATES.iter().find(|(r, _)| *r == d.rate).map(|r| r.1.to_string()).unwrap_or_else(|| widgets::rate_text(d.rate));
                    egui::ComboBox::from_id_salt("project-rate").selected_text(name).width(200.0).show_ui(ui, |ui| {
                        for (r, name) in RATES { ui.selectable_value(&mut d.rate, r, name); }
                    });
                }).response.on_hover_text("Clips and markers move to the nearest frame of the new rate");
                ui.end_row();
                ui.label("Dynamic range");
                egui::ComboBox::from_id_salt("project-range").selected_text(d.range.title()).width(200.0).show_ui(ui, |ui| {
                    for r in editor_core::hdr::ProjectDynamicRange::ALL { ui.selectable_value(&mut d.range, r, r.title()); }
                }).response.on_hover_text("HDR keeps HDR clips' highlights in exports; the preview is shown in SDR");
                ui.end_row();
            });
            ui.add_space(4.0);
            ui.label(RichText::new("The canvas is the size the video is made at; clips keep their fit.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            ui.add_space(10.0);
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if widgets::accent_button(ui, "Save", "Save the project settings", true).clicked() { save = true; }
                if widgets::plain_button(ui, "Cancel", "Keep the settings", true).clicked() { close = true; }
            });
        });
        if save {
            let result = store::open(&d.folder).and_then(|mut p| {
                p.change_settings(Some((d.width, d.height)), Some(d.rate)).map_err(|e| e.to_string())?;
                if d.range != d.original_range { p.set_dynamic_range(d.range); }
                store::save(&d.folder, &p)
            });
            if let Err(e) = result { self.error = Some(e); }
            self.reload(store);
            close = true;
        }
        if close || modal.should_close() { self.settings = None; }
    }

    fn ask_for_project(&mut self, ctx: &egui::Context, store: &Store) {
        if self.picked.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let root = store.root.clone();
        std::thread::spawn(move || {
            let file = rfd::FileDialog::new().set_title("Open project").add_filter("Destinova Studio project", &["json"])
                .set_directory(root).pick_file();
            let _ = tx.send(file);
            ctx.request_repaint();
        });
        self.picked = Some(rx);
    }

    fn confirm_delete(&mut self, ctx: &egui::Context, store: &Store) {
        let Some(p) = self.deleting.clone() else { return };
        let modal = egui::Modal::new(egui::Id::new("confirm-delete")).frame(super::widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(360.0);
            super::widgets::dialog_title(ui, &format!("Delete “{}”?", p.name), true);
            ui.add_space(4.0);
            ui.label("The project and the media copied into it are deleted. The original files stay where they are.");
            ui.add_space(10.0);
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                let delete = ui.add(egui::Button::new(RichText::new(format!("{}  Delete", icons::TRASH)).color(egui::Color32::WHITE))
                    .fill(theme::DANGER).corner_radius(theme::RADIUS).min_size(egui::vec2(80.0, theme::CONTROL)));
                delete.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Delete the project"));
                if delete.clicked() {
                    if let Err(e) = store.delete(&p.folder) { self.error = Some(e); }
                    self.deleting = None;
                    self.reload(store);
                }
                if widgets::plain_button(ui, "Cancel", "Keep the project", true).clicked() { self.deleting = None; }
            });
        });
        if modal.should_close() { self.deleting = None; }
    }
}

/// A big button on the start page: an icon in a rounded square, a title and a line under it. `primary` fills it
/// with the accent.
fn big_action(ui: &mut egui::Ui, width: f32, icon: &str, title: &str, detail: &str, primary: bool) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, 74.0), Sense::click());
    let p = ui.painter();
    let (hover, down) = (r.hovered(), r.is_pointer_button_down_on());
    let radius = f32::from(theme::PANEL_RADIUS) + 2.0;
    if primary {
        let top = if down { egui::Color32::from_rgb(150, 198, 246) } else if hover { egui::Color32::from_rgb(184, 222, 255) } else { theme::ACCENT_FILL };
        widgets::gradient_rect(p, rect, radius, top, top.lerp_to_gamma(egui::Color32::from_rgb(110, 168, 232), 0.55));
    } else {
        let top = if down { theme::PRESSED } else if hover { theme::HOVER } else { theme::RAISED };
        widgets::gradient_rect(p, rect, radius, *top, top.lerp_to_gamma(*theme::PANEL, 0.5));
        p.rect_stroke(rect, radius as u8, egui::Stroke::new(1.0_f32, if hover { theme::LINE_STRONG } else { theme::LINE }), egui::StrokeKind::Inside);
    }
    let (ink, sub) = if primary { (*theme::BG, egui::Color32::from_rgb(28, 52, 84)) } else { (egui::Color32::WHITE, *theme::TEXT_DIM) };
    let tile = egui::Rect::from_min_size(egui::pos2(rect.min.x + 14.0, rect.center().y - 20.0), egui::vec2(40.0, 40.0));
    p.rect_filled(tile, crate::ui::theme::corner(9), if primary { egui::Color32::from_white_alpha(70) } else { *theme::ACCENT_DIM });
    p.text(tile.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(19.0), if primary { *theme::BG } else { theme::ACCENT });
    let x = tile.max.x + 14.0;
    p.text(egui::pos2(x, rect.center().y - 9.0), egui::Align2::LEFT_CENTER, title, theme::bold(theme::HEADING_SIZE), ink);
    let mut job = egui::text::LayoutJob::simple_singleline(detail.to_string(), egui::FontId::proportional(theme::SMALL_SIZE + 0.5), sub);
    job.wrap = egui::text::TextWrapping::truncate_at_width(rect.max.x - x - 10.0);
    p.galley(egui::pos2(x, rect.center().y + 3.0), p.layout_job(job), sub);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, title));
    r
}

/// Whether a name has every word of the search (any case, accents folded); an empty search leaves everything.
pub fn matches_search(name: &str, query: &str) -> bool {
    let name = editor_core::bins::fold_text(name);
    query.split_whitespace().all(|w| name.contains(&editor_core::bins::fold_text(w)))
}

/// "My project", then "My project 2", "My project 3"… whichever isn't taken.
pub fn next_name(taken: &[String]) -> String {
    let is_taken = |n: &str| taken.iter().any(|p| p == n);
    if !is_taken("My project") { return "My project".into(); }
    (2..).map(|i| format!("My project {i}")).find(|n| !is_taken(n)).expect("some number is free")
}

/// "Trip copy", then "Trip copy 2"…
fn copy_name(name: &str, taken: &[String]) -> String {
    let first = format!("{name} copy");
    if !taken.contains(&first) { return first; }
    (2..).map(|i| format!("{name} copy {i}")).find(|n| !taken.contains(n)).expect("some number is free")
}

/// "850 KB", "12 MB", "1.4 GB".
fn bytes_text(bytes: u64) -> String {
    let b = bytes as f64;
    if b < 1_000_000.0 { format!("{:.0} KB", (b / 1000.0).max(1.0)) }
    else if b < 1e9 { format!("{:.0} MB", b / 1e6) }
    else { format!("{:.1} GB", b / 1e9) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_search_finds_names_by_every_word_ignoring_case_and_accents() {
        assert!(matches_search("Summer Trip", ""));
        assert!(matches_search("Summer Trip", "trip summer"));
        assert!(matches_search("Éclair vidéo", "eclair VIDEO"));
        assert!(!matches_search("Summer Trip", "winter"));
        assert!(!matches_search("Summer Trip", "summer winter"));
    }

    #[test]
    fn names() {
        assert_eq!(next_name(&[]), "My project");
        assert_eq!(next_name(&["My project".into(), "My project 2".into()]), "My project 3");
        assert_eq!(copy_name("Trip", &[]), "Trip copy");
        assert_eq!(copy_name("Trip", &["Trip copy".into()]), "Trip copy 2");
        assert_eq!(bytes_text(1200), "1 KB");
        assert_eq!(bytes_text(25_000_000), "25 MB");
    }
}
