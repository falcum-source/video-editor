//! Relink media, as Premiere's Link Media and the iPad's RelinkMediaView: the project's media whose file isn't in the
//! project's media folder (moved, deleted, or never there for an imported project), each with Locate…, and "Find all
//! in folder…" that looks for every missing name in a folder and its subfolders. A file found is copied into the
//! project's media folder and the item points at it (`Project::relink`), keeping every clip that uses it; clips that
//! now ask for more than the file has are shortened. Copying runs in the background; the relinking is one undo step.

use super::analysis_jobs::{FileAsk, Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::job::{AnalysisError, Job};
use crate::editor::Editor;
use crate::import_project::FolderIndex;
use editor_core::{Id, MediaItem, Project};
use egui::RichText;
use std::path::{Path, PathBuf};

/// A media item with no file where the project keeps it.
#[derive(Clone, Debug, PartialEq)]
pub struct Missing {
    pub id: Id,
    pub name: String,
    /// The name it had in the media folder (empty for an imported project's item that never had one).
    pub file_name: String,
}

/// The project's media whose file isn't there.
pub fn missing_media(p: &Project, media_folder: &Path) -> Vec<Missing> {
    p.media.iter().filter(|m| m.has_file() && (m.file_name.is_empty() || !media_folder.join(&m.file_name).is_file()))
        .map(|m| Missing { id: m.id, name: m.name.clone(), file_name: m.file_name.clone() }).collect()
}

/// For each missing item, the first file in the folder that has its file name (or its name), ignoring case and,
/// failing that, the extension.
pub fn match_in_folder(missing: &[Missing], index: &FolderIndex) -> Vec<(Id, PathBuf)> {
    missing.iter().filter_map(|m| {
        let found = index.files_named(&m.file_name).first().or_else(|| index.files_named(&m.name).first())?;
        Some((m.id, found.clone()))
    }).collect()
}

/// Points items at the files read in (each copied into the media folder already). Gives notes for the user.
pub fn relink_all(p: &mut Project, found: &[(Id, MediaItem)]) -> Result<Vec<String>, String> {
    let mut notes = vec![];
    for (id, item) in found {
        let name = p.media_item(*id).map(|m| m.name.clone()).unwrap_or_default();
        let changed = p.relink(*id, item, None).map_err(|e| format!("{name}: {e}"))?;
        notes.extend(changed.into_iter().map(|c| format!("{name}: {c}")));
    }
    Ok(notes)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Ask { One(Id), Folder }

/// What a background copy gives back: the items read, and the files it couldn't use.
type Copied = (Vec<(Id, MediaItem)>, Vec<String>);

#[derive(Default)]
pub struct RelinkDialog {
    open: bool,
    files: FileAsk<Ask>,
    job: JobSlot<Copied>,
    notes: Vec<String>,
}

impl RelinkDialog {
    /// Esc closes the window unless a job is running or a file is being chosen.
    pub fn close_unless_busy(&mut self) { if !self.job.is_running() && !self.files.is_open() { self.open = false; } }

    pub fn open(&mut self) { self.open = true; self.notes.clear(); }

    /// Copies chosen files into the media folder and reads them, in the background.
    fn copy(&mut self, editor: &Editor, files: Vec<(Id, PathBuf)>) {
        let media = editor.media_folder();
        let count = files.len().max(1);
        self.job.start("Copying into the project…", Job::spawn("Relink", move |cancel, report| {
            let (mut found, mut notes) = (vec![], vec![]);
            for (n, (id, file)) in files.into_iter().enumerate() {
                cancel.check()?;
                match super::project_import::copy_in(&file, &media) {
                    Ok(item) => found.push((id, item)),
                    Err(e) => notes.push(e),
                }
                report((n + 1) as f64 / count as f64);
            }
            if found.is_empty() && !notes.is_empty() { return Err(AnalysisError::Failed(notes.join("\n"))); }
            Ok((found, notes))
        }));
    }

    /// The window, each frame while open. `has_proxy`: a proxy stands in for a missing item (it is said).
    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor, has_proxy: impl Fn(Id) -> bool) {
        if !editor.is_dragging() {
            if let Some(end) = self.job.poll() {
                match end {
                    Finished::Done((found, mut notes)) => {
                        let n = found.len();
                        if let Some(changed) = editor.apply_change("Relink media", |p| relink_all(p, &found)) {
                            notes.extend(changed);
                            notes.insert(0, format!("{n} file{} linked.", if n == 1 { "" } else { "s" }));
                        }
                        self.notes = notes;
                    }
                    Finished::Cancelled => {}
                    Finished::Failed(why) => self.notes = vec![why],
                }
            }
        }
        if let Some((ask, Some(path))) = self.files.answer() {
            let missing = missing_media(editor.project(), &editor.media_folder());
            match ask {
                Ask::One(id) => self.copy(editor, vec![(id, path)]),
                Ask::Folder => match FolderIndex::new(&path) {
                    Ok(index) => {
                        let found = match_in_folder(&missing, &index);
                        if found.is_empty() {
                            self.notes = vec![format!("None of the missing files are in {}.", path.display())];
                        } else {
                            if index.stopped_early { self.notes = vec!["The folder has too many files to look through all of them.".into()]; }
                            self.copy(editor, found);
                        }
                    }
                    Err(e) => self.notes = vec![e],
                },
            }
        }
        if !self.open { return; }
        let missing = missing_media(editor.project(), &editor.media_folder());
        let busy = self.job.is_running() || self.files.is_open();
        let (mut open, mut close) = (true, false);
        egui::Window::new("Relink media").open(&mut open).collapsible(false).resizable(true).default_width(520.0).show(ctx, |ui| {
            ui.set_min_width(480.0);
            if missing.is_empty() {
                widgets::dialog_intro(ui, "Every file the project uses is there.");
            } else {
                widgets::dialog_intro(ui, &format!("{} file{} the project uses {} missing from its media folder. Find them, and they are copied into the project.",
                    missing.len(), if missing.len() == 1 { "" } else { "s" }, if missing.len() == 1 { "is" } else { "are" }));
                widgets::dialog_heading(ui, "Missing files");
                egui::ScrollArea::vertical().max_height(300.0).show(ui, |ui| {
                    for m in &missing {
                        ui.horizontal(|ui| {
                            ui.set_min_height(theme::ROW);
                            ui.vertical(|ui| {
                                ui.label(RichText::new(&m.name).color(egui::Color32::WHITE));
                                let file = if m.file_name.is_empty() { "No file yet".to_string() } else { m.file_name.clone() };
                                ui.label(RichText::new(file).size(theme::SMALL_SIZE).color(theme::AMBER));
                                if has_proxy(m.id) {
                                    ui.label(RichText::new("Its proxy plays meanwhile; exporting needs the original.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                                }
                            });
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                if widgets::plain_button(ui, "Locate…", &format!("Choose the file for {}", m.name), !busy).clicked() {
                                    let (id, title) = (m.id, format!("Locate {}", m.name));
                                    self.files.ask(ctx, Ask::One(id), move || rfd::FileDialog::new().set_title(title).pick_file());
                                }
                            });
                        });
                        ui.separator();
                    }
                });
            }
            self.job.progress_ui(ui);
            for n in &self.notes { widgets::dialog_hint(ui, &format!("•  {n}")); }
            let find_all = if missing.is_empty() { None } else { Some(("Find all in folder…", !busy)) };
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", find_all);
            if buttons.primary {
                self.files.ask(ctx, Ask::Folder, || rfd::FileDialog::new().set_title("Find missing files: choose the folder they are in").pick_folder());
            }
            if buttons.cancel { close = true; }
        });
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        self.open = open;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaKind, PlaceMode, Time};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn item(name: &str, file: &str, length: f64) -> MediaItem {
        MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Video, file_name: file.into(), duration: s(length),
            width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() }
    }

    #[test]
    fn missing_files_are_found_in_a_folder_and_relinked() {
        let root = std::env::temp_dir().join(format!("destinova-relink-{}", Id::new()));
        let (media, elsewhere) = (root.join("Media"), root.join("Card").join("DCIM"));
        std::fs::create_dir_all(&media).unwrap();
        std::fs::create_dir_all(&elsewhere).unwrap();
        let mut p = Project::new("Relink");
        let here = item("Here", "here.mp4", 10.0);
        let gone = item("Beach", "Beach.MP4", 10.0);
        std::fs::write(media.join("here.mp4"), b"x").unwrap();
        std::fs::write(elsewhere.join("beach.mp4"), b"y").unwrap();
        p.media.push(here.clone());
        p.media.push(gone.clone());
        let mut title = item("Title", "", 0.0);
        title.kind = MediaKind::Title;
        p.media.push(title);
        let v1 = p.tracks[0].id;
        let clip = p.insert(gone.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();

        let missing = missing_media(&p, &media);
        assert_eq!(missing.iter().map(|m| m.id).collect::<Vec<_>>(), [gone.id], "titles have no file; present files aren't missing");
        let index = FolderIndex::new(&root).unwrap();
        let found = match_in_folder(&missing, &index);
        assert_eq!(found, [(gone.id, elsewhere.join("beach.mp4"))], "found by name, ignoring case, in a subfolder");

        // The file read in is shorter: the clip is shortened, its id and place kept.
        let read = MediaItem { name: String::new(), file_name: "beach.mp4".into(), ..item("", "", 4.0) };
        let notes = relink_all(&mut p, &[(gone.id, read)]).unwrap();
        assert!(!notes.is_empty());
        let relinked = p.media_item(gone.id).unwrap();
        assert_eq!((relinked.name.as_str(), relinked.file_name.as_str(), relinked.duration), ("Beach", "beach.mp4", s(4.0)));
        let c = p.clip(clip.id).unwrap();
        assert_eq!((c.start, c.duration), (Time::ZERO, s(4.0)));
        assert!(p.problems().is_empty());
        let _ = std::fs::remove_dir_all(root);
    }
}
