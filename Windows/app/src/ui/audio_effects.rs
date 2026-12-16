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
use editor_core::mix::MixStrip;
use editor_core::{Clip, EditError, Id, Project, Time};
use egui::RichText;

/// Whether the Windows player plays a kind (the iPad has a few more: they are kept and shown, but not heard here).
fn plays_here(raw: &str) -> bool { audio_fx::AudioEffectKind::from_name(raw).is_some() }

/// Where the effects are: on a clip (keyframes in its source time) or on a mixer strip (keyframes in timeline
/// time). The same cards edit both.
#[derive(Clone, Copy)]
enum Host<'a> {
    Clip(&'a Clip),
    Strip(MixStrip),
}

impl Host<'_> {
    /// The time the effects' keyframes are read at, at a timeline time.
    fn key_time(&self, t: Time) -> Time { match self { Host::Clip(c) => c.source_time(t), Host::Strip(_) => t } }
    fn is_clip(&self) -> bool { matches!(self, Host::Clip(_)) }
    fn add(&self, p: &mut Project, raw: &str) -> Result<(), EditError> {
        match *self { Host::Clip(c) => p.add_audio_effect(raw, c.id).map(|_| ()), Host::Strip(s) => p.add_mix_effect(raw, s).map(|_| ()) }
    }
    fn remove(&self, p: &mut Project, e: Id) -> Result<(), EditError> {
        match *self { Host::Clip(c) => p.remove_audio_effect(e, c.id), Host::Strip(s) => p.remove_mix_effect(e, s) }
    }
    fn move_to(&self, p: &mut Project, e: Id, to: i64) -> Result<(), EditError> {
        match *self { Host::Clip(c) => p.move_audio_effect(e, c.id, to), Host::Strip(s) => p.move_mix_effect(e, s, to) }
    }
    fn enable(&self, p: &mut Project, e: Id, on: bool) -> Result<(), EditError> {
        match *self { Host::Clip(c) => p.set_audio_effect_enabled(e, c.id, on), Host::Strip(s) => p.set_mix_effect_enabled(e, s, on) }
    }
    fn voice_mic(&self, p: &mut Project, e: Id, mic: &str) -> Result<(), EditError> {
        match *self { Host::Clip(c) => p.set_voice_mic(mic, e, c.id), Host::Strip(s) => p.set_mix_voice_mic(mic, e, s) }
    }
}

/// The effects of a mixer strip (a track's, a submix's or the master's), for the mixer's effects window.
pub fn strip_ui(ui: &mut egui::Ui, editor: &mut Editor, strip: MixStrip) {
    let list: Vec<Option<AudioEffect>> = editor.project().mix_effects(strip).into_iter().map(Some).collect();
    list_ui(ui, editor, Host::Strip(strip), list, false);
}

/// The section's body.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, locked: bool) {
    list_ui(ui, editor, Host::Clip(clip), clip.audio_effect_list(), locked);
}

fn list_ui(ui: &mut egui::Ui, editor: &mut Editor, host: Host, list: Vec<Option<AudioEffect>>, locked: bool) {
    let count = list.len();
    if list.is_empty() {
        ui.label(RichText::new("No audio effects yet.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
    for (index, effect) in list.into_iter().enumerate() {
        match effect {
            Some(effect) if effect.info().is_some() => card(ui, editor, host, index, count, &effect, locked),
            _ => {
                widgets::card().show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.label(RichText::new(format!("{}. An audio effect this version can't show", index + 1)).color(theme::TEXT_DIM));
                });
                ui.add_space(4.0);
            }
        }
    }
    add_menu(ui, editor, host, !locked);
}

/// "Add audio effect": the kinds this app plays, in the iPad's order. A strip has no sound moods (the mood of
/// one can't be chosen there, as on the iPad).
fn add_menu(ui: &mut egui::Ui, editor: &mut Editor, host: Host, enabled: bool) {
    let mut chosen: Option<&'static str> = None;
    let button = egui::Button::new(RichText::new(format!("{}  Add audio effect", icons::PLUS)).size(theme::TEXT_SIZE))
        .min_size(egui::vec2(0.0, theme::CONTROL));
    ui.add_enabled_ui(enabled, |ui| {
        let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
            ui.set_min_width(180.0);
            for kind in AUDIO_EFFECTS.iter().filter(|k| plays_here(k.raw) && (host.is_clip() || k.raw != "mood")) {
                if ui.button(kind.title).clicked() { chosen = Some(kind.raw); }
            }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, "Add audio effect"));
        r.on_hover_text(if host.is_clip() { "Put an effect on this clip's sound: EQ, compressor, de-esser, reverb…" }
            else { "Put an effect on everything that goes through this strip: EQ, compressor, limiter, reverb…" });
    });
    if let Some(raw) = chosen {
        let title = AUDIO_EFFECTS.iter().find(|k| k.raw == raw).map_or("audio effect", |k| k.title);
        editor.edit(&format!("Add {title}"), |p| host.add(p, raw));
    }
}

