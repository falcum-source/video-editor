//! Painting the timeline: lanes, clips (with thumbnails, fades, transitions and links), the ruler with its markers,
//! and the playhead. Only what is on screen is drawn.

use super::geometry::{self, Row, View};
use super::look::WaveStyle;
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
    pub track_keys: Option<editor_core::mix::MixAutomation>,
    pub cut_preview: &'a [editor_core::TimeRange],
    pub look: super::look::TimelineLook,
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

/// A clip's fill, one hue for each kind, all at the same depth so they sit together: blue for video, indigo for
/// pictures, violet for titles, ochre for adjustment layers, cyan for compound clips, teal or green for sound
/// (audio tracks take turns, so neighbouring tracks are told apart).
pub fn clip_colour(kind: MediaKind, audio_index: usize) -> Color32 {
    match kind {
        MediaKind::Video => Color32::from_rgb(36, 92, 152),
        MediaKind::Image => Color32::from_rgb(72, 70, 152),
        MediaKind::Title => Color32::from_rgb(116, 66, 164),
        MediaKind::Adjustment => Color32::from_rgb(140, 104, 44),
        MediaKind::Sequence => Color32::from_rgb(28, 114, 134),
        MediaKind::Audio => if audio_index.is_multiple_of(2) { Color32::from_rgb(26, 108, 94) } else { Color32::from_rgb(42, 110, 62) },
    }
}

/// Whether a clip carries anything beyond its media: effects, a colour grade, masks or sound effects (the "fx" badge).
pub fn has_effects(clip: &Clip) -> bool {
    static IDENTITY: std::sync::OnceLock<serde_json::Value> = std::sync::OnceLock::new();
    if !clip.effects.is_empty() || !clip.masks.is_empty() || !clip.audio_effects.is_empty() { return true; }
    // Comparing with the untouched grade's value first spares reading the grade for nearly every clip.
    clip.color != *IDENTITY.get_or_init(|| editor_core::ColorAdjustment::default().to_value())
        && !editor_core::ColorAdjustment::read(&clip.color).is_identity()
}

/// The lighter colour a sound clip's waveform is drawn in.
fn wave_colour(audio_index: usize) -> Color32 {
    if audio_index.is_multiple_of(2) { Color32::from_rgb(110, 230, 196) } else { Color32::from_rgb(140, 232, 150) }
}

