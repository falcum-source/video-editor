//! The Title card of Effect Controls, for a title clip: its words (several lines), font, size, colour, alignment,
//! the box behind it and how it comes in and goes out, as the iPad's title editor (TitleInspector.swift) and
//! TitleContent in Looks.swift. Typing is one undo step from the first key to leaving the box; so is picking a colour.

use super::inspector::param;
use super::{icons, theme};
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::{Clip, Id, Project, Time};
use egui::{Color32, RichText};
use serde_json::{json, Value};

/// A title edit that goes on over several frames (typing, a colour picker), and the words being typed.
#[derive(Default)]
pub struct TitleState {
    clip: Option<Id>,
    text: String,
    text_id: Option<egui::Id>,
    /// The undo step's name while one is open.
    pending: Option<&'static str>,
}

impl TitleState {
    /// Closes the open undo step once the keyboard and the mouse are done with it.
    pub fn settle(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(name) = self.pending else { return };
        let typing = self.text_id.is_some_and(|id| ctx.memory(|m| m.has_focus(id)));
        let pressing = ctx.input(|i| i.pointer.any_down());
        if !editor.is_dragging() {
            self.pending = None;
        } else if !typing && !pressing {
            editor.end_drag(name);
            self.pending = None;
        }
    }

    /// A change that belongs to the open step `name` (opening it first).
    fn live(&mut self, editor: &mut Editor, name: &'static str, clip: Id, content: Value) {
        if self.pending != Some(name) {
            if let Some(old) = self.pending.take() { editor.end_drag(old); }
            editor.begin_drag();
            self.pending = Some(name);
        }
        let _ = editor.drag_update(|p| looks::set_title(p, clip, &content));
    }
}

/// The title's content with one key changed, for a slider's change.
fn set_key(p: &mut Project, clip: Id, key: &str, value: Value) -> Result<(), editor_core::EditError> {
    let mut content = p.clip(clip).and_then(|c| c.title.clone()).ok_or(editor_core::EditError::NoSuchClip)?;
    content[key] = value;
    looks::set_title(p, clip, &content)
}

