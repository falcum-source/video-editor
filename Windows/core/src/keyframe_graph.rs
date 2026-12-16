//! Premiere-style keyframe interpolation, as Core/Sources/EditorCore/KeyframeGraph.swift: what the value graph is made
//! of.
//!
//! Temporal (in time): each keyframe has an incoming and an outgoing side, each linear or Bézier (the outgoing one may
//! also hold), with a handle per side: its speed (the slope of the value graph there, value units per second of the
//! clip's source time) and influence (how far into the stretch on that side it reaches, 0…1 of the stretch's time). A
//! stretch between two keyframes is the cubic Bézier in (time, value) through the two keyframes and those handles,
//! solved for its parameter at a time like the easing curves. Handles move together broken, continuous or auto.
//!
//! Spatial (in the frame): a clip's position can follow a motion path through its keyframes, curved by the tangents
//! kept on its Position X keyframes; its timing is then the distance travelled along the path.

use crate::easing::{smax, smin, ControlPoints, Easing, UnitBezier};
use crate::keyframes::{keyframe_value, segment_index, ClipKeyframes, Keyframe};
use crate::model::Clip;
use crate::time::Time;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

fn min(a: f64, b: f64) -> f64 { smin(a, b) }
fn max(a: f64, b: f64) -> f64 { smax(a, b) }

// MARK: Temporal types

/// One side of a keyframe in time.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TemporalSide {
    #[default]
    Linear,
    Bezier,
    /// Outgoing only: the value stays until the next keyframe.
    Hold,
}

impl<'de> Deserialize<'de> for TemporalSide {
    // A kind from a newer version opens as linear rather than not opening the project.
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(match Value::deserialize(d)?.as_str() {
            Some("bezier") => TemporalSide::Bezier,
            Some("hold") => TemporalSide::Hold,
            _ => TemporalSide::Linear,
        })
    }
}

/// How a keyframe's two Bézier handles move together.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum HandleMode {
    /// Each side on its own.
    #[default]
    Broken,
    /// One speed through the keyframe: dragging one handle turns the other.
    Continuous,
    /// Worked out from the neighbouring keyframes whenever they change. Dragging a handle makes it continuous.
    Auto,
}

impl<'de> Deserialize<'de> for HandleMode {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(match Value::deserialize(d)?.as_str() {
            Some("continuous") => HandleMode::Continuous,
            Some("auto") => HandleMode::Auto,
            _ => HandleMode::Broken,
        })
    }
}

/// A Bézier handle in time, as After Effects' keyframe velocity.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct TemporalHandle {
    /// The slope of the value graph at the keyframe on this side: value units per second of the clip's source time.
    pub speed: f64,
    /// How far the handle reaches into the stretch on its side: 0…1 of that stretch's time.
    pub influence: f64,
}

impl TemporalHandle {
    pub const DEFAULT_INFLUENCE: f64 = 1.0 / 3.0;
    pub fn new(speed: f64) -> TemporalHandle { TemporalHandle { speed, influence: Self::DEFAULT_INFLUENCE } }
    pub fn with(speed: f64, influence: f64) -> TemporalHandle { TemporalHandle { speed, influence } }
    /// Finite, influence inside 0…1.
    pub fn clamped(self) -> TemporalHandle {
        TemporalHandle {
            speed: if self.speed.is_finite() { self.speed } else { 0.0 },
            influence: if self.influence.is_finite() { min(max(self.influence, 0.0), 1.0) } else { Self::DEFAULT_INFLUENCE },
        }
    }
}

impl Default for TemporalHandle { fn default() -> Self { TemporalHandle::new(0.0) } }

fn number(v: &Value, key: &str) -> Option<f64> { v.get(key).and_then(Value::as_f64) }

impl<'de> Deserialize<'de> for TemporalHandle {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        if !v.is_object() { return Err(serde::de::Error::custom("a handle is an object")); }
        Ok(TemporalHandle { speed: number(&v, "speed").unwrap_or(0.0),
                            influence: number(&v, "influence").unwrap_or(Self::DEFAULT_INFLUENCE) }.clamped())
    }
}

/// A keyframe's interpolation in time: both sides and their handles.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyframeTemporal {
    /// How the value arrives (linear or Bézier; never hold).
    pub incoming: TemporalSide,
    /// How it leaves: linear, Bézier or hold.
    pub outgoing: TemporalSide,
    pub mode: HandleMode,
    pub in_handle: TemporalHandle,
    pub out_handle: TemporalHandle,
}

impl KeyframeTemporal {
    pub fn new(incoming: TemporalSide, outgoing: TemporalSide, mode: HandleMode, in_handle: TemporalHandle,
               out_handle: TemporalHandle) -> KeyframeTemporal {
        KeyframeTemporal {
            incoming: if incoming == TemporalSide::Hold { TemporalSide::Linear } else { incoming },
            outgoing, mode, in_handle: in_handle.clamped(), out_handle: out_handle.clamped(),
        }
    }

