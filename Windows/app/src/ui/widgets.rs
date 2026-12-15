//! Small building blocks shared by the screens: buttons, panel frames and their tab strips, headings, menu items.
//! All of them take their sizes from `theme`, so the whole app has the same dense desktop look.

use super::{icons, theme};
use egui::text::{LayoutJob, TextFormat};
use egui::{Button, Color32, FontId, Response, RichText, Sense, Ui, WidgetInfo, WidgetType};

/// A button with an icon and a word. Screen readers read `label`.
pub fn tool_button(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool) -> Response {
    let caption = if icon.is_empty() { text.to_string() } else if text.is_empty() { icon.to_string() } else { format!("{icon}  {text}") };
    plain_button(ui, &caption, label, enabled)
}

/// A button with only an icon, of a given width (and the control height), without a background until hovered.
/// The name is the tooltip and what screen readers read.
pub fn sized_icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool, width: f32, size: f32) -> Response {
    let r = ui.add_enabled(enabled, Button::new(RichText::new(icon).size(size.min(theme::ICON_SIZE + 2.0))).frame_when_inactive(false)
        .min_size(egui::vec2(width.min(theme::CONTROL + 6.0), theme::CONTROL)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// A square icon button of the control height: the usual toolbar button.
pub fn icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool) -> Response {
    sized_icon_button(ui, icon, label, enabled, theme::CONTROL, theme::ICON_SIZE)
}

/// A tool in a row of tools: icon and word without a background until hovered. With `words` off only the icon
/// shows, and the word becomes the tooltip; screen readers always read `label`.
pub fn flat_tool(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool, words: bool, colour: Option<Color32>) -> Response {
    let caption = if words && !text.is_empty() { format!("{icon} {text}") } else { icon.to_string() };
    let mut rich = RichText::new(caption).size(theme::TEXT_SIZE);
    if let Some(c) = colour.filter(|_| enabled) { rich = rich.color(c); }
    let r = ui.add_enabled(enabled, Button::new(rich).frame_when_inactive(false).min_size(egui::vec2(theme::CONTROL, theme::CONTROL)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// The width `flat_tool` takes.
pub fn flat_tool_width(ui: &Ui, icon: &str, text: &str, words: bool) -> f32 {
    let caption = if words && !text.is_empty() { format!("{icon} {text}") } else { icon.to_string() };
    let w = ui.painter().layout_no_wrap(caption, FontId::proportional(theme::TEXT_SIZE), Color32::WHITE).size().x;
    (w + 2.0 * ui.spacing().button_padding.x).max(theme::CONTROL)
}

/// A tool that stays down while chosen (the timeline's Select, Razor, Ripple… tools).
pub fn tool_toggle(ui: &mut Ui, icon: &str, label: &str, on: bool) -> Response {
    let text = RichText::new(icon).size(theme::ICON_SIZE).color(if on { theme::ACCENT } else { theme::TEXT });
    let button = Button::new(text).selected(on).frame_when_inactive(on).min_size(egui::vec2(theme::CONTROL + 2.0, theme::CONTROL));
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, on, label));
    r.on_hover_text(label)
}

/// A filled light-blue button with dark words: the one thing to do next (the default button of a dialog).
pub fn accent_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).size(theme::TEXT_SIZE).color(theme::BG).strong())
        .fill(if enabled { theme::ACCENT_FILL } else { theme::RAISED })
        .corner_radius(theme::RADIUS)
        .min_size(egui::vec2(76.0, theme::CONTROL));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A dark button with a thin border, as in dialogs ("Cancel", "Close").
pub fn plain_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).size(theme::TEXT_SIZE)).fill(theme::RAISED).corner_radius(theme::RADIUS)
        .stroke(egui::Stroke::new(1.0_f32, theme::LINE)).min_size(egui::vec2(theme::CONTROL * 3.0, theme::CONTROL));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A small on/off button (track headers): lit when on.
pub fn toggle(ui: &mut Ui, icon: &str, label: &str, on: bool, size: f32) -> Response {
    let text = RichText::new(icon).size(theme::SMALL_SIZE + 0.5).color(if on { theme::AMBER } else { theme::TEXT_DIM });
    let size = size.min(theme::CONTROL - 2.0);
    let button = Button::new(text).min_size(egui::vec2(size, size)).frame_when_inactive(on)
        .fill(if on { Color32::from_rgb(58, 46, 24) } else { theme::RAISED });
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// A menu item with its shortcut at the right, greyed out when it can't be used. Gives true when chosen (the menu
/// closes itself).
pub fn menu_item(ui: &mut Ui, text: &str, shortcut: &str, enabled: bool) -> bool {
    let mut b = Button::new(text);
    if !shortcut.is_empty() { b = b.shortcut_text(RichText::new(shortcut).color(theme::TEXT_DIM)); }
    let r = ui.add_enabled(enabled, b);
    r.clicked()
}

/// A menu item that is on or off (View → panels), with a tick when on.
pub fn menu_check(ui: &mut Ui, text: &str, shortcut: &str, on: bool) -> bool {
    let caption = format!("{}  {text}", if on { icons::CHECK } else { "    " });
    let mut b = Button::new(caption);
    if !shortcut.is_empty() { b = b.shortcut_text(RichText::new(shortcut).color(theme::TEXT_DIM)); }
    ui.add(b).clicked()
}

/// Words with room between the letters, as in the panels' small headings and on title clips.
pub fn spaced(text: &str, font: FontId, colour: Color32, spacing: f32) -> LayoutJob {
    let mut job = LayoutJob::default();
    job.append(text, 0.0, TextFormat { font_id: font, color: colour, extra_letter_spacing: spacing, ..Default::default() });
    job
}

/// A heading for a part of a panel: small capitals, spaced out, grey.
pub fn section(ui: &mut Ui, title: &str) {
    ui.add_space(5.0);
    ui.label(spaced(&title.to_uppercase(), FontId::proportional(10.0), theme::TEXT_DIM, 1.0));
    ui.add_space(1.0);
}

/// The frame of a panel: flat, edge to edge, with no rounding (the 1-pixel lines between panels are drawn by the
/// panels' splitters). `outer` is kept for older callers and ignored.
pub fn panel_frame(_outer: egui::Margin) -> egui::Frame {
    egui::Frame::new().fill(theme::PANEL)
}

/// A card inside a panel: a slightly lighter box with a thin border and a small radius.
pub fn card() -> egui::Frame {
    egui::Frame::new().fill(theme::RAISED).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS)
        .inner_margin(egui::Margin::symmetric(6, 4))
}

