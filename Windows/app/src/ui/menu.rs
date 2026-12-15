//! The menu bar along the top of the window: File, Edit, Clip, Sequence, View and Help. Every item shows its
//! shortcut (from `shortcuts`), is greyed out when it can't be used now, and gives back the same `Action` the
//! buttons, keys and right-click menus use, so each command is carried out in one place.

use super::layout::PreviewQuality;
use super::shortcuts::{self, Action};
use super::{theme, widgets};
use std::collections::HashMap;

/// What the menus need to know this frame: which actions can be used, which are on, and better words for some
/// ("Undo Move").
#[derive(Default)]
pub struct MenuState {
    pub enabled: HashMap<Action, bool>,
    pub checked: HashMap<Action, bool>,
    pub labels: HashMap<Action, String>,
    pub quality: Option<PreviewQuality>,
}

/// What was chosen in the menus.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Chosen {
    Action(Action),
    Quality(PreviewQuality),
}

impl MenuState {
    fn enabled(&self, a: Action) -> bool { self.enabled.get(&a).copied().unwrap_or(false) }
}

/// One item: its words, its keys, on or off.
fn item(ui: &mut egui::Ui, s: &MenuState, a: Action, out: &mut Option<Chosen>) {
    let label = s.labels.get(&a).cloned().unwrap_or_else(|| a.title().to_string());
    let keys = shortcuts::text(a);
    let chosen = match s.checked.get(&a) {
        Some(&on) => widgets::menu_check(ui, &label, &keys, on),
        None => widgets::menu_item(ui, &label, &keys, s.enabled(a)),
    };
    if chosen { *out = Some(Chosen::Action(a)); }
}

fn items(ui: &mut egui::Ui, s: &MenuState, list: &[Option<Action>], out: &mut Option<Chosen>) {
    ui.set_min_width(230.0);
    for a in list {
        match a {
            Some(a) => item(ui, s, *a, out),
            None => { ui.separator(); }
        }
    }
}

/// The editor's menu bar. Gives what was chosen, if anything.
pub fn bar(ui: &mut egui::Ui, s: &MenuState) -> Option<Chosen> {
    use Action::*;
    let mut out = None;
    let o = &mut out;
    egui::MenuBar::new().ui(ui, |ui| {
        ui.menu_button("File", |ui| items(ui, s, &[Some(NewProject), Some(OpenProject), None, Some(Save), None, Some(Import),
            Some(Export), None, Some(CloseProject), None, Some(Exit)], o));
        ui.menu_button("Edit", |ui| items(ui, s, &[Some(Undo), Some(Redo), None, Some(Delete), Some(RippleDelete), None,
            Some(Deselect)], o));
        ui.menu_button("Clip", |ui| items(ui, s, &[Some(Split), Some(Speed), Some(Duplicate), None, Some(DetachAudio),
            Some(Unlink), None, Some(AddTransition), Some(AddTitle)], o));
        ui.menu_button("Sequence", |ui| {
            items(ui, s, &[Some(AddVideoTrack), Some(AddAudioTrack), Some(AddMarker), None, Some(MarkIn), Some(MarkOut),
                Some(ClearInOut), None, Some(NextEdit), Some(PreviousEdit), Some(NextMarker), Some(PreviousMarker), None], o);
            ui.menu_button("Playback", |ui| items(ui, s, &[Some(PlayPause), Some(Stop), Some(ShuttleBack), Some(ShuttleForward),
                None, Some(FrameBack), Some(FrameForward), Some(TenFramesBack), Some(TenFramesForward), None, Some(GoToStart),
                Some(GoToEnd)], o));
            ui.menu_button("Tools", |ui| items(ui, s, &[Some(ToolSelect), Some(ToolRazor), Some(ToolRipple), Some(ToolRoll),
                Some(ToolSlip), Some(ToolSlide)], o));
            ui.separator();
            items(ui, s, &[Some(ZoomIn), Some(ZoomOut), Some(ZoomFit)], o);
        });
        ui.menu_button("View", |ui| {
            items(ui, s, &[Some(ToggleProjectPanel), Some(ToggleControlsPanel), Some(TogglePlaybackStats)], o);
            if let Some(current) = s.quality {
                ui.menu_button("Preview quality", |ui| {
                    ui.set_min_width(140.0);
                    for q in PreviewQuality::ALL {
                        if widgets::menu_check(ui, q.title(), "", q == current) { *o = Some(Chosen::Quality(q)); }
                    }
                });
            }
            items(ui, s, &[None, Some(ResetLayout), Some(FullScreen)], o);
        });
        ui.menu_button("Help", |ui| items(ui, s, &[Some(Shortcuts), None, Some(About)], o));
    });
    out
}

