//! Clip → Rename…: a small box to give the selected clip a name of its own (shown on the timeline instead of its
//! media's). Empty text puts the media's name back.

use super::widgets;
use crate::editor::Editor;
use editor_core::Id;

#[derive(Default)]
pub struct RenameClip { open: Option<(Id, String)> }

impl RenameClip {
    pub fn is_open(&self) -> bool { self.open.is_some() }

    /// Starts on the selected clip, with its current name.
    pub fn start(&mut self, editor: &Editor) {
        let Some(id) = editor.selection else { return };
        let Some(clip) = editor.project().clip(id) else { return };
        let current = clip.name.clone().or_else(|| editor.project().media_item(clip.media_id).map(|m| m.name.clone())).unwrap_or_default();
        self.open = Some((id, current));
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some((id, text)) = self.open.as_mut() else { return };
        let id = *id;
        let mut done = None;
        let mut x_open = true;
        egui::Window::new("Rename clip").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO).show(ctx, |ui| {
            ui.set_min_width(440.0);
            widgets::dialog_heading(ui, "Clip");
            let mut field = None;
            widgets::dialog_row(ui, "Name", |ui| {
                let f = ui.add(egui::TextEdit::singleline(text).desired_width(f32::INFINITY));
                f.widget_info(|| egui::WidgetInfo::text_edit(true, text.clone(), "", "Clip name"));
                if !f.has_focus() && ui.memory(|m| m.focused().is_none()) { f.request_focus(); }
                field = Some(f);
            });
            widgets::dialog_hint(ui, "Only this clip is renamed; the file in the project panel keeps its name.");
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Rename", true)));
            let entered = field.is_some_and(|f| f.lost_focus()) && ui.input(|i| i.key_pressed(egui::Key::Enter));
            if buttons.primary || entered { done = Some(true); }
            if buttons.cancel || ui.input(|i| i.key_pressed(egui::Key::Escape)) { done = Some(false); }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { done = Some(false); }
        match done {
            Some(true) => {
                let name = text.clone();
                // The media's own name typed back means no name of its own.
                let own = editor.project().clip(id).and_then(|c| editor.project().media_item(c.media_id)).map(|m| m.name.clone());
                let name = if own.as_deref() == Some(name.trim()) { String::new() } else { name };
                editor.edit("Rename clip", |p| p.rename_clip(id, Some(&name)));
                self.open = None;
            }
            Some(false) => self.open = None,
            None => {}
        }
    }
}
