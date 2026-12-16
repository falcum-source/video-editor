//! The Color panel: the iPad's colour grading (pull requests #34 and #35) for the selected clip, laid out as
//! Premiere's Lumetri: live scopes of the frame on screen (beside the controls when the panel is wide, else on top),
//! then the sections Basic correction (exposure … tint, presets, and the tone: highlights, shadows, whites, blacks),
//! Creative (built-in looks and imported `.cube` files with an intensity that can be animated, faded film, sharpen,
//! vibrance, the shadow and highlight tints), Curves (RGB, luma, hue vs saturation), Colour wheels & match (Auto,
//! lift / gamma / gain, matching another clip), HSL secondary and Vignette, and resetting the grade. Each grade
//! section has a switch that turns it off without losing its settings (`ColorGrade::off`).
//!
//! Every change goes through the editor as one undo step; a drag (a slider, a wheel's puck, a curve's point) is one
//! step for the whole drag. The clip's `color` is written exactly as the Swift core writes it (model.rs).

mod curves;
mod hsl;
mod luts;
pub mod model;
mod scopes_view;
mod vignette;
mod wheels;

use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::{Frame, FrameServer};
use crate::scopes::{analysis, FramePixels};
use editor_core::{Clip, Id, MediaKind, Time, TrackKind};
use egui::{Response, RichText};
use model::{set_color, ColorAdjustment, ColorMatch, GradeSection};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How long Auto and Match wait for the frames they measure before saying there is none.
const MEASURE_WAIT: Duration = Duration::from_secs(5);
/// From this width on, the scopes stand beside the controls instead of on top of them.
const SIDE_BY_SIDE: f32 = 640.0;
/// The width frames are measured at (as the iPad, a small picture is enough).
const MEASURE_WIDTH: u32 = 480;

#[derive(Default)]
pub struct ColorPanel {
    /// A Scopes panel shows them, so this panel leaves them out.
    pub scopes_elsewhere: bool,
    scopes: scopes_view::ScopesView,
    grader: scopes_view::Grader,
    curves: curves::CurvesState,
    luts: luts::LutBrowser,
    measuring: Option<Measuring>,
    match_reference: Option<Id>,
}

/// Auto or Match, waiting for the frames they measure to be decoded.
struct Measuring {
    clip: Id,
    reference: Option<Id>,
    since: Instant,
    /// The clip's frame once it has come (kept, so a reference from the same file can be read next).
    source: Option<FramePixels>,
}

impl ColorPanel {
    /// The demo has no real files: the scopes measure colour bars (with the clip's colour) instead.
    pub fn set_up_demo(&mut self) { self.scopes.use_test_pattern(); }

    /// The scopes alone, for the Scopes panel.
    pub fn scopes_ui(&mut self, ui: &mut egui::Ui, editor: &Editor, shown: Option<Arc<Frame>>) {
        ui.add_space(6.0);
        self.scopes.ui(ui, editor, &mut self.grader, shown);
    }

