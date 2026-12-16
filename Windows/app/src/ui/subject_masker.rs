//! Clip → Remove background (cutout)… (also in a clip's right-click menu and Effect Controls), in two steps:
//! 1. Picking: on the program monitor, click the subject (green dots); Alt-click what isn't it (red dots); click a
//!    dot again to take it away. The frame under the playhead is the one the clicks are on.
//! 2. Find subject: the cutout models (SAM 2.1 + BEN2, analysis/subject_masks.rs) find it there and follow it to
//!    both ends of the clip; the result is saved with the project as a cutout and named on the clip's Remove
//!    background, as one undo step. The preview and export then read it. A small window shows the progress with a
//!    Cancel button.
//! 3. Checking (Remove background on a clip that already has a cutout): the program monitor shows what is
//!    cut away tinted red, and a strip along its bottom shows the clip's frames (green found, amber unsure, red
//!    lost, blue corrected; click or drag it to scrub). "Correct here" goes back to picking on the frame under the
//!    playhead; Track from here finds the subject afresh there and follows it on to the clip's end (through any
//!    later corrections) and back to halfway to the previous one; the frames nearer that stay as they were. While
//!    correcting, a Keep or Remove brush paints the matte on that frame instead of (or as well as) clicking points. The corrected cutout is saved as a new one, so undo goes
//!    back to the old.

use super::theme;
use crate::analysis::subject_masks::{self as masks, ClipFrames};
use crate::editor::Editor;
use cutout::asset::{CorrectionStroke, MatteAsset, SourceIdentity, StrokeMode, SubjectSeed};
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
    /// A correction of this cutout from this frame on, and its brush strokes.
    correcting: Option<(Id, editor_core::Time)>,
    strokes: Vec<CorrectionStroke>,
}

/// Looking over a clip's cutout.
struct Checking {
    clip: Id,
    matte: Id,
    /// Its frames' times and flags.
    entries: Vec<FrameEntry>,
}

/// The clicks so far, as fractions of the clip's picture.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Picking {
    pub clip: Id,
    pub include: Vec<(f32, f32)>,
    pub exclude: Vec<(f32, f32)>,
    /// Correcting this cutout (from the frame picked on) rather than making a new one.
    pub correcting: Option<Id>,
    /// Brush strokes painted while correcting (their time is set when the job starts).
    pub strokes: Vec<CorrectionStroke>,
    /// Painting with the brush (keep or remove) instead of clicking points; its radius, a share of the height.
    pub brush: Option<StrokeMode>,
    pub radius: f64,
    /// How the subject is chosen: a point (hovering shows what it would pick), a box, or a lasso.
    pub tool: SelectTool,
    /// The lasso's shape itself is the selection (no model), its edge softened.
    pub exact_lasso: bool,
    /// What the next click, box or lasso does to the selection there is: replace it, add to it, take from it.
    pub mode: cutout::select::Combine,
    /// The box round the subject asked for, with the points (fractions of the picture).
    pub bbox: Option<[f32; 4]>,
    /// The selection so far, as the model (or the lasso) gave it: what Looks right uses.
    pub selection: Option<Selection>,
    /// The selection before the prompt being refined now, and how that prompt's answer joins it.
    pub base: Option<Selection>,
    pub joins: cutout::select::Combine,
    /// A box or lasso being drawn (picture fractions).
    pub drawing: Vec<(f32, f32)>,
}

/// How the subject is chosen on the frame.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SelectTool { #[default] Point, Box, Lasso }

/// A chosen part of the frame: coverage 0…1 at the frame's (working) size.
#[derive(Clone, Debug, PartialEq)]
pub struct Selection { pub coverage: Arc<Vec<f32>>, pub size: (u32, u32) }

impl Selection {
    pub fn matte(&self) -> cutout::Matte { cutout::Matte::from_coverage(self.size.0, self.size.1, cutout::Precision::Bits8, &self.coverage) }
    fn is_empty(&self) -> bool { cutout::select::share(&self.coverage) < 0.0005 }
}

/// A prediction asked for: for the pointer, or the prompt being refined.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Asked { Hover(u64), Prompt(u64) }

#[derive(Default)]
pub struct SubjectMasker {
    picking: Option<Picking>,
    running: Option<Running>,
    checking: Option<Checking>,
    /// The tint drawn over the picture, for the matte it was made from.
    tint: Option<(usize, egui::TextureHandle)>,
    /// The model answering hover and clicks on the picked frame (object_select.rs), and what was asked of it.
    selector: Option<super::object_select::Selector>,
    asked: Vec<Asked>,
    /// The object under the pointer, and the pictures of it and of the selection laid over the frame.
    hover: Option<Selection>,
    hover_texture: Option<(usize, egui::TextureHandle)>,
    chosen_texture: Option<(usize, egui::TextureHandle)>,
}

