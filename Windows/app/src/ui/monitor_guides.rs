//! Rulers and guides on the Program monitor, as Premiere's (View > Show Rulers, Show Guides): rulers along the
//! picture's top and left edges in the project's pixels; drag from a ruler to pull out a guide, drag a guide to move
//! it, drop it back on its ruler to take it away. Guides are kept per project (in the app's settings folder, not in
//! the project file); they can be locked, cleared, and clips moved on the monitor snap to them.

use super::theme;
use egui::{pos2, vec2, Color32, Pos2, Rect, Sense, Stroke, Vec2};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// How thick the rulers are, in points: the top one; the left one, wide enough for four-figure numbers.
pub const RULER: f32 = 16.0;
const RULER_LEFT: f32 = 30.0;
/// A guide's colour (Premiere's cyan).
const GUIDE: Color32 = Color32::from_rgb(64, 210, 230);

/// One project's guides, in the project's pixels: horizontal ones by their height from the top, vertical ones by
/// their distance from the left.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Guides {
    pub horizontal: Vec<f32>,
    pub vertical: Vec<f32>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Axis { Horizontal, Vertical }

#[derive(Clone, Copy, Debug, PartialEq)]
enum Drag { New(Axis), Move(Axis, usize) }

/// The guides of the project open, and a guide being dragged.
#[derive(Default)]
pub struct GuideState {
    pub guides: Guides,
    /// The project folder the guides belong to (they are loaded again when another project opens).
    folder: Option<PathBuf>,
    drag: Option<Drag>,
}

impl GuideState {
    /// The guides of the project in `folder`, read when it changes.
    pub fn follow(&mut self, folder: &Path) {
        if self.folder.as_deref() == Some(folder) { return; }
        self.folder = Some(folder.to_path_buf());
        self.guides = file_of(folder).and_then(|f| std::fs::read_to_string(f).ok())
            .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default();
        self.drag = None;
    }

    pub fn has_any(&self) -> bool { !self.guides.horizontal.is_empty() || !self.guides.vertical.is_empty() }

    /// A guide across the middle, from the menu.
    pub fn add_middle(&mut self, size: Vec2, horizontal: bool) {
        if horizontal { self.guides.horizontal.push((size.y / 2.0).round()); } else { self.guides.vertical.push((size.x / 2.0).round()); }
        self.save();
    }

    pub fn clear(&mut self) {
        self.guides = Guides::default();
        self.save();
    }

    fn save(&self) {
        let Some(file) = self.folder.as_deref().and_then(file_of) else { return };
        if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
        if let Ok(text) = serde_json::to_string_pretty(&self.guides) { let _ = std::fs::write(file, text); }
    }

    /// The guides where they are on screen (true: horizontal, at that y), for clips moved on the monitor to snap to.
    pub fn snap_lines(&self, frame: Rect, size: Vec2) -> Vec<(bool, f32)> {
        let h = self.guides.horizontal.iter().map(|&y| (true, to_screen_y(frame, size, y)));
        let v = self.guides.vertical.iter().map(|&x| (false, to_screen_x(frame, size, x)));
        h.chain(v).collect()
    }
}

/// Where a project's guides are kept: the app's settings folder, one file per project folder.
fn file_of(folder: &Path) -> Option<PathBuf> {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    folder.hash(&mut h);
    dirs::config_dir().map(|d| d.join("Destinova Studio").join("Monitor guides").join(format!("{:016x}.json", h.finish())))
}

fn to_screen_x(frame: Rect, size: Vec2, x: f32) -> f32 { frame.left() + x / size.x.max(1.0) * frame.width() }
fn to_screen_y(frame: Rect, size: Vec2, y: f32) -> f32 { frame.top() + y / size.y.max(1.0) * frame.height() }
fn to_pixel_x(frame: Rect, size: Vec2, x: f32) -> f32 { ((x - frame.left()) / frame.width().max(1.0) * size.x).round() }
fn to_pixel_y(frame: Rect, size: Vec2, y: f32) -> f32 { ((y - frame.top()) / frame.height().max(1.0) * size.y).round() }

/// A ruler's step between numbered ticks, in pixels, so the numbers are about `room` points apart.
pub fn step(points_per_pixel: f32, room: f32) -> f32 {
    let want = room / points_per_pixel.max(1e-4);
    [10.0, 20.0, 50.0, 100.0, 200.0, 250.0, 500.0, 1000.0, 2000.0, 5000.0].into_iter().find(|s| *s >= want).unwrap_or(10_000.0)
}

