//! The keyframe controls beside each value that can be animated in Effect Controls, as on the iPad
//! (KeyframeControls.swift): ◀ jumps to the previous keyframe, the diamond adds a keyframe at the playhead (filled
//! when there is one there, and then removes it), ▶ jumps to the next one. A right-click on the diamond chooses how
//! the value goes on from that keyframe (its easing) or clears the value's keyframes. Beside them, the curve button
//! opens the curve editor (curve_editor.rs) and the graph button shows the value over the clip (value_graph.rs).
//! Each change is one undo step.
//!
//! A keyframe is drawn by its easing, as Premiere draws them: a diamond for linear, a diamond with a flat back for
//! hold, an hourglass for an eased curve and a circle for a custom one.

use super::{curve_editor, icons, theme, value_graph};
use crate::editor::looks::{self, ClipProperty, Keyframe};
use crate::editor::Editor;
use editor_core::color_keyframes::ColorParameter;
use editor_core::graphics::GraphicParameter;
use editor_core::masks::{Mask, MaskParameter};
use editor_core::{Clip, EditError, Easing, GraphicError, Id, Project, Time};
use egui::{Color32, Pos2, Sense, Stroke, Vec2};

/// Which value the controls animate.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Target {
    /// One of the clip's own settings (scale, position, rotation, opacity, volume).
    Property(ClipProperty),
    /// A setting of one of the clip's effects.
    Effect { effect: Id, key: &'static str },
    /// A number of one of a graphic's shapes (graphics_inspector.rs).
    Shape { shape: Id, parameter: GraphicParameter },
    /// A number of the clip's colour (the Color panel).
    Color(ColorParameter),
    /// A number of one of the clip's masks.
    Mask { mask: Id, parameter: MaskParameter },
}

fn mask_of(clip: &Clip, mask: Id) -> Option<Mask> { clip.mask_list().into_iter().flatten().find(|m| m.id == mask) }

fn graphic_error(e: GraphicError) -> EditError { match e { GraphicError::Edit(x) => x, _ => EditError::NoSuchClip } }

fn shape_of(clip: &Clip, shape: Id) -> Option<&editor_core::graphics::GraphicShape> {
    clip.graphic.as_ref()?.shapes.iter().find(|s| s.id == shape)
}

impl Target {
    /// The same setting as the core's keyframe edits name it (`copy_keyframes`, `paste_keyframes`).
    pub fn property(self) -> crate::editor::looks::KeyframedProperty {
        use crate::editor::looks::KeyframedProperty as P;
        match self {
            Target::Property(property) => P::Clip { property },
            Target::Effect { effect, key } => P::Effect { id: effect, parameter: key.to_string() },
            Target::Shape { shape, parameter } => P::Shape { id: shape, parameter },
            Target::Color(parameter) => P::Color { parameter },
            Target::Mask { mask, parameter } => P::Mask { id: mask, parameter },
        }
    }

    pub fn keys(self, clip: &Clip) -> Vec<Keyframe> {
        match self {
            Target::Property(p) => looks::clip_keys(clip, p),
            Target::Effect { effect, key } => looks::effects(clip).into_iter().flatten().find(|e| e.id == effect)
                .map(|e| e.keys(key).to_vec()).unwrap_or_default(),
            Target::Shape { shape, parameter } => shape_of(clip, shape).and_then(|s| s.parameters.get(parameter.key())).map(|a| a.keyframes.clone()).unwrap_or_default(),
            Target::Color(p) => clip.color_adjustment().keyframes.get(&p).cloned().unwrap_or_default(),
            Target::Mask { mask, parameter } => mask_of(clip, mask).map(|m| m.get(parameter).keyframes.clone()).unwrap_or_default(),
        }
    }

    /// The value at a timeline time, as the model keeps it (scale 1 is 100%).
    pub fn value(self, clip: &Clip, time: Time) -> f64 {
        match self {
            Target::Property(p) => looks::clip_value(clip, p, time),
            Target::Effect { effect, key } => looks::effects(clip).into_iter().flatten().find(|e| e.id == effect)
                .map(|e| e.value(key, clip.source_time(time))).unwrap_or(0.0),
            Target::Shape { shape, parameter } => shape_of(clip, shape).map_or(parameter.default_value(), |s| s.value(parameter, clip.source_time(time))),
            Target::Color(p) => clip.color_adjustment().value_of(p, clip.source_time(time)),
            Target::Mask { mask, parameter } => mask_of(clip, mask).map_or(parameter.default_value(), |m| m.value(parameter, clip.source_time(time))),
        }
    }

