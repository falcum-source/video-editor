//! What a title's words get around them, drawn from the words' own picture (so it is the same in the Program monitor
//! and the export, which both draw titles through the export driver): an outline, a solid offset "3D" shadow in a
//! darker colour (`extrude`), a glow and a soft shadow. Sizes are fractions of the letters' size, as in TitleContent.
//!
//! Also the "snap" coming in of the game-dialogue captions: on its first frame the line is 5 % larger and blurred,
//! and it settles within the in-time; `wordSnap` builds the line up word by word, snapping as each word is said.

use super::color::to_linear;
use super::image::Image;
use editor_core::Time;
use serde_json::Value;

/// A colour from the project file, linear and not premultiplied.
fn colour(v: Option<&Value>) -> Option<[f32; 4]> {
    let v = v?;
    let c = |k: &str| v.get(k).and_then(Value::as_f64).map(|x| x.clamp(0.0, 1.0) as f32);
    let a = c("alpha").unwrap_or(1.0);
    if a <= 0.0 { return None; }
    Some([to_linear(c("red")?), to_linear(c("green")?), to_linear(c("blue")?), a])
}

fn number(t: &Value, key: &str, default: f64) -> f64 {
    t.get(key).and_then(Value::as_f64).filter(|v| v.is_finite()).unwrap_or(default)
}

/// Everything drawn around the words. Anything None isn't drawn.
#[derive(Clone, Debug, PartialEq)]
pub struct Decor {
    /// Colour and width (font sizes).
    pub outline: Option<([f32; 4], f32)>,
    /// Colour and offset (font sizes, right and down).
    pub extrude: Option<([f32; 4], f32, f32)>,
    /// Colour and radius (font sizes).
    pub glow: Option<([f32; 4], f32)>,
    /// Colour, softness and offset (font sizes).
    pub shadow: Option<([f32; 4], f32, f32, f32)>,
}

impl Decor {
    /// The title's outline, extrude, glow and shadow; None when it has none of them.
    pub fn read(title: &Value) -> Option<Decor> {
        let f = |k: &str, d: f64| number(title, k, d) as f32;
        let outline = colour(title.get("outline")).map(|c| (c, f("outlineWidth", 0.08).clamp(0.0, 0.5))).filter(|o| o.1 > 0.0);
        let extrude = colour(title.get("extrude")).map(|c| (c, f("extrudeOffsetX", 0.05).clamp(-0.5, 0.5), f("extrudeOffsetY", 0.05).clamp(-0.5, 0.5)));
        let glow = colour(title.get("glow")).map(|c| (c, f("glowRadius", 0.25).clamp(0.0, 1.0))).filter(|g| g.1 > 0.0);
        let shadow = colour(title.get("shadow")).map(|c| (c, f("shadowRadius", 0.15).clamp(0.0, 1.0),
            f("shadowOffsetX", 0.0).clamp(-1.0, 1.0), f("shadowOffsetY", 0.06).clamp(-1.0, 1.0)));
        (outline.is_some() || extrude.is_some() || glow.is_some() || shadow.is_some()).then_some(Decor { outline, extrude, glow, shadow })
    }

    /// How far (pixels) the decoration can reach past the letters.
    fn reach(&self, font: f32) -> usize {
        let o = self.outline.map_or(0.0, |o| o.1);
        let e = self.extrude.map_or(0.0, |e| e.1.abs().max(e.2.abs()));
        let g = self.glow.map_or(0.0, |g| g.1 * 2.0);
        let s = self.shadow.map_or(0.0, |s| s.1 * 2.0 + s.2.abs().max(s.3.abs()));
        ((o + e + g.max(s)) * font).ceil() as usize + 3
    }
}

/// The box (x0, y0, x1, y1) round what the picture covers, grown by `margin` and kept inside it.
fn covered(img: &Image, margin: usize) -> Option<(usize, usize, usize, usize)> {
    let (mut x0, mut y0, mut x1, mut y1) = (usize::MAX, usize::MAX, 0, 0);
    for y in 0..img.height {
        for x in 0..img.width {
            if img.at(x, y)[3] > 0.002 { x0 = x0.min(x); x1 = x1.max(x + 1); y0 = y0.min(y); y1 = y1.max(y + 1); }
        }
    }
    (x0 < x1).then(|| (x0.saturating_sub(margin), y0.saturating_sub(margin), (x1 + margin).min(img.width), (y1 + margin).min(img.height)))
}

