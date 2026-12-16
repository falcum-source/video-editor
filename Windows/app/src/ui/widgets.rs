//! Small building blocks shared by the screens: buttons, panel frames and their tab strips, headings, menu items.
//! All of them take their sizes from `theme`, so the whole app has the same dense desktop look.

use super::{icons, theme};
use egui::text::{LayoutJob, TextFormat};
use egui::{Button, Color32, FontId, Response, RichText, Sense, Ui, WidgetInfo, WidgetType};

/// A button with only an icon, of a given width (and the control height), without a background until hovered.
/// The name is the tooltip and what screen readers read.
pub fn sized_icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool, width: f32, size: f32) -> Response {
    let colour = if enabled { theme::TEXT_DIM } else { theme::TEXT_FAINT };
    let r = ui.add_enabled(enabled, Button::new(RichText::new(icon).size(size.min(theme::ICON_SIZE + 2.0)).color(colour)).frame_when_inactive(false)
        .min_size(egui::vec2(width.min(theme::CONTROL + 6.0), theme::CONTROL)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// A square icon button of the control height: the usual toolbar button.
pub fn icon_button(ui: &mut Ui, icon: &str, label: &str, enabled: bool) -> Response {
    sized_icon_button(ui, icon, label, enabled, theme::CONTROL, theme::ICON_SIZE)
}

/// The ring round a custom-drawn control that Tab has reached (egui's own buttons and fields get theirs from the theme):
/// two points of the accent, just outside `rect`.
pub fn focus_ring(ui: &Ui, response: &Response, rect: egui::Rect) {
    if response.has_focus() {
        ui.painter().rect_stroke(rect.expand(1.0), theme::RADIUS + 1, egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Outside);
    }
}

/// A tool in a row of tools: icon and word without a background until hovered. With `words` off only the icon
/// shows, and the word becomes the tooltip; screen readers always read `label`.
pub fn flat_tool(ui: &mut Ui, icon: &str, text: &str, label: &str, enabled: bool, words: bool, colour: Option<Color32>) -> Response {
    let colour = match colour { Some(c) if enabled => c, _ if enabled => *theme::TEXT, _ => *theme::TEXT_FAINT };
    let mut job = LayoutJob::default();
    job.append(icon, 0.0, TextFormat { font_id: FontId::proportional(theme::ICON_SIZE), color: colour, valign: egui::Align::Center, ..Default::default() });
    if words && !text.is_empty() {
        job.append(text, 6.0, TextFormat { font_id: FontId::proportional(theme::LABEL_SIZE), color: colour, valign: egui::Align::Center, ..Default::default() });
    }
    let r = ui.add_enabled(enabled, Button::new(job).frame_when_inactive(false).min_size(egui::vec2(theme::CONTROL, theme::CONTROL)));
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// A tool that stays down while chosen (the timeline's Select, Razor, Ripple… tools): a soft accent fill and an
/// accent icon when chosen.
pub fn tool_toggle(ui: &mut Ui, icon: &str, label: &str, on: bool) -> Response {
    let text = RichText::new(icon).size(theme::ICON_SIZE).color(if on { theme::ACCENT } else { *theme::TEXT_DIM });
    let mut button = Button::new(text).frame_when_inactive(on).min_size(egui::vec2(theme::CONTROL + 2.0, theme::CONTROL));
    if on { button = button.fill(theme::ACCENT_DIM).stroke(egui::Stroke::new(1.0_f32, *theme::HIGHLIGHT)); }
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, on, label));
    r.on_hover_text(label)
}

/// A filled light-blue button with dark words: the one thing to do next (the default button of a dialog).
pub fn accent_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).font(theme::bold(theme::TEXT_SIZE)).color(if enabled { Color32::WHITE } else { *theme::TEXT_FAINT }))
        .corner_radius(theme::RADIUS)
        .min_size(egui::vec2(84.0, theme::CONTROL + 4.0));
    // Solid blue, lighter under the pointer and darker held down (a fixed fill would show no change at all).
    let r = ui.scope(|ui| {
        let w = &mut ui.visuals_mut().widgets;
        if enabled {
            w.inactive.weak_bg_fill = theme::PRIMARY;
            w.hovered.weak_bg_fill = theme::PRIMARY_HOVER;
            w.active.weak_bg_fill = theme::PRIMARY_DOWN;
            w.hovered.bg_stroke = egui::Stroke::NONE;
        }
        ui.add_enabled(enabled, button)
    }).inner;
    // The default button of a dialog: when a dialog opens (nothing has the keyboard yet) it takes it, so Enter presses
    // it; Tab moves on to the others. Not in the panels, where a button must not take the keys.
    if enabled && ui.layer_id().order != egui::Order::Background && ui.memory(|m| m.focused().is_none()) { r.request_focus(); }
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A dark button with a thin border, as in dialogs ("Cancel", "Close").
pub fn plain_button(ui: &mut Ui, text: &str, label: &str, enabled: bool) -> Response {
    let button = Button::new(RichText::new(text).size(theme::TEXT_SIZE)).fill(theme::RAISED).corner_radius(theme::RADIUS)
        .stroke(egui::Stroke::new(1.0_f32, theme::LINE_STRONG)).min_size(egui::vec2(84.0, theme::CONTROL + 4.0));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, label));
    r
}

