//! How a whole title comes in and goes out (EditorCore's TitleAnimation.swift `layout`, drawn as TitleRenderer
//! draws it): faded, scaled around the middle of its words and slid by a share of its font size. The title's
//! picture (the frame's size, clear around the words) is moved before its effects are drawn, as on the iPad.
//!
//! Not drawn here: the word-by-word styles (typewriter, word pop, karaoke, punch) and the emphasised words' larger
//! size, which need each word's place in the text. Titles with those show all their words at rest.

use super::image::Image;
use super::look::{TitleAnimation, TitleIn, TitleOut};
use editor_core::Time;

/// The whole title at one moment: `TitleFrameState` without its words.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TitleState {
    pub opacity: f64,
    pub scale: f64,
    /// In font sizes; y down.
    pub offset_y: f64,
}

impl TitleState {
    pub const REST: TitleState = TitleState { opacity: 1.0, scale: 1.0, offset_y: 0.0 };
    pub fn is_at_rest(&self) -> bool { *self == TitleState::REST }
}

/// `Ease` in TitleAnimation.swift.
pub mod ease {
    use editor_core::Time;

    pub fn progress(elapsed: Time, length: Time) -> f64 {
        if length <= Time::ZERO { return if elapsed >= Time::ZERO { 1.0 } else { 0.0 }; }
        (elapsed.0 as f64 / length.0 as f64).clamp(0.0, 1.0)
    }
    pub fn out_cubic(t: f64) -> f64 { 1.0 - (1.0 - t).powi(3) }
    pub fn in_out(t: f64) -> f64 { if t < 0.5 { 4.0 * t * t * t } else { 1.0 - (-2.0 * t + 2.0).powi(3) / 2.0 } }
    pub fn out_back(t: f64) -> f64 {
        let (c1, c3) = (1.70158, 2.70158);
        1.0 + c3 * (t - 1.0).powi(3) + c1 * (t - 1.0).powi(2)
    }
    pub fn in_back(t: f64) -> f64 {
        let (c1, c3) = (1.70158, 2.70158);
        c3 * t * t * t - c1 * t * t
    }
    pub fn out_bounce(t: f64) -> f64 {
        let (n1, d1) = (7.5625, 2.75);
        if t < 1.0 / d1 { return n1 * t * t; }
        if t < 2.0 / d1 { let u = t - 1.5 / d1; return n1 * u * u + 0.75; }
        if t < 2.5 / d1 { let u = t - 2.25 / d1; return n1 * u * u + 0.9375; }
        let u = t - 2.625 / d1;
        n1 * u * u + 0.984375
    }
}

/// The in- and out-times kept inside the clip, shared out in proportion when they don't both fit (`outLengths`).
/// `words`: how many words have their own timing (typewriter then types by them, not over the in-time).
pub fn lengths(a: &TitleAnimation, clip_duration: Time, words: usize) -> (Time, Time) {
    let length = clip_duration.max(Time::ZERO);
    let mut i = if a.in_style == TitleIn::None || (a.in_style.is_per_word() && a.in_style != TitleIn::Typewriter) {
        Time::ZERO
    } else {
        a.in_duration.max(Time::ZERO)
    };
    if a.in_style == TitleIn::Typewriter && words > 0 { i = Time::ZERO; }
    let mut o = if a.out_style == TitleOut::None { Time::ZERO } else { a.out_duration.max(Time::ZERO) };
    if i + o > length && i + o > Time::ZERO {
        let total = (i + o).0 as f64;
        i = Time((length.0 as f64 * i.0 as f64 / total) as i64);
        o = length - i;
    }
    (i, o)
}

