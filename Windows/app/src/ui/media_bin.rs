//! The Project panel: the project's media in bins (folders), smart bins (saved searches), with colour labels,
//! ratings and flags, a search, subclips and "Remove unused media". The rules are the core's (editor_core::bins);
//! every change is one undo step. Double-click a file to open it in the Source monitor (a subclip is placed), or
//! drag it onto the timeline to place it; drag an item onto a bin to move it there; double-click a bin to open it.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::bins::{BinResult, MediaCategory, MediaFilter, MediaFlag, MediaLabel, MediaSort, MediaSortKey, PanelItem, UsageFilter};
use editor_core::{Id, MediaKind, Project, Time};
use egui::{Color32, RichText, Sense};

/// What is carried while a media item or subclip is dragged to the timeline or onto a bin.
#[derive(Clone, Copy, Debug)]
pub struct MediaDrag(pub Id);

/// A smart bin being made or changed.
struct SmartDraft {
    /// The smart bin being changed (None: a new one).
    editing: Option<Id>,
    name: String,
    filter: MediaFilter,
}

#[derive(Default)]
pub struct MediaBin {
    filter: String,
    files: widgets::FileCheck,
    /// The bin shown (None: the top), or the smart bin shown.
    bin: Option<Id>,
    smart: Option<Id>,
    sort: MediaSort,
    selected: Option<Id>,
    /// An item or bin being renamed, and the name typed so far.
    renaming: Option<(Id, String)>,
    draft: Option<SmartDraft>,
    /// Double-clicked media: to open in the Source monitor (the editor screen takes it).
    pub opened: Option<Id>,
    /// Icon view (tiles with pictures) instead of the list.
    icons_view: bool,
    thumbs: super::timeline::thumbs::Thumbs,
}

/// Where a double-click goes: a bin (None: the top) and the smart bin in it, if any.
type Enter = (Option<Id>, Option<Id>);

/// The smallest width of a tile in icon view (tiles stretch to fill a row).
const TILE_MIN: f32 = 118.0;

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

pub fn label_colour(l: MediaLabel) -> Color32 { let [r, g, b] = l.rgb(); Color32::from_rgb(r, g, b) }

/// A change to the project's panel (bins, labels, subclips…) as one undo step; its reason is shown when it fails.
fn change<T>(editor: &mut Editor, name: &str, f: impl FnOnce(&mut Project) -> BinResult<T>) -> Option<T> {
    editor.apply_change(name, |p| f(p).map_err(|e| e.to_string()))
}

/// What a row of the list is.
enum Row { Up, Bin(editor_core::bins::Bin), Smart(editor_core::bins::SmartBin), Item(PanelItem) }

