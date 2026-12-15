//! The keyframe controls beside each value that can be animated in Effect Controls, as on the iPad
//! (KeyframeControls.swift): ◀ jumps to the previous keyframe, the diamond adds a keyframe at the playhead (filled
//! when there is one there, and then removes it), ▶ jumps to the next one. A right-click on the diamond chooses how
//! the value goes on from that keyframe (its easing) or clears the value's keyframes. Each change is one undo step.

use super::{icons, theme};
use crate::editor::looks::{self, ClipProperty, Keyframe};
use crate::editor::Editor;
use editor_core::{Clip, Easing, Id, Time};
use egui::{Color32, Pos2, Sense, Stroke, Vec2};

/// Which value the controls animate.
#[derive(Clone, Copy, Debug)]
pub enum Target {
    /// One of the clip's own settings (scale, position, rotation, opacity, volume).
    Property(ClipProperty),
    /// A setting of one of the clip's effects.
    Effect { effect: Id, key: &'static str },
}

impl Target {
    pub fn keys(self, clip: &Clip) -> Vec<Keyframe> {
        match self {
            Target::Property(p) => looks::clip_keys(clip, p),
            Target::Effect { effect, key } => looks::effects(clip).into_iter().flatten().find(|e| e.id == effect)
                .map(|e| e.keys(key).to_vec()).unwrap_or_default(),
        }
    }

    /// The value at a timeline time, as the model keeps it (scale 1 is 100%).
    pub fn value(self, clip: &Clip, time: Time) -> f64 {
        match self {
            Target::Property(p) => looks::clip_value(clip, p, time),
            Target::Effect { effect, key } => looks::effects(clip).into_iter().flatten().find(|e| e.id == effect)
                .map(|e| e.value(key, clip.source_time(time))).unwrap_or(0.0),
        }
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
    let colour = if !enabled { theme::TEXT_DIM.gamma_multiply(0.5) } else if animated || hovered { theme::ACCENT } else { theme::TEXT_DIM };
    let points = diamond_points(rect.center(), size * 0.27);
    let fill = if filled { colour } else { Color32::TRANSPARENT };
    ui.painter().add(egui::Shape::convex_polygon(points, fill, Stroke::new(1.3_f32, colour)));
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, filled, label));
    let tip = format!("{label} at the playhead. Right-click for easing.");
    if enabled { r.on_hover_text(tip) } else { r.on_hover_text("Move the playhead into the clip to add a keyframe") }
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
    });
}

fn set_easing(editor: &mut Editor, clip: &Clip, target: Target, now: Time, easing: Easing) {
    editor.pause();
    let id = clip.id;
    editor.edit("Keyframe easing", |p| match target {
        Target::Property(prop) => looks::set_keyframe_easing(p, prop, id, now, easing),
        Target::Effect { effect, key } => looks::set_effect_keyframe_easing(p, easing, key, effect, id, now),
    });
}

/// No more animation: a clip setting goes back to its plain value, an effect setting keeps its value at the
/// playhead (as on the iPad).
fn clear(editor: &mut Editor, clip: &Clip, target: Target, now: Time) {
    editor.pause();
    let id = clip.id;
    editor.edit("Clear keyframes", |p| match target {
        Target::Property(prop) => looks::clear_keyframes(p, prop, id),
        Target::Effect { effect, key } => looks::set_effect_keyframing(p, false, key, effect, id, now),
    });
}
