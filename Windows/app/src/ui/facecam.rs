//! Clip → Facecam…, as the iPad's: a webcam clip cropped to the face and put in a corner of the frame over the game
//! (cut to a rectangle, rounded or a circle), or a vertical-video split with the face across the top and the game
//! below (the core's `apply_facecam` and `apply_facecam_split`, one undo step each).
//!
//! The iPad finds the face with Apple's Vision. There is no face finder on Windows yet, so "Guess the face" takes
//! the busiest part of the picture (the same guess auto reframe makes) as a head-and-shoulders box, and the box can
//! be moved with the sliders; the picture shows nothing until applied, so guess, apply, and undo to try again.

use super::analysis_jobs::{Finished, JobSlot};
use super::widgets;
use crate::analysis::frames::{self, FrameRequest, Gray};
use crate::analysis::job::{AnalysisError, Job};
use crate::analysis::reframe::centre_of_interest;
use crate::analysis::tracking::READING_SIZE;
use crate::editor::Editor;
use editor_core::layouts::{LayoutCorner, LayoutOptions, LayoutShape, PictureBox};
use editor_core::{Id, MediaKind, Time};

#[derive(Clone, Copy, Debug, PartialEq)]
struct Ask {
    clip: Id,
    split: bool,
    /// The face: its centre from the picture's centre, and its width, in picture widths.
    x: f64,
    y: f64,
    width: f64,
    corner: LayoutCorner,
    /// The facecam's width as a share of the frame (corner mode); the face's share of the frame's height (split).
    size: f64,
    shape: LayoutShape,
    slide: bool,
}

#[derive(Default)]
pub struct FacecamPanel {
    window: Option<Ask>,
    job: JobSlot<PictureBox>,
}

impl FacecamPanel {
    pub fn can(&self, editor: &Editor) -> bool {
        let p = editor.project();
        editor.selected_clip().is_some_and(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)
            && p.locate(c.id).is_some_and(|(t, _)| !p.tracks[t].locked))
    }

    pub fn open(&mut self, editor: &Editor) {
        let Some(clip) = editor.selected_clip() else { return };
        self.window = Some(Ask { clip: clip.id, split: false, x: 0.0, y: -0.05, width: 0.45, corner: LayoutCorner::BottomLeft, size: 0.25,
                                 shape: LayoutShape::Circle, slide: false });
    }

    pub fn close(&mut self) { self.window = None; }

    pub fn busy(&self) -> Option<f64> { self.job.progress() }

    fn guess(&mut self, editor: &mut Editor) {
        let Some(ask) = self.window else { return };
        let p = editor.project();
        let Some(clip) = p.clip(ask.clip).cloned() else { return };
        let Some(item) = p.media_item(clip.media_id).cloned() else { return };
        // Around the playhead when it is on the clip, else its start.
        let at = editor.playhead().clamped(clip.start, clip.end());
        let source_time = clip.source_time(at);
        let path = editor.media_path(&item);
        let job = Job::spawn("face", move |_cancel, progress| {
            let mut source = frames::open_video(&path, FrameRequest::analysis(READING_SIZE))?;
            source.seek(source_time)?;
            let frame = source.next_frame()?.ok_or(AnalysisError::NoVideo)?;
            progress(0.8);
            let b = centre_of_interest(&Gray::from_rgba(frame.width, frame.height, &frame.rgba));
            // Head and shoulders: a little above the busiest spot, about two heads wide.
            let width = (b.width * 1.6).clamp(0.25, 0.7);
            Ok(PictureBox::new(b.center_x, (b.center_y - 0.05).clamp(-0.4, 0.4), width, width))
        });
        self.job.start("Looking for the face…", job);
    }

    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(b) => if let Some(a) = &mut self.window { a.x = b.center_x; a.y = b.center_y; a.width = b.width; },
                Finished::Failed(why) => editor.show_message(why),
                Finished::Cancelled => {}
            }
        }
        let Some(mut ask) = self.window else { return };
        let (mut close, mut guess, mut apply) = (false, false, false);
        let mut open = true;
        egui::Window::new("Facecam").open(&mut open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_intro(ui, "Puts a webcam clip over the game: cropped to the face in a corner, or the face across the top of a vertical video with the game below.");
            widgets::dialog_heading(ui, "Layout");
            widgets::dialog_row(ui, "Style", |ui| {
                ui.selectable_value(&mut ask.split, false, "In a corner");
                ui.selectable_value(&mut ask.split, true, "Split: face on top");
            });
            widgets::dialog_heading(ui, "The face in the picture");
            widgets::dialog_row(ui, "Across", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.x, -0.4..=0.4)), "Across"); });
            widgets::dialog_row(ui, "Down", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.y, -0.4..=0.4)), "Down"); });
            widgets::dialog_row(ui, "Width", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.width, 0.15..=1.0)), "Width"); });
            widgets::dialog_row(ui, "", |ui| {
                if widgets::plain_button(ui, "Guess the face", "Take the busiest part of the picture at the playhead as the face", !self.job.is_running()).clicked() { guess = true; }
            });
            self.job.progress_ui(ui);
            widgets::dialog_heading(ui, "Placing it");
            if ask.split {
                widgets::dialog_row(ui, "Face share", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.size, 0.15..=0.85)), "Face share"); });
                widgets::dialog_hint(ui, "How much of the height the face takes.");
            } else {
                widgets::dialog_row(ui, "Corner", |ui| {
                    egui::ComboBox::from_id_salt("facecam corner").selected_text(ask.corner.title()).width(180.0).show_ui(ui, |ui| {
                        for c in LayoutCorner::ALL { ui.selectable_value(&mut ask.corner, c, c.title()); }
                    });
                });
                widgets::dialog_row(ui, "Shape", |ui| {
                    egui::ComboBox::from_id_salt("facecam shape").selected_text(ask.shape.title()).width(180.0).show_ui(ui, |ui| {
                        for s in LayoutShape::ALL { ui.selectable_value(&mut ask.shape, s, s.title()); }
                    });
                });
                widgets::dialog_row(ui, "Size", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.size, 0.1..=0.6)), "Size"); });
            }
            widgets::dialog_row(ui, "Slide", |ui| { ui.checkbox(&mut ask.slide, "Slide in from the edge"); });
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some(("Apply", true)));
            if buttons.primary { apply = true; }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        self.window = Some(ask);
        if guess { self.guess(editor); }
        if apply {
            let ok = apply_ask(editor, &ask);
            if ok { self.window = None; }
        }
        if close || !open { self.job.cancel(); self.window = None; }
    }
}

