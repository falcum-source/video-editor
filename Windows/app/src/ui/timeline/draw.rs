//! Painting the timeline: lanes, clips (with thumbnails, fades, transitions and links), the ruler with its markers,
//! and the playhead. Only what is on screen is drawn.

use super::geometry::{self, Row, View};
use super::thumbs::Thumbs;
use super::Areas;
use crate::editor::Editor;
use crate::media::{waveform::Waveforms, FrameServer};
use crate::ui::{icons, theme, widgets};
use editor_core::{Clip, MarkerColor, MediaItem, MediaKind, Project, Time, TimeRange, Track, TrackKind};
use egui::{Align2, Color32, CornerRadius, FontId, Painter, Pos2, Rect, Stroke, StrokeKind};

pub struct Scene<'a> {
    pub editor: &'a Editor,
    pub view: View,
    pub scroll_y: f32,
    pub rows: &'a [Row],
    pub areas: Areas,
    pub snap_line: Option<Time>,
    pub frames: &'a FrameServer,
    pub waveforms: &'a Waveforms,
    /// "Show clip keyframes": the value the lines over the clips show.
    pub key_lines: Option<crate::editor::looks::ClipProperty>,
    pub cut_preview: &'a [editor_core::TimeRange],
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

/// A clip's fill: blue for pictures, purple for titles, teal or green for sound (audio tracks take turns, so
/// neighbouring tracks are told apart).
fn clip_colour(kind: MediaKind, audio_index: usize) -> Color32 {
    match kind {
        MediaKind::Video => Color32::from_rgb(29, 74, 122),
        MediaKind::Image => Color32::from_rgb(62, 58, 128),
        MediaKind::Title => Color32::from_rgb(104, 58, 146),
        MediaKind::Adjustment => Color32::from_rgb(122, 92, 40),
        MediaKind::Sequence => Color32::from_rgb(40, 96, 132),
        MediaKind::Audio => if audio_index.is_multiple_of(2) { Color32::from_rgb(24, 92, 82) } else { Color32::from_rgb(36, 92, 52) },
    }
}

/// The lighter colour a sound clip's waveform is drawn in.
fn wave_colour(audio_index: usize) -> Color32 {
    if audio_index.is_multiple_of(2) { Color32::from_rgb(96, 222, 186) } else { Color32::from_rgb(128, 226, 140) }
}

/// The small label at the start of a track's header: blue for video tracks, and blue or green for sound tracks.
pub fn badge_colour(kind: TrackKind, audio_index: usize) -> Color32 {
    match kind {
        TrackKind::Video => Color32::from_rgb(40, 98, 158),
        TrackKind::Audio => if audio_index.is_multiple_of(2) { Color32::from_rgb(40, 98, 158) } else { Color32::from_rgb(34, 112, 82) },
    }
}

/// Which sound track (0 for the first) each track is, for the colours.
pub fn audio_index(project: &Project, track: usize) -> usize {
    project.tracks[..track].iter().filter(|t| t.kind == TrackKind::Audio).count()
}