/// Squared distance to the nearest set cell along one line (Felzenszwalb and Huttenlocher).
fn line_distance(f: &[f32], out: &mut [f32], v: &mut [usize], z: &mut [f32]) {
    let n = f.len();
    let mut k = 0;
    v[0] = 0;
    z[0] = f32::NEG_INFINITY;
    z[1] = f32::INFINITY;
    for q in 1..n {
        loop {
            let p = v[k];
            let s = ((f[q] + (q * q) as f32) - (f[p] + (p * p) as f32)) / (2.0 * q as f32 - 2.0 * p as f32);
            if s <= z[k] && k > 0 { k -= 1; continue; }
            if s <= z[k] { v[0] = q; z[0] = f32::NEG_INFINITY; z[1] = f32::INFINITY; k = 0; break; }
            k += 1;
            v[k] = q;
            z[k] = s;
            z[k + 1] = f32::INFINITY;
            break;
        }
    }
    k = 0;
    for (q, o) in out.iter_mut().enumerate() {
        while z[k + 1] < q as f32 { k += 1; }
        let d = q as f32 - v[k] as f32;
        *o = d * d + f[v[k]];
    }
}

/// Distance (pixels) from each cell to the nearest cell that is at least half covered.
fn distance(mask: &[f32], w: usize, h: usize) -> Vec<f32> {
    const FAR: f32 = 1e12;
    let mut d: Vec<f32> = mask.iter().map(|&a| if a >= 0.5 { 0.0 } else { FAR }).collect();
    let n = w.max(h);
    let (mut f, mut out, mut v, mut z) = (vec![0.0; n], vec![0.0; n], vec![0usize; n], vec![0.0; n + 1]);
    for x in 0..w {
        for y in 0..h { f[y] = d[y * w + x]; }
        line_distance(&f[..h], &mut out[..h], &mut v, &mut z);
        for y in 0..h { d[y * w + x] = out[y]; }
    }
    for y in 0..h {
        f[..w].copy_from_slice(&d[y * w..y * w + w]);
        line_distance(&f[..w], &mut out[..w], &mut v, &mut z);
        d[y * w..y * w + w].copy_from_slice(&out[..w]);
    }
    d.iter().map(|v| v.sqrt()).collect()
}

/// A soft copy of `mask`: three box blurs, which come close to a Gaussian of `radius`.
fn soften(mask: &[f32], w: usize, h: usize, radius: f32) -> Vec<f32> {
    let r = ((radius / 3.0_f32.sqrt()).round() as usize).max(1);
    let mut a = mask.to_vec();
    let mut b = vec![0.0; a.len()];
    for _ in 0..3 {
        for y in 0..h {
            let row = &a[y * w..y * w + w];
            let mut sum: f32 = row[..r.min(w)].iter().sum();
            for x in 0..w {
                if x + r < w { sum += row[x + r]; }
                if x > r { sum -= row[x - r - 1]; }
                b[y * w + x] = sum / (2 * r + 1) as f32;
            }
        }
        for x in 0..w {
            let mut sum: f32 = (0..r.min(h)).map(|y| b[y * w + x]).sum();
            for y in 0..h {
                if y + r < h { sum += b[(y + r) * w + x]; }
                if y > r { sum -= b[(y - r - 1) * w + x]; }
                a[y * w + x] = sum / (2 * r + 1) as f32;
            }
        }
    }
    a
}

/// `mask` moved by (dx, dy) pixels (bilinear), clear where it comes from outside.
fn shifted(mask: &[f32], w: usize, h: usize, dx: f32, dy: f32) -> Vec<f32> {
    let get = |x: isize, y: isize| if x < 0 || y < 0 || x >= w as isize || y >= h as isize { 0.0 } else { mask[y as usize * w + x as usize] };
    let (fx, fy) = (dx.floor(), dy.floor());
    let (tx, ty) = (dx - fx, dy - fy);
    let mut out = vec![0.0; mask.len()];
    for y in 0..h {
        for x in 0..w {
            let (sx, sy) = (x as isize - fx as isize, y as isize - fy as isize);
            let a = get(sx, sy) * (1.0 - tx) + get(sx - 1, sy) * tx;
            let b = get(sx, sy - 1) * (1.0 - tx) + get(sx - 1, sy - 1) * tx;
            out[y * w + x] = a * (1.0 - ty) + b * ty;
        }
    }
    out
}

