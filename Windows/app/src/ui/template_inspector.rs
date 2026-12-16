//! A placed template stays a template (Premiere's Essential Graphics): each of its clips is tagged with the template,
//! its part and the settings it was made with (in the title's `"template"` field, kept in the project file; the iPad
//! keeps it as an unknown field). Selecting any of them shows a Template card at the top of Effect Controls: its words,
//! its two colours, the font, its size and place, how fast it comes in and goes out, and whether its boxes and
//! backgrounds show. A change makes the parts again from the template with the new settings, in place, as one undo
//! step; the clips keep their place, length, tracks and links.

use super::{theme, widgets};
use crate::editor::{looks, Editor};
use editor_core::templates::{GraphicTemplate, TemplateOptions};
use editor_core::{Clip, EditError, Id, Project, Rgba, Time};
use egui::{Color32, RichText};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const KEY: &str = "template";

/// A change to a placed template's settings.
type Change = Box<dyn FnOnce(&mut TemplateTag, &mut TemplateOptions)>;
/// A slider: its name, value, range, how its value reads, and what it sets.
type Slider = (&'static str, f64, std::ops::RangeInclusive<f64>, fn(f64) -> String, fn(&mut TemplateTag, f64));

/// What a template's clips remember: which template, and the settings it was made with.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TemplateTag {
    pub id: String,
    /// The template's clips share this; `part` is their order, lowest first.
    pub group: Id,
    pub part: usize,
    pub options: Value,
    /// Its size (1: as designed) and how far it is moved, in frame widths and heights.
    pub scale: f64,
    pub dx: f64,
    pub dy: f64,
    /// How fast it comes in and goes out (1: as designed; 2: twice as fast).
    pub speed: f64,
    /// Its boxes, bars and backgrounds show (off: only its words).
    pub boxes: bool,
}

impl Default for TemplateTag {
    fn default() -> Self {
        TemplateTag { id: String::new(), group: Id::new(), part: 0, options: Value::Null, scale: 1.0, dx: 0.0, dy: 0.0, speed: 1.0, boxes: true }
    }
}

impl TemplateTag {
    pub fn template(&self) -> Option<GraphicTemplate> { GraphicTemplate::ALL.iter().copied().find(|t| t.raw() == self.id) }
    pub fn options(&self) -> TemplateOptions {
        self.template().map_or_else(TemplateOptions::default, |t| {
            serde_json::from_value(self.options.clone()).unwrap_or_else(|_| TemplateOptions::defaults(t))
        })
    }
    pub fn of(clip: &Clip) -> Option<TemplateTag> {
        serde_json::from_value(clip.title.as_ref()?.get(KEY)?.clone()).ok().filter(|t: &TemplateTag| t.template().is_some())
    }
}

/// Tags a template's clips just placed (lowest part first) with what made them.
pub fn tag(p: &mut Project, clips: &[Id], template: GraphicTemplate, options: &TemplateOptions) {
    let group = Id::new();
    for (part, id) in clips.iter().enumerate() {
        let tag = TemplateTag { id: template.raw().into(), group, part, options: serde_json::to_value(options).unwrap_or(Value::Null), ..Default::default() };
        if let Some((t, c)) = p.locate(*id) {
            if let Some(title) = p.tracks[t].clips[c].title.as_mut() { title[KEY] = serde_json::to_value(&tag).unwrap_or(Value::Null); }
        }
    }
}

/// The clips of a template's group, in part order.
pub fn members(p: &Project, group: Id) -> Vec<(Id, TemplateTag)> {
    let mut out: Vec<(Id, TemplateTag)> = p.tracks.iter().flat_map(|t| &t.clips)
        .filter_map(|c| TemplateTag::of(c).filter(|tg| tg.group == group).map(|tg| (c.id, tg))).collect();
    out.sort_by_key(|m| m.1.part);
    out
}

/// A shape's or title's moves, made faster or slower: keyframes in the first half of the clip squeezed towards its
/// start, those in the second half towards its end.
fn retime(t: Time, length: Time, speed: f64) -> Time {
    let half = Time(length.0 / 2);
    if t <= half { Time((t.0 as f64 / speed) as i64).min(half) } else { length - Time(((length - t).0 as f64 / speed) as i64).min(half) }
}

