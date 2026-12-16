//! A value's graph under its row in Effect Controls, as Premiere's: the value across the whole clip as it plays (the
//! core's `graph_samples`), its keyframes drawn by their interpolation, and the Bézier handles of their curves. Drag a
//! keyframe up or down to change its value and left or right to move it (on frames, never past its neighbours; hold
//! Shift to keep its time). Drag a handle to shape the curve: how fast it leaves or reaches the keyframe and how far
//! that reaches (Ctrl or Alt breaks it from the other side). Right-click a keyframe for its interpolation (Linear,
//! Bezier, Auto Bezier, Continuous Bezier, Hold, Ease In, Ease Out, Easy Ease); click one to put the playhead on it,
//! double-click to open its curve. Click elsewhere to move the playhead. "Speed" shows how fast the value changes
//! instead. Each drag is one undo step.

use super::keyframes::{self, KeyShape, Target};
use super::theme;
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::keyframe_graph::{KeyframeHandleSide, KeyframeInterpolation};
use editor_core::{Clip, EditError, Easing, Id as ClipId, Project, Time, TimeRange};
use egui::{pos2, vec2, Color32, Id, Pos2, Rect, RichText, Sense, Stroke};

const HEIGHT: f32 = 104.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
enum Mode { #[default] Value, Speed }

/// What the graph of one value keeps between frames.
#[derive(Clone, Copy, Debug, Default)]
struct State {
    open: bool,
    mode: Mode,
    /// While a keyframe is dragged: its index, its time and value when the drag began, and the view then.
    drag: Option<Drag>,
}

#[derive(Clone, Copy, Debug)]
struct Drag {
    index: usize,
    /// The keyframe's timeline time and value when the drag began.
    from: Time,
    value: f64,
    /// The view then.
    low: f64,
    high: f64,
    /// A handle being dragged, or None for the keyframe.
    side: Option<KeyframeHandleSide>,
    /// The value under the pointer when the drag began.
    grabbed: f64,
}

fn state_id(clip: &Clip, target: Target) -> Id { Id::new(("value-graph", clip.id, target)) }

fn state(ctx: &egui::Context, clip: &Clip, target: Target) -> State {
    ctx.data(|d| d.get_temp::<State>(state_id(clip, target))).unwrap_or_else(|| State {
        open: super::demo_scene::graphs_open() && !target.keys(clip).is_empty(), ..Default::default()
    })
}

fn put(ctx: &egui::Context, clip: &Clip, target: Target, s: State) { ctx.data_mut(|d| d.insert_temp(state_id(clip, target), s)); }

/// The graph button beside the keyframe controls: shows or hides the graph.
pub fn toggle(ui: &mut egui::Ui, clip: &Clip, target: Target, name: &str, size: f32) {
    let mut s = state(ui.ctx(), clip, target);
    let (rect, r) = ui.allocate_exact_size(vec2(size, size), Sense::click());
    if s.open || r.hovered() { ui.painter().rect_filled(rect, theme::RADIUS, if s.open { theme::ACCENT_DIM } else { theme::HOVER }); }
    let colour = if s.open || r.hovered() { theme::ACCENT } else { *theme::TEXT_DIM };
    // A small graph: two axes and a line with a corner.
    let g = rect.shrink(size * 0.24);
    let stroke = Stroke::new(1.3_f32, colour);
    ui.painter().add(egui::Shape::line(vec![g.left_top(), g.left_bottom(), g.right_bottom()], stroke));
    ui.painter().add(egui::Shape::line(vec![pos2(g.left() + 2.0, g.bottom() - 2.0), pos2(g.center().x, g.top() + 3.0), pos2(g.right(), g.center().y)], stroke));
    let label = format!("{name} graph");
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, s.open, &label));
    let r = r.on_hover_text(if s.open { format!("Hide the {name} graph") } else { format!("Show {name} over the clip as a graph") });
    if r.clicked() {
        s.open = !s.open;
        put(ui.ctx(), clip, target, s);
    }
}