/// A small on/off button (track headers): an amber icon on a dark amber chip when on, a grey icon when off.
pub fn toggle(ui: &mut Ui, icon: &str, label: &str, on: bool, size: f32) -> Response {
    let text = RichText::new(icon).size(theme::LABEL_SIZE).color(if on { theme::AMBER } else { *theme::TEXT_DIM });
    let size = size.min(theme::CONTROL - 2.0);
    let button = Button::new(text).min_size(egui::vec2(size, size)).frame_when_inactive(on)
        .fill(if on { Color32::from_rgb(66, 50, 22) } else { *theme::RAISED });
    let r = ui.add(button);
    r.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// Room at the left of every menu row for a tick, so the words of all rows (ticked or not, submenus too) line up.
const MENU_GUTTER: f32 = 26.0;
/// A menu row's height; the highlight also covers half the gap above and below, so hovered rows touch.
const MENU_ROW: f32 = 22.0;

/// One row of a menu, drawn the way Windows editors draw them: a gutter for a tick, the words, the shortcut set
/// against the right edge in small grey type, and a blue band across the whole menu while hovered. Rows that
/// can't be used now are greyed out and don't light up.
fn menu_row(ui: &mut Ui, tick: Option<bool>, text: &str, shortcut: &str, enabled: bool) -> Response {
    let colour = if enabled { theme::TEXT } else { theme::TEXT_FAINT };
    let words = ui.painter().layout_no_wrap(text.to_owned(), FontId::proportional(theme::TEXT_SIZE), *colour);
    let keys = (!shortcut.is_empty()).then(|| ui.painter().layout_no_wrap(shortcut.to_owned(), FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM));
    let width = MENU_GUTTER + words.size().x + keys.as_ref().map_or(0.0, |k| 36.0 + k.size().x) + 12.0;
    let r = ui.allocate_response(egui::vec2(width, MENU_ROW), if enabled { Sense::click() } else { Sense::hover() });
    let rect = r.rect;
    let lit = enabled && (r.hovered() || r.has_focus());
    let p = ui.painter();
    if lit {
        p.rect_filled(rect.expand2(egui::vec2(0.0, ui.spacing().item_spacing.y / 2.0)), theme::RADIUS - 1, theme::HIGHLIGHT);
    }
    if tick == Some(true) {
        let at = egui::pos2(rect.left() + MENU_GUTTER / 2.0, rect.center().y);
        p.text(at, egui::Align2::CENTER_CENTER, icons::CHECK, FontId::proportional(theme::LABEL_SIZE), if lit { Color32::WHITE } else { theme::ACCENT });
    }
    let text_colour = if lit { Color32::WHITE } else { *colour };
    p.galley_with_override_text_color(egui::pos2(rect.left() + MENU_GUTTER, rect.center().y - words.size().y / 2.0), words, text_colour);
    if let Some(keys) = keys {
        let key_colour = if lit { Color32::from_rgb(196, 214, 238) } else if enabled { *theme::TEXT_DIM } else { *theme::LINE_STRONG };
        p.galley_with_override_text_color(egui::pos2(rect.right() - 10.0 - keys.size().x, rect.center().y - keys.size().y / 2.0), keys, key_colour);
    }
    match tick {
        Some(on) => r.widget_info(|| WidgetInfo::selected(WidgetType::Checkbox, enabled, on, text)),
        None => r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, enabled, text)),
    }
    r
}

