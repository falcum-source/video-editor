//! Clip → Prepare Remove background, in two steps:
//! 1. Picking: on the program monitor, click the subject (green dots); Alt-click what isn't it (red dots); click a
//!    dot again to take it away. The frame under the playhead is the one the clicks are on.
//! 2. Find subject: the cutout models (SAM 2.1 + BEN2, analysis/subject_masks.rs) find it there and follow it to
//!    both ends of the clip; the result is saved with the project as a cutout and named on the clip's Remove
//!    background, as one undo step. The preview and export then read it. A small window shows the progress with a
//!    Cancel button.
//! 3. Checking (Prepare Remove background on a clip that already has a cutout): the program monitor shows what is
//!    cut away tinted red, and a strip along its bottom shows the clip's frames (green found, amber unsure, red
//!    lost, blue corrected; click or drag it to scrub). "Correct here" goes back to picking on the frame under the
//!    playhead; Track from here finds the subject afresh there and follows it on to the clip's end (through any
//!    later corrections), keeping the earlier frames. The corrected cutout is saved as a new one, so undo goes
//!    back to the old.

use super::theme;
use crate::analysis::subject_masks::{self as masks, ClipFrames};
use crate::editor::Editor;
use cutout::asset::{MatteAsset, SourceIdentity, SubjectSeed};
use cutout::backend::{Prompt, SegmentationBackend};
use cutout::dmat::{FrameEntry, FrameFlags};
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
    /// A correction of this cutout from this frame on.
    correcting: Option<(Id, editor_core::Time)>,
}

/// Looking over a clip's cutout.
struct Checking {
    clip: Id,
    matte: Id,
    /// Its frames' times and flags.
    entries: Vec<FrameEntry>,
    /// The tint drawn over the picture, for the matte it was made from.
    tint: Option<(usize, egui::TextureHandle)>,
}

/// The clicks so far, as fractions of the clip's picture.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Picking {
    pub clip: Id,
    pub include: Vec<(f32, f32)>,
    pub exclude: Vec<(f32, f32)>,
    /// Correcting this cutout (from the frame picked on) rather than making a new one.
    pub correcting: Option<Id>,
}