    /// `shown`: the picture on screen in the program monitor (for the scopes). Wide enough, the scopes stand beside
    /// the controls (as Lumetri's do), so they stay in view while the grade is changed.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer, shown: Option<Arc<Frame>>) {
        self.luts.window(ui.ctx(), editor);
        self.keep_measuring(ui.ctx(), editor, frames);
        if !self.scopes_elsewhere && ui.available_width() >= SIDE_BY_SIDE {
            ui.horizontal_top(|ui| {
                let width = (ui.available_width() * 0.42).clamp(260.0, 460.0);
                ui.allocate_ui_with_layout(egui::vec2(width, ui.available_height()), egui::Layout::top_down(egui::Align::Min), |ui| {
                    egui::ScrollArea::vertical().id_salt("color-scopes-beside").auto_shrink([false, false]).show(ui, |ui| {
                        ui.add_space(6.0);
                        self.scopes.ui(ui, editor, &mut self.grader, shown);
                    });
                });
                ui.separator();
                ui.vertical(|ui| self.controls(ui, editor, None));
            });
        } else {
            let scopes = (!self.scopes_elsewhere).then_some(shown);
            self.controls(ui, editor, scopes);
        }
    }

    /// The sections, scrolling; with the scopes on top when they are given (`Some`).
    fn controls(&mut self, ui: &mut egui::Ui, editor: &mut Editor, scopes: Option<Option<Arc<Frame>>>) {
        egui::ScrollArea::vertical().id_salt("color-controls").auto_shrink([false, false]).show(ui, |ui| {
            ui.add_space(6.0);
            if let Some(shown) = scopes { fold(ui, "Scopes", true, |ui| self.scopes.ui(ui, editor, &mut self.grader, shown)); }
            let Some(clip) = editor.selected_clip().cloned() else {
                hint(ui, "Select a video, picture or title clip to grade it.");
                return;
            };
            let project = editor.project();
            let kind = project.media_item(clip.media_id).map(|m| m.kind);
            let on_video = project.locate(clip.id).is_some_and(|(t, _)| project.tracks[t].kind == TrackKind::Video);
            if !on_video || kind == Some(MediaKind::Audio) {
                hint(ui, "Sound clips have no colour. Select a video, picture or title clip.");
                return;
            }
            let locked = project.locate(clip.id).is_some_and(|(t, _)| project.tracks[t].locked);
            if locked { hint(ui, "This clip's track is locked: unlock it to change its colour."); }
            let title = kind == Some(MediaKind::Title);
            ui.add_enabled_ui(!locked && self.measuring.is_none(), |ui| self.clip_ui(ui, editor, &clip, title));
        });
    }

    /// The sections in Lumetri's order: Basic correction, Creative, Curves, Colour wheels & match, HSL secondary,
    /// Vignette.
    fn clip_ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, title: bool) {
        let color = ColorAdjustment::of(clip);
        fold(ui, "Basic correction", true, |ui| {
            basic(ui, editor, clip.id, &color);
            ui.add_space(4.0);
            tone(ui, editor, clip.id, &color);
        });
        fold(ui, "Creative", true, |ui| {
            self.luts.ui(ui, editor, clip, &color);
            ui.add_space(4.0);
            creative(ui, editor, clip.id, &color);
        });
        fold(ui, "Curves", true, |ui| {
            section_switch(ui, editor, clip.id, &color, GradeSection::Curves, "Curves");
            self.curves.ui(ui, editor, clip.id, &color);
        });
        fold(ui, "Colour wheels & match", true, |ui| {
            section_switch(ui, editor, clip.id, &color, GradeSection::Wheels, "Colour wheels");
            if !title {
                let auto = widgets::flat_tool(ui, icons::SPARKLES, "Auto colour", "Set exposure and balance from the frame at the playhead", true, true, Some(theme::ACCENT));
                if auto.clicked() { self.start_measuring(editor, clip.id, None); }
            }
            if self.measuring.is_some() { ui.horizontal(|ui| { ui.spinner(); ui.label("Measuring colour…"); }); }
            wheels::ui(ui, editor, clip.id, &color);
            if !title {
                ui.add_space(6.0);
                ui.label(RichText::new("Match").font(theme::bold(12.5)).color(theme::TEXT_DIM));
                self.match_ui(ui, editor, clip, &color);
            }
        });
        fold(ui, "HSL secondary", false, |ui| {
            section_switch(ui, editor, clip.id, &color, GradeSection::Secondary, "HSL secondary");
            hsl::ui(ui, editor, clip.id, &color);
        });
        fold(ui, "Vignette", false, |ui| {
            section_switch(ui, editor, clip.id, &color, GradeSection::Vignette, "Vignette");
            vignette::ui(ui, editor, clip, &color);
        });
        if color.grade.secondary.is_some_and(|s| s.show_mask) {
            ui.label(RichText::new(format!("{}  The HSL mask shows in exports until you hide it.", icons::ALERT)).color(theme::AMBER).size(12.0));
            if ui.button("Hide HSL mask").clicked() {
                let mut next = color.clone();
                if let Some(s) = next.grade.secondary.as_mut() { s.show_mask = false; }
                commit(editor, clip.id, "Hide HSL mask", &next);
            }
        }
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            let r = ui.add_enabled(color.grade != model::ColorGrade::default(), egui::Button::new(format!("{}  Reset grade", icons::RESET)))
                .on_hover_text("Takes away the tone, creative settings, wheels, curves, HSL, match and vignette; keeps the basic correction and the look");
            if r.clicked() {
                let mut next = color.clone();
                next.grade = Default::default();
                commit(editor, clip.id, "Reset grade", &next);
            }
            let all = ui.add_enabled(color != ColorAdjustment::default(), egui::Button::new("Reset all colour"))
                .on_hover_text("The clip's colour as it was imported");
            if all.clicked() { commit(editor, clip.id, "Reset colour", &ColorAdjustment::default()); }
        });
        ui.add_space(8.0);
    }

    fn match_ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, color: &ColorAdjustment) {
        let project = editor.project();
        let rate = project.settings.frame_rate;
        let references: Vec<(Id, String)> = project.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
            .filter(|c| c.id != clip.id && c.title.is_none())
            .filter_map(|c| {
                let item = project.media_item(c.media_id)?;
                (item.kind != MediaKind::Title).then(|| (c.id, format!("{} · {}", item.name, rate.timecode(c.start))))
            }).collect();
        if references.is_empty() {
            hint(ui, "Add another video or photo to match its colour.");
        } else {
            if !self.match_reference.is_some_and(|r| references.iter().any(|(id, _)| *id == r)) { self.match_reference = Some(references[0].0); }
            let chosen = references.iter().find(|(id, _)| Some(*id) == self.match_reference).map(|(_, n)| n.clone()).unwrap_or_default();
            ui.horizontal(|ui| {
                ui.label(RichText::new("Match to").color(theme::TEXT_DIM));
                let combo = egui::ComboBox::from_id_salt("match-reference").selected_text(chosen).width(ui.available_width() - 8.0)
                    .show_ui(ui, |ui| for (id, name) in &references { ui.selectable_value(&mut self.match_reference, Some(*id), name); });
                combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Clip to match"));
            });
            let r = widgets::flat_tool(ui, icons::DROPLET, "Match colour", "Make this clip's colour like the chosen clip's", true, true, Some(theme::ACCENT));
            if r.clicked() {
                if let Some(reference) = self.match_reference { self.start_measuring(editor, clip.id, Some(reference)); }
            }
            hint(ui, "Uses the frame at the playhead; for a clip away from the playhead, its middle frame.");
        }
        if let Some(m) = color.grade.color_match {
            slider(ui, editor, clip.id, color, "Match strength", m.strength, 0.0..=1.0, 1.0, percent, |c, v| {
                if let Some(m) = c.grade.color_match.as_mut() { m.strength = v; }
            });
            if ui.button("Remove match").clicked() {
                let mut next = color.clone();
                next.grade.color_match = None;
                commit(editor, clip.id, "Remove colour match", &next);
            }
        }
    }

    // MARK: Auto and Match

    fn start_measuring(&mut self, editor: &mut Editor, clip: Id, reference: Option<Id>) {
        if self.measuring.is_some() || editor.is_dragging() { return; }
        editor.pause();
        self.measuring = Some(Measuring { clip, reference, since: Instant::now(), source: None });
    }

    /// Asks for the frames Auto or Match measure, and once they are there, measures them and makes the change.
    fn keep_measuring(&mut self, ctx: &egui::Context, editor: &mut Editor, frames: &FrameServer) {
        let Some(m) = &mut self.measuring else { return };
        if editor.selection != Some(m.clip) { self.measuring = None; return; }
        let (clip_id, reference) = (m.clip, m.reference);
        let timed_out = m.since.elapsed() > MEASURE_WAIT;
        let Some(clip) = editor.project().clip(clip_id).cloned() else { self.measuring = None; return };
        // One file at a time: the clip, then (for Match) the reference.
        // Auto measures the clip's own picture; Match the clip after its basic correction and the reference as it
        // shows, with all its colour.
        let mut basic = ColorAdjustment::of(&clip);
        basic.lut = None;
        basic.grade = Default::default();
        let own = if reference.is_some() { basic.encode() } else { serde_json::Value::Null };
        if m.source.is_none() { m.source = measured_frame(editor, frames, &mut self.grader, &clip, &own); }
        let source = m.source.clone();
        let target = match (reference, &source) {
            (Some(r), Some(_)) => editor.project().clip(r).cloned().and_then(|r| measured_frame(editor, frames, &mut self.grader, &r, &r.color)),
            _ => None,
        };
        let ready = source.is_some() && (reference.is_none() || target.is_some());
        if !ready {
            if timed_out {
                self.measuring = None;
                editor.show_message(if reference.is_some() { "There is no picture to match here." } else { "There is no picture to measure here." });
            } else {
                ctx.request_repaint_after(Duration::from_millis(50));
            }
            return;
        }
        self.measuring = None;
        let mut color = ColorAdjustment::of(&clip);
        let source = source.unwrap_or_else(|| FramePixels::rgba(0, 0, vec![]));
        match target {
            None => {
                let auto = analysis::auto_color(&source, 0.02, 0.42);
                // Exposure is set; the gain and lift wheels' colour (not their luma) is replaced.
                color.exposure = auto.exposure;
                let g = &mut color.grade.gain;
                (g.red, g.green, g.blue) = (auto.gain[0], auto.gain[1], auto.gain[2]);
                let l = &mut color.grade.lift;
                (l.red, l.green, l.blue) = (auto.lift[0], auto.lift[1], auto.lift[2]);
                commit(editor, clip_id, "Auto colour", &color);
            }
            Some(target) => {
                let m = ColorMatch::new(analysis::lab_stats(&source), analysis::lab_stats(&target), 1.0);
                color.grade.color_match = Some(m);
                commit(editor, clip_id, "Match colour", &color);
            }
        }
    }
}

