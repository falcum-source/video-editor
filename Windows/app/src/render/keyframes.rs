//! Values that change over a clip: keyframes and their easing curves (Keyframes.swift), read from the clip's saved
//! JSON, and the clip's own animated settings (opacity, scale, position, turn) at a timeline time.
//!
//! Keyframe times are the clip's SOURCE time (`Clip::source_time`), so cutting, trimming or changing the speed
//! never moves a keyframe off its picture.

use editor_core::{Clip, ClipTransform, Time};
use serde_json::Value;

/// How a value goes from one keyframe to the next. Every curve but `Hold` is a cubic Bézier from (0, 0) to (1, 1),
/// as CSS `cubic-bezier()`, solved like WebKit.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Easing {
    Linear,
    Hold,
    /// 0.42, 0, 1, 1.
    EaseIn,
    /// 0, 0, 0.58, 1.
    EaseOut,
    /// Smoothstep (exactly the curve with handles 1/3, 0, 2/3, 1).
    EaseInOut,
    /// Handles kept inside x 0…1, y −1…2 when read.
    CubicBezier { x1: f64, y1: f64, x2: f64, y2: f64 },
}

impl Easing {
    /// A saved easing: a name, or `{"cubicBezier": {"x1": …}}`. Anything else (a newer name) is linear, as on the iPad.
    pub fn read(v: Option<&Value>) -> Easing {
        let Some(v) = v else { return Easing::Linear };
        if let Some(name) = v.as_str() {
            return match name {
                "hold" => Easing::Hold,
                "easeIn" => Easing::EaseIn,
                "easeOut" => Easing::EaseOut,
                "easeInOut" => Easing::EaseInOut,
                _ => Easing::Linear,
            };
        }
        let Some(p) = v.get("cubicBezier") else { return Easing::Linear };
        let n = |k: &str, fallback: f64| p.get(k).and_then(Value::as_f64).unwrap_or(fallback);
        let x = |v: f64, d: f64| if v.is_finite() { v.clamp(0.0, 1.0) } else { d };
        let y = |v: f64, d: f64| if v.is_finite() { v.clamp(-1.0, 2.0) } else { d };
        Easing::CubicBezier { x1: x(n("x1", 0.0), 0.0), y1: y(n("y1", 0.0), 0.0), x2: x(n("x2", 1.0), 1.0), y2: y(n("y2", 1.0), 1.0) }
    }

    /// The share of the way from the earlier value to the next at a share `x` of the time between them: 0 at 0,
    /// 1 at 1; a custom curve may go past 0…1 between.
    pub fn progress(self, x: f64) -> f64 {
        if x.is_nan() || x <= 0.0 { return 0.0; }
        if x >= 1.0 { return 1.0; }
        let (x1, y1, x2, y2) = match self {
            Easing::Linear => return x,
            Easing::Hold => return 0.0,
            Easing::EaseInOut => return x * x * (3.0 - 2.0 * x),
            Easing::EaseIn => (0.42, 0.0, 1.0, 1.0),
            Easing::EaseOut => (0.0, 0.0, 0.58, 1.0),
            Easing::CubicBezier { x1, y1, x2, y2 } => (x1, y1, x2, y2),
        };
        UnitBezier::new(x1, y1, x2, y2).y_at_x(x)
    }
}

/// A cubic Bézier from (0, 0) to (1, 1), solved for y at an x: a few Newton steps, then halving where they don't
/// settle (the same steps as `UnitBezier` in Keyframes.swift).
struct UnitBezier { ax: f64, bx: f64, cx: f64, ay: f64, by: f64, cy: f64 }

impl UnitBezier {
    fn new(x1: f64, y1: f64, x2: f64, y2: f64) -> UnitBezier {
        let cx = 3.0 * x1;
        let bx = 3.0 * (x2 - x1) - cx;
        let cy = 3.0 * y1;
        let by = 3.0 * (y2 - y1) - cy;
        UnitBezier { ax: 1.0 - cx - bx, bx, cx, ay: 1.0 - cy - by, by, cy }
    }
    fn x(&self, t: f64) -> f64 { ((self.ax * t + self.bx) * t + self.cx) * t }
    fn y(&self, t: f64) -> f64 { ((self.ay * t + self.by) * t + self.cy) * t }
    fn dx(&self, t: f64) -> f64 { (3.0 * self.ax * t + 2.0 * self.bx) * t + self.cx }

