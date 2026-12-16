//! Handles on the Program monitor, as Premiere's: the selected clip's box, to drag it (move), pull a corner or a
//! side (scale) or turn it by the round handle above it (rotate); and, while a mask is being edited (Effect
//! Controls' "Edit on monitor"), the mask's outline with its points: drag inside to move it, the square points to
//! size it, the round one to turn it, and the point on its dashed outer line for the feather.
//!
//! Moving snaps the box's edges and middle to the frame's edges and middle (hold Ctrl not to snap). Shift snaps a
//! turn to 15° steps, a scale to 5% steps, and keeps a mask's shape when a corner is pulled. A value that has
//! keyframes gets a keyframe at the playhead, as when it is typed in Effect Controls. Each drag is one undo step.

use super::theme;
use crate::editor::looks::ClipProperty;
use crate::editor::Editor;
use crate::export::plan::{placement, Affine};
use editor_core::keyframe_graph::{KeyframeHandleSide, PathPoint, SpatialInterpolation};
use editor_core::masks::{Mask, MaskParameter, MaskShape};
use editor_core::{Clip, ClipTransform, EditError, Id, MediaKind, Project, Time, TrackKind};
use egui::{pos2, vec2, Color32, Pos2, Rect, Sense, Shape, Stroke};

const SNAP: f32 = 6.0;
const HANDLE: f32 = 8.0;
const LINE: Color32 = Color32::from_rgb(235, 238, 244);
const SNAPPED: Color32 = Color32::from_rgb(230, 80, 200);

fn editing_id() -> egui::Id { egui::Id::new("program-handles-mask") }
fn drag_id() -> egui::Id { egui::Id::new("program-handles-drag") }

/// The mask being edited on the monitor, if any: (clip, mask).
pub fn editing_mask(ctx: &egui::Context) -> Option<(Id, Id)> { ctx.data(|d| d.get_temp(editing_id())).flatten() }

pub fn set_editing_mask(ctx: &egui::Context, which: Option<(Id, Id)>) { ctx.data_mut(|d| d.insert_temp(editing_id(), which)); }

/// Where the clip's picture is on screen: the frame's place on the monitor, and the clip's placement in it.
struct Geometry {
    area: Rect,
    frame: (f64, f64),
    picture: (f64, f64),
    place: Affine,
    inverse: Affine,
    transform: ClipTransform,
    pixel_scale: f64,
}

impl Geometry {
    fn of(project: &Project, clip: &Clip, t: Time, area: Rect) -> Option<Geometry> {
        let frame = (project.settings.width.max(1) as f64, project.settings.height.max(1) as f64);
        let item = project.media_item(clip.media_id)?;
        // Titles and graphics are drawn the frame's size.
        let (picture, original) = if item.width > 0 && item.height > 0 {
            ((item.width as f64, item.height as f64), if project.settings.width > 0 { item.width as f64 / project.settings.width as f64 } else { 0.0 })
        } else { (frame, 1.0) };
        let transform = crate::render::keyframes::transform_at(clip, t);
        let place = placement(picture, frame, &transform, original);
        let inverse = place.inverse()?;
        let pixel_scale = crate::render::pixel_scale(picture, frame, transform.fit, original) as f64;
        Some(Geometry { area, frame, picture, place, inverse, transform, pixel_scale })
    }

    /// A point of the picture (pixels, y down) on screen.
    fn screen(&self, (x, y): (f64, f64)) -> Pos2 {
        let (fx, fy) = self.place.apply(x, y);
        pos2(self.area.min.x + (fx / self.frame.0) as f32 * self.area.width(), self.area.min.y + (fy / self.frame.1) as f32 * self.area.height())
    }

    /// A point on screen in the picture.
    fn picture_at(&self, p: Pos2) -> (f64, f64) {
        let fx = (p.x - self.area.min.x) as f64 / self.area.width() as f64 * self.frame.0;
        let fy = (p.y - self.area.min.y) as f64 / self.area.height() as f64 * self.frame.1;
        self.inverse.apply(fx, fy)
    }