/// The title's animation with one key changed.
fn set_animation(p: &mut Project, clip: Id, key: &str, value: Value) -> Result<(), editor_core::EditError> {
    let mut content = p.clip(clip).and_then(|c| c.title.clone()).ok_or(editor_core::EditError::NoSuchClip)?;
    let mut animation = looks::title_animation(&content);
    animation[key] = value;
    content["animation"] = animation;
    looks::set_title(p, clip, &content)
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, state: &mut TitleState) {
    let Some(content) = clip.title.clone() else { return };
    let id = clip.id;
    let locked = editor.project().locate(id).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    let words = content.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string();

    // The words: kept as typed while the box has the keyboard, else as the project has them.
    let typing = state.text_id.is_some_and(|tid| ui.ctx().memory(|m| m.has_focus(tid)));
    if state.clip != Some(id) || !typing { state.text = words.clone(); state.clip = Some(id); }
    ui.label(RichText::new("Text").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    let r = ui.add_enabled(!locked, egui::TextEdit::multiline(&mut state.text).desired_rows(3).desired_width(f32::INFINITY)
        .hint_text("Type the title"));
    state.text_id = Some(r.id);
    r.widget_info(|| egui::WidgetInfo::text_edit(!locked, state.text.clone(), "", "Title text"));
    if r.changed() && state.text != words {
        let mut next = content.clone();
        next["text"] = json!(state.text);
        state.live(editor, "Edit title", id, next);
    }
    ui.add_space(4.0);

    egui::Grid::new(("title-style", id)).num_columns(2).spacing([8.0, 4.0]).show(ui, |ui| {
        // Font.
        ui.label("Font");
        let font = content.get("fontName").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let shown = looks::TITLE_FONTS.iter().find(|f| f.1 == font).map(|f| f.0.to_string())
            .unwrap_or_else(|| format!("{} (iPad)", font.replace('-', " ")));
        let mut chosen = font.clone();
        let combo = egui::ComboBox::from_id_salt(("title-font", id)).selected_text(shown).width(ui.available_width().min(170.0))
            .show_ui(ui, |ui| {
                for (name, postscript) in looks::TITLE_FONTS {
                    ui.selectable_value(&mut chosen, postscript.to_string(), name);
                }
            });
        combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, !locked, "Title font"));
        if chosen != font { set(editor, "Title font", id, &content, "fontName", json!(chosen)); }
        ui.end_row();

        // Alignment.
        ui.label("Align");
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 2.0;
            let now = content.get("alignment").and_then(|v| v.as_str()).unwrap_or("center").to_string();
            for (value, word) in [("leading", "Left"), ("center", "Centre"), ("trailing", "Right")] {
                let on = now == value;
                let b = ui.add_enabled(!locked, egui::Button::new(word).selected(on).min_size(egui::vec2(0.0, theme::CONTROL)));
                b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, !locked, on, format!("Align {word}")));
                if b.clicked() && !on { set(editor, "Title alignment", id, &content, "alignment", json!(value)); }
            }
        });
        ui.end_row();

        // Colour of the letters.
        ui.label("Colour");
        if let Some(c) = colour_button(ui, looks::rgba(&content, "color"), "Text colour", !locked) {
            let mut next = content.clone();
            next["color"] = looks::rgba_value(c);
            state.live(editor, "Title colour", id, next);
        }
        ui.end_row();

        // The box behind it: on (black, as on the iPad) or off (clear), and its colour.
        ui.label("Background");
        ui.horizontal(|ui| {
            let background = looks::rgba(&content, "background");
            let mut on = background[3] > 0.0;
            let r = ui.add_enabled(!locked, egui::Checkbox::without_text(&mut on));
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, !locked, on, "Background behind the title"));
            if r.on_hover_text("A box behind the words").changed() {
                let mut next = content.clone();
                next["background"] = looks::rgba_value(if on { [0.0, 0.0, 0.0, 1.0] } else { [0.0, 0.0, 0.0, 0.0] });
                if on && next.get("backgroundStyle").and_then(|v| v.as_str()) == Some("none") { next["backgroundStyle"] = json!("box"); }
                editor.edit("Title background", |p| looks::set_title(p, id, &next));
            }
            if on {
                if let Some(c) = colour_button(ui, background, "Background colour", !locked) {
                    let mut next = content.clone();
                    next["background"] = looks::rgba_value(c);
                    state.live(editor, "Title background", id, next);
                }
            }
        });
        ui.end_row();

        // The outline round the letters, and the soft shadow under them: each on (with a colour) or off.
        for (key, label, tip, default) in [("outline", "Outline", "A line round the letters", [0.0, 0.0, 0.0, 1.0]),
                                           ("shadow", "Shadow", "A soft shadow under the letters", [0.0, 0.0, 0.0, 0.6])] {
            ui.label(label);
            ui.horizontal(|ui| {
                let now = content.get(key).filter(|v| v.is_object()).map(|_| looks::rgba(&content, key));
                let mut on = now.is_some();
                let r = ui.add_enabled(!locked, egui::Checkbox::without_text(&mut on));
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, !locked, on, label));
                if r.on_hover_text(tip).changed() {
                    let mut next = content.clone();
                    // "Off" is null: what is left out of the content keeps the clip's own.
                    next[key] = if on { looks::rgba_value(default) } else { Value::Null };
                    editor.edit(&format!("Title {}", label.to_lowercase()), |p| looks::set_title(p, id, &next));
                }
                if let Some(colour) = now {
                    if let Some(c) = colour_button(ui, colour, &format!("{label} colour"), !locked) {
                        let mut next = content.clone();
                        next[key] = looks::rgba_value(c);
                        state.live(editor, if key == "outline" { "Title outline" } else { "Title shadow" }, id, next);
                    }
                }
            });
            ui.end_row();
        }
    });
    ui.add_space(4.0);

    // Size: the letters' height as a share of the frame's.
    let size = content.get("size").and_then(|v| v.as_f64()).unwrap_or(0.08);
    param(ui, editor, "Size", size * 100.0, 1.0..=100.0, 8.0, |v| format!("{v:.0}%"),
        move |p, v| set_key(p, id, "size", json!(v / 100.0)), None);

    // The outline's width and the shadow's blur and offset, while they are on.
    let number = |key: &str, default: f64| content.get(key).and_then(|v| v.as_f64()).unwrap_or(default);
    if content.get("outline").is_some_and(|v| v.is_object()) {
        param(ui, editor, "Outline width", number("outlineWidth", 0.08) * 100.0, 0.0..=50.0, 8.0, |v| format!("{v:.0}%"),
            move |p, v| set_key(p, id, "outlineWidth", json!(v / 100.0)), None);
    }
    if content.get("shadow").is_some_and(|v| v.is_object()) {
        param(ui, editor, "Shadow blur", number("shadowRadius", 0.15) * 100.0, 0.0..=100.0, 15.0, |v| format!("{v:.0}%"),
            move |p, v| set_key(p, id, "shadowRadius", json!(v / 100.0)), None);
        param(ui, editor, "Shadow across", number("shadowOffsetX", 0.0) * 100.0, -30.0..=30.0, 0.0, |v| format!("{v:.0}%"),
            move |p, v| set_key(p, id, "shadowOffsetX", json!(v / 100.0)), None);
        param(ui, editor, "Shadow down", number("shadowOffsetY", 0.06) * 100.0, -30.0..=30.0, 6.0, |v| format!("{v:.0}%"),
            move |p, v| set_key(p, id, "shadowOffsetY", json!(v / 100.0)), None);
    }

    // How it comes in and goes out.
    let animation = looks::title_animation(&content);
    ui.add_space(2.0);
    egui::Grid::new(("title-animation", id)).num_columns(2).spacing([8.0, 4.0]).show(ui, |ui| {
        for (key, word, styles) in [("inStyle", "In", &looks::IN_STYLES[..]), ("outStyle", "Out", &looks::OUT_STYLES[..])] {
            ui.label(word);
            let now = animation.get(key).and_then(|v| v.as_str()).unwrap_or("none").to_string();
            let shown = styles.iter().find(|s| s.0 == now).map_or(now.as_str(), |s| s.1).to_string();
            let mut chosen = now.clone();
            let combo = egui::ComboBox::from_id_salt(("title", key, id)).selected_text(shown).width(ui.available_width().min(170.0))
                .show_ui(ui, |ui| { for (raw, name) in styles { ui.selectable_value(&mut chosen, raw.to_string(), *name); } });
            let label = if key == "inStyle" { "How the title comes in" } else { "How the title goes out" };
            combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, !locked, label));
            if chosen != now {
                let mut next = content.clone();
                let mut a = animation.clone();
                a[key] = json!(chosen);
                next["animation"] = a;
                editor.edit("Title animation", |p| looks::set_title(p, id, &next));
            }
            ui.end_row();
        }
    });
    let seconds = |k: &str| animation.get(k).and_then(|v| v.as_i64()).map_or(0.0, |f| Time(f).as_seconds());
    if animation.get("inStyle").and_then(|v| v.as_str()) != Some("none") {
        param(ui, editor, "In time", seconds("inDuration"), 0.0..=3.0, looks::IN_DURATION, |v| format!("{v:.2} s"),
            move |p, v| set_animation(p, id, "inDuration", json!(Time::seconds(v))), None);
    }
    if animation.get("outStyle").and_then(|v| v.as_str()) != Some("none") {
        param(ui, editor, "Out time", seconds("outDuration"), 0.0..=3.0, looks::OUT_DURATION, |v| format!("{v:.2} s"),
            move |p, v| set_animation(p, id, "outDuration", json!(Time::seconds(v))), None);
    }
    super::title_motion::ui(ui, editor, clip, locked);
    super::title_styles::ui(ui, editor, clip, locked);
    if locked {
        ui.label(RichText::new(format!("{}  The track is locked.", icons::LOCK)).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
}

/// One change of one key, as its own undo step.
fn set(editor: &mut Editor, name: &str, id: Id, content: &Value, key: &str, value: Value) {
    let mut next = content.clone();
    next[key] = value;
    editor.edit(name, |p| looks::set_title(p, id, &next));
}

/// A colour swatch that opens a picker; gives the new colour (0…1 each) while it changes.
fn colour_button(ui: &mut egui::Ui, [r, g, b, a]: [f64; 4], label: &str, enabled: bool) -> Option<[f64; 4]> {
    let byte = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    let mut colour = Color32::from_rgba_unmultiplied(byte(r), byte(g), byte(b), byte(a));
    let before = colour;
    let resp = ui.add_enabled_ui(enabled, |ui| {
        egui::color_picker::color_edit_button_srgba(ui, &mut colour, egui::color_picker::Alpha::OnlyBlend)
    }).inner;
    resp.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ColorButton, enabled, label));
    resp.on_hover_text(label);
    if colour == before { return None; }
    let [r, g, b, a] = colour.to_srgba_unmultiplied();
    let f = |v: u8| v as f64 / 255.0;
    Some([f(r), f(g), f(b), f(a)])
}