/// The words with their decoration, the same size as `words` (premultiplied, clear round it).
pub fn decorate(words: &Image, d: &Decor, font: f32) -> Image {
    let Some((x0, y0, x1, y1)) = covered(words, d.reach(font)) else { return words.clone() };
    let (w, h) = (x1 - x0, y1 - y0);
    let fill: Vec<[f32; 4]> = (y0..y1).flat_map(|y| (x0..x1).map(move |x| (x, y))).map(|(x, y)| words.at(x, y)).collect();
    let letters: Vec<f32> = fill.iter().map(|p| p[3]).collect();
    // The letters with their outline: the shape the extrude, glow and shadow are made from.
    let (body, ring) = match d.outline {
        Some((_, width)) => {
            let r = width * font;
            let dist = distance(&letters, w, h);
            let grown: Vec<f32> = dist.iter().zip(&letters).map(|(&dd, &a)| (r + 0.5 - dd).clamp(0.0, 1.0).max(a)).collect();
            (grown.clone(), Some(grown))
        }
        None => (letters.clone(), None),
    };
    // The extrude: the body pushed out along its offset, one pixel at a time, so it reads as solid.
    let extrude = d.extrude.map(|(c, ox, oy)| {
        let (dx, dy) = (ox * font, oy * font);
        let steps = dx.abs().max(dy.abs()).ceil().max(1.0) as usize;
        let mut solid = vec![0.0f32; body.len()];
        for i in 1..=steps {
            let k = i as f32 / steps as f32;
            for (s, v) in solid.iter_mut().zip(shifted(&body, w, h, dx * k, dy * k)) { *s = s.max(v); }
        }
        (c, solid)
    });
    let whole: Vec<f32> = match &extrude { Some((_, s)) => body.iter().zip(s).map(|(a, b)| a.max(*b)).collect(), None => body.clone() };
    let glow = d.glow.map(|(c, r)| (c, soften(&body, w, h, r * font)));
    let shadow = d.shadow.map(|(c, r, ox, oy)| (c, soften(&shifted(&whole, w, h, ox * font, oy * font), w, h, (r * font).max(1.0))));

    let mut out = Image::new(words.width, words.height);
    let over = |dst: &mut [f32; 4], c: [f32; 4], a: f32| {
        let a = (a * c[3]).clamp(0.0, 1.0);
        if a <= 0.0 { return; }
        for i in 0..3 { dst[i] = c[i] * a + dst[i] * (1.0 - a); }
        dst[3] = a + dst[3] * (1.0 - a);
    };
    for y in 0..h {
        for x in 0..w {
            let i = y * w + x;
            let mut p = [0.0f32; 4];
            if let Some((c, s)) = &shadow { over(&mut p, *c, s[i]); }
            // A glow adds light: twice as strong near the letters, fading out.
            if let Some((c, g)) = &glow { over(&mut p, *c, (g[i] * 1.6).min(1.0)); }
            if let Some((c, s)) = &extrude { over(&mut p, *c, s[i]); }
            if let (Some((c, _)), Some(r)) = (d.outline, &ring) { over(&mut p, c, r[i]); }
            let f = fill[i];
            for k in 0..3 { p[k] = f[k] + p[k] * (1.0 - f[3]); }
            p[3] = f[3] + p[3] * (1.0 - f[3]);
            *out.px.get_mut((y + y0) * words.width + x + x0).unwrap() = p;
        }
    }
    out
}

/// A snapping title: whether it builds up by words, and how long each snap takes.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Snap { pub per_word: bool, pub length: Time }

