//! Clip → Prepare Remove background, in two steps:
//! 1. Picking: on the program monitor, click the subject (green dots); Alt-click what isn't it (red dots); click a
//!    dot again to take it away. The frame under the playhead is the one the clicks are on.
//! 2. Find subject: the cutout models (SAM 2.1 + BEN2, analysis/subject_masks.rs) find it there and follow it to
//!    both ends of the clip; the result is saved with the project as a cutout and named on the clip's Remove
//!    background, as one undo step. The preview and export then read it. A small window shows the progress with a
//!    Cancel button.

use super::theme;
use crate::analysis::subject_masks::{self as masks, ClipFrames};
use crate::editor::Editor;
use cutout::asset::{SourceIdentity, SubjectSeed};
use cutout::backend::SegmentationBackend;
use cutout::job::{FrameSource as _, JobHandle};
use editor_core::{Id, MediaKind};
use egui::{Color32, RichText};
use std::sync::Arc;

struct Running {
    job: JobHandle,
    clip: Id,
    media: Id,
    source: SourceIdentity,
    size: (u32, u32),
    seeds: Vec<SubjectSeed>,
    backend: Arc<dyn SegmentationBackend>,
}

/// The clicks so far, as fractions of the clip's picture.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Picking {
    pub clip: Id,
    pub include: Vec<(f32, f32)>,
    pub exclude: Vec<(f32, f32)>,
}

#[derive(Default)]
pub struct SubjectMasker {
    picking: Option<Picking>,
    running: Option<Running>,
}

/// The frame's size, the picture's size, the clip's placement now and its "original size" share.
type Geometry = ((f64, f64), (f64, f64), editor_core::ClipTransform, f64);

/// A click this close to a dot (in points) takes the dot away.
const DOT_HIT: f32 = 10.0;

