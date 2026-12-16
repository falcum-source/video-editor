//! The look: the iPad app's colours (a deep navy background, navy panels, a light blue accent, amber for markers,
//! transitions and fades), laid out the way desktop editors are: dense, small controls, the panels square
//! cards on a darker background with a small gap between them, hairline edges, soft shadows under popups. Dark only.
//! Every colour and size the screens use is here, so they agree. Also the fonts: Segoe UI (semi-bold for headings)
//! and Cascadia Mono on Windows, and the Lucide line icons (bundled, `assets/fonts/lucide.ttf`, ISC licence beside
//! it).

use egui::{Color32, CornerRadius, FontData, FontDefinitions, FontFamily, FontId, Stroke, TextStyle};
use std::sync::Arc;

// MARK: Colours. Layers, darkest at the back: the window (`BG`), the panels (`PANEL`), the strips along their tops
// and cards inside them (`SURFACE`), and buttons and fields (`RAISED`). Each is a small step lighter, so depth reads
// without heavy borders; 1-pixel hairlines (`LINE`) finish the edges.
//
// Two styles (Preferences > Appearance): Dark, neutral greys with square corners as in Premiere (the usual one), and
// Midnight blue, the first navy colours. Corners are square in both. The colours that change with the style are `Swatch`es:
// they read as a `Color32` (`*theme::PANEL`, or anywhere a colour is taken `.into()`), from the style in use. The
// accent, amber, red and the playhead are the same in both: blue is kept for values, selection and the playhead.

/// A colour that depends on the interface style: dereferences to the style's `Color32`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Swatch(usize);

/// The style in use, as its row in `PALETTES` / `RADII` (0 Dark, 1 Midnight blue).
static STYLE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

fn style_index() -> usize { STYLE.load(std::sync::atomic::Ordering::Relaxed).min(1) }

impl std::ops::Deref for Swatch {
    type Target = Color32;
    fn deref(&self) -> &Color32 { &PALETTES[style_index()][self.0] }
}

impl From<Swatch> for Color32 {
    fn from(s: Swatch) -> Color32 { *s }
}

impl PartialEq<Color32> for Swatch {
    fn eq(&self, other: &Color32) -> bool { **self == *other }
}

const fn rgb(r: u8, g: u8, b: u8) -> Color32 { Color32::from_rgb(r, g, b) }

/// Each style's colours, in the order of the swatches below.
static PALETTES: [[Color32; 21]; 2] = [
    // Dark: Premiere's greys.
    [rgb(18, 18, 18), rgb(29, 29, 29), rgb(35, 35, 35), rgb(42, 42, 42), rgb(52, 52, 52), rgb(62, 62, 62), rgb(58, 58, 58),
     rgb(80, 80, 80), rgb(214, 214, 214), rgb(154, 154, 154), rgb(110, 110, 110), rgb(30, 58, 92), rgb(36, 92, 158), rgb(0, 0, 0),
     rgb(22, 22, 22), rgb(56, 56, 56), rgb(66, 66, 66), rgb(22, 22, 22), rgb(33, 33, 33), rgb(25, 25, 25), rgb(42, 42, 42)],
    // Midnight blue: the navy look.
    [rgb(9, 11, 16), rgb(22, 26, 36), rgb(28, 33, 45), rgb(35, 41, 56), rgb(45, 53, 71), rgb(54, 64, 86), rgb(38, 45, 61),
     rgb(58, 68, 90), rgb(230, 234, 242), rgb(146, 156, 175), rgb(98, 108, 128), rgb(28, 54, 88), rgb(38, 86, 146), rgb(6, 8, 11),
     rgb(15, 18, 26), rgb(46, 54, 72), rgb(54, 64, 86), rgb(17, 21, 30), rgb(26, 30, 40), rgb(17, 21, 29), rgb(30, 36, 49)],
];

