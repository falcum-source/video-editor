//! Effect presets in the Effects panel: the ready-made ones (editor_core::EffectPreset) and the ones you save from a
//! clip's effect stack ("Save as preset" in Effect Controls), kept in `%APPDATA%\Destinova Studio\effect-presets.json`.
//! Double-click a preset to put it on the selected clip, or drag it onto a clip in the timeline. One undo step.

use super::{icons, theme, widgets};
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::effects::Effect;
use editor_core::{Clip, EditError, EffectPreset, Id, Project, TrackKind};
use egui::{RichText, Sense};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Mutex;

/// A saved effect stack. Keyframes are kept as offsets from the start of the clip's media piece, so the preset
/// animates the same way on any clip.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UserPreset {
    pub name: String,
    pub effects: Vec<Effect>,
}

/// What is carried while a preset is dragged to a clip.
#[derive(Clone, Debug)]
pub enum PresetDrag { BuiltIn(String), User(String) }

#[derive(Serialize, Deserialize, Default)]
struct File { presets: Vec<UserPreset> }

static STORE: Mutex<Option<Vec<UserPreset>>> = Mutex::new(None);

fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("effect-presets.json")) }

fn load_file() -> Vec<UserPreset> {
    file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str::<File>(&t).ok()).map(|f| f.presets).unwrap_or_default()
}

fn with_store<T>(f: impl FnOnce(&mut Vec<UserPreset>) -> T) -> T {
    let mut guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(load_file))
}

fn save_file(presets: &[UserPreset]) {
    let Some(path) = file() else { return };
    let Ok(text) = serde_json::to_string_pretty(&File { presets: presets.to_vec() }) else { return };
    if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
    let temp = path.with_extension("json.tmp");
    if std::fs::write(&temp, text).is_ok() { let _ = std::fs::rename(temp, path); }
}

/// The saved presets, in the order saved.
pub fn list() -> Vec<UserPreset> { with_store(|s| s.clone()) }

/// Keeps a preset (one of the same name is replaced) in memory and on disk.
pub fn add(preset: UserPreset) {
    with_store(|s| {
        match s.iter().position(|p| p.name == preset.name) { Some(i) => s[i] = preset, None => s.push(preset) }
        save_file(s);
    });
}

pub fn remove(name: &str) { with_store(|s| { s.retain(|p| p.name != name); save_file(s); }); }

/// The clip's effects as a preset, or None when it has none this app can read.
pub fn from_clip(name: &str, clip: &Clip) -> Option<UserPreset> {
    let base = clip.source_start;
    let effects: Vec<Effect> = looks::effects(clip).into_iter().flatten().filter(|e| e.info().is_some()).map(|mut e| {
        for a in e.parameters.values_mut() { for k in a.keyframes.iter_mut() { k.time -= base; } }
        e
    }).collect();
    (!effects.is_empty() && !name.trim().is_empty()).then(|| UserPreset { name: name.trim().to_string(), effects })
}

/// Puts a saved preset's effects after the clip's own (new ids; animation counted from the clip's start).
pub fn apply(p: &mut Project, clip: Id, preset: &UserPreset) -> Result<(), EditError> {
    let (t, c) = p.locate(clip).ok_or(EditError::NoSuchClip)?;
    if p.tracks[t].locked { return Err(EditError::TrackLocked); }
    if p.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
    let base = p.tracks[t].clips[c].source_start;
    for effect in &preset.effects {
        let mut e = effect.clone();
        e.id = Id::new();
        for a in e.parameters.values_mut() { for k in a.keyframes.iter_mut() { k.time += base; } }
        p.tracks[t].clips[c].effects.push(e.to_value());
    }
    Ok(())
}

/// Puts a preset on a clip as one undo step named after it. Gives whether it worked.
pub fn apply_drag(editor: &mut Editor, clip: Id, drag: &PresetDrag) -> bool {
    let time = editor.playhead();
    editor.pause();
    match drag {
        PresetDrag::BuiltIn(id) => {
            let Some(preset) = EffectPreset::built_in().into_iter().find(|p| p.id == id.as_str()) else { return false };
            editor.edit(preset.name, |p| p.apply_effect_preset(&preset, clip, time).map(|_| ()))
        }
        PresetDrag::User(name) => {
            let Some(preset) = list().into_iter().find(|p| &p.name == name) else { return false };
            editor.edit(&preset.name, |p| apply(p, clip, &preset))
        }
    }
}

