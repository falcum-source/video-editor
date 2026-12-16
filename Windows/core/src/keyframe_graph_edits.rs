//! The keyframe graph for the screens, as Core/Sources/EditorCore/KeyframeGraphEdits.swift (Premiere's Effect
//! Controls graph): samples of the value and speed graphs of any keyframed number of a clip, its keyframes with their
//! handles in graph space, and the edits made there. Times given to and returned by these are TIMELINE times;
//! keyframes are found within half a frame of them. Every edit works on a copy of the clip (a failed one changes
//! nothing).

use crate::edits::{EditError, EditResult};
use crate::effects::Effect;
use crate::graphics::GraphicParameter;
use crate::keyframe_graph::*;
use crate::keyframes::{keyframe_value, Animatable, ClipKeyframes, ClipProperty, Keyframe};
use crate::masks::{Mask, MaskParameter};
use crate::model::*;
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};

/// Any keyframed number of a clip.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum KeyframedProperty {
    Clip { property: ClipProperty },
    Effect { id: Id, parameter: String },
    /// A sound effect's setting. Not editable here yet: the sound effects' settings and ranges aren't in this core.
    AudioEffect { id: Id, parameter: String },
    Mask { id: Id, parameter: MaskParameter },
    Shape { id: Id, parameter: GraphicParameter },
    /// The creative look's intensity.
    LutIntensity,
    /// A number of the colour correction (color_keyframes.rs).
    Color { parameter: crate::color_keyframes::ColorParameter },
}

impl KeyframedProperty {
    fn is_clip(&self, p: ClipProperty) -> bool { matches!(self, KeyframedProperty::Clip { property } if *property == p) }
}

/// One point of the graph.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphSample {
    /// Timeline time.
    pub time: Time,
    /// The value there (inside the setting's range, as it plays); along a motion path: the distance travelled.
    pub value: f64,
    /// How fast it changes, value units per second of TIMELINE time (the speed graph).
    pub speed: f64,
}

/// A handle of a keyframe in graph space.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphHandle {
    /// Where its end is: timeline time and value (may be past the setting's range).
    pub time: Time,
    pub value: f64,
    /// Its speed, value units per second of timeline time, and influence 0…1.
    pub speed: f64,
    pub influence: f64,
}

/// A keyframe as the graph shows it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphKey {
    /// Timeline time: pass it back to the edits.
    pub time: Time,
    pub source_time: Time,
    pub value: f64,
    /// Its menu item; None for a mix no item gives.
    pub interpolation: Option<KeyframeInterpolation>,
    pub mode: HandleMode,
    /// Only for Bézier sides with a keyframe on that side.
    pub in_handle: Option<KeyframeGraphHandle>,
    pub out_handle: Option<KeyframeGraphHandle>,
    /// A roving point of a motion path (its time is worked out).
    pub roving: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct KeyframeGraph {
    /// In time order; the requested count evenly over the range plus every keyframe in it (and the moment before a
    /// hold's jump), so lines between them draw the curve with its jumps upright.
    pub samples: Vec<KeyframeGraphSample>,
    pub keyframes: Vec<KeyframeGraphKey>,
    /// Lowest to highest of the samples and handles (value) and of the samples (speed), for fitting the view.
    pub value_bounds: (f64, f64),
    pub speed_bounds: (f64, f64),
    /// Position X along a motion path: values are the distance along the path (frame heights).
    pub shows_path_distance: bool,
}

/// Keyframes copied from a graph, pasted keeping their spacing.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct KeyframeClipboard {
    /// Times from the first copied keyframe, in TIMELINE time.
    pub keyframes: Vec<Keyframe>,
}

impl KeyframeClipboard {
    pub fn is_empty(&self) -> bool { self.keyframes.is_empty() }
}

/// One point of the motion path, for drawing it over the picture.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MotionPathGraphPoint {
    /// Timeline time.
    pub time: Time,
    pub position: PathPoint,
    /// Where the tangent handles end (point + tangent); equal to `position` for a corner.
    pub in_handle: PathPoint,
    pub out_handle: PathPoint,
    pub interpolation: SpatialInterpolation,
    pub roving: bool,
}

/// The motion path for drawing it over the picture.
#[derive(Clone, Debug, PartialEq)]
pub struct MotionPathGraph {
    pub points: Vec<MotionPathGraphPoint>,
    /// The curve, `count` points evenly along its parameter, for a line.
    pub curve: Vec<PathPoint>,
    /// Where the clip is on each frame between the first and last keyframe.
    pub frame_dots: Vec<PathPoint>,
    /// Total length, frame heights.
    pub length: f64,
    pub constant_speed: bool,
}

// MARK: Reading and writing any keyframed number

/// What an edit of a clip's keyframes needs to know: the clip, the value range and how near a time finds a keyframe.
pub(crate) struct KeyframeEditContext {
    pub clip: Clip,
    pub range: (f64, f64),
    /// Half a timeline frame in source time.
    pub tolerance: Time,
}

