//! The picture at the playhead, in the project's shape, and the transport under it.

use super::{theme, widgets};
use crate::editor::Editor;
use crate::media::{Frame, FrameServer};
use editor_core::{Clip, FitMode, MediaKind, Project, Time, TrackKind};
use egui::{Align2, Color32, FontId, Rect, RichText, TextureHandle, TextureOptions};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

const TRANSPORT_HEIGHT: f32 = 56.0;
/// How long the preview keeps looking for a picture the media engine hasn't sent yet before it waits for the next
/// input instead (so a file that never decodes doesn't keep the computer busy).
const WAIT_LIMIT: Duration = Duration::from_secs(3);
// Only a fallback: the decoders wake the window themselves (set_waker).
const POLL: Duration = Duration::from_millis(250);

#[derive(Default)]
pub struct Preview {
    /// One texture, updated in place with each new picture.
    texture: Option<TextureHandle>,
    shown: Option<Arc<Frame>>,
    /// The picture asked for and since when, while it hasn't come.
    waiting: Option<(PathBuf, Time, Instant)>,
    files: widgets::FileCheck,
}

/// What the preview shows at a time: the topmost picture (video or still) and the titles above it, lowest first.
pub struct Layers<'a> {
    pub picture: Option<&'a Clip>,
    pub titles: Vec<&'a Clip>,
}

pub fn layers_at(project: &Project, t: Time) -> Layers<'_> {
    let mut titles = vec![];
    // Video tracks are listed lowest first, so the search goes from the top down.
    for track in project.tracks.iter().filter(|tr| tr.kind == TrackKind::Video && !tr.hidden).rev() {
        let Some(clip) = track.clip_at(t) else { continue };
        let kind = project.media_item(clip.media_id).map(|m| m.kind);
        if kind == Some(MediaKind::Title) {
            titles.push(clip);
            continue;
        }
        titles.reverse();
        return Layers { picture: Some(clip), titles };
    }
    titles.reverse();
    Layers { picture: None, titles }
}

/// How see-through a clip is at a time: its opacity, faded in at its start and out at its end.
pub fn clip_alpha(clip: &Clip, t: Time) -> f32 {
    let mut a = clip.opacity as f32;
    if clip.fade_in > Time::ZERO && t < clip.start + clip.fade_in {
        a *= ((t - clip.start).0 as f32 / clip.fade_in.0 as f32).clamp(0.0, 1.0);
    }
    if clip.fade_out > Time::ZERO && t > clip.end() - clip.fade_out {
        a *= ((clip.end() - t).0 as f32 / clip.fade_out.0 as f32).clamp(0.0, 1.0);
    }
    a
}

/// Where a picture of size `w`×`h` goes in the frame `area`, by the clip's fit and position.
pub fn place_picture(area: Rect, w: f32, h: f32, clip: &Clip) -> Rect {
    let (aw, ah) = (area.width(), area.height());
    let size = match clip.transform.fit {
        FitMode::Stretch => egui::vec2(aw, ah),
        FitMode::Fill => { let s = (aw / w).max(ah / h); egui::vec2(w * s, h * s) }
        FitMode::Fit | FitMode::Original => { let s = (aw / w).min(ah / h); egui::vec2(w * s, h * s) }
    } * clip.transform.scale as f32;
    let centre = area.center() + egui::vec2(clip.transform.x as f32 * aw, clip.transform.y as f32 * ah);
    Rect::from_center_size(centre, size)
}