/// Makes a template's clips again with new settings (`change` edits the tag), in place. Refused when the template now
/// has another number of parts than clips (a field emptied that leaves a part out): then words are kept as they were.
pub fn update(p: &mut Project, group: Id, change: impl FnOnce(&mut TemplateTag, &mut TemplateOptions)) -> Result<(), EditError> {
    let parts_now = members(p, group);
    let first = parts_now.first().ok_or(EditError::NoSuchClip)?;
    let mut tag = first.1.clone();
    let template = tag.template().ok_or(EditError::NoSuchClip)?;
    let mut options = tag.options();
    change(&mut tag, &mut options);
    tag.scale = if tag.scale.is_finite() { tag.scale.clamp(0.25, 4.0) } else { 1.0 };
    tag.speed = if tag.speed.is_finite() { tag.speed.clamp(0.25, 4.0) } else { 1.0 };
    tag.dx = if tag.dx.is_finite() { tag.dx.clamp(-1.0, 1.0) } else { 0.0 };
    tag.dy = if tag.dy.is_finite() { tag.dy.clamp(-1.0, 1.0) } else { 0.0 };
    tag.options = serde_json::to_value(&options).map_err(|_| EditError::OutOfRange)?;
    let length = p.clip(first.0).ok_or(EditError::NoSuchClip)?.duration;
    let aspect = p.settings.width as f64 / p.settings.height.max(1) as f64;
    let parts = template.parts(&options, aspect, Some(length));
    if parts.len() != parts_now.len() { return Err(EditError::OutOfRange); }
    for ((id, old), part) in parts_now.iter().zip(parts) {
        let (t, c) = p.locate(*id).ok_or(EditError::NoSuchClip)?;
        if p.tracks[t].locked { return Err(EditError::TrackLocked); }
        let mut title = part.title.clamped();
        if (tag.speed - 1.0).abs() > 1e-6 {
            title.animation.in_duration = Time((title.animation.in_duration.0 as f64 / tag.speed) as i64);
            title.animation.out_duration = Time((title.animation.out_duration.0 as f64 / tag.speed) as i64);
        }
        let mut graphic = part.graphic.as_ref().map(|g| g.clamped());
        if let Some(g) = graphic.as_mut() {
            if !tag.boxes { g.shapes.clear(); }
            for s in g.shapes.iter_mut() {
                for a in s.parameters.values_mut() { for k in a.keyframes.iter_mut() { k.time = retime(k.time, length, tag.speed); } }
            }
        }
        let mut tr = part.transform;
        tr.x = tr.x * tag.scale + tag.dx;
        tr.y = tr.y * tag.scale + tag.dy;
        tr.scale *= tag.scale;
        let mut value = title.to_value();
        value[KEY] = serde_json::to_value(TemplateTag { part: old.part, ..tag.clone() }).map_err(|_| EditError::OutOfRange)?;
        let clip = &mut p.tracks[t].clips[c];
        clip.title = Some(value);
        clip.graphic = graphic.filter(|g| !g.shapes.is_empty() || g.counter.is_some());
        clip.transform = tr;
    }
    Ok(())
}

fn colour(c: Rgba) -> Color32 {
    let b = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    Color32::from_rgba_unmultiplied(b(c.red), b(c.green), b(c.blue), b(c.alpha))
}

fn rgba(c: Color32) -> Rgba {
    let [r, g, b, a] = c.to_srgba_unmultiplied();
    Rgba::new(r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0, a as f64 / 255.0)
}

/// Words being typed in one field, kept until the field is left (one undo step).
#[derive(Default)]
pub struct TemplateEditing {
    typing: Option<(Id, String, String)>,
    /// A slider dragged: the undo step it keeps open.
    dragging: bool,
}

