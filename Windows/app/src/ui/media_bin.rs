//! The project's media on the left: what was imported, its kind and length. Double-click an item, or drag it onto
//! the timeline, to place it.

use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::{Id, MediaKind};
use egui::{RichText, Sense};

/// What is carried while a media item is dragged to the timeline.
#[derive(Clone, Copy, Debug)]
pub struct MediaDrag(pub Id);

#[derive(Default)]
pub struct MediaBin {
    filter: String,
    files: widgets::FileCheck,
}

pub fn kind_icon(kind: MediaKind) -> &'static str {
    match kind { MediaKind::Video => "🎬", MediaKind::Audio => "🎵", MediaKind::Image => "🖼", MediaKind::Title => "T" }
}

pub fn kind_name(kind: MediaKind) -> &'static str {
    match kind { MediaKind::Video => "Video", MediaKind::Audio => "Sound", MediaKind::Image => "Picture", MediaKind::Title => "Title" }
}

impl MediaBin {
    /// True when the Import button was pressed.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) -> bool {
        let mut import = false;
        ui.horizontal(|ui| {
            ui.label(RichText::new("Media").size(16.0).strong());
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                import = widgets::icon_button(ui, "⬇", "Import media", true).clicked();
            });
        });
        if editor.project().media.len() > 6 {
            ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text("🔍 Search").desired_width(f32::INFINITY));
        }
        ui.add_space(4.0);
        let rate = editor.project().settings.frame_rate;
        let items: Vec<_> = editor.project().media.iter()
            .filter(|m| m.kind != MediaKind::Title)
            .filter(|m| self.filter.is_empty() || m.name.to_lowercase().contains(&self.filter.to_lowercase()))
            .cloned().collect();
        if items.is_empty() {
            ui.add_space(20.0);
            ui.vertical_centered(|ui| {
                ui.label(RichText::new("No media yet").color(theme::TEXT_DIM));
                ui.label(RichText::new("Import files, or drop them on the window.").color(theme::TEXT_DIM).size(12.0));
            });
            return import;
        }
        let mut place = None;
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            for item in &items {
                let id = egui::Id::new(("bin-item", item.id));
                let missing = !self.files.exists(&editor.media_path(item));
                let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                    egui::Frame::new().fill(theme::RAISED).corner_radius(6).inner_margin(egui::Margin::symmetric(8, 6)).show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.set_min_height(32.0);
                        ui.horizontal(|ui| {
                            ui.label(RichText::new(kind_icon(item.kind)).size(18.0));
                            ui.vertical(|ui| {
                                ui.add(egui::Label::new(RichText::new(&item.name).strong()).truncate());
                                let length = if item.kind == MediaKind::Image { "Picture".to_string() } else {
                                    format!("{} · {}", kind_name(item.kind), rate.timecode(item.duration))
                                };
                                let detail = if missing { RichText::new(format!("{length} · missing")).color(theme::DANGER) } else { RichText::new(length).color(theme::TEXT_DIM) };
                                ui.label(detail.size(11.0));
                            });
                        });
                    });
                }).response;
                let r = ui.interact(response.rect, id.with("click"), Sense::click());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to place", kind_name(item.kind), item.name)));
                if r.double_clicked() { place = Some(item.id); }
                r.on_hover_text("Double-click to put it on the timeline at the playhead, or drag it there");
                ui.add_space(2.0);
            }
        });
        if let Some(id) = place { editor.place_media(id, None, None); }
        import
    }
}