    /// The menu item it matches, or None for a mix no item gives.
    pub fn interpolation(&self) -> Option<KeyframeInterpolation> {
        use TemporalSide::*;
        if self.outgoing == Hold { return Some(KeyframeInterpolation::Hold); }
        match (self.incoming, self.outgoing) {
            (Linear, Linear) => Some(KeyframeInterpolation::Linear),
            (Bezier, Bezier) => Some(match self.mode {
                HandleMode::Auto => KeyframeInterpolation::AutoBezier,
                HandleMode::Continuous => if self.in_handle.speed == 0.0 && self.out_handle.speed == 0.0 {
                    KeyframeInterpolation::EasyEase
                } else { KeyframeInterpolation::ContinuousBezier },
                HandleMode::Broken => KeyframeInterpolation::Bezier,
            }),
            (Bezier, _) => if self.in_handle.speed == 0.0 { Some(KeyframeInterpolation::EaseIn) } else { None },
            (_, Bezier) => if self.out_handle.speed == 0.0 { Some(KeyframeInterpolation::EaseOut) } else { None },
            _ => None,
        }
    }

    pub(crate) fn is_sound(&self) -> bool {
        self.incoming != TemporalSide::Hold && self.in_handle == self.in_handle.clamped() && self.out_handle == self.out_handle.clamped()
    }
}

impl<'de> Deserialize<'de> for KeyframeTemporal {
    // Each part that can't be read opens at its default.
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        if !v.is_object() { return Err(serde::de::Error::custom("a keyframe's interpolation is an object")); }
        fn part<T: serde::de::DeserializeOwned + Default>(v: &Value, key: &str) -> T {
            v.get(key).and_then(|x| serde_json::from_value(x.clone()).ok()).unwrap_or_default()
        }
        Ok(KeyframeTemporal::new(part(&v, "incoming"), part(&v, "outgoing"), part(&v, "mode"), part(&v, "inHandle"),
                                 part(&v, "outHandle")))
    }
}

/// The keyframe interpolation menu (Premiere's, with After Effects' Easy Ease).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum KeyframeInterpolation { Linear, Bezier, AutoBezier, ContinuousBezier, Hold, EaseIn, EaseOut, EasyEase }

impl KeyframeInterpolation {
    pub const ALL: [KeyframeInterpolation; 8] = [
        KeyframeInterpolation::Linear, KeyframeInterpolation::Bezier, KeyframeInterpolation::AutoBezier,
        KeyframeInterpolation::ContinuousBezier, KeyframeInterpolation::Hold, KeyframeInterpolation::EaseIn,
        KeyframeInterpolation::EaseOut, KeyframeInterpolation::EasyEase,
    ];
    pub fn title(self) -> &'static str {
        match self {
            KeyframeInterpolation::Linear => "Linear", KeyframeInterpolation::Bezier => "Bezier",
            KeyframeInterpolation::AutoBezier => "Auto Bezier", KeyframeInterpolation::ContinuousBezier => "Continuous Bezier",
            KeyframeInterpolation::Hold => "Hold", KeyframeInterpolation::EaseIn => "Ease In",
            KeyframeInterpolation::EaseOut => "Ease Out", KeyframeInterpolation::EasyEase => "Easy Ease",
        }
    }
}

/// Which handle of a keyframe.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum KeyframeHandleSide { Incoming, Outgoing }

// MARK: A stretch of the value graph

/// The stretch between two keyframes as a cubic Bézier in (time, value): x the share of the stretch's time, y the
/// value. From the keyframes' handles when both have them, else from the earlier one's easing.
pub(crate) struct CurveSegment {
    start: Time,
    span: f64,
    seconds: f64,
    pub(crate) hold: bool,
    pub(crate) v0: f64,
    pub(crate) c1: f64,
    pub(crate) c2: f64,
    pub(crate) v1: f64,
    pub(crate) x1: f64,
    pub(crate) x2: f64,
    curve: UnitBezier,
}

impl CurveSegment {
    pub(crate) fn new(a: &Keyframe, b: &Keyframe) -> CurveSegment {
        let span = (b.time - a.time).0 as f64;
        let seconds = span / Time::PER_SECOND as f64;
        let (v0, v1) = (a.value, b.value);
        let d = v1 - v0;
        let (hold, x1, c1, x2, c2);
        if let (Some(ta), Some(tb)) = (a.temporal, b.temporal) {
            hold = ta.outgoing == TemporalSide::Hold;
            if ta.outgoing == TemporalSide::Bezier {
                x1 = ta.out_handle.influence; c1 = v0 + ta.out_handle.speed * x1 * seconds;
            } else {
                x1 = 1.0 / 3.0; c1 = v0 + d / 3.0;
            }
            if tb.incoming == TemporalSide::Bezier {
                let i = tb.in_handle.influence;
                x2 = 1.0 - i; c2 = v1 - tb.in_handle.speed * i * seconds;
            } else {
                x2 = 2.0 / 3.0; c2 = v1 - d / 3.0;
            }
        } else {
            hold = a.easing == Easing::Hold;
            let p = a.easing.normalized().control_points()
                .unwrap_or(ControlPoints { x1: 1.0 / 3.0, y1: 0.0, x2: 2.0 / 3.0, y2: 1.0 });
            x1 = p.x1; x2 = p.x2; c1 = v0 + p.y1 * d; c2 = v0 + p.y2 * d;
        }
        let curve = UnitBezier::new(ControlPoints { x1, y1: 0.0, x2, y2: 1.0 });
        CurveSegment { start: a.time, span, seconds, hold, v0, c1, c2, v1, x1, x2, curve }
    }