/// The brush's size when none was chosen: 3 % of the picture's height.
const BRUSH: f64 = 0.03;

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

    /// Why "Remove background (cutout)" can't run on the clip now, in words for a tooltip; None when it can (a
    /// video clip on an unlocked track: the effect is put on it first if it hasn't got one).
    pub fn cutout_blocked(editor: &Editor, clip: Option<Id>) -> Option<&'static str> {
        let p = editor.project();
        let Some(c) = clip.and_then(|id| p.clip(id)) else { return Some("Select a video clip on the timeline first") };
        if !p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video) {
            return Some("Only a video clip can be cut out (not a picture, title or sound)");
        }
        let Some((t, _)) = p.locate(c.id) else { return Some("Select a video clip on the timeline first") };
        if p.tracks[t].kind != editor_core::TrackKind::Video { return Some("Only a clip on a video track can be cut out"); }
        if p.tracks[t].locked { return Some("The clip's track is locked"); }
        None
    }

    /// "Remove background (cutout)…": puts a Remove background effect on the selected video clip if it has none,
    /// then starts picking its subject (or looks over the cutout it has).
    pub fn cut_out(&mut self, editor: &mut Editor) {
        let Some(id) = editor.selection else { return };
        if Self::cutout_blocked(editor, Some(id)).is_some() { return; }
        let has_effect = editor.project().clip(id).is_some_and(|c| masks::remove_background_effect(c).is_some());
        if !has_effect && !editor.edit("Remove background", |p| p.add_effect("removeBackground", id).map(|_| ())) { return; }
        self.start(editor);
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

    /// The build's screenshot of choosing the subject: picking on the selected clip, a lasso drawn round the
    /// middle of the picture and shown as chosen (the rest dimmed), and the pointer's object as if hovered.
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        let Some(id) = editor.selection else { return };
        let ring = |cx: f32, cy: f32, rx: f32, ry: f32| (0..48).map(|k| {
            let a = k as f32 / 48.0 * std::f32::consts::TAU;
            (cx + rx * a.cos(), cy + ry * a.sin())
        }).collect::<Vec<_>>();
        let size = (640, 360);
        let chosen = cutout::select::lasso_matte(&ring(0.5, 0.5, 0.22, 0.32), size.0, size.1, 2.0).coverage();
        let hover = cutout::select::lasso_matte(&ring(0.78, 0.35, 0.1, 0.14), size.0, size.1, 1.0).coverage();
        self.picking = Some(Picking { clip: id, tool: SelectTool::Lasso, exact_lasso: true,
            selection: Some(Selection { coverage: Arc::new(chosen), size }), ..Default::default() });
        self.hover = Some(Selection { coverage: Arc::new(hover), size });
    }

    fn checking(editor: &Editor, clip: Id, matte: Id) -> Option<Checking> {
        let (_, file) = MatteAsset::load(&editor.folder, matte).ok()?;
        Some(Checking { clip, matte, entries: file.entries })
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

    /// Over the program monitor (`area`: where the frame is drawn), as Photoshop's Object Selection: hovering shows
    /// the object under the pointer; a click chooses it (Shift adds a point on it, Alt one off it); a box or a lasso
    /// chooses what is inside; Add and Subtract join a new choice to the one there is. The choice shows with the
    /// rest dimmed, and nothing is cut until Looks right; then it is followed through the clip.
    pub fn overlay(&mut self, ui: &mut egui::Ui, area: egui::Rect, editor: &mut Editor) {
        use cutout::select::Combine;
        if self.checking.is_some() { return self.check_overlay(ui, area, editor); }
        let Some(picking) = self.picking.as_mut() else { return };
        if editor.project().clip(picking.clip).is_none() { self.picking = None; return; }
        let geometry = Self::geometry(editor, picking.clip);
        // The frame under the playhead, encoded once for the model (again when the playhead moves to another).
        let selector = self.selector.get_or_insert_with(super::object_select::Selector::start);
        if let (Some(clip), true) = (editor.project().clip(picking.clip).cloned(), geometry.is_some()) {
            if let Some(item) = editor.project().media_item(clip.media_id).cloned() {
                let rate = editor.project().settings.frame_rate;
                let time = clip.source_time(rate.floor(editor.playhead()));
                selector.show_frame(super::object_select::FrameKey { path: editor.media_path(&item), range: clip.source_range(), time });
            }
        }
        // Answers in: the pointer's object, or the prompt's (joined to what was chosen before it).
        for answer in selector.answers() {
            if let super::object_select::Answer::Mask { id, coverage, size } = answer {
                let got = Selection { coverage: Arc::new(coverage), size };
                if self.asked.contains(&Asked::Hover(id)) { self.hover = Some(got); }
                else if self.asked.contains(&Asked::Prompt(id)) {
                    let joined = match &picking.base {
                        Some(base) if base.size == got.size => Selection { coverage: Arc::new(cutout::select::combine(&base.coverage, &got.coverage, picking.joins)), size: got.size },
                        _ if picking.joins == Combine::Subtract => Selection { coverage: Arc::new(vec![0.0; got.coverage.len()]), size: got.size },
                        _ => got,
                    };
                    picking.selection = Some(joined);
                }
                self.asked.retain(|a| !matches!(a, Asked::Hover(i) | Asked::Prompt(i) if *i <= id));
            }
        }
        let model_ready = selector.ready.is_some();
        let to_screen = |u: f32, v: f32| -> Option<egui::Pos2> {
            let (frame, picture, transform, original) = geometry.as_ref()?;
            let place = crate::export::plan::placement(*picture, *frame, transform, *original);
            let (x, y) = place.apply(u as f64 * picture.0, v as f64 * picture.1);
            Some(egui::pos2(area.min.x + (x / frame.0) as f32 * area.width(), area.min.y + (y / frame.1) as f32 * area.height()))
        };
        let picture_at = |pos: egui::Pos2| -> Option<(f32, f32)> {
            let (frame, picture, transform, original) = geometry.as_ref()?;
            let at = ((pos.x - area.min.x) / area.width(), (pos.y - area.min.y) / area.height());
            masks::picture_point(*frame, *picture, transform, *original, at)
        };
        if picking.correcting.is_some() && picking.selection.is_none() {
            if let Some(clip) = editor.project().clip(picking.clip).cloned() { draw_tint(&mut self.tint, ui, area, editor, &clip); }
        }
        let response = ui.interact(area, ui.id().with("subject-picking"), egui::Sense::click_and_drag());
        let (shift, alt) = ui.input(|i| (i.modifiers.shift, i.modifiers.alt));
        // A new prompt for the model: from scratch, joined to the selection there is as `mode` says.
        let mut ask: Option<cutout::backend::Prompt> = None;
        let fresh = |picking: &mut Picking, mode: Combine| {
            picking.base = if mode == Combine::Replace { None } else { picking.selection.clone() };
            picking.joins = mode;
            picking.include.clear();
            picking.exclude.clear();
            picking.bbox = None;
        };
        if let Some(mode) = picking.brush {
            // Painting: a drag is a stroke, a click a dab.
            let radius = if picking.radius > 0.0 { picking.radius } else { BRUSH };
            if let Some(point) = response.interact_pointer_pos().and_then(picture_at).map(|(u, v)| [u as f64, v as f64]) {
                if response.drag_started() || response.clicked() {
                    picking.strokes.push(CorrectionStroke { time: editor_core::Time::ZERO, mode, radius, points: vec![point] });
                } else if response.dragged() {
                    if let Some(s) = picking.strokes.last_mut() { s.points.push(point); }
                }
            }
        } else {
            match picking.tool {
                SelectTool::Point => {
                    if response.clicked() {
                        if let Some(pos) = response.interact_pointer_pos() {
                            let near = |list: &Vec<(f32, f32)>| list.iter().position(|&(u, v)| to_screen(u, v).is_some_and(|d| d.distance(pos) < DOT_HIT));
                            if let Some(i) = near(&picking.include) { picking.include.remove(i); }
                            else if let Some(i) = near(&picking.exclude) { picking.exclude.remove(i); }
                            else if let Some(point) = picture_at(pos) {
                                // Shift: one more point on this object; Alt: one off it; else a new choice.
                                if shift { picking.include.push(point) }
                                else if alt { picking.exclude.push(point) }
                                else { fresh(picking, picking.mode); picking.include.push(point); }
                            }
                            ask = Some(prompt_of(picking));
                        }
                    }
                }
                SelectTool::Box | SelectTool::Lasso => {
                    if let Some(point) = response.interact_pointer_pos().and_then(picture_at) {
                        if response.drag_started() { picking.drawing = vec![point]; }
                        else if response.dragged() {
                            if picking.tool == SelectTool::Box { picking.drawing.truncate(1); }
                            picking.drawing.push(point);
                        }
                    }
                    if response.drag_stopped() && picking.drawing.len() >= 2 {
                        let shape = std::mem::take(&mut picking.drawing);
                        let mode = if shift { Combine::Add } else if alt { Combine::Subtract } else { picking.mode };
                        fresh(picking, mode);
                        if picking.tool == SelectTool::Box {
                            picking.bbox = cutout::select::bounds(&shape);
                            ask = Some(prompt_of(picking));
                        } else if picking.exact_lasso {
                            // The shape itself, at the frame's size, its edge softened: no model needed.
                            let size = selector.ready.unwrap_or((1024, 576));
                            let drawn = cutout::select::lasso_matte(&shape, size.0, size.1, size.0 as f32 / 400.0).coverage();
                            let joined = match &picking.base {
                                Some(base) if base.size == size => cutout::select::combine(&base.coverage, &drawn, mode),
                                _ => drawn,
                            };
                            picking.selection = Some(Selection { coverage: Arc::new(joined), size });
                            picking.base = picking.selection.clone();
                        } else {
                            let p = cutout::select::lasso_prompt(&shape, 6);
                            picking.bbox = p.bbox;
                            picking.include = p.include;
                            ask = Some(prompt_of(picking));
                        }
                    }
                }
            }
        }
        if let Some(prompt) = ask.filter(|p| !p.include.is_empty() || p.bbox.is_some()) {
            let id = selector.predict(prompt);
            self.asked.push(Asked::Prompt(id));
        }
        // Hovering with the point tool: the object the pointer would choose (with Shift, as a point added to it).
        let hovering = picking.tool == SelectTool::Point && picking.brush.is_none() && !response.dragged();
        match response.hover_pos().filter(|_| hovering).and_then(picture_at) {
            Some(point) => {
                let prompt = if shift { let mut p = prompt_of(picking); p.include.push(point); p }
                             else if alt { let mut p = prompt_of(picking); p.exclude.push(point); p }
                             else { cutout::backend::Prompt { include: vec![point], ..Default::default() } };
                if let Some(id) = selector.hover(prompt) { self.asked.push(Asked::Hover(id)); }
                ui.ctx().request_repaint_after(super::object_select::HOVER_EVERY);
            }
            None => self.hover = None,
        }
        if !self.asked.is_empty() { ui.ctx().request_repaint_after(std::time::Duration::from_millis(30)); }

        // The selection (rest dimmed, bright edge) and the pointer's object (a light wash) over the frame.
        let clip = editor.project().clip(picking.clip).cloned();
        if let Some(clip) = &clip {
            if let Some(sel) = &picking.selection {
                lay_over(&mut self.chosen_texture, ui, area, editor, clip, sel, super::object_select::Look::Chosen);
            }
            if let Some(h) = &self.hover {
                lay_over(&mut self.hover_texture, ui, area, editor, clip, h, super::object_select::Look::Hover);
            }
        }
        let painter = ui.painter_at(area);
        // The strokes, as wide as they paint.
        let height = match (to_screen(0.0, 0.0), to_screen(0.0, 1.0)) { (Some(a), Some(b)) => a.distance(b), _ => 0.0 };
        for s in &picking.strokes {
            let colour = if s.mode == StrokeMode::Add { Color32::from_rgba_unmultiplied(80, 220, 120, 110) } else { Color32::from_rgba_unmultiplied(235, 80, 80, 110) };
            let r = (s.radius as f32 * height).max(1.0);
            let points: Vec<egui::Pos2> = s.points.iter().filter_map(|p| to_screen(p[0] as f32, p[1] as f32)).collect();
            for w in points.windows(2) { painter.line_segment([w[0], w[1]], egui::Stroke::new(2.0 * r, colour)); }
            for p in &points { painter.circle_filled(*p, r, colour); }
        }
        // The box or lasso being drawn, and the box asked for.
        let ants = egui::Stroke::new(1.5_f32, Color32::WHITE);
        let shape: Vec<egui::Pos2> = picking.drawing.iter().filter_map(|&(u, v)| to_screen(u, v)).collect();
        if picking.tool == SelectTool::Box && shape.len() >= 2 {
            painter.rect_stroke(egui::Rect::from_two_pos(shape[0], shape[shape.len() - 1]), 0, ants, egui::StrokeKind::Middle);
        } else if shape.len() >= 2 {
            painter.add(egui::Shape::line(shape, ants));
        }
        if let Some([x0, y0, x1, y1]) = picking.bbox {
            if let (Some(a), Some(b)) = (to_screen(x0, y0), to_screen(x1, y1)) {
                painter.rect_stroke(egui::Rect::from_two_pos(a, b), 0, egui::Stroke::new(1.0_f32, Color32::from_white_alpha(150)), egui::StrokeKind::Middle);
            }
        }
        for (list, colour) in [(&picking.include, Color32::from_rgb(80, 220, 120)), (&picking.exclude, Color32::from_rgb(235, 80, 80))] {
            for &(u, v) in list {
                if let Some(p) = to_screen(u, v) {
                    painter.circle_filled(p, 5.0, colour);
                    painter.circle_stroke(p, 5.0, egui::Stroke::new(1.5_f32, Color32::WHITE));
                }
            }
        }

        // The bar along the top: the tools, then what to do.
        let bar = egui::Rect::from_min_size(area.min + egui::vec2(8.0, 8.0), egui::vec2((area.width() - 16.0).max(120.0), 72.0));
        let (mut find, mut cancel) = (false, false);
        let has_selection = picking.selection.as_ref().is_some_and(|s| !s.is_empty());
        let problem = selector.problem.clone();
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(bar));
        egui::Frame::popup(child.style()).fill(*theme::PANEL).inner_margin(6).corner_radius(crate::ui::theme::corner(4)).show(&mut child, |ui| {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 2.0;
                let tool = |ui: &mut egui::Ui, icon: &str, label: &str, on: bool| super::widgets::tool_toggle(ui, icon, label, on).clicked();
                if tool(ui, super::icons::POINTER, "Object: hover to see it, click to choose it (Shift adds a point, Alt one off it)", picking.tool == SelectTool::Point && picking.brush.is_none()) { picking.tool = SelectTool::Point; picking.brush = None; }
                if tool(ui, super::icons::SQUARE_PLUS, "Box: drag a box round the subject", picking.tool == SelectTool::Box && picking.brush.is_none()) { picking.tool = SelectTool::Box; picking.brush = None; }
                if tool(ui, super::icons::SLASH, "Lasso: draw round the subject", picking.tool == SelectTool::Lasso && picking.brush.is_none()) { picking.tool = SelectTool::Lasso; picking.brush = None; }
                if picking.tool == SelectTool::Lasso {
                    ui.add_space(4.0);
                    ui.checkbox(&mut picking.exact_lasso, "Exactly as drawn").on_hover_text("The lasso's own shape is the selection, its edge softened (no model)");
                }
                super::widgets::tool_divider(ui);
                for (label, mode, tip) in [("New", Combine::Replace, "A click, box or lasso chooses afresh"),
                                           ("Add to selection", Combine::Add, "The next click, box or lasso adds to what is chosen (or hold Shift)"),
                                           ("Subtract", Combine::Subtract, "The next click, box or lasso takes from what is chosen (or hold Alt)")] {
                    if ui.selectable_label(picking.mode == mode, label).on_hover_text(tip).clicked() { picking.mode = mode; }
                }
            });
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                let hint = if geometry.is_none() { "Move the playhead onto the clip.".to_string() }
                           else if picking.brush == Some(StrokeMode::Add) { "Paint over what belongs to the subject.".to_string() }
                           else if picking.brush == Some(StrokeMode::Subtract) { "Paint over what should be cut away.".to_string() }
                           else if let Some(why) = problem.as_ref().filter(|_| !model_ready) { why.clone() }
                           else if has_selection { "Is the bright edge round the subject? Looks right follows it through the clip.".to_string() }
                           else { match picking.tool {
                               SelectTool::Point => "Hover over the subject to see it, click to choose it.",
                               SelectTool::Box => "Drag a box round the subject.",
                               SelectTool::Lasso => "Draw round the subject.",
                           }.to_string() };
                // The buttons first (at the right), the hint in the room left, cut short with "…" if need be.
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let (label, tip) = if picking.correcting.is_some() { ("Looks right: track from here", "Follow the chosen subject on from this frame; earlier frames stay as they are") }
                                       else { ("Looks right: remove background", "Follow the chosen subject through the clip and cut away the rest") };
                    // Without the model's preview (not installed yet), the clicked points are enough to start.
                    let ready = has_selection || (!model_ready && !picking.include.is_empty()) || !picking.strokes.is_empty();
                    if super::widgets::accent_button(ui, label, tip, ready && geometry.is_some()).clicked() { find = true; }
                    if super::widgets::plain_button(ui, "Cancel", "Stop choosing the subject; nothing is cut", true).clicked() { cancel = true; }
                    ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                        ui.add(egui::Label::new(RichText::new(&hint).size(theme::SMALL_SIZE)).truncate()).on_hover_text(&hint);
                    });
                });
            });
        });
        // Correcting: points or a brush, its size, and undoing the last stroke.
        if picking.correcting.is_some() {
            let tools = egui::Rect::from_min_size(bar.min + egui::vec2(0.0, bar.height() + 6.0), egui::vec2(bar.width().min(520.0), 36.0));
            let mut child = ui.new_child(egui::UiBuilder::new().max_rect(tools));
            egui::Frame::popup(child.style()).fill(*theme::PANEL).inner_margin(4).corner_radius(crate::ui::theme::corner(4)).show(&mut child, |ui| {
                ui.horizontal(|ui| {
                    for (label, tool, tip) in [("Choose", None, "Choose the subject with the tools above"),
                                               ("Keep brush", Some(StrokeMode::Add), "Paint what belongs to the subject"),
                                               ("Remove brush", Some(StrokeMode::Subtract), "Paint what should be cut away")] {
                        if ui.selectable_label(picking.brush == tool, label).on_hover_text(tip).clicked() { picking.brush = tool; }
                    }
                    if picking.brush.is_some() {
                        let mut size = if picking.radius > 0.0 { picking.radius } else { BRUSH } * 100.0;
                        ui.add(egui::Slider::new(&mut size, 0.5..=20.0).suffix(" %").text("Size"));
                        picking.radius = size / 100.0;
                    }
                    if ui.add_enabled(!picking.strokes.is_empty(), egui::Button::new("Undo stroke")).clicked() { picking.strokes.pop(); }
                });
            });
        }
        if ui.input(|i| i.key_pressed(egui::Key::Escape)) { cancel = true; }
        if cancel || find { self.hover = None; self.asked.clear(); }
        if cancel { self.picking = None; }
        if find {
            let picking = self.picking.take().expect("picking");
            self.find(editor, picking);
        }
    }

    /// Over the program monitor while checking: the cut-away part tinted, the strip of the clip's frames, and the
    /// bar with Correct here, Start over and Done.
    fn check_overlay(&mut self, ui: &mut egui::Ui, area: egui::Rect, editor: &mut Editor) {
        let Some(clip) = self.checking.as_ref().and_then(|c| editor.project().clip(c.clip).cloned()) else { self.checking = None; return };
        let t = editor.playhead();
        let on_clip = t >= clip.start && t < clip.end();
        draw_tint(&mut self.tint, ui, area, editor, &clip);
        let checking = self.checking.as_mut().expect("checking");

        // The strip: the clip's frames as the cutout found them, along the bottom of the picture.
        let strip = egui::Rect::from_min_max(egui::pos2(area.min.x + 8.0, area.max.y - 30.0), egui::pos2(area.max.x - 8.0, area.max.y - 10.0));
        let length = clip.duration.0.max(1) as f32;
        let x_of = |time: editor_core::Time| strip.min.x + ((time - clip.start).0 as f32 / length).clamp(0.0, 1.0) * strip.width();
        let painter = ui.painter_at(area);
        painter.rect_filled(strip, crate::ui::theme::corner(3), Color32::from_rgb(40, 40, 46));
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
        egui::Frame::popup(child.style()).fill(*theme::PANEL).inner_margin(6).corner_radius(crate::ui::theme::corner(4)).show(&mut child, |ui| {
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
            // What was chosen and looked right on the preview, at the job's frame size: tracking starts from exactly it.
            let chosen = picking.selection.as_ref().filter(|s| !s.is_empty()).map(|sel| {
                cutout::Matte::from_coverage(size.0, size.1, cutout::Precision::Bits16, &sel.matte().coverage_at_size(size.0, size.1))
            });
            let strokes: Vec<CorrectionStroke> = picking.strokes.iter().cloned().map(|s| CorrectionStroke { time: at, ..s }).collect();
            let (request, correcting) = match picking.correcting {
                Some(old) => {
                    // The cutout's other picks and corrections: the nearest earlier one bounds how far back it goes,
                    // later ones are found afresh on the way.
                    let (asset, file) = MatteAsset::load(&editor.folder, old).map_err(|e| format!("The cutout can't be read: {e}"))?;
                    let others = masks::prompts(&asset.seeds, &asset.strokes, |t| masks::saved_matte(&file, t)).into_iter()
                        .filter(|(t, _)| *t != at).map(|(t, p)| (masks::frame_index(&list, t), p)).collect();
                    // The chosen selection (as previewed) is the answer on this frame; else the brushed one.
                    let corrected = chosen.clone().or_else(|| (!strokes.is_empty()).then(|| masks::brushed(&asset, &file, at, &strokes)));
                    let prompt = Prompt { include: picking.include.clone(), exclude: picking.exclude.clone(), corrected, bbox: picking.bbox };
                    (masks::correction_request(item.id, &source, list.len(), start, prompt, others, asset.correction_revision + 1), Some((old, at)))
                }
                None => {
                    let mut request = masks::request(item.id, &source, list.len(), start, &picking.include, &picking.exclude);
                    request.prompt.corrected = chosen.clone();
                    request.prompt.bbox = picking.bbox;
                    (request, None)
                }
            };
            let seeds = masks::seeds(at, &picking.include, &picking.exclude);
            let job = cutout::job::start(backend.clone(), Box::new(frames), request);
            Ok(Running { job, clip: picking.clip, media: item.id, source, size, seeds, backend: backend.clone(), correcting, strokes })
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
                Some((old, at)) => masks::save_corrected(&editor.folder, old, at, r.seeds, r.strokes, &result),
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
                ui.set_width(480.0);
                super::widgets::dialog_intro(ui, "The subject is followed through the clip once; then the preview and export draw it without waiting.");
                super::widgets::dialog_heading(ui, "Progress");
                let share = if total > 0 { done as f32 / total as f32 } else { 0.0 };
                ui.add(egui::ProgressBar::new(share).text(format!("Frame {done} of {total}")));
                if super::widgets::dialog_buttons(ui, |_| {}, "Cancel", None).cancel { cancel = true; }
            });
        // The title bar's close button does what Cancel does.
        if !x_open { cancel = true; }
        if cancel { running.job.cancel.cancel(); }
    }
}