/// The whole title `time` after its clip starts, for a clip `clip_duration` long.
pub fn state(a: &TitleAnimation, time: Time, clip_duration: Time, words: usize) -> TitleState {
    let (len_in, len_out) = lengths(a, clip_duration, words);
    let mut s = TitleState::REST;
    // Typewriter reveals letters, which isn't drawn here; it leaves the whole title alone.
    if len_in > Time::ZERO && time < len_in && !a.in_style.is_per_word() {
        let p = ease::progress(time, len_in);
        match a.in_style {
            TitleIn::Fade => s.opacity = ease::in_out(p),
            TitleIn::Pop => {
                s.opacity = (p * 3.0).min(1.0);
                s.scale = 0.5 + 0.5 * ease::out_back(p);
            }
            TitleIn::ScaleUp => {
                s.opacity = ease::in_out(p);
                s.scale = 0.8 + 0.2 * ease::in_out(p);
            }
            TitleIn::SlideUp => {
                s.opacity = ease::in_out(p);
                s.offset_y = 1.2 * (1.0 - ease::in_out(p));
            }
            TitleIn::Bounce => {
                s.opacity = (p * 4.0).min(1.0);
                s.offset_y = -1.5 * (1.0 - ease::out_bounce(p));
            }
            // Full strength at once, 5 % larger, settling (its motion blur isn't drawn here yet).
            TitleIn::Snap => s.scale = 1.0 + 0.05 * (1.0 - ease::out_cubic(p)),
            _ => {}
        }
    }
    if len_out > Time::ZERO && time > clip_duration - len_out {
        let p = ease::progress(time - (clip_duration - len_out), len_out);
        match a.out_style {
            TitleOut::None => {}
            TitleOut::Fade => s.opacity *= 1.0 - ease::in_out(p),
            TitleOut::Pop => {
                s.opacity *= 1.0 - ease::in_out(p);
                s.scale *= (1.0 - ease::in_back(p) * 0.6).max(0.0);
            }
            TitleOut::SlideDown => {
                s.opacity *= 1.0 - ease::in_out(p);
                s.offset_y += 1.2 * ease::in_out(p);
            }
        }
    }
    s
}

/// The title's picture as `state` shows it: scaled around the middle of what it covers, slid by `offset_y` font
/// sizes, faded. Nothing is done at rest.
pub fn animate(img: &Image, s: &TitleState, font_size: f32) -> Image {
    if s.is_at_rest() { return img.clone(); }
    if s.opacity <= 0.001 || s.scale <= 0.001 { return Image::new(img.width, img.height); }
    let Some(centre) = words_centre(img) else { return img.clone() };
    let (mx, my) = centre;
    let (k, dy, a) = (s.scale as f32, s.offset_y as f32 * font_size, s.opacity as f32);
    Image::generate(img.width, img.height, |x, y| {
        let sx = (x as f32 + 0.5 - mx) / k + mx;
        let sy = (y as f32 + 0.5 - my - dy) / k + my;
        img.sample_clear(sx, sy).map(|v| v * a)
    })
}

