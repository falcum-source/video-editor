//! The gaming and short-form transitions (TransitionRenderer.swift): each clip of a transition is drawn on its own,
//! already placed in the frame, then moved, blurred or hidden by how far along the (eased) transition is. The
//! older five (dissolve, dips, wipes) are done by the compositor itself.

use super::blur;
use super::color::to_linear;
use super::effects::{glitch, motion, Affine2};
use super::image::Image;
use super::place::{Placed, Rect};
use editor_core::{Time, TransitionDirection, TransitionKind as K};

fn smoothstep(a: f64, b: f64, x: f64) -> f64 {
    let t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// Every pixel times `alpha` (Core Image's alpha-only colour matrix on premultiplied pixels).
fn faded(mut p: Placed, alpha: f64) -> Placed {
    if alpha < 0.999 {
        let a = alpha as f32;
        p.img.px.iter_mut().for_each(|v| *v = v.map(|c| c * a));
    }
    p
}

/// The direction as a step, y down.
fn vector(d: TransitionDirection) -> (f32, f32) {
    match d {
        TransitionDirection::Left => (-1.0, 0.0),
        TransitionDirection::Right => (1.0, 0.0),
        TransitionDirection::Up => (0.0, -1.0),
        TransitionDirection::Down => (0.0, 1.0),
    }
}

/// One clip's placed picture during a transition, `e` (eased, 0…1) of the way through, at timeline `time`.
/// None: not drawn now.
pub fn apply(p: &Placed, kind: K, incoming: bool, e: f64, time: Time) -> Option<Placed> {
    let (w, h) = (p.img.width, p.img.height);
    let (wf, hf) = (w as f32, h as f32);
    let frame = Rect::frame(w, h);
    let pixel_scale = hf / 1080.0;
    // 0 at the ends, 1 at the cut.
    let bump = 1.0 - (2.0 * e - 1.0).abs();
    // A picture that fills the frame has its edges stretched when it is moved or shrunk, so no black shows; a
    // smaller one (a picture in picture) keeps its own edges.
    let fills = p.fills();
    let edges: fn(&Image, f32, f32) -> [f32; 4] = if fills { Image::sample } else { Image::sample_clear };
    let centre = (wf / 2.0, hf / 2.0);
    // The two pictures change over near the cut: the incoming one fades in over the outgoing.
    let change_over = || -> Option<f64> {
        if incoming { return Some(smoothstep(0.45, 0.55, e)); }
        if e < 0.55 { Some(1.0) } else { None }
    };
    let moved_bounds = |m: &Affine2| {
        let corners = [(p.bounds.x0, p.bounds.y0), (p.bounds.x1, p.bounds.y0), (p.bounds.x0, p.bounds.y1), (p.bounds.x1, p.bounds.y1)];
        let mut r: Option<Rect> = None;
        for (x, y) in corners {
            let (nx, ny) = (m.a * x + m.c * y + m.tx, m.b * x + m.d * y + m.ty);
            let c = Rect { x0: nx, y0: ny, x1: nx, y1: ny };
            r = Some(r.map_or(c, |r| r.union(&c)));
        }
        if fills { frame } else { r.unwrap_or(frame) }
    };
    match kind {
        K::ZoomIn | K::ZoomOut => {
            let alpha = change_over().filter(|a| *a > 0.001)?;
            // Each picture zooms through the cut: in, the outgoing grows and the incoming grows into place.
            let exponent = if incoming { 2.0 * (1.0 - e) } else { -2.0 * e };
            let scale = 2f64.powf(if kind == K::ZoomIn { -exponent } else { exponent }) as f32;
            let m = Affine2::around(centre, scale, 0.0);
            let mut img = m.warp(&p.img, edges);
            let amount = 70.0 * bump as f32 * pixel_scale;
            if amount >= 0.5 { img = blur::zoom(&img, centre, amount); }
            Some(faded(Placed { img, bounds: moved_bounds(&m) }, alpha))
        }
        K::Spin => {
            let alpha = change_over().filter(|a| *a > 0.001)?;
            // Half a turn out, half a turn in, a little zoomed in at the cut to hide the corners.
            let angle = ((if incoming { e - 1.0 } else { e }) * std::f64::consts::PI) as f32;
            let scale = (1.0 + 0.6 * bump) as f32;
            let m = Affine2::around(centre, scale, angle);
            let mut img = m.warp(&p.img, edges);
            if bump > 0.02 { img = blur::spin(&img, centre, 0.5 * bump as f32, 16, edges); }
            let bounds = if fills { frame } else { moved_bounds(&m).grown(8.0) };
            Some(faded(Placed { img, bounds }, alpha))
        }
        K::WhipPanLeft | K::WhipPanRight | K::WhipPanUp | K::WhipPanDown | K::SlideLeft | K::SlideRight | K::SlideUp
        | K::SlideDown | K::PushLeft | K::PushRight | K::PushUp | K::PushDown => {
            let Some(direction) = kind.direction() else { return Some(p.clone()) };
            let is_slide = matches!(kind, K::SlideLeft | K::SlideRight | K::SlideUp | K::SlideDown);
            // A slide brings the incoming picture over the outgoing one, which stays.
            if is_slide && !incoming { return Some(p.clone()); }
            let (sx, sy) = vector(direction);
            let distance = if sx != 0.0 { wf } else { hf };
            let along = (if incoming { e - 1.0 } else { e }) as f32 * distance;
            let m = Affine2::around(centre, 1.0, 0.0).then_move(sx * along, sy * along);
            let mut img = m.warp(&p.img, Image::sample_clear);
            let mut bounds = {
                let b = p.bounds;
                Rect { x0: b.x0 + sx * along, y0: b.y0 + sy * along, x1: b.x1 + sx * along, y1: b.y1 + sy * along }
            };
            if matches!(kind, K::WhipPanLeft | K::WhipPanRight | K::WhipPanUp | K::WhipPanDown) {
                let radius = 120.0 * bump as f32 * pixel_scale;
                if radius >= 0.5 {
                    img = if sx != 0.0 { blur::along_line(&img, radius, 1.0, 0.0) } else { blur::along_line(&img, radius, 0.0, 1.0) };
                    bounds = bounds.grown(radius);
                }
            }
            Some(Placed { img, bounds })
        }
        K::Glitch => {
            // A hard cut in the middle, hidden by a glitch that peaks there.
            if if incoming { e < 0.5 } else { e >= 0.5 } { return None; }
            let strength = bump.powf(0.7) as f32;
            if strength <= 0.02 { return Some(p.clone()); }
            let step = motion::glitch_step(time, 24.0, 3.0);
            let seed = (step % 100_003) as f32 / 100.0;
            let shift = 80.0 * pixel_scale;
            let mut img = glitch(&p.img, seed, strength, 64.0 * pixel_scale, shift * strength, 1.5 * shift * strength, 24.0 * pixel_scale);
            let amount = 24.0 * pixel_scale * strength;
            let src = img.clone();
            img.map(|x, y, _| {
                let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
                // Offset (amount, 0) in Core Image's coordinates: along x either way.
                let r = edges(&src, px + amount, py);
                let g = src.at(x, y);
                let b = edges(&src, px - amount, py);
                [r[0], g[1], b[2], g[3].max(r[3]).max(b[3])]
            });
            Some(Placed { img, bounds: if fills { frame } else { p.bounds } })
        }
        K::Flash => {
            if if incoming { e < 0.5 } else { e >= 0.5 } { return None; }
            // White at the cut, with a bloom that spreads as it brightens.
            let k = (bump * bump) as f32;
            let mut out = p.clone();
            if k > 0.01 {
                out.img = blur::bloom(&out.img, 30.0 * pixel_scale, 1.2 * k);
                out.img.px.iter_mut().for_each(|v| {
                    let a = v[3];
                    for c in v.iter_mut().take(3) { *c = k * a + *c * (1.0 - k); }
                });
            }
            Some(out)
        }
        K::LightLeak => {
            // A cross dissolve under warm light that sweeps across the frame.
            let mut out = p.clone();
            let strength = bump.clamp(0.0, 1.0) as f32;
            let reach = wf.max(hf);
            let pe = e as f32;
            // Two soft lights: centre (share of the width, share of the height from the bottom), radius, colour.
            let lights = [((-0.2 + 1.3 * pe, 0.75 - 0.3 * pe), 0.7, [1.0, 0.55, 0.15]),
                          ((1.2 - 1.1 * pe, 0.2 + 0.4 * pe), 0.55, [1.0, 0.3, 0.45])];
            let light = |x: f32, y: f32, l: &((f32, f32), f32, [f32; 3])| -> [f32; 4] {
                let (cx, cy) = (l.0 .0 * wf, hf - l.0 .1 * hf);
                let t = ((x - cx).hypot(y - cy) / (l.1 * reach)).clamp(0.0, 1.0);
                let a = strength * (1.0 - t);
                let c = l.2.map(|v| to_linear(v * strength) * a);
                [c[0], c[1], c[2], a]
            };
            let screen = |s: [f32; 4], b: [f32; 4]| -> [f32; 4] { std::array::from_fn(|k| s[k] + b[k] - s[k] * b[k]) };
            out.img.map(|x, y, pic| {
                if pic[3] <= 0.0 { return pic; }
                let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
                let leak = screen(light(px, py, &lights[0]), light(px, py, &lights[1]));
                // Screened over the picture, kept only where the picture is.
                screen(leak, pic).map(|v| v * pic[3])
            });
            Some(if incoming { faded(out, e) } else { out })
        }
        K::LumaFade => {
            // The incoming clip shows through from its brightest parts to its darkest.
            if !incoming { return Some(p.clone()); }
            let mut out = p.clone();
            let (progress, softness) = (e as f32, 0.2f32);
            out.img.map(|_, _, s| {
                if s[3] <= 0.0 { return s; }
                let luma = (s[0] * 0.2126 + s[1] * 0.7152 + s[2] * 0.0722) / s[3];
                let edge = 1.0 - progress * (1.0 + softness);
                let t = ((luma - edge) / softness).clamp(0.0, 1.0);
                let shown = t * t * (3.0 - 2.0 * t);
                s.map(|v| v * shown)
            });
            Some(out)
        }
        // The older kinds are drawn by the compositor.
        K::CrossDissolve | K::DipToBlack | K::DipToWhite | K::WipeLeft | K::WipeRight => Some(p.clone()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn full(w: usize, h: usize) -> Placed {
        Placed { img: Image::generate(w, h, |x, _| { let v = x as f32 / w as f32; [v, v, v, 1.0] }), bounds: Rect::frame(w, h) }
    }

    #[test]
    fn at_the_ends_pictures_are_as_they_were() {
        let p = full(32, 18);
        let t = Time::ZERO;
        for kind in [K::ZoomIn, K::ZoomOut, K::Spin, K::WhipPanLeft, K::SlideUp, K::PushDown, K::Glitch, K::Flash, K::LightLeak, K::LumaFade] {
            // The outgoing picture at the start and the incoming one at the end are untouched.
            let out = apply(&p, kind, false, 0.0, t).unwrap();
            let inc = apply(&p, kind, true, 1.0, t).unwrap();
            for (a, b) in out.img.px.iter().chain(&inc.img.px).zip(p.img.px.iter().chain(&p.img.px)) {
                for k in 0..4 { assert!((a[k] - b[k]).abs() < 1e-4, "{kind:?}: {a:?} vs {b:?}"); }
            }
        }
    }

    #[test]
    fn who_shows_when() {
        let p = full(16, 9);
        // Hard cuts in the middle.
        for kind in [K::Glitch, K::Flash] {
            assert!(apply(&p, kind, true, 0.4, Time::ZERO).is_none());
            assert!(apply(&p, kind, false, 0.6, Time::ZERO).is_none());
            assert!(apply(&p, kind, true, 0.6, Time::ZERO).is_some());
        }
        // Zooms change over near the cut.
        assert!(apply(&p, K::ZoomIn, false, 0.6, Time::ZERO).is_none());
        assert!(apply(&p, K::ZoomIn, true, 0.3, Time::ZERO).is_none());
        assert!(apply(&p, K::ZoomOut, true, 0.5, Time::ZERO).is_some());
        // A slide moves only the incoming picture: halfway, it covers the right half (sliding left).
        assert_eq!(apply(&p, K::SlideLeft, false, 0.5, Time::ZERO).unwrap(), p);
        let half = apply(&p, K::SlideLeft, true, 0.5, Time::ZERO).unwrap();
        assert_eq!((half.img.at(2, 4)[3], half.img.at(12, 4)[3]), (0.0, 1.0));
        assert_eq!(half.img.at(12, 4), p.img.at(4, 4));
        // A push moves the outgoing one out the other way.
        let out = apply(&p, K::PushDown, false, 0.5, Time::ZERO).unwrap();
        assert_eq!(out.img.at(3, 1)[3], 0.0);
        assert!((out.img.at(3, 6)[0] - p.img.at(3, 2)[0]).abs() < 1e-5);
        // Luma fade shows the bright parts first.
        let l = apply(&p, K::LumaFade, true, 0.5, Time::ZERO).unwrap();
        assert!(l.img.at(15, 4)[3] > 0.5 && l.img.at(0, 4)[3] < 0.01);
        // The flash peaks white at the cut.
        let f = apply(&p, K::Flash, false, 0.4999, Time::ZERO).unwrap();
        assert!(f.img.at(0, 4)[0] > 0.99);
    }
}
