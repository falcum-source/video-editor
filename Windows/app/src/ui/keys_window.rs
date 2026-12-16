//! Help → Keyboard Shortcuts: every command with its keys, which can be changed. Click a key to give that command
//! another one (the next key pressed), "+" to add one, "×" to take one away. A key another command has asks first.
//! A key set puts Premiere Pro's (or Final Cut Pro's) keys back for every command; Export and Import write and read a
//! key map file to take to another PC. Changes are used at once and saved.

use super::keyboard_map as kb;
use super::shortcuts::{self, Action, Binding, Keys, Mods};
use super::{theme, widgets};
use egui::{Color32, Event, RichText};

#[derive(Default)]
pub struct KeysWindow {
    pub open: bool,
    /// Waiting for the next key for this action (in place of `replacing`, or added when None).
    listening: Option<(Action, Option<Keys>)>,
    /// A key that another action has, waiting for "Use it here" or Cancel.
    clash: Option<Clash>,
    filter: String,
    tab: Tab,
    /// The modifier keys the drawn keyboard shows the commands of.
    layer: Mods,
    /// The key clicked on the drawn keyboard.
    selected: Option<egui::Key>,
    /// Choosing a command for a key: the key, and the words typed to find it.
    assigning: Option<(Keys, String)>,
    /// Saving failed.
    error: Option<String>,
    /// A key map file being chosen in Windows' Open or Save window (on a thread of its own).
    picking: Option<(crossbeam_channel::Receiver<Option<std::path::PathBuf>>, bool)>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Tab { #[default] Keyboard, List }

#[derive(Clone, Copy)]
struct Clash { action: Action, keys: Keys, replacing: Option<Keys>, owner: Action }

impl KeysWindow {
    pub fn show(&mut self) { self.open = true; }

    /// For the build's screenshot ("shortcuts-key"): Z with Ctrl held, chosen.
    pub fn set_up_key_demo(&mut self) {
        self.open = true;
        self.layer = Mods { ctrl: true, ..Default::default() };
        self.selected = Some(egui::Key::Z);
    }

    /// While it is open, keys are for it (and its search field), not the editor.
    pub fn is_open(&self) -> bool { self.open }

    pub fn ui(&mut self, ctx: &egui::Context) {
        if !self.open { self.listening = None; self.clash = None; return; }
        self.listen(ctx);
        let (mut open, mut close) = (self.open, false);
        egui::Window::new("Keyboard shortcuts").open(&mut open).collapsible(false).resizable(true)
            .default_size([960.0, 700.0]).show(ctx, |ui| { if self.contents(ui) { close = true; } });
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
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

    /// Gives true when Close was pressed.
    fn contents(&mut self, ui: &mut egui::Ui) -> bool {
        ui.horizontal(|ui| {
            let search = ui.add(egui::TextEdit::singleline(&mut self.filter).hint_text("Search commands or keys").desired_width(240.0));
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
                }).response.on_hover_text("Destinova's own keys, or Premiere Pro's, Final Cut Pro's or DaVinci Resolve's, for every command");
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
        ui.horizontal(|ui| {
            for (tab, name) in [(Tab::Keyboard, "Keyboard"), (Tab::List, "List")] {
                let r = ui.add(egui::Button::new(name).selected(self.tab == tab).min_size(egui::vec2(100.0, theme::CONTROL)));
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, self.tab == tab, name));
                if r.clicked() { self.tab = tab; }
            }
        });
        ui.add_space(4.0);
        match self.tab {
            Tab::Keyboard => self.keyboard(ui),
            Tab::List => self.list(ui),
        }
        widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel
    }

    /// Every command with its keys, as a list.
    fn list(&mut self, ui: &mut egui::Ui) {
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
                        ui.label(widgets::spaced(&group.to_uppercase(), theme::bold(10.5), *theme::TEXT_DIM, 1.0));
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
                    ui.label(widgets::spaced("MOUSE", theme::bold(10.5), *theme::TEXT_DIM, 1.0));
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

// MARK: The drawn keyboard

impl KeysWindow {
    fn keyboard(&mut self, ui: &mut egui::Ui) {
        let map = shortcuts::current();
        let filter = self.filter.trim().to_lowercase();
        // The commands the search finds, and the keys they are on (whatever is held with them).
        let found: Vec<Binding> = if filter.is_empty() { vec![] } else {
            map.iter().filter(|b| b.action.title().to_lowercase().contains(&filter) || b.keys.text().to_lowercase().contains(&filter)).copied().collect()
        };
        let shared = kb::conflicts(&map);
        // The modifier keys: which layer of commands is drawn.
        ui.horizontal(|ui| {
            ui.label(RichText::new("Show the keys with").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            for (name, which) in [("Ctrl", 0), ("Shift", 1), ("Alt", 2)] {
                let on = match which { 0 => self.layer.ctrl, 1 => self.layer.shift, _ => self.layer.alt };
                let r = ui.add(egui::Button::new(name).selected(on).min_size(egui::vec2(56.0, theme::CONTROL - 4.0)));
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, format!("Show the keys used with {name}")));
                if r.on_hover_text("Show what the keys do with this held down").clicked() {
                    match which { 0 => self.layer.ctrl = !on, 1 => self.layer.shift = !on, _ => self.layer.alt = !on }
                }
            }
            if !shared.is_empty() {
                ui.label(RichText::new(format!("{} key{} with two commands (red)", shared.len(), if shared.len() == 1 { "" } else { "s" })).color(theme::DANGER).size(theme::SMALL_SIZE));
            }
        });
        let width = ui.available_width().min(940.0);
        let unit = (width / kb::WIDTH_UNITS).floor().max(24.0);
        let (area, _) = ui.allocate_exact_size(egui::vec2(unit * kb::WIDTH_UNITS, unit * kb::HEIGHT_UNITS), egui::Sense::hover());
        let mut clicked: Option<egui::Key> = None;
        for cap in kb::layout() {
            let rect = kb::cap_rect(area, &cap);
            let Some(key) = cap.key else {
                // A key that can't have a command, or a modifier: drawn dim.
                let held = matches!(cap.label, "Ctrl") && self.layer.ctrl || matches!(cap.label, "Shift") && self.layer.shift || matches!(cap.label, "Alt") && self.layer.alt;
                ui.painter().rect_filled(rect, crate::ui::theme::corner(4), if held { *theme::ACCENT_DIM } else { Color32Ext::dim() });
                ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, cap.label, egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_FAINT);
                continue;
            };
            let id = ui.id().with(("keycap", cap.label, cap.x as i32, cap.y as i32));
            let r = ui.interact(rect, id, egui::Sense::click());
            let here = kb::action_on(&map, self.layer, key);
            let sharing = shared.iter().any(|(k, _)| k.key == key && k.mods == self.layer);
            let lit = found.iter().any(|b| b.keys.key == key);
            let selected = self.selected == Some(key);
            let fill = match here { Some(a) => kb::group_colour(a.group()).gamma_multiply(if r.hovered() { 0.75 } else { 0.55 }), None => if r.hovered() { *theme::HOVER } else { Color32Ext::free() } };
            let p = ui.painter();
            p.rect_filled(rect, crate::ui::theme::corner(4), fill);
            if sharing { p.rect_stroke(rect, crate::ui::theme::corner(4), egui::Stroke::new(2.0_f32, theme::DANGER), egui::StrokeKind::Inside); }
            else if selected { p.rect_stroke(rect, crate::ui::theme::corner(4), egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Inside); }
            else if lit { p.rect_stroke(rect, crate::ui::theme::corner(4), egui::Stroke::new(2.0_f32, theme::AMBER), egui::StrokeKind::Inside); }
            p.text(rect.left_top() + egui::vec2(4.0, 2.0), egui::Align2::LEFT_TOP, cap.label, egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT);
            if let Some(a) = here {
                // Room for about one letter per 6 points on two lines.
                let letters = ((rect.width() - 6.0) / 5.5).floor().max(4.0) as usize;
                let title = kb::short_title(a, letters * 2);
                let mut job = egui::text::LayoutJob::simple(title, egui::FontId::proportional(9.0), Color32Ext::cap_text(), rect.width() - 6.0);
                job.wrap.max_rows = 2;
                let g = p.layout_job(job);
                p.galley(egui::pos2(rect.min.x + 3.0, rect.max.y - g.size().y - 2.0), g, Color32Ext::cap_text());
            }
            let layers: Vec<String> = kb::on_key(&map, key).iter().map(|b| format!("{}  {}", b.keys.text(), b.action.title())).collect();
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Key {}: {}", cap.label,
                if layers.is_empty() { "no commands".to_string() } else { layers.join(", ") })));
            let tip = if layers.is_empty() { format!("{}: no command. Click to give it one.", cap.label) } else { format!("{}\nClick to change them.", layers.join("\n")) };
            let r = r.on_hover_text(tip);
            widgets::focus_ring(ui, &r, rect);
            if r.clicked() { clicked = Some(key); }
        }
        if let Some(key) = clicked {
            self.selected = Some(key);
            self.assigning = None;
        }
        // The legend.
        ui.horizontal_wrapped(|ui| {
            for g in kb::GROUPS {
                let (rect, _) = ui.allocate_exact_size(egui::vec2(12.0, 12.0), egui::Sense::hover());
                ui.painter().rect_filled(rect, crate::ui::theme::corner(3), kb::group_colour(g).gamma_multiply(0.7));
                ui.label(RichText::new(g).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(6.0);
            }
        });
        ui.add_space(4.0);
        if !filter.is_empty() && self.selected.is_none() {
            ui.label(RichText::new(format!("{} found: lit in amber on the keyboard. Click a key to see them.", found.len())).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        }
        if let Some(key) = self.selected { self.key_detail(ui, key, &map); }
        else { ui.label(RichText::new("Click a key to see what it does with Ctrl, Shift and Alt, and to change it.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM)); }
    }

    /// What one key does in every combination, each to change or free.
    fn key_detail(&mut self, ui: &mut egui::Ui, key: egui::Key, map: &[Binding]) {
        widgets::card().show(ui, |ui| {
            ui.horizontal(|ui| {
                ui.label(RichText::new(format!("Key {}", shortcuts::key_label(key))).strong().color(theme::ACCENT));
                if widgets::plain_button(ui, "Close", "Stop showing this key", true).clicked() { self.selected = None; self.assigning = None; }
            });
            for mods in all_mods() {
                let keys = Keys { mods, key };
                if !shortcuts::assignable(keys) { continue; }
                let owner = shortcuts::action_of(map, keys);
                ui.horizontal(|ui| {
                    ui.add_sized([150.0, 18.0], egui::Label::new(RichText::new(keys.text()).monospace().color(if mods == self.layer { theme::TEXT } else { theme::TEXT_DIM })));
                    match owner {
                        Some(a) => {
                            ui.label(RichText::new(a.title()).color(kb::group_colour(a.group())));
                            ui.label(RichText::new(a.group()).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        }
                        None => { ui.label(RichText::new("free").color(theme::TEXT_FAINT)); }
                    }
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if owner.is_some() && ui.small_button("×").on_hover_text("Take this key off its command").clicked() {
                            self.change(|m| m.retain(|b| b.keys != keys));
                        }
                        let choosing = self.assigning.as_ref().is_some_and(|(k, _)| *k == keys);
                        if ui.small_button(if owner.is_some() { "Change…" } else { "Assign…" }).on_hover_text("Choose the command for this key").clicked() {
                            self.assigning = if choosing { None } else { Some((keys, String::new())) };
                        }
                    });
                });
                if self.assigning.as_ref().is_some_and(|(k, _)| *k == keys) { self.choose_command(ui, keys); }
            }
        });
    }

    /// The search field and the matches for the command to give `keys`.
    fn choose_command(&mut self, ui: &mut egui::Ui, keys: Keys) {
        let Some((_, words)) = &mut self.assigning else { return };
        let field = ui.add(egui::TextEdit::singleline(words).hint_text("Find the command").desired_width(260.0));
        field.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Find the command for this key"));
        if !field.has_focus() && words.is_empty() { field.request_focus(); }
        let matches: Vec<Action> = super::command_palette::matches(words).into_iter().take(8).collect();
        let mut pick = None;
        ui.horizontal_wrapped(|ui| {
            for a in &matches {
                let r = ui.add(egui::Button::new(RichText::new(a.title()).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, 22.0)));
                if r.on_hover_text(a.group()).clicked() { pick = Some(*a); }
            }
        });
        if let Some(action) = pick {
            self.assigning = None;
            let map = shortcuts::current();
            match shortcuts::action_of(&map, keys) {
                Some(owner) if owner != action => self.clash = Some(Clash { action, keys, replacing: None, owner }),
                _ => self.change(|m| shortcuts::assign(m, action, keys, None)),
            }
        }
    }
}

/// The eight combinations of Ctrl, Shift and Alt, plainest first.
fn all_mods() -> [Mods; 8] {
    let m = |ctrl, shift, alt| Mods { ctrl, shift, alt };
    [m(false, false, false), m(true, false, false), m(false, true, false), m(false, false, true), m(true, true, false), m(true, false, true),
     m(false, true, true), m(true, true, true)]
}

/// The few colours the drawing uses besides the theme's.
struct Color32Ext;
impl Color32Ext {
    fn dim() -> Color32 { *super::theme::SURFACE }
    fn free() -> Color32 { *super::theme::RAISED }
    fn cap_text() -> Color32 { Color32::from_rgb(235, 240, 250) }
}
