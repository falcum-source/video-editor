//! Graphic styles: the look of a shape (fill or gradient, outline and its width, shadow, corner radius) kept under a
//! name and put on the chosen shape (or all the shapes) of the selected graphic in one undo step. A few ready-made
//! ones; your own are kept in `graphic-styles.json` next to the preferences. The same flow as title styles.

use super::{icons, theme};
use crate::editor::Editor;
use editor_core::graphics::{GraphicGradient, GraphicParameter, GraphicShadow, GraphicShape, ShapeKind};
use editor_core::keyframes::Animatable;
use editor_core::{Id, Rgba};
use egui::RichText;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Mutex;

/// A saved look of a shape. What is None is off.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GraphicStyle {
    pub name: String,
    pub fill: Option<Rgba>,
    pub gradient: Option<GraphicGradient>,
    pub stroke: Option<Rgba>,
    /// The outline's width (a share of the frame's height) and a rounded rectangle's corner (of its shorter side).
    pub stroke_width: Option<f64>,
    pub corner_radius: Option<f64>,
    pub shadow: Option<GraphicShadow>,
}

/// The look a shape has now.
pub fn capture(name: &str, shape: &GraphicShape) -> GraphicStyle {
    let number = |p: GraphicParameter| shape.parameters.get(p.key()).map(|a| a.value);
    GraphicStyle {
        name: name.to_string(), fill: shape.fill, gradient: shape.gradient.clone(), stroke: shape.stroke,
        stroke_width: number(GraphicParameter::StrokeWidth),
        corner_radius: (shape.kind == ShapeKind::RoundedRectangle).then(|| number(GraphicParameter::CornerRadius)).flatten(),
        shadow: shape.shadow,
    }
}

/// Puts a look on a shape: what it can't have (a fill on a line, a corner on an ellipse) is left out; its place, size,
/// rotation, reveal and opacity stay, and so does any keyframe on them.
pub fn apply_to_shape(shape: &mut GraphicShape, style: &GraphicStyle) {
    if !shape.kind.is_open() {
        shape.fill = style.fill;
        shape.gradient = style.gradient.clone();
    }
    shape.stroke = style.stroke;
    shape.shadow = style.shadow;
    if let (Some(_), Some(w)) = (style.stroke, style.stroke_width) {
        shape.parameters.insert(GraphicParameter::StrokeWidth.key().into(), Animatable::constant(GraphicParameter::StrokeWidth.clamp(w)));
    }
    if let (ShapeKind::RoundedRectangle, Some(r)) = (shape.kind, style.corner_radius) {
        shape.parameters.insert(GraphicParameter::CornerRadius.key().into(), Animatable::constant(GraphicParameter::CornerRadius.clamp(r)));
    }
}

fn plain(name: &str) -> GraphicStyle {
    GraphicStyle { name: name.into(), fill: None, gradient: None, stroke: None, stroke_width: None, corner_radius: None, shadow: None }
}

/// The ready-made looks.
pub fn built_in() -> Vec<GraphicStyle> {
    let c = Rgba::new;
    vec![
        GraphicStyle { fill: Some(c(0.2, 0.55, 0.95, 1.0)), ..plain("Solid blue") },
        GraphicStyle { stroke: Some(Rgba::WHITE), stroke_width: Some(0.006), ..plain("Outline") },
        GraphicStyle { fill: Some(Rgba::WHITE), corner_radius: Some(0.2), shadow: Some(GraphicShadow::default()), ..plain("Soft card") },
        GraphicStyle { gradient: Some(GraphicGradient { colors: vec![c(0.2, 0.55, 0.95, 1.0), c(0.65, 0.3, 0.95, 1.0)], angle: 0.0, radial: false }),
                       corner_radius: Some(0.15), ..plain("Gradient") },
        GraphicStyle { stroke: Some(c(0.2, 0.95, 0.95, 1.0)), stroke_width: Some(0.008),
                       shadow: Some(GraphicShadow { color: c(0.2, 0.95, 0.95, 0.9), radius: 0.03, offset_x: 0.0, offset_y: 0.0 }), ..plain("Neon") },
        GraphicStyle { fill: Some(c(0.0, 0.0, 0.0, 0.6)), stroke: Some(c(1.0, 1.0, 1.0, 0.25)), stroke_width: Some(0.003), corner_radius: Some(0.12), ..plain("Dark glass") },
    ]
}

// MARK: Kept styles

#[derive(Serialize, Deserialize, Default)]
struct File { styles: Vec<GraphicStyle> }