    /// The values a keyframe can hold, as the model keeps them.
    pub fn range(self, clip: &Clip) -> (f64, f64) {
        match self {
            Target::Property(p) => p.range(),
            Target::Effect { effect, key } => looks::effects(clip).into_iter().flatten().find(|e| e.id == effect)
                .and_then(|e| e.info().and_then(|k| k.param(key))).map_or((0.0, 1.0), |p| (p.min, p.max)),
            Target::Shape { parameter, .. } => parameter.range(),
            Target::Color(p) => p.range(),
            Target::Mask { parameter, .. } => parameter.range(),
        }
    }

    /// The value with no keyframes, which the graph draws flat.
    pub fn plain_value(self, clip: &Clip) -> f64 {
        match self {
            Target::Property(p) => looks::static_value(clip, p),
            Target::Effect { .. } => self.value(clip, clip.start),
            Target::Shape { shape, parameter } => shape_of(clip, shape).and_then(|s| s.parameters.get(parameter.key())).map_or(parameter.default_value(), |a| a.value),
            Target::Color(p) => p.value(&clip.color_adjustment()),
            Target::Mask { mask, parameter } => mask_of(clip, mask).map_or(parameter.default_value(), |m| m.get(parameter).value),
        }
    }

    /// How many shown units one model unit is: Effect Controls shows scale, position, opacity and volume in percent.
    pub fn display_factor(self) -> f64 {
        match self {
            Target::Property(ClipProperty::Rotation) | Target::Effect { .. } | Target::Shape { parameter: GraphicParameter::Rotation, .. }
            | Target::Color(_) | Target::Mask { parameter: MaskParameter::Rotation | MaskParameter::Feather, .. } => 1.0,
            Target::Mask { .. } => 100.0,
            Target::Shape { .. } => 100.0,
            Target::Property(_) => 100.0,
        }
    }
}

/// The change that gives the keyframe at a timeline time another easing (nothing when there is none there).
pub fn easing_change(target: Target, clip_id: Id, at: Time, easing: Easing) -> impl FnOnce(&mut Project) -> Result<(), EditError> {
    move |p| match target {
        Target::Property(prop) => looks::set_keyframe_easing(p, prop, clip_id, at, easing),
        Target::Effect { effect, key } => looks::set_effect_keyframe_easing(p, easing, key, effect, clip_id, at),
        Target::Shape { shape, parameter } => p.set_shape_keyframe_easing(easing, parameter, shape, clip_id, at).map_err(graphic_error),
        Target::Color(c) => p.set_color_keyframe_easing(c, easing, clip_id, at),
        Target::Mask { mask, parameter } => p.set_mask_keyframe_easing(easing, parameter, mask, clip_id, at),
    }
}

/// Whether the value is animated and the playhead is outside the clip: then it can't be changed (there is no
/// moment of the clip to put a keyframe at).
pub fn locked_out(editor: &Editor, clip: &Clip, target: Target) -> bool {
    let now = editor.project().settings.frame_rate.snap(editor.playhead());
    !target.keys(clip).is_empty() && !(clip.start <= now && now <= clip.end())
}

