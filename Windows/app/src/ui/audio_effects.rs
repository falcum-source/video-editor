//! The "Audio effects" section of Effect Controls, for a clip that plays its own sound: each effect on the clip as
//! a card (on/off switch, move up and down, remove, and its settings as sliders), and "Add audio effect". The rules
//! are the core's (editor_core::audio_effects, as Swift's); how they sound is media::audio_fx. Every change is one
//! undo step; a drag on a slider is one too.

use super::inspector::{param, switch};
use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::audio_fx;
use crate::media::audio_fx::moods::SoundMood;
use crate::media::audio_fx::voice::VoiceMic;
use editor_core::audio_effects::{AudioEffect, AUDIO_EFFECTS};
use editor_core::{Clip, Id};
use egui::RichText;

/// Whether the Windows player plays a kind (the iPad has a few more: they are kept and shown, but not heard here).
fn plays_here(raw: &str) -> bool { audio_fx::AudioEffectKind::from_name(raw).is_some() }

/// The section's body.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, locked: bool) {
    let list = clip.audio_effect_list();
    let count = list.len();
    if list.is_empty() {
        ui.label(RichText::new("No audio effects yet.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
    for (index, effect) in list.into_iter().enumerate() {
        match effect {
            Some(effect) if effect.info().is_some() => card(ui, editor, clip, index, count, &effect, locked),
            _ => {
                widgets::card().show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.label(RichText::new(format!("{}. An audio effect this version can't show", index + 1)).color(theme::TEXT_DIM));
                });
                ui.add_space(4.0);
            }
        }
    }
    add_menu(ui, editor, clip.id, !locked);
}

/// "Add audio effect": the kinds this app plays, in the iPad's order.
fn add_menu(ui: &mut egui::Ui, editor: &mut Editor, clip_id: Id, enabled: bool) {
    let mut chosen: Option<&'static str> = None;
    let button = egui::Button::new(RichText::new(format!("{}  Add audio effect", icons::PLUS)).size(theme::TEXT_SIZE))
        .min_size(egui::vec2(0.0, theme::CONTROL));
    ui.add_enabled_ui(enabled, |ui| {
        let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
            ui.set_min_width(180.0);
            for kind in AUDIO_EFFECTS.iter().filter(|k| plays_here(k.raw)) {
                if ui.button(kind.title).clicked() { chosen = Some(kind.raw); }
            }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, "Add audio effect"));
        r.on_hover_text("Put an effect on this clip's sound: EQ, compressor, de-esser, reverb…");
    });
    if let Some(raw) = chosen {
        let title = AUDIO_EFFECTS.iter().find(|k| k.raw == raw).map_or("audio effect", |k| k.title);
        editor.edit(&format!("Add {title}"), |p| p.add_audio_effect(raw, clip_id).map(|_| ()));
    }
}

enum Action { Remove, Move(i64), Enable(bool) }