/// The Template card, when the selected clip is part of a placed template. Gives whether it was shown.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, state: &mut TemplateEditing) -> bool {
    let Some(tag) = TemplateTag::of(clip) else { return false };
    let Some(template) = tag.template() else { return false };
    let group = tag.group;
    let options = tag.options();
    let mut change: Option<Change> = None;
    let mut live = false;
    super::inspector::fold(ui, "Template", true, |ui| {
        ui.label(RichText::new(template.title()).font(theme::bold(theme::TEXT_SIZE + 1.0)).color(Color32::WHITE));
        ui.label(RichText::new("Edit its words and look here; every part of it changes together.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        ui.add_space(4.0);
        for field in template.fields() {
            let now = options.field(field.id).unwrap_or("").to_string();
            let mine = state.typing.as_ref().is_some_and(|(g, f, _)| *g == group && f == field.id);
            let mut text = if mine { state.typing.as_ref().map(|t| t.2.clone()).unwrap_or_default() } else { now.clone() };
            ui.label(RichText::new(field.title).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            let edit = if field.multiline { egui::TextEdit::multiline(&mut text).desired_rows(2) } else { egui::TextEdit::singleline(&mut text) };
            let r = ui.add(edit.desired_width(f32::INFINITY).id_salt(("template-field", group, field.id)));
            r.widget_info(|| egui::WidgetInfo::text_edit(true, text.clone(), "", field.title));
            if r.has_focus() || r.changed() { state.typing = Some((group, field.id.to_string(), text.clone())); }
            let leave = r.lost_focus() || (!field.multiline && r.has_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)));
            if leave && (mine || r.changed()) {
                let typed = state.typing.take().map(|t| t.2).unwrap_or(text);
                if typed != now {
                    let id = field.id;
                    change = Some(Box::new(move |_, o| o.set_field(id, &typed)));
                }
            }
        }
        ui.add_space(4.0);
        egui::Grid::new(("template-look", group)).num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
            ui.label("Colours");
            ui.horizontal(|ui| {
                let mut a = colour(options.accent);
                if ui.color_edit_button_srgba(&mut a).on_hover_text("The accent colour").changed() {
                    let c = rgba(a);
                    change = Some(Box::new(move |_, o| o.accent = c));
                }
                let mut b = colour(options.secondary.unwrap_or(template.default_secondary()));
                if ui.color_edit_button_srgba(&mut b).on_hover_text("The second colour (boxes and bars)").changed() {
                    let c = rgba(b);
                    change = Some(Box::new(move |_, o| o.secondary = Some(c)));
                }
            });
            ui.end_row();
            ui.label("Font");
            let shown = looks::TITLE_FONTS.iter().find(|f| f.1 == options.font_name).map_or(options.font_name.as_str(), |f| f.0).to_string();
            let mut font = options.font_name.clone();
            egui::ComboBox::from_id_salt(("template-font", group)).selected_text(shown).show_ui(ui, |ui| {
                ui.selectable_value(&mut font, "AvenirNext-Heavy".to_string(), "Heavy (the template's own)");
                for (name, post) in looks::TITLE_FONTS { ui.selectable_value(&mut font, post.to_string(), name); }
            });
            if font != options.font_name { change = Some(Box::new(move |_, o| o.font_name = font)); }
            ui.end_row();
            let mut boxes = tag.boxes;
            ui.label("Boxes");
            if ui.checkbox(&mut boxes, "Boxes, bars and backgrounds").changed() { change = Some(Box::new(move |t, _| t.boxes = boxes)); }
            ui.end_row();
        });
        ui.add_space(2.0);
        let sliders: [Slider; 4] = [
            ("Size", tag.scale * 100.0, 25.0..=300.0, |v| format!("{v:.0}%"), |t, v| t.scale = v / 100.0),
            ("Across", tag.dx * 100.0, -50.0..=50.0, |v| format!("{v:+.0}%"), |t, v| t.dx = v / 100.0),
            ("Up and down", tag.dy * 100.0, -50.0..=50.0, |v| format!("{v:+.0}%"), |t, v| t.dy = v / 100.0),
            ("In and out speed", tag.speed * 100.0, 25.0..=400.0, |v| format!("{v:.0}%"), |t, v| t.speed = v / 100.0),
        ];
        for (name, value, range, show, set) in sliders {
            let mut v = value;
            ui.horizontal(|ui| {
                ui.label(name);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.label(RichText::new(show(v)).monospace().color(theme::ACCENT));
                    let r = ui.add(egui::Slider::new(&mut v, range).show_value(false));
                    r.widget_info(|| egui::WidgetInfo::slider(true, v, name));
                    if r.drag_started() { state.dragging = true; editor.begin_drag(); }
                    if r.changed() {
                        live = state.dragging;
                        change = Some(Box::new(move |t, _| set(t, v)));
                    }
                    if r.drag_stopped() && state.dragging { state.dragging = false; editor.end_drag(&format!("Template {}", name.to_lowercase())); }
                });
            });
        }
        if widgets::plain_button(ui, "Reset size and place", "Back to the template's own size, place and speed", true).clicked() {
            change = Some(Box::new(|t, _| { t.scale = 1.0; t.dx = 0.0; t.dy = 0.0; t.speed = 1.0; }));
        }
    });
    if let Some(change) = change {
        if live {
            let _ = editor.drag_update(|p| update(p, group, change));
        } else if !editor.edit("Edit template", |p| update(p, group, change)) {
            editor.show_message("That would leave out a part of the template; its words are kept as they were.");
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn placed(template: GraphicTemplate) -> (Project, Vec<Id>) {
        let mut p = Project::new("Templates");
        let options = TemplateOptions::defaults(template);
        let ids = p.add_template(template, Some(&options), Time::seconds(1.0), None, false).unwrap();
        tag(&mut p, &ids, template, &options);
        (p, ids)
    }

    #[test]
    fn placed_clips_remember_their_template() {
        let (p, ids) = placed(GraphicTemplate::LowerThird);
        let tags: Vec<TemplateTag> = ids.iter().map(|id| TemplateTag::of(p.clip(*id).unwrap()).unwrap()).collect();
        assert!(tags.iter().all(|t| t.id == "lowerThird" && t.group == tags[0].group));
        assert_eq!(tags.iter().map(|t| t.part).collect::<Vec<_>>(), (0..ids.len()).collect::<Vec<_>>());
        // Kept through saving.
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(members(&back, tags[0].group).len(), ids.len());
    }

    #[test]
    fn new_words_and_colours_make_the_parts_again_in_place() {
        let (mut p, ids) = placed(GraphicTemplate::LowerThird);
        let group = TemplateTag::of(p.clip(ids[0]).unwrap()).unwrap().group;
        let before: Vec<(Time, Time)> = ids.iter().map(|id| { let c = p.clip(*id).unwrap(); (c.start, c.duration) }).collect();
        update(&mut p, group, |_, o| { o.set_field("text", "Jane Doe"); o.accent = Rgba::new(0.1, 0.8, 0.2, 1.0); }).unwrap();
        let words: Vec<String> = ids.iter().filter_map(|id| p.clip(*id)?.title.as_ref()?.get("text")?.as_str().map(String::from)).collect();
        assert!(words.iter().any(|w| w.contains("Jane Doe") || w.contains("JANE DOE")), "{words:?}");
        let after: Vec<(Time, Time)> = ids.iter().map(|id| { let c = p.clip(*id).unwrap(); (c.start, c.duration) }).collect();
        assert_eq!(before, after, "place and length kept");
        assert_eq!(TemplateTag::of(p.clip(ids[0]).unwrap()).unwrap().options().text, "Jane Doe");
        assert!(p.problems().is_empty());
    }

    #[test]
    fn size_place_speed_and_boxes() {
        let (mut p, ids) = placed(GraphicTemplate::SubscribeButton);
        let group = TemplateTag::of(p.clip(ids[0]).unwrap()).unwrap().group;
        let x0: Vec<f64> = ids.iter().map(|id| p.clip(*id).unwrap().transform.x).collect();
        update(&mut p, group, |t, _| { t.dx = 0.1; t.scale = 2.0; t.speed = 2.0; t.boxes = false; }).unwrap();
        for (i, id) in ids.iter().enumerate() {
            let c = p.clip(*id).unwrap();
            assert!((c.transform.x - (x0[i] * 2.0 + 0.1)).abs() < 1e-9);
            assert!(c.graphic.as_ref().is_none_or(|g| g.shapes.is_empty()), "no boxes");
        }
        let tag = TemplateTag::of(p.clip(ids[0]).unwrap()).unwrap();
        assert_eq!((tag.scale, tag.speed, tag.boxes), (2.0, 2.0, false));
        // Back again: the boxes come back.
        update(&mut p, group, |t, _| t.boxes = true).unwrap();
        assert!(ids.iter().any(|id| p.clip(*id).unwrap().graphic.as_ref().is_some_and(|g| !g.shapes.is_empty())));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn retiming_squeezes_towards_the_ends() {
        let len = Time::seconds(4.0);
        assert_eq!(retime(Time::seconds(0.5), len, 2.0), Time::seconds(0.25));
        assert_eq!(retime(Time::seconds(3.5), len, 2.0), Time::seconds(3.75));
        assert_eq!(retime(Time::seconds(1.9), len, 0.5), Time::seconds(2.0), "never past the middle");
    }
}