impl Snap {
    pub fn read(title: &Value) -> Option<Snap> {
        let a = title.get("animation")?;
        let per_word = match a.get("inStyle")?.as_str()? { "snap" => false, "wordSnap" => true, _ => return None };
        let length = a.get("inDuration").and_then(|v| serde_json::from_value::<Time>(v.clone()).ok()).unwrap_or(Time::seconds(0.04));
        Some(Snap { per_word, length: length.clamp(Time::ZERO, Time::seconds(1.0)) })
    }

    /// The title's timed words (as shown: in capitals when it asks for them) and when each is said (its source
    /// time). Empty when it isn't built up by words or its words have no timing.
    pub fn words(&self, title: &Value) -> Vec<(String, Time)> {
        if !self.per_word { return vec![]; }
        let upper = title.get("uppercase").and_then(Value::as_bool) == Some(true);
        title.get("words").and_then(Value::as_array).map(|ws| ws.iter().filter_map(|w| {
            let text = w.get("text")?.as_str()?;
            Some((if upper { text.to_uppercase() } else { text.to_string() }, serde_json::from_value::<Time>(w.get("start")?.clone()).ok()?))
        }).collect()).unwrap_or_default()
    }

    /// How far a snap that started `since` ago has settled (0…1); None once it has.
    pub fn progress(&self, since: Time) -> Option<f64> {
        (since >= Time::ZERO && since < self.length && self.length > Time::ZERO).then(|| since.as_seconds() / self.length.as_seconds())
    }
}

/// How many of `words` are said `at` (as TitleAnimation.swift: a word shows from when it is said).
pub fn said(words: &[(String, Time)], at: Time) -> usize { words.iter().take_while(|w| w.1 <= at).count() }

/// The first and last column with something drawn in them.
pub fn ink_columns(img: &Image) -> Option<(usize, usize)> {
    let (mut a, mut b) = (usize::MAX, 0);
    for y in 0..img.height {
        for x in 0..img.width {
            if img.at(x, y)[3] > 0.004 { a = a.min(x); b = b.max(x); }
        }
    }
    (a <= b).then_some((a, b))
}

/// The picture moved `dx` whole pixels across (clear where it comes from outside).
pub fn shifted_across(img: &Image, dx: isize) -> Image {
    if dx == 0 { return img.clone(); }
    Image::generate(img.width, img.height, |x, y| img.or_clear(x as isize - dx, y as isize))
}

/// `top` over `under` (premultiplied), the same size.
pub fn over(under: &Image, top: &Image) -> Image {
    let mut out = under.clone();
    for (d, s) in out.px.iter_mut().zip(&top.px) {
        let k = 1.0 - s[3];
        for i in 0..4 { d[i] = s[i] + d[i] * k; }
    }
    out
}

/// Only the columns from `from` on.
pub fn from_column(img: &Image, from: usize) -> Image {
    Image::generate(img.width, img.height, |x, y| if x >= from { img.at(x, y) } else { [0.0; 4] })
}

/// A snap `p` (0…1) of the way through: 5 % larger and motion-blurred outwards from its middle at first (the blur
/// about 4 % of the letters' size), settling with an out-cubic ease, as TitleAnimation.swift's `.snap`.
pub fn snapped(img: &Image, p: f64, font: f32) -> Image {
    let settle = 1.0 - (1.0 - p.clamp(0.0, 1.0)).powi(3);
    if settle >= 1.0 { return img.clone(); }
    let k = (1.0 + 0.05 * (1.0 - settle)) as f32;
    let blur = (1.0 - settle) as f32 * 0.04 * font;
    let Some((mx, my)) = super::title_motion::words_centre(img) else { return img.clone() };
    let taps = if blur >= 0.5 { 7 } else { 1 };
    Image::generate(img.width, img.height, |x, y| {
        // Where this pixel comes from at the scale now, then smeared back towards the middle along its ray.
        let (dx, dy) = (x as f32 + 0.5 - mx, y as f32 + 0.5 - my);
        let (sx, sy) = (dx / k + mx, dy / k + my);
        let len = (dx * dx + dy * dy).sqrt().max(1e-3);
        let (ux, uy) = (dx / len, dy / len);
        let mut sum = [0.0f32; 4];
        for i in 0..taps {
            let d = if taps == 1 { 0.0 } else { blur * i as f32 / (taps - 1) as f32 };
            let c = img.sample_clear(sx - ux * d, sy - uy * d);
            for j in 0..4 { sum[j] += c[j]; }
        }
        sum.map(|v| v / taps as f32)
    })
}