/// The start page's menu bar: only what applies without a project open.
pub fn start_bar(ui: &mut egui::Ui) -> Option<Action> {
    use Action::*;
    let mut s = MenuState::default();
    for a in [NewProject, OpenProject, Exit, FullScreen, Shortcuts, About] { s.enabled.insert(a, true); }
    let mut out = None;
    let o = &mut out;
    egui::MenuBar::new().ui(ui, |ui| {
        ui.menu_button("File", |ui| items(ui, &s, &[Some(NewProject), Some(OpenProject), None, Some(Exit)], o));
        ui.menu_button("View", |ui| items(ui, &s, &[Some(FullScreen)], o));
        ui.menu_button("Help", |ui| items(ui, &s, &[Some(Shortcuts), None, Some(About)], o));
    });
    match out { Some(Chosen::Action(a)) => Some(a), _ => None }
}

/// The frame of the menu bar: the window's darkest colour, a line under it.
pub fn frame() -> egui::Frame {
    egui::Frame::new().fill(theme::BG).inner_margin(egui::Margin { left: 4, right: 8, top: 1, bottom: 1 })
}

/// The Keyboard Shortcuts window: every command with its keys, by group, then the mouse.
pub fn shortcuts_window(ctx: &egui::Context, open: &mut bool) {
    egui::Window::new("Keyboard shortcuts").open(open).collapsible(false).resizable(true).default_size([520.0, 560.0])
        .show(ctx, |ui| {
            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                let mut group = "";
                egui::Grid::new("shortcuts-grid").num_columns(2).striped(true).spacing([24.0, 3.0]).show(ui, |ui| {
                    for a in Action::ALL {
                        let keys = shortcuts::all_text(a);
                        if keys.is_empty() { continue; }
                        if a.group() != group {
                            group = a.group();
                            ui.label(egui::RichText::new(group).strong().color(theme::ACCENT));
                            ui.end_row();
                        }
                        ui.label(a.title());
                        ui.label(egui::RichText::new(keys).monospace().color(theme::TEXT));
                        ui.end_row();
                    }
                    ui.label(egui::RichText::new("Mouse").strong().color(theme::ACCENT));
                    ui.end_row();
                    for (what, does) in shortcuts::MOUSE {
                        ui.label(*does);
                        ui.label(egui::RichText::new(*what).monospace());
                        ui.end_row();
                    }
                });
                ui.add_space(6.0);
                ui.label(egui::RichText::new("J steps back a second and L plays forward at normal speed: the sound player \
                    doesn't play backwards or faster yet. Shortcuts don't act while a text field is being typed in.")
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            });
        });
}

pub fn about_window(ctx: &egui::Context, open: &mut bool) {
    egui::Window::new("About Destinova Studio").open(open).collapsible(false).resizable(false).default_width(340.0)
        .show(ctx, |ui| {
            ui.label(egui::RichText::new("Destinova Studio").font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
            ui.label(egui::RichText::new(format!("Version {} for Windows", env!("CARGO_PKG_VERSION"))).color(theme::TEXT_DIM));
            ui.add_space(6.0);
            ui.label("A multi-track video editor. Projects open on the iPad and iPhone too.");
            ui.label(egui::RichText::new("Icons: Lucide (ISC licence).").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        });
}
