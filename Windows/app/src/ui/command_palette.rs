//! Find a command (Ctrl+Shift+P or Ctrl+Space): type part of a command's name or its menu, pick it with the arrows and Enter (or a
//! click), and it is carried out as if chosen from the menus. Commands that can't be used now are greyed out with the reason. With nothing typed, the ones used lately come first.

use super::shortcuts::{self, Action};
use super::theme;
use egui::RichText;
use std::sync::Mutex;

/// How many recent commands are kept.
const RECENT: usize = 8;

/// The titles of the commands run from the palette, newest first (kept in `recent-commands.json` next to the
/// preferences, so they come back next time).
static RECENT_TITLES: Mutex<Option<Vec<String>>> = Mutex::new(None);

fn recent_file() -> Option<std::path::PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("recent-commands.json")) }

fn with_recent<T>(f: impl FnOnce(&mut Vec<String>) -> T) -> T {
    let mut g = RECENT_TITLES.lock().unwrap_or_else(|e| e.into_inner());
    let list = g.get_or_insert_with(|| {
        if cfg!(test) { return vec![]; }
        recent_file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str::<Vec<String>>(&t).ok()).unwrap_or_default()
    });
    f(list)
}

/// The commands used lately, newest first (only ones that still exist).
pub fn recent() -> Vec<Action> {
    with_recent(|l| l.iter().filter_map(|t| Action::ALL.iter().copied().find(|a| a.title() == t)).collect())
}

/// Remembers that a command was chosen from the palette.
pub fn remember(a: Action) {
    with_recent(|l| {
        l.retain(|t| t != a.title());
        l.insert(0, a.title().to_string());
        l.truncate(RECENT);
        if !cfg!(test) {
            if let (Some(file), Ok(text)) = (recent_file(), serde_json::to_string(&*l)) {
                if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
                let _ = std::fs::write(file, text);
            }
        }
    });
}

/// Why a command can't be used right now, in a few plain words (the palette shows it beside the greyed command).
pub fn why_not(a: Action) -> &'static str {
    use Action::*;
    match a {
        Undo => "Nothing to undo", Redo => "Nothing to redo", Paste => "Nothing copied yet",
        PasteAttributes => "Copy a clip, then select another",
        Delete | RippleDelete | Duplicate | Speed | Cut | NudgeClipBack | NudgeClipForward | NudgeClipBackFive | NudgeClipForwardFive
            | RemoveAttributes | ReplaceClip => "Select a clip on an unlocked track",
        Copy | Deselect | RevealInBin | MarkClip => "Select a clip first",
        SelectAll | Split | SplitAll | Export | ExportFrame | ExportGif | ExportForEditors | NextEdit | PreviousEdit | MatchFrame | CloseGaps
            | PlayPause | ShuttleForward | PlayAround => "The timeline is empty",
        OpenArchive => "Open it from the start page",
        RippleTrimPrevious | RippleTrimNext => "Select a clip with a cut next to it",
        DetachAudio => "Select a video clip that has its own sound",
        Unlink => "Select a linked clip",
        AddTransition | AddAudioTransition => "Put the playhead at a cut between two clips",
        NextMarker | PreviousMarker => "There are no markers",
        GoToIn | ClearIn => "There is no In mark", GoToOut | ClearOut => "There is no Out mark", ClearInOut => "There are no In or Out marks",
        RemoveMarker => "No marker at the playhead", SelectClipAtPlayhead => "No clip at the playhead",
        InsertSource | OverwriteSource => "Open a file in the Source monitor and mark a part",
        Lift | Extract => "Mark In and Out first",
        Group => "Select two or more clips", Ungroup => "Select a grouped clip",
        CloseCompound => "No compound clip is open",
        NudgeBackFive | NudgeForwardFive => "Pick an edit in trim mode first",
        ClearBeats => "The selected clip has no beats marked",
        AutoDuck => "Needs two sound tracks with clips",
        PipLayout => "Select a video clip",
        _ => "Not available right now",
    }
}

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
    let mut out: Vec<Action> = found.into_iter().map(|(_, _, a)| a).collect();
    // With nothing typed, the commands used lately lead, newest first.
    if q.is_empty() {
        let recent = recent();
        out.retain(|a| !recent.contains(a));
        out.splice(0..0, recent.into_iter().filter(|a| *a != Action::CommandPalette));
    }
    out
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
    /// `unavailable` gives why a command can't be used now (None: it can).
    pub fn ui(&mut self, ctx: &egui::Context, unavailable: impl Fn(Action) -> Option<&'static str>) -> Option<Action> {
        if !self.open { return None; }
        let found = matches(&self.query);
        let recent_count = if self.query.trim().is_empty() { recent().len() } else { 0 };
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
                    let why = unavailable(*a);
                    let usable = why.is_none();
                    let recent_row = self.query.trim().is_empty() && row < recent_count;
                    let text = format!("{}{}  ·  {}", if recent_row { "↺ " } else { "" }, a.title(), a.group());
                    let right = match why { Some(w) => w.to_string(), None => shortcuts::text(*a) };
                    let r = ui.add_enabled(usable, egui::Button::selectable(row == self.selected, text)
                        .shortcut_text(RichText::new(right).color(theme::TEXT_DIM)).min_size(egui::vec2(ui.available_width(), theme::ROW)));
                    let r = if let Some(w) = why { r.on_disabled_hover_text(w) } else { r };
                    if row == self.selected { r.scroll_to_me(None); }
                    if r.clicked() { chosen = Some(*a); }
                }
            });
            ui.label(RichText::new("Up and Down to choose, Enter to do it, Esc to close").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        });
        if enter {
            if let Some(a) = found.get(self.selected).copied().filter(|a| unavailable(*a).is_none()) { chosen = Some(a); }
        }
        if let Some(a) = chosen { remember(a); }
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

    #[test]
    fn recent_commands_lead_when_nothing_is_typed() {
        remember(Action::Split);
        remember(Action::Undo);
        let all = matches("");
        assert_eq!(&all[..2], &[Action::Undo, Action::Split]);
        assert_eq!(all.iter().filter(|a| **a == Action::Split).count(), 1);
        // Typing ranks by words again, whatever was used.
        assert_eq!(matches("undo").first(), Some(&Action::Undo));
        // Remembering again moves it to the front, and the list is bounded.
        remember(Action::Split);
        assert_eq!(recent().first(), Some(&Action::Split));
        for a in Action::ALL.iter().take(20) { remember(*a); }
        assert!(recent().len() <= RECENT);
    }

    #[test]
    fn every_unavailable_reason_is_words() {
        for a in Action::ALL { assert!(!why_not(a).is_empty()); }
        assert_eq!(why_not(Action::Undo), "Nothing to undo");
    }
}
