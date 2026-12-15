//! The look: the iPad app's colours (a deep navy background, navy panels, a light blue accent, amber for markers,
//! transitions and fades), laid out the way desktop editors are: dense, small controls, panels edge to edge with
//! 1-pixel lines between them, small corner radii. Dark only. Every size the screens use is here, so they agree. Also the fonts: Segoe UI and Cascadia Mono on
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

// MARK: Sizes (points). A mouse, not a finger: the iPad's 44-point rule doesn't apply on Windows.

/// Body text.
pub const TEXT_SIZE: f32 = 12.5;
/// Small print: hints, details, ruler labels.
pub const SMALL_SIZE: f32 = 11.0;
/// Headings in dialogs and the start page.
pub const HEADING_SIZE: f32 = 15.0;
/// Icons inside buttons.
pub const ICON_SIZE: f32 = 13.5;
/// Buttons, fields and list rows.
pub const CONTROL: f32 = 22.0;
/// A row of tools (toolbars) and list rows that hold buttons.
pub const ROW: f32 = 24.0;
/// The tab strip at the top of each panel.
pub const TAB_HEIGHT: f32 = 26.0;
/// The menu bar and the status bar.
pub const MENU_HEIGHT: f32 = 24.0;
pub const STATUS_HEIGHT: f32 = 22.0;
/// The space between the panels: a 1-pixel line.
pub const GAP: f32 = 1.0;
/// Corner radius of buttons, fields and cards.
pub const RADIUS: u8 = 3;
/// Kept for callers written for the touch layout: now the desktop control height.
pub const TOUCH: f32 = CONTROL;
/// Room inside a panel, at its sides.
pub const PANEL_PAD: i8 = 6;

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
        v.window_corner_radius = CornerRadius::same(4);
        v.menu_corner_radius = CornerRadius::same(3);
        v.window_shadow = egui::Shadow { offset: [0, 4], blur: 14, spread: 0, color: Color32::from_black_alpha(120) };
        v.popup_shadow = egui::Shadow { offset: [0, 3], blur: 8, spread: 0, color: Color32::from_black_alpha(110) };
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
        s.item_spacing = egui::vec2(6.0, 3.0);
        s.button_padding = egui::vec2(6.0, 2.0);
        s.menu_margin = egui::Margin::symmetric(3, 3);
        s.window_margin = egui::Margin::same(10);
        s.interact_size = egui::vec2(36.0, 18.0);
        s.icon_width = 12.0;
        s.icon_width_inner = 6.0;
        s.icon_spacing = 5.0;
        s.slider_width = 140.0;
        s.slider_rail_height = 3.0;
        s.combo_height = 300.0;
        s.indent = 14.0;
        s.scroll = egui::style::ScrollStyle::thin();
        // Menus: items as wide as the longest, rows close together.
        style.visuals.menu_corner_radius = CornerRadius::same(3);
        style.text_styles = [
            (TextStyle::Heading, FontId::new(HEADING_SIZE, FontFamily::Proportional)),
            (TextStyle::Body, FontId::new(TEXT_SIZE, FontFamily::Proportional)),
            (TextStyle::Button, FontId::new(TEXT_SIZE, FontFamily::Proportional)),
            (TextStyle::Small, FontId::new(SMALL_SIZE, FontFamily::Proportional)),
            (TextStyle::Monospace, FontId::new(12.0, FontFamily::Monospace)),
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