    /// Screen points per picture pixel (for handles kept a few screen points away).
    fn zoom(&self) -> f64 {
        let (a, b) = (self.screen((0.0, 0.0)), self.screen((1.0, 0.0)));
        (a.distance(b) as f64).max(1e-6)
    }
}

/// What is being dragged, and how things were when it began.
#[derive(Clone, Copy, Debug)]
enum Drag {
    Move { x: f64, y: f64, from: Pos2, bounds: Rect },
    Scale { scale: f64, centre: Pos2, distance: f32 },
    Rotate { rotation: f64, centre: Pos2, last: f32, turned: f32 },
    MaskMove { cx: f64, cy: f64, from: (f64, f64) },
    MaskSize { corner: (i8, i8), hx: f64, hy: f64 },
    MaskRotate { rotation: f64, last: f32, turned: f32 },
    MaskFeather,
    PathPoint { from: PathPoint, grabbed: Pos2 },
    Tangent,
}

/// The handles over the monitor. `area`: where the frame is drawn.
/// Where the monitor's guides are left (on screen) for a moved clip to snap to: (horizontal, at).
pub const SNAP_GUIDES: &str = "program-snap-guides";

pub fn overlay(ui: &mut egui::Ui, editor: &mut Editor, area: Rect) {
    if let Some(which) = super::demo_scene::take_mask() { set_editing_mask(ui.ctx(), Some(which)); }
    if area.width() < 40.0 || editor.is_playing() { return; }
    let Some(clip) = editor.selected_clip().cloned() else { return };
    let project = editor.project();
    let now = project.settings.frame_rate.snap(editor.playhead());
    if now < clip.start || now >= clip.end() { return; }
    let on_video = project.tracks.iter().any(|t| t.kind == TrackKind::Video && t.clips.iter().any(|c| c.id == clip.id));
    let shows_picture = project.media_item(clip.media_id).is_some_and(|m| m.kind != MediaKind::Audio);
    if !on_video || !shows_picture { return; }
    let Some(g) = Geometry::of(project, &clip, now, area) else { return };
    let painter = ui.painter_at(area.expand(40.0));

    let mask = editing_mask(ui.ctx()).filter(|(c, _)| *c == clip.id)
        .and_then(|(_, m)| clip.mask_list().into_iter().flatten().find(|x| x.id == m));
    match mask {
        Some(mask) => mask_handles(ui, editor, &painter, &g, &clip, &mask, now),
        None => {
            if editing_mask(ui.ctx()).is_some() { set_editing_mask(ui.ctx(), None); }
            transform_handles(ui, editor, &painter, &g, &clip, now);
            motion_path(ui, editor, &painter, &g, &clip, now);
        }
    }
}

fn square(painter: &egui::Painter, c: Pos2, hot: bool) {
    let r = Rect::from_center_size(c, vec2(HANDLE, HANDLE) * if hot { 1.25 } else { 1.0 });
    painter.rect(r, 0, if hot { theme::ACCENT_FILL } else { LINE }, Stroke::new(1.0_f32, Color32::from_black_alpha(220)), egui::StrokeKind::Middle);
}

fn round(painter: &egui::Painter, c: Pos2, hot: bool, fill: Color32) {
    painter.circle(c, if hot { 6.0 } else { 5.0 }, if hot { theme::ACCENT_FILL } else { fill }, Stroke::new(1.0_f32, Color32::from_black_alpha(220)));
}

/// A line drawn light over a dark shadow, so it shows on any picture.
fn outline(painter: &egui::Painter, points: Vec<Pos2>, closed: bool, colour: Color32) {
    let shadow = Stroke::new(3.0_f32, Color32::from_black_alpha(140));
    let line = Stroke::new(1.2_f32, colour);
    if closed {
        painter.add(Shape::closed_line(points.clone(), shadow));
        painter.add(Shape::closed_line(points, line));
    } else {
        painter.add(Shape::line(points.clone(), shadow));
        painter.add(Shape::line(points, line));
    }
}

fn inside(polygon: &[Pos2], p: Pos2) -> bool {
    let mut odd = false;
    let n = polygon.len();
    for i in 0..n {
        let (a, b) = (polygon[i], polygon[(i + n - 1) % n]);
        if (a.y > p.y) != (b.y > p.y) && p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { odd = !odd; }
    }
    odd
}

