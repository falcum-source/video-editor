//! The curves: luma, red, green and blue tone curves, and Lumetri's hue and saturation curves (hue vs saturation,
//! hue vs hue, hue vs luma, luma vs saturation, saturation vs saturation). Click the graph to add a point, drag a
//! point to move it (it stays between its neighbours), double-click a point to remove it.

use super::model::{ColorAdjustment, CurvePoint, HueCurve, LevelCurve, ToneCurve, MAX_POINTS};
use super::{choices, commit, dragging, hint, icons, theme};
use crate::editor::Editor;
use editor_core::Id;
use egui::{Color32, Pos2, Rect, Sense, Stroke};

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub enum Channel { #[default] Luma, Red, Green, Blue, Hue, HueVsHue, HueVsLuma, LumaVsSat, SatVsSat }

impl Channel {
    const ALL: [(Channel, &'static str); 9] = [(Channel::Luma, "Luma"), (Channel::Red, "Red"), (Channel::Green, "Green"),
        (Channel::Blue, "Blue"), (Channel::Hue, "Hue vs sat"), (Channel::HueVsHue, "Hue vs hue"),
        (Channel::HueVsLuma, "Hue vs luma"), (Channel::LumaVsSat, "Luma vs sat"), (Channel::SatVsSat, "Sat vs sat")];
    fn tint(self) -> Color32 {
        match self {
            Channel::Red => Color32::from_rgb(255, 90, 90),
            Channel::Green => Color32::from_rgb(90, 220, 110),
            Channel::Blue => Color32::from_rgb(100, 150, 255),
            _ => Color32::WHITE,
        }
    }
    /// Across the bottom is a hue, and the curve wraps round from the right edge to the left.
    fn is_hue(self) -> bool { matches!(self, Channel::Hue | Channel::HueVsHue | Channel::HueVsLuma) }
    /// A multiplier or shift with 1 (the middle) for no change, rather than a tone curve.
    fn is_level(self) -> bool { matches!(self, Channel::LumaVsSat | Channel::SatVsSat) }
    /// The top of the graph: the hue and saturation curves go to 2.
    fn ceiling(self) -> f64 { if self.is_hue() || self.is_level() { 2.0 } else { 1.0 } }
    /// The highest x a point can have (a hue curve wraps, so 1 is 0).
    fn last_x(self) -> f64 { if self.is_hue() { 0.9999 } else { 1.0 } }

    fn saved(self, c: &ColorAdjustment) -> Vec<CurvePoint> {
        let k = &c.grade.curves;
        match self {
            Channel::Luma => k.luma.points.clone(), Channel::Red => k.red.points.clone(), Channel::Green => k.green.points.clone(),
            Channel::Blue => k.blue.points.clone(), Channel::Hue => k.hue_vs_saturation.points.clone(),
            Channel::HueVsHue => k.hue_vs_hue.points.clone(), Channel::HueVsLuma => k.hue_vs_luma.points.clone(),
            Channel::LumaVsSat => k.luma_vs_saturation.points.clone(), Channel::SatVsSat => k.saturation_vs_saturation.points.clone(),
        }
    }
    /// The points shown: the saved ones, or for an untouched curve the iPad's starting points.
    fn points(self, c: &ColorAdjustment) -> Vec<CurvePoint> {
        let saved = self.saved(c);
        if !saved.is_empty() { return saved; }
        if self.is_hue() { return (0..6).map(|i| CurvePoint { x: i as f64 / 6.0, y: 1.0 }).collect(); }
        if self.is_level() { return [0.0, 0.5, 1.0].map(|x| CurvePoint { x, y: 1.0 }).to_vec(); }
        [(0.0, 0.0), (0.5, 0.5), (1.0, 1.0)].map(|(x, y)| CurvePoint { x, y }).to_vec()
    }
    fn with(self, c: &ColorAdjustment, points: Vec<CurvePoint>) -> ColorAdjustment {
        let mut next = c.clone();
        let k = &mut next.grade.curves;
        match self {
            Channel::Luma => k.luma.points = points, Channel::Red => k.red.points = points, Channel::Green => k.green.points = points,
            Channel::Blue => k.blue.points = points, Channel::Hue => k.hue_vs_saturation.points = points,
            Channel::HueVsHue => k.hue_vs_hue.points = points, Channel::HueVsLuma => k.hue_vs_luma.points = points,
            Channel::LumaVsSat => k.luma_vs_saturation.points = points, Channel::SatVsSat => k.saturation_vs_saturation.points = points,
        }
        next
    }
    fn value(self, points: &[CurvePoint], x: f64) -> f64 {
        let points = points.to_vec();
        if self.is_hue() { HueCurve { points }.value(x) } else if self.is_level() { LevelCurve { points }.value(x) } else { ToneCurve { points }.value(x) }
    }
    fn hint(self) -> Option<&'static str> {
        match self {
            Channel::Hue => Some("Up makes a hue more saturated, down less."),
            Channel::HueVsHue => Some("Up or down turns a hue towards its neighbours (the top and bottom are half way round)."),
            Channel::HueVsLuma => Some("Up brightens a hue, down darkens it. Greys don't change."),
            Channel::LumaVsSat => Some("Across is brightness, from black to white: up gives those tones more colour, down less."),
            Channel::SatVsSat => Some("Across is how colourful a pixel already is: up makes those more colourful, down less."),
            _ => None,
        }
    }
}

#[derive(Default)]
pub struct CurvesState {
    channel: Channel,
    /// The point being dragged.
    selected: Option<usize>,
}

const PAD: f32 = 6.0;
const NAME: &str = "Colour curve";

impl CurvesState {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment) {
        let before = self.channel;
        choices(ui, &mut self.channel, &Channel::ALL, "Curve");
        if self.channel != before { self.selected = None; }
        let ch = self.channel;
        let points = ch.points(color);
        let side = ui.available_width().min(320.0);
        let (outer, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), side * if ch.is_hue() || ch.is_level() { 0.6 } else { 0.8 }), Sense::click_and_drag());
        let rect = Rect::from_center_size(outer.center(), egui::vec2(side, outer.height())).shrink(PAD);
        let to_screen = |p: CurvePoint| Pos2::new(rect.left() + p.x as f32 * rect.width(), rect.bottom() - (p.y / ch.ceiling()) as f32 * rect.height());
        let from_screen = |p: Pos2| ((p.x - rect.left()) as f64 / rect.width() as f64, (rect.bottom() - p.y) as f64 / rect.height() as f64 * ch.ceiling());
        self.draw(ui.painter(), rect, &points, &to_screen);
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, format!("{} curve, {} points", Channel::ALL.iter().find(|c| c.0 == ch).map_or("", |c| c.1), points.len())));
        let r = r.on_hover_text("Click to add a point, drag a point to move it, double-click a point to remove it");
        let nearest = |p: Pos2| points.iter().enumerate().map(|(i, q)| (i, to_screen(*q).distance(p))).filter(|(_, d)| *d <= 10.0)
            .min_by(|a, b| a.1.total_cmp(&b.1)).map(|(i, _)| i);

        if r.double_clicked() {
            if let Some(i) = r.interact_pointer_pos().and_then(nearest).filter(|_| points.len() > 2) {
                let mut next = points.clone();
                next.remove(i);
                commit(editor, id, "Remove curve point", &ch.with(color, next));
            }
            self.selected = None;
            return;
        }
        if r.clicked() {
            if let Some(p) = r.interact_pointer_pos().filter(|p| nearest(*p).is_none()) {
                let (x, y) = from_screen(p);
                if let Some((next, _)) = insert(&points, x.clamp(0.0, ch.last_x()), y.clamp(0.0, ch.ceiling())) {
                    commit(editor, id, "Add curve point", &ch.with(color, next));
                }
            }
        }
        dragging(editor, &r, NAME, |editor| {
            let Some(p) = r.interact_pointer_pos() else { return };
            let (x, y) = from_screen(p);
            let y = y.clamp(0.0, ch.ceiling());
            let mut current = points.clone();
            if r.drag_started() {
                self.selected = match nearest(p) {
                    Some(i) => Some(i),
                    None => match insert(&current, x.clamp(0.0, ch.last_x()), y) {
                        Some((next, i)) => { current = next; Some(i) }
                        None => None,
                    },
                };
            }
            let Some(i) = self.selected.filter(|&i| i < current.len()) else { return };
            if r.dragged() || r.drag_started() {
                move_point(&mut current, i, x, y, ch.last_x());
                commit(editor, id, NAME, &ch.with(color, current));
            }
        });
        if r.drag_stopped() { self.selected = None; }
        ui.horizontal(|ui| {
            let changed = !ch.saved(color).is_empty();
            if ui.add_enabled(changed, egui::Button::new(format!("{}  Reset curve", icons::RESET)).small()).clicked() {
                commit(editor, id, "Reset curve", &ch.with(color, vec![]));
            }
            ui.label(egui::RichText::new(format!("{} / {MAX_POINTS} points", points.len())).size(11.5).color(theme::TEXT_DIM));
        });
        if let Some(text) = ch.hint() { hint(ui, text); }
    }

    fn draw(&self, painter: &egui::Painter, rect: Rect, points: &[CurvePoint], to_screen: &impl Fn(CurvePoint) -> Pos2) {
        let ch = self.channel;
        if ch.is_hue() {
            // The hues along the bottom, dimmed, so it is clear which colour each part of the curve changes.
            let mut mesh = egui::Mesh::default();
            for i in 0..=36 {
                let x = rect.left() + rect.width() * i as f32 / 36.0;
                let c = crate::scopes::analysis::hue_color(i as f64 * 10.0);
                let colour = Color32::from_rgb((c[0] * 105.0) as u8, (c[1] * 105.0) as u8, (c[2] * 105.0) as u8);
                mesh.colored_vertex(Pos2::new(x, rect.top()), colour);
                mesh.colored_vertex(Pos2::new(x, rect.bottom()), colour);
                if i > 0 {
                    let n = (i * 2) as u32;
                    mesh.add_triangle(n - 2, n - 1, n);
                    mesh.add_triangle(n - 1, n, n + 1);
                }
            }
            painter.add(egui::Shape::mesh(mesh));
        } else if ch.is_level() {
            // What is across: black to white for luma, grey to a vivid colour for saturation, dimmed.
            let (left, right) = if ch == Channel::LumaVsSat {
                (Color32::from_gray(10), Color32::from_gray(110))
            } else {
                (Color32::from_gray(60), Color32::from_rgb(120, 40, 40))
            };
            let mut mesh = egui::Mesh::default();
            mesh.colored_vertex(rect.left_top(), left);
            mesh.colored_vertex(rect.left_bottom(), left);
            mesh.colored_vertex(rect.right_top(), right);
            mesh.colored_vertex(rect.right_bottom(), right);
            mesh.add_triangle(0, 1, 2);
            mesh.add_triangle(1, 2, 3);
            painter.add(egui::Shape::mesh(mesh));
        } else {
            painter.rect_filled(rect, 2, Color32::BLACK);
        }
        let grid = Stroke::new(1.0_f32, Color32::from_white_alpha(40));
        for i in 0..=4 {
            let f = i as f32 / 4.0;
            painter.vline(rect.left() + rect.width() * f, rect.y_range(), grid);
            painter.hline(rect.x_range(), rect.top() + rect.height() * f, grid);
        }
        let line: Vec<Pos2> = (0..=96).map(|i| {
            let x = i as f64 / 96.0;
            to_screen(CurvePoint { x, y: ch.value(points, x).clamp(0.0, ch.ceiling()) })
        }).collect();
        painter.add(egui::Shape::line(line, Stroke::new(2.0_f32, ch.tint())));
        for (i, p) in points.iter().enumerate() {
            let on = self.selected == Some(i);
            painter.circle(to_screen(*p), 5.0, if on { theme::AMBER } else { Color32::BLACK }, Stroke::new(2.0_f32, Color32::WHITE));
        }
    }
}

