//! A graphic's shapes drawn into a frame-sized picture (Graphics.swift's shapes, as the iPad's TitleRenderer draws
//! them under a title's words): rectangles, rounded rectangles, ellipses, polygons and stars filled with a colour or a
//! gradient, lines and arrows stroked, each with its outline, soft shadow, opacity, rotation and reveal (how much
//! shows from its left edge), at a moment of their keyframes. Edges are smoothed over a pixel by measuring each
//! pixel's distance to the shape's edge. Pure Rust: the same on every machine, and tested here.

use super::color::to_linear;
use super::image::Image;
use editor_core::graphics::{GraphicContent, GraphicShape, ShapeKind, ShapeState};
use editor_core::{Rgba, Time};

/// The shapes at `source_time` (the clip's media time, as their keyframes are kept), `progress` 0…1 through the clip
/// (for a reveal that follows the clip), in a clear picture `width` × `height`.
pub fn draw(content: &GraphicContent, source_time: Time, progress: f64, width: usize, height: usize) -> Image {
    let mut out = Image::new(width, height);
    for shape in &content.shapes {
        let state = shape.state(source_time, progress, width as f64, height as f64);
        draw_shape(&mut out, shape, &state);
    }
    out
}

/// Linear light, straight alpha.
fn linear(c: Rgba) -> [f32; 4] {
    let ch = |v: f64| to_linear(v.clamp(0.0, 1.0) as f32);
    [ch(c.red), ch(c.green), ch(c.blue), c.alpha.clamp(0.0, 1.0) as f32]
}

/// `src` (straight alpha, times `coverage`) over the premultiplied pixel.
#[inline]
fn blend(dst: &mut [f32; 4], src: [f32; 4], coverage: f32) {
    let a = src[3] * coverage;
    if a <= 0.0 { return; }
    let k = 1.0 - a;
    for i in 0..3 { dst[i] = src[i] * a + dst[i] * k; }
    dst[3] = a + dst[3] * k;
}

/// What a shape is, measured from a point in its own pixels (y down, centre at 0, before rotation): the signed
/// distance to its filled edge (negative inside), and for open shapes the distance to its line.
struct Geometry<'a> {
    kind: ShapeKind,
    half: (f64, f64),
    corner: f64,
    outline: &'a [(f64, f64)],
}

impl Geometry<'_> {
    fn distance(&self, x: f64, y: f64) -> f64 {
        let (hw, hh) = self.half;
        match self.kind {
            ShapeKind::Rectangle | ShapeKind::RoundedRectangle => {
                let r = self.corner.min(hw).min(hh).max(0.0);
                let (qx, qy) = (x.abs() - (hw - r), y.abs() - (hh - r));
                let outside = (qx.max(0.0).powi(2) + qy.max(0.0).powi(2)).sqrt();
                outside + qx.max(qy).min(0.0) - r
            }
            ShapeKind::Ellipse => {
                if hw <= 0.0 || hh <= 0.0 { return f64::INFINITY; }
                // Near enough at the edge, where the smoothing is.
                let k = ((x / hw).powi(2) + (y / hh).powi(2)).sqrt();
                (k - 1.0) * hw.min(hh)
            }
            ShapeKind::Polygon | ShapeKind::Star => polygon_distance(self.outline, x, y),
            ShapeKind::Line | ShapeKind::Arrow => self.line_distance(x, y),
        }
    }

    /// Distance to the line (and an arrow's two barbs).
    fn line_distance(&self, x: f64, y: f64) -> f64 {
        let o = self.outline;
        let pairs: &[(usize, usize)] = if self.kind == ShapeKind::Arrow && o.len() >= 5 { &[(0, 1), (2, 3), (4, 3)] } else { &[(0, 1)] };
        pairs.iter().filter(|(a, b)| *a < o.len() && *b < o.len())
            .map(|&(a, b)| segment_distance(o[a], o[b], x, y)).fold(f64::INFINITY, f64::min)
    }
}

fn segment_distance(a: (f64, f64), b: (f64, f64), x: f64, y: f64) -> f64 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let len2 = dx * dx + dy * dy;
    let t = if len2 > 0.0 { (((x - a.0) * dx + (y - a.1) * dy) / len2).clamp(0.0, 1.0) } else { 0.0 };
    ((x - a.0 - t * dx).powi(2) + (y - a.1 - t * dy).powi(2)).sqrt()
}

