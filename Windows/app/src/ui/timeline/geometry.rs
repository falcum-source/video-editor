//! The timeline's arithmetic, kept apart from drawing so it can be tested: where a time is on screen and back,
//! zooming around a point, the ruler's steps and labels, which rows the tracks take.

use editor_core::{Clip, FrameRate, Id, Project, Time, TrackKind};
use std::ops::Range;

pub const HEADER_WIDTH: f32 = 208.0;
pub const RULER_HEIGHT: f32 = 32.0;
pub const VIDEO_ROW: f32 = 56.0;
pub const AUDIO_ROW: f32 = 46.0;
/// How short and how tall a track can be dragged.
pub const MIN_ROW: f32 = 24.0;
pub const MAX_ROW: f32 = 220.0;
/// How near (in pixels) to a track's bottom edge the pointer resizes the track.
pub const ROW_EDGE_PIXELS: f32 = 3.0;
/// Space between the video tracks and the audio tracks.
pub const SECTION_GAP: f32 = 4.0;
/// Pixels per second, from a whole hour on a wide screen to single frames several pixels wide.
pub const MIN_ZOOM: f64 = 0.5;
pub const MAX_ZOOM: f64 = 4000.0;
/// How near (in pixels) a dragged clip or edge has to come to something to snap to it.
pub const SNAP_PIXELS: f64 = 8.0;
/// How near (in pixels) to a clip's edge the pointer trims instead of moving.
pub const EDGE_PIXELS: f32 = 7.0;

/// How the timeline keeps the playhead in sight while it plays (Premiere's "Timeline Playback Auto-Scrolling").
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum Follow {
    /// A page at a time, when the playhead reaches the edge.
    #[default]
    Page,
    /// The view moves along, the playhead kept in the middle.
    Smooth,
    /// The view stays where it is.
    None,
}

/// The visible stretch of time: `left` seconds are at `x0`, `zoom` pixels make a second. View state only: the
/// project itself never holds seconds as decimals.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct View {
    pub left: f64,
    pub zoom: f64,
    pub x0: f32,
    pub width: f32,
}

impl Default for View {
    fn default() -> Self { View { left: 0.0, zoom: 60.0, x0: 0.0, width: 800.0 } }
}

impl View {
    pub fn x(&self, t: Time) -> f32 { self.x0 + ((t.as_seconds() - self.left) * self.zoom) as f32 }
    pub fn time(&self, x: f32) -> Time { Time::seconds(self.left + (x - self.x0) as f64 / self.zoom) }
    pub fn start(&self) -> Time { Time::seconds(self.left) }
    pub fn end(&self) -> Time { Time::seconds(self.left + self.width as f64 / self.zoom) }
    pub fn pixels(&self, t: Time) -> f32 { (t.as_seconds() * self.zoom) as f32 }

    /// Zooms by `factor`, keeping the time under `x` where it is.
    pub fn zoom_around(&mut self, factor: f64, x: f32) {
        let anchor = self.left + (x - self.x0) as f64 / self.zoom;
        self.zoom = (self.zoom * factor).clamp(MIN_ZOOM, MAX_ZOOM);
        self.left = (anchor - (x - self.x0) as f64 / self.zoom).max(0.0);
    }

    pub fn scroll(&mut self, pixels: f32) { self.left = (self.left + pixels as f64 / self.zoom).max(0.0); }

    /// A distance in pixels as time at this zoom.
    pub fn span(&self, pixels: f64) -> Time { Time::seconds(pixels / self.zoom) }

    /// While playing: when the playhead runs off the right edge (or is left of the view), the next page is shown.
    pub fn follow(&mut self, playhead: Time) {
        let t = playhead.as_seconds();
        let page = self.width as f64 / self.zoom;
        if t > self.left + page * 0.97 || t < self.left { self.left = (t - page * 0.03).max(0.0); }
    }

    /// Smooth scrolling: the view moves with the playhead, keeping it in the middle (once it gets there).
    pub fn follow_smooth(&mut self, playhead: Time) {
        let t = playhead.as_seconds();
        let half = self.width as f64 / self.zoom / 2.0;
        if t > self.left + half || t < self.left { self.left = (t - half).max(0.0); }
    }

    /// The zoom that shows `length` across the view, with a little room after it.
    pub fn fit(&mut self, length: Time) {
        let secs = length.as_seconds().max(1.0);
        self.zoom = (self.width as f64 / (secs * 1.08)).clamp(MIN_ZOOM, MAX_ZOOM);
        self.left = 0.0;
    }
}

