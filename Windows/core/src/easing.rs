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

    /// A custom curve (handles of its own), not one of the named ones.
    pub fn is_custom(self) -> bool { matches!(self, Easing::CubicBezier { .. }) }

    /// The curve for two handles (kept in range): a named one when the handles are exactly its own, else custom
    /// (Swift's `Easing(controlPoints:)`).
    pub fn from_control_points(p: ControlPoints) -> Easing {
        let p = p.clamped();
        Easing::PRESETS.into_iter().find(|e| e.control_points() == Some(p))
            .unwrap_or(Easing::CubicBezier { x1: p.x1, y1: p.y1, x2: p.x2, y2: p.y2 })
    }

    /// A saved easing read leniently, for the renderer and the sound: a name, or `{"cubicBezier": {…}}` (handles put
    /// in range). A newer name, a missing one or anything unreadable is linear, as the iPad opens it.
    pub fn from_json(v: Option<&Value>) -> Easing {
        v.and_then(|v| Easing::deserialize(v).ok()).unwrap_or(Easing::Linear)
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
    pub(crate) fn dx(&self, t: f64) -> f64 { (3.0 * self.ax * t + 2.0 * self.bx) * t + self.cx }

    /// The curve's parameter where its x is `x` (0…1): a few Newton steps, then halving where they don't settle.
    pub(crate) fn t_at_x(&self, x: f64) -> f64 {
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

#[cfg(test)]
mod tests {
    use super::*;

    const XS: [f64; 9] = [0.001, 0.1, 0.25, 0.333, 0.5, 0.6180339887, 0.75, 0.9, 0.999];

    /// The very numbers Swift gives (Core/Tests/EditorCoreTests/EasingGoldenTests.swift checks the same table):
    /// each curve's `progress`, `ramp_shape` and `ramp_area` at `XS`, as bit patterns.
    #[allow(clippy::type_complexity)]
    const TABLE: [(Easing, [u64; 9], [u64; 9], [u64; 9]); 11] = [
        (Easing::Linear,
         [0x3f50624dd2f1a9fc, 0x3fb999999999999a, 0x3fd0000000000000, 0x3fd54fdf3b645a1d, 0x3fe0000000000000, 0x3fe3c6ef37290dcb, 0x3fe8000000000000, 0x3feccccccccccccd, 0x3feff7ced916872b],
         [0x3f50624dd2f1a9fc, 0x3fb999999999999a, 0x3fd0000000000000, 0x3fd54fdf3b645a1d, 0x3fe0000000000000, 0x3fe3c6ef37290dcb, 0x3fe8000000000000, 0x3feccccccccccccd, 0x3feff7ced916872b],
         [0x3ea0c6f7a0b5ed8d, 0x3f747ae147ae147c, 0x3fa0000000000000, 0x3fac6338b47c73f0, 0x3fc0000000000000, 0x3fc87221918f3980, 0x3fd2000000000000, 0x3fd9eb851eb851ec, 0x3fdfef9fcb0c026d]),
        (Easing::Hold,
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0],
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0],
         [0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0, 0x0]),
        (Easing::EaseIn,
         [0x3ebfaac63239a3c3, 0x3f916f6c6e75fc70, 0x3fb7ed4ca22b5ed2, 0x3fc3f4284860e274, 0x3fd42ece5724788e, 0x3fdcdc22e1c45f27, 0x3fe3e64adcd76719, 0x3feadc97c91cd919, 0x3feff1f5783b7291],
         [0x3eb0c6f7a0b5ed8d, 0x3f847ae147ae147c, 0x3fb0000000000000, 0x3fbc6338b47c73f0, 0x3fd0000000000000, 0x3fd87221918f3980, 0x3fe2000000000000, 0x3fe9eb851eb851ec, 0x3fefef9fcb0c026d],
         [0x3df6e80fe033c8c7, 0x3f35d867c3ece2a7, 0x3f75555555555555, 0x3f89354aee187f88, 0x3fa5555555555555, 0x3fb424fbd0ea929b, 0x3fc2000000000000, 0x3fcf1a9fbe76c8b5, 0x3fd544f738e4ab99]),
        (Easing::EaseOut,
         [0x3f5c150f891adb9e, 0x3fc48da0db8c9b9b, 0x3fd8336a465131cd, 0x3fdf3a23a6eed3ab, 0x3fe5e898d46dc3ba, 0x3fe9a79eba89b171, 0x3fed02566bba9426, 0x3fef74849c8c501c, 0x3feffffc0aa739b9],
         [0x3f606034f3fd933f, 0x3fc851eb851eb852, 0x3fdc000000000000, 0x3fe1c37824d4cb9f, 0x3fe8000000000000, 0x3feb54cda58a7ed5, 0x3fee000000000000, 0x3fefae147ae147af, 0x3feffffde7210be8],
         [0x3eb0c5891fb7ea50, 0x3f83cc1e098ead67, 0x3fad555555555555, 0x3fb93c8f56b963ff, 0x3fcaaaaaaaaaaaab, 0x3fd368e29d5494d9, 0x3fdb000000000000, 0x3fe224dd2f1a9fbf, 0x3fe54d242e99aca0]),
        (Easing::EaseInOut,
         [0x3ec92627ee16da9e, 0x3f9cac083126e97a, 0x3fc4000000000000, 0x3fd0906c7ab8bf0b, 0x3fe0000000000000, 0x3fe58f757da6e84c, 0x3feb000000000000, 0x3fef1a9fbe76c8b4, 0x3feffff9b676047b],
         [0x3ec92627ee16da9e, 0x3f9cac083126e97a, 0x3fc4000000000000, 0x3fd0906c7ab8bf0b, 0x3fe0000000000000, 0x3fe58f757da6e84c, 0x3feb000000000000, 0x3fef1a9fbe76c8b4, 0x3feffff9b676047b],
         [0x3e112bd8f4f6b0d8, 0x3f4f212d77318fc7, 0x3f8c000000000000, 0x3f9f843aac5dfd24, 0x3fb8000000000000, 0x3fc4e115048c4724, 0x3fd0e00000000000, 0x3fd9a92a30553262, 0x3fdfef9db33fcbe5]),
        (Easing::CubicBezier { x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0 },
         [0x3f3a878c5b784411, 0x3fb8449218d3f7ae, 0x3fda25099b7c3a16, 0x3fe26897f8c89488, 0x3fe9ad49de7c0ce3, 0x3fecb4803a395217, 0x3feebc1477a51250, 0x3fefd170ca157161, 0x3feffffee17e8c6f],
         [0x3f3a878c5b784411, 0x3fb8449218d3f7ae, 0x3fda25099b7c3a16, 0x3fe26897f8c89488, 0x3fe9ad49de7c0ce3, 0x3fecb4803a395217, 0x3feebc1477a51250, 0x3fefd170ca157161, 0x3feffffee17e8c6f],
         [0x3e8b0efd8decbfe1, 0x3f6ef5d8f167d1a2, 0x3fa49ca4b20919a3, 0x3fb4d2290196bd4d, 0x3fc95eeada9bb2d9, 0x3fd3219746b63e87, 0x3fdb0066c15d30f5, 0x3fe234ba1b4e3b6e, 0x3fe55e353f9566f8]),
        (Easing::CubicBezier { x1: 0.5, y1: -0.6, x2: 0.5, y2: 1.6 },
         [0xbf539cd9be7bc350, 0xbfb67c25ef13951b, 0xbfb1294c409916fc, 0x3fa84674212d82fe, 0x3fe0000000000000, 0x3feb15d41b828c40, 0x3ff11294c4099172, 0x3ff167c25ef13952, 0x3ff004e7366f9ef0],
         [0x3eb663b7b70de257, 0x3f8df2145025ec5e, 0x3fbb1bc6112ec701, 0x3fca020c5bd556d0, 0x3fe0000000000000, 0x3fe7195741dd5ee0, 0x3fec9c873dda271f, 0x3fef8837aebf684e, 0x3feffffd3389091e],
         [0x3dfe8ff71fc9026e, 0x3f3f341b153647af, 0x3f8102ad91e83e4b, 0x3f956040d6869603, 0x3fb4000000000000, 0x3fc3483987948fbf, 0x3fd088156c8f41f3, 0x3fd9a166a05f0cf8, 0x3fdfef9db2a74f7f]),
        (Easing::CubicBezier { x1: 0.9, y1: -1.0, x2: 0.1, y2: 2.0 },
         [0xbf5230b08f60d3b1, 0xbfb9ec2f1f9eeea2, 0xbfc97a97edbe476a, 0xbfc9b879a0608f5f, 0x3fe0000000000000, 0x3ff2a7f7bbb844c8, 0x3ff32f52fdb7c8ee, 0x3ff19ec2f1f9eeea, 0x3ff0048c2c23d838],
         [0x3e9ba61007bed017, 0x3f731cebb2080125, 0x3fa317b7b6cd5482, 0x3fb4801f5e5cd791, 0x3fe0000000000000, 0x3fec154da67355f1, 0x3feece8484932ab8, 0x3fefd9c6289beffe, 0x3fefffff22cf7fc3],
         [0x3de2de906482dbe3, 0x3f23baaacd1de846, 0x3f66e5fca40cb096, 0x3f7ea586c3a73786, 0x3fa4ccccccccccd8, 0x3fc0b0eff2c432eb, 0x3fd02dcbf9481b90, 0x3fd99c10eef33df3, 0x3fdfef9db252cb63]),
        (Easing::CubicBezier { x1: 1.0, y1: 0.0, x2: 0.0, y2: 1.0 },
         [0x3e9664fe95bacf92, 0x3f6ed0cddd8a2cc1, 0x3f9e7020823daa54, 0x3fb029752c88a194, 0x3fe0000000000000, 0x3fecf1bbcdc66e17, 0x3fef0c7efbee12ad, 0x3fefe12f322275d3, 0x3fefffff4cd80b51],
         [0x3e9664fe95bacf92, 0x3f6ed0cddd8a2cc1, 0x3f9e7020823daa54, 0x3fb029752c88a194, 0x3fe0000000000000, 0x3fecf1bbcdc66e17, 0x3fef0c7efbee12ad, 0x3fefe12f322275d3, 0x3fefffff4cd80b51],
         [0x3dde91459d99ade9, 0x3f1fd98f5f497648, 0x3f6257cf3ca38082, 0x3f7862fa4e30d32c, 0x3fa0000000000000, 0x3fc05c5582652253, 0x3fd024af9e7946fe, 0x3fd99b97328f94c9, 0x3fdfef9db24b9f9a]),
        (Easing::CubicBezier { x1: 0.0, y1: 0.0, x2: 0.0, y2: 0.0 },
         [0x3f50624dd2c08312, 0x3fb99999999941d6, 0x3fd0000000000000, 0x3fd54fdf3b645a1e, 0x3fdffffffffffffe, 0x3fe3c6ef37290dd0, 0x3fe8000000000000, 0x3feccccccccccccc, 0x3feff7ced9169c0b],
         [0x3f50624dd2c08312, 0x3fb99999999941d6, 0x3fd0000000000000, 0x3fd54fdf3b645a1e, 0x3fdffffffffffffe, 0x3fe3c6ef37290dd0, 0x3fe8000000000000, 0x3feccccccccccccc, 0x3feff7ced9169c0b],
         [0x3ea0c6f7a05143bf, 0x3f747ae147ad880f, 0x3fa0000000000000, 0x3fac6338b47c73f1, 0x3fbffffffffffffb, 0x3fc87221918f398e, 0x3fd2000000000000, 0x3fd9eb851eb851ea, 0x3fdfef9fcb0c2c22]),
        (Easing::CubicBezier { x1: 0.7, y1: 1.8, x2: 0.3, y2: -0.4 },
         [0x3f650f00d88ba8d9, 0x3fcfbf65e6d2a160, 0x3fe235350ab39b3e, 0x3fe64e7b189dfa98, 0x3fe4ccccccccccd0, 0x3fe023e0148470af, 0x3fe2ba274be286e9, 0x3fe9f1d75cac2cda, 0x3fefef9fb21011e1],
         [0x3f5766a37a0245e8, 0x3fc1dc89f138dadf, 0x3fd5290494f05c1d, 0x3fdad416cd7781ec, 0x3fe0000000000000, 0x3fe1422cd0d07aa1, 0x3fe56b7db587d1f3, 0x3feb88dd83b1c94d, 0x3feff44cae42feda],
         [0x3ea7f6d5003576e1, 0x3f7cd1ca5e5f5360, 0x3fa5d6e4e4df34a6, 0x3fb2eae01d54aa09, 0x3fc39999999999a0, 0x3fcb54771aff4e96, 0x3fd2badc9c9be6af, 0x3fda0ce0c3131736, 0x3fdfefa0b107d9aa]),
    ];

    #[test]
    fn same_bits_as_swift() {
        for (curve, progress, shape, area) in TABLE {
            for (i, x) in XS.into_iter().enumerate() {
                assert_eq!(curve.progress(x).to_bits(), progress[i], "progress {curve:?} at {x}");
                assert_eq!(curve.ramp_shape(x).to_bits(), shape[i], "ramp_shape {curve:?} at {x}");
                assert_eq!(curve.ramp_area(x).to_bits(), area[i], "ramp_area {curve:?} at {x}");
            }
        }
    }

    #[test]
    fn handles_name_the_curve() {
        let p = |x1, y1, x2, y2| ControlPoints { x1, y1, x2, y2 };
        assert_eq!(Easing::from_control_points(p(0.42, 0.0, 1.0, 1.0)), Easing::EaseIn);
        assert_eq!(Easing::from_control_points(p(0.0, 0.0, 1.0, 1.0)), Easing::Linear);
        assert_eq!(Easing::from_control_points(p(1.0 / 3.0, 0.0, 2.0 / 3.0, 1.0)), Easing::EaseInOut);
        // Kept in range: x inside 0…1, y inside −1…2.
        assert_eq!(Easing::from_control_points(p(-0.5, 3.0, 1.5, -4.0)), Easing::CubicBezier { x1: 0.0, y1: 2.0, x2: 1.0, y2: -1.0 });
        assert!(Easing::from_control_points(p(0.2, 0.1, 0.3, 0.9)).is_custom());
        for e in Easing::PRESETS { assert!(!e.is_custom()); }
    }

    #[test]
    fn read_leniently() {
        use serde_json::json;
        assert_eq!(Easing::from_json(Some(&json!("hold"))), Easing::Hold);
        assert_eq!(Easing::from_json(Some(&json!("bounceFromTheFuture"))), Easing::Linear);
        assert_eq!(Easing::from_json(None), Easing::Linear);
        assert_eq!(Easing::from_json(Some(&json!({"cubicBezier": {"x1": 0.1}}))), Easing::Linear);
        assert_eq!(Easing::from_json(Some(&json!({"cubicBezier": {"x1": -1.0, "y1": 5.0, "x2": 0.5, "y2": 0.5}}))),
                   Easing::CubicBezier { x1: 0.0, y1: 2.0, x2: 0.5, y2: 0.5 });
        let c = Easing::CubicBezier { x1: 0.25, y1: -0.5, x2: 0.75, y2: 1.5 };
        assert_eq!(serde_json::from_value::<Easing>(serde_json::to_value(c).unwrap()).unwrap(), c);
    }
}
