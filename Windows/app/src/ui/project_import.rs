//! File → Import project…: brings in another editor's timeline (Final Cut Pro's FCPXML or FCPXMLD, Premiere's or
//! Final Cut Pro 7's XML, an EDL) as a new project, as the iPad does: saved in the projects folder and opened, with
//! what couldn't come across listed. Its footage isn't in the file: "Find missing files…" looks for it in a folder
//! the person picks, copies it into the project and points the clips at it.

use super::{theme, widgets};
use crate::editor::Editor;
use crate::import_project::{self, FolderIndex};
use crate::store::{self, Store};
use crossbeam_channel::{Receiver, Sender};
use editor_core::import::ImportedProject;
use editor_core::{FrameRate, Id, MediaItem, Project, Time};
use egui::RichText;
use std::path::{Path, PathBuf};

/// The frame rates offered for an EDL, which doesn't say its own.
const EDL_RATES: [FrameRate; 8] = [FrameRate::NTSC24, FrameRate::FPS24, FrameRate::FPS25, FrameRate::NTSC30,
    FrameRate::FPS30, FrameRate::FPS50, FrameRate::NTSC60, FrameRate::FPS60];

#[derive(Default)]
pub struct ProjectImport {
    stage: Stage,
    rx: Option<Receiver<Msg>>,
    /// The project imported last (its folder and what was read), for finding its files.
    last: Option<(PathBuf, ImportedProject)>,
}

#[derive(Default)]
enum Stage {
    #[default]
    Idle,
    /// An EDL: which frame rate it was cut at (None: guess).
    AskRate { path: PathBuf, rate: Option<FrameRate> },
    Working(String),
    /// What the import or the search for files had to say.
    Report { title: String, notes: Vec<String> },
}

enum Msg {
    Picked(Option<PathBuf>),
    Imported(Result<(PathBuf, Box<ImportedProject>), String>),
    Folder(Option<PathBuf>),
    /// The files found for media items: the item to point at, and the file's start timecode when its clips' places
    /// are timecodes; with notes for the person.
    Found(Result<Found, String>),
}

/// Each file found (the media item, what to point it at, its start timecode for an EDL), notes, and how many were
/// looked for.
type Found = (Vec<(Id, MediaItem, Option<Time>)>, Vec<String>, usize);

/// Whether a dropped or picked path is another editor's timeline rather than media.
pub fn is_timeline(path: &Path) -> bool {
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    if path.is_dir() { return ext == "fcpxmld"; }
    matches!(ext.as_str(), "fcpxml" | "edl") || (ext == "xml" && looks_like_timeline_xml(path))
}

/// An `.xml` dropped on the window is only a timeline if it says so near its start.
fn looks_like_timeline_xml(path: &Path) -> bool {
    use std::io::Read;
    let mut head = vec![0u8; 4096];
    let n = std::fs::File::open(path).and_then(|mut f| f.read(&mut head)).unwrap_or(0);
    let text = String::from_utf8_lossy(&head[..n]);
    text.contains("<fcpxml") || text.contains("<xmeml")
}

impl ProjectImport {
    /// A window of its own is open (the keys are for it, not the editor).
    pub fn is_busy(&self) -> bool { !matches!(self.stage, Stage::Idle) || self.rx.is_some() }

    /// Asks for the file.
    pub fn start(&mut self, ctx: &egui::Context) {
        if self.is_busy() { return; }
        self.spawn(ctx, |tx| {
            let file = rfd::FileDialog::new()
                .set_title("Import project (for an .fcpxmld package, open the Info.fcpxml in it)")
                .add_filter("Final Cut Pro, Premiere and EDL timelines", import_project::file_extensions())
                .add_filter("All files", &["*"])
                .pick_file();
            let _ = tx.send(Msg::Picked(file));
        });
    }

    /// Imports this file (an EDL asks for its frame rate first).
    pub fn open_file(&mut self, ctx: &egui::Context, path: PathBuf) {
        if self.is_busy() { return; }
        let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
        if ext == "edl" {
            self.stage = Stage::AskRate { path, rate: None };
        } else {
            self.import(ctx, path, None);
        }
    }

    fn import(&mut self, ctx: &egui::Context, path: PathBuf, rate: Option<FrameRate>) {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        self.stage = Stage::Working(format!("Importing {name}…"));
        self.spawn(ctx, move |tx| {
            let result = import_project::import_project_at_rate(&path, rate).and_then(|imported| {
                let folder = Store::in_documents().root.join(imported.project.id.to_string());
                std::fs::create_dir_all(store::media_folder(&folder)).map_err(|e| store::friendly("Couldn't make the project's folder", &e))?;
                store::save(&folder, &imported.project)?;
                Ok((folder, Box::new(imported)))
            });
            let _ = tx.send(Msg::Imported(result));
        });
    }

