//! Help → Keyboard Shortcuts: every command with its keys, which can be changed. Click a key to give that command
//! another one (the next key pressed), "+" to add one, "×" to take one away. A key another command has asks first.
//! A key set puts Premiere Pro's (or Final Cut Pro's) keys back for every command; Export and Import write and read a
//! key map file to take to another PC. Changes are used at once and saved.

use super::shortcuts::{self, Action, Binding, Keys, Mods};
use super::{theme, widgets};
use egui::{Event, RichText};

#[derive(Default)]
pub struct KeysWindow {
    pub open: bool,
    /// Waiting for the next key for this action (in place of `replacing`, or added when None).
    listening: Option<(Action, Option<Keys>)>,
    /// A key that another action has, waiting for "Use it here" or Cancel.
    clash: Option<Clash>,
    filter: String,
    /// Saving failed.
    error: Option<String>,
    /// A key map file being chosen in Windows' Open or Save window (on a thread of its own).
    picking: Option<(crossbeam_channel::Receiver<Option<std::path::PathBuf>>, bool)>,
}

#[derive(Clone, Copy)]
struct Clash { action: Action, keys: Keys, replacing: Option<Keys>, owner: Action }

impl KeysWindow {
    pub fn show(&mut self) { self.open = true; }

    /// While it is open, keys are for it (and its search field), not the editor.
    pub fn is_open(&self) -> bool { self.open }

    pub fn ui(&mut self, ctx: &egui::Context) {
        if !self.open { self.listening = None; self.clash = None; return; }
        self.listen(ctx);
        let mut open = self.open;
        egui::Window::new("Keyboard shortcuts").open(&mut open).collapsible(false).resizable(true)
            .default_size([600.0, 620.0]).show(ctx, |ui| self.contents(ui));
        self.open = open;
    }

    /// The next key pressed while listening becomes the command's; Esc gives up.
    fn listen(&mut self, ctx: &egui::Context) {
        let Some((action, replacing)) = self.listening else { return };
        let pressed = ctx.input(|i| i.events.iter().find_map(|e| match e {
            // Shift+1 is "Shift+1", whatever sign the key types.
            Event::Key { key, physical_key, pressed: true, modifiers, .. } => Some(Keys { mods: Mods::of(modifiers), key: shortcuts::digit_key(*key, *physical_key) }),
            _ => None,
        }));
        let Some(keys) = pressed else { return };
        // The press is the window's: it neither closes it (Esc) nor reaches a button.
        ctx.input_mut(|i| i.events.retain(|e| !matches!(e, Event::Key { .. } | Event::Text(_))));
        self.listening = None;
        if keys.key == egui::Key::Escape && keys.mods == Mods::default() { return; }
        if !shortcuts::assignable(keys) {
            self.error = Some(format!("{} can't be given a command: it moves between buttons and closes windows.", keys.text()));
            return;
        }
        let map = shortcuts::current();
        match shortcuts::action_of(&map, keys) {
            Some(owner) if owner != action => self.clash = Some(Clash { action, keys, replacing, owner }),
            _ => self.change(|m| shortcuts::assign(m, action, keys, replacing)),
        }
    }

    fn change(&mut self, edit: impl FnOnce(&mut Vec<Binding>)) {
        let mut map = shortcuts::current();
        edit(&mut map);
        shortcuts::install(map);
        self.error = shortcuts::save().err();
    }

