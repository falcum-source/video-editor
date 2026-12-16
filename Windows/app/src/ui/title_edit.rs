//! Typing a title's words straight on the Program monitor: with a title clip selected and the playhead on it, click
//! the words (their box is outlined faintly) and type there; Enter makes a new line, Escape or a click elsewhere
//! finishes. All the typing is one undo step ("Edit title"). The monitor draws titles with Windows' own text
//! drawing, so the box is an estimate from the size, the lines and the clip's position and scale.

use super::theme;
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::{Clip, Id};
use egui::{Rect, Sense};
use serde_json::json;

#[derive(Default)]
pub struct TitleMonitorEdit {
    editing: Option<Id>,
    text: String,
    /// The keyboard goes to the box from its first frame on.
    fresh: bool,
}

/// Where the title's words are on the monitor (`frame`: where the project's picture is drawn), estimated.
pub fn text_rect(clip: &Clip, text: &str, frame: Rect) -> Rect {
    let size = clip.title.as_ref().and_then(|t| t.get("size")).and_then(|v| v.as_f64()).unwrap_or(0.08) as f32;
    let letter = (size * frame.height() * clip.transform.scale as f32).max(8.0);
    let lines: Vec<&str> = text.split('\n').collect();
    let longest = lines.iter().map(|l| l.chars().count()).max().unwrap_or(1).max(3) as f32;
    let (w, h) = ((longest * letter * 0.55 + letter).min(frame.width()), (lines.len() as f32 * letter * 1.25 + letter * 0.4).min(frame.height()));
    let centre = frame.center() + egui::vec2(clip.transform.x as f32 * frame.width(), clip.transform.y as f32 * frame.height());
    Rect::from_center_size(centre, egui::vec2(w, h)).intersect(frame)
}

impl TitleMonitorEdit {
    fn finish(&mut self, editor: &mut Editor) {
        if self.editing.take().is_some() && editor.is_dragging() { editor.end_drag("Edit title"); }
    }

