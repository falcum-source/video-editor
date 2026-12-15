//! Painting the timeline: lanes, clips (with thumbnails, fades, transitions and links), the ruler with its markers,
//! and the playhead. Only what is on screen is drawn.

use super::geometry::{self, Row, View};
use super::thumbs::Thumbs;
use super::Areas;
use crate::editor::Editor;
use crate::media::FrameServer;
use crate::ui::{theme, widgets};
use editor_core::{Clip, MarkerColor, MediaKind, Project, Time, Track, TrackKind};
use egui::{Align2, Color32, CornerRadius, FontId, Painter, Pos2, Rect, Stroke, StrokeKind};

pub struct Scene<'a> {
    pub editor: &'a Editor,
    pub view: View,
    pub scroll_y: f32,
    pub rows: &'a [Row],
    pub areas: Areas,
    pub snap_line: Option<Time>,
    pub frames: &'a FrameServer,
}

pub fn marker_colour(c: MarkerColor) -> (Color32, &'static str) {
    match c {
        MarkerColor::Red => (Color32::from_rgb(235, 72, 72), "Red"),
        MarkerColor::Orange => (Color32::from_rgb(240, 140, 50), "Orange"),
        MarkerColor::Yellow => (Color32::from_rgb(235, 205, 60), "Yellow"),
        MarkerColor::Green => (Color32::from_rgb(80, 200, 110), "Green"),
        MarkerColor::Blue => (Color32::from_rgb(70, 150, 255), "Blue"),
        MarkerColor::Purple => (Color32::from_rgb(170, 110, 240), "Purple"),
    }
}

fn clip_colour(kind: MediaKind) -> Color32 {
    match kind {
        MediaKind::Video => Color32::from_rgb(48, 96, 160),
        MediaKind::Image => Color32::from_rgb(110, 78, 160),
        MediaKind::Title => Color32::from_rgb(170, 106, 44),
        MediaKind::Audio => Color32::from_rgb(40, 124, 84),
    }
}

pub fn paint(painter: &Painter, ctx: &egui::Context, s: &Scene, thumbs: &mut Thumbs, files: &mut widgets::FileCheck) {
    let a = s.areas;
    let project = s.editor.project();
    painter.rect_filled(a.whole, 0, theme::BG);
    painter.rect_filled(a.headers, 0, theme::PANEL);

    let selected = s.editor.selection;
    let linked: Vec<editor_core::Id> = selected.map(|id| project.linked_clips(id).iter().map(|c| c.id).collect()).unwrap_or_default();
    let lanes = painter.with_clip_rect(a.lanes);
    let headers = painter.with_clip_rect(a.headers);
    for row in s.rows {
        let top = a.tracks.min.y + row.top - s.scroll_y;
        let lane = Rect::from_min_max(egui::pos2(a.lanes.min.x, top), egui::pos2(a.lanes.max.x, top + row.height));
        if !lane.intersects(a.tracks) { continue; }
        let track = &project.tracks[row.track];
        let fill = if track.kind == TrackKind::Video { Color32::from_rgb(20, 20, 24) } else { Color32::from_rgb(18, 21, 20) };
        lanes.rect_filled(lane.shrink2(egui::vec2(0.0, 1.0)), 0, fill);
        let head = Rect::from_min_max(egui::pos2(a.headers.min.x, top), egui::pos2(a.headers.max.x, top + row.height));
        headers.rect_filled(head.shrink2(egui::vec2(0.0, 1.0)), 0, theme::RAISED);
        let stripe = Rect::from_min_size(head.min + egui::vec2(0.0, 1.0), egui::vec2(3.0, row.height - 2.0));
        headers.rect_filled(stripe, 0, if track.kind == TrackKind::Video { clip_colour(MediaKind::Video) } else { clip_colour(MediaKind::Audio) });

        let range = geometry::visible_clips(&track.clips, s.view.start(), s.view.end());
        for clip in &track.clips[range] {
            let x0 = s.view.x(clip.start);
            let x1 = s.view.x(clip.end()).max(x0 + 2.0);
            let rect = Rect::from_min_max(egui::pos2(x0, top + 3.0), egui::pos2(x1, top + row.height - 3.0));
            let state = if selected == Some(clip.id) { Pick::Selected } else if linked.contains(&clip.id) { Pick::Linked } else { Pick::None };
            draw_clip(&lanes, ctx, s, project, track, clip, rect, state, thumbs, files);
        }
    }
    // The line between headers and lanes, and the ruler.
    painter.line_segment([a.headers.right_top(), a.headers.right_bottom()], Stroke::new(1.0_f32, theme::LINE));
    ruler(painter, s, project);
    let corner = Rect::from_min_max(a.whole.min, egui::pos2(a.ruler.min.x, a.ruler.max.y));
    painter.rect_filled(corner, 0, theme::PANEL);
    painter.text(corner.left_center() + egui::vec2(10.0, 0.0), Align2::LEFT_CENTER, project.settings.frame_rate.timecode(s.editor.playhead()),
        FontId::monospace(12.0), theme::TEXT);

    if let Some(t) = s.snap_line {
        let x = s.view.x(t);
        painter.with_clip_rect(a.lanes.union(a.ruler)).line_segment([egui::pos2(x, a.ruler.min.y), egui::pos2(x, a.whole.max.y)],
            Stroke::new(1.0_f32, Color32::from_rgb(255, 214, 80)));
    }
    playhead(painter, s);
}

