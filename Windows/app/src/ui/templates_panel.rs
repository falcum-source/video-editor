//! The Templates tab of the left panel: ready-made graphics (lower thirds, subscribe buttons, kill feeds, timers,
//! callouts…) from editor_core::templates. Search or pick a category, click one to give it its words and colour, then
//! "Add" it at the playhead (or double-click it), or drag it onto the timeline. A template is a few ordinary clips,
//! linked (or nested into one compound clip), each still editable on its own. One undo step.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::templates::{GraphicTemplate, TemplateCategory, TemplateOptions};
use editor_core::{Id, Rgba, Time};
use egui::{Color32, RichText, Sense};

/// What is carried while a template is dragged onto the timeline: with the words and colour it was given.
#[derive(Clone, Debug)]
pub struct TemplateDrag { pub template: GraphicTemplate, pub options: TemplateOptions, pub nest: bool }

#[derive(Default)]
pub struct TemplatesPanel {
    query: String,
    category: Option<TemplateCategory>,
    selected: Option<(GraphicTemplate, TemplateOptions)>,
    nest: bool,
}

fn colour(c: Rgba) -> Color32 {
    let b = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    Color32::from_rgba_unmultiplied(b(c.red), b(c.green), b(c.blue), b(c.alpha))
}

fn rgba(c: Color32) -> Rgba {
    let [r, g, b, a] = c.to_srgba_unmultiplied();
    Rgba::new(r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0, a as f64 / 255.0)
}

/// Puts a template on the timeline at `at` as one undo step and selects what it made.
pub fn add(editor: &mut Editor, template: GraphicTemplate, options: &TemplateOptions, at: Time, nest: bool) {
    let mut placed: Vec<Id> = vec![];
    let done = editor.edit("Add template", |p| p.add_template(template, Some(options), at, None, nest).map(|ids| placed = ids));
    if done { super::multi_select::select(editor, placed); }
}

