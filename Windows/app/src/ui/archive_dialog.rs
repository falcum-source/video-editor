//! File → Archive project… and File → Versions…, as the iPad's archive and versions screens: a project packed into
//! one `.destinova` file (with or without its media) to move or keep, archives opened as new projects from the
//! start page, and the project's saved versions (automatic ones every few minutes, named ones, put back in place or
//! as a copy). The work is crate::archive's; archives run on a thread of their own.

use super::{icons, theme, widgets};
use crate::archive::{self, ArchiveDone, Imported, VersionKeeper};
use crate::editor::Editor;
use crate::store;
use crossbeam_channel::Receiver;
use editor_core::archive::project_archive::{self as pa, ArchiveMediaMode};
use editor_core::archive::versions::{ProjectVersion, VersionIndex, VersionKind};
use editor_core::Id;
use egui::{Align, Color32, Layout, RichText};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

/// Work on a thread: its progress (0…1 as f64 bits), a way to stop it, and its answer.
struct Running<T> {
    progress: Arc<AtomicU64>,
    cancel: Arc<AtomicBool>,
    done: Receiver<Result<T, String>>,
}

impl<T: Send + 'static> Running<T> {
    fn spawn(ctx: &egui::Context, work: impl FnOnce(&AtomicBool, &mut dyn FnMut(f64)) -> Result<T, String> + Send + 'static) -> Running<T> {
        let (progress, cancel) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicBool::new(false)));
        let (tx, done) = crossbeam_channel::bounded(1);
        let (p, c, ctx) = (progress.clone(), cancel.clone(), ctx.clone());
        std::thread::spawn(move || {
            let mut report = |f: f64| { p.store(f.to_bits(), Ordering::Relaxed); ctx.request_repaint(); };
            let _ = tx.send(work(&c, &mut report));
            ctx.request_repaint();
        });
        Running { progress, cancel, done }
    }

    fn fraction(&self) -> f32 { f64::from_bits(self.progress.load(Ordering::Relaxed)) as f32 }
}

/// A dialog's title bar; one still working (a name ending in "…") can't be closed.
fn heading(ui: &mut egui::Ui, text: &str) {
    widgets::dialog_title(ui, text, !text.ends_with('…'));
}

fn modal_frame(ctx: &egui::Context) -> egui::Frame {
    widgets::dialog_frame(ctx)
}

// MARK: Archive project…

#[derive(Default)]
pub struct ArchiveDialog {
    open: bool,
    media: Option<ArchiveMediaMode>,
    picking: Option<Receiver<Option<PathBuf>>>,
    running: Option<Running<ArchiveDone>>,
}