/// ◀ ◆ ▶ for one value, in a row. `name` is the value's name for tooltips and screen readers.
pub fn controls(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, target: Target, name: &str) {
    let rate = editor.project().settings.frame_rate;
    let now = rate.snap(editor.playhead());
    let keys = target.keys(clip);
    let near = looks::neighbours(editor.project(), clip, &keys, now);
    let inside = clip.start <= now && now <= clip.end();
    let size = theme::CONTROL - 4.0;
    ui.spacing_mut().item_spacing.x = 0.0;

    if arrow(ui, icons::LEFT, &format!("Previous {name} keyframe"), near.previous.is_some(), size).clicked() {
        if let Some(t) = near.previous { editor.pause(); editor.seek(t); }
    }
    let filled = near.current.is_some();
    let label = format!("{} {name} keyframe", if filled { "Remove" } else { "Add" });
    let r = diamond(ui, filled, !keys.is_empty(), inside, size, &label);
    if r.clicked() { toggle(editor, clip, target, now, filled, keys.is_empty()); }
    r.context_menu(|ui| {
        ui.set_min_width(170.0);
        if let Some(current) = near.current {
            ui.label(egui::RichText::new("Easing from this keyframe").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            for easing in Easing::PRESETS {
                let on = current.easing == easing;
                let caption = format!("{}  {}", if on { icons::CHECK } else { "    " }, easing.title());
                if ui.button(caption).clicked() {
                    set_easing(editor, clip, target, now, easing);
                    ui.close();
                }
            }
            if matches!(current.easing, Easing::CubicBezier { .. }) {
                ui.label(egui::RichText::new(format!("{}  Custom (made on the iPad)", icons::CHECK)).color(theme::TEXT_DIM));
            }
            ui.separator();
        } else if !keys.is_empty() {
            ui.label(egui::RichText::new("Move the playhead onto a keyframe to change its easing.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.separator();
        }
        if ui.add_enabled(!keys.is_empty(), egui::Button::new(format!("{}  Clear {name} keyframes", icons::TRASH))).clicked() {
            clear(editor, clip, target, now);
            ui.close();
        }
    });
    if arrow(ui, icons::RIGHT, &format!("Next {name} keyframe"), near.next.is_some(), size).clicked() {
        if let Some(t) = near.next { editor.pause(); editor.seek(t); }
    }
    curve_editor::button(ui, editor, clip, target, name, size);
    value_graph::toggle(ui, clip, target, name, size);
}

fn arrow(ui: &mut egui::Ui, icon: &str, label: &str, enabled: bool, size: f32) -> egui::Response {
    let b = egui::Button::new(egui::RichText::new(icon).size(theme::ICON_SIZE - 1.0)).frame_when_inactive(false)
        .min_size(egui::vec2(size, size));
    let r = ui.add_enabled(enabled, b);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// The keyframe button: a diamond, filled at a keyframe, its outline accent-coloured while the value is animated.
fn diamond(ui: &mut egui::Ui, filled: bool, animated: bool, enabled: bool, size: f32, label: &str) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(Vec2::splat(size), if enabled { Sense::click() } else { Sense::hover() });
    let hovered = enabled && r.hovered();
    if hovered { ui.painter().rect_filled(rect, theme::RADIUS, theme::HOVER); }
    let colour = if !enabled { theme::TEXT_DIM.gamma_multiply(0.5) } else if animated || hovered { theme::ACCENT } else { *theme::TEXT_DIM };
    let points = diamond_points(rect.center(), size * 0.27);
    let fill = if filled { colour } else { Color32::TRANSPARENT };
    ui.painter().add(egui::Shape::convex_polygon(points, fill, Stroke::new(1.3_f32, colour)));
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, filled, label));
    let tip = format!("{label} at the playhead. Right-click for easing.");
    if enabled { r.on_hover_text(tip) } else { r.on_hover_text("Move the playhead into the clip to add a keyframe") }
}

/// Premiere's stopwatch in front of a value's name: blue while the value is animated. Click it on a value that
/// isn't animated to start (a keyframe at the playhead), on one that is to stop (its keyframes go).
pub fn stopwatch(ui: &mut egui::Ui, rect: egui::Rect, editor: &mut Editor, clip: &Clip, target: Target, name: &str) {
    let now = editor.project().settings.frame_rate.snap(editor.playhead());
    let keys = target.keys(clip);
    let animated = !keys.is_empty();
    let inside = clip.start <= now && now <= clip.end();
    let enabled = animated || inside;
    let r = ui.interact(rect, egui::Id::new(("stopwatch", clip.id, target)), if enabled { Sense::click() } else { Sense::hover() });
    let colour = if animated { theme::ACCENT } else if enabled && r.hovered() { *theme::TEXT } else { *theme::TEXT_DIM };
    paint_stopwatch(ui.painter(), rect.center(), colour);
    let label = if animated { format!("Stop animating {name}") } else { format!("Animate {name}") };
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, enabled, animated, &label));
    let tip = if animated { format!("{label}: its keyframes go") } else if inside { format!("{label}: a keyframe at the playhead") } else { "Move the playhead into the clip to animate it".to_string() };
    if r.on_hover_text(tip).clicked() {
        if animated { clear(editor, clip, target, now); } else { toggle(editor, clip, target, now, false, true); }
    }
}