#[derive(Default)]
pub struct SubjectMasker {
    picking: Option<Picking>,
    running: Option<Running>,
    checking: Option<Checking>,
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
        // A clip with a cutout already: look it over (and correct it); else choose the subject.
        let made = editor.project().clip(id).and_then(masks::remove_background_effect).and_then(masks::matte_of);
        match made.and_then(|m| Self::checking(editor, id, m)) {
            Some(c) => self.checking = Some(c),
            None => self.picking = Some(Picking { clip: id, ..Default::default() }),
        }
    }

    fn checking(editor: &Editor, clip: Id, matte: Id) -> Option<Checking> {
        let (_, file) = MatteAsset::load(&editor.folder, matte).ok()?;
        Some(Checking { clip, matte, entries: file.entries, tint: None })
    }

    pub fn is_running(&self) -> bool { self.running.is_some() || self.picking.is_some() || self.checking.is_some() }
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
        if self.checking.is_some() { return self.check_overlay(ui, area, editor); }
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
                           else if picking.include.is_empty() && picking.correcting.is_some() { "Click the subject on this frame. Alt-click what isn't it." }
                           else if picking.include.is_empty() { "Click the subject. Alt-click what isn't it." }
                           else { "Click more to refine; click a dot to remove it." };
                ui.label(RichText::new(hint).size(theme::SMALL_SIZE));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let (label, tip) = if picking.correcting.is_some() { ("Track from here", "Find the subject here and follow it on to the clip's end; earlier frames stay as they are") }
                                       else { ("Find subject", "Find the subject here and follow it through the clip") };
                    if super::widgets::accent_button(ui, label, tip, !picking.include.is_empty() && geometry.is_some()).clicked() { find = true; }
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

    /// Over the program monitor while checking: the cut-away part tinted, the strip of the clip's frames, and the
    /// bar with Correct here, Start over and Done.
    fn check_overlay(&mut self, ui: &mut egui::Ui, area: egui::Rect, editor: &mut Editor) {
        let Some(checking) = self.checking.as_mut() else { return };
        let Some(clip) = editor.project().clip(checking.clip).cloned() else { self.checking = None; return };
        let t = editor.playhead();
        let on_clip = t >= clip.start && t < clip.end();
        // The tint: red where the subject isn't, over the picture as the clip is placed.
        let matte = on_clip.then(|| masks::ClipMatte::for_clip(editor.project(), &clip)).flatten().and_then(|m| m.at(clip.source_time(t)));
        if let (Some(m), Some((frame, picture, transform, original))) = (matte.as_ref(), Self::geometry(editor, checking.clip)) {
            let key = Arc::as_ptr(m) as usize;
            if checking.tint.as_ref().is_none_or(|(k, _)| *k != key) {
                checking.tint = Some((key, ui.ctx().load_texture("cutout-check", tint_image(m), egui::TextureOptions::LINEAR)));
            }
            let place = crate::export::plan::placement(picture, frame, &transform, original);
            let corner = |u: f64, v: f64| {
                let (x, y) = place.apply(u * picture.0, v * picture.1);
                egui::pos2(area.min.x + (x / frame.0) as f32 * area.width(), area.min.y + (y / frame.1) as f32 * area.height())
            };
            let mut mesh = egui::Mesh::with_texture(checking.tint.as_ref().expect("just made").1.id());
            for (u, v) in [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)] {
                mesh.vertices.push(egui::epaint::Vertex { pos: corner(u, v), uv: egui::pos2(u as f32, v as f32), color: Color32::WHITE });
            }
            mesh.indices.extend([0, 1, 2, 0, 2, 3]);
            ui.painter_at(area).add(egui::Shape::mesh(mesh));
        }

        // The strip: the clip's frames as the cutout found them, along the bottom of the picture.
        let strip = egui::Rect::from_min_max(egui::pos2(area.min.x + 8.0, area.max.y - 30.0), egui::pos2(area.max.x - 8.0, area.max.y - 10.0));
        let length = clip.duration.0.max(1) as f32;
        let x_of = |time: editor_core::Time| strip.min.x + ((time - clip.start).0 as f32 / length).clamp(0.0, 1.0) * strip.width();
        let painter = ui.painter_at(area);
        painter.rect_filled(strip, 3.0, Color32::from_rgb(40, 40, 46));
        let range = clip.source_range();
        for e in checking.entries.iter().filter(|e| e.time + e.duration > range.start && e.time < range.end()) {
            let (a, b) = (clip.timeline_time_at_source(e.time.max(range.start)), clip.timeline_time_at_source((e.time + e.duration).min(range.end())));
            let (x0, x1) = (x_of(a.min(b)), x_of(a.max(b)).max(x_of(a.min(b)) + 1.0));
            painter.rect_filled(egui::Rect::from_min_max(egui::pos2(x0, strip.min.y + 3.0), egui::pos2(x1, strip.max.y - 3.0)), 0.0, flag_colour(e.flags));
        }
        if on_clip { painter.line_segment([egui::pos2(x_of(t), strip.min.y), egui::pos2(x_of(t), strip.max.y)], egui::Stroke::new(2.0_f32, Color32::WHITE)); }
        let response = ui.interact(strip, ui.id().with("cutout-strip"), egui::Sense::click_and_drag())
            .on_hover_text("The clip's frames: green found, amber unsure, red lost, blue corrected. Click or drag to look at one.");
        if let Some(pos) = response.interact_pointer_pos().filter(|_| response.clicked() || response.dragged()) {
            let share = ((pos.x - strip.min.x) / strip.width()).clamp(0.0, 1.0) as f64;
            let rate = editor.project().settings.frame_rate;
            let at = rate.floor(clip.start + clip.duration.scaled(share)).min(clip.end() - rate.frame()).max(clip.start);
            editor.seek(at);
        }

        // What this frame is, and the buttons.
        let here = on_clip.then(|| {
            let s = clip.source_time(t);
            checking.entries.iter().find(|e| s >= e.time && s < e.time + e.duration).map(|e| e.flags)
        }).flatten();
        let state = match (on_clip, here) {
            (false, _) => "Move the playhead onto the clip to look at its cutout.",
            (true, None) => "No cutout on this frame: the subject was lost before it. Correct here to follow it again.",
            (true, Some(f)) if f.has(FrameFlags::LOST) => "The subject is lost on this frame.",
            (true, Some(f)) if f.has(FrameFlags::UNCERTAIN) => "The subject is unsure on this frame: check its edge.",
            (true, Some(f)) if f.has(FrameFlags::CORRECTED) => "Corrected on this frame.",
            (true, Some(_)) => "Red is what Remove background cuts away. Wrong here? Correct it on this frame.",
        };
        let bar = egui::Rect::from_min_size(area.min + egui::vec2(8.0, 8.0), egui::vec2((area.width() - 16.0).max(120.0), 40.0));
        let (mut correct, mut over, mut done) = (false, false, false);
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(bar));
        egui::Frame::popup(child.style()).fill(theme::PANEL).inner_margin(6).corner_radius(4).show(&mut child, |ui| {
            ui.horizontal(|ui| {
                ui.label(RichText::new(state).size(theme::SMALL_SIZE));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if super::widgets::plain_button(ui, "Done", "Stop looking over the cutout", true).clicked() { done = true; }
                    if super::widgets::plain_button(ui, "Start over", "Choose the subject again and follow it through the whole clip", true).clicked() { over = true; }
                    if super::widgets::accent_button(ui, "Correct here", "Choose the subject again on this frame and follow it on from here", on_clip).clicked() { correct = true; }
                });
            });
        });
        if ui.input(|i| i.key_pressed(egui::Key::Escape)) { done = true; }
        let (clip_id, matte) = (checking.clip, checking.matte);
        if done || correct || over { self.checking = None; }
        if correct { self.picking = Some(Picking { clip: clip_id, correcting: Some(matte), ..Default::default() }); }
        if over { self.picking = Some(Picking { clip: clip_id, ..Default::default() }); }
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
            let at = list[start].0;
            let (request, correcting) = match picking.correcting {
                Some(old) => {
                    // The cutout's later corrections are found afresh on the way.
                    let (asset, _) = MatteAsset::load(&editor.folder, old).map_err(|e| format!("The cutout can't be read: {e}"))?;
                    let later = masks::prompts(&asset.seeds).into_iter().map(|(t, p)| (masks::frame_index(&list, t), p)).collect();
                    let prompt = Prompt { include: picking.include.clone(), exclude: picking.exclude.clone(), corrected: None };
                    (masks::correction_request(item.id, &source, list.len(), start, prompt, later, asset.correction_revision + 1), Some((old, at)))
                }
                None => (masks::request(item.id, &source, list.len(), start, &picking.include, &picking.exclude), None),
            };
            let seeds = masks::seeds(at, &picking.include, &picking.exclude);
            let job = cutout::job::start(backend.clone(), Box::new(frames), request);
            Ok(Running { job, clip: picking.clip, media: item.id, source, size, seeds, backend: backend.clone(), correcting })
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
            let saved = match r.correcting {
                Some((old, at)) => masks::save_corrected(&editor.folder, old, at, r.seeds, &result),
                None => masks::save(&editor.folder, r.media, r.source, r.size, r.seeds, r.backend.name(), r.backend.version(), &result),
            };
            match saved {
                Ok(matte) => {
                    let name = if r.correcting.is_some() { "Correct cutout" } else { "Remove background" };
                    let done = editor.apply_change(name, |p| masks::set_matte(p, r.clip, matte));
                    if done.is_some() {
                        editor.show_message(match r.correcting {
                            Some(_) => format!("The subject was followed again in {} frames from the corrected one; the frames before it are kept.", result.frames.len()),
                            None => format!("The subject was found in {} frames: Remove background now draws it.", result.frames.len()),
                        });
                        // Back to looking it over, with the new frames.
                        if r.correcting.is_some() { self.checking = Self::checking(editor, r.clip, matte); }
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

/// A frame's colour on the strip, by what the cutout found there.
fn flag_colour(flags: FrameFlags) -> Color32 {
    if flags.has(FrameFlags::LOST) { Color32::from_rgb(220, 70, 70) }
    else if flags.has(FrameFlags::CORRECTED) { Color32::from_rgb(90, 150, 240) }
    else if flags.has(FrameFlags::UNCERTAIN) { Color32::from_rgb(240, 180, 60) }
    else { Color32::from_rgb(80, 190, 110) }
}

/// The cut-away part of a matte as a picture to lay over the frame: red, half see-through, where the subject isn't
/// (at most 640 pixels wide).
fn tint_image(m: &cutout::Matte) -> egui::ColorImage {
    let step = (m.width as usize).div_ceil(640).max(1);
    let (w, h) = ((m.width as usize / step).max(1), (m.height as usize / step).max(1));
    let mut pixels = Vec::with_capacity(w * h);
    for y in 0..h {
        for x in 0..w {
            let v = m.values[(y * step).min(m.height as usize - 1) * m.width as usize + (x * step).min(m.width as usize - 1)] as f32 / 65535.0;
            pixels.push(Color32::from_rgba_unmultiplied(230, 40, 40, ((1.0 - v) * 140.0) as u8));
        }
    }
    egui::ColorImage { size: [w, h], source_size: egui::vec2(w as f32, h as f32), pixels }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_tint_is_red_where_the_subject_isnt() {
        let m = cutout::Matte::from_coverage(4, 2, cutout::Precision::Bits8, &[1.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0]);
        let img = tint_image(&m);
        assert_eq!(img.size, [4, 2]);
        assert_eq!(img.pixels[0].a(), 0);
        assert!(img.pixels[3].a() > 100 && img.pixels[3].r() > 100);
        assert_eq!(flag_colour(FrameFlags(FrameFlags::LOST | FrameFlags::CORRECTED)), Color32::from_rgb(220, 70, 70));
    }
}