static STORE: Mutex<Option<Vec<GraphicStyle>>> = Mutex::new(None);

fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("graphic-styles.json")) }

fn with_store<T>(f: impl FnOnce(&mut Vec<GraphicStyle>) -> T) -> T {
    let mut guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(|| {
        if cfg!(test) { return vec![]; }
        file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str::<File>(&t).ok()).map(|f| f.styles).unwrap_or_default()
    }))
}

fn save(styles: &[GraphicStyle]) {
    if cfg!(test) { return; }
    let Some(path) = file() else { return };
    let Ok(text) = serde_json::to_string_pretty(&File { styles: styles.to_vec() }) else { return };
    if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
    let temp = path.with_extension("json.tmp");
    if std::fs::write(&temp, text).is_ok() { let _ = std::fs::rename(temp, path); }
}

pub fn list() -> Vec<GraphicStyle> { with_store(|s| s.clone()) }

/// Keeps a style under its name; one of the same name is replaced.
pub fn add(style: GraphicStyle) {
    let name = style.name.trim().to_string();
    if name.is_empty() { return; }
    with_store(|s| {
        let style = GraphicStyle { name: name.clone(), ..style };
        match s.iter().position(|x| x.name == name) { Some(i) => s[i] = style, None => s.push(style) }
        save(s);
    });
}

pub fn remove(name: &str) { with_store(|s| { s.retain(|x| x.name != name); save(s); }); }

/// A new name; refused (false) when empty or taken by another style.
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

// MARK: The section of the graphic card

/// One undo step: the style on the chosen shape of the graphic, or on all its shapes.
pub fn apply(editor: &mut Editor, clip: Id, chosen: usize, all: bool, style: &GraphicStyle) {
    super::graphics_inspector::change(editor, "Graphic style", clip, |c| {
        for (i, shape) in c.shapes.iter_mut().enumerate() {
            if all || i == chosen { apply_to_shape(shape, style); }
        }
    });
}

