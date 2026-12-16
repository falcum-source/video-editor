//! The curve editor: how a value goes from one keyframe to the next, as Premiere and After Effects let you shape it
//! (the iPad's "Curve" menu in KeyframeControls.swift). The curve button beside a value's ◀ ◆ ▶ opens it for the
//! keyframe at or before the playhead. It shows the curve from 0 to 1 (across: the share of the time between the two
//! keyframes; up: the share of the way to the next value) with its two Bézier handles to drag, the named curves as
//! buttons, the handles' numbers to type, and a dot running along the curve to show how it moves.
//!
//! The handles' x stays inside 0…1 (time never runs back); their y may go past 0…1, to −1…2, so a value can overshoot
//! and come back (the core's `Easing::from_control_points` keeps them there). Each drag is one undo step.

use super::keyframes::{self, Target};
use super::{theme, widgets};
use crate::editor::looks::{self, Keyframe};
use crate::editor::Editor;
use editor_core::easing::ControlPoints;
use editor_core::{Clip, Easing, Time};
use egui::{pos2, vec2, Color32, Id, Pos2, Rect, RichText, Sense, Stroke};

/// The popup's id for one value of one clip.
pub fn popup_id(clip: &Clip, target: Target) -> Id { Id::new(("curve-editor", clip.id, target)) }

/// Opens the curve editor of a value (it shows under its curve button from the next frame).
pub fn open(ctx: &egui::Context, clip: &Clip, target: Target) { egui::Popup::open_id(ctx, popup_id(clip, target)); }

/// Which keyframe's curve is shaped: the last one at or before the playhead (the first when the playhead is before
/// them all), but never the last of two or more, whose curve leads nowhere.
pub fn segment(editor: &Editor, clip: &Clip, keys: &[Keyframe]) -> Option<usize> {
    if keys.is_empty() { return None; }
    let now = editor.project().settings.frame_rate.snap(editor.playhead());
    let source = clip.source_time(now) + looks::tolerance(editor.project(), clip);
    let at_or_before = keys.partition_point(|k| k.time < source);
    Some(at_or_before.saturating_sub(1).min(keys.len().saturating_sub(2)))
}

/// The curve button: a small S-curve. Lit while its editor is open.
pub fn button(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, target: Target, name: &str, size: f32) {
    let keys = target.keys(clip);
    let enabled = !keys.is_empty();
    let id = popup_id(clip, target);
    let open = egui::Popup::is_id_open(ui.ctx(), id);
    let (rect, r) = ui.allocate_exact_size(vec2(size, size), if enabled { Sense::click() } else { Sense::hover() });
    if open || (enabled && r.hovered()) { ui.painter().rect_filled(rect, theme::RADIUS, if open { theme::ACCENT_DIM } else { theme::HOVER }); }
    let colour = if !enabled { theme::TEXT_DIM.gamma_multiply(0.5) } else if open || r.hovered() { theme::ACCENT } else { *theme::TEXT_DIM };
    let glyph = rect.shrink(size * 0.25);
    let points: Vec<Pos2> = (0..=12).map(|i| {
        let x = i as f64 / 12.0;
        pos2(glyph.left() + glyph.width() * x as f32, glyph.bottom() - glyph.height() * Easing::EaseInOut.progress(x) as f32)
    }).collect();
    ui.painter().add(egui::Shape::line(points, Stroke::new(1.4_f32, colour)));
    let label = format!("{name} curve");
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, enabled, open, &label));
    let r = if enabled { r.on_hover_text(format!("Shape how {name} goes to the next keyframe")) }
        else { r.on_hover_text("Add keyframes first to shape the curve between them") };
    if enabled && super::demo_scene::open_curve_editor(target) { egui::Popup::open_id(ui.ctx(), id); }
    egui::Popup::from_toggle_button_response(&r)
        .id(id)
        .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
        .align(egui::RectAlign::BOTTOM_START)
        .show(|ui| panel(ui, editor, clip, target, name, &keys));
}