/// A menu item with its shortcut at the right, greyed out when it can't be used. Gives true when chosen (the menu
/// closes itself).
pub fn menu_item(ui: &mut Ui, text: &str, shortcut: &str, enabled: bool) -> bool {
    menu_row(ui, None, text, shortcut, enabled).clicked() && enabled
}

/// A menu item that is on or off (View → panels), with a tick when on.
pub fn menu_check(ui: &mut Ui, text: &str, shortcut: &str, on: bool) -> bool {
    menu_row(ui, Some(on), text, shortcut, true).clicked()
}

/// A menu item that opens a submenu to its right: its words line up with the other rows', a small arrow at the right
/// edge, and the same blue band while hovered or open.
pub fn submenu<R>(ui: &mut Ui, text: &str, add: impl FnOnce(&mut Ui) -> R) -> Option<R> {
    let gutter = egui::Atom::custom(ui.next_auto_id().with("gutter"), egui::vec2(MENU_GUTTER - ui.spacing().button_padding.x - ui.spacing().icon_spacing, 0.0));
    let arrow = RichText::new(icons::RIGHT).size(theme::SMALL_SIZE).color(theme::TEXT_DIM);
    let button = Button::new((gutter, RichText::new(text).size(theme::TEXT_SIZE))).right_text(arrow).min_size(egui::vec2(0.0, MENU_ROW))
        .corner_radius(theme::RADIUS - 1);
    ui.scope(|ui| {
        let w = &mut ui.visuals_mut().widgets;
        for state in [&mut w.hovered, &mut w.open, &mut w.active] {
            state.weak_bg_fill = *theme::HIGHLIGHT;
            state.bg_stroke = egui::Stroke::NONE;
            state.fg_stroke.color = Color32::WHITE;
        }
        ui.visuals_mut().override_text_color = None;
        let (_, inner) = egui::containers::menu::SubMenuButton::from_button(button).ui(ui, add);
        inner.map(|i| i.inner)
    }).inner
}

/// Makes the plain buttons that follow in a menu look like its rows: words at the rows' gutter, the rows' height,
/// the blue band under the pointer (for items a library adds after ours).
pub fn menu_button_style(ui: &mut Ui) {
    let s = ui.style_mut();
    s.spacing.button_padding = egui::vec2(MENU_GUTTER, (MENU_ROW - theme::TEXT_SIZE) / 2.0 - 1.0);
    s.visuals.override_text_color = None;
    let w = &mut s.visuals.widgets;
    w.inactive.weak_bg_fill = Color32::TRANSPARENT;
    w.inactive.bg_stroke = egui::Stroke::NONE;
    w.inactive.fg_stroke.color = *theme::TEXT;
    for state in [&mut w.hovered, &mut w.active] {
        state.weak_bg_fill = *theme::HIGHLIGHT;
        state.bg_stroke = egui::Stroke::NONE;
        state.fg_stroke.color = Color32::WHITE;
        state.corner_radius = egui::CornerRadius::same(theme::RADIUS - 1);
    }
}

/// A small grey heading inside a menu, over a group of choices (View > Timeline), lined up with the rows' words.
pub fn menu_heading(ui: &mut Ui, text: &str) {
    ui.horizontal(|ui| {
        ui.add_space(MENU_GUTTER);
        ui.label(spaced(&text.to_uppercase(), theme::bold(10.0), *theme::TEXT_FAINT, 0.8));
    });
}

