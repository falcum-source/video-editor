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
    /// The bin shown and its folders (bins_ui.rs).
    pub bins: super::bins_ui::BinsView,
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
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text(format!("{}  Search", icons::SEARCH))
                .desired_width(f32::INFINITY).margin(egui::vec2(4.0, 2.0)));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search the media"));
        });
        ui.add_space(2.0);
        self.bins.path_bar(ui, editor);
        let rate = editor.project().settings.frame_rate;
        // The bin's own media; a search looks in every bin, as Premiere's does.
        let current = self.bins.current;
        let items: Vec<_> = editor.project().media.iter()
            .filter(|m| m.kind != MediaKind::Title)
            .filter(|m| if self.filter.is_empty() { editor.project().bin_of(m.id) == current } else { m.name.to_lowercase().contains(&self.filter.to_lowercase()) })
            .cloned().collect();
        let panel = editor.project().panel();
        let has_bins = !editor.project().bin_contents(current, Default::default()).bins.is_empty();
        // Column headings, as in a desktop file list.
        let head = ui.allocate_exact_size(egui::vec2(ui.available_width(), 18.0), Sense::hover()).0;
        let p = ui.painter();
        p.rect_filled(head, 0, theme::BG);
        let small = egui::FontId::proportional(theme::SMALL_SIZE);
        p.text(egui::pos2(head.min.x + 24.0, head.center().y), egui::Align2::LEFT_CENTER, "Name", small.clone(), theme::TEXT_DIM);
        p.text(egui::pos2(head.max.x - 6.0, head.center().y), egui::Align2::RIGHT_CENTER, "Length", small, theme::TEXT_DIM);
        if items.is_empty() && !has_bins && current.is_none() {
            ui.add_space(16.0);
            ui.vertical_centered(|ui| {
                ui.label(RichText::new("No media yet").color(theme::TEXT_DIM));
                ui.label(RichText::new("Import files, or drop them on the window.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            });
            return import;
        }
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            if self.filter.is_empty() { self.bins.bin_rows(ui, editor); }
            for (n, item) in items.iter().enumerate() {
                let label = panel.entry(item.id).and_then(|e| e.label);
                let id = egui::Id::new(("bin-item", item.id));
                let missing = !self.files.exists(&editor.media_path(item));
                let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::hover());
                    let hovered = ui.rect_contains_pointer(rect);
                    let p = ui.painter();
                    if hovered { p.rect_filled(rect, 0, theme::HOVER); } else if n % 2 == 1 { p.rect_filled(rect, 0, egui::Color32::from_rgb(26, 30, 40)); }
                    // Its colour label, a strip at the left edge.
                    if let Some(l) = label {
                        p.rect_filled(egui::Rect::from_min_size(rect.min, egui::vec2(3.0, rect.height())), 0, super::bins_ui::label_colour(l));
                    }
                    p.text(egui::pos2(rect.min.x + 6.0, rect.center().y), egui::Align2::LEFT_CENTER, kind_icon(item.kind),
                        egui::FontId::proportional(theme::ICON_SIZE), kind_colour(item.kind));
                    let length = if item.kind == MediaKind::Image { "Still".to_string() } else { rate.timecode(item.duration) };
                    let len = p.text(egui::pos2(rect.max.x - 6.0, rect.center().y), egui::Align2::RIGHT_CENTER, length,
                        egui::FontId::monospace(10.5), theme::TEXT_DIM);
                    let colour = theme::TEXT;
                    if missing {
                        // A small red mark for media whose file isn't there; the tooltip says so in words.
                        p.circle_filled(egui::pos2(len.min.x - 8.0, rect.center().y), 2.5, theme::DANGER);
                    }
                    let mut job = egui::text::LayoutJob::simple_singleline(item.name.clone(), egui::FontId::proportional(theme::TEXT_SIZE), colour);
                    job.wrap = egui::text::TextWrapping::truncate_at_width((len.min.x - rect.min.x - 40.0).max(20.0));
                    let galley = p.layout_job(job);
                    p.galley(egui::pos2(rect.min.x + 24.0, rect.center().y - galley.size().y / 2.0), galley, colour);
                }).response;
                let r = ui.interact(response.rect, id.with("click"), Sense::click());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to open in the Source monitor", kind_name(item.kind), item.name)));
                if r.double_clicked() { self.opened = Some(item.id); }
                let tip = if missing { format!("{} · missing: the file isn't in the project's media folder", item.file_name) } else {
                    format!("{} · {}\nDouble-click to open it in the Source monitor, or drag it onto the timeline", kind_name(item.kind), item.file_name)
                };
                let r = r.on_hover_text(tip);
                r.context_menu(|ui| self.bins.item_menu(ui, editor, item.id));
            }
        });
        import
    }
}