impl KeyframeEditContext {
    /// The indices of the keyframes at timeline times (each within `tolerance`; times with none are skipped).
    pub fn indices(&self, keys: &[Keyframe], times: &[Time]) -> Vec<usize> {
        let mut out: Vec<usize> = vec![];
        for &t in times {
            let source = self.clip.source_time(t);
            let mut near: Option<usize> = None;
            for i in 0..keys.len() {
                if near.is_none_or(|n| (keys[i].time - source).0.abs() < (keys[n].time - source).0.abs()) { near = Some(i); }
            }
            if let Some(i) = near {
                if (keys[i].time - source).0.abs() < self.tolerance.0 && !out.contains(&i) { out.push(i); }
            }
        }
        out.sort();
        out
    }
}

fn clamp(v: f64, (low, high): (f64, f64)) -> f64 { crate::keyframes::clamp(v, low, high) }

const WIDE: (f64, f64) = (f64::MIN, f64::MAX);

impl Project {
    /// A keyframed number's keyframes, range and plain value on a clip. Refused when the effect, mask, shape or look
    /// is gone.
    pub(crate) fn keyframe_list(&self, property: &KeyframedProperty, clip: &Clip) -> EditResult<(Vec<Keyframe>, (f64, f64), f64)> {
        match property {
            KeyframedProperty::Clip { property: p } => Ok((clip.keys_of(*p), p.range(), clip.static_value(*p))),
            KeyframedProperty::Effect { id, parameter } => {
                let e = clip.effect_list().into_iter().flatten().find(|e| e.id == *id).ok_or(EditError::NoSuchEffect)?;
                let p = e.info().and_then(|k| k.param(parameter)).ok_or(EditError::OutOfRange)?;
                let a = e.parameters.get(parameter).cloned().unwrap_or(Animatable::constant(p.default));
                Ok((a.keyframes, (p.min, p.max), a.value))
            }
            KeyframedProperty::AudioEffect { .. } => Err(EditError::OutOfRange),
            KeyframedProperty::Mask { id, parameter: p } => {
                let m = clip.mask_list().into_iter().flatten().find(|m| m.id == *id).ok_or(EditError::NoSuchMask)?;
                Ok((m.get(*p).keyframes.clone(), p.range(), m.get(*p).value))
            }
            KeyframedProperty::Shape { id, parameter: p } => {
                let g = clip.graphic.as_ref().ok_or(EditError::OutOfRange)?;
                let s = g.shapes.iter().find(|s| s.id == *id).ok_or(EditError::OutOfRange)?;
                let a = s.parameters.get(p.key()).cloned().unwrap_or(Animatable::constant(p.default_value()));
                Ok((a.keyframes, p.range(), a.value))
            }
            KeyframedProperty::LutIntensity => {
                let lut = clip.color_adjustment().lut.ok_or(EditError::OutOfRange)?;
                Ok((lut.intensity_keyframes, (0.0, 1.0), lut.intensity))
            }
            KeyframedProperty::Color { parameter: p } => {
                let color = clip.color_adjustment();
                Ok((color.keyframes.get(p).cloned().unwrap_or_default(), p.range(), p.value(&color)))
            }
        }
    }

    /// Writes keyframes back into a clip; nothing is written when they are what it has (no undo step).
    fn write_keyframes(keys: Vec<Keyframe>, property: &KeyframedProperty, clip: &mut Clip) -> EditResult<()> {
        match property {
            KeyframedProperty::Clip { property: p } => {
                let mut k = clip.clip_keyframes();
                if *k.get(*p) != keys { *k.get_mut(*p) = keys; clip.set_clip_keyframes(&k); }
            }
            KeyframedProperty::Effect { id, parameter } => {
                let i = clip.effects.iter().position(|v| serde_json::from_value::<Effect>(v.clone()).is_ok_and(|e| e.id == *id))
                    .ok_or(EditError::NoSuchEffect)?;
                let mut e: Effect = serde_json::from_value(clip.effects[i].clone()).map_err(|_| EditError::NoSuchEffect)?;
                let p = e.info().and_then(|k| k.param(parameter)).ok_or(EditError::NoSuchEffect)?;
                let mut a = e.parameters.get(parameter).cloned().unwrap_or(Animatable::constant(p.default));
                if a.keyframes != keys {
                    a.keyframes = keys;
                    e.parameters.insert(parameter.clone(), a);
                    clip.effects[i] = e.to_value();
                }
            }
            KeyframedProperty::AudioEffect { .. } => return Err(EditError::NoSuchEffect),
            KeyframedProperty::Mask { id, parameter: p } => {
                let i = clip.masks.iter().position(|v| serde_json::from_value::<Mask>(v.clone()).is_ok_and(|m| m.id == *id))
                    .ok_or(EditError::NoSuchMask)?;
                let mut m: Mask = serde_json::from_value(clip.masks[i].clone()).map_err(|_| EditError::NoSuchMask)?;
                if m.get(*p).keyframes != keys {
                    m.get_mut(*p).keyframes = keys;
                    clip.masks[i] = m.to_value();
                }
            }
            KeyframedProperty::Shape { id, parameter: p } => {
                let g = clip.graphic.as_mut().ok_or(EditError::OutOfRange)?;
                let s = g.shapes.iter_mut().find(|s| s.id == *id).ok_or(EditError::OutOfRange)?;
                let mut a = s.parameters.get(p.key()).cloned().unwrap_or(Animatable::constant(p.default_value()));
                if a.keyframes != keys {
                    a.keyframes = keys;
                    s.parameters.insert(p.key().to_string(), a);
                }
            }
            KeyframedProperty::LutIntensity => {
                let mut color = clip.color_adjustment();
                let lut = color.lut.as_mut().ok_or(EditError::OutOfRange)?;
                if lut.intensity_keyframes != keys {
                    lut.intensity_keyframes = keys;
                    clip.set_color_adjustment(&color);
                }
            }
            KeyframedProperty::Color { parameter: p } => {
                let mut color = clip.color_adjustment();
                if color.keyframes.get(p).cloned().unwrap_or_default() != keys {
                    if keys.is_empty() { color.keyframes.remove(p); } else { color.keyframes.insert(*p, keys); }
                    clip.set_color_adjustment(&color);
                }
            }
        }
        Ok(())
    }