/// The frame of a clip that Auto and Match measure: at the playhead when it is on the clip, else the clip's middle,
/// shrunk. None until the media engine has decoded that very frame.
fn measured_frame(editor: &Editor, frames: &FrameServer, grader: &mut scopes_view::Grader, clip: &Clip, color: &serde_json::Value) -> Option<FramePixels> {
    let project = editor.project();
    let item = project.media_item(clip.media_id)?;
    let t = if editor.playhead() >= clip.start && editor.playhead() < clip.end() { editor.playhead() } else { clip.start + Time(clip.duration.0 / 2) };
    let source = clip.source_time(t);
    let frame = frames.frame(&editor.media_path(item), source, false, MEASURE_WIDTH)?;
    let exact = item.kind == MediaKind::Image || (frame.time - source).0.abs() <= project.frame().0;
    if !exact { return None; }
    let small = FramePixels::shrink(frame.width as usize, frame.height as usize, &frame.rgba, crate::scopes::SCOPE_WIDTH);
    Some(if color.is_null() { small } else { grader.grade(&editor.folder, &small, color, source) })
}

fn basic(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    let stops = |v: f64| format!("{v:+.2}");
    let plain = |v: f64| format!("{v:.2}");
    slider(ui, editor, id, color, "Exposure", color.exposure, -3.0..=3.0, 0.0, stops, |c, v| c.exposure = v);
    slider(ui, editor, id, color, "Contrast", color.contrast, 0.0..=2.0, 1.0, plain, |c, v| c.contrast = v);
    slider(ui, editor, id, color, "Saturation", color.saturation, 0.0..=2.0, 1.0, plain, |c, v| c.saturation = v);
    slider(ui, editor, id, color, "Temperature", color.temperature, -1.0..=1.0, 0.0, stops, |c, v| c.temperature = v);
    slider(ui, editor, id, color, "Tint", color.tint, -1.0..=1.0, 0.0, stops, |c, v| c.tint = v);
    ui.horizontal_wrapped(|ui| {
        ui.label(RichText::new("Presets").color(theme::TEXT_DIM).size(12.0));
        // The iPad's colour presets: they set the basic correction and keep the look and the grade.
        let presets: [(&str, [f64; 5]); 4] = [
            ("Monochrome", [0.0, 1.12, 0.0, 0.0, 0.0]), ("Vivid", [0.0, 1.12, 1.3, 0.0, 0.0]),
            ("Golden hour", [0.15, 1.0, 1.1, 0.45, 0.0]), ("Cool dusk", [-0.3, 1.08, 1.0, -0.4, 0.0]),
        ];
        for (name, [e, c, s, t, n]) in presets {
            if ui.small_button(name).clicked() {
                let next = ColorAdjustment { exposure: e, contrast: c, saturation: s, temperature: t, tint: n, ..color.clone() };
                commit(editor, id, name, &next);
            }
        }
        let reset = ui.add_enabled(!color.basic_is_default(), egui::Button::new("Reset").small());
        if reset.clicked() {
            let d = ColorAdjustment::default();
            let next = ColorAdjustment { exposure: d.exposure, contrast: d.contrast, saturation: d.saturation, temperature: d.temperature, tint: d.tint, ..color.clone() };
            commit(editor, id, "Reset correction", &next);
        }
    });
}