/// The open editor.
fn panel(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, target: Target, name: &str, keys: &[Keyframe]) {
    ui.set_width(GRAPH.x);
    ui.horizontal(|ui| {
        ui.label(RichText::new("Curve").font(theme::bold(theme::TEXT_SIZE + 0.5)));
        ui.label(RichText::new(name).color(theme::TEXT_DIM));
    });
    let Some(i) = segment(editor, clip, keys) else {
        ui.label(RichText::new("Add a keyframe first.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        return;
    };
    let key = keys[i];
    let rate = editor.project().settings.frame_rate;
    let Some(at) = looks::key_position(&key, clip).map(|t| rate.snap(t)) else {
        ui.label(RichText::new("This keyframe is trimmed out of the clip; its curve can't be changed here.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        return;
    };
    let next = keys.get(i + 1).and_then(|k| looks::key_position(k, clip));
    let words = match next {
        Some(b) => format!("Keyframe {} to {}:  {} to {}", i + 1, i + 2, crate::ui::widgets::time_text(rate, at), crate::ui::widgets::time_text(rate, rate.snap(b))),
        None => format!("Keyframe {} at {}: add another keyframe after it to see the curve play", i + 1, crate::ui::widgets::time_text(rate, at)),
    };
    ui.add(egui::Label::new(RichText::new(words).color(theme::TEXT_DIM).size(theme::SMALL_SIZE)).wrap());
    ui.add_space(2.0);

    let easing = key.easing;
    let change = |easing: Easing| keyframes::easing_change(target, clip.id, at, easing);

    // The named curves.
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = vec2(3.0, 3.0);
        for preset in Easing::PRESETS {
            let on = easing == preset;
            let b = ui.add(egui::Button::selectable(on, RichText::new(short_title(preset)).size(theme::SMALL_SIZE))
                .min_size(vec2(0.0, theme::CONTROL)));
            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, preset.title()));
            if b.on_hover_text(preset.title()).clicked() && !on {
                editor.pause();
                editor.edit("Keyframe curve", change(preset));
            }
        }
        if easing.is_custom() {
            ui.label(RichText::new("Custom").color(theme::ACCENT).size(theme::SMALL_SIZE));
        }
    });
    ui.add_space(4.0);

    graph(ui, editor, clip, target, easing, at);
    ui.add_space(4.0);

    // The handles' numbers.
    let p = easing.control_points().unwrap_or(LINEAR);
    let mut q = p;
    egui::Grid::new(("curve-numbers", clip.id, target)).num_columns(5).spacing(vec2(6.0, 3.0)).show(ui, |ui| {
        for (row, (x, y)) in [("Handle 1", (&mut q.x1, &mut q.y1)), ("Handle 2", (&mut q.x2, &mut q.y2))] {
            ui.label(RichText::new(row).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            for (axis, v, range) in [("x", x, 0.0..=1.0), ("y", y, -1.0..=2.0)] {
                ui.label(RichText::new(axis).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
                let before = *v;
                let r = ui.add(egui::DragValue::new(v).range(range).speed(0.005).fixed_decimals(2));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, format!("{row} {axis}")));
                let changed = *v != before;
                handle_drag(editor, &r, changed, change(Easing::from_control_points(q_after(p, row, axis, *v))));
            }
            ui.end_row();
        }
    });
    ui.add_space(2.0);
    ui.horizontal(|ui| {
        let others = keys.len().saturating_sub(1);
        if widgets::plain_button(ui, "Use on every keyframe", "Give every keyframe of this value this curve", others > 0).clicked() {
            let id = clip.id;
            let times: Vec<Time> = keys.iter().filter_map(|k| looks::key_position(k, clip)).map(|t| rate.snap(t)).collect();
            editor.pause();
            editor.edit("Curve on every keyframe", |p| {
                for t in times { keyframes::easing_change(target, id, t, easing)(p)?; }
                Ok(())
            });
        }
    });
}

