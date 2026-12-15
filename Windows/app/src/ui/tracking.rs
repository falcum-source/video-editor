//! Tracking, as on the iPad (EditorModel+Tracking.swift, MotionOverlay.swift, MaskControls.swift): draw a box around
//! something on the preview, follow it through the selected clip (forwards, or both ways) in the background with
//! progress and Cancel, then make one of the clip's masks follow it (`follow_track`), or another clip (a title, a
//! sticker) move with it. Each apply is one undo step.
//!
//! The panel is in two parts: `ui` (the card in the inspector) and `overlay` (drawn over the preview's picture,
//! where the box is drawn and the tracked box is shown at the playhead).

// The editor screen shows these panels once they are hooked in; until then most of this is used only by tests.
#![allow(dead_code)]

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{icons, preview, theme, widgets};
use crate::analysis::tracking::{self, KeyframeReducer, PictureBox, TrackedPath, TRACK_TOLERANCE};
use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{Clip, Easing, Id, MediaKind, Project, Time, TrackKind};
use egui::{Pos2, Rect, RichText, Sense, Stroke};
use serde_json::Value;

/// What a tracked path is put on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Target {
    /// One of the tracked clip's masks.
    Mask(Id),
    /// Another clip's position (a title or picture above it).
    Clip(Id),
}

pub struct TrackingPanel {
    /// The next drag on the preview draws the box.
    drawing: bool,
    drag_from: Option<Pos2>,
    /// The box drawn: on which clip, where in its picture, and at which timeline time.
    drawn: Option<(Id, PictureBox, Time)>,
    job: JobSlot<TrackedPath>,
    job_clip: Option<Id>,
    /// The last path followed, and its clip.
    path: Option<(Id, TrackedPath)>,
    target: Option<Target>,
    /// A mask also follows the thing's size, grown by `padding` (0.2: a fifth larger).
    follow_size: bool,
    padding: f64,
    problem: Option<String>,
}

impl Default for TrackingPanel {
    fn default() -> Self {
        TrackingPanel { drawing: false, drag_from: None, drawn: None, job: JobSlot::default(), job_clip: None, path: None, target: None,
            follow_size: true, padding: 0.2, problem: None }
    }
}

// MARK: Where a clip's picture and a box are on screen

/// The selected clip if it is a video clip, with its media's size.
fn tracked_clip(editor: &Editor) -> Option<(Clip, f32, f32)> {
    let clip = editor.selected_clip()?.clone();
    let item = editor.project().media_item(clip.media_id).filter(|m| m.kind == MediaKind::Video)?;
    Some((clip, item.width.max(1) as f32, item.height.max(1) as f32))
}

/// A box (picture widths and heights from the picture's centre, y down) on a picture shown at `picture`.
pub fn box_rect(b: &PictureBox, picture: Rect) -> Rect {
    let c = picture.center() + egui::vec2(b.center_x as f32 * picture.width(), b.center_y as f32 * picture.height());
    Rect::from_center_size(c, egui::vec2(b.width as f32 * picture.width(), b.height as f32 * picture.height()))
}

/// The box a rectangle drawn on screen makes on a picture shown at `picture` (kept inside the picture).
pub fn rect_box(r: Rect, picture: Rect) -> PictureBox {
    let r = r.intersect(picture);
    let (w, h) = (picture.width().max(1.0) as f64, picture.height().max(1.0) as f64);
    PictureBox::new((r.center().x - picture.center().x) as f64 / w, (r.center().y - picture.center().y) as f64 / h,
        r.width().max(0.0) as f64 / w, r.height().max(0.0) as f64 / h)
}

// MARK: Another clip following the path

