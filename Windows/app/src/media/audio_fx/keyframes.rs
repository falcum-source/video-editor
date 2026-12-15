//! Values that change over a clip, read from the project's JSON: `Keyframe`, `Easing` and `Animatable` as in
//! Core/Sources/EditorCore/Keyframes.swift. Only what the sound needs: reading them and the value at a time. The sums
//! are in the same order as the Swift ones, so both give the same numbers.

use editor_core::Time;
use serde_json::Value;

/// How a value goes from one keyframe to the next. Every curve but `Hold` is a cubic Bézier from (0, 0) to (1, 1).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Easing {
    Linear,
    Hold,
    EaseIn,
    EaseOut,
    /// Smoothstep (the curve with handles 1/3, 0, 2/3, 1).
    EaseInOut,
    CubicBezier { x1: f64, y1: f64, x2: f64, y2: f64 },
}

impl Easing {
    /// As saved: a name, or `{"cubicBezier": {"x1": …}}`. A name from a newer version, or anything unreadable,
    /// is linear (as the iPad opens it).
    pub fn from_json(v: Option<&Value>) -> Easing {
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
        let n = |k: &str| p.get(k).and_then(Value::as_f64);
        match (n("x1"), n("y1"), n("x2"), n("y2")) {
            (Some(x1), Some(y1), Some(x2), Some(y2)) => Easing::CubicBezier { x1, y1, x2, y2 }.normalized(),
            _ => Easing::Linear,
        }
    }

    /// Handles in range: x inside 0…1, y inside −1…2; a handle that isn't a number goes to linear's.
    pub fn normalized(self) -> Easing {
        let Easing::CubicBezier { x1, y1, x2, y2 } = self else { return self };
        let x = |v: f64, f: f64| if v.is_finite() { smin(smax(v, 0.0), 1.0) } else { f };
        let y = |v: f64, f: f64| if v.is_finite() { smin(smax(v, -1.0), 2.0) } else { f };
        Easing::CubicBezier { x1: x(x1, 0.0), y1: y(y1, 0.0), x2: x(x2, 1.0), y2: y(y2, 1.0) }
    }

    fn control_points(self) -> Option<(f64, f64, f64, f64)> {
        match self {
            Easing::Linear => Some((0.0, 0.0, 1.0, 1.0)),
            Easing::Hold => None,
            Easing::EaseIn => Some((0.42, 0.0, 1.0, 1.0)),
            Easing::EaseOut => Some((0.0, 0.0, 0.58, 1.0)),
            Easing::EaseInOut => Some((1.0 / 3.0, 0.0, 2.0 / 3.0, 1.0)),
            Easing::CubicBezier { x1, y1, x2, y2 } => Some((x1, y1, x2, y2)),
        }
    }

    /// The share of the way from the earlier value to the next at a share `x` (0…1) of the time between them.
    pub fn progress(self, x: f64) -> f64 {
        if x.is_nan() || x <= 0.0 { return 0.0; }
        if x >= 1.0 { return 1.0; }
        match self {
            Easing::Linear => x,
            Easing::Hold => 0.0,
            Easing::EaseInOut => x * x * (3.0 - 2.0 * x),
            Easing::EaseIn | Easing::EaseOut | Easing::CubicBezier { .. } => match self.normalized().control_points() {
                Some(p) => UnitBezier::new(p).y_at_x(x),
                None => x,
            },
        }
    }

    pub fn is_linear(self) -> bool { self == Easing::Linear }
}

// Swift's `min` and `max` (they differ from Rust's only for NaN).
fn smin(a: f64, b: f64) -> f64 { if b < a { b } else { a } }
fn smax(a: f64, b: f64) -> f64 { if b >= a { b } else { a } }

/// A cubic Bézier from (0, 0) to (1, 1), solved for y at an x as WebKit does for CSS `cubic-bezier()`.
struct UnitBezier { ax: f64, bx: f64, cx: f64, ay: f64, by: f64, cy: f64 }

