//! The keyframe graph for the screens (Premiere's Effect Controls graph), as KeyframeGraphEdits.swift: samples of
//! the value and speed graphs of any keyframed number of a clip, its keyframes with their handles in graph space,
//! and the edits made there. Times given to and returned by these are TIMELINE times; keyframes are found within
//! half a frame of them. Every edit works on a copy (a failed one changes nothing).

use crate::color::ColorAdjustment;
use crate::edits::EditError;
use crate::effects::Effect;
use crate::graphics::{GraphicError, GraphicParameter, GraphicResult};
use crate::keyframe_graph::*;
use crate::keyframes::{keyframe_value, Animatable, ClipProperty, Keyframe};
use crate::masks::{Mask, MaskParameter};
use crate::model::{Clip, Id, Project, TrackKind};
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};

/// Any keyframed number of a clip.
#[derive(Clone, Debug, PartialEq)]
pub enum KeyframedProperty {
    Clip(ClipProperty),
    Effect(Id, String),
    AudioEffect(Id, String),
    Mask(Id, MaskParameter),
    Shape(Id, GraphicParameter),
    /// The creative look's intensity.
    LutIntensity,
}

/// One point of the graph.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphSample {
    /// Timeline time.
    pub time: Time,
    /// The value there; along a motion path: the distance travelled.
    pub value: f64,
    /// Value units per second of TIMELINE time.
    pub speed: f64,
}

/// A handle of a keyframe in graph space.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphHandle { pub time: Time, pub value: f64, pub speed: f64, pub influence: f64 }

/// A keyframe as the graph shows it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct KeyframeGraphKey {
    pub time: Time,
    pub source_time: Time,
    pub value: f64,
    pub interpolation: Option<KeyframeInterpolation>,
    pub mode: HandleMode,
    pub in_handle: Option<KeyframeGraphHandle>,
    pub out_handle: Option<KeyframeGraphHandle>,
    pub roving: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct KeyframeGraph {
    pub samples: Vec<KeyframeGraphSample>,
    pub keyframes: Vec<KeyframeGraphKey>,
    pub value_bounds: (f64, f64),
    pub speed_bounds: (f64, f64),
    /// Position X along a motion path: values are the distance along the path.
    pub shows_path_distance: bool,
}

/// Keyframes copied from a graph, pasted keeping their spacing (times from the first, in TIMELINE time).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct KeyframeClipboard { pub keyframes: Vec<Keyframe> }

impl KeyframeClipboard {
    pub fn is_empty(&self) -> bool { self.keyframes.is_empty() }
}

/// A point of a motion path for drawing it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MotionPathGraphPoint {
    pub time: Time,
    pub position: PathPoint,
    pub in_handle: PathPoint,
    pub out_handle: PathPoint,
    pub interpolation: SpatialInterpolation,
    pub roving: bool,
}

/// The motion path for drawing it over the picture.
#[derive(Clone, Debug, PartialEq)]
pub struct MotionPathGraph {
    pub points: Vec<MotionPathGraphPoint>,
    pub curve: Vec<PathPoint>,
    /// Where the clip is on each frame between the first and last keyframe.
    pub frame_dots: Vec<PathPoint>,
    pub length: f64,
    pub constant_speed: bool,
}

/// What an edit of a clip's keyframes needs to know.
pub(crate) struct KeyframeEditContext {
    pub(crate) clip: Clip,
    pub(crate) range: (f64, f64),
    pub(crate) tolerance: Time,
}

impl KeyframeEditContext {
    /// The indices of the keyframes at timeline times (each within `tolerance`; times with none are skipped).
    pub(crate) fn indices(&self, keys: &[Keyframe], times: &[Time]) -> Vec<usize> {
        let mut out = vec![];
        for &t in times {
            let source = self.clip.source_time(t);
            let near = (0..keys.len()).min_by_key(|&i| (keys[i].time - source).0.abs());
            if let Some(i) = near {
                if (keys[i].time - source).0.abs() < self.tolerance.0 && !out.contains(&i) { out.push(i); }
            }
        }
        out.sort();
        out
    }
}

fn clamp_to(v: f64, (low, high): (f64, f64)) -> f64 { v.max(low).min(high) }

