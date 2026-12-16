//! "Follow the speaker": a speaker's captions sit just above their character's head and follow them, easing
//! smoothly, and go back to the bottom centre when the character isn't on screen.
//!
//! Each speaker's character is found once by a box drawn round them on the picture and followed by the tracker
//! (analysis/tracking). The followed boxes are kept in the frame's place and the timeline's time on the captions
//! track (`extra["speakerFollow"]`), so captions cut again or restyled follow again. Each caption gets X and Y
//! keyframes from them.

use crate::analysis::tracking::{KeyframeReducer, PictureBox, TrackedPath};
use crate::editor::looks::{self, ClipProperty};
use editor_core::{Easing, Id, Project, Time};
use serde_json::{json, Value};
use std::collections::BTreeMap;

const KEY: &str = "speakerFollow";
/// Followed boxes this far apart (or more) leave a gap: the character wasn't followed there.
const GAP: f64 = 0.25;
/// How long the caption takes to ease between places (the smoothing's spread).
const EASE_SECONDS: f64 = 0.2;
/// How finely the captions' place is worked out.
const STEP_SECONDS: f64 = 1.0 / 30.0;

/// Where a character was in the frame at one timeline time: frame widths and heights from the centre, y down.
pub type FramePath = Vec<(Time, PictureBox)>;

/// A path tracked in a clip's picture, as boxes in the frame at timeline times (as the preview places the clip).
pub fn frame_path(p: &Project, path: &TrackedPath, tracked: Id) -> Option<FramePath> {
    let clip = p.clip(tracked)?;
    let item = p.media_item(clip.media_id)?;
    let frame = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(p.settings.width.max(1) as f32, p.settings.height.max(1) as f32));
    let placed = super::preview::place_picture(frame, item.width.max(1) as f32, item.height.max(1) as f32, &clip.transform);
    let (pw, ph) = ((placed.width() / frame.width()) as f64, (placed.height() / frame.height()) as f64);
    let (ox, oy) = (((placed.center().x - frame.center().x) / frame.width()) as f64, ((placed.center().y - frame.center().y) / frame.height()) as f64);
    Some(path.smoothed(0.1).samples().iter().filter_map(|s| {
        let t = clip.timeline_time_at_source(s.time);
        (t >= clip.start && t <= clip.end()).then(|| (t, PictureBox::new(ox + s.b.center_x * pw, oy + s.b.center_y * ph, s.b.width * pw, s.b.height * ph)))
    }).collect())
}

/// The followed characters kept on a captions track, by speaker.
pub fn kept(p: &Project, captions: Id) -> BTreeMap<i64, FramePath> {
    let Some(v) = p.track(captions).and_then(|t| t.extra.get(KEY)).and_then(Value::as_object) else { return BTreeMap::new() };
    v.iter().filter_map(|(k, v)| {
        let speaker: i64 = k.parse().ok()?;
        let points = v.as_array()?.iter().filter_map(|pt| {
            let a = pt.as_array()?;
            let n = |i: usize| a.get(i).and_then(Value::as_f64);
            Some((Time(a.first()?.as_i64()?), PictureBox::new(n(1)?, n(2)?, n(3)?, n(4)?)))
        }).collect();
        Some((speaker, points))
    }).collect()
}

/// Keeps (or with None, forgets) the character a speaker's captions follow.
pub fn keep(p: &mut Project, captions: Id, speaker: i64, path: Option<&FramePath>) {
    let Some(t) = p.tracks.iter_mut().find(|t| t.id == captions) else { return };
    let mut all = t.extra.get(KEY).and_then(Value::as_object).cloned().unwrap_or_default();
    match path {
        Some(path) => {
            let round = |v: f64| (v * 10000.0).round() / 10000.0;
            all.insert(speaker.to_string(), Value::Array(path.iter().map(|(t, b)|
                json!([t.0, round(b.center_x), round(b.center_y), round(b.width), round(b.height)])).collect()));
        }
        None => { all.remove(&speaker.to_string()); }
    }
    if all.is_empty() { t.extra.remove(KEY); } else { t.extra.insert(KEY.into(), Value::Object(all)); }
}

