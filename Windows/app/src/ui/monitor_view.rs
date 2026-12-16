//! How the Program monitor shows the picture, as Premiere's monitor settings: its zoom (Fit, or 25–400 % of the
//! frame's own size, panned with the middle button), a before/after comparison of the selected clip (split by a
//! line that can be dragged, or side by side; "before" is the clip without its colour, or its file as it is), and
//! overlays: the
//! title and action safe margins and guides (thirds and the centre). This is only the arithmetic and the drawing
//! of the overlays; the preview uses it. The safe margins and the sites' covered areas are the core's
//! (editor_core::safe_zones), as on the iPad.

use egui::{Color32, Painter, Pos2, Rect, Stroke, Vec2};
use serde::{Deserialize, Serialize};

/// The zooms offered besides Fit, as a fraction of the frame's own size.
pub const ZOOMS: [f32; 7] = [0.25, 0.5, 0.75, 1.0, 1.5, 2.0, 4.0];

/// Before and after, for the selected clip.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Compare {
    #[default]
    Off,
    /// One picture: before on the left half, after on the right.
    Split,
    /// Two pictures next to each other.
    SideBySide,
}

impl Compare {
    pub const ALL: [Compare; 3] = [Compare::Off, Compare::Split, Compare::SideBySide];
    pub fn title(self) -> &'static str {
        match self { Compare::Off => "Off", Compare::Split => "Split (before | after)", Compare::SideBySide => "Side by side" }
    }
}

/// What "before" shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Before {
    /// The clip with its effects and masks but none of its colour (Lumetri's before/after).
    #[default]
    WithoutColor,
    /// The clip's file as it is: no colour, no effects.
    Original,
}

impl Before {
    pub const ALL: [Before; 2] = [Before::WithoutColor, Before::Original];
    pub fn title(self) -> &'static str {
        match self { Before::WithoutColor => "Before: without its colour", Before::Original => "Before: the file as it is" }
    }
}

/// Where the split line is across the frame, `share` of the way from the left (None: the middle); never right at
/// an edge, so it can always be grabbed again.
pub fn split_x(area: Rect, share: Option<f32>) -> f32 {
    area.min.x + area.width() * share.unwrap_or(0.5).clamp(0.02, 0.98)
}

/// The share of the frame's width a point is at, for a dragged split line.
pub fn split_share(area: Rect, x: f32) -> f32 {
    ((x - area.min.x) / area.width().max(1.0)).clamp(0.02, 0.98)
}

/// Where the frame (`frame`: its size in pixels) is drawn in `room`: fitted, or at `zoom` of its own size
/// (`ppp`: pixels per point), centred and moved by `pan`.
pub fn frame_rect(frame: Vec2, room: Rect, zoom: Option<f32>, ppp: f32, pan: Vec2) -> Rect {
    let size = match zoom {
        None => fit(frame, room).size(),
        Some(z) => frame * z / ppp.max(0.1),
    };
    Rect::from_center_size(room.center() + pan, size.max(Vec2::splat(1.0)))
}

/// The zoom the picture is drawn at now: its own `zoom`, or the fitted size's share of its pixels.
pub fn shown_zoom(frame: Vec2, room: Rect, zoom: Option<f32>, ppp: f32) -> f32 {
    zoom.unwrap_or_else(|| fit(frame, room).width() * ppp / frame.x.max(1.0))
}

/// The smallest and largest zoom the wheel reaches.
pub const WHEEL_ZOOM: (f32, f32) = (0.1, 8.0);

/// The wheel's zoom by `factor` around the point under the pointer (that point of the picture stays under it): the
/// new zoom and pan. Zooming out past the fitted size goes back to fit.
pub fn zoom_at(frame: Vec2, room: Rect, zoom: Option<f32>, ppp: f32, pan: Vec2, pointer: Pos2, factor: f32) -> (Option<f32>, Vec2) {
    let now = shown_zoom(frame, room, zoom, ppp);
    let fitted = shown_zoom(frame, room, None, ppp);
    let new = (now * factor).clamp(WHEEL_ZOOM.0, WHEEL_ZOOM.1);
    if factor < 1.0 && new <= fitted * 1.001 {
        return (None, Vec2::ZERO);
    }
    let centre = room.center() + pan;
    let from_centre = (pointer - centre) * (new / now);
    let pan = pointer - from_centre - room.center();
    (Some(new), pan)
}