/// The small label at the start of a track's header (and the stripe down its left edge): blue for video tracks,
/// teal or green for sound tracks, matching their clips.
pub fn badge_colour(kind: TrackKind, audio_index: usize) -> Color32 {
    match kind {
        TrackKind::Video => Color32::from_rgb(44, 108, 176),
        TrackKind::Audio => if audio_index.is_multiple_of(2) { Color32::from_rgb(30, 128, 110) } else { Color32::from_rgb(48, 128, 72) },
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
    painter.rect_filled(a.headers, 0, theme::PANEL);

    let selected = s.editor.selection;
    let picked = s.editor.selected_ids();
    let linked: Vec<editor_core::Id> = selected.map(|id| project.linked_clips(id).iter().map(|c| c.id).collect()).unwrap_or_default();
    // Each clip's media item, looked up once per frame instead of searching the list for every clip.
    let items: std::collections::HashMap<editor_core::Id, &MediaItem> = project.media.iter().map(|m| (m.id, m)).collect();
    // Each media item's label colour (Project panel), looked up once per frame.
    let labels: std::collections::HashMap<editor_core::Id, editor_core::bins::MediaLabel> = project.panel_store.as_ref()
        .map(|panel| panel.entries.iter().filter_map(|e| Some((e.id, e.label?))).collect()).unwrap_or_default();
    let lanes = painter.with_clip_rect(a.lanes);
    let headers = painter.with_clip_rect(a.headers);
    for row in s.rows {
        let top = a.tracks.min.y + row.top - s.scroll_y;
        let lane = Rect::from_min_max(egui::pos2(a.lanes.min.x, top), egui::pos2(a.lanes.max.x, top + row.height));
        if !lane.intersects(a.tracks) { continue; }
        // Rows older than the project (a track just deleted) are skipped, never indexed.
        let Some(track) = project.tracks.get(row.track) else { continue };
        let audio = audio_index(project, row.track);
        // Lanes: sound tracks a shade apart from picture tracks, a hairline between tracks.
        if track.kind == TrackKind::Audio { lanes.rect_filled(lane, 0, LANE_AUDIO); }
        lanes.hline(lane.x_range(), lane.max.y - 0.5, Stroke::new(1.0_f32, LANE_LINE));
        // The header: a flat row, as wide as the column, a hairline under it like the lane's, and a thin stripe
        // of the track's colour down its left edge.
        let head = Rect::from_min_max(egui::pos2(a.headers.min.x, top), egui::pos2(a.headers.max.x, top + row.height));
        headers.rect_filled(head, 0, theme::SURFACE);
        headers.hline(head.x_range(), head.max.y - 0.5, Stroke::new(1.0_f32, LANE_LINE));
        let stripe = Rect::from_min_max(head.min + egui::vec2(0.0, 1.0), egui::pos2(head.min.x + 2.0, head.max.y - 1.0));
        let silent = track.hidden || track.muted || (track.kind == TrackKind::Audio && !project.is_audible(track));
        headers.rect_filled(stripe, 1, super::super::track_headers::track_colour(track, badge_colour(track.kind, audio)).gamma_multiply(if silent { 0.4 } else { 1.0 }));

        let range = geometry::visible_clips(&track.clips, s.view.start(), s.view.end());
        // Clips too narrow to show anything but their colour, all in one mesh for the track (see `COMPACT`).
        let mut blocks = egui::Mesh::default();
        for clip in &track.clips[range.clone()] {
            let x0 = s.view.x(clip.start);
            let x1 = s.view.x(clip.end()).max(x0 + 2.0);
            // A hairline of lane between clips that touch, so each reads as its own block.
            let rect = Rect::from_min_max(egui::pos2(x0 + 0.5, top + 3.0), egui::pos2((x1 - 0.5).max(x0 + 1.5), top + row.height - 3.0));
            let state = if selected == Some(clip.id) || picked.contains(&clip.id) { Pick::Selected } else if linked.contains(&clip.id) { Pick::Linked } else { Pick::None };
            let item = items.get(&clip.media_id).copied();
            draw_clip(&lanes, ctx, s, project, track, audio, clip, item, labels.get(&clip.media_id).copied(), rect, state, thumbs, files, &mut blocks);
        }
        if !blocks.is_empty() { lanes.add(egui::Shape::mesh(blocks)); }
        // Markers on the clips (pins), over the clips whether drawn whole or as blocks.
        for clip in &track.clips[range] {
            let Some(item) = items.get(&clip.media_id).copied() else { continue };
            let x1 = s.view.x(clip.end()).max(s.view.x(clip.start) + 2.0);
            let rect = Rect::from_min_max(egui::pos2(s.view.x(clip.start) + 0.5, top + 3.0), egui::pos2((x1 - 0.5).max(s.view.x(clip.start) + 1.5), top + row.height - 3.0));
            clip_markers(&lanes, s, item, clip, rect);
        }
        // Transitions and the selected clip's fade handles go over the clips beside them.
        for clip in &track.clips[geometry::visible_clips(&track.clips, s.view.start(), s.view.end())] {
            let rect = Rect::from_min_max(egui::pos2(s.view.x(clip.start), top + 3.0), egui::pos2(s.view.x(clip.end()), top + row.height - 3.0));
            if let Some(t) = clip.transition_in { transition_mark(&lanes, s, rect, t.duration); }
            if selected == Some(clip.id) && !track.locked { fade_handles(&lanes, s, clip, rect); }
            if selected == Some(clip.id) { keyframe_marks(&lanes, s, clip, rect); }
            if let Some(chosen) = s.key_lines { super::key_lines::paint(&lanes, &s.view, clip, track.kind, chosen, rect, track.locked); }
        }
        if let (Some(param), TrackKind::Audio) = (s.track_keys, track.kind) {
            super::track_keys::paint(&lanes, &s.view, project, track.id, param, lane, track.locked);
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
    painter.rect_filled(corner, 0, theme::SURFACE);
    painter.hline(corner.x_range(), corner.max.y - 0.5, Stroke::new(1.0_f32, theme::LINE));
    painter.vline(corner.max.x - 0.5, corner.y_range(), Stroke::new(1.0_f32, theme::LINE));
    // The playhead's time, large, in the corner above the track headers.
    painter.text(egui::pos2(corner.min.x + 10.0, corner.center().y), Align2::LEFT_CENTER,
        crate::ui::widgets::time_text(project.settings.frame_rate, s.editor.playhead()), theme::timecode(12.5), theme::ACCENT);

    if let Some(t) = s.snap_line {
        // Where a drag snapped: an amber line with a soft glow, and a small arrow on the ruler pointing at it.
        let x = s.view.x(t);
        painter.with_clip_rect(a.lanes).line_segment([egui::pos2(x, a.ruler.max.y), egui::pos2(x, a.whole.max.y)], Stroke::new(5.0_f32, theme::AMBER.gamma_multiply(0.18)));
        painter.with_clip_rect(a.lanes.union(a.ruler)).line_segment([egui::pos2(x, a.ruler.min.y), egui::pos2(x, a.whole.max.y)],
            Stroke::new(1.5_f32, theme::AMBER));
        // Two small triangles on the ruler mark the snap, as in Premiere.
        let y = a.ruler.max.y;
        painter.with_clip_rect(a.ruler).add(egui::Shape::convex_polygon(
            vec![egui::pos2(x - 5.0, y - 7.0), egui::pos2(x + 5.0, y - 7.0), egui::pos2(x, y)], theme::AMBER, Stroke::NONE));
        painter.with_clip_rect(a.ruler).add(egui::Shape::convex_polygon(
            vec![egui::pos2(x - 5.0, a.ruler.min.y), egui::pos2(x + 5.0, a.ruler.min.y), egui::pos2(x, a.ruler.min.y + 7.0)], theme::AMBER, Stroke::NONE));
    }
    playhead(painter, s);
}

/// Clips narrower than this (in points) are drawn as plain blocks: no pictures, waveform, name or fades fit anyway.
pub const COMPACT: f32 = 16.0;

/// The lanes clips sit in: darker than the panel, sound tracks a shade apart.
const LANE: theme::Swatch = theme::SUNKEN;
const LANE_AUDIO: theme::Swatch = theme::LANE_AUDIO;
const LANE_LINE: theme::Swatch = theme::LANE_LINE;

/// The render cache's bar along the top of the ruler: red where heavy and not rendered (the preview may stutter),
/// amber while rendering, green where a rendered file plays.
pub fn render_bar(painter: &Painter, view: &View, ruler: Rect, bar: &[crate::render_cache::BarSegment]) {
    use crate::render_cache::RenderStatus;
    let p = painter.with_clip_rect(ruler);
    for seg in bar {
        let colour = match seg.status {
            RenderStatus::None => continue,
            RenderStatus::Light => Color32::from_rgb(226, 196, 60),
            RenderStatus::Unrendered => Color32::from_rgb(214, 64, 64),
            RenderStatus::Rendering => theme::ACCENT,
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
    item: Option<&MediaItem>, label: Option<editor_core::bins::MediaLabel>, rect: Rect, pick: Pick, thumbs: &mut Thumbs, files: &mut widgets::FileCheck,
    blocks: &mut egui::Mesh) {
    let kind = item.map(|i| i.kind).unwrap_or(MediaKind::Video);
    let shown_kind = if track.kind == TrackKind::Audio { MediaKind::Audio } else { kind };
    let mut base = clip_colour(shown_kind, audio);
    // Its media's label colour (Project panel), taken down to the depth of the kinds' colours so text stays readable.
    if let Some(label) = label.filter(|_| s.look.label_colours) {
        let [r, g, b] = label.rgb();
        base = Color32::from_rgb(r, g, b).lerp_to_gamma(Color32::BLACK, 0.42);
    }
    // Hidden, muted, or not heard because another track is soloed.
    let dim = (track.hidden && track.kind == TrackKind::Video) || track.muted || (track.kind == TrackKind::Audio && !project.is_audible(track))
        || (clip.muted && track.kind == TrackKind::Audio);
    if dim { base = base.gamma_multiply(0.45); }
    // Switched off (Shift+E): kept in place, shown faded.
    if !clip.enabled { base = base.gamma_multiply(0.5); }
    // Lighter under the pointer.
    let hovered = ctx.pointer_hover_pos().is_some_and(|q| rect.contains(q) && s.areas.lanes.contains(q));
    if hovered { base = base.lerp_to_gamma(Color32::WHITE, 0.08); }
    // Zoomed far out, a clip is a few pixels wide: a plain block, with a darker band where its name bar would be,
    // says all there is to see. They go in one mesh for the track: two rectangles each, no rounded corners to smooth,
    // which matters with thousands on screen (a rounded clip is some fifty triangles, a block four).
    if rect.width() < COMPACT {
        blocks.add_colored_rect(rect, base);
        if rect.height() > 12.0 {
            blocks.add_colored_rect(Rect::from_min_size(rect.min, egui::vec2(rect.width(), 4.0)), base.lerp_to_gamma(Color32::BLACK, 0.3));
        }
        match pick {
            Pick::Selected => { p.rect_stroke(rect, 0, Stroke::new(1.5_f32, theme::AMBER), StrokeKind::Outside); }
            Pick::Linked => { p.rect_stroke(rect, 0, Stroke::new(1.0_f32, theme::ACCENT), StrokeKind::Outside); }
            Pick::None => {}
        }
        return;
    }
    let r = 5.0;
    let radius = CornerRadius::same(crate::ui::theme::corner(5));
    // A soft gradient, lighter at the top, and a faint highlight along the top edge.
    // Narrow clips (a thousand fit on screen when zoomed out) skip the finishing touches that cost most to draw: the
    // gradient, the highlight and the name, which would be cut to a letter anyway.
    let narrow = rect.width() < 44.0;
    if narrow { p.rect_filled(rect, radius, base); }
    else { widgets::gradient_rect(p, rect, r, base.lerp_to_gamma(Color32::WHITE, 0.10), base.lerp_to_gamma(Color32::BLACK, 0.22)); }
    let inner = p.with_clip_rect(rect.intersect(p.clip_rect()));

    // Pictures: a film strip of thumbnails under a bar for the name.
    let strip = 17.0;
    let pictures = track.kind == TrackKind::Video && matches!(kind, MediaKind::Video | MediaKind::Image) && rect.height() > strip + 12.0
        && s.look.pictures != super::look::ClipPictures::None;
    if let (true, Some(item)) = (pictures, item) {
        let path = s.editor.media_path(item);
        let area = Rect::from_min_max(egui::pos2(rect.min.x + 1.0, rect.min.y + strip), rect.max - egui::vec2(1.0, 1.0));
        let aspect = if item.width > 0 && item.height > 0 { item.width as f32 / item.height as f32 } else { 16.0 / 9.0 };
        let w = (area.height() * aspect).max(12.0);
        // A picture is only worth asking for where at least half of one shows: narrower clips keep their colour, and
        // no frames are decoded for them.
        let readable = rect.width() >= w * 0.5;
        if readable && files.exists(&path) {
            let visible = area.intersect(p.clip_rect());
            let first = ((visible.min.x - area.min.x) / w).floor().max(0.0) as i64;
            let last = ((visible.max.x - area.min.x) / w).ceil() as i64;
            let q = geometry::thumbnail_step(project.frame(), s.view.span(w as f64));
            // "First frame" is the strip's first picture only.
            let last = if s.look.pictures == super::look::ClipPictures::First { last.min(1) } else { last };
            for i in first..last {
                let x = area.min.x + i as f32 * w;
                let slot = Rect::from_min_size(egui::pos2(x, area.min.y), egui::vec2(w, area.height()));
                let t = if s.look.pictures == super::look::ClipPictures::First { clip.source_time(clip.start) } else { clip.source_time(s.view.time(x).max(clip.start)) };
                let t = Time((t.0 / q.0) * q.0);
                if let Some(tex) = thumbs.get(ctx, s.frames, &path, t) {
                    let uv = Rect::from_min_max(Pos2::ZERO, egui::pos2(1.0, 1.0));
                    inner.image(tex, slot, uv, if dim { Color32::from_gray(110) } else { Color32::WHITE });
                }
            }
        } else if readable {
            // Missing media: faint diagonal lines where the pictures would be.
            let lines = inner.with_clip_rect(area.intersect(p.clip_rect()));
            let mut x = area.min.x - area.height();
            while x < area.max.x && !narrow {
                lines.line_segment([egui::pos2(x, area.max.y), egui::pos2(x + area.height(), area.min.y)], Stroke::new(1.0_f32, Color32::from_white_alpha(14)));
                x += 8.0;
            }
        }
    }
    if track.kind == TrackKind::Audio { waveform(&inner, s, clip, item, rect.shrink2(egui::vec2(0.0, 2.0)), audio, dim); }
    // The bar the name sits in: a darker band along the top, the clip's own colour under it.
    let bar = Rect::from_min_size(rect.min, egui::vec2(rect.width(), strip.min(rect.height())));
    if kind != MediaKind::Title || track.kind == TrackKind::Audio {
        inner.rect_filled(bar, CornerRadius { nw: 5, ne: 5, sw: 0, se: 0 }, Color32::from_black_alpha(if pictures { 110 } else { 60 }));
    }
    if !narrow { inner.hline(egui::Rangef::new(rect.min.x + r, rect.max.x - r), rect.min.y + 0.5, Stroke::new(1.0_f32, Color32::from_white_alpha(40))); }
    if kind == MediaKind::Title && track.kind == TrackKind::Video {
        // A title: its first line as it is written, across the middle.
        let text = clip.title_text().unwrap_or("").lines().next().unwrap_or("");
        let job = egui::text::LayoutJob::simple_singleline(text.to_string(), theme::bold(11.5), Color32::from_white_alpha(235));
        let galley = inner.layout_job(job);
        let x = rect.min.x.max(s.areas.lanes.min.x) + 8.0;
        // A "T" chip, then the words.
        let chip = Rect::from_min_size(egui::pos2(x, rect.center().y - 8.0), egui::vec2(16.0, 16.0));
        inner.rect_filled(chip, crate::ui::theme::corner(3), Color32::from_black_alpha(70));
        inner.text(chip.center(), Align2::CENTER_CENTER, icons::TYPE, FontId::proportional(10.5), Color32::from_white_alpha(220));
        let at = egui::pos2(chip.max.x + 8.0, rect.center().y - galley.size().y / 2.0);
        inner.galley(at, galley, Color32::WHITE);
    }

    // Fades: a darker slope over each end.
    let shade = Color32::from_black_alpha(120);
    let edge = Stroke::new(1.5_f32, Color32::from_white_alpha(190));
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
    let mut name_end = rect.max.x;
    if s.look.badges && !narrow && rect.width() > 70.0 && has_effects(clip) {
        // "fx": the clip has effects, a grade, masks or sound effects.
        // Clear of the fade handle in the top corner of the selected clip.
        let right = if pick == Pick::Selected { 22.0 } else { 0.0 };
        let chip = Rect::from_min_size(egui::pos2(rect.max.x - 24.0 - right, rect.min.y + 2.5), egui::vec2(19.0, strip - 5.0));
        inner.rect_filled(chip, crate::ui::theme::corner(3), Color32::from_rgb(150, 92, 210).gamma_multiply(if dim { 0.5 } else { 1.0 }));
        inner.text(chip.center(), Align2::CENTER_CENTER, "fx", theme::bold(9.5), Color32::WHITE);
        name_end = chip.min.x - 3.0;
    }
    if !narrow && kind != MediaKind::Title && s.look.names {
        let inner = inner.with_clip_rect(inner.clip_rect().intersect(Rect::from_x_y_ranges(rect.min.x..=name_end, rect.y_range())));
        let name = clip.name.clone().or_else(|| item.map(|i| i.name.clone())).unwrap_or_else(|| "Missing media".into());
        // The name stays in sight when the clip starts left of the view.
        let mut x = rect.min.x.max(s.areas.lanes.min.x) + 6.0;
        // Clear of the selected clip's fade-in handle in its top-left corner.
        if pick == Pick::Selected && rect.min.x >= s.areas.lanes.min.x { x += 14.0; }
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
        inner.text(egui::pos2(x, rect.min.y + strip / 2.0), Align2::LEFT_CENTER, text, theme::bold(11.0), Color32::from_white_alpha(if dim || !clip.enabled { 150 } else { 245 }));
    }
    // The label: a coloured bar along the clip's bottom edge.
    if let Some(colour) = clip.label.as_deref().and_then(label_colour) {
        inner.rect_filled(Rect::from_min_max(egui::pos2(rect.min.x, rect.max.y - 3.0), rect.max), CornerRadius { nw: 0, ne: 0, sw: 5, se: 5 }, colour);
    }

    // A compound clip looks like a stack: two thin edges along its bottom.
    if kind == MediaKind::Sequence && rect.height() > 14.0 {
        for (inset, alpha) in [(3.0, 90), (6.0, 55)] {
            let y = rect.max.y - inset;
            inner.line_segment([egui::pos2(rect.min.x + 2.0, y), egui::pos2(rect.max.x - 2.0, y)], Stroke::new(1.0_f32, Color32::from_white_alpha(alpha)));
        }
    }

    // Switched off: faint diagonal lines over the whole clip as well as its faded colour.
    if !clip.enabled && !narrow {
        let mut x = rect.min.x - rect.height();
        while x < rect.max.x {
            inner.line_segment([egui::pos2(x, rect.max.y), egui::pos2(x + rect.height(), rect.min.y)], Stroke::new(1.0_f32, Color32::from_black_alpha(70)));
            x += 6.0;
        }
    }
    // The pointer near an edge (where a drag trims): a bright bracket on that edge, with a grip.
    if let Some(q) = ctx.pointer_hover_pos().filter(|q| q.y >= rect.min.y && q.y <= rect.max.y && s.areas.lanes.contains(*q) && !track.locked) {
        let near = geometry::EDGE_PIXELS + 2.0;
        let side = if (q.x - rect.min.x).abs() <= near && rect.width() > 2.0 * near { Some(true) }
            else if (q.x - rect.max.x).abs() <= near && rect.width() > 2.0 * near { Some(false) } else { None };
        if let Some(left) = side {
            let x = if left { rect.min.x } else { rect.max.x - 5.0 };
            let bar = Rect::from_min_size(egui::pos2(x, rect.min.y), egui::vec2(5.0, rect.height()));
            let corners = if left { CornerRadius { nw: 5, sw: 5, ne: 0, se: 0 } } else { CornerRadius { ne: 5, se: 5, nw: 0, sw: 0 } };
            p.rect_filled(bar, corners, theme::AMBER);
            for dy in [-3.0, 0.0, 3.0] {
                p.hline(egui::Rangef::new(bar.min.x + 1.5, bar.max.x - 1.5), bar.center().y + dy, Stroke::new(1.0_f32, Color32::from_black_alpha(140)));
            }
        }
    }
    let outline = match pick {
        Pick::Selected => Stroke::new(2.0_f32, theme::AMBER),
        Pick::Linked => Stroke::new(1.5_f32, theme::ACCENT),
        Pick::None if hovered => Stroke::new(1.0_f32, Color32::from_white_alpha(70)),
        Pick::None => Stroke::new(1.0_f32, Color32::from_black_alpha(150)),
    };
    // A chosen clip also gets a soft glow just outside it.
    if pick == Pick::Selected { p.rect_stroke(rect.expand(1.5), crate::ui::theme::corner(6), Stroke::new(2.0_f32, theme::AMBER.gamma_multiply(0.25)), StrokeKind::Outside); }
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
    let area = Rect::from_min_max(egui::pos2(rect.min.x, rect.min.y + 16.0), rect.max);
    // Bright on a darker band, so the sound's shape reads at a glance (as on the iPad).
    let colour = wave_colour(audio).gamma_multiply(if dim { 0.35 } else { 1.0 });
    p.rect_filled(area.intersect(p.clip_rect()), 0, Color32::from_black_alpha(55));
    let mid = area.center().y;
    let half = area.height() / 2.0 - 2.0;
    p.hline(visible.x_range(), mid, Stroke::new(1.0_f32, colour.gamma_multiply(0.25)));
    let wave = item
        .filter(|item| item.has_audio || item.kind == MediaKind::Audio)
        .and_then(|item| {
            // The sound track the clip plays (the first when it plays all of them mixed).
            let track = if clip.plays_all_audio_streams() { 0 } else { clip.audio_stream_index().max(0) as usize };
            s.waveforms.waveform(&crate::media::maths::stream_path(&s.editor.media_path(item), track))
        });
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
    let style = s.look.wave;
    // One mesh of thin bars for the whole clip: far fewer shapes for egui to turn into triangles than a line each.
    let mut mesh = egui::Mesh::default();
    mesh.reserve_triangles(count * 2);
    mesh.reserve_vertices(count * 4);
    let floor = mid + half;
    for (i, (l, h)) in low.into_iter().zip(high).enumerate() {
        let x = x0 + (i as f32 + 0.5) * step_px;
        let (top, bottom) = match style {
            // Only how loud: bars standing on the bottom edge, as tall as the larger side of the peak.
            WaveStyle::Rectified => ((floor - style.height(h.max(-l) * gain) * 2.0 * half).min(floor - 0.5), floor),
            _ => (mid - style.height(h * gain).mul_add(half, 0.0).max(0.25), mid + style.height(-l * gain).mul_add(half, 0.0).max(0.25)),
        };
        mesh.add_colored_rect(Rect::from_min_max(egui::pos2(x - 0.7, top), egui::pos2(x + 0.7, bottom)), colour);
    }
    p.add(egui::Shape::mesh(mesh));
}

/// A transition: an amber box across the cut, as long as the transition, with a round ⇄ badge on top.
fn transition_mark(p: &Painter, s: &Scene, rect: Rect, duration: Time) {
    // Zoomed far out the box is a sliver: one amber bar says it, without the diagonals and the badge.
    if s.view.pixels(duration) < 10.0 {
        let bar = Rect::from_center_size(egui::pos2(rect.min.x, rect.center().y), egui::vec2(3.0, rect.height()));
        p.rect_filled(bar, 0, Color32::from_rgba_unmultiplied(245, 181, 68, 150));
        return;
    }
    let w = s.view.pixels(duration).max(12.0);
    let mark = Rect::from_center_size(egui::pos2(rect.min.x, rect.center().y), egui::vec2(w, rect.height()));
    // Two diagonals across the box: the picture going out and the next coming in.
    widgets::gradient_rect(p, mark, 4.0, Color32::from_rgba_unmultiplied(245, 181, 68, 70), Color32::from_rgba_unmultiplied(245, 181, 68, 25));
    let diag = Stroke::new(1.0_f32, Color32::from_rgba_unmultiplied(245, 181, 68, 120));
    p.line_segment([mark.left_bottom(), mark.right_top()], diag);
    p.line_segment([mark.left_top(), mark.right_bottom()], diag);
    p.rect_stroke(mark, crate::ui::theme::corner(4), Stroke::new(1.5_f32, theme::AMBER), StrokeKind::Inside);
    // The badge sits low, clear of the fade handles along the top.
    let c = egui::pos2(rect.min.x, (rect.max.y - 10.0).max(rect.center().y));
    p.circle_filled(c, 9.5, Color32::from_black_alpha(140));
    p.circle_filled(c, 8.0, theme::AMBER);
    p.text(c, Align2::CENTER_CENTER, icons::SWAP, FontId::proportional(10.0), *theme::BG);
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
        p.circle_filled(c, 9.5, Color32::from_black_alpha(130));
        p.circle(c, 8.0, theme::AMBER, Stroke::new(1.0_f32, Color32::from_white_alpha(90)));
        let mark = if fade > Time::ZERO { icon } else { icons::PLUS };
        p.text(c, Align2::CENTER_CENTER, mark, FontId::proportional(10.0), *theme::BG);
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
    p.rect_filled(r, 0, theme::SURFACE);
    p.line_segment([r.left_bottom() - egui::vec2(0.0, 0.5), r.right_bottom() - egui::vec2(0.0, 0.5)], Stroke::new(1.0_f32, theme::LINE));
    let rate = project.settings.frame_rate;
    let (step, ticks) = geometry::ruler_step(s.view.zoom, rate, 80.0);
    let first = (s.view.start().0 / step.0).max(0);
    let mut i = first;
    let label_y = r.min.y + 11.0;
    loop {
        let t = Time(i * step.0);
        if t > s.view.end() { break; }
        let x = s.view.x(t);
        p.line_segment([egui::pos2(x, r.max.y - 12.0), egui::pos2(x, r.max.y - 1.0)], Stroke::new(1.0_f32, theme::LINE_STRONG));
        p.text(egui::pos2(x + 4.0, label_y), Align2::LEFT_CENTER, geometry::ruler_label(t, step, rate), theme::timecode(10.5), *theme::TEXT_DIM);
        for k in 1..ticks {
            let xt = s.view.x(Time(t.0 + step.0 * k as i64 / ticks as i64));
            let tall = ticks % 2 == 0 && k * 2 == ticks;
            p.line_segment([egui::pos2(xt, r.max.y - if tall { 7.0 } else { 4.0 }), egui::pos2(xt, r.max.y - 1.0)], Stroke::new(1.0_f32, theme::LINE_STRONG));
        }
        i += 1;
    }
    // The end of the project.
    let end = s.view.x(project.duration());
    p.line_segment([egui::pos2(end, r.min.y + 4.0), egui::pos2(end, r.max.y)], Stroke::new(1.0_f32, Color32::from_white_alpha(50)));
    // Markers: a pin under the labels in its colour, its name beside it, and a faint line down through the tracks.
    let lanes = painter.with_clip_rect(s.areas.lanes);
    for m in project.markers.iter().filter(|m| m.time + crate::ui::marker_extras::duration_of(m) >= s.view.start() && m.time <= s.view.end()) {
        let (colour, _) = marker_colour(m.color);
        let x = s.view.x(m.time);
        let top = r.max.y - 15.0;
        // A range marker: a band along the ruler to its end, and a faint wash over the tracks.
        let length = crate::ui::marker_extras::duration_of(m);
        if length > Time::ZERO {
            let end = s.view.x(m.time + length);
            p.rect_filled(Rect::from_min_max(egui::pos2(x, top + 2.0), egui::pos2(end, top + 8.0)), 2, colour.gamma_multiply(0.55));
            lanes.rect_filled(Rect::from_min_max(egui::pos2(x, s.areas.lanes.min.y), egui::pos2(end, s.areas.lanes.max.y)), 0, colour.gamma_multiply(0.06));
        }
        let pin = vec![egui::pos2(x - 5.0, top), egui::pos2(x + 5.0, top), egui::pos2(x + 5.0, top + 8.0),
            egui::pos2(x, top + 13.0), egui::pos2(x - 5.0, top + 8.0)];
        p.add(egui::Shape::convex_polygon(pin, colour, Stroke::new(1.0_f32, Color32::from_black_alpha(120))));
        if !m.name.is_empty() {
            // The name on a small dark tag, so it reads over the ruler's numbers.
            let g = p.layout_no_wrap(m.name.clone(), FontId::proportional(10.5), colour);
            let tag = Rect::from_min_size(egui::pos2(x + 8.0, top - 1.0), g.size() + egui::vec2(8.0, 2.0));
            p.rect_filled(tag, crate::ui::theme::corner(3), theme::SUNKEN);
            p.rect_stroke(tag, crate::ui::theme::corner(3), Stroke::new(1.0_f32, colour.gamma_multiply(0.45)), StrokeKind::Inside);
            p.galley(tag.min + egui::vec2(4.0, 1.0), g, colour);
        }
        lanes.line_segment([egui::pos2(x, s.areas.lanes.min.y), egui::pos2(x, s.areas.lanes.max.y)], Stroke::new(1.0_f32, colour.gamma_multiply(0.22)));
    }
}

/// A file's clip markers on one of its clips: a small pin at the top of the clip in the marker's colour.
fn clip_markers(p: &Painter, s: &Scene, item: &MediaItem, clip: &Clip, rect: Rect) {
    if rect.width() < 12.0 || !item.extra.contains_key("markers") { return; }
    for (t, m) in crate::ui::marker_extras::markers_in_clip(item, clip) {
        let x = s.view.x(t);
        let (colour, _) = marker_colour(m.color);
        let top = rect.min.y + 1.0;
        let pin = vec![egui::pos2(x - 4.0, top), egui::pos2(x + 4.0, top), egui::pos2(x + 4.0, top + 6.0), egui::pos2(x, top + 10.0), egui::pos2(x - 4.0, top + 6.0)];
        p.add(egui::Shape::convex_polygon(pin, colour, Stroke::new(1.0_f32, Color32::from_black_alpha(140))));
    }
}

/// The playhead: a blue line with a rounded handle at the top of the ruler.
fn playhead(painter: &Painter, s: &Scene) {
    let x = s.view.x(s.editor.playhead());
    if x < s.areas.lanes.min.x - 1.0 || x > s.areas.lanes.max.x + 1.0 { return; }
    let r = s.areas.ruler;
    let p = painter.with_clip_rect(s.areas.lanes.union(r).expand2(egui::vec2(8.0, 0.0)));
    // A faint glow either side of the line, then the line.
    p.line_segment([egui::pos2(x, r.max.y), egui::pos2(x, s.areas.whole.max.y)], Stroke::new(4.0_f32, theme::PLAYHEAD.gamma_multiply(0.15)));
    p.line_segment([egui::pos2(x, r.min.y + 4.0), egui::pos2(x, s.areas.whole.max.y)], Stroke::new(1.5_f32, theme::PLAYHEAD));
    // The handle: a rounded tab that comes to a point at the line.
    let (w, top, mid, tip) = (13.0, r.min.y + 3.0, r.min.y + 15.0, r.min.y + 21.0);
    let shape = vec![egui::pos2(x - w / 2.0, top + 3.0), egui::pos2(x - w / 2.0 + 3.0, top), egui::pos2(x + w / 2.0 - 3.0, top),
        egui::pos2(x + w / 2.0, top + 3.0), egui::pos2(x + w / 2.0, mid), egui::pos2(x, tip), egui::pos2(x - w / 2.0, mid)];
    p.add(egui::Shape::convex_polygon(shape, theme::PLAYHEAD, Stroke::new(1.0_f32, Color32::from_black_alpha(140))));
    p.hline(egui::Rangef::new(x - 3.0, x + 3.0), top + 6.0, Stroke::new(1.0_f32, Color32::from_white_alpha(120)));
}

/// A clip label's colour (`clip_appearance::CLIP_LABELS`).
pub fn label_colour(label: &str) -> Option<Color32> {
    Some(match label {
        "red" => Color32::from_rgb(229, 72, 77), "orange" => Color32::from_rgb(245, 140, 50), "yellow" => Color32::from_rgb(240, 200, 60),
        "green" => Color32::from_rgb(70, 190, 100), "teal" => Color32::from_rgb(50, 190, 190), "blue" => Color32::from_rgb(70, 130, 240),
        "purple" => Color32::from_rgb(150, 100, 230), "pink" => Color32::from_rgb(235, 110, 180),
        _ => return None,
    })
}