/// Lumetri's tone, under the basic correction: each pushes one part of the range up or down.
fn tone(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    ui.label(RichText::new("Tone").font(theme::bold(12.5)).color(theme::TEXT_DIM));
    section_switch(ui, editor, id, color, GradeSection::Tone, "Tone");
    let push = |v: f64| format!("{v:+.2}");
    let t = color.grade.tone;
    slider(ui, editor, id, color, "Highlights", t.highlights, -1.0..=1.0, 0.0, push, |c, v| c.grade.tone.highlights = v);
    slider(ui, editor, id, color, "Shadows", t.shadows, -1.0..=1.0, 0.0, push, |c, v| c.grade.tone.shadows = v);
    slider(ui, editor, id, color, "Whites", t.whites, -1.0..=1.0, 0.0, push, |c, v| c.grade.tone.whites = v);
    slider(ui, editor, id, color, "Blacks", t.blacks, -1.0..=1.0, 0.0, push, |c, v| c.grade.tone.blacks = v);
}

/// Lumetri's Creative adjustments, under the look: faded film, sharpen, vibrance and the two tints.
fn creative(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
    ui.label(RichText::new("Adjustments").font(theme::bold(12.5)).color(theme::TEXT_DIM));
    section_switch(ui, editor, id, color, GradeSection::Creative, "Creative adjustments");
    let push = |v: f64| format!("{v:+.2}");
    let degrees = |v: f64| format!("{v:.0}°");
    let c = color.grade.creative;
    slider(ui, editor, id, color, "Faded film", c.faded_film, 0.0..=1.0, 0.0, percent, |c, v| c.grade.creative.faded_film = v);
    slider(ui, editor, id, color, "Sharpen", c.sharpen, -1.0..=1.0, 0.0, push, |c, v| c.grade.creative.sharpen = v);
    slider(ui, editor, id, color, "Vibrance", c.vibrance, -1.0..=1.0, 0.0, push, |c, v| c.grade.creative.vibrance = v);
    slider(ui, editor, id, color, "Shadow tint", c.shadow_tint_amount, 0.0..=1.0, 0.0, percent, |c, v| c.grade.creative.shadow_tint_amount = v);
    hue_bar(ui, c.shadow_tint_hue);
    slider(ui, editor, id, color, "Shadow tint colour", c.shadow_tint_hue, 0.0..=360.0, 0.0, degrees, |c, v| c.grade.creative.shadow_tint_hue = v);
    slider(ui, editor, id, color, "Highlight tint", c.highlight_tint_amount, 0.0..=1.0, 0.0, percent, |c, v| c.grade.creative.highlight_tint_amount = v);
    hue_bar(ui, c.highlight_tint_hue);
    slider(ui, editor, id, color, "Highlight tint colour", c.highlight_tint_hue, 0.0..=360.0, 0.0, degrees, |c, v| c.grade.creative.highlight_tint_hue = v);
    slider(ui, editor, id, color, "Tint balance", c.tint_balance, -1.0..=1.0, 0.0, push, |c, v| c.grade.creative.tint_balance = v);
}

