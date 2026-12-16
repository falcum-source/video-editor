//! Auto reframe: a wide picture shown in a tall or square frame (9:16, 1:1) fills the frame and is panned so what
//! matters stays in it. What matters is a guess at the centre of interest of the clip's first frame (where the
//! picture has the most detail, leaning to the middle), followed through the clip by the tracker (`tracking`); the
//! pan is the clip's Position X and Y keyframes, kept inside what still covers the frame.
//!
//! The pan is worked out for the project's frame (Project settings): set the frame to the shape wanted first.

use super::frames::{self, FrameRequest, Gray};
use super::job::{AnalysisError, AnalysisResult, Job};
use super::tracking::{self, KeyframeReducer, PictureBox, TrackedPath, READING_SIZE};
use editor_core::{Clip, Easing, FitMode, Id, MediaKind, Project, Time};

/// The marker a reframed clip carries in its extra fields, so the toggle knows it is on.
pub const MARK: &str = "autoReframe";

/// Position changes smaller than this (a fraction of the frame) aren't worth a keyframe.
const TOLERANCE: f64 = 0.004;

/// A guess at what the eye goes to: the cells of the picture with the most detail (edges), weighted towards the
/// middle, as a box from the picture's centre in picture widths and heights (y down). A flat picture gives its
/// middle.
pub fn centre_of_interest(g: &Gray) -> PictureBox {
    let (cols, rows) = (24usize, 14usize);
    if g.width < cols || g.height < rows { return PictureBox::new(0.0, 0.0, 0.3, 0.3); }
    let (cw, ch) = (g.width / cols, g.height / rows);
    let at = |x: usize, y: usize| g.data[y * g.width + x];
    let mut energy = vec![0.0f64; cols * rows];
    for r in 0..rows {
        for c in 0..cols {
            let mut sum = 0.0f64;
            for y in (r * ch)..((r + 1) * ch - 1) {
                for x in (c * cw)..((c + 1) * cw - 1) {
                    sum += ((at(x + 1, y) - at(x, y)).abs() + (at(x, y + 1) - at(x, y)).abs()) as f64;
                }
            }
            energy[r * cols + c] = sum / (cw * ch) as f64;
        }
    }
    // Detail above the picture's usual level, leaning to the middle.
    let mut sorted = energy.clone();
    sorted.sort_by(f64::total_cmp);
    let median = sorted[sorted.len() / 2];
    let weight = |c: usize, r: usize| {
        let (dx, dy) = ((c as f64 + 0.5) / cols as f64 - 0.5, (r as f64 + 0.5) / rows as f64 - 0.5);
        let lean = 0.55 + 0.45 * (-(dx * dx + dy * dy) / (2.0 * 0.3 * 0.3)).exp();
        ((energy[r * cols + c] - median).max(0.0)) * lean
    };
    let best = (0..rows).flat_map(|r| (0..cols).map(move |c| (c, r))).map(|(c, r)| weight(c, r)).fold(0.0, f64::max);
    if best <= 1e-9 { return PictureBox::new(0.0, 0.0, 0.3, 0.3); }
    let (mut total, mut mx, mut my) = (0.0, 0.0, 0.0);
    let (mut c0, mut c1, mut r0, mut r1) = (cols, 0, rows, 0);
    for r in 0..rows {
        for c in 0..cols {
            let w = weight(c, r);
            if w < best * 0.5 { continue; }
            total += w;
            mx += w * (c as f64 + 0.5) / cols as f64;
            my += w * (r as f64 + 0.5) / rows as f64;
            (c0, c1, r0, r1) = (c0.min(c), c1.max(c + 1), r0.min(r), r1.max(r + 1));
        }
    }
    let width = ((c1 - c0) as f64 / cols as f64).clamp(0.15, 0.5);
    let height = ((r1 - r0) as f64 / rows as f64).clamp(0.15, 0.5);
    PictureBox::new(mx / total - 0.5, my / total - 0.5, width, height)
}

