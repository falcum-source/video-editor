//! The Templates panel's cards: each template drawn for real (its shapes, its words in Windows' text engine, its
//! moves) by the export's own drawing (`export::draw_frames`) over a test picture, on a thread of its own. A card shows
//! the template settled, and plays its whole movement while the pointer is over it.

use super::theme;
use crate::export::{self, Media, Picture, SoundSource, TitleLook, VideoSource};
use editor_core::templates::{GraphicTemplate, TemplateOptions};
use editor_core::{Id, MediaItem, MediaKind, Project, Time};
use egui::{Color32, Rect, Sense, TextureHandle, TextureOptions};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex};

/// A card's picture, and how much larger it is drawn before being shrunk (smooth edges).
pub const CARD_W: u32 = 192;
pub const CARD_H: u32 = 108;
const OVERSIZE: u32 = 2;
/// Frames of a card's loop.
pub const FRAMES: usize = 24;
/// The frame a card shows when not playing: the template settled.
pub const POSTER: usize = FRAMES * 11 / 20;

/// The times a card samples: the whole template when short; else its coming in and its going out.
pub fn card_times(length: Time) -> Vec<Time> {
    let secs = length.as_seconds().max(0.1);
    let sample = |i: usize| -> f64 {
        let f = (i as f64 + 0.5) / FRAMES as f64;
        if secs <= 6.0 { f * secs } else if f < 0.75 { f / 0.75 * 3.5 } else { secs - 1.5 + (f - 0.75) / 0.25 * 1.5 }
    };
    (0..FRAMES).map(|i| Time::seconds(sample(i))).collect()
}

/// The pictures a card is drawn with: the test picture behind, the words by Windows' text engine when there is one.
struct CardMedia { system: Option<Box<dyn Media>> }

impl Media for CardMedia {
    fn video(&mut self, _: &Path, _: Time) -> Result<Box<dyn VideoSource>, String> { Err("no video".into()) }
    fn still(&mut self, _: &Path, _: u32) -> Result<Picture, String> {
        Ok(super::effect_previews::test_picture(CARD_W * OVERSIZE, CARD_H * OVERSIZE, false))
    }
    fn title(&mut self, look: &TitleLook, w: u32, h: u32) -> Result<Picture, String> {
        match &mut self.system { Some(s) => s.title(look, w, h), None => Ok(Picture::new(w, h)) }
    }
    fn sound(&mut self, _: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> { Err("no sound".into()) }
}

/// A template's card frames (sRGB RGBA, `CARD_W` × `CARD_H`), drawn as the export draws it.
pub fn card_frames(template: GraphicTemplate, options: &TemplateOptions) -> Vec<Vec<u8>> {
    let (bw, bh) = (CARD_W * OVERSIZE, CARD_H * OVERSIZE);
    let mut p = Project::new("Card");
    p.settings.width = bw as i64;
    p.settings.height = bh as i64;
    let length = template.reference_duration();
    let backdrop = MediaItem { id: Id::new(), name: "backdrop".into(), kind: MediaKind::Image, file_name: "backdrop.png".into(),
        duration: Time::ZERO, width: bw as i64, height: bh as i64, frame_rate: None, has_audio: false, extra: Default::default() };
    p.media.push(backdrop.clone());
    let v1 = p.tracks.iter().find(|t| t.kind == editor_core::TrackKind::Video).map(|t| t.id);
    if let Some(v1) = v1 {
        if let Ok(c) = p.insert(backdrop.id, v1, Time::ZERO, editor_core::PlaceMode::NearestFree, false) { let _ = p.trim_end(c.id, length, false); }
    }
    if p.add_template(template, Some(options), Time::ZERO, Some(length), false).is_err() { return vec![]; }
    let mut media = CardMedia { system: export::system_media().ok() };
    let mut out = vec![];
    let times = card_times(length);
    let _ = export::draw_frames(&p, Path::new(""), bw, bh, p.settings.frame_rate.frame(), &times, &mut media, &mut |_, img| {
        let mut big = vec![0; (bw * bh * 4) as usize];
        img.write_rgba(&mut big);
        out.push(shrink(&big, bw as usize, OVERSIZE as usize));
        Ok(true)
    });
    out
}

/// Each `k` × `k` block of an RGBA picture `w` wide averaged into one pixel.
fn shrink(big: &[u8], w: usize, k: usize) -> Vec<u8> {
    let (sw, sh) = (w / k, big.len() / 4 / w / k);
    let mut out = Vec::with_capacity(sw * sh * 4);
    for y in 0..sh {
        for x in 0..sw {
            let mut sum = [0u32; 4];
            for yy in y * k..(y + 1) * k {
                for xx in x * k..(x + 1) * k {
                    let i = (yy * w + xx) * 4;
                    for c in 0..4 { sum[c] += big[i + c] as u32; }
                }
            }
            out.extend(sum.iter().map(|s| (*s / (k * k) as u32) as u8));
        }
    }
    out
}

/// Templates waiting to be drawn (the one the pointer is over goes first), and the frames made.
#[derive(Default)]
struct Shared {
    queue: VecDeque<GraphicTemplate>,
    done: Vec<(GraphicTemplate, Vec<Vec<u8>>)>,
    stop: bool,
}

/// The cards' frames, drawn on a thread of their own.
#[derive(Default)]
pub struct TemplateCards {
    shared: Arc<(Mutex<Shared>, Condvar)>,
    asked: HashSet<GraphicTemplate>,
    frames: HashMap<GraphicTemplate, Vec<TextureHandle>>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Drop for TemplateCards {
    fn drop(&mut self) {
        self.shared.0.lock().unwrap().stop = true;
        self.shared.1.notify_all();
    }
}

impl TemplateCards {
    fn ask(&mut self, ctx: &egui::Context, template: GraphicTemplate, first: bool) {
        if self.worker.is_none() {
            let (shared, ctx) = (self.shared.clone(), ctx.clone());
            self.worker = std::thread::Builder::new().name("template-cards".into()).spawn(move || loop {
                let next = {
                    let mut s = shared.0.lock().unwrap();
                    while !s.stop && s.queue.is_empty() { s = shared.1.wait(s).unwrap(); }
                    if s.stop { return; }
                    s.queue.pop_front()
                };
                let Some(t) = next else { continue };
                let frames = card_frames(t, &TemplateOptions::defaults(t));
                shared.0.lock().unwrap().done.push((t, frames));
                ctx.request_repaint();
            }).ok();
        }
        let mut s = self.shared.0.lock().unwrap();
        if self.asked.insert(template) {
            if first { s.queue.push_front(template); } else { s.queue.push_back(template); }
        } else if first {
            // Already waiting: to the front.
            if let Some(i) = s.queue.iter().position(|q| *q == template) { s.queue.remove(i); s.queue.push_front(template); }
        }
        drop(s);
        self.shared.1.notify_all();
    }