/// A thin strip of the tint's colour, so the hue's number has something to look at.
fn hue_bar(ui: &mut egui::Ui, hue: f64) {
    let [r, g, b] = editor_core::color::hue_color(hue).map(|v| (v * 255.0).round() as u8);
    let (rect, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 4.0), egui::Sense::hover());
    ui.painter().rect_filled(rect, 2.0, egui::Color32::from_rgb(r, g, b));
}

/// A grade section's switch: off keeps its settings but doesn't draw them (Lumetri's per-section tick).
pub(super) fn section_switch(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, section: GradeSection, name: &str) {
    let mut on = color.grade.is_on(section);
    let r = ui.checkbox(&mut on, format!("{name} on"));
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, format!("{name} on")));
    if r.on_hover_text(format!("Turns {} off without losing its settings", name.to_lowercase())).changed() {
        let mut next = color.clone();
        next.grade.off.retain(|s| *s != section);
        if !on { next.grade.off.push(section); }
        commit(editor, id, &format!("Turn {} {}", name.to_lowercase(), if on { "on" } else { "off" }), &next);
    }
}

// MARK: Shared pieces

/// Gives the clip a new colour as one undo step, or as part of the drag going on.
pub(super) fn commit(editor: &mut Editor, id: Id, name: &str, color: &ColorAdjustment) {
    if editor.is_dragging() {
        if let Err(e) = editor.drag_update(|p| set_color(p, id, color)) { editor.show_message(e.to_string()); }
    } else {
        editor.edit(name, |p| set_color(p, id, color));
    }
}

/// Starts and ends the drag of a control (one undo step for the whole drag) around `change`, which makes the
/// change itself when the control moved.
pub(super) fn dragging(editor: &mut Editor, r: &Response, name: &str, change: impl FnOnce(&mut Editor)) {
    if r.drag_started() { editor.pause(); editor.begin_drag(); }
    change(editor);
    if r.drag_stopped() { editor.end_drag(name); }
}