/// Finds the centre of interest on the clip's first frame and follows it through the clip (on the work thread).
pub fn follow_centre(media_path: &std::path::Path, clip: &Clip, cancel: &super::job::Cancel, report: &mut dyn FnMut(f64)) -> AnalysisResult<TrackedPath> {
    let (start, range) = (clip.source_start, clip.source_range());
    let mut source = frames::open_video(media_path, FrameRequest::analysis(READING_SIZE))?;
    source.seek(start)?;
    let first = source.next_frame()?.ok_or(AnalysisError::NoVideo)?;
    let b = centre_of_interest(&Gray::from_rgba(first.width, first.height, &first.rgba));
    let path = tracking::track(source.as_mut(), b, start, range, false, cancel, report)?;
    if path.is_empty() { return Err(AnalysisError::Failed("Couldn't find anything to keep in frame.".into())); }
    Ok(path)
}

/// The same in the background, for one clip.
pub fn reframe_job(project: &Project, clip_id: Id, media_path: std::path::PathBuf) -> AnalysisResult<Job<TrackedPath>> {
    let clip = project.clip(clip_id).ok_or(AnalysisError::NoVideo)?.clone();
    if project.media_item(clip.media_id).is_none_or(|m| m.kind != MediaKind::Video) { return Err(AnalysisError::NoVideo); }
    Ok(Job::spawn("Auto reframe", move |cancel, report| follow_centre(&media_path, &clip, cancel, report)))
}

/// The frame shapes "Auto reframe sequence" offers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape { Vertical, Square, Portrait }

impl Shape {
    pub const ALL: [Shape; 3] = [Shape::Vertical, Shape::Square, Shape::Portrait];
    pub fn title(self) -> &'static str { match self { Shape::Vertical => "9:16 (TikTok, Reels, Shorts)", Shape::Square => "1:1 (square)", Shape::Portrait => "4:5 (Instagram portrait)" } }
    pub fn short(self) -> &'static str { match self { Shape::Vertical => "9:16", Shape::Square => "1:1", Shape::Portrait => "4:5" } }
    pub fn size(self) -> (i64, i64) { match self { Shape::Vertical => (1080, 1920), Shape::Square => (1080, 1080), Shape::Portrait => (1080, 1350) } }
}

/// Makes a copy of the project in `projects` with its frame set to `shape` and every picture clip reframed, in the
/// background; gives the copy's folder. The copy is saved, ready to open. Clips whose media can't be read keep
/// fitting the frame, and the number left out is in the second value.
pub fn reframe_copy_job(source_folder: std::path::PathBuf, project: Project, shape: Shape) -> Job<(std::path::PathBuf, usize)> {
    Job::spawn("Reframe sequence", move |cancel, report| {
        let root = source_folder.parent().ok_or_else(|| AnalysisError::Failed("That project isn't in the projects folder.".into()))?.to_path_buf();
        let name = format!("{} {}", project.name, shape.short());
        // The project as it is on screen (unsaved changes too), copied with its media.
        let store = crate::store::Store::at(root);
        let folder = store.duplicate(&source_folder, &name).map_err(AnalysisError::Failed)?;
        let fail = |e: String| AnalysisError::Failed(e);
        let mut copy = project.clone();
        copy.id = crate::store::open(&folder).map_err(fail)?.id;
        copy.name = name;
        copy.change_settings(Some(shape.size()), None).map_err(|e| AnalysisError::Failed(e.to_string()))?;
        let clips: Vec<(Id, Id)> = copy.tracks.iter().filter(|t| t.kind == editor_core::TrackKind::Video)
            .flat_map(|t| &t.clips).map(|c| (c.id, c.media_id)).collect();
        let (mut skipped, total) = (0usize, clips.len().max(1));
        for (n, (clip_id, media_id)) in clips.into_iter().enumerate() {
            if cancel.is_cancelled() { let _ = std::fs::remove_dir_all(&folder); return Err(AnalysisError::Cancelled); }
            let Some(item) = copy.media_item(media_id).filter(|m| m.kind == MediaKind::Video).cloned() else { continue };
            let Some(clip) = copy.clip(clip_id).cloned() else { continue };
            let path = crate::store::media_folder(&folder).join(&item.file_name);
            let base = n as f64 / total as f64;
            let mut inner = |v: f64| report(base + v / total as f64);
            match follow_centre(&path, &clip, cancel, &mut inner) {
                Ok(found) => { if apply(&mut copy, &found, clip_id).is_err() { skipped += 1; } }
                Err(AnalysisError::Cancelled) => { let _ = std::fs::remove_dir_all(&folder); return Err(AnalysisError::Cancelled); }
                Err(_) => skipped += 1,
            }
        }
        crate::store::save(&folder, &copy).map_err(AnalysisError::Failed)?;
        Ok((folder, skipped))
    })
}