/// Behind everything, and the gaps between the panels.
pub const BG: Swatch = Swatch(0);
/// The panels.
pub const PANEL: Swatch = Swatch(1);
/// Panel tab strips, toolbars, track headers and cards inside a panel.
pub const SURFACE: Swatch = Swatch(2);
/// Buttons, fields, chips.
pub const RAISED: Swatch = Swatch(3);
pub const HOVER: Swatch = Swatch(4);
/// Held down.
pub const PRESSED: Swatch = Swatch(5);
/// Borders and dividing lines (hairlines).
pub const LINE: Swatch = Swatch(6);
/// A brighter edge: around fields and on hover.
pub const LINE_STRONG: Swatch = Swatch(7);
pub const TEXT: Swatch = Swatch(8);
pub const TEXT_DIM: Swatch = Swatch(9);
/// Least important words: hints, units, placeholders.
pub const TEXT_FAINT: Swatch = Swatch(10);
/// The fill of something chosen or highlighted.
pub const ACCENT_DIM: Swatch = Swatch(11);
/// The band behind a hovered menu row or open menu: a clear blue, with white words on it.
pub const HIGHLIGHT: Swatch = Swatch(12);
/// The black around the picture.
pub const MONITOR: Swatch = Swatch(13);
/// Text fields and other sunken places.
pub const FIELD: Swatch = Swatch(14);
/// A slider's rail and an empty check box.
pub const RAIL: Swatch = Swatch(15);
/// The rail under the pointer.
pub const RAIL_HOVER: Swatch = Swatch(16);
/// Sunken trays: groups of tools, cards inside the inspector, the timeline's video lanes.
pub const SUNKEN: Swatch = Swatch(17);
/// Every other row of a list.
pub const STRIPE: Swatch = Swatch(18);
/// The timeline's audio lanes.
pub const LANE_AUDIO: Swatch = Swatch(19);
/// The line between the timeline's lanes.
pub const LANE_LINE: Swatch = Swatch(20);

/// Active tabs, highlighted values, timecodes.
pub const ACCENT: Color32 = Color32::from_rgb(140, 200, 255);
/// A filled accent button (dark text on it).
pub const ACCENT_FILL: Color32 = Color32::from_rgb(168, 212, 255);
/// The one filled button of a screen (a dialog's OK, New project): a solid blue with white words, as desktop
/// editors draw theirs; lighter under the pointer, darker held down.
pub const PRIMARY: Color32 = Color32::from_rgb(42, 112, 208);
pub const PRIMARY_HOVER: Color32 = Color32::from_rgb(56, 128, 226);
pub const PRIMARY_DOWN: Color32 = Color32::from_rgb(34, 94, 178);
/// A stronger accent fill: sliders' filled part, a pressed chosen tool.
pub const ACCENT_MID: Color32 = Color32::from_rgb(84, 150, 220);
pub const AMBER: Color32 = Color32::from_rgb(245, 181, 68);
pub const DANGER: Color32 = Color32::from_rgb(240, 96, 86);
pub const PLAYHEAD: Color32 = Color32::from_rgb(92, 172, 246);

/// The window's background for the graphics card, as `BG`.
pub fn clear() -> [f32; 4] {
    let c = *BG;
    [c.r() as f32 / 255.0, c.g() as f32 / 255.0, c.b() as f32 / 255.0, 1.0]
}

/// A corner radius (the same, square, in both styles). Dereferences to
/// the number of points; `+` and `-` work on it as on a `u8`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Radius(usize);

// Square in both styles: the owner wants no rounded corners anywhere.
static RADII: [[u8; 2]; 2] = [[2, 0], [2, 0]];