/// The graph, when it is open. `show` writes a value as the row shows it (in the model's units).
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, target: Target, name: &str, show: impl Fn(f64) -> String) {
    let mut s = state(ui.ctx(), clip, target);
    if !s.open { return; }
    let keys = target.keys(clip);
    let (min, max) = target.range(clip);
    let rate = editor.project().settings.frame_rate;

    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = 2.0;
        for (mode, words, tip) in [(Mode::Value, "Value", "The value over the clip"), (Mode::Speed, "Speed", "How fast the value changes, per second")] {
            let on = s.mode == mode;
            let b = ui.add(egui::Button::selectable(on, RichText::new(words).size(theme::SMALL_SIZE)).min_size(vec2(0.0, 18.0)));
            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("{name} graph: {words}")));
            if b.on_hover_text(tip).clicked() { s.mode = mode; }
        }
        // Copy this value's keyframes (with their curves) and paste them at the playhead, here or on another value.
        let board_id = Id::new("keyframe-clipboard");
        let board: Option<crate::editor::looks::KeyframeClipboard> = ui.ctx().data(|d| d.get_temp(board_id));
        let times: Vec<Time> = keys.iter().filter_map(|k| looks::key_position(k, clip)).collect();
        let copy = ui.add_enabled(!times.is_empty(), egui::Button::new(RichText::new("Copy").size(theme::SMALL_SIZE)).min_size(vec2(0.0, 18.0)));
        copy.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, !times.is_empty(), format!("Copy {name} keyframes")));
        if copy.on_hover_text("Copy this value's keyframes").clicked() {
            if let Ok(b) = editor.project().copy_keyframes(&target.property(), clip.id, &times) { ui.ctx().data_mut(|d| d.insert_temp(board_id, b)); }
        }
        let can_paste = board.as_ref().is_some_and(|b| !b.is_empty());
        let paste = ui.add_enabled(can_paste, egui::Button::new(RichText::new("Paste").size(theme::SMALL_SIZE)).min_size(vec2(0.0, 18.0)));
        paste.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, can_paste, format!("Paste keyframes onto {name}")));
        if paste.on_hover_text("Paste the copied keyframes at the playhead").clicked() {
            if let Some(b) = board {
                let at = editor.playhead();
                editor.edit("Paste keyframes", |p| p.paste_keyframes(&b, &target.property(), clip.id, at).map(|_| ()));
            }
        }
        if keys.is_empty() {
            ui.label(RichText::new("Not animated yet: add a keyframe").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        }
    });

    let (rect, background) = ui.allocate_exact_size(vec2(ui.available_width(), HEIGHT), Sense::click());
    let painter = ui.painter_at(rect);
    painter.rect_filled(rect, 0, theme::BG);
    let plot = rect.shrink2(vec2(8.0, 10.0));
    let span = (clip.end() - clip.start).0.max(1) as f64;
    let x_of = |t: Time| plot.left() + plot.width() * ((t - clip.start).0 as f64 / span) as f32;
    let t_of = |x: f32| clip.start + Time((((x - plot.left()) / plot.width()) as f64 * span).round() as i64);

    // The curve as it plays (with the keyframes' Bézier handles), one sample every two pixels plus every keyframe.
    let property = target.property();
    let columns = ((plot.width() / 2.0) as usize).max(2);
    let graph = editor.project().graph_samples(&property, clip.id, TimeRange::new(clip.start, clip.end() - clip.start), columns).ok();
    let samples: Vec<(Time, f64)> = match (&graph, s.mode) {
        (Some(g), Mode::Value) => g.samples.iter().map(|x| (x.time, x.value)).collect(),
        (Some(g), Mode::Speed) => g.samples.iter().map(|x| (x.time, x.speed)).collect(),
        (None, _) => vec![(clip.start, target.plain_value(clip)), (clip.end(), target.plain_value(clip))],
    };
    let along_path = graph.as_ref().is_some_and(|g| g.shows_path_distance);

    // How far up and down: the curve and its handles, with room. It stays put while something is dragged.
    let (low, high) = match s.drag {
        Some(d) => (d.low, d.high),
        None => {
            let (mut low, mut high) = match (&graph, s.mode) {
                (Some(g), Mode::Value) => g.value_bounds,
                (Some(g), Mode::Speed) => g.speed_bounds,
                (None, _) => (target.plain_value(clip), target.plain_value(clip)),
            };
            if s.mode == Mode::Speed { low = low.min(0.0); high = high.max(0.0); }
            if !low.is_finite() || !high.is_finite() { low = 0.0; high = 1.0; }
            let pad = ((high - low) * 0.12).max((max - min).abs().min(1.0) * 0.05).max(1e-6);
            (low - pad, high + pad)
        }
    };
    let y_of = |v: f64| plot.bottom() - plot.height() * ((v - low) / (high - low)) as f32;
    let v_of = |y: f32| low + (plot.bottom() - y) as f64 / plot.height() as f64 * (high - low);

    // Grid and labels: the top and bottom values, and zero speed.
    painter.hline(plot.x_range(), plot.top(), Stroke::new(1.0_f32, theme::LINE.gamma_multiply(0.6)));
    painter.hline(plot.x_range(), plot.bottom(), Stroke::new(1.0_f32, theme::LINE.gamma_multiply(0.6)));
    if s.mode == Mode::Speed { painter.hline(plot.x_range(), y_of(0.0), Stroke::new(1.0_f32, theme::LINE)); }
    let words = |v: f64| match (s.mode, along_path) {
        (Mode::Value, false) => show(v),
        (Mode::Value, true) => format!("{v:.2} along the path"),
        (Mode::Speed, _) => format!("{}/s", if along_path { format!("{v:.2}") } else { show(v) }),
    };
    let font = egui::FontId::proportional(9.5);
    painter.text(pos2(rect.left() + 3.0, rect.top() + 1.0), egui::Align2::LEFT_TOP, words(high), font.clone(), *theme::TEXT_DIM);
    painter.text(pos2(rect.left() + 3.0, rect.bottom() - 1.0), egui::Align2::LEFT_BOTTOM, words(low), font.clone(), *theme::TEXT_DIM);

    let line = Stroke::new(1.6_f32, theme::ACCENT);
    let points: Vec<Pos2> = samples.iter().filter(|(_, v)| v.is_finite())
        .map(|(t, v)| pos2(x_of(*t), y_of(*v).clamp(plot.top() - 8.0, plot.bottom() + 8.0))).collect();
    if points.len() > 1 { painter.add(egui::Shape::line(points, line)); }

    // The playhead.
    let now = rate.snap(editor.playhead());
    if clip.start <= now && now <= clip.end() {
        painter.vline(x_of(now), rect.y_range(), Stroke::new(1.0_f32, theme::PLAYHEAD));
    }

    let id = state_id(clip, target);
    let mut over_key = false;
    let graph_keys = graph.as_ref().map(|g| g.keyframes.clone()).unwrap_or_default();
    let speed_at = |t: Time| samples.iter().min_by_key(|(x, _)| (x.0 - t.0).abs()).map_or(0.0, |s| s.1);
    let break_handles = ui.input(|i| i.modifiers.command || i.modifiers.alt);

    // The handles first (value graph only), so a keyframe on top of its handle is still the keyframe.
    if s.mode == Mode::Value {
        for (i, key) in graph_keys.iter().enumerate() {
            let centre = pos2(x_of(key.time), y_of(key.value));
            for (side, handle) in [(KeyframeHandleSide::Incoming, key.in_handle), (KeyframeHandleSide::Outgoing, key.out_handle)] {
                let Some(h) = handle else { continue };
                let end = pos2(x_of(h.time), y_of(h.value).clamp(plot.top() - 6.0, plot.bottom() + 6.0));
                let r = ui.interact(Rect::from_center_size(end, vec2(12.0, 12.0)), id.with(("handle", i, side == KeyframeHandleSide::Incoming)), Sense::drag())
                    .on_hover_cursor(egui::CursorIcon::Grab);
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, format!("{name} keyframe {} handle", i + 1)));
                let hot = r.hovered() || r.dragged();
                painter.line_segment([centre, end], Stroke::new(1.0_f32, theme::AMBER.gamma_multiply(0.8)));
                painter.circle(end, if hot { 4.5 } else { 3.5 }, if hot { theme::ACCENT_FILL } else { theme::AMBER }, Stroke::new(1.0_f32, Color32::from_black_alpha(200)));
                if r.drag_started() {
                    editor.pause();
                    editor.begin_drag();
                    s.drag = Some(Drag { index: i, from: key.time, value: key.value, low, high, side: Some(side), grabbed: 0.0 });
                }
                if let (true, Some(d)) = (r.dragged(), s.drag.filter(|d| d.index == i && d.side == Some(side))) {
                    if let Some(p) = r.interact_pointer_pos() {
                        let (t, v) = (t_of(p.x), v_of(p.y));
                        let property = property.clone();
                        let _ = editor.drag_update(move |pr| pr.set_keyframe_handle_to(&property, clip.id, d.from, side, t, v, break_handles));
                    }
                }
                if r.drag_stopped() { editor.end_drag("Keyframe handle"); s.drag = None; }
            }
        }
    }

    // The keyframes: drag to move (time and value), click to go to one, double-click for its curve, right-click for
    // how it goes on.
    for (i, key) in graph_keys.iter().enumerate() {
        let at = key.time;
        let y = match s.mode { Mode::Value => y_of(key.value), Mode::Speed => y_of(speed_at(at)) };
        let centre = pos2(x_of(at), y.clamp(plot.top(), plot.bottom()));
        let r = ui.interact(Rect::from_center_size(centre, vec2(16.0, 16.0)), id.with(("key", i)), Sense::click_and_drag());
        let r = r.on_hover_cursor(egui::CursorIcon::Grab);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true,
            format!("{name} keyframe {} at {}, {}", i + 1, crate::ui::widgets::time_text(rate, at), words(key.value))));
        over_key |= r.hovered();
        let active = r.hovered() || r.dragged() || s.drag.is_some_and(|d| d.index == i && d.side.is_none());
        let fill = if active { theme::ACCENT_FILL } else { theme::ACCENT };
        let shape = match key.interpolation {
            Some(KeyframeInterpolation::Hold) => KeyShape::Hold,
            Some(KeyframeInterpolation::EaseIn | KeyframeInterpolation::EaseOut | KeyframeInterpolation::EasyEase) => KeyShape::Eased,
            Some(KeyframeInterpolation::Bezier | KeyframeInterpolation::AutoBezier | KeyframeInterpolation::ContinuousBezier) => KeyShape::Custom,
            _ => KeyShape::Linear,
        };
        keyframes::paint_key(&painter, centre, if active { 6.5 } else { 5.5 }, shape, fill, Stroke::new(1.0_f32, Color32::from_black_alpha(200)));
        if r.double_clicked() {
            editor.pause();
            editor.seek(at);
            super::curve_editor::open(ui.ctx(), clip, target);
        } else if r.clicked() {
            editor.pause();
            editor.seek(at);
        }
        r.context_menu(|ui| {
            ui.set_min_width(170.0);
            ui.label(RichText::new("Temporal interpolation").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            for kind in KeyframeInterpolation::ALL {
                let on = key.interpolation == Some(kind);
                if ui.button(format!("{}  {}", if on { super::icons::CHECK } else { "    " }, kind.title())).clicked() {
                    let property = property.clone();
                    editor.edit("Keyframe interpolation", move |p| p.set_keyframe_interpolation(kind, &property, clip.id, &[at]));
                    ui.close();
                }
            }
        });
        if r.drag_started() {
            editor.pause();
            editor.begin_drag();
            let grabbed = r.interact_pointer_pos().map_or(0.0, |p| v_of(p.y));
            s.drag = Some(Drag { index: i, from: at, value: key.value, low, high, side: None, grabbed });
        }
        if let (true, Some(d)) = (r.dragged(), s.drag.filter(|d| d.index == i && d.side.is_none())) {
            if let Some(pointer) = r.interact_pointer_pos() {
                let shift = ui.input(|i| i.modifiers.shift);
                // On frames; the core keeps it inside the clip and between its neighbours (a step it refuses isn't taken).
                let offset = if shift { Time::ZERO } else { rate.snap(t_of(pointer.x)) - d.from };
                let delta = match s.mode { Mode::Value if !along_path => v_of(pointer.y) - d.grabbed, _ => 0.0 };
                let property = property.clone();
                let _ = editor.drag_update(move |p| p.move_keyframes(&property, clip.id, &[d.from], offset, delta).map(|_| ()));
                painter.text(centre + vec2(8.0, -8.0), egui::Align2::LEFT_BOTTOM,
                    format!("{}  {}", crate::ui::widgets::time_text(rate, d.from + offset), words((d.value + delta).max(min).min(max))), font.clone(), *theme::TEXT);
            }
        }
        if r.drag_stopped() {
            editor.end_drag("Move keyframe");
            s.drag = None;
        }
    }

    // A click elsewhere puts the playhead there.
    if background.clicked() && !over_key {
        if let Some(p) = background.interact_pointer_pos() {
            editor.pause();
            editor.seek(rate.snap(t_of(p.x)).clamped(clip.start, clip.end()));
        }
    }
    let background = background.on_hover_text("Drag a keyframe: up and down for its value, sideways for its time (Shift keeps the time). \
        Drag a handle to shape the curve (Ctrl breaks it from the other side). Right-click a keyframe for its interpolation; double-click for its curve.");
    background.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, format!("{name} graph")));
    put(ui.ctx(), clip, target, s);
    ui.add_space(4.0);
}