/// Whether a clip should fade at its end: only when no clip on its track starts as it ends (a change of speaker
/// cuts straight to the next caption).
pub fn ends_a_line(track: &editor_core::Track, clip: &editor_core::Clip, frame: Time) -> bool {
    !track.clips.iter().any(|c| c.id != clip.id && (c.start - clip.end()).0.abs() <= frame.0)
}

/// A title's in and out as the whole picture moves: a snapping caption snaps itself (`snapped`), and only fades out
/// at the end of a line.
pub fn animation_for(project: &editor_core::Project, clip: &editor_core::Clip, mut a: super::look::TitleAnimation, frame: Time) -> super::look::TitleAnimation {
    if clip.title.as_ref().and_then(Snap::read).is_none() { return a; }
    a.in_style = super::look::TitleIn::None;
    let track = project.tracks.iter().find(|tr| tr.clips.iter().any(|c| c.id == clip.id));
    if track.is_some_and(|tr| !ends_a_line(tr, clip, frame)) { a.out_style = super::look::TitleOut::None; }
    a
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn letter() -> Image {
        // A white square "letter" in the middle of a clear picture.
        Image::generate(80, 60, |x, y| if (30..50).contains(&x) && (20..40).contains(&y) { [1.0; 4] } else { [0.0; 4] })
    }

    #[test]
    fn nothing_to_draw_without_colours() {
        assert!(Decor::read(&json!({"outlineWidth": 0.1})).is_none());
        assert!(Decor::read(&json!({"outline": {"red": 1, "green": 0, "blue": 0, "alpha": 1}})).is_some());
    }

    #[test]
    fn outline_extrude_and_glow_go_round_the_letters() {
        let d = Decor::read(&json!({
            "outline": {"red": 1, "green": 0, "blue": 0, "alpha": 1}, "outlineWidth": 0.2,
            "extrude": {"red": 0.4, "green": 0, "blue": 0, "alpha": 1}, "extrudeOffsetX": 0.25, "extrudeOffsetY": 0.25,
        })).unwrap();
        let out = decorate(&letter(), &d, 20.0);
        // The letter stays white; the outline is red just outside it; the extrude is dark red down and right.
        assert_eq!(out.at(40, 30), [1.0; 4]);
        let ring = out.at(27, 30);
        assert!(ring[0] > 0.9 && ring[1] < 0.05 && ring[3] > 0.9, "{ring:?}");
        let deep = out.at(56, 46);
        assert!(deep[3] > 0.9 && deep[0] < 0.5 && deep[0] > 0.05, "{deep:?}");
        // Nothing up and left beyond the outline.
        assert_eq!(out.at(20, 10)[3], 0.0);
    }

    #[test]
    fn glow_spreads_softly() {
        let d = Decor::read(&json!({"glow": {"red": 0, "green": 1, "blue": 1, "alpha": 1}, "glowRadius": 0.5})).unwrap();
        let out = decorate(&letter(), &d, 20.0);
        let near = out.at(28, 30)[3];
        let far = out.at(18, 30)[3];
        assert!(near > far && far > 0.0 && near < 1.0, "{near} {far}");
    }

    #[test]
    fn distance_is_euclidean() {
        let mut m = vec![0.0; 25];
        m[12] = 1.0;
        let d = distance(&m, 5, 5);
        assert_eq!(d[12], 0.0);
        assert!((d[0] - 8.0f32.sqrt()).abs() < 1e-5 && (d[14] - 2.0).abs() < 1e-5);
    }

    #[test]
    fn snap_settles_and_builds_by_words() {
        let t = json!({"animation": {"inStyle": "wordSnap", "inDuration": Time::seconds(0.04)}, "uppercase": true,
            "words": [{"text": "here", "start": Time::seconds(1.0), "duration": Time::seconds(0.2)},
                      {"text": "we", "start": Time::seconds(1.3), "duration": Time::seconds(0.1)},
                      {"text": "go", "start": Time::seconds(1.5), "duration": Time::seconds(0.2)}]});
        let s = Snap::read(&t).unwrap();
        assert!(s.per_word);
        let words = s.words(&t);
        assert_eq!(words[0], ("HERE".to_string(), Time::seconds(1.0)));
        assert_eq!(said(&words, Time::seconds(0.99)), 0);
        assert_eq!(said(&words, Time::seconds(1.4)), 2);
        assert_eq!(said(&words, Time::seconds(2.0)), 3);
        assert_eq!(s.progress(Time::seconds(0.02)), Some(0.5));
        assert_eq!(s.progress(Time::seconds(0.04)), None);
        let img = letter();
        assert_eq!(snapped(&img, 1.0, 20.0).px, img.px);
        let first = snapped(&img, 0.0, 20.0);
        // Larger at first: covers a little past the letter's edge.
        assert!(first.at(29, 30)[3] > 0.0 && first.px != img.px);
        assert!(Snap::read(&json!({"animation": {"inStyle": "pop"}})).is_none());
        assert_eq!(ink_columns(&img), Some((30, 49)));
        assert_eq!(ink_columns(&shifted_across(&img, -5)), Some((25, 44)));
        assert_eq!(ink_columns(&from_column(&img, 40)), Some((40, 49)));
    }
}

