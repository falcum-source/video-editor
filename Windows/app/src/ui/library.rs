//! The Library panel: a folder of music and sound effects on disk (chosen in Preferences, default
//! `Documents\Destinova Studio\Library`), listed with a search, each file's length and a small waveform. Click a
//! file to hear it (click again to stop); drag it onto the timeline, or double-click it, and it is imported into the
//! project and placed (as one "Add media" undo step). The folder is read again with Refresh.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::waveform::Waveforms;
use crate::media::{AudioPlayer, SoundClip};
use editor_core::{Time, TimeRange};
use egui::{Color32, RichText, Sense};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver};

/// What is carried while a library file is dragged to the timeline.
#[derive(Clone, Debug)]
pub struct LibraryDrag(pub PathBuf);

/// The sound files the Library lists.
const EXTENSIONS: &[&str] = &["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "wma", "aif", "aiff"];

#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub path: PathBuf,
    pub name: String,
    /// The folder inside the library it is in ("" at the top), for showing.
    pub folder: String,
    pub length: Option<Time>,
}

pub struct LibraryPanel {
    folder: Option<PathBuf>,
    entries: Vec<Entry>,
    scanning: Option<Receiver<(PathBuf, Vec<Entry>)>>,
    query: String,
    player: AudioPlayer,
    /// The file being heard, and how long it plays.
    playing: Option<(PathBuf, Time)>,
}

impl Default for LibraryPanel {
    fn default() -> Self {
        LibraryPanel { folder: None, entries: vec![], scanning: None, query: String::new(), player: AudioPlayer::new(), playing: None }
    }
}

/// Every sound file under `root`, by folder then name.
pub fn scan(root: &Path) -> Vec<Entry> {
    fn walk(dir: &Path, out: &mut Vec<PathBuf>, depth: usize) {
        let Ok(read) = std::fs::read_dir(dir) else { return };
        for e in read.flatten() {
            let path = e.path();
            if path.is_dir() { if depth < 6 { walk(&path, out, depth + 1); } }
            else if path.extension().and_then(|x| x.to_str()).is_some_and(|x| EXTENSIONS.contains(&x.to_lowercase().as_str())) { out.push(path); }
        }
    }
    let mut files = vec![];
    walk(root, &mut files, 0);
    files.sort_by_key(|p| p.to_string_lossy().to_lowercase());
    files.into_iter().map(|path| {
        let rel = path.strip_prefix(root).unwrap_or(&path);
        let folder = rel.parent().map(|p| p.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect::<Vec<_>>().join(" / ")).unwrap_or_default();
        let name = path.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let length = crate::media::probe(&path).ok().map(|p| p.duration).filter(|d| *d > Time::ZERO);
        Entry { path, name, folder, length }
    }).collect()
}

/// The entries whose name or folder holds every word of `query`.
pub fn matching<'a>(entries: &'a [Entry], query: &str) -> Vec<&'a Entry> {
    let words: Vec<String> = query.split_whitespace().map(editor_core::bins::fold_text).collect();
    entries.iter().filter(|e| {
        let hay = editor_core::bins::fold_text(&format!("{} {}", e.name, e.folder));
        words.iter().all(|w| hay.contains(w.as_str()))
    }).collect()
}

impl LibraryPanel {
    fn start_scan(&mut self, folder: PathBuf) {
        let (tx, rx) = channel();
        let f = folder.clone();
        std::thread::spawn(move || { let _ = tx.send((f.clone(), scan(&f))); });
        self.scanning = Some(rx);
        self.folder = Some(folder);
    }

    fn stop(&mut self) { self.player.stop(); self.playing = None; }