    fn y_at_x(&self, x: f64) -> f64 {
        let epsilon = 1e-12;
        let mut t = x;
        for _ in 0..8 {
            let error = self.x(t) - x;
            if error.abs() < epsilon { return self.y(t); }
            let slope = self.dx(t);
            if slope.abs() < 1e-9 { break; }
            t -= error / slope;
        }
        let (mut low, mut high) = (0.0, 1.0);
        t = t.clamp(low, high);
        for _ in 0..64 {
            let value = self.x(t);
            if (value - x).abs() < epsilon { break; }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2.0;
        }
        self.y(t)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Keyframe {
    pub time: Time,
    pub value: f64,
    pub easing: Easing,
}

/// A saved list of keyframes, sorted by time. Keys that aren't numbers are left out.
pub fn read_keys(v: Option<&Value>) -> Vec<Keyframe> {
    let Some(list) = v.and_then(Value::as_array) else { return vec![] };
    let mut keys: Vec<Keyframe> = list.iter().filter_map(|k| {
        let time = Time(k.get("time")?.as_i64()?);
        let value = k.get("value")?.as_f64().filter(|v| v.is_finite())?;
        Some(Keyframe { time, value, easing: Easing::read(k.get("easing")) })
    }).collect();
    // Stable: of two keys at the same time the later one in the file wins, as the edits keep them.
    keys.sort_by_key(|k| k.time);
    keys.dedup_by(|later, earlier| {
        if later.time == earlier.time { *earlier = *later; true } else { false }
    });
    keys
}

/// The value at a source time: before the first key its value, after the last its value, in between by the
/// earlier one's easing. `fallback` when there are none.
pub fn value_at(keys: &[Keyframe], t: Time, fallback: f64) -> f64 {
    let (Some(first), Some(last)) = (keys.first(), keys.last()) else { return fallback };
    if t <= first.time { return first.value; }
    if t >= last.time { return last.value; }
    // The last key at or before `t`.
    let i = keys.partition_point(|k| k.time <= t) - 1;
    let (a, b) = (keys[i], keys[i + 1]);
    let span = (b.time - a.time).0 as f64;
    let f = if span > 0.0 { (t - a.time).0 as f64 / span } else { 1.0 };
    if a.easing == Easing::Hold { return a.value; }
    a.value + (b.value - a.value) * a.easing.progress(f)
}

/// A number that may change over a clip (`Animatable`): `{"value": …, "keyframes": […]}`.
#[derive(Clone, Debug, PartialEq)]
pub struct Animatable {
    pub value: f64,
    pub keys: Vec<Keyframe>,
}

impl Animatable {
    pub fn constant(value: f64) -> Animatable { Animatable { value, keys: vec![] } }

    /// Reads one; a missing or odd value is `default`.
    pub fn read(v: Option<&Value>, default: f64) -> Animatable {
        let Some(v) = v else { return Animatable::constant(default) };
        // A bare number is accepted too (never written by the iPad, but harmless).
        if let Some(n) = v.as_f64() { return Animatable::constant(if n.is_finite() { n } else { default }); }
        let value = v.get("value").and_then(Value::as_f64).filter(|n| n.is_finite()).unwrap_or(default);
        Animatable { value, keys: read_keys(v.get("keyframes")) }
    }

    /// The value at a source time, inside `range`; `default` if it isn't a number.
    pub fn at(&self, t: Time, range: (f64, f64), default: f64) -> f64 {
        let v = value_at(&self.keys, t, self.value);
        if v.is_finite() { v.clamp(range.0, range.1) } else { default }
    }
}

/// The animation of a clip's own picture settings (ClipKeyframes). Volume is the sound's.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ClipKeys {
    pub opacity: Vec<Keyframe>,
    pub scale: Vec<Keyframe>,
    pub x: Vec<Keyframe>,
    pub y: Vec<Keyframe>,
    pub rotation: Vec<Keyframe>,
}

impl ClipKeys {
    pub fn read(clip: &Clip) -> ClipKeys {
        let k = &clip.keyframes;
        ClipKeys {
            opacity: read_keys(k.get("opacity")),
            scale: read_keys(k.get("scale")),
            x: read_keys(k.get("x")),
            y: read_keys(k.get("y")),
            rotation: read_keys(k.get("rotation")),
        }
    }

    /// Whether the clip's place in the frame changes over time.
    pub fn animates_placement(&self) -> bool {
        !self.scale.is_empty() || !self.x.is_empty() || !self.y.is_empty() || !self.rotation.is_empty()
    }

