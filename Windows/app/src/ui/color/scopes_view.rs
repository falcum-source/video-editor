//! The scopes of the picture in the program monitor: waveform, RGB parade, vectorscope or histogram, measured again
//! whenever the picture or its colour changes (crate::scopes does the counting, on all the processor's cores).
//!
//! As on the iPad they measure the picture after its colour: the clip's decoded frame is shrunk, then coloured on
//! the processor with the render module's colour maths (`Grader`), the same the export uses.

use super::{choices, theme};
use crate::editor::Editor;
use crate::media::Frame;
use crate::render::color::{encode_255, linear_table, to_display, Basic, GradeOps};
use crate::render::lut::LutLibrary;
use crate::scopes::{FramePixels, ScopeAnalysis, ScopeGrid, ScopeKind, SCOPE_WIDTH};
use editor_core::Time;
use egui::{Color32, ColorImage, Pos2, Rect, Stroke, TextureHandle, TextureOptions};
use rayon::prelude::*;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// Colours small frames as the export would: the basic correction in linear light, then the grade (match, look,
/// curves, wheels, secondary) on display colours. Keeps the project's look-up tables between frames.
#[derive(Default)]
pub struct Grader {
    luts: Option<(PathBuf, LutLibrary)>,
}

impl Grader {
    fn library(&mut self, project_folder: &Path) -> &LutLibrary {
        let folder = super::luts::folder(project_folder);
        if self.luts.as_ref().is_none_or(|(f, _)| *f != folder) { self.luts = Some((folder.clone(), LutLibrary::new(Some(folder)))); }
        &self.luts.as_ref().expect("made above").1
    }

    /// A small RGBA frame with a clip's colour (`color`, as the project keeps it) at a moment of its media.
    pub fn grade(&mut self, project_folder: &Path, pixels: &FramePixels, color: &Value, source_time: Time) -> FramePixels {
        let c = crate::render::look::ColorAdjustment::read(color);
        let basic = Basic::new(&c);
        let grade = GradeOps::new(&c, source_time, self.library(project_folder));
        if basic.is_none() && grade.is_none() { return pixels.clone(); }
        let linear = linear_table();
        let mut out = pixels.clone();
        out.bytes.par_chunks_mut(4).for_each(|p| {
            let mut c = [linear[p[0] as usize], linear[p[1] as usize], linear[p[2] as usize]];
            if let Some(b) = &basic { c = b.apply(c); }
            let v = match &grade {
                Some(g) => g.apply(c.map(to_display)).map(|v| v.clamp(0.0, 1.0) * 255.0),
                None => c.map(encode_255),
            };
            for i in 0..3 { p[i] = v[i].round().clamp(0.0, 255.0) as u8; }
        });
        out
    }
}

/// Rows of the waveforms and sides of the vectorscope.
const LEVELS: usize = crate::scopes::SCOPE_LEVELS;
const VECTOR: usize = crate::scopes::SCOPE_VECTOR;
/// Brightens the traces a little, so a few pixels still show.
const GAIN: f64 = 1.25;

#[derive(Default)]
pub struct ScopesView {
    kind: ScopeKind,
    /// What was measured last (the picture and the scope), so it is only measured again when one changes.
    measured: Option<(usize, ScopeKind, String, Time)>,
    analysis: Option<ScopeAnalysis>,
    texture: Option<TextureHandle>,
    /// Colour bars measured instead of a picture (the demo, where there are no real files).
    pattern: Option<Arc<Frame>>,
    /// The program frame's scopes measured on the card that are drawn now.
    measured_on_card: Option<crate::ui::program::Measured>,
}

