//! Putting a clip's finished picture in the frame (`Compositor.place`), with the clip's own movement blurred over
//! the shutter when it has a motion blur (`MotionBlur.place`).

use super::image::Image;
use crate::export::plan::{placement, Affine};
use editor_core::{ClipTransform, Time};

/// A rectangle in the frame's pixels (y down), edges not rounded.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect { pub x0: f32, pub y0: f32, pub x1: f32, pub y1: f32 }

impl Rect {
    pub fn frame(width: usize, height: usize) -> Rect { Rect { x0: 0.0, y0: 0.0, x1: width as f32, y1: height as f32 } }

    pub fn union(&self, o: &Rect) -> Rect {
        Rect { x0: self.x0.min(o.x0), y0: self.y0.min(o.y0), x1: self.x1.max(o.x1), y1: self.y1.max(o.y1) }
    }

    pub fn contains(&self, o: &Rect) -> bool { self.x0 <= o.x0 && self.y0 <= o.y0 && self.x1 >= o.x1 && self.y1 >= o.y1 }

    pub fn grown(&self, by: f32) -> Rect { Rect { x0: self.x0 - by, y0: self.y0 - by, x1: self.x1 + by, y1: self.y1 + by } }

    /// The whole pixels it touches inside a `width` × `height` frame: (x0, y0, x1, y1), ends excluded.
    pub fn pixels(&self, width: usize, height: usize) -> (usize, usize, usize, usize) {
        let clamp = |v: f32, hi: usize| if v.is_nan() { 0 } else { v.clamp(0.0, hi as f32) as usize };
        (clamp(self.x0.floor(), width), clamp(self.y0.floor(), height), clamp(self.x1.ceil(), width), clamp(self.y1.ceil(), height))
    }

    /// Where a `w` × `h` picture's corners go, as a box.
    pub fn of(m: &Affine, w: f64, h: f64) -> Rect {
        let corners = [m.apply(0.0, 0.0), m.apply(w, 0.0), m.apply(0.0, h), m.apply(w, h)];
        let (mut r, mut first) = (Rect { x0: 0.0, y0: 0.0, x1: 0.0, y1: 0.0 }, true);
        for (x, y) in corners {
            let c = Rect { x0: x as f32, y0: y as f32, x1: x as f32, y1: y as f32 };
            r = if first { c } else { r.union(&c) };
            first = false;
        }
        r
    }
}

/// A picture in the frame: the frame's size, clear outside `bounds` (the placed picture's box, which may reach
/// past the frame).
#[derive(Clone, Debug, PartialEq)]
pub struct Placed {
    pub img: Image,
    pub bounds: Rect,
}

impl Placed {
    /// Whether the picture covers the whole frame (to a pixel): it is then moved with its edges going on, so no
    /// black shows (TransitionRenderer's `fills`).
    pub fn fills(&self) -> bool { self.bounds.grown(1.0).contains(&Rect::frame(self.img.width, self.img.height)) }

    /// The pixels worth drawing.
    pub fn area(&self) -> (usize, usize, usize, usize) { self.bounds.pixels(self.img.width, self.img.height) }
}

/// The picture drawn into a clear frame of `size` by `m` (picture pixels to frame pixels), read between its
/// pixels with soft edges. A picture drawn much smaller is first halved, so it doesn't shimmer.
pub fn place(src: &Image, size: (usize, usize), m: &Affine) -> Placed {
    let mut out = Image::new(size.0, size.1);
    let bounds = Rect::of(m, src.width as f64, src.height as f64);
    draw_into(&mut out, src, m, 1.0);
    Placed { img: out, bounds }
}

/// Adds `weight` × the placed picture into `out`.
fn draw_into(out: &mut Image, src: &Image, m: &Affine, weight: f32) {
    if src.is_empty() { return; }
    let mut picture = std::borrow::Cow::Borrowed(src);
    let mut m = *m;
    loop {
        let (sx, sy) = m.scales();
        if sx.min(sy) >= 0.5 || picture.width < 4 || picture.height < 4 { break; }
        let half = picture.halved();
        m = m.for_smaller(picture.width as f64 / half.width as f64);
        picture = std::borrow::Cow::Owned(half);
    }
    // Not scaled or turned and on whole pixels (most video): copied, nothing to read between pixels.
    let whole = |v: f64| (v - v.round()).abs() < 1e-9;
    if m.a == 1.0 && m.d == 1.0 && m.b == 0.0 && m.c == 0.0 && whole(m.tx) && whole(m.ty) {
        let (dx, dy) = (m.tx.round() as isize, m.ty.round() as isize);
        let picture = &*picture;
        out.map(|x, y, p| {
            let s = picture.or_clear(x as isize - dx, y as isize - dy);
            [p[0] + s[0] * weight, p[1] + s[1] * weight, p[2] + s[2] * weight, p[3] + s[3] * weight]
        });
        return;
    }
    let Some(inv) = m.inverse() else { return };
    let area = Rect::of(&m, picture.width as f64, picture.height as f64).grown(1.0).pixels(out.width, out.height);
    let (x0, y0, x1, y1) = area;
    if x0 >= x1 || y0 >= y1 { return; }
    let picture = &*picture;
    out.map(|x, y, p| {
        if x < x0 || x >= x1 || y < y0 || y >= y1 { return p; }
        let (u, v) = inv.apply(x as f64 + 0.5, y as f64 + 0.5);
        let s = picture.sample_clear(u as f32, v as f32);
        [p[0] + s[0] * weight, p[1] + s[1] * weight, p[2] + s[2] * weight, p[3] + s[3] * weight]
    });
}