/// A number as Premiere shows it in its panels: blue digits with no box, a dotted line under them while the pointer is
/// over them; drag sideways to change it, double-click to type.
pub fn scrub(ui: &mut Ui, drag: egui::DragValue) -> Response {
    ui.scope(|ui| {
        let s = ui.style_mut();
        s.drag_value_text_style = egui::TextStyle::Monospace;
        s.visuals.override_text_color = Some(theme::ACCENT);
        for w in [&mut s.visuals.widgets.inactive, &mut s.visuals.widgets.hovered, &mut s.visuals.widgets.active] {
            w.weak_bg_fill = Color32::TRANSPARENT;
            w.bg_fill = Color32::TRANSPARENT;
            w.bg_stroke = egui::Stroke::NONE;
        }
        s.spacing.button_padding.x = 2.0;
        let r = ui.add(drag);
        if r.hovered() || r.dragged() {
            let y = r.rect.center().y + 7.0;
            let mut x = r.rect.min.x + 2.0;
            while x < r.rect.max.x - 2.0 {
                ui.painter().hline(egui::Rangef::new(x, (x + 2.0).min(r.rect.max.x - 2.0)), y, egui::Stroke::new(1.0_f32, theme::ACCENT));
                x += 4.0;
            }
            ui.ctx().set_cursor_icon(egui::CursorIcon::ResizeHorizontal);
        }
        r
    }).inner
}

/// The name at the left of a settings row (Effect Controls, Preferences), as in the dialogs' grids: in a column of fixed width so the
/// controls after it line up; cut short with "…" if it doesn't fit.
pub fn row_name(ui: &mut Ui, name: &str, width: f32) {
    let (cell, _) = ui.allocate_exact_size(egui::vec2(width, theme::ROW), Sense::hover());
    let mut job = LayoutJob::simple_singleline(name.to_string(), FontId::proportional(theme::LABEL_SIZE), *theme::TEXT);
    job.wrap = egui::text::TextWrapping::truncate_at_width(width - 4.0);
    let g = ui.painter().layout_job(job);
    ui.painter().galley(egui::pos2(cell.min.x, cell.center().y - g.size().y / 2.0), g, *theme::TEXT);
}

/// A soft fade over the bottom of a scroll area while there is more below, so content running on past the panel's
/// edge reads as "scroll for more" instead of something cut off.
pub fn fade_bottom<R>(ui: &Ui, out: &egui::scroll_area::ScrollAreaOutput<R>) {
    let view = out.inner_rect;
    let more = out.content_size.y - out.state.offset.y - view.height();
    if more <= 1.0 { return; }
    let h = 18.0_f32.min(more + 6.0);
    let band = egui::Rect::from_min_max(egui::pos2(view.left(), view.bottom() - h), view.max);
    let bg = ui.visuals().panel_fill;
    let mut mesh = egui::Mesh::default();
    let clear = Color32::from_rgba_unmultiplied(bg.r(), bg.g(), bg.b(), 0);
    let i = mesh.vertices.len() as u32;
    mesh.colored_vertex(band.left_top(), clear);
    mesh.colored_vertex(band.right_top(), clear);
    mesh.colored_vertex(band.right_bottom(), bg);
    mesh.colored_vertex(band.left_bottom(), bg);
    mesh.add_triangle(i, i + 1, i + 2);
    mesh.add_triangle(i, i + 2, i + 3);
    ui.painter().add(egui::Shape::mesh(mesh));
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
    ui.label(spaced(&title.to_uppercase(), theme::bold(10.5), *theme::TEXT_DIM, 1.2));
    ui.add_space(2.0);
}

/// A group of tools in a toolbar sitting in a shallow dark tray, like a segmented control.
pub fn tool_group<R>(ui: &mut Ui, add: impl FnOnce(&mut Ui) -> R) -> R {
    egui::Frame::new().fill(*theme::SUNKEN).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS + 1)
        .inner_margin(egui::Margin::same(1))
        .show(ui, |ui| ui.horizontal(|ui| { ui.spacing_mut().item_spacing.x = 1.0; add(ui) }).inner).inner
}

/// A thin upright line between groups of tools in a toolbar.
pub fn tool_divider(ui: &mut Ui) {
    let (rect, _) = ui.allocate_exact_size(egui::vec2(9.0, theme::CONTROL - 6.0), Sense::hover());
    ui.painter().vline(rect.center().x, rect.y_range(), egui::Stroke::new(1.0_f32, theme::LINE_STRONG));
}