/// Makes a clip's position follow a path tracked on another clip: X and Y keyframes over the time both play, keeping
/// the clip where it is now relative to the tracked thing (so a title put beside a face stays beside it). Keyframes
/// it had in that time are replaced; those outside stay.
pub fn follow_with_position(p: &mut Project, path: &TrackedPath, tracked: Id, target: Id) -> Result<(), String> {
    if tracked == target { return Err("A clip can't follow itself: choose another clip.".into()); }
    let source = p.clip(tracked).cloned().ok_or("The tracked clip is no longer there.")?;
    let item = p.media_item(source.media_id).cloned().ok_or("The tracked clip's media is no longer there.")?;
    let goal = p.clip(target).cloned().ok_or("That clip is no longer there.")?;
    // The tracked picture's size in the frame, as the preview places it.
    let frame = Rect::from_min_size(Pos2::ZERO, egui::vec2(p.settings.width.max(1) as f32, p.settings.height.max(1) as f32));
    let placed = preview::place_picture(frame, item.width.max(1) as f32, item.height.max(1) as f32, &source.transform);
    let (pw, ph) = ((placed.width() / frame.width()) as f64, (placed.height() / frame.height()) as f64);
    // Where the thing is in the frame, at each timeline time both clips play.
    let rate = p.settings.frame_rate;
    let points: Vec<(Time, f64, f64)> = path.samples().iter().filter_map(|s| {
        let t = source.timeline_time_at_source(s.time);
        (t >= goal.start && t <= goal.end() && t >= source.start && t <= source.end())
            .then_some((t, source.transform.x + s.b.center_x * pw, source.transform.y + s.b.center_y * ph))
    }).collect();
    let (Some(first), Some(last)) = (points.first().copied(), points.last().copied()) else {
        return Err("The clip doesn't play while the tracked clip does.".into());
    };
    for (property, of) in [(ClipProperty::X, 1usize), (ClipProperty::Y, 2usize)] {
        let at = |pt: &(Time, f64, f64)| if of == 1 { pt.1 } else { pt.2 };
        let offset = looks::clip_value(&goal, property, first.0) - at(&first);
        let keep_out = |t: Time| t < rate.snap(first.0) || t > rate.snap(last.0);
        // Old keyframes over the tracked time go.
        let clip_now = p.clip(target).cloned().ok_or("That clip is no longer there.")?;
        for key in looks::clip_keys(&clip_now, property) {
            if let Some(t) = looks::key_position(&key, &clip_now) {
                if !keep_out(rate.snap(t)) { looks::remove_keyframe(p, property, target, t).map_err(|e| e.to_string())?; }
            }
        }
        let values: Vec<(Time, f64)> = points.iter().map(|pt| (pt.0, at(pt) + offset)).collect();
        for key in KeyframeReducer::reduce(&values, TRACK_TOLERANCE) {
            looks::set_keyframe(p, property, target, key.time, key.value, Easing::Linear).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

/// The clips that can follow a path on `tracked`: picture and title clips on video tracks that play while it does.
fn followers(p: &Project, tracked: &Clip) -> Vec<(Id, String)> {
    p.tracks.iter().enumerate().filter(|(_, t)| t.kind == TrackKind::Video).flat_map(|(n, t)| t.clips.iter().map(move |c| (n, c)))
        .filter(|(_, c)| c.id != tracked.id && c.start < tracked.end() && c.end() > tracked.start)
        .map(|(n, c)| {
            let name = p.media_item(c.media_id).map(|m| m.name.clone()).unwrap_or_default();
            (c.id, format!("V{} · {name}", n + 1))
        }).collect()
}

/// The clip's masks, named for a list.
fn masks(clip: &Clip) -> Vec<(Id, String)> {
    clip.masks.iter().enumerate().filter_map(|(i, m)| {
        let id = m.get("id").and_then(Value::as_str).and_then(Id::parse)?;
        let shape = m.get("shape").and_then(Value::as_str).unwrap_or("mask");
        let mode = m.get("mode").and_then(Value::as_str).filter(|m| *m != "cut").map(|m| format!(", {m}")).unwrap_or_default();
        Some((id, format!("Mask {} ({shape}{mode})", i + 1)))
    }).collect()
}

impl TrackingPanel {
    pub fn is_busy(&self) -> bool { self.job.is_running() }
    /// Whether the next drag on the preview draws a box (the preview may want to leave its own dragging then).
    pub fn is_drawing(&self) -> bool { self.drawing }
    /// Starts drawing a box on the preview (for a menu item or shortcut).
    pub fn start_drawing(&mut self) { self.drawing = true; }

    fn start(&mut self, editor: &mut Editor, backwards: bool) {
        let Some((clip, b, at)) = self.drawn else { return };
        let Some(item) = editor.project().clip(clip).and_then(|c| editor.project().media_item(c.media_id)).cloned() else { return };
        editor.pause();
        match tracking::track_job(editor.project(), clip, b, at, backwards, editor.media_path(&item)) {
            Ok(job) => {
                self.problem = None;
                self.job_clip = Some(clip);
                self.job.start(if backwards { "Tracking both ways…" } else { "Tracking forwards…" }, job);
            }
            Err(e) => self.problem = Some(e.to_string()),
        }
    }

    /// For the build's screenshot: a box drawn on the selected video clip and a made-up path drifting right, with
    /// the first clip that can follow it chosen.
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        let Some((clip, _, _)) = tracked_clip(editor) else { return };
        let start = clip.source_start;
        let b = PictureBox::new(-0.12, -0.05, 0.18, 0.3);
        let samples = (0..=60).map(|i| {
            let f = i as f64 / 60.0;
            tracking::TrackSample::new(start + Time(Time::PER_SECOND * i / 30), PictureBox::new(-0.12 + 0.25 * f, -0.05 + 0.04 * (f * 6.0).sin(), 0.18, 0.3))
        }).collect();
        self.drawn = Some((clip.id, b, clip.start));
        self.path = Some((clip.id, TrackedPath::new(samples)));
        self.target = followers(editor.project(), &clip).first().map(|f| Target::Clip(f.0));
    }

    /// Picks up a finished track (also while the card is hidden).
    pub fn poll(&mut self) {
        let Some(end) = self.job.poll() else { return };
        let Some(clip) = self.job_clip.take() else { return };
        match end {
            Finished::Done(path) => self.path = Some((clip, path)),
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some(why),
        }
    }

    fn apply(&mut self, editor: &mut Editor) {
        let (Some((clip, path)), Some(target)) = (self.path.clone(), self.target) else { return };
        let (follow_size, padding) = (self.follow_size, self.padding);
        match target {
            Target::Mask(mask) => editor.apply_change("Follow track", |p| tracking::follow_track(p, &path, mask, clip, follow_size, padding).map_err(|e| e.to_string())),
            Target::Clip(other) => editor.apply_change("Follow track", |p| follow_with_position(p, &path, clip, other)),
        };
    }

    /// Over the preview's picture (`frame`: where the project's frame is drawn): draws the box being drawn or drawn,
    /// and the tracked box at the playhead; while drawing, a drag draws the box.
    pub fn overlay(&mut self, ui: &mut egui::Ui, editor: &Editor, frame: Rect) {
        let Some((clip, w, h)) = tracked_clip(editor) else { self.drawing = false; return };
        let picture = preview::place_picture(frame, w, h, &clip.transform);
        let painter = ui.painter_at(frame);
        let t = editor.playhead();
        let playing_here = t >= clip.start && t < clip.end();
        // The tracked path: its centres as a faint line, the box at the playhead.
        if let Some((id, path)) = &self.path {
            if *id == clip.id && playing_here {
                let centres: Vec<Pos2> = path.samples().iter().map(|s| box_rect(&s.b, picture).center()).collect();
                painter.add(egui::Shape::line(centres, Stroke::new(1.0_f32, theme::AMBER.gamma_multiply(0.5))));
                if let Some(b) = path.box_at(clip.source_time(t)) {
                    painter.rect_stroke(box_rect(&b, picture), 0, Stroke::new(2.0_f32, theme::AMBER), egui::StrokeKind::Middle);
                }
            }
        }
        if let Some((id, b, _)) = &self.drawn {
            if *id == clip.id && self.path.as_ref().is_none_or(|(p, _)| *p != clip.id) {
                painter.rect_stroke(box_rect(b, picture), 0, Stroke::new(1.5_f32, theme::ACCENT), egui::StrokeKind::Middle);
            }
        }
        if !self.drawing || !playing_here { return; }
        let r = ui.interact(picture, ui.id().with("track-box"), Sense::drag()).on_hover_cursor(egui::CursorIcon::Crosshair);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Draw a box around what to track"));
        if r.drag_started() { self.drag_from = r.interact_pointer_pos(); }
        if let (Some(from), Some(now)) = (self.drag_from, r.interact_pointer_pos()) {
            let rect = Rect::from_two_pos(from, now);
            painter.rect_stroke(rect, 0, Stroke::new(1.5_f32, theme::ACCENT), egui::StrokeKind::Middle);
            if r.drag_stopped() {
                self.drag_from = None;
                if rect.width() >= 6.0 && rect.height() >= 6.0 {
                    let at = editor.project().settings.frame_rate.snap(t);
                    self.drawn = Some((clip.id, rect_box(rect, picture), at));
                    self.path = None;
                    self.drawing = false;
                }
            }
        }
    }
}

/// The Tracking card, for the selected clip.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut TrackingPanel) {
    state.poll();
    widgets::section(ui, "Tracking");
    let Some((clip, _, _)) = tracked_clip(editor) else { hint(ui, "Select a video clip to track something in it."); state.drawing = false; return };
    let drawn_here = state.drawn.is_some_and(|d| d.0 == clip.id);
    let tracking_here = state.job.is_running() && state.job_clip == Some(clip.id);

    ui.horizontal_wrapped(|ui| {
        let text = if state.drawing { "Drawing…" } else if drawn_here { "Draw again" } else { "Draw a box" };
        let r = widgets::tool_toggle(ui, icons::SQUARE_USER, "Draw a box on the preview around what to track", state.drawing);
        if r.clicked() { state.drawing = !state.drawing; }
        ui.label(RichText::new(text).size(theme::SMALL_SIZE).color(if state.drawing { theme::ACCENT } else { theme::TEXT_DIM }));
    });
    if state.drawing { hint(ui, "Drag on the preview around the thing to follow, at a frame where it is clearly seen."); }
    if tracking_here {
        state.job.progress_ui(ui);
    } else {
        ui.horizontal(|ui| {
            let can = drawn_here && !state.job.is_running();
            if widgets::flat_tool(ui, icons::RIGHT, "Track forwards", "Follow the box from the frame it was drawn on to the clip's end", can, true, None).clicked() {
                state.start(editor, false);
            }
            if widgets::flat_tool(ui, icons::SWAP, "Both ways", "Follow the box to the clip's start and its end", can, true, None).clicked() {
                state.start(editor, true);
            }
        });
    }
    if let Some(problem) = &state.problem {
        ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER));
    }

    let Some((path_clip, path)) = &state.path else { return };
    if *path_clip != clip.id { return; }
    if let Some((a, b)) = path.span() {
        let rate = editor.project().settings.frame_rate;
        hint(ui, &format!("Followed for {} ({} frames).", rate.timecode(clip.timeline_time_at_source(b) - clip.timeline_time_at_source(a)).trim_start_matches("00:"), path.samples().len()));
    }

    widgets::section(ui, "Apply the track");
    let masks = masks(&clip);
    let followers = followers(editor.project(), &clip);
    // A choice that went away is forgotten.
    let still = |t: &Target| match t { Target::Mask(m) => masks.iter().any(|x| x.0 == *m), Target::Clip(c) => followers.iter().any(|x| x.0 == *c) };
    if state.target.is_some_and(|t| !still(&t)) { state.target = None; }
    let shown = match state.target {
        Some(Target::Mask(m)) => masks.iter().find(|x| x.0 == m).map(|x| x.1.clone()),
        Some(Target::Clip(c)) => followers.iter().find(|x| x.0 == c).map(|x| format!("Position of {}", x.1)),
        None => None,
    }.unwrap_or_else(|| "Choose…".into());
    let r = egui::ComboBox::from_id_salt("track-target").selected_text(shown).width(ui.available_width() - 4.0).show_ui(ui, |ui| {
        for (id, name) in &masks {
            ui.selectable_value(&mut state.target, Some(Target::Mask(*id)), name);
        }
        for (id, name) in &followers {
            ui.selectable_value(&mut state.target, Some(Target::Clip(*id)), format!("Position of {name}"));
        }
    });
    r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "What follows the track"));
    if masks.is_empty() && followers.is_empty() {
        hint(ui, "Add a mask to this clip, or put a title or picture above it, to have it follow.");
    }
    if matches!(state.target, Some(Target::Mask(_))) {
        ui.checkbox(&mut state.follow_size, "Follow its size too");
        if state.follow_size {
            ui.horizontal(|ui| {
                ui.label("Room around it");
                ui.add(egui::Slider::new(&mut state.padding, 0.0..=1.0).custom_formatter(|v, _| format!("{:.0}%", v * 100.0)));
            });
        }
    }
    let locked = editor.project().locate(clip.id).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    if widgets::accent_button(ui, "Apply", "Make the chosen mask or clip follow the track", state.target.is_some() && !locked).clicked() {
        state.apply(editor);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::tracking::TrackSample;
    use editor_core::{MediaItem, PlaceMode};

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn boxes_and_screen_rectangles_agree() {
        let picture = Rect::from_min_size(egui::pos2(100.0, 50.0), egui::vec2(400.0, 200.0));
        let b = PictureBox::new(0.25, -0.25, 0.1, 0.2);
        let r = box_rect(&b, picture);
        assert_eq!(r.center(), egui::pos2(400.0, 100.0));
        assert_eq!(r.size(), egui::vec2(40.0, 40.0));
        let back = rect_box(r, picture);
        assert!((back.center_x - 0.25).abs() < 1e-6 && (back.center_y + 0.25).abs() < 1e-6 && (back.height - 0.2).abs() < 1e-6);
        // A box drawn partly off the picture is kept on it.
        let off = rect_box(Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(200.0, 100.0)), picture);
        assert!((off.width - 0.25).abs() < 1e-6 && (off.height - 0.25).abs() < 1e-6);
    }

    /// A full-frame video clip from 0 to 4 s, and a title above it from 1 s to 3 s at x 0.1.
    fn scene() -> (Project, Id, Id) {
        let mut p = Project::new("Track");
        let item = MediaItem { id: Id::new(), name: "Clip".into(), kind: MediaKind::Video, file_name: "a.mov".into(), duration: s(4.0),
            width: p.settings.width, height: p.settings.height, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        let title = looks::add_title(&mut p, s(1.0)).expect("a title");
        p.trim_end(title, s(3.0), false).unwrap();
        p.adjust(title, |c| c.transform.x = 0.1).unwrap();
        (p, clip.id, title)
    }

    #[test]
    fn a_clip_follows_with_keyframes_keeping_its_offset() {
        let (mut p, clip, title) = scene();
        // The thing moves from the centre 0.2 of the picture to the right over 4 s, steadily.
        let path = TrackedPath::new((0..=120).map(|i| {
            let t = Time(Time::PER_SECOND * i / 30);
            TrackSample::new(t, PictureBox::new(0.05 * t.as_seconds(), 0.0, 0.1, 0.1))
        }).collect());
        follow_with_position(&mut p, &path, clip, title).unwrap();
        let goal = p.clip(title).unwrap().clone();
        let keys = looks::clip_keys(&goal, ClipProperty::X);
        // A straight line needs only its two ends, over the time the title plays.
        assert_eq!(keys.len(), 2, "{keys:?}");
        // Where it was put stays: 0.1 at the title's start, then it moves as the thing does.
        assert!((looks::clip_value(&goal, ClipProperty::X, s(1.0)) - 0.1).abs() < 1e-6);
        assert!((looks::clip_value(&goal, ClipProperty::X, s(3.0)) - 0.2).abs() < 1e-6);
        assert!(looks::clip_keys(&goal, ClipProperty::Y).len() <= 2);
        // Doing it again replaces those keyframes rather than adding more.
        follow_with_position(&mut p, &path, clip, title).unwrap();
        assert_eq!(looks::clip_keys(p.clip(title).unwrap(), ClipProperty::X).len(), 2);
        assert!(p.problems().is_empty());
        let json = &p.clip(title).unwrap().keyframes["x"];
        assert!(json.as_array().is_some_and(|a| a.len() == 2));
    }

    #[test]
    fn nothing_changes_when_it_cannot_follow() {
        let (mut p, clip, title) = scene();
        let before = p.clone();
        let late = TrackedPath::new(vec![TrackSample::new(s(3.5), PictureBox::new(0.0, 0.0, 0.1, 0.1))]);
        assert!(follow_with_position(&mut p, &late, clip, title).is_err());
        assert!(follow_with_position(&mut p, &late, clip, clip).is_err());
        assert_eq!(p, before);
    }

    #[test]
    fn followers_and_masks_are_listed() {
        let (mut p, clip, title) = scene();
        let c = p.clip(clip).unwrap().clone();
        assert_eq!(followers(&p, &c).iter().map(|f| f.0).collect::<Vec<_>>(), [title]);
        let mask = Id::new();
        let (t, c) = p.locate(clip).unwrap();
        p.tracks[t].clips[c].masks.push(serde_json::json!({"id": mask.to_string(), "shape": "ellipse", "mode": "blur"}));
        assert_eq!(masks(p.clip(clip).unwrap()), [(mask, "Mask 1 (ellipse, blur)".to_string())]);
    }
}