/// A change to the angle, kept continuous past ±180°.
fn turn(last: f32, now: f32) -> f32 {
    let mut d = now - last;
    while d > 180.0 { d -= 360.0; }
    while d < -180.0 { d += 360.0; }
    d
}

fn angle(c: Pos2, p: Pos2) -> f32 { (p.y - c.y).atan2(p.x - c.x).to_degrees() }

fn start(ui: &egui::Ui, editor: &mut Editor, drag: Drag) {
    editor.pause();
    editor.begin_drag();
    ui.data_mut(|d| d.insert_temp(drag_id(), Some(drag)));
}

fn current(ui: &egui::Ui) -> Option<Drag> { ui.data(|d| d.get_temp::<Option<Drag>>(drag_id())).flatten() }

fn set(ui: &egui::Ui, drag: Drag) { ui.data_mut(|d| d.insert_temp(drag_id(), Some(drag))); }

fn finish(ui: &egui::Ui, editor: &mut Editor, name: &str) {
    editor.end_drag(name);
    ui.data_mut(|d| d.insert_temp::<Option<Drag>>(drag_id(), None));
}

// MARK: The clip's box

fn transform_handles(ui: &mut egui::Ui, editor: &mut Editor, painter: &egui::Painter, g: &Geometry, clip: &Clip, now: Time) {
    let (w, h) = g.picture;
    let corners = [g.screen((0.0, 0.0)), g.screen((w, 0.0)), g.screen((w, h)), g.screen((0.0, h))];
    let centre = g.screen((w / 2.0, h / 2.0));
    let top = g.screen((w / 2.0, 0.0));
    let up = (top - centre).normalized();
    let up = if up.is_finite() { up } else { vec2(0.0, -1.0) };
    let knob = top + up * 24.0;
    let id = clip.id;
    let snap_off = ui.input(|i| i.modifiers.command);
    let shift = ui.input(|i| i.modifiers.shift);
    let base = egui::Id::new(("program-box", id));
    let t = g.transform;

    // The body first, so the handles over it win.
    let bounds = Rect::from_points(&corners);
    let body = ui.interact(bounds.intersect(g.area.expand(20.0)), base.with("body"), Sense::drag()).on_hover_cursor(egui::CursorIcon::Move);
    body.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Clip position on the monitor: drag to move"));
    let mut guides: Vec<(bool, f32)> = vec![];
    if body.drag_started() {
        if let Some(p) = body.interact_pointer_pos().filter(|p| inside(&corners, *p)) {
            start(ui, editor, Drag::Move { x: t.x, y: t.y, from: p, bounds });
        }
    }
    if let (true, Some(Drag::Move { x, y, from, bounds })) = (body.dragged(), current(ui)) {
        if let Some(p) = body.interact_pointer_pos() {
            let mut d = p - from;
            if !snap_off {
                let (fx, fy) = (g.area.x_range(), g.area.y_range());
                let mut xs = vec![fx.min, (fx.min + fx.max) / 2.0, fx.max];
                let mut ys = vec![fy.min, (fy.min + fy.max) / 2.0, fy.max];
                // The monitor's own guides too, when "Snap to guides" is on (monitor_guides.rs puts them here).
                for (horizontal, at) in ui.data(|d| d.get_temp::<Vec<(bool, f32)>>(egui::Id::new(SNAP_GUIDES))).unwrap_or_default() {
                    if horizontal { ys.push(at); } else { xs.push(at); }
                }
                let moved = bounds.translate(d);
                let bx = [moved.left(), moved.center().x, moved.right()];
                let by = [moved.top(), moved.center().y, moved.bottom()];
                let best = |lines: &[f32], edges: [f32; 3]| lines.iter().flat_map(|l| edges.iter().map(move |e| (l - e, *l)))
                    .filter(|(gap, _)| gap.abs() < SNAP).min_by(|a, b| a.0.abs().total_cmp(&b.0.abs()));
                if let Some((gap, line)) = best(&xs, bx) { d.x += gap; guides.push((true, line)); }
                if let Some((gap, line)) = best(&ys, by) { d.y += gap; guides.push((false, line)); }
            }
            let (nx, ny) = (x + (d.x / g.area.width()) as f64, y + (d.y / g.area.height()) as f64);
            let _ = editor.drag_update(move |p| {
                p.set_clip_value(ClipProperty::X, id, nx, now)?;
                p.set_clip_value(ClipProperty::Y, id, ny, now)
            });
        }
    }
    if body.drag_stopped() && matches!(current(ui), Some(Drag::Move { .. })) { finish(ui, editor, "Move clip"); }

    // Corners and sides scale (the clip has one scale, so a side scales it all too).
    let sides = [g.screen((w / 2.0, 0.0)), g.screen((w, h / 2.0)), g.screen((w / 2.0, h)), g.screen((0.0, h / 2.0))];
    let mut hot = vec![];
    for (n, at) in corners.iter().chain(sides.iter()).enumerate() {
        let r = ui.interact(Rect::from_center_size(*at, vec2(14.0, 14.0)), base.with(("scale", n)), Sense::drag())
            .on_hover_cursor(if n < 4 { if n % 2 == 0 { egui::CursorIcon::ResizeNwSe } else { egui::CursorIcon::ResizeNeSw } }
                else if n % 2 == 0 { egui::CursorIcon::ResizeVertical } else { egui::CursorIcon::ResizeHorizontal });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Clip scale handle"));
        if r.hovered() || r.dragged() { hot.push(n); }
        if r.drag_started() {
            if let Some(p) = r.interact_pointer_pos() { start(ui, editor, Drag::Scale { scale: t.scale, centre, distance: p.distance(centre).max(1.0) }); }
        }
        if let (true, Some(Drag::Scale { scale, centre, distance })) = (r.dragged(), current(ui)) {
            if let Some(p) = r.interact_pointer_pos() {
                let mut s = scale * (p.distance(centre) / distance) as f64;
                if shift { s = (s / 0.05).round() * 0.05; } else if !snap_off && (s - 1.0).abs() < 0.02 { s = 1.0; }
                let _ = editor.drag_update(move |p| p.set_clip_value(ClipProperty::Scale, id, s, now));
            }
        }
        if r.drag_stopped() { finish(ui, editor, "Scale clip"); }
    }

    // The round handle turns it.
    let r = ui.interact(Rect::from_center_size(knob, vec2(16.0, 16.0)), base.with("rotate"), Sense::drag()).on_hover_cursor(egui::CursorIcon::Grab);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Clip rotation handle"));
    let rotating = r.hovered() || r.dragged();
    if r.drag_started() {
        if let Some(p) = r.interact_pointer_pos() { start(ui, editor, Drag::Rotate { rotation: t.rotation, centre, last: angle(centre, p), turned: 0.0 }); }
    }
    if let (true, Some(Drag::Rotate { rotation, centre, last, turned })) = (r.dragged(), current(ui)) {
        if let Some(p) = r.interact_pointer_pos() {
            let a = angle(centre, p);
            let turned = turned + turn(last, a);
            set(ui, Drag::Rotate { rotation, centre, last: a, turned });
            let mut v = rotation + turned as f64;
            if shift { v = (v / 15.0).round() * 15.0; }
            let _ = editor.drag_update(move |p| p.set_clip_value(ClipProperty::Rotation, id, v, now));
        }
    }
    if r.drag_stopped() { finish(ui, editor, "Rotate clip"); }

    // Drawn last, over the picture.
    for (vertical, at) in &guides {
        let stroke = Stroke::new(1.0_f32, SNAPPED);
        if *vertical { painter.vline(*at, g.area.y_range(), stroke); } else { painter.hline(g.area.x_range(), *at, stroke); }
    }
    outline(painter, corners.to_vec(), true, LINE);
    outline(painter, vec![top, knob], false, LINE);
    for (n, at) in corners.iter().chain(sides.iter()).enumerate() { square(painter, *at, hot.contains(&n)); }
    round(painter, knob, rotating, LINE);
    painter.line_segment([centre - vec2(6.0, 0.0), centre + vec2(6.0, 0.0)], Stroke::new(1.0_f32, LINE));
    painter.line_segment([centre - vec2(0.0, 6.0), centre + vec2(0.0, 6.0)], Stroke::new(1.0_f32, LINE));
}

