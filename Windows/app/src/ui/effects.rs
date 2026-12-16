//! The Effects tab, as Premiere's Effects panel: folders (Video Effects with its groups, Audio Effects, Video
//! Transitions, Audio Transitions, Presets) of compact rows, each with an "fx" mark. A click on a video or audio
//! effect puts it on the selected clip (at the end of its stack, shown in Effect Controls); a transition goes on the
//! cut before the selected clip. Search opens the folders that hold a match. Hovering a row shows a small preview.

use super::{icons, theme};
use crate::editor::looks::{self, EffectKind};
use crate::editor::Editor;
use editor_core::audio_effects::AUDIO_EFFECTS;
use editor_core::{TrackKind, Transition, TransitionKind};
use egui::{Align2, FontId, RichText, Sense};

/// Video effects by folder; every effect of `looks::EFFECT_KINDS` is in exactly one (a test checks).
const FOLDERS: [(&str, &[&str]); 6] = [
    ("Blur & Sharpen", &["motionBlur", "gaussianBlur", "directionalBlur", "radialBlur", "sharpen"]),
    ("Color Correction", &["vignette", "invert", "posterize"]),
    ("Distort", &["lensDistortion", "mirror", "kaleidoscope", "cameraShake", "zoomPunch", "rgbSplit"]),
    ("Keying", &["chromaKey"]),
    ("Stylize", &["glow", "radiantGlow", "outlineGlow", "filmGrain", "pixelate", "vhs", "glitch", "flash"]),
    ("Transform", &["crop", "letterbox"]),
];

/// What is carried while an effect or transition is dragged from the panel to the timeline.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FxDrag { Effect(&'static str), AudioEffect(&'static str), Transition(TransitionKind) }

/// Puts what was dragged on a clip (for a transition: on the cut before it), as one undo step. Gives whether it worked.
pub fn apply_drag(editor: &mut Editor, clip: editor_core::Id, drag: FxDrag) -> bool { apply_drag_to(editor, &[clip], drag) }

/// The same on several clips (the selection a clip belongs to), all in one undo step.
pub fn apply_drag_to(editor: &mut Editor, clips: &[editor_core::Id], drag: FxDrag) -> bool {
    let video: Vec<editor_core::Id> = clips.iter().copied()
        .filter(|&c| editor.project().locate(c).is_some_and(|(t, _)| editor.project().tracks[t].kind == TrackKind::Video)).collect();
    match drag {
        FxDrag::Effect(raw) => {
            let Some(kind) = looks::EFFECT_KINDS.iter().find(|k| k.raw == raw) else { return false };
            if video.is_empty() { editor.show_message("Effects go on clips on a video track."); return false; }
            editor.pause();
            editor.edit("Add effect", |p| {
                let mut first_error = None;
                let mut any = false;
                for &c in &video { match looks::add_effect(p, kind, c) { Ok(_) => any = true, Err(e) => { first_error.get_or_insert(e); } } }
                if any { Ok(()) } else { Err(first_error.unwrap_or(editor_core::EditError::NoSuchClip)) }
            })
        }
        FxDrag::AudioEffect(raw) => editor.edit("Add audio effect", |p| {
            let mut first_error = None;
            let mut any = false;
            for &c in clips { match p.add_audio_effect(raw, c) { Ok(_) => any = true, Err(e) => { first_error.get_or_insert(e); } } }
            if any { Ok(()) } else { Err(first_error.unwrap_or(editor_core::EditError::NoSuchClip)) }
        }),
        FxDrag::Transition(kind) => {
            let rate = editor.project().settings.frame_rate;
            let can: Vec<editor_core::Id> = clips.iter().copied().filter(|&c| editor.project().can_have_transition(c)).collect();
            if can.is_empty() { return false; }
            let lengths: Vec<_> = can.iter().map(|&c| editor.project().clip(c).and_then(|x| x.transition_in).map(|t| t.duration).unwrap_or_else(|| crate::prefs::transition_length(rate))).collect();
            editor.edit("Transition", |p| {
                for (&c, &d) in can.iter().zip(&lengths) { p.set_transition(c, Some(Transition::new(kind, d)))?; }
                Ok(())
            })
        }
    }
}

/// The size of the preview shown while a row is hovered.
const PREVIEW: egui::Vec2 = egui::vec2(176.0, 99.0);