    fn parameter(&self, time: Time) -> f64 {
        if self.span <= 0.0 { return 1.0; }
        let f = min(max((time - self.start).0 as f64 / self.span, 0.0), 1.0);
        self.curve.t_at_x(f)
    }

    fn y(&self, t: f64) -> f64 {
        let u = 1.0 - t;
        u * u * u * self.v0 + 3.0 * u * u * t * self.c1 + 3.0 * u * t * t * self.c2 + t * t * t * self.v1
    }

    fn dy(&self, t: f64) -> f64 {
        let u = 1.0 - t;
        3.0 * u * u * (self.c1 - self.v0) + 6.0 * u * t * (self.c2 - self.c1) + 3.0 * t * t * (self.v1 - self.c2)
    }

    pub(crate) fn value(&self, time: Time) -> f64 {
        if self.span <= 0.0 || (time - self.start).0 as f64 >= self.span { return self.v1; }
        if self.hold { return self.v0; }
        self.y(self.parameter(time))
    }

    /// How fast the value changes at a time, per second of source time. 0 in a hold.
    pub(crate) fn slope(&self, time: Time) -> f64 {
        if self.hold || self.seconds <= 0.0 { return 0.0; }
        let mut t = self.parameter(time);
        // Where x stands still (a handle with no influence) the slope is the limit: step a little inside.
        if self.curve.dx(t).abs() < 1e-9 { t = if t < 0.5 { min(t + 1e-4, 1.0) } else { max(t - 1e-4, 0.0) }; }
        let dx = self.curve.dx(t);
        if dx.abs() <= 1e-12 { return 0.0; }
        self.dy(t) / dx / self.seconds
    }
}

/// How fast a list of keyframes' value changes at a source time, per second of source time: 0 before the first,
/// after the last and in a hold.
pub fn keyframe_slope(keys: &[Keyframe], time: Time) -> f64 {
    if keys.len() < 2 || time < keys[0].time || time >= keys[keys.len() - 1].time { return 0.0; }
    let i = segment_index(keys, time);
    CurveSegment::new(&keys[i], &keys[i + 1]).slope(time)
}

// MARK: Handles on a list of keyframes

/// The handle rules of a sorted list of keyframes.
pub trait KeyframeHandles {
    /// Some keyframe has handles: the list was edited in the graph.
    fn uses_handles(&self) -> bool;
    fn chord_speed(&self, i: usize) -> f64;
    fn derived_temporal(&self, i: usize) -> KeyframeTemporal;
    fn with_handles(&self) -> Vec<Keyframe>;
    fn give_handles(&mut self, i: usize);
    fn apply_easing_to_handles(&mut self, i: usize);
    fn auto_speed(&self, i: usize) -> f64;
    fn resolve_handles(&mut self);
    fn set_interpolation(&mut self, kind: KeyframeInterpolation, i: usize);
    fn set_handle(&mut self, side: KeyframeHandleSide, i: usize, handle: TemporalHandle, breaking: bool);
}

/// Seconds and value change of the stretch from keyframe `i` to the next.
fn stretch(keys: &[Keyframe], i: isize) -> Option<(f64, f64)> {
    if i < 0 || i as usize + 1 >= keys.len() { return None; }
    let i = i as usize;
    Some(((keys[i + 1].time - keys[i].time).as_seconds(), keys[i + 1].value - keys[i].value))
}

/// The two handles an easing curve over a stretch makes: the earlier keyframe's outgoing side and the later one's
/// incoming side.
fn sides(easing: Easing, seconds: f64, delta: f64) -> (TemporalSide, TemporalHandle, TemporalSide, TemporalHandle) {
    let chord = if seconds > 0.0 { delta / seconds } else { 0.0 };
    match easing.normalized() {
        Easing::Hold => (TemporalSide::Hold, TemporalHandle::new(chord), TemporalSide::Linear, TemporalHandle::new(chord)),
        Easing::Linear => (TemporalSide::Linear, TemporalHandle::new(chord), TemporalSide::Linear, TemporalHandle::new(chord)),
        e => {
            let p = e.control_points().expect("a curve has handles");
            let out_speed = if p.x1 > 0.0 && seconds > 0.0 { p.y1 * delta / (p.x1 * seconds) } else { 0.0 };
            let in_speed = if p.x2 < 1.0 && seconds > 0.0 { (1.0 - p.y2) * delta / ((1.0 - p.x2) * seconds) } else { 0.0 };
            (TemporalSide::Bezier, TemporalHandle::with(out_speed, p.x1), TemporalSide::Bezier, TemporalHandle::with(in_speed, 1.0 - p.x2))
        }
    }
}