/// The followed box at `t`, if the character was followed then and is on screen.
fn box_at(path: &FramePath, t: Time) -> Option<PictureBox> {
    let i = path.partition_point(|(pt, _)| *pt <= t);
    let (before, after) = (i.checked_sub(1).map(|k| path[k]), path.get(i).copied());
    let b = match (before, after) {
        (Some(a), Some(b)) if (b.0 - a.0).as_seconds() <= GAP => {
            let f = if b.0 > a.0 { (t - a.0).as_seconds() / (b.0 - a.0).as_seconds() } else { 0.0 };
            a.1.interpolated(&b.1, f)
        }
        (Some(a), _) if (t - a.0).as_seconds() <= GAP / 2.0 => a.1,
        (_, Some(b)) if (b.0 - t).as_seconds() <= GAP / 2.0 => b.1,
        _ => return None,
    };
    (b.center_x.abs() < 0.5 && b.center_y.abs() < 0.5).then_some(b)
}

/// Where a caption `size` high (a fraction of the frame's height) sits at `t`: just above the head, kept in the
/// frame, or at the bottom centre (`rest_y`).
fn place(path: &FramePath, t: Time, size: f64, rest_y: f64) -> (f64, f64) {
    match box_at(path, t) {
        Some(b) => {
            let top = b.center_y - b.height / 2.0;
            let y = (top - size * 0.9).clamp(-0.5 + size, 0.5 - size);
            (b.center_x.clamp(-0.4, 0.4), y)
        }
        None => (0.0, rest_y),
    }
}

/// The speaker whose words a caption shows (its first word's).
fn speaker_of(clip: &editor_core::Clip) -> Option<i64> {
    clip.title.as_ref()?.get("words")?.as_array()?.iter().find_map(|w| w.get("speaker").and_then(Value::as_i64))
}

/// Gives each caption of each followed speaker on `captions` X and Y keyframes that keep it above its character,
/// easing to and from the bottom centre (the style's place). Each speaker's character is the one kept on the track,
/// else their speaker style's `follow_path` (boxes in the frame, sequence time). Captions of speakers not followed
/// are left as they are.
pub fn follow(p: &mut Project, captions: Id, style: &crate::analysis::captions::CaptionStyle) -> Result<(), String> {
    let rest_y = style.vertical_position;
    let mut paths = kept(p, captions);
    for s in &style.speaker_styles {
        if let (false, Some(path)) = (paths.contains_key(&s.speaker), &s.follow_path) {
            paths.insert(s.speaker, path.samples().iter().map(|x| (x.time, x.b)).collect());
        }
    }
    if paths.is_empty() { return Ok(()); }
    let rate = p.settings.frame_rate;
    let clips: Vec<(Id, Time, Time, i64, f64)> = p.track(captions).map(|t| t.clips.iter().filter_map(|c| {
        let size = c.title.as_ref()?.get("size").and_then(Value::as_f64).unwrap_or(0.055);
        Some((c.id, c.start, c.end(), speaker_of(c)?, size))
    }).collect()).unwrap_or_default();
    for (speaker, path) in &paths {
        let mine: Vec<_> = clips.iter().filter(|c| c.3 == *speaker).collect();
        let (Some(first), Some(last)) = (mine.iter().map(|c| c.1).min(), mine.iter().map(|c| c.2).max()) else { continue };
        let size = mine[0].4;
        // The place every step over the speaker's captions, smoothed so it eases rather than jumps.
        let steps = ((last - first).as_seconds() / STEP_SECONDS).ceil() as usize + 1;
        let times: Vec<Time> = (0..steps).map(|i| first + Time::seconds(i as f64 * STEP_SECONDS)).collect();
        let raw: Vec<(f64, f64)> = times.iter().map(|&t| place(path, t, size, rest_y)).collect();
        let sigma = EASE_SECONDS / STEP_SECONDS;
        let xs = editor_core::tracking::smooth(&raw.iter().map(|v| v.0).collect::<Vec<_>>(), sigma);
        let ys = editor_core::tracking::smooth(&raw.iter().map(|v| v.1).collect::<Vec<_>>(), sigma);
        for c in mine {
            let (id, start, end) = (c.0, c.1, c.2);
            for (property, values) in [(ClipProperty::X, &xs), (ClipProperty::Y, &ys)] {
                let now = p.clip(id).cloned().ok_or("A caption is no longer there.")?;
                for key in looks::clip_keys(&now, property) {
                    if let Some(t) = looks::key_position(&key, &now) { looks::remove_keyframe(p, property, id, t).map_err(|e| e.to_string())?; }
                }
                let points: Vec<(Time, f64)> = times.iter().zip(values.iter())
                    .filter(|(t, _)| **t >= start && **t <= end).map(|(t, v)| (rate.snap(*t).clamped(start, end), *v)).collect();
                for key in KeyframeReducer::reduce(&points, 0.002) {
                    looks::set_keyframe(p, property, id, key.time, key.value, Easing::Linear).map_err(|e| e.to_string())?;
                }
            }
        }
    }
    Ok(())
}

