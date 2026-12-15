//! Bins in the Project panel, as in Premiere: folders for the media, a path bar to go back up, a New bin button,
//! colour labels and star ratings on items, and moving items between bins by dragging them onto a bin or with
//! the right-click menu. The rules (names, moving, what a removed bin's contents become) are the core's
//! (`editor_core::bins`); every change is one undo step.

use super::media_bin::MediaDrag;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::bins::{Bin, BinResult, MediaLabel};
use editor_core::{EditError, Id, Project};
use egui::{RichText, Sense};

/// Which bin the Project panel shows, and a bin being renamed.
#[derive(Default)]
pub struct BinsView {
    /// None: the top of the project.
    pub current: Option<Id>,
    renaming: Option<(Id, String)>,
}

/// A bin rule as one undo step; its message is shown when it refuses.
pub fn bin_edit<T>(editor: &mut Editor, name: &str, change: impl FnOnce(&mut Project) -> BinResult<T>) -> bool {
    let mut refused = None;
    let done = editor.edit(name, |p: &mut Project| change(p).map_err(|e| {
        let message = e.to_string();
        refused = Some(message);
        // Stands in for the bin's own reason, shown below instead.
        EditError::NoSuchMedia
    }));
    if let Some(message) = refused { editor.show_message(message); }
    done
}

/// A label's colour on screen.
pub fn label_colour(label: MediaLabel) -> egui::Color32 {
    let [r, g, b] = label.rgb();
    egui::Color32::from_rgb(r, g, b)
}

