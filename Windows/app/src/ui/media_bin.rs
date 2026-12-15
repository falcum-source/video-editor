//! The project's media on the left: what was imported, its kind and length. Double-click an item, or drag it onto
//! the timeline, to place it.

use super::{icons, theme, widgets};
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
    match kind { MediaKind::Video => icons::FILM, MediaKind::Audio => icons::MUSIC, MediaKind::Image => icons::IMAGE, MediaKind::Title => icons::TYPE }
}

/// The colour of a kind's icon, the same as its clips'.
pub fn kind_colour(kind: MediaKind) -> egui::Color32 {
    match kind {
        MediaKind::Video => theme::ACCENT,
        MediaKind::Audio => egui::Color32::from_rgb(110, 220, 180),
        MediaKind::Image => egui::Color32::from_rgb(190, 150, 255),
        MediaKind::Title => egui::Color32::from_rgb(200, 140, 240),
    }
}

pub fn kind_name(kind: MediaKind) -> &'static str {
    match kind { MediaKind::Video => "Video", MediaKind::Audio => "Sound", MediaKind::Image => "Picture", MediaKind::Title => "Title" }
}

impl MediaBin {
    /// True when the Import button was pressed.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) -> bool {
        ui.add_space(6.0);
        let button = egui::Button::new(RichText::new(format!("{}  Import media", icons::DOWNLOAD)).size(14.0).color(theme::ACCENT))
            .fill(theme::RAISED).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).min_size(egui::vec2(ui.available_width(), theme::TOUCH));
        let r = ui.add(button);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Import media (Ctrl+I)"));
        let import = r.on_hover_text("Import media (Ctrl+I)").clicked();
        if editor.project().media.len() > 6 {
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text(format!("{}  Search", icons::SEARCH)).desired_width(f32::INFINITY));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search the media"));
        }
        widgets::section(ui, "Media");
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
                    widgets::card().inner_margin(egui::Margin::symmetric(10, 6)).show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        ui.set_min_height(32.0);
                        ui.horizontal(|ui| {
                            ui.label(RichText::new(kind_icon(item.kind)).size(18.0).color(kind_colour(item.kind)));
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
