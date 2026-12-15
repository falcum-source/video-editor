//! How a value goes from one key to the next, as `Easing` in Core/Sources/EditorCore/Keyframes.swift, and the
//! shapes a speed ramp reads from it (TimeRemap.swift). The sums are written in the same order as the Swift ones, so
//! both give the very same numbers.

use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Value};

/// Every curve but `Hold` is a cubic Bézier from (0, 0) to (1, 1) with two handles, as CSS `cubic-bezier()`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Easing {
    Linear,
    /// Stays at this key's value until the next one.
    Hold,
    EaseIn,
    EaseOut,
    /// Smoothstep: the curve with handles 1/3, 0, 2/3, 1.
    EaseInOut,
    /// A curve with its own two handles: x inside 0…1, y inside −1…2 (`normalized`).
    CubicBezier { x1: f64, y1: f64, x2: f64, y2: f64 },
}

/// The two handles of a curve that runs from (0, 0) to (1, 1).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ControlPoints { pub x1: f64, pub y1: f64, pub x2: f64, pub y2: f64 }

// Swift's `min` and `max`, which pick by `<` and `>=` (the same as Rust's for every number but NaN).
pub(crate) fn smin(a: f64, b: f64) -> f64 { if b < a { b } else { a } }
pub(crate) fn smax(a: f64, b: f64) -> f64 { if b >= a { b } else { a } }

impl ControlPoints {
    fn x(v: f64, fallback: f64) -> f64 { if v.is_finite() { smin(smax(v, 0.0), 1.0) } else { fallback } }
    fn y(v: f64, fallback: f64) -> f64 { if v.is_finite() { smin(smax(v, -1.0), 2.0) } else { fallback } }
    /// x inside 0…1, y inside −1…2.
    pub fn clamped(self) -> ControlPoints {
        ControlPoints { x1: Self::x(self.x1, 0.0), y1: Self::y(self.y1, 0.0), x2: Self::x(self.x2, 1.0), y2: Self::y(self.y2, 1.0) }
    }
}

impl Easing {
    /// The named curves, in the order to offer them.
    pub const PRESETS: [Easing; 5] = [Easing::Linear, Easing::Hold, Easing::EaseIn, Easing::EaseOut, Easing::EaseInOut];

    pub fn title(self) -> &'static str {
        match self {
            Easing::Linear => "Linear",
            Easing::Hold => "Hold",
            Easing::EaseIn => "Ease in",
            Easing::EaseOut => "Ease out",
            Easing::EaseInOut => "Ease in and out",
            Easing::CubicBezier { .. } => "Custom",
        }
    }

    /// The curve's two handles; None for `Hold`, which has no curve.
    pub fn control_points(self) -> Option<ControlPoints> {
        let p = |x1, y1, x2, y2| Some(ControlPoints { x1, y1, x2, y2 });
        match self {
            Easing::Linear => p(0.0, 0.0, 1.0, 1.0),
            Easing::Hold => None,
            Easing::EaseIn => p(0.42, 0.0, 1.0, 1.0),
            Easing::EaseOut => p(0.0, 0.0, 0.58, 1.0),
            Easing::EaseInOut => p(1.0 / 3.0, 0.0, 2.0 / 3.0, 1.0),
            Easing::CubicBezier { x1, y1, x2, y2 } => p(x1, y1, x2, y2),
        }
    }

    /// The same curve with its handles in range.
    pub fn normalized(self) -> Easing {
        let Easing::CubicBezier { x1, y1, x2, y2 } = self else { return self };
        let c = ControlPoints { x1, y1, x2, y2 }.clamped();
        Easing::CubicBezier { x1: c.x1, y1: c.y1, x2: c.x2, y2: c.y2 }
    }

    /// The share of the way from the earlier value to the next at a share `x` (0…1) of the time between them.
    pub fn progress(self, x: f64) -> f64 {
        if !x.gt(&0.0) { return 0.0; }
        if !x.lt(&1.0) { return 1.0; }
        match self {
            Easing::Linear => x,
            Easing::Hold => 0.0,
            Easing::EaseInOut => x * x * (3.0 - 2.0 * x),
            _ => match self.normalized().control_points() {
                Some(p) => UnitBezier::new(p).y_at_x(x),
                None => x,
            },
        }
    }

    /// The shape between two ramp keys, 0…1 over the stretch, as a share of the change of speed.
    pub fn ramp_shape(self, u: f64) -> f64 {
        match self {
            Easing::Linear => u,
            Easing::Hold => 0.0,
            Easing::EaseIn => u * u,
            Easing::EaseOut => u * (2.0 - u),
            Easing::EaseInOut => u * u * (3.0 - 2.0 * u),
            Easing::CubicBezier { .. } => self.ramp_curve().y_at_x(smin(smax(u, 0.0), 1.0)),
        }
    }

    /// The integral of `ramp_shape` from 0 to u.
    pub fn ramp_area(self, u: f64) -> f64 {
        match self {
            Easing::Linear => u * u / 2.0,
            Easing::Hold => 0.0,
            Easing::EaseIn => u * u * u / 3.0,
            Easing::EaseOut => u * u - u * u * u / 3.0,
            Easing::EaseInOut => u * u * u - u * u * u * u / 2.0,
            Easing::CubicBezier { .. } => self.ramp_curve().area_to_x(smin(smax(u, 0.0), 1.0)),
        }
    }

    /// A custom curve for speed: its handles' y kept inside 0…1, so the speed stays between its two keys'.
    fn ramp_curve(self) -> UnitBezier {
        let p = self.control_points().map(|p| p.clamped()).unwrap_or(ControlPoints { x1: 0.0, y1: 0.0, x2: 1.0, y2: 1.0 });
        UnitBezier::new(ControlPoints { x1: p.x1, y1: smin(smax(p.y1, 0.0), 1.0), x2: p.x2, y2: smin(smax(p.y2, 0.0), 1.0) })
    }
}

