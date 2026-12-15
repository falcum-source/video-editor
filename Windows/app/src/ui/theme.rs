//! The look, the same as the iPad app: a deep navy background, panels as rounded cards with a thin border, a light
//! blue accent, amber for markers, transitions and fades. Dark only. Also the fonts: Segoe UI and Cascadia Mono on
//! Windows, and the Lucide line icons (bundled, `assets/fonts/lucide.ttf`, ISC licence beside it).

use egui::{Color32, CornerRadius, FontData, FontDefinitions, FontFamily, FontId, Stroke, TextStyle};
use std::sync::Arc;

/// Behind everything, and the gaps between the panels.
pub const BG: Color32 = Color32::from_rgb(15, 18, 24);
/// The panels (cards).
pub const PANEL: Color32 = Color32::from_rgb(23, 27, 36);
/// Cards inside a panel, buttons.
pub const RAISED: Color32 = Color32::from_rgb(30, 35, 46);
pub const HOVER: Color32 = Color32::from_rgb(40, 46, 60);
/// Borders and dividing lines.
pub const LINE: Color32 = Color32::from_rgb(42, 48, 64);
pub const TEXT: Color32 = Color32::from_rgb(228, 231, 238);
pub const TEXT_DIM: Color32 = Color32::from_rgb(150, 157, 171);
/// Active tabs, highlighted values, timecodes.
pub const ACCENT: Color32 = Color32::from_rgb(140, 200, 255);
/// A filled accent button (dark text on it).
pub const ACCENT_FILL: Color32 = Color32::from_rgb(168, 212, 255);
/// The fill of something chosen or highlighted.
pub const ACCENT_DIM: Color32 = Color32::from_rgb(31, 58, 92);
pub const AMBER: Color32 = Color32::from_rgb(245, 181, 68);
pub const DANGER: Color32 = Color32::from_rgb(240, 96, 86);
pub const PLAYHEAD: Color32 = Color32::from_rgb(77, 163, 240);
/// The black around the picture.
pub const MONITOR: Color32 = Color32::from_rgb(10, 12, 16);
pub const CLEAR: [f32; 4] = [15.0 / 255.0, 18.0 / 255.0, 24.0 / 255.0, 1.0];

/// The height of buttons people click often: a finger on a touch screen can hit them.
pub const TOUCH: f32 = 44.0;
/// A smaller button height, for rows of tools inside panels.
pub const ROW: f32 = 36.0;
/// The space between the panels.
pub const GAP: f32 = 6.0;
pub const RADIUS: u8 = 6;

/// The family of the semi-bold font (headings); the normal font where there is none.
pub fn bold(size: f32) -> FontId { FontId::new(size, FontFamily::Name("bold".into())) }

pub fn apply(ctx: &egui::Context) {
    ctx.set_fonts(fonts());
    ctx.set_theme(egui::Theme::Dark);
    // Ctrl and plus/minus zoom the timeline here, not the whole window.
    ctx.options_mut(|o| o.zoom_with_keyboard = false);
    ctx.style_mut_of(egui::Theme::Dark, |style| {
        let v = &mut style.visuals;
        v.dark_mode = true;
        v.override_text_color = Some(TEXT);
        v.panel_fill = PANEL;
        v.window_fill = PANEL;
        v.extreme_bg_color = BG;
        v.faint_bg_color = RAISED;
        v.code_bg_color = BG;
        v.window_stroke = Stroke::new(1.0_f32, LINE);
        v.window_corner_radius = CornerRadius::same(10);
        v.menu_corner_radius = CornerRadius::same(8);
        v.selection.stroke = Stroke::new(1.0_f32, ACCENT);
        v.hyperlink_color = ACCENT;
        v.slider_trailing_fill = true;
        v.handle_shape = egui::style::HandleShape::Circle;
        let radius = CornerRadius::same(RADIUS);
        let w = &mut v.widgets;
        w.noninteractive.bg_fill = PANEL;
        w.noninteractive.weak_bg_fill = PANEL;
        w.noninteractive.bg_stroke = Stroke::new(1.0_f32, LINE);
        w.noninteractive.fg_stroke = Stroke::new(1.0_f32, TEXT_DIM);
        w.inactive.bg_fill = Color32::from_rgb(44, 52, 68);
        w.inactive.weak_bg_fill = RAISED;
        w.inactive.bg_stroke = Stroke::new(1.0_f32, LINE);
        w.inactive.fg_stroke = Stroke::new(1.0_f32, TEXT);
        w.hovered.bg_fill = Color32::from_rgb(52, 60, 78);
        w.hovered.weak_bg_fill = HOVER;
        w.hovered.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(70, 80, 102));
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
        // Chosen buttons, selected text and the filled part of sliders.
        v.selection.bg_fill = Color32::from_rgb(84, 150, 220);
        let s = &mut style.spacing;
        s.item_spacing = egui::vec2(8.0, 6.0);
        s.button_padding = egui::vec2(10.0, 5.0);
        s.interact_size.y = 28.0;
        s.slider_width = 150.0;
        s.slider_rail_height = 5.0;
        style.text_styles = [
            (TextStyle::Heading, FontId::new(18.0, FontFamily::Proportional)),
            (TextStyle::Body, FontId::new(14.0, FontFamily::Proportional)),
            (TextStyle::Button, FontId::new(14.0, FontFamily::Proportional)),
            (TextStyle::Small, FontId::new(11.0, FontFamily::Proportional)),
            (TextStyle::Monospace, FontId::new(13.0, FontFamily::Monospace)),
        ]
        .into();
    });
}

/// egui's own fonts, with Windows' Segoe UI and Cascadia Mono in front when they are there, and the icons after the
/// text fonts so the icons' private code points never meet an emoji.
fn fonts() -> FontDefinitions {
    let mut f = FontDefinitions::default();
    f.font_data.insert("lucide".into(), Arc::new(FontData::from_static(include_bytes!("../../assets/fonts/lucide.ttf"))));
    for family in [FontFamily::Proportional, FontFamily::Monospace] {
        let list = f.families.entry(family).or_default();
        list.insert(1.min(list.len()), "lucide".into());
    }
    let windows_fonts = std::env::var_os("WINDIR").map(|w| std::path::PathBuf::from(w).join("Fonts"));
    let load = |names: &[&str]| -> Option<Vec<u8>> {
        let dir = windows_fonts.as_ref()?;
        names.iter().find_map(|n| std::fs::read(dir.join(n)).ok())
    };
    let mut bold = f.families.get(&FontFamily::Proportional).cloned().unwrap_or_default();
    if let Some(data) = load(&["SegUIVar.ttf", "segoeui.ttf"]) {
        f.font_data.insert("segoe".into(), Arc::new(FontData::from_owned(data)));
        f.families.entry(FontFamily::Proportional).or_default().insert(0, "segoe".into());
        bold.insert(0, "segoe".into());
    }
    if let Some(data) = load(&["seguisb.ttf", "segoeuib.ttf"]) {
        f.font_data.insert("segoe-bold".into(), Arc::new(FontData::from_owned(data)));
        bold.insert(0, "segoe-bold".into());
    }
    if let Some(data) = load(&["CascadiaMono.ttf", "consola.ttf"]) {
        f.font_data.insert("mono".into(), Arc::new(FontData::from_owned(data)));
        f.families.entry(FontFamily::Monospace).or_default().insert(0, "mono".into());
    }
    if !bold.contains(&"lucide".to_string()) { bold.push("lucide".into()); }
    f.families.insert(FontFamily::Name("bold".into()), bold);
    f
}