impl ScopesView {
    /// Measures colour bars when there is no picture (for the demo and its screenshots).
    pub fn use_test_pattern(&mut self) { self.pattern = Some(Arc::new(colour_bars(480, 270))); }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &Editor, grader: &mut Grader, shown: Option<Arc<Frame>>) {
        let options: Vec<(ScopeKind, &str)> = ScopeKind::ALL.iter().map(|k| (*k, k.title())).collect();
        choices(ui, &mut self.kind, &options, "Scope");
        let kind = self.kind;
        // The program monitor's drawing thread measures this scope on the card with each frame it draws (while
        // playing too); without that (one picture the window draws itself, or no card), the frame is measured here.
        crate::ui::program::want_scopes(kind);
        if let Some(m) = crate::ui::program::shown_scopes().filter(|m| m.0 == kind) {
            self.draw_measured(ui, m);
            return;
        }
        self.measured_on_card = None;
        // The picture on screen, while the playhead is on a picture (not over a gap or titles only).
        let under = super::super::preview::layers_at(editor.project(), editor.playhead()).picture.cloned();
        let (frame, label, from_pattern) = match shown.filter(|_| under.is_some()) {
            Some(f) => (Some(f), "The frame on screen, with its colour", false),
            None => match &self.pattern {
                Some(p) => (Some(p.clone()), "Test pattern with the clip's colour (no picture here)", true),
                None => (None, "", false),
            },
        };
        // The clip whose colour the frame gets: the picture at the playhead (or, for the test pattern, the selection).
        let clip = under.or_else(|| editor.selected_clip().cloned());
        let width = ui.available_width();
        let height = if kind == ScopeKind::Vectorscope { width.min(260.0) } else { (width / 1.65).min(220.0) };
        let (outer, r) = ui.allocate_exact_size(egui::vec2(width, height), egui::Sense::hover());
        let rect = if kind == ScopeKind::Vectorscope { Rect::from_center_size(outer.center(), egui::vec2(height, height)) } else { outer };
        let p = ui.painter_at(outer);
        p.rect_filled(rect, crate::ui::theme::corner(3), Color32::BLACK);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, kind.title()));
        let Some(frame) = frame else {
            p.text(rect.center(), egui::Align2::CENTER_CENTER, "No picture at the playhead", egui::FontId::proportional(12.0), *theme::TEXT_DIM);
            return;
        };
        let (color, source) = clip.map_or((Value::Null, Time::ZERO), |c| (c.color.clone(), c.source_time(editor.playhead())));
        let key = (Arc::as_ptr(&frame) as usize, kind, color.to_string(), source);
        if self.measured.as_ref() != Some(&key) {
            let analysis = measure(grader, &editor.folder, &frame, from_pattern.then_some(&color), source, kind);
            if let Some(image) = picture(&analysis) {
                match &mut self.texture {
                    Some(t) => t.set(image, TextureOptions::LINEAR),
                    None => self.texture = Some(ui.ctx().load_texture("color-scope", image, TextureOptions::LINEAR)),
                }
            }
            self.analysis = Some(analysis);
            self.measured = Some(key);
        }
        graticule(&p, rect, kind);
        if kind == ScopeKind::Histogram {
            if let Some(h) = self.analysis.as_ref().and_then(|a| a.histogram.as_ref()) { histogram(&p, rect.shrink(2.0), h); }
        } else if let Some(t) = &self.texture {
            let uv = Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0));
            p.image(t.id(), rect, uv, Color32::WHITE);
        }
        if kind == ScopeKind::Vectorscope { targets(&p, rect); }
        ui.label(egui::RichText::new(label).size(11.0).color(theme::TEXT_DIM));
    }
}

impl ScopesView {
    /// The scopes measured on the card for the frame the program monitor shows (it already has its colour).
    fn draw_measured(&mut self, ui: &mut egui::Ui, m: crate::ui::program::Measured) {
        let kind = self.kind;
        let width = ui.available_width();
        let height = if kind == ScopeKind::Vectorscope { width.min(260.0) } else { (width / 1.65).min(220.0) };
        let (outer, r) = ui.allocate_exact_size(egui::vec2(width, height), egui::Sense::hover());
        let rect = if kind == ScopeKind::Vectorscope { Rect::from_center_size(outer.center(), egui::vec2(height, height)) } else { outer };
        let p = ui.painter_at(outer);
        p.rect_filled(rect, crate::ui::theme::corner(3), Color32::BLACK);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, kind.title()));
        if !self.measured_on_card.as_ref().is_some_and(|old| Arc::ptr_eq(old, &m)) {
            if let Some(image) = picture(&m.1) {
                match &mut self.texture {
                    Some(t) => t.set(image, TextureOptions::LINEAR),
                    None => self.texture = Some(ui.ctx().load_texture("color-scope", image, TextureOptions::LINEAR)),
                }
            }
            self.analysis = Some(m.1.clone());
            self.measured = None;
            self.measured_on_card = Some(m);
        }
        graticule(&p, rect, kind);
        if kind == ScopeKind::Histogram {
            if let Some(h) = self.analysis.as_ref().and_then(|a| a.histogram.as_ref()) { histogram(&p, rect.shrink(2.0), h); }
        } else if let Some(t) = &self.texture {
            p.image(t.id(), rect, Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)), Color32::WHITE);
        }
        if kind == ScopeKind::Vectorscope { targets(&p, rect); }
        ui.label(egui::RichText::new("The frame on screen, with its colour (measured on the graphics card)").size(11.0).color(theme::TEXT_DIM));
    }
}

/// A frame's scope. The frame on screen already has its colour (the program monitor draws it with its look; the
/// window draws a picture itself only when its clip has none), so only the test pattern is given `color` here:
/// grading the frame on screen again would show its colour twice.
fn measure(grader: &mut Grader, project_folder: &Path, frame: &Frame, color: Option<&Value>, source: Time, kind: ScopeKind) -> ScopeAnalysis {
    let small = FramePixels::shrink(frame.width as usize, frame.height as usize, &frame.rgba, SCOPE_WIDTH);
    let small = match color.filter(|c| !c.is_null()) { Some(c) => grader.grade(project_folder, &small, c, source), None => small };
    ScopeAnalysis::analyse(&small, &[kind], LEVELS, VECTOR)
}