    /// Draws its windows. Gives the folder of a project just imported, for the window to open.
    pub fn ui(&mut self, ctx: &egui::Context, editor: Option<&mut Editor>) -> Option<PathBuf> {
        let mut open = None;
        let mut editor = editor;
        if let Some(msg) = self.rx.as_ref().and_then(|rx| rx.try_recv().ok()) {
            self.rx = None;
            match msg {
                Msg::Picked(Some(path)) => self.open_file(ctx, path),
                Msg::Picked(None) | Msg::Folder(None) => if matches!(self.stage, Stage::Working(_)) { self.stage = Stage::Idle },
                Msg::Imported(Ok((folder, imported))) => {
                    let mut notes = imported.warnings.clone();
                    let missing = imported.project.unlinked_media().len();
                    if missing > 0 {
                        notes.insert(0, format!("{missing} file{} to find: choose “Find missing files…” and the folder the footage is in.",
                            if missing == 1 { "" } else { "s" }));
                    }
                    self.stage = Stage::Report { title: format!("Imported “{}”", imported.project.name), notes };
                    self.last = Some((folder.clone(), *imported));
                    open = Some(folder);
                }
                Msg::Imported(Err(e)) => self.stage = Stage::Report { title: "The project couldn't be imported".into(), notes: vec![e] },
                Msg::Folder(Some(dir)) => self.find_in(ctx, dir, editor.as_deref()),
                Msg::Found(result) => {
                    let (title, notes) = match result {
                        Ok((found, mut notes, wanted)) => {
                            let n = found.len();
                            if let Some(e) = editor.as_deref_mut() {
                                let mut changes = vec![];
                                e.edit("Find missing files", |p: &mut Project| {
                                    for (id, item, timecode) in &found {
                                        if let Ok(c) = p.relink(*id, item, *timecode) { changes.extend(c); }
                                    }
                                    Ok::<_, editor_core::EditError>(())
                                });
                                notes.extend(changes);
                            }
                            let left = wanted - n;
                            if left > 0 { notes.push(format!("{left} still missing: try another folder.")); }
                            (format!("Found {n} of {wanted} file{}", if wanted == 1 { "" } else { "s" }), notes)
                        }
                        Err(e) => ("The files couldn't be found".to_string(), vec![e]),
                    };
                    self.stage = Stage::Report { title, notes };
                }
            }
        }
        self.windows(ctx, editor.as_deref());
        open
    }

    fn windows(&mut self, ctx: &egui::Context, editor: Option<&Editor>) {
        match &mut self.stage {
            Stage::Idle => {}
            Stage::AskRate { path, rate } => {
                let mut go = None;
                let mut cancel = false;
                let modal = egui::Modal::new(egui::Id::new("edl-rate")).show(ctx, |ui| {
                    ui.set_width(340.0);
                    ui.label(RichText::new("Import EDL").font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
                    ui.label(RichText::new(path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()).color(theme::TEXT_DIM));
                    ui.add_space(6.0);
                    ui.label("An EDL doesn't say its frame rate. Which was it cut at?");
                    ui.horizontal(|ui| {
                        ui.label("Frame rate");
                        let shown = rate.map(widgets::rate_text).unwrap_or_else(|| "Guess from the file".into());
                        egui::ComboBox::from_id_salt("edl-rate-combo").selected_text(shown).width(170.0).show_ui(ui, |ui| {
                            ui.selectable_value(rate, None, "Guess from the file");
                            for r in EDL_RATES { ui.selectable_value(rate, Some(r), widgets::rate_text(r)); }
                        });
                    });
                    ui.add_space(8.0);
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if widgets::accent_button(ui, "Import", "Bring the EDL in as a new project", true).clicked() { go = Some((path.clone(), *rate)); }
                        if widgets::plain_button(ui, "Cancel", "Don't import it", true).clicked() { cancel = true; }
                    });
                });
                if let Some((path, rate)) = go { self.import(ctx, path, rate); }
                else if cancel || modal.should_close() { self.stage = Stage::Idle; }
            }
            Stage::Working(text) => {
                let text = text.clone();
                egui::Modal::new(egui::Id::new("project-import-working")).show(ctx, |ui| {
                    ui.horizontal(|ui| { ui.spinner(); ui.label(text); });
                });
                ctx.request_repaint_after(std::time::Duration::from_millis(100));
            }
            Stage::Report { title, notes } => {
                let (title, notes) = (title.clone(), notes.clone());
                let missing = self.missing(editor);
                let mut find = false;
                let mut close = false;
                let modal = egui::Modal::new(egui::Id::new("project-import-report")).show(ctx, |ui| {
                    ui.set_width(460.0);
                    ui.label(RichText::new(title).font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
                    ui.add_space(4.0);
                    if notes.is_empty() { ui.label(RichText::new("Everything came across.").color(theme::TEXT_DIM)); }
                    egui::ScrollArea::vertical().max_height(260.0).show(ui, |ui| {
                        for n in &notes { ui.label(RichText::new(format!("•  {n}")).size(theme::SMALL_SIZE)); }
                    });
                    ui.add_space(8.0);
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if widgets::accent_button(ui, "OK", "Close this", true).clicked() { close = true; }
                        if missing > 0 && widgets::plain_button(ui, "Find missing files…", "Choose the folder the footage is in", true).clicked() {
                            find = true;
                        }
                    });
                });
                if find { self.ask_for_folder(ctx); }
                else if close || modal.should_close() { self.stage = Stage::Idle; }
            }
        }
    }

    /// Media of the imported project, open now, that has no file yet.
    fn missing(&self, editor: Option<&Editor>) -> usize {
        match (&self.last, editor) {
            (Some((folder, _)), Some(e)) if e.media_folder() == store::media_folder(folder) => e.project().unlinked_media().len(),
            _ => 0,
        }
    }

    fn ask_for_folder(&mut self, ctx: &egui::Context) {
        self.stage = Stage::Working("Choose the folder the footage is in…".into());
        self.spawn(ctx, |tx| {
            let dir = rfd::FileDialog::new().set_title("Find missing files: choose the folder the footage is in").pick_folder();
            let _ = tx.send(Msg::Folder(dir));
        });
    }

    /// Looks for the missing files in `dir` and its folders, and copies those found into the project.
    fn find_in(&mut self, ctx: &egui::Context, dir: PathBuf, editor: Option<&Editor>) {
        let (Some((_, imported)), Some(e)) = (&self.last, editor) else { self.stage = Stage::Idle; return };
        let (project, imported, media) = (e.project().clone(), imported.clone(), e.media_folder());
        self.stage = Stage::Working(format!("Looking in {}…", dir.display()));
        self.spawn(ctx, move |tx| {
            let result = FolderIndex::new(&dir).map(|index| {
                let wanted = project.unlinked_media().len();
                let (matches, mut notes) = import_project::match_files(&project, &imported, &index);
                let mut found = vec![];
                for (id, file) in matches {
                    match copy_in(&file, &media) {
                        Ok(item) => {
                            let timecode = import_project::uses_timecode(&project, id).then(|| hour_before(&project, id));
                            found.push((id, item, timecode));
                        }
                        Err(e) => notes.push(e),
                    }
                }
                (found, notes, wanted)
            });
            let _ = tx.send(Msg::Found(result));
        });
    }

    fn spawn(&mut self, ctx: &egui::Context, work: impl FnOnce(Sender<Msg>) + Send + 'static) {
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            work(tx);
            ctx.request_repaint();
        });
        self.rx = Some(rx);
    }
}