#[derive(Clone, Copy, PartialEq)]
enum Pick { None, Selected, Linked }

#[allow(clippy::too_many_arguments)]
fn draw_clip(p: &Painter, ctx: &egui::Context, s: &Scene, project: &Project, track: &Track, clip: &Clip, rect: Rect, pick: Pick,
    thumbs: &mut Thumbs, files: &mut widgets::FileCheck) {
    let item = project.media_item(clip.media_id);
    let kind = item.map(|i| i.kind).unwrap_or(MediaKind::Video);
    let mut base = clip_colour(kind);
    if track.kind == TrackKind::Audio { base = clip_colour(MediaKind::Audio); }
    let dim = (track.hidden && track.kind == TrackKind::Video) || track.muted || (clip.muted && track.kind == TrackKind::Audio);
    if dim { base = base.gamma_multiply(0.45); }
    if pick == Pick::Selected { base = base.lerp_to_gamma(Color32::WHITE, 0.12); }
    let radius = CornerRadius::same(5);
    p.rect_filled(rect, radius, base);
    let inner = p.with_clip_rect(rect.intersect(p.clip_rect()));

    // Thumbnails along pictures, under a strip for the name.
    let strip = 16.0;
    let pictures = track.kind == TrackKind::Video && matches!(kind, MediaKind::Video | MediaKind::Image) && rect.height() > strip + 12.0;
    if let (true, Some(item)) = (pictures, item) {
        let path = s.editor.media_path(item);
        if files.exists(&path) {
            let area = Rect::from_min_max(egui::pos2(rect.min.x, rect.min.y + strip), rect.max);
            let aspect = if item.width > 0 && item.height > 0 { item.width as f32 / item.height as f32 } else { 16.0 / 9.0 };
            let w = (area.height() * aspect).max(12.0);
            let visible = area.intersect(p.clip_rect());
            let first = ((visible.min.x - area.min.x) / w).floor().max(0.0) as i64;
            let last = ((visible.max.x - area.min.x) / w).ceil() as i64;
            let q = project.frame().max(s.view.span(w as f64));
            for i in first..last {
                let x = area.min.x + i as f32 * w;
                let slot = Rect::from_min_size(egui::pos2(x, area.min.y), egui::vec2(w, area.height()));
                let t = clip.source_time(s.view.time(x).max(clip.start));
                let t = Time((t.0 / q.0) * q.0);
                if let Some(tex) = thumbs.get(ctx, s.frames, &path, t) {
                    let uv = Rect::from_min_max(Pos2::ZERO, egui::pos2(1.0, 1.0));
                    inner.image(tex, slot, uv, if dim { Color32::from_gray(110) } else { Color32::WHITE });
                }
            }
        }
    }
    if track.kind == TrackKind::Audio {
        // A quiet line through the middle where a waveform will go.
        let y = rect.center().y + 4.0;
        inner.line_segment([egui::pos2(rect.min.x, y), egui::pos2(rect.max.x, y)], Stroke::new(1.0_f32, Color32::from_white_alpha(40)));
    }

    // Fades: a darker slope over each end.
    let shade = Color32::from_black_alpha(120);
    let edge = Stroke::new(1.0_f32, Color32::from_white_alpha(150));
    if clip.fade_in > Time::ZERO {
        let w = s.view.pixels(clip.fade_in).min(rect.width());
        let pts = vec![rect.left_top(), egui::pos2(rect.min.x + w, rect.min.y), rect.left_bottom()];
        inner.add(egui::Shape::convex_polygon(pts, shade, Stroke::NONE));
        inner.line_segment([rect.left_bottom(), egui::pos2(rect.min.x + w, rect.min.y)], edge);
    }
    if clip.fade_out > Time::ZERO {
        let w = s.view.pixels(clip.fade_out).min(rect.width());
        let pts = vec![egui::pos2(rect.max.x - w, rect.min.y), rect.right_top(), rect.right_bottom()];
        inner.add(egui::Shape::convex_polygon(pts, shade, Stroke::NONE));
        inner.line_segment([egui::pos2(rect.max.x - w, rect.min.y), rect.right_bottom()], edge);
    }

    // The name, and the speed when it isn't normal.
    if rect.width() > 24.0 {
        let name = match (kind, clip.title_text()) {
            (MediaKind::Title, Some(text)) => text.lines().next().unwrap_or("").to_string(),
            _ => item.map(|i| i.name.clone()).unwrap_or_else(|| "Missing media".into()),
        };
        let label_bg = Rect::from_min_size(rect.min, egui::vec2(rect.width(), strip));
        if pictures { inner.rect_filled(label_bg, CornerRadius { nw: 5, ne: 5, sw: 0, se: 0 }, base.gamma_multiply(0.9)); }
        // The name stays in sight when the clip starts left of the view.
        let mut x = rect.min.x.max(s.areas.lanes.min.x) + 6.0;
        if clip.link_id.is_some() {
            link_mark(&inner, egui::pos2(x + 4.0, rect.min.y + strip / 2.0));
            x += 14.0;
        }
        let text = if (clip.speed - 1.0).abs() > 1e-6 { format!("{name}  {}×", trim_number(clip.speed)) } else { name };
        inner.text(egui::pos2(x, rect.min.y + strip / 2.0), Align2::LEFT_CENTER, text, FontId::proportional(11.5), Color32::WHITE);
        if kind == MediaKind::Title && rect.height() > strip + 12.0 {
            inner.text(egui::pos2(rect.min.x + 8.0, rect.center().y + 6.0), Align2::LEFT_CENTER, "T", FontId::proportional(18.0), Color32::from_white_alpha(140));
        }
    }

    // A transition into this clip: a mark across the cut, as long as the transition.
    if let Some(t) = clip.transition_in {
        let w = s.view.pixels(t.duration).max(10.0);
        let mark = Rect::from_center_size(egui::pos2(rect.min.x, rect.center().y), egui::vec2(w, rect.height() * 0.55));
        let tp = p.with_clip_rect(p.clip_rect());
        tp.rect_filled(mark, 3, Color32::from_rgba_unmultiplied(255, 255, 255, 70));
        tp.rect_stroke(mark, 3, Stroke::new(1.0_f32, Color32::from_white_alpha(200)), StrokeKind::Inside);
        tp.line_segment([mark.left_top(), mark.right_bottom()], Stroke::new(1.0_f32, Color32::from_white_alpha(200)));
        tp.line_segment([mark.left_bottom(), mark.right_top()], Stroke::new(1.0_f32, Color32::from_white_alpha(200)));
    }

    let outline = match pick {
        Pick::Selected => Stroke::new(2.0_f32, Color32::WHITE),
        Pick::Linked => Stroke::new(1.5_f32, theme::ACCENT),
        Pick::None => Stroke::new(1.0_f32, Color32::from_black_alpha(160)),
    };
    p.rect_stroke(rect, radius, outline, StrokeKind::Inside);
    if track.locked {
        inner.text(rect.right_top() + egui::vec2(-8.0, 8.0), Align2::RIGHT_CENTER, "🔒", FontId::proportional(10.0), Color32::from_white_alpha(170));
    }
}

