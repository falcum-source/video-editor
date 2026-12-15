//! The Color panel's Vignette section (as Lumetri's): the clip's vignette effect, its amount and midpoint, added
//! with the first change. It is the same effect the Effects panel shows, so the two always agree.

use super::{dragging, hint};
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::{Clip, Id};
use egui::RichText;

/// The effect kind's name, as the core stores it.
const KIND: &str = "vignette";

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip) {
    let found = looks::effects(clip).into_iter().flatten().find(|e| e.kind == KIND);
    let Some(kind) = looks::EFFECT_KINDS.iter().find(|k| k.raw == KIND) else { return };
    let Some(effect) = found else {
        hint(ui, "Darker towards the corners, to draw the eye to the middle.");
        if ui.button("Add vignette").clicked() { editor.edit("Add vignette", |p| looks::add_effect(p, kind, clip.id).map(|_| ())); }
        return;
    };
    let source = clip.source_time(editor.playhead());
    let mut on = effect.enabled;
    if ui.checkbox(&mut on, "On").changed() {
        editor.edit(if on { "Turn vignette on" } else { "Turn vignette off" }, |p| looks::set_effect_enabled(p, effect.id, clip.id, on));
    }
    // Amount is the effect's intensity; midpoint, how far out the darkening starts (its radius).
    for (key, name) in [("intensity", "Amount"), ("radius", "Midpoint")] {
        let Some(param) = kind.param(key) else { continue };
        let animated = effect.parameters.get(key).is_some_and(|a| !a.keyframes.is_empty());
        let mut v = effect.value(key, source);
        ui.horizontal(|ui| {
            ui.label(name);
            if animated { ui.label(RichText::new("animated").size(11.0)); }
        });
        let r = ui.scope(|ui| {
            ui.spacing_mut().slider_width = ui.available_width() - 60.0;
            ui.add(egui::Slider::new(&mut v, param.min..=param.max).fixed_decimals(2))
        }).inner;
        r.widget_info(|| egui::WidgetInfo::slider(true, v, format!("Vignette {name}")));
        let time = animated.then_some(source);
        dragging(editor, &r, &format!("Vignette {}", name.to_lowercase()), |editor| {
            if r.changed() { set(editor, &format!("Vignette {}", name.to_lowercase()), key, effect.id, clip.id, v, time); }
        });
    }
    if ui.button("Remove vignette").clicked() { editor.edit("Remove vignette", |p| looks::remove_effect(p, effect.id, clip.id)); }
}

fn set(editor: &mut Editor, name: &str, key: &str, effect: Id, clip: Id, v: f64, time: Option<editor_core::Time>) {
    if editor.is_dragging() {
        if let Err(e) = editor.drag_update(|p| looks::set_effect_parameter(p, key, effect, clip, v, time)) { editor.show_message(e.to_string()); }
    } else {
        editor.edit(name, |p| looks::set_effect_parameter(p, key, effect, clip, v, time));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::FrameServer;
    use editor_core::{MediaKind, TrackKind};

    fn editor() -> Editor {
        let folder = std::env::temp_dir().join(format!("destinova-vignette-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let p = e.project();
        let video = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
            .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)).map(|c| c.id).unwrap();
        e.selection = Some(video);
        e
    }

    /// The panel drawn once, at a width: narrow puts the scopes on top, wide beside the controls.
    fn draw(e: &mut Editor, panel: &mut super::super::ColorPanel, width: f32) {
        let ctx = egui::Context::default();
        crate::ui::theme::apply(&ctx);
        let frames = FrameServer::new();
        let input = egui::RawInput {
            screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(width, 900.0))), ..Default::default()
        };
        let _ = ctx.run(input, |ctx| { egui::CentralPanel::default().show(ctx, |ui| panel.ui(ui, e, &frames, None)); });
    }

    #[test]
    fn the_panel_draws_narrow_and_wide_and_the_vignette_is_the_effect() {
        let mut e = editor();
        let mut panel = super::super::ColorPanel::default();
        draw(&mut e, &mut panel, 380.0);
        draw(&mut e, &mut panel, 1100.0);
        // The section's vignette is the clip's vignette effect: added there, its amount set there.
        let clip = e.selected_clip().cloned().unwrap();
        let kind = looks::EFFECT_KINDS.iter().find(|k| k.raw == KIND).unwrap();
        assert!(e.edit("Add vignette", |p| looks::add_effect(p, kind, clip.id).map(|_| ())));
        let clip = e.selected_clip().cloned().unwrap();
        let effect = looks::effects(&clip).into_iter().flatten().find(|x| x.kind == KIND).unwrap();
        set(&mut e, "Vignette amount", "intensity", effect.id, clip.id, 1.4, None);
        let clip = e.selected_clip().cloned().unwrap();
        let effect = looks::effects(&clip).into_iter().flatten().find(|x| x.kind == KIND).unwrap();
        assert!((effect.value("intensity", clip.source_time(e.playhead())) - 1.4).abs() < 1e-9);
        assert_eq!(e.undo_name(), Some("Vignette amount"));
        // Drawn again with the vignette in place, both ways.
        draw(&mut e, &mut panel, 380.0);
        draw(&mut e, &mut panel, 1100.0);
    }
}