    /// Over the monitor's picture: the box of the selected title, and the text box while typing.
    pub fn overlay(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frame: Rect) {
        let clip = editor.selected_clip().cloned()
            .filter(|c| c.title.is_some() && c.range().contains(editor.playhead()) && !editor.is_playing());
        let locked = clip.as_ref().and_then(|c| editor.project().locate(c.id)).is_some_and(|(t, _)| editor.project().tracks[t].locked);
        let Some(clip) = clip.filter(|_| !locked) else { self.finish(editor); return };
        if self.editing.is_some_and(|id| id != clip.id) { self.finish(editor); }
        let words = clip.title.as_ref().and_then(|t| t.get("text")).and_then(|v| v.as_str()).unwrap_or("").to_string();
        let area = text_rect(&clip, if self.editing.is_some() { &self.text } else { &words }, frame);
        let painter = ui.painter_at(frame);
        if self.editing.is_none() {
            // Click the words to type.
            let r = ui.interact(area, ui.id().with(("title-on-monitor", clip.id)), Sense::click());
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Click to type the title's words here"));
            let colour = if r.hovered() { theme::ACCENT } else { theme::ACCENT.gamma_multiply(0.45) };
            painter.rect_stroke(area, 2, egui::Stroke::new(1.0_f32, colour), egui::StrokeKind::Outside);
            if r.hovered() { ui.ctx().set_cursor_icon(egui::CursorIcon::Text); }
            if r.clicked() {
                self.editing = Some(clip.id);
                self.text = words;
                self.fresh = true;
            }
            return;
        }
        // Typing: a box over the words, in letters about the size they are drawn in.
        let letter = (clip.title.as_ref().and_then(|t| t.get("size")).and_then(|v| v.as_f64()).unwrap_or(0.08) as f32 * frame.height() * clip.transform.scale as f32).clamp(10.0, 60.0);
        let area = area.expand2(egui::vec2(8.0, 4.0)).intersect(frame);
        let mut changed = false;
        let mut done = false;
        egui::Area::new(egui::Id::new(("title-typing", clip.id))).order(egui::Order::Foreground).fixed_pos(area.min).show(ui.ctx(), |ui| {
            egui::Frame::new().fill(egui::Color32::from_black_alpha(190)).stroke(egui::Stroke::new(1.5_f32, theme::ACCENT)).corner_radius(crate::ui::theme::corner(3)).show(ui, |ui| {
                let edit = egui::TextEdit::multiline(&mut self.text).font(egui::FontId::proportional(letter)).desired_width(area.width()).desired_rows(1)
                    .horizontal_align(egui::Align::Center).frame(false).text_color(egui::Color32::WHITE);
                let r = ui.add(edit);
                r.widget_info(|| egui::WidgetInfo::text_edit(true, String::new(), "", "Title words on the monitor"));
                if self.fresh { r.request_focus(); self.fresh = false; }
                changed = r.changed();
                if ui.input(|i| i.key_pressed(egui::Key::Escape)) { done = true; }
            });
        });
        if changed {
            if let Some(mut content) = clip.title.clone() {
                content["text"] = json!(self.text);
                editor.begin_drag();
                let id = clip.id;
                let _ = editor.drag_update(|p| looks::set_title(p, id, &content));
            }
        }
        // A click anywhere else on the monitor ends it.
        if ui.input(|i| i.pointer.any_pressed()) && ui.input(|i| i.pointer.interact_pos()).is_some_and(|p| !area.contains(p)) { done = true; }
        if done { self.finish(editor); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Id, Time};

    fn title_clip() -> Clip {
        let mut c = Clip::new(Id::new(), Time::ZERO, Time::seconds(3.0));
        c.title = Some(json!({"text": "Hello", "size": 0.1}));
        c
    }

    #[test]
    fn the_box_follows_the_words_the_size_and_the_position() {
        let frame = Rect::from_min_size(egui::pos2(0.0, 0.0), egui::vec2(1600.0, 900.0));
        let mut c = title_clip();
        let short = text_rect(&c, "Hi there", frame);
        let long = text_rect(&c, "A much longer first line\nand a second", frame);
        assert!(long.width() > short.width() && long.height() > short.height());
        assert!(frame.contains_rect(long));
        assert!((short.center().x - 800.0).abs() < 1.0);
        c.transform.y = 0.3;
        assert!(text_rect(&c, "Hi", frame).center().y > short.center().y + 200.0);
        c.transform.scale = 0.5;
        assert!(text_rect(&c, "Hi there", frame).width() < short.width());
    }

    #[test]
    fn typing_on_the_monitor_is_one_undo_step_and_outline_and_shadow_come_and_go() {
        let folder = std::env::temp_dir().join(format!("destinova-title-edit-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let id = e.project().tracks.iter().flat_map(|t| t.clips.iter()).find(|c| c.title.is_some()).unwrap().id;
        let original = e.project().clip(id).unwrap().title.clone().unwrap();
        // Typing, a letter at a time, as the overlay does.
        for text in ["H", "He", "Hel", "Hello\nworld"] {
            let mut content = e.project().clip(id).unwrap().title.clone().unwrap();
            content["text"] = json!(text);
            e.begin_drag();
            let _ = e.drag_update(|p| looks::set_title(p, id, &content));
        }
        e.end_drag("Edit title");
        assert_eq!(e.project().clip(id).unwrap().title.as_ref().unwrap()["text"], json!("Hello\nworld"));
        assert_eq!(e.undo_name(), Some("Edit title"));
        e.undo();
        assert_eq!(e.project().clip(id).unwrap().title.as_ref().unwrap()["text"], original["text"], "one undo takes back all the typing");
        // Outline and shadow on, then off.
        let mut next = e.project().clip(id).unwrap().title.clone().unwrap();
        next["outline"] = looks::rgba_value([0.0, 0.0, 0.0, 1.0]);
        next["shadow"] = looks::rgba_value([0.0, 0.0, 0.0, 0.6]);
        assert!(e.edit("on", |p| looks::set_title(p, id, &next)));
        let t = e.project().clip(id).unwrap().title.clone().unwrap();
        assert!(t["outline"].is_object() && t["shadow"].is_object());
        let mut off = t.clone();
        off["outline"] = serde_json::Value::Null;
        off["shadow"] = serde_json::Value::Null;
        assert!(e.edit("off", |p| looks::set_title(p, id, &off)));
        let t = e.project().clip(id).unwrap().title.clone().unwrap();
        assert!(t.get("outline").is_none_or(|v| v.is_null()) && t.get("shadow").is_none_or(|v| v.is_null()));
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