    /// Changes a keyframed number's keyframes on a clip (not on a locked track). Values are kept inside the range, the
    /// list sorted with no time twice (else `OutOfRange`), automatic handles worked out again and a motion path kept
    /// in step. With `timing`, Position X and Y on a motion path give the path's distance keys, whose number and
    /// values must stay as they are.
    pub(crate) fn change_keyframes(&mut self, property: &KeyframedProperty, clip_id: Id, timing: bool,
                                   body: impl FnOnce(&mut Vec<Keyframe>, &KeyframeEditContext) -> EditResult<()>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let mut clip = self.tracks[t].clips[c].clone();
        if let KeyframedProperty::Clip { property: p } = property {
            if p.is_picture() && self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        }
        let tolerance = self.tolerance_for(&clip);
        if timing && (property.is_clip(ClipProperty::X) || property.is_clip(ClipProperty::Y)) {
            if let Some(mut keys) = clip.clip_keyframes().path_distance_keys() {
                let before = keys.clone();
                body(&mut keys, &KeyframeEditContext { clip: clip.clone(), range: (0.0, f64::MAX), tolerance })?;
                if keys.len() != before.len() || keys.iter().zip(&before).any(|(a, b)| a.value != b.value)
                    || keys.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange); }
                keys.resolve_handles();
                let mut k = clip.clip_keyframes();
                k.apply_path_timing(&keys);
                if k != clip.clip_keyframes() { clip.set_clip_keyframes(&k); }
                clip.sync_motion_path();
                self.tracks[t].clips[c] = clip;
                return Ok(());
            }
        }
        let (mut keys, range, _) = self.keyframe_list(property, &clip)?;
        body(&mut keys, &KeyframeEditContext { clip: clip.clone(), range, tolerance })?;
        for k in &mut keys {
            if !k.value.is_finite() { return Err(EditError::OutOfRange); }
            k.value = clamp(k.value, range);
        }
        if keys.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange); }
        if keys.uses_handles() {
            for i in 0..keys.len() { keys.give_handles(i); }
            keys.resolve_handles();
        }
        Project::write_keyframes(keys, property, &mut clip)?;
        if property.is_clip(ClipProperty::X) || property.is_clip(ClipProperty::Y) { clip.sync_motion_path(); }
        self.tracks[t].clips[c] = clip;
        Ok(())
    }

    fn edit_context(&self, clip: &Clip, range: (f64, f64)) -> KeyframeEditContext {
        KeyframeEditContext { clip: clip.clone(), range, tolerance: self.tolerance_for(clip) }
    }

    /// Source seconds per timeline second at a timeline time (negative when reversed, 0 on a freeze frame).
    pub fn source_rate(&self, clip: &Clip, time: Time) -> f64 {
        if clip.freeze { return 0.0; }
        if !clip.is_remapped() { return clip.speed; }
        let h = Time::seconds(0.001);
        let (a, b) = ((time - h).max(clip.start), (time + h).min(clip.end()));
        if b <= a { return clip.speed; }
        (clip.source_time(b) - clip.source_time(a)).0 as f64 / (b - a).0 as f64
    }
}

// MARK: The graph