impl UnitBezier {
    fn new((x1, y1, x2, y2): (f64, f64, f64, f64)) -> UnitBezier {
        let cx = 3.0 * x1;
        let bx = 3.0 * (x2 - x1) - cx;
        let ax = 1.0 - cx - bx;
        let cy = 3.0 * y1;
        let by = 3.0 * (y2 - y1) - cy;
        let ay = 1.0 - cy - by;
        UnitBezier { ax, bx, cx, ay, by, cy }
    }

    fn x(&self, t: f64) -> f64 { ((self.ax * t + self.bx) * t + self.cx) * t }
    fn y(&self, t: f64) -> f64 { ((self.ay * t + self.by) * t + self.cy) * t }
    fn dx(&self, t: f64) -> f64 { (3.0 * self.ax * t + 2.0 * self.bx) * t + self.cx }

    /// A few Newton steps, then halving where they don't settle (flat spots in x).
    fn t_at_x(&self, x: f64) -> f64 {
        let epsilon = 1e-12;
        let mut t = x;
        for _ in 0..8 {
            let error = self.x(t) - x;
            if error.abs() < epsilon { return t; }
            let slope = self.dx(t);
            if slope.abs() < 1e-9 { break; }
            t -= error / slope;
        }
        let (mut low, mut high) = (0.0, 1.0);
        t = smin(smax(t, low), high);
        for _ in 0..64 {
            let value = self.x(t);
            if (value - x).abs() < epsilon { return t; }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2.0;
        }
        t
    }

    fn y_at_x(&self, x: f64) -> f64 { self.y(self.t_at_x(x)) }
}

/// A value at a moment of a clip, in the clip's SOURCE time.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Keyframe {
    pub time: Time,
    pub value: f64,
    /// How the value goes from here to the next keyframe.
    pub easing: Easing,
}

impl Keyframe {
    /// A list as saved (`[{"time": …, "value": …, "easing": …}]`). Entries without a time or a value are left
    /// out; the rest are put in time order.
    pub fn list_from_json(v: Option<&Value>) -> Vec<Keyframe> {
        let mut out: Vec<Keyframe> = v
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|k| {
                        let time = Time(k.get("time")?.as_i64()?);
                        let value = k.get("value")?.as_f64()?;
                        Some(Keyframe { time, value, easing: Easing::from_json(k.get("easing")) })
                    })
                    .collect()
            })
            .unwrap_or_default();
        out.sort_by_key(|k| k.time);
        out
    }

    /// The value at a source time: before the first keyframe its value, after the last its value, in between by
    /// the earlier one's easing. `fallback` when there are none.
    pub fn value(keyframes: &[Keyframe], time: Time, fallback: f64) -> f64 {
        let (Some(first), Some(last)) = (keyframes.first(), keyframes.last()) else { return fallback };
        if time <= first.time { return first.value; }
        if time >= last.time { return last.value; }
        // The last keyframe at or before `time`.
        let low = keyframes.partition_point(|k| k.time <= time) - 1;
        let (a, b) = (keyframes[low], keyframes[low + 1]);
        let span = (b.time - a.time).0 as f64;
        let f = if span > 0.0 { (time - a.time).0 as f64 / span } else { 1.0 };
        if a.easing == Easing::Hold { return a.value; }
        a.value + (b.value - a.value) * a.easing.progress(f)
    }
}

/// A number that may change over a clip: with no keyframes it is `value`.
#[derive(Clone, Debug, PartialEq)]
pub struct Animatable {
    pub value: f64,
    pub keyframes: Vec<Keyframe>,
}

impl Animatable {
    pub fn fixed(value: f64) -> Animatable { Animatable { value, keyframes: vec![] } }

    /// As saved (`{"value": …, "keyframes": […]}`); None when there is no value.
    pub fn from_json(v: Option<&Value>) -> Option<Animatable> {
        let v = v?;
        Some(Animatable { value: v.get("value")?.as_f64()?, keyframes: Keyframe::list_from_json(v.get("keyframes")) })
    }