/// The middle of the words: the middle of the box round everything the picture covers. None for an empty picture.
/// (Found once per title by the GPU renderer, which moves the title's kept picture by it.)
pub fn words_centre(img: &Image) -> Option<(f32, f32)> {
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for y in 0..img.height {
        for x in 0..img.width {
            if img.at(x, y)[3] > 0.004 { x0 = x0.min(x); x1 = x1.max(x + 1); y0 = y0.min(y); y1 = y1.max(y + 1); }
        }
    }
    (x0 < x1).then(|| ((x0 + x1) as f32 / 2.0, (y0 + y1) as f32 / 2.0))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn anim(i: TitleIn, o: TitleOut) -> TitleAnimation {
        TitleAnimation { in_style: i, out_style: o, in_duration: Time::seconds(0.4), out_duration: Time::seconds(0.4) }
    }
    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn easing_curves() {
        for f in [ease::in_out, ease::out_back, ease::in_back, ease::out_bounce] {
            assert!(f(0.0).abs() < 1e-9 && (f(1.0) - 1.0).abs() < 1e-9);
        }
        assert!(ease::out_back(0.8) > 1.0 && ease::in_back(0.2) < 0.0);
        assert_eq!(ease::in_out(0.5), 0.5);
        assert_eq!(ease::progress(s(1.0), Time::ZERO), 1.0);
        assert_eq!(ease::progress(s(-1.0), Time::ZERO), 0.0);
    }

    #[test]
    fn in_and_out() {
        let d = s(2.0);
        let a = anim(TitleIn::Fade, TitleOut::SlideDown);
        assert_eq!(state(&a, Time::ZERO, d, 0).opacity, 0.0);
        assert!((state(&a, s(0.2), d, 0).opacity - 0.5).abs() < 1e-9);
        assert!(state(&a, s(1.0), d, 0).is_at_rest());
        let end = state(&a, s(1.8), d, 0);
        assert!((end.opacity - 0.5).abs() < 1e-9 && (end.offset_y - 0.6).abs() < 1e-9);
        // Pop starts small, scale up from 0.8, slide up from below, bounce from above.
        assert!((state(&anim(TitleIn::Pop, TitleOut::None), Time::ZERO, d, 0).scale - 0.5).abs() < 1e-9);
        assert_eq!(state(&anim(TitleIn::ScaleUp, TitleOut::None), Time::ZERO, d, 0).scale, 0.8);
        assert_eq!(state(&anim(TitleIn::SlideUp, TitleOut::None), Time::ZERO, d, 0).offset_y, 1.2);
        assert_eq!(state(&anim(TitleIn::Bounce, TitleOut::None), Time::ZERO, d, 0).offset_y, -1.5);
        // Pop out shrinks.
        assert!(state(&anim(TitleIn::None, TitleOut::Pop), s(1.9), d, 0).scale < 1.0);
        // Word-by-word styles leave the whole title alone.
        assert!(state(&anim(TitleIn::Karaoke, TitleOut::None), Time::ZERO, d, 0).is_at_rest());
        assert!(state(&anim(TitleIn::Typewriter, TitleOut::None), Time::ZERO, d, 3).is_at_rest());
    }

    #[test]
    fn snap_starts_five_percent_larger_and_settles() {
        let a = TitleAnimation { in_duration: s(0.04), ..anim(TitleIn::Snap, TitleOut::None) };
        assert!((state(&a, Time::ZERO, s(2.0), 0).scale - 1.05).abs() < 1e-12);
        assert_eq!(state(&a, s(0.04), s(2.0), 0), TitleState::REST);
        assert!(TitleIn::WordSnap.is_per_word() && !TitleIn::Snap.is_per_word());
    }

    #[test]
    fn lengths_fit_in_the_clip() {
        let a = anim(TitleIn::Fade, TitleOut::Fade);
        assert_eq!(lengths(&a, s(2.0), 0), (s(0.4), s(0.4)));
        // Shared out in proportion in a short clip.
        assert_eq!(lengths(&a, s(0.4), 0), (s(0.2), s(0.2)));
        assert_eq!(lengths(&anim(TitleIn::WordPop, TitleOut::None), s(2.0), 0), (Time::ZERO, Time::ZERO));
        assert_eq!(lengths(&anim(TitleIn::Typewriter, TitleOut::None), s(2.0), 0), (s(0.4), Time::ZERO));
        assert_eq!(lengths(&anim(TitleIn::Typewriter, TitleOut::None), s(2.0), 2), (Time::ZERO, Time::ZERO));
        assert_eq!(lengths(&anim(TitleIn::Fade, TitleOut::Fade), Time::ZERO, 0), (Time::ZERO, Time::ZERO));
    }

    #[test]
    fn the_picture_moves_around_its_words() {
        let mut img = Image::new(20, 20);
        for y in 8..12 { for x in 4..8 { img.px[y * 20 + x] = [1.0; 4]; } }
        // Slid down by one font size of 5 pixels.
        let out = animate(&img, &TitleState { opacity: 1.0, scale: 1.0, offset_y: 1.0 }, 5.0);
        assert_eq!((out.at(5, 14), out.at(5, 9)), ([1.0; 4], [0.0; 4]));
        // Scaled to half around the words' middle (6, 10), faded to half.
        let out = animate(&img, &TitleState { opacity: 0.5, scale: 0.5, offset_y: 0.0 }, 5.0);
        assert_eq!((out.at(5, 9), out.at(4, 9)), ([0.5; 4], [0.0; 4]));
        assert_eq!(animate(&img, &TitleState::REST, 5.0), img);
        assert_eq!(animate(&img, &TitleState { opacity: 0.0, ..TitleState::REST }, 5.0), Image::new(20, 20));
    }
}