/// `size` as large as fits in `room`, its shape kept, centred.
pub fn fit(size: Vec2, room: Rect) -> Rect {
    let aspect = size.x.max(1.0) / size.y.max(1.0);
    let mut s = Vec2::new(room.width(), room.width() / aspect);
    if s.y > room.height() { s = Vec2::new(room.height() * aspect, room.height()); }
    Rect::from_center_size(room.center(), s)
}

/// A pan kept so that some of the picture always stays on screen (half the overflow each way).
pub fn clamp_pan(pan: Vec2, picture: Vec2, room: Rect) -> Vec2 {
    let max = ((picture - room.size()) * 0.5).max(Vec2::ZERO);
    Vec2::new(pan.x.clamp(-max.x, max.x), pan.y.clamp(-max.y, max.y))
}

/// Side by side: the room's two halves (a small gap between), before on the left.
pub fn halves(room: Rect) -> (Rect, Rect) {
    let gap = 6.0;
    let w = (room.width() - gap) / 2.0;
    (Rect::from_min_size(room.min, Vec2::new(w, room.height())), Rect::from_min_size(Pos2::new(room.min.x + w + gap, room.min.y), Vec2::new(w, room.height())))
}

/// A rectangle given in fractions of the frame, on screen.
fn on_frame(frame: Rect, r: editor_core::safe_zones::NormalizedRect) -> Rect {
    Rect::from_min_size(frame.min + Vec2::new(frame.width() * r.x as f32, frame.height() * r.y as f32),
                        Vec2::new(frame.width() * r.width as f32, frame.height() * r.height as f32))
}

/// The action safe (93 %) and title safe (90 %) rectangles of a frame drawn at `frame`.
pub fn safe_rects(frame: Rect) -> (Rect, Rect) {
    use editor_core::safe_zones::SafeZones;
    (on_frame(frame, SafeZones::action_safe_area()), on_frame(frame, SafeZones::title_safe_area()))
}

/// What a tall site puts over the video (its buttons, the name and caption…), shaded and named, for a frame of
/// `size` pixels: nothing for a site that shows the video plain, or for a frame that isn't tall.
pub fn draw_site_zones(p: &Painter, frame: Rect, site: editor_core::platform_presets::SocialPlatform, size: (i64, i64)) {
    let zones = editor_core::safe_zones::SafeZones::zones(site, size.0, size.1);
    let fill = Color32::from_rgba_unmultiplied(255, 90, 90, 40);
    let stroke = Stroke::new(1.0_f32, Color32::from_rgba_unmultiplied(255, 120, 120, 160));
    for area in &zones.covered {
        let r = on_frame(frame, area.rect);
        p.rect_filled(r, 0, fill);
        p.rect_stroke(r, 0, stroke, egui::StrokeKind::Inside);
        let font = egui::FontId::proportional(10.0);
        let text = p.layout(area.title.to_string(), font, Color32::from_white_alpha(200), (r.width() - 8.0).max(20.0));
        if text.size().y + 6.0 <= r.height() { p.galley(r.min + Vec2::new(4.0, 3.0), text, Color32::WHITE); }
    }
}

/// The safe margins over the picture, thin and light as Premiere draws them.
pub fn draw_safe_margins(p: &Painter, frame: Rect) {
    let (action, title) = safe_rects(frame);
    let stroke = Stroke::new(1.0_f32, Color32::from_white_alpha(140));
    p.rect_stroke(action, 0, stroke, egui::StrokeKind::Middle);
    p.rect_stroke(title, 0, stroke, egui::StrokeKind::Middle);
    // The centre cross Premiere draws with them.
    let c = frame.center();
    let arm = frame.width().min(frame.height()) * 0.03;
    p.line_segment([c - Vec2::new(arm, 0.0), c + Vec2::new(arm, 0.0)], stroke);
    p.line_segment([c - Vec2::new(0.0, arm), c + Vec2::new(0.0, arm)], stroke);
}