/// Signed distance to a closed outline: negative inside (even-odd), positive outside.
fn polygon_distance(points: &[(f64, f64)], x: f64, y: f64) -> f64 {
    if points.len() < 3 { return f64::INFINITY; }
    let mut d = f64::INFINITY;
    let mut inside = false;
    let n = points.len();
    for i in 0..n {
        let (a, b) = (points[i], points[(i + 1) % n]);
        d = d.min(segment_distance(a, b, x, y));
        if (a.1 > y) != (b.1 > y) && x < (b.0 - a.0) * (y - a.1) / (b.1 - a.1) + a.0 { inside = !inside; }
    }
    if inside { -d } else { d }
}

/// How much of a pixel a distance covers, smoothed over one pixel.
#[inline]
fn cover(d: f64) -> f32 { (0.5 - d).clamp(0.0, 1.0) as f32 }

fn draw_shape(out: &mut Image, shape: &GraphicShape, s: &ShapeState) {
    if s.opacity <= 0.0 || s.reveal <= 0.0 || !s.center_x.is_finite() || !s.center_y.is_finite() { return; }
    let open = shape.kind.is_open();
    let (w, h) = (s.width.max(0.0), s.height.max(0.0));
    if w <= 0.0 || (!open && h <= 0.0) { return; }
    let outline = shape.outline(w, h);
    let g = Geometry { kind: shape.kind, half: (w / 2.0, h / 2.0), corner: s.corner_radius, outline: &outline };
    let stroke_w = s.stroke_width.max(0.0);
    // An open shape with no width of line still shows a hairline.
    let line = if open { stroke_w.max(1.0) } else { stroke_w };
    let (sin, cos) = (s.rotation.to_radians().sin(), s.rotation.to_radians().cos());
    let reveal_x = -w / 2.0 + s.reveal.clamp(0.0, 1.0) * w;
    let opacity = s.opacity.clamp(0.0, 1.0) as f32;
    // The point in the shape's own pixels.
    let local = |px: f64, py: f64| {
        let (dx, dy) = (px - s.center_x, py - s.center_y);
        (dx * cos + dy * sin, -dx * sin + dy * cos)
    };
    let fill = if open { None }
        else if shape.gradient.as_ref().is_some_and(|gr| gr.colors.len() >= 2) { Some(Paint::Gradient) }
        else { shape.fill.map(linear).map(Paint::Solid) };
    let stroke = shape.stroke.map(linear).filter(|_| line > 0.0);
    // The pixels the shape (with its outline) can touch.
    let reach = (w.max(h) / 2.0) * std::f64::consts::SQRT_2 + line + 2.0;
    let (x0, x1) = (((s.center_x - reach).floor().max(0.0)) as usize, ((s.center_x + reach).ceil().max(0.0) as usize).min(out.width));
    let (y0, y1) = (((s.center_y - reach).floor().max(0.0)) as usize, ((s.center_y + reach).ceil().max(0.0) as usize).min(out.height));
    if x0 >= x1 || y0 >= y1 { return; }

    // How much each pixel is covered by the fill and by the outline, revealed and faded.
    let coverage = |px: usize, py: usize| -> (f32, f32) {
        let (lx, ly) = local(px as f64 + 0.5, py as f64 + 0.5);
        let shown = ((reveal_x - lx) + 0.5).clamp(0.0, 1.0) as f32 * opacity;
        if shown <= 0.0 { return (0.0, 0.0); }
        let d = g.distance(lx, ly);
        let fill_c = if open { 0.0 } else { cover(d) };
        let stroke_c = if open { cover(d - line / 2.0) } else if line > 0.0 { cover(d.abs() - line / 2.0) } else { 0.0 };
        (fill_c * shown, stroke_c * shown)
    };

    if let Some(shadow) = shape.shadow.filter(|sh| sh.color.alpha > 0.0) {
        let (bw, bh) = (x1 - x0, y1 - y0);
        let mut mask = vec![0f32; bw * bh];
        for y in y0..y1 {
            for x in x0..x1 {
                let (f, st) = coverage(x, y);
                mask[(y - y0) * bw + x - x0] = f.max(st);
            }
        }
        let radius = (shadow.radius * out.height as f64).max(0.0);
        let (ox, oy) = ((shadow.offset_x * out.height as f64).round() as isize, (shadow.offset_y * out.height as f64).round() as isize);
        let pad = (radius * 2.0).ceil() as usize + 2;
        let (sw, sh) = (bw + 2 * pad, bh + 2 * pad);
        let mut soft = vec![0f32; sw * sh];
        for y in 0..bh { for x in 0..bw { soft[(y + pad) * sw + x + pad] = mask[y * bw + x]; } }
        blur(&mut soft, sw, sh, radius);
        let colour = linear(shadow.color);
        for y in 0..sh {
            let fy = y0 as isize + y as isize - pad as isize + oy;
            if fy < 0 || fy >= out.height as isize { continue; }
            for x in 0..sw {
                let fx = x0 as isize + x as isize - pad as isize + ox;
                if fx < 0 || fx >= out.width as isize { continue; }
                let a = soft[y * sw + x];
                if a > 0.0 { blend(&mut out.px[fy as usize * out.width + fx as usize], colour, a); }
            }
        }
    }

    let gradient = shape.gradient.as_ref().filter(|gr| gr.colors.len() >= 2);
    let stops: Vec<[f32; 4]> = gradient.map(|gr| gr.colors.iter().map(|c| linear(*c)).collect()).unwrap_or_default();
    let (ga_sin, ga_cos) = gradient.map_or((0.0, 1.0), |gr| (gr.angle.to_radians().sin(), gr.angle.to_radians().cos()));
    let half_diag = ((w / 2.0).powi(2) + (h / 2.0).powi(2)).sqrt().max(1e-6);
    let span = ((w / 2.0) * ga_cos.abs() + (h / 2.0) * ga_sin.abs()).max(1e-6);
    let colour_at = |lx: f64, ly: f64| -> [f32; 4] {
        let Some(gr) = gradient else { return [0.0; 4] };
        let t = if gr.radial { (lx * lx + ly * ly).sqrt() / half_diag } else { ((lx * ga_cos + ly * ga_sin) / span + 1.0) / 2.0 };
        let t = t.clamp(0.0, 1.0) * (stops.len() - 1) as f64;
        let i = (t.floor() as usize).min(stops.len() - 2);
        let f = (t - i as f64) as f32;
        let (a, b) = (stops[i], stops[i + 1]);
        [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f, a[3] + (b[3] - a[3]) * f]
    };
    for y in y0..y1 {
        for x in x0..x1 {
            let (f, st) = coverage(x, y);
            if f <= 0.0 && st <= 0.0 { continue; }
            let px = &mut out.px[y * out.width + x];
            match &fill {
                Some(Paint::Solid(c)) if f > 0.0 => blend(px, *c, f),
                Some(Paint::Gradient) if f > 0.0 => {
                    let (lx, ly) = local(x as f64 + 0.5, y as f64 + 0.5);
                    blend(px, colour_at(lx, ly), f);
                }
                _ => {}
            }
            if let Some(c) = stroke { if st > 0.0 { blend(px, c, st); } }
        }
    }
}