// MARK: The motion path

/// The clip's motion path, when its position follows one (Effect Controls' Motion section turns it on): the curve,
/// a dot for every frame, its points (filled at the playhead) and their tangent handles. Drag a point to move it, a
/// handle to curve the path (Ctrl or Alt breaks it from the other side).
fn motion_path(ui: &mut egui::Ui, editor: &mut Editor, painter: &egui::Painter, g: &Geometry, clip: &Clip, now: Time) {
    let Some(path) = editor.project().motion_path_graph(clip.id, 160) else { return };
    let area = g.area;
    let screen = |p: PathPoint| pos2(area.center().x + p.x as f32 * area.width(), area.center().y + p.y as f32 * area.height());
    let id = clip.id;
    let base = egui::Id::new(("motion-path", id));
    let break_tangents = ui.input(|i| i.modifiers.command || i.modifiers.alt);
    let colour = Color32::from_rgb(250, 250, 250);

    let curve: Vec<Pos2> = path.curve.iter().map(|p| screen(*p)).collect();
    outline(painter, curve, false, colour.gamma_multiply(0.85));
    for dot in &path.frame_dots { painter.circle_filled(screen(*dot), 1.6, colour.gamma_multiply(0.7)); }

    for (n, point) in path.points.iter().enumerate() {
        let at = screen(point.position);
        let time = point.time;
        if point.interpolation != SpatialInterpolation::Linear {
            for (side, end) in [(KeyframeHandleSide::Incoming, point.in_handle), (KeyframeHandleSide::Outgoing, point.out_handle)] {
                let e = screen(end);
                if e.distance(at) < 1.0 { continue; }
                let r = ui.interact(Rect::from_center_size(e, vec2(12.0, 12.0)), base.with(("tangent", n, side == KeyframeHandleSide::Incoming)), Sense::drag())
                    .on_hover_cursor(egui::CursorIcon::Grab);
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Motion path tangent"));
                let hot = r.hovered() || r.dragged();
                painter.line_segment([at, e], Stroke::new(1.0_f32, colour.gamma_multiply(0.7)));
                round(painter, e, hot, colour);
                if r.drag_started() { start(ui, editor, Drag::Tangent); }
                if let (true, Some(Drag::Tangent)) = (r.dragged(), current(ui)) {
                    if let Some(p) = r.interact_pointer_pos() {
                        let handle = PathPoint { x: ((p.x - area.center().x) / area.width()) as f64, y: ((p.y - area.center().y) / area.height()) as f64 };
                        let _ = editor.drag_update(move |pr| pr.set_motion_path_tangent(id, time, side, handle, break_tangents));
                    }
                }
                if r.drag_stopped() { finish(ui, editor, "Motion path tangent"); }
            }
        }
        let r = ui.interact(Rect::from_center_size(at, vec2(14.0, 14.0)), base.with(("point", n)), Sense::click_and_drag())
            .on_hover_cursor(egui::CursorIcon::Move);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, format!("Motion path point {}", n + 1)));
        let hot = r.hovered() || r.dragged();
        let here = editor.project().settings.frame_rate.snap(time) == now;
        let fill = if hot { theme::ACCENT_FILL } else if here { colour } else { Color32::from_black_alpha(160) };
        painter.rect(Rect::from_center_size(at, vec2(HANDLE, HANDLE)), 0, fill, Stroke::new(1.2_f32, colour), egui::StrokeKind::Middle);
        if r.clicked() { editor.pause(); editor.seek(time); }
        if r.drag_started() {
            if let Some(p) = r.interact_pointer_pos() { start(ui, editor, Drag::PathPoint { from: point.position, grabbed: p }); }
        }
        if let (true, Some(Drag::PathPoint { from, grabbed })) = (r.dragged(), current(ui)) {
            if let Some(p) = r.interact_pointer_pos() {
                let d = p - grabbed;
                let to = PathPoint { x: from.x + (d.x / area.width()) as f64, y: from.y + (d.y / area.height()) as f64 };
                let _ = editor.drag_update(move |pr| pr.move_motion_path_point(id, time, to));
            }
        }
        if r.drag_stopped() { finish(ui, editor, "Move path point"); }
    }
}

