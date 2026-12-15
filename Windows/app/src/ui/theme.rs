//! The look: near-black panels and one accent colour, like a modern professional editor. Dark only.

use egui::{Color32, CornerRadius, FontFamily, FontId, Stroke, TextStyle};

pub const ACCENT: Color32 = Color32::from_rgb(76, 141, 255);
pub const ACCENT_DIM: Color32 = Color32::from_rgb(40, 74, 140);
pub const BG: Color32 = Color32::from_rgb(14, 14, 16);
pub const PANEL: Color32 = Color32::from_rgb(22, 22, 25);
pub const RAISED: Color32 = Color32::from_rgb(32, 32, 37);
pub const LINE: Color32 = Color32::from_rgb(44, 44, 50);
pub const TEXT: Color32 = Color32::from_rgb(222, 222, 228);
pub const TEXT_DIM: Color32 = Color32::from_rgb(140, 140, 150);
pub const DANGER: Color32 = Color32::from_rgb(230, 80, 70);
pub const PLAYHEAD: Color32 = Color32::from_rgb(255, 72, 72);
/// What is behind everything, before the first panel is drawn.
pub const CLEAR: [f32; 4] = [14.0 / 255.0, 14.0 / 255.0, 16.0 / 255.0, 1.0];

/// The height of buttons people tap or click often (toolbars, transport, the projects list): a finger on a touch
/// screen can hit them.
pub const TOUCH: f32 = 44.0;

pub fn apply(ctx: &egui::Context) {
    ctx.set_theme(egui::Theme::Dark);
    // Ctrl and plus/minus zoom the timeline here, not the whole window.
    ctx.options_mut(|o| o.zoom_with_keyboard = false);
    ctx.style_mut_of(egui::Theme::Dark, |style| {
        let v = &mut style.visuals;
        v.dark_mode = true;
        v.override_text_color = Some(TEXT);
        v.panel_fill = PANEL;
        v.window_fill = RAISED;
        v.extreme_bg_color = BG;
        v.faint_bg_color = Color32::from_rgb(26, 26, 30);
        v.code_bg_color = BG;
        v.window_stroke = Stroke::new(1.0_f32, LINE);
        v.window_corner_radius = CornerRadius::same(10);
        v.menu_corner_radius = CornerRadius::same(8);
        v.selection.bg_fill = ACCENT_DIM;
        v.selection.stroke = Stroke::new(1.0_f32, ACCENT);
        v.hyperlink_color = ACCENT;
        v.slider_trailing_fill = true;
        v.handle_shape = egui::style::HandleShape::Circle;
        let radius = CornerRadius::same(6);
        let w = &mut v.widgets;
        w.noninteractive.bg_fill = PANEL;
        w.noninteractive.weak_bg_fill = PANEL;
        w.noninteractive.bg_stroke = Stroke::new(1.0_f32, LINE);
        w.noninteractive.fg_stroke = Stroke::new(1.0_f32, TEXT_DIM);
        w.inactive.bg_fill = RAISED;
        w.inactive.weak_bg_fill = RAISED;
        w.inactive.bg_stroke = Stroke::NONE;
        w.inactive.fg_stroke = Stroke::new(1.0_f32, TEXT);
        w.hovered.bg_fill = Color32::from_rgb(46, 46, 54);
        w.hovered.weak_bg_fill = Color32::from_rgb(46, 46, 54);
        w.hovered.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(70, 70, 80));
        w.hovered.fg_stroke = Stroke::new(1.5_f32, Color32::WHITE);
        w.active.bg_fill = ACCENT_DIM;
        w.active.weak_bg_fill = ACCENT_DIM;
        w.active.bg_stroke = Stroke::new(1.0_f32, ACCENT);
        w.active.fg_stroke = Stroke::new(1.5_f32, Color32::WHITE);
        w.open.bg_fill = RAISED;
        w.open.weak_bg_fill = RAISED;
        for state in [&mut w.noninteractive, &mut w.inactive, &mut w.hovered, &mut w.active, &mut w.open] {
            state.corner_radius = radius;
        }
        let s = &mut style.spacing;
        s.item_spacing = egui::vec2(8.0, 6.0);
        s.button_padding = egui::vec2(10.0, 5.0);
        s.interact_size.y = 28.0;
        s.slider_width = 150.0;
        style.text_styles = [
            (TextStyle::Heading, FontId::new(20.0, FontFamily::Proportional)),
            (TextStyle::Body, FontId::new(14.0, FontFamily::Proportional)),
            (TextStyle::Button, FontId::new(14.0, FontFamily::Proportional)),
            (TextStyle::Small, FontId::new(11.0, FontFamily::Proportional)),
            (TextStyle::Monospace, FontId::new(14.0, FontFamily::Monospace)),
        ]
        .into();
    });
}
