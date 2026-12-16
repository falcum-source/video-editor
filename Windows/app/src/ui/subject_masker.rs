//! Clip → Prepare Remove background: the selected clip's subject is found in every frame it plays, in the
//! background (analysis/subject_masks.rs), and kept in the masks cache, where the preview and export find it. The
//! project doesn't change, so there is nothing to undo. A small window shows the progress with a Cancel button.

use super::analysis_jobs::{Finished, JobSlot};
use super::theme;
use crate::analysis::subject_masks::{mask_job, MaskLibrary, SubjectMasks};
use crate::editor::Editor;
use editor_core::{Clip, Id, MediaKind, Time};
use egui::RichText;
use std::sync::Arc;

#[derive(Default)]
pub struct SubjectMasker {
    job: JobSlot<Arc<SubjectMasks>>,
}

/// The clip's switched-on Remove background's subject choice (true: any subject), or None without one.
fn wants_masks(clip: &Clip) -> Option<bool> {
    clip.effects.iter().filter_map(crate::render::look::Effect::read)
        .find(|e| e.enabled && e.kind == crate::render::look::EffectKind::RemoveBackground)
        .map(|e| e.value("subject", Time::ZERO) >= 0.5)
}

impl SubjectMasker {
    /// Whether the clip is a video with a switched-on Remove background.
    pub fn can_prepare(editor: &Editor, clip: Id) -> bool {
        let p = editor.project();
        p.clip(clip).is_some_and(|c| wants_masks(c).is_some() && p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video))
    }

    pub fn start(&mut self, editor: &Editor) {
        let Some(id) = editor.selection.filter(|&c| Self::can_prepare(editor, c)) else { return };
        let p = editor.project();
        let Some(clip) = p.clip(id) else { return };
        let (Some(item), Some(any)) = (p.media_item(clip.media_id), wants_masks(clip)) else { return };
        self.job.start("Finding the subject…", mask_job(editor.media_path(item), item.id, any, clip.source_range(), MaskLibrary::shared()));
    }

    pub fn is_running(&self) -> bool { self.job.is_running() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(masks) => editor.show_message(format!("The subject was found in {} frames: Remove background now draws it.", masks.frames.len())),
                Finished::Cancelled => {}
                Finished::Failed(why) => editor.show_message(why),
            }
            ctx.request_repaint();
            return;
        }
        if !self.job.is_running() { return; }
        egui::Window::new("Remove background").id(egui::Id::new("subject-masker")).collapsible(false).resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO)
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(14).corner_radius(4))
            .show(ctx, |ui| {
                ui.set_width(360.0);
                ui.label(RichText::new("Every frame of the clip is looked at once; then the preview and export draw it without waiting.")
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(6.0);
                self.job.progress_ui(ui);
            });
    }
}
