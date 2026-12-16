//! Hold ? to see the main keys, taken from the key set in use (so changed keys show as changed). It is drawn over
//! everything and goes when the key is let go.

use super::shortcuts::{self, Action};
use super::theme;
use egui::{Align2, Color32, RichText};

/// The groups shown, each with its commands.
pub const GROUPS: [(&str, &[Action]); 4] = [
    ("Playing", &[Action::PlayPause, Action::ShuttleBack, Action::ShuttleForward, Action::Stop, Action::FrameBack, Action::FrameForward,
        Action::GoToStart, Action::GoToEnd]),
    ("Editing", &[Action::Split, Action::Undo, Action::Redo, Action::Cut, Action::Copy, Action::Paste, Action::Delete, Action::RippleDelete,
        Action::Group]),
    ("Tools and marks", &[Action::ToolSelect, Action::ToolRazor, Action::ToolRipple, Action::ToolRoll, Action::ToolSlip, Action::ToolSlide,
        Action::MarkIn, Action::MarkOut, Action::AddMarker]),
    ("Everywhere", &[Action::Import, Action::Save, Action::Export, Action::ZoomIn, Action::ZoomOut, Action::ZoomFit,
        Action::CommandPalette, Action::Shortcuts]),
];

/// The groups with each command's current keys; commands with no key now are left out.
pub fn rows() -> Vec<(&'static str, Vec<(&'static str, String)>)> {
    GROUPS.iter().map(|(name, actions)| {
        let rows = actions.iter().map(|a| (a.title(), shortcuts::text(*a))).filter(|(_, k)| !k.is_empty()).collect();
        (*name, rows)
    }).collect()
}

/// Draws the overlay while ? is held and no text box has the keyboard.
pub fn ui(ctx: &egui::Context) {
    if ctx.wants_keyboard_input() || !ctx.input(|i| i.key_down(egui::Key::Questionmark)) { return; }
    egui::Area::new(egui::Id::new("key-overlay")).order(egui::Order::Tooltip).anchor(Align2::CENTER_CENTER, [0.0, 0.0]).interactable(false).show(ctx, |ui| {
        egui::Frame::popup(ui.style()).fill(Color32::from_rgba_unmultiplied(14, 18, 26, 245)).inner_margin(16).show(ui, |ui| {
            ui.label(RichText::new("Keys").font(theme::bold(16.0)).color(Color32::WHITE));
            ui.label(RichText::new("As set in Help > Keyboard shortcuts. Let go of ? to close.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            ui.add_space(6.0);
            ui.horizontal_top(|ui| {
                for (name, rows) in rows() {
                    ui.vertical(|ui| {
                        ui.set_min_width(190.0);
                        ui.label(RichText::new(name).strong().color(theme::ACCENT));
                        egui::Grid::new(("keys", name)).num_columns(2).spacing([14.0, 3.0]).show(ui, |ui| {
                            for (what, keys) in rows {
                                ui.label(RichText::new(what).color(theme::TEXT));
                                ui.label(RichText::new(keys).monospace().color(Color32::WHITE));
                                ui.end_row();
                            }
                        });
                    });
                }
            });
        });
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_overlay_lists_the_keys_in_use_and_every_action_exists() {
        let rows = rows();
        assert_eq!(rows.len(), GROUPS.len());
        let all: Vec<(&str, String)> = rows.into_iter().flat_map(|(_, r)| r).collect();
        assert!(all.iter().any(|(w, k)| *w == Action::PlayPause.title() && !k.is_empty()));
        assert!(all.len() >= 20, "{}", all.len());
        for (_, actions) in GROUPS { for a in actions { assert!(Action::ALL.contains(a), "{a:?}"); } }
    }
}
