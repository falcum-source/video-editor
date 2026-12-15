//! The Effects tab: the video effects the iPad app has (shown, but not usable here until the Windows renderer
//! draws them) and the transitions, which apply to the cut before the selected clip.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::{Time, Transition, TransitionKind};
use egui::{Align2, Color32, FontId, Rect, Sense};

const BLUE: Color32 = Color32::from_rgb(140, 200, 255);
const PURPLE: Color32 = Color32::from_rgb(190, 150, 255);
const GREEN: Color32 = Color32::from_rgb(120, 220, 170);
const CARD_HEIGHT: f32 = 44.0;
/// The narrowest a card in two columns may be.
const MIN_CARD: f32 = 150.0;

/// The iPad app's effects, by name, with an icon and its colour.
const EFFECTS: [(&str, &str, Color32); 9] = [
    ("Motion blur", icons::WIND, BLUE),
    ("Gaussian blur", icons::DROPLET, PURPLE),
    ("Directional blur", icons::SLASH, GREEN),
    ("Sharpen", icons::TRIANGLE, BLUE),
    ("Vignette", icons::APERTURE, PURPLE),
    ("Glow", icons::SPARKLES, GREEN),
    ("Chroma key", icons::SQUARE_USER, BLUE),
    ("Film grain", icons::DOTS, PURPLE),
    ("Pixelate", icons::GRID, GREEN),
];

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor) {
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        ui.add_space(4.0);
        widgets::section(ui, "Video effects");
        let gap = 6.0;
        let full = ui.available_width();
        // Two cards a row, or one when the panel is too narrow for the names.
        let columns = if full >= 2.0 * MIN_CARD + gap { 2 } else { 1 };
        let card_width = if columns == 2 { ((full - gap) / 2.0).floor() } else { full };
        // Effects are kept in project files from the iPad, but this app can't draw them yet.
        let why = "Coming soon on Windows";
        let (name, icon, colour) = EFFECTS[0];
        card(ui, full, icon, colour, name, true, false).on_hover_text(why);
        ui.add_space(gap - ui.spacing().item_spacing.y);
        for pair in EFFECTS[1..].chunks(columns) {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = gap;
                for &(name, icon, colour) in pair { card(ui, card_width, icon, colour, name, false, false).on_hover_text(why); }
            });
            ui.add_space(gap - ui.spacing().item_spacing.y);
        }

        widgets::section(ui, "Transitions");
        let selected = editor.selected_clip().cloned();
        let target = selected.as_ref().filter(|c| editor.project().can_have_transition(c.id));
        let current = target.and_then(|c| c.transition_in).map(|t| t.kind);
        let mut chosen = None;
        for pair in TransitionKind::ALL.chunks(columns) {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = gap;
                for &kind in pair {
                    let on = current == Some(kind);
                    let r = card(ui, card_width, icons::SWAP, theme::AMBER, kind.title(), on, target.is_some());
                    let r = if target.is_some() {
                        r.on_hover_text(if on { "Used on the cut before the selected clip" } else { "Put it on the cut before the selected clip" })
                    } else {
                        r.on_hover_text("Select the clip after a cut to put a transition there")
                    };
                    if r.clicked() { chosen = Some(kind); }
                }
            });
            ui.add_space(gap - ui.spacing().item_spacing.y);
        }
        if let (Some(kind), Some(clip)) = (chosen, target) {
            let duration = clip.transition_in.map(|t| t.duration).unwrap_or(Time::seconds(1.0));
            editor.set_transition(clip.id, Some(Transition::new(kind, duration)));
        }
        if target.is_none() {
            ui.add_space(4.0);
            ui.label(egui::RichText::new("Select the clip after a cut, then pick a transition.").color(theme::TEXT_DIM).size(12.0));
        }
    });
}

/// One effect or transition: its icon in its colour, the name and a "+". `on` lights it; it can be clicked only
/// when `enabled`.
fn card(ui: &mut egui::Ui, width: f32, icon: &str, colour: Color32, name: &str, on: bool, enabled: bool) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, CARD_HEIGHT), if enabled { Sense::click() } else { Sense::hover() });
    let hovered = enabled && r.hovered();
    let (fill, stroke) = if on {
        (theme::ACCENT_DIM, Color32::from_rgb(74, 127, 181))
    } else if hovered {
        (theme::HOVER, Color32::from_rgb(70, 80, 102))
    } else {
        (theme::RAISED, theme::LINE)
    };
    let p = ui.painter();
    p.rect(rect, theme::RADIUS, fill, egui::Stroke::new(1.0_f32, stroke), egui::StrokeKind::Inside);
    let text = if enabled || on { theme::TEXT } else { Color32::from_rgb(196, 200, 210) };
    let inner = Rect::from_min_max(rect.min + egui::vec2(10.0, 0.0), rect.max - egui::vec2(10.0, 0.0));
    p.text(egui::pos2(inner.min.x, inner.center().y), Align2::LEFT_CENTER, icon, FontId::proportional(16.0), colour);
    let plus = p.text(egui::pos2(inner.max.x, inner.center().y), Align2::RIGHT_CENTER, icons::PLUS, FontId::proportional(14.0), theme::TEXT_DIM);
    let room = (plus.min.x - inner.min.x - 30.0).max(10.0);
    let galley = p.layout(name.to_string(), FontId::proportional(13.5), text, room);
    let galley = if galley.rows.len() > 1 {
        // Too narrow for the whole name on one line: cut it short rather than spill out of the card.
        let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), FontId::proportional(13.5), text);
        job.wrap = egui::text::TextWrapping::truncate_at_width(room);
        p.layout_job(job)
    } else { galley };
    p.galley(egui::pos2(inner.min.x + 26.0, inner.center().y - galley.size().y / 2.0), galley, text);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, on, name));
    r
}
