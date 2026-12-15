//! Clip keyframe lines, as Premiere's "Show Clip Keyframes": over each clip a thin line for one value (opacity,
//! or the one chosen in the right-click menu; volume on a sound clip) with the value's keyframes on it, drawn by their
//! easing. Drag a keyframe up or down to change its value; Ctrl-click the line to add a keyframe there. Each change is
//! one undo step (the timeline's drag does the `begin_drag` / `end_drag`).

use super::geometry::View;
use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use crate::ui::keyframes::{self, KeyShape};
use crate::ui::{theme, widgets};
use editor_core::{Clip, Easing, Id, Project, Time, TrackKind};
use egui::{Color32, Painter, Pos2, Rect, Stroke};

/// How near (in points) the pointer must be to a keyframe or to the line to take it.
const KEY_REACH: f32 = 7.0;
const LINE_REACH: f32 = 5.0;

const LINE: Color32 = Color32::from_rgb(255, 226, 138);

/// Values that can be shown, in the order of the menu.
pub const CHOICES: [ClipProperty; 6] = [
    ClipProperty::Opacity, ClipProperty::Volume, ClipProperty::Scale, ClipProperty::X, ClipProperty::Y, ClipProperty::Rotation,
];

pub fn name(p: ClipProperty) -> &'static str {
    match p {
        ClipProperty::Opacity => "Opacity", ClipProperty::Volume => "Volume", ClipProperty::Scale => "Scale",
        ClipProperty::X => "Position X", ClipProperty::Y => "Position Y", ClipProperty::Rotation => "Rotation",
    }
}

/// The value a clip's line shows: sound clips always show their volume.
pub fn property_for(chosen: ClipProperty, track: TrackKind) -> ClipProperty {
    if track == TrackKind::Audio { ClipProperty::Volume } else { chosen }
}

/// What the line's top and bottom stand for (a keyframe can be dragged within this, whatever the value's own range).
pub fn display_range(p: ClipProperty) -> (f64, f64) {
    match p {
        ClipProperty::Opacity => (0.0, 1.0),
        ClipProperty::Volume => (0.0, 2.0),
        ClipProperty::Scale => (0.0, 4.0),
        ClipProperty::X | ClipProperty::Y => (-1.0, 1.0),
        ClipProperty::Rotation => (-180.0, 180.0),
    }
}

/// Whether a clip is big enough on screen to carry a line.
pub fn fits(rect: Rect) -> bool { rect.height() >= 34.0 && rect.width() >= 24.0 }

/// The part of a clip's rectangle the line moves in: under the name strip, above the bottom edge.
fn band(rect: Rect) -> Rect {
    Rect::from_min_max(egui::pos2(rect.min.x, rect.min.y + 17.0), egui::pos2(rect.max.x, rect.max.y - 5.0))
}

fn y_of(p: ClipProperty, band: Rect, value: f64) -> f32 {
    let (lo, hi) = display_range(p);
    let f = ((value - lo) / (hi - lo)).clamp(0.0, 1.0) as f32;
    band.max.y - f * band.height()
}

/// The value for a vertical position, kept in what the value can hold.
pub fn value_at_y(p: ClipProperty, rect: Rect, y: f32) -> f64 {
    let band = band(rect);
    let (lo, hi) = display_range(p);
    let f = ((band.max.y - y) / band.height().max(1.0)).clamp(0.0, 1.0) as f64;
    let (min, max) = p.range();
    (lo + f * (hi - lo)).clamp(min, max)
}

/// What is under the pointer on a clip.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Pick {
    /// A keyframe: its time on the timeline and its easing.
    Key { property: ClipProperty, at: Time, easing: Easing },
    /// The line between keyframes (or the flat line of a value that isn't animated), at this time.
    Line { property: ClipProperty, at: Time },
}

/// The keyframe, or else the line, under `pos` on `clip`, drawn in `rect`.
pub fn pick(view: &View, clip: &Clip, track: TrackKind, chosen: ClipProperty, rect: Rect, pos: Pos2) -> Option<Pick> {
    if !fits(rect) || !rect.contains(pos) { return None; }
    let property = property_for(chosen, track);
    let band = band(rect);
    let keys = looks::clip_keys(clip, property);
    let nearest = keys.iter()
        .filter_map(|k| looks::key_position(k, clip).map(|at| (at, k, egui::pos2(view.x(at), y_of(property, band, k.value)))))
        .map(|(at, k, c)| (c.distance(pos), at, k.easing))
        .filter(|(d, _, _)| *d <= KEY_REACH)
        .min_by(|a, b| a.0.total_cmp(&b.0));
    if let Some((_, at, easing)) = nearest { return Some(Pick::Key { property, at, easing }); }
    let at = view.time(pos.x);
    let value = looks::keyframe_value(&keys, clip.source_time(at), looks::static_value(clip, property));
    ((y_of(property, band, value) - pos.y).abs() <= LINE_REACH).then_some(Pick::Line { property, at })
}