/// The frame of a panel: a square card with a hairline edge, floating on the window's background with a
/// small gap (`outer`) around it.
pub fn panel_frame(outer: egui::Margin) -> egui::Frame {
    egui::Frame::new().fill(*theme::PANEL).corner_radius(theme::PANEL_RADIUS).outer_margin(outer)
}

/// A rectangle shaded from `top` to `bottom`: clips, chips and big buttons get a little depth this way.
pub fn gradient_rect(p: &egui::Painter, rect: egui::Rect, radius: f32, top: Color32, bottom: Color32) {
    let radius = radius.min(rect.width() / 2.0).min(rect.height() / 2.0).max(0.0);
    gradient_rect_corners(p, rect, egui::epaint::CornerRadiusF32::same(radius), top, bottom);
}

/// `gradient_rect` with each corner's own radius.
pub fn gradient_rect_corners(p: &egui::Painter, rect: egui::Rect, corners: egui::epaint::CornerRadiusF32, top: Color32, bottom: Color32) {
    if rect.width() <= 0.0 || rect.height() <= 0.0 { return; }
    // Square corners in every style.
    let c = |r: f32| r.min(2.0);
    let corners = egui::epaint::CornerRadiusF32 { nw: c(corners.nw), ne: c(corners.ne), sw: c(corners.sw), se: c(corners.se) };
    let mut path = vec![];
    egui::epaint::tessellator::path::rounded_rectangle(&mut path, rect, corners);
    let colour = |y: f32| top.lerp_to_gamma(bottom, ((y - rect.min.y) / rect.height()).clamp(0.0, 1.0));
    let mut mesh = egui::Mesh::default();
    mesh.colored_vertex(rect.center(), colour(rect.center().y));
    let n = path.len() as u32;
    for q in &path { mesh.colored_vertex(*q, colour(q.y)); }
    for i in 0..n { mesh.add_triangle(0, 1 + i, 1 + (i + 1) % n); }
    p.add(egui::Shape::mesh(mesh));
}

/// A slider across the room there is, drawn the desktop way: a thin rail filled in the accent up to the value and a
/// light round handle with an accent ring (bigger while hovered or dragged). Linear only.
pub fn slider(ui: &mut Ui, enabled: bool, value: &mut f64, range: std::ops::RangeInclusive<f64>) -> Response {
    let (lo, hi) = (*range.start(), *range.end());
    let r = ui.scope(|ui| {
        ui.spacing_mut().slider_width = ui.available_width();
        ui.spacing_mut().interact_size.y = 16.0;
        ui.add_enabled(enabled, egui::Slider::new(value, range).show_value(false))
    }).inner;
    if hi > lo && ui.is_rect_visible(r.rect) {
        let radius = r.rect.height() / 2.5;
        let x = egui::remap_clamp(*value, lo..=hi, (r.rect.min.x + radius) as f64..=(r.rect.max.x - radius) as f64) as f32;
        let c = egui::pos2(x, r.rect.center().y);
        let big = enabled && (r.hovered() || r.dragged());
        let size = if big { 7.0 } else { 6.0 };
        let p = ui.painter();
        p.circle_filled(c + egui::vec2(0.0, 1.0), size + 1.0, Color32::from_black_alpha(110));
        p.circle(c, size, if enabled { Color32::from_rgb(236, 242, 250) } else { *theme::TEXT_FAINT },
            egui::Stroke::new(2.0_f32, if enabled { theme::ACCENT_MID } else { *theme::LINE_STRONG }));
    }
    r
}

/// The frame of a dialog (a modal window): the panel's navy, a generous margin, round corners and the theme's soft
/// shadow.
pub fn dialog_frame(ctx: &egui::Context) -> egui::Frame {
    egui::Frame::popup(&ctx.style()).fill(*theme::PANEL).stroke(egui::Stroke::new(1.0_f32, theme::LINE_STRONG))
        .inner_margin(DIALOG_MARGIN).corner_radius(theme::PANEL_RADIUS + 2)
}