    /// A setting at a TIMELINE time: its keyframes at the clip's source time, kept inside the setting's range when
    /// animated (a curve may overshoot); the plain value when not.
    fn value(keys: &[Keyframe], clip: &Clip, t: Time, plain: f64, range: (f64, f64)) -> f64 {
        if keys.is_empty() { return plain; }
        value_at(keys, clip.source_time(t), plain).clamp(range.0, range.1)
    }

    /// The clip's opacity at a timeline time (fades not included), 0…1.
    pub fn opacity(&self, clip: &Clip, t: Time) -> f64 {
        Self::value(&self.opacity, clip, t, clip.opacity, (0.0, 1.0)).clamp(0.0, 1.0)
    }

    /// The clip's place in the frame at a timeline time.
    pub fn transform(&self, clip: &Clip, t: Time) -> ClipTransform {
        let p = &clip.transform;
        ClipTransform {
            x: Self::value(&self.x, clip, t, p.x, (-100.0, 100.0)),
            y: Self::value(&self.y, clip, t, p.y, (-100.0, 100.0)),
            scale: Self::value(&self.scale, clip, t, p.scale, (0.01, 100.0)),
            rotation: Self::value(&self.rotation, clip, t, p.rotation, (-36_000.0, 36_000.0)),
            fit: p.fit,
        }
    }
}

/// The clip's opacity at a timeline time, its keyframes included (fades not).
pub fn opacity_at(clip: &Clip, t: Time) -> f64 { ClipKeys::read(clip).opacity(clip, t) }

/// The clip's place in the frame at a timeline time, its keyframes included.
#[allow(dead_code)] // for the preview, which isn't hooked up yet
pub fn transform_at(clip: &Clip, t: Time) -> ClipTransform { ClipKeys::read(clip).transform(clip, t) }

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn s(x: f64) -> Time { Time::seconds(x) }
    fn key(t: f64, v: f64, easing: Easing) -> Keyframe { Keyframe { time: s(t), value: v, easing } }

    #[test]
    fn named_curves() {
        for e in [Easing::Linear, Easing::EaseIn, Easing::EaseOut, Easing::EaseInOut,
                  Easing::CubicBezier { x1: 0.2, y1: -0.5, x2: 0.8, y2: 1.7 }] {
            assert_eq!(e.progress(0.0), 0.0);
            assert_eq!(e.progress(1.0), 1.0);
            assert_eq!(e.progress(-3.0), 0.0);
            assert_eq!(e.progress(7.0), 1.0);
        }
        assert_eq!(Easing::Linear.progress(0.3), 0.3);
        assert_eq!(Easing::Hold.progress(0.9), 0.0);
        assert!((Easing::EaseInOut.progress(0.25) - 0.15625).abs() < 1e-12);
        // Ease in starts slowly and ease out ends slowly; they mirror each other.
        let a = Easing::EaseIn.progress(0.3);
        let b = Easing::EaseOut.progress(0.7);
        assert!(a < 0.3 && b > 0.7);
        assert!((a + b - 1.0).abs() < 1e-9);
        // CSS ease-in at x = 0.5 (the value browsers give).
        assert!((Easing::EaseIn.progress(0.5) - 0.3153).abs() < 1e-3);
        // Linear handles as a custom curve are linear.
        let lin = Easing::CubicBezier { x1: 0.0, y1: 0.0, x2: 1.0, y2: 1.0 };
        assert!((lin.progress(0.37) - 0.37).abs() < 1e-9);
        // Smoothstep is the curve with handles 1/3, 0, 2/3, 1.
        let smooth = Easing::CubicBezier { x1: 1.0 / 3.0, y1: 0.0, x2: 2.0 / 3.0, y2: 1.0 };
        for x in [0.1, 0.4, 0.8] { assert!((smooth.progress(x) - Easing::EaseInOut.progress(x)).abs() < 1e-9); }
        // A custom curve may overshoot.
        let bounce = Easing::CubicBezier { x1: 0.3, y1: 2.0, x2: 0.7, y2: 2.0 };
        assert!(bounce.progress(0.5) > 1.0);
    }

    #[test]
    fn easings_read_as_saved() {
        assert_eq!(Easing::read(Some(&json!("hold"))), Easing::Hold);
        assert_eq!(Easing::read(Some(&json!("easeInOut"))), Easing::EaseInOut);
        assert_eq!(Easing::read(Some(&json!("someday"))), Easing::Linear);
        assert_eq!(Easing::read(None), Easing::Linear);
        // Handles out of range are kept in range.
        let e = Easing::read(Some(&json!({"cubicBezier": {"x1": -1, "y1": 5, "x2": 2, "y2": -7}})));
        assert_eq!(e, Easing::CubicBezier { x1: 0.0, y1: 2.0, x2: 1.0, y2: -1.0 });
    }

