//! Premiere's clip tools that need a small window: picture-in-picture layouts (the selected clips shrunk into a
//! corner, or back to full frame), Paste Attributes / Remove Attributes (Ctrl+Alt+V: which settings of the copied clip
//! go onto the selected clips, or back to their defaults), and Replace with clip (another media item in the selected
//! clip's place, keeping its effects, motion and length). Each change is one undo step.

use super::clipboard::Clipboard;
use super::{theme, widgets};
use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{ClipAttributes, EditError, Id, MediaKind, Project, ReplaceAlignment, Time, TrackKind};
use egui::RichText;

// MARK: Picture-in-picture

/// A layout: where the picture's centre goes (frame widths and heights from the middle) and its scale.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PipLayout {
    pub name: &'static str,
    pub x: f64,
    pub y: f64,
    pub scale: f64,
}

/// A third of the frame, its edge 4% in from the frame's edges.
const SMALL: f64 = 1.0 / 3.0;
const IN: f64 = 0.5 - SMALL / 2.0 - 0.04;

pub const PIP_LAYOUTS: [PipLayout; 7] = [
    PipLayout { name: "Top left", x: -IN, y: -IN, scale: SMALL },
    PipLayout { name: "Top right", x: IN, y: -IN, scale: SMALL },
    PipLayout { name: "Bottom left", x: -IN, y: IN, scale: SMALL },
    PipLayout { name: "Bottom right", x: IN, y: IN, scale: SMALL },
    PipLayout { name: "Centre", x: 0.0, y: 0.0, scale: 0.5 },
    PipLayout { name: "Side by side, left", x: -0.25, y: 0.0, scale: 0.5 },
    PipLayout { name: "Side by side, right", x: 0.25, y: 0.0, scale: 0.5 },
];
pub const FULL_FRAME: PipLayout = PipLayout { name: "Full frame", x: 0.0, y: 0.0, scale: 1.0 };

/// Puts a layout on picture clips (those on video tracks; others are left). Animated values get a keyframe at
/// `time`, as when the value is typed in Effect Controls.
pub fn apply_pip(p: &mut Project, ids: &[Id], layout: PipLayout, time: Time) -> Result<(), EditError> {
    let pictures: Vec<Id> = ids.iter().copied().filter(|id| p.locate(*id).is_some_and(|(t, _)| p.tracks[t].kind == TrackKind::Video)).collect();
    if pictures.is_empty() { return Err(EditError::WrongTrackKind); }
    for id in pictures {
        let clip = p.clip(id).ok_or(EditError::NoSuchClip)?;
        let at = time.clamped(clip.start, clip.end());
        looks::set_clip_value(p, ClipProperty::Scale, id, layout.scale, at)?;
        looks::set_clip_value(p, ClipProperty::X, id, layout.x, at)?;
        looks::set_clip_value(p, ClipProperty::Y, id, layout.y, at)?;
    }
    Ok(())
}

// MARK: The windows

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AttributesMode { Paste, Remove }

struct AttributesDialog {
    mode: AttributesMode,
    chosen: ClipAttributes,
}

struct ReplaceDialog {
    media: Option<Id>,
    same_time: bool,
    linked_sound: bool,
}

#[derive(Default)]
pub struct ClipTools {
    pip: bool,
    attributes: Option<AttributesDialog>,
    replace: Option<ReplaceDialog>,
}

/// What Paste Attributes can offer: what the copied clip has set, and what the selected clips can take.
pub fn offered(p: &Project, clipboard: &Clipboard, ids: &[Id]) -> ClipAttributes {
    let set = clipboard.board().map_or(ClipAttributes(0), |b| b.attributes_set());
    let can = ids.iter().fold(ClipAttributes(0), |acc, id| acc.union(p.attributes_applicable(*id)));
    set.intersection(can)
}

/// What Remove Attributes can offer: what the selected clips have set.
pub fn removable(p: &Project, ids: &[Id]) -> ClipAttributes {
    ids.iter().fold(ClipAttributes(0), |acc, id| acc.union(p.attributes_set(*id)))
}

