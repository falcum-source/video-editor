//! The Markers tab of the left panel, as Premiere's Markers panel: every marker with its time, colour, name and note.
//! Click a row to jump to the marker; name, note and colour are edited in place (each kept when the field is left,
//! one undo step); a button deletes the marker, and the colour chips on top filter the list.
//! A marker's note is kept in the marker's unknown fields (`note`), which the model writes back unchanged.

use super::timeline::marker_colour;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::{Id, Marker, MarkerColor, Time};
use egui::{Color32, RichText, Sense};
use std::collections::{HashMap, HashSet};

#[derive(Default)]
pub struct MarkersPanel {
    /// Colours shown; none ticked shows all.
    filter: HashSet<MarkerColor>,
    /// Text being typed in a field, by marker and field, until it is kept.
    drafts: HashMap<(Id, Field), String>,
    /// Words to find in the markers' names and notes.
    search: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum Field { Name, Note }

/// A marker's note ("" when it has none).
pub fn note_of(m: &Marker) -> &str { m.extra.get("note").and_then(|v| v.as_str()).unwrap_or("") }

/// The markers to list: in time order (the model keeps them so), only the ticked colours when any are.
pub fn visible<'a>(markers: &'a [Marker], filter: &HashSet<MarkerColor>) -> Vec<&'a Marker> {
    markers.iter().filter(|m| filter.is_empty() || filter.contains(&m.color)).collect()
}

/// Whether a marker's name or note holds every word of `search` (any case).
pub fn matches(m: &Marker, search: &str) -> bool {
    let hay = format!("{} {}", m.name, note_of(m)).to_lowercase();
    search.to_lowercase().split_whitespace().all(|w| hay.contains(w))
}