enum Action { Remove, Move(i64), Enable(bool) }

fn card(ui: &mut egui::Ui, editor: &mut Editor, host: Host, index: usize, count: usize, effect: &AudioEffect, locked: bool) {
    let Some(kind) = effect.info() else { return };
    let effect_id = effect.id;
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
            let colour = if effect.enabled { egui::Color32::WHITE } else { *theme::TEXT_DIM };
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
                    if let Host::Clip(c) = host { editor.edit("Sound mood", |p| p.set_sound_mood(chosen.name(), effect_id, c.id)); }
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
                    editor.edit("Microphone", |p| host.voice_mic(p, effect_id, chosen.name()));
                }
            }
            let playhead = editor.playhead();
            let source = host.key_time(playhead);
            for p in kind.params {
                let key = p.key;
                // Animated on the iPad: a change sets its keyframe at the playhead.
                let animated = effect.parameters.get(key).is_some_and(|a| a.is_animated());
                let unit = p.unit;
                let value = effect.value(key, source);
                ui.horizontal(|ui| {
                    // On a mixer strip each setting can be animated over the timeline (as the iPad's mixer).
                    if let Host::Strip(strip) = host { strip_key(ui, editor, strip, effect, key, p.title, value, can); }
                    param(ui, editor, p.title, value, p.min..=p.max, p.default,
                        move |v| number(v, unit),
                        move |pr, v| match host {
                            Host::Clip(c) => pr.set_audio_effect_parameter(key, effect_id, c.id, v, animated.then_some(playhead)),
                            Host::Strip(s) => pr.set_mix_effect_parameter(key, effect_id, s, v, animated.then_some(playhead)),
                        },
                        None);
                });
            }
        }
    });
    ui.add_space(4.0);
    match action {
        Some(Action::Remove) => { editor.edit(&format!("Remove {}", kind.title), |p| host.remove(p, effect_id)); }
        Some(Action::Move(to)) => { editor.edit("Move audio effect", |p| host.move_to(p, effect_id, to)); }
        Some(Action::Enable(on)) => {
            editor.edit(if on { "Turn on audio effect" } else { "Turn off audio effect" }, |p| host.enable(p, effect_id, on));
        }
        None => {}
    }
}