/// Carries out the layout; false (and the reason shown) when the core refuses.
fn apply_ask(editor: &mut Editor, a: &Ask) -> bool {
    // A square in the picture's own pixels, so a circle comes out round.
    let (w, h) = editor.project().clip(a.clip).and_then(|c| editor.project().media_item(c.media_id)).map_or((16.0, 9.0), |m| (m.width.max(1) as f64, m.height.max(1) as f64));
    let face = PictureBox::new(a.x, a.y, a.width, (a.width * w / h).min(1.0));
    let mut options = LayoutOptions::default();
    if a.slide { options.slide_in = Some(Time::seconds(0.4)); }
    let (clip, split) = (a.clip, a.split);
    let (corner, size, shape, share) = (a.corner, a.size, a.shape, a.size);
    let mut said = None;
    let ok = if split {
        editor.edit("Facecam split", |p| p.apply_facecam_split(clip, face, None, share, options).map(|_| ()).map_err(|e| { said = Some(e.to_string()); e }))
    } else {
        editor.edit("Facecam", |p| p.apply_facecam(clip, Some(face), corner, size, shape, options).map_err(|e| { said = Some(e.to_string()); e }))
    };
    if !ok { if let Some(why) = said { editor.show_message(why); } }
    ok
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_facecam_goes_in_a_corner_in_one_undo_step_and_the_split_makes_a_copy() {
        let folder = std::env::temp_dir().join(format!("destinova-facecam-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let clip = e.project().tracks[0].clips[0].id;
        let mut ask = Ask { clip, split: false, x: 0.0, y: -0.05, width: 0.4, corner: LayoutCorner::TopRight, size: 0.25, shape: LayoutShape::Circle, slide: true };
        assert!(apply_ask(&mut e, &ask));
        assert_eq!(e.undo_name(), Some("Facecam"));
        let c = e.project().clip(clip).unwrap();
        assert!(c.transform.x > 0.0 && c.transform.y < 0.0, "{:?}", c.transform);
        e.undo();
        let clips = |e: &Editor| e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        let before = clips(&e);
        ask.split = true;
        ask.size = 0.4;
        assert!(apply_ask(&mut e, &ask));
        assert_eq!(e.undo_name(), Some("Facecam split"));
        assert!(clips(&e) > before);
    }
}
