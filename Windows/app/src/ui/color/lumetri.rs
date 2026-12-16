//! Lumetri's Basic tone (highlights, shadows, whites, blacks), the Creative section's adjustments (vibrance, faded
//! film, sharpen, the shadow and highlight tints) and the grade's vignette, plus the switch that turns each part of
//! the grade off without losing its settings. All are fields of the clip's grade (ColorGrade.swift,
//! LumetriTone.swift): one undo step per change, one per drag. They can't be animated; the vignette effect below the
//! grade's vignette can.

use super::model::{ColorAdjustment, GradeSection};
use super::{commit, dragging, slider, theme, wheels};
use crate::editor::Editor;
use editor_core::Id;
use egui::{Color32, RichText, Sense, Stroke};

/// "On" for one part of the grade: off keeps its settings but doesn't draw them.
pub fn switch(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, section: GradeSection, name: &str) {
    let mut on = color.grade.is_on(section);
    let r = ui.checkbox(&mut on, "On").on_hover_text(format!("Turn {name} off to compare; its settings are kept"));
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, format!("{name} on")));
    if r.changed() {
        let mut next = color.clone();
        next.grade.off.retain(|s| *s != section);
        if !on { next.grade.off.push(section); }
        commit(editor, id, &format!("Turn {name} {}", if on { "on" } else { "off" }), &next);
    }
}

fn reset_button(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, set: bool, name: &str, reset: impl Fn(&mut ColorAdjustment)) {
    if ui.add_enabled(set, egui::Button::new("Reset").small()).on_hover_text(format!("Reset {name}")).clicked() {
        let mut next = color.clone();
        reset(&mut next);
        commit(editor, id, &format!("Reset {name}"), &next);
    }
}

fn heading(ui: &mut egui::Ui, text: &str) {
    ui.add_space(4.0);
    ui.label(RichText::new(text).font(theme::bold(12.5)).color(theme::TEXT_DIM));
}

fn signed(v: f64) -> String { format!("{v:+.2}") }

/// Highlights, shadows, whites and blacks, under the basic correction.
pub fn tone(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    ui.horizontal(|ui| {
        heading(ui, "Tone");
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            reset_button(ui, editor, id, color, !color.grade.tone.is_identity(), "tone", |c| c.grade.tone = Default::default());
            switch(ui, editor, id, color, GradeSection::Tone, "tone");
        });
    });
    slider(ui, editor, id, color, "Highlights", color.grade.tone.highlights, -1.0..=1.0, 0.0, signed, |c, v| c.grade.tone.highlights = v);
    slider(ui, editor, id, color, "Shadows", color.grade.tone.shadows, -1.0..=1.0, 0.0, signed, |c, v| c.grade.tone.shadows = v);
    slider(ui, editor, id, color, "Whites", color.grade.tone.whites, -1.0..=1.0, 0.0, signed, |c, v| c.grade.tone.whites = v);
    slider(ui, editor, id, color, "Blacks", color.grade.tone.blacks, -1.0..=1.0, 0.0, signed, |c, v| c.grade.tone.blacks = v);
}

/// Vibrance, faded film, sharpen and the two tints, under the creative look.
pub fn creative(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    let c = color.grade.creative;
    ui.horizontal(|ui| {
        heading(ui, "Adjustments");
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            reset_button(ui, editor, id, color, c != Default::default(), "creative adjustments", |c| c.grade.creative = Default::default());
            switch(ui, editor, id, color, GradeSection::Creative, "creative adjustments");
        });
    });
    slider(ui, editor, id, color, "Vibrance", c.vibrance, -1.0..=1.0, 0.0, signed, |c, v| c.grade.creative.vibrance = v);
    slider(ui, editor, id, color, "Faded film", c.faded_film, 0.0..=1.0, 0.0, super::percent, |c, v| c.grade.creative.faded_film = v);
    slider(ui, editor, id, color, "Sharpen", c.sharpen, -1.0..=1.0, 0.0, signed, |c, v| c.grade.creative.sharpen = v);
    let gap = 12.0;
    let width = ((ui.available_width() - gap) / 2.0).floor().clamp(60.0, 140.0);
    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = gap;
        for tint in [Tint::Shadow, Tint::Highlight] {
            ui.allocate_ui(egui::vec2(width, width + 40.0), |ui| ui.vertical_centered(|ui| tint_wheel(ui, editor, id, color, tint, width)));
        }
    });
    slider(ui, editor, id, color, "Tint balance", c.tint_balance, -1.0..=1.0, 0.0, signed, |c, v| c.grade.creative.tint_balance = v);
}

