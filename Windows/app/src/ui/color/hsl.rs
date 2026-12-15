//! The HSL secondary: pick a range of colours by hue, saturation and brightness, then change only those (skin
//! warmer, a sky bluer). "Show mask" shows what is picked, in colour, and the rest grey; it shows in exports too.

use super::model::{ColorAdjustment, HslSecondary};
use super::{commit, hint, slider, theme};
use crate::editor::Editor;
use editor_core::Id;
use egui::RichText;

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    let key = color.grade.secondary.unwrap_or_default();
    let deg = |v: f64| format!("{v:.0}°");
    let pct = super::percent;
    // Every change makes the secondary if the clip has none yet.
    let set = |f: fn(&mut HslSecondary, f64)| move |c: &mut ColorAdjustment, v: f64| {
        let mut s = c.grade.secondary.unwrap_or_default();
        f(&mut s, v);
        c.grade.secondary = Some(s);
    };
    let toggle = |ui: &mut egui::Ui, editor: &mut Editor, on: bool, text: &str, f: fn(&mut HslSecondary, bool)| {
        let mut v = on;
        if ui.checkbox(&mut v, text).changed() {
            let mut next = color.clone();
            let mut s = next.grade.secondary.unwrap_or_default();
            f(&mut s, v);
            next.grade.secondary = Some(s);
            commit(editor, id, text, &next);
        }
    };
    ui.horizontal_wrapped(|ui| {
        toggle(ui, editor, key.show_mask, "Show mask", |s, v| s.show_mask = v);
        toggle(ui, editor, key.invert, "Invert", |s, v| s.invert = v);
    });
    if key.show_mask {
        ui.label(RichText::new("The picked colours stay in colour. Hide the mask before exporting.").color(theme::AMBER).size(12.0));
    }
    super::widgets::section(ui, "Pick colours");
    slider(ui, editor, id, color, "Hue", key.hue, 0.0..=359.0, 30.0, deg, set(|s, v| s.hue = v));
    slider(ui, editor, id, color, "Hue range", key.hue_range, 0.0..=180.0, 25.0, deg, set(|s, v| s.hue_range = v));
    slider(ui, editor, id, color, "Hue softness", key.hue_softness, 0.0..=180.0, 20.0, deg, set(|s, v| s.hue_softness = v));
    // The minimum stays below the maximum, as on the iPad.
    slider(ui, editor, id, color, "Saturation minimum", key.saturation_low, 0.0..=1.0, 0.1, pct, set(|s, v| s.saturation_low = v.min(s.saturation_high)));
    slider(ui, editor, id, color, "Saturation maximum", key.saturation_high, 0.0..=1.0, 1.0, pct, set(|s, v| s.saturation_high = v.max(s.saturation_low)));
    slider(ui, editor, id, color, "Saturation softness", key.saturation_softness, 0.0..=1.0, 0.1, pct, set(|s, v| s.saturation_softness = v));
    slider(ui, editor, id, color, "Luma minimum", key.luma_low, 0.0..=1.0, 0.0, pct, set(|s, v| s.luma_low = v.min(s.luma_high)));
    slider(ui, editor, id, color, "Luma maximum", key.luma_high, 0.0..=1.0, 1.0, pct, set(|s, v| s.luma_high = v.max(s.luma_low)));
    slider(ui, editor, id, color, "Luma softness", key.luma_softness, 0.0..=1.0, 0.1, pct, set(|s, v| s.luma_softness = v));
    super::widgets::section(ui, "Change them");
    slider(ui, editor, id, color, "Hue shift", key.hue_shift, -180.0..=180.0, 0.0, deg, set(|s, v| s.hue_shift = v));
    slider(ui, editor, id, color, "Saturation scale", key.saturation, 0.0..=2.0, 1.0, pct, set(|s, v| s.saturation = v));
    slider(ui, editor, id, color, "Brightness", key.brightness, -1.0..=1.0, 0.0, |v| format!("{v:+.2}"), set(|s, v| s.brightness = v));
    if color.grade.secondary.is_none() { hint(ui, "Nothing is picked until a value changes."); }
    let reset = ui.add_enabled(color.grade.secondary.is_some(), egui::Button::new("Reset HSL").small());
    if reset.clicked() {
        let mut next = color.clone();
        next.grade.secondary = None;
        commit(editor, id, "Reset HSL", &next);
    }
}