/// The traces as a picture: the waveform in green-white, the parade's three side by side in their colours, the
/// vectorscope in green-white.
fn picture(a: &ScopeAnalysis) -> Option<ColorImage> {
    let trace = |g: &ScopeGrid, tint: [f32; 3]| -> Vec<Color32> {
        g.intensities(GAIN).iter().map(|&v| {
            let c = tint.map(|t| (v * t * 255.0).round() as u8);
            Color32::from_rgba_premultiplied(c[0], c[1], c[2], (v * 255.0) as u8)
        }).collect()
    };
    if let Some(g) = &a.waveform {
        return Some(image(g.width, g.height, trace(g, [0.75, 1.0, 0.8])));
    }
    if let Some([r, g, b]) = &a.parade {
        let (w, h) = (r.width, r.height);
        let parts = [trace(r, [1.0, 0.35, 0.35]), trace(g, [0.35, 1.0, 0.45]), trace(b, [0.4, 0.55, 1.0])];
        let mut pixels = Vec::with_capacity(3 * w * h);
        for y in 0..h {
            for part in &parts { pixels.extend_from_slice(&part[y * w..(y + 1) * w]); }
        }
        return Some(image(3 * w, h, pixels));
    }
    let v = a.vectorscope.as_ref()?;
    Some(image(v.width, v.height, trace(v, [0.75, 1.0, 0.8])))
}

/// A picture of the traces; an empty frame (no columns) makes a one-pixel one.
fn image(width: usize, height: usize, pixels: Vec<Color32>) -> ColorImage {
    if width == 0 || height == 0 { return ColorImage::new([1, 1], vec![Color32::TRANSPARENT]); }
    ColorImage::new([width, height], pixels)
}

fn graticule(p: &egui::Painter, rect: Rect, kind: ScopeKind) {
    let line = Stroke::new(1.0_f32, Color32::from_white_alpha(38));
    let small = egui::FontId::proportional(9.5);
    match kind {
        ScopeKind::Waveform | ScopeKind::Parade => {
            for i in 0..=4 {
                let y = rect.bottom() - rect.height() * i as f32 / 4.0;
                p.hline(rect.x_range(), y, line);
                p.text(Pos2::new(rect.left() + 3.0, y - 1.0), egui::Align2::LEFT_BOTTOM, format!("{}", i * 25), small.clone(), Color32::from_white_alpha(90));
            }
            if kind == ScopeKind::Parade {
                for i in 1..3 { p.vline(rect.left() + rect.width() * i as f32 / 3.0, rect.y_range(), Stroke::new(1.0_f32, Color32::from_white_alpha(60))); }
            }
        }
        ScopeKind::Vectorscope => {
            let c = rect.center();
            p.circle_stroke(c, rect.width() / 2.0 - 1.0, line);
            p.circle_stroke(c, rect.width() / 4.0, line);
            p.hline(rect.x_range(), c.y, line);
            p.vline(c.x, rect.y_range(), line);
            // The skin-tone line (about 123°, between red and yellow).
            let a = 123f32.to_radians();
            p.line_segment([c, c + egui::vec2(-a.cos(), -a.sin()) * (rect.width() / 2.0)], Stroke::new(1.0_f32, Color32::from_rgba_unmultiplied(230, 170, 120, 70)));
        }
        ScopeKind::Histogram => {
            for i in 1..4 { p.vline(rect.left() + rect.width() * i as f32 / 4.0, rect.y_range(), line); }
        }
    }
}

/// The usual targets: red, yellow, green, cyan, blue and magenta at 75 %.
fn targets(p: &egui::Painter, rect: Rect) {
    for rgb in [[1.0, 0.0, 0.0], [1.0, 1.0, 0.0], [0.0, 1.0, 0.0], [0.0, 1.0, 1.0], [0.0, 0.0, 1.0], [1.0, 0.0, 1.0]] {
        let (x, y) = ScopeAnalysis::vector_target(rgb.map(|v: f64| v * 0.75), VECTOR);
        let at = Pos2::new(rect.left() + rect.width() * (x / (VECTOR - 1) as f64) as f32, rect.top() + rect.height() * (y / (VECTOR - 1) as f64) as f32);
        let colour = Color32::from_rgb((rgb[0] * 255.0) as u8, (rgb[1] * 255.0) as u8, (rgb[2] * 255.0) as u8);
        p.rect_stroke(Rect::from_center_size(at, egui::vec2(8.0, 8.0)), 1, Stroke::new(1.0_f32, colour), egui::StrokeKind::Middle);
    }
}

