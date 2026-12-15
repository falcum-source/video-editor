//! Paste Attributes (Ctrl+Alt+V) and Remove Attributes, as Premiere's: choose which settings of the copied clip
//! (motion, opacity, effects, colour, masks, speed, volume, audio effects, title style, fades) go onto the selected
//! clips, or which of theirs go back to their defaults. Each is one undo step (editor_core::attributes).

use super::clipboard::Clipboard;
use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::{ClipAttributes, Id};
use egui::RichText;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode { Paste, Remove }

#[derive(Default)]
pub struct AttributesDialog {
    mode: Option<Mode>,
    chosen: ClipAttributes,
}

impl AttributesDialog {
    /// Opens the window with everything the copied clip has (or, for Remove, everything the clips have) ticked.
    pub fn open(&mut self, mode: Mode, editor: &Editor, board: &Clipboard) {
        let offered = offered(mode, editor, board);
        self.mode = Some(mode);
        self.chosen = offered;
    }

    pub fn is_open(&self) -> bool { self.mode.is_some() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor, board: &Clipboard) {
        let Some(mode) = self.mode else { return };
        let offered = offered(mode, editor, board);
        let applicable = applicable(editor);
        let (mut go, mut close) = (false, false);
        let title = if mode == Mode::Paste { "Paste attributes" } else { "Remove attributes" };
        egui::Window::new(title).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(280.0);
            let words = if mode == Mode::Paste { "Choose what the selected clips take from the copied clip." }
                else { "Choose what goes back to its default on the selected clips." };
            ui.label(RichText::new(words).color(theme::TEXT_DIM));
            ui.add_space(4.0);
            for (attr, name) in ClipAttributes::NAMED {
                let usable = offered.contains(attr) && applicable.intersection(attr) == attr;
                let mut on = self.chosen.contains(attr) && usable;
                let tip = if !offered.contains(attr) { "Nothing to take: it's at its default" } else { "None of the selected clips can take this" };
                let r = ui.add_enabled(usable, egui::Checkbox::new(&mut on, name));
                if !usable { r.on_disabled_hover_text(tip); }
                if usable { self.chosen = if on { self.chosen.union(attr) } else { self.chosen.subtracting(attr) }; }
            }
            ui.add_space(6.0);
            let any = !self.chosen.intersection(offered).intersection(applicable).is_empty();
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, if mode == Mode::Paste { "Paste" } else { "Remove" }, title, any).clicked() { go = true; }
                if widgets::plain_button(ui, "Cancel", "Close", true).clicked() { close = true; }
            });
        });
        if go {
            let wanted = self.chosen.intersection(offered).intersection(applicable);
            let ids = editor.selected_ids();
            match mode {
                Mode::Paste => {
                    if let Some(b) = board.board() {
                        editor.edit("Paste attributes", |p| p.paste_attributes(wanted, b, &ids));
                    }
                }
                Mode::Remove => { editor.edit("Remove attributes", |p| p.remove_attributes(wanted, &ids)); }
            }
            close = true;
        }
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { self.mode = None; }
    }
}

/// What can be offered: the copied clip's settings that aren't defaults (Paste), or those any selected clip has (Remove).
fn offered(mode: Mode, editor: &Editor, board: &Clipboard) -> ClipAttributes {
    match mode {
        Mode::Paste => board.board().map_or(ClipAttributes(0), |b| b.attributes_set()),
        Mode::Remove => editor.selected_ids().iter().fold(ClipAttributes(0), |a, id| a.union(editor.project().attributes_set(*id))),
    }
}

/// What at least one selected clip can take.
fn applicable(editor: &Editor) -> ClipAttributes {
    let ids: Vec<Id> = editor.selected_ids();
    ids.iter().fold(ClipAttributes(0), |a, id| a.union(editor.project().attributes_applicable(*id)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pasted_attributes_go_on_the_other_clips_and_removing_puts_them_back_in_one_step() {
        let folder = std::env::temp_dir().join(format!("destinova-attributes-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let videos: Vec<Id> = e.project().tracks.iter().filter(|t| t.kind == editor_core::TrackKind::Video).flat_map(|t| t.clips.iter())
            .filter(|c| c.title.is_none()).map(|c| c.id).collect();
        let (from, to) = (videos[0], *videos.last().unwrap());
        assert_ne!(from, to);
        e.edit("set", |p| p.adjust(from, |c| { c.opacity = 0.5; c.fade_in = editor_core::Time::seconds(0.5); }));
        let board = Clipboard::of(e.project(), from);
        let set = board.board().unwrap().attributes_set();
        assert!(set.contains(ClipAttributes::OPACITY) && set.contains(ClipAttributes::FADES) && !set.contains(ClipAttributes::MASKS));
        e.set_selection(Some(to), vec![]);
        let wanted = ClipAttributes::OPACITY;
        assert!(e.edit("Paste attributes", |p| p.paste_attributes(wanted, board.board().unwrap(), &[to])));
        assert_eq!(e.project().clip(to).unwrap().opacity, 0.5);
        assert_eq!(e.project().clip(to).unwrap().fade_in, editor_core::Time::ZERO, "only what was ticked");
        assert!(e.edit("Remove attributes", |p| p.remove_attributes(wanted, &[to])));
        assert_eq!(e.project().clip(to).unwrap().opacity, 1.0);
        e.undo();
        assert_eq!(e.project().clip(to).unwrap().opacity, 0.5);
        assert!(e.project().problems().is_empty());
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