impl ArchiveDialog {
    pub fn open(&mut self) { self.open = true; }
    pub fn is_open(&self) -> bool { self.open }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.open { return; }
        let media = self.media.get_or_insert(ArchiveMediaMode::All);
        let project = editor.root_project().clone();
        let mut close = false;
        let mut start: Option<PathBuf> = None;
        if let Some(rx) = &self.picking {
            if let Ok(picked) = rx.try_recv() {
                self.picking = None;
                start = picked;
            }
        }
        if let Some(r) = &self.running {
            if let Ok(result) = r.done.try_recv() {
                self.running = None;
                close = true;
                match result {
                    Ok(done) => {
                        let files = done.manifest.media.iter().filter(|m| m.is_included()).count();
                        let mut text = format!("Archived with {files} media file{} to {}.", if files == 1 { "" } else { "s" }, done.path.display());
                        for n in &done.notes { text.push(' '); text.push_str(n); }
                        editor.show_message(text);
                    }
                    Err(e) => editor.show_message(e),
                }
            }
        }
        let modal = egui::Modal::new(egui::Id::new("archive-dialog")).frame(modal_frame(ctx)).show(ctx, |ui| {
            ui.set_width(420.0);
            heading(ui, "Archive project");
            ui.label(RichText::new(format!("“{}” as one .destinova file, to move it to another computer or iPad, or keep it.", project.name))
                .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.add_space(8.0);
            let busy = self.running.is_some() || self.picking.is_some();
            ui.add_enabled_ui(!busy, |ui| {
                for mode in [ArchiveMediaMode::All, ArchiveMediaMode::None] {
                    let hint = match mode {
                        ArchiveMediaMode::None => "The project only: the other side relinks its own copies of the media",
                        _ => "Every media file the project uses, whole",
                    };
                    ui.radio_value(media, mode, mode.title()).on_hover_text(hint);
                }
            });
            ui.add_space(10.0);
            if let Some(r) = &self.running {
                ui.add(egui::ProgressBar::new(r.fraction()).show_percentage());
                ui.add_space(6.0);
            }
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if let Some(r) = &self.running {
                    if widgets::plain_button(ui, "Cancel", "Stop archiving", true).clicked() { r.cancel.store(true, Ordering::Relaxed); }
                    return;
                }
                if widgets::accent_button(ui, "Archive…", "Choose where to save the archive", !busy).clicked() {
                    let (tx, rx) = crossbeam_channel::bounded(1);
                    let (name, ctx2) = (pa::file_name(&project.name), ctx.clone());
                    std::thread::spawn(move || {
                        let file = rfd::FileDialog::new().set_title("Archive project").set_file_name(&name)
                            .add_filter("Destinova Studio project", &[pa::FILE_EXTENSION])
                            .set_directory(dirs::document_dir().unwrap_or_default()).save_file();
                        let _ = tx.send(file);
                        ctx2.request_repaint();
                    });
                    self.picking = Some(rx);
                }
                if widgets::plain_button(ui, "Close", "Close without archiving", !busy).clicked() { close = true; }
            });
        });
        if let Some(mut dest) = start {
            if dest.extension().is_none() { dest.set_extension(pa::FILE_EXTENSION); }
            editor.save_now();
            let (folder, mode) = (editor.folder.clone(), *media);
            self.running = Some(Running::spawn(ctx, move |cancel, progress| {
                archive::export_archive(&project, &folder, &dest, mode, cancel, progress)
            }));
        }
        if close || (modal.should_close() && self.running.is_none() && self.picking.is_none()) { self.open = false; }
    }
}

// MARK: Opening an archive (the start page)

/// File → Open archive…: picks a `.destinova` file and unpacks it as a new project.
#[derive(Default)]
pub struct ArchiveOpener {
    picking: Option<Receiver<Option<PathBuf>>>,
    running: Option<Running<Imported>>,
}

impl ArchiveOpener {
    pub fn is_busy(&self) -> bool { self.picking.is_some() || self.running.is_some() }

    /// Unpacks a file the app was started with (a double-clicked archive) as if it had been picked.
    pub fn open_file(&mut self, file: PathBuf) {
        if self.is_busy() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let _ = tx.send(Some(file));
        self.picking = Some(rx);
    }

    pub fn ask(&mut self, ctx: &egui::Context) {
        if self.is_busy() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx2 = ctx.clone();
        std::thread::spawn(move || {
            let file = rfd::FileDialog::new().set_title("Open archive").add_filter("Destinova Studio project", &[pa::FILE_EXTENSION])
                .set_directory(dirs::document_dir().unwrap_or_default()).pick_file();
            let _ = tx.send(file);
            ctx2.request_repaint();
        });
        self.picking = Some(rx);
    }

    /// Each frame on the start page: Ok(folder, notes) once a project was unpacked, Err with words when it failed.
    pub fn poll(&mut self, ctx: &egui::Context, projects: PathBuf) -> Option<Result<(PathBuf, Vec<String>), String>> {
        if let Some(rx) = &self.picking {
            if let Ok(picked) = rx.try_recv() {
                self.picking = None;
                if let Some(file) = picked {
                    self.running = Some(Running::spawn(ctx, move |_, progress| {
                        std::fs::create_dir_all(&projects).map_err(|e| store::friendly("Couldn't open the projects folder", &e))?;
                        archive::import_archive(&file, &projects, progress)
                    }));
                }
            }
        }
        let r = self.running.as_ref()?;
        let result = r.done.try_recv().ok()?;
        self.running = None;
        Some(result.map(|i| (i.folder, i.notes)))
    }

    /// A small window while an archive is unpacked.
    pub fn progress_ui(&self, ctx: &egui::Context) {
        let Some(r) = &self.running else { return };
        egui::Modal::new(egui::Id::new("archive-opening")).frame(modal_frame(ctx)).show(ctx, |ui| {
            ui.set_width(320.0);
            heading(ui, "Opening archive…");
            ui.add(egui::ProgressBar::new(r.fraction()).show_percentage());
        });
    }
}