/// The Presets section of the Effects panel. Gives true when one was put on the selected clip.
pub fn section(ui: &mut egui::Ui, editor: &mut Editor) -> bool {
    let mut applied = false;
    widgets::section(ui, "Presets");
    let target = editor.selected_clip().map(|c| c.id).filter(|&id| super::nesting::can_apply_preset(editor) && editor.project().clip(id).is_some());
    let mut rows: Vec<(PresetDrag, String, bool, bool)> = EffectPreset::built_in().into_iter()
        .map(|p| (PresetDrag::BuiltIn(p.id.to_string()), p.name.to_string(), p.is_timed(), false)).collect();
    rows.extend(list().into_iter().map(|p| { let timed = p.effects.iter().any(|e| e.parameters.values().any(|a| !a.keyframes.is_empty())); (PresetDrag::User(p.name.clone()), p.name, timed, true) }));
    ui.spacing_mut().item_spacing.y = 1.0;
    for (n, (drag, name, timed, user)) in rows.into_iter().enumerate() {
        let id = egui::Id::new(("effect-preset", n, &name));
        let response = ui.dnd_drag_source(id, drag.clone(), |ui| {
            let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 2.0), Sense::hover());
            let hovered = ui.rect_contains_pointer(rect);
            let p = ui.painter();
            if hovered { p.rect_filled(rect, crate::ui::theme::corner(3), theme::HOVER); } else if n % 2 == 1 { p.rect_filled(rect, crate::ui::theme::corner(3), theme::STRIPE); }
            let icon = if user { icons::STAR } else if timed { icons::SPARKLES } else { icons::DROPLET };
            p.text(egui::pos2(rect.min.x + 8.0, rect.center().y), egui::Align2::LEFT_CENTER, icon, egui::FontId::proportional(theme::ICON_SIZE),
                if user { theme::AMBER } else { theme::ACCENT });
            p.text(egui::pos2(rect.min.x + 28.0, rect.center().y), egui::Align2::LEFT_CENTER, &name, egui::FontId::proportional(theme::TEXT_SIZE), *theme::TEXT);
            if timed { p.text(egui::pos2(rect.max.x - 6.0, rect.center().y), egui::Align2::RIGHT_CENTER, "animated", egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM); }
        }).response;
        let r = ui.interact(response.rect, id.with("click"), Sense::click());
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Preset {name}, double-click to add to the selected clip")));
        if r.double_clicked() {
            match target { Some(clip) => applied |= apply_drag(editor, clip, &drag), None => editor.show_message("Select a clip on a video track first.") }
        }
        let tip = if user { "Your preset. Double-click to add it to the selected clip, or drag it onto a clip; right-click to delete" }
            else { "Double-click to add it to the selected clip, or drag it onto a clip" };
        r.clone().on_hover_text(tip);
        if user {
            egui::Popup::context_menu(&r).show(|ui| {
                if widgets::menu_item(ui, "Delete preset", "", true) { remove(&name); ui.close(); }
            });
        }
    }
    applied
}

/// "Save as preset" under a clip's effect stack: a name, then Save.
pub fn save_button(ui: &mut egui::Ui, clip: &Clip) {
    let id = ui.make_persistent_id(("save-effect-preset", clip.id));
    let b = ui.button(format!("{}  Save as preset…", icons::STAR));
    b.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Save the effects as a preset"));
    egui::Popup::menu(&b).show(|ui| {
        ui.set_min_width(220.0);
        let mut name = ui.data(|d| d.get_temp::<String>(id)).unwrap_or_default();
        ui.label(RichText::new("Name of the preset").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        let edit = ui.add(egui::TextEdit::singleline(&mut name).desired_width(f32::INFINITY));
        let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
        let preset = from_clip(&name, clip);
        if (ui.add_enabled(preset.is_some(), egui::Button::new("Save")).clicked() || enter) && preset.is_some() {
            if let Some(p) = preset { add(p); }
            name.clear();
            ui.close();
        }
        ui.data_mut(|d| d.insert_temp(id, name));
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Easing, Time};

    fn project_with_two_clips() -> (Project, Id, Id) {
        let mut p = crate::store::demo_project().unwrap();
        let ids: Vec<Id> = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| t.clips.iter()).filter(|c| c.title.is_none()).map(|c| c.id).collect();
        let (a, b) = (ids[0], *ids.last().unwrap());
        let blur = &looks::EFFECT_KINDS[1];
        let fx = looks::add_effect(&mut p, blur, a).unwrap();
        let key = p.clip(a).unwrap().effect_list().into_iter().flatten().next().unwrap().parameters.keys().next().unwrap().clone();
        let _ = key;
        let _ = fx;
        (p, a, b)
    }

    #[test]
    fn a_saved_stack_goes_on_another_clip_with_new_ids_and_its_animation_moved() {
        let (mut p, a, b) = project_with_two_clips();
        // Animate the first effect's first setting on clip a.
        let clip = p.clip(a).unwrap().clone();
        let effect = looks::effects(&clip).into_iter().flatten().next().unwrap();
        let (key, _) = effect.parameters.iter().next().unwrap();
        let key: &'static str = Box::leak(key.clone().into_boxed_str());
        let at = clip.start + Time::seconds(1.0);
        looks::set_effect_keyframing(&mut p, true, key, effect.id, a, at).unwrap();
        let _ = Easing::Linear;
        let clip = p.clip(a).unwrap().clone();
        let preset = from_clip("My blur", &clip).expect("a preset");
        assert_eq!(preset.effects.len(), 1);
        let first = preset.effects[0].parameters[key].keyframes[0].time;
        assert_eq!(first, clip.source_time(at) - clip.source_start, "kept as an offset");
        let before = p.clip(b).unwrap().effects.len();
        apply(&mut p, b, &preset).unwrap();
        let target = p.clip(b).unwrap().clone();
        assert_eq!(target.effects.len(), before + 1);
        let put = looks::effects(&target).into_iter().flatten().last().unwrap();
        assert_ne!(put.id, effect.id);
        assert_eq!(put.parameters[key].keyframes[0].time, target.source_start + first);
        assert!(from_clip("", &clip).is_none() && from_clip("x", p.clip(b).unwrap()).is_some());
        assert!(p.problems().is_empty());
        // Not onto a sound clip.
        let sound = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().clips[0].id;
        assert_eq!(apply(&mut p, sound, &preset), Err(EditError::WrongTrackKind));
    }
}
