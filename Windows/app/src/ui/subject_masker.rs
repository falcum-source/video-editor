//! Clip → Prepare Remove background: the selected clip's subject is found and followed through the part of the file
//! it plays by the cutout models (SAM 2.1 + BEN2, analysis/subject_masks.rs), saved with the project as a cutout,
//! and named on the clip's Remove background, as one undo step. The preview and export then read it. The subject is
//! the one in the middle of the clip's first frame. A small window shows the progress with a Cancel button.

use super::theme;
use crate::analysis::subject_masks::{self as masks, ClipFrames};
use crate::editor::Editor;
use cutout::asset::SourceIdentity;
use cutout::backend::SegmentationBackend;
use cutout::job::{FrameSource as _, JobHandle};
use editor_core::{Id, MediaKind};
use egui::RichText;
use std::sync::Arc;

/// Where the subject is looked for: the middle of the picture, a little above it (where a person's chest is).
const CLICK: (f32, f32) = (0.5, 0.45);

struct Running {
    job: JobHandle,
    clip: Id,
    media: Id,
    source: SourceIdentity,
    size: (u32, u32),
    backend: Arc<dyn SegmentationBackend>,
}

#[derive(Default)]
pub struct SubjectMasker {
    running: Option<Running>,
}

impl SubjectMasker {
    /// Whether the clip is a video with a switched-on Remove background.
    pub fn can_prepare(editor: &Editor, clip: Id) -> bool {
        let p = editor.project();
        p.clip(clip).is_some_and(|c| masks::remove_background_effect(c).is_some()
            && p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video))
    }

    pub fn start(&mut self, editor: &mut Editor) {
        let Some(id) = editor.selection.filter(|&c| Self::can_prepare(editor, c)) else { return };
        let (item, range) = {
            let p = editor.project();
            let Some(clip) = p.clip(id) else { return };
            let Some(item) = p.media_item(clip.media_id).cloned() else { return };
            (item, clip.source_range())
        };
        let backend = match masks::backend() {
            Ok(b) => b,
            Err(e) => { editor.show_message(e.to_string()); return; }
        };
        let path = editor.media_path(&item);
        let started = (|| -> Result<Running, String> {
            let source = SourceIdentity::of_file(&path).map_err(|e| format!("The video can't be read: {e}"))?;
            let mut frames = ClipFrames::open(&path, range)?;
            let count = frames.frames().len();
            if count == 0 { return Err("The clip has no frames to look at.".into()); }
            let size = masks::first_size(&mut frames)?;
            let request = masks::request(item.id, &source, count, CLICK);
            let job = cutout::job::start(backend.clone(), Box::new(frames), request);
            Ok(Running { job, clip: id, media: item.id, source, size, backend: backend.clone() })
        })();
        match started {
            Ok(r) => self.running = Some(r),
            Err(why) => editor.show_message(why),
        }
    }

    pub fn is_running(&self) -> bool { self.running.is_some() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(running) = &self.running else { return };
        if let Some(result) = running.job.try_result() {
            let r = self.running.take().expect("running");
            let saved = masks::save(&editor.folder, r.media, r.source, r.size, CLICK, r.backend.name(), r.backend.version(), &result);
            match saved {
                Ok(matte) => {
                    let done = editor.apply_change("Remove background", |p| masks::set_matte(p, r.clip, matte));
                    if done.is_some() {
                        editor.show_message(format!("The subject was found in {} frames: Remove background now draws it.", result.frames.len()));
                    }
                }
                Err(why) if why == "Cancelled." => {}
                Err(why) => editor.show_message(why),
            }
            ctx.request_repaint();
            return;
        }
        ctx.request_repaint_after(std::time::Duration::from_millis(200));
        let (done, total) = running.job.progress();
        let mut cancel = false;
        let mut x_open = true;
        egui::Window::new("Remove background").open(&mut x_open).id(egui::Id::new("subject-masker")).collapsible(false).resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO)
            .frame(super::widgets::dialog_frame(ctx))
            .show(ctx, |ui| {
                ui.set_width(360.0);
                ui.label(RichText::new("The subject in the middle of the first frame is found and followed through the clip, once; \
                                        then the preview and export draw it without waiting.")
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(6.0);
                let share = if total > 0 { done as f32 / total as f32 } else { 0.0 };
                ui.add(egui::ProgressBar::new(share).text(format!("Frame {done} of {total}")));
                if ui.button("Cancel").clicked() { cancel = true; }
            });
        // The title bar's close button does what Cancel does.
        if !x_open { cancel = true; }
        if cancel { running.job.cancel.cancel(); }
    }
}
