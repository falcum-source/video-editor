//! What the track headers add to Premiere's: a track folded down to a thin row and back (or every video or every
//! sound track at once), the record button that picks the sound track a voice-over goes on, a small level meter on
//! each sound track while playing, and label colours for tracks (Premiere's names), shown on the header's
//! stripe and badge. The colour is kept in the project file with the track as `"color": "#rrggbb"` (the same field
//! the track menu's colours use); the iPad keeps it as an unknown field.

use editor_core::{EditError, Id, Project, Track, TrackKind};
use egui::Color32;
use serde_json::json;
use std::collections::HashMap;
use std::time::Instant;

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

    /// Whether every one of these tracks is folded (false for none).
    pub fn all_folded(&self, ids: &[Id]) -> bool { !ids.is_empty() && ids.iter().all(|id| self.is_folded(*id)) }

    /// Folds every one of these tracks (all the video, or all the sound tracks), or, when they all are already,
    /// unfolds them all. Gives whether they are folded now.
    pub fn fold_all(&mut self, heights: &mut HashMap<Id, f32>, ids: &[Id], thinnest: f32) -> bool {
        let unfold = self.all_folded(ids);
        for &id in ids {
            if self.is_folded(id) == unfold { self.toggle_fold(heights, id, thinnest); }
        }
        !unfold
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

/// The quietest level a header meter shows, dBFS.
const METER_FLOOR: f64 = -60.0;
/// How fast a header meter falls once the sound gets quieter, dB per second (as the mixer's).
const METER_FALL: f64 = 24.0;

/// The small meters on sound track headers: each track's level (left and right), falling slowly.
#[derive(Default)]
pub struct HeaderMeters {
    levels: HashMap<Id, [f64; 2]>,
    last: Option<Instant>,
}

impl HeaderMeters {
    /// Takes in the player's newest levels (`tracks` by each track's place in the project, dBFS).
    pub fn feed(&mut self, tracks: &[[f64; 2]], p: &Project) {
        let now = Instant::now();
        let dt = self.last.map_or(0.0, |l| now.duration_since(l).as_secs_f64().min(0.5));
        self.last = Some(now);
        self.feed_after(tracks, p, dt);
    }

    fn feed_after(&mut self, tracks: &[[f64; 2]], p: &Project, dt: f64) {
        for (i, track) in p.tracks.iter().enumerate() {
            if track.kind != TrackKind::Audio { continue; }
            let peaks = tracks.get(i).copied().unwrap_or([METER_FLOOR; 2]);
            let level = self.levels.entry(track.id).or_insert([METER_FLOOR; 2]);
            for c in 0..2 {
                let peak = if peaks[c].is_finite() { peaks[c] } else { METER_FLOOR };
                level[c] = peak.max(level[c] - METER_FALL * dt).clamp(METER_FLOOR, 6.0);
            }
        }
        self.levels.retain(|id, _| p.track(*id).is_some());
    }

    /// A track's level, left and right, dBFS.
    pub fn level(&self, id: Id) -> [f64; 2] { self.levels.get(&id).copied().unwrap_or([METER_FLOOR; 2]) }

    /// Whether any meter still shows something (so the timeline keeps drawing while they fall).
    pub fn moving(&self) -> bool { self.levels.values().flatten().any(|&l| l > METER_FLOOR) }
}

/// How far along a meter `db` reaches (0 at the floor, 1 at 0 dBFS).
pub fn meter_fraction(db: f64) -> f32 { (((db - METER_FLOOR) / -METER_FLOOR).clamp(0.0, 1.0)) as f32 }

/// A meter's colour at a level: green, amber from −12 dBFS, red from −3.
pub fn meter_colour(db: f64) -> Color32 {
    if db >= -3.0 { Color32::from_rgb(235, 80, 70) } else if db >= -12.0 { Color32::from_rgb(235, 190, 70) } else { Color32::from_rgb(80, 200, 110) }
}

/// Paints a sound track's meter: two thin bars (left above right) in `rect`, green to amber to red.
pub fn paint_meter(p: &egui::Painter, rect: egui::Rect, level: [f64; 2]) {
    let gap = 1.0;
    let h = ((rect.height() - gap) / 2.0).max(1.0);
    for (c, db) in level.iter().enumerate() {
        let bar = egui::Rect::from_min_size(rect.min + egui::vec2(0.0, c as f32 * (h + gap)), egui::vec2(rect.width(), h));
        p.rect_filled(bar, 0, Color32::from_black_alpha(90));
        // The bar's three zones, each drawn as far as the level goes.
        let x = |d: f64| bar.min.x + bar.width() * meter_fraction(d);
        let end = x(*db);
        for (from, to, at) in [(METER_FLOOR, -12.0, -20.0), (-12.0, -3.0, -6.0), (-3.0, 0.0, 0.0)] {
            let (x0, x1) = (x(from), x(to).min(end));
            if x1 > x0 { p.rect_filled(egui::Rect::from_min_max(egui::pos2(x0, bar.min.y), egui::pos2(x1, bar.max.y)), 0, meter_colour(at)); }
        }
    }
}

/// "Track colour" in a track's right-click menu.
pub fn label_menu(ui: &mut egui::Ui, editor: &mut crate::editor::Editor, track: &Track) {
    let now = label_of(track);
    super::widgets::submenu(ui, "Track colour", |ui| {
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
    fn folding_all_folds_the_rest_then_unfolds_them_all() {
        let (mut state, mut heights) = (HeaderState::default(), HashMap::new());
        let (a, b, c) = (Id::new(), Id::new(), Id::new());
        heights.insert(b, 90.0);
        state.toggle_fold(&mut heights, a, 24.0);
        assert!(!state.all_folded(&[a, b]));
        assert!(state.fold_all(&mut heights, &[a, b], 24.0));
        assert!(state.all_folded(&[a, b]) && !state.is_folded(c));
        assert_eq!((heights[&a], heights[&b]), (24.0, 24.0));
        assert!(!state.fold_all(&mut heights, &[a, b], 24.0));
        assert!(!state.is_folded(a) && !state.is_folded(b));
        assert_eq!((heights.get(&a), heights.get(&b)), (None, Some(&90.0)), "each gets back the height it had");
        assert!(!state.all_folded(&[]));
    }

    #[test]
    fn header_meters_rise_at_once_and_fall_slowly() {
        let p = Project::new("Meters");
        let (i, audio) = p.tracks.iter().enumerate().find(|(_, t)| t.kind == TrackKind::Audio).map(|(i, t)| (i, t.id)).unwrap();
        let mut m = HeaderMeters::default();
        assert!(!m.moving());
        let mut levels = vec![[METER_FLOOR; 2]; p.tracks.len()];
        levels[i] = [-6.0, -10.0];
        m.feed_after(&levels, &p, 0.0);
        assert_eq!(m.level(audio), [-6.0, -10.0]);
        m.feed_after(&vec![[f64::NEG_INFINITY; 2]; p.tracks.len()], &p, 0.5);
        assert_eq!(m.level(audio), [-18.0, -22.0]);
        assert!(m.moving());
        m.feed_after(&[], &p, 10.0);
        assert!(!m.moving());
        assert_eq!(meter_fraction(0.0), 1.0);
        assert_eq!(meter_fraction(-90.0), 0.0);
        assert_eq!(meter_colour(-1.0), meter_colour(0.0));
        assert_ne!(meter_colour(-20.0), meter_colour(-6.0));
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