impl std::ops::Deref for Radius {
    type Target = u8;
    fn deref(&self) -> &u8 { &RADII[style_index()][self.0] }
}
impl From<Radius> for CornerRadius {
    fn from(r: Radius) -> CornerRadius { CornerRadius::same(*r) }
}
impl From<Radius> for u8 {
    fn from(r: Radius) -> u8 { *r }
}
impl From<Radius> for f32 {
    fn from(r: Radius) -> f32 { *r as f32 }
}
impl std::ops::Add<u8> for Radius {
    type Output = u8;
    fn add(self, n: u8) -> u8 { corner(*self + n) }
}
impl std::ops::Sub<u8> for Radius {
    type Output = u8;
    fn sub(self, n: u8) -> u8 { self.saturating_sub(n) }
}

/// Corner radius of buttons, fields and chips.
pub const RADIUS: Radius = Radius(0);
/// Corner radius of panels, cards, popups and windows.
pub const PANEL_RADIUS: Radius = Radius(1);

/// A corner radius written as a number in a drawing: at most 2, so corners stay square in every style.
pub fn corner(n: u8) -> u8 { n.min(2) }



// MARK: Sizes (points). A mouse, not a finger: the iPad's 44-point rule doesn't apply on Windows.
// Type scale: 11 small print, 12 labels and controls, 13 body, 15 headings.

/// Body text.
pub const TEXT_SIZE: f32 = 12.5;
/// Labels beside values, buttons in dense rows.
pub const LABEL_SIZE: f32 = 12.0;
/// Small print: hints, details, ruler labels.
pub const SMALL_SIZE: f32 = 11.0;
/// Headings in dialogs and the start page.
pub const HEADING_SIZE: f32 = 15.0;
/// Icons inside buttons.
pub const ICON_SIZE: f32 = 14.0;
/// Buttons, fields and list rows.
pub const CONTROL: f32 = 24.0;
/// A row of tools (toolbars) and list rows that hold buttons.
pub const ROW: f32 = 26.0;
/// The tab strip at the top of each panel.
pub const TAB_HEIGHT: f32 = 26.0;
/// The menu bar (with the app's mark) and the status bar.
pub const MENU_HEIGHT: f32 = 30.0;
pub const STATUS_HEIGHT: f32 = 24.0;
/// Room inside a panel, at its sides.
pub const PANEL_PAD: i8 = 8;

/// The font for timecodes and numbers that change while they are read (every digit the same width).
pub fn timecode(size: f32) -> FontId { FontId::monospace(size) }

/// The family of the semi-bold font (headings); the normal font where there is none.
pub fn bold(size: f32) -> FontId { FontId::new(size, FontFamily::Name("bold".into())) }

/// The interface's size and contrast from the preferences: the size zooms everything (egui's zoom factor); high
/// contrast brightens the words and lines that egui draws and puts an edge round every control. Called at start
/// and whenever the preferences change.
pub fn set_look(ctx: &egui::Context, scale: f32, high_contrast: bool, style: crate::prefs::InterfaceStyle) {
    STYLE.store(match style { crate::prefs::InterfaceStyle::Dark => 0, crate::prefs::InterfaceStyle::MidnightBlue => 1 }, std::sync::atomic::Ordering::Relaxed);
    ctx.set_zoom_factor(scale.clamp(0.9, 1.5));
    ctx.style_mut_of(egui::Theme::Dark, |style| {
        style_widgets(style);
        if !high_contrast { return; }
        let v = &mut style.visuals;
        v.override_text_color = Some(Color32::WHITE);
        v.window_stroke = Stroke::new(1.5_f32, Color32::from_rgb(140, 156, 186));
        v.selection.bg_fill = Color32::from_rgb(40, 120, 220);
        v.selection.stroke = Stroke::new(2.0_f32, Color32::WHITE);
        let w = &mut v.widgets;
        w.noninteractive.fg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(214, 222, 236));
        w.noninteractive.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(96, 110, 138));
        w.inactive.bg_stroke = Stroke::new(1.0_f32, Color32::from_rgb(120, 136, 168));
        w.inactive.fg_stroke = Stroke::new(1.5_f32, Color32::WHITE);
        w.inactive.bg_fill = Color32::from_rgb(70, 82, 108);
        w.hovered.bg_stroke = Stroke::new(2.0_f32, ACCENT_FILL);
        w.active.bg_stroke = Stroke::new(2.0_f32, Color32::WHITE);
        w.open.bg_stroke = Stroke::new(1.5_f32, ACCENT_FILL);
    });
}

