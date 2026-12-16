//! The History panel, as Premiere's: every change made since the project was opened, oldest first, the current one
//! lit and those undone greyed below it. Click a step to go back (or forward) to just after it; click "Opened" to go
//! back to the project as it was opened. It is the same undo and redo as Ctrl+Z and Ctrl+Shift+Z, many at once.

use super::theme;
use crate::editor::Editor;
use egui::{RichText, Sense};

/// How many undo steps to take (negative: redo steps) to stand just after the step at `target` in the list
/// (0: "Opened", before every step), when `done` steps are done now.
pub fn steps_to(target: usize, done: usize) -> isize { done as isize - target as isize }

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor) {
    let done: Vec<String> = editor.undo_names().into_iter().map(String::from).collect();
    let undone: Vec<String> = editor.redo_names().into_iter().map(String::from).collect();
    let mut go_to = None;
    egui::ScrollArea::vertical().auto_shrink([false, false]).stick_to_bottom(true).show(ui, |ui| {
        ui.spacing_mut().item_spacing.y = 0.0;
        let rows = std::iter::once(("Opened".to_string(), true)).chain(done.iter().map(|n| (n.clone(), true))).chain(undone.iter().map(|n| (n.clone(), false)));
        for (i, (name, is_done)) in rows.enumerate() {
            let current = i == done.len();
            let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::click());
            let p = ui.painter();
            if current { p.rect_filled(rect, 0, theme::ACCENT_DIM); } else if r.hovered() { p.rect_filled(rect, 0, theme::HOVER); }
            let colour = if current { egui::Color32::WHITE } else if is_done { *theme::TEXT } else { *theme::TEXT_DIM };
            let text = if name.is_empty() { "Change".to_string() } else { name };
            p.text(egui::pos2(rect.min.x + 8.0, rect.center().y), egui::Align2::LEFT_CENTER, &text, egui::FontId::proportional(theme::TEXT_SIZE), colour);
            let what = if current { format!("{text}: the project as it is now") } else if is_done { format!("{text}: go back to just after it") } else { format!("{text}: undone; click to redo up to it") };
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, current, &what));
            if r.on_hover_text(what).clicked() && !current { go_to = Some(i); }
        }
        if done.is_empty() && undone.is_empty() {
            ui.add_space(8.0);
            ui.label(RichText::new("Changes you make show here; click one to go back to it.").color(theme::TEXT_DIM));
        }
    });
    if let Some(target) = go_to {
        let n = steps_to(target, done.len());
        for _ in 0..n.unsigned_abs() { if n > 0 { editor.undo() } else { editor.redo() } }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_click_undoes_or_redoes_up_to_its_step() {
        // Three steps done: clicking "Opened" undoes all three, the first step undoes two, the last does nothing.
        assert_eq!(super::steps_to(0, 3), 3);
        assert_eq!(super::steps_to(1, 3), 2);
        assert_eq!(super::steps_to(3, 3), 0);
        // One done, two undone below it: clicking the last redoes both.
        assert_eq!(super::steps_to(3, 1), -2);
    }
}
