//! Title styles: the look of a title (font, size, colours, outline, shadow, box, word colours, animation) kept under a
//! name and put on the selected titles in one undo step. The ready-made ones are the iPad's caption looks (its Title
//! style sheet offers the same list); your own are kept in `title-styles.json` next to the preferences.

use super::{icons, theme};
use crate::analysis::captions;
use crate::editor::{looks, Editor};
use editor_core::Id;
use egui::RichText;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::PathBuf;
use std::sync::Mutex;

/// The parts of a title that make its look: everything but the words and their timing.
const LOOK_KEYS: [&str; 22] = ["fontName", "size", "color", "alignment", "background", "backgroundStyle", "outline", "outlineWidth", "shadow",
    "shadowRadius", "shadowOffsetX", "shadowOffsetY", "uppercase", "highlight", "highlightBackground", "emphasisColor", "animation",
    "extrude", "extrudeOffsetX", "extrudeOffsetY", "glow", "glowRadius"];

/// The look keys that are absent when off: applying a look without them turns them off.
const OPTIONAL: [&str; 7] = ["outline", "shadow", "highlight", "highlightBackground", "emphasisColor", "extrude", "glow"];

/// A saved look.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TitleStyle {
    pub name: String,
    pub look: Value,
}

/// The look of a title as a name-less value: only the look keys it has.
pub fn look_of(title: &Value) -> Value {
    let mut out = serde_json::Map::new();
    for key in LOOK_KEYS {
        if let Some(v) = title.get(key).filter(|v| !v.is_null()) { out.insert(key.to_string(), v.clone()); }
    }
    Value::Object(out)
}

/// What `looks::set_title` needs to give a title this look: the look's keys, and null for the optional ones it lacks
/// (so a title's old outline doesn't survive a look with none). The words and their timing are not in it.
pub fn changes_for(look: &Value) -> Value {
    let mut out = serde_json::Map::new();
    for key in LOOK_KEYS {
        match look.get(key).filter(|v| !v.is_null()) {
            Some(v) => { out.insert(key.to_string(), v.clone()); }
            None if OPTIONAL.contains(&key) => { out.insert(key.to_string(), Value::Null); }
            None => {}
        }
    }
    Value::Object(out)
}

/// The ready-made looks, in the iPad's order.
pub fn built_in() -> Vec<TitleStyle> {
    captions::presets().into_iter().map(|p| TitleStyle { name: p.name.to_string(), look: look_of(&p.style.title) }).collect()
}

// MARK: Kept styles

#[derive(Serialize, Deserialize, Default)]
struct File { styles: Vec<TitleStyle> }

static STORE: Mutex<Option<Vec<TitleStyle>>> = Mutex::new(None);

fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("title-styles.json")) }

fn with_store<T>(f: impl FnOnce(&mut Vec<TitleStyle>) -> T) -> T {
    let mut guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(|| {
        if cfg!(test) { return vec![]; }
        file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str::<File>(&t).ok()).map(|f| f.styles).unwrap_or_default()
    }))
}

fn save(styles: &[TitleStyle]) {
    if cfg!(test) { return; }
    let Some(path) = file() else { return };
    let Ok(text) = serde_json::to_string_pretty(&File { styles: styles.to_vec() }) else { return };
    if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
    let temp = path.with_extension("json.tmp");
    if std::fs::write(&temp, text).is_ok() { let _ = std::fs::rename(temp, path); }
}

pub fn list() -> Vec<TitleStyle> { with_store(|s| s.clone()) }

/// Keeps a look under a name; one of the same name is replaced.
pub fn add(name: &str, look: Value) {
    let name = name.trim();
    if name.is_empty() { return; }
    with_store(|s| {
        match s.iter().position(|x| x.name == name) { Some(i) => s[i].look = look, None => s.push(TitleStyle { name: name.to_string(), look }) }
        save(s);
    });
}

pub fn remove(name: &str) { with_store(|s| { s.retain(|x| x.name != name); save(s); }); }