/// Where the clip's Position should be at each tracked time so the thing is in the middle of the frame, as
/// (timeline time, x, y) in frame widths and heights, the picture filling the frame (`picture`: the media's size,
/// `frame`: the project's) and never uncovering an edge. Smoothed over `smooth` seconds so the pan doesn't jitter.
pub fn pan_points(path: &TrackedPath, clip: &Clip, picture: (f64, f64), frame: (f64, f64), smooth: f64) -> Vec<(Time, f64, f64)> {
    let (pw, ph) = picture;
    let (fw, fh) = frame;
    let fill = (fw / pw).max(fh / ph) * clip.transform.scale;
    // The picture's size in frame widths and heights.
    let (sw, sh) = (pw * fill / fw, ph * fill / fh);
    let (room_x, room_y) = (((sw - 1.0) / 2.0).max(0.0), ((sh - 1.0) / 2.0).max(0.0));
    path.smoothed(smooth).samples().iter().filter_map(|s| {
        let t = clip.timeline_time_at_source(s.time);
        (t >= clip.start && t <= clip.end()).then(|| {
            (t, (-s.b.center_x * sw).clamp(-room_x, room_x), (-s.b.center_y * sh).clamp(-room_y, room_y))
        })
    }).collect()
}

/// Makes the clip fill the frame and pan along the path: Position X and Y keyframes over the clip (replacing its
/// own), marked as an auto reframe.
pub fn apply(p: &mut Project, path: &TrackedPath, clip_id: Id) -> Result<(), String> {
    use crate::editor::looks::{self, ClipProperty};
    let clip = p.clip(clip_id).cloned().ok_or("The clip is no longer there.")?;
    let item = p.media_item(clip.media_id).cloned().ok_or("The clip's media is no longer there.")?;
    let points = pan_points(path, &clip, (item.width.max(1) as f64, item.height.max(1) as f64),
        (p.settings.width.max(1) as f64, p.settings.height.max(1) as f64), 0.8);
    if points.is_empty() { return Err("The clip has nothing tracked to pan along.".into()); }
    clear_keys(p, clip_id)?;
    p.adjust(clip_id, |c| { c.transform.fit = FitMode::Fill; c.extra.insert(MARK.into(), true.into()); }).map_err(|e| e.to_string())?;
    for (property, pick) in [(ClipProperty::X, 0usize), (ClipProperty::Y, 1usize)] {
        let values: Vec<(Time, f64)> = points.iter().map(|pt| (pt.0, if pick == 0 { pt.1 } else { pt.2 })).collect();
        for key in KeyframeReducer::reduce(&values, TOLERANCE) {
            looks::set_keyframe(p, property, clip_id, key.time, key.value, Easing::EaseInOut).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

/// Takes the pan away again: the position keyframes go, the clip is centred and fits the frame as before.
pub fn remove(p: &mut Project, clip_id: Id) -> Result<(), String> {
    clear_keys(p, clip_id)?;
    p.adjust(clip_id, |c| { c.transform.fit = FitMode::Fit; c.transform.x = 0.0; c.transform.y = 0.0; c.extra.remove(MARK); })
        .map_err(|e| e.to_string())
}

fn clear_keys(p: &mut Project, clip_id: Id) -> Result<(), String> {
    use crate::editor::looks::{self, ClipProperty};
    for property in [ClipProperty::X, ClipProperty::Y] {
        let clip = p.clip(clip_id).cloned().ok_or("The clip is no longer there.")?;
        for key in looks::clip_keys(&clip, property) {
            if let Some(t) = looks::key_position(&key, &clip) { looks::remove_keyframe(p, property, clip_id, t).map_err(|e| e.to_string())?; }
        }
    }
    Ok(())
}

/// Whether the clip carries an auto reframe.
pub fn is_on(clip: &Clip) -> bool { clip.extra.get(MARK).and_then(|v| v.as_bool()).unwrap_or(false) }

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::tracking::TrackSample;
    use editor_core::{MediaItem, PlaceMode};

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// A grey picture with a detailed (striped) patch at the given place (0…1 of the picture).
    fn picture_with_detail(cx: f64, cy: f64) -> Gray {
        let (w, h) = (480usize, 270usize);
        let mut g = Gray::new(w, h);
        g.data.iter_mut().for_each(|v| *v = 100.0);
        let (px, py) = ((cx * w as f64) as usize, (cy * h as f64) as usize);
        for y in py.saturating_sub(30)..(py + 30).min(h) {
            for x in px.saturating_sub(40)..(px + 40).min(w) { g.data[y * w + x] = if (x / 3 + y / 3) % 2 == 0 { 30.0 } else { 220.0 }; }
        }
        g
    }

    #[test]
    fn the_guess_goes_to_the_detail_and_a_flat_picture_gives_the_middle() {
        let b = centre_of_interest(&picture_with_detail(0.75, 0.4));
        assert!((b.center_x - 0.25).abs() < 0.06 && (b.center_y + 0.1).abs() < 0.08, "{b:?}");
        let flat = centre_of_interest(&{ let mut g = Gray::new(480, 270); g.data.iter_mut().for_each(|v| *v = 90.0); g });
        assert_eq!((flat.center_x, flat.center_y), (0.0, 0.0));
    }

    fn project_with_clip() -> (Project, Id) {
        let mut p = Project::new("t");
        p.settings.width = 1080;
        p.settings.height = 1920;
        let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(), duration: s(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        let clip = p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        (p, clip.id)
    }

    #[test]
    fn the_pan_keeps_the_thing_in_the_middle_without_uncovering_an_edge() {
        let (mut p, id) = project_with_clip();
        // A thing drifting from left of centre to right of centre.
        let samples = (0..=20).map(|i| TrackSample::new(s(i as f64 * 0.5), PictureBox::new(-0.2 + 0.4 * i as f64 / 20.0, 0.0, 0.1, 0.2))).collect();
        let path = TrackedPath::new(samples);
        let clip = p.clip(id).unwrap().clone();
        let pts = pan_points(&path, &clip, (1920.0, 1080.0), (1080.0, 1920.0), 0.0);
        // The picture filled to the frame's height is 1920/1080*1920 = 3413 px wide: 3.16 frames; room 1.08 each side.
        let (first, last) = (pts.first().unwrap(), pts.last().unwrap());
        assert!(first.1 > 0.0 && last.1 < 0.0, "thing on the left: the picture moves right");
        assert!(pts.iter().all(|p| p.1.abs() <= 1.0786 && p.2 == 0.0));
        apply(&mut p, &path, id).unwrap();
        let c = p.clip(id).unwrap();
        assert!(is_on(c) && c.transform.fit == FitMode::Fill);
        assert!(!crate::editor::looks::clip_keys(c, crate::editor::looks::ClipProperty::X).is_empty());
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        remove(&mut p, id).unwrap();
        let c = p.clip(id).unwrap();
        assert!(!is_on(c) && c.transform.fit == FitMode::Fit);
        assert!(crate::editor::looks::clip_keys(c, crate::editor::looks::ClipProperty::X).is_empty());
    }
}