pub fn paint(painter: &Painter, ctx: &egui::Context, s: &Scene, thumbs: &mut Thumbs, files: &mut widgets::FileCheck) {
    let a = s.areas;
    let project = s.editor.project();
    painter.rect_filled(a.whole, 0, theme::PANEL);
    painter.rect_filled(a.lanes, 0, LANE);

    let selected = s.editor.selection;
    let picked = s.editor.selected_ids();
    let linked: Vec<editor_core::Id> = selected.map(|id| project.linked_clips(id).iter().map(|c| c.id).collect()).unwrap_or_default();
    // Each clip's media item, looked up once per frame instead of searching the list for every clip.
    let items: std::collections::HashMap<editor_core::Id, &MediaItem> = project.media.iter().map(|m| (m.id, m)).collect();
    let lanes = painter.with_clip_rect(a.lanes);
    let headers = painter.with_clip_rect(a.headers);
    for row in s.rows {
        let top = a.tracks.min.y + row.top - s.scroll_y;
        let lane = Rect::from_min_max(egui::pos2(a.lanes.min.x, top), egui::pos2(a.lanes.max.x, top + row.height));
        if !lane.intersects(a.tracks) { continue; }
        let track = &project.tracks[row.track];
        lanes.hline(lane.x_range(), lane.max.y - 0.5, Stroke::new(1.0_f32, theme::LINE));
        let head = Rect::from_min_max(egui::pos2(a.headers.min.x, top), egui::pos2(a.headers.max.x, top + row.height));
        headers.rect_filled(head.shrink2(egui::vec2(0.0, 1.0)), 0, Color32::from_rgb(27, 32, 42));
        headers.hline(head.x_range(), head.max.y - 0.5, Stroke::new(1.0_f32, theme::LINE));

        let audio = audio_index(project, row.track);
        let range = geometry::visible_clips(&track.clips, s.view.start(), s.view.end());
        for clip in &track.clips[range] {
            let x0 = s.view.x(clip.start);
            let x1 = s.view.x(clip.end()).max(x0 + 2.0);
            let rect = Rect::from_min_max(egui::pos2(x0, top + 3.0), egui::pos2(x1, top + row.height - 3.0));
            let state = if selected == Some(clip.id) || picked.contains(&clip.id) { Pick::Selected } else if linked.contains(&clip.id) { Pick::Linked } else { Pick::None };
            let item = items.get(&clip.media_id).copied();
            draw_clip(&lanes, ctx, s, project, track, audio, clip, item, rect, state, thumbs, files);
        }
        // Transitions and the selected clip's fade handles go over the clips beside them.
        for clip in &track.clips[geometry::visible_clips(&track.clips, s.view.start(), s.view.end())] {
            let rect = Rect::from_min_max(egui::pos2(s.view.x(clip.start), top + 3.0), egui::pos2(s.view.x(clip.end()), top + row.height - 3.0));
            if let Some(t) = clip.transition_in { transition_mark(&lanes, s, rect, t.duration); }
            if selected == Some(clip.id) && !track.locked { fade_handles(&lanes, s, clip, rect); }
            if selected == Some(clip.id) { keyframe_marks(&lanes, s, clip, rect); }
            if let Some(chosen) = s.key_lines { super::key_lines::paint(&lanes, &s.view, clip, track.kind, chosen, rect, track.locked); }
        }
    }
    // What Remove silences would cut: a red band down through the tracks.
    for r in s.cut_preview {
        let (x0, x1) = (s.view.x(r.start), s.view.x(r.end()).max(s.view.x(r.start) + 1.0));
        lanes.rect_filled(Rect::from_min_max(egui::pos2(x0, a.lanes.min.y), egui::pos2(x1, a.lanes.max.y)), 0, Color32::from_rgba_unmultiplied(230, 60, 60, 70));
    }
    // The line between headers and lanes, and the ruler.
    painter.line_segment([a.headers.right_top(), a.headers.right_bottom()], Stroke::new(1.0_f32, theme::LINE));
    ruler(painter, s, project);
    let corner = Rect::from_min_max(a.whole.min, egui::pos2(a.ruler.min.x, a.ruler.max.y));
    painter.rect_filled(corner, 0, theme::PANEL);
    painter.hline(corner.x_range(), corner.max.y - 0.5, Stroke::new(1.0_f32, theme::LINE));

    if let Some(t) = s.snap_line {
        let x = s.view.x(t);
        painter.with_clip_rect(a.lanes.union(a.ruler)).line_segment([egui::pos2(x, a.ruler.min.y), egui::pos2(x, a.whole.max.y)],
            Stroke::new(1.0_f32, theme::AMBER));
    }
    playhead(painter, s);
}

const LANE: Color32 = Color32::from_rgb(17, 20, 27);