/// A small stopwatch: a ring, the button on top, a hand.
pub fn paint_stopwatch(p: &egui::Painter, c: Pos2, colour: Color32) {
    let stroke = Stroke::new(1.2_f32, colour);
    let centre = c + egui::vec2(0.0, 1.0);
    p.circle_stroke(centre, 5.0, stroke);
    p.line_segment([centre + egui::vec2(-1.5, -7.0), centre + egui::vec2(1.5, -7.0)], stroke);
    p.line_segment([centre + egui::vec2(0.0, -7.0), centre + egui::vec2(0.0, -5.0)], stroke);
    p.line_segment([centre, centre + egui::vec2(2.0, -2.5)], stroke);
}

/// One value's keyframes in Effect Controls' small timeline: shapes at their times, filled where the playhead is.
pub fn paint_lane(p: &egui::Painter, clip: &Clip, target: Target, x: egui::Rangef, y: f32, now: Time) {
    let span = (clip.end() - clip.start).as_seconds().max(1e-6);
    for k in target.keys(clip) {
        let Some(t) = clip.key_position(&k) else { continue };
        let at = x.min + ((t - clip.start).as_seconds() / span) as f32 * x.span();
        let filled = t == now;
        let fill = if filled { theme::ACCENT } else { *theme::TEXT_DIM };
        paint_key(p, egui::pos2(at, y), 4.5, KeyShape::of(k.easing), fill, Stroke::new(1.0_f32, Color32::from_black_alpha(160)));
    }
}

/// The four corners of a diamond around `c`, `r` from it.
pub fn diamond_points(c: Pos2, r: f32) -> Vec<Pos2> {
    vec![egui::pos2(c.x, c.y - r), egui::pos2(c.x + r, c.y), egui::pos2(c.x, c.y + r), egui::pos2(c.x - r, c.y)]
}

/// The diamond pressed: removes the keyframe at the playhead, or adds one with the value there now.
fn toggle(editor: &mut Editor, clip: &Clip, target: Target, now: Time, filled: bool, first: bool) {
    editor.pause();
    let value = target.value(clip, now);
    let id = clip.id;
    let name = if filled { "Remove keyframe" } else { "Add keyframe" };
    editor.edit(name, |p| match target {
        Target::Property(prop) if filled => looks::remove_keyframe(p, prop, id, now),
        Target::Property(prop) => looks::set_keyframe(p, prop, id, now, value, Easing::Linear),
        Target::Effect { effect, key } if filled => looks::remove_effect_keyframe(p, key, effect, id, now),
        Target::Effect { effect, key } if first => looks::set_effect_keyframing(p, true, key, effect, id, now),
        Target::Effect { effect, key } => looks::set_effect_parameter(p, key, effect, id, value, Some(now)),
        Target::Shape { shape, parameter } if filled => p.remove_shape_keyframe(parameter, shape, id, now).map_err(graphic_error),
        Target::Shape { shape, parameter } if first => p.set_shape_keyframing(true, parameter, shape, id, now).map_err(graphic_error),
        Target::Shape { shape, parameter } => p.set_shape_parameter(parameter, shape, id, value, Some(now)).map_err(graphic_error),
        Target::Color(c) if filled => p.remove_color_keyframe(c, id, now),
        Target::Color(c) if first => p.set_color_keyframing(c, true, id, now),
        Target::Color(c) => p.set_color_value(c, value, id, Some(now)),
        Target::Mask { mask, parameter } if filled => p.remove_mask_keyframe(parameter, mask, id, now),
        Target::Mask { mask, parameter } => p.set_mask_keyframe(parameter, mask, id, now, value, Easing::Linear),
    });
}

fn set_easing(editor: &mut Editor, clip: &Clip, target: Target, now: Time, easing: Easing) {
    editor.pause();
    editor.edit("Keyframe easing", easing_change(target, clip.id, now, easing));
}

