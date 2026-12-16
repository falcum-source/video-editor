//! The Effects tab: the video effects, which a click puts on the selected clip (at the end of its effect stack, shown
//! in Effect Controls), and the transitions, which apply to the cut before the selected clip.

use super::{icons, theme, widgets};
use crate::editor::looks::{self, EffectKind};
use crate::editor::Editor;
use editor_core::{TrackKind, Transition, TransitionKind};
use egui::{Align2, Color32, FontId, Rect, Sense};

const BLUE: Color32 = Color32::from_rgb(140, 200, 255);
const PURPLE: Color32 = Color32::from_rgb(190, 150, 255);
const GREEN: Color32 = Color32::from_rgb(120, 220, 170);
/// A card's height: two rows of controls.
const CARD_HEIGHT: f32 = theme::ROW + 8.0;
/// The narrowest a card in two columns may be.
const MIN_CARD: f32 = 150.0;

/// Each effect's icon and colour, in the order of `looks::EFFECT_KINDS`. The icon font is a small subset, so the
/// newer effects share the older glyphs; the card's name tells them apart.
const LOOKS: [(&str, Color32); looks::EFFECT_COUNT] = {
    const ICONS: [&str; 9] = [icons::WIND, icons::DROPLET, icons::SLASH, icons::TRIANGLE, icons::APERTURE, icons::SPARKLES, icons::SQUARE_USER, icons::DOTS, icons::GRID];
    const COLOURS: [Color32; 3] = [BLUE, PURPLE, GREEN];
    let mut out = [(icons::WIND, BLUE); looks::EFFECT_COUNT];
    let mut i = 0;
    while i < looks::EFFECT_COUNT { out[i] = (ICONS[i % 9], COLOURS[i % 3]); i += 1; }
    out
};

/// Gives true when an effect was put on the selected clip, so Effect Controls can be shown.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor) -> bool {
    let mut added = false;
    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        ui.add_space(4.0);
        widgets::section(ui, "Video effects");
        let gap = 4.0;
        let full = ui.available_width();
        // Two cards a row, or one when the panel is too narrow for the names.
        let columns = if full >= 2.0 * MIN_CARD + gap { 2 } else { 1 };
        let card_width = if columns == 2 { ((full - gap) / 2.0).floor() } else { full };
        // Effects go on clips that show a picture: those on video tracks.
        let target = editor.selected_clip().cloned().filter(|c| {
            editor.project().locate(c.id).is_some_and(|(t, _)| editor.project().tracks[t].kind == TrackKind::Video)
        });
        let locked = target.as_ref().and_then(|c| editor.project().locate(c.id)).is_some_and(|(t, _)| editor.project().tracks[t].locked);
        let usable = target.is_some() && !locked;
        let why = if locked { "The selected clip's track is locked" } else { "Select a clip on a video track to add an effect to it" };
        let used: Vec<String> = target.as_ref().map(|c| looks::effects(c).into_iter().flatten().map(|e| e.kind).collect()).unwrap_or_default();
        let mut chosen: Option<&'static EffectKind> = None;
        // Motion blur on its own row, as on the iPad, then the others two by two.
        let mut show = |ui: &mut egui::Ui, i: usize, width: f32| {
            let kind = &looks::EFFECT_KINDS[i];
            let (icon, colour) = LOOKS[i];
            let on = used.iter().any(|k| k == kind.raw);
            let r = card(ui, width, icon, colour, kind.title, on, usable);
            let r = if usable {
                r.on_hover_text(format!("Add {} to the selected clip", kind.title))
            } else {
                r.on_hover_text(why)
            };
            if r.clicked() { chosen = Some(kind); }
        };
        show(ui, 0, full);
        ui.add_space(gap - ui.spacing().item_spacing.y);
        let rest: Vec<usize> = (1..looks::EFFECT_KINDS.len()).collect();
        for pair in rest.chunks(columns) {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = gap;
                for &i in pair { show(ui, i, card_width); }
            });
            ui.add_space(gap - ui.spacing().item_spacing.y);
        }
        if let (Some(kind), Some(clip)) = (chosen, &target) {
            let id = clip.id;
            editor.pause();
            added = editor.edit("Add effect", |p| looks::add_effect(p, kind, id));
        }
        if !usable {
            ui.label(egui::RichText::new(why).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        }

        if super::effect_presets::section(ui, editor) { added = true; }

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
            let rate = editor.project().settings.frame_rate;
            let duration = clip.transition_in.map(|t| t.duration).unwrap_or_else(|| crate::prefs::transition_length(rate));
            editor.set_transition(clip.id, Some(Transition::new(kind, duration)));
        }
        if target.is_none() {
            ui.add_space(4.0);
            ui.label(egui::RichText::new("Select the clip after a cut, then pick a transition.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        }
    });
    added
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
    widgets::gradient_rect(p, rect, theme::RADIUS as f32 + 1.0, fill.lerp_to_gamma(Color32::WHITE, 0.03), fill.lerp_to_gamma(Color32::BLACK, 0.12));
    p.rect_stroke(rect, theme::RADIUS + 1, egui::Stroke::new(1.0_f32, stroke), egui::StrokeKind::Inside);
    let text = if enabled || on { theme::TEXT } else { Color32::from_rgb(196, 200, 210) };
    let inner = Rect::from_min_max(rect.min + egui::vec2(6.0, 0.0), rect.max - egui::vec2(8.0, 0.0));
    // The icon on a small tile of its colour.
    let tile = Rect::from_min_size(egui::pos2(inner.min.x, inner.center().y - 10.0), egui::vec2(20.0, 20.0));
    p.rect_filled(tile, theme::RADIUS, colour.gamma_multiply(0.16));
    p.text(tile.center(), Align2::CENTER_CENTER, icon, FontId::proportional(theme::ICON_SIZE - 1.0), colour);
    let plus_at = egui::pos2(inner.max.x - 7.0, inner.center().y);
    if hovered { p.circle_filled(plus_at, 9.0, theme::ACCENT_DIM); }
    let plus = p.text(plus_at, Align2::CENTER_CENTER, icons::PLUS, FontId::proportional(theme::ICON_SIZE - 1.0), if hovered { theme::ACCENT } else { theme::TEXT_FAINT });
    let room = (plus.min.x - inner.min.x - 30.0).max(10.0);
    let galley = p.layout(name.to_string(), FontId::proportional(theme::TEXT_SIZE), text, room);
    let galley = if galley.rows.len() > 1 {
        // Too narrow for the whole name on one line: cut it short rather than spill out of the card.
        let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), FontId::proportional(theme::TEXT_SIZE), text);
        job.wrap = egui::text::TextWrapping::truncate_at_width(room);
        p.layout_job(job)
    } else { galley };
    p.galley(egui::pos2(tile.max.x + 8.0, inner.center().y - galley.size().y / 2.0), galley, text);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, on, name));
    r
}