// MARK: Picking a speaker's character on the picture

/// Draws a box round a speaker's character on the preview, follows it through the video clip it is in (both ways),
/// then keeps it and makes that speaker's captions follow it, as one undo step.
#[derive(Default)]
pub struct Picker {
    /// The speaker being picked for and their captions track, while drawing or following.
    pub picking: Option<(i64, Id)>,
    drag_from: Option<egui::Pos2>,
    job: super::analysis_jobs::JobSlot<TrackedPath>,
    tracked: Option<Id>,
    pub problem: Option<String>,
}

/// The top video clip playing at `t` (not a title), with its media's size.
fn video_at(p: &Project, t: Time) -> Option<(editor_core::Clip, f32, f32)> {
    p.tracks.iter().rev().filter(|tr| tr.kind == editor_core::TrackKind::Video && !tr.hidden).flat_map(|tr| tr.clips.iter())
        .filter(|c| c.start <= t && c.end() > t)
        .find_map(|c| {
            let item = p.media_item(c.media_id).filter(|m| m.kind == editor_core::MediaKind::Video)?;
            Some((c.clone(), item.width.max(1) as f32, item.height.max(1) as f32))
        })
}

impl Picker {
    pub fn is_busy(&self) -> bool { self.job.is_running() }
    pub fn is_drawing(&self) -> bool { self.picking.is_some() && !self.job.is_running() }

    pub fn start(&mut self, speaker: i64, captions: Id) {
        self.picking = Some((speaker, captions));
        self.problem = None;
    }

    pub fn cancel(&mut self) { self.picking = None; self.drag_from = None; }

    /// Progress while following.
    pub fn progress_ui(&mut self, ui: &mut egui::Ui) { self.job.progress_ui(ui); }

    /// Puts a finished follow in.
    pub fn poll(&mut self, editor: &mut crate::editor::Editor, style: &crate::analysis::captions::CaptionStyle) {
        let Some(end) = self.job.poll() else { return };
        let (Some((speaker, captions)), Some(tracked)) = (self.picking.take(), self.tracked.take()) else { return };
        match end {
            super::analysis_jobs::Finished::Done(path) => {
                let done = editor.apply_change("Follow the speaker", |p| {
                    let framed = frame_path(p, &path, tracked).ok_or("The video clip is no longer there.")?;
                    keep(p, captions, speaker, Some(&framed));
                    follow(p, captions, style)
                });
                if done.is_none() { self.problem = Some("Couldn't make the captions follow.".into()); }
            }
            super::analysis_jobs::Finished::Cancelled => {}
            super::analysis_jobs::Finished::Failed(why) => self.problem = Some(why),
        }
    }