impl Project {
    fn edit_context(&self, clip: &Clip, range: (f64, f64)) -> KeyframeEditContext {
        KeyframeEditContext { clip: clip.clone(), range, tolerance: Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed()) }
    }

    /// A keyframed number's keyframes, range and plain value on a clip.
    pub(crate) fn keyframe_list(&self, property: &KeyframedProperty, clip: &Clip) -> GraphicResult<(Vec<Keyframe>, (f64, f64), f64)> {
        Ok(match property {
            KeyframedProperty::Clip(p) => (clip.keys_of(*p), p.range(), clip.static_value(*p)),
            KeyframedProperty::Effect(id, key) => {
                let e = clip.effect_list().into_iter().flatten().find(|e| e.id == *id).ok_or(EditError::NoSuchEffect)?;
                let p = e.info().and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
                let a = e.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
                (a.keyframes, (p.min, p.max), a.value)
            }
            KeyframedProperty::AudioEffect(id, key) => {
                let e = clip.audio_effect_list().into_iter().flatten().find(|e| e.id == *id).ok_or(EditError::NoSuchEffect)?;
                let p = crate::audio_effects::audio_effect_kind(&e.kind).and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
                let a = e.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
                (a.keyframes, (p.min, p.max), a.value)
            }
            KeyframedProperty::Mask(id, p) => {
                let m = clip.mask_list().into_iter().flatten().find(|m| m.id == *id).ok_or(EditError::NoSuchMask)?;
                let a = m.get(*p).clone();
                (a.keyframes, p.range(), a.value)
            }
            KeyframedProperty::Shape(id, p) => {
                let g = clip.graphic.as_ref().ok_or(GraphicError::NotAGraphic)?;
                let s = g.shapes.iter().find(|s| s.id == *id).ok_or(GraphicError::NoSuchShape)?;
                let a = s.parameters.get(p.key()).cloned().unwrap_or(Animatable::constant(p.default_value()));
                (a.keyframes, p.range(), a.value)
            }
            KeyframedProperty::LutIntensity => {
                let lut = clip.color_adjustment().lut.ok_or(EditError::OutOfRange)?;
                (lut.intensity_keyframes, (0.0, 1.0), lut.intensity)
            }
        })
    }

    fn write_keys(keys: Vec<Keyframe>, property: &KeyframedProperty, clip: &mut Clip) -> GraphicResult<()> {
        match property {
            KeyframedProperty::Clip(p) => {
                let mut all = clip.clip_keyframes();
                *all.get_mut(*p) = keys;
                clip.set_clip_keyframes(&all);
            }
            KeyframedProperty::Effect(id, key) => {
                let i = clip.effects.iter().position(|v| serde_json::from_value::<Effect>(v.clone()).is_ok_and(|e| e.id == *id))
                    .ok_or(EditError::NoSuchEffect)?;
                let mut e: Effect = serde_json::from_value(clip.effects[i].clone()).map_err(|_| EditError::NoSuchEffect)?;
                let p = e.info().and_then(|k| k.param(key)).ok_or(EditError::NoSuchEffect)?;
                let mut a = e.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
                a.keyframes = keys;
                e.parameters.insert(key.clone(), a);
                clip.effects[i] = e.to_value();
            }
            KeyframedProperty::AudioEffect(id, key) => {
                let i = clip.audio_effect_list().iter().position(|e| e.as_ref().is_some_and(|e| e.id == *id)).ok_or(EditError::NoSuchEffect)?;
                let mut e = clip.audio_effect_list()[i].clone().ok_or(EditError::NoSuchEffect)?;
                let p = crate::audio_effects::audio_effect_kind(&e.kind).and_then(|k| k.param(key)).ok_or(EditError::NoSuchEffect)?;
                let mut a = e.parameters.get(key).cloned().unwrap_or(Animatable::constant(p.default));
                a.keyframes = keys;
                e.parameters.insert(key.clone(), a);
                clip.audio_effects[i] = e.to_value();
            }
            KeyframedProperty::Mask(id, p) => {
                let i = clip.mask_list().iter().position(|m| m.as_ref().is_some_and(|m| m.id == *id)).ok_or(EditError::NoSuchMask)?;
                let mut m: Mask = clip.mask_list()[i].clone().ok_or(EditError::NoSuchMask)?;
                m.get_mut(*p).keyframes = keys;
                clip.masks[i] = m.to_value();
            }
            KeyframedProperty::Shape(id, p) => {
                let g = clip.graphic.as_mut().ok_or(GraphicError::NoSuchShape)?;
                let s = g.shapes.iter_mut().find(|s| s.id == *id).ok_or(GraphicError::NoSuchShape)?;
                let mut a = s.parameters.get(p.key()).cloned().unwrap_or(Animatable::constant(p.default_value()));
                a.keyframes = keys;
                s.parameters.insert(p.key().into(), a);
            }
            KeyframedProperty::LutIntensity => {
                let mut c: ColorAdjustment = clip.color_adjustment();
                let lut = c.lut.as_mut().ok_or(EditError::OutOfRange)?;
                lut.intensity_keyframes = keys;
                clip.set_color_adjustment(&c);
            }
        }
        Ok(())
    }

    /// Changes a keyframed number's keyframes on a clip (not on a locked track): values kept inside the range, the
    /// list sorted with no time twice (else `OutOfRange`), automatic handles worked out again and a motion path
    /// kept in step. With `timing`, Position X and Y on a motion path give the path's distance keys, whose number
    /// and values must stay as they are.
    pub(crate) fn change_keyframes(&mut self, property: &KeyframedProperty, clip_id: Id, timing: bool,
                                   body: impl FnOnce(&mut Vec<Keyframe>, &KeyframeEditContext) -> GraphicResult<()>) -> GraphicResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked.into()); }
        let mut clip = self.tracks[t].clips[c].clone();
        if let KeyframedProperty::Clip(p) = property {
            if p.is_picture() && self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind.into()); }
        }
        let is_position = matches!(property, KeyframedProperty::Clip(ClipProperty::X | ClipProperty::Y));
        if timing && is_position {
            let mut all = clip.clip_keyframes();
            if let Some(mut keys) = all.path_distance_keys() {
                let before = keys.clone();
                let context = self.edit_context(&clip, (0.0, f64::MAX));
                body(&mut keys, &context)?;
                if keys.len() != before.len() || keys.iter().zip(&before).any(|(a, b)| a.value != b.value)
                    || keys.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange.into()); }
                keys.resolve_handles();
                all.apply_path_timing(&keys);
                clip.set_clip_keyframes(&all);
                clip.sync_motion_path();
                self.tracks[t].clips[c] = clip;
                return Ok(());
            }
        }
        let (mut keys, range, _) = self.keyframe_list(property, &clip)?;
        let context = self.edit_context(&clip, range);
        body(&mut keys, &context)?;
        for k in keys.iter_mut() {
            if !k.value.is_finite() { return Err(EditError::OutOfRange.into()); }
            k.value = clamp_to(k.value, range);
        }
        if keys.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange.into()); }
        if keys.uses_handles() {
            for i in 0..keys.len() { keys.give_handles(i); }
            keys.resolve_handles();
        }
        Self::write_keys(keys, property, &mut clip)?;
        if is_position { clip.sync_motion_path(); }
        self.tracks[t].clips[c] = clip;
        Ok(())
    }

    /// Source seconds per timeline second at a timeline time (negative when reversed, 0 on a freeze frame).
    pub(crate) fn source_rate(clip: &Clip, time: Time) -> f64 {
        if clip.freeze { return 0.0; }
        if !clip.is_remapped() { return clip.speed; }
        let h = Time::seconds(0.001);
        let (a, b) = (clip.start.max(time - h), clip.end().min(time + h));
        if b <= a { return clip.speed; }
        (clip.source_time(b) - clip.source_time(a)).0 as f64 / (b - a).0 as f64
    }

    // MARK: The graph

    /// The value and speed graphs of a keyframed number of a clip over a timeline range (`count` even samples, at
    /// least 2, plus the keyframes), with its keyframes and their handles.
    pub fn graph_samples(&self, property: &KeyframedProperty, clip_id: Id, range: TimeRange, count: usize) -> GraphicResult<KeyframeGraph> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let (list_keys, list_range, fallback) = self.keyframe_list(property, &clip)?;
        let all = clip.clip_keyframes();
        let path = all.follows_motion_path();
        let is_distance = path && *property == KeyframedProperty::Clip(ClipProperty::X);
        let component_y = path && *property == KeyframedProperty::Clip(ClipProperty::Y);
        let keys = if is_distance { all.path_distance_keys().expect("on a path") } else { list_keys };
        let clamp_range = if is_distance { (-f64::MAX, f64::MAX) } else { list_range };

        let n = count.max(2);
        let mut times: Vec<Time> = (0..n).map(|i| range.start + range.duration.scaled(i as f64 / (n - 1) as f64)).collect();
        for (i, k) in keys.iter().enumerate() {
            let t = clip.timeline_time_at_source(k.time);
            if t >= range.start && t <= range.end() { times.push(t); }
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
            clamp_to(keyframe_value(&keys, clip.source_time(t), fallback), clamp_range)
        };
        let speed = |t: Time| -> f64 {
            if component_y {
                let h = Time::seconds(0.001);
                return (clip.value_of(ClipProperty::Y, t + h) - clip.value_of(ClipProperty::Y, t - h)) / (2.0 * h.as_seconds());
            }
            let source = clip.source_time(t);
            let raw = keyframe_value(&keys, source, fallback);
            if raw < clamp_range.0 || raw > clamp_range.1 { return 0.0; }
            keyframe_slope(&keys, source) * Self::source_rate(&clip, t)
        };
        let samples: Vec<KeyframeGraphSample> = times.iter().map(|&t| KeyframeGraphSample { time: t, value: value(t), speed: speed(t) }).collect();

        let full = keys.with_handles();
        let mut graph_keys = vec![];
        if !component_y {
            for (i, k) in full.iter().enumerate() {
                let t = k.temporal.expect("given handles");
                let at = clip.timeline_time_at_source(k.time);
                let rate = Self::source_rate(&clip, at);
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
                    roving: is_distance && all.x.get(i).is_some_and(|x| x.spatial.is_some_and(|s| s.roving)),
                });
            }
        } else {
            graph_keys = all.y.iter().map(|k| KeyframeGraphKey {
                time: clip.timeline_time_at_source(k.time), source_time: k.time, value: k.value, interpolation: None,
                mode: HandleMode::Broken, in_handle: None, out_handle: None, roving: false,
            }).collect();
        }
        let mut values: Vec<f64> = samples.iter().map(|s| s.value).collect();
        for k in &graph_keys { values.extend(k.in_handle.map(|h| h.value)); values.extend(k.out_handle.map(|h| h.value)); }
        let speeds: Vec<f64> = samples.iter().map(|s| s.speed).collect();
        let bounds = |v: &[f64]| if v.is_empty() { (0.0, 0.0) } else { (v.iter().copied().fold(f64::INFINITY, f64::min), v.iter().copied().fold(f64::NEG_INFINITY, f64::max)) };
        Ok(KeyframeGraph { value_bounds: bounds(&values), speed_bounds: bounds(&speeds), samples, keyframes: graph_keys, shows_path_distance: is_distance })
    }

    /// Every keyframe of a keyframed number, as timeline times (select all).
    pub fn keyframe_times_of(&self, property: &KeyframedProperty, clip_id: Id) -> GraphicResult<Vec<Time>> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?;
        let mut out: Vec<Time> = self.keyframe_list(property, clip)?.0.iter().map(|k| clip.timeline_time_at_source(k.time)).collect();
        out.sort();
        Ok(out)
    }

    // MARK: Graph edits

    /// Moves keyframes (found at timeline times) by a time (on the frame grid) and a value change (kept in range).
    /// They must stay inside the clip and can't pass or land on a keyframe that isn't moving (`OutOfRange`). On a
    /// motion path Position X and Y move together and Position X's value can't change here. Gives the new times.
    pub fn move_keyframes(&mut self, property: &KeyframedProperty, clip_id: Id, times: &[Time], offset: Time, delta: f64) -> GraphicResult<Vec<Time>> {
        if !delta.is_finite() { return Err(EditError::OutOfRange.into()); }
        let step = self.settings.frame_rate.snap(offset);
        let (t, c) = self.located(clip_id)?;
        let path = self.tracks[t].clips[c].clip_keyframes().follows_motion_path();
        let is_x = *property == KeyframedProperty::Clip(ClipProperty::X);
        let is_path_position = path && (is_x || *property == KeyframedProperty::Clip(ClipProperty::Y));
        if is_path_position && is_x && delta != 0.0 { return Err(EditError::OutOfRange.into()); }
        let mut moved: Vec<Time> = vec![];
        let do_move = |keys: &mut Vec<Keyframe>, c: &KeyframeEditContext, delta: f64, moved: &mut Vec<Time>| -> GraphicResult<()> {
            let clip = &c.clip;
            let picked = c.indices(keys, times);
            if picked.is_empty() { return Ok(()); }
            let mut out = keys.clone();
            for &i in &picked {
                let t = clip.timeline_time_at_source(keys[i].time) + step;
                if t < clip.start || t > clip.end() { return Err(EditError::OutOfRange.into()); }
                out[i].time = clip.source_time(t);
                out[i].value += delta;
            }
            for &i in &picked {
                if (0..keys.len()).filter(|j| !picked.contains(j)).any(|j| (keys[j].time - out[i].time).0.abs() < c.tolerance.0) {
                    return Err(EditError::OutOfRange.into());
                }
            }
            if out.windows(2).any(|w| w[0].time >= w[1].time) { return Err(EditError::OutOfRange.into()); }
            *moved = picked.iter().map(|&i| clip.timeline_time_at_source(out[i].time)).collect();
            *keys = out;
            Ok(())
        };
        if is_path_position {
            let mut copy = self.clone();
            if delta != 0.0 {
                copy.change_keyframes(&KeyframedProperty::Clip(ClipProperty::Y), clip_id, false, |keys, c| {
                    for i in c.indices(keys, times) { keys[i].value += delta; }
                    Ok(())
                })?;
            }
            if step != Time::ZERO {
                copy.change_keyframes(&KeyframedProperty::Clip(ClipProperty::X), clip_id, true, |keys, c| do_move(keys, c, 0.0, &mut moved))?;
            } else {
                let clip = self.tracks[t].clips[c].clone();
                let x = clip.keys_of(ClipProperty::X);
                moved = self.edit_context(&clip, (0.0, 0.0)).indices(&x, times).iter().map(|&i| clip.timeline_time_at_source(x[i].time)).collect();
            }
            *self = copy;
            return Ok(moved);
        }
        self.change_keyframes(property, clip_id, false, |keys, c| do_move(keys, c, delta, &mut moved))?;
        Ok(moved)
    }

    /// Sets the interpolation of keyframes (found at timeline times) at once. Keyframes without handles get them.
    pub fn set_keyframe_interpolation(&mut self, kind: KeyframeInterpolation, property: &KeyframedProperty, clip_id: Id, times: &[Time]) -> GraphicResult<()> {
        self.change_keyframes(property, clip_id, true, |keys, c| {
            let picked = c.indices(keys, times);
            if picked.is_empty() { return Ok(()); }
            if !keys.uses_handles() { *keys = keys.with_handles(); }
            for i in picked { keys.set_interpolation(kind, i); }
            Ok(())
        })
    }

    /// Drags a keyframe's handle to a point of the value graph (timeline time, value).
    #[allow(clippy::too_many_arguments)]
    pub fn drag_keyframe_handle(&mut self, property: &KeyframedProperty, clip_id: Id, time: Time, side: KeyframeHandleSide,
                                handle_time: Time, value: f64, break_handles: bool) -> GraphicResult<()> {
        if !value.is_finite() { return Err(EditError::OutOfRange.into()); }
        self.change_keyframes(property, clip_id, true, |keys, c| {
            let clip = &c.clip;
            let Some(&i) = c.indices(keys, &[time]).first() else { return Ok(()) };
            let other = if side == KeyframeHandleSide::Incoming { i as isize - 1 } else { i as isize + 1 };
            if other < 0 || other as usize >= keys.len() { return Err(EditError::OutOfRange.into()); }
            let span = (keys[other as usize].time - keys[i].time).as_seconds();
            let t = handle_time.clamped(clip.start, clip.end());
            let offset = (clip.source_time(t) - keys[i].time).as_seconds();
            let along = if span != 0.0 { (offset / span).max(0.0) } else { 0.0 };
            let influence = along.clamp(0.001, 1.0);
            let dt = span * influence;
            let old = keys[i].temporal.unwrap_or_else(|| keys.with_handles()[i].temporal.expect("given handles"));
            let speed = if along > 0.0005 && dt != 0.0 { (value - keys[i].value) / (span * along) }
                        else if side == KeyframeHandleSide::Incoming { old.in_handle.speed } else { old.out_handle.speed };
            keys.set_handle(side, i, TemporalHandle::with(speed, influence), break_handles);
            Ok(())
        })
    }

    /// Sets a keyframe's handle by numbers: speed in value units per second of TIMELINE time, influence 0…1.
    #[allow(clippy::too_many_arguments)]
    pub fn set_keyframe_handle(&mut self, property: &KeyframedProperty, clip_id: Id, time: Time, side: KeyframeHandleSide,
                               speed: f64, influence: f64, break_handles: bool) -> GraphicResult<()> {
        if !speed.is_finite() || !influence.is_finite() { return Err(EditError::OutOfRange.into()); }
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let rate = Self::source_rate(&clip, self.settings.frame_rate.snap(time).clamped(clip.start, clip.end()));
        if rate == 0.0 { return Err(EditError::OutOfRange.into()); }
        self.change_keyframes(property, clip_id, true, |keys, c| {
            let Some(&i) = c.indices(keys, &[time]).first() else { return Ok(()) };
            keys.set_handle(side, i, TemporalHandle::with(speed / rate, influence), break_handles);
            Ok(())
        })
    }

    /// Copies keyframes (found at timeline times) with their curves, timed from the first of them.
    pub fn copy_keyframes(&self, property: &KeyframedProperty, clip_id: Id, times: &[Time]) -> GraphicResult<KeyframeClipboard> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let keys = self.keyframe_list(property, &clip)?.0;
        let picked = self.edit_context(&clip, (0.0, 0.0)).indices(&keys, times);
        if picked.is_empty() { return Ok(KeyframeClipboard::default()); }
        let is_x = *property == KeyframedProperty::Clip(ClipProperty::X);
        let mut out: Vec<Keyframe> = picked.iter().map(|&i| {
            let mut k = keys[i];
            k.time = clip.timeline_time_at_source(k.time);
            if !is_x { k.spatial = None; }
            k
        }).collect();
        out.sort_by_key(|k| k.time);
        let first = out[0].time;
        for k in &mut out { k.time -= first; }
        Ok(KeyframeClipboard { keyframes: out })
    }

    /// Pastes copied keyframes with the first at a timeline time (on the frame grid), the rest at their spacing;
    /// ones outside the clip are left out, ones at a keyframe's time replace it. Gives their timeline times.
    pub fn paste_keyframes(&mut self, board: &KeyframeClipboard, property: &KeyframedProperty, clip_id: Id, time: Time) -> GraphicResult<Vec<Time>> {
        if board.is_empty() { return Err(EditError::NothingToPaste.into()); }
        let base = self.settings.frame_rate.snap(time);
        let is_x = *property == KeyframedProperty::Clip(ClipProperty::X);
        let mut pasted = vec![];
        self.change_keyframes(property, clip_id, false, |keys, c| {
            let clip = &c.clip;
            let handles = keys.uses_handles() || board.keyframes.iter().any(|k| k.temporal.is_some());
            if handles && !keys.uses_handles() { *keys = keys.with_handles(); }
            for k in &board.keyframes {
                let mut k = *k;
                let t = base + k.time;
                if t < clip.start || t > clip.end() || !k.value.is_finite() { continue; }
                k.time = clip.source_time(t);
                k.value = clamp_to(k.value, c.range);
                if !is_x { k.spatial = None; }
                keys.retain(|x| (x.time - k.time).0.abs() >= c.tolerance.0);
                keys.push(k);
                keys.sort_by_key(|x| x.time);
                pasted.push(t);
            }
            if handles { for i in 0..keys.len() { if keys[i].temporal.is_none() { keys.give_handles(i); } } }
            let mut unique: Vec<Keyframe> = vec![];
            for k in keys.iter() { if unique.last().map(|u| u.time) != Some(k.time) { unique.push(*k); } }
            *keys = unique;
            Ok(())
        })?;
        pasted.sort();
        Ok(pasted)
    }

    // MARK: Motion path edits

    fn change_path(&mut self, clip_id: Id, body: impl FnOnce(&mut Clip, &KeyframeEditContext) -> GraphicResult<()>) -> GraphicResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked.into()); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind.into()); }
        let mut clip = self.tracks[t].clips[c].clone();
        let context = self.edit_context(&clip, ClipProperty::X.range());
        body(&mut clip, &context)?;
        clip.sync_motion_path();
        self.tracks[t].clips[c] = clip;
        Ok(())
    }

    /// Turns the motion path on (a smooth curve through the position keyframes) or off (X and Y animate on their
    /// own again, both with the path's easing).
    pub fn set_motion_path(&mut self, on: bool, clip_id: Id) -> GraphicResult<()> {
        let aspect = self.settings.width as f64 / self.settings.height.max(1) as f64;
        self.change_path(clip_id, |clip, _| {
            let mut k = clip.clip_keyframes();
            if on {
                if k.motion_path.is_none() {
                    k.motion_path = Some(MotionPathSettings::new(aspect));
                    // Handles in X's units mean nothing along the path: the timing starts from the easing.
                    for x in &mut k.x { x.temporal = None; }
                } else {
                    k.motion_path = Some(MotionPathSettings::new(aspect));
                }
            } else {
                if k.motion_path.is_none() { return Ok(()); }
                k.motion_path = None;
                let shared = k.x.len() == k.y.len();
                for i in 0..k.x.len() {
                    k.x[i].spatial = None; k.x[i].temporal = None;
                    if shared { k.y[i].easing = k.x[i].easing; k.y[i].temporal = None; }
                }
            }
            clip.set_clip_keyframes(&k);
            Ok(())
        })
    }

    /// Sets how the path goes through points (found at timeline times).
    pub fn set_spatial_interpolation(&mut self, kind: SpatialInterpolation, clip_id: Id, times: &[Time]) -> GraphicResult<()> {
        self.change_path(clip_id, |clip, c| {
            if clip.clip_keyframes().motion_path.is_none() { return Err(EditError::OutOfRange.into()); }
            clip.sync_motion_path();
            let mut k = clip.clip_keyframes();
            let Some(g) = PathGeometry::new(&k) else { return Ok(()) };
            for i in c.indices(&k.x, times) {
                let mut s = k.x[i].spatial.unwrap_or_default();
                if matches!(kind, SpatialInterpolation::Bezier | SpatialInterpolation::ContinuousBezier) && s.interpolation == SpatialInterpolation::Linear {
                    let (tin, tout) = g.auto_tangents(i);
                    s.in_x = tin.x; s.in_y = tin.y; s.out_x = tout.x; s.out_y = tout.y;
                }
                if kind == SpatialInterpolation::ContinuousBezier { align_tangents(&mut s, KeyframeHandleSide::Outgoing); }
                s.interpolation = kind;
                k.x[i].spatial = Some(SpatialTangents::new(s.interpolation, s.in_x, s.in_y, s.out_x, s.out_y, s.roving));
            }
            clip.set_clip_keyframes(&k);
            Ok(())
        })
    }

    /// Drags a path point's tangent handle so its end is at a place (position units).
    pub fn set_motion_path_tangent(&mut self, clip_id: Id, time: Time, side: KeyframeHandleSide, handle: PathPoint, break_tangents: bool) -> GraphicResult<()> {
        if !handle.x.is_finite() || !handle.y.is_finite() { return Err(EditError::OutOfRange.into()); }
        self.change_path(clip_id, |clip, c| {
            if clip.clip_keyframes().motion_path.is_none() { return Err(EditError::OutOfRange.into()); }
            clip.sync_motion_path();
            let mut k = clip.clip_keyframes();
            let Some(&i) = c.indices(&k.x, &[time]).first() else { return Ok(()) };
            if i >= k.y.len() { return Ok(()); }
            let p = PathPoint { x: k.x[i].value, y: k.y[i].value };
            let mut s = k.x[i].spatial.unwrap_or_default();
            if s.interpolation == SpatialInterpolation::Linear { s.in_x = 0.0; s.in_y = 0.0; s.out_x = 0.0; s.out_y = 0.0; }
            let (vx, vy) = (handle.x - p.x, handle.y - p.y);
            if side == KeyframeHandleSide::Incoming { s.in_x = vx; s.in_y = vy; } else { s.out_x = vx; s.out_y = vy; }
            if break_tangents || matches!(s.interpolation, SpatialInterpolation::Bezier | SpatialInterpolation::Linear) {
                s.interpolation = SpatialInterpolation::Bezier;
            } else {
                s.interpolation = SpatialInterpolation::ContinuousBezier;
                align_tangents(&mut s, side);
            }
            k.x[i].spatial = Some(SpatialTangents::new(s.interpolation, s.in_x, s.in_y, s.out_x, s.out_y, s.roving));
            clip.set_clip_keyframes(&k);
            Ok(())
        })
    }

    /// Moves a point of the motion path (its Position X and Y keyframe values, kept in range).
    pub fn move_motion_path_point(&mut self, clip_id: Id, time: Time, point: PathPoint) -> GraphicResult<()> {
        if !point.x.is_finite() || !point.y.is_finite() { return Err(EditError::OutOfRange.into()); }
        self.change_path(clip_id, |clip, c| {
            if clip.clip_keyframes().motion_path.is_none() { return Err(EditError::OutOfRange.into()); }
            clip.sync_motion_path();
            let mut k = clip.clip_keyframes();
            let Some(&i) = c.indices(&k.x, &[time]).first() else { return Ok(()) };
            if i >= k.y.len() { return Ok(()); }
            k.x[i].value = ClipProperty::X.clamp(point.x);
            k.y[i].value = ClipProperty::Y.clamp(point.y);
            clip.set_clip_keyframes(&k);
            Ok(())
        })
    }

    /// Roving on or off for path points (found at timeline times; None: every point between the first and last).
    pub fn set_motion_path_roving(&mut self, on: bool, clip_id: Id, times: Option<&[Time]>) -> GraphicResult<()> {
        self.change_path(clip_id, |clip, c| {
            if clip.clip_keyframes().motion_path.is_none() { return Err(EditError::OutOfRange.into()); }
            clip.sync_motion_path();
            let mut k = clip.clip_keyframes();
            let n = k.x.len();
            let picked: Vec<usize> = times.map_or_else(|| (0..n).collect(), |t| c.indices(&k.x, t));
            for i in picked {
                if i > 0 && i + 1 < n { if let Some(s) = &mut k.x[i].spatial { s.roving = on; } }
            }
            clip.set_clip_keyframes(&k);
            Ok(())
        })
    }

    /// The motion path of a clip for drawing over the picture; None when its position doesn't follow one.
    pub fn motion_path_graph(&self, clip_id: Id, count: usize) -> Option<MotionPathGraph> {
        let clip = self.clip(clip_id)?;
        let k = clip.clip_keyframes();
        let g = PathGeometry::new(&k)?;
        let points: Vec<MotionPathGraphPoint> = k.x.iter().enumerate().map(|(i, x)| {
            let s = x.spatial.unwrap_or(SpatialTangents::new(SpatialInterpolation::Linear, 0.0, 0.0, 0.0, 0.0, false));
            let (tin, tout) = g.tangent(i);
            let p = g.points[i];
            MotionPathGraphPoint { time: clip.timeline_time_at_source(x.time), position: p,
                in_handle: PathPoint { x: p.x + tin.x, y: p.y + tin.y }, out_handle: PathPoint { x: p.x + tout.x, y: p.y + tout.y },
                interpolation: s.interpolation, roving: s.roving }
        }).collect();
        let segments = g.points.len() - 1;
        let n = count.max(2);
        let curve = (0..n).map(|j| {
            let u = j as f64 / (n - 1) as f64 * segments as f64;
            let i = (u as usize).min(segments - 1);
            g.point(i, u - i as f64)
        }).collect();
        let (first, last) = (points[0].time, points[points.len() - 1].time);
        let (a, b) = (first.min(last), first.max(last));
        let mut dots = vec![];
        let mut t = self.settings.frame_rate.ceil(a.max(clip.start));
        while t <= b.min(clip.end()) && dots.len() < 10_000 {
            dots.push(PathPoint { x: clip.value_of(ClipProperty::X, t), y: clip.value_of(ClipProperty::Y, t) });
            t += self.frame();
        }
        let length = (0..segments).map(|i| g.length(i)).sum();
        let constant = k.x.len() > 2 && k.x[1..k.x.len() - 1].iter().all(|x| x.spatial.is_some_and(|s| s.roving));
        Some(MotionPathGraph { points, curve, frame_dots: dots, length, constant_speed: constant })
    }
}

/// Makes the in tangent point straight away from the out one (or the other way), each keeping its length.
pub(crate) fn align_tangents(s: &mut SpatialTangents, keeping: KeyframeHandleSide) {
    let (kx, ky, ox, oy) = if keeping == KeyframeHandleSide::Outgoing { (s.out_x, s.out_y, s.in_x, s.in_y) } else { (s.in_x, s.in_y, s.out_x, s.out_y) };
    let kept = (kx * kx + ky * ky).sqrt();
    let other = (ox * ox + oy * oy).sqrt();
    if kept <= 0.0 { return; }
    let length = if other > 0.0 { other } else { kept };
    let (nx, ny) = (-kx / kept * length, -ky / kept * length);
    if keeping == KeyframeHandleSide::Outgoing { s.in_x = nx; s.in_y = ny; } else { s.out_x = nx; s.out_y = ny; }
}