/// Luma as a grey area, red, green and blue as lines over it; each scaled to the tallest bar (left of the ends,
/// where clipped pixels pile up and would flatten the rest).
fn histogram(p: &egui::Painter, rect: Rect, h: &crate::scopes::ScopeHistogram) {
    let lists = [(&h.luma, Color32::from_white_alpha(120)), (&h.red, Color32::from_rgb(255, 90, 90)),
                 (&h.green, Color32::from_rgb(90, 220, 110)), (&h.blue, Color32::from_rgb(100, 150, 255))];
    let top = lists.iter().flat_map(|(l, _)| l[1..255].iter()).copied().max().unwrap_or(0).max(1) as f32;
    let at = |i: usize, n: u32| Pos2::new(rect.left() + rect.width() * i as f32 / 255.0, rect.bottom() - rect.height() * (n as f32 / top).min(1.0));
    let (luma, grey) = lists[0];
    let mut mesh = egui::Mesh::default();
    for (i, &n) in luma.iter().enumerate() {
        mesh.colored_vertex(at(i, n), grey);
        mesh.colored_vertex(Pos2::new(at(i, 0).x, rect.bottom()), grey);
        if i > 0 {
            let k = (i * 2) as u32;
            mesh.add_triangle(k - 2, k - 1, k);
            mesh.add_triangle(k - 1, k, k + 1);
        }
    }
    p.add(egui::Shape::mesh(mesh));
    for (list, colour) in &lists[1..] {
        let points: Vec<Pos2> = list.iter().enumerate().map(|(i, &n)| at(i, n)).collect();
        p.add(egui::Shape::line(points, Stroke::new(1.2_f32, *colour)));
    }
}

/// SMPTE-style colour bars over a grey ramp.
pub fn colour_bars(width: u32, height: u32) -> Frame {
    let bars: [[u8; 3]; 7] = [[191, 191, 191], [191, 191, 0], [0, 191, 191], [0, 191, 0], [191, 0, 191], [191, 0, 0], [0, 0, 191]];
    let mut rgba = Vec::with_capacity((width * height * 4) as usize);
    for y in 0..height {
        for x in 0..width {
            let c = if y < height * 2 / 3 {
                bars[(x * 7 / width) as usize]
            } else {
                let v = (x * 255 / width.max(1)) as u8;
                [v, v, v]
            };
            rgba.extend_from_slice(&[c[0], c[1], c[2], 255]);
        }
    }
    Frame { width, height, rgba, card: None, deep: None, time: editor_core::Time::ZERO }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The frame on screen is measured as it is (its colour is already in it); only the test pattern gets the
    /// clip's colour.
    #[test]
    fn the_frame_on_screen_is_not_graded_twice() {
        let bars = colour_bars(64, 36);
        let colour = serde_json::json!({"exposure": 1.0, "saturation": 0.2});
        let folder = std::env::temp_dir();
        let mut grader = Grader::default();
        let plain = ScopeAnalysis::analyse(&FramePixels::shrink(64, 36, &bars.rgba, SCOPE_WIDTH), &[ScopeKind::Histogram], LEVELS, VECTOR);
        let on_screen = measure(&mut grader, &folder, &bars, None, Time::ZERO, ScopeKind::Histogram);
        assert_eq!(on_screen, plain, "the frame on screen is measured as it is");
        let pattern = measure(&mut grader, &folder, &bars, Some(&colour), Time::ZERO, ScopeKind::Histogram);
        assert_ne!(pattern, plain, "the test pattern gets the clip's colour");
    }

    #[test]
    fn scope_pictures_have_the_grids_size() {
        let bars = colour_bars(70, 30);
        let small = FramePixels::shrink(70, 30, &bars.rgba, SCOPE_WIDTH);
        let wave = picture(&ScopeAnalysis::analyse(&small, &[ScopeKind::Waveform], LEVELS, VECTOR)).unwrap();
        assert_eq!(wave.size, [70, LEVELS]);
        let parade = picture(&ScopeAnalysis::analyse(&small, &[ScopeKind::Parade], LEVELS, VECTOR)).unwrap();
        assert_eq!(parade.size, [210, LEVELS]);
        let vector = picture(&ScopeAnalysis::analyse(&small, &[ScopeKind::Vectorscope], LEVELS, VECTOR)).unwrap();
        assert_eq!(vector.size, [VECTOR, VECTOR]);
        assert!(picture(&ScopeAnalysis::analyse(&small, &[ScopeKind::Histogram], LEVELS, VECTOR)).is_none());
        // An empty frame doesn't fail.
        let empty = FramePixels::rgba(0, 0, vec![]);
        assert_eq!(picture(&ScopeAnalysis::analyse(&empty, &[ScopeKind::Waveform], LEVELS, VECTOR)).unwrap().size, [1, 1]);
    }
}