impl Preview {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer) {
        let full = ui.available_rect_before_wrap();
        let screen = Rect::from_min_max(full.min, egui::pos2(full.max.x, full.max.y - TRANSPORT_HEIGHT));
        let settings = editor.project().settings;
        let aspect = settings.width.max(1) as f32 / settings.height.max(1) as f32;
        let mut size = egui::vec2(screen.width(), screen.width() / aspect);
        if size.y > screen.height() { size = egui::vec2(screen.height() * aspect, screen.height()); }
        let area = Rect::from_center_size(screen.center(), size);
        let painter = ui.painter_at(screen);
        painter.rect_filled(area, 0, Color32::BLACK);
        self.picture(ui, &painter, area, editor, frames);
        let transport = Rect::from_min_max(egui::pos2(full.min.x, screen.max.y), full.max);
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(transport).layout(egui::Layout::left_to_right(egui::Align::Center)));
        transport_ui(&mut child, editor);
        ui.advance_cursor_after_rect(full);
    }

    fn picture(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, editor: &Editor, frames: &FrameServer) {
        let project = editor.project();
        let t = editor.playhead();
        if project.is_empty() {
            painter.text(area.center(), Align2::CENTER_CENTER, "Import media to begin", FontId::proportional(16.0), theme::TEXT_DIM);
            return;
        }
        let layers = layers_at(project, t);
        if let Some(clip) = layers.picture {
            self.draw_clip(ui, painter, area, editor, frames, clip, t);
        } else {
            self.waiting = None;
        }
        for title in layers.titles { draw_title(painter, area, title, clip_alpha(title, t)); }
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_clip(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, editor: &Editor, frames: &FrameServer, clip: &Clip, t: Time) {
        let project = editor.project();
        let Some(item) = project.media_item(clip.media_id) else { return };
        let path = editor.media_path(item);
        if !self.files.exists(&path) {
            self.waiting = None;
            // Low in the frame, so a title over it stays readable.
            let at = egui::pos2(area.center().x, area.max.y - area.height() * 0.18);
            painter.text(at - egui::vec2(0.0, 11.0), Align2::CENTER_CENTER, "Media missing", FontId::proportional(18.0), theme::TEXT);
            painter.text(at + egui::vec2(0.0, 12.0), Align2::CENTER_CENTER, &item.file_name, FontId::proportional(13.0), theme::TEXT_DIM);
            return;
        }
        let source = clip.source_time(t);
        let width = (area.width() * ui.ctx().pixels_per_point()).clamp(64.0, 3840.0) as u32;
        let frame = frames.frame(&path, source, editor.is_playing(), width);
        let still = item.kind == MediaKind::Image;
        let good_enough = |f: &Frame| still || (f.time - source).0.abs() <= project.frame().0;
        match &frame {
            Some(f) if good_enough(f) => self.waiting = None,
            _ => {
                let key = (path.clone(), source);
                let since = match &self.waiting {
                    Some((p, s, at)) if (p, *s) == (&key.0, key.1) => *at,
                    _ => Instant::now(),
                };
                self.waiting = Some((key.0, key.1, since));
                if since.elapsed() < WAIT_LIMIT { ui.ctx().request_repaint_after(POLL); }
            }
        }
        let Some(frame) = frame else { return };
        if !self.shown.as_ref().is_some_and(|s| Arc::ptr_eq(s, &frame)) {
            let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
            match &mut self.texture {
                Some(tex) => tex.set(image, TextureOptions::LINEAR),
                None => self.texture = Some(ui.ctx().load_texture("preview", image, TextureOptions::LINEAR)),
            }
            self.shown = Some(frame.clone());
        }
        let Some(tex) = &self.texture else { return };
        let rect = place_picture(area, frame.width as f32, frame.height as f32, clip);
        let alpha = clip_alpha(clip, t);
        let uv = Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0));
        painter.with_clip_rect(area).image(tex.id(), rect, uv, Color32::WHITE.gamma_multiply(alpha));
    }
}