/// The cut-away part of a clip's cutout at the playhead, tinted red over its picture as the clip is placed.
fn draw_tint(tint: &mut Option<(usize, egui::TextureHandle)>, ui: &egui::Ui, area: egui::Rect, editor: &Editor, clip: &editor_core::Clip) {
    let t = editor.playhead();
    if t < clip.start || t >= clip.end() { return; }
    let Some(m) = masks::ClipMatte::for_clip(editor.project(), clip).and_then(|m| m.at(clip.source_time(t))) else { return };
    let Some((frame, picture, transform, original)) = SubjectMasker::geometry(editor, clip.id) else { return };
    let key = Arc::as_ptr(&m) as usize;
    if tint.as_ref().is_none_or(|(k, _)| *k != key) {
        *tint = Some((key, ui.ctx().load_texture("cutout-check", tint_image(&m), egui::TextureOptions::LINEAR)));
    }
    let place = crate::export::plan::placement(picture, frame, &transform, original);
    let corner = |u: f64, v: f64| {
        let (x, y) = place.apply(u * picture.0, v * picture.1);
        egui::pos2(area.min.x + (x / frame.0) as f32 * area.width(), area.min.y + (y / frame.1) as f32 * area.height())
    };
    let mut mesh = egui::Mesh::with_texture(tint.as_ref().expect("just made").1.id());
    for (u, v) in [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)] {
        mesh.vertices.push(egui::epaint::Vertex { pos: corner(u, v), uv: egui::pos2(u as f32, v as f32), color: Color32::WHITE });
    }
    mesh.indices.extend([0, 1, 2, 0, 2, 3]);
    ui.painter_at(area).add(egui::Shape::mesh(mesh));
}