/// Guides: the thirds, to place things by.
pub fn draw_guides(p: &Painter, frame: Rect) {
    let stroke = Stroke::new(1.0_f32, Color32::from_rgba_unmultiplied(120, 190, 255, 110));
    for k in [1.0 / 3.0, 2.0 / 3.0] {
        let x = frame.min.x + frame.width() * k;
        let y = frame.min.y + frame.height() * k;
        p.line_segment([Pos2::new(x, frame.min.y), Pos2::new(x, frame.max.y)], stroke);
        p.line_segment([Pos2::new(frame.min.x, y), Pos2::new(frame.max.x, y)], stroke);
    }
}

/// A small label in a corner of the picture ("Before", "After").
pub fn tag(p: &Painter, at: Pos2, text: &str, left: bool) {
    let font = egui::FontId::proportional(11.0);
    let galley = p.layout_no_wrap(text.to_string(), font, Color32::WHITE);
    let size = galley.size() + Vec2::new(10.0, 4.0);
    let rect = if left { Rect::from_min_size(at + Vec2::new(6.0, 6.0), size) } else { Rect::from_min_size(at + Vec2::new(-6.0 - size.x, 6.0), size) };
    p.rect_filled(rect, crate::ui::theme::corner(3), Color32::from_black_alpha(160));
    p.galley(rect.min + Vec2::new(5.0, 2.0), galley, Color32::WHITE);
}