impl Project {
    /// The value and speed graphs of a keyframed number of a clip over a timeline range (`count` even samples, at
    /// least 2, plus the keyframes), with its keyframes and their handles.
    pub fn graph_samples(&self, property: &KeyframedProperty, clip_id: Id, range: TimeRange, count: usize) -> EditResult<KeyframeGraph> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let (list_keys, list_range, fallback) = self.keyframe_list(property, &clip)?;
        let ck = clip.clip_keyframes();
        let path = ck.follows_motion_path();
        let is_distance = path && property.is_clip(ClipProperty::X);
        let component_y = path && property.is_clip(ClipProperty::Y);
        let keys = if is_distance { ck.path_distance_keys().expect("follows a path") } else { list_keys };
        let clamp_range = if is_distance { WIDE } else { list_range };

        let n = count.max(2);
        let mut times: Vec<Time> = (0..n).map(|i| range.start + range.duration.scaled(i as f64 / (n - 1) as f64)).collect();
        for (i, k) in keys.iter().enumerate() {
            let t = clip.timeline_time_at_source(k.time);
            if t >= range.start && t <= range.end() { times.push(t); }
            // Just before a hold's jump.
            if i + 1 < keys.len() && CurveSegment::new(k, &keys[i + 1]).hold {
                let next = clip.timeline_time_at_source(keys[i + 1].time);
                let before = next - Time(if next > t { 1 } else { -1 });
                if before >= range.start && before <= range.end() { times.push(before); }
            }
        }
        times.sort();
        times.dedup();

        let value = |t: Time| -> f64 {
            if component_y { return clip.value_of(ClipProperty::Y, t); }
            if keys.is_empty() { return fallback; }
            clamp(keyframe_value(&keys, clip.source_time(t), fallback), clamp_range)
        };
        let speed = |t: Time| -> f64 {
            if component_y {
                let h = Time::seconds(0.001);
                return (clip.value_of(ClipProperty::Y, t + h) - clip.value_of(ClipProperty::Y, t - h)) / (2.0 * h.as_seconds());
            }
            let source = clip.source_time(t);
            let raw = keyframe_value(&keys, source, fallback);
            // Held at the range's edge: not moving.
            if raw < clamp_range.0 || raw > clamp_range.1 { return 0.0; }
            keyframe_slope(&keys, source) * self.source_rate(&clip, t)
        };
        let samples: Vec<KeyframeGraphSample> = times.iter().map(|&t| KeyframeGraphSample { time: t, value: value(t), speed: speed(t) }).collect();

        let full = keys.with_handles();
        let mut graph_keys: Vec<KeyframeGraphKey> = vec![];
        if !component_y {
            for (i, k) in full.iter().enumerate() {
                let t = k.temporal.expect("given handles");
                let at = clip.timeline_time_at_source(k.time);
                let rate = self.source_rate(&clip, at);
                let handle = |side: KeyframeHandleSide| -> Option<KeyframeGraphHandle> {
                    let other = if side == KeyframeHandleSide::Incoming { i as isize - 1 } else { i as isize + 1 };
                    if other < 0 || other as usize >= full.len() { return None; }
                    let (h, kind) = if side == KeyframeHandleSide::Incoming { (t.in_handle, t.incoming) } else { (t.out_handle, t.outgoing) };
                    if kind != TemporalSide::Bezier { return None; }
                    let span = (full[other as usize].time - k.time).as_seconds();
                    let dt = span * h.influence;
                    let source = k.time + Time::seconds(dt);
                    Some(KeyframeGraphHandle { time: clip.timeline_time_at_source(source), value: k.value + h.speed * dt,
                                               speed: h.speed * rate, influence: h.influence })
                };
                graph_keys.push(KeyframeGraphKey {
                    time: at, source_time: k.time, value: k.value, interpolation: t.interpolation(), mode: t.mode,
                    in_handle: handle(KeyframeHandleSide::Incoming), out_handle: handle(KeyframeHandleSide::Outgoing),
                    roving: is_distance && i < ck.x.len() && ck.x[i].spatial.is_some_and(|s| s.roving),
                });
            }
        } else {
            graph_keys = ck.y.iter().map(|k| KeyframeGraphKey {
                time: clip.timeline_time_at_source(k.time), source_time: k.time, value: k.value, interpolation: None,
                mode: HandleMode::Broken, in_handle: None, out_handle: None, roving: false,
            }).collect();
        }
        let mut values: Vec<f64> = samples.iter().map(|s| s.value).collect();
        for k in &graph_keys { values.extend([k.in_handle.map(|h| h.value), k.out_handle.map(|h| h.value)].into_iter().flatten()); }
        let bounds = |v: &[f64]| -> (f64, f64) {
            if v.is_empty() { return (0.0, 0.0); }
            (v.iter().copied().fold(f64::INFINITY, f64::min), v.iter().copied().fold(f64::NEG_INFINITY, f64::max))
        };
        let speeds: Vec<f64> = samples.iter().map(|s| s.speed).collect();
        Ok(KeyframeGraph { value_bounds: bounds(&values), speed_bounds: bounds(&speeds), samples, keyframes: graph_keys,
                           shows_path_distance: is_distance })
    }

    /// Every keyframe of a keyframed number, as timeline times (select all).
    pub fn keyframe_times_of(&self, property: &KeyframedProperty, clip_id: Id) -> EditResult<Vec<Time>> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?;
        let mut out: Vec<Time> = self.keyframe_list(property, clip)?.0.iter().map(|k| clip.timeline_time_at_source(k.time)).collect();
        out.sort();
        Ok(out)
    }
}