/// The media that can replace a clip: other items of a kind that fits its track (no titles).
fn replacements(p: &Project, clip: Id) -> Vec<(Id, String)> {
    let Some((t, c)) = p.locate(clip) else { return vec![] };
    let kind = p.tracks[t].kind;
    let own = p.tracks[t].clips[c].media_id;
    p.media.iter().filter(|m| m.id != own).filter(|m| match kind {
        TrackKind::Video => matches!(m.kind, MediaKind::Video | MediaKind::Image),
        TrackKind::Audio => m.kind == MediaKind::Audio || (m.kind == MediaKind::Video && m.has_audio),
    }).map(|m| (m.id, m.name.clone())).collect()
}

impl ClipTools {
    /// Esc on the Picture in picture window.
    pub fn close_pip(&mut self) { self.pip = false; }

    pub fn open_pip(&mut self) { self.pip = true; }

    pub fn open_paste_attributes(&mut self, p: &Project, clipboard: &Clipboard, ids: &[Id]) {
        self.attributes = Some(AttributesDialog { mode: AttributesMode::Paste, chosen: offered(p, clipboard, ids) });
    }

    pub fn open_remove_attributes(&mut self, p: &Project, ids: &[Id]) {
        self.attributes = Some(AttributesDialog { mode: AttributesMode::Remove, chosen: removable(p, ids) });
    }

    /// Opens Replace with clip, the Source monitor's media chosen when it fits.
    pub fn open_replace(&mut self, editor: &Editor, source: Option<Id>) {
        let Some(clip) = editor.selection else { return };
        let options = replacements(editor.project(), clip);
        let media = source.filter(|s| options.iter().any(|o| o.0 == *s)).or_else(|| options.first().map(|o| o.0));
        self.replace = Some(ReplaceDialog { media, same_time: false, linked_sound: true });
    }

    /// The open windows, each frame.
    pub fn windows(&mut self, ctx: &egui::Context, editor: &mut Editor, clipboard: &Clipboard) {
        self.pip_window(ctx, editor);
        self.attributes_window(ctx, editor, clipboard);
        self.replace_window(ctx, editor);
    }