/// The easing (0 → 1) closest to a stretch: handles scaled by its value change.
pub(crate) fn easing_of(s: &CurveSegment) -> Easing {
    if s.hold { return Easing::Hold; }
    let d = s.v1 - s.v0;
    // No change worth the name (rounding noise, e.g. two path points in the same place): its shape would be noise
    // divided by noise.
    if !d.is_finite() || !(d.abs() > 1e-9 * 1f64.max(s.v0.abs()).max(s.v1.abs())) {
        return named(ControlPoints { x1: s.x1, y1: 0.0, x2: s.x2, y2: 1.0 });
    }
    named(ControlPoints { x1: s.x1, y1: (s.c1 - s.v0) / d, x2: s.x2, y2: (s.c2 - s.v0) / d })
}

/// The named curve these handles are (up to rounding), else a custom one. Straight handles anywhere on the line are
/// linear.
fn named(p: ControlPoints) -> Easing {
    let near = |a: f64, b: f64| (a - b).abs() < 1e-9;
    if near(p.x1, p.y1) && near(p.x2, p.y2) { return Easing::Linear; }
    for e in Easing::PRESETS {
        let Some(q) = e.control_points() else { continue };
        if near(p.x1, q.x1) && near(p.y1, q.y1) && near(p.x2, q.x2) && near(p.y2, q.y2) { return e; }
    }
    Easing::from_control_points(p)
}

impl KeyframeHandles for Vec<Keyframe> {
    fn uses_handles(&self) -> bool { self.iter().any(|k| k.temporal.is_some()) }

    fn chord_speed(&self, i: usize) -> f64 {
        match stretch(self, i as isize) { Some((s, d)) if s > 0.0 => d / s, _ => 0.0 }
    }

    fn derived_temporal(&self, i: usize) -> KeyframeTemporal {
        let mut t = KeyframeTemporal::default();
        if let Some((s, d)) = stretch(self, i as isize - 1) {
            let (_, _, in_side, in_h) = sides(self[i - 1].easing, s, d);
            t.incoming = in_side; t.in_handle = in_h;
        }
        if let Some((s, d)) = stretch(self, i as isize) {
            let (out_side, out_h, _, _) = sides(self[i].easing, s, d);
            t.outgoing = out_side; t.out_handle = out_h;
        } else if self[i].easing == Easing::Hold {
            t.outgoing = TemporalSide::Hold;
        }
        t
    }

    fn with_handles(&self) -> Vec<Keyframe> {
        let mut out = self.clone();
        for i in 0..out.len() { if out[i].temporal.is_none() { out[i].temporal = Some(self.derived_temporal(i)); } }
        out
    }

    fn give_handles(&mut self, i: usize) {
        if i < self.len() && self[i].temporal.is_none() { self[i].temporal = Some(self.derived_temporal(i)); }
    }

    fn apply_easing_to_handles(&mut self, i: usize) {
        self.give_handles(i);
        self.give_handles(i + 1);
        let Some((s, d)) = stretch(self, i as isize) else {
            if self[i].easing == Easing::Hold { if let Some(t) = self[i].temporal.as_mut() { t.outgoing = TemporalSide::Hold; } }
            return;
        };
        let (out_side, out_h, in_side, in_h) = sides(self[i].easing, s, d);
        if let Some(t) = self[i].temporal.as_mut() { t.outgoing = out_side; t.out_handle = out_h; t.mode = HandleMode::Broken; }
        if let Some(t) = self[i + 1].temporal.as_mut() { t.incoming = in_side; t.in_handle = in_h; t.mode = HandleMode::Broken; }
    }

    fn auto_speed(&self, i: usize) -> f64 {
        let (has_prev, has_next) = (i > 0, i + 1 < self.len());
        match (has_prev, has_next) {
            (true, true) => {
                let (left, right) = (self.chord_speed(i - 1), self.chord_speed(i));
                if !(left * right > 0.0) { return 0.0; }
                let span = (self[i + 1].time - self[i - 1].time).as_seconds();
                let s = if span > 0.0 { (self[i + 1].value - self[i - 1].value) / span } else { 0.0 };
                let limit = 3.0 * min(left.abs(), right.abs());
                min(max(s, -limit), limit)
            }
            (true, false) => self.chord_speed(i - 1),
            (false, true) => self.chord_speed(i),
            _ => 0.0,
        }
    }

    fn resolve_handles(&mut self) {
        for i in 0..self.len() {
            let Some(mut t) = self[i].temporal else { continue };
            if t.mode == HandleMode::Auto {
                let s = self.auto_speed(i);
                t.incoming = TemporalSide::Bezier;
                if t.outgoing != TemporalSide::Hold { t.outgoing = TemporalSide::Bezier; }
                t.in_handle = TemporalHandle::new(s);
                t.out_handle = TemporalHandle::new(s);
            }
            if t.incoming == TemporalSide::Hold { t.incoming = TemporalSide::Linear; }
            t.in_handle = t.in_handle.clamped();
            t.out_handle = t.out_handle.clamped();
            self[i].temporal = Some(t);
        }
        for i in 0..self.len().saturating_sub(1) {
            if self[i].temporal.is_none() || self[i + 1].temporal.is_none() { continue; }
            self[i].easing = easing_of(&CurveSegment::new(&self[i], &self[i + 1]));
        }
    }