/// The title bar of a dialog, matching the windows' own: the name centred in bold, a close button at the right
/// (when `closable`) and a hairline under it across the whole dialog. The close button closes the dialog the way
/// Esc does (egui's `ui.close()`, which the dialog's `should_close` reports). For dialogs in `dialog_frame`.
pub fn dialog_title(ui: &mut Ui, title: &str, closable: bool) {
    let margin = DIALOG_MARGIN as f32;
    let width = ui.available_width();
    let (bar, _) = ui.allocate_exact_size(egui::vec2(width, theme::CONTROL + 4.0), Sense::hover());
    let p = ui.painter();
    p.text(bar.center(), egui::Align2::CENTER_CENTER, title, theme::bold(theme::HEADING_SIZE), Color32::WHITE);
    p.hline(egui::Rangef::new(bar.min.x - margin, bar.max.x + margin), bar.max.y + margin / 2.0, egui::Stroke::new(1.0_f32, theme::LINE));
    if closable {
        let x = egui::Rect::from_center_size(egui::pos2(bar.max.x - theme::CONTROL / 2.0 + 4.0, bar.center().y), egui::vec2(theme::CONTROL, theme::CONTROL));
        let r = ui.interact(x, ui.id().with(("dialog-close", title)), Sense::click());
        if r.hovered() { ui.painter().rect_filled(x, theme::RADIUS, theme::HOVER); }
        ui.painter().text(x.center(), egui::Align2::CENTER_CENTER, icons::CLOSE, FontId::proportional(theme::ICON_SIZE), if r.hovered() { Color32::WHITE } else { *theme::TEXT_DIM });
        r.widget_info(|| WidgetInfo::labeled(WidgetType::Button, true, "Close"));
        if r.on_hover_text("Close (Esc)").clicked() { ui.close(); }
    }
    ui.add_space(margin);
}

/// The room inside a dialog's frame.
pub const DIALOG_MARGIN: i8 = 18;

/// A card inside a panel: a slightly lighter box with a hairline edge.
pub fn card() -> egui::Frame {
    egui::Frame::new().fill(*theme::SURFACE).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::PANEL_RADIUS - 2)
        .inner_margin(egui::Margin::symmetric(8, 6))
}

/// The height of a panel's tab strip.
pub const HEADER_HEIGHT: f32 = theme::TAB_HEIGHT;

/// Paints a panel's top strip (tabs or toolbar) across the whole panel, with the panel's top corners and a
/// hairline under it. `top` is where the strip starts.
pub fn header_strip(ui: &Ui, top: f32) -> egui::Rect {
    let full = ui.max_rect();
    let strip = egui::Rect::from_min_size(egui::pos2(full.min.x - theme::PANEL_PAD as f32, top),
        egui::vec2(full.width() + 2.0 * theme::PANEL_PAD as f32, HEADER_HEIGHT));
    let r = theme::PANEL_RADIUS;
    ui.painter().rect_filled(strip, egui::CornerRadius { nw: *r, ne: *r, sw: 0, se: 0 }, theme::SURFACE);
    ui.painter().hline(strip.x_range(), strip.max.y - 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
    strip
}

/// A panel's tab strip: tabs with an accent line under the chosen one, then whatever `right` adds at the right
/// end. Gives the tab clicked, if any. The strip spans the whole panel, with a line under it.
pub fn panel_header<R>(ui: &mut Ui, tabs: &[(&str, &str)], active: usize, right: impl FnOnce(&mut Ui) -> R) -> (Option<usize>, R) {
    let mut clicked = None;
    header_strip(ui, ui.cursor().min.y);
    let inner = ui.horizontal(|ui| {
        ui.set_min_height(HEADER_HEIGHT);
        ui.spacing_mut().item_spacing.x = 0.0;
        ui.add_space(-(theme::PANEL_PAD as f32) + 4.0);
        for (i, (icon, name)) in tabs.iter().enumerate() {
            if tab(ui, icon, name, i == active, tabs.len() > 1).clicked() { clicked = Some(i); }
        }
        ui.spacing_mut().item_spacing.x = 2.0;
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.add_space(-2.0);
            right(ui)
        }).inner
    });
    ui.add_space(4.0);
    (clicked, inner.inner)
}