fn card(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, index: usize, count: usize, effect: &AudioEffect, locked: bool) {
    let Some(kind) = effect.info() else { return };
    let (clip_id, effect_id) = (clip.id, effect.id);
    let saved = |key: &str| effect.extra.get(key).and_then(|v| v.as_str()).map(String::from);
    let mood = (kind.raw == "mood").then(|| saved("mood").as_deref().and_then(SoundMood::from_name).unwrap_or(SoundMood::ALL[0]));
    let mic = (kind.raw == "enhanceVoice").then(|| saved("voiceMic").as_deref().and_then(VoiceMic::from_name).unwrap_or(VoiceMic::General));
    // A sound mood is called by its mood ("Underwater"), as on the iPad.
    let title = mood.map_or(kind.title, |m| m.title());
    let open_id = ui.make_persistent_id(("audio-effect-open", effect_id));
    let open = ui.data(|d| d.get_temp::<bool>(open_id)).unwrap_or(true);
    let can = !locked;
    let mut action: Option<Action> = None;
    let frame = widgets::card().inner_margin(egui::Margin { left: 6, right: 4, top: 2, bottom: if open { 6 } else { 2 } });
    frame.show(ui, |ui| {
        ui.set_width(ui.available_width());
        let head = ui.horizontal(|ui| {
            ui.set_min_height(theme::ROW);
            let caption = format!("{}  {}. {}", if open { icons::DOWN } else { icons::RIGHT }, index + 1, title);
            let colour = if effect.enabled { egui::Color32::WHITE } else { theme::TEXT_DIM };
            let r = ui.add(egui::Button::new(RichText::new(caption).font(theme::bold(theme::TEXT_SIZE)).color(colour)).frame_when_inactive(false));
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, format!("{}, audio effect {}", kind.title, index + 1)));
            if r.on_hover_text(if open { "Fold" } else { "Show its settings" }).clicked() { ui.data_mut(|d| d.insert_temp(open_id, !open)); }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.spacing_mut().item_spacing.x = 1.0;
                if widgets::icon_button(ui, icons::TRASH, &format!("Remove {}", kind.title), can).clicked() { action = Some(Action::Remove); }
                if count > 1 {
                    if widgets::icon_button(ui, icons::ARROW_DOWN, &format!("Move {} down", kind.title), can && index + 1 < count).clicked() {
                        action = Some(Action::Move(index as i64 + 1));
                    }
                    if widgets::icon_button(ui, icons::ARROW_UP, &format!("Move {} up", kind.title), can && index > 0).clicked() {
                        action = Some(Action::Move(index as i64 - 1));
                    }
                }
                if switch(ui, effect.enabled, can, &format!("{} on", kind.title)).clicked() { action = Some(Action::Enable(!effect.enabled)); }
            });
        });
        if open {
            ui.painter().hline(ui.max_rect().x_range(), head.response.rect.max.y + 1.0, egui::Stroke::new(1.0_f32, theme::LINE));
            ui.add_space(4.0);
            if !plays_here(kind.raw) {
                ui.label(RichText::new("Made on the iPad: kept and played there; this version doesn't play it yet.")
                    .color(theme::AMBER).size(theme::SMALL_SIZE));
            }
            if let Some(current) = mood {
                let mut chosen = current;
                ui.horizontal(|ui| {
                    ui.label("Mood");
                    egui::ComboBox::from_id_salt(("mood", effect_id)).selected_text(current.title()).width(170.0).show_ui(ui, |ui| {
                        for m in SoundMood::ALL { ui.selectable_value(&mut chosen, m, m.title()).on_hover_text(m.summary()); }
                    });
                });
                if chosen != current && can {
                    editor.edit("Sound mood", |p| p.set_sound_mood(chosen.name(), effect_id, clip_id));
                }
            }
            if let Some(current) = mic {
                let mut chosen = current;
                ui.horizontal(|ui| {
                    ui.label("Microphone");
                    egui::ComboBox::from_id_salt(("mic", effect_id)).selected_text(current.title()).width(150.0).show_ui(ui, |ui| {
                        for m in VoiceMic::ALL { ui.selectable_value(&mut chosen, m, m.title()).on_hover_text(m.summary()); }
                    });
                });
                if chosen != current && can {
                    editor.edit("Microphone", |p| p.set_voice_mic(chosen.name(), effect_id, clip_id));
                }
            }
            let playhead = editor.playhead();
            let source = clip.source_time(playhead);
            for p in kind.params {
                let key = p.key;
                // Animated on the iPad: a change sets its keyframe at the playhead.
                let animated = effect.parameters.get(key).is_some_and(|a| a.is_animated());
                let unit = p.unit;
                param(ui, editor, p.title, effect.value(key, source), p.min..=p.max, p.default,
                    move |v| number(v, unit),
                    move |pr, v| pr.set_audio_effect_parameter(key, effect_id, clip_id, v, animated.then_some(playhead)),
                    None);
            }
        }
    });
    ui.add_space(4.0);
    match action {
        Some(Action::Remove) => { editor.edit(&format!("Remove {}", kind.title), |p| p.remove_audio_effect(effect_id, clip_id)); }
        Some(Action::Move(to)) => { editor.edit("Move audio effect", |p| p.move_audio_effect(effect_id, clip_id, to)); }
        Some(Action::Enable(on)) => {
            editor.edit(if on { "Turn on audio effect" } else { "Turn off audio effect" }, |p| p.set_audio_effect_enabled(effect_id, clip_id, on));
        }
        None => {}
    }
}

/// A setting with its unit: "-18 dB", "1000 Hz", "0.35", "250 ms". Frequencies above 1000 Hz as kHz.
fn number(v: f64, unit: &str) -> String {
    if unit == "Hz" && v.abs() >= 1000.0 { return format!("{:.2} kHz", v / 1000.0).replace(".00 ", " "); }
    let s = format!("{v:.2}");
    let s = s.trim_end_matches('0').trim_end_matches('.');
    if unit.is_empty() { s.to_string() } else { format!("{s} {unit}") }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_read_well() {
        assert_eq!(number(-18.0, "dB"), "-18 dB");
        assert_eq!(number(6000.0, "Hz"), "6 kHz");
        assert_eq!(number(1250.0, "Hz"), "1.25 kHz");
        assert_eq!(number(0.35, ""), "0.35");
    }

    #[test]
    fn the_player_knows_most_kinds() {
        let playable = AUDIO_EFFECTS.iter().filter(|k| plays_here(k.raw)).count();
        assert!(playable >= 12, "{playable}");
        assert!(plays_here("deEss") && plays_here("reverb") && plays_here("compressor") && plays_here("equalizer"));
    }
}
