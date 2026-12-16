//! What the track headers add to Premiere's: a track folded down to a thin row and back, the record button that
//! picks the sound track a voice-over goes on, and label colours for tracks (Premiere's names), shown on the header's
//! stripe and badge. The colour is kept in the project file with the track as `"color": "#rrggbb"` (the same field
//! the track menu's colours use); the iPad keeps it as an unknown field.

use editor_core::{EditError, Id, Project, Track, TrackKind};
use egui::Color32;
use serde_json::json;
use std::collections::HashMap;

/// Premiere's label colours.
pub const LABELS: [(&str, Color32); 8] = [
    ("Violet", Color32::from_rgb(166, 125, 226)), ("Iris", Color32::from_rgb(98, 126, 220)),
    ("Caribbean", Color32::from_rgb(30, 186, 160)), ("Lavender", Color32::from_rgb(222, 148, 236)),
    ("Cerulean", Color32::from_rgb(29, 157, 220)), ("Forest", Color32::from_rgb(80, 160, 70)),
    ("Rose", Color32::from_rgb(232, 96, 140)), ("Mango", Color32::from_rgb(240, 160, 50)),
];

const KEY: &str = "color";

fn hex(c: Color32) -> String { format!("#{:02x}{:02x}{:02x}", c.r(), c.g(), c.b()) }

/// The colour kept with a track ("#rrggbb"), if any.
fn stored(track: &Track) -> Option<Color32> {
    let h = track.extra.get(KEY)?.as_str()?.strip_prefix('#')?;
    let v = u32::from_str_radix(h, 16).ok().filter(|_| h.len() == 6)?;
    Some(Color32::from_rgb((v >> 16) as u8, (v >> 8) as u8, v as u8))
}

/// A track's label colour, if it is one of the palette's.
pub fn label_of(track: &Track) -> Option<usize> {
    let c = stored(track)?;
    LABELS.iter().position(|l| l.1 == c)
}

/// The colour a track's header shows: its colour, else the usual colour of its kind.
pub fn track_colour(track: &Track, usual: Color32) -> Color32 { stored(track).unwrap_or(usual) }

/// Sets (None: clears) a track's label colour.
pub fn set_label(p: &mut Project, track: Id, label: Option<usize>) -> Result<(), EditError> {
    let t = p.tracks.iter_mut().find(|t| t.id == track).ok_or(EditError::NoSuchTrack)?;
    match label.filter(|&i| i < LABELS.len()) {
        Some(i) => { t.extra.insert(KEY.into(), json!(hex(LABELS[i].1))); }
        None => { t.extra.remove(KEY); }
    }
    Ok(())
}

/// The headers' state that isn't in the project: folded tracks (with the height each had) and the armed track.
#[derive(Default)]
pub struct HeaderState {
    folded: HashMap<Id, Option<f32>>,
    armed: Option<Id>,
}

impl HeaderState {
    pub fn is_folded(&self, id: Id) -> bool { self.folded.contains_key(&id) }

    /// Folds a track to the thinnest row, or gives it back the height it had.
    pub fn toggle_fold(&mut self, heights: &mut HashMap<Id, f32>, id: Id, thinnest: f32) {
        match self.folded.remove(&id) {
            Some(Some(h)) => { heights.insert(id, h); }
            Some(None) => { heights.remove(&id); }
            None => {
                self.folded.insert(id, heights.get(&id).copied());
                heights.insert(id, thinnest);
            }
        }
    }

    /// Every track back to unfolded (the heights are reset by the caller).
    pub fn unfold_all(&mut self) { self.folded.clear(); }

    /// A height dragged by hand unfolds the track.
    pub fn resized(&mut self, id: Id) { self.folded.remove(&id); }

    pub fn toggle_armed(&mut self, id: Id) { self.armed = if self.armed == Some(id) { None } else { Some(id) }; }

    /// The armed track while it is still an unlocked sound track: where a voice-over goes.
    pub fn armed(&self, p: &Project) -> Option<Id> {
        self.armed.filter(|id| p.track(*id).is_some_and(|t| t.kind == TrackKind::Audio && !t.locked))
    }

    pub fn is_armed(&self, p: &Project, id: Id) -> bool { self.armed(p) == Some(id) }
}

/// "Track colour" in a track's right-click menu.
pub fn label_menu(ui: &mut egui::Ui, editor: &mut crate::editor::Editor, track: &Track) {
    let now = label_of(track);
    ui.menu_button("Track colour", |ui| {
        for (i, (name, colour)) in LABELS.iter().enumerate() {
            let text = egui::RichText::new(format!("■  {name}")).color(*colour);
            if ui.add(egui::Button::new(text).selected(now == Some(i))).clicked() {
                editor.edit("Track colour", |p| set_label(p, track.id, Some(i)));
                ui.close();
            }
        }
        ui.separator();
        if ui.add_enabled(now.is_some(), egui::Button::new("No colour")).clicked() {
            editor.edit("Track colour", |p| set_label(p, track.id, None));
            ui.close();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_label_is_kept_in_the_track_and_read_back() {
        let mut p = Project::new("Labels");
        let id = p.tracks[0].id;
        assert_eq!(label_of(&p.tracks[0]), None);
        set_label(&mut p, id, Some(6)).unwrap();
        assert_eq!(serde_json::to_value(&p.tracks[0]).unwrap()["color"], json!("#e8608c"));
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(label_of(&back.tracks[0]), Some(6));
        assert_eq!(track_colour(&back.tracks[0], Color32::BLACK), LABELS[6].1);
        set_label(&mut p, id, None).unwrap();
        assert!(serde_json::to_value(&p.tracks[0]).unwrap().get("color").is_none());
        assert_eq!(set_label(&mut p, Id::new(), Some(0)), Err(EditError::NoSuchTrack));
    }

    #[test]
    fn folding_gives_back_the_height_it_had() {
        let (mut state, mut heights) = (HeaderState::default(), HashMap::new());
        let (a, b) = (Id::new(), Id::new());
        heights.insert(a, 120.0);
        state.toggle_fold(&mut heights, a, 24.0);
        state.toggle_fold(&mut heights, b, 24.0);
        assert!(state.is_folded(a) && heights[&a] == 24.0 && heights[&b] == 24.0);
        state.toggle_fold(&mut heights, a, 24.0);
        state.toggle_fold(&mut heights, b, 24.0);
        assert_eq!((heights.get(&a), heights.get(&b)), (Some(&120.0), None), "a track at its usual height goes back to it");
        state.toggle_fold(&mut heights, a, 24.0);
        state.resized(a);
        assert!(!state.is_folded(a));
    }

    #[test]
    fn only_an_unlocked_sound_track_can_be_armed() {
        let mut p = Project::new("Arm");
        let (video, audio) = (p.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id, p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id);
        let mut s = HeaderState::default();
        s.toggle_armed(video);
        assert_eq!(s.armed(&p), None);
        s.toggle_armed(audio);
        assert_eq!(s.armed(&p), Some(audio));
        p.tracks.iter_mut().find(|t| t.id == audio).unwrap().locked = true;
        assert_eq!(s.armed(&p), None);
        p.tracks.iter_mut().find(|t| t.id == audio).unwrap().locked = false;
        s.toggle_armed(audio);
        assert_eq!(s.armed(&p), None);
    }
}
