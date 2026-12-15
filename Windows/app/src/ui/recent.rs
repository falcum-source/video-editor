//! What the start page remembers about the recent projects: which ones are pinned (kept at the top) and which were
//! taken off the list. Taking a project off the list never touches its files; "Show removed" brings them back.
//! Also the project's card: a coloured tile with its name, since reading its first frame would mean opening its
//! media on the start page.

use crate::store::Store;
use egui::{Color32, Rect};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Default, Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct RecentPrefs {
    #[serde(default)]
    pub pinned: Vec<PathBuf>,
    #[serde(default)]
    pub removed: Vec<PathBuf>,
}

/// The pin, from the bundled icon font.
pub const PIN_ICON: &str = "\u{e259}";

const FILE: &str = "recent-projects.json";

impl RecentPrefs {
    /// Kept beside the projects (a file, so the list of project folders never shows it).
    fn path(store: &Store) -> PathBuf { store.root.join(FILE) }

    pub fn load(store: &Store) -> RecentPrefs {
        std::fs::read_to_string(RecentPrefs::path(store)).ok().and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default()
    }

    pub fn save(&self, store: &Store) {
        let Ok(text) = serde_json::to_string_pretty(self) else { return };
        let _ = std::fs::create_dir_all(&store.root);
        let _ = std::fs::write(RecentPrefs::path(store), text);
    }

    pub fn is_pinned(&self, folder: &Path) -> bool { self.pinned.iter().any(|p| p == folder) }
    pub fn is_removed(&self, folder: &Path) -> bool { self.removed.iter().any(|p| p == folder) }

    pub fn set_pinned(&mut self, folder: &Path, pinned: bool) {
        self.pinned.retain(|p| p != folder);
        if pinned { self.pinned.push(folder.to_path_buf()); }
    }

    pub fn remove(&mut self, folder: &Path) {
        self.pinned.retain(|p| p != folder);
        if !self.is_removed(folder) { self.removed.push(folder.to_path_buf()); }
    }

    pub fn restore_all(&mut self) { self.removed.clear(); }
}

/// The card's colour: the same project always gets the same one.
pub fn card_colour(folder: &Path) -> Color32 {
    let text = folder.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let hash = text.bytes().fold(2166136261_u32, |h, b| (h ^ b as u32).wrapping_mul(16777619));
    let hue = (hash % 360) as f32 / 360.0;
    egui::ecolor::Hsva::new(hue, 0.62, 0.26, 1.0).into()
}

/// Up to two letters for the card: the first of each of the first two words.
pub fn initials(name: &str) -> String {
    let letters: String = name.split_whitespace().filter_map(|w| w.chars().find(|c| c.is_alphanumeric())).take(2).collect();
    if letters.is_empty() { "?".into() } else { letters.to_uppercase() }
}

/// Draws the project's picture in `rect`: its colour, shaded from a lighter top corner, faint film-strip holes along
/// the top and bottom, and its initials large in the middle. Rounded at the top, to sit at the top of a card.
pub fn paint_card(painter: &egui::Painter, rect: Rect, folder: &Path, name: &str, broken: bool) {
    let fill = if broken { Color32::from_rgb(70, 40, 44) } else { card_colour(folder) };
    let r = crate::ui::theme::PANEL_RADIUS as f32;
    let corners = egui::epaint::CornerRadiusF32 { nw: r, ne: r, sw: 0.0, se: 0.0 };
    // Lighter at the top, deep at the bottom.
    crate::ui::widgets::gradient_rect_corners(painter, rect, corners, fill.lerp_to_gamma(Color32::WHITE, 0.06), fill.lerp_to_gamma(Color32::BLACK, 0.55));
    let clip = painter.with_clip_rect(rect.intersect(painter.clip_rect()));
    // Film-strip holes.
    let hole = egui::vec2(8.0, 5.0);
    let mut x = rect.min.x + 8.0;
    while x + hole.x < rect.max.x - 4.0 {
        for y in [rect.min.y + 6.0, rect.max.y - 6.0 - hole.y] {
            clip.rect_filled(Rect::from_min_size(egui::pos2(x, y), hole), 1.5, Color32::from_black_alpha(70));
        }
        x += 16.0;
    }
    let size = (rect.height() * 0.32).clamp(12.0, 40.0);
    clip.text(rect.center() + egui::vec2(1.0, 2.0), egui::Align2::CENTER_CENTER, initials(name), crate::ui::theme::bold(size), Color32::from_black_alpha(90));
    clip.text(rect.center(), egui::Align2::CENTER_CENTER, initials(name), crate::ui::theme::bold(size), Color32::from_white_alpha(235));
}

/// Opens Explorer on the project's folder with its project file selected.
#[cfg(windows)]
pub fn show_in_explorer(folder: &Path) {
    let file = folder.join(crate::store::PROJECT_FILE);
    let target = if file.exists() { file } else { folder.to_path_buf() };
    // `/select,` and the path are one argument for Explorer, which is why the command line is built by hand.
    use std::os::windows::process::CommandExt;
    let _ = std::process::Command::new("explorer").raw_arg(format!("/select,\"{}\"", target.display())).spawn();
}

#[cfg(not(windows))]
pub fn show_in_explorer(_: &Path) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pinned_and_removed_are_remembered() {
        let dir = std::env::temp_dir().join(format!("recent-prefs-{}", std::process::id()));
        let store = Store { root: dir.clone() };
        let mut prefs = RecentPrefs::load(&store);
        assert_eq!(prefs, RecentPrefs::default());
        let (a, b) = (dir.join("a"), dir.join("b"));
        prefs.set_pinned(&a, true);
        prefs.set_pinned(&b, true);
        prefs.set_pinned(&b, false);
        prefs.remove(&a);
        prefs.save(&store);
        let back = RecentPrefs::load(&store);
        assert!(!back.is_pinned(&a) && !back.is_pinned(&b), "removing a project also unpins it");
        assert!(back.is_removed(&a) && !back.is_removed(&b));
        let mut back = back;
        back.restore_all();
        assert!(!back.is_removed(&a));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cards_are_steady_and_named() {
        assert_eq!(card_colour(Path::new("/x/Trip")), card_colour(Path::new("/y/Trip")));
        assert_eq!(initials("my summer trip"), "MS");
        assert_eq!(initials("  "), "?");
        assert_eq!(initials("Trip"), "T");
    }
}