/// The ruler's labelled step and how many small ticks each step has, so that labels are at least `min_px` apart.
pub fn ruler_step(zoom: f64, rate: FrameRate, min_px: f64) -> (Time, u32) {
    let frame = rate.frame();
    let fps = rate.per_second().round().max(1.0) as i64;
    let frames: [(i64, u32); 4] = [(1, 1), (2, 2), (5, 5), (10, 2)];
    for (n, ticks) in frames {
        let step = Time(frame.0 * n);
        if step.as_seconds() * zoom >= min_px && n < fps { return (step, ticks); }
    }
    let seconds: [(i64, u32); 12] = [(1, 2), (2, 2), (5, 5), (10, 2), (15, 3), (30, 3), (60, 2), (120, 2), (300, 5), (600, 2), (1800, 3), (3600, 2)];
    for (s, ticks) in seconds {
        if s as f64 * zoom >= min_px { return (Time(s * Time::PER_SECOND), ticks); }
    }
    (Time(7200 * Time::PER_SECOND), 2)
}

/// A ruler label: minutes and seconds ("00:02"), with frames when the steps are shorter than a second, hours when needed.
pub fn ruler_label(t: Time, step: Time, rate: FrameRate) -> String {
    let secs_total = (t.0.max(0) + Time::PER_SECOND / 1000) / Time::PER_SECOND;
    let (h, m, s) = (secs_total / 3600, secs_total / 60 % 60, secs_total % 60);
    let clock = if h > 0 { format!("{h}:{m:02}:{s:02}") } else { format!("{m:02}:{s:02}") };
    if step.0 < Time::PER_SECOND {
        let fps = rate.per_second().round().max(1.0) as i64;
        let f = rate.frame_index(t + Time(rate.frame().0 / 2)).rem_euclid(fps);
        if f != 0 { return format!("{f}f"); }
    }
    clock
}

/// Where a track sits, in the tracks area (before vertical scrolling).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Row {
    pub track: usize,
    pub top: f32,
    pub height: f32,
}

/// The rows at their usual heights: see `sized_rows`.
#[cfg(test)]
pub fn rows(project: &Project) -> (Vec<Row>, f32) { sized_rows(project, 1.0, |_| None) }

/// The rows: video tracks first with the top layer on top (the project lists them lowest first), then the audio
/// tracks in order, each as tall as `height` says (dragged by hand) or its kind's usual height times `scale` (the
/// track size chosen in View > Timeline). Gives the rows and
/// their total height.
pub fn sized_rows(project: &Project, scale: f32, height: impl Fn(Id) -> Option<f32>) -> (Vec<Row>, f32) {
    let mut out = vec![];
    let mut y = 0.0;
    let h = |i: usize, usual: f32| height(project.tracks[i].id).map_or(usual, clamp_row);
    let videos: Vec<usize> = (0..project.tracks.len()).filter(|&i| project.tracks[i].kind == TrackKind::Video).collect();
    for &i in videos.iter().rev() {
        let height = h(i, clamp_row(VIDEO_ROW * scale));
        out.push(Row { track: i, top: y, height });
        y += height;
    }
    y += SECTION_GAP;
    for i in (0..project.tracks.len()).filter(|&i| project.tracks[i].kind == TrackKind::Audio) {
        let height = h(i, clamp_row(AUDIO_ROW * scale));
        out.push(Row { track: i, top: y, height });
        y += height;
    }
    (out, y)
}

/// A track height kept between the smallest and the tallest a track may be.
pub fn clamp_row(h: f32) -> f32 { if h.is_finite() { h.clamp(MIN_ROW, MAX_ROW) } else { VIDEO_ROW } }

/// The row whose bottom edge is at a height in the tracks area (within a few pixels), for resizing it.
pub fn row_edge_at(rows: &[Row], y: f32) -> Option<Row> {
    rows.iter().copied().find(|r| (r.top + r.height - y).abs() <= ROW_EDGE_PIXELS)
}

/// The row at a height in the tracks area, if any.
pub fn row_at(rows: &[Row], y: f32) -> Option<Row> { rows.iter().copied().find(|r| y >= r.top && y < r.top + r.height) }

/// The clips (sorted by start, as a track keeps them) that overlap `from..to`: only these are drawn, so a timeline
/// with hundreds of clips costs no more than what is on screen.
/// How far apart in media time a clip's thumbnails are when each covers `span`: a whole number of frames, doubled
/// until it covers the span. Zooming within a factor of two keeps the same times, so the same thumbnails (already
/// decoded and on the graphics card) are used instead of new ones at every step of a pinch.
pub fn thumbnail_step(frame: Time, span: Time) -> Time {
    let mut q = frame.max(Time(1));
    while q < span && q.0 < i64::MAX / 4 { q = Time(q.0 * 2); }
    q
}

pub fn visible_clips(clips: &[Clip], from: Time, to: Time) -> Range<usize> {
    let first = clips.partition_point(|c| c.end() <= from);
    let last = first + clips[first..].partition_point(|c| c.start < to);
    first..last
}