    fn set_interpolation(&mut self, kind: KeyframeInterpolation, i: usize) {
        if i >= self.len() { return; }
        if !self.uses_handles() { *self = self.with_handles(); } else { self.give_handles(i); }
        let mut t = self[i].temporal.expect("given above");
        let chord_in = if i > 0 { self.chord_speed(i - 1) } else { 0.0 };
        let chord_out = self.chord_speed(i);
        let bezier_both = |t: &mut KeyframeTemporal| {
            if t.incoming != TemporalSide::Bezier { t.in_handle = TemporalHandle::new(chord_in); }
            if t.outgoing != TemporalSide::Bezier { t.out_handle = TemporalHandle::new(chord_out); }
            t.incoming = TemporalSide::Bezier;
            t.outgoing = TemporalSide::Bezier;
        };
        match kind {
            KeyframeInterpolation::Linear => {
                t = KeyframeTemporal::new(TemporalSide::Linear, TemporalSide::Linear, HandleMode::Broken,
                                          TemporalHandle::new(chord_in), TemporalHandle::new(chord_out));
            }
            KeyframeInterpolation::Bezier => { bezier_both(&mut t); t.mode = HandleMode::Broken; }
            KeyframeInterpolation::ContinuousBezier => {
                let was_bezier = t.incoming == TemporalSide::Bezier && t.outgoing == TemporalSide::Bezier;
                bezier_both(&mut t);
                let s = if was_bezier { (t.in_handle.speed + t.out_handle.speed) / 2.0 } else { self.auto_speed(i) };
                t.in_handle.speed = s;
                t.out_handle.speed = s;
                t.mode = HandleMode::Continuous;
            }
            KeyframeInterpolation::AutoBezier => { bezier_both(&mut t); t.mode = HandleMode::Auto; }
            KeyframeInterpolation::Hold => {
                t.outgoing = TemporalSide::Hold;
                if t.mode == HandleMode::Continuous { t.mode = HandleMode::Broken; }
            }
            KeyframeInterpolation::EaseIn => {
                t.incoming = TemporalSide::Bezier;
                t.in_handle = TemporalHandle::new(0.0);
                if t.outgoing == TemporalSide::Hold { t.outgoing = TemporalSide::Linear; }
                t.mode = HandleMode::Broken;
            }
            KeyframeInterpolation::EaseOut => {
                t.outgoing = TemporalSide::Bezier;
                t.out_handle = TemporalHandle::new(0.0);
                t.mode = HandleMode::Broken;
            }
            KeyframeInterpolation::EasyEase => {
                t.incoming = TemporalSide::Bezier;
                t.outgoing = TemporalSide::Bezier;
                t.in_handle = TemporalHandle::new(0.0);
                t.out_handle = TemporalHandle::new(0.0);
                t.mode = HandleMode::Continuous;
            }
        }
        self[i].temporal = Some(t);
    }

    fn set_handle(&mut self, side: KeyframeHandleSide, i: usize, handle: TemporalHandle, breaking: bool) {
        if i >= self.len() { return; }
        if !self.uses_handles() { *self = self.with_handles(); } else { self.give_handles(i); }
        let mut t = self[i].temporal.expect("given above");
        let h = handle.clamped();
        if breaking { t.mode = HandleMode::Broken } else if t.mode == HandleMode::Auto { t.mode = HandleMode::Continuous }
        match side {
            KeyframeHandleSide::Incoming => {
                t.incoming = TemporalSide::Bezier;
                t.in_handle = h;
                if t.mode == HandleMode::Continuous {
                    if t.outgoing != TemporalSide::Bezier {
                        t.outgoing = TemporalSide::Bezier;
                        t.out_handle.influence = TemporalHandle::DEFAULT_INFLUENCE;
                    }
                    t.out_handle.speed = h.speed;
                }
            }
            KeyframeHandleSide::Outgoing => {
                t.outgoing = TemporalSide::Bezier;
                t.out_handle = h;
                if t.mode == HandleMode::Continuous {
                    if t.incoming != TemporalSide::Bezier {
                        t.incoming = TemporalSide::Bezier;
                        t.in_handle.influence = TemporalHandle::DEFAULT_INFLUENCE;
                    }
                    t.in_handle.speed = h.speed;
                }
            }
        }
        self[i].temporal = Some(t);
    }
}

// MARK: Motion path

/// A clip's position follows a motion path (`ClipKeyframes::motion_path`).
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
pub struct MotionPathSettings {
    /// The frame's width over its height when last edited: lengths along the path are measured as seen.
    pub aspect: f64,
}

impl MotionPathSettings {
    pub fn new(aspect: f64) -> MotionPathSettings {
        MotionPathSettings { aspect: if aspect.is_finite() && aspect > 0.0 { aspect } else { 16.0 / 9.0 } }
    }
}

impl<'de> Deserialize<'de> for MotionPathSettings {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        if !v.is_object() { return Err(serde::de::Error::custom("motion path settings are an object")); }
        Ok(MotionPathSettings::new(number(&v, "aspect").unwrap_or(16.0 / 9.0)))
    }
}

