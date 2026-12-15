//! Find a command (Ctrl+Shift+P): type part of a command's name or its menu, pick it with the arrows and Enter (or a
//! click), and it is carried out as if chosen from the menus. Commands that can't be used now are shown greyed out.

use super::shortcuts::{self, Action};
use super::theme;
use egui::RichText;

#[derive(Default)]
pub struct CommandPalette {
    open: bool,
    query: String,
    /// The highlighted row among the matches.
    selected: usize,
}

/// The commands whose words (or menu) hold every word typed, best first: names that start with what was typed, then
/// names that hold it, then the rest in menu order.
pub fn matches(query: &str) -> Vec<Action> {
    let q = query.trim().to_lowercase();
    let words: Vec<&str> = q.split_whitespace().collect();
    let mut found: Vec<(u8, usize, Action)> = Action::ALL.iter().enumerate()
        .filter(|(_, a)| **a != Action::CommandPalette)
        .filter_map(|(i, a)| {
            let title = a.title().to_lowercase();
            // The Window menu's commands show and hide panels and switch workspaces: those words find them too.
            let extra = if a.group() == "Window" { " panel workspace" } else { "" };
            let hay = format!("{title} {}{extra}", a.group().to_lowercase());
            if !words.iter().all(|w| hay.contains(w)) { return None; }
            let rank = if q.is_empty() || title.starts_with(&q) { 0 } else if title.contains(&q) { 1 } else { 2 };
            Some((rank, i, *a))
        }).collect();
    found.sort_by_key(|(rank, i, _)| (*rank, *i));
    found.into_iter().map(|(_, _, a)| a).collect()
}

impl CommandPalette {
    pub fn open(&mut self) {
        self.open = true;
        self.query.clear();
        self.selected = 0;
    }

    pub fn is_open(&self) -> bool { self.open }

    /// For the build's screenshot ("command-palette"): open, with some words typed.
    pub fn set_up_demo(&mut self, query: &str) {
        self.open();
        self.query = query.to_string();
    }

    /// Draws the palette while it is open; gives the command chosen (`can` says which can be used now).
    pub fn ui(&mut self, ctx: &egui::Context, can: impl Fn(Action) -> bool) -> Option<Action> {
        if !self.open { return None; }
        let found = matches(&self.query);
        let (down, up, enter) = ctx.input_mut(|i| (
            i.consume_key(egui::Modifiers::NONE, egui::Key::ArrowDown),
            i.consume_key(egui::Modifiers::NONE, egui::Key::ArrowUp),
            i.consume_key(egui::Modifiers::NONE, egui::Key::Enter),
        ));
        if down { self.selected = (self.selected + 1).min(found.len().saturating_sub(1)); }
        if up { self.selected = self.selected.saturating_sub(1); }
        self.selected = self.selected.min(found.len().saturating_sub(1));
        let mut chosen = None;
        let modal = egui::Modal::new(egui::Id::new("command-palette")).show(ctx, |ui| {
            ui.set_width(460.0);
            let field = ui.add(egui::TextEdit::singleline(&mut self.query).hint_text("Find a command").desired_width(f32::INFINITY)
                .font(egui::FontId::proportional(theme::HEADING_SIZE)));
            field.widget_info(|| egui::WidgetInfo::text_edit(true, self.query.clone(), "", "Find a command"));
            if !field.has_focus() { field.request_focus(); }
            if field.changed() { self.selected = 0; }
            ui.add_space(4.0);
            egui::ScrollArea::vertical().max_height(360.0).auto_shrink([false, true]).show(ui, |ui| {
                if found.is_empty() { ui.label(RichText::new("No command has those words.").color(theme::TEXT_DIM)); }
                for (row, a) in found.iter().enumerate() {
                    let usable = can(*a);
                    let text = format!("{}  ·  {}", a.title(), a.group());
                    let r = ui.add_enabled(usable, egui::Button::selectable(row == self.selected, text)
                        .shortcut_text(RichText::new(shortcuts::text(*a)).color(theme::TEXT_DIM)).min_size(egui::vec2(ui.available_width(), theme::ROW)));
                    if row == self.selected { r.scroll_to_me(None); }
                    if r.clicked() { chosen = Some(*a); }
                }
            });
            ui.label(RichText::new("Up and Down to choose, Enter to do it, Esc to close").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        });
        if enter {
            if let Some(a) = found.get(self.selected).copied().filter(|a| can(*a)) { chosen = Some(a); }
        }
        if chosen.is_some() || modal.should_close() { self.open = false; }
        chosen
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typing_finds_commands_best_first() {
        assert_eq!(matches("add edit").first(), Some(&Action::Split));
        assert_eq!(matches("undo").first(), Some(&Action::Undo));
        // Words in any order, and the menu counts.
        assert!(matches("mixer audio").contains(&Action::ToggleMixer));
        assert!(matches("window color").contains(&Action::ToggleColorPanel));
        assert!(matches("zzz").is_empty());
        assert!(matches("panel").contains(&Action::ToggleSourcePanel));
        // Everything but the palette itself, with nothing typed.
        assert_eq!(matches("").len(), Action::ALL.len() - 1);
    }
}