/// A keyframe added on the line at `time`, holding the value the line has there, so nothing visibly changes.
pub fn add_key(editor: &mut Editor, clip: &Clip, property: ClipProperty, time: Time) -> bool {
    let t = editor.project().settings.frame_rate.snap(time);
    if t < clip.start || t > clip.end() { return false; }
    let keys = looks::clip_keys(clip, property);
    let value = looks::keyframe_value(&keys, clip.source_time(t), looks::static_value(clip, property));
    let id = clip.id;
    editor.pause();
    editor.edit("Add keyframe", |p| looks::set_keyframe(p, property, id, t, value, Easing::Linear))
}

/// Draws the line and its keyframes over a clip. `dim` for a clip on a locked track.
pub fn paint(p: &Painter, view: &View, clip: &Clip, track: TrackKind, chosen: ClipProperty, rect: Rect, dim: bool) {
    if !fits(rect) { return; }
    let property = property_for(chosen, track);
    let band = band(rect);
    let keys = looks::clip_keys(clip, property);
    let fallback = looks::static_value(clip, property);
    let shown = p.clip_rect();
    let (x0, x1) = (rect.min.x.max(shown.min.x), rect.max.x.min(shown.max.x));
    if x1 <= x0 { return; }
    let alpha = if dim { 0.4 } else { 1.0 };
    let animated = !keys.is_empty();
    let colour = if animated { LINE } else { Color32::from_white_alpha(120) }.gamma_multiply(alpha);
    // One point every few pixels follows the easing curves; a flat line needs only its two ends.
    let step = if animated { 3.0 } else { x1 - x0 };
    let mut points: Vec<Pos2> = vec![];
    let mut x = x0;
    loop {
        let at = view.time(x).clamp(clip.start, clip.end());
        let v = looks::keyframe_value(&keys, clip.source_time(at), fallback);
        points.push(egui::pos2(x, y_of(property, band, v)));
        if x >= x1 { break; }
        x = (x + step).min(x1);
    }
    let clipped = p.with_clip_rect(rect.intersect(shown));
    clipped.add(egui::Shape::line(points, Stroke::new(if animated { 1.6_f32 } else { 1.0_f32 }, colour)));
    if rect.width() > 90.0 {
        clipped.text(egui::pos2(rect.min.x.max(shown.min.x) + 5.0, band.min.y), egui::Align2::LEFT_TOP, name(property),
            egui::FontId::proportional(9.5), colour.gamma_multiply(0.8));
    }
    for k in &keys {
        let Some(at) = looks::key_position(k, clip) else { continue };
        let c = egui::pos2(view.x(at), y_of(property, band, k.value));
        if c.x < shown.min.x - 6.0 || c.x > shown.max.x + 6.0 { continue; }
        keyframes::paint_key(p, c, 4.5, KeyShape::of(k.easing), LINE.gamma_multiply(alpha), Stroke::new(1.0_f32, Color32::from_black_alpha(200)));
    }
}

