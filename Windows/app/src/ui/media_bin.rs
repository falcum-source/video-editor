//! The Project panel: the project's media in bins (folders), smart bins (saved searches), with colour labels,
//! ratings and flags, a search, subclips and "Remove unused media". The rules are the core's (editor_core::bins);
//! every change is one undo step. Double-click a file to open it in the Source monitor (a subclip is placed), or
//! drag it onto the timeline to place it; drag an item onto a bin to move it there; double-click a bin to open it.

use super::timeline::thumbs::Thumbs;
use super::{icons, theme, widgets};
use crate::media::FrameServer;
use crate::editor::Editor;
use editor_core::bins::{BinResult, MediaCategory, MediaFilter, MediaFlag, MediaLabel, MediaSort, MediaSortKey, PanelItem, UsageFilter};
use editor_core::{Id, MediaKind, Project};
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
    /// Sorted by codec (the core has no such key): ascending or not. Overrides `sort` for the items.
    codec_sort: Option<bool>,
    /// Search filters: kinds (empty: all), used or not, and colour labels.
    categories: std::collections::BTreeSet<MediaCategory>,
    usage: UsageFilter,
    label_filter: std::collections::BTreeSet<MediaLabel>,
    /// List columns the person turned off (kept in the preferences; read at the first frame).
    hidden: Option<std::collections::HashSet<Col>>,
    selected: Option<Id>,
    /// The media item whose properties window is open.
    info: Option<Id>,
    /// Icon view: tiles with a picture, scrubbed by moving the pointer over one.
    icons: bool,
    thumbs: Thumbs,
    /// An item or bin being renamed, and the name typed so far.
    renaming: Option<(Id, String)>,
    draft: Option<SmartDraft>,
    /// Double-clicked media: to open in the Source monitor (the editor screen takes it).
    pub opened: Option<Id>,
    /// The list as last worked out, and what it was worked out from: sorting a thousand names and counting their
    /// uses every frame was most of the panel's time.
    listed: Option<(ListKey, std::rc::Rc<Vec<Row>>)>,
}

/// What the list depends on: the project (its revision) and the panel's choices.
#[derive(PartialEq)]
struct ListKey {
    revision: (Id, u64, Option<Id>),
    bin: Option<Id>,
    smart: Option<Id>,
    sort: MediaSort,
    codec_sort: Option<bool>,
    filter: Option<editor_core::bins::MediaFilter>,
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

pub fn label_colour(l: MediaLabel) -> Color32 { let [r, g, b] = l.rgb(); Color32::from_rgb(r, g, b) }

/// A change to the project's panel (bins, labels, subclips…) as one undo step; its reason is shown when it fails.
fn change<T>(editor: &mut Editor, name: &str, f: impl FnOnce(&mut Project) -> BinResult<T>) -> Option<T> {
    editor.apply_change(name, |p| f(p).map_err(|e| e.to_string()))
}

/// What a row of the list is.
#[derive(Clone)]
enum Row { Up, Bin(editor_core::bins::Bin), Smart(editor_core::bins::SmartBin), Item(PanelItem) }

impl MediaBin {
    /// Shows an item of the project in the list: its bin opened, the search cleared, the item selected.
    pub fn reveal(&mut self, p: &Project, id: Id) {
        self.filter.clear();
        self.smart = None;
        self.bin = p.bin_of(id);
        self.selected = Some(id);
    }