/// How the motion path goes through a point (Premiere's spatial interpolation).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SpatialInterpolation {
    /// A corner: straight lines to and from it.
    Linear,
    /// Its own two tangents.
    Bezier,
    /// One direction through the point: turning one tangent turns the other.
    ContinuousBezier,
    /// Smooth, worked out from the neighbouring points whenever they move.
    #[default]
    AutoBezier,
}

impl SpatialInterpolation {
    pub const ALL: [SpatialInterpolation; 4] = [SpatialInterpolation::Linear, SpatialInterpolation::Bezier,
                                                SpatialInterpolation::ContinuousBezier, SpatialInterpolation::AutoBezier];
    pub fn title(self) -> &'static str {
        match self {
            SpatialInterpolation::Linear => "Linear", SpatialInterpolation::Bezier => "Bezier",
            SpatialInterpolation::ContinuousBezier => "Continuous Bezier", SpatialInterpolation::AutoBezier => "Auto Bezier",
        }
    }
}

impl<'de> Deserialize<'de> for SpatialInterpolation {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(match Value::deserialize(d)?.as_str() {
            Some("linear") => SpatialInterpolation::Linear,
            Some("bezier") => SpatialInterpolation::Bezier,
            Some("continuousBezier") => SpatialInterpolation::ContinuousBezier,
            _ => SpatialInterpolation::AutoBezier,
        })
    }
}

/// The tangents of the motion path at one of its points, in position units, from the point: the curve arrives along
/// `in` and leaves along `out`.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpatialTangents {
    pub interpolation: SpatialInterpolation,
    pub in_x: f64,
    pub in_y: f64,
    pub out_x: f64,
    pub out_y: f64,
    /// Roving: the keyframe's time is worked out so the speed along the path stays even through it.
    pub roving: bool,
}

impl Default for SpatialTangents {
    fn default() -> Self { SpatialTangents::new(SpatialInterpolation::AutoBezier, 0.0, 0.0, 0.0, 0.0, false) }
}

impl SpatialTangents {
    pub fn new(interpolation: SpatialInterpolation, in_x: f64, in_y: f64, out_x: f64, out_y: f64, roving: bool) -> SpatialTangents {
        let f = |v: f64| if v.is_finite() { min(max(v, -400.0), 400.0) } else { 0.0 };
        SpatialTangents { interpolation, in_x: f(in_x), in_y: f(in_y), out_x: f(out_x), out_y: f(out_y), roving }
    }
    /// Kept in range (as made by `new`).
    pub fn tidied(self) -> SpatialTangents {
        SpatialTangents::new(self.interpolation, self.in_x, self.in_y, self.out_x, self.out_y, self.roving)
    }
    pub(crate) fn is_sound(&self) -> bool { *self == self.tidied() }
}

impl<'de> Deserialize<'de> for SpatialTangents {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        if !v.is_object() { return Err(serde::de::Error::custom("tangents are an object")); }
        let n = |k: &str| number(&v, k).unwrap_or(0.0);
        let interpolation = v.get("interpolation").and_then(|x| serde_json::from_value(x.clone()).ok()).unwrap_or_default();
        Ok(SpatialTangents::new(interpolation, n("inX"), n("inY"), n("outX"), n("outY"),
                                v.get("roving").and_then(Value::as_bool).unwrap_or(false)))
    }
}

/// A point of the frame in position units.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PathPoint { pub x: f64, pub y: f64 }

impl std::ops::Add for PathPoint { type Output = PathPoint; fn add(self, b: PathPoint) -> PathPoint { PathPoint { x: self.x + b.x, y: self.y + b.y } } }
impl std::ops::Sub for PathPoint { type Output = PathPoint; fn sub(self, b: PathPoint) -> PathPoint { PathPoint { x: self.x - b.x, y: self.y - b.y } } }
impl std::ops::Mul<f64> for PathPoint { type Output = PathPoint; fn mul(self, k: f64) -> PathPoint { PathPoint { x: self.x * k, y: self.y * k } } }

/// The motion path's curve: one cubic Bézier per stretch between position keyframes.
pub(crate) struct PathGeometry {
    pub(crate) points: Vec<PathPoint>,
    pub(crate) tangents: Vec<(PathPoint, PathPoint)>,
    aspect: f64,
}

const STEPS: usize = 64;

impl PathGeometry {
    /// None unless the clip's position follows a motion path through at least two keyframes at the same times.
    pub(crate) fn new(k: &ClipKeyframes) -> Option<PathGeometry> {
        let settings = k.motion_path?;
        if k.x.len() < 2 || k.x.len() != k.y.len() || k.x.iter().zip(&k.y).any(|(a, b)| a.time != b.time) { return None; }
        let points = k.x.iter().zip(&k.y).map(|(a, b)| PathPoint { x: a.value, y: b.value }).collect();
        let tangents = k.x.iter().map(|key| match key.spatial {
            Some(s) if s.interpolation != SpatialInterpolation::Linear => (PathPoint { x: s.in_x, y: s.in_y }, PathPoint { x: s.out_x, y: s.out_y }),
            _ => (PathPoint::default(), PathPoint::default()),
        }).collect();
        Some(PathGeometry { points, tangents, aspect: settings.aspect })
    }