// MARK: Graph edits

impl Project {
    /// Moves keyframes (found at timeline times) by a time (put on the frame grid) and a value change (kept in range).
    /// They must stay inside the clip and can't pass or land on a keyframe that isn't moving. On a motion path
    /// Position X and Y keyframes move together, and Position X's value can't be changed here. Gives the keyframes'
    /// new timeline times.
    pub fn move_keyframes(&mut self, property: &KeyframedProperty, clip_id: Id, times: &[Time], offset: Time, delta: f64) -> EditResult<Vec<Time>> {
        if !delta.is_finite() { return Err(EditError::OutOfRange); }
        let step = self.settings.frame_rate.snap(offset);
        let (t, c) = self.located(clip_id)?;
        let path = self.tracks[t].clips[c].clip_keyframes().follows_motion_path();
        let is_path_position = path && (property.is_clip(ClipProperty::X) || property.is_clip(ClipProperty::Y));
        if is_path_position && property.is_clip(ClipProperty::X) && delta != 0.0 { return Err(EditError::OutOfRange); }
        let mut moved: Vec<Time> = vec![];
        let mut mover = |keys: &mut Vec<Keyframe>, cx: &KeyframeEditContext, delta: f64| -> EditResult<()> {
            let clip = &cx.clip;
            let picked = cx.indices(keys, times);
            if picked.is_empty() { return Ok(()); }
            let mut out = keys.clone();
            for &i in &picked {
                let at = clip.timeline_time_at_source(keys[i].time) + step;
                if at < clip.start || at > clip.end() { return Err(EditError::OutOfRange); }
                out[i].time = clip.source_time(at);
                out[i].value += delta;
            }
            for &i in &picked {
                if (0..keys.len()).filter(|j| !picked.contains(j)).any(|j| (keys[j].time - out[i].time).0.abs() < cx.tolerance.0) {
                    return Err(EditError::OutOfRange);
                }
            }
            // Order kept: nothing passes another.
            if out.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange); }
            moved = picked.iter().map(|&i| clip.timeline_time_at_source(out[i].time)).collect();
            *keys = out;
            Ok(())
        };
        if is_path_position {
            // The times on the path's distance keys (moves X and Y), the value on Y. Both or neither: on a copy.
            let mut copy = self.clone();
            if delta != 0.0 {
                copy.change_keyframes(&KeyframedProperty::Clip { property: ClipProperty::Y }, clip_id, false, |keys, cx| {
                    for i in cx.indices(keys, times) { keys[i].value += delta; }
                    Ok(())
                })?;
            }
            if step != Time::ZERO {
                copy.change_keyframes(&KeyframedProperty::Clip { property: ClipProperty::X }, clip_id, true, |keys, cx| mover(keys, cx, 0.0))?;
            } else {
                let clip = &self.tracks[t].clips[c];
                let x = clip.clip_keyframes().x;
                let cx = self.edit_context(clip, (0.0, 0.0));
                moved = cx.indices(&x, times).iter().map(|&i| clip.timeline_time_at_source(x[i].time)).collect();
            }
            *self = copy;
            return Ok(moved);
        }
        self.change_keyframes(property, clip_id, false, |keys, cx| mover(keys, cx, delta))?;
        Ok(moved)
    }

    /// Sets the interpolation of keyframes (found at timeline times) at once. Keyframes without handles get them (the
    /// curve as it was). On a motion path, Position X and Y's timing is the path's.
    pub fn set_keyframe_interpolation(&mut self, kind: KeyframeInterpolation, property: &KeyframedProperty, clip_id: Id, times: &[Time]) -> EditResult<()> {
        self.change_keyframes(property, clip_id, true, |keys, cx| {
            let picked = cx.indices(keys, times);
            if picked.is_empty() { return Ok(()); }
            if !keys.uses_handles() { *keys = keys.with_handles(); }
            for i in picked { keys.set_interpolation(kind, i); }
            Ok(())
        })
    }

    /// Drags a keyframe's handle to a point of the value graph (timeline time, value). Its influence is how far the
    /// point is into the stretch on that side (0.001…1), its speed the slope to it. A continuous or auto keyframe
    /// turns its other handle with it unless `break_handles`.
    pub fn set_keyframe_handle_to(&mut self, property: &KeyframedProperty, clip_id: Id, time: Time, side: KeyframeHandleSide,
                                  handle_time: Time, value: f64, break_handles: bool) -> EditResult<()> {
        if !value.is_finite() { return Err(EditError::OutOfRange); }
        self.change_keyframes(property, clip_id, true, |keys, cx| {
            let clip = &cx.clip;
            let Some(&i) = cx.indices(keys, &[time]).first() else { return Ok(()) };
            let other = if side == KeyframeHandleSide::Incoming { i as isize - 1 } else { i as isize + 1 };
            if other < 0 || other as usize >= keys.len() { return Err(EditError::OutOfRange); }
            let span = (keys[other as usize].time - keys[i].time).as_seconds();
            let at = handle_time.clamped(clip.start, clip.end());
            let offset = (clip.source_time(at) - keys[i].time).as_seconds();
            // A point on the wrong side counts as at the keyframe.
            let along = if span != 0.0 { (offset / span).max(0.0) } else { 0.0 };
            let influence = along.max(0.001).min(1.0);
            let dt = span * influence;
            let old = keys[i].temporal.unwrap_or_else(|| keys.with_handles()[i].temporal.expect("given handles"));
            let speed = if along > 0.0005 && dt != 0.0 { (value - keys[i].value) / (span * along) }
                else if side == KeyframeHandleSide::Incoming { old.in_handle.speed } else { old.out_handle.speed };
            keys.set_handle(side, i, TemporalHandle::with(speed, influence), break_handles);
            Ok(())
        })
    }

    /// Sets a keyframe's handle by numbers (the keyframe velocity dialog): speed in value units per second of
    /// TIMELINE time, influence 0…1.
    pub fn set_keyframe_handle(&mut self, property: &KeyframedProperty, clip_id: Id, time: Time, side: KeyframeHandleSide,
                               speed: f64, influence: f64, break_handles: bool) -> EditResult<()> {
        if !speed.is_finite() || !influence.is_finite() { return Err(EditError::OutOfRange); }
        let rate = {
            let (t, c) = self.located(clip_id)?;
            let clip = &self.tracks[t].clips[c];
            self.source_rate(clip, self.settings.frame_rate.snap(time).clamped(clip.start, clip.end()))
        };
        if rate == 0.0 { return Err(EditError::OutOfRange); }
        self.change_keyframes(property, clip_id, true, |keys, cx| {
            let Some(&i) = cx.indices(keys, &[time]).first() else { return Ok(()) };
            keys.set_handle(side, i, TemporalHandle::with(speed / rate, influence), break_handles);
            Ok(())
        })
    }

    /// Copies keyframes (found at timeline times) with their curves, timed from the first of them.
    pub fn copy_keyframes(&self, property: &KeyframedProperty, clip_id: Id, times: &[Time]) -> EditResult<KeyframeClipboard> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?;
        let keys = self.keyframe_list(property, clip)?.0;
        let picked = self.edit_context(clip, (0.0, 0.0)).indices(&keys, times);
        if picked.is_empty() { return Ok(KeyframeClipboard::default()); }
        let mut out: Vec<Keyframe> = picked.iter().map(|&i| {
            let mut k = keys[i];
            k.time = clip.timeline_time_at_source(k.time);
            if !property.is_clip(ClipProperty::X) { k.spatial = None; }
            k
        }).collect();
        out.sort_by_key(|k| k.time);
        let first = out[0].time;
        for k in &mut out { k.time = k.time - first; }
        Ok(KeyframeClipboard { keyframes: out })
    }

    /// Pastes copied keyframes into a keyframed number of a clip with the first at a timeline time (on the frame
    /// grid), the rest at their spacing; ones that would land outside the clip are left out, ones at a keyframe's time
    /// replace it. Values are kept inside the range. Gives their timeline times.
    pub fn paste_keyframes(&mut self, board: &KeyframeClipboard, property: &KeyframedProperty, clip_id: Id, time: Time) -> EditResult<Vec<Time>> {
        if board.is_empty() { return Err(EditError::NothingToPaste); }
        let base = self.settings.frame_rate.snap(time);
        let mut pasted: Vec<Time> = vec![];
        self.change_keyframes(property, clip_id, false, |keys, cx| {
            let clip = &cx.clip;
            let handles = keys.uses_handles() || board.keyframes.iter().any(|k| k.temporal.is_some());
            if handles && !keys.uses_handles() { *keys = keys.with_handles(); }
            for k in &board.keyframes {
                let mut k = *k;
                let t = base + k.time;
                if t < clip.start || t > clip.end() || !k.value.is_finite() { continue; }
                k.time = clip.source_time(t);
                k.value = clamp(k.value, cx.range);
                if !property.is_clip(ClipProperty::X) { k.spatial = None; }
                keys.retain(|x| (x.time - k.time).0.abs() >= cx.tolerance.0);
                keys.push(k);
                keys.sort_by_key(|x| x.time);
                pasted.push(t);
            }
            if handles {
                // Pasted ones without handles get them from their easing.
                for i in 0..keys.len() { if keys[i].temporal.is_none() { keys.give_handles(i); } }
            }
            let mut unique: Vec<Keyframe> = vec![];
            for k in keys.iter() { if unique.last().is_none_or(|u| u.time != k.time) { unique.push(*k); } }
            *keys = unique;
            Ok(())
        })?;
        pasted.sort();
        Ok(pasted)
    }
}

