//! The start page: a table of recent projects (name, length, format, date modified, size on disk), newest first,
//! with New project and Open… beside it. Double-click (or Enter) opens a project; right-click it to open, rename,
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
use std::time::SystemTime;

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
    has_timing: bool,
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
    /// File → Open archive…
    opener: super::archive_dialog::ArchiveOpener,
    /// The project that was open when the app last stopped without closing properly (crate::autosave).
    recovery: Option<Recovery>,
    /// The thumbnails read so far, by project folder (None: it has none, so the card shows initials).
    thumbs: std::collections::HashMap<PathBuf, Option<egui::TextureHandle>>,
}

/// What the start page offers after a crash.
struct Recovery {
    folder: PathBuf,
    name: String,
    /// The newest backup copy, if there is one.
    backup: Option<crate::autosave::Backup>,
}

/// A project's row, and the card at its left.
const CARD_ROW: f32 = 46.0;
const CARD_SIZE: egui::Vec2 = egui::vec2(56.0, 32.0);

/// Frame rates offered in Project settings.
const RATES: [(FrameRate, &str); 8] = [
    (FrameRate::NTSC24, "23.976 fps"), (FrameRate::FPS24, "24 fps"), (FrameRate::FPS25, "25 fps"), (FrameRate::NTSC30, "29.97 fps"),
    (FrameRate::FPS30, "30 fps"), (FrameRate::FPS50, "50 fps"), (FrameRate::NTSC60, "59.94 fps"), (FrameRate::FPS60, "60 fps"),
];
/// Canvas sizes offered in Project settings.
const SIZES: [(i64, i64, &str); 6] = [
    (1920, 1080, "1080p HD"), (3840, 2160, "4K UHD"), (1280, 720, "720p"), (1080, 1920, "Vertical 1080×1920"),
    (1080, 1080, "Square 1080"), (1080, 1350, "Portrait 4:5"),
];

impl ProjectsScreen {
    pub fn new(store: &Store) -> ProjectsScreen {
        let mut s = ProjectsScreen::empty();
        s.reload(store);
        s.selected = s.projects.first().map(|e| e.summary.folder.clone());
        s
    }

    /// A placeholder while the screens change over.
    pub fn empty() -> ProjectsScreen {
        ProjectsScreen { projects: vec![], selected: None, renaming: None, deleting: None, settings: None, error: None,
            picked: None, show_about: false, prefs: RecentPrefs::default(), recovery: None, thumbs: Default::default(), opener: Default::default() }
    }