    /// True when the Import button was pressed.
    /// For the build's screenshots (DESTINOVA_DEMO_SCENE "project-list", "project-icons").
    pub(super) fn set_up_demo(&mut self, list: bool) {
        self.hidden = Some(Default::default()); self.icons = !list; self.sort = MediaSort { key: MediaSortKey::Duration, ascending: false }; }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer) -> bool {
        let mut import = false;
        self.thumbs.begin_frame();
        // A bin that went away (an undo) is left.
        if self.bin.is_some_and(|b| editor.project().panel().bin(b).is_none()) { self.bin = None; }
        if self.smart.is_some_and(|b| editor.project().panel().smart_bin(b).is_none()) { self.smart = None; }
        ui.horizontal(|ui| {
            // In a narrow panel the Import button keeps only its icon, so the search keeps its room.
            let words = ui.available_width() > 280.0;
            let r = widgets::flat_tool(ui, icons::DOWNLOAD, "Import", &super::shortcuts::tip("Import media", super::shortcuts::Action::Import), true, words, Some(theme::ACCENT));
            import = r.clicked();
            // Room left for the two buttons after it, so the row never pushes the panel wider.
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text(RichText::new(format!("{}  Search", icons::SEARCH)).color(theme::TEXT_FAINT))
                .desired_width((ui.available_width() - 2.0 * (theme::ICON_SIZE + 2.0 * ui.spacing().button_padding.x).max(theme::CONTROL) - 3.0 * ui.spacing().item_spacing.x - 6.0).max(60.0))
                .margin(egui::vec2(8.0, 4.0)).background_color(*theme::SUNKEN));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search the media"));
            self.menu_button(ui, editor);
            let (icon, label) = if self.icons { (icons::LAYERS, "Show the media as a list") } else { (icons::GRID, "Show the media as icons") };
            if widgets::icon_button(ui, icon, label, true).clicked() { self.icons = !self.icons; }
        });
        ui.add_space(4.0);
        self.breadcrumb(ui, editor);
        self.load_columns();
        self.filter_bar(ui);
        let searching = self.is_filtering();
        let key = ListKey { revision: editor.revision(), bin: self.bin, smart: self.smart, sort: self.sort, codec_sort: self.codec_sort,
            filter: searching.then(|| self.media_filter()) };
        let rows = match &self.listed {
            Some((k, rows)) if *k == key => rows.clone(),
            _ => {
                let rows = std::rc::Rc::new(self.rows(editor.project(), searching));
                self.listed = Some((key, rows.clone()));
                rows
            }
        };
        // Column headings, as in a desktop file list; a click sorts by that column (again: the other way round).
        let head = ui.allocate_exact_size(egui::vec2(ui.available_width(), 20.0), Sense::click()).0;
        let columns = visible_columns(head.width(), self.hidden_columns());
        let columns: &[Col] = &columns;
        let slots = column_slots(head, columns);
        {
            let p = ui.painter();
            p.hline(head.x_range(), head.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
            let draw = |text: &str, on: bool, x: f32, right: bool| {
                let arrow = if !on { String::new() } else if self.codec_sort.unwrap_or(self.sort.ascending) { format!(" {}", icons::ARROW_UP) } else { format!(" {}", icons::ARROW_DOWN) };
                let g = p.layout_job(widgets::spaced(&format!("{}{arrow}", text.to_uppercase()), theme::bold(10.0), if on { theme::ACCENT } else { *theme::TEXT_FAINT }, 0.8));
                let at = if right { x - g.size().x } else { x };
                p.galley(egui::pos2(at, head.center().y - g.size().y / 2.0), g, *theme::TEXT_FAINT);
            };
            draw("Name", self.column_on(Col::Name), head.min.x + 34.0, false);
            for (c, rect) in &slots { draw(c.title(), self.column_on(*c), rect.max.x - 4.0, true); }
        }
        let sort_menu = ui.interact(head, ui.id().with("bin-sort"), Sense::click());
        if sort_menu.clicked() {
            let x = sort_menu.interact_pointer_pos().map(|p| p.x).unwrap_or(head.min.x);
            let col = slots.iter().find(|(_, r)| x >= r.min.x && x <= r.max.x).map(|(c, _)| *c).unwrap_or(Col::Name);
            self.sort_by(col);
        }
        sort_menu.clone().on_hover_text("Click a heading to sort by it, again for the other way round; right-click for more");
        egui::Popup::context_menu(&sort_menu).show(|ui| self.sort_menu(ui));
        if rows.is_empty() {
            let (icon, a, b) = if searching { (icons::SEARCH, "Nothing found", "Try other words, or search everywhere.") }
                else if self.bin.is_some() || self.smart.is_some() { (icons::FOLDER, "This bin is empty", "Drag media here from the top of the list.") }
                else { (icons::DOWNLOAD, "No media yet", "Import files, or drop them on the window.") };
            widgets::empty_state(ui, icon, a, b);
            self.smart_window(ui.ctx(), editor);
            self.info_window(ui.ctx(), editor);
            return import;
        }
        let mut place = None;
        let mut enter: Option<(Option<Id>, Option<Id>)> = None;
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            let row_size = egui::vec2(ui.available_width(), theme::ROW + 4.0);
            for (n, row) in rows.iter().enumerate() {
                // A row scrolled out of sight only takes its room: no widgets, text or shapes for it (a thousand
                // items laid out every frame were most of the panel's time).
                if !(self.icons && matches!(row, Row::Item(_))) && !ui.is_rect_visible(egui::Rect::from_min_size(ui.cursor().min, row_size)) {
                    ui.allocate_space(row_size);
                    continue;
                }
                match row {
                    Row::Up => {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 4.0), Sense::click());
                        paint_row(ui, rect, n, r.hovered(), self.drop_hot(&r), icons::LEFT, *theme::TEXT_DIM, "Up one level", None, "", false, 0.0);
                        let parent = self.bin.and_then(|b| editor.project().panel().bin(b).and_then(|b| b.parent));
                        if r.double_clicked() || r.clicked() { enter = Some((parent, None)); }
                        if let Some(drag) = r.dnd_release_payload::<MediaDrag>() {
                            change(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], parent));
                        }
                    }
                    Row::Bin(bin) => {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 4.0), Sense::click());
                        let renaming = self.renaming.as_ref().is_some_and(|(id, _)| *id == bin.id);
                        paint_row(ui, rect, n, r.hovered(), self.drop_hot(&r), icons::FOLDER, theme::AMBER,
                            if renaming { "" } else { &bin.name }, bin.label, "", false, 0.0);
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
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 4.0), Sense::click());
                        let renaming = self.renaming.as_ref().is_some_and(|(id, _)| *id == bin.id);
                        paint_row(ui, rect, n, r.hovered(), false, icons::SEARCH, theme::ACCENT, if renaming { "" } else { &bin.name }, None, "smart", false, 0.0);
                        if renaming { self.rename_field(ui, editor, rect); }
                        if r.double_clicked() { enter = Some((bin.parent, Some(bin.id))); }
                        let bid = bin.id;
                        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Smart bin {}, double-click to open", bin.name)));
                        egui::Popup::context_menu(&r).show(|ui| self.bin_menu(ui, editor, bid, bin.name.clone(), true));
                    }
                    Row::Item(_) if self.icons => {}
                    Row::Item(item) => {
                        let missing = !item.is_subclip && editor.project().media_item(item.media_id)
                            .is_some_and(|m| !self.files.exists(&editor.media_path(m)));
                        let id = egui::Id::new(("bin-item", item.id));
                        let renaming = self.renaming.as_ref().is_some_and(|(rid, _)| *rid == item.id);
                        let rate = editor.project().settings.frame_rate;
                        let selected = self.selected == Some(item.id);
                        let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                            let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 4.0), Sense::hover());
                            let hovered = ui.rect_contains_pointer(rect);
                            let icon = if item.is_subclip { icons::SCISSORS } else { kind_icon(item.kind) };
                            let name = if renaming { "" } else { item.name.as_str() };
                            paint_row(ui, rect, n, hovered, false, icon, kind_colour(item.kind), name, item.label, "", selected, slots_width(columns));
                            let cell_slots = column_slots(rect, columns);
                            for (c, slot) in &cell_slots {
                                if *c == Col::Label {
                                    if let Some(l) = item.label {
                                        let chip = egui::pos2(slot.min.x + 9.0, rect.center().y);
                                        ui.painter().circle_filled(chip, 4.5, label_colour(l));
                                        ui.painter().text(chip + egui::vec2(8.0, 0.0), egui::Align2::LEFT_CENTER, l.title(), egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
                                    }
                                    continue;
                                }
                                ui.painter().text(egui::pos2(slot.max.x - 4.0, rect.center().y), egui::Align2::RIGHT_CENTER, c.cell(item, rate),
                                    if *c == Col::Length { theme::timecode(10.5) } else { egui::FontId::proportional(theme::SMALL_SIZE) }, *theme::TEXT_DIM);
                            }
                            let flag_x = rect.max.x - slots_width(columns) - 14.0;
                            if missing { ui.painter().circle_filled(egui::pos2(flag_x + 6.0, rect.center().y), 2.5, theme::DANGER); }
                            if item.flag == MediaFlag::Favorite { ui.painter().text(egui::pos2(flag_x, rect.center().y), egui::Align2::RIGHT_CENTER, "★", egui::FontId::proportional(11.0), theme::AMBER); }
                            if item.flag == MediaFlag::Reject { ui.painter().text(egui::pos2(flag_x, rect.center().y), egui::Align2::RIGHT_CENTER, "✕", egui::FontId::proportional(11.0), theme::DANGER); }
                            if renaming { self.rename_field(ui, editor, rect); }
                        }).response;
                        let r = ui.interact(response.rect, id.with("click"), Sense::click());
                        widgets::focus_ring(ui, &r, response.rect);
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
            if self.icons { self.grid(ui, editor, frames, &rows, &mut place); }
        });
        self.thumbs.end_frame(ui.ctx(), false);
        if let Some((bin, smart)) = enter { self.bin = bin; self.smart = smart; self.filter.clear(); }
        // A media file opens in the Source monitor; a subclip (already a chosen part) is placed.
        if let Some(id) = place {
            if editor.project().media_item(id).is_some() { self.opened = Some(id); } else { editor.place_media(id, None, None); }
        }
        self.smart_window(ui.ctx(), editor);
            self.info_window(ui.ctx(), editor);
        import
    }

    /// The items as tiles: a picture (the first frame; while the pointer moves over a video, the frame under it), the
    /// name and the length. Drag, click, double-click and right-click work as in the list.
    fn grid(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer, rows: &[Row], place: &mut Option<Id>) {
        const TILE_W: f32 = 108.0;
        const PICTURE_H: f32 = 61.0;
        let items: Vec<&PanelItem> = rows.iter().filter_map(|r| if let Row::Item(i) = r { Some(i) } else { None }).collect();
        let gap = 6.0;
        let columns = (((ui.available_width() + gap) / (TILE_W + gap)).floor() as usize).max(1);
        let rate = editor.project().settings.frame_rate;
        ui.add_space(4.0);
        let line_height = PICTURE_H + 34.0 + gap;
        for line in items.chunks(columns) {
            // A line of tiles out of sight only takes its room.
            if !ui.is_rect_visible(egui::Rect::from_min_size(ui.cursor().min, egui::vec2(ui.available_width(), line_height))) {
                ui.allocate_space(egui::vec2(ui.available_width(), line_height - gap));
                ui.add_space(0.0);
                continue;
            }
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing = egui::vec2(gap, gap);
                for item in line {
                    let id = egui::Id::new(("bin-tile", item.id));
                    let renaming = self.renaming.as_ref().is_some_and(|(rid, _)| *rid == item.id);
                    let selected = self.selected == Some(item.id);
                    let path = editor.project().media_item(item.media_id).map(|m| editor.media_path(m));
                    let missing = !item.is_subclip && path.as_ref().is_some_and(|p| !self.files.exists(p));
                    let response = ui.dnd_drag_source(id, MediaDrag(item.id), |ui| {
                        let (rect, r) = ui.allocate_exact_size(egui::vec2(TILE_W, PICTURE_H + 34.0), Sense::hover());
                        let hovered = ui.rect_contains_pointer(rect);
                        let painter = ui.painter().clone();
                        painter.rect_filled(rect, theme::RADIUS, if selected { theme::ACCENT_DIM } else if hovered { theme::HOVER } else { theme::PANEL });
                        let picture = egui::Rect::from_min_size(rect.min + egui::vec2(4.0, 4.0), egui::vec2(TILE_W - 8.0, PICTURE_H));
                        painter.rect_filled(picture, crate::ui::theme::corner(3), Color32::BLACK);
                        // Where in the file the picture is from: its start (a subclip's range start), or under the pointer.
                        let length = item.duration;
                        let start = item.source_range.map(|r| r.start).unwrap_or(editor_core::Time::ZERO);
                        let mut at = start;
                        if hovered && length > editor_core::Time::ZERO {
                            if let Some(x) = ui.input(|i| i.pointer.hover_pos()).map(|p| p.x) {
                                let share = ((x - picture.min.x) / picture.width()).clamp(0.0, 1.0) as f64;
                                at = start + rate.floor(length.scaled(share));
                            }
                        }
                        let texture = matches!(item.kind, MediaKind::Video | MediaKind::Image).then_some(()).and(path.as_ref())
                            .and_then(|p| self.thumbs.get(ui.ctx(), frames, p, at));
                        match texture {
                            Some(tex) => { painter.image(tex, picture, egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE); }
                            None => { painter.text(picture.center(), egui::Align2::CENTER_CENTER, if item.is_subclip { icons::SCISSORS } else { kind_icon(item.kind) },
                                egui::FontId::proportional(20.0), kind_colour(item.kind)); }
                        }
                        if hovered && length > editor_core::Time::ZERO {
                            // A thin line shows where the pointer scrubs.
                            if let Some(p) = ui.input(|i| i.pointer.hover_pos()) {
                                painter.vline(p.x.clamp(picture.min.x, picture.max.x), picture.y_range(), egui::Stroke::new(1.0_f32, theme::ACCENT));
                            }
                        }
                        if let Some(l) = item.label {
                            painter.rect_filled(egui::Rect::from_min_size(rect.min, egui::vec2(TILE_W, 3.0)), 0, label_colour(l));
                            painter.circle_filled(picture.right_top() + egui::vec2(-8.0, 8.0), 4.5, label_colour(l));
                            painter.circle_stroke(picture.right_top() + egui::vec2(-8.0, 8.0), 4.5, egui::Stroke::new(1.0_f32, Color32::from_black_alpha(160)));
                        }
                        let text = if item.kind == MediaKind::Image { "Still".to_string() } else { widgets::time_text(rate, item.duration) };
                        painter.text(picture.max - egui::vec2(3.0, 3.0), egui::Align2::RIGHT_BOTTOM, text, egui::FontId::monospace(9.5), *theme::TEXT);
                        if missing { painter.circle_filled(picture.min + egui::vec2(8.0, 8.0), 3.0, theme::DANGER); }
                        let name_at = egui::pos2(rect.min.x + 5.0, picture.max.y + 4.0);
                        if renaming {
                            self.rename_field(ui, editor, egui::Rect::from_min_size(name_at - egui::vec2(0.0, 2.0), egui::vec2(TILE_W - 10.0, 22.0)));
                        } else {
                            let mut job = egui::text::LayoutJob::simple_singleline(item.name.clone(), egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT);
                            job.wrap = egui::text::TextWrapping::truncate_at_width(TILE_W - 10.0);
                            let galley = painter.layout_job(job);
                            painter.galley(name_at, galley, *theme::TEXT);
                        }
                        let _ = r;
                    }).response;
                    let r = ui.interact(response.rect, id.with("click"), Sense::click());
                    widgets::focus_ring(ui, &r, response.rect);
                    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{} {}, double-click to place", kind_name(item.kind), item.name)));
                    if r.clicked() { self.selected = Some(item.id); }
                    if r.double_clicked() { *place = Some(item.id); }
                    let uses = item.usage_count;
                    let tip = if missing { format!("{} · missing: the file isn't in the project's media folder", item.name) } else {
                        format!("{}{} · used {} time{}\nMove the pointer over the picture to look through it; double-click to open it",
                            if item.is_subclip { "Subclip of " } else { "" }, kind_name(item.kind), uses, if uses == 1 { "" } else { "s" })
                    };
                    r.clone().on_hover_text(tip);
                    let item = (*item).clone();
                    egui::Popup::context_menu(&r).show(|ui| self.item_menu(ui, editor, &item, place));
                }
            });
        }
    }

    fn drop_hot(&self, r: &egui::Response) -> bool { r.dnd_hover_payload::<MediaDrag>().is_some() }

    /// What the list shows: the way up, bins, smart bins, then the items (a search looks in the whole project).
    fn rows(&self, p: &Project, searching: bool) -> Vec<Row> {
        let mut rows = self.rows_by_core(p, searching);
        if let Some(asc) = self.codec_sort {
            if let Some(first) = rows.iter().position(|r| matches!(r, Row::Item(_))) {
                rows[first..].sort_by(|a, b| match (a, b) {
                    (Row::Item(a), Row::Item(b)) => { let o = codec_text(a).to_lowercase().cmp(&codec_text(b).to_lowercase()); if asc { o } else { o.reverse() } }
                    _ => std::cmp::Ordering::Equal,
                });
            }
        }
        rows
    }

    fn rows_by_core(&self, p: &Project, searching: bool) -> Vec<Row> {
        let mut rows = vec![];
        if searching {
            let filter = self.media_filter();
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

    fn column_on(&self, c: Col) -> bool {
        match c.key() { Some(k) => self.codec_sort.is_none() && self.sort.key == k, None => c == Col::Codec && self.codec_sort.is_some() }
    }

    /// A click on a column's heading: sort by it, or the other way round when it already is.
    fn sort_by(&mut self, c: Col) {
        if c == Col::Audio { return; }
        match c.key() {
            Some(key) => {
                let again = self.column_on(c);
                self.codec_sort = None;
                self.sort = MediaSort { key, ascending: if again { !self.sort.ascending } else { true } };
            }
            None => self.codec_sort = Some(self.codec_sort.map(|a| !a).unwrap_or(true)),
        }
    }

    fn is_filtering(&self) -> bool {
        !self.filter.trim().is_empty() || !self.categories.is_empty() || self.usage != UsageFilter::Any || !self.label_filter.is_empty()
    }

    fn media_filter(&self) -> MediaFilter {
        MediaFilter { text: self.filter.clone(), categories: self.categories.clone(), usage: self.usage, labels: self.label_filter.clone(), ..Default::default() }
    }

    fn hidden_columns(&self) -> &std::collections::HashSet<Col> {
        static NONE: std::sync::OnceLock<std::collections::HashSet<Col>> = std::sync::OnceLock::new();
        self.hidden.as_ref().unwrap_or_else(|| NONE.get_or_init(Default::default))
    }

    /// The columns turned off, from the preferences (the first frame).
    fn load_columns(&mut self) {
        if self.hidden.is_some() { return; }
        let saved = crate::prefs::get().project_columns_off;
        let all = [Col::Length, Col::Size, Col::Rate, Col::Codec, Col::Audio, Col::Date, Col::Label, Col::Used];
        self.hidden = Some(match saved {
            Some(ids) => all.into_iter().filter(|c| ids.iter().any(|i| i == c.id())).collect(),
            None => Col::OFF_AT_FIRST.into_iter().collect(),
        });
    }

    fn set_column(&mut self, c: Col, on: bool) {
        let hidden = self.hidden.get_or_insert_with(Default::default);
        if on { hidden.remove(&c); } else { hidden.insert(c); }
        let ids: Vec<String> = Col::SHOWN.iter().filter(|c| hidden.contains(c)).map(|c| c.id().to_string()).collect();
        let mut prefs = crate::prefs::get();
        prefs.project_columns_off = Some(ids);
        let _ = crate::prefs::set(prefs);
    }

    /// One quiet row under the search box: the kinds as text toggles, then a Filters menu with use and labels (a
    /// count on it while any is on), and Clear while anything narrows the list. Each narrows what the list shows,
    /// the project over.
    fn filter_bar(&mut self, ui: &mut egui::Ui) {
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(2.0, 4.0);
            let chip = |ui: &mut egui::Ui, text: &str, on: bool, tip: &str| {
                let galley = ui.painter().layout_no_wrap(text.to_string(), egui::FontId::proportional(theme::SMALL_SIZE), Color32::WHITE);
                let (rect, r) = ui.allocate_exact_size(egui::vec2(galley.size().x + 14.0, 22.0), Sense::click());
                let fill = if on { *theme::ACCENT_DIM } else if r.hovered() { *theme::HOVER } else { Color32::TRANSPARENT };
                ui.painter().rect_filled(rect, theme::RADIUS, fill);
                let ink = if on { Color32::WHITE } else if r.hovered() { *theme::TEXT } else { *theme::TEXT_DIM };
                ui.painter().galley_with_override_text_color(rect.center() - galley.size() / 2.0, galley, ink);
                widgets::focus_ring(ui, &r, rect);
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, tip));
                r.on_hover_text(tip).clicked()
            };
            let kinds: [(&str, &[MediaCategory], &str); 4] = [
                ("Video", &[MediaCategory::Video], "Show only video"), ("Audio", &[MediaCategory::Audio], "Show only sound"),
                ("Stills", &[MediaCategory::Picture, MediaCategory::Gif, MediaCategory::Graphic], "Show only pictures, GIFs and graphics"),
                ("Sequences", &[MediaCategory::Sequence], "Show only nested sequences")];
            for (text, cats, tip) in kinds {
                let on = cats.iter().all(|c| self.categories.contains(c));
                if chip(ui, text, on, tip) { for c in cats { if on { self.categories.remove(c); } else { self.categories.insert(*c); } } }
            }
            // Use and labels, in a menu: sixteen colour dots in the panel were more noise than help.
            let count = usize::from(self.usage != UsageFilter::Any) + self.label_filter.len();
            let caption = if count > 0 { format!("Filters · {count}") } else { "Filters".to_string() };
            let button = egui::Button::new(RichText::new(format!("{caption}  {}", icons::DOWN)).size(theme::SMALL_SIZE)
                .color(if count > 0 { Color32::WHITE } else { *theme::TEXT_DIM })).frame_when_inactive(count > 0)
                .fill(if count > 0 { *theme::ACCENT_DIM } else { Color32::TRANSPARENT }).min_size(egui::vec2(0.0, 22.0));
            let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
                ui.set_min_width(190.0);
                widgets::menu_heading(ui, "Use");
                for (text, u) in [("On a timeline", UsageFilter::Used), ("On no timeline", UsageFilter::Unused)] {
                    let on = self.usage == u;
                    if widgets::menu_check(ui, text, "", on) { self.usage = if on { UsageFilter::Any } else { u }; }
                }
                ui.separator();
                widgets::menu_heading(ui, "Label");
                for l in MediaLabel::ALL {
                    let on = self.label_filter.contains(l);
                    let row_top = ui.cursor().min.y;
                    if widgets::menu_check(ui, &l.title(), "", on) { if on { self.label_filter.remove(l); } else { self.label_filter.insert(*l); } }
                    // The label's colour at the row's right end.
                    let right = ui.max_rect().right() - 12.0;
                    ui.painter().circle_filled(egui::pos2(right, row_top + 11.0), 4.5, label_colour(*l));
                }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Filter by use and label"));
            r.on_hover_text("Show only media on (or not on) a timeline, or with a label");
            if self.is_filtering() && chip(ui, "Clear", false, "Remove the search and every filter") {
                self.filter.clear();
                self.categories.clear();
                self.usage = UsageFilter::Any;
                self.label_filter.clear();
            }
        });
    }

    fn sort_menu(&mut self, ui: &mut egui::Ui) {
        widgets::submenu(ui, "Columns", |ui| {
            for c in Col::SHOWN {
                let on = !self.hidden_columns().contains(&c);
                if widgets::menu_check(ui, c.title(), "", on) { self.set_column(c, !on); }
            }
        });
        ui.separator();
        if widgets::menu_check(ui, "Codec", if let Some(a) = self.codec_sort { if a { "▴" } else { "▾" } } else { "" }, self.codec_sort.is_some()) { self.sort_by(Col::Codec); }
        for key in [MediaSortKey::Name, MediaSortKey::DateAdded, MediaSortKey::Duration, MediaSortKey::Kind, MediaSortKey::Usage, MediaSortKey::Rating, MediaSortKey::Label] {
            let on = self.codec_sort.is_none() && self.sort.key == key;
            if widgets::menu_check(ui, key.title(), if on { if self.sort.ascending { "▴" } else { "▾" } } else { "" }, on) {
                self.codec_sort = None;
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
        if widgets::menu_item(ui, "Properties…", "", !item.is_subclip) { self.info = Some(item.media_id); ui.close(); }
        widgets::submenu(ui, "Label", |ui| {
            if widgets::menu_item(ui, "None", "", true) { change(editor, "Label", |p| p.set_label(None, &[id])); ui.close(); }
            for l in MediaLabel::ALL {
                let text = RichText::new(format!("●  {}", l.title())).color(label_colour(*l));
                if ui.add(egui::Button::new(text)).clicked() { change(editor, "Label", |p| p.set_label(Some(*l), &[id])); ui.close(); }
            }
        });
        widgets::submenu(ui, "Rating", |ui| {
            for stars in 0..=5 {
                let text = if stars == 0 { "No stars".to_string() } else { "★".repeat(stars as usize) };
                if widgets::menu_check(ui, &text, "", item.rating == stars) { change(editor, "Rating", |p| p.set_rating(stars, &[id])); ui.close(); }
            }
        });
        widgets::submenu(ui, "Flag", |ui| {
            for flag in MediaFlag::ALL {
                if widgets::menu_check(ui, flag.title(), "", item.flag == *flag) { change(editor, "Flag", |p| p.set_flag(*flag, &[id])); ui.close(); }
            }
        });
        widgets::submenu(ui, "Move to bin", |ui| {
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
            widgets::submenu(ui, "Label", |ui| {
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
    /// What the project knows about a media file and what the disk says: kind, size on disk, picture and sound, and
    /// where it is used.
    fn info_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(id) = self.info else { return };
        let Some(item) = editor.project().media_item(id).cloned() else { self.info = None; return };
        let path = editor.media_path(&item);
        let disk = std::fs::metadata(&path).ok().map(|m| m.len());
        let uses = editor.project().usage_count(id);
        let rate = editor.project().settings.frame_rate;
        let (mut open, mut close) = (true, false);
        egui::Window::new(format!("Properties: {}", item.name)).id(egui::Id::new("media-properties")).open(&mut open)
            .collapsible(false).resizable(false).show(ctx, |ui| {
                ui.set_min_width(480.0);
                widgets::dialog_heading(ui, "File");
                let row = |ui: &mut egui::Ui, name: &str, value: String| widgets::dialog_row(ui, name, |ui| { ui.label(value); });
                row(ui, "Name", item.name.clone());
                row(ui, "Kind", kind_name(item.kind).to_string());
                row(ui, "File", item.file_name.clone());
                row(ui, "Size on disk", disk.map_or("the file isn't there".to_string(), |b| super::export_dialog::bytes_text(b as f64)));
                row(ui, "Location", path.display().to_string());
                widgets::dialog_heading(ui, "Media");
                if item.width > 0 && item.height > 0 { row(ui, "Picture", format!("{} × {} pixels", item.width, item.height)); }
                if let Some(r) = item.frame_rate { row(ui, "Frame rate", widgets::rate_text(r)); }
                if item.has_length() { row(ui, "Length", widgets::time_text(rate, item.duration)); }
                if matches!(item.kind, MediaKind::Video | MediaKind::Audio) { row(ui, "Sound", if item.has_audio || item.kind == MediaKind::Audio { "yes" } else { "none" }.to_string()); }
                row(ui, "Used", format!("{uses} time{} on the timelines", if uses == 1 { "" } else { "s" }));
                if widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel { close = true; }
            });
        if !open || close { self.info = None; }
    }

    fn smart_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(d) = &mut self.draft else { return };
        let (mut save, mut close) = (false, false);
        let mut x_open = true;
        egui::Window::new("Smart bin").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_intro(ui, "A smart bin shows whatever matches its search, now and later.");
            widgets::dialog_heading(ui, "Bin");
            widgets::dialog_row(ui, "Name", |ui| { ui.add(egui::TextEdit::singleline(&mut d.name).hint_text("Name").desired_width(f32::INFINITY)); });
            widgets::dialog_heading(ui, "Matches");
            widgets::dialog_row(ui, "Words", |ui| { ui.add(egui::TextEdit::singleline(&mut d.filter.text).hint_text("Words to find").desired_width(f32::INFINITY)); });
            widgets::dialog_tall_row(ui, "Kinds", |ui| {
                ui.horizontal_wrapped(|ui| {
                    for c in MediaCategory::ALL {
                        let mut on = d.filter.categories.contains(c);
                        if ui.checkbox(&mut on, c.title()).changed() { if on { d.filter.categories.insert(*c); } else { d.filter.categories.remove(c); } }
                    }
                });
            });
            widgets::dialog_row(ui, "On the timeline", |ui| {
                egui::ComboBox::from_id_salt("smart-usage").selected_text(match d.filter.usage { UsageFilter::Any => "either", UsageFilter::Used => "yes", UsageFilter::Unused => "no" })
                    .show_ui(ui, |ui| {
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Any, "either");
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Used, "yes");
                        ui.selectable_value(&mut d.filter.usage, UsageFilter::Unused, "no");
                    });
            });
            widgets::dialog_row(ui, "Rating", |ui| {
                widgets::scrub(ui, egui::DragValue::new(&mut d.filter.min_rating).range(0..=5).prefix("at least ").suffix(" ★"));
            });
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Save", true)));
            if buttons.primary { save = true; }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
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

/// The columns of the list besides the name.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
enum Col { Name, Length, Size, Rate, Codec, Audio, Date, Label, Used }

impl Col {
    /// In the order they are drawn.
    const SHOWN: [Col; 8] = [Col::Length, Col::Size, Col::Rate, Col::Codec, Col::Audio, Col::Date, Col::Label, Col::Used];
    /// The order they leave in when the panel is narrow: the first goes first.
    const DROP: [Col; 8] = [Col::Date, Col::Audio, Col::Codec, Col::Label, Col::Rate, Col::Used, Col::Size, Col::Length];
    /// Off until the person turns them on.
    const OFF_AT_FIRST: [Col; 2] = [Col::Audio, Col::Date];

    fn title(self) -> &'static str {
        match self {
            Col::Name => "Name", Col::Length => "Length", Col::Size => "Size", Col::Rate => "Rate", Col::Codec => "Codec",
            Col::Audio => "Audio", Col::Date => "Added", Col::Label => "Label", Col::Used => "Used",
        }
    }
    /// The word the preferences keep it under.
    fn id(self) -> &'static str {
        match self {
            Col::Name => "name", Col::Length => "length", Col::Size => "size", Col::Rate => "rate", Col::Codec => "codec",
            Col::Audio => "audio", Col::Date => "date", Col::Label => "label", Col::Used => "used",
        }
    }
    fn width(self) -> f32 {
        match self {
            Col::Name => 0.0, Col::Length => 78.0, Col::Size => 74.0, Col::Rate => 56.0, Col::Codec => 58.0, Col::Audio => 50.0,
            Col::Date => 82.0, Col::Label => 80.0, Col::Used => 44.0,
        }
    }
    fn key(self) -> Option<MediaSortKey> {
        match self {
            Col::Name => Some(MediaSortKey::Name), Col::Length => Some(MediaSortKey::Duration), Col::Size => Some(MediaSortKey::Resolution),
            Col::Rate => Some(MediaSortKey::FrameRate), Col::Used => Some(MediaSortKey::Usage), Col::Date => Some(MediaSortKey::DateAdded),
            Col::Label => Some(MediaSortKey::Label), Col::Codec | Col::Audio => None,
        }
    }
    /// What an item shows in this column; a dash where it has no such thing (a picture has no length or rate).
    fn cell(self, item: &PanelItem, project_rate: editor_core::FrameRate) -> String {
        match self {
            Col::Name => item.name.clone(),
            Col::Length => if item.kind == MediaKind::Image { "Still".into() } else { widgets::time_text(project_rate, item.duration) },
            Col::Size => if item.width > 0 && item.height > 0 { format!("{}×{}", item.width, item.height) } else { "—".into() },
            Col::Rate => item.frame_rate.map(widgets::rate_number).unwrap_or_else(|| "—".into()),
            Col::Codec => codec_text(item),
            Col::Audio => if item.has_audio || item.kind == MediaKind::Audio { "Yes".into() } else { "—".into() },
            Col::Date => item.details.as_ref().and_then(|d| d.added).map(date_text).unwrap_or_else(|| "—".into()),
            Col::Label => item.label.map(|l| l.title().to_string()).unwrap_or_default(),
            Col::Used => item.usage_count.to_string(),
        }
    }
}

/// "2026-12-16" for seconds since 1970 (UTC), without a calendar library.
fn date_text(seconds: f64) -> String {
    if !seconds.is_finite() { return "—".into(); }
    let days = (seconds / 86_400.0).floor() as i64;
    // Howard Hinnant's days-to-civil.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}")
}

fn codec_text(item: &PanelItem) -> String {
    let d = item.details.as_ref();
    d.and_then(|d| d.video_codec.clone()).or_else(|| d.and_then(|d| d.audio_codec.clone())).filter(|c| !c.is_empty()).unwrap_or_else(|| "—".into())
}

/// The columns to show in `width`: those not turned off, fewer when the panel is narrow (the name keeps at least 120
/// points; the least useful leave first).
fn visible_columns(width: f32, hidden: &std::collections::HashSet<Col>) -> Vec<Col> {
    let mut shown: Vec<Col> = Col::SHOWN.iter().copied().filter(|c| !hidden.contains(c)).collect();
    while width - slots_width(&shown) < 120.0 {
        let Some(drop) = Col::DROP.iter().copied().find(|c| shown.contains(c)) else { break };
        shown.retain(|c| *c != drop);
    }
    shown
}

fn slots_width(columns: &[Col]) -> f32 { columns.iter().map(|c| c.width()).sum() }

/// Where each column sits: packed against the right edge, the first column leftmost.
fn column_slots(row: egui::Rect, columns: &[Col]) -> Vec<(Col, egui::Rect)> {
    let mut x = row.max.x - slots_width(columns);
    columns.iter().map(|c| {
        let r = egui::Rect::from_min_max(egui::pos2(x, row.min.y), egui::pos2(x + c.width(), row.max.y));
        x += c.width();
        (*c, r)
    }).collect()
}

/// One row of the list: label colour, icon, name, and what is on the right.
#[allow(clippy::too_many_arguments)]
fn paint_row(ui: &egui::Ui, rect: egui::Rect, n: usize, hovered: bool, drop_hot: bool, icon: &str, icon_colour: Color32, name: &str,
             label: Option<MediaLabel>, right: &str, selected: bool, reserved: f32) {
    let _ = n;
    let p = ui.painter();
    let row = rect.shrink2(egui::vec2(0.0, 1.0));
    if drop_hot { p.rect_filled(row, theme::RADIUS, theme::ACCENT_DIM); }
    else if selected { p.rect_filled(row, theme::RADIUS, theme::ACCENT_DIM.gamma_multiply(0.8)); }
    else if hovered { p.rect_filled(row, theme::RADIUS, theme::HOVER); }
    // A label colours a stripe at the left and tints the row, so a colour is seen from across the list.
    if let Some(l) = label {
        if !selected && !drop_hot { p.rect_filled(row, theme::RADIUS, label_colour(l).gamma_multiply(0.10)); }
        p.rect_filled(egui::Rect::from_min_size(row.min + egui::vec2(0.0, 3.0), egui::vec2(3.0, row.height() - 6.0)), 1, label_colour(l));
    }
    // The kind's icon on a small tile of its colour.
    let tile = egui::Rect::from_center_size(egui::pos2(rect.min.x + 17.0, rect.center().y), egui::vec2(22.0, 22.0).min(rect.size() - egui::vec2(0.0, 2.0)));
    p.rect_filled(tile, theme::RADIUS, icon_colour.gamma_multiply(0.18));
    p.text(tile.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(theme::ICON_SIZE - 1.0), icon_colour);
    let len = p.text(egui::pos2(rect.max.x - 8.0, rect.center().y), egui::Align2::RIGHT_CENTER, right, theme::timecode(10.5), *theme::TEXT_DIM);
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), egui::FontId::proportional(theme::TEXT_SIZE), *theme::TEXT);
    job.wrap = egui::text::TextWrapping::truncate_at_width((len.min.x - rect.min.x - 50.0 - reserved).max(20.0));
    let galley = p.layout_job(job);
    p.galley(egui::pos2(rect.min.x + 34.0, rect.center().y - galley.size().y / 2.0), galley, *theme::TEXT);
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
    fn revealing_opens_the_items_bin_clears_the_search_and_selects_it() {
        let mut p = project();
        let bin = p.add_bin("Interviews", None).unwrap();
        let some = p.panel_items().into_iter().find(|i| i.kind == MediaKind::Video).unwrap();
        p.move_to_bin(&[some.id], Some(bin)).unwrap();
        let mut view = MediaBin::default();
        view.filter = "something else".into();
        view.reveal(&p, some.id);
        assert_eq!((view.bin, view.selected, view.filter.as_str()), (Some(bin), Some(some.id), ""));
        assert!(view.rows(&p, false).iter().any(|r| matches!(r, Row::Item(i) if i.id == some.id)));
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

    #[test]
    fn columns_drop_as_the_panel_narrows_and_follow_what_is_turned_off() {
        let off: std::collections::HashSet<Col> = Col::OFF_AT_FIRST.into_iter().collect();
        assert_eq!(visible_columns(700.0, &off).len(), 6);
        assert_eq!(visible_columns(120.0, &off).len(), 0);
        for w in (100..900).step_by(10) {
            let set = visible_columns(w as f32, &off);
            assert!(w as f32 - slots_width(&set) >= 120.0 || set.is_empty());
        }
        // The date leaves first when it is on and the panel narrows; a turned-off column never shows.
        let none = std::collections::HashSet::new();
        assert!(visible_columns(900.0, &none).contains(&Col::Date));
        assert!(!visible_columns(520.0, &none).contains(&Col::Date));
        assert!(!visible_columns(900.0, &off).contains(&Col::Audio));
        // Length is the last to go.
        assert_eq!(visible_columns(210.0, &none), vec![Col::Length]);
    }

    #[test]
    fn dates_read_as_year_month_day() {
        assert_eq!(date_text(0.0), "1970-01-01");
        assert_eq!(date_text(951_782_400.0), "2000-02-29");
        assert_eq!(date_text(1_765_843_200.0), "2025-12-16");
        assert_eq!(date_text(-86_400.0), "1969-12-31");
        assert_eq!(date_text(f64::NAN), "—");
    }

    #[test]
    fn filters_narrow_the_list_by_kind_use_and_label() {
        let p = project();
        let mut bin = MediaBin::default();
        let items = |b: &MediaBin| b.rows(&p, b.is_filtering()).into_iter().filter(|r| matches!(r, Row::Item(_))).count();
        let all = items(&bin);
        assert!(all >= 3);
        bin.categories.insert(MediaCategory::Audio);
        assert!(items(&bin) < all && items(&bin) >= 1);
        bin.categories.clear();
        bin.usage = UsageFilter::Unused;
        assert!(items(&bin) <= all);
        bin.usage = UsageFilter::Any;
        bin.label_filter.insert(MediaLabel::ALL[0]);
        assert_eq!(items(&bin), 0, "nothing in the demo carries that label");
        assert!(bin.is_filtering());
        bin.label_filter.clear();
        assert!(!bin.is_filtering());
    }

    #[test]
    fn clicking_a_heading_sorts_by_it_and_again_reverses() {
        let mut bin = MediaBin::default();
        bin.sort_by(Col::Size);
        assert_eq!(bin.sort, MediaSort { key: MediaSortKey::Resolution, ascending: true });
        bin.sort_by(Col::Size);
        assert!(!bin.sort.ascending);
        bin.sort_by(Col::Codec);
        assert_eq!(bin.codec_sort, Some(true));
        assert!(bin.column_on(Col::Codec) && !bin.column_on(Col::Size));
        bin.sort_by(Col::Codec);
        assert_eq!(bin.codec_sort, Some(false));
        bin.sort_by(Col::Used);
        assert_eq!(bin.codec_sort, None);
        assert_eq!(bin.sort.key, MediaSortKey::Usage);
    }

    #[test]
    fn items_sorted_by_codec_keep_bins_first() {
        let p = project();
        let mut bin = MediaBin::default();
        bin.codec_sort = Some(true);
        let rows = bin.rows(&p, false);
        let first_item = rows.iter().position(|r| matches!(r, Row::Item(_))).unwrap_or(rows.len());
        assert!(rows[..first_item].iter().all(|r| !matches!(r, Row::Item(_))));
        let codecs: Vec<String> = rows.iter().filter_map(|r| if let Row::Item(i) = r { Some(codec_text(i).to_lowercase()) } else { None }).collect();
        assert!(codecs.windows(2).all(|w| w[0] <= w[1]));
    }
}