    pub fn value_at(&self, source_time: Time) -> f64 { Keyframe::value(&self.keyframes, source_time, self.value) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn easings_read_as_saved() {
        assert_eq!(Easing::from_json(Some(&json!("hold"))), Easing::Hold);
        assert_eq!(Easing::from_json(Some(&json!("easeInOut"))), Easing::EaseInOut);
        assert_eq!(Easing::from_json(Some(&json!("bounceFromTheFuture"))), Easing::Linear);
        assert_eq!(Easing::from_json(None), Easing::Linear);
        let c = Easing::from_json(Some(&json!({"cubicBezier": {"x1": -1.0, "y1": 5.0, "x2": 0.5, "y2": 0.5}})));
        assert_eq!(c, Easing::CubicBezier { x1: 0.0, y1: 2.0, x2: 0.5, y2: 0.5 });
        assert_eq!(Easing::from_json(Some(&json!({"cubicBezier": {"x1": 0.1}}))), Easing::Linear);
    }

    #[test]
    fn curves() {
        for e in [Easing::Linear, Easing::EaseIn, Easing::EaseOut, Easing::EaseInOut,
                  Easing::CubicBezier { x1: 0.3, y1: -0.5, x2: 0.7, y2: 1.5 }] {
            assert_eq!(e.progress(0.0), 0.0);
            assert_eq!(e.progress(-1.0), 0.0);
            assert_eq!(e.progress(1.0), 1.0);
            assert_eq!(e.progress(f64::NAN), 0.0);
        }
        assert_eq!(Easing::Linear.progress(0.25), 0.25);
        assert_eq!(Easing::Hold.progress(0.9), 0.0);
        assert!((Easing::EaseInOut.progress(0.25) - 0.15625).abs() < 1e-12);
        // Ease in starts slowly, ease out quickly; both symmetric about the middle of each other.
        let (i, o) = (Easing::EaseIn.progress(0.3), Easing::EaseOut.progress(0.7));
        assert!(i < 0.3 && (i + o - 1.0).abs() < 1e-9, "{i} {o}");
        // The linear Bézier is the straight line.
        let lin = Easing::CubicBezier { x1: 0.0, y1: 0.0, x2: 1.0, y2: 1.0 };
        assert!((lin.progress(0.37) - 0.37).abs() < 1e-9);
        // A handle past 1 overshoots.
        let over = Easing::CubicBezier { x1: 0.2, y1: 2.0, x2: 0.8, y2: 2.0 };
        assert!(over.progress(0.5) > 1.0);
    }

    #[test]
    fn values_between_keyframes() {
        let keys = Keyframe::list_from_json(Some(&json!([
            {"time": s(2.0).0, "value": 0.0, "easing": "hold"},
            {"time": s(0.0).0, "value": 1.0},
            {"time": s(3.0).0, "value": 1.0, "easing": "linear"},
            {"value": 7.0},
        ])));
        assert_eq!(keys.len(), 3);
        assert_eq!(Keyframe::value(&keys, s(-1.0), 9.0), 1.0);
        assert!((Keyframe::value(&keys, s(1.0), 9.0) - 0.5).abs() < 1e-12);
        assert_eq!(Keyframe::value(&keys, s(2.0), 9.0), 0.0);
        assert_eq!(Keyframe::value(&keys, s(2.9), 9.0), 0.0, "held until the next one");
        assert_eq!(Keyframe::value(&keys, s(3.0), 9.0), 1.0);
        assert_eq!(Keyframe::value(&keys, s(10.0), 9.0), 1.0);
        assert_eq!(Keyframe::value(&[], s(1.0), 9.0), 9.0);
        let a = Animatable::from_json(Some(&json!({"value": 0.25, "keyframes": []}))).unwrap();
        assert_eq!(a.value_at(s(5.0)), 0.25);
        assert!(Animatable::from_json(Some(&json!({"keyframes": []}))).is_none());
    }
}
