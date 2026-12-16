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
/// The narrowest a tile may be (tiles stretch to fill a row).
const MIN_TILE: f32 = 112.0;
/// Room under a tile's picture for its name.
const NAME_HEIGHT: f32 = 22.0;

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
        let gap = 8.0;
        let full = ui.available_width();
        // As many tiles a row as fit, at least two.
        let columns = (((full + gap) / (MIN_TILE + gap)).floor() as usize).max(2);
        let card_width = ((full - gap * (columns - 1) as f32) / columns as f32).floor();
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
            let r = tile(ui, width, icon, colour, kind.title, on, usable, &super::effect_previews::Key::Effect(kind.raw));
            let r = if usable {
                r.on_hover_text(format!("Add {} to the selected clip", kind.title))
            } else {
                r.on_hover_text(why)
            };
            if r.clicked() { chosen = Some(kind); }
        };
        let rest: Vec<usize> = (0..looks::EFFECT_KINDS.len()).collect();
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
                    let r = tile(ui, card_width, icons::SWAP, theme::AMBER, kind.title(), on, target.is_some(), &super::effect_previews::Key::Transition(kind));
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

/// One effect or transition: its preview (drawn by the renderer on the built-in test picture; a transition plays
/// its frames while hovered), its name under it, and a round "+" on hover. `on` outlines it in the accent; it can be
/// clicked only when `enabled`. Until its preview is made, its icon stands in.
#[allow(clippy::too_many_arguments)]
fn tile(ui: &mut egui::Ui, width: f32, icon: &str, colour: Color32, name: &str, on: bool, enabled: bool,
        key: &super::effect_previews::Key) -> egui::Response {
    let picture_h = (width * 9.0 / 16.0).round();
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, picture_h + NAME_HEIGHT), if enabled { Sense::click() } else { Sense::hover() });
    let hovered = enabled && r.hovered();
    let picture = Rect::from_min_size(rect.min, egui::vec2(width, picture_h));
    let radius = theme::RADIUS + 1;
    let p = ui.painter();
    let frames = super::effect_previews::frames(ui.ctx(), key);
    match &frames {
        Some(frames) if !frames.is_empty() => {
            // A transition plays while hovered (12 frames a second, then from the start again); otherwise its middle.
            let i = if r.hovered() && frames.len() > 1 {
                ui.ctx().request_repaint_after(std::time::Duration::from_millis(80));
                (ui.input(|i| i.time) * 12.0) as usize % frames.len()
            } else { frames.len() / 2 };
            let uv = Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0));
            let tint = if enabled || on { Color32::WHITE } else { Color32::from_gray(170) };
            p.add(egui::epaint::RectShape::filled(picture, radius, tint).with_texture(frames[i].id(), uv));
        }
        _ => {
            widgets::gradient_rect(p, picture, radius as f32, colour.gamma_multiply(0.20), colour.gamma_multiply(0.08));
            p.text(picture.center(), Align2::CENTER_CENTER, icon, FontId::proportional((picture_h * 0.3).clamp(14.0, 26.0)), colour);
        }
    }
    let edge = if on { egui::Stroke::new(2.0_f32, theme::ACCENT) } else if hovered { egui::Stroke::new(1.0_f32, theme::LINE_STRONG) } else { egui::Stroke::new(1.0_f32, theme::LINE) };
    p.rect_stroke(picture, radius, edge, egui::StrokeKind::Inside);
    if hovered {
        let c = egui::pos2(picture.max.x - 13.0, picture.min.y + 13.0);
        p.circle_filled(c, 10.0, theme::ACCENT_FILL);
        p.text(c, Align2::CENTER_CENTER, icons::PLUS, FontId::proportional(theme::ICON_SIZE - 2.0), *theme::BG);
    }
    // The name under the picture, cut short rather than spilling over.
    let text = if enabled || on { theme::TEXT } else { theme::TEXT_DIM };
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), FontId::proportional(theme::LABEL_SIZE), *text);
    job.wrap = egui::text::TextWrapping::truncate_at_width(width - 4.0);
    let galley = p.layout_job(job);
    p.galley(egui::pos2(rect.center().x - galley.size().x / 2.0, picture.max.y + 4.0), galley, *text);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, on, name));
    r
}