impl TemplatesPanel {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        ui.add_space(4.0);
        ui.add(egui::TextEdit::singleline(&mut self.query).hint_text(format!("{}  Search templates", icons::SEARCH))
            .desired_width(f32::INFINITY).margin(egui::vec2(4.0, 2.0)));
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(3.0, 3.0);
            let all = ui.selectable_label(self.category.is_none(), "All");
            if all.clicked() { self.category = None; }
            for c in TemplateCategory::ALL {
                if ui.selectable_label(self.category == Some(c), c.title()).clicked() {
                    self.category = if self.category == Some(c) { None } else { Some(c) };
                }
            }
        });
        self.details(ui, editor);
        ui.add_space(2.0);
        let found = GraphicTemplate::search(&self.query, self.category);
        if found.is_empty() {
            ui.add_space(16.0);
            ui.vertical_centered(|ui| { ui.label(RichText::new("No templates match.").color(theme::TEXT_DIM)); });
            return;
        }
        let mut add_now: Option<GraphicTemplate> = None;
        egui::ScrollArea::vertical().id_salt("templates-list").auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 0.0;
            for (n, t) in found.iter().enumerate() {
                let options = match &self.selected { Some((s, o)) if s == t => o.clone(), _ => TemplateOptions::defaults(*t) };
                let drag = TemplateDrag { template: *t, options, nest: self.nest };
                let selected = self.selected.as_ref().is_some_and(|(s, _)| s == t);
                let response = ui.dnd_drag_source(egui::Id::new(("template", t.raw())), drag, |ui| {
                    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 8.0), Sense::hover());
                    let hovered = ui.rect_contains_pointer(rect);
                    let p = ui.painter();
                    if selected { p.rect_filled(rect, 0, theme::ACCENT_DIM); } else if hovered { p.rect_filled(rect, 0, theme::HOVER); }
                    else if n % 2 == 1 { p.rect_filled(rect, 0, Color32::from_rgb(26, 30, 40)); }
                    // A tile in the template's own colour, with its first letters.
                    let tile = egui::Rect::from_min_size(egui::pos2(rect.min.x + 6.0, rect.center().y - 14.0), egui::vec2(46.0, 28.0));
                    p.rect_filled(tile, 3, colour(t.default_accent()).gamma_multiply(0.85));
                    let letters: String = t.title().split_whitespace().filter_map(|w| w.chars().next()).take(2).collect::<String>().to_uppercase();
                    p.text(tile.center(), egui::Align2::CENTER_CENTER, letters, egui::FontId::proportional(12.0), Color32::WHITE);
                    p.text(egui::pos2(tile.max.x + 8.0, rect.center().y - 7.0), egui::Align2::LEFT_CENTER, t.title(), egui::FontId::proportional(theme::TEXT_SIZE), theme::TEXT);
                    let length = t.default_duration().map_or("to the end".to_string(), |d| format!("{:.0} s", d.as_seconds()));
                    p.text(egui::pos2(tile.max.x + 8.0, rect.center().y + 8.0), egui::Align2::LEFT_CENTER, format!("{} · {length}", t.category().title()),
                        egui::FontId::proportional(theme::SMALL_SIZE), theme::TEXT_DIM);
                }).response;
                let r = ui.interact(response.rect, egui::Id::new(("template-click", t.raw())), Sense::click());
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Template {}, click to set it up, double-click to add", t.title())));
                if r.clicked() { self.selected = Some((*t, TemplateOptions::defaults(*t))); }
                if r.double_clicked() { add_now = Some(*t); }
                r.on_hover_text("Click to give it words and a colour; double-click to put it at the playhead, or drag it onto the timeline");
            }
        });
        if let Some(t) = add_now {
            let options = match &self.selected { Some((s, o)) if *s == t => o.clone(), _ => TemplateOptions::defaults(t) };
            let at = editor.playhead();
            add(editor, t, &options, at, self.nest);
        }
    }

    /// The chosen template's words and colour, and the Add button.
    fn details(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let Some((template, options)) = &mut self.selected else { return };
        let template = *template;
        let mut go = false;
        let mut close = false;
        widgets::card().show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.label(RichText::new(template.title()).font(theme::bold(theme::TEXT_SIZE + 1.0)));
            for field in template.fields() {
                let mut text = options.field(field.id).unwrap_or("").to_string();
                let edit = if field.multiline {
                    ui.add(egui::TextEdit::multiline(&mut text).hint_text(field.title).desired_rows(2).desired_width(f32::INFINITY))
                } else {
                    ui.add(egui::TextEdit::singleline(&mut text).hint_text(field.title).desired_width(f32::INFINITY))
                };
                edit.widget_info(|| egui::WidgetInfo::text_edit(true, text.clone(), "", field.title));
                if edit.changed() { options.set_field(field.id, &text); }
            }
            ui.horizontal(|ui| {
                ui.label("Colour");
                let mut c = colour(options.accent);
                if ui.color_edit_button_srgba(&mut c).changed() { options.accent = rgba(c); }
                ui.checkbox(&mut self.nest, "One compound clip").on_hover_text("Nest its parts into a single clip instead of separate linked clips");
            });
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Add at playhead", "Add the template at the playhead", true).clicked() { go = true; }
                if widgets::plain_button(ui, "Close", "Close the setup", true).clicked() { close = true; }
            });
        });
        if go {
            let (options, nest) = (options.clone(), self.nest);
            let at = editor.playhead();
            add(editor, template, &options, at, nest);
        }
        if close { self.selected = None; }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colours_go_both_ways() {
        let c = Rgba::new(0.2, 0.4, 0.6, 1.0);
        let back = rgba(colour(c));
        assert!((back.red - c.red).abs() < 0.01 && (back.green - c.green).abs() < 0.01 && (back.blue - c.blue).abs() < 0.01);
    }

    #[test]
    fn adding_a_template_is_one_undo_step_that_selects_what_it_made() {
        let folder = std::env::temp_dir().join(format!("destinova-templates-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let before: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        let mut options = TemplateOptions::defaults(GraphicTemplate::LowerThird);
        options.set_field("text", "Jane Doe");
        add(&mut e, GraphicTemplate::LowerThird, &options, Time::seconds(1.0), false);
        let after: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        assert!(after > before);
        assert!(!e.selected_ids().is_empty());
        assert!(e.project().problems().is_empty(), "{:?}", e.project().problems());
        assert_eq!(e.undo_name(), Some("Add template"));
        e.undo();
        assert_eq!(e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before);
        // Nested: a single compound clip.
        add(&mut e, GraphicTemplate::KillFeed, &TemplateOptions::defaults(GraphicTemplate::KillFeed), Time::seconds(2.0), true);
        assert_eq!(e.selected_ids().len(), 1);
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