// MARK: Versions…

#[derive(Default)]
pub struct VersionsWindow {
    open: bool,
    keeper: Option<(PathBuf, VersionKeeper)>,
    new_name: String,
    renaming: Option<(Id, String)>,
    confirm_restore: Option<ProjectVersion>,
}

impl VersionsWindow {
    pub fn open(&mut self) { self.open = true; }
    pub fn is_open(&self) -> bool { self.open }

    fn keeper(&mut self, editor: &Editor) -> &mut VersionKeeper {
        if self.keeper.as_ref().is_none_or(|(f, _)| *f != editor.folder) {
            self.keeper = Some((editor.folder.clone(), VersionKeeper::open(&editor.folder)));
        }
        &mut self.keeper.as_mut().expect("just made").1
    }

    /// Every frame while a project is open: an automatic version when the last one is a few minutes old and the
    /// project changed (nothing is written otherwise).
    pub fn tick(&mut self, editor: &Editor) {
        if editor.is_dragging() { return; }
        let project = editor.root_project();
        self.keeper(editor).project_saved(project, archive::now());
    }

    /// Keeps the project as it is right before something that changes much at once ("Before Restore version").
    pub fn snapshot_before(&mut self, editor: &Editor, operation: &str) {
        let project = editor.root_project().clone();
        let _ = self.keeper(editor).take(&project, VersionKind::BeforeOperation, &VersionIndex::before_name(operation), archive::now());
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.open { return; }
        let mut close = false;
        let mut restore: Option<(ProjectVersion, bool)> = None;
        let mut remove: Option<Id> = None;
        let mut save = false;
        let mut rename_done: Option<(Id, String)> = None;
        let versions: Vec<ProjectVersion> = self.keeper(editor).versions().to_vec();
        let now = std::time::SystemTime::now();
        let modal = egui::Modal::new(egui::Id::new("versions-window")).frame(modal_frame(ctx)).show(ctx, |ui| {
            ui.set_width(560.0);
            heading(ui, "Versions");
            ui.label(RichText::new("Saved copies of this project: one every few minutes of editing, one before big changes, and the ones you name.")
                .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                ui.add(egui::TextEdit::singleline(&mut self.new_name).hint_text("Name (optional)").desired_width(260.0))
                    .widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Name of the new version"));
                if widgets::accent_button(ui, "Save version", "Keep the project as it is now as a named version", true).clicked() { save = true; }
            });
            ui.add_space(8.0);
            egui::ScrollArea::vertical().max_height(360.0).show(ui, |ui| {
                if versions.is_empty() {
                    ui.set_min_height(140.0);
                    widgets::empty_state(ui, icons::LAYERS, "No versions yet", "A copy is kept every few minutes of editing; name one with Save version.");
                }
                ui.spacing_mut().item_spacing.y = 4.0;
                for v in &versions {
                    // Each version on a row card.
                    widgets::card().show(ui, |ui| ui.horizontal(|ui| {
                        ui.set_width(ui.available_width());
                        let when = std::time::UNIX_EPOCH + std::time::Duration::from_secs_f64(v.created.max(0.0));
                        let kind = match v.kind { VersionKind::Manual => "★", VersionKind::BeforeOperation => "◆", VersionKind::Automatic => "·" };
                        ui.label(RichText::new(kind).color(theme::ACCENT));
                        match &mut self.renaming {
                            Some((id, text)) if *id == v.id => {
                                let r = ui.add(egui::TextEdit::singleline(text).desired_width(180.0));
                                if r.lost_focus() { rename_done = Some((*id, text.clone())); }
                                r.request_focus();
                            }
                            _ => {
                                let name = ui.label(RichText::new(&v.name).color(Color32::WHITE));
                                if name.double_clicked() { self.renaming = Some((v.id, v.name.clone())); }
                                name.on_hover_text("Double-click to rename (a renamed version is kept)");
                            }
                        }
                        ui.label(RichText::new(format!("{}  ·  {} clips", store::describe_time(when, now), v.clip_count))
                            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                            if widgets::plain_button(ui, "Delete", "Delete this version", true).clicked() { remove = Some(v.id); }
                            if widgets::plain_button(ui, "As copy", "Open this version as a new project beside this one", true).clicked() {
                                restore = Some((v.clone(), true));
                            }
                            if widgets::plain_button(ui, "Restore", "Put this version back in place of the project (it can be undone)", true).clicked() {
                                self.confirm_restore = Some(v.clone());
                            }
                        });
                    }));
                }
            });
            ui.add_space(8.0);
            ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                if widgets::plain_button(ui, "Close", "Close the versions", true).clicked() { close = true; }
            });
        });
        if let Some(v) = self.confirm_restore.clone() {
            egui::Modal::new(egui::Id::new("confirm-restore")).frame(modal_frame(ctx)).show(ctx, |ui| {
                ui.set_width(360.0);
                heading(ui, &format!("Restore “{}”?", v.name));
                ui.label("The project becomes this version. The project as it is now is kept as a version first, and Undo brings it back.");
                ui.add_space(10.0);
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    if widgets::accent_button(ui, "Restore", "Restore this version", true).clicked() {
                        restore = Some((v.clone(), false));
                        self.confirm_restore = None;
                    }
                    if widgets::plain_button(ui, "Cancel", "Keep the project as it is", true).clicked() { self.confirm_restore = None; }
                });
            });
        }
        if save {
            editor.save_now();
            let project = editor.root_project().clone();
            let wanted = std::mem::take(&mut self.new_name);
            let keeper = self.keeper(editor);
            let name = keeper.manual_name(&wanted);
            match keeper.take(&project, VersionKind::Manual, &name, archive::now()) {
                Ok(v) => editor.show_message(format!("Saved version “{}”.", v.name)),
                Err(e) => editor.show_message(e),
            }
        }
        if let Some((id, name)) = rename_done {
            if !self.keeper(editor).rename(id, &name) { editor.show_message("A version needs a name."); }
            self.renaming = None;
        }
        if let Some(id) = remove { self.keeper(editor).remove(id); }
        if let Some((v, as_copy)) = restore { self.restore(editor, &v, as_copy); }
        if close || (modal.should_close() && self.confirm_restore.is_none()) { self.open = false; }
    }

    fn restore(&mut self, editor: &mut Editor, version: &ProjectVersion, as_copy: bool) {
        let mut restored = match self.keeper(editor).project_of(version) {
            Ok(p) => p,
            Err(e) => { editor.show_message(e); return; }
        };
        let missing_note = |n: usize| match n {
            0 => None,
            1 => Some("1 media file of that version is no longer here: relink it to use it.".to_string()),
            n => Some(format!("{n} media files of that version are no longer here: relink them to use them.")),
        };
        if as_copy {
            editor.save_now();
            let Some(root) = editor.folder.parent().map(PathBuf::from) else { return };
            let name = format!("{} ({})", restored.name, version.name);
            match store::Store::at(root).duplicate(&editor.folder, &name) {
                Ok(copy) => {
                    // The copy starts its own history.
                    let _ = std::fs::remove_dir_all(copy.join(VersionIndex::FOLDER_NAME));
                    let id = store::open(&copy).map(|p| p.id).unwrap_or_else(|_| Id::new());
                    restored.id = id;
                    restored.name = name.clone();
                    let missing = archive::unlink_missing_files(&mut restored, &store::media_folder(&copy));
                    match store::save(&copy, &restored) {
                        Ok(()) => editor.show_message(missing_note(missing)
                            .map_or(format!("Made “{name}” in your projects."), |n| format!("Made “{name}” in your projects. {n}"))),
                        Err(e) => editor.show_message(e),
                    }
                }
                Err(e) => editor.show_message(e),
            }
            return;
        }
        restored.id = editor.root_project().id;
        let missing = archive::unlink_missing_files(&mut restored, &editor.media_folder());
        self.snapshot_before(editor, "Restore version");
        // Back to the main timeline: the version may not have the nested sequence that is open.
        editor.close_sequence_to(0);
        if editor.edit("Restore version", |p| { *p = restored; Ok(()) }) {
            editor.show_message(missing_note(missing).unwrap_or_else(|| format!("Restored “{}”.", version.name)));
        }
    }
}