/// A position typed into a monitor's clock: a timecode ("00:01:02:03", "1:02:03"), seconds with a point ("12.5"),
/// or a frame number ("300", or "300f"); "+10" and "-10" move that many frames from `now`. On the project's frames,
/// never before the start. None when it isn't one.
pub fn parse_position(text: &str, rate: editor_core::FrameRate, now: editor_core::Time) -> Option<editor_core::Time> {
    use editor_core::Time;
    let t = text.trim();
    if t.is_empty() { return None; }
    let frame = rate.frame();
    let frames = |n: i64| Time(frame.0 * n);
    if let Some(rest) = t.strip_prefix('+') { return rest.trim().parse::<i64>().ok().map(|n| rate.snap(now) + frames(n)); }
    if let Some(rest) = t.strip_prefix('-') { return rest.trim().parse::<i64>().ok().map(|n| (rate.snap(now) - frames(n)).max(Time::ZERO)); }
    if t.contains([':', ';']) || t.contains('.') { return super::multicam::parse_timecode(t, rate); }
    let digits = t.strip_suffix(['f', 'F']).unwrap_or(t).trim();
    digits.parse::<i64>().ok().filter(|n| *n >= 0).map(frames)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_wheel_zooms_around_the_pointer_and_back_to_fit() {
        let frame = Vec2::new(1920.0, 1080.0);
        let room = Rect::from_min_size(Pos2::ZERO, Vec2::new(960.0, 540.0));
        let pointer = Pos2::new(700.0, 400.0);
        // The picture's pixel under the pointer, before and after.
        let pixel = |zoom: Option<f32>, pan: Vec2| {
            let r = frame_rect(frame, room, zoom, 1.0, pan);
            (pointer - r.min) / r.width() * frame.x
        };
        let before = pixel(None, Vec2::ZERO);
        let (zoom, pan) = zoom_at(frame, room, None, 1.0, Vec2::ZERO, pointer, 2.0);
        assert!((zoom.unwrap() - 1.0).abs() < 1e-4, "fit is 50 %, twice that is 100 %");
        let after = pixel(zoom, pan);
        assert!((before - after).length() < 0.01, "{before:?} {after:?}");
        // Zooming back out past the fit is the fit.
        assert_eq!(zoom_at(frame, room, zoom, 1.0, pan, pointer, 0.4), (None, Vec2::ZERO));
        // Never past 800 %.
        assert_eq!(zoom_at(frame, room, Some(6.0), 1.0, Vec2::ZERO, pointer, 4.0).0, Some(WHEEL_ZOOM.1));
    }

    #[test]
    fn the_split_line_stays_inside_the_frame_and_follows_the_drag() {
        let area = Rect::from_min_size(Pos2::new(100.0, 50.0), Vec2::new(800.0, 450.0));
        assert_eq!(split_x(area, None), 500.0);
        assert_eq!(split_x(area, Some(0.25)), 300.0);
        // Never right at an edge, so it can be grabbed again.
        assert_eq!(split_x(area, Some(0.0)), 116.0);
        assert_eq!(split_share(area, 300.0), 0.25);
        assert_eq!(split_share(area, 2000.0), 0.98);
        assert_eq!(Before::default(), Before::WithoutColor);
    }

    #[test]
    fn typed_positions() {
        use editor_core::{FrameRate, Time};
        let r = FrameRate::FPS30;
        let f = |n: i64| Time(r.frame().0 * n);
        assert_eq!(parse_position("00:00:01:15", r, Time::ZERO), Some(f(45)));
        assert_eq!(parse_position("1:00:00", r, Time::ZERO), Some(f(1800)));
        assert_eq!(parse_position("300", r, Time::ZERO), Some(f(300)));
        assert_eq!(parse_position("12f", r, Time::ZERO), Some(f(12)));
        assert_eq!(parse_position("2.5", r, Time::ZERO), Some(f(75)));
        assert_eq!(parse_position("+10", r, f(5)), Some(f(15)));
        assert_eq!(parse_position("-10", r, f(5)), Some(Time::ZERO));
        assert_eq!(parse_position("soon", r, Time::ZERO), None);
        assert_eq!(parse_position("", r, Time::ZERO), None);
    }

    #[test]
    fn the_frame_fits_or_takes_its_zoom() {
        let room = Rect::from_min_size(Pos2::ZERO, Vec2::new(800.0, 600.0));
        let frame = Vec2::new(1920.0, 1080.0);
        let fitted = frame_rect(frame, room, None, 1.0, Vec2::ZERO);
        assert_eq!(fitted.size(), Vec2::new(800.0, 450.0));
        assert_eq!(fitted.center(), room.center());
        // 50 % of 1920 is 960 pixels: 480 points at 2 pixels a point.
        assert_eq!(frame_rect(frame, room, Some(0.5), 2.0, Vec2::ZERO).size(), Vec2::new(480.0, 270.0));
        assert_eq!(frame_rect(frame, room, Some(1.0), 1.0, Vec2::new(10.0, 0.0)).center(), Pos2::new(410.0, 300.0));
    }

    #[test]
    fn panning_keeps_the_picture_on_screen() {
        let room = Rect::from_min_size(Pos2::ZERO, Vec2::new(800.0, 600.0));
        assert_eq!(clamp_pan(Vec2::new(5000.0, -5000.0), Vec2::new(1920.0, 1080.0), room), Vec2::new(560.0, -240.0));
        // A picture smaller than the room doesn't move.
        assert_eq!(clamp_pan(Vec2::new(50.0, 50.0), Vec2::new(400.0, 300.0), room), Vec2::ZERO);
    }

    #[test]
    fn safe_margins_and_halves() {
        let frame = Rect::from_min_size(Pos2::ZERO, Vec2::new(1000.0, 500.0));
        let (action, title) = safe_rects(frame);
        // The core's areas: action safe 93 %, title safe 90 % (3.5 % and 5 % in from each side).
        let near = |a: Rect, b: Rect| (a.min - b.min).length() < 1e-3 && (a.max - b.max).length() < 1e-3;
        assert!(near(action, Rect::from_min_max(Pos2::new(35.0, 17.5), Pos2::new(965.0, 482.5))), "{action:?}");
        assert!(near(title, Rect::from_min_max(Pos2::new(50.0, 25.0), Pos2::new(950.0, 475.0))), "{title:?}");
        let (l, r) = halves(Rect::from_min_size(Pos2::ZERO, Vec2::new(806.0, 300.0)));
        assert_eq!((l.width(), r.min.x, r.max.x), (400.0, 406.0, 806.0));
    }
}
