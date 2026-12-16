//! The lift, gamma and gain colour wheels, side by side: drag a wheel's puck towards a colour (further out is
//! stronger), double-click to centre it; the slider under each is its brightness.

use super::model::{ColorAdjustment, ColorWheel};
use super::{commit, dragging, theme};
use crate::editor::Editor;
use editor_core::Id;
use egui::{Color32, Pos2, Sense, Stroke};

#[derive(Clone, Copy, PartialEq)]
enum Band { Lift, Gamma, Gain }

impl Band {
    const ALL: [Band; 3] = [Band::Lift, Band::Gamma, Band::Gain];
    fn name(self) -> &'static str { match self { Band::Lift => "Lift", Band::Gamma => "Gamma", Band::Gain => "Gain" } }
    fn hint(self) -> &'static str {
        match self {
            Band::Lift => "Lift: the shadows. Drag towards a colour; double-click to centre",
            Band::Gamma => "Gamma: the midtones. Drag towards a colour; double-click to centre",
            Band::Gain => "Gain: the highlights. Drag towards a colour; double-click to centre",
        }
    }
    fn get(self, c: &ColorAdjustment) -> ColorWheel {
        match self { Band::Lift => c.grade.lift, Band::Gamma => c.grade.gamma, Band::Gain => c.grade.gain }
    }
    fn set(self, c: &mut ColorAdjustment, w: ColorWheel) {
        match self { Band::Lift => c.grade.lift = w, Band::Gamma => c.grade.gamma = w, Band::Gain => c.grade.gain = w }
    }
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    let gap = 8.0;
    let width = ((ui.available_width() - 2.0 * gap) / 3.0).floor().clamp(60.0, 160.0);
    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = gap;
        for band in Band::ALL {
            ui.allocate_ui(egui::vec2(width, width + 64.0), |ui| {
                ui.vertical_centered(|ui| one(ui, editor, id, color, band, width));
            });
        }
    });
}

fn one(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, band: Band, width: f32) {
    let wheel = band.get(color);
    ui.label(egui::RichText::new(band.name()).size(12.5).color(if wheel.is_neutral() { *theme::TEXT_DIM } else { theme::ACCENT }));
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, width), Sense::click_and_drag());
    let centre = rect.center();
    let radius = width / 2.0 - 4.0;
    draw_wheel(ui.painter(), centre, radius);
    let (hue, strength) = wheel.puck();
    let angle = (hue as f32).to_radians();
    let puck = centre + egui::vec2(angle.cos(), -angle.sin()) * strength as f32 * radius;
    ui.painter().circle(puck, 6.0, Color32::from_black_alpha(170), Stroke::new(2.0_f32, Color32::WHITE));
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true,
        format!("{} wheel, {} towards {:.0}°", band.name(), super::percent(strength), hue)));
    let r = r.on_hover_text(band.hint());
    let name = band.name();
    if r.double_clicked() {
        let mut next = color.clone();
        band.set(&mut next, ColorWheel { luma: wheel.luma, ..Default::default() });
        commit(editor, id, &format!("Reset {name}"), &next);
    }
    dragging(editor, &r, name, |editor| {
        let Some(p) = r.interact_pointer_pos().filter(|_| r.dragged()) else { return };
        let (hue, strength) = puck_at(centre, radius, p);
        let mut next = color.clone();
        band.set(&mut next, ColorWheel::from_puck(hue, strength, wheel.luma));
        commit(editor, id, name, &next);
    });
    // Brightness of the band.
    let mut luma = wheel.luma;
    let bar = ui.scope(|ui| {
        ui.spacing_mut().slider_width = width - 8.0;
        ui.spacing_mut().interact_size.y = 18.0;
        ui.add(egui::Slider::new(&mut luma, -1.0..=1.0).show_value(false))
    }).inner;
    bar.widget_info(|| egui::WidgetInfo::slider(true, luma, format!("{name} brightness")));
    let bar = bar.on_hover_text(format!("{name} brightness"));
    dragging(editor, &bar, &format!("{name} brightness"), |editor| {
        if bar.changed() {
            let mut next = color.clone();
            band.set(&mut next, ColorWheel { luma, ..wheel });
            commit(editor, id, &format!("{name} brightness"), &next);
        }
    });
    ui.label(egui::RichText::new(format!("{:+.2}", wheel.luma)).monospace().size(11.0).color(theme::TEXT_DIM));
}

/// The hue (degrees, red at the right, going round anticlockwise as on the iPad's wheel) and strength (0 centre,
/// 1 the rim) of a point on a wheel.
pub(super) fn puck_at(centre: Pos2, radius: f32, p: Pos2) -> (f64, f64) {
    let d = p - centre;
    let mut degrees = (-d.y).atan2(d.x).to_degrees() as f64;
    if degrees < 0.0 { degrees += 360.0; }
    (degrees, (d.length() / radius.max(1.0)).min(1.0) as f64)
}

/// The colour circle: hues round the rim, fading to grey in the middle.
pub(super) fn draw_wheel(painter: &egui::Painter, centre: Pos2, radius: f32) {
    let steps = 72;
    let mut mesh = egui::Mesh::default();
    let grey = Color32::from_gray(70);
    mesh.colored_vertex(centre, grey);
    for i in 0..=steps {
        let deg = i as f64 * 360.0 / steps as f64;
        let c = crate::scopes::analysis::hue_color(deg);
        let colour = Color32::from_rgb((c[0] * 200.0) as u8 + 30, (c[1] * 200.0) as u8 + 30, (c[2] * 200.0) as u8 + 30);
        let a = (deg as f32).to_radians();
        mesh.colored_vertex(centre + egui::vec2(a.cos(), -a.sin()) * radius, colour);
        if i > 0 { mesh.add_triangle(0, i, i + 1); }
    }
    painter.add(egui::Shape::mesh(mesh));
    painter.circle_stroke(centre, radius, Stroke::new(1.0_f32, theme::LINE));
    painter.hline(centre.x - 4.0..=centre.x + 4.0, centre.y, Stroke::new(1.0_f32, Color32::from_white_alpha(90)));
    painter.vline(centre.x, centre.y - 4.0..=centre.y + 4.0, Stroke::new(1.0_f32, Color32::from_white_alpha(90)));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_point_on_the_wheel_is_a_hue_and_strength() {
        let c = Pos2::new(100.0, 100.0);
        let (h, s) = puck_at(c, 50.0, Pos2::new(150.0, 100.0));
        assert!((h - 0.0).abs() < 1e-6 && (s - 1.0).abs() < 1e-6);
        // Up is 90°, and past the rim is the rim.
        let (h, s) = puck_at(c, 50.0, Pos2::new(100.0, 0.0));
        assert!((h - 90.0).abs() < 1e-4 && s == 1.0);
        let (h, s) = puck_at(c, 50.0, Pos2::new(100.0, 125.0));
        assert!((h - 270.0).abs() < 1e-4 && (s - 0.5).abs() < 1e-6);
        // The puck drawn where the wheel puts it comes back to the same place.
        let w = ColorWheel::from_puck(200.0, 0.6, 0.0);
        let (hue, strength) = w.puck();
        assert!((hue - 200.0).abs() < 1e-6 && (strength - 0.6).abs() < 1e-9);
    }
}