    fn controls(&self, i: usize) -> (PathPoint, PathPoint, PathPoint, PathPoint) {
        (self.points[i], self.points[i] + self.tangents[i].1, self.points[i + 1] + self.tangents[i + 1].0, self.points[i + 1])
    }

    pub(crate) fn point(&self, i: usize, t: f64) -> PathPoint {
        let (p0, p1, p2, p3) = self.controls(i);
        let u = 1.0 - t;
        p0 * (u * u * u) + p1 * (3.0 * u * u * t) + p2 * (3.0 * u * t * t) + p3 * (t * t * t)
    }

    /// Distance as seen: x in frame widths counts `aspect` times a frame height.
    fn distance(&self, a: PathPoint, b: PathPoint) -> f64 {
        let (dx, dy) = ((b.x - a.x) * self.aspect, b.y - a.y);
        (dx * dx + dy * dy).sqrt()
    }

    /// The length run so far at each of `STEPS` + 1 even steps of the stretch's parameter. A stretch whose ends and
    /// tangents are all at one place has none (the curve's rounding would give it a length of about 1e-15, which
    /// the timing along the path divides by).
    fn lengths(&self, i: usize) -> Vec<f64> {
        let (p0, p1, p2, p3) = self.controls(i);
        if p0 == p1 && p0 == p2 && p0 == p3 { return vec![0.0; STEPS + 1]; }
        let mut out = Vec::with_capacity(STEPS + 1);
        out.push(0.0);
        let mut last = self.point(i, 0.0);
        for s in 1..=STEPS {
            let p = self.point(i, s as f64 / STEPS as f64);
            out.push(out[s - 1] + self.distance(last, p));
            last = p;
        }
        out
    }

    pub(crate) fn length(&self, i: usize) -> f64 { *self.lengths(i).last().expect("never empty") }

    /// The point a distance along stretch `i` (kept inside it).
    fn point_at_distance(&self, i: usize, s: f64, table: &[f64]) -> PathPoint {
        let total = table[table.len() - 1];
        if !(total > 0.0) { return self.point(i, if s <= 0.0 { 0.0 } else { 1.0 }); }
        let d = min(max(s, 0.0), total);
        let (mut low, mut high) = (0usize, STEPS);
        while high - low > 1 {
            let mid = (low + high) / 2;
            if table[mid] <= d { low = mid } else { high = mid }
        }
        let piece = table[high] - table[low];
        let f = if piece > 0.0 { (d - table[low]) / piece } else { 0.0 };
        self.point(i, (low as f64 + f) / STEPS as f64)
    }

    /// Auto tangents for point `i`: along the line from the point before to the one after; none at the ends.
    pub(crate) fn auto_tangents(&self, i: usize) -> (PathPoint, PathPoint) {
        if i == 0 || i + 1 >= self.points.len() { return (PathPoint::default(), PathPoint::default()); }
        let dir = self.points[i + 1] - self.points[i - 1];
        let a = self.distance(self.points[i - 1], self.points[i]);
        let b = self.distance(self.points[i], self.points[i + 1]);
        if !(a + b > 0.0) { return (PathPoint::default(), PathPoint::default()); }
        (dir * (-a / (a + b) / 3.0), dir * (b / (a + b) / 3.0))
    }
}

impl ClipKeyframes {
    /// Whether the position follows a motion path now (it is on, with at least two keyframes at the same times in
    /// Position X and Y).
    pub fn follows_motion_path(&self) -> bool { PathGeometry::new(self).is_some() }

    /// The position at a source time along the motion path; None when it doesn't follow one.
    pub fn motion_path_position(&self, time: Time) -> Option<PathPoint> {
        let g = PathGeometry::new(self)?;
        if time <= self.x[0].time { return Some(g.points[0]); }
        if time >= self.x[self.x.len() - 1].time { return Some(g.points[g.points.len() - 1]); }
        let i = segment_index(&self.x, time);
        let table = g.lengths(i);
        let (mut a, mut b) = (self.x[i], self.x[i + 1]);
        a.value = 0.0;
        b.value = table[table.len() - 1];
        let s = keyframe_value(&[a, b], time, 0.0);
        Some(g.point_at_distance(i, s, &table))
    }

    /// The Position X keyframes with the distance along the path (frame heights) as their value: the position's
    /// timing on a motion path. None without one.
    pub fn path_distance_keys(&self) -> Option<Vec<Keyframe>> {
        let g = PathGeometry::new(self)?;
        let mut out = self.x.clone();
        let mut run = 0.0;
        for i in 0..out.len() {
            out[i].value = run;
            if i + 1 < out.len() { run += g.length(i); }
        }
        Some(out)
    }

    /// Puts timing edited on the distance keys back on the Position X keyframes, and their times on Position Y's.
    pub(crate) fn apply_path_timing(&mut self, keys: &[Keyframe]) {
        if keys.len() != self.x.len() { return; }
        for (i, k) in keys.iter().enumerate() {
            self.x[i].time = k.time;
            self.x[i].temporal = k.temporal;
            self.x[i].easing = k.easing;
            if i < self.y.len() { self.y[i].time = k.time; }
        }
    }