impl MediaBin {
    /// True when the Import button was pressed.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &crate::media::FrameServer) -> bool {
        let mut import = false;
        // A bin that went away (an undo) is left.
        if self.bin.is_some_and(|b| editor.project().panel().bin(b).is_none()) { self.bin = None; }
        if self.smart.is_some_and(|b| editor.project().panel().smart_bin(b).is_none()) { self.smart = None; }
        ui.horizontal(|ui| {
            let r = widgets::flat_tool(ui, icons::DOWNLOAD, "Import", "Import media (Ctrl+I)", true, true, Some(theme::ACCENT));
            import = r.clicked();
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text(RichText::new(format!("{}  Search", icons::SEARCH)).color(theme::TEXT_FAINT))
                .desired_width((ui.available_width() - 5.0 * theme::CONTROL - 16.0).max(80.0)).margin(egui::vec2(8.0, 4.0)).background_color(Color32::from_rgb(17, 21, 30)));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search the media"));
            let icons_view = &mut self.icons_view;
            widgets::tool_group(ui, |ui| {
                if widgets::tool_toggle(ui, icons::LIST, "List view", !*icons_view).clicked() { *icons_view = false; }
                if widgets::tool_toggle(ui, icons::GRID, "Icon view: pictures of the media (move the pointer over one to look through it)", *icons_view).clicked() { *icons_view = true; }
            });
            self.menu_button(ui, editor);
        });
        ui.add_space(2.0);
        self.breadcrumb(ui, editor);
        let searching = !self.filter.trim().is_empty();
        let rows = self.rows(editor.project(), searching);
        ui.add_space(4.0);
        self.column_heads(ui);
        if rows.is_empty() {
            let (icon, a, b) = if searching { (icons::SEARCH, "Nothing found", "Try other words, or search everywhere.") }
                else if self.bin.is_some() || self.smart.is_some() { (icons::FOLDER, "This bin is empty", "Drag media here from the top of the list.") }
                else { (icons::DOWNLOAD, "No media yet", "Import files, or drop them on the window.") };
            widgets::empty_state(ui, icon, a, b);
            self.smart_window(ui.ctx(), editor);
            return import;
        }
        if self.icons_view {
            self.thumbs.begin_frame();
            let (place, enter) = self.grid(ui, editor, frames, &rows);
            self.thumbs.end_frame(ui.ctx(), false);
            self.finish(editor, place, enter);
            self.smart_window(ui.ctx(), editor);
            return import;
        }
        let mut place = None;
        let mut enter: Option<(Option<Id>, Option<Id>)> = None;
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            for (n, row) in rows.iter().enumerate() {
                match row {
                    Row::Up => {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::click());
                        paint_row(ui, rect, n, r.hovered(), self.drop_hot(&r), icons::LEFT, theme::TEXT_DIM, "Up one level", None, "", false);
                        let parent = self.bin.and_then(|b| editor.project().panel().bin(b).and_then(|b| b.parent));
                        if r.double_clicked() || r.clicked() { enter = Some((parent, None)); }
                        if let Some(drag) = r.dnd_release_payload::<MediaDrag>() {
                            change(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], parent));
                        }
                    }
                    Row::Bin(bin) => {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::click());
                        let renaming = self.renaming.as_ref().is_some_and(|(id, _)| *id == bin.id);
                        paint_row(ui, rect, n, r.hovered(), self.drop_hot(&r), icons::FOLDER, theme::AMBER,
                            if renaming { "" } else { &bin.name }, bin.label, "", false);
                        if renaming { self.rename_field(ui, editor, rect); }
                        if r.double_clicked() { enter = Some((Some(bin.id), None)); }
                        if let Some(drag) = r.dnd_release_payload::<MediaDrag>() {
                            change(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], Some(bin.id)));
                        }
                        let bid = bin.id;
                        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Bin {}, double-click to open", bin.name)));
                        egui::Popup::context_menu(&r).show(|ui| self.bin_menu(ui, editor, bid, bin.name.clone(), false));
                    }
                    Row::Smart(bin) => {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::click());
                        let renaming = self.renaming.as_ref().is_some_and(|(id, _)| *id == bin.id);
                        paint_row(ui, rect, n, r.hovered(), false, icons::SEARCH, theme::ACCENT, if renaming { "" } else { &bin.name }, None, "smart", false);
                        if renaming { self.rename_field(ui, editor, rect); }
                        if r.double_clicked() { enter = Some((bin.parent, Some(bin.id))); }
                        let bid = bin.id;
                        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Smart bin {}, double-click to open", bin.name)));
                        egui::Popup::context_menu(&r).show(|ui| self.bin_menu(ui, editor, bid, bin.name.clone(), true));
                    }
                    Row::Item(item) => {
                        let missing = !item.is_subclip && editor.project().media_item(item.media_id)
                            .is_some_and(|m| !self.files.exists(&editor.media_path(m)));
                        let id = egui::Id::new(("bin-item", item.id));
                        let renaming = self.renaming.as_ref().is_some_and(|(rid, _)| *rid == item.id);
                        let rate = editor.project().settings.frame_rate;
                        let length = if item.kind == MediaKind::Image { "Still".to_string() } else { rate.timecode(item.duration) };
                        let selected = self.selected == Some(item.id);
                        let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                            let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::hover());
                            let hovered = ui.rect_contains_pointer(rect);
                            let icon = if item.is_subclip { icons::SCISSORS } else { kind_icon(item.kind) };
                            let name = if renaming { "" } else { item.name.as_str() };
                            paint_row(ui, rect, n, hovered, false, icon, kind_colour(item.kind), name, item.label, &length, selected);
                            if missing { ui.painter().circle_filled(egui::pos2(rect.max.x - 84.0, rect.center().y), 2.5, theme::DANGER); }
                            if item.flag == MediaFlag::Favorite { ui.painter().text(egui::pos2(rect.max.x - 90.0, rect.center().y), egui::Align2::RIGHT_CENTER, "★", egui::FontId::proportional(11.0), theme::AMBER); }
                            if item.flag == MediaFlag::Reject { ui.painter().text(egui::pos2(rect.max.x - 90.0, rect.center().y), egui::Align2::RIGHT_CENTER, "✕", egui::FontId::proportional(11.0), theme::DANGER); }
                            if renaming { self.rename_field(ui, editor, rect); }
                        }).response;
                        let r = ui.interact(response.rect, id.with("click"), Sense::click());
                        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to place", kind_name(item.kind), item.name)));
                        if r.clicked() { self.selected = Some(item.id); }
                        if r.double_clicked() { place = Some(item.id); }
                        let uses = item.usage_count;
                        let tip = if missing { format!("{} · missing: the file isn't in the project's media folder", item.name) } else {
                            format!("{}{} · used {} time{}\nDouble-click to put it on the timeline at the playhead, or drag it there; right-click for more",
                                if item.is_subclip { "Subclip of " } else { "" }, kind_name(item.kind), uses, if uses == 1 { "" } else { "s" })
                        };
                        r.clone().on_hover_text(tip);
                        let item = item.clone();
                        egui::Popup::context_menu(&r).show(|ui| self.item_menu(ui, editor, &item, &mut place));
                    }
                }
            }
        });
        self.finish(editor, place, enter);
        self.smart_window(ui.ctx(), editor);
        import
    }

    /// After the list or the grid: go into the bin double-clicked, open or place the item double-clicked.
    fn finish(&mut self, editor: &mut Editor, place: Option<Id>, enter: Option<Enter>) {
        if let Some((bin, smart)) = enter { self.bin = bin; self.smart = smart; self.filter.clear(); }
        // A media file opens in the Source monitor; a subclip (already a chosen part) is placed.
        if let Some(id) = place {
            if editor.project().media_item(id).is_some() { self.opened = Some(id); } else { editor.place_media(id, None, None); }
        }
    }

    /// The column headings, as in a desktop file list: click Name or Length to sort by it (again: the other way);
    /// right-click for every way of sorting. In icon view, one "Sort" heading opens the same menu.
    fn column_heads(&mut self, ui: &mut egui::Ui) {
        let (head, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 20.0), Sense::hover());
        ui.painter().hline(head.x_range(), head.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        let arrow = if self.sort.ascending { format!(" {}", icons::ARROW_UP) } else { format!(" {}", icons::ARROW_DOWN) };
        let icons_view = self.icons_view;
        let sort_title = format!("Sort: {}", self.sort.key.title());
        let mut heading = |ui: &mut egui::Ui, text: &str, key: Option<MediaSortKey>, x: f32, right: bool| {
            let on = key.is_some_and(|k| k == self.sort.key) || (key.is_none() && icons_view);
            let words = if on { format!("{}{}", text.to_uppercase(), arrow) } else { text.to_uppercase() };
            let colour = if on { theme::ACCENT } else { theme::TEXT_FAINT };
            let g = ui.painter().layout_job(widgets::spaced(&words, theme::bold(10.0), colour, 0.8));
            let at = if right { egui::pos2(x - g.size().x, head.center().y - g.size().y / 2.0) } else { egui::pos2(x, head.center().y - g.size().y / 2.0) };
            let rect = egui::Rect::from_min_size(at, g.size()).expand2(egui::vec2(4.0, 3.0));
            let r = ui.interact(rect, ui.id().with(("bin-head", text)), Sense::click());
            if r.hovered() { ui.painter().rect_filled(rect, 3, theme::HOVER); }
            ui.painter().galley(at, g, colour);
            let label = match key { Some(k) => format!("Sort by {}", k.title().to_lowercase()), None => "Sort the media".into() };
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, &label));
            let r = r.on_hover_text(format!("{label} (right-click: every way of sorting)"));
            match key {
                Some(k) if r.clicked() => self.sort = if self.sort.key == k { MediaSort { key: k, ascending: !self.sort.ascending } } else { MediaSort { key: k, ascending: true } },
                None if r.clicked() => egui::Popup::open_id(ui.ctx(), ui.id().with("bin-sort-menu")),
                _ => {}
            }
            r
        };
        let rs = if icons_view {
            vec![heading(ui, &sort_title, None, head.min.x + 4.0, false)]
        } else {
            vec![heading(ui, "Name", Some(MediaSortKey::Name), head.min.x + 34.0, false), heading(ui, "Length", Some(MediaSortKey::Duration), head.max.x - 8.0, true)]
        };
        let whole = ui.interact(head, ui.id().with("bin-sort"), Sense::click());
        egui::Popup::context_menu(&whole).show(|ui| self.sort_menu(ui));
        for r in rs {
            egui::Popup::context_menu(&r).show(|ui| self.sort_menu(ui));
            egui::Popup::menu(&r).id(ui.id().with("bin-sort-menu")).show(|ui| self.sort_menu(ui));
        }
    }

    /// Icon view: a tile a bin or item, in rows that fill the panel. A video tile shows the frame under the pointer
    /// as it moves across (hover scrub). The same clicks, drags and menus as the list.
    fn grid(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &crate::media::FrameServer, rows: &[Row])
        -> (Option<Id>, Option<Enter>) {
        let mut place = None;
        let mut enter = None;
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.add_space(4.0);
            let gap = 8.0;
            let width = ui.available_width() - 2.0;
            let columns = (((width + gap) / (TILE_MIN + gap)).floor() as usize).max(1);
            let w = (width - gap * (columns - 1) as f32) / columns as f32;
            let picture_h = (w * 9.0 / 16.0).round();
            let tile = egui::vec2(w, picture_h + 38.0);
            for chunk in rows.chunks(columns) {
                let (line, _) = ui.allocate_exact_size(egui::vec2(width, tile.y), Sense::hover());
                for (i, row) in chunk.iter().enumerate() {
                    let rect = egui::Rect::from_min_size(line.min + egui::vec2(i as f32 * (w + gap), 0.0), tile);
                    self.tile(ui, editor, frames, row, rect, picture_h, &mut place, &mut enter);
                }
                ui.add_space(gap);
            }
        });
        (place, enter)
    }

    #[allow(clippy::too_many_arguments)]
    fn tile(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &crate::media::FrameServer, row: &Row, rect: egui::Rect, picture_h: f32,
        place: &mut Option<Id>, enter: &mut Option<Enter>) {
        let (key, name, label): (egui::Id, String, Option<MediaLabel>) = match row {
            Row::Up => (ui.id().with("tile-up"), "Up one level".into(), None),
            Row::Bin(b) => (ui.id().with(("tile-bin", b.id)), b.name.clone(), b.label),
            Row::Smart(b) => (ui.id().with(("tile-smart", b.id)), b.name.clone(), None),
            Row::Item(item) => (egui::Id::new(("bin-item", item.id)), item.name.clone(), item.label),
        };
        let item = match row { Row::Item(i) => Some(i.clone()), _ => None };
        let r = ui.interact(rect, key, if item.is_some() { Sense::click_and_drag() } else { Sense::click() });
        let selected = item.as_ref().is_some_and(|i| self.selected == Some(i.id));
        let drop_hot = !matches!(row, Row::Item(_) | Row::Smart(_)) && self.drop_hot(&r);
        let p = ui.painter();
        let radius = theme::RADIUS + 1;
        p.rect_filled(rect, radius, if drop_hot { theme::ACCENT_DIM } else if r.hovered() { theme::SURFACE } else { Color32::TRANSPARENT });
        let picture = egui::Rect::from_min_size(rect.min, egui::vec2(rect.width(), picture_h));
        // The picture: a frame of the media, or the kind's icon on its colour.
        let mut drawn = false;
        if let Some(it) = &item {
            let media = editor.project().media_item(it.media_id).cloned();
            if let Some(m) = media.filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Image)) {
                let path = editor.media_path(&m);
                if self.files.exists(&path) {
                    let start = it.source_range.map(|r| r.start).unwrap_or(Time::ZERO);
                    let length = it.source_range.map(|r| r.duration).unwrap_or(it.duration);
                    // Hover scrub: the pointer's place across the tile picks the moment.
                    let f = r.hover_pos().filter(|_| m.kind == MediaKind::Video)
                        .map(|q| ((q.x - picture.min.x) / picture.width().max(1.0)).clamp(0.0, 1.0) as f64).unwrap_or(0.1);
                    let t = start + Time((length.0 as f64 * f) as i64);
                    if let Some(tex) = self.thumbs.get(ui.ctx(), frames, &path, t) {
                        let shape = egui::epaint::RectShape::filled(picture, radius, Color32::WHITE).with_texture(tex, egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)));
                        p.add(shape);
                        drawn = true;
                        if r.hovered() && m.kind == MediaKind::Video {
                            let x = picture.min.x + picture.width() * f as f32;
                            p.vline(x, picture.y_range(), egui::Stroke::new(1.5_f32, theme::PLAYHEAD));
                        }
                    }
                }
            }
        }
        if !drawn {
            let (icon, colour) = match row {
                Row::Up => (icons::LEFT, theme::TEXT_DIM),
                Row::Bin(_) => (icons::FOLDER, theme::AMBER),
                Row::Smart(_) => (icons::SEARCH, theme::ACCENT),
                Row::Item(i) => (if i.is_subclip { icons::SCISSORS } else { kind_icon(i.kind) }, kind_colour(i.kind)),
            };
            widgets::gradient_rect(p, picture, radius as f32, colour.gamma_multiply(0.20), colour.gamma_multiply(0.08));
            p.text(picture.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional((picture_h * 0.32).clamp(16.0, 34.0)), colour);
        }
        let edge = if selected { egui::Stroke::new(2.0_f32, theme::ACCENT) } else { egui::Stroke::new(1.0_f32, if r.hovered() { theme::LINE_STRONG } else { theme::LINE }) };
        p.rect_stroke(picture, radius, edge, egui::StrokeKind::Inside);
        if let Some(l) = label { p.rect_filled(egui::Rect::from_min_size(picture.left_bottom() - egui::vec2(0.0, 3.0), egui::vec2(picture.width(), 3.0)), 0, label_colour(l)); }
        // The length on the picture's corner, and the name under it.
        if let Some(it) = &item {
            let rate = editor.project().settings.frame_rate;
            let length = if it.kind == MediaKind::Image { "Still".to_string() } else { rate.timecode(it.duration) };
            let g = p.layout_no_wrap(length, theme::timecode(10.0), Color32::WHITE);
            let chip = egui::Rect::from_min_size(picture.right_bottom() - g.size() - egui::vec2(10.0, 8.0), g.size() + egui::vec2(6.0, 2.0));
            p.rect_filled(chip, 3, Color32::from_black_alpha(170));
            p.galley(chip.min + egui::vec2(3.0, 1.0), g, Color32::WHITE);
            if it.flag == MediaFlag::Favorite { p.text(picture.left_top() + egui::vec2(8.0, 9.0), egui::Align2::LEFT_CENTER, "★", egui::FontId::proportional(12.0), theme::AMBER); }
            let missing = !it.is_subclip && editor.project().media_item(it.media_id).is_some_and(|m| !self.files.exists(&editor.media_path(m)));
            if missing { p.circle_filled(picture.right_top() + egui::vec2(-9.0, 9.0), 3.5, theme::DANGER); }
        }
        let renaming = self.renaming.as_ref().is_some_and(|(id, _)| match row { Row::Bin(b) => *id == b.id, Row::Smart(b) => *id == b.id, Row::Item(i) => *id == i.id, Row::Up => false });
        let name_rect = egui::Rect::from_min_max(egui::pos2(rect.min.x + 2.0, picture.max.y + 4.0), egui::pos2(rect.max.x - 2.0, picture.max.y + 24.0));
        if renaming {
            self.rename_field(ui, editor, name_rect);
        } else {
            let mut job = egui::text::LayoutJob::simple_singleline(name.clone(), egui::FontId::proportional(theme::LABEL_SIZE), theme::TEXT);
            job.wrap = egui::text::TextWrapping::truncate_at_width(name_rect.width());
            let g = ui.painter().layout_job(job);
            ui.painter().galley(egui::pos2(name_rect.min.x, name_rect.center().y - g.size().y / 2.0), g, theme::TEXT);
        }
        // What a click, a double-click, a drop and a right-click do: as in the list.
        match row {
            Row::Up => {
                let parent = self.bin.and_then(|b| editor.project().panel().bin(b).and_then(|b| b.parent));
                if r.double_clicked() || r.clicked() { *enter = Some((parent, None)); }
                if let Some(drag) = r.dnd_release_payload::<MediaDrag>() { change(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], parent)); }
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Up one level"));
            }
            Row::Bin(bin) => {
                if r.double_clicked() { *enter = Some((Some(bin.id), None)); }
                if let Some(drag) = r.dnd_release_payload::<MediaDrag>() { change(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], Some(bin.id))); }
                let (bid, bname) = (bin.id, bin.name.clone());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Bin {bname}, double-click to open")));
                egui::Popup::context_menu(&r).show(|ui| self.bin_menu(ui, editor, bid, bin.name.clone(), false));
            }
            Row::Smart(bin) => {
                if r.double_clicked() { *enter = Some((bin.parent, Some(bin.id))); }
                let bid = bin.id;
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Smart bin {}, double-click to open", bin.name)));
                egui::Popup::context_menu(&r).show(|ui| self.bin_menu(ui, editor, bid, bin.name.clone(), true));
            }
            Row::Item(it) => {
                if r.drag_started() { r.dnd_set_drag_payload(MediaDrag(it.id)); }
                if r.clicked() { self.selected = Some(it.id); }
                if r.double_clicked() { *place = Some(it.id); }
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to place", kind_name(it.kind), it.name)));
                let uses = it.usage_count;
                let tip = format!("{}{} · used {} time{}\nDouble-click to open it, or drag it onto the timeline; right-click for more",
                    if it.is_subclip { "Subclip of " } else { "" }, kind_name(it.kind), uses, if uses == 1 { "" } else { "s" });
                let r = r.on_hover_text(tip);
                let it = it.clone();
                egui::Popup::context_menu(&r).show(|ui| self.item_menu(ui, editor, &it, place));
            }
        }
    }

    /// Icon view, for the build's screenshot of it.
    pub fn show_icons(&mut self) { self.icons_view = true; }

    fn drop_hot(&self, r: &egui::Response) -> bool { r.dnd_hover_payload::<MediaDrag>().is_some() }

    /// What the list shows: the way up, bins, smart bins, then the items (a search looks in the whole project).
    fn rows(&self, p: &Project, searching: bool) -> Vec<Row> {
        let mut rows = vec![];
        if searching {
            let filter = MediaFilter { text: self.filter.clone(), ..Default::default() };
            rows.extend(p.panel_items_matching(&filter, self.sort).into_iter().filter(|i| i.kind != MediaKind::Title).map(Row::Item));
            return rows;
        }
        if let Some(smart) = self.smart {
            rows.push(Row::Up);
            rows.extend(p.smart_bin_items(smart).into_iter().filter(|i| i.kind != MediaKind::Title).map(Row::Item));
            return rows;
        }
        if self.bin.is_some() { rows.push(Row::Up); }
        let contents = p.bin_contents(self.bin, self.sort);
        rows.extend(contents.bins.into_iter().map(Row::Bin));
        rows.extend(contents.smart_bins.into_iter().map(Row::Smart));
        rows.extend(contents.items.into_iter().filter(|i| i.kind != MediaKind::Title).map(Row::Item));
        rows
    }

    /// "Project › Bin › Inner": click a name to go there.
    fn breadcrumb(&mut self, ui: &mut egui::Ui, editor: &Editor) {
        if self.bin.is_none() && self.smart.is_none() { return; }
        let path = editor.project().bin_path(self.bin);
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing.x = 2.0;
            if ui.link(RichText::new("Project").size(theme::SMALL_SIZE)).clicked() { self.bin = None; self.smart = None; }
            for b in &path {
                ui.label(RichText::new("›").color(theme::TEXT_DIM));
                if ui.link(RichText::new(&b.name).size(theme::SMALL_SIZE)).clicked() { self.bin = Some(b.id); self.smart = None; }
            }
            if let Some(s) = self.smart.and_then(|s| editor.project().panel().smart_bin(s).cloned()) {
                ui.label(RichText::new("›").color(theme::TEXT_DIM));
                ui.label(RichText::new(s.name).size(theme::SMALL_SIZE));
            }
        });
    }

    /// The "⋯" menu beside the search: new bin, new smart bin, remove unused media.
    fn menu_button(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let b = widgets::icon_button(ui, icons::FOLDER_PLUS, "Bins and more", true);
        egui::Popup::menu(&b).show(|ui| {
            ui.set_min_width(200.0);
            if widgets::menu_item(ui, "New bin", "", self.smart.is_none()) {
                let parent = self.bin;
                if let Some(id) = change(editor, "New bin", |p| p.add_bin("", parent)) { self.renaming = Some((id, "Bin".into())); }
                ui.close();
            }
            if widgets::menu_item(ui, "New smart bin…", "", true) {
                self.draft = Some(SmartDraft { editing: None, name: String::new(), filter: MediaFilter { text: self.filter.clone(), ..Default::default() } });
                ui.close();
            }
            ui.separator();
            let whole = editor.open_sequence().is_none();
            let unused = if whole { editor.project().unused_media().len() } else { 0 };
            if widgets::menu_item(ui, &format!("Remove unused media ({unused})"), "", whole && unused > 0) {
                change(editor, "Remove unused media", |p| { p.remove_unused_media(); Ok(()) });
                ui.close();
            }
            ui.separator();
            ui.label(RichText::new("Sort by").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            self.sort_menu(ui);
        });
    }

    fn sort_menu(&mut self, ui: &mut egui::Ui) {
        for key in [MediaSortKey::Name, MediaSortKey::DateAdded, MediaSortKey::Duration, MediaSortKey::Kind, MediaSortKey::Usage, MediaSortKey::Rating, MediaSortKey::Label] {
            let on = self.sort.key == key;
            if widgets::menu_check(ui, key.title(), if on { if self.sort.ascending { "▴" } else { "▾" } } else { "" }, on) {
                self.sort = if on { MediaSort { key, ascending: !self.sort.ascending } } else { MediaSort { key, ascending: true } };
            }
        }
    }

    fn item_menu(&mut self, ui: &mut egui::Ui, editor: &mut Editor, item: &PanelItem, place: &mut Option<Id>) {
        ui.set_min_width(190.0);
        let id = item.id;
        if widgets::menu_item(ui, "Put on the timeline", "", true) { *place = Some(id); ui.close(); }
        if widgets::menu_item(ui, "Rename", "", true) { self.renaming = Some((id, item.name.clone())); ui.close(); }
        let sub = matches!(item.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence);
        if widgets::menu_item(ui, "Make subclip", "", sub) {
            let bin = item.bin;
            if let Some(new) = change(editor, "Make subclip", |p| p.make_subclip(id, None, "", bin, None)) { self.selected = Some(new); }
            ui.close();
        }
        ui.separator();
        ui.menu_button("Label", |ui| {
            if widgets::menu_item(ui, "None", "", true) { change(editor, "Label", |p| p.set_label(None, &[id])); ui.close(); }
            for l in MediaLabel::ALL {
                let text = RichText::new(format!("●  {}", l.title())).color(label_colour(*l));
                if ui.add(egui::Button::new(text)).clicked() { change(editor, "Label", |p| p.set_label(Some(*l), &[id])); ui.close(); }
            }
        });
        ui.menu_button("Rating", |ui| {
            for stars in 0..=5 {
                let text = if stars == 0 { "No stars".to_string() } else { "★".repeat(stars as usize) };
                if widgets::menu_check(ui, &text, "", item.rating == stars) { change(editor, "Rating", |p| p.set_rating(stars, &[id])); ui.close(); }
            }
        });
        ui.menu_button("Flag", |ui| {
            for flag in MediaFlag::ALL {
                if widgets::menu_check(ui, flag.title(), "", item.flag == *flag) { change(editor, "Flag", |p| p.set_flag(*flag, &[id])); ui.close(); }
            }
        });
        ui.menu_button("Move to bin", |ui| {
            if widgets::menu_item(ui, "Top of the project", "", item.bin.is_some()) { change(editor, "Move to bin", |p| p.move_to_bin(&[id], None)); ui.close(); }
            for b in editor.project().panel().bins.clone() {
                if widgets::menu_item(ui, &b.name, "", item.bin != Some(b.id)) { change(editor, "Move to bin", |p| p.move_to_bin(&[id], Some(b.id))); ui.close(); }
            }
        });
        ui.separator();
        if widgets::menu_item(ui, if item.is_subclip { "Delete subclip" } else { "Remove from project" }, "", true) {
            change(editor, "Remove from project", |p| p.remove_panel_items(&[id]).map(|_| ()));
            ui.close();
        }
    }

    fn bin_menu(&mut self, ui: &mut egui::Ui, editor: &mut Editor, id: Id, name: String, smart: bool) {
        ui.set_min_width(170.0);
        if widgets::menu_item(ui, "Rename", "", true) { self.renaming = Some((id, name)); ui.close(); }
        if smart {
            if widgets::menu_item(ui, "Edit search…", "", true) {
                if let Some(s) = editor.project().panel().smart_bin(id) {
                    self.draft = Some(SmartDraft { editing: Some(id), name: s.name.clone(), filter: s.filter.clone() });
                }
                ui.close();
            }
            if widgets::menu_item(ui, "Delete smart bin", "", true) {
                change(editor, "Delete smart bin", |p| { let mut pn = p.panel(); pn.smart_bins.retain(|s| s.id != id); p.set_panel(pn); Ok(()) });
                ui.close();
            }
        } else {
            ui.menu_button("Label", |ui| {
                if widgets::menu_item(ui, "None", "", true) { change(editor, "Label", |p| p.set_label(None, &[id])); ui.close(); }
                for l in MediaLabel::ALL {
                    let text = RichText::new(format!("●  {}", l.title())).color(label_colour(*l));
                    if ui.add(egui::Button::new(text)).clicked() { change(editor, "Label", |p| p.set_label(Some(*l), &[id])); ui.close(); }
                }
            });
            if widgets::menu_item(ui, "Delete bin (its contents move up)", "", true) { change(editor, "Delete bin", |p| p.remove_bin(id)); ui.close(); }
        }
    }

    /// A text box over a row, for renaming; keeps the name on Enter or when it loses focus, Escape gives it up.
    fn rename_field(&mut self, ui: &mut egui::Ui, editor: &mut Editor, rect: egui::Rect) {
        let Some((id, text)) = &mut self.renaming else { return };
        let field = egui::Rect::from_min_max(egui::pos2(rect.min.x + 22.0, rect.min.y + 1.0), egui::pos2(rect.max.x - 4.0, rect.max.y - 1.0));
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(field));
        let edit = child.add(egui::TextEdit::singleline(text).desired_width(field.width()));
        edit.request_focus();
        let (enter, escape) = child.input(|i| (i.key_pressed(egui::Key::Enter), i.key_pressed(egui::Key::Escape)));
        if enter || escape || edit.lost_focus() {
            let (id, name) = (*id, text.clone());
            self.renaming = None;
            if !escape && !name.trim().is_empty() { change(editor, "Rename", |p| p.rename_panel_item(id, &name)); }
        }
    }

    /// The window that makes or changes a smart bin.
    fn smart_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(d) = &mut self.draft else { return };
        let (mut save, mut close) = (false, false);
        egui::Window::new("Smart bin").collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(300.0);
            ui.label("A smart bin shows whatever matches its search, now and later.");
            ui.add_space(4.0);
            ui.add(egui::TextEdit::singleline(&mut d.name).hint_text("Name").desired_width(f32::INFINITY));
            ui.add(egui::TextEdit::singleline(&mut d.filter.text).hint_text("Words to find").desired_width(f32::INFINITY));
            ui.horizontal_wrapped(|ui| {
                for c in MediaCategory::ALL {
                    let mut on = d.filter.categories.contains(c);
                    if ui.checkbox(&mut on, c.title()).changed() { if on { d.filter.categories.insert(*c); } else { d.filter.categories.remove(c); } }
                }
            });
            ui.horizontal(|ui| {
                ui.label("Used on the timeline");
                egui::ComboBox::from_id_salt("smart-usage").selected_text(match d.filter.usage { UsageFilter::Any => "either", UsageFilter::Used => "yes", UsageFilter::Unused => "no" })
                    .show_ui(ui, |ui| {
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Any, "either");
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Used, "yes");
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Unused, "no");
                    });
            });
            ui.horizontal(|ui| {
                ui.label("At least");
                ui.add(egui::DragValue::new(&mut d.filter.min_rating).range(0..=5).suffix(" ★"));
            });
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Save", "Save the smart bin", true).clicked() { save = true; }
                if widgets::plain_button(ui, "Cancel", "Close without saving", true).clicked() { close = true; }
            });
        });
        if save {
            let (editing, name, filter) = (d.editing, d.name.clone(), d.filter.clone());
            let parent = self.bin;
            let sort = self.sort;
            match editing {
                Some(id) => { change(editor, "Edit smart bin", |p| p.update_smart_bin(id, filter, None)); }
                None => { change(editor, "New smart bin", |p| p.add_smart_bin(&name, filter, sort, parent)); }
            }
            close = true;
        }
        if close { self.draft = None; }
    }
}