/// A keyframe moved to another timeline time and value, keeping its easing: put at the new time, then taken from
/// the old one (in that order, so an effect setting never runs out of keyframes on the way).
pub fn move_key(target: Target, clip_id: ClipId, from: Time, to: Time, value: f64, easing: Easing) -> impl FnOnce(&mut Project) -> Result<(), EditError> {
    move |p| {
        match target {
            Target::Property(prop) => {
                looks::set_keyframe(p, prop, clip_id, to, value, easing)?;
                if to != from { looks::remove_keyframe(p, prop, clip_id, from)?; }
            }
            Target::Effect { effect, key } => {
                looks::set_effect_parameter(p, key, effect, clip_id, value, Some(to))?;
                keyframes::easing_change(target, clip_id, to, easing)(p)?;
                if to != from { looks::remove_effect_keyframe(p, key, effect, clip_id, from)?; }
            }
            Target::Shape { shape, parameter } => {
                let err = |e: editor_core::GraphicError| match e { editor_core::GraphicError::Edit(x) => x, _ => EditError::NoSuchClip };
                p.set_shape_parameter(parameter, shape, clip_id, value, Some(to)).map_err(err)?;
                keyframes::easing_change(target, clip_id, to, easing)(p)?;
                if to != from { p.remove_shape_keyframe(parameter, shape, clip_id, from).map_err(err)?; }
            }
            Target::Color(c) => {
                p.set_color_value(c, value, clip_id, Some(to))?;
                keyframes::easing_change(target, clip_id, to, easing)(p)?;
                if to != from { p.remove_color_keyframe(c, clip_id, from)?; }
            }
            Target::Mask { mask, parameter } => {
                p.set_mask_keyframe(parameter, mask, clip_id, to, value, easing)?;
                if to != from { p.remove_mask_keyframe(parameter, mask, clip_id, from)?; }
            }
        }
        Ok(())
    }
}