    /// After a crash: offers to reopen the project that was open, or to go back to its newest backup copy.
    pub fn offer_recovery(&mut self, folder: PathBuf) {
        let name = crate::store::open(&folder).map(|p| p.name)
            .unwrap_or_else(|_| folder.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
        let backup = crate::autosave::backups(&folder).into_iter().next();
        self.recovery = Some(Recovery { folder, name, backup });
    }

    pub fn show_error(&mut self, e: String) { self.error = Some(e); }

    /// The strip under the menu bar after a crash. Gives what to open.
    fn recovery_bar(&mut self, ctx: &egui::Context) -> Option<Go> {
        let r = self.recovery.as_ref()?;
        let mut go = None;
        let mut close = false;
        let mut failed = None;
        egui::TopBottomPanel::top("projects-recovery").show_separator_line(true)
            .frame(egui::Frame::new().fill(egui::Color32::from_rgb(58, 46, 24)).inner_margin(egui::Margin::symmetric(12, 6)))
            .show(ctx, |ui| {
                ui.horizontal_wrapped(|ui| {
                    ui.label(RichText::new(icons::ALERT).color(theme::AMBER));
                    ui.label(RichText::new(format!("Destinova Studio closed unexpectedly while “{}” was open.", r.name)).color(theme::TEXT));
                    let open = widgets::accent_button(ui, "Reopen", "Open the project as it was last saved", true);
                    if open.on_hover_text("The project is saved moments after every change, so little or nothing is lost").clicked() {
                        go = Some(Go::Open(r.folder.clone()));
                    }
                    if let Some(b) = &r.backup {
                        let label = format!("Go back to the backup from {}", crate::autosave::ago(b.made));
                        let tip = "Opens the newest backup copy instead; the project as it is now is kept as a copy too";
                        if widgets::plain_button(ui, &label, tip, true).on_hover_text(tip).clicked() {
                            match crate::autosave::restore(&r.folder, &b.file) {
                                Ok(()) => go = Some(Go::Open(r.folder.clone())),
                                Err(e) => failed = Some(e),
                            }
                        }
                    }
                    if widgets::icon_button(ui, icons::CLOSE, "Dismiss", true).clicked() { close = true; }
                });
            });
        if let Some(e) = failed { self.error = Some(e); }
        if close || go.is_some() { self.recovery = None; }
        go
    }

    /// Reads the list again: projects taken off it are left out, pinned ones come first (each group newest first).
    fn reload(&mut self, store: &Store) {
        self.prefs = RecentPrefs::load(store);
        self.thumbs.clear();
        let prefs = &self.prefs;
        let mut all: Vec<ProjectSummary> = store.list().into_iter().filter(|s| !prefs.is_removed(&s.folder)).collect();
        all.sort_by_key(|s| !prefs.is_pinned(&s.folder));
        self.projects = all.into_iter().map(Entry::read).collect();
    }

    fn pin(&mut self, store: &Store, folder: &std::path::Path, pinned: bool) {
        self.prefs.set_pinned(folder, pinned);
        self.prefs.save(store);
        self.reload(store);
    }

    pub fn ui(&mut self, ctx: &egui::Context, store: &Store, blocked: bool) -> Go {
        let mut go = Go::Stay;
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
        egui::TopBottomPanel::top("projects-menu").exact_height(theme::MENU_HEIGHT).show_separator_line(true).frame(menu::frame())
            .show(ctx, |ui| { ui.horizontal_centered(|ui| { if let Some(a) = menu::start_bar(ui) { actions.push(a); } }); });
        if let Some(g) = self.recovery_bar(ctx) { go = g; }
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
                Action::CheckUpdates => crate::update::updater().check_now(),
                Action::About => self.show_about = true,
                _ => {}
            }
        }
        egui::TopBottomPanel::bottom("projects-status").exact_height(theme::STATUS_HEIGHT).show_separator_line(true)
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin::symmetric(8, 0)))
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
                });
            });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin::symmetric(24, 18)))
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
        ui.horizontal(|ui| {
            ui.label(RichText::new(icons::FILM).size(22.0).color(theme::ACCENT));
            ui.vertical(|ui| {
                ui.spacing_mut().item_spacing.y = 0.0;
                ui.label(RichText::new("Destinova Studio").font(theme::bold(18.0)).color(egui::Color32::WHITE));
                ui.label(RichText::new("Start").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            });
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if widgets::plain_button(ui, "Open archive…", "Open archive", !self.opener.is_busy())
                    .on_hover_text("Open a .destinova project file (from another computer or an iPad) as a new project").clicked() {
                    self.opener.ask(ctx);
                }
                if widgets::plain_button(ui, "Import project…", "Import project", true)
                    .on_hover_text("Bring in a timeline from Final Cut Pro (FCPXML), Premiere (XML) or an EDL as a new project").clicked() {
                    go = Some(Go::ImportProject);
                }
                if widgets::plain_button(ui, &format!("{}  Open…", icons::FOLDER), "Open a project", true)
                    .on_hover_text(shortcuts::tip("Open a project file", Action::OpenProject)).clicked() {
                    self.ask_for_project(ctx, store);
                }
                if widgets::accent_button(ui, &format!("{}  New project", icons::PLUS), "New project", true)
                    .on_hover_text(shortcuts::tip("A new, empty project", Action::NewProject)).clicked() {
                    go = Some(Go::NewProject);
                }
            });
        });
        ui.add_space(12.0);
        if let Some(e) = &self.error {
            ui.colored_label(theme::DANGER, format!("{}  {e}", icons::ALERT));
            ui.add_space(6.0);
        }
        ui.label(RichText::new("Recent projects").font(theme::bold(theme::TEXT_SIZE + 1.0)).color(theme::TEXT));
        ui.add_space(4.0);
        egui::Frame::new().fill(theme::PANEL).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS).show(ui, |ui| {
            ui.set_min_size(ui.available_size());
            if self.projects.is_empty() {
                ui.add_space(40.0);
                ui.vertical_centered(|ui| {
                    ui.label(RichText::new("No projects yet").font(theme::bold(theme::HEADING_SIZE)));
                    ui.label(RichText::new("Make one with New project, then import your videos, sounds and pictures.").color(theme::TEXT_DIM));
                });
                return;
            }
            if let Some(g) = self.table(ui, store) { go = Some(g); }
        });
        go
    }

    /// The table: a heading row, then a row a project. Keys: Enter opens the selected one, F2 renames it, Delete
    /// deletes it (after asking), Up and Down move the selection.
    fn table(&mut self, ui: &mut egui::Ui, store: &Store) -> Option<Go> {
        let mut go = None;
        let width = ui.available_width();
        // Columns: name takes what's left.
        let cols = [width - 460.0, 90.0, 150.0, 140.0, 80.0];
        let heads = ["Name", "Length", "Format", "Date modified", "Size"];
        let (head, _) = ui.allocate_exact_size(egui::vec2(width, theme::ROW), Sense::hover());
        let p = ui.painter();
        p.rect_filled(head, 0, theme::RAISED);
        p.hline(head.x_range(), head.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        let mut x = head.min.x + 10.0;
        for (i, h) in heads.iter().enumerate() {
            let right = i == 4;
            let at = if right { egui::pos2(x + cols[i] - 16.0, head.center().y) } else { egui::pos2(x, head.center().y) };
            p.text(at, if right { egui::Align2::RIGHT_CENTER } else { egui::Align2::LEFT_CENTER }, *h, egui::FontId::proportional(theme::SMALL_SIZE), theme::TEXT_DIM);
            x += cols[i];
        }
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
            let n = self.projects.len();
            let moved = match index { Some(i) if up && i > 0 => Some(i - 1), Some(i) if down && i + 1 < n => Some(i + 1), None if down || up => Some(0), _ => None };
            if let Some(i) = moved { self.selected = Some(self.projects[i].summary.folder.clone()); }
        }
        let now = SystemTime::now();
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            for (n, e) in self.projects.clone().iter().enumerate() {
                if let Some(g) = self.row(ui, e, n, &cols, now, store) { go = Some(g); }
            }
        });
        go
    }

    fn row(&mut self, ui: &mut egui::Ui, e: &Entry, n: usize, cols: &[f32; 5], now: SystemTime, store: &Store) -> Option<Go> {
        let mut go = None;
        let p = &e.summary;
        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), CARD_ROW), Sense::click());
        let selected = self.selected.as_ref() == Some(&p.folder);
        let painter = ui.painter().clone();
        if selected { painter.rect_filled(rect, 0, theme::ACCENT_DIM); }
        else if r.hovered() { painter.rect_filled(rect, 0, theme::HOVER); }
        else if n % 2 == 1 { painter.rect_filled(rect, 0, egui::Color32::from_rgb(26, 30, 40)); }
        let renaming_this = self.renaming.as_ref().is_some_and(|(f, _)| f == &p.folder);
        let mut x = rect.min.x + 10.0;
        let text = |at: egui::Pos2, s: String, colour, align| { painter.text(at, align, s, egui::FontId::proportional(theme::TEXT_SIZE), colour); };
        let cy = rect.center().y;
        let card = egui::Rect::from_center_size(egui::pos2(x + CARD_SIZE.x / 2.0, cy), CARD_SIZE);
        let ctx = ui.ctx().clone();
        let thumb = self.thumbs.entry(p.folder.clone()).or_insert_with(|| {
            recent::load_thumbnail(&p.folder).map(|image| ctx.load_texture(format!("thumb-{}", p.folder.display()), image, egui::TextureOptions::LINEAR))
        });
        match thumb {
            Some(texture) if p.problem.is_none() => {
                painter.image(texture.id(), card, egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), egui::Color32::WHITE);
            }
            _ => recent::paint_card(&painter, card, &p.folder, &p.name, p.problem.is_some()),
        }
        let pinned = self.prefs.is_pinned(&p.folder);
        let name_x = x + CARD_SIZE.x + 10.0;
        if renaming_this {
            let field = egui::Rect::from_min_size(egui::pos2(name_x, cy - 11.0), egui::vec2(cols[0] - CARD_SIZE.x - 60.0, 22.0));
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
            let mut job = egui::text::LayoutJob::simple_singleline(p.name.clone(), egui::FontId::proportional(theme::TEXT_SIZE), egui::Color32::WHITE);
            job.wrap = egui::text::TextWrapping::truncate_at_width(cols[0] - CARD_SIZE.x - 60.0);
            let galley = painter.layout_job(job);
            painter.galley(egui::pos2(name_x, cy - galley.size().y / 2.0), galley, egui::Color32::WHITE);
        }
        // The pin: shown when pinned, or while the row is hovered.
        let pin = egui::Rect::from_center_size(egui::pos2(x + cols[0] - 22.0, cy), egui::vec2(24.0, 24.0));
        let pin_response = ui.interact(pin, ui.id().with(("pin", &p.folder)), Sense::click());
        if pinned || r.hovered() || pin_response.hovered() {
            let colour = if pinned { theme::AMBER } else if pin_response.hovered() { theme::TEXT } else { theme::TEXT_DIM };
            painter.text(pin.center(), egui::Align2::CENTER_CENTER, recent::PIN_ICON,
                egui::FontId::proportional(theme::ICON_SIZE), colour);
        }
        let pin_label = if pinned { format!("Unpin {}", p.name) } else { format!("Pin {}", p.name) };
        pin_response.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, pinned, &pin_label));
        if pin_response.on_hover_text(if pinned { "Unpin" } else { "Pin to the top" }).clicked() { self.pin(store, &p.folder, !pinned); }
        x += cols[0];
        let dim = theme::TEXT_DIM;
        match &p.problem {
            Some(problem) => {
                let mut job = egui::text::LayoutJob::simple_singleline(problem.clone(), egui::FontId::proportional(theme::SMALL_SIZE), theme::DANGER);
                job.wrap = egui::text::TextWrapping::truncate_at_width(cols[1] + cols[2] - 10.0);
                let g = painter.layout_job(job);
                painter.galley(egui::pos2(x, cy - g.size().y / 2.0), g, theme::DANGER);
                x += cols[1] + cols[2];
            }
            None => {
                let length = match (e.length, e.rate) { (Some(l), Some(r)) => r.timecode(l), _ => "—".into() };
                painter.text(egui::pos2(x, cy), egui::Align2::LEFT_CENTER, length, egui::FontId::monospace(11.0), dim);
                x += cols[1];
                let format = match (e.size, e.rate) { (Some((w, h)), Some(r)) => format!("{w}×{h} · {}", widgets::rate_text(r)), _ => "—".into() };
                text(egui::pos2(x, cy), format, dim, egui::Align2::LEFT_CENTER);
                x += cols[2];
            }
        }
        text(egui::pos2(x, cy), store::describe_time(p.modified, now), dim, egui::Align2::LEFT_CENTER);
        x += cols[3];
        text(egui::pos2(x + cols[4] - 16.0, cy), bytes_text(e.bytes), dim, egui::Align2::RIGHT_CENTER);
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
        let has_timing = project.tracks.iter().any(|t| !t.clips.is_empty()) || !project.markers.is_empty();
        self.settings = Some(SettingsDraft {
            folder: e.summary.folder.clone(), name: project.name.clone(), width: project.settings.width, height: project.settings.height,
            rate: project.settings.frame_rate, original_rate: project.settings.frame_rate, has_timing,
            range: project.settings.dynamic_range, original_range: project.settings.dynamic_range,
        });
    }

    /// Project settings: the canvas size and the frame rate, saved into the project file.
    fn settings_window(&mut self, ctx: &egui::Context, store: &Store) {
        let Some(d) = &mut self.settings else { return };
        let mut close = false;
        let mut save = false;
        let modal = egui::Modal::new(egui::Id::new("project-settings")).show(ctx, |ui| {
            ui.set_width(360.0);
            ui.label(RichText::new("Project settings").font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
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
                // TODO: changing the frame rate of a project with clips needs the core's `change_settings` (the
                // port of Core/Sources/EditorCore/ProjectSettingsChange.swift), which moves every clip and marker
                // onto the new frames. Until it is in Windows/core, only an empty project's rate can change here.
                ui.add_enabled_ui(!d.has_timing, |ui| {
                    let name = RATES.iter().find(|(r, _)| *r == d.rate).map(|r| r.1.to_string()).unwrap_or_else(|| widgets::rate_text(d.rate));
                    egui::ComboBox::from_id_salt("project-rate").selected_text(name).width(200.0).show_ui(ui, |ui| {
                        for (r, name) in RATES { ui.selectable_value(&mut d.rate, r, name); }
                    });
                }).response.on_disabled_hover_text("Changing the frame rate of a project with clips is coming soon on Windows");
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
                if (p.settings.width, p.settings.height) != (d.width, d.height) {
                    p.settings.width = d.width;
                    p.settings.height = d.height;
                    // Picked by hand: the first video put in the project no longer replaces it.
                    p.settings.size_chosen = true;
                }
                if d.rate != d.original_rate && !d.has_timing { p.settings.frame_rate = d.rate; }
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
        let modal = egui::Modal::new(egui::Id::new("confirm-delete")).show(ctx, |ui| {
            ui.set_width(360.0);
            ui.label(RichText::new(format!("Delete “{}”?", p.name)).font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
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
    fn names() {
        assert_eq!(next_name(&[]), "My project");
        assert_eq!(next_name(&["My project".into(), "My project 2".into()]), "My project 3");
        assert_eq!(copy_name("Trip", &[]), "Trip copy");
        assert_eq!(copy_name("Trip", &["Trip copy".into()]), "Trip copy 2");
        assert_eq!(bytes_text(1200), "1 KB");
        assert_eq!(bytes_text(25_000_000), "25 MB");
    }
}