/// The model's prompt for what is being refined now: its points and box.
fn prompt_of(p: &Picking) -> cutout::backend::Prompt {
    cutout::backend::Prompt { include: p.include.clone(), exclude: p.exclude.clone(), bbox: p.bbox, corrected: None }
}

/// A selection laid over the clip's picture as the clip is placed on the frame (its picture made again only when
/// the selection changes).
fn lay_over(texture: &mut Option<(usize, egui::TextureHandle)>, ui: &egui::Ui, area: egui::Rect, editor: &Editor, clip: &editor_core::Clip,
            sel: &Selection, look: super::object_select::Look) {
    let Some((frame, picture, transform, original)) = SubjectMasker::geometry(editor, clip.id) else { return };
    let key = Arc::as_ptr(&sel.coverage) as usize;
    if texture.as_ref().is_none_or(|(k, _)| *k != key) {
        let image = super::object_select::overlay_image(&sel.coverage, sel.size, look);
        *texture = Some((key, ui.ctx().load_texture("cutout-selection", image, egui::TextureOptions::NEAREST)));
    }
    let place = crate::export::plan::placement(picture, frame, &transform, original);
    let corner = |u: f64, v: f64| {
        let (x, y) = place.apply(u * picture.0, v * picture.1);
        egui::pos2(area.min.x + (x / frame.0) as f32 * area.width(), area.min.y + (y / frame.1) as f32 * area.height())
    };
    let mut mesh = egui::Mesh::with_texture(texture.as_ref().expect("just made").1.id());
    for (u, v) in [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)] {
        mesh.vertices.push(egui::epaint::Vertex { pos: corner(u, v), uv: egui::pos2(u as f32, v as f32), color: Color32::WHITE });
    }
    mesh.indices.extend([0, 1, 2, 0, 2, 3]);
    ui.painter_at(area).add(egui::Shape::mesh(mesh));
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
    fn the_prompt_carries_the_points_and_box_and_a_selection_makes_a_matte() {
        let p = Picking { include: vec![(0.5, 0.5)], exclude: vec![(0.1, 0.1)], bbox: Some([0.2, 0.2, 0.8, 0.8]), ..Default::default() };
        let prompt = prompt_of(&p);
        assert_eq!((prompt.include.len(), prompt.exclude.len(), prompt.bbox), (1, 1, Some([0.2, 0.2, 0.8, 0.8])));
        assert!(prompt.corrected.is_none(), "the model answers the prompt; the selection goes in only at Looks right");
        let sel = Selection { coverage: Arc::new(vec![0.0, 1.0, 1.0, 0.0]), size: (2, 2) };
        let m = sel.matte();
        assert_eq!((m.width, m.height), (2, 2));
        assert!(m.at(1, 0) > 0.99 && m.at(0, 0) < 0.01);
        assert!(!sel.is_empty() && Selection { coverage: Arc::new(vec![0.0; 4]), size: (2, 2) }.is_empty());
    }

    #[test]
    fn the_tint_is_red_where_the_subject_isnt() {
        let m = cutout::Matte::from_coverage(4, 2, cutout::Precision::Bits8, &[1.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0]);
        let img = tint_image(&m);
        assert_eq!(img.size, [4, 2]);
        assert_eq!(img.pixels[0].a(), 0);
        assert!(img.pixels[3].a() > 100 && img.pixels[3].r() > 100);
        assert_eq!(flag_colour(FrameFlags(FrameFlags::LOST | FrameFlags::CORRECTED)), Color32::from_rgb(220, 70, 70));
    }

    /// "Remove background (cutout)…" is offered for a video clip only, says why otherwise, and puts the effect on
    /// a clip that hasn't got it before picking starts.
    #[test]
    fn cutout_is_offered_for_video_clips_and_adds_its_effect() {
        let project = crate::store::demo_project().unwrap();
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), Arc::new(|| {}));
        let p = editor.project().clone();
        let kind_of = |c: &editor_core::Clip| p.media_item(c.media_id).map(|m| m.kind);
        let clips: Vec<&editor_core::Clip> = p.tracks.iter().flat_map(|t| t.clips.iter()).collect();
        let video = clips.iter().find(|c| kind_of(c) == Some(MediaKind::Video) && p.locate(c.id).is_some_and(|(t, _)| p.tracks[t].kind == editor_core::TrackKind::Video)).unwrap().id;
        let other = clips.iter().find(|c| kind_of(c) != Some(MediaKind::Video)).unwrap().id;

        assert_eq!(SubjectMasker::cutout_blocked(&editor, None), Some("Select a video clip on the timeline first"));
        assert!(SubjectMasker::cutout_blocked(&editor, Some(other)).is_some());
        assert_eq!(SubjectMasker::cutout_blocked(&editor, Some(video)), None);

        let mut masker = SubjectMasker::default();
        editor.selection = Some(video);
        assert!(!SubjectMasker::can_prepare(&editor, video));
        masker.cut_out(&mut editor);
        assert!(SubjectMasker::can_prepare(&editor, video), "the clip has a Remove background now");
        assert!(masker.is_running(), "picking the subject has started");

        // A locked track: not offered, and the reason says so.
        let t = editor.project().locate(video).unwrap().0;
        editor.edit("Lock", |p| { p.tracks[t].locked = true; Ok(()) });
        assert_eq!(SubjectMasker::cutout_blocked(&editor, Some(video)), Some("The clip's track is locked"));
    }
}