/// The two right-click menu entries: show or hide the lines, and which value they show.
pub fn menu(ui: &mut egui::Ui, show: &mut bool, chosen: &mut ClipProperty) {
    if widgets::menu_check(ui, "Show clip keyframes", "", *show) { *show = !*show; }
    if !*show { return; }
    ui.label(egui::RichText::new("Line shows (sound clips: volume)").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
    for p in CHOICES.into_iter().filter(|p| *p != ClipProperty::Volume) {
        if widgets::menu_check(ui, name(p), "", *chosen == p) { *chosen = p; }
    }
}

/// The clip's keyframe at `at` given another value, for a drag: kept at the same time and with the same easing.
pub fn set_value(editor: &mut Editor, clip: Id, property: ClipProperty, at: Time, easing: Easing, value: f64) {
    let _ = editor.drag_update(crate::ui::value_graph::move_key(keyframes::Target::Property(property), clip, at, at, value, easing));
}

/// Whether the clip is on a track that can be changed.
pub fn editable(project: &Project, clip: Id) -> bool { project.locate(clip).is_some_and(|(t, _)| !project.tracks[t].locked) }

#[cfg(test)]
mod tests {
    use super::*;

    fn rect() -> Rect { Rect::from_min_max(egui::pos2(100.0, 200.0), egui::pos2(400.0, 250.0)) }

    #[test]
    fn the_line_maps_values_to_the_band_and_back() {
        let r = rect();
        let b = band(r);
        for p in CHOICES {
            let (lo, hi) = display_range(p);
            let (min, max) = p.range();
            assert!((value_at_y(p, r, b.max.y) - lo.max(min)).abs() < 1e-9, "{p:?} bottom");
            assert!((value_at_y(p, r, b.min.y) - hi.min(max)).abs() < 1e-9, "{p:?} top");
            let mid = lo + (hi - lo) / 2.0;
            let y = y_of(p, b, mid);
            assert!((value_at_y(p, r, y) - mid).abs() < 0.02 * (hi - lo), "{p:?} middle");
        }
        // Dragged past the ends it stops at what the value can hold.
        assert_eq!(value_at_y(ClipProperty::Opacity, r, -1000.0), 1.0);
        assert_eq!(value_at_y(ClipProperty::Opacity, r, 1000.0), 0.0);
        assert!(value_at_y(ClipProperty::Scale, r, 1000.0) >= ClipProperty::Scale.range().0);
    }

    #[test]
    fn sound_clips_show_volume() {
        assert_eq!(property_for(ClipProperty::Opacity, TrackKind::Audio), ClipProperty::Volume);
        assert_eq!(property_for(ClipProperty::Scale, TrackKind::Video), ClipProperty::Scale);
    }

    #[test]
    fn picks_a_keyframe_before_the_line_and_ignores_far_pointers() {
        let mut p = crate::store::demo_project().unwrap();
        let (t, c) = p.tracks.iter().enumerate().find_map(|(t, tr)| (tr.kind == TrackKind::Video && !tr.clips.is_empty()).then_some((t, 0))).unwrap();
        let id = p.tracks[t].clips[c].id;
        let at = p.tracks[t].clips[c].start + Time::seconds(1.0);
        let snapped = p.settings.frame_rate.snap(at);
        looks::set_keyframe(&mut p, ClipProperty::Opacity, id, snapped, 0.5, Easing::Hold).unwrap();
        let clip = p.clip(id).unwrap().clone();
        let view = View { x0: 0.0, width: 1000.0, left: 0.0, zoom: 100.0, ..View::default() };
        let r = Rect::from_min_max(egui::pos2(view.x(clip.start), 200.0), egui::pos2(view.x(clip.end()), 250.0));
        let key_at = egui::pos2(view.x(p.settings.frame_rate.snap(at)), y_of(ClipProperty::Opacity, band(r), 0.5));
        assert!(matches!(pick(&view, &clip, TrackKind::Video, ClipProperty::Opacity, r, key_at),
            Some(Pick::Key { easing: Easing::Hold, .. })));
        // Beside the key, on the line (0.5 before the first key too): the line, not the key.
        let on_line = egui::pos2(key_at.x + 40.0, key_at.y);
        assert!(matches!(pick(&view, &clip, TrackKind::Video, ClipProperty::Opacity, r, on_line), Some(Pick::Line { .. })));
        assert_eq!(pick(&view, &clip, TrackKind::Video, ClipProperty::Opacity, r, egui::pos2(key_at.x + 40.0, key_at.y - 15.0)), None);
        // A clip too small on screen carries no line.
        let small = Rect::from_min_max(r.min, egui::pos2(r.max.x, r.min.y + 20.0));
        assert_eq!(pick(&view, &clip, TrackKind::Video, ClipProperty::Opacity, small, key_at), None);
    }

    fn editor_with_demo() -> (Editor, Id) {
        let folder = std::env::temp_dir().join(format!("destinova-key-lines-{}", Id::new()));
        let e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let id = e.project().tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().clips[0].id;
        (e, id)
    }

    #[test]
    fn ctrl_click_adds_a_key_that_changes_nothing_and_a_drag_is_one_undo_step() {
        let (mut e, id) = editor_with_demo();
        let rate = e.project().settings.frame_rate;
        let clip = e.project().clip(id).unwrap().clone();
        let at = rate.snap(clip.start + Time::seconds(1.0));
        assert!(add_key(&mut e, &clip, ClipProperty::Opacity, at));
        let keys = looks::clip_keys(e.project().clip(id).unwrap(), ClipProperty::Opacity);
        assert_eq!((keys.len(), keys[0].value), (1, 1.0), "a key on a flat line holds the line's value");
        assert_eq!(e.undo_name(), Some("Add keyframe"));
        // Outside the clip nothing is added.
        let clip = e.project().clip(id).unwrap().clone();
        assert!(!add_key(&mut e, &clip, ClipProperty::Opacity, clip.end() + Time::seconds(5.0)));

        // Dragging the key down in several steps: the value follows, and one undo takes the whole drag back.
        e.begin_drag();
        for v in [0.9, 0.6, 0.3] { set_value(&mut e, id, ClipProperty::Opacity, at, Easing::Linear, v); }
        e.end_drag("Keyframe");
        let keys = looks::clip_keys(e.project().clip(id).unwrap(), ClipProperty::Opacity);
        assert_eq!((keys.len(), keys[0].value), (1, 0.3));
        assert_eq!(e.undo_name(), Some("Keyframe"));
        e.undo();
        let keys = looks::clip_keys(e.project().clip(id).unwrap(), ClipProperty::Opacity);
        assert_eq!(keys[0].value, 1.0);
        assert!(e.project().problems().is_empty());
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