// MARK: Motion path edits

impl Project {
    fn change_path(&mut self, clip_id: Id, body: impl FnOnce(&mut ClipKeyframes, &Clip, &KeyframeEditContext, f64, f64) -> EditResult<()>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let mut clip = self.tracks[t].clips[c].clone();
        let cx = self.edit_context(&clip, ClipProperty::X.range());
        let before = clip.clip_keyframes();
        let mut k = before.clone();
        let (fx, fy) = (clip.transform.x, clip.transform.y);
        body(&mut k, &clip, &cx, fx, fy)?;
        k.sync_motion_path(fx, fy);
        if k != before { clip.set_clip_keyframes(&k); }
        self.tracks[t].clips[c] = clip;
        Ok(())
    }

    /// Turns the motion path on (the position follows a smooth curve through its keyframes) or off (X and Y animate
    /// on their own again, both with the path's easing).
    pub fn set_motion_path(&mut self, on: bool, clip_id: Id) -> EditResult<()> {
        let aspect = self.settings.width as f64 / self.settings.height.max(1) as f64;
        self.change_path(clip_id, |k, _, _, _, _| {
            if on {
                if k.motion_path.is_none() {
                    k.motion_path = Some(MotionPathSettings::new(aspect));
                    // Handles in X's units mean nothing along the path: the timing starts from the easing.
                    for key in &mut k.x { key.temporal = None; }
                } else if let Some(m) = k.motion_path.as_mut() {
                    m.aspect = MotionPathSettings::new(aspect).aspect;
                }
            } else {
                if k.motion_path.is_none() { return Ok(()); }
                k.motion_path = None;
                let shared = k.x.len() == k.y.len();
                for i in 0..k.x.len() {
                    k.x[i].spatial = None;
                    k.x[i].temporal = None;
                    if shared { k.y[i].easing = k.x[i].easing; k.y[i].temporal = None; }
                }
            }
            Ok(())
        })
    }