    fn contents(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text("Search commands or keys").desired_width(220.0));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.filter.clone(), "", "Search shortcuts"));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let free = self.picking.is_none();
                if widgets::plain_button(ui, "Import…", "Use the keys of a key map file (exported here, on this PC or another)", free).clicked() {
                    self.picking = Some((pick_file(ui.ctx(), false), false));
                }
                if widgets::plain_button(ui, "Export…", "Save these keys as a key map file, to use on another PC", free).clicked() {
                    self.picking = Some((pick_file(ui.ctx(), true), true));
                }
                ui.menu_button("Key set", |ui| {
                    for (name, set) in shortcuts::key_sets() {
                        let tip = format!("Put back {name}'s keys for every command (your changes are replaced)");
                        if ui.button(name).on_hover_text(tip).clicked() {
                            self.listening = None;
                            self.clash = None;
                            self.change(|m| *m = set);
                            ui.close();
                        }
                    }
                }).response.on_hover_text("Premiere Pro's or Final Cut Pro's keys for every command");
            });
        });
        self.picked();
        if let Some(c) = self.clash {
            ui.add_space(4.0);
            widgets::card().show(ui, |ui| {
                ui.label(RichText::new(format!("{} is already used by “{}”.", c.keys.text(), c.owner.title())).color(theme::AMBER));
                ui.horizontal(|ui| {
                    if widgets::accent_button(ui, &format!("Use it for “{}”", c.action.title()), "Take the key from the other command", true).clicked() {
                        self.clash = None;
                        self.change(|m| shortcuts::assign(m, c.action, c.keys, c.replacing));
                    }
                    if widgets::plain_button(ui, "Cancel", "Keep the keys as they are", true).clicked() { self.clash = None; }
                });
            });
        }
        if let Some(e) = &self.error { ui.label(RichText::new(e).color(theme::AMBER).size(theme::SMALL_SIZE)); }
        ui.add_space(4.0);
        let map = shortcuts::current();
        let filter = self.filter.trim().to_lowercase();
        egui::ScrollArea::vertical().auto_shrink([false, false]).max_height(ui.available_height() - 40.0).show(ui, |ui| {
            let mut group = "";
            egui::Grid::new("shortcuts-grid").num_columns(2).striped(true).spacing([20.0, 2.0]).min_col_width(220.0).show(ui, |ui| {
                for a in Action::ALL {
                    let keys: Vec<Keys> = map.iter().filter(|b| b.action == a).map(|b| b.keys).collect();
                    let words = keys.iter().map(|k| k.text().to_lowercase()).collect::<Vec<_>>().join(" ");
                    if !filter.is_empty() && !a.title().to_lowercase().contains(&filter) && !words.contains(&filter) { continue; }
                    if a.group() != group {
                        group = a.group();
                        ui.label(RichText::new(group).strong().color(theme::ACCENT));
                        ui.end_row();
                    }
                    ui.label(a.title());
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 2.0;
                        for k in &keys { self.chip(ui, a, Some(*k)); }
                        self.chip(ui, a, None);
                    });
                    ui.end_row();
                }
                if filter.is_empty() {
                    ui.label(RichText::new("Mouse").strong().color(theme::ACCENT));
                    ui.end_row();
                    for (what, does) in shortcuts::MOUSE {
                        ui.label(*does);
                        ui.label(RichText::new(*what).monospace().color(theme::TEXT_DIM));
                        ui.end_row();
                    }
                }
            });
        });
        ui.label(RichText::new("Click a key to change it, + to add one. J and L shuttle (press again to go faster), K stops; \
            hold K with J or L to step a frame. Shortcuts don't act while you type in a text field.")
            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
    }

    /// A key map file chosen to import or export.
    fn picked(&mut self) {
        let Some((rx, saving)) = &self.picking else { return };
        let Ok(answer) = rx.try_recv() else { return };
        let saving = *saving;
        self.picking = None;
        let Some(path) = answer else { return };
        if saving {
            self.error = std::fs::write(&path, shortcuts::to_json(&shortcuts::current())).err().map(|e| format!("Couldn't save the key map: {e}"));
        } else {
            match std::fs::read_to_string(&path).ok().and_then(|t| shortcuts::from_json(&t)) {
                Some(map) => self.change(|m| *m = map),
                None => self.error = Some("That file isn't a key map from Destinova Studio.".into()),
            }
        }
    }

    /// A key of a command (click: change it; ×: remove it), or with `keys` None the "+" that adds one.
    fn chip(&mut self, ui: &mut egui::Ui, action: Action, keys: Option<Keys>) {
        let waiting = self.listening == Some((action, keys));
        let text = match (waiting, keys) {
            (true, _) => RichText::new("Press a key…").color(theme::ACCENT),
            (false, Some(k)) => RichText::new(k.text()).monospace().color(theme::TEXT),
            (false, None) => RichText::new("+").color(theme::TEXT_DIM),
        };
        let hint = match keys {
            Some(k) => format!("Change {} for “{}”: click, then press the new key", k.text(), action.title()),
            None => format!("Add a key for “{}”", action.title()),
        };
        let r = ui.add(egui::Button::new(text).selected(waiting).min_size(egui::vec2(theme::CONTROL, theme::CONTROL - 4.0)))
            .on_hover_text(hint);
        if r.clicked() {
            self.clash = None;
            self.listening = if waiting { None } else { Some((action, keys)) };
        }
        if let Some(k) = keys {
            let x = ui.add(egui::Button::new(RichText::new("×").color(theme::TEXT_DIM)).frame_when_inactive(false)
                .min_size(egui::vec2(14.0, theme::CONTROL - 4.0)))
                .on_hover_text(format!("Remove {} from “{}”", k.text(), action.title()));
            if x.clicked() {
                self.listening = None;
                self.change(|m| m.retain(|b| !(b.action == action && b.keys == k)));
            }
            ui.add_space(4.0);
        }
    }
}

/// Windows' Open (or Save) window for a key map file, on a thread of its own so the app keeps drawing.
fn pick_file(ctx: &egui::Context, saving: bool) -> crossbeam_channel::Receiver<Option<std::path::PathBuf>> {
    let (tx, rx) = crossbeam_channel::bounded(1);
    let ctx = ctx.clone();
    std::thread::spawn(move || {
        let dialog = rfd::FileDialog::new().add_filter("Destinova Studio key map", &["json"]);
        let file = if saving { dialog.set_title("Export keys").set_file_name("Destinova Studio keys.json").save_file() }
            else { dialog.set_title("Import keys").pick_file() };
        let _ = tx.send(file);
        ctx.request_repaint();
    });
    rx
}
