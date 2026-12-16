//! The Color panel's Vignette section (as Lumetri's): the grade's own vignette over the clip's picture, drawn after
//! the rest of the grade (`ColorGrade::vignette`): amount (darker or lighter edges), midpoint, roundness, feather.
//! The Vignette effect in the Effects panel is a separate thing, drawn before the colour, as on the iPad.

use super::model::{ColorAdjustment, GradeVignette};
use super::{hint, percent, slider};
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::Clip;

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, color: &ColorAdjustment) {
    let v = color.grade.vignette;
    let d = GradeVignette::default();
    let push = |v: f64| format!("{v:+.2}");
    slider(ui, editor, clip.id, color, "Amount", v.amount, -1.0..=1.0, d.amount, push, |c, x| c.grade.vignette.amount = x);
    slider(ui, editor, clip.id, color, "Midpoint", v.midpoint, 0.0..=1.0, d.midpoint, percent, |c, x| c.grade.vignette.midpoint = x);
    slider(ui, editor, clip.id, color, "Roundness", v.roundness, -1.0..=1.0, d.roundness, push, |c, x| c.grade.vignette.roundness = x);
    slider(ui, editor, clip.id, color, "Feather", v.feather, 0.0..=1.0, d.feather, percent, |c, x| c.grade.vignette.feather = x);
    if v.amount == 0.0 { hint(ui, "Below 0 darkens the edges, above 0 lightens them, to draw the eye to the middle."); }
    if looks::effects(clip).into_iter().flatten().any(|e| e.kind == "vignette") {
        hint(ui, "This clip also has a Vignette effect (Effects panel), drawn before the colour.");
    }
}

#[cfg(test)]
mod tests {
    use super::super::model::{ColorAdjustment, GradeSection};
    use super::*;
    use crate::media::FrameServer;
    use editor_core::{Id, MediaKind, TrackKind};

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
    fn the_panel_draws_narrow_and_wide_with_the_lumetri_sections() {
        let mut e = editor();
        let mut panel = super::super::ColorPanel::default();
        draw(&mut e, &mut panel, 380.0);
        draw(&mut e, &mut panel, 1100.0);
        // The tone, creative settings and vignette are the grade's, one undo step each; a section switched off keeps
        // its settings.
        let clip = e.selected_clip().cloned().unwrap();
        let mut c = ColorAdjustment::of(&clip);
        c.grade.tone.shadows = 0.4;
        c.grade.creative.vibrance = 0.5;
        c.grade.vignette.amount = -0.6;
        super::super::commit(&mut e, clip.id, "Vignette amount", &c);
        assert_eq!(e.undo_name(), Some("Vignette amount"));
        c.grade.off = vec![GradeSection::Vignette];
        super::super::commit(&mut e, clip.id, "Turn vignette off", &c);
        let back = ColorAdjustment::of(e.selected_clip().unwrap());
        assert!(!back.grade.is_on(GradeSection::Vignette) && back.grade.vignette.amount == -0.6 && back.grade.tone.shadows == 0.4);
        assert!(back.grade.active().vignette.is_identity());
        // Drawn again with all of it set, both ways.
        draw(&mut e, &mut panel, 380.0);
        draw(&mut e, &mut panel, 1100.0);
    }
}