    fn pip_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.pip { return; }
        let (mut open, mut close) = (true, false);
        let mut chosen = None;
        egui::Window::new("Picture in picture").open(&mut open).collapsible(false).resizable(false).show(ctx, |ui| {
            widgets::dialog_intro(ui, "Where the selected clips go in the frame.");
            widgets::dialog_heading(ui, "Layout");
            egui::Grid::new("pip-layouts").spacing([6.0, 6.0]).show(ui, |ui| {
                for (n, layout) in PIP_LAYOUTS.iter().chain([&FULL_FRAME]).enumerate() {
                    if layout_tile(ui, layout).clicked() { chosen = Some(*layout); }
                    if n % 4 == 3 { ui.end_row(); }
                }
            });
            if widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel { close = true; }
        });
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        if let Some(layout) = chosen {
            let (ids, at) = (editor.selected_ids(), editor.playhead());
            editor.edit(&format!("Picture in picture: {}", layout.name), |p| apply_pip(p, &ids, layout, at));
        }
        self.pip = open;
    }

    fn attributes_window(&mut self, ctx: &egui::Context, editor: &mut Editor, clipboard: &Clipboard) {
        let Some(dialog) = &mut self.attributes else { return };
        let ids = editor.selected_ids();
        let p = editor.project();
        let offer = match dialog.mode { AttributesMode::Paste => offered(p, clipboard, &ids), AttributesMode::Remove => removable(p, &ids) };
        let title = if dialog.mode == AttributesMode::Paste { "Paste Attributes" } else { "Remove Attributes" };
        let mut close = false;
        let mut apply = false;
        let mut x_open = true;
        egui::Window::new(title).open(&mut x_open).collapsible(false).resizable(false).show(ctx, |ui| {
            ui.set_min_width(440.0);
            let what = if dialog.mode == AttributesMode::Paste { "Settings of the copied clip to put on" } else { "Settings to put back to their defaults on" };
            widgets::dialog_intro(ui, &format!("{what} {} clip{}.", ids.len(), if ids.len() == 1 { "" } else { "s" }));
            widgets::dialog_heading(ui, "Settings");
            for (a, name) in ClipAttributes::NAMED {
                let can = offer.contains(a);
                let mut on = dialog.chosen.contains(a) && can;
                widgets::dialog_row(ui, name, |ui| {
                    if ui.add_enabled(can, egui::Checkbox::new(&mut on, if dialog.mode == AttributesMode::Paste { "Paste" } else { "Remove" })).changed() {
                        dialog.chosen = if on { dialog.chosen.union(a) } else { dialog.chosen.subtracting(a) };
                    }
                });
            }
            if offer.is_empty() {
                let why = if dialog.mode == AttributesMode::Paste { "Copy a clip with changed settings first (Ctrl+C)." } else { "The selected clips have nothing to remove." };
                ui.label(RichText::new(why).size(theme::SMALL_SIZE).color(theme::AMBER));
            }
            let ok = !dialog.chosen.intersection(offer).is_empty() && !ids.is_empty();
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some((if dialog.mode == AttributesMode::Paste { "Paste" } else { "Remove" }, ok)));
            if buttons.primary { apply = true; }
            if buttons.cancel { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
        if apply {
            let chosen = dialog.chosen.intersection(offer);
            let done = match dialog.mode {
                AttributesMode::Paste => match clipboard.board() {
                    Some(board) => { let board = board.clone(); editor.edit(title, |p| p.paste_attributes(chosen, &board, &ids)) }
                    None => false,
                },
                AttributesMode::Remove => editor.edit(title, |p| p.remove_attributes(chosen, &ids)),
            };
            close |= done;
        }
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { self.attributes = None; }
    }

    fn replace_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(dialog) = &mut self.replace else { return };
        let Some(clip) = editor.selection.filter(|c| editor.project().clip(*c).is_some()) else { self.replace = None; return };
        let options = replacements(editor.project(), clip);
        let mut close = false;
        let mut apply = false;
        let mut x_open = true;
        egui::Window::new("Replace with clip").open(&mut x_open).collapsible(false).resizable(false).show(ctx, |ui| {
            ui.set_min_width(480.0);
            widgets::dialog_intro(ui, "Shows another file in the selected clip's place, keeping its length, effects, motion and keyframes.");
            widgets::dialog_heading(ui, "Replacement");
            widgets::dialog_row(ui, "Media", |ui| {
                let shown = dialog.media.and_then(|m| options.iter().find(|o| o.0 == m)).map(|o| o.1.clone()).unwrap_or_else(|| "Choose…".into());
                let r = egui::ComboBox::from_id_salt("replace-media").selected_text(shown).width(260.0).show_ui(ui, |ui| {
                    for (id, name) in &options { ui.selectable_value(&mut dialog.media, Some(*id), name); }
                });
                r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Media to show instead"));
            });
            if options.is_empty() { widgets::dialog_hint(ui, "No other media fits this track."); }
            widgets::dialog_tall_row(ui, "Start at", |ui| {
                ui.radio_value(&mut dialog.same_time, false, "The new file's in mark (its start when unmarked)");
                ui.radio_value(&mut dialog.same_time, true, "The same time in the file as now");
            });
            widgets::dialog_row(ui, "Sound", |ui| { ui.checkbox(&mut dialog.linked_sound, "Replace its linked sound too"); });
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Replace", dialog.media.is_some())));
            if buttons.primary { apply = true; }
            if buttons.cancel { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
        if apply {
            if let Some(media) = dialog.media {
                let align = if dialog.same_time { ReplaceAlignment::SameSourceTime } else { ReplaceAlignment::SourceIn };
                let linked = dialog.linked_sound;
                close |= editor.edit("Replace with clip", |p| p.replace_clip_media(clip, media, align, linked).map(|_| ()));
            }
        }
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { self.replace = None; }
    }
}

/// A small frame with the layout's box drawn in it.
fn layout_tile(ui: &mut egui::Ui, layout: &PipLayout) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(96.0, 54.0 + 16.0), egui::Sense::click());
    let frame = egui::Rect::from_min_size(rect.min, egui::vec2(96.0, 54.0));
    let p = ui.painter();
    p.rect_filled(frame, theme::RADIUS, if r.hovered() { theme::HOVER } else { theme::RAISED });
    p.rect_stroke(frame, theme::RADIUS, egui::Stroke::new(1.0_f32, theme::LINE), egui::StrokeKind::Inside);
    let size = frame.size() * layout.scale as f32;
    let centre = frame.center() + egui::vec2(layout.x as f32 * frame.width(), layout.y as f32 * frame.height());
    p.rect_filled(egui::Rect::from_center_size(centre, size), 2, theme::ACCENT.gamma_multiply(0.7));
    p.text(egui::pos2(rect.center().x, rect.max.y - 7.0), egui::Align2::CENTER_CENTER, layout.name, egui::FontId::proportional(10.5), *theme::TEXT_DIM);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Picture in picture: {}", layout.name)));
    r.on_hover_text(layout.name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, PlaceMode};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn project() -> (Project, Id, Id, Id) {
        let mut p = Project::new("Tools");
        let a = MediaItem { id: Id::new(), name: "A".into(), kind: MediaKind::Video, file_name: "a.mp4".into(), duration: s(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        let b = MediaItem { id: Id::new(), name: "B".into(), file_name: "b.mp4".into(), ..a.clone() };
        p.media.push(a.clone());
        p.media.push(b.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(a.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        p.trim_end(clip.id, s(4.0), false).unwrap();
        (p, clip.id, a.id, b.id)
    }

    #[test]
    fn a_layout_moves_and_shrinks_the_picture_and_back() {
        let (mut p, clip, _, _) = project();
        apply_pip(&mut p, &[clip], PIP_LAYOUTS[3], s(1.0)).unwrap();
        let t = p.clip(clip).unwrap().transform;
        assert!((t.scale - SMALL).abs() < 1e-9 && t.x > 0.0 && t.y > 0.0);
        // Inside the frame, with room at the edge.
        assert!(t.x + t.scale / 2.0 < 0.5 && t.y + t.scale / 2.0 < 0.5);
        apply_pip(&mut p, &[clip], FULL_FRAME, s(1.0)).unwrap();
        let t = p.clip(clip).unwrap().transform;
        assert_eq!((t.x, t.y, t.scale), (0.0, 0.0, 1.0));
        // A sound clip alone takes no layout.
        let sound = p.linked_clips(clip).into_iter().map(|c| c.id).find(|c| *c != clip).unwrap();
        assert_eq!(apply_pip(&mut p, &[sound], FULL_FRAME, s(1.0)), Err(EditError::WrongTrackKind));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn attributes_offered_are_what_was_set_and_can_be_taken() {
        let (mut p, clip, _, b) = project();
        p.adjust(clip, |c| { c.opacity = 0.5; c.transform.scale = 0.5; }).unwrap();
        let board = Clipboard::of(&p, clip);
        let v1 = p.tracks[0].id;
        let other = p.insert(b, v1, s(5.0), PlaceMode::NearestFree, false).unwrap().id;
        let offer = offered(&p, &board, &[other]);
        assert!(offer.contains(ClipAttributes::OPACITY) && offer.contains(ClipAttributes::MOTION));
        assert!(!offer.contains(ClipAttributes::EFFECTS));
        p.paste_attributes(offer, board.board().unwrap(), &[other]).unwrap();
        assert_eq!(p.clip(other).unwrap().opacity, 0.5);
        assert!(removable(&p, &[other]).contains(ClipAttributes::OPACITY));
        p.remove_attributes(ClipAttributes::OPACITY, &[other]).unwrap();
        assert_eq!(p.clip(other).unwrap().opacity, 1.0);
        assert_eq!(offered(&p, &Clipboard::default(), &[other]), ClipAttributes(0));
    }

    #[test]
    fn replacing_lists_fitting_media_and_keeps_the_clip_in_place() {
        let (mut p, clip, a, b) = project();
        let options = replacements(&p, clip);
        assert_eq!(options.iter().map(|o| o.0).collect::<Vec<_>>(), [b]);
        assert!(!options.iter().any(|o| o.0 == a));
        let before = p.clip(clip).unwrap().clone();
        p.replace_clip_media(clip, b, ReplaceAlignment::SourceIn, true).unwrap();
        let after = p.clip(clip).unwrap();
        assert_eq!((after.media_id, after.start, after.duration), (b, before.start, before.duration));
        assert!(p.problems().is_empty());
    }
}