    /// Sets how the path goes through points (found at timeline times).
    pub fn set_spatial_interpolation(&mut self, kind: SpatialInterpolation, clip_id: Id, times: &[Time]) -> EditResult<()> {
        self.change_path(clip_id, |k, _, cx, fx, fy| {
            if k.motion_path.is_none() { return Err(EditError::OutOfRange); }
            k.sync_motion_path(fx, fy);
            let Some(g) = PathGeometry::new(k) else { return Ok(()) };
            for i in cx.indices(&k.x, times) {
                let mut s = k.x[i].spatial.unwrap_or_default();
                if (kind == SpatialInterpolation::Bezier || kind == SpatialInterpolation::ContinuousBezier)
                    && s.interpolation == SpatialInterpolation::Linear {
                    // From a corner: start from the smooth tangents.
                    let (tin, tout) = g.auto_tangents(i);
                    s.in_x = tin.x; s.in_y = tin.y; s.out_x = tout.x; s.out_y = tout.y;
                }
                if kind == SpatialInterpolation::ContinuousBezier { align_tangents(&mut s, KeyframeHandleSide::Outgoing); }
                s.interpolation = kind;
                k.x[i].spatial = Some(s.tidied());
            }
            Ok(())
        })
    }

    /// Drags a path point's tangent handle so its end is at a place (position units). A continuous or auto point turns
    /// the other tangent with it (auto becomes continuous) unless `break_tangents`; a corner or a Bézier point moves
    /// this one alone (a corner becomes Bézier).
    pub fn set_motion_path_tangent(&mut self, clip_id: Id, time: Time, side: KeyframeHandleSide, handle: PathPoint, break_tangents: bool) -> EditResult<()> {
        if !handle.x.is_finite() || !handle.y.is_finite() { return Err(EditError::OutOfRange); }
        self.change_path(clip_id, |k, _, cx, fx, fy| {
            if k.motion_path.is_none() { return Err(EditError::OutOfRange); }
            k.sync_motion_path(fx, fy);
            let Some(&i) = cx.indices(&k.x, &[time]).first() else { return Ok(()) };
            if i >= k.y.len() { return Ok(()); }
            let p = PathPoint { x: k.x[i].value, y: k.y[i].value };
            let mut s = k.x[i].spatial.unwrap_or_default();
            if s.interpolation == SpatialInterpolation::Linear { s.in_x = 0.0; s.in_y = 0.0; s.out_x = 0.0; s.out_y = 0.0; }
            let v = handle - p;
            if side == KeyframeHandleSide::Incoming { s.in_x = v.x; s.in_y = v.y } else { s.out_x = v.x; s.out_y = v.y }
            if break_tangents || s.interpolation == SpatialInterpolation::Bezier || s.interpolation == SpatialInterpolation::Linear {
                s.interpolation = SpatialInterpolation::Bezier;
            } else {
                s.interpolation = SpatialInterpolation::ContinuousBezier;
                align_tangents(&mut s, side);
            }
            k.x[i].spatial = Some(s.tidied());
            Ok(())
        })
    }