/// The rulers (when `rulers`) and the guides (when `show`) over the monitor `screen`, whose picture is at `frame`
/// and `size` pixels big. `locked` guides don't move.
#[allow(clippy::too_many_arguments)]
pub fn overlay(ui: &mut egui::Ui, screen: Rect, frame: Rect, size: Vec2, state: &mut GuideState, rulers: bool, show: bool, locked: bool) {
    let p = ui.painter_at(screen);
    let top = Rect::from_min_max(pos2(screen.left() + RULER_LEFT, screen.top()), pos2(screen.right(), screen.top() + RULER));
    let left = Rect::from_min_max(pos2(screen.left(), screen.top() + RULER), pos2(screen.left() + RULER_LEFT, screen.bottom()));
    if rulers {
        let ruler_fill = Color32::from_black_alpha(200);
        p.rect_filled(top, 0, ruler_fill);
        p.rect_filled(left, 0, ruler_fill);
        p.rect_filled(Rect::from_min_size(screen.min, vec2(RULER_LEFT, RULER)), 0, ruler_fill);
        let font = egui::FontId::monospace(8.5);
        let ppp = frame.width() / size.x.max(1.0);
        let s = step(ppp, 60.0);
        let ink = theme::TEXT_DIM.gamma_multiply(0.9);
        let mut x = 0.0;
        while x <= size.x {
            let sx = to_screen_x(frame, size, x);
            if top.x_range().contains(sx) {
                p.vline(sx, egui::Rangef::new(top.bottom() - 6.0, top.bottom()), Stroke::new(1.0_f32, ink));
                p.text(pos2(sx + 2.0, top.top() + 1.0), egui::Align2::LEFT_TOP, format!("{x:.0}"), font.clone(), ink);
            }
            let half = to_screen_x(frame, size, x + s / 2.0);
            if top.x_range().contains(half) { p.vline(half, egui::Rangef::new(top.bottom() - 3.0, top.bottom()), Stroke::new(1.0_f32, ink)); }
            x += s;
        }
        let mut y = 0.0;
        while y <= size.y {
            let sy = to_screen_y(frame, size, y);
            if left.y_range().contains(sy) {
                p.hline(egui::Rangef::new(left.right() - 6.0, left.right()), sy, Stroke::new(1.0_f32, ink));
                p.text(pos2(left.right() - 3.0, sy + 1.0), egui::Align2::RIGHT_TOP, format!("{y:.0}"), font.clone(), ink);
            }
            let half = to_screen_y(frame, size, y + s / 2.0);
            if left.y_range().contains(half) { p.hline(egui::Rangef::new(left.right() - 3.0, left.right()), half, Stroke::new(1.0_f32, ink)); }
            y += s;
        }
    }
    if !show { return; }
    let pointer = ui.input(|i| i.pointer.hover_pos());
    let mut changed = false;
    // Pull a new guide out of a ruler.
    if rulers && !locked {
        for (strip, axis) in [(top, Axis::Horizontal), (left, Axis::Vertical)] {
            let r = ui.interact(strip, ui.id().with(("ruler", axis == Axis::Horizontal)), Sense::drag())
                .on_hover_cursor(if axis == Axis::Horizontal { egui::CursorIcon::ResizeVertical } else { egui::CursorIcon::ResizeHorizontal })
                .on_hover_text("Drag out a guide");
            if r.drag_started() { state.drag = Some(Drag::New(axis)); }
        }
    }
    // The guides, each draggable unless locked.
    for (axis, list) in [(Axis::Horizontal, state.guides.horizontal.clone()), (Axis::Vertical, state.guides.vertical.clone())] {
        for (i, v) in list.iter().enumerate() {
            let line = match axis {
                Axis::Horizontal => Rect::from_min_max(pos2(screen.left(), to_screen_y(frame, size, *v) - 3.0), pos2(screen.right(), to_screen_y(frame, size, *v) + 3.0)),
                Axis::Vertical => Rect::from_min_max(pos2(to_screen_x(frame, size, *v) - 3.0, screen.top()), pos2(to_screen_x(frame, size, *v) + 3.0, screen.bottom())),
            };
            if !locked {
                let r = ui.interact(line, ui.id().with(("guide", axis == Axis::Horizontal, i)), Sense::drag())
                    .on_hover_cursor(if axis == Axis::Horizontal { egui::CursorIcon::ResizeVertical } else { egui::CursorIcon::ResizeHorizontal });
                if r.drag_started() { state.drag = Some(Drag::Move(axis, i)); }
            }
            let c = line.center();
            match axis {
                Axis::Horizontal => { p.hline(screen.x_range(), c.y, Stroke::new(1.0_f32, GUIDE)); }
                Axis::Vertical => { p.vline(c.x, screen.y_range(), Stroke::new(1.0_f32, GUIDE)); }
            }
        }
    }
    // A guide being dragged follows the pointer; let go over its ruler (or off the monitor), it goes.
    if let (Some(drag), Some(at)) = (state.drag, pointer) {
        let axis = match drag { Drag::New(a) | Drag::Move(a, _) => a };
        let value = match axis { Axis::Horizontal => to_pixel_y(frame, size, at.y), Axis::Vertical => to_pixel_x(frame, size, at.x) };
        let released = ui.input(|i| i.pointer.any_released());
        let gone = match axis { Axis::Horizontal => at.y < screen.top() + RULER, Axis::Vertical => at.x < screen.left() + RULER_LEFT } || !screen.contains(at);
        match axis {
            Axis::Horizontal => { p.hline(screen.x_range(), at.y, Stroke::new(1.0_f32, GUIDE.gamma_multiply(if gone { 0.4 } else { 1.0 }))); }
            Axis::Vertical => { p.vline(at.x, screen.y_range(), Stroke::new(1.0_f32, GUIDE.gamma_multiply(if gone { 0.4 } else { 1.0 }))); }
        }
        tag(&p, at, &format!("{value:.0} px"));
        if released {
            let list = match axis { Axis::Horizontal => &mut state.guides.horizontal, Axis::Vertical => &mut state.guides.vertical };
            match drag {
                Drag::New(_) if !gone => list.push(value),
                Drag::Move(_, i) if i < list.len() => { if gone { list.remove(i); } else { list[i] = value; } }
                _ => {}
            }
            state.drag = None;
            changed = true;
        }
        ui.ctx().request_repaint();
    }
    if changed { state.save(); }
}

