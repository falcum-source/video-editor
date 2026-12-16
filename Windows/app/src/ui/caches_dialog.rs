//! File → Caches…: what the app keeps on disk to go faster (rendered preview files, proxies, waveforms, reversed
//! copies, stabilisation analyses), how much each takes, and a Delete for each kind. Everything here is made again
//! when it is needed, so deleting is always safe; the originals and the project are never touched.

use super::{theme, widgets};
use crate::editor::Editor;
use egui::{Color32, RichText};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind { Render, Proxies, Waveforms, Reversed, Stabilise }

impl Kind {
    pub const ALL: [Kind; 5] = [Kind::Render, Kind::Proxies, Kind::Waveforms, Kind::Reversed, Kind::Stabilise];

    pub fn title(self) -> &'static str {
        match self {
            Kind::Render => "Rendered preview files", Kind::Proxies => "Proxies", Kind::Waveforms => "Waveforms",
            Kind::Reversed => "Reversed copies", Kind::Stabilise => "Stabilisation analyses",
        }
    }

    pub fn why(self) -> &'static str {
        match self {
            Kind::Render => "Heavy parts of the timeline drawn ahead, so they play smoothly. Made again by Render.",
            Kind::Proxies => "Small copies of big video files that play in the preview. Made again in the background.",
            Kind::Waveforms => "The sound pictures drawn on clips. Read again from the files when a clip is shown.",
            Kind::Reversed => "Backwards copies of clips set to play in reverse. Made again when such a clip is played.",
            Kind::Stabilise => "The camera motion measured for Stabilise. Measured again when a clip is stabilised.",
        }
    }

    /// Where the kind lives for the open project.
    pub fn folder(self, project_folder: &std::path::Path) -> Option<PathBuf> {
        Some(match self {
            Kind::Render => crate::prefs::cache_folder(),
            Kind::Proxies => crate::analysis::proxies::ProxyManager::default_cache_folder(),
            Kind::Waveforms => crate::media::waveform::default_folder()?,
            Kind::Reversed => crate::store::media_folder(project_folder).parent()?.join("Cache").join("Reversed"),
            Kind::Stabilise => crate::analysis::stabilize::StabilizationLibrary::folder(project_folder),
        })
    }
}

#[derive(Default)]
pub struct CachesDialog {
    open: bool,
    /// The sizes, read when the window opens and after each delete (not on every redraw).
    sizes: Vec<(Kind, u64)>,
    said: Option<String>,
}

impl CachesDialog {
    pub fn open(&mut self, editor: &Editor) {
        self.open = true;
        self.said = None;
        self.measure(editor);
    }
    pub fn is_open(&self) -> bool { self.open }

    fn measure(&mut self, editor: &Editor) {
        self.sizes = Kind::ALL.iter().map(|&k| (k, k.folder(&editor.folder).map_or(0, |f| crate::store::folder_size(&f)))).collect();
    }

    /// The window while it is open. Gives the kinds whose Delete was pressed, for the editor screen to carry out
    /// (the render files and proxies are held by their own managers).
    pub fn ui(&mut self, ctx: &egui::Context, editor: &Editor) -> Vec<Kind> {
        let mut delete = vec![];
        if !self.open { return delete; }
        let mut close = false;
        let total: u64 = self.sizes.iter().map(|s| s.1).sum();
        let modal = egui::Modal::new(egui::Id::new("caches-dialog")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(520.0);
            ui.label(RichText::new("Caches").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
            ui.label(RichText::new("Files kept to make the app faster. Deleting them frees the space and never touches your footage or projects.")
                .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.add_space(8.0);
            for &(kind, bytes) in &self.sizes {
                ui.horizontal(|ui| {
                    ui.vertical(|ui| {
                        ui.label(RichText::new(kind.title()).color(Color32::WHITE));
                        ui.label(RichText::new(kind.why()).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if widgets::plain_button(ui, "Delete", "Delete these files", bytes > 0).clicked() { delete.push(kind); }
                        ui.label(RichText::new(super::export_dialog::bytes_text(bytes as f64)).font(theme::timecode(theme::TEXT_SIZE)));
                    });
                });
                ui.add_space(4.0);
            }
            ui.separator();
            ui.horizontal(|ui| {
                ui.label(RichText::new(format!("Together: {}", super::export_dialog::bytes_text(total as f64))).color(theme::TEXT));
                if let Some(said) = &self.said { ui.label(RichText::new(said).color(theme::TEXT_DIM).size(theme::SMALL_SIZE)); }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if widgets::accent_button(ui, "Close", "Close", true).clicked() { close = true; }
                    if widgets::plain_button(ui, "Delete all", "Delete every kind of cache", total > 0).clicked() { delete = Kind::ALL.to_vec(); }
                });
            });
        });
        if modal.should_close() { close = true; }
        if close { self.open = false; }
        let _ = editor;
        delete
    }

    /// Deletes what is on disk for a kind that has no manager of its own (a folder's files, kept in place).
    pub fn delete_files(kind: Kind, editor: &Editor) -> usize {
        let Some(folder) = kind.folder(&editor.folder) else { return 0 };
        remove_contents(&folder)
    }

    /// After the deletes: read the sizes again.
    pub fn done(&mut self, editor: &Editor) {
        self.said = Some("Deleted.".to_string());
        self.measure(editor);
    }
}

/// Deletes every file in a folder and the folders in it, leaving the folder itself; gives how many files.
fn remove_contents(folder: &std::path::Path) -> usize {
    let Ok(entries) = std::fs::read_dir(folder) else { return 0 };
    let mut n = 0;
    for e in entries.flatten() {
        let path = e.path();
        if path.is_dir() {
            n += remove_contents(&path);
            let _ = std::fs::remove_dir(&path);
        } else if std::fs::remove_file(&path).is_ok() {
            n += 1;
        }
    }
    n
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deleting_a_cache_empties_the_folder_and_counts_the_files() {
        let root = std::env::temp_dir().join(format!("caches-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("sub")).unwrap();
        std::fs::write(root.join("a.bin"), [0u8; 10]).unwrap();
        std::fs::write(root.join("sub").join("b.bin"), [0u8; 10]).unwrap();
        assert_eq!(crate::store::folder_size(&root), 20);
        assert_eq!(remove_contents(&root), 2);
        assert_eq!(crate::store::folder_size(&root), 0);
        assert!(root.exists(), "the folder itself stays");
        assert_eq!(remove_contents(&root.join("nothing here")), 0);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn every_kind_has_a_name_and_a_reason() {
        for k in Kind::ALL { assert!(!k.title().is_empty() && !k.why().is_empty()); }
    }
}