/// The file's start timecode for an EDL's clips. TODO(media): read the file's own timecode track; until then the
/// whole hour before its clips' earliest source time is taken, which is where cameras and editors usually start.
fn hour_before(project: &Project, id: Id) -> Time {
    let hour = Time::PER_SECOND * 3600;
    let earliest = project.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.media_id == id).map(|c| c.source_start.0).min().unwrap_or(0);
    Time(earliest / hour * hour)
}

/// Copies a found file into the project's media folder and reads what it is (as importing media does).
fn copy_in(file: &Path, media: &Path) -> Result<MediaItem, String> {
    let shown = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "the file".into());
    let probe = crate::media::probe(file).map_err(|e| format!("Couldn't open {shown}: {e}"))?;
    std::fs::create_dir_all(media).map_err(|e| store::friendly(&format!("Couldn't add {shown}"), &e))?;
    let file_name = store::unique_name(media, &shown);
    let target = media.join(&file_name);
    std::fs::copy(file, &target).map_err(|e| {
        let _ = std::fs::remove_file(&target);
        store::friendly(&format!("Couldn't copy {shown}"), &e)
    })?;
    Ok(MediaItem {
        id: Id::new(), name: String::new(), kind: probe.kind, file_name, duration: probe.duration, width: probe.width,
        height: probe.height, frame_rate: probe.frame_rate, has_audio: probe.has_audio, extra: Default::default() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timelines_are_told_from_media() {
        let dir = std::env::temp_dir().join(format!("destinova-timeline-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("Cut.fcpxmld")).unwrap();
        std::fs::write(dir.join("a.xml"), "<?xml version=\"1.0\"?>\n<xmeml version=\"5\">").unwrap();
        std::fs::write(dir.join("b.xml"), "<?xml version=\"1.0\"?>\n<settings/>").unwrap();
        assert!(is_timeline(&dir.join("Cut.fcpxmld")));
        assert!(is_timeline(&dir.join("a.xml")));
        assert!(!is_timeline(&dir.join("b.xml")));
        assert!(is_timeline(Path::new("x.edl")) && is_timeline(Path::new("x.FCPXML")));
        assert!(!is_timeline(Path::new("clip.mov")) && !is_timeline(&dir));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_edl_file_starts_on_the_hour_before_its_clips() {
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "A".into(), kind: editor_core::MediaKind::Video, file_name: String::new(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let mut clip = editor_core::Clip::new(item.id, Time::ZERO, Time::seconds(1.0));
        clip.source_start = Time::seconds(3600.0 + 12.0);
        p.tracks[0].clips.push(clip);
        assert_eq!(hour_before(&p, item.id), Time::seconds(3600.0));
    }
}