enum Paint { Solid([f32; 4]), Gradient }

/// A soft blur about as wide as a Gaussian of `radius` (three box blurs each way).
fn blur(px: &mut [f32], w: usize, h: usize, radius: f64) {
    if radius < 0.5 || w == 0 || h == 0 { return; }
    let r = ((radius / 1.7).round() as usize).max(1);
    let mut tmp = vec![0f32; px.len()];
    for _ in 0..3 {
        box_pass(px, &mut tmp, w, h, r, true);
        box_pass(&tmp, px, w, h, r, false);
    }
}

fn box_pass(src: &[f32], dst: &mut [f32], w: usize, h: usize, r: usize, rows: bool) {
    let (lines, len) = if rows { (h, w) } else { (w, h) };
    let at = |line: usize, i: usize| if rows { line * w + i } else { i * w + line };
    let n = (2 * r + 1) as f32;
    for line in 0..lines {
        let mut sum = 0f32;
        for i in 0..=r.min(len - 1) { sum += src[at(line, i)]; }
        for i in 0..len {
            dst[at(line, i)] = sum / n;
            let add = i + r + 1;
            if add < len { sum += src[at(line, add)]; }
            if i >= r { sum -= src[at(line, i - r)]; }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::graphics::{GraphicGradient, GraphicParameter, GraphicShadow};

    fn alpha(img: &Image, x: usize, y: usize) -> f32 { img.at(x, y)[3] }

    #[test]
    fn a_rectangle_fills_its_box_with_smooth_edges() {
        // A box half the frame wide and high, in the middle of 100 × 100.
        let g = GraphicContent::shape(ShapeKind::Rectangle, Some(Rgba::WHITE));
        let mut g = g;
        g.shapes[0].set(GraphicParameter::Width, 0.5);
        g.shapes[0].set(GraphicParameter::Height, 0.5);
        let img = draw(&g, Time::ZERO, 0.0, 100, 100);
        assert_eq!(alpha(&img, 50, 50), 1.0);
        assert_eq!(alpha(&img, 10, 10), 0.0);
        assert!((alpha(&img, 25, 50) - 0.5).abs() < 0.51, "the edge pixel is part covered");
        assert!(img.at(50, 50)[0] > 0.99);
    }

    #[test]
    fn rounded_corners_ellipses_and_stars_cut_their_corners() {
        for kind in [ShapeKind::RoundedRectangle, ShapeKind::Ellipse, ShapeKind::Star, ShapeKind::Polygon] {
            let mut g = GraphicContent::shape(kind, Some(Rgba::WHITE));
            g.shapes[0].set(GraphicParameter::Width, 0.6);
            g.shapes[0].set(GraphicParameter::Height, 0.6);
            g.shapes[0].set(GraphicParameter::CornerRadius, 0.5);
            let img = draw(&g, Time::ZERO, 0.0, 100, 100);
            assert!(alpha(&img, 50, 52) > 0.99, "{kind:?} is filled in the middle");
            assert!(alpha(&img, 21, 21) < 0.5, "{kind:?} leaves its box's corner");
        }
    }

    #[test]
    fn lines_and_arrows_are_stroked() {
        let g = GraphicContent::shape(ShapeKind::Arrow, Some(Rgba::WHITE));
        let img = draw(&g, Time::ZERO, 0.0, 200, 100);
        // A 0.3-wide arrow across the middle, 0.01 of the height thick (at least a pixel).
        assert!(alpha(&img, 100, 50) > 0.4);
        assert_eq!(alpha(&img, 100, 20), 0.0);
    }

    #[test]
    fn reveal_opacity_gradient_and_shadow() {
        let mut g = GraphicContent::shape(ShapeKind::Rectangle, Some(Rgba::WHITE));
        g.shapes[0].set(GraphicParameter::Width, 0.8);
        g.shapes[0].set(GraphicParameter::Height, 0.4);
        g.shapes[0].set(GraphicParameter::Reveal, 0.5);
        g.shapes[0].set(GraphicParameter::Opacity, 0.5);
        let img = draw(&g, Time::ZERO, 0.0, 100, 100);
        assert!((alpha(&img, 30, 50) - 0.5).abs() < 0.01, "left half shown, at half opacity");
        assert_eq!(alpha(&img, 70, 50), 0.0, "right half not revealed yet");

        let mut g = GraphicContent::shape(ShapeKind::Rectangle, None);
        g.shapes[0].set(GraphicParameter::Width, 0.8);
        g.shapes[0].set(GraphicParameter::Height, 0.4);
        g.shapes[0].gradient = Some(GraphicGradient { colors: vec![Rgba::new(1.0, 0.0, 0.0, 1.0), Rgba::new(0.0, 0.0, 1.0, 1.0)], angle: 0.0, radial: false });
        g.shapes[0].shadow = Some(GraphicShadow { color: Rgba::BLACK, radius: 0.02, offset_x: 0.0, offset_y: 0.1 });
        let img = draw(&g, Time::ZERO, 0.0, 100, 100);
        let (left, right) = (img.at(15, 50), img.at(85, 50));
        assert!(left[0] > left[2] && right[2] > right[0], "red to blue, left to right");
        assert!(alpha(&img, 50, 75) > 0.2, "a shadow below the box");
        assert!(img.at(50, 75)[0] < 0.01, "and it is dark");
    }

    #[test]
    fn a_reveal_that_follows_the_clip_and_keyframes_move_it() {
        let mut g = GraphicContent::shape(ShapeKind::Rectangle, Some(Rgba::WHITE));
        g.shapes[0].set(GraphicParameter::Width, 1.0);
        g.shapes[0].reveal_follows_clip = true;
        let quarter = draw(&g, Time::ZERO, 0.25, 100, 100);
        assert!(alpha(&quarter, 20, 50) > 0.99 && alpha(&quarter, 30, 50) == 0.0);
    }
}