/// Two small rings: this clip is linked to others (a video's picture and its sound).
fn link_mark(p: &Painter, c: Pos2) {
    let stroke = Stroke::new(1.3_f32, Color32::WHITE);
    p.circle_stroke(c + egui::vec2(-2.0, 0.0), 3.0, stroke);
    p.circle_stroke(c + egui::vec2(2.5, 0.0), 3.0, stroke);
}

fn trim_number(v: f64) -> String {
    let s = format!("{v:.2}");
    s.trim_end_matches('0').trim_end_matches('.').to_string()
}

fn ruler(painter: &Painter, s: &Scene, project: &Project) {
    let r = s.areas.ruler;
    let p = painter.with_clip_rect(r);
    p.rect_filled(r, 0, theme::PANEL);
    p.line_segment([r.left_bottom(), r.right_bottom()], Stroke::new(1.0_f32, theme::LINE));
    let rate = project.settings.frame_rate;
    let (step, ticks) = geometry::ruler_step(s.view.zoom, rate, 90.0);
    let first = (s.view.start().0 / step.0).max(0);
    let mut i = first;
    loop {
        let t = Time(i * step.0);
        if t > s.view.end() { break; }
        let x = s.view.x(t);
        p.line_segment([egui::pos2(x, r.max.y - 12.0), egui::pos2(x, r.max.y)], Stroke::new(1.0_f32, theme::TEXT_DIM));
        p.text(egui::pos2(x + 4.0, r.min.y + 9.0), Align2::LEFT_CENTER, geometry::ruler_label(t, step, rate), FontId::proportional(11.0), theme::TEXT_DIM);
        for k in 1..ticks {
            let xt = s.view.x(Time(t.0 + step.0 * k as i64 / ticks as i64));
            p.line_segment([egui::pos2(xt, r.max.y - 5.0), egui::pos2(xt, r.max.y)], Stroke::new(1.0_f32, theme::LINE));
        }
        i += 1;
    }
    // The end of the project.
    let end = s.view.x(project.duration());
    p.line_segment([egui::pos2(end, r.min.y + 4.0), egui::pos2(end, r.max.y)], Stroke::new(1.0_f32, Color32::from_white_alpha(60)));
    // Markers: a flag with the name, in its colour, and a faint line down through the tracks.
    let lanes = painter.with_clip_rect(s.areas.lanes);
    for m in project.markers.iter().filter(|m| m.time >= s.view.start() && m.time <= s.view.end()) {
        let (colour, _) = marker_colour(m.color);
        let x = s.view.x(m.time);
        let flag = vec![egui::pos2(x - 5.0, r.max.y - 12.0), egui::pos2(x + 5.0, r.max.y - 12.0), egui::pos2(x + 5.0, r.max.y - 5.0),
            egui::pos2(x, r.max.y), egui::pos2(x - 5.0, r.max.y - 5.0)];
        p.add(egui::Shape::convex_polygon(flag, colour, Stroke::NONE));
        if !m.name.is_empty() {
            p.text(egui::pos2(x + 8.0, r.max.y - 9.0), Align2::LEFT_CENTER, &m.name, FontId::proportional(10.5), colour);
        }
        lanes.line_segment([egui::pos2(x, s.areas.lanes.min.y), egui::pos2(x, s.areas.lanes.max.y)], Stroke::new(1.0_f32, colour.gamma_multiply(0.35)));
    }
}

fn playhead(painter: &Painter, s: &Scene) {
    let x = s.view.x(s.editor.playhead());
    if x < s.areas.lanes.min.x - 1.0 || x > s.areas.lanes.max.x + 1.0 { return; }
    let r = s.areas.ruler;
    let p = painter.with_clip_rect(s.areas.lanes.union(r));
    p.line_segment([egui::pos2(x, r.min.y), egui::pos2(x, s.areas.whole.max.y)], Stroke::new(1.5_f32, theme::PLAYHEAD));
    let head = vec![egui::pos2(x - 6.0, r.min.y), egui::pos2(x + 6.0, r.min.y), egui::pos2(x + 6.0, r.min.y + 8.0), egui::pos2(x, r.min.y + 14.0), egui::pos2(x - 6.0, r.min.y + 8.0)];
    p.add(egui::Shape::convex_polygon(head, theme::PLAYHEAD, Stroke::NONE));
}
