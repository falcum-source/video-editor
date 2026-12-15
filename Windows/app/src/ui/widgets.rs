//! Small building blocks shared by the screens: buttons, panel cards and their tab rows, headings.

use super::{icons, theme};
use egui::text::{LayoutJob, TextFormat};
use egui::{Button, Color32, FontId, Response, RichText, Sense, Ui, WidgetInfo, WidgetType};

/// A button big enough for a finger, with an icon and a word. Screen readers read `label`.
pub fn tool_button(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool) -> Response {
    let caption = if icon.is_empty() { text.to_string() } else if text.is_empty() { icon.to_string() } else { format!("{icon}  {text}") };
    plain_button(ui, &caption, label, enabled)
}

/// A button with only an icon, of a given width (and the touch height), without a background until hovered. The
/// name is the tooltip and what screen readers read.
pub fn sized_icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool, width: f32, size: f32) -> Response {
    let r = ui.add_enabled(enabled, Button::new(RichText::new(icon).size(size)).frame_when_inactive(false)
        .min_size(egui::vec2(width, theme::TOUCH)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// A tool in a row of tools: icon and word without a background until hovered. With `words` off only the icon
/// shows, and the word becomes the tooltip; screen readers always read `label`.
pub fn flat_tool(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool, words: bool, colour: Option<Color32>) -> Response {
    let caption = if words { format!("{icon}  {text}") } else { icon.to_string() };
    let mut rich = RichText::new(caption).size(14.0);
    if let Some(c) = colour.filter(|_| enabled) { rich = rich.color(c); }
    let r = ui.add_enabled(enabled, Button::new(rich).frame_when_inactive(false).min_size(egui::vec2(theme::ROW, theme::ROW)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    if words { r } else { r.on_hover_text(label) }
}

/// The width `flat_tool` takes.
pub fn flat_tool_width(ui: &Ui, icon: &str, text: &str, words: bool) -> f32 {
    let caption = if words { format!("{icon}  {text}") } else { icon.to_string() };
    let w = ui.painter().layout_no_wrap(caption, FontId::proportional(14.0), Color32::WHITE).size().x;
    (w + 2.0 * ui.spacing().button_padding.x).max(theme::ROW)
}

/// A filled light-blue button with dark words: the one thing to do next.
pub fn accent_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).size(14.0).color(theme::BG).strong())
        .fill(if enabled { theme::ACCENT_FILL } else { theme::RAISED })
        .corner_radius(8)
        .min_size(egui::vec2(theme::TOUCH * 2.0, theme::TOUCH));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A dark rounded button, as in the header ("Projects", "Layout").
pub fn plain_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).size(14.0)).fill(theme::RAISED).corner_radius(8)
        .stroke(egui::Stroke::new(1.0_f32, theme::LINE)).min_size(egui::vec2(theme::TOUCH, theme::TOUCH));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A small on/off button (track headers): lit when on.
pub fn toggle(ui: &mut Ui, icon: &str, label: &str, on: bool, size: f32) -> Response {
    let text = RichText::new(icon).size(14.0).color(if on { theme::AMBER } else { theme::TEXT_DIM });
    let button = Button::new(text).min_size(egui::vec2(size, size)).frame_when_inactive(on)
        .fill(if on { Color32::from_rgb(58, 46, 24) } else { theme::RAISED });
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// Words with room between the letters, as in the panels' small headings and on title clips.
pub fn spaced(text: &str, font: FontId, colour: Color32, spacing: f32) -> LayoutJob {
    let mut job = LayoutJob::default();
    job.append(text, 0.0, TextFormat { font_id: font, color: colour, extra_letter_spacing: spacing, ..Default::default() });
    job
}

/// A heading for a part of a panel: small capitals, spaced out, grey.
pub fn section(ui: &mut Ui, title: &str) {
    ui.add_space(8.0);
    ui.label(spaced(&title.to_uppercase(), FontId::proportional(11.0), theme::TEXT_DIM, 1.4));
    ui.add_space(2.0);
}

/// The frame of a panel: a card with a thin border. `outer` is the room around it, half the gap between panels.
pub fn panel_frame(outer: egui::Margin) -> egui::Frame {
    egui::Frame::new().fill(theme::PANEL).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS)
        .outer_margin(outer)
}

/// A card inside a panel.
pub fn card() -> egui::Frame {
    egui::Frame::new().fill(theme::RAISED).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS)
        .inner_margin(egui::Margin::symmetric(10, 8))
}

pub const HEADER_HEIGHT: f32 = 44.0;

/// A panel's top row: a grip, then its tabs (the chosen one white with an accent line under it), then whatever
/// `right` adds at the right end. Gives the tab clicked, if any. A line under the row spans the whole panel.
pub fn panel_header<R>(ui: &mut Ui, tabs: &[(&str, &str)], active: usize, right: impl FnOnce(&mut Ui) -> R) -> (Option<usize>, R) {
    let mut clicked = None;
    let full = ui.max_rect();
    let inner = ui.horizontal(|ui| {
        ui.set_min_height(HEADER_HEIGHT);
        ui.label(RichText::new(icons::GRIP).size(16.0).color(theme::TEXT_DIM));
        ui.add_space(4.0);
        for (i, (icon, name)) in tabs.iter().enumerate() {
            if tab(ui, icon, name, i == active, tabs.len() > 1).clicked() { clicked = Some(i); }
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), right).inner
    });
    let y = inner.response.rect.max.y;
    ui.painter().hline(full.x_range(), y, egui::Stroke::new(1.0_f32, theme::LINE));
    ui.add_space(2.0);
    (clicked, inner.inner)
}

fn tab(ui: &mut Ui, icon: &str, name: &str, on: bool, clickable: bool) -> Response {
    let font = if on { theme::bold(14.0) } else { FontId::proportional(14.0) };
    let colour = if on { Color32::WHITE } else { theme::TEXT_DIM };
    let mut job = LayoutJob::default();
    if !icon.is_empty() {
        job.append(&format!("{icon}  "), 0.0, TextFormat { font_id: FontId::proportional(16.0), color: if on { theme::ACCENT } else { colour }, valign: egui::Align::Center, ..Default::default() });
    }
    job.append(name, 0.0, TextFormat { font_id: font, color: colour, valign: egui::Align::Center, ..Default::default() });
    let galley = ui.painter().layout_job(job);
    let pad = 10.0;
    let size = egui::vec2(galley.size().x + 2.0 * pad, HEADER_HEIGHT);
    let (rect, r) = ui.allocate_exact_size(size, if clickable { Sense::click() } else { Sense::hover() });
    if r.hovered() && clickable && !on { ui.painter().rect_filled(rect.shrink2(egui::vec2(0.0, 6.0)), 6, theme::RAISED); }
    ui.painter().galley(egui::pos2(rect.min.x + pad, rect.center().y - galley.size().y / 2.0), galley, colour);
    if on {
        let line = egui::Rect::from_min_max(egui::pos2(rect.min.x, rect.max.y - 2.0), rect.max);
        ui.painter().rect_filled(line, 1, theme::ACCENT);
    }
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