#[derive(Clone, Copy)]
enum Tint { Shadow, Highlight }

impl Tint {
    fn name(self) -> &'static str { match self { Tint::Shadow => "Shadow tint", Tint::Highlight => "Highlight tint" } }
    fn get(self, c: &ColorAdjustment) -> (f64, f64) {
        let k = &c.grade.creative;
        match self { Tint::Shadow => (k.shadow_tint_hue, k.shadow_tint_amount), Tint::Highlight => (k.highlight_tint_hue, k.highlight_tint_amount) }
    }
    fn set(self, c: &mut ColorAdjustment, hue: f64, amount: f64) {
        let k = &mut c.grade.creative;
        match self {
            Tint::Shadow => { k.shadow_tint_hue = hue; k.shadow_tint_amount = amount; }
            Tint::Highlight => { k.highlight_tint_hue = hue; k.highlight_tint_amount = amount; }
        }
    }
}

/// A tint as a colour wheel: the puck's direction is the hue, its distance from the middle how strong it is.
/// Double-click takes the tint away.
fn tint_wheel(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, tint: Tint, width: f32) {
    let (hue, amount) = tint.get(color);
    let name = tint.name();
    ui.label(RichText::new(name).size(12.5).color(if amount == 0.0 { theme::TEXT_DIM } else { theme::ACCENT }));
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, width), Sense::click_and_drag());
    let centre = rect.center();
    let radius = width / 2.0 - 4.0;
    wheels::draw_wheel(ui.painter(), centre, radius);
    let angle = (hue as f32).to_radians();
    let puck = centre + egui::vec2(angle.cos(), -angle.sin()) * amount as f32 * radius;
    ui.painter().circle(puck, 6.0, Color32::from_black_alpha(170), Stroke::new(2.0_f32, Color32::WHITE));
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, format!("{name}, {} towards {hue:.0}°", super::percent(amount))));
    let r = r.on_hover_text(format!("{name}: drag towards a colour; double-click to take it away"));
    if r.double_clicked() {
        let mut next = color.clone();
        tint.set(&mut next, hue, 0.0);
        commit(editor, id, &format!("Reset {}", name.to_lowercase()), &next);
    }
    dragging(editor, &r, name, |editor| {
        let Some(p) = r.interact_pointer_pos().filter(|_| r.dragged()) else { return };
        let (hue, amount) = wheels::puck_at(centre, radius, p);
        let mut next = color.clone();
        tint.set(&mut next, hue, amount);
        commit(editor, id, name, &next);
    });
    ui.label(RichText::new(super::percent(amount)).monospace().size(11.0).color(theme::TEXT_DIM));
}