    /// Over the preview's picture (`frame`): while picking, a drag draws the box round the character; letting go
    /// starts following it. The followed characters show as faint boxes at the playhead.
    pub fn overlay(&mut self, ui: &mut egui::Ui, editor: &crate::editor::Editor, frame: egui::Rect, captions: Option<Id>) {
        let t = editor.playhead();
        let painter = ui.painter_at(frame);
        if let Some(track) = captions {
            for (speaker, path) in kept(editor.project(), track) {
                if let Some(b) = box_at(&path, t) {
                    let colour = super::game_captions::speaker_colour(speaker);
                    let c = |k: &str| (colour.get(k).and_then(Value::as_f64).unwrap_or(1.0) * 255.0) as u8;
                    painter.rect_stroke(super::tracking::box_rect(&b, frame), 0, egui::Stroke::new(1.5_f32, egui::Color32::from_rgb(c("red"), c("green"), c("blue")).gamma_multiply(0.7)), egui::StrokeKind::Middle);
                }
            }
        }
        if !self.is_drawing() { return; }
        let Some((clip, w, h)) = video_at(editor.project(), t) else { return };
        let picture = super::preview::place_picture(frame, w, h, &clip.transform);
        let r = ui.interact(picture, ui.id().with("speaker-box"), egui::Sense::drag()).on_hover_cursor(egui::CursorIcon::Crosshair);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Draw a box round the speaking character"));
        if r.drag_started() { self.drag_from = r.interact_pointer_pos(); }
        let (Some(from), Some(now)) = (self.drag_from, r.interact_pointer_pos()) else { return };
        let rect = egui::Rect::from_two_pos(from, now);
        painter.rect_stroke(rect, 0, egui::Stroke::new(1.5_f32, super::theme::ACCENT), egui::StrokeKind::Middle);
        if !r.drag_stopped() { return; }
        self.drag_from = None;
        if rect.width() < 6.0 || rect.height() < 6.0 { return; }
        let b = super::tracking::rect_box(rect, picture);
        let Some(item) = editor.project().media_item(clip.media_id).cloned() else { return };
        match crate::analysis::tracking::track_job(editor.project(), clip.id, b, t, true, editor.media_path(&item)) {
            Ok(job) => { self.tracked = Some(clip.id); self.job.start("Following the character…", job); }
            Err(e) => { self.problem = Some(e.to_string()); self.picking = None; }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::captions::{self, TranscribedWord};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn scene() -> (Project, Id) {
        let mut p = Project::new("Follow");
        let words = vec![
            TranscribedWord::new("here", s(0.0), s(0.4), 1.0).said_by(Some(0)),
            TranscribedWord::new("we", s(0.5), s(0.3), 1.0).said_by(Some(0)),
            TranscribedWord::new("go", s(3.0), s(0.4), 1.0).said_by(Some(1)),
        ];
        let style = super::super::game_captions::find(super::super::game_captions::ID).unwrap().style;
        let lines = captions::timed_caption_lines(&words, &style, p.settings.frame_rate);
        let track = captions::add_captions(&mut p, &lines, &style).unwrap();
        (p, track)
    }

    #[test]
    fn paths_are_kept_on_the_track_and_read_back() {
        let (mut p, track) = scene();
        let path: FramePath = vec![(s(0.0), PictureBox::new(0.2, 0.0, 0.1, 0.3)), (s(1.0), PictureBox::new(0.25, 0.0, 0.1, 0.3))];
        keep(&mut p, track, 0, Some(&path));
        assert_eq!(kept(&p, track)[&0], path);
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(kept(&back, track)[&0], path);
        keep(&mut p, track, 0, None);
        assert!(kept(&p, track).is_empty());
    }

    #[test]
    fn a_followed_speakers_captions_sit_over_their_head_and_others_stay() {
        let (mut p, track) = scene();
        // Speaker 0's character stands right of centre, head top at y = −0.15, the whole time.
        let path: FramePath = (0..=60).map(|i| (s(i as f64 / 30.0), PictureBox::new(0.25, 0.0, 0.1, 0.3))).collect();
        keep(&mut p, track, 0, Some(&path));
        follow(&mut p, track, &super::super::game_captions::find(super::super::game_captions::ID).unwrap().style).unwrap();
        let clips = &p.track(track).unwrap().clips;
        let first = &clips[0];
        let mid = first.start + Time((first.duration.0) / 2);
        let (x, y) = (first.value_of(ClipProperty::X, mid), first.value_of(ClipProperty::Y, mid));
        assert!((x - 0.25).abs() < 0.02, "{x}");
        assert!(y < -0.15 && y > -0.3, "{y}");
        // Speaker 1 has no character followed: no keyframes.
        let other = clips.iter().find(|c| speaker_of(c) == Some(1)).unwrap();
        assert!(looks::clip_keys(other, ClipProperty::X).is_empty());
    }

    #[test]
    fn off_screen_or_lost_goes_back_to_the_bottom() {
        let path: FramePath = vec![(s(0.0), PictureBox::new(0.7, 0.0, 0.1, 0.3)), (s(0.1), PictureBox::new(0.7, 0.0, 0.1, 0.3))];
        assert_eq!(place(&path, s(0.05), 0.05, 0.3), (0.0, 0.3));
        let path: FramePath = vec![(s(0.0), PictureBox::new(0.1, 0.0, 0.1, 0.3))];
        assert_eq!(place(&path, s(2.0), 0.05, 0.3), (0.0, 0.3));
        let (x, _) = place(&path, s(0.05), 0.05, 0.3);
        assert_eq!(x, 0.1);
    }
}