pub(super) fn percent(v: f64) -> String { format!("{:.0}%", v * 100.0) }

/// One value: its name, its number in blue (drag it or double-click to type), a reset, and a slider under it.
#[allow(clippy::too_many_arguments)]
pub(super) fn slider(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, name: &str, value: f64,
    range: std::ops::RangeInclusive<f64>, default: f64, show: impl Fn(f64) -> String + Copy, set: impl Fn(&mut ColorAdjustment, f64) + Copy) {
    let mut typed = value;
    let mut slid = value;
    let mut reset = false;
    let number = ui.horizontal(|ui| {
        ui.label(name);
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let changed = (value - default).abs() > 1e-9;
            let r = ui.add_enabled(changed, egui::Button::new(RichText::new(icons::RESET).size(13.0)).frame_when_inactive(false).min_size(egui::vec2(24.0, 22.0)));
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, changed, format!("Reset {name}")));
            reset = r.on_hover_text(format!("Reset {name}")).clicked();
            ui.scope(|ui| {
                let s = ui.style_mut();
                s.drag_value_text_style = egui::TextStyle::Monospace;
                s.visuals.override_text_color = Some(theme::ACCENT);
                s.visuals.widgets.inactive.weak_bg_fill = egui::Color32::TRANSPARENT;
                s.visuals.widgets.inactive.bg_stroke = egui::Stroke::NONE;
                let r = ui.add(egui::DragValue::new(&mut typed).range(range.clone()).custom_formatter(move |v, _| show(v))
                    .speed((range.end() - range.start()) / 400.0));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, name));
                r
            }).inner
        }).inner
    }).inner;
    let bar = super::widgets::slider(ui, true, &mut slid, range.clone());
    bar.widget_info(|| egui::WidgetInfo::slider(true, slid, name));
    let write = |editor: &mut Editor, v: f64| {
        let mut next = color.clone();
        set(&mut next, v);
        commit(editor, id, name, &next);
    };
    if reset { write(editor, default); }
    for (r, v) in [(&number, typed), (&bar, slid)] {
        dragging(editor, r, name, |editor| if r.changed() { write(editor, v) });
    }
    ui.add_space(2.0);
}

/// A card with a title that folds it open and shut; remembered while the app runs.
pub(super) fn fold(ui: &mut egui::Ui, title: &str, open_at_first: bool, body: impl FnOnce(&mut egui::Ui)) {
    let id = ui.make_persistent_id(("color-fold", title));
    let open = ui.data(|d| d.get_temp::<bool>(id)).unwrap_or(open_at_first);
    widgets::card().inner_margin(egui::Margin { left: 10, right: 10, top: 2, bottom: if open { 8 } else { 2 } }).show(ui, |ui| {
        ui.set_width(ui.available_width());
        let caption = format!("{}  {title}", if open { icons::DOWN } else { icons::RIGHT });
        let head = ui.add(egui::Button::new(RichText::new(caption).font(theme::bold(13.0)).color(egui::Color32::WHITE))
            .frame_when_inactive(false).min_size(egui::vec2(ui.available_width(), 28.0)));
        head.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, title));
        if head.clicked() { ui.data_mut(|d| d.insert_temp(id, !open)); }
        if open {
            ui.painter().hline(ui.max_rect().x_range(), head.rect.max.y + 2.0, egui::Stroke::new(1.0_f32, theme::LINE));
            ui.add_space(6.0);
            body(ui);
        }
    });
    ui.add_space(6.0);
}

pub(super) fn hint(ui: &mut egui::Ui, text: &str) {
    ui.add(egui::Label::new(RichText::new(text).color(theme::TEXT_DIM).size(12.0)).wrap());
}

/// A row of choices as small buttons, the chosen one lit.
pub(super) fn choices<T: Copy + PartialEq>(ui: &mut egui::Ui, current: &mut T, options: &[(T, &str)], label: &str) {
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing.x = 4.0;
        for (value, name) in options {
            let on = *current == *value;
            let text = RichText::new(*name).size(12.5).color(if on { theme::ACCENT } else { theme::TEXT });
            let r = ui.add(egui::Button::new(text).selected(on).min_size(egui::vec2(0.0, 26.0)));
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("{label}: {name}")));
            if r.clicked() { *current = *value; }
        }
    });
}