fn draw_title(painter: &egui::Painter, area: Rect, clip: &Clip, alpha: f32) {
    let Some(text) = clip.title_text() else { return };
    let look = clip.title.as_ref();
    let get = |key: &str| look.and_then(|l| l.get(key));
    let size = get("size").and_then(|v| v.as_f64()).unwrap_or(0.08).clamp(0.01, 1.0) as f32 * area.height();
    let colour = |v: Option<&serde_json::Value>, default: Color32| -> Color32 {
        let Some(v) = v else { return default };
        let c = |k: &str| (v.get(k).and_then(|x| x.as_f64()).unwrap_or(1.0).clamp(0.0, 1.0) * 255.0) as u8;
        Color32::from_rgba_unmultiplied(c("red"), c("green"), c("blue"), c("alpha"))
    };
    let fg = colour(get("color"), Color32::WHITE).gamma_multiply(alpha);
    let bg = colour(get("background"), Color32::TRANSPARENT).gamma_multiply(alpha);
    let (align, x) = match get("alignment").and_then(|v| v.as_str()) {
        Some("leading") | Some("left") => (egui::Align::LEFT, area.left() + area.width() * 0.06),
        Some("trailing") | Some("right") => (egui::Align::RIGHT, area.right() - area.width() * 0.06),
        _ => (egui::Align::Center, area.center().x),
    };
    let pos = egui::pos2(x + clip.transform.x as f32 * area.width(), area.center().y + clip.transform.y as f32 * area.height());
    let mut job = egui::text::LayoutJob::simple(text.to_string(), FontId::proportional(size), fg, area.width() * 0.9);
    job.halign = align;
    let galley = painter.layout_job(job);
    // Aligned text is laid out around x = 0 (left of it, centred on it or right of it), so the galley goes at the
    // anchor's x either way; only the height is centred here.
    let origin = egui::pos2(pos.x, pos.y - galley.size().y / 2.0);
    if bg.a() > 0 { painter.rect_filled(galley.rect.translate(origin.to_vec2()).expand(size * 0.25), size * 0.15, bg); }
    painter.with_clip_rect(area).galley(origin, galley, fg);
}

fn transport_ui(ui: &mut egui::Ui, editor: &mut Editor) {
    let rate = editor.project().settings.frame_rate;
    let end = editor.project().duration();
    ui.add_space(4.0);
    ui.label(RichText::new(rate.timecode(editor.playhead())).monospace().size(18.0).color(Color32::WHITE))
        .on_hover_text("Where the playhead is: hours, minutes, seconds and frames");
    ui.label(RichText::new(format!("/ {}", rate.timecode(end))).monospace().size(13.0).color(theme::TEXT_DIM));
    let buttons_width = 7.0 * (theme::TOUCH + 6.0);
    ui.add_space(((ui.available_width() - buttons_width) / 2.0 - 160.0).max(8.0));
    let has_markers = !editor.project().markers.is_empty();
    if widgets::icon_button(ui, "⏮", "Go to the start (Home)", true).clicked() { editor.seek(Time::ZERO); }
    if widgets::icon_button(ui, "⚑◀", "Previous marker", has_markers).clicked() { editor.go_to_marker(false); }
    if widgets::icon_button(ui, "⏴", "Previous frame (Left arrow)", true).clicked() { editor.step_frames(-1); }
    let (icon, label) = if editor.is_playing() { ("⏸", "Pause (Space)") } else { ("⏵", "Play (Space)") };
    let play = ui.add(egui::Button::new(RichText::new(icon).size(22.0).color(Color32::WHITE))
        .fill(theme::ACCENT_DIM).min_size(egui::vec2(theme::TOUCH * 1.3, theme::TOUCH)));
    play.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, label));
    if play.on_hover_text(label).clicked() { editor.toggle_play(); }
    if widgets::icon_button(ui, "⏵", "Next frame (Right arrow)", true).clicked() { editor.step_frames(1); }
    if widgets::icon_button(ui, "▶⚑", "Next marker", has_markers).clicked() { editor.go_to_marker(true); }
    if widgets::icon_button(ui, "⏭", "Go to the end (End)", true).clicked() { editor.pause(); editor.seek(end); }
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| level_meter(ui, editor.levels()));
}

