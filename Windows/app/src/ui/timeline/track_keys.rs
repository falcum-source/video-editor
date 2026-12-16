//! Track keyframes, as Premiere's "Show Track Keyframes": across each sound track (over its clips and the gaps
//! between them) a line for its fader's volume or its pan as the mixer's automation writes it (mix.rs), with its
//! keyframes on it. Drag a keyframe up or down to change it; drag the line to bend it there (a keyframe is added
//! where the line was grabbed); right-click a keyframe to delete it. Each change is one undo step, through the
//! core's `set_mix_automation` (which keeps keyframes on frames and thins them, so a keyframe that changes
//! nothing on a straight line doesn't stay).

use super::geometry::View;
use crate::editor::Editor;
use crate::ui::mixer::fader_position;
use crate::ui::mixer::fader_gain;
use editor_core::mix::{MixAutomation, MixStrip};
use editor_core::{EditError, Id, Project, Time};
use egui::{Color32, Painter, Pos2, Rect, Stroke};

const KEY_REACH: f32 = 7.0;
const LINE_REACH: f32 = 5.0;
/// Teal, apart from the clips' own keyframe lines (yellow).
pub const LINE: Color32 = Color32::from_rgb(96, 214, 200);

pub fn name(param: MixAutomation) -> &'static str {
    match param { MixAutomation::Volume => "Track volume", MixAutomation::Pan => "Track pan" }
}

/// The part of the lane the line moves in.
fn band(lane: Rect) -> Rect { lane.shrink2(egui::vec2(0.0, 6.0)) }

/// Volume on the fader's own scale (so 0 dB sits where the mixer shows it), pan from left at the bottom to right
/// at the top.
fn y_of(param: MixAutomation, band: Rect, value: f64) -> f32 {
    let f = match param {
        MixAutomation::Volume => fader_position(value),
        MixAutomation::Pan => ((value + 1.0) / 2.0).clamp(0.0, 1.0) as f32,
    };
    band.max.y - f * band.height()
}

pub fn value_at_y(param: MixAutomation, lane: Rect, y: f32) -> f64 {
    let band = band(lane);
    let f = ((band.max.y - y) / band.height().max(1.0)).clamp(0.0, 1.0);
    match param {
        MixAutomation::Volume => fader_gain(f),
        MixAutomation::Pan => (f as f64 * 2.0 - 1.0).clamp(-1.0, 1.0),
    }
}

/// The track's setting where it has no automation.
fn fixed(project: &Project, track: Id, param: MixAutomation) -> f64 {
    project.track(track).map_or(0.0, |t| match param { MixAutomation::Volume => t.volume, MixAutomation::Pan => t.pan })
}