/// One row of the list: label colour, icon, name, and what is on the right.
#[allow(clippy::too_many_arguments)]
fn paint_row(ui: &egui::Ui, rect: egui::Rect, n: usize, hovered: bool, drop_hot: bool, icon: &str, icon_colour: Color32, name: &str,
             label: Option<MediaLabel>, right: &str, selected: bool) {
    let p = ui.painter();
    let _ = n;
    let row = rect.shrink2(egui::vec2(0.0, 1.0));
    if drop_hot { p.rect_filled(row, theme::RADIUS, theme::ACCENT_DIM); }
    else if selected { p.rect_filled(row, theme::RADIUS, theme::ACCENT_DIM.gamma_multiply(0.8)); }
    else if hovered { p.rect_filled(row, theme::RADIUS, theme::HOVER); }
    if let Some(l) = label { p.rect_filled(egui::Rect::from_min_size(row.min + egui::vec2(0.0, 3.0), egui::vec2(3.0, row.height() - 6.0)), 1, label_colour(l)); }
    // The kind's icon on a small tile of its colour.
    let tile = egui::Rect::from_center_size(egui::pos2(rect.min.x + 17.0, rect.center().y), egui::vec2(22.0, 22.0));
    p.rect_filled(tile, theme::RADIUS, icon_colour.gamma_multiply(0.18));
    p.text(tile.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(theme::ICON_SIZE - 1.0), icon_colour);
    let len = p.text(egui::pos2(rect.max.x - 8.0, rect.center().y), egui::Align2::RIGHT_CENTER, right, theme::timecode(10.5), theme::TEXT_DIM);
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), egui::FontId::proportional(theme::TEXT_SIZE), theme::TEXT);
    job.wrap = egui::text::TextWrapping::truncate_at_width((len.min.x - rect.min.x - 50.0).max(20.0));
    let galley = p.layout_job(job);
    p.galley(egui::pos2(rect.min.x + 34.0, rect.center().y - galley.size().y / 2.0), galley, theme::TEXT);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project() -> Project { crate::store::demo_project().unwrap() }

    #[test]
    fn rows_list_bins_before_items_and_search_looks_everywhere() {
        let mut p = project();
        let bin = p.add_bin("Interviews", None).unwrap();
        let some = p.panel_items().into_iter().find(|i| i.kind == MediaKind::Video).unwrap();
        p.move_to_bin(&[some.id], Some(bin)).unwrap();
        let mut view = MediaBin::default();
        let rows = view.rows(&p, false);
        assert!(matches!(rows.first(), Some(Row::Bin(b)) if b.name == "Interviews"));
        assert!(!rows.iter().any(|r| matches!(r, Row::Item(i) if i.id == some.id)), "it is inside the bin");
        view.bin = Some(bin);
        let inside = view.rows(&p, false);
        assert!(matches!(inside[0], Row::Up));
        assert!(inside.iter().any(|r| matches!(r, Row::Item(i) if i.id == some.id)));
        // A search finds it from anywhere.
        view.bin = None;
        view.filter = some.name.to_lowercase();
        assert!(view.rows(&p, true).iter().any(|r| matches!(r, Row::Item(i) if i.id == some.id)));
    }

    #[test]
    fn a_smart_bin_shows_what_matches() {
        let mut p = project();
        let filter = MediaFilter { categories: [MediaCategory::Audio].into_iter().collect(), ..Default::default() };
        let smart = p.add_smart_bin("Sounds", filter, MediaSort::default(), None).unwrap();
        let mut view = MediaBin::default();
        view.smart = Some(smart);
        let rows = view.rows(&p, false);
        assert!(matches!(rows[0], Row::Up));
        assert!(rows.len() > 1);
        assert!(rows[1..].iter().all(|r| matches!(r, Row::Item(i) if i.category == MediaCategory::Audio)));
    }
}
