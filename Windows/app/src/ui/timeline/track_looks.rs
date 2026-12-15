//! How each track is shown, as Premiere keeps it: its height (dragged at its bottom edge), whether it is collapsed
//! to a thin row, and its colour. These are the screen's, not the edit's, so they aren't in the project (the iPad's
//! file has no place for them and nothing in them is undone): they are kept beside it, in the project folder's
//! "timeline-view.json", and a missing or damaged file just means the usual look.

use editor_core::bins::MediaLabel;
use editor_core::Id;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

/// Kept by track id (as text, so the file reads plainly).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct TrackLooks {
    pub heights: BTreeMap<String, f32>,
    pub collapsed: BTreeSet<String>,
    /// Premiere's sixteen label colours.
    pub colours: BTreeMap<String, MediaLabel>,
}

impl TrackLooks {
    fn key(id: Id) -> String { id.to_string() }

    pub fn height(&self, id: Id) -> Option<f32> {
        if self.is_collapsed(id) { return Some(super::geometry::MIN_ROW); }
        self.heights.get(&Self::key(id)).copied()
    }
    pub fn has_height(&self, id: Id) -> bool { self.heights.contains_key(&Self::key(id)) }
    /// A dragged height also opens a collapsed track.
    pub fn set_height(&mut self, id: Id, h: f32) {
        self.collapsed.remove(&Self::key(id));
        self.heights.insert(Self::key(id), h);
    }
    pub fn reset_height(&mut self, id: Id) { self.heights.remove(&Self::key(id)); }

    pub fn is_collapsed(&self, id: Id) -> bool { self.collapsed.contains(&Self::key(id)) }
    pub fn toggle_collapsed(&mut self, id: Id) {
        let k = Self::key(id);
        if !self.collapsed.remove(&k) { self.collapsed.insert(k); }
    }

    pub fn colour(&self, id: Id) -> Option<MediaLabel> { self.colours.get(&Self::key(id)).copied() }
    pub fn set_colour(&mut self, id: Id, c: Option<MediaLabel>) {
        match c { Some(c) => { self.colours.insert(Self::key(id), c); } None => { self.colours.remove(&Self::key(id)); } }
    }

    /// Forgets tracks the project no longer has.
    pub fn keep_only(&mut self, ids: &[Id]) {
        let live: BTreeSet<String> = ids.iter().map(|&i| Self::key(i)).collect();
        self.heights.retain(|k, _| live.contains(k));
        self.collapsed.retain(|k| live.contains(k));
        self.colours.retain(|k, _| live.contains(k));
    }

    pub fn file(project_folder: &Path) -> PathBuf { project_folder.join("timeline-view.json") }

    pub fn load(project_folder: &Path) -> TrackLooks {
        std::fs::read_to_string(Self::file(project_folder)).ok().and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default()
    }

    /// Writes the file (or takes it away when there's nothing to keep); a failure only means the look isn't kept.
    pub fn save(&self, project_folder: &Path) {
        let file = Self::file(project_folder);
        if *self == TrackLooks::default() { let _ = std::fs::remove_file(file); return; }
        if let Ok(text) = serde_json::to_string_pretty(self) { let _ = std::fs::write(file, text); }
    }
}

/// A label's colour on screen.
pub fn colour_of(label: MediaLabel) -> egui::Color32 {
    let [r, g, b] = label.rgb();
    egui::Color32::from_rgb(r, g, b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn looks_are_kept_beside_the_project_and_read_back() {
        let dir = std::env::temp_dir().join(format!("track-looks-{}", Id::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let (a, b) = (Id::new(), Id::new());
        let mut l = TrackLooks::default();
        l.set_height(a, 90.0);
        l.toggle_collapsed(b);
        l.set_colour(a, Some(MediaLabel::Mango));
        assert_eq!(l.height(b), Some(super::super::geometry::MIN_ROW));
        l.save(&dir);
        assert_eq!(TrackLooks::load(&dir), l);
        // Dragging a collapsed track's edge opens it.
        l.set_height(b, 70.0);
        assert!(!l.is_collapsed(b));
        // A track that is gone is forgotten; nothing left to keep takes the file away.
        l.keep_only(&[]);
        assert_eq!(l, TrackLooks::default());
        l.save(&dir);
        assert!(!TrackLooks::file(&dir).exists());
        // A damaged file is the usual look.
        std::fs::write(TrackLooks::file(&dir), "{oops").unwrap();
        assert_eq!(TrackLooks::load(&dir), TrackLooks::default());
        let _ = std::fs::remove_dir_all(dir);
    }
}