pub fn apply(ctx: &egui::Context) {
    ctx.set_fonts(fonts());
    ctx.set_theme(egui::Theme::Dark);
    // The window's own title bar dark too, whatever Windows' setting: a white bar over the navy app looks broken.
    ctx.send_viewport_cmd(egui::ViewportCommand::SetTheme(egui::SystemTheme::Dark));
    // Ctrl and plus/minus zoom the timeline here, not the whole window.
    ctx.options_mut(|o| o.zoom_with_keyboard = false);
    ctx.style_mut_of(egui::Theme::Dark, style_widgets);
}

/// The usual look: colours, sizes and spacing of every egui widget.
fn style_widgets(style: &mut egui::Style) {
    let v = &mut style.visuals;
    v.dark_mode = true;
    v.override_text_color = Some(*TEXT);
    v.panel_fill = *PANEL;
    v.window_fill = *PANEL;
    v.extreme_bg_color = *FIELD;
    v.faint_bg_color = *SURFACE;
    v.code_bg_color = *BG;
    v.window_stroke = Stroke::new(1.0_f32, LINE_STRONG);
    v.window_corner_radius = CornerRadius::same(PANEL_RADIUS + 2);
    // Menus and drop-downs: tighter corners and edges than the panels, as Windows menus have.
    v.menu_corner_radius = CornerRadius::same(RADIUS + 1);
    // Soft, wide shadows: popups and windows float above the panels.
    v.window_shadow = egui::Shadow { offset: [0, 10], blur: 32, spread: 0, color: Color32::from_black_alpha(150) };
    v.popup_shadow = egui::Shadow { offset: [0, 6], blur: 20, spread: 0, color: Color32::from_black_alpha(140) };
    v.selection.stroke = Stroke::new(1.0_f32, ACCENT);
    v.hyperlink_color = ACCENT;
    v.slider_trailing_fill = true;
    v.handle_shape = egui::style::HandleShape::Circle;
    v.text_cursor.stroke = Stroke::new(1.5_f32, ACCENT);
    v.striped = false;
    v.indent_has_left_vline = false;
    let radius = CornerRadius::same(*RADIUS);
    let w = &mut v.widgets;
    w.noninteractive.bg_fill = *PANEL;
    w.noninteractive.weak_bg_fill = *SURFACE;
    w.noninteractive.bg_stroke = Stroke::new(1.0_f32, LINE);
    w.noninteractive.fg_stroke = Stroke::new(1.0_f32, TEXT_DIM);
    // `bg_fill` is a slider's rail and a check box; `weak_bg_fill` a button's face.
    w.inactive.bg_fill = *RAIL;
    w.inactive.weak_bg_fill = *RAISED;
    w.inactive.bg_stroke = Stroke::new(1.0_f32, Color32::TRANSPARENT);
    w.inactive.fg_stroke = Stroke::new(1.0_f32, TEXT);
    w.hovered.bg_fill = *RAIL_HOVER;
    w.hovered.weak_bg_fill = *HOVER;
    w.hovered.bg_stroke = Stroke::new(1.0_f32, LINE_STRONG);
    w.hovered.fg_stroke = Stroke::new(1.5_f32, Color32::WHITE);
    w.hovered.expansion = 0.0;
    w.active.bg_fill = *PRESSED;
    w.active.weak_bg_fill = *PRESSED;
    // A control Tab has reached (egui shows focus as the "active" look): a two-point ring in the accent.
    w.active.bg_stroke = Stroke::new(2.0_f32, ACCENT);
    w.active.fg_stroke = Stroke::new(1.5_f32, Color32::WHITE);
    w.active.expansion = 0.0;
    w.open.bg_fill = *RAISED;
    w.open.weak_bg_fill = *HOVER;
    w.open.bg_stroke = Stroke::new(1.0_f32, LINE_STRONG);
    for state in [&mut w.noninteractive, &mut w.inactive, &mut w.hovered, &mut w.active, &mut w.open] {
        state.corner_radius = radius;
    }
    // Chosen buttons, selected text and the filled part of sliders.
    v.selection.bg_fill = ACCENT_MID;
    let s = &mut style.spacing;
    s.item_spacing = egui::vec2(6.0, 4.0);
    s.button_padding = egui::vec2(8.0, 3.0);
    s.menu_margin = egui::Margin::same(4);
    s.window_margin = egui::Margin::same(14);
    s.interact_size = egui::vec2(36.0, 20.0);
    s.icon_width = 13.0;
    s.icon_width_inner = 7.0;
    s.icon_spacing = 6.0;
    s.slider_width = 140.0;
    s.slider_rail_height = 4.0;
    s.combo_height = 300.0;
    s.indent = 14.0;
    s.menu_spacing = 2.0;
    s.scroll = egui::style::ScrollStyle { bar_width: 8.0, floating_width: 3.0, ..egui::style::ScrollStyle::thin() };
    style.text_styles = [
        (TextStyle::Heading, FontId::new(HEADING_SIZE, FontFamily::Name("bold".into()))),
        (TextStyle::Body, FontId::new(TEXT_SIZE, FontFamily::Proportional)),
        (TextStyle::Button, FontId::new(TEXT_SIZE, FontFamily::Proportional)),
        (TextStyle::Small, FontId::new(SMALL_SIZE, FontFamily::Proportional)),
        (TextStyle::Monospace, FontId::new(12.0, FontFamily::Monospace)),
    ]
    .into();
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
    // Windows' fonts. Elsewhere (screenshots taken on Linux) DESTINOVA_FONT_DIR may name a folder with Inter and
    // JetBrains Mono, so the pictures show a regular and a medium weight as Windows does. Those copies must leave
    // out the private-use code points, where the icons are.
    let dirs: Vec<std::path::PathBuf> = std::env::var_os("WINDIR").map(|w| std::path::PathBuf::from(w).join("Fonts"))
        .or_else(|| std::env::var_os("DESTINOVA_FONT_DIR").map(std::path::PathBuf::from)).into_iter().collect();
    let load = |names: &[&str]| -> Option<Vec<u8>> {
        names.iter().find_map(|n| dirs.iter().find_map(|d| std::fs::read(d.join(n)).ok()))
    };
    let mut bold = f.families.get(&FontFamily::Proportional).cloned().unwrap_or_default();
    if let Some(data) = load(&["SegUIVar.ttf", "segoeui.ttf", "Inter-Regular.otf"]) {
        f.font_data.insert("segoe".into(), Arc::new(FontData::from_owned(data)));
        f.families.entry(FontFamily::Proportional).or_default().insert(0, "segoe".into());
        bold.insert(0, "segoe".into());
    }
    if let Some(data) = load(&["seguisb.ttf", "segoeuib.ttf", "Inter-Medium.otf"]) {
        f.font_data.insert("segoe-bold".into(), Arc::new(FontData::from_owned(data)));
        bold.insert(0, "segoe-bold".into());
    }
    if let Some(data) = load(&["CascadiaMono.ttf", "consola.ttf", "JetBrainsMono-Regular.ttf"]) {
        f.font_data.insert("mono".into(), Arc::new(FontData::from_owned(data)));
        f.families.entry(FontFamily::Monospace).or_default().insert(0, "mono".into());
    }
    if !bold.contains(&"lucide".to_string()) { bold.push("lucide".into()); }
    f.families.insert(FontFamily::Name("bold".into()), bold);
    f
}