/// The grade's vignette: amount, midpoint, roundness and feather.
pub fn vignette(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    let v = color.grade.vignette;
    ui.horizontal(|ui| {
        super::hint(ui, "Darker (or lighter) towards the edges.");
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            reset_button(ui, editor, id, color, v != Default::default(), "vignette", |c| c.grade.vignette = Default::default());
            switch(ui, editor, id, color, GradeSection::Vignette, "vignette");
        });
    });
    let d = editor_core::color::GradeVignette::default();
    slider(ui, editor, id, color, "Amount", v.amount, -1.0..=1.0, d.amount, signed, |c, x| c.grade.vignette.amount = x);
    slider(ui, editor, id, color, "Midpoint", v.midpoint, 0.0..=1.0, d.midpoint, super::percent, |c, x| c.grade.vignette.midpoint = x);
    slider(ui, editor, id, color, "Roundness", v.roundness, -1.0..=1.0, d.roundness, signed, |c, x| c.grade.vignette.roundness = x);
    slider(ui, editor, id, color, "Feather", v.feather, 0.0..=1.0, d.feather, super::percent, |c, x| c.grade.vignette.feather = x);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::FrameServer;
    use editor_core::{MediaKind, TrackKind};

    fn editor() -> Editor {
        let folder = std::env::temp_dir().join(format!("destinova-lumetri-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let p = e.project();
        let video = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
            .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)).map(|c| c.id).unwrap();
        e.selection = Some(video);
        e
    }

    fn color(e: &Editor) -> ColorAdjustment { ColorAdjustment::of(e.selected_clip().unwrap()) }

    fn draw(e: &mut Editor, panel: &mut super::super::ColorPanel, width: f32) {
        let ctx = egui::Context::default();
        crate::ui::theme::apply(&ctx);
        // Every section open, so the new controls are drawn.
        for title in ["Vignette", "HSL secondary"] {
            ctx.data_mut(|d| d.insert_temp(egui::Id::new("color-fold").with(title), true));
        }
        let frames = FrameServer::new();
        let input = egui::RawInput {
            screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(width, 2400.0))), ..Default::default()
        };
        let _ = ctx.run(input, |ctx| { egui::CentralPanel::default().show(ctx, |ui| panel.ui(ui, e, &frames, None)); });
    }

    #[test]
    fn tone_creative_and_vignette_are_one_undo_step_each_and_kept_in_range() {
        let mut e = editor();
        let id = e.selection.unwrap();
        let mut next = color(&e);
        next.grade.tone.shadows = 0.4;
        commit(&mut e, id, "Shadows", &next);
        assert_eq!(e.undo_name(), Some("Shadows"));
        assert_eq!(color(&e).grade.tone.shadows, 0.4);
        // A drag is one step, whatever it passes through; out of range is kept in range.
        e.begin_drag();
        for v in [0.2, 0.9, 3.0] {
            let mut next = color(&e);
            next.grade.creative.faded_film = v;
            commit(&mut e, id, "Faded film", &next);
        }
        e.end_drag("Faded film");
        assert_eq!(color(&e).grade.creative.faded_film, 1.0);
        assert_eq!(e.undo_name(), Some("Faded film"));
        e.undo();
        assert_eq!(color(&e).grade.creative.faded_film, 0.0);
        assert_eq!(color(&e).grade.tone.shadows, 0.4);
        let mut next = color(&e);
        Tint::Highlight.set(&mut next, 200.0, 0.5);
        next.grade.vignette.roundness = -0.5;
        commit(&mut e, id, "Highlight tint", &next);
        let c = color(&e);
        assert_eq!(Tint::Highlight.get(&c), (200.0, 0.5));
        assert_eq!(c.grade.vignette.roundness, -0.5);
    }

    #[test]
    fn a_switched_off_section_keeps_its_settings() {
        let mut e = editor();
        let id = e.selection.unwrap();
        let mut next = color(&e);
        next.grade.vignette.amount = -0.6;
        next.grade.off = vec![GradeSection::Vignette];
        commit(&mut e, id, "Turn vignette off", &next);
        let c = color(&e);
        assert!(!c.grade.is_on(GradeSection::Vignette));
        assert_eq!(c.grade.vignette.amount, -0.6);
        assert_eq!(c.grade.active().vignette.amount, 0.0);
    }

    #[test]
    fn the_panel_draws_with_every_new_control_set() {
        let mut e = editor();
        let id = e.selection.unwrap();
        let mut panel = super::super::ColorPanel::default();
        draw(&mut e, &mut panel, 380.0);
        let mut next = color(&e);
        next.grade.tone.highlights = -0.3;
        next.grade.creative.vibrance = 0.5;
        Tint::Shadow.set(&mut next, 220.0, 0.4);
        next.grade.vignette.amount = -0.5;
        next.grade.off = vec![GradeSection::Curves, GradeSection::Tone];
        commit(&mut e, id, "Look", &next);
        draw(&mut e, &mut panel, 380.0);
        draw(&mut e, &mut panel, 1100.0);
        assert_eq!(color(&e).grade.off, vec![GradeSection::Tone, GradeSection::Curves]);
    }
}