/// Two thin bars, left and right, showing how loud the sound is while playing.
fn level_meter(ui: &mut egui::Ui, (l, r): (f32, f32)) {
    let (rect, response) = ui.allocate_exact_size(egui::vec2(14.0, 36.0), egui::Sense::hover());
    response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ProgressIndicator, true, "Sound level"));
    let painter = ui.painter_at(rect);
    for (i, level) in [l, r].into_iter().enumerate() {
        let bar = Rect::from_min_size(rect.min + egui::vec2(i as f32 * 8.0, 0.0), egui::vec2(6.0, rect.height()));
        painter.rect_filled(bar, 2, theme::RAISED);
        let h = bar.height() * level.clamp(0.0, 1.0);
        let fill = Rect::from_min_max(egui::pos2(bar.min.x, bar.max.y - h), bar.max);
        let colour = if level > 0.9 { theme::DANGER } else if level > 0.7 { Color32::from_rgb(240, 200, 60) } else { Color32::from_rgb(70, 200, 110) };
        painter.rect_filled(fill, 2, colour);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{FrameRate, Id, MediaItem, PlaceMode};

    fn item(kind: MediaKind) -> MediaItem {
        MediaItem { id: Id::new(), name: "x".into(), kind, file_name: "x".into(), duration: Time::seconds(10.0),
            width: 100, height: 100, frame_rate: Some(FrameRate::FPS30), has_audio: false, extra: Default::default() }
    }

    #[test]
    fn topmost_picture_with_titles_above() {
        let mut p = Project::new("t");
        let (video, title) = (item(MediaKind::Video), item(MediaKind::Title));
        p.media.extend([video.clone(), title.clone()]);
        let v1 = p.tracks[0].id;
        let v2 = p.add_track(TrackKind::Video);
        let v3 = p.add_track(TrackKind::Video);
        let pic = p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let words = p.insert(title.id, v3, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let l = layers_at(&p, Time::seconds(1.0));
        assert_eq!(l.picture.map(|c| c.id), Some(pic));
        assert_eq!(l.titles.iter().map(|c| c.id).collect::<Vec<_>>(), vec![words]);
        // A picture on a higher track covers the one below, and a hidden track shows nothing.
        let top = p.insert(video.id, v2, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        assert_eq!(layers_at(&p, Time::seconds(1.0)).picture.map(|c| c.id), Some(top));
        p.tracks.iter_mut().filter(|t| t.id == v2).for_each(|t| t.hidden = true);
        assert_eq!(layers_at(&p, Time::seconds(1.0)).picture.map(|c| c.id), Some(pic));
        assert!(layers_at(&p, Time::seconds(20.0)).picture.is_none());
    }

    #[test]
    fn fades_and_opacity() {
        let mut c = Clip::new(Id::new(), Time::seconds(10.0), Time::seconds(4.0));
        c.fade_in = Time::seconds(1.0);
        c.fade_out = Time::seconds(2.0);
        c.opacity = 0.5;
        assert_eq!(clip_alpha(&c, Time::seconds(10.0)), 0.0);
        assert!((clip_alpha(&c, Time::seconds(10.5)) - 0.25).abs() < 1e-4);
        assert!((clip_alpha(&c, Time::seconds(11.5)) - 0.5).abs() < 1e-4);
        assert!((clip_alpha(&c, Time::seconds(13.0)) - 0.25).abs() < 1e-4);
    }

    #[test]
    fn fit_and_fill() {
        let area = Rect::from_min_size(egui::pos2(0.0, 0.0), egui::vec2(160.0, 90.0));
        let mut c = Clip::new(Id::new(), Time::ZERO, Time::seconds(1.0));
        let r = place_picture(area, 100.0, 100.0, &c);
        assert_eq!(r.size(), egui::vec2(90.0, 90.0));
        assert_eq!(r.center(), area.center());
        c.transform.fit = FitMode::Fill;
        assert_eq!(place_picture(area, 100.0, 100.0, &c).size(), egui::vec2(160.0, 160.0));
        c.transform.fit = FitMode::Stretch;
        assert_eq!(place_picture(area, 100.0, 100.0, &c), area);
    }
}