/// A mixer strip effect setting's keyframe button, as the iPad's MixerParameter: hollow while the setting doesn't
/// change over time (click: animate it, a first keyframe at the playhead); while it does, filled where a keyframe
/// sits at the playhead (click: remove it) and outlined elsewhere (click: add one holding the value there).
/// Right-click: the previous and next keyframes, the easing from here, and stop animating. Each change is one undo
/// step; keyframes are on the timeline, so they stay where they are when clips move.
#[allow(clippy::too_many_arguments)]
fn strip_key(ui: &mut egui::Ui, editor: &mut Editor, strip: MixStrip, effect: &AudioEffect, key: &'static str, title: &str, value: f64, can: bool) {
    let effect_id = effect.id;
    let playhead = editor.playhead();
    let keys: Vec<editor_core::keyframes::Keyframe> = effect.parameters.get(key).map(|a| a.keyframes.clone()).unwrap_or_default();
    let animated = !keys.is_empty();
    let here = editor.project().has_mix_keyframe(key, effect_id, strip, playhead);
    let (rect, r) = ui.allocate_exact_size(egui::vec2(18.0, theme::ROW), egui::Sense::click());
    let gold = theme::AMBER;
    let (fill, stroke) = match (animated, here) {
        (true, true) => (gold, egui::Stroke::new(1.0_f32, gold)),
        (true, false) => (egui::Color32::TRANSPARENT, egui::Stroke::new(1.5_f32, gold)),
        _ => (egui::Color32::TRANSPARENT, egui::Stroke::new(1.0_f32, if r.hovered() { egui::Color32::WHITE } else { *theme::TEXT_DIM })),
    };
    let easing = keys.iter().find(|k| k.time == playhead).map_or(editor_core::Easing::Linear, |k| k.easing);
    crate::ui::keyframes::paint_key(ui.painter(), rect.center(), 5.0, crate::ui::keyframes::KeyShape::of(easing), fill, stroke);
    let what = match (animated, here) {
        (false, _) => format!("Animate {title}: a keyframe at the playhead"),
        (true, true) => format!("Remove the {title} keyframe at the playhead (right-click for more)"),
        (true, false) => format!("Add a {title} keyframe at the playhead (right-click for more)"),
    };
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, can, here, format!("{title} keyframe")));
    let r = r.on_hover_text(what);
    if r.clicked() && can {
        match (animated, here) {
            (false, _) => { editor.edit("Animate setting", |p| p.set_mix_effect_keyframing(true, key, effect_id, strip, playhead)); }
            (true, true) => { editor.edit("Remove keyframe", |p| p.remove_mix_effect_keyframe(key, effect_id, strip, playhead)); }
            (true, false) => { editor.edit("Add keyframe", |p| p.set_mix_effect_parameter(key, effect_id, strip, value, Some(playhead))); }
        }
    }
    if !animated { return; }
    r.context_menu(|ui| {
        let before = keys.iter().rev().find(|k| k.time < playhead).map(|k| k.time);
        let after = keys.iter().find(|k| k.time > playhead).map(|k| k.time);
        if ui.add_enabled(before.is_some(), egui::Button::new("Previous keyframe")).clicked() {
            if let Some(t) = before { editor.seek(t); }
            ui.close();
        }
        if ui.add_enabled(after.is_some(), egui::Button::new("Next keyframe")).clicked() {
            if let Some(t) = after { editor.seek(t); }
            ui.close();
        }
        if here && can {
            ui.separator();
            ui.label(egui::RichText::new("From this keyframe").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            for e in editor_core::Easing::PRESETS {
                if ui.radio(easing == e, e.title()).clicked() {
                    editor.edit("Keyframe easing", |p| p.set_mix_effect_keyframe_easing(e, key, effect_id, strip, playhead));
                    ui.close();
                }
            }
        }
        ui.separator();
        if ui.add_enabled(can, egui::Button::new(format!("Stop animating {title}"))).clicked() {
            editor.edit("Stop animating", |p| p.set_mix_effect_keyframing(false, key, effect_id, strip, playhead));
            ui.close();
        }
    });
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
    fn strip_settings_animate_and_draw() {
        let project = crate::store::demo_project().unwrap();
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let strip = MixStrip::Master;
        editor.edit("Add Compressor", |p| p.add_mix_effect("compressor", strip).map(|_| ()));
        let fx = editor.project().mix_effects(strip)[0].id;
        let key = editor.project().mix_effects(strip)[0].info().unwrap().params[0].key;
        let t = editor.project().settings.frame_rate.snap(Time::seconds(2.0));
        editor.seek(t);
        editor.edit("Animate setting", |p| p.set_mix_effect_keyframing(true, key, fx, strip, t));
        assert!(editor.project().has_mix_keyframe(key, fx, strip, t));
        editor.edit("Remove keyframe", |p| p.remove_mix_effect_keyframe(key, fx, strip, t));
        assert!(!editor.project().has_mix_keyframe(key, fx, strip, t));
        editor.undo();
        assert!(editor.project().has_mix_keyframe(key, fx, strip, t));
        // The cards draw with the diamonds (animated and not).
        let ctx = egui::Context::default();
        theme::apply(&ctx);
        let _ = ctx.run(egui::RawInput::default(), |ctx| {
            egui::CentralPanel::default().show(ctx, |ui| strip_ui(ui, &mut editor, strip));
        });
    }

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
