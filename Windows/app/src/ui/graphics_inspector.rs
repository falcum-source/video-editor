//! The Graphic card of Effect Controls, for a graphic clip (a title clip with shapes, such as the Templates' parts):
//! its shapes (add, remove, choose one), the chosen shape's position, size, rotation, corner radius, outline, reveal
//! and opacity, its fill and outline colours, a polygon's corners and a star's points, and the clock (counter) that
//! can be drawn as its words. Each change is one undo step; a colour picked while dragging is one step for the drag.

use super::inspector::param;
use super::keyframes::Target;
use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::graphics::{CounterFormat, CounterMode, GraphicCounter, GraphicParameter, ShapeKind};
use editor_core::{Clip, EditError, GraphicContent, GraphicError, Id, Rgba, Time};
use egui::{Color32, RichText};

const KINDS: [ShapeKind; 7] = [ShapeKind::Rectangle, ShapeKind::RoundedRectangle, ShapeKind::Ellipse, ShapeKind::Line,
    ShapeKind::Arrow, ShapeKind::Polygon, ShapeKind::Star];

#[derive(Default)]
pub struct GraphicState {
    /// The shape being edited (an index; kept inside the clip's shapes).
    selected: usize,
    /// A colour is being dragged: its changes are one undo step, ended when the mouse is let go.
    colour_drag: bool,
    prefix: Option<(Id, String)>,
    suffix: Option<(Id, String)>,
}

fn colour(c: Rgba) -> Color32 {
    let b = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    Color32::from_rgba_unmultiplied(b(c.red), b(c.green), b(c.blue), b(c.alpha))
}

fn rgba(c: Color32) -> Rgba {
    let [r, g, b, a] = c.to_srgba_unmultiplied();
    Rgba::new(r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0, a as f64 / 255.0)
}

fn to_edit(e: GraphicError) -> EditError { match e { GraphicError::Edit(x) => x, _ => EditError::NoSuchClip } }

/// The clip's graphic changed by `f`, kept as one undo step named `name`.
pub(super) fn change(editor: &mut Editor, name: &str, clip: Id, f: impl FnOnce(&mut GraphicContent)) {
    editor.edit(name, |p| {
        let mut content = p.clip(clip).and_then(|c| c.graphic.clone()).ok_or(EditError::NoSuchClip)?;
        f(&mut content);
        p.set_graphic(clip, Some(&content)).map_err(to_edit)
    });
}