    /// Moves a point of the motion path (its Position X and Y keyframe values, kept in range).
    pub fn move_motion_path_point(&mut self, clip_id: Id, time: Time, point: PathPoint) -> EditResult<()> {
        if !point.x.is_finite() || !point.y.is_finite() { return Err(EditError::OutOfRange); }
        self.change_path(clip_id, |k, _, cx, fx, fy| {
            if k.motion_path.is_none() { return Err(EditError::OutOfRange); }
            k.sync_motion_path(fx, fy);
            let Some(&i) = cx.indices(&k.x, &[time]).first() else { return Ok(()) };
            if i >= k.y.len() { return Ok(()); }
            k.x[i].value = ClipProperty::X.clamp(point.x);
            k.y[i].value = ClipProperty::Y.clamp(point.y);
            Ok(())
        })
    }

    /// Roving on or off for path points (found at timeline times; None: every point between the first and last).
    /// The first and last never rove.
    pub fn set_motion_path_roving(&mut self, on: bool, clip_id: Id, times: Option<&[Time]>) -> EditResult<()> {
        self.change_path(clip_id, |k, _, cx, fx, fy| {
            if k.motion_path.is_none() { return Err(EditError::OutOfRange); }
            k.sync_motion_path(fx, fy);
            let n = k.x.len();
            let picked: Vec<usize> = match times { Some(t) => cx.indices(&k.x, t), None => (0..n).collect() };
            for i in picked {
                if i > 0 && i + 1 < n { if let Some(s) = k.x[i].spatial.as_mut() { s.roving = on; } }
            }
            Ok(())
        })
    }

    /// The motion path of a clip for drawing over the picture; None when its position doesn't follow one.
    pub fn motion_path_graph(&self, clip_id: Id, count: usize) -> Option<MotionPathGraph> {
        let clip = self.clip(clip_id)?;
        let k = clip.clip_keyframes();
        let g = PathGeometry::new(&k)?;
        let points: Vec<MotionPathGraphPoint> = k.x.iter().enumerate().map(|(i, key)| {
            let s = key.spatial.unwrap_or(SpatialTangents { interpolation: SpatialInterpolation::Linear, ..SpatialTangents::default() });
            let (tin, tout) = g.tangents[i];
            MotionPathGraphPoint { time: clip.timeline_time_at_source(key.time), position: g.points[i],
                                   in_handle: g.points[i] + tin, out_handle: g.points[i] + tout,
                                   interpolation: s.interpolation, roving: s.roving }
        }).collect();
        let segments = g.points.len() - 1;
        let n = count.max(2);
        let curve: Vec<PathPoint> = (0..n).map(|j| {
            let u = j as f64 / (n - 1) as f64 * segments as f64;
            let i = (u as usize).min(segments - 1);
            g.point(i, u - i as f64)
        }).collect();
        let mut dots = vec![];
        let (a, b) = (points[0].time.min(points[points.len() - 1].time), points[0].time.max(points[points.len() - 1].time));
        let mut t = self.settings.frame_rate.ceil(a.max(clip.start));
        while t <= b.min(clip.end()) && dots.len() < 10_000 {
            dots.push(PathPoint { x: clip.value_of(ClipProperty::X, t), y: clip.value_of(ClipProperty::Y, t) });
            t += self.frame();
        }
        let length = (0..segments).map(|i| g.length(i)).sum();
        let constant = k.x.len() > 2 && k.x[1..k.x.len() - 1].iter().all(|key| key.spatial.is_some_and(|s| s.roving));
        Some(MotionPathGraph { points, curve, frame_dots: dots, length, constant_speed: constant })
    }
}

/// Makes the in tangent point straight away from the out one (or the other way), each keeping its length.
pub(crate) fn align_tangents(s: &mut SpatialTangents, keeping: KeyframeHandleSide) {
    let (kx, ky, ox, oy) = if keeping == KeyframeHandleSide::Outgoing { (s.out_x, s.out_y, s.in_x, s.in_y) } else { (s.in_x, s.in_y, s.out_x, s.out_y) };
    let kept = (kx * kx + ky * ky).sqrt();
    let other = (ox * ox + oy * oy).sqrt();
    if !(kept > 0.0) { return; }
    let length = if other > 0.0 { other } else { kept };
    let (nx, ny) = (-kx / kept * length, -ky / kept * length);
    if keeping == KeyframeHandleSide::Outgoing { s.in_x = nx; s.in_y = ny } else { s.out_x = nx; s.out_y = ny }
}