    /// After any change to the position's keyframes while a motion path is on: Position X and Y get keyframes at the
    /// same times (a missing one takes the value there), every point gets tangents (auto ones worked out again),
    /// roving points their times, and the timing's automatic handles their speeds. `fallback`: the plain position.
    pub(crate) fn sync_motion_path(&mut self, fallback_x: f64, fallback_y: f64) {
        if self.motion_path.is_none() { return; }
        if self.x.is_empty() && self.y.is_empty() { return; }
        let mut times: Vec<Time> = self.x.iter().chain(&self.y).map(|k| k.time).collect();
        times.sort();
        times.dedup();
        let filled = |keys: &Vec<Keyframe>, fallback: f64| -> Vec<Keyframe> {
            let mut by_time: BTreeMap<Time, Keyframe> = BTreeMap::new();
            for k in keys { by_time.entry(k.time).or_insert(*k); }
            let handles = keys.uses_handles();
            times.iter().map(|&t| by_time.get(&t).copied().unwrap_or_else(|| {
                let mut k = Keyframe::new(t, keyframe_value(keys, t, fallback), Easing::Linear);
                if handles { k.temporal = Some(KeyframeTemporal::default()); }
                k
            })).collect()
        };
        self.x = filled(&self.x, fallback_x);
        self.y = filled(&self.y, fallback_y);
        let n = self.x.len();
        for i in 0..n {
            if self.x[i].spatial.is_none() { self.x[i].spatial = Some(SpatialTangents::default()); }
            if i == 0 || i == n - 1 { if let Some(s) = self.x[i].spatial.as_mut() { s.roving = false; } }
            self.y[i].spatial = None;
        }
        if n < 2 { return; }
        let Some(g) = PathGeometry::new(self) else { return };
        // Auto tangents (from the points alone, so in one pass).
        for i in 0..n {
            if self.x[i].spatial.map(|s| s.interpolation) != Some(SpatialInterpolation::AutoBezier) { continue; }
            let (tin, tout) = g.auto_tangents(i);
            if let Some(s) = self.x[i].spatial.as_mut() { s.in_x = tin.x; s.in_y = tin.y; s.out_x = tout.x; s.out_y = tout.y; }
        }
        let g = PathGeometry::new(self).expect("still a path");
        // Roving: each run of roving points between two fixed ones gets times in step with the distance, and
        // straight timing through it, so the speed along the path stays even.
        let lengths: Vec<f64> = (0..n - 1).map(|i| g.length(i)).collect();
        let mut start = 0;
        while start < n - 1 {
            let mut end = start + 1;
            while end < n - 1 && self.x[end].spatial.is_some_and(|s| s.roving) { end += 1; }
            if end > start + 1 { self.rove(start, end, &lengths); }
            start = end;
        }
        // The timing along the path (in distance units).
        if let Some(mut keys) = self.path_distance_keys() {
            if keys.uses_handles() {
                for i in 0..keys.len() { keys.give_handles(i); }
                keys.resolve_handles();
                self.apply_path_timing(&keys);
            }
        }
    }

    fn rove(&mut self, a: usize, b: usize, lengths: &[f64]) {
        let (ta, tb) = (self.x[a].time, self.x[b].time);
        let span = (tb - ta).0;
        if span <= (b - a) as i64 { return; }
        let mut cumulative = vec![0.0];
        for l in &lengths[a..b] { let last = cumulative[cumulative.len() - 1]; cumulative.push(last + l); }
        let total = cumulative[cumulative.len() - 1];
        let mut previous = ta;
        for i in a + 1..b {
            let share = if total > 0.0 { cumulative[i - a] / total } else { (i - a) as f64 / (b - a) as f64 };
            let mut t = ta + Time((span as f64 * share).round() as i64);
            t = t.max(previous + Time(1));
            t = t.min(tb - Time((b - i) as i64));
            self.x[i].time = t;
            self.y[i].time = t;
            previous = t;
        }
        for i in a..=b {
            if i < b { self.x[i].easing = Easing::Linear; }
            let Some(t) = self.x[i].temporal.as_mut() else { continue };
            if i > a { t.incoming = TemporalSide::Linear; }
            if i < b { t.outgoing = TemporalSide::Linear; }
            if t.mode == HandleMode::Auto || t.mode == HandleMode::Continuous { t.mode = HandleMode::Broken; }
        }
        if self.x.uses_handles() {
            for i in a..b {
                if self.x[i].temporal.is_none() || self.x[i + 1].temporal.is_none() {
                    self.x.give_handles(i);
                    self.x.give_handles(i + 1);
                    if let Some(t) = self.x[i].temporal.as_mut() { t.outgoing = TemporalSide::Linear; }
                    if let Some(t) = self.x[i + 1].temporal.as_mut() { t.incoming = TemporalSide::Linear; }
                }
            }
        }
    }
}

impl Clip {
    /// After any change to the position's keyframes while a motion path is on (`ClipKeyframes::sync_motion_path`).
    pub(crate) fn sync_motion_path(&mut self) {
        let mut k = self.clip_keyframes();
        if k.motion_path.is_none() { return; }
        let before = k.clone();
        k.sync_motion_path(self.transform.x, self.transform.y);
        if k != before { self.set_clip_keyframes(&k); }
    }
}