    /// Takes in the frames finished since the last call.
    fn collect(&mut self, ctx: &egui::Context) {
        let done = std::mem::take(&mut self.shared.0.lock().unwrap().done);
        for (t, frames) in done {
            let textures = frames.iter().enumerate().map(|(i, rgba)| {
                let image = egui::ColorImage::from_rgba_unmultiplied([CARD_W as usize, CARD_H as usize], rgba);
                ctx.load_texture(format!("template-{}-{i}", t.raw()), image, TextureOptions::LINEAR)
            }).collect();
            self.frames.insert(t, textures);
        }
    }

    /// One card `width` wide: the template's picture (its movement while the pointer is over it), its name and what
    /// it is under it. Gives the card's response for hovering; clicks and drags are the caller's.
    pub fn card(&mut self, ui: &mut egui::Ui, template: GraphicTemplate, selected: bool, width: f32) -> egui::Response {
        self.collect(ui.ctx());
        let pic_h = width * CARD_H as f32 / CARD_W as f32;
        let (rect, r) = ui.allocate_exact_size(egui::vec2(width, pic_h + 34.0), Sense::hover());
        let picture = Rect::from_min_size(rect.min, egui::vec2(width, pic_h));
        let hovered = r.hovered();
        if ui.is_rect_visible(rect) { self.ask(ui.ctx(), template, hovered); }
        let p = ui.painter();
        p.rect_filled(rect.expand(2.0), theme::RADIUS + 2, if selected { *theme::ACCENT_DIM } else if hovered { *theme::HOVER } else { Color32::TRANSPARENT });
        match self.frames.get(&template).filter(|f| !f.is_empty()) {
            Some(frames) => {
                let i = if hovered {
                    ui.ctx().request_repaint();
                    let length = template.reference_duration().as_seconds().min(4.5);
                    ((ui.input(|i| i.time) % length) / length * frames.len() as f64) as usize % frames.len()
                } else { POSTER.min(frames.len() - 1) };
                p.image(frames[i].id(), picture, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE);
            }
            None => {
                p.rect_filled(picture, theme::RADIUS, theme::MONITOR);
                let phase = (ui.input(|i| i.time) * 2.0).sin() as f32 * 0.5 + 0.5;
                p.circle_filled(picture.center(), 3.0 + 2.0 * phase, theme::TEXT_DIM.gamma_multiply(0.6));
                ui.ctx().request_repaint_after(std::time::Duration::from_millis(100));
            }
        }
        p.rect_stroke(picture, theme::RADIUS, egui::Stroke::new(1.0_f32, if selected { theme::ACCENT } else { *theme::LINE }), egui::StrokeKind::Inside);
        let name_y = picture.max.y + 10.0;
        p.text(egui::pos2(rect.min.x + 2.0, name_y), egui::Align2::LEFT_CENTER, template.title(), theme::bold(theme::TEXT_SIZE), *theme::TEXT);
        let length = template.default_duration().map_or("to the end".to_string(), |d| format!("{:.0} s", d.as_seconds()));
        p.text(egui::pos2(rect.min.x + 2.0, name_y + 15.0), egui::Align2::LEFT_CENTER, format!("{} · {length}", template.category().title()),
            egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
        r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, selected, format!("Template {}", template.title())));
        r
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cards_sample_the_coming_in_and_going_out() {
        let short = card_times(Time::seconds(4.0));
        assert_eq!(short.len(), FRAMES);
        assert!(short.windows(2).all(|w| w[0] < w[1]) && *short.last().unwrap() < Time::seconds(4.0));
        let long = card_times(Time::seconds(60.0));
        assert!(long[FRAMES - 1] > Time::seconds(58.0) && long[FRAMES / 2] < Time::seconds(4.0));
    }

    #[test]
    fn a_card_draws_the_templates_shapes() {
        // Off Windows the words are left out; the shapes (the bar of a lower third) are drawn.
        let frames = card_frames(GraphicTemplate::LowerThird, &TemplateOptions::defaults(GraphicTemplate::LowerThird));
        assert_eq!(frames.len(), FRAMES);
        assert!(frames.iter().all(|f| f.len() == (CARD_W * CARD_H * 4) as usize));
        // The test picture is sky and hills; a lower third's dark bar shows in its settled frame.
        let settled = &frames[POSTER];
        let dark = settled.chunks(4).filter(|p| p[0] < 40 && p[1] < 40 && p[2] < 50).count();
        assert!(dark > 200, "{dark} dark pixels");
        // And it moves: its first frame differs from the settled one.
        assert_ne!(frames[0], frames[POSTER]);
    }
}