/// "Styles": click one to put it on the chosen shape (or all shapes); "Save this style" keeps the chosen shape's look.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: Id, chosen: usize, shape: &GraphicShape) {
    egui::CollapsingHeader::new("Styles").id_salt(("graphic-styles", clip)).default_open(super::demo_scene::scene_is("graphic-styles")).show(ui, |ui| {
        let all_id = ui.id().with("graphic-style-all");
        let mut all: bool = ui.memory(|m| m.data.get_temp(all_id)).unwrap_or(false);
        ui.checkbox(&mut all, "On all the shapes of the graphic").on_hover_text("Off: only the chosen shape");
        ui.memory_mut(|m| m.data.insert_temp(all_id, all));
        let mut picked: Option<GraphicStyle> = None;
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(4.0, 4.0);
            for s in built_in() {
                let r = ui.add(egui::Button::new(RichText::new(&s.name).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, 24.0)));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Graphic style {}", s.name)));
                if r.on_hover_text("A ready-made style: place, size and animation stay").clicked() { picked = Some(s); }
            }
        });
        let mine = list();
        ui.label(RichText::new(format!("My styles ({})", mine.len())).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        let rename_id = ui.id().with("graphic-style-rename");
        let mut renaming: Option<(String, String)> = ui.memory(|m| m.data.get_temp(rename_id));
        ui.horizontal_wrapped(|ui| {
            ui.spacing_mut().item_spacing = egui::vec2(4.0, 4.0);
            for s in &mine {
                let r = ui.add(egui::Button::new(RichText::new(&s.name).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, 24.0)));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("My graphic style {}", s.name)));
                let r = r.on_hover_text("Your style; right-click to rename or delete it");
                if r.clicked() { picked = Some(s.clone()); }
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
        match renaming { Some(r) => ui.memory_mut(|m| m.data.insert_temp(rename_id, r)), None => ui.memory_mut(|m| m.data.remove::<(String, String)>(rename_id)) }
        let name_id = ui.id().with("graphic-style-name");
        let mut name: String = ui.memory(|m| m.data.get_temp(name_id)).unwrap_or_default();
        ui.horizontal(|ui| {
            let r = ui.add(egui::TextEdit::singleline(&mut name).hint_text("Name for this style").desired_width(140.0));
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Name for the style to save"));
            let can = !name.trim().is_empty();
            if ui.add_enabled(can, egui::Button::new("Save this style")).on_hover_text("Keep the chosen shape's fill, outline, shadow and corner to use again").clicked() {
                add(capture(&name, shape));
                name.clear();
            }
        });
        ui.memory_mut(|m| m.data.insert_temp(name_id, name));
        if let Some(style) = picked { apply(editor, clip, chosen, all, &style); }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::GraphicContent;

    fn shape(kind: ShapeKind) -> GraphicShape { GraphicContent::shape(kind, Some(Rgba::WHITE)).shapes.remove(0) }

    #[test]
    fn a_style_keeps_the_look_and_leaves_place_and_size() {
        let mut a = shape(ShapeKind::RoundedRectangle);
        a.parameters.insert("x".into(), Animatable::constant(0.25));
        let neon = built_in().into_iter().find(|s| s.name == "Neon").unwrap();
        apply_to_shape(&mut a, &neon);
        assert_eq!(a.stroke, neon.stroke);
        assert_eq!(a.shadow, neon.shadow);
        assert_eq!(a.fill, None, "neon has no fill");
        assert_eq!(a.parameters["x"].value, 0.25);
        assert_eq!(a.parameters["strokeWidth"].value, 0.008);
    }

    #[test]
    fn a_line_takes_no_fill_and_an_ellipse_no_corner() {
        let mut line = shape(ShapeKind::Line);
        let card = built_in().into_iter().find(|s| s.name == "Soft card").unwrap();
        let before = line.fill;
        apply_to_shape(&mut line, &card);
        assert_eq!(line.fill, before);
        let mut oval = shape(ShapeKind::Ellipse);
        apply_to_shape(&mut oval, &card);
        assert!(!oval.parameters.contains_key("cornerRadius"));
        assert_eq!(oval.fill, card.fill);
    }

    #[test]
    fn capture_and_apply_round_trip_and_survive_a_file() {
        let mut a = shape(ShapeKind::RoundedRectangle);
        let glass = built_in().into_iter().find(|s| s.name == "Dark glass").unwrap();
        apply_to_shape(&mut a, &glass);
        let saved = capture("Mine", &a);
        let text = serde_json::to_string(&saved).unwrap();
        let back: GraphicStyle = serde_json::from_str(&text).unwrap();
        assert_eq!(back, saved);
        let mut b = shape(ShapeKind::RoundedRectangle);
        apply_to_shape(&mut b, &back);
        assert_eq!((b.fill, b.stroke), (a.fill, a.stroke));
        assert_eq!(b.parameters["cornerRadius"].value, 0.12);
    }

    #[test]
    fn a_style_goes_on_the_chosen_shape_or_all_in_one_undo_step() {
        let mut p = editor_core::Project::new("G");
        let track = p.add_track(editor_core::TrackKind::Video);
        let clip = p.insert_graphic(&GraphicContent::shape(ShapeKind::Rectangle, Some(Rgba::WHITE)), None, None, track,
            editor_core::Time::ZERO, editor_core::Time::seconds(4.0), editor_core::PlaceMode::NearestFree).unwrap().id;
        let mut e = Editor::new(std::env::temp_dir().join(format!("destinova-gs-{}", Id::new())), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let first = built_in().into_iter().next().unwrap();
        apply(&mut e, clip, 0, false, &first);
        assert_eq!(e.project().clip(clip).unwrap().graphic.as_ref().unwrap().shapes[0].fill, first.fill);
        assert!(e.project().problems().is_empty());
        e.undo();
        assert_eq!(e.project().clip(clip).unwrap().graphic.as_ref().unwrap().shapes[0].fill, Some(Rgba::WHITE));
    }

    #[test]
    fn saved_styles_keep_names_replace_rename_and_delete() {
        add(GraphicStyle { fill: Some(Rgba::WHITE), ..plain("Mine") });
        add(GraphicStyle { fill: None, ..plain("Mine") });
        add(plain("Other"));
        add(plain("  "));
        assert_eq!(list().iter().filter(|s| s.name == "Mine").count(), 1);
        assert_eq!(list().iter().find(|s| s.name == "Mine").unwrap().fill, None);
        assert!(!rename("Mine", "Other"));
        assert!(rename("Mine", "Renamed"));
        remove("Other");
        remove("Renamed");
        assert!(list().is_empty());
    }

    #[test]
    fn the_ready_made_styles_have_unique_names() {
        let b = built_in();
        let mut names: Vec<&str> = b.iter().map(|s| s.name.as_str()).collect();
        names.sort();
        names.dedup();
        assert_eq!(names.len(), b.len());
        assert!(b.len() >= 5);
    }
}