/// The keyframes of a value with the times they are at on the timeline, for tests.
#[cfg(test)]
fn timeline_keys(clip: &Clip, target: Target) -> Vec<(Option<Time>, looks::Keyframe)> {
    target.keys(clip).into_iter().map(|k| (looks::key_position(&k, clip), k)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::editor::looks::ClipProperty;
    use editor_core::{MediaItem, MediaKind, PlaceMode, Project, TrackKind};

    fn project() -> (Project, ClipId) {
        let mut p = Project::new("Test");
        let track = p.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id;
        let item = MediaItem { id: ClipId::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mov".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        let media = item.id;
        p.media.push(item);
        let clip = p.insert(media, track, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        (p, clip)
    }

    #[test]
    fn copied_keyframes_paste_later_with_their_spacing() {
        let (mut p, id) = project();
        let s = Time::seconds;
        let rate = p.settings.frame_rate;
        let (a, b) = (rate.snap(s(1.0)), rate.snap(s(2.0)));
        looks::set_keyframe(&mut p, ClipProperty::Scale, id, a, 1.0, Easing::Linear).unwrap();
        looks::set_keyframe(&mut p, ClipProperty::Scale, id, b, 2.0, Easing::EaseIn).unwrap();
        let target = Target::Property(ClipProperty::Scale);
        let times: Vec<Time> = timeline_keys(p.clip(id).unwrap(), target).iter().filter_map(|k| k.0).collect();
        let board = p.copy_keyframes(&target.property(), id, &times).unwrap();
        p.paste_keyframes(&board, &target.property(), id, rate.snap(s(5.0))).unwrap();
        let at: Vec<Time> = timeline_keys(p.clip(id).unwrap(), target).iter().filter_map(|k| k.0).collect();
        assert_eq!(at, vec![a, b, rate.snap(s(5.0)), rate.snap(s(5.0)) + (b - a)]);
    }

    #[test]
    fn moving_a_clip_keyframe_keeps_its_easing() {
        let (mut p, id) = project();
        let s = Time::seconds;
        let rate = p.settings.frame_rate;
        looks::set_keyframe(&mut p, ClipProperty::Scale, id, rate.snap(s(1.0)), 1.0, Easing::EaseIn).unwrap();
        looks::set_keyframe(&mut p, ClipProperty::Scale, id, rate.snap(s(3.0)), 2.0, Easing::Linear).unwrap();
        move_key(Target::Property(ClipProperty::Scale), id, rate.snap(s(1.0)), rate.snap(s(2.0)), 1.5, Easing::EaseIn)(&mut p).unwrap();
        let keys = timeline_keys(p.clip(id).unwrap(), Target::Property(ClipProperty::Scale));
        assert_eq!(keys.len(), 2);
        assert_eq!(keys[0].0, Some(rate.snap(s(2.0))));
        assert_eq!((keys[0].1.value, keys[0].1.easing), (1.5, Easing::EaseIn));
        // Same time: only the value changes.
        move_key(Target::Property(ClipProperty::Scale), id, rate.snap(s(2.0)), rate.snap(s(2.0)), 0.5, Easing::EaseIn)(&mut p).unwrap();
        let keys = timeline_keys(p.clip(id).unwrap(), Target::Property(ClipProperty::Scale));
        assert_eq!((keys.len(), keys[0].1.value), (2, 0.5));
    }

    #[test]
    fn moving_an_effect_keyframe_keeps_the_animation() {
        let (mut p, id) = project();
        let s = Time::seconds;
        let rate = p.settings.frame_rate;
        let fx = looks::add_effect(&mut p, &looks::EFFECT_KINDS[1], id).unwrap();
        looks::set_effect_keyframing(&mut p, true, "radius", fx, id, rate.snap(s(1.0))).unwrap();
        let custom = Easing::CubicBezier { x1: 0.2, y1: 1.4, x2: 0.6, y2: 1.0 };
        looks::set_effect_keyframe_easing(&mut p, custom, "radius", fx, id, rate.snap(s(1.0))).unwrap();
        let target = Target::Effect { effect: fx, key: "radius" };
        // The only keyframe moved: the value stays animated, with its curve.
        move_key(target, id, rate.snap(s(1.0)), rate.snap(s(4.0)), 30.0, custom)(&mut p).unwrap();
        let keys = timeline_keys(p.clip(id).unwrap(), target);
        assert_eq!(keys.len(), 1);
        assert_eq!(keys[0].0, Some(rate.snap(s(4.0))));
        assert_eq!((keys[0].1.value, keys[0].1.easing), (30.0, custom));
    }
}