/// The handles with one number changed.
fn q_after(mut p: ControlPoints, row: &str, axis: &str, v: f64) -> ControlPoints {
    match (row, axis) {
        ("Handle 1", "x") => p.x1 = v,
        ("Handle 1", _) => p.y1 = v,
        (_, "x") => p.x2 = v,
        _ => p.y2 = v,
    }
    p
}

const LINEAR: ControlPoints = ControlPoints { x1: 0.0, y1: 0.0, x2: 1.0, y2: 1.0 };
/// The curve's square, with room around it for handles that overshoot.
const GRAPH: egui::Vec2 = vec2(300.0, 230.0);

fn short_title(e: Easing) -> &'static str {
    match e {
        Easing::EaseInOut => "Ease in-out",
        _ => e.title(),
    }
}

/// A number dragged or typed: a drag is one undo step, a typed number one too.
fn handle_drag(editor: &mut Editor, r: &egui::Response, changed: bool, change: impl FnOnce(&mut editor_core::Project) -> Result<(), editor_core::EditError>) {
    if r.drag_started() { editor.pause(); editor.begin_drag(); }
    if changed {
        if editor.is_dragging() { let _ = editor.drag_update(change); } else { editor.edit("Keyframe curve", change); }
    }
    if r.drag_stopped() { editor.end_drag("Keyframe curve"); }
}

/// Where the curve's 0…1 square sits, and how far up and down the view goes.
#[derive(Clone, Copy)]
struct View { square: Rect, low: f64, high: f64 }

impl View {
    fn screen(&self, x: f64, y: f64) -> Pos2 {
        let s = self.square;
        pos2(s.left() + s.width() * x as f32, s.bottom() - s.height() * ((y - self.low) / (self.high - self.low)) as f32)
    }
    fn curve_at(&self, p: Pos2) -> (f64, f64) {
        let s = self.square;
        let x = ((p.x - s.left()) / s.width()) as f64;
        let y = self.low + (s.bottom() - p.y) as f64 / s.height() as f64 * (self.high - self.low);
        (x, y)
    }
}

