//! The project's media on the left: what was imported, its kind and length. Drag an item onto the timeline to place
//! it, or double-click it to open it in the Source monitor.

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
    /// Double-clicked: to open in the Source monitor (the editor screen takes it).
    pub opened: Option<Id>,
}

pub fn kind_icon(kind: MediaKind) -> &'static str {
    match kind {
        MediaKind::Video => icons::FILM, MediaKind::Audio => icons::MUSIC, MediaKind::Image => icons::IMAGE, MediaKind::Title => icons::TYPE,
        MediaKind::Adjustment => icons::SPARKLES, MediaKind::Sequence => icons::LAYERS,
    }
}

/// The colour of a kind's icon, the same as its clips'.
pub fn kind_colour(kind: MediaKind) -> egui::Color32 {
    match kind {
        MediaKind::Video => theme::ACCENT,
        MediaKind::Audio => egui::Color32::from_rgb(110, 220, 180),
        MediaKind::Image => egui::Color32::from_rgb(190, 150, 255),
        MediaKind::Title => egui::Color32::from_rgb(200, 140, 240),
        MediaKind::Adjustment => egui::Color32::from_rgb(240, 190, 110),
        MediaKind::Sequence => egui::Color32::from_rgb(120, 180, 250),
    }
}

pub fn kind_name(kind: MediaKind) -> &'static str {
    match kind {
        MediaKind::Video => "Video", MediaKind::Audio => "Sound", MediaKind::Image => "Picture", MediaKind::Title => "Title",
        MediaKind::Adjustment => "Adjustment layer", MediaKind::Sequence => "Nested sequence",
    }
}

impl MediaBin {
    /// True when the Import button was pressed.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) -> bool {
        let mut import = false;
        ui.horizontal(|ui| {
            let r = widgets::flat_tool(ui, icons::DOWNLOAD, "Import", "Import media (Ctrl+I)", true, true, Some(theme::ACCENT));
            import = r.clicked();
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text(RichText::new(format!("{}  Search", icons::SEARCH)).color(theme::TEXT_FAINT))
                .desired_width(f32::INFINITY).margin(egui::vec2(8.0, 4.0)).background_color(egui::Color32::from_rgb(17, 21, 30)));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search the media"));
        });
        ui.add_space(6.0);
        let rate = editor.project().settings.frame_rate;
        let items: Vec<_> = editor.project().media.iter()
            .filter(|m| m.kind != MediaKind::Title)
            .filter(|m| self.filter.is_empty() || m.name.to_lowercase().contains(&self.filter.to_lowercase()))
            .cloned().collect();
        // Column headings, as in a desktop file list.
        let head = ui.allocate_exact_size(egui::vec2(ui.available_width(), 20.0), Sense::hover()).0;
        let p = ui.painter();
        let small = widgets::spaced("NAME", theme::bold(10.0), theme::TEXT_FAINT, 0.8);
        let g = p.layout_job(small);
        p.galley(egui::pos2(head.min.x + 34.0, head.center().y - g.size().y / 2.0), g, theme::TEXT_FAINT);
        let g = p.layout_job(widgets::spaced("LENGTH", theme::bold(10.0), theme::TEXT_FAINT, 0.8));
        p.galley(egui::pos2(head.max.x - 8.0 - g.size().x, head.center().y - g.size().y / 2.0), g, theme::TEXT_FAINT);
        p.hline(head.x_range(), head.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        ui.add_space(2.0);
        if items.is_empty() {
            if self.filter.is_empty() {
                widgets::empty_state(ui, icons::DOWNLOAD, "No media yet", "Import files, or drop them on the window.");
            } else {
                widgets::empty_state(ui, icons::SEARCH, "Nothing found", "No media has that in its name.");
            }
            return import;
        }
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 1.0;
            for item in items.iter() {
                let id = egui::Id::new(("bin-item", item.id));
                let missing = !self.files.exists(&editor.media_path(item));
                let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 6.0), Sense::hover());
                    let hovered = ui.rect_contains_pointer(rect);
                    let p = ui.painter();
                    if hovered { p.rect_filled(rect, theme::RADIUS, theme::HOVER); }
                    // The kind's icon on a small tile of its colour.
                    let tile = egui::Rect::from_center_size(egui::pos2(rect.min.x + 15.0, rect.center().y), egui::vec2(22.0, 22.0));
                    p.rect_filled(tile, theme::RADIUS, kind_colour(item.kind).gamma_multiply(0.18));
                    p.text(tile.center(), egui::Align2::CENTER_CENTER, kind_icon(item.kind), egui::FontId::proportional(theme::ICON_SIZE - 1.0), kind_colour(item.kind));
                    let length = if item.kind == MediaKind::Image { "Still".to_string() } else { rate.timecode(item.duration) };
                    let len = p.text(egui::pos2(rect.max.x - 8.0, rect.center().y), egui::Align2::RIGHT_CENTER, length,
                        theme::timecode(10.5), theme::TEXT_DIM);
                    let colour = theme::TEXT;
                    if missing {
                        // A small red mark for media whose file isn't there; the tooltip says so in words.
                        p.circle_filled(egui::pos2(len.min.x - 8.0, rect.center().y), 2.5, theme::DANGER);
                    }
                    let mut job = egui::text::LayoutJob::simple_singleline(item.name.clone(), egui::FontId::proportional(theme::TEXT_SIZE), colour);
                    job.wrap = egui::text::TextWrapping::truncate_at_width((len.min.x - rect.min.x - 40.0).max(20.0));
                    let galley = p.layout_job(job);
                    p.galley(egui::pos2(rect.min.x + 34.0, rect.center().y - galley.size().y / 2.0), galley, colour);
                }).response;
                let r = ui.interact(response.rect, id.with("click"), Sense::click());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to open in the Source monitor", kind_name(item.kind), item.name)));
                if r.double_clicked() { self.opened = Some(item.id); }
                let tip = if missing { format!("{} · missing: the file isn't in the project's media folder", item.file_name) } else {
                    format!("{} · {}\nDouble-click to open it in the Source monitor, or drag it onto the timeline", kind_name(item.kind), item.file_name)
                };
                r.on_hover_text(tip);
            }
        });
        import
    }
}