fn tag(p: &egui::Painter, at: Pos2, text: &str) {
    let g = p.layout_no_wrap(text.to_string(), egui::FontId::monospace(10.0), Color32::WHITE);
    let r = Rect::from_min_size(at + vec2(10.0, 10.0), g.size() + vec2(8.0, 4.0));
    p.rect_filled(r, 2, Color32::from_black_alpha(200));
    p.galley(r.min + vec2(4.0, 2.0), g, Color32::WHITE);
}

/// A checkerboard behind the picture, so its see-through parts show (View > Transparency grid).
pub fn checkerboard(p: &egui::Painter, area: Rect) {
    let cell = 10.0;
    let (a, b) = (Color32::from_gray(58), Color32::from_gray(38));
    p.rect_filled(area, 0, a);
    let mut mesh = egui::Mesh::default();
    let mut y = area.top();
    let mut row = 0;
    while y < area.bottom() {
        let mut x = area.left() + if row % 2 == 0 { 0.0 } else { cell };
        while x < area.right() {
            mesh.add_colored_rect(Rect::from_min_max(pos2(x, y), pos2((x + cell).min(area.right()), (y + cell).min(area.bottom()))), b);
            x += cell * 2.0;
        }
        y += cell;
        row += 1;
    }
    p.add(egui::Shape::mesh(mesh));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ruler_steps_keep_the_numbers_apart_and_guides_map_both_ways() {
        // A 1920-wide frame drawn 960 points wide: half a point a pixel, numbers ~60 points apart → every 200 px.
        assert_eq!(step(0.5, 60.0), 200.0);
        assert_eq!(step(2.0, 60.0), 50.0);
        let frame = Rect::from_min_size(pos2(100.0, 50.0), vec2(960.0, 540.0));
        let size = vec2(1920.0, 1080.0);
        assert_eq!(to_pixel_x(frame, size, to_screen_x(frame, size, 640.0)), 640.0);
        assert_eq!(to_pixel_y(frame, size, to_screen_y(frame, size, 270.0)), 270.0);
        let mut s = GuideState::default();
        s.add_middle(size, true);
        s.add_middle(size, false);
        assert_eq!(s.guides, Guides { horizontal: vec![540.0], vertical: vec![960.0] });
        assert_eq!(s.snap_lines(frame, size), vec![(true, 320.0), (false, 580.0)]);
        s.clear();
        assert!(!s.has_any());
    }
}
