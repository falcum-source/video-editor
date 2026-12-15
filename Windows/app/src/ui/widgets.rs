//! Small building blocks shared by the screens.

use super::theme;
use egui::{Button, Response, RichText, Ui, WidgetInfo, WidgetType};

/// A toolbar button big enough for a finger, with a symbol and a word. Screen readers read `label`.
pub fn tool_button(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool) -> Response {
    let caption = if icon.is_empty() { text.to_string() } else if text.is_empty() { icon.to_string() } else { format!("{icon}  {text}") };
    let r = ui.add_enabled(enabled, Button::new(RichText::new(caption).size(14.0)).min_size(egui::vec2(theme::TOUCH, theme::TOUCH)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A button with only a symbol: the name is the tooltip and what screen readers read.
pub fn icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool) -> Response {
    let r = ui.add_enabled(enabled, Button::new(RichText::new(icon).size(18.0)).min_size(egui::vec2(theme::TOUCH, theme::TOUCH)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// A small on/off button (track headers): lit when on.
pub fn toggle(ui: &mut Ui, icon: &str, label: &str, on: bool, size: f32) -> Response {
    let text = RichText::new(icon).size(13.0).color(if on { egui::Color32::WHITE } else { theme::TEXT_DIM });
    let button = Button::new(text).min_size(egui::vec2(size, size))
        .fill(if on { theme::ACCENT_DIM } else { egui::Color32::from_rgb(44, 44, 51) });
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// A heading for a part of a panel.
pub fn section(ui: &mut Ui, title: &str) {
    ui.add_space(6.0);
    ui.label(RichText::new(title.to_uppercase()).size(11.0).color(theme::TEXT_DIM).strong());
    ui.add_space(2.0);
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