/// The same while a colour is dragged: one undo step for the whole drag.
fn change_dragging(editor: &mut Editor, state: &mut GraphicState, clip: Id, f: impl FnOnce(&mut GraphicContent)) {
    state.colour_drag = true;
    let _ = editor.drag_update(|p| {
        let mut content = p.clip(clip).and_then(|c| c.graphic.clone()).ok_or(EditError::NoSuchClip)?;
        f(&mut content);
        p.set_graphic(clip, Some(&content)).map_err(to_edit)
    });
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, state: &mut GraphicState) {
    // A colour drag ends when the mouse is let go.
    if state.colour_drag && !ui.input(|i| i.pointer.any_down()) {
        editor.end_drag("Graphic colour");
        state.colour_drag = false;
    }
    let Some(content) = clip.graphic.clone() else { return };
    let id = clip.id;
    let playhead = editor.playhead();
    state.selected = state.selected.min(content.shapes.len().saturating_sub(1));

    // The shapes: one button each, and add / remove.
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = egui::vec2(3.0, 3.0);
        for (i, s) in content.shapes.iter().enumerate() {
            if ui.selectable_label(i == state.selected, format!("{} {}", i + 1, s.kind.title())).clicked() { state.selected = i; }
        }
    });
    ui.horizontal(|ui| {
        ui.menu_button("Add shape", |ui| {
            for kind in KINDS {
                if ui.button(kind.title()).clicked() {
                    let fill = Some(Rgba::new(0.2, 0.55, 0.95, 1.0));
                    let shape = GraphicContent::shape(kind, fill).shapes.remove(0);
                    state.selected = content.shapes.len();
                    change(editor, "Add shape", id, |c| c.shapes.push(shape));
                    ui.close();
                }
            }
        });
        let can_remove = content.shapes.len() > 1;
        if widgets::plain_button(ui, "Remove shape", "Remove the chosen shape", can_remove).clicked() {
            let at = state.selected;
            change(editor, "Remove shape", id, |c| { if at < c.shapes.len() { c.shapes.remove(at); } });
        }
    });
    // Arrange: the later a shape, the nearer the front.
    ui.horizontal_wrapped(|ui| {
        let (at, last) = (state.selected, content.shapes.len().saturating_sub(1));
        let moves: [(&str, &str, usize, bool); 4] = [
            ("Bring to front", "Draw the chosen shape over all the others", last, at < last),
            ("Bring forward", "Draw the chosen shape one step nearer the front", (at + 1).min(last), at < last),
            ("Send backward", "Draw the chosen shape one step further back", at.saturating_sub(1), at > 0),
            ("Send to back", "Draw the chosen shape behind all the others", 0, at > 0),
        ];
        for (label, hint, to, can) in moves {
            if widgets::plain_button(ui, label, hint, can).clicked() {
                change(editor, label, id, |c| { if at < c.shapes.len() { let s = c.shapes.remove(at); c.shapes.insert(to.min(c.shapes.len()), s); } });
                state.selected = to;
            }
        }
    });
    if let Some(shape) = content.shapes.get(state.selected).cloned() {
        ui.add_space(2.0);
        let sid = shape.id;
        let at_time = clip.source_time(playhead.clamped(clip.start, clip.end()));
        for p in GraphicParameter::ALL {
            if (p == GraphicParameter::Height && shape.kind.is_open()) || (p == GraphicParameter::CornerRadius && shape.kind != ShapeKind::RoundedRectangle)
                || (p == GraphicParameter::Reveal && shape.reveal_follows_clip) { continue; }
            let (lo, hi) = p.range();
            let scale = if p == GraphicParameter::Rotation { 1.0 } else { 100.0 };
            let (lo, hi) = if p == GraphicParameter::Rotation { (-180.0, 180.0) } else { (lo * scale, hi.min(if matches!(p, GraphicParameter::X | GraphicParameter::Y | GraphicParameter::Width | GraphicParameter::Height) { 2.0 } else { hi }) * scale) };
            let value = shape.value(p, at_time) * scale;
            let text = move |v: f64| if p == GraphicParameter::Rotation { format!("{v:.0}°") } else { format!("{v:.1}%") };
            param(ui, editor, p.title(), value, lo..=hi, p.default_value() * scale, text,
                move |proj, v| proj.set_shape_parameter(p, sid, id, v / scale, Some(playhead)).map_err(to_edit),
                Some((clip, Target::Shape { shape: sid, parameter: p })));
        }
        // Fill and outline colours.
        if !shape.kind.is_open() {
            ui.horizontal(|ui| {
                let mut filled = shape.fill.is_some();
                if ui.checkbox(&mut filled, "Fill").changed() {
                    let at = state.selected;
                    change(editor, "Fill", id, |c| if let Some(s) = c.shapes.get_mut(at) { s.fill = if filled { Some(Rgba::new(0.2, 0.55, 0.95, 1.0)) } else { None }; });
                }
                if let Some(f) = shape.fill {
                    let mut c = colour(f);
                    if ui.color_edit_button_srgba(&mut c).changed() {
                        let at = state.selected;
                        change_dragging(editor, state, id, |g| if let Some(s) = g.shapes.get_mut(at) { s.fill = Some(rgba(c)); s.gradient = None; });
                    }
                }
            });
        }
        ui.horizontal(|ui| {
            let mut outlined = shape.stroke.is_some();
            if ui.checkbox(&mut outlined, "Outline").changed() {
                let at = state.selected;
                change(editor, "Outline", id, |c| if let Some(s) = c.shapes.get_mut(at) { s.stroke = if outlined { Some(Rgba::WHITE) } else { None }; });
            }
            if let Some(f) = shape.stroke {
                let mut c = colour(f);
                if ui.color_edit_button_srgba(&mut c).changed() {
                    let at = state.selected;
                    change_dragging(editor, state, id, |g| if let Some(s) = g.shapes.get_mut(at) { s.stroke = Some(rgba(c)); });
                }
            }
        });
        if matches!(shape.kind, ShapeKind::Polygon | ShapeKind::Star) {
            ui.horizontal(|ui| {
                ui.label(if shape.kind == ShapeKind::Star { "Points" } else { "Corners" });
                let mut sides = shape.sides;
                if ui.add(egui::DragValue::new(&mut sides).range(3..=24)).changed() {
                    let at = state.selected;
                    change(editor, "Shape sides", id, |c| if let Some(s) = c.shapes.get_mut(at) { s.sides = sides; });
                }
            });
        }
        if shape.kind == ShapeKind::Star {
            let mut ratio = shape.inner_ratio * 100.0;
            ui.horizontal(|ui| {
                ui.label("Inner points");
                if ui.add(egui::DragValue::new(&mut ratio).range(10.0..=95.0).suffix("%")).changed() {
                    let at = state.selected;
                    change(editor, "Star shape", id, |c| if let Some(s) = c.shapes.get_mut(at) { s.inner_ratio = ratio / 100.0; });
                }
            });
        }
    }
    if let Some(shape) = content.shapes.get(state.selected) { super::graphic_styles::ui(ui, editor, id, state.selected, shape); }
    ui.add_space(4.0);
    ui.separator();
    self::counter(ui, editor, clip, &content, state);
}

