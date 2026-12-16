//! The small window a click on a marker's pin opens, as the iPad's marker editor (MarkerRibbon.swift): its name,
//! its colour and Delete. A new name is kept when Enter is pressed or the window closes; each change is one undo
//! step. Escape or a click elsewhere closes it.

use super::timeline::marker_colour;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::{Id, MarkerColor};
use egui::{Pos2, RichText};

#[derive(Default)]
pub struct MarkerPopup {
    open: Option<Open>,
}

struct Open {
    marker: Id,
    name: String,
    /// The window is ignored by "click elsewhere" in the frame it opened (that click opened it).
    fresh: bool,
}

impl MarkerPopup {
    pub fn open(&mut self, editor: &Editor, marker: Id) {
        let name = editor.project().markers.iter().find(|m| m.id == marker).map(|m| m.name.clone()).unwrap_or_default();
        self.open = Some(Open { marker, name, fresh: true });
    }

    /// `pin` gives where a marker's pin is on screen, for a time: the window hangs under it.
    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor, pin: impl Fn(editor_core::Time) -> Pos2) {
        let Some(open) = &mut self.open else { return };
        let id = open.marker;
        let Some(marker) = editor.project().markers.iter().find(|m| m.id == id).cloned() else { self.open = None; return };
        let mut close = false;
        let area = egui::Area::new(egui::Id::new(("marker-popup", id)))
            .order(egui::Order::Foreground)
            .fixed_pos(pin(marker.time) + egui::vec2(-14.0, 4.0))
            .constrain(true)
            .show(ctx, |ui| {
                egui::Frame::popup(ui.style()).show(ui, |ui| {
                    ui.set_width(220.0);
                    ui.horizontal(|ui| {
                        let (colour, _) = marker_colour(marker.color);
                        ui.label(RichText::new(icons::BOOKMARK_PLUS).color(colour).size(theme::ICON_SIZE));
                        ui.label(RichText::new("Marker").font(theme::bold(theme::TEXT_SIZE + 0.5)));
                        let time = crate::ui::widgets::time_text(editor.project().settings.frame_rate, marker.time);
                        ui.label(RichText::new(time).monospace().color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if widgets::icon_button(ui, icons::CLOSE, "Close (Esc)", true).clicked() { close = true; }
                        });
                    });
                    let name = ui.add(egui::TextEdit::singleline(&mut open.name).desired_width(f32::INFINITY).hint_text("Name"));
                    name.widget_info(|| egui::WidgetInfo::text_edit(true, open.name.clone(), "", "Marker name"));
                    if open.fresh { name.request_focus(); }
                    if name.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) { close = true; }
                    ui.add_space(2.0);
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 4.0;
                        for colour in MarkerColor::ALL {
                            let (fill, label) = marker_colour(colour);
                            let on = colour == marker.color;
                            let b = ui.add(egui::Button::new("").fill(fill).corner_radius(theme::RADIUS)
                                .min_size(egui::vec2(theme::CONTROL, theme::CONTROL))
                                .stroke(if on { egui::Stroke::new(2.0_f32, egui::Color32::WHITE) } else { egui::Stroke::NONE }));
                            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("{label} marker")));
                            if b.on_hover_text(label).clicked() && !on {
                                editor.update_marker("Marker colour", id, |m| m.color = colour);
                            }
                        }
                    });
                    ui.add_space(2.0);
                    ui.separator();
                    let delete = ui.add(egui::Button::new(RichText::new(format!("{}  Delete marker", icons::TRASH)).color(theme::DANGER)).frame_when_inactive(false));
                    delete.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Delete marker"));
                    if delete.clicked() {
                        editor.remove_marker(id);
                        close = true;
                    }
                });
            });
        let outside = ctx.input(|i| i.pointer.any_pressed())
            && ctx.input(|i| i.pointer.interact_pos()).is_some_and(|p| !area.response.rect.contains(p));
        if ctx.input(|i| i.key_pressed(egui::Key::Escape)) || (outside && !open.fresh) { close = true; }
        open.fresh = false;
        if close {
            let name = open.name.trim().to_string();
            if editor.project().markers.iter().any(|m| m.id == id && m.name != name) {
                editor.update_marker("Rename marker", id, |m| m.name = name);
            }
            self.open = None;
        }
    }
}