// Saved as Swift saves it: a name for the named curves, `{"cubicBezier": {"x1": …}}` for a custom one.
impl Serialize for Easing {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let name = match self {
            Easing::Linear => "linear",
            Easing::Hold => "hold",
            Easing::EaseIn => "easeIn",
            Easing::EaseOut => "easeOut",
            Easing::EaseInOut => "easeInOut",
            Easing::CubicBezier { x1, y1, x2, y2 } => {
                return json!({"cubicBezier": {"x1": x1, "y1": y1, "x2": x2, "y2": y2}}).serialize(s);
            }
        };
        s.serialize_str(name)
    }
}

impl<'de> Deserialize<'de> for Easing {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(d)?;
        if let Some(name) = value.as_str() {
            // A curve name from a newer version opens as linear rather than not opening the project.
            return Ok(match name {
                "hold" => Easing::Hold,
                "easeIn" => Easing::EaseIn,
                "easeOut" => Easing::EaseOut,
                "easeInOut" => Easing::EaseInOut,
                _ => Easing::Linear,
            });
        }
        let p = value.get("cubicBezier").ok_or_else(|| D::Error::custom("not an easing"))?;
        let n = |k: &str| p.get(k).and_then(Value::as_f64).ok_or_else(|| D::Error::custom(format!("easing without {k}")));
        Ok(Easing::CubicBezier { x1: n("x1")?, y1: n("y1")?, x2: n("x2")?, y2: n("y2")? }.normalized())
    }
}

/// A cubic Bézier from (0, 0) to (1, 1), solved for y at an x as WebKit does for CSS `cubic-bezier()`.
pub(crate) struct UnitBezier { ax: f64, bx: f64, cx: f64, ay: f64, by: f64, cy: f64 }

impl UnitBezier {
    pub(crate) fn new(p: ControlPoints) -> UnitBezier {
        let cx = 3.0 * p.x1;
        let bx = 3.0 * (p.x2 - p.x1) - cx;
        let ax = 1.0 - cx - bx;
        let cy = 3.0 * p.y1;
        let by = 3.0 * (p.y2 - p.y1) - cy;
        let ay = 1.0 - cy - by;
        UnitBezier { ax, bx, cx, ay, by, cy }
    }

    fn x(&self, t: f64) -> f64 { ((self.ax * t + self.bx) * t + self.cx) * t }
    fn y(&self, t: f64) -> f64 { ((self.ay * t + self.by) * t + self.cy) * t }
    fn dx(&self, t: f64) -> f64 { (3.0 * self.ax * t + 2.0 * self.bx) * t + self.cx }

    /// The curve's parameter where its x is `x` (0…1): a few Newton steps, then halving where they don't settle.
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

    pub(crate) fn y_at_x(&self, x: f64) -> f64 { self.y(self.t_at_x(x)) }

    /// The area under the curve from x = 0 to x (0…1), exact: a polynomial in the curve's parameter.
    fn area_to_x(&self, x: f64) -> f64 {
        if !x.gt(&0.0) { return 0.0; }   // as Swift's `guard x > 0`, which NaN fails too
        let t = if x >= 1.0 { 1.0 } else { self.t_at_x(x) };
        let (ax, bx, cx, ay, by, cy) = (self.ax, self.bx, self.cx, self.ay, self.by, self.cy);
        let c5 = 3.0 * ay * ax;
        let c4 = 2.0 * ay * bx + 3.0 * by * ax;
        let c3 = ay * cx + 2.0 * by * bx + 3.0 * cy * ax;
        let c2 = by * cx + 2.0 * cy * bx;
        let c1 = cy * cx;
        ((((c5 / 6.0 * t + c4 / 5.0) * t + c3 / 4.0) * t + c2 / 3.0) * t + c1 / 2.0) * t * t
    }
}