/// The clock drawn as the graphic's words.
fn counter(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, content: &GraphicContent, state: &mut GraphicState) {
    let id = clip.id;
    let mut on = content.counter.is_some();
    if ui.checkbox(&mut on, "Show a clock as its words").changed() {
        change(editor, "Clock", id, |c| c.counter = if on { Some(GraphicCounter::default()) } else { None });
    }
    let Some(counter) = &content.counter else { return };
    ui.horizontal(|ui| {
        let mut mode = counter.mode;
        egui::ComboBox::from_id_salt("counter-mode").selected_text(if mode == CounterMode::Countdown { "Counts down" } else { "Counts up" }).show_ui(ui, |ui| {
            ui.selectable_value(&mut mode, CounterMode::Countdown, "Counts down");
            ui.selectable_value(&mut mode, CounterMode::CountUp, "Counts up");
        });
        let mut format = counter.format;
        egui::ComboBox::from_id_salt("counter-format").selected_text(match format {
            CounterFormat::Seconds => "9", CounterFormat::MinutesSeconds => "1:05", CounterFormat::HoursMinutesSeconds => "1:02:05" }).show_ui(ui, |ui| {
            ui.selectable_value(&mut format, CounterFormat::Seconds, "9");
            ui.selectable_value(&mut format, CounterFormat::MinutesSeconds, "1:05");
            ui.selectable_value(&mut format, CounterFormat::HoursMinutesSeconds, "1:02:05");
        });
        if mode != counter.mode || format != counter.format {
            change(editor, "Clock", id, |c| if let Some(k) = &mut c.counter { k.mode = mode; k.format = format; });
        }
    });
    ui.horizontal(|ui| {
        let mut from_clip = counter.from.is_none();
        let label = if counter.mode == CounterMode::Countdown { "Start from the clip's length" } else { "Start from 0" };
        if ui.checkbox(&mut from_clip, label).changed() {
            let from = if from_clip { None } else { Some(Time::seconds(if counter.mode == CounterMode::Countdown { 10.0 } else { 0.0 })) };
            change(editor, "Clock", id, |c| if let Some(k) = &mut c.counter { k.from = from; });
        }
        if let Some(from) = counter.from {
            let mut secs = from.as_seconds();
            if ui.add(egui::DragValue::new(&mut secs).range(0.0..=36_000.0).suffix(" s")).changed() {
                change(editor, "Clock", id, |c| if let Some(k) = &mut c.counter { k.from = Some(Time::seconds(secs.round())); });
            }
        }
    });
    for (which, label) in [(true, "Before"), (false, "After")] {
        let slot = if which { &mut state.prefix } else { &mut state.suffix };
        let current = if which { counter.prefix.clone() } else { counter.suffix.clone() };
        let mut text = match slot { Some((c, t)) if *c == id => t.clone(), _ => current.clone() };
        let edit = ui.add(egui::TextEdit::singleline(&mut text).hint_text(label).desired_width(f32::INFINITY));
        edit.widget_info(|| egui::WidgetInfo::text_edit(true, current.clone(), text.clone(), format!("Words {}", label.to_lowercase())));
        if edit.has_focus() { *slot = Some((id, text.clone())); }
        if edit.lost_focus() {
            *slot = None;
            if text != current {
                change(editor, "Clock words", id, |c| if let Some(k) = &mut c.counter { if which { k.prefix = text.clone() } else { k.suffix = text.clone() } });
            }
        }
    }
    ui.label(RichText::new(format!("Now: {}", counter.text(editor.playhead() - clip.start, clip.duration))).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::graphics::GraphicShape;

    fn editor_with_graphic() -> (Editor, Id) {
        let folder = std::env::temp_dir().join(format!("destinova-graphic-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut placed = vec![];
        e.edit("g", |p| { let ids = p.add_template(editor_core::templates::GraphicTemplate::Countdown, None, Time::ZERO, None, false)?; placed = ids; Ok(()) });
        let id = placed.into_iter().find(|&i| e.project().clip(i).is_some_and(|c| c.graphic.as_ref().is_some_and(|g| g.counter.is_some()))).expect("a countdown has a clock");
        (e, id)
    }

    #[test]
    fn shapes_can_be_added_changed_and_removed_and_the_clock_edited_each_in_one_step() {
        let (mut e, id) = editor_with_graphic();
        let count = |e: &Editor| e.project().clip(id).unwrap().graphic.as_ref().unwrap().shapes.len();
        let before = count(&e);
        let shape: GraphicShape = GraphicContent::shape(ShapeKind::Star, Some(Rgba::WHITE)).shapes.remove(0);
        change(&mut e, "Add shape", id, |c| c.shapes.push(shape));
        assert_eq!(count(&e), before + 1);
        assert_eq!(e.undo_name(), Some("Add shape"));
        let sid = e.project().clip(id).unwrap().graphic.as_ref().unwrap().shapes.last().unwrap().id;
        assert!(e.edit("w", |p| p.set_shape_parameter(GraphicParameter::Width, sid, id, 0.5, None).map_err(to_edit)));
        change(&mut e, "Clock", id, |c| { if let Some(k) = &mut c.counter { k.mode = CounterMode::CountUp; k.suffix = " s".into(); } });
        let k = e.project().clip(id).unwrap().graphic.as_ref().unwrap().counter.clone().unwrap();
        assert_eq!((k.mode, k.suffix.as_str()), (CounterMode::CountUp, " s"));
        let last = count(&e) - 1;
        change(&mut e, "Remove shape", id, |c| { c.shapes.remove(last); });
        assert_eq!(count(&e), before);
        assert!(e.project().problems().is_empty() && e.project().graphic_problems().is_empty(), "{:?}", e.project().graphic_problems());
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn a_shape_value_can_be_animated_moved_and_cleared_through_the_keyframe_target() {
        let (mut e, id) = editor_with_graphic();
        // A fresh shape: the template's own are animated already.
        change(&mut e, "Add shape", id, |c| c.shapes.push(GraphicContent::shape(ShapeKind::Star, Some(Rgba::WHITE)).shapes.remove(0)));
        let clip = e.project().clip(id).unwrap().clone();
        let shape = clip.graphic.as_ref().unwrap().shapes.last().unwrap().id;
        let target = Target::Shape { shape, parameter: GraphicParameter::Opacity };
        assert!(target.keys(&clip).is_empty());
        let rate = e.project().settings.frame_rate;
        let (a, b) = (rate.snap(clip.start + Time::seconds(1.0)), rate.snap(clip.start + Time::seconds(2.0)));
        // First keyframe turns the animation on, the next ones add keys.
        assert!(e.edit("k", |p| p.set_shape_keyframing(true, GraphicParameter::Opacity, shape, id, a).map_err(to_edit)));
        assert!(e.edit("k", |p| p.set_shape_parameter(GraphicParameter::Opacity, shape, id, 0.2, Some(b)).map_err(to_edit)));
        let clip = e.project().clip(id).unwrap().clone();
        assert_eq!(target.keys(&clip).len(), 2);
        assert!((target.value(&clip, b) - 0.2).abs() < 1e-9);
        assert!(crate::editor::looks::all_keyframes(&clip).len() >= 2, "drawn on the timeline too");
        // Moved by the value graph's rule, keeping its easing.
        let key = target.keys(&clip)[1];
        assert!(e.edit("m", crate::ui::value_graph::move_key(target, id, b, b, 0.6, key.easing)));
        assert!((Target::value(target, e.project().clip(id).unwrap(), b) - 0.6).abs() < 1e-9);
        assert!(e.edit("c", |p| p.set_shape_keyframing(false, GraphicParameter::Opacity, shape, id, a).map_err(to_edit)));
        assert!(target.keys(e.project().clip(id).unwrap()).is_empty());
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