impl BinsView {
    /// The path bar (Project › Bin › Bin) and the New bin button. Items dropped on a part of the path go there.
    pub fn path_bar(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        if self.current.is_some_and(|b| editor.project().panel().bin(b).is_none()) { self.current = None; }
        let path = editor.project().bin_path(self.current);
        let mut moves = None;
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 2.0;
            let mut stops: Vec<(Option<Id>, String)> = vec![(None, "Project".to_string())];
            stops.extend(path.iter().map(|b| (Some(b.id), b.name.clone())));
            let last = stops.len() - 1;
            for (i, (bin, name)) in stops.into_iter().enumerate() {
                if i > 0 { ui.label(RichText::new("›").color(theme::TEXT_DIM)); }
                let here = i == last;
                let text = RichText::new(name.clone()).size(theme::SMALL_SIZE).color(if here { theme::TEXT } else { theme::ACCENT });
                let r = ui.add(egui::Button::new(text).frame(false).sense(if here { Sense::hover() } else { Sense::click() }));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Go to {name}")));
                if r.clicked() { self.current = bin; }
                if let Some(drag) = r.dnd_release_payload::<MediaDrag>() { moves = Some((drag.0, bin)); }
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let new = widgets::icon_button(ui, icons::SQUARE_PLUS, "New bin: a folder for media in this bin", true);
                if new.clicked() {
                    let parent = self.current;
                    let mut made = None;
                    if bin_edit(editor, "New bin", |p| { made = Some(p.add_bin("", parent)?); Ok(()) }) {
                        if let Some(id) = made {
                            let name = editor.project().panel().bin(id).map(|b| b.name.clone()).unwrap_or_default();
                            self.renaming = Some((id, name));
                        }
                    }
                }
            });
        });
        if let Some((item, bin)) = moves { bin_edit(editor, "Move to bin", |p| p.move_to_bin(&[item], bin)); }
    }

    /// The bins inside the one shown, as folder rows above its media: double-click to open one, drop media on it to
    /// move it there, right-click to rename, label or remove it.
    pub fn bin_rows(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let bins: Vec<Bin> = editor.project().bin_contents(self.current, Default::default()).bins;
        for bin in bins {
            if let Some((id, name)) = self.renaming.as_mut().filter(|(id, _)| *id == bin.id) {
                let id = *id;
                let field = ui.add(egui::TextEdit::singleline(name).desired_width(f32::INFINITY));
                field.widget_info(|| egui::WidgetInfo::text_edit(true, name.clone(), "", "Bin name"));
                if !field.has_focus() && !field.lost_focus() { field.request_focus(); }
                if field.lost_focus() {
                    let name = name.clone();
                    self.renaming = None;
                    bin_edit(editor, "Rename bin", |p| p.rename_panel_item(id, &name));
                }
                continue;
            }
            let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::click());
            let dropping = r.dnd_hover_payload::<MediaDrag>().is_some();
            let p = ui.painter();
            if dropping { p.rect_stroke(rect.shrink(1.0), 2, egui::Stroke::new(1.0_f32, theme::ACCENT), egui::StrokeKind::Inside); }
            else if r.hovered() { p.rect_filled(rect, 0, theme::HOVER); }
            let colour = bin.label.map(label_colour).unwrap_or(theme::AMBER);
            p.text(egui::pos2(rect.min.x + 6.0, rect.center().y), egui::Align2::LEFT_CENTER, icons::FOLDER,
                egui::FontId::proportional(theme::ICON_SIZE), colour);
            p.text(egui::pos2(rect.min.x + 24.0, rect.center().y), egui::Align2::LEFT_CENTER, &bin.name,
                egui::FontId::proportional(theme::TEXT_SIZE), theme::TEXT);
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Bin {}, double-click to open it", bin.name)));
            if r.double_clicked() { self.current = Some(bin.id); }
            if let Some(drag) = r.dnd_release_payload::<MediaDrag>() {
                bin_edit(editor, "Move to bin", |p| p.move_to_bin(&[drag.0], Some(bin.id)));
            }
            let r = r.on_hover_text("Double-click to open; drop media here to move it into this bin");
            r.context_menu(|ui| {
                if ui.button("Open").clicked() { self.current = Some(bin.id); ui.close(); }
                if ui.button("Rename").clicked() { self.renaming = Some((bin.id, bin.name.clone())); ui.close(); }
                label_menu(ui, editor, bin.id, bin.label);
                ui.separator();
                if ui.button("Remove bin (its media moves up)").clicked() {
                    bin_edit(editor, "Remove bin", |p| p.remove_bin(bin.id));
                    ui.close();
                }
            });
        }
    }

    /// The right-click menu of a media item: its label, its rating and which bin it is in.
    pub fn item_menu(&mut self, ui: &mut egui::Ui, editor: &mut Editor, id: Id) {
        let item = editor.project().panel_item(id);
        let (label, rating) = item.as_ref().map(|i| (i.label, i.rating)).unwrap_or((None, 0));
        label_menu(ui, editor, id, label);
        ui.menu_button("Rating", |ui| {
            for stars in 0..=5 {
                let text = if stars == 0 { "No rating".to_string() } else { "★".repeat(stars as usize) };
                if widgets::menu_check(ui, &text, "", stars == rating) {
                    bin_edit(editor, "Rate", |p| p.set_rating(stars, &[id]));
                    ui.close();
                }
            }
        });
        ui.menu_button("Move to bin", |ui| {
            let bins = editor.project().panel().bins;
            let here = editor.project().bin_of(id);
            if widgets::menu_check(ui, "Project (the top)", "", here.is_none()) {
                bin_edit(editor, "Move to bin", |p| p.move_to_bin(&[id], None));
                ui.close();
            }
            for b in bins {
                let path: Vec<String> = editor.project().bin_path(Some(b.id)).into_iter().map(|b| b.name).collect();
                if widgets::menu_check(ui, &path.join(" › "), "", here == Some(b.id)) {
                    bin_edit(editor, "Move to bin", |p| p.move_to_bin(&[id], Some(b.id)));
                    ui.close();
                }
            }
            ui.separator();
            if ui.button("New bin with it").clicked() {
                let parent = self.current;
                bin_edit(editor, "New bin", |p| { let b = p.add_bin("", parent)?; p.move_to_bin(&[id], Some(b)) });
                ui.close();
            }
        });
    }
}

/// Premiere's sixteen colour labels, and None.
fn label_menu(ui: &mut egui::Ui, editor: &mut Editor, id: Id, current: Option<MediaLabel>) {
    ui.menu_button("Label", |ui| {
        if widgets::menu_check(ui, "None", "", current.is_none()) {
            bin_edit(editor, "Label", |p| p.set_label(None, &[id]));
            ui.close();
        }
        for &l in MediaLabel::ALL {
            let text = RichText::new(format!("■  {}", l.title())).color(label_colour(l));
            let r = ui.add(egui::Button::new(text).selected(current == Some(l)));
            if r.clicked() {
                bin_edit(editor, "Label", |p| p.set_label(Some(l), &[id]));
                ui.close();
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_label_has_a_visible_colour() {
        for &l in MediaLabel::ALL {
            let c = label_colour(l);
            assert!(c.r() as u32 + c.g() as u32 + c.b() as u32 > 120, "{l:?}");
        }
    }
}
