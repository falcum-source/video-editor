//! The first-run welcome (shown once, and again from Help → Getting started): what the panels are, how to bring in
//! media, three tips, and "Open the sample project", which makes a small project with generated pictures and music.

use super::shortcuts::{self, Action};
use super::{theme, widgets};
use egui::RichText;
use std::path::PathBuf;

/// What the window asks for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choice { SampleProject, NewProject }

#[derive(Default)]
pub struct Welcome {
    open: bool,
}

/// Where "already welcomed" is kept: `%APPDATA%\Destinova Studio\welcome.json`.
fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("welcome.json")) }

/// Whether the welcome has never been closed on this PC.
pub fn first_run() -> bool { file().is_some_and(|f| !f.exists()) }

fn mark_seen() {
    let Some(f) = file() else { return };
    if let Some(dir) = f.parent() { let _ = std::fs::create_dir_all(dir); }
    let _ = std::fs::write(f, "{\"welcomed\": true}");
}

impl Welcome {
    pub fn open(&mut self) { self.open = true; }
    pub fn is_open(&self) -> bool { self.open }

    pub fn ui(&mut self, ctx: &egui::Context) -> Option<Choice> {
        if !self.open { return None; }
        let mut choice = None;
        let mut close = false;
        let key = |a: Action| shortcuts::text(a);
        let modal = egui::Modal::new(egui::Id::new("welcome")).show(ctx, |ui| {
            ui.set_width(520.0);
            ui.label(RichText::new("Welcome to Destinova Studio").font(theme::bold(20.0)).color(egui::Color32::WHITE));
            ui.label(RichText::new("A multi-track video editor. Here is the lay of the land.").color(theme::TEXT_DIM));
            ui.add_space(8.0);
            widgets::section(ui, "The panels");
            for (name, what) in [
                ("Project", "your media in bins; double-click a file to open it in the Source monitor"),
                ("Source and Program", "the file you are looking at, and your edit so far"),
                ("Timeline", "the tracks: drag clips to move them, drag their edges to trim"),
                ("Effect Controls", "everything about the selected clip: motion, opacity, effects, colour, sound"),
                ("Effects, Library, Templates", "things to add: effects and transitions, your own music, ready-made graphics"),
            ] {
                ui.horizontal_wrapped(|ui| {
                    ui.label(RichText::new(name).strong());
                    ui.label(RichText::new(format!("— {what}")).color(theme::TEXT_DIM));
                });
            }
            ui.add_space(6.0);
            widgets::section(ui, "Bringing in your media");
            ui.label(format!("File > Import media ({}), or drop files on the window. Imported files are copied into the project. \
                Drag one from the Project panel onto the timeline, or double-click it.", key(Action::Import)));
            ui.add_space(6.0);
            widgets::section(ui, "Three tips");
            ui.label(format!("1.  Hold ? to see the main keys at any time."));
            ui.label(format!("2.  {} finds any command by its name.", key(Action::CommandPalette)));
            ui.label(format!("3.  Right-click almost anything. {} plays, {} cuts the clip under the playhead.", key(Action::PlayPause), key(Action::Split)));
            ui.add_space(10.0);
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Open the sample project", "Make a small sample project to play with", true)
                    .on_hover_text("Three pictures, music and a title, made on the spot").clicked() {
                    choice = Some(Choice::SampleProject);
                    close = true;
                }
                if widgets::plain_button(ui, "Start a new project", "Start with an empty project", true).clicked() {
                    choice = Some(Choice::NewProject);
                    close = true;
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if widgets::plain_button(ui, "Close", "Close this window", true).clicked() { close = true; }
                });
            });
            ui.label(RichText::new("Help > Getting started opens this again.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        });
        if modal.should_close() { close = true; }
        if close { self.open = false; mark_seen(); }
        choice
    }
}