/// The curve with its handles to drag and the running dot.
fn graph(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, target: Target, easing: Easing, at: Time) {
    let (rect, _) = ui.allocate_exact_size(vec2(GRAPH.x, GRAPH.y), Sense::hover());
    let painter = ui.painter_at(rect);
    painter.rect_filled(rect, theme::RADIUS, theme::BG);
    let id = popup_id(clip, target).with("graph");
    let p = easing.control_points().unwrap_or(LINEAR);

    // The view reaches past 0…1 to show overshoot; while a handle is dragged it stays put, so the handle stays
    // under the pointer.
    let frozen: Option<(f64, f64)> = ui.data(|d| d.get_temp(id));
    let (low, high) = frozen.unwrap_or_else(|| {
        let samples = (0..=48).map(|i| easing.progress(i as f64 / 48.0));
        let (mut low, mut high) = (-0.15_f64, 1.15_f64);
        for y in samples.chain([p.y1, p.y2]) { low = low.min(y - 0.08); high = high.max(y + 0.08); }
        (low, high)
    });
    let track = 14.0;
    let square = Rect::from_min_max(rect.min + vec2(14.0, 10.0), rect.max - vec2(14.0 + track, 10.0));
    let view = View { square, low, high };

    // Grid: quarters across, and the 0 and 1 lines up.
    for i in 1..4 {
        let x = square.left() + square.width() * i as f32 / 4.0;
        painter.vline(x, square.y_range(), Stroke::new(1.0_f32, theme::LINE.gamma_multiply(0.6)));
    }
    for y in [0.0, 1.0] {
        let sy = view.screen(0.0, y).y;
        painter.hline(square.x_range(), sy, Stroke::new(1.0_f32, theme::LINE));
    }
    painter.text(view.screen(0.0, 1.0) + vec2(2.0, -2.0), egui::Align2::LEFT_BOTTOM, "next value", egui::FontId::proportional(9.5), *theme::TEXT_DIM);
    painter.text(view.screen(1.0, 0.0) + vec2(-2.0, 2.0), egui::Align2::RIGHT_TOP, "time", egui::FontId::proportional(9.5), *theme::TEXT_DIM);
    // Linear, faintly, to compare with.
    painter.line_segment([view.screen(0.0, 0.0), view.screen(1.0, 1.0)], Stroke::new(1.0_f32, theme::LINE));

    // The curve.
    let curve: Vec<Pos2> = if easing == Easing::Hold {
        vec![view.screen(0.0, 0.0), view.screen(1.0, 0.0), view.screen(1.0, 1.0)]
    } else {
        (0..=96).map(|i| { let x = i as f64 / 96.0; view.screen(x, easing.progress(x)) }).collect()
    };
    painter.add(egui::Shape::line(curve, Stroke::new(2.0_f32, theme::ACCENT)));

    // The handles: lines from the curve's ends, a dot to drag at each end of them.
    let ends = [view.screen(0.0, 0.0), view.screen(1.0, 1.0)];
    let handles = [(p.x1, p.y1), (p.x2, p.y2)];
    let held = easing == Easing::Hold;
    let mut dragging = false;
    for (n, (hx, hy)) in handles.into_iter().enumerate() {
        let at_screen = view.screen(hx, hy);
        let r = ui.interact(Rect::from_center_size(at_screen, vec2(18.0, 18.0)), id.with(n), Sense::drag());
        let r = r.on_hover_cursor(egui::CursorIcon::Grab);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, format!("Curve handle {}", n + 1)));
        let hot = r.hovered() || r.dragged();
        let colour = if held { *theme::TEXT_DIM } else if hot { theme::ACCENT_FILL } else { theme::AMBER };
        painter.line_segment([ends[n], at_screen], Stroke::new(1.2_f32, colour.gamma_multiply(0.8)));
        painter.circle(at_screen, if hot { 6.0 } else { 5.0 }, colour, Stroke::new(1.0_f32, Color32::from_black_alpha(200)));
        if r.drag_started() {
            editor.pause();
            editor.begin_drag();
            ui.data_mut(|d| d.insert_temp(id, (low, high)));
        }
        if r.dragged() {
            dragging = true;
            if let Some(pointer) = r.interact_pointer_pos() {
                let (x, y) = view.curve_at(pointer);
                let mut q = p;
                if n == 0 { q.x1 = x; q.y1 = y; } else { q.x2 = x; q.y2 = y; }
                let _ = editor.drag_update(keyframes::easing_change(target, clip.id, at, Easing::from_control_points(q)));
            }
        }
        if r.drag_stopped() {
            editor.end_drag("Keyframe curve");
            ui.data_mut(|d| d.remove::<(f64, f64)>(id));
        }
    }
    painter.circle_filled(ends[0], 3.0, theme::TEXT);
    painter.circle_filled(ends[1], 3.0, theme::TEXT);

    // A dot running along the curve, and on the right the value it gives, going up as it would on screen.
    let time = ui.input(|i| i.time);
    let x = ((time % 2.2) / 1.6).min(1.0);
    let y = if x >= 1.0 { 1.0 } else { easing.progress(x) };
    let dot = view.screen(x, y);
    painter.circle(dot, 4.5, theme::TEXT, Stroke::new(1.5_f32, theme::ACCENT));
    let bar = Rect::from_min_max(pos2(square.right() + 6.0, square.top()), pos2(rect.right() - 4.0, square.bottom()));
    painter.vline(bar.center().x, bar.y_range(), Stroke::new(2.0_f32, theme::LINE));
    painter.circle(pos2(bar.center().x, dot.y), 4.0, theme::ACCENT, Stroke::NONE);
    if !dragging { ui.ctx().request_repaint(); }
}