/// The line's value at a time.
pub fn value(project: &Project, track: Id, param: MixAutomation, at: Time) -> f64 {
    project.mix_automation_value(param, MixStrip::Track(track), at).unwrap_or_else(|| fixed(project, track, param))
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Pick {
    /// A keyframe, at its time.
    Key(Time),
    /// The line, at this time (on a frame).
    Line(Time),
}

/// The value at the playhead for the track header: "Vol −3.1 dB" or "Pan L30", and whether it comes from
/// automation.
pub fn readout(project: &Project, track: Id, param: MixAutomation, at: Time) -> (String, bool) {
    let v = value(project, track, param, at);
    let automated = project.mix_automation_value(param, MixStrip::Track(track), at).is_some();
    let text = match param {
        MixAutomation::Volume => format!("Vol {} dB", crate::ui::mixer::db_text(v)),
        MixAutomation::Pan => format!("Pan {}", crate::ui::mixer::pan_text(v)),
    };
    (text, automated)
}

/// The keyframe, or else the line, under `pos` in a track's lane.
pub fn pick(view: &View, project: &Project, track: Id, param: MixAutomation, lane: Rect, pos: Pos2) -> Option<Pick> {
    if !lane.contains(pos) { return None; }
    let band = band(lane);
    let keys = project.mix_automation(param, MixStrip::Track(track));
    let nearest = keys.iter()
        .map(|k| (egui::pos2(view.x(k.time), y_of(param, band, k.value)).distance(pos), k.time))
        .filter(|(d, _)| *d <= KEY_REACH)
        .min_by(|a, b| a.0.total_cmp(&b.0));
    if let Some((_, at)) = nearest { return Some(Pick::Key(at)); }
    let at = project.settings.frame_rate.snap(view.time(pos.x)).max(Time::ZERO);
    ((y_of(param, band, value(project, track, param, at)) - pos.y).abs() <= LINE_REACH).then_some(Pick::Line(at))
}

/// Draws the line and its keyframes across a track's lane. `dim` on a locked track.
pub fn paint(p: &Painter, view: &View, project: &Project, track: Id, param: MixAutomation, lane: Rect, dim: bool) {
    let shown = p.clip_rect().intersect(lane);
    if shown.width() <= 0.0 { return; }
    let band = band(lane);
    let keys = project.mix_automation(param, MixStrip::Track(track));
    let alpha = if dim { 0.4 } else { 1.0 };
    let automated = !keys.is_empty();
    let colour = if automated { LINE } else { Color32::from_white_alpha(90) }.gamma_multiply(alpha);
    let mut points = vec![];
    if automated {
        // Straight between keyframes (they are linear): the keyframes in view and the two edges.
        points.push(egui::pos2(shown.min.x, y_of(param, band, value(project, track, param, view.time(shown.min.x)))));
        for k in &keys {
            let x = view.x(k.time);
            if x > shown.min.x && x < shown.max.x { points.push(egui::pos2(x, y_of(param, band, k.value))); }
        }
        points.push(egui::pos2(shown.max.x, y_of(param, band, value(project, track, param, view.time(shown.max.x)))));
    } else {
        let y = y_of(param, band, fixed(project, track, param));
        points = vec![egui::pos2(shown.min.x, y), egui::pos2(shown.max.x, y)];
    }
    let clipped = p.with_clip_rect(shown);
    clipped.add(egui::Shape::line(points, Stroke::new(if automated { 1.6_f32 } else { 1.0_f32 }, colour)));
    clipped.text(egui::pos2(shown.max.x - 6.0, band.min.y), egui::Align2::RIGHT_TOP, name(param),
        egui::FontId::proportional(9.5), colour.gamma_multiply(0.8));
    for k in &keys {
        let c = egui::pos2(view.x(k.time), y_of(param, band, k.value));
        if c.x < shown.min.x - 6.0 || c.x > shown.max.x + 6.0 { continue; }
        clipped.circle(c, 4.0, LINE.gamma_multiply(alpha), Stroke::new(1.0_f32, Color32::from_black_alpha(200)));
    }
}

/// A keyframe at `at` given `value`, during a drag (from where the drag began, so moves don't pile up).
pub fn set_value(editor: &mut Editor, track: Id, param: MixAutomation, at: Time, value: f64) {
    let _ = editor.drag_update(|p| p.set_mix_automation(&[(at, value)], param, MixStrip::Track(track)));
}

/// Deletes the keyframe at `at` (one undo step, "Delete keyframe").
pub fn delete(editor: &mut Editor, track: Id, param: MixAutomation, at: Time) -> bool {
    let strip = MixStrip::Track(track);
    let rest: Vec<(Time, f64)> = editor.project().mix_automation(param, strip).into_iter()
        .filter(|k| k.time != at).map(|k| (k.time, k.value)).collect();
    editor.edit("Delete keyframe", |p| -> Result<(), EditError> {
        p.clear_mix_automation(param, strip)?;
        // Written back one by one: as a single pass, keyframes on a straight line would be thinned away.
        for point in &rest { p.set_mix_automation(std::slice::from_ref(point), param, strip)?; }
        Ok(())
    })
}

/// The right-click menu's entries: show or hide the lines, and which.
pub fn menu(ui: &mut egui::Ui, shown: &mut Option<MixAutomation>) {
    use crate::ui::widgets;
    if widgets::menu_check(ui, "Show track keyframes", "", shown.is_some()) {
        *shown = if shown.is_some() { None } else { Some(MixAutomation::Volume) };
    }
    if let Some(param) = shown.as_mut() {
        for p in [MixAutomation::Volume, MixAutomation::Pan] {
            if widgets::menu_check(ui, name(p), "", *param == p) { *param = p; }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::TrackKind;

    fn editor() -> (Editor, Id) {
        let e = Editor::new(std::path::PathBuf::from("no such folder"), crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let track = e.project().tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
        (e, track)
    }

    #[test]
    fn values_map_to_the_lane_and_back() {
        let lane = Rect::from_min_max(egui::pos2(0.0, 100.0), egui::pos2(500.0, 160.0));
        for v in [0.1, 0.5, 1.0, 2.0] {
            let back = value_at_y(MixAutomation::Volume, lane, y_of(MixAutomation::Volume, band(lane), v));
            assert!((back - v).abs() / v < 0.02, "{v} came back as {back}");
        }
        for v in [-1.0, -0.3, 0.0, 0.8, 1.0] {
            let back = value_at_y(MixAutomation::Pan, lane, y_of(MixAutomation::Pan, band(lane), v));
            assert!((back - v).abs() < 0.02, "{v} came back as {back}");
        }
    }

    #[test]
    fn a_dragged_key_is_one_undo_step_and_delete_keeps_the_others() {
        let (mut e, track) = editor();
        let s = Time::seconds;
        let strip = MixStrip::Track(track);
        e.edit("Mix automation", |p| p.set_mix_automation(&[(s(0.0), 1.0), (s(2.0), 0.25), (s(4.0), 1.0)], MixAutomation::Volume, strip));
        let at = e.project().mix_automation(MixAutomation::Volume, strip)[1].time;
        e.begin_drag();
        for v in [0.3, 0.5, 0.7] { set_value(&mut e, track, MixAutomation::Volume, at, v); }
        e.end_drag("Track keyframe");
        assert_eq!(e.undo_name(), Some("Track keyframe"));
        assert!((value(e.project(), track, MixAutomation::Volume, at) - 0.7).abs() < 1e-9);
        assert!(delete(&mut e, track, MixAutomation::Volume, at));
        let keys = e.project().mix_automation(MixAutomation::Volume, strip);
        assert_eq!(keys.len(), 2, "{keys:?}");
        assert!(keys.iter().all(|k| k.time != at));
        assert!(e.project().problems().is_empty());
        e.undo();
        assert_eq!(e.project().mix_automation(MixAutomation::Volume, strip).len(), 3);
    }

    #[test]
    fn the_header_reads_the_automation_at_the_playhead() {
        let (mut e, track) = editor();
        let s = Time::seconds;
        assert_eq!(readout(e.project(), track, MixAutomation::Volume, s(1.0)), ("Vol 0.0 dB".to_string(), false));
        e.edit("Mix automation", |p| p.set_mix_automation(&[(s(1.0), 0.5)], MixAutomation::Volume, MixStrip::Track(track)));
        let (text, automated) = readout(e.project(), track, MixAutomation::Volume, s(1.0));
        assert!(automated && text.starts_with("Vol ") && text.contains("6.0"), "{text}");
    }

    #[test]
    fn picks_a_key_then_the_line() {
        let (mut e, track) = editor();
        let s = Time::seconds;
        e.edit("Mix automation", |p| p.set_mix_automation(&[(s(1.0), 1.0), (s(3.0), 0.25)], MixAutomation::Volume, MixStrip::Track(track)));
        let view = View { x0: 0.0, width: 1000.0, left: 0.0, zoom: 100.0, ..View::default() };
        let lane = Rect::from_min_max(egui::pos2(0.0, 100.0), egui::pos2(1000.0, 160.0));
        let p = e.project();
        let key = egui::pos2(view.x(s(1.0)), y_of(MixAutomation::Volume, band(lane), 1.0));
        assert_eq!(pick(&view, p, track, MixAutomation::Volume, lane, key), Some(Pick::Key(s(1.0))));
        let mid = s(2.0);
        let on_line = egui::pos2(view.x(mid), y_of(MixAutomation::Volume, band(lane), value(p, track, MixAutomation::Volume, mid)));
        assert!(matches!(pick(&view, p, track, MixAutomation::Volume, lane, on_line), Some(Pick::Line(_))));
        assert_eq!(pick(&view, p, track, MixAutomation::Volume, lane, egui::pos2(on_line.x, on_line.y + 20.0)), None);
    }
}