// MARK: A mask

/// A mask's middle (picture pixels), half width and height, and turn, at a source time.
fn mask_frame(m: &Mask, source: Time, (w, h): (f64, f64)) -> ((f64, f64), f64, f64, f64) {
    let v = |p| m.value(p, source);
    ((w / 2.0 + v(MaskParameter::CenterX) * w, h / 2.0 + v(MaskParameter::CenterY) * h),
     v(MaskParameter::Width) * w / 2.0, v(MaskParameter::Height) * h / 2.0, v(MaskParameter::Rotation))
}

/// A point in the mask's own axes (y down) in the picture: turned clockwise by `rotation`, as the renderer does.
fn from_local(c: (f64, f64), rotation: f64, (lx, ly): (f64, f64)) -> (f64, f64) {
    let (sin, cos) = rotation.to_radians().sin_cos();
    (c.0 + lx * cos - ly * sin, c.1 + lx * sin + ly * cos)
}

fn to_local(c: (f64, f64), rotation: f64, (x, y): (f64, f64)) -> (f64, f64) {
    let (sin, cos) = rotation.to_radians().sin_cos();
    let (dx, dy) = (x - c.0, y - c.1);
    (dx * cos + dy * sin, -dx * sin + dy * cos)
}

/// The shape's outline in its own axes, `grow` pixels out.
fn shape_points(shape: MaskShape, hx: f64, hy: f64, roundness: f64, grow: f64) -> Vec<(f64, f64)> {
    let (hx, hy) = (hx + grow, hy + grow);
    match shape {
        MaskShape::Ellipse => (0..72).map(|i| {
            let a = i as f64 / 72.0 * std::f64::consts::TAU;
            (hx * a.cos(), hy * a.sin())
        }).collect(),
        MaskShape::Rectangle => {
            let r = (roundness * (hx - grow).min(hy - grow)).max(0.0) + if roundness > 0.0 { grow } else { 0.0 };
            let r = r.min(hx).min(hy);
            if r <= 0.0 { return vec![(-hx, -hy), (hx, -hy), (hx, hy), (-hx, hy)]; }
            let mut out = vec![];
            for (cx, cy, from) in [(hx - r, -hy + r, -90.0_f64), (hx - r, hy - r, 0.0), (-hx + r, hy - r, 90.0), (-hx + r, -hy + r, 180.0)] {
                for i in 0..=8 {
                    let a = (from + i as f64 * 90.0 / 8.0).to_radians();
                    out.push((cx + r * a.cos(), cy + r * a.sin()));
                }
            }
            out
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn mask_handles(ui: &mut egui::Ui, editor: &mut Editor, painter: &egui::Painter, g: &Geometry, clip: &Clip, m: &Mask, now: Time) {
    if ui.input(|i| i.key_pressed(egui::Key::Escape)) { set_editing_mask(ui.ctx(), None); return; }
    let source = clip.source_time(now);
    let (c, hx, hy, rotation) = mask_frame(m, source, g.picture);
    let roundness = m.value(MaskParameter::Roundness, source);
    let soft = (m.value(MaskParameter::Feather, source) * g.pixel_scale).max(1.0) / 2.0;
    let zoom = g.zoom();
    let on_screen = |l: (f64, f64)| g.screen(from_local(c, rotation, l));
    let edge: Vec<Pos2> = shape_points(m.shape, hx, hy, roundness, 0.0).into_iter().map(on_screen).collect();
    let feather: Vec<Pos2> = shape_points(m.shape, hx, hy, roundness, soft).into_iter().map(on_screen).collect();
    let (clip_id, mask_id) = (clip.id, m.id);
    let base = egui::Id::new(("program-mask", mask_id));
    let shift = ui.input(|i| i.modifiers.shift);
    let picture_at = |p: Pos2| g.picture_at(p);
    let (w, h) = g.picture;
    let set_values = move |values: Vec<(MaskParameter, f64)>| move |p: &mut Project| -> Result<(), EditError> {
        for (param, v) in values { p.set_mask_parameter(param, mask_id, clip_id, v, Some(now))?; }
        Ok(())
    };

    // Inside: move.
    let bounds = Rect::from_points(&edge);
    let body = ui.interact(bounds.intersect(g.area.expand(20.0)), base.with("body"), Sense::drag()).on_hover_cursor(egui::CursorIcon::Move);
    body.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Mask: drag to move"));
    if body.drag_started() {
        if let Some(p) = body.interact_pointer_pos().filter(|p| inside(&edge, *p)) {
            start(ui, editor, Drag::MaskMove { cx: c.0, cy: c.1, from: picture_at(p) });
        }
    }
    if let (true, Some(Drag::MaskMove { cx, cy, from })) = (body.dragged(), current(ui)) {
        if let Some(p) = body.interact_pointer_pos() {
            let at = picture_at(p);
            let (nx, ny) = (cx + at.0 - from.0, cy + at.1 - from.1);
            let _ = editor.drag_update(set_values(vec![(MaskParameter::CenterX, (nx - w / 2.0) / w), (MaskParameter::CenterY, (ny - h / 2.0) / h)]));
        }
    }
    if body.drag_stopped() && matches!(current(ui), Some(Drag::MaskMove { .. })) { finish(ui, editor, "Move mask"); }

    // Sides and (for a rectangle) corners: size it about its middle.
    let mut points: Vec<(i8, i8)> = vec![(0, -1), (1, 0), (0, 1), (-1, 0)];
    if m.shape == MaskShape::Rectangle { points.extend([(-1, -1), (1, -1), (1, 1), (-1, 1)]); }
    let mut hot = vec![];
    for (n, &(sx, sy)) in points.iter().enumerate() {
        let at = on_screen((sx as f64 * hx, sy as f64 * hy));
        let r = ui.interact(Rect::from_center_size(at, vec2(14.0, 14.0)), base.with(("size", n)), Sense::drag()).on_hover_cursor(egui::CursorIcon::Crosshair);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Mask size point"));
        if r.hovered() || r.dragged() { hot.push(n); }
        if r.drag_started() { start(ui, editor, Drag::MaskSize { corner: (sx, sy), hx, hy }); }
        if let (true, Some(Drag::MaskSize { corner, hx: hx0, hy: hy0 })) = (r.dragged(), current(ui)) {
            if let Some(p) = r.interact_pointer_pos() {
                let (lx, ly) = to_local(c, rotation, picture_at(p));
                let (mut nx, mut ny) = (if corner.0 != 0 { lx.abs() } else { hx0 }, if corner.1 != 0 { ly.abs() } else { hy0 });
                if shift && corner.0 != 0 && corner.1 != 0 && hx0 > 0.0 && hy0 > 0.0 {
                    let k = (nx / hx0).max(ny / hy0);
                    (nx, ny) = (hx0 * k, hy0 * k);
                }
                let _ = editor.drag_update(set_values(vec![(MaskParameter::Width, 2.0 * nx / w), (MaskParameter::Height, 2.0 * ny / h)]));
            }
        }
        if r.drag_stopped() { finish(ui, editor, "Resize mask"); }
    }

    // Turn: the round point above it.
    let top = on_screen((0.0, -hy));
    let knob = on_screen((0.0, -hy - 26.0 / zoom));
    let middle = on_screen((0.0, 0.0));
    let r = ui.interact(Rect::from_center_size(knob, vec2(16.0, 16.0)), base.with("rotate"), Sense::drag()).on_hover_cursor(egui::CursorIcon::Grab);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Mask rotation point"));
    let rotating = r.hovered() || r.dragged();
    if r.drag_started() {
        if let Some(p) = r.interact_pointer_pos() { start(ui, editor, Drag::MaskRotate { rotation, last: angle(middle, p), turned: 0.0 }); }
    }
    if let (true, Some(Drag::MaskRotate { rotation: r0, last, turned })) = (r.dragged(), current(ui)) {
        if let Some(p) = r.interact_pointer_pos() {
            let a = angle(middle, p);
            let turned = turned + turn(last, a);
            set(ui, Drag::MaskRotate { rotation: r0, last: a, turned });
            let mut v = r0 + turned as f64;
            if shift { v = (v / 15.0).round() * 15.0; }
            let _ = editor.drag_update(set_values(vec![(MaskParameter::Rotation, v)]));
        }
    }
    if r.drag_stopped() { finish(ui, editor, "Rotate mask"); }

    // Feather: a point on the dashed outer line, up and to the right.
    let feather_at = match m.shape {
        MaskShape::Rectangle => (hx + soft, -hy * 0.5),
        MaskShape::Ellipse => ((hx + soft) * 0.866, -(hy + soft) * 0.5),
    };
    let fp = on_screen(feather_at);
    let r = ui.interact(Rect::from_center_size(fp, vec2(14.0, 14.0)), base.with("feather"), Sense::drag()).on_hover_cursor(egui::CursorIcon::ResizeHorizontal);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Mask feather point"));
    let feathering = r.hovered() || r.dragged();
    if r.drag_started() { start(ui, editor, Drag::MaskFeather); }
    if let (true, Some(Drag::MaskFeather)) = (r.dragged(), current(ui)) {
        if let Some(p) = r.interact_pointer_pos() {
            let (lx, _) = to_local(c, rotation, picture_at(p));
            let reach = match m.shape { MaskShape::Rectangle => lx, MaskShape::Ellipse => lx / 0.866 } - hx;
            let feather = (2.0 * reach.max(0.0) / g.pixel_scale.max(1e-6)).max(0.0);
            let _ = editor.drag_update(set_values(vec![(MaskParameter::Feather, feather)]));
        }
    }
    if r.drag_stopped() { finish(ui, editor, "Mask feather"); }

    // Drawn last.
    let colour = if m.inverted { theme::AMBER } else { theme::ACCENT_FILL };
    let mut dashed = feather.clone();
    if let Some(first) = dashed.first().copied() { dashed.push(first); }
    painter.extend(Shape::dashed_line(&dashed, Stroke::new(1.0_f32, colour.gamma_multiply(0.8)), 5.0, 4.0));
    outline(painter, edge, true, colour);
    outline(painter, vec![top, knob], false, colour);
    for (n, &(sx, sy)) in points.iter().enumerate() { square(painter, on_screen((sx as f64 * hx, sy as f64 * hy)), hot.contains(&n)); }
    round(painter, knob, rotating, LINE);
    round(painter, fp, feathering, colour);
    painter.circle_stroke(middle, 3.0, Stroke::new(1.0_f32, colour));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mask_axes_go_there_and_back() {
        let c = (400.0, 300.0);
        for rotation in [0.0, 30.0, -125.0, 270.0] {
            let p = from_local(c, rotation, (50.0, -20.0));
            let back = to_local(c, rotation, p);
            assert!((back.0 - 50.0).abs() < 1e-9 && (back.1 + 20.0).abs() < 1e-9);
        }
        // A clockwise turn on screen (y down), as the renderer draws it.
        let p = from_local((0.0, 0.0), 90.0, (10.0, 0.0));
        assert!(p.0.abs() < 1e-9 && (p.1 - 10.0).abs() < 1e-9);
    }

    #[test]
    fn turns_stay_continuous() {
        assert_eq!(turn(170.0, -170.0), 20.0);
        assert_eq!(turn(-170.0, 170.0), -20.0);
        assert_eq!(turn(10.0, 30.0), 20.0);
    }

    #[test]
    fn inside_a_turned_box() {
        let square = [pos2(0.0, -10.0), pos2(10.0, 0.0), pos2(0.0, 10.0), pos2(-10.0, 0.0)];
        assert!(inside(&square, pos2(0.0, 0.0)));
        assert!(!inside(&square, pos2(8.0, 8.0)));
    }
}