impl SubjectMasker {
    /// Whether the clip is a video with a switched-on Remove background.
    pub fn can_prepare(editor: &Editor, clip: Id) -> bool {
        let p = editor.project();
        p.clip(clip).is_some_and(|c| masks::remove_background_effect(c).is_some()
            && p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video))
    }

    /// Starts picking the subject of the selected clip on the program monitor.
    pub fn start(&mut self, editor: &mut Editor) {
        let Some(id) = editor.selection.filter(|&c| Self::can_prepare(editor, c)) else { return };
        // Onto the clip, so its picture is on the monitor.
        if let Some(clip) = editor.project().clip(id) {
            let (start, end) = (clip.start, clip.end());
            let t = editor.playhead();
            if t < start || t >= end { editor.seek(start); }
        }
        editor.pause();
        self.picking = Some(Picking { clip: id, ..Default::default() });
    }

    pub fn is_running(&self) -> bool { self.running.is_some() || self.picking.is_some() }
    /// The models are running (picking leaves the keys working, to step to another frame).
    pub fn is_working(&self) -> bool { self.running.is_some() }

    /// The frame and picture sizes and the clip's placement now, for turning monitor points into picture points.
    fn geometry(editor: &Editor, clip: Id) -> Option<Geometry> {
        let p = editor.project();
        let c = p.clip(clip)?;
        let t = editor.playhead();
        if t < c.start || t >= c.end() { return None; }
        let item = p.media_item(c.media_id)?;
        let frame = (p.settings.width.max(1) as f64, p.settings.height.max(1) as f64);
        let picture = (item.width.max(1) as f64, item.height.max(1) as f64);
        let original = if p.settings.width > 0 && item.width > 0 { item.width as f64 / p.settings.width as f64 } else { 0.0 };
        Some((frame, picture, crate::render::keyframes::transform_at(c, t), original))
    }

    /// Over the program monitor (`area`: where the frame is drawn): the dots, the clicks, and the bar with Find
    /// subject and Cancel.
    pub fn overlay(&mut self, ui: &mut egui::Ui, area: egui::Rect, editor: &mut Editor) {
        let Some(picking) = self.picking.as_mut() else { return };
        if editor.project().clip(picking.clip).is_none() { self.picking = None; return; }
        let geometry = Self::geometry(editor, picking.clip);
        let to_screen = |u: f32, v: f32| -> Option<egui::Pos2> {
            let (frame, picture, transform, original) = geometry.as_ref()?;
            let place = crate::export::plan::placement(*picture, *frame, transform, *original);
            let (x, y) = place.apply(u as f64 * picture.0, v as f64 * picture.1);
            Some(egui::pos2(area.min.x + (x / frame.0) as f32 * area.width(), area.min.y + (y / frame.1) as f32 * area.height()))
        };
        let response = ui.interact(area, ui.id().with("subject-picking"), egui::Sense::click());
        if response.clicked() {
            if let (Some(pos), Some((frame, picture, transform, original))) = (response.interact_pointer_pos(), geometry.as_ref()) {
                // On a dot: take it away; else a new one.
                let near = |list: &Vec<(f32, f32)>| list.iter().position(|&(u, v)| to_screen(u, v).is_some_and(|d| d.distance(pos) < DOT_HIT));
                if let Some(i) = near(&picking.include) { picking.include.remove(i); }
                else if let Some(i) = near(&picking.exclude) { picking.exclude.remove(i); }
                else {
                    let at = ((pos.x - area.min.x) / area.width(), (pos.y - area.min.y) / area.height());
                    if let Some(point) = masks::picture_point(*frame, *picture, transform, *original, at) {
                        if ui.input(|i| i.modifiers.alt) { picking.exclude.push(point) } else { picking.include.push(point) }
                    }
                }
            }
        }
        let painter = ui.painter_at(area);
        for (list, colour) in [(&picking.include, Color32::from_rgb(80, 220, 120)), (&picking.exclude, Color32::from_rgb(235, 80, 80))] {
            for &(u, v) in list {
                if let Some(p) = to_screen(u, v) {
                    painter.circle_filled(p, 6.0, colour);
                    painter.circle_stroke(p, 6.0, egui::Stroke::new(1.5_f32, Color32::WHITE));
                }
            }
        }
        // The bar along the top of the picture.
        let bar = egui::Rect::from_min_size(area.min + egui::vec2(8.0, 8.0), egui::vec2((area.width() - 16.0).max(120.0), 40.0));
        let mut find = false;
        let mut cancel = false;
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(bar));
        egui::Frame::popup(child.style()).fill(theme::PANEL).inner_margin(6).corner_radius(4).show(&mut child, |ui| {
            ui.horizontal(|ui| {
                let hint = if geometry.is_none() { "Move the playhead onto the clip." }
                           else if picking.include.is_empty() { "Click the subject. Alt-click what isn't it." }
                           else { "Click more to refine; click a dot to remove it." };
                ui.label(RichText::new(hint).size(theme::SMALL_SIZE));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if super::widgets::accent_button(ui, "Find subject", "Find the subject here and follow it through the clip", !picking.include.is_empty() && geometry.is_some()).clicked() { find = true; }
                    if super::widgets::plain_button(ui, "Cancel", "Stop choosing the subject", true).clicked() { cancel = true; }
                });
            });
        });
        if ui.input(|i| i.key_pressed(egui::Key::Escape)) { cancel = true; }
        if cancel { self.picking = None; }
        if find {
            let picking = self.picking.take().expect("picking");
            self.find(editor, picking);
        }
    }

    /// Runs the models from the picked frame.
    fn find(&mut self, editor: &mut Editor, picking: Picking) {
        let (item, range, source_time) = {
            let p = editor.project();
            let Some(clip) = p.clip(picking.clip) else { return };
            let Some(item) = p.media_item(clip.media_id).cloned() else { return };
            (item, clip.source_range(), clip.source_time(editor.playhead()))
        };
        let backend = match masks::backend() {
            Ok(b) => b,
            Err(e) => { editor.show_message(e.to_string()); return; }
        };
        let path = editor.media_path(&item);
        let started = (|| -> Result<Running, String> {
            let source = SourceIdentity::of_file(&path).map_err(|e| format!("The video can't be read: {e}"))?;
            let mut frames = ClipFrames::open(&path, range)?;
            let list = frames.frames();
            if list.is_empty() { return Err("The clip has no frames to look at.".into()); }
            let start = masks::frame_index(&list, source_time);
            let size = masks::first_size(&mut frames)?;
            let request = masks::request(item.id, &source, list.len(), start, &picking.include, &picking.exclude);
            let at = list[start].0;
            let seeds = picking.include.iter().map(|&(x, y)| SubjectSeed { time: at, x: x as f64, y: y as f64 }).collect();
            let job = cutout::job::start(backend.clone(), Box::new(frames), request);
            Ok(Running { job, clip: picking.clip, media: item.id, source, size, seeds, backend: backend.clone() })
        })();
        match started {
            Ok(r) => self.running = Some(r),
            Err(why) => editor.show_message(why),
        }
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(running) = &self.running else { return };
        if let Some(result) = running.job.try_result() {
            let r = self.running.take().expect("running");
            let saved = masks::save(&editor.folder, r.media, r.source, r.size, r.seeds, r.backend.name(), r.backend.version(), &result);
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
                ui.label(RichText::new("The subject is followed through the clip once; then the preview and export draw it without waiting.")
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