/// The most copies a moving picture is drawn as.
const MAX_SAMPLES: usize = 16;

/// The picture placed by the clip's settings at `time`, blurred along its own movement over the shutter
/// when the clip's place is animated (`MotionBlur.place`). `shutter`: one frame and the share of it the shutter is
/// open, in degrees; None when there is no motion blur or the place isn't animated. `transform` gives the clip's
/// (animated) settings at a timeline time.
pub fn motion_blurred(src: &Image, size: (usize, usize), time: Time, shutter: Option<(Time, f64)>,
                      transform: impl Fn(Time) -> ClipTransform, original: f64) -> Placed {
    let place_at = |t: &ClipTransform| placement((src.width as f64, src.height as f64), (size.0 as f64, size.1 as f64), t, original);
    let still = place_at(&transform(time));
    let Some((frame, angle)) = shutter.filter(|s| s.1 > 0.0) else { return place(src, size, &still) };
    if src.is_empty() { return place(src, size, &still); }
    let open = frame.scaled(angle / 360.0);
    let first = time - open.scaled(0.5);
    let at = |share: f64| place_at(&transform(first + open.scaled(share)));
    // How far the picture's corners travel while the shutter is open (through the middle, for turns).
    let (a, mid, b) = (at(0.0), at(0.5), at(1.0));
    let (w, h) = (src.width as f64, src.height as f64);
    let mut travel = 0.0f64;
    for (x, y) in [(0.0, 0.0), (w, 0.0), (0.0, h), (w, h)] {
        let (pa, pm, pb) = (a.apply(x, y), mid.apply(x, y), b.apply(x, y));
        travel = travel.max((pm.0 - pa.0).hypot(pm.1 - pa.1) + (pb.0 - pm.0).hypot(pb.1 - pm.1));
    }
    // About one copy every two pixels of travel.
    let count = MAX_SAMPLES.min((travel / 2.0).ceil() as usize);
    if count <= 1 { return place(src, size, &still); }
    let mut out = Image::new(size.0, size.1);
    let mut bounds: Option<Rect> = None;
    // The copies added up and divided by their number: where only some cover a pixel it becomes partly see-through,
    // as a moving edge should.
    for i in 0..count {
        let m = at((i as f64 + 0.5) / count as f64);
        draw_into(&mut out, src, &m, 1.0 / count as f32);
        let r = Rect::of(&m, w, h);
        bounds = Some(bounds.map_or(r, |b| b.union(&r)));
    }
    Placed { img: out, bounds: bounds.unwrap_or(Rect::frame(0, 0)) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::FitMode;

    fn plain(scale: f64, x: f64) -> ClipTransform { ClipTransform { x, y: 0.0, scale, rotation: 0.0, fit: FitMode::Fit } }

    #[test]
    fn placing_fits_and_moves() {
        let src = Image::filled(4, 4, [1.0; 4]);
        // Fitted into an 8 × 4 frame: a 4 × 4 square in the middle.
        let m = placement((4.0, 4.0), (8.0, 4.0), &plain(1.0, 0.0), 0.0);
        let p = place(&src, (8, 4), &m);
        assert_eq!(p.bounds, Rect { x0: 2.0, y0: 0.0, x1: 6.0, y1: 4.0 });
        assert_eq!((p.img.at(1, 1), p.img.at(3, 1), p.img.at(6, 2)), ([0.0; 4], [1.0; 4], [0.0; 4]));
        assert!(!p.fills());
        assert_eq!(p.area(), (2, 0, 6, 4));
        // Much smaller: halved first, still the same light.
        let big = Image::filled(64, 64, [0.5; 4]);
        let m = placement((64.0, 64.0), (8.0, 8.0), &plain(1.0, 0.0), 0.0);
        let p = place(&big, (8, 8), &m);
        assert!(p.fills());
        for px in &p.img.px { assert!((px[0] - 0.5).abs() < 1e-5); }
    }

    #[test]
    fn moving_pictures_blur_along_their_path() {
        let src = Image::filled(4, 4, [1.0; 4]);
        // Moving right a frame width per second, at 10 frames a second: 8 pixels a frame in a 80-pixel frame.
        let moving = |t: Time| plain(0.25, t.as_seconds() - 0.5);
        let frame = Time::seconds(0.1);
        let p = motion_blurred(&src, (80, 16), Time::seconds(0.5), Some((frame, 180.0)), moving, 0.0);
        // A 4-pixel open shutter: the trailing and leading edges are partly see-through, the middle solid.
        let a: Vec<f32> = (30..50).map(|x| p.img.at(x, 8)[3]).collect();
        assert!(a.iter().any(|v| *v > 0.05 && *v < 0.95), "{a:?}");
        assert!(a.iter().any(|v| (*v - 1.0).abs() < 1e-4));
        let total: f32 = (0..80).map(|x| p.img.at(x, 8)[3]).sum();
        assert!((total - 4.0).abs() < 0.1, "{total}");
        // Not animated, or no shutter: placed once.
        let still = motion_blurred(&src, (80, 16), Time::seconds(0.5), None, moving, 0.0);
        assert_eq!(still, place(&src, (80, 16), &placement((4.0, 4.0), (80.0, 16.0), &moving(Time::seconds(0.5)), 0.0)));
        let none = motion_blurred(&src, (80, 16), Time::seconds(0.5), Some((frame, 0.0)), moving, 0.0);
        assert_eq!(none, still);
    }
}