/// No more animation: a clip setting goes back to its plain value, an effect setting keeps its value at the
/// playhead (as on the iPad).
fn clear(editor: &mut Editor, clip: &Clip, target: Target, now: Time) {
    editor.pause();
    let id = clip.id;
    editor.edit("Clear keyframes", |p| match target {
        Target::Property(prop) => looks::clear_keyframes(p, prop, id),
        Target::Effect { effect, key } => looks::set_effect_keyframing(p, false, key, effect, id, now),
        Target::Shape { shape, parameter } => p.set_shape_keyframing(false, parameter, shape, id, now).map_err(graphic_error),
        Target::Color(c) => p.set_color_keyframing(c, false, id, now),
        Target::Mask { mask, parameter } => {
            // As an effect setting: it keeps the value it has at the playhead.
            let v = target.value(clip, now.clamped(clip.start, clip.end()));
            p.clear_mask_keyframes(parameter, mask, id)?;
            p.set_mask_parameter(parameter, mask, id, v, None)
        }
    });
}

// MARK: Keyframes drawn by their easing

/// How a keyframe is drawn, by how the value goes on from it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyShape {
    /// A diamond.
    Linear,
    /// A diamond with a flat back: the value stays, then jumps.
    Hold,
    /// An hourglass: a named ease.
    Eased,
    /// A circle: a curve with handles of its own.
    Custom,
}

impl KeyShape {
    pub fn of(easing: Easing) -> KeyShape {
        match easing {
            Easing::Linear => KeyShape::Linear,
            Easing::Hold => KeyShape::Hold,
            Easing::EaseIn | Easing::EaseOut | Easing::EaseInOut => KeyShape::Eased,
            Easing::CubicBezier { .. } => KeyShape::Custom,
        }
    }
}

/// Draws a keyframe `r` from its centre `c` in the shape of its easing.
pub fn paint_key(p: &egui::Painter, c: Pos2, r: f32, shape: KeyShape, fill: Color32, stroke: Stroke) {
    use egui::{pos2, Shape};
    match shape {
        KeyShape::Linear => { p.add(Shape::convex_polygon(diamond_points(c, r), fill, stroke)); }
        KeyShape::Hold => {
            let w = r * 0.8;
            let points = vec![pos2(c.x, c.y - r), pos2(c.x + w, c.y - r), pos2(c.x + w, c.y + r), pos2(c.x, c.y + r), pos2(c.x - r, c.y)];
            p.add(Shape::convex_polygon(points, fill, stroke));
        }
        KeyShape::Eased => {
            let w = r * 0.8;
            let (a, b, d, e) = (pos2(c.x - w, c.y - r), pos2(c.x + w, c.y - r), pos2(c.x + w, c.y + r), pos2(c.x - w, c.y + r));
            p.add(Shape::convex_polygon(vec![a, b, c], fill, Stroke::NONE));
            p.add(Shape::convex_polygon(vec![c, d, e], fill, Stroke::NONE));
            p.add(Shape::closed_line(vec![a, b, c, d, e, c], stroke));
        }
        KeyShape::Custom => { p.circle(c, r * 0.82, fill, stroke); }
    }
}

/// Every keyframe of a clip (its settings, effects and masks) where it is on the timeline, with the shape to draw
/// it in, in order. Several at one time with different easings are drawn as a plain diamond.
pub fn timeline_marks(clip: &Clip) -> Vec<(Time, KeyShape)> {
    let keys = looks::all_keyframes(clip);
    let mut marks: Vec<(Time, KeyShape)> = keys.iter()
        .filter_map(|k| looks::key_position(k, clip).map(|t| (t, KeyShape::of(k.easing)))).collect();
    marks.sort_by_key(|m| m.0);
    let mut merged: Vec<(Time, KeyShape)> = Vec::with_capacity(marks.len());
    for (t, shape) in marks {
        match merged.last_mut() {
            Some(last) if last.0 == t => if last.1 != shape { last.1 = KeyShape::Linear },
            _ => merged.push((t, shape)),
        }
    }
    merged
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shapes_follow_the_easing() {
        assert_eq!(KeyShape::of(Easing::Linear), KeyShape::Linear);
        assert_eq!(KeyShape::of(Easing::Hold), KeyShape::Hold);
        for e in [Easing::EaseIn, Easing::EaseOut, Easing::EaseInOut] { assert_eq!(KeyShape::of(e), KeyShape::Eased); }
        assert_eq!(KeyShape::of(Easing::CubicBezier { x1: 0.2, y1: 1.5, x2: 0.4, y2: 1.0 }), KeyShape::Custom);
    }
}