    fn play(&mut self, e: &Entry) {
        let length = e.length.unwrap_or(Time::seconds(30.0));
        self.player.play(vec![SoundClip::plain(e.path.clone(), Time::ZERO, length, Time::ZERO, 1.0, 1.0)], Time::ZERO);
        self.playing = Some((e.path.clone(), length));
    }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, waveforms: &Waveforms) {
        let wanted = crate::prefs::library_folder();
        if self.folder.as_ref() != Some(&wanted) { self.stop(); self.start_scan(wanted.clone()); }
        if let Some(rx) = &self.scanning {
            if let Ok((folder, entries)) = rx.try_recv() {
                if Some(&folder) == self.folder.as_ref() { self.entries = entries; }
                self.scanning = None;
            } else {
                ui.ctx().request_repaint_after(std::time::Duration::from_millis(200));
            }
        }
        // Playing stops when the file ends.
        if let Some((_, length)) = &self.playing {
            let over = self.player.position().is_none_or(|t| t >= *length);
            if over { self.stop(); } else { ui.ctx().request_repaint_after(std::time::Duration::from_millis(100)); }
        }
        ui.horizontal(|ui| {
            let search = ui.add(egui::TextEdit::singleline(&mut self.query).hint_text(format!("{}  Search the library", icons::SEARCH))
                .desired_width((ui.available_width() - 2.0 * theme::CONTROL - 24.0).max(60.0)).margin(egui::vec2(4.0, 2.0)));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.query.clone(), "", "Search the library"));
            if widgets::icon_button(ui, icons::RESET, "Read the folder again", true).clicked() { self.start_scan(wanted.clone()); }
            if widgets::icon_button(ui, icons::FOLDER, "Open the library folder in Explorer", true).clicked() {
                let _ = std::fs::create_dir_all(&wanted);
                #[cfg(windows)]
                { let _ = std::process::Command::new("explorer").arg(&wanted).spawn(); }
            }
        });
        ui.label(RichText::new(wanted.display().to_string()).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)).on_hover_text("Change it in Preferences → Media");
        ui.add_space(2.0);
        let shown: Vec<Entry> = matching(&self.entries, &self.query).into_iter().cloned().collect();
        if shown.is_empty() {
            ui.add_space(16.0);
            ui.vertical_centered(|ui| {
                let words = if self.scanning.is_some() { "Reading the folder…" }
                    else if self.entries.is_empty() { "Put music and sound effects in the folder above, then press Refresh." } else { "Nothing matches." };
                ui.label(RichText::new(words).color(theme::TEXT_DIM));
            });
            return;
        }
        let mut play: Option<Entry> = None;
        let mut place: Option<PathBuf> = None;
        egui::ScrollArea::vertical().id_salt("library-list").auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            for (n, e) in shown.iter().enumerate() {
                let on = self.playing.as_ref().is_some_and(|(p, _)| p == &e.path);
                let response = ui.dnd_drag_source(egui::Id::new(("library", &e.path)), LibraryDrag(e.path.clone()), |ui| {
                    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 14.0), Sense::hover());
                    let p = ui.painter();
                    if on { p.rect_filled(rect, 0, theme::ACCENT_DIM); } else if ui.rect_contains_pointer(rect) { p.rect_filled(rect, 0, theme::HOVER); }
                    else if n % 2 == 1 { p.rect_filled(rect, 0, theme::STRIPE); }
                    p.text(egui::pos2(rect.min.x + 10.0, rect.center().y), egui::Align2::LEFT_CENTER, if on { icons::PAUSE } else { icons::PLAY },
                        egui::FontId::proportional(theme::ICON_SIZE), if on { Color32::WHITE } else { theme::ACCENT });
                    // The waveform tile.
                    let tile = egui::Rect::from_min_size(egui::pos2(rect.min.x + 28.0, rect.center().y - 12.0), egui::vec2(72.0, 24.0));
                    p.rect_filled(tile, crate::ui::theme::corner(3), Color32::from_rgb(20, 40, 38));
                    if let Some(length) = e.length {
                        if let Some((low, high)) = waveforms.peaks(&e.path, TimeRange::new(Time::ZERO, length), 36) {
                            for (i, (lo, hi)) in low.iter().zip(high.iter()).enumerate() {
                                let x = tile.min.x + 1.0 + i as f32 * 2.0;
                                let mid = tile.center().y;
                                let (top, bottom) = (mid - hi.abs().max(0.04) * 11.0, mid + lo.abs().max(0.04) * 11.0);
                                p.line_segment([egui::pos2(x, top), egui::pos2(x, bottom)], egui::Stroke::new(1.5_f32, Color32::from_rgb(96, 222, 186)));
                            }
                        }
                    }
                    let (text_x, right) = (tile.max.x + 8.0, rect.max.x - 6.0);
                    let len = e.length.map_or("—".to_string(), |l| crate::ui::widgets::time_text(editor.project().settings.frame_rate, l));
                    let l = p.text(egui::pos2(right, rect.center().y - 7.0), egui::Align2::RIGHT_CENTER, len, egui::FontId::monospace(10.5), *theme::TEXT_DIM);
                    let mut job = egui::text::LayoutJob::simple_singleline(e.name.clone(), egui::FontId::proportional(theme::TEXT_SIZE), *theme::TEXT);
                    job.wrap = egui::text::TextWrapping::truncate_at_width((l.min.x - text_x - 6.0).max(20.0));
                    let g = p.layout_job(job);
                    p.galley(egui::pos2(text_x, rect.center().y - 15.0), g, *theme::TEXT);
                    if !e.folder.is_empty() {
                        p.text(egui::pos2(text_x, rect.center().y + 8.0), egui::Align2::LEFT_CENTER, &e.folder, egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
                    }
                }).response;
                let r = ui.interact(response.rect, egui::Id::new(("library-click", &e.path)), Sense::click());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{}, click to hear it, double-click to add it to the timeline", e.name)));
                if r.double_clicked() { place = Some(e.path.clone()); }
                else if r.clicked() { play = Some(e.clone()); }
                r.on_hover_text("Click to hear it; drag it onto the timeline, or double-click, to use it");
            }
        });
        if let Some(e) = play {
            if self.playing.as_ref().is_some_and(|(p, _)| p == &e.path) { self.stop(); } else { self.stop(); self.play(&e); }
        }
        if let Some(path) = place { self.stop(); editor.import_at(vec![path], None); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_library_lists_sound_files_by_folder_and_search_finds_them() {
        let root = std::env::temp_dir().join(format!("destinova-library-{}", editor_core::Id::new()));
        std::fs::create_dir_all(root.join("Music").join("Calm")).unwrap();
        std::fs::create_dir_all(root.join("Effects")).unwrap();
        for f in ["Music/Calm/Sunrise.mp3", "Music/Theme.WAV", "Effects/Whoosh big.wav", "Effects/readme.txt", "cover.png"] {
            std::fs::write(root.join(f), b"x").unwrap();
        }
        let entries = scan(&root);
        let names: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names.len(), 3, "{names:?}");
        assert!(names.contains(&"Sunrise") && names.contains(&"Theme") && names.contains(&"Whoosh big"));
        assert_eq!(entries.iter().find(|e| e.name == "Sunrise").unwrap().folder, "Music / Calm");
        assert_eq!(matching(&entries, "whoosh").len(), 1);
        assert_eq!(matching(&entries, "music").len(), 2, "the folder counts");
        assert_eq!(matching(&entries, "").len(), 3);
        assert!(matching(&entries, "zzz").is_empty());
        let _ = std::fs::remove_dir_all(root);
    }
}