    #[test]
    fn values_between_and_beyond_keys() {
        let keys = vec![key(1.0, 10.0, Easing::Linear), key(2.0, 20.0, Easing::Hold), key(3.0, 0.0, Easing::EaseInOut),
                        key(5.0, 100.0, Easing::Linear)];
        assert_eq!(value_at(&[], s(1.0), 7.0), 7.0);
        // Before the first and after the last: their values.
        assert_eq!(value_at(&keys, s(-4.0), 0.0), 10.0);
        assert_eq!(value_at(&keys, s(1.0), 0.0), 10.0);
        assert_eq!(value_at(&keys, s(5.0), 0.0), 100.0);
        assert_eq!(value_at(&keys, s(99.0), 0.0), 100.0);
        assert!((value_at(&keys, s(1.5), 0.0) - 15.0).abs() < 1e-9);
        // Held until the next key, which then counts.
        assert_eq!(value_at(&keys, s(2.99), 0.0), 20.0);
        assert_eq!(value_at(&keys, s(3.0), 0.0), 0.0);
        assert!((value_at(&keys, s(3.5), 0.0) - 100.0 * 0.15625).abs() < 1e-6);
        // One key: its value everywhere.
        assert_eq!(value_at(&keys[..1], s(9.0), 0.0), 10.0);
    }

    #[test]
    fn reading_keys_and_animatables() {
        let v = json!([{"time": 200, "value": 2.0, "easing": "linear"}, {"time": 100, "value": 1.0, "easing": "hold"},
                       {"time": 100, "value": 3.0}, {"time": 300, "value": "x"}]);
        let keys = read_keys(Some(&v));
        assert_eq!(keys.len(), 2);
        assert_eq!((keys[0].time, keys[0].value, keys[0].easing), (Time(100), 3.0, Easing::Linear));
        let a = Animatable::read(Some(&json!({"value": 5.0, "keyframes": []})), 1.0);
        assert_eq!(a.at(s(3.0), (0.0, 4.0), 1.0), 4.0);
        let a = Animatable::read(None, 1.5);
        assert_eq!(a.at(Time::ZERO, (0.0, 4.0), 0.0), 1.5);
        let a = Animatable::read(Some(&json!({"value": 0.0, "keyframes": [{"time": 0, "value": 0.0, "easing": "linear"},
            {"time": 705600000, "value": 2.0, "easing": "linear"}]})), 0.0);
        assert!((a.at(s(0.5), (0.0, 4.0), 0.0) - 1.0).abs() < 1e-9);
        assert_eq!(a.at(s(0.5), (0.0, 0.5), 0.0), 0.5);
    }

    #[test]
    fn a_clips_animated_settings() {
        let mut clip = Clip::new(Default::default(), s(10.0), s(4.0));
        clip.source_start = s(2.0);
        clip.opacity = 0.8;
        clip.transform.scale = 1.5;
        // Keys in source time: 2 s into the media is the clip's start.
        clip.keyframes["x"] = json!([{"time": s(2.0).0, "value": 0.0, "easing": "linear"},
                                     {"time": s(4.0).0, "value": 1.0, "easing": "linear"}]);
        clip.keyframes["opacity"] = json!([{"time": s(2.0).0, "value": 0.0, "easing": "linear"},
                                           {"time": s(3.0).0, "value": 1.0, "easing":
                                               {"cubicBezier": {"x1": 0.5, "y1": 2.0, "x2": 0.5, "y2": 2.0}}},
                                           {"time": s(4.0).0, "value": 0.5, "easing": "linear"}]);
        let keys = ClipKeys::read(&clip);
        assert!(keys.animates_placement());
        let t = keys.transform(&clip, s(11.0));
        assert!((t.x - 0.5).abs() < 1e-9);
        assert_eq!(t.scale, 1.5);
        assert_eq!(keys.transform(&clip, s(20.0)).x, 1.0);
        assert!((keys.opacity(&clip, s(10.5)) - 0.5).abs() < 1e-9);
        // The overshooting curve is kept inside 0…1.
        let mid = keys.opacity(&clip, s(11.5));
        assert!((0.0..=1.0).contains(&mid));
        // Not animated: the plain values.
        let plain = Clip::new(Default::default(), s(0.0), s(1.0));
        assert_eq!(opacity_at(&plain, s(0.5)), 1.0);
        assert_eq!(transform_at(&plain, s(0.5)), plain.transform);
        assert!(!ClipKeys::read(&plain).animates_placement());
    }
}