/// One tab: bright words with a 2-pixel accent bar along its bottom when chosen; grey words otherwise, lighter on
/// hover.
pub fn tab(ui: &mut Ui, icon: &str, name: &str, on: bool, clickable: bool) -> Response {
    let pad = 10.0;
    let id = ui.next_auto_id();
    let hovered = ui.ctx().read_response(id).is_some_and(|r| r.hovered()) && clickable;
    let colour = if on { Color32::WHITE } else if hovered { *theme::TEXT } else { *theme::TEXT_DIM };
    let mut job = LayoutJob::default();
    if !icon.is_empty() {
        job.append(&format!("{icon}  "), 0.0, TextFormat { font_id: FontId::proportional(theme::ICON_SIZE), color: if on { theme::ACCENT } else { colour }, valign: egui::Align::Center, ..Default::default() });
    }
    let font = if on { theme::bold(theme::TEXT_SIZE) } else { FontId::proportional(theme::TEXT_SIZE) };
    job.append(name, 0.0, TextFormat { font_id: font, color: colour, valign: egui::Align::Center, ..Default::default() });
    let galley = ui.painter().layout_job(job);
    let size = egui::vec2(galley.size().x + 2.0 * pad, HEADER_HEIGHT);
    let (rect, r) = ui.allocate_exact_size(size, if clickable { Sense::click() } else { Sense::hover() });
    let p = ui.painter();
    if on {
        let bar = egui::Rect::from_min_max(egui::pos2(rect.min.x + pad - 2.0, rect.max.y - 2.0), egui::pos2(rect.max.x - pad + 2.0, rect.max.y));
        p.rect_filled(bar, egui::CornerRadius { nw: 2, ne: 2, sw: 0, se: 0 }, theme::ACCENT);
    } else if r.hovered() && clickable {
        p.rect_filled(rect.shrink2(egui::vec2(2.0, 5.0)), theme::RADIUS, theme::HOVER);
    }
    p.galley(egui::pos2(rect.min.x + pad, rect.center().y - galley.size().y / 2.0), galley, colour);
    focus_ring(ui, &r, rect.shrink2(egui::vec2(2.0, 3.0)));
    r.widget_info(|| WidgetInfo::selected(WidgetType::SelectableLabel, true, on, name));
    r
}

/// An empty state: a large faint icon in a soft circle, a heading and a line of help, centred in the space left.
pub fn empty_state(ui: &mut Ui, icon: &str, heading: &str, help: &str) {
    // A column at most 340 points wide in the middle, so the help wraps into an even block.
    let avail = ui.available_rect_before_wrap();
    let w = avail.width().min(340.0);
    let column = egui::Rect::from_min_size(egui::pos2(avail.center().x - w / 2.0, avail.min.y), egui::vec2(w, avail.height()));
    let r = ui.scope_builder(egui::UiBuilder::new().max_rect(column).layout(egui::Layout::top_down(egui::Align::Center)), |ui| {
        ui.add_space((avail.height() * 0.2).clamp(12.0, 80.0));
        let (rect, _) = ui.allocate_exact_size(egui::vec2(56.0, 56.0), Sense::hover());
        ui.painter().circle_filled(rect.center(), 28.0, theme::SURFACE);
        ui.painter().circle_stroke(rect.center(), 28.0, egui::Stroke::new(1.0_f32, theme::LINE));
        ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, icon, FontId::proportional(24.0), *theme::TEXT_DIM);
        ui.add_space(10.0);
        ui.label(RichText::new(heading).font(theme::bold(theme::HEADING_SIZE - 1.0)).color(theme::TEXT));
        ui.add_space(2.0);
        ui.add(egui::Label::new(RichText::new(help).size(theme::LABEL_SIZE).color(theme::TEXT_DIM)).halign(egui::Align::Center));
    });
    ui.advance_cursor_after_rect(egui::Rect::from_min_max(avail.min, egui::pos2(avail.max.x, r.response.rect.max.y)));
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
/// "29.97", "30": a frame rate as a bare number, for a narrow column.
/// A time as the preferences want it: timecode, or the frame's number.
pub fn time_text(rate: editor_core::FrameRate, t: editor_core::Time) -> String {
    if crate::prefs::frames_display() { rate.frame_index(t.max(editor_core::Time::ZERO)).to_string() } else { rate.timecode(t) }
}