#[cfg(test)]
mod look_check {
    /// Writes CAPTION_LOOK_PNG: blocky stand-in letters with the Game dialogue look, red and cyan, over grey.
    #[test]
    #[ignore]
    fn write_sample() {
        let Some(out) = std::env::var_os("CAPTION_LOOK_PNG") else { return };
        let (w, h) = (640usize, 240usize);
        let font = 60.0f32;
        // "OH" in blocks: an O ring and an H.
        let letters = super::Image::generate(w, h, |x, y| {
            let (x, y) = (x as f32, y as f32);
            let o = { let (dx, dy) = ((x - 230.0) / 26.0, (y - 70.0) / 32.0); let r = (dx * dx + dy * dy).sqrt(); (0.55..1.0).contains(&r) };
            let hh = (280.0..296.0).contains(&x) && (38.0..102.0).contains(&y) || (320.0..336.0).contains(&x) && (38.0..102.0).contains(&y)
                || (280.0..336.0).contains(&x) && (62.0..76.0).contains(&y);
            if o || hh { [1.0; 4] } else { [0.0; 4] }
        });
        let mut canvas = vec![[0.25f32, 0.27, 0.3, 1.0]; w * h];
        for (row, speaker) in [(0usize, 0i64), (1, 1)] {
            let (r, g, b) = if speaker == 0 { (0.878, 0.063, 0.118) } else { (0.098, 0.784, 0.902) };
            let c = serde_json::json!({"red": r, "green": g, "blue": b, "alpha": 1.0});
            let dark = serde_json::json!({"red": r * 0.55, "green": g * 0.55, "blue": b * 0.55, "alpha": 1.0});
            let mut title = serde_json::json!({"outline": c, "outlineWidth": 0.07, "extrude": dark, "extrudeOffsetX": 0.05,
                "extrudeOffsetY": 0.05, "shadow": {"red": 0, "green": 0, "blue": 0, "alpha": 0.55}, "shadowRadius": 0.3,
                "shadowOffsetX": 0.02, "shadowOffsetY": 0.08});
            if speaker == 1 { title["glow"] = c.clone(); title["glowRadius"] = serde_json::json!(0.35); }
            let d = super::Decor::read(&title).unwrap();
            let img = super::decorate(&letters, &d, font);
            for y in 0..120 { for x in 0..w {
                let s = img.at(x, y);
                let c = &mut canvas[(y + row * 120) * w + x];
                for i in 0..3 { c[i] = s[i] + c[i] * (1.0 - s[3]); }
            } }
        }
        let bytes: Vec<u8> = canvas.iter().flat_map(|p| [0, 1, 2].map(|i| (crate::render::color::to_display(p[i]).clamp(0.0, 1.0) * 255.0) as u8)).collect();
        image::save_buffer(out, &bytes, w as u32, h as u32, image::ColorType::Rgb8).unwrap();
    }
}