/// The points with a new one at (x, y), kept in x order, and where it went; on a point's own x that point moves
/// instead. None when the curve is full.
fn insert(points: &[CurvePoint], x: f64, y: f64) -> Option<(Vec<CurvePoint>, usize)> {
    if points.len() >= MAX_POINTS { return None; }
    let mut next = points.to_vec();
    if let Some(i) = next.iter().position(|p| (p.x - x).abs() < 0.0001) {
        next[i].y = y;
        return Some((next, i));
    }
    let at = next.iter().position(|p| p.x > x).unwrap_or(next.len());
    next.insert(at, CurvePoint { x, y });
    Some((next, at))
}

/// Moves a point, keeping it between its neighbours (so the points stay in order).
fn move_point(points: &mut [CurvePoint], i: usize, x: f64, y: f64, last_x: f64) {
    let low = if i == 0 { 0.0 } else { points[i - 1].x + 0.0001 };
    let high = if i + 1 == points.len() { last_x } else { points[i + 1].x - 0.0001 };
    let x = if low <= high { x.clamp(low, high) } else { points[i].x };
    points[i] = CurvePoint { x, y };
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pts(list: &[(f64, f64)]) -> Vec<CurvePoint> { list.iter().map(|&(x, y)| CurvePoint { x, y }).collect() }

    #[test]
    fn points_are_added_in_order_and_stay_between_neighbours() {
        let start = pts(&[(0.0, 0.0), (0.5, 0.5), (1.0, 1.0)]);
        let (next, at) = insert(&start, 0.25, 0.4).unwrap();
        assert_eq!((at, next[1]), (1, CurvePoint { x: 0.25, y: 0.4 }));
        // On an existing point's x: that point moves up or down instead.
        let (same, at) = insert(&start, 0.5, 0.9).unwrap();
        assert_eq!((same.len(), at, same[1].y), (3, 1, 0.9));
        let full = pts(&(0..MAX_POINTS).map(|i| (i as f64 / 16.0, 0.0)).collect::<Vec<_>>());
        assert!(insert(&full, 0.99, 0.5).is_none());
        let mut p = start.clone();
        move_point(&mut p, 1, 1.4, 0.2, 1.0);
        assert!(p[1].x < 1.0 && p[1].x > 0.99 && p[1].y == 0.2);
        move_point(&mut p, 0, -0.3, 0.1, 1.0);
        assert_eq!(p[0].x, 0.0);
        // The hue curve's last point stays short of a full turn.
        let mut h = pts(&[(0.0, 1.0), (0.5, 1.0)]);
        move_point(&mut h, 1, 2.0, 1.5, 0.9999);
        assert_eq!(h[1].x, 0.9999);
    }

    #[test]
    fn untouched_curves_start_from_the_ipads_points() {
        let c = ColorAdjustment::default();
        assert_eq!(Channel::Luma.points(&c).len(), 3);
        assert_eq!(Channel::Hue.points(&c).len(), 6);
        // Those points change nothing until moved.
        assert!(ToneCurve { points: Channel::Red.points(&c) }.value(0.3) - 0.3 < 1e-12);
        assert_eq!(HueCurve { points: Channel::Hue.points(&c) }.value(0.3), 1.0);
        let edited = Channel::Green.with(&c, pts(&[(0.0, 0.1), (1.0, 0.9)]));
        assert_eq!(Channel::Green.saved(&edited).len(), 2);
        assert!(Channel::Luma.saved(&edited).is_empty());
    }

    #[test]
    fn the_hue_and_saturation_curves_start_flat_and_land_in_their_own_curve() {
        let c = ColorAdjustment::default();
        for ch in [Channel::HueVsHue, Channel::HueVsLuma, Channel::LumaVsSat, Channel::SatVsSat] {
            let points = ch.points(&c);
            assert!(points.iter().all(|p| p.y == 1.0), "{ch:?} starts with no change");
            assert_eq!(ch.value(&points, 0.3), 1.0);
            assert_eq!(ch.ceiling(), 2.0);
        }
        assert_eq!(Channel::HueVsHue.last_x(), 0.9999);
        assert_eq!(Channel::LumaVsSat.last_x(), 1.0);
        let edited = Channel::SatVsSat.with(&c, pts(&[(0.5, 1.0), (1.0, 0.4)]));
        assert_eq!(edited.grade.curves.saturation_vs_saturation.points.len(), 2);
        assert!(edited.grade.curves.hue_vs_saturation.points.is_empty());
        assert!((Channel::SatVsSat.value(&Channel::SatVsSat.saved(&edited), 1.0) - 0.4).abs() < 1e-12);
    }
}