pub fn rate_number(rate: editor_core::FrameRate) -> String {
    let fps = rate.per_second();
    if (fps - fps.round()).abs() < 0.001 { format!("{fps:.0}") } else { format!("{fps:.2}") }
}

pub fn rate_text(rate: editor_core::FrameRate) -> String {
    let fps = rate.per_second();
    if (fps - fps.round()).abs() < 0.001 { format!("{fps:.0} fps") } else { format!("{fps:.2} fps") }
}

/// The width of the setting names at the left of a dialog (and of Preferences), so every dialog's controls line up.
pub const NAME_WIDTH: f32 = 150.0;

/// A named group of settings in a dialog: small spaced capitals and a hairline across.
pub fn dialog_heading(ui: &mut Ui, title: &str) {
    ui.add_space(10.0);
    ui.horizontal(|ui| {
        ui.label(spaced(&title.to_uppercase(), theme::bold(10.5), *theme::TEXT_DIM, 1.0));
        let (line, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 10.0), Sense::hover());
        ui.painter().hline(line.x_range(), line.center().y, egui::Stroke::new(1.0_f32, theme::LINE));
    });
    ui.add_space(2.0);
}

/// One setting: its name in the fixed column, then its controls.
pub fn dialog_row(ui: &mut Ui, name: &str, add: impl FnOnce(&mut Ui)) {
    ui.horizontal(|ui| {
        ui.set_min_height(theme::ROW + 2.0);
        row_name(ui, name, NAME_WIDTH);
        add(ui);
    });
}

/// A setting whose controls take more than one line: the name stays on the first line.
pub fn dialog_tall_row(ui: &mut Ui, name: &str, add: impl FnOnce(&mut Ui)) {
    ui.horizontal_top(|ui| {
        row_name(ui, name, NAME_WIDTH);
        ui.vertical(|ui| {
            ui.add_space(4.0);
            add(ui);
        });
    });
    ui.add_space(4.0);
}

/// Small grey words under the setting they explain, lined up with the controls.
pub fn dialog_hint(ui: &mut Ui, text: &str) {
    ui.add_space(2.0);
    ui.horizontal_top(|ui| {
        ui.add_space(NAME_WIDTH + ui.spacing().item_spacing.x);
        ui.add(egui::Label::new(egui::RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)).wrap());
    });
}

/// Grey words across the whole dialog (what it does, before the settings).
pub fn dialog_intro(ui: &mut Ui, text: &str) {
    ui.add(egui::Label::new(egui::RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)).wrap());
    ui.add_space(2.0);
}

/// What the buttons at the foot of a dialog were pressed for.
#[derive(Clone, Copy, Default)]
pub struct DialogButtons { pub cancel: bool, pub primary: bool }

/// The foot of a dialog, the same everywhere: a line, then (at the left) anything extra, and at the right the
/// primary button last with Cancel (or Close) before it. Esc does what Cancel does; the caller reads it.
pub fn dialog_buttons(ui: &mut Ui, left: impl FnOnce(&mut Ui), cancel: &str, primary: Option<(&str, bool)>) -> DialogButtons {
    let mut out = DialogButtons::default();
    ui.add_space(6.0);
    ui.separator();
    ui.horizontal(|ui| {
        left(ui);
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            if let Some((text, enabled)) = primary {
                if accent_button(ui, text, text, enabled).clicked() { out.primary = true; }
                if plain_button(ui, cancel, cancel, true).clicked() { out.cancel = true; }
            } else if cancel == "Close" {
                // A dialog with nothing to apply: Close is its default button.
                if accent_button(ui, cancel, cancel, true).clicked() { out.cancel = true; }
            } else if plain_button(ui, cancel, cancel, true).clicked() { out.cancel = true; }
        });
    });
    out
}

/// Gives a control its name for screen readers (a slider in a dialog row has no words of its own).
pub fn named(r: Response, label: &str) -> Response {
    r.widget_info(|| WidgetInfo::labeled(WidgetType::Slider, true, label));
    r
}