/// The render cache's bar along the top of the ruler: red where heavy and not rendered (the preview may stutter),
/// amber while rendering, green where a rendered file plays.
pub fn render_bar(painter: &Painter, view: &View, ruler: Rect, bar: &[crate::render_cache::BarSegment]) {
    use crate::render_cache::RenderStatus;
    let p = painter.with_clip_rect(ruler);
    for seg in bar {
        let colour = match seg.status {
            RenderStatus::None => continue,
            RenderStatus::Unrendered => Color32::from_rgb(214, 64, 64),
            RenderStatus::Rendering => theme::AMBER,
            RenderStatus::Rendered => Color32::from_rgb(70, 190, 100),
        };
        let (x0, x1) = (view.x(seg.range.start), view.x(seg.range.end()));
        if x1 < ruler.min.x || x0 > ruler.max.x { continue; }
        p.rect_filled(Rect::from_min_max(egui::pos2(x0, ruler.min.y), egui::pos2(x1.max(x0 + 1.0), ruler.min.y + 3.0)), 0, colour);
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Pick { None, Selected, Linked }

#[allow(clippy::too_many_arguments)]
fn draw_clip(p: &Painter, ctx: &egui::Context, s: &Scene, project: &Project, track: &Track, audio: usize, clip: &Clip,
    item: Option<&MediaItem>, rect: Rect, pick: Pick, thumbs: &mut Thumbs, files: &mut widgets::FileCheck) {
    let kind = item.map(|i| i.kind).unwrap_or(MediaKind::Video);
    let shown_kind = if track.kind == TrackKind::Audio { MediaKind::Audio } else { kind };
    let mut base = clip_colour(shown_kind, audio);
    let dim = (track.hidden && track.kind == TrackKind::Video) || track.muted || (clip.muted && track.kind == TrackKind::Audio);
    if dim { base = base.gamma_multiply(0.45); }
    let radius = CornerRadius::same(4);
    p.rect_filled(rect, radius, base);
    let inner = p.with_clip_rect(rect.intersect(p.clip_rect()));

    // Pictures: a film strip of thumbnails under a strip for the name.
    let strip = 16.0;
    let pictures = track.kind == TrackKind::Video && matches!(kind, MediaKind::Video | MediaKind::Image) && rect.height() > strip + 12.0;
    if let (true, Some(item)) = (pictures, item) {
        let path = s.editor.media_path(item);
        let area = Rect::from_min_max(egui::pos2(rect.min.x, rect.min.y + strip), rect.max);
        if files.exists(&path) {
            let aspect = if item.width > 0 && item.height > 0 { item.width as f32 / item.height as f32 } else { 16.0 / 9.0 };
            let w = (area.height() * aspect).max(12.0);
            let visible = area.intersect(p.clip_rect());
            let first = ((visible.min.x - area.min.x) / w).floor().max(0.0) as i64;
            let last = ((visible.max.x - area.min.x) / w).ceil() as i64;
            let q = geometry::thumbnail_step(project.frame(), s.view.span(w as f64));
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
        } else {
            // Missing media: faint diagonal lines where the pictures would be.
            let lines = inner.with_clip_rect(area.intersect(p.clip_rect()));
            let mut x = area.min.x - area.height();
            while x < area.max.x {
                lines.line_segment([egui::pos2(x, area.max.y), egui::pos2(x + area.height(), area.min.y)], Stroke::new(1.0_f32, Color32::from_white_alpha(18)));
                x += 10.0;
            }
        }
    }
    if track.kind == TrackKind::Audio { waveform(&inner, s, clip, item, rect.shrink2(egui::vec2(0.0, 2.0)), audio, dim); }
    if kind == MediaKind::Title && track.kind == TrackKind::Video {
        // A title: its words, spaced out, across the middle.
        let text = clip.title_text().unwrap_or("").lines().next().unwrap_or("").to_uppercase();
        let job = widgets::spaced(&text, FontId::proportional(11.0), Color32::from_white_alpha(230), 3.0);
        let galley = inner.layout_job(job);
        let at = egui::pos2(rect.min.x.max(s.areas.lanes.min.x) + 10.0, rect.center().y + 4.0 - galley.size().y / 2.0);
        inner.galley(at, galley, Color32::WHITE);
    }

    // Fades: a darker slope over each end.
    let shade = Color32::from_black_alpha(110);
    let edge = Stroke::new(1.0_f32, Color32::from_white_alpha(140));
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
    if rect.width() > 24.0 && kind != MediaKind::Title {
        let name = item.map(|i| i.name.clone()).unwrap_or_else(|| "Missing media".into());
        let label_bg = Rect::from_min_size(rect.min, egui::vec2(rect.width(), strip));
        if pictures { inner.rect_filled(label_bg, CornerRadius { nw: 4, ne: 4, sw: 0, se: 0 }, base); }
        // The name stays in sight when the clip starts left of the view.
        let mut x = rect.min.x.max(s.areas.lanes.min.x) + 6.0;
        if clip.link_id.is_some() {
            inner.text(egui::pos2(x, rect.min.y + strip / 2.0), Align2::LEFT_CENTER, icons::LINK, FontId::proportional(10.0), Color32::from_white_alpha(200));
            x += 14.0;
        }
        // A compound clip (a nested sequence, multicam too) and an adjustment layer say what they are.
        let mark = match kind { MediaKind::Sequence => Some(icons::LAYERS), MediaKind::Adjustment => Some(icons::SPARKLES), _ => None };
        if let Some(mark) = mark {
            inner.text(egui::pos2(x, rect.min.y + strip / 2.0), Align2::LEFT_CENTER, mark, FontId::proportional(10.5), Color32::from_white_alpha(220));
            x += 15.0;
        }
        let angle = project.nested_sequence(clip.media_id).and_then(|n| n.multicam.as_ref())
            .and_then(|m| m.angles.get(clip.multicam_angle.unwrap_or(0).max(0) as usize)).map(|a| a.name.clone());
        let name = match angle { Some(a) => format!("{name} · {a}"), None => name };
        let text = if (clip.speed - 1.0).abs() > 1e-6 { format!("{name}  {}×", trim_number(clip.speed)) } else { name };
        inner.text(egui::pos2(x, rect.min.y + strip / 2.0), Align2::LEFT_CENTER, text, FontId::proportional(11.5), Color32::WHITE);
    }

    // A compound clip looks like a stack: two thin edges along its bottom.
    if kind == MediaKind::Sequence && rect.height() > 14.0 {
        for (inset, alpha) in [(3.0, 90), (6.0, 55)] {
            let y = rect.max.y - inset;
            inner.line_segment([egui::pos2(rect.min.x + 2.0, y), egui::pos2(rect.max.x - 2.0, y)], Stroke::new(1.0_f32, Color32::from_white_alpha(alpha)));
        }
    }

    let outline = match pick {
        Pick::Selected => Stroke::new(2.0_f32, theme::AMBER),
        Pick::Linked => Stroke::new(1.5_f32, theme::ACCENT),
        Pick::None => Stroke::new(1.0_f32, Color32::from_black_alpha(140)),
    };
    p.rect_stroke(rect, radius, outline, StrokeKind::Inside);
    if track.locked {
        inner.text(rect.right_top() + egui::vec2(-8.0, 9.0), Align2::RIGHT_CENTER, icons::LOCK, FontId::proportional(10.0), Color32::from_white_alpha(170));
    }
}

/// A sound clip's waveform, read from its file in the background (`media::Waveforms`). Each column is the file's
/// sound under that stretch of the clip, so trimming, speed and reversing line it up with what is heard. Until the
/// waveform is ready (or when the file has no sound) a flat line is drawn.
fn waveform(p: &Painter, s: &Scene, clip: &Clip, item: Option<&MediaItem>, rect: Rect, audio: usize, dim: bool) {
    let visible = rect.intersect(p.clip_rect());
    if visible.width() < 2.0 { return; }
    let area = Rect::from_min_max(egui::pos2(rect.min.x, rect.min.y + 14.0), rect.max);
    let colour = wave_colour(audio).gamma_multiply(if dim { 0.35 } else { 0.75 });
    let mid = area.center().y;
    let half = area.height() / 2.0 - 2.0;
    let wave = item
        .filter(|item| item.has_audio || item.kind == MediaKind::Audio)
        .and_then(|item| s.waveforms.waveform(&s.editor.media_path(item)));
    let Some(wave) = wave else {
        p.line_segment([egui::pos2(visible.min.x, mid), egui::pos2(visible.max.x, mid)], Stroke::new(1.0_f32, colour.gamma_multiply(0.6)));
        return;
    };
    let step_px = 2.0;
    let count = (visible.width() / step_px).ceil() as usize;
    let x0 = visible.min.x;
    // The file's time at each column edge; a frozen moment shows no sound.
    let at = |x: f32| clip.source_time(s.view.time(x).clamp(clip.start, clip.end()));
    let (low, high) = if clip.freeze {
        (vec![0.0; count], vec![0.0; count])
    } else if clip.is_remapped() {
        // A ramp or a reversed clip doesn't map columns to the file evenly: each column on its own.
        (0..count).map(|i| {
            let (a, b) = (at(x0 + i as f32 * step_px), at(x0 + (i + 1) as f32 * step_px));
            let (l, h) = wave.peaks(TimeRange::new(a.min(b), Time((b - a).0.abs())), 1);
            (l[0], h[0])
        }).unzip()
    } else {
        let (a, b) = (at(x0), at(x0 + count as f32 * step_px));
        wave.peaks(TimeRange::new(a, b - a), count)
    };
    let gain = clip.volume.min(1.5) as f32;
    // One mesh of thin bars for the whole clip: far fewer shapes for egui to turn into triangles than a line each.
    let mut mesh = egui::Mesh::default();
    mesh.reserve_triangles(count * 2);
    mesh.reserve_vertices(count * 4);
    for (i, (l, h)) in low.into_iter().zip(high).enumerate() {
        let x = x0 + (i as f32 + 0.5) * step_px;
        let (top, bottom) = (mid - (h * gain * half).max(0.25), mid - (l * gain * half).min(-0.25));
        mesh.add_colored_rect(Rect::from_min_max(egui::pos2(x - 0.7, top), egui::pos2(x + 0.7, bottom)), colour);
    }
    p.add(egui::Shape::mesh(mesh));
}

/// A transition: an amber box across the cut, as long as the transition, with a round ⇄ badge on top.
fn transition_mark(p: &Painter, s: &Scene, rect: Rect, duration: Time) {
    let w = s.view.pixels(duration).max(12.0);
    let mark = Rect::from_center_size(egui::pos2(rect.min.x, rect.center().y), egui::vec2(w, rect.height()));
    p.rect_filled(mark, 3, Color32::from_rgba_unmultiplied(245, 181, 68, 40));
    p.rect_stroke(mark, 3, Stroke::new(1.5_f32, theme::AMBER), StrokeKind::Inside);
    // The badge sits low, clear of the fade handles along the top.
    let c = egui::pos2(rect.min.x, (rect.max.y - 10.0).max(rect.center().y));
    p.circle_filled(c, 8.5, theme::AMBER);
    p.text(c, Align2::CENTER_CENTER, icons::SWAP, FontId::proportional(10.0), theme::BG);
}

/// Where the selected clip's fade handles are: at the top, where each fade ends (just inside the clip when there
/// is no fade). Used for drawing them and for grabbing them.
pub fn fade_handle_centres(view: &View, clip: &Clip, rect: Rect) -> (Pos2, Pos2) {
    let inset = 9.0;
    let y = rect.min.y + 9.0;
    let a = (rect.min.x + view.pixels(clip.fade_in)).clamp(rect.min.x + inset, rect.max.x - inset);
    let b = (rect.max.x - view.pixels(clip.fade_out)).clamp(rect.min.x + inset, rect.max.x - inset);
    (egui::pos2(a, y), egui::pos2(b, y))
}

fn fade_handles(p: &Painter, s: &Scene, clip: &Clip, rect: Rect) {
    if rect.width() < 40.0 { return; }
    let (a, b) = fade_handle_centres(&s.view, clip, rect);
    for (c, fade, icon) in [(a, clip.fade_in, icons::ARROW_UP), (b, clip.fade_out, icons::ARROW_DOWN)] {
        p.circle(c, 8.0, theme::AMBER, Stroke::new(1.0_f32, Color32::from_black_alpha(160)));
        let mark = if fade > Time::ZERO { icon } else { icons::PLUS };
        p.text(c, Align2::CENTER_CENTER, mark, FontId::proportional(10.0), theme::BG);
    }
}

/// The selected clip's keyframes (of its settings, effects and masks) along its bottom edge, each drawn by its
/// easing (a diamond, a held or eased shape, or a circle for a custom curve).
fn keyframe_marks(p: &Painter, s: &Scene, clip: &Clip, rect: Rect) {
    let y = rect.max.y - 7.0;
    for (t, shape) in crate::ui::keyframes::timeline_marks(clip) {
        let x = s.view.x(t).clamp(rect.min.x + 4.0, rect.max.x - 4.0);
        if x < p.clip_rect().min.x - 6.0 || x > p.clip_rect().max.x + 6.0 { continue; }
        crate::ui::keyframes::paint_key(p, egui::pos2(x, y), 4.5, shape, theme::ACCENT, Stroke::new(1.0_f32, Color32::from_black_alpha(190)));
    }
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
    let (step, ticks) = geometry::ruler_step(s.view.zoom, rate, 80.0);
    let first = (s.view.start().0 / step.0).max(0);
    let mut i = first;
    let label_y = r.min.y + 11.0;
    loop {
        let t = Time(i * step.0);
        if t > s.view.end() { break; }
        let x = s.view.x(t);
        p.line_segment([egui::pos2(x, r.min.y + 2.0), egui::pos2(x, r.min.y + 20.0)], Stroke::new(1.0_f32, theme::LINE));
        p.text(egui::pos2(x + 4.0, label_y), Align2::LEFT_CENTER, geometry::ruler_label(t, step, rate), FontId::monospace(11.0), theme::TEXT_DIM);
        for k in 1..ticks {
            let xt = s.view.x(Time(t.0 + step.0 * k as i64 / ticks as i64));
            p.line_segment([egui::pos2(xt, r.min.y + 16.0), egui::pos2(xt, r.min.y + 20.0)], Stroke::new(1.0_f32, theme::LINE));
        }
        i += 1;
    }
    // The end of the project.
    let end = s.view.x(project.duration());
    p.line_segment([egui::pos2(end, r.min.y + 4.0), egui::pos2(end, r.max.y)], Stroke::new(1.0_f32, Color32::from_white_alpha(50)));
    // Markers: a pin under the labels in its colour, its name beside it, and a faint line down through the tracks.
    let lanes = painter.with_clip_rect(s.areas.lanes);
    for m in project.markers.iter().filter(|m| m.time >= s.view.start() && m.time <= s.view.end()) {
        let (colour, _) = marker_colour(m.color);
        let x = s.view.x(m.time);
        let top = r.max.y - 16.0;
        let pin = vec![egui::pos2(x - 5.5, top), egui::pos2(x + 5.5, top), egui::pos2(x + 5.5, top + 8.0),
            egui::pos2(x, top + 13.0), egui::pos2(x - 5.5, top + 8.0)];
        p.add(egui::Shape::convex_polygon(pin, colour, Stroke::NONE));
        if !m.name.is_empty() {
            p.text(egui::pos2(x + 9.0, top + 6.0), Align2::LEFT_CENTER, &m.name, FontId::proportional(10.5), colour);
        }
        lanes.line_segment([egui::pos2(x, s.areas.lanes.min.y), egui::pos2(x, s.areas.lanes.max.y)], Stroke::new(1.0_f32, colour.gamma_multiply(0.3)));
    }
}

/// The playhead: a blue line with a rounded handle at the top of the ruler.
fn playhead(painter: &Painter, s: &Scene) {
    let x = s.view.x(s.editor.playhead());
    if x < s.areas.lanes.min.x - 1.0 || x > s.areas.lanes.max.x + 1.0 { return; }
    let r = s.areas.ruler;
    let p = painter.with_clip_rect(s.areas.lanes.union(r).expand2(egui::vec2(8.0, 0.0)));
    p.line_segment([egui::pos2(x, r.min.y), egui::pos2(x, s.areas.whole.max.y)], Stroke::new(1.5_f32, theme::PLAYHEAD));
    let head = Rect::from_center_size(egui::pos2(x, r.min.y + 8.0), egui::vec2(14.0, 14.0));
    p.rect_filled(head, 4, theme::PLAYHEAD);
    p.add(egui::Shape::convex_polygon(vec![egui::pos2(x - 5.0, head.max.y - 1.0), egui::pos2(x + 5.0, head.max.y - 1.0), egui::pos2(x, head.max.y + 5.0)],
        theme::PLAYHEAD, Stroke::NONE));
}