/// A new name for a style; refused (false) when empty or taken by another.
pub fn rename(old: &str, new: &str) -> bool {
    let new = new.trim();
    with_store(|s| {
        if new.is_empty() || (new != old && s.iter().any(|x| x.name == new)) { return false; }
        let Some(x) = s.iter_mut().find(|x| x.name == old) else { return false };
        x.name = new.to_string();
        save(s);
        true
    })
}

// MARK: The section of the title card

/// The selected titles (the clip shown, and the other selected title clips).
fn selected_titles(editor: &Editor, clip: Id) -> Vec<Id> {
    let p = editor.project();
    let mut ids = vec![clip];
    for id in editor.selected_ids() {
        if id != clip && p.clip(id).is_some_and(|c| c.title.is_some()) { ids.push(id); }
    }
    ids
}

/// Puts a look on titles in one undo step.
pub fn apply(editor: &mut Editor, ids: &[Id], look: &Value) {
    let changes = changes_for(look);
    editor.edit("Title style", |p| {
        for id in ids { looks::set_title(p, *id, &changes)?; }
        Ok(())
    });
}

/// "Styles": the ready-made looks and your own; click to put one on the selected titles, "Save this style" to keep the
/// title's look under a name. Right-click one of yours to rename or delete it.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &editor_core::Clip, locked: bool) {
    let Some(title) = clip.title.clone() else { return };
    let ids = selected_titles(editor, clip.id);
    let many = ids.len() > 1;
    egui::CollapsingHeader::new("Styles").id_salt(("title-styles", clip.id)).default_open(super::demo_scene::scene_is("title-styles")).show(ui, |ui| {
        ui.label(RichText::new(if many { format!("Click a style to put it on the {} selected titles", ids.len()) } else { "Click a style to put it on this title".into() })
            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        let mut chosen: Option<Value> = None;
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(4.0, 4.0);
            for s in built_in() {
                let r = ui.add_enabled(!locked, egui::Button::new(RichText::new(&s.name).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, 24.0)));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, !locked, format!("Title style {}", s.name)));
                if r.on_hover_text("A ready-made style: the words stay").clicked() { chosen = Some(s.look.clone()); }
            }
        });
        let mine = list();
        ui.label(RichText::new(format!("My styles ({})", mine.len())).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        let id = ui.id().with("title-style-rename");
        let mut renaming: Option<(String, String)> = ui.memory(|m| m.data.get_temp(id));
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(4.0, 4.0);
            for s in &mine {
                let r = ui.add_enabled(!locked, egui::Button::new(RichText::new(&s.name).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, 24.0)));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, !locked, format!("My title style {}", s.name)));
                let r = r.on_hover_text("Your style; right-click to rename or delete it");
                if r.clicked() { chosen = Some(s.look.clone()); }
                r.context_menu(|ui| {
                    if ui.button("Rename…").clicked() { renaming = Some((s.name.clone(), s.name.clone())); ui.close(); }
                    if ui.button(format!("{}  Delete", icons::TRASH)).clicked() { remove(&s.name); ui.close(); }
                });
            }
        });
        if let Some((old, mut new)) = renaming.clone() {
            let mut done = false;
            ui.horizontal(|ui| {
                let r = ui.add(egui::TextEdit::singleline(&mut new).desired_width(140.0));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "New name for the style"));
                if !r.has_focus() && new == old { r.request_focus(); }
                let ok = !new.trim().is_empty();
                if ui.add_enabled(ok, egui::Button::new("Rename")).clicked() || (ok && r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter))) {
                    rename(&old, &new);
                    done = true;
                }
                if ui.button("Cancel").clicked() { done = true; }
            });
            renaming = if done { None } else { Some((old, new)) };
        }
        match renaming { Some(r) => ui.memory_mut(|m| m.data.insert_temp(id, r)), None => ui.memory_mut(|m| m.data.remove::<(String, String)>(id)) }
        // Keep this title's look.
        let name_id = ui.id().with("title-style-name");
        let mut name: String = ui.memory(|m| m.data.get_temp(name_id)).unwrap_or_default();
        ui.horizontal(|ui| {
            let r = ui.add(egui::TextEdit::singleline(&mut name).hint_text("Name for this style").desired_width(140.0));
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Name for the style to save"));
            let can = !name.trim().is_empty();
            if ui.add_enabled(can, egui::Button::new("Save this style")).on_hover_text("Keep this title's font, colours, edges, box and animation to use again").clicked() {
                add(&name, look_of(&title));
                name.clear();
            }
        });
        ui.memory_mut(|m| m.data.insert_temp(name_id, name));
        if let Some(look) = chosen { apply(editor, &ids, &look); }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_look_keeps_the_style_and_leaves_the_words() {
        let title = json!({"text": "Hello", "words": [{"text": "Hello"}], "fontName": "Avenir-Heavy", "size": 0.1, "outline": {"red": 0.0, "green": 0.0, "blue": 0.0, "alpha": 1.0}});
        let look = look_of(&title);
        assert_eq!(look["fontName"], "Avenir-Heavy");
        assert!(look.get("text").is_none() && look.get("words").is_none());
    }

    #[test]
    fn applying_a_look_without_an_outline_turns_the_old_one_off() {
        let changes = changes_for(&json!({"fontName": "Georgia", "size": 0.05}));
        assert_eq!(changes["fontName"], "Georgia");
        assert!(changes["outline"].is_null() && changes["shadow"].is_null());
        assert!(changes.get("size").is_some() && changes.get("text").is_none());
    }

    #[test]
    fn a_style_goes_on_several_titles_in_one_undo_step_and_keeps_their_words() {
        let mut p = editor_core::Project::new("T");
        let a = looks::add_title(&mut p, editor_core::Time::ZERO).unwrap();
        let b = looks::add_title(&mut p, editor_core::Time::seconds(20.0)).unwrap();
        let mut e = crate::editor::Editor::new(std::env::temp_dir().join(format!("destinova-ts-{}", Id::new())), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        for (id, text) in [(a, "First"), (b, "Second")] {
            let mut t = e.project().clip(id).unwrap().title.clone().unwrap();
            t["text"] = json!(text);
            t["outline"] = json!({"red": 1.0, "green": 0.0, "blue": 0.0, "alpha": 1.0});
            e.edit("Words", |p| looks::set_title(p, id, &t));
        }
        let style = built_in().into_iter().next().expect("ready-made styles");
        apply(&mut e, &[a, b], &style.look);
        for (id, text) in [(a, "First"), (b, "Second")] {
            let t = e.project().clip(id).unwrap().title.clone().unwrap();
            assert_eq!(t["text"], text);
            assert_eq!(t["fontName"], style.look["fontName"]);
        }
        assert!(e.project().problems().is_empty());
        e.undo();
        for id in [a, b] {
            let t = e.project().clip(id).unwrap().title.clone().unwrap();
            assert!(t.get("outline").is_some_and(|o| !o.is_null()), "the undo brought the old look back");
        }
    }

    #[test]
    fn saved_styles_keep_names_replace_on_a_repeat_rename_and_delete() {
        add("Mine", json!({"size": 0.2}));
        add("Mine", json!({"size": 0.3}));
        add("Other", json!({}));
        add("   ", json!({}));
        let l = list();
        assert_eq!(l.iter().filter(|s| s.name == "Mine").count(), 1);
        assert_eq!(l.iter().find(|s| s.name == "Mine").unwrap().look["size"], 0.3);
        assert!(!rename("Mine", "Other"), "a taken name is refused");
        assert!(rename("Mine", "Renamed"));
        remove("Other");
        remove("Renamed");
        assert!(list().iter().all(|s| s.name != "Renamed" && s.name != "Other"));
    }

    #[test]
    fn there_are_ready_made_styles_with_names() {
        let b = built_in();
        assert!(b.len() >= 10);
        assert!(b.iter().all(|s| !s.name.is_empty() && s.look.get("fontName").is_some()));
        let mut names: Vec<&str> = b.iter().map(|s| s.name.as_str()).collect();
        names.sort();
        names.dedup();
        assert_eq!(names.len(), b.len());
    }
}