impl MarkersPanel {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let rate = editor.project().settings.frame_rate;
        let total = editor.project().markers.len();
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 4.0;
            ui.label(RichText::new("Show").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            for colour in MarkerColor::ALL {
                let (fill, label) = marker_colour(colour);
                let on = self.filter.contains(&colour);
                let b = ui.add(egui::Button::new("").fill(if on { fill } else { fill.gamma_multiply(0.45) }).min_size(egui::vec2(18.0, 18.0))
                    .stroke(if on { egui::Stroke::new(2.0_f32, Color32::WHITE) } else { egui::Stroke::NONE }));
                b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("Show {label} markers")));
                if b.on_hover_text(label).clicked() && !self.filter.remove(&colour) { self.filter.insert(colour); }
            }
            if !self.filter.is_empty() && widgets::plain_button(ui, "All", "Show every colour", true).clicked() { self.filter.clear(); }
        });
        let find = ui.add(egui::TextEdit::singleline(&mut self.search).hint_text(format!("{}  Find in names and notes", icons::SEARCH)).desired_width(f32::INFINITY));
        find.widget_info(|| egui::WidgetInfo::text_edit(true, self.search.clone(), "", "Find markers"));
        ui.add_space(4.0);
        let shown: Vec<Marker> = visible(&editor.project().markers, &self.filter).into_iter().filter(|m| matches(m, &self.search)).cloned().collect();
        if shown.is_empty() {
            ui.add_space(20.0);
            ui.vertical_centered(|ui| {
                let words = if total == 0 { "No markers yet. Press M, or the marker button, to add one at the playhead." }
                    else if !self.search.trim().is_empty() { "No marker has those words." } else { "No markers in these colours." };
                ui.label(RichText::new(words).color(theme::TEXT_DIM));
            });
            return;
        }
        let playhead = editor.playhead();
        egui::ScrollArea::vertical().id_salt("markers-list").auto_shrink([false, false]).show(ui, |ui| {
            ui.spacing_mut().item_spacing.y = 2.0;
            for m in shown {
                let here = rate.snap(m.time) == rate.snap(playhead);
                let frame = egui::Frame::new().fill(if here { theme::ACCENT_DIM } else { theme::RAISED }).corner_radius(theme::RADIUS)
                    .inner_margin(egui::Margin::symmetric(6, 4));
                let row = frame.show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 4.0;
                        // The colour: click to choose another.
                        let (fill, label) = marker_colour(m.color);
                        let swatch = ui.add(egui::Button::new("").fill(fill).min_size(egui::vec2(18.0, 18.0)));
                        swatch.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Colour of {}: {label}", m.name)));
                        egui::Popup::menu(&swatch).show(|ui| {
                            for colour in MarkerColor::ALL {
                                let (c, name) = marker_colour(colour);
                                if ui.add(egui::Button::new(RichText::new(format!("●  {name}")).color(c))).clicked() {
                                    editor.update_marker("Marker colour", m.id, |x| x.color = colour);
                                    ui.close();
                                }
                            }
                        });
                        // Its kind: comment, chapter or flash cue.
                        let kind = super::marker_extras::kind_of(&m);
                        let k = ui.add(egui::Button::new(RichText::new(match kind { super::marker_extras::MarkerKind::Comment => "C", super::marker_extras::MarkerKind::Chapter => "Ch", super::marker_extras::MarkerKind::FlashCue => "FC" }).size(theme::SMALL_SIZE)).min_size(egui::vec2(24.0, 18.0)));
                        k.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Kind of {}: {}", m.name, kind.title())));
                        egui::Popup::menu(&k).show(|ui| {
                            for choice in super::marker_extras::MarkerKind::ALL {
                                if ui.selectable_label(choice == kind, choice.title()).clicked() {
                                    editor.update_marker("Marker kind", m.id, |x| super::marker_extras::set_kind(x, choice));
                                    ui.close();
                                }
                            }
                        });
                        ui.label(RichText::new(crate::ui::widgets::time_text(rate, m.time)).monospace().size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        // Its length (0: a marker at one moment), in seconds, on frames.
                        let mut secs = super::marker_extras::duration_of(&m).as_seconds();
                        let len = ui.add(egui::DragValue::new(&mut secs).range(0.0..=36_000.0).speed(0.05).suffix(" s").max_decimals(2));
                        len.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, format!("Length of {}", m.name)));
                        let len = len.on_hover_text("Length: a range marker spans this long (0: one moment)");
                        if len.changed() {
                            let d = rate.snap(Time::seconds(secs));
                            editor.update_marker("Marker length", m.id, |x| super::marker_extras::set_duration(x, d));
                        }
                        let width = (ui.available_width() - theme::CONTROL - 14.0).max(40.0);
                        self.field(ui, editor, &m, Field::Name, "Name", width);
                        let gone = widgets::icon_button(ui, icons::TRASH, &format!("Delete marker {}", m.name), true);
                        if gone.on_hover_text("Delete this marker").clicked() { editor.remove_marker(m.id); }
                    });
                    let width = ui.available_width();
                    self.field(ui, editor, &m, Field::Note, "Note", width);
                });
                // A click on the row's own space (not a field or button) jumps there.
                let r = ui.interact(row.response.rect, ui.id().with(("marker-row", m.id)), Sense::click());
                if r.clicked() && !ui.ctx().wants_keyboard_input() { editor.pause(); editor.seek(m.time); }
            }
        });
    }

    /// A text field for the marker's name or note: kept when it loses focus or Enter is pressed.
    fn field(&mut self, ui: &mut egui::Ui, editor: &mut Editor, m: &Marker, field: Field, hint: &str, width: f32) {
        let current = match field { Field::Name => m.name.as_str(), Field::Note => note_of(m) };
        let text = self.drafts.entry((m.id, field)).or_insert_with(|| current.to_string());
        let edit = ui.add(egui::TextEdit::singleline(text).hint_text(hint).desired_width(width));
        edit.widget_info(|| egui::WidgetInfo::text_edit(true, current.to_string(), text.clone(), format!("{hint} of the marker at {}", m.time.as_seconds())));
        if edit.lost_focus() {
            let new = self.drafts.remove(&(m.id, field)).unwrap_or_default();
            if new != current {
                match field {
                    Field::Name => editor.update_marker("Rename marker", m.id, |x| x.name = new),
                    Field::Note => editor.update_marker("Marker note", m.id, |x| {
                        if new.is_empty() { x.extra.remove("note"); } else { x.extra.insert("note".into(), new.into()); }
                    }),
                }
            }
        } else if !edit.has_focus() {
            // Not being typed in: show what the marker has now (an undo, or a change elsewhere).
            self.drafts.remove(&(m.id, field));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::Project;

    #[test]
    fn the_filter_lists_the_ticked_colours_or_all() {
        let mut p = Project::new("t");
        p.add_marker(Time::seconds(1.0), "a", MarkerColor::Red);
        p.add_marker(Time::seconds(2.0), "b", MarkerColor::Blue);
        p.add_marker(Time::seconds(3.0), "c", MarkerColor::Red);
        let mut filter = HashSet::new();
        assert_eq!(visible(&p.markers, &filter).len(), 3);
        filter.insert(MarkerColor::Red);
        let names: Vec<&str> = visible(&p.markers, &filter).iter().map(|m| m.name.as_str()).collect();
        assert_eq!(names, ["a", "c"]);
    }

    #[test]
    fn search_finds_words_in_names_and_notes() {
        let mut p = Project::new("t");
        let m = p.add_marker(Time::seconds(1.0), "Chorus start", MarkerColor::Red);
        p.update_marker(m.id, |x| { x.extra.insert("note".into(), "Fix the colour".into()); });
        assert!(matches(&p.markers[0], "chorus"));
        assert!(matches(&p.markers[0], "colour CHORUS"));
        assert!(!matches(&p.markers[0], "verse"));
        assert!(matches(&p.markers[0], ""));
    }

    #[test]
    fn a_note_survives_saving_and_reading() {
        let mut p = Project::new("t");
        let m = p.add_marker(Time::seconds(1.0), "a", MarkerColor::Red);
        assert_eq!(note_of(&p.markers[0]), "");
        p.update_marker(m.id, |x| { x.extra.insert("note".into(), "fix the cut".into()); });
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(note_of(&back.markers[0]), "fix the cut");
    }
}