/// The height of a panel's tab strip.
pub const HEADER_HEIGHT: f32 = theme::TAB_HEIGHT;

/// A panel's tab strip: flat desktop tabs (the chosen one lighter, with an accent line along its top), then
/// whatever `right` adds at the right end. Gives the tab clicked, if any. The strip spans the whole panel, with a
/// line under it.
pub fn panel_header<R>(ui: &mut Ui, tabs: &[(&str, &str)], active: usize, right: impl FnOnce(&mut Ui) -> R) -> (Option<usize>, R) {
    let mut clicked = None;
    let full = ui.max_rect();
    let strip = egui::Rect::from_min_size(egui::pos2(full.min.x - theme::PANEL_PAD as f32, ui.cursor().min.y),
        egui::vec2(full.width() + 2.0 * theme::PANEL_PAD as f32, HEADER_HEIGHT));
    ui.painter().rect_filled(strip, 0, theme::BG);
    let inner = ui.horizontal(|ui| {
        ui.set_min_height(HEADER_HEIGHT);
        ui.spacing_mut().item_spacing.x = 0.0;
        ui.add_space(-(theme::PANEL_PAD as f32));
        for (i, (icon, name)) in tabs.iter().enumerate() {
            if tab(ui, icon, name, i == active, tabs.len() > 1).clicked() { clicked = Some(i); }
        }
        ui.spacing_mut().item_spacing.x = 2.0;
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), right).inner
    });
    let y = inner.response.rect.max.y;
    ui.painter().hline(strip.x_range(), y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
    ui.add_space(3.0);
    (clicked, inner.inner)
}

/// One tab: lighter when chosen, with a thin accent line along its top; a hover shade otherwise.
pub fn tab(ui: &mut Ui, icon: &str, name: &str, on: bool, clickable: bool) -> Response {
    let colour = if on { Color32::WHITE } else { theme::TEXT_DIM };
    let mut job = LayoutJob::default();
    if !icon.is_empty() {
        job.append(&format!("{icon} "), 0.0, TextFormat { font_id: FontId::proportional(theme::ICON_SIZE), color: if on { theme::ACCENT } else { colour }, valign: egui::Align::Center, ..Default::default() });
    }
    job.append(name, 0.0, TextFormat { font_id: FontId::proportional(theme::TEXT_SIZE), color: colour, valign: egui::Align::Center, ..Default::default() });
    let galley = ui.painter().layout_job(job);
    let pad = 10.0;
    let size = egui::vec2(galley.size().x + 2.0 * pad, HEADER_HEIGHT);
    let (rect, r) = ui.allocate_exact_size(size, if clickable { Sense::click() } else { Sense::hover() });
    let p = ui.painter();
    if on {
        p.rect_filled(rect, 0, theme::PANEL);
        p.rect_filled(egui::Rect::from_min_max(rect.min, egui::pos2(rect.max.x, rect.min.y + 2.0)), 0, theme::ACCENT);
        p.vline(rect.max.x - 0.5, rect.y_range(), egui::Stroke::new(1.0_f32, theme::LINE));
    } else if r.hovered() && clickable {
        p.rect_filled(rect, 0, theme::HOVER);
    }
    p.galley(egui::pos2(rect.min.x + pad, rect.center().y - galley.size().y / 2.0), galley, colour);
    r.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, on, name));
    r
}

/// Whether media files are there, asked of the disk at most every few seconds per file rather than on every
/// frame drawn.
#[derive(Default)]
pub struct FileCheck {
    known: std::collections::HashMap<std::path::PathBuf, (bool, std::time::Instant)>,
}

impl FileCheck {
    pub fn exists(&mut self, path: &std::path::Path) -> bool {
        let now = std::time::Instant::now();
        match self.known.get(path) {
            Some(&(there, at)) if now.duration_since(at).as_secs() < 3 => there,
            _ => {
                let there = path.is_file();
                self.known.insert(path.to_path_buf(), (there, now));
                there
            }
        }
    }
}

/// "30 fps", "29.97 fps".
pub fn rate_text(rate: editor_core::FrameRate) -> String {
    let fps = rate.per_second();
    if (fps - fps.round()).abs() < 0.001 { format!("{fps:.0} fps") } else { format!("{fps:.2} fps") }
}