/// Gives true when an effect was put on the selected clip, so Effect Controls can be shown.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor) -> bool {
    let mut added = false;
    let search_id = egui::Id::new("effects-search");
    let mut query: String = ui.data(|d| d.get_temp(search_id)).unwrap_or_default();
    ui.add_space(4.0);
    ui.horizontal(|ui| {
        ui.label(RichText::new(icons::SEARCH).color(theme::TEXT_DIM));
        let field = ui.add(egui::TextEdit::singleline(&mut query).hint_text("Search effects and transitions").desired_width(f32::INFINITY));
        field.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Search effects"));
    });
    ui.data_mut(|d| d.insert_temp(search_id, query.clone()));
    let q = query.trim().to_lowercase();
    let hit = |name: &str| q.is_empty() || name.to_lowercase().contains(&q);
    ui.add_space(2.0);

    // Effects go on clips that show a picture: those on video tracks.
    let target = editor.selected_clip().cloned().filter(|c| {
        editor.project().locate(c.id).is_some_and(|(t, _)| editor.project().tracks[t].kind == TrackKind::Video)
    });
    let locked = target.as_ref().and_then(|c| editor.project().locate(c.id)).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    let usable = target.is_some() && !locked;
    let why = if locked { "The selected clip's track is locked" } else { "Select a clip on a video track to add an effect to it" };
    let used: Vec<String> = target.as_ref().map(|c| looks::effects(c).into_iter().flatten().map(|e| e.kind).collect()).unwrap_or_default();
    let audio_target = editor.selected_clip().map(|c| c.id).filter(|&id| editor.project().locate(id).is_some_and(|(t, _)| !editor.project().tracks[t].locked));
    let mut chosen: Option<&'static EffectKind> = None;
    let mut chosen_audio: Option<&'static str> = None;

    egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
        ui.spacing_mut().item_spacing.y = 1.0;
        // Video effects.
        let video: Vec<(&str, Vec<usize>)> = FOLDERS.iter().map(|(name, raws)| {
            let rows = raws.iter().filter_map(|raw| looks::EFFECT_KINDS.iter().position(|k| k.raw == *raw))
                .filter(|&i| hit(looks::EFFECT_KINDS[i].title) || hit(name)).collect();
            (*name, rows)
        }).filter(|(_, rows): &(&str, Vec<usize>)| !rows.is_empty()).collect();
        if !video.is_empty() {
            folder(ui, "Video Effects", true, !q.is_empty(), |ui| {
                for (name, rows) in &video {
                    folder(ui, name, false, !q.is_empty(), |ui| {
                        for &i in rows {
                            let kind = &looks::EFFECT_KINDS[i];
                            let on = used.iter().any(|k| k == kind.raw);
                            let tip = if usable { format!("Add {} to the selected clip", kind.title) } else { why.to_string() };
                            if row(ui, kind.title, icons::SPARKLES, on, usable, Some(super::effect_previews::Key::Effect(kind.raw)), &tip, FxDrag::Effect(kind.raw)).clicked() { chosen = Some(kind); }
                        }
                    });
                }
            });
        }
        // Audio effects.
        let audio: Vec<_> = AUDIO_EFFECTS.iter().filter(|k| hit(k.title)).collect();
        if !audio.is_empty() {
            folder(ui, "Audio Effects", false, !q.is_empty(), |ui| {
                for k in audio {
                    let tip = if audio_target.is_some() { format!("Add {} to the selected clip", k.title) } else { "Select a clip first".to_string() };
                    if row(ui, k.title, icons::VOLUME, false, audio_target.is_some(), None, &tip, FxDrag::AudioEffect(k.raw)).clicked() { chosen_audio = Some(k.raw); }
                }
            });
        }
        // Video transitions.
        let selected = editor.selected_clip().cloned();
        let t_target = selected.as_ref().filter(|c| editor.project().can_have_transition(c.id));
        let current = t_target.and_then(|c| c.transition_in).map(|t| t.kind);
        let mut picked = None;
        let kinds: Vec<TransitionKind> = TransitionKind::ALL.iter().copied().filter(|k| hit(k.title())).collect();
        if !kinds.is_empty() {
            folder(ui, "Video Transitions", false, !q.is_empty(), |ui| {
                for kind in kinds {
                    let on = current == Some(kind);
                    let tip = if t_target.is_none() { "Select the clip after a cut to put a transition there" }
                        else if on { "Used on the cut before the selected clip" } else { "Put it on the cut before the selected clip" };
                    if row(ui, kind.title(), icons::SWAP, on, t_target.is_some(), Some(super::effect_previews::Key::Transition(kind)), tip, FxDrag::Transition(kind)).clicked() { picked = Some(kind); }
                }
            });
        }
        if q.is_empty() {
            folder(ui, "Audio Transitions", false, false, |ui| {
                ui.label(RichText::new("None yet.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            });
        }
        if let (Some(kind), Some(clip)) = (picked, t_target) {
            let rate = editor.project().settings.frame_rate;
            let duration = clip.transition_in.map(|t| t.duration).unwrap_or_else(|| crate::prefs::transition_length(rate));
            editor.set_transition(clip.id, Some(Transition::new(kind, duration)));
        }
        if hit("presets") {
            folder(ui, "Presets", false, !q.is_empty(), |ui| { if super::effect_presets::section(ui, editor) { added = true; } });
        }
    });
    // With several clips selected, an effect goes on all of them.
    if let (Some(kind), Some(_)) = (chosen, &target) { added |= apply_drag_to(editor, &editor.selected_ids(), FxDrag::Effect(kind.raw)); }
    if let (Some(raw), Some(_)) = (chosen_audio, audio_target) { added |= apply_drag_to(editor, &editor.selected_ids(), FxDrag::AudioEffect(raw)); }
    added
}

/// A folder of rows: a folder icon and its name, folded or open. A search forces the folders with matches open.
fn folder(ui: &mut egui::Ui, title: &str, open_at_start: bool, force_open: bool, add: impl FnOnce(&mut egui::Ui)) {
    let header = RichText::new(format!("{}  {title}", icons::FOLDER)).color(theme::TEXT);
    let mut f = egui::CollapsingHeader::new(header).id_salt(("effects-folder", title)).default_open(open_at_start);
    if force_open { f = f.open(Some(true)); }
    f.show(ui, add);
}

/// One effect or transition as a compact row: "fx" (or the kind's icon), its name, a tick when it is on the clip.
/// Hovering shows its tip and, when there is one, a small preview (a transition plays its frames).
#[allow(clippy::too_many_arguments)]
fn row(ui: &mut egui::Ui, name: &str, icon: &str, on: bool, enabled: bool, key: Option<super::effect_previews::Key>, tip: &str, drag: FxDrag) -> egui::Response {
    // Dragging always works (the drop picks the clip); a click needs the selected clip.
    let id = egui::Id::new(("effects-row", format!("{drag:?}")));
    let source = ui.dnd_drag_source(id, drag, |ui| {
        let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW), Sense::hover());
        let p = ui.painter();
        if ui.rect_contains_pointer(rect) { p.rect_filled(rect, theme::corner(3), theme::HOVER); }
        let colour = if enabled || on { *theme::TEXT } else { *theme::TEXT_DIM };
        let mark = if icon == icons::SPARKLES { "fx" } else { icon };
        let mark_font = if mark == "fx" { theme::bold(theme::SMALL_SIZE) } else { FontId::proportional(theme::ICON_SIZE - 2.0) };
        p.text(egui::pos2(rect.min.x + 8.0, rect.center().y), Align2::LEFT_CENTER, mark, mark_font, theme::ACCENT);
        p.text(egui::pos2(rect.min.x + 32.0, rect.center().y), Align2::LEFT_CENTER, name, FontId::proportional(theme::TEXT_SIZE), colour);
        if on { p.text(egui::pos2(rect.max.x - 8.0, rect.center().y), Align2::RIGHT_CENTER, icons::CHECK, FontId::proportional(theme::ICON_SIZE - 2.0), theme::ACCENT); }
    });
    let r = ui.interact(source.response.rect, id.with("click"), if enabled { Sense::click() } else { Sense::hover() });
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, on, name));
    if egui::DragAndDrop::has_any_payload(ui.ctx()) { return r; }
    r.on_hover_ui(|ui| {
        ui.label(format!("{tip}. Or drag it onto a clip{}.", if matches!(drag, FxDrag::Transition(_)) { " cut" } else { "" }));
        if let Some(key) = &key {
            if let Some(frames) = super::effect_previews::frames(ui.ctx(), key).filter(|f| !f.is_empty()) {
                let i = if frames.len() > 1 {
                    ui.ctx().request_repaint_after(std::time::Duration::from_millis(80));
                    (ui.input(|i| i.time) * 12.0) as usize % frames.len()
                } else { 0 };
                ui.add(egui::Image::new((frames[i].id(), PREVIEW)).corner_radius(theme::RADIUS));
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_video_effect_is_in_exactly_one_folder() {
        for kind in looks::EFFECT_KINDS.iter() {
            let n = FOLDERS.iter().filter(|(_, raws)| raws.contains(&kind.raw)).count();
            assert_eq!(n, 1, "{} is in {n} folders", kind.raw);
        }
        for (_, raws) in FOLDERS {
            for raw in raws { assert!(looks::EFFECT_KINDS.iter().any(|k| k.raw == *raw), "{raw} isn't an effect"); }
        }
    }

    #[test]
    fn a_dragged_effect_or_transition_lands_on_its_clip_in_one_undo_step() {
        let mut e = Editor::new(std::env::temp_dir().join(format!("destinova-fx-{}", editor_core::Id::new())), crate::store::demo_project().unwrap(),
            crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let video = e.project().tracks.iter().find(|t| t.kind == TrackKind::Video && !t.clips.is_empty()).unwrap().clips[0].id;
        assert!(apply_drag(&mut e, video, FxDrag::Effect("gaussianBlur")));
        assert!(e.project().clip(video).is_some_and(|c| looks::effects(c).into_iter().flatten().any(|f| f.kind == "gaussianBlur")));
        assert_eq!(e.undo_name(), Some("Add effect"));
        assert!(!apply_drag(&mut e, video, FxDrag::Effect("nonsense")));
        let later = e.project().tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).find(|&id| e.project().can_have_transition(id));
        if let Some(later) = later {
            assert!(apply_drag(&mut e, later, FxDrag::Transition(TransitionKind::CrossDissolve)));
            assert!(e.project().clip(later).unwrap().transition_in.is_some());
        }
        assert!(e.project().problems().is_empty());
    }
}