/// Which part of a clip the pointer is on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Part { Start, End, Body }

/// The part of a clip from `x0` to `x1` the pointer at `x` is on. Narrow clips keep a middle third to move by.
pub fn part_at(x0: f32, x1: f32, x: f32) -> Part {
    let edge = EDGE_PIXELS.min((x1 - x0) / 3.0);
    if x < x0 + edge { Part::Start } else if x > x1 - edge { Part::End } else { Part::Body }
}

/// Where a dragged clip snaps: its start or its end to the nearest point within the tolerance, whichever is nearer.
pub fn snap_move(start: Time, length: Time, points: &[Time], tolerance: Time) -> (Time, Option<Time>) {
    let by_start = Project::snap(start, points, tolerance).map(|p| (p - start, p));
    let by_end = Project::snap(start + length, points, tolerance).map(|p| (p - (start + length), p));
    match (by_start, by_end) {
        (Some(a), Some(b)) => { let best = if a.0 .0.abs() <= b.0 .0.abs() { a } else { b }; (start + best.0, Some(best.1)) }
        (Some(a), None) | (None, Some(a)) => (start + a.0, Some(a.1)),
        (None, None) => (start, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn thumbnail_steps_double_from_a_frame() {
        let f = Time(Time::PER_SECOND / 30);
        assert_eq!(thumbnail_step(f, Time(1)), f);
        assert_eq!(thumbnail_step(f, f), f);
        assert_eq!(thumbnail_step(f, Time(f.0 + 1)), Time(f.0 * 2));
        // Anywhere between 2.1 and 4 frames: the same step.
        assert_eq!(thumbnail_step(f, Time(f.0 * 21 / 10)), thumbnail_step(f, Time(f.0 * 4)));
        assert_eq!(thumbnail_step(Time::ZERO, Time(3)), Time(4));
    }

    fn secs(s: f64) -> Time { Time::seconds(s) }

    #[test]
    fn time_and_place_round_trip() {
        let v = View { left: 10.0, zoom: 50.0, x0: 100.0, width: 1000.0 };
        assert_eq!(v.x(secs(10.0)), 100.0);
        assert_eq!(v.x(secs(12.0)), 200.0);
        assert_eq!(v.time(200.0), secs(12.0));
        assert_eq!(v.end(), secs(30.0));
    }

    #[test]
    fn zoom_keeps_the_point_under_the_mouse() {
        let mut v = View { left: 10.0, zoom: 50.0, x0: 100.0, width: 1000.0 };
        let under = v.time(400.0);
        v.zoom_around(2.0, 400.0);
        assert_eq!(v.zoom, 100.0);
        assert!((v.time(400.0).as_seconds() - under.as_seconds()).abs() < 1e-6);
        v.zoom_around(1e9, 400.0);
        assert_eq!(v.zoom, MAX_ZOOM);
        // Never scrolled before the start.
        let mut v = View { left: 0.0, zoom: 50.0, x0: 0.0, width: 1000.0 };
        v.zoom_around(0.5, 500.0);
        assert_eq!(v.left, 0.0);
    }

    #[test]
    fn smooth_scrolling_keeps_the_playhead_in_the_middle() {
        let secs = Time::seconds;
        let mut v = View { left: 0.0, zoom: 100.0, x0: 0.0, width: 1000.0 };
        // 10 s in view: the middle is 5 s. Before it, nothing moves; past it, the view follows.
        v.follow_smooth(secs(3.0));
        assert_eq!(v.left, 0.0);
        v.follow_smooth(secs(7.0));
        assert_eq!(v.left, 2.0);
        v.follow_smooth(secs(1.0));
        assert_eq!(v.left, 0.0);
    }

    #[test]
    fn follows_the_playhead_a_page_at_a_time() {
        let mut v = View { left: 0.0, zoom: 100.0, x0: 0.0, width: 1000.0 };
        v.follow(secs(5.0));
        assert_eq!(v.left, 0.0);
        v.follow(secs(9.9));
        assert!(v.left > 9.0);
        v.follow(secs(1.0));
        assert!(v.left < 1.0);
    }

    #[test]
    fn ruler_steps_grow_as_you_zoom_out() {
        let rate = FrameRate::FPS30;
        assert_eq!(ruler_step(3000.0, rate, 80.0).0, rate.frame());
        assert_eq!(ruler_step(100.0, rate, 80.0).0, secs(1.0));
        assert_eq!(ruler_step(10.0, rate, 80.0).0, secs(10.0));
        assert_eq!(ruler_step(0.5, rate, 80.0).0, secs(300.0));
        // NTSC steps are whole frames too.
        let ntsc = FrameRate::NTSC30;
        assert_eq!(ruler_step(4000.0, ntsc, 80.0).0, ntsc.frame());
    }

    #[test]
    fn ruler_labels() {
        let rate = FrameRate::FPS30;
        assert_eq!(ruler_label(secs(75.0), secs(5.0), rate), "01:15");
        assert_eq!(ruler_label(secs(3725.0), secs(60.0), rate), "1:02:05");
        assert_eq!(ruler_label(Time(rate.frame().0 * 35), rate.frame(), rate), "5f");
        assert_eq!(ruler_label(secs(2.0), rate.frame(), rate), "00:02");
    }

    #[test]
    fn rows_put_the_top_layer_first() {
        let mut p = Project::new("t");
        let v2 = p.add_track(TrackKind::Video);
        p.add_track(TrackKind::Audio);
        let (rows, height) = rows(&p);
        assert_eq!(rows.len(), 4);
        assert_eq!(p.tracks[rows[0].track].id, v2);
        assert_eq!(p.tracks[rows[2].track].kind, TrackKind::Audio);
        assert_eq!(height, 2.0 * VIDEO_ROW + SECTION_GAP + 2.0 * AUDIO_ROW);
        assert_eq!(row_at(&rows, VIDEO_ROW + 1.0).map(|r| r.track), Some(rows[1].track));
        assert_eq!(row_at(&rows, 2.0 * VIDEO_ROW + 1.0), None);
    }

    #[test]
    fn tracks_can_be_resized() {
        let mut p = Project::new("t");
        p.add_track(TrackKind::Audio);
        let v1 = p.tracks[0].id;
        let (rows, total) = sized_rows(&p, 1.0, |id| (id == v1).then_some(100.0));
        assert_eq!(rows[0].height, 100.0);
        assert_eq!(total, 100.0 + SECTION_GAP + 2.0 * AUDIO_ROW);
        assert_eq!(row_edge_at(&rows, 101.0).map(|r| r.track), Some(rows[0].track));
        assert_eq!(row_edge_at(&rows, 50.0), None);
        // Too small or too tall stays within the limits.
        let (rows, _) = sized_rows(&p, 1.0, |_| Some(2.0));
        assert!(rows.iter().all(|r| r.height == MIN_ROW));
        assert_eq!(clamp_row(1000.0), MAX_ROW);
        assert_eq!(clamp_row(f32::NAN), VIDEO_ROW);
    }

    #[test]
    fn only_visible_clips() {
        let clips: Vec<Clip> = (0..100).map(|i| Clip::new(Id::new(), secs(i as f64 * 2.0), secs(2.0))).collect();
        assert_eq!(visible_clips(&clips, secs(10.0), secs(15.0)), 5..8);
        assert_eq!(visible_clips(&clips, secs(500.0), secs(600.0)), 100..100);
        assert_eq!(visible_clips(&clips, secs(0.0), secs(0.5)), 0..1);
        assert_eq!(visible_clips(&[], secs(0.0), secs(1.0)), 0..0);
    }

    #[test]
    fn edges_and_body() {
        assert_eq!(part_at(100.0, 300.0, 103.0), Part::Start);
        assert_eq!(part_at(100.0, 300.0, 297.0), Part::End);
        assert_eq!(part_at(100.0, 300.0, 200.0), Part::Body);
        // A narrow clip still has a middle.
        assert_eq!(part_at(100.0, 109.0, 104.5), Part::Body);
    }

    #[test]
    fn moves_snap_by_either_end() {
        let points = vec![secs(0.0), secs(10.0), secs(20.0)];
        let tol = secs(0.2);
        assert_eq!(snap_move(secs(9.9), secs(3.0), &points, tol), (secs(10.0), Some(secs(10.0))));
        assert_eq!(snap_move(secs(16.9), secs(3.0), &points, tol), (secs(17.0), Some(secs(20.0))));
        assert_eq!(snap_move(secs(5.0), secs(3.0), &points, tol), (secs(5.0), None));
    }

    #[test]
    fn track_size_presets_scale_the_usual_heights() {
        let p = Project::new("x");
        let (a, _) = sized_rows(&p, 1.0, |_| None);
        let (b, _) = sized_rows(&p, 1.6, |_| None);
        let (c, _) = sized_rows(&p, 0.7, |_| None);
        assert!(!a.is_empty());
        for ((a, b), c) in a.iter().zip(&b).zip(&c) { assert!(b.height > a.height && c.height < a.height && c.height >= MIN_ROW, "{a:?} {b:?} {c:?}"); }
        // A height dragged by hand still wins over the preset.
        let id = p.tracks[0].id;
        let (d, _) = sized_rows(&p, 1.6, |i| (i == id).then_some(100.0));
        assert!(d.iter().any(|r| r.height == 100.0));
    }
}
