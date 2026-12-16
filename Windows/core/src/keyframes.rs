//! Keyframes, as in Core/Sources/EditorCore/Keyframes.swift: a value at a moment of a clip, in the clip's SOURCE time
//! (`Clip::source_time`), so cutting, trimming or changing the speed never moves a keyframe off its picture; a
//! keyframe a trim leaves outside the clip still shapes the values inside it and comes back when the clip is trimmed
//! out again. The clip's own animated settings (opacity, volume, scale, position, rotation) and their edits.

use crate::easing::{smax, smin, Easing};
use crate::keyframe_graph::{CurveSegment, KeyframeHandles, KeyframeTemporal, MotionPathSettings, SpatialTangents};
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// Swift's `min(max(v, low), high)`.
pub(crate) fn clamp(v: f64, low: f64, high: f64) -> f64 { smin(smax(v, low), high) }

/// A value at a moment of a clip (in its source time).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Keyframe {
    pub time: Time,
    pub value: f64,
    /// How the value goes from here to the next keyframe (without `temporal`).
    pub easing: Easing,
    /// Interpolation and Bézier handles in time (graph editing, keyframe_graph.rs). None in files from before:
    /// `easing` alone counts. A stretch follows the handles only when both its keyframes have them.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub temporal: Option<KeyframeTemporal>,
    /// Tangents of the motion path through this point: only on a clip's Position X keyframes while its position
    /// follows a motion path.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub spatial: Option<SpatialTangents>,
}

impl Keyframe {
    pub fn new(time: Time, value: f64, easing: Easing) -> Keyframe {
        Keyframe { time, value, easing: easing.normalized(), temporal: None, spatial: None }
    }
}

/// The last keyframe at or before `time` (which is inside first…last), so the stretch is it and the next one.
pub(crate) fn segment_index(keys: &[Keyframe], time: Time) -> usize {
    let (mut low, mut high) = (0usize, keys.len() - 1);
    while low < high {
        let mid = (low + high + 1) / 2;
        if keys[mid].time <= time { low = mid } else { high = mid - 1 }
    }
    low.min(keys.len().saturating_sub(2))
}

/// The value at a source time: before the first keyframe its value, after the last its value, in between by the
/// earlier one's easing (or both keyframes' handles); `fallback` when there are none.
pub fn keyframe_value(keys: &[Keyframe], time: Time, fallback: f64) -> f64 {
    let (Some(first), Some(last)) = (keys.first(), keys.last()) else { return fallback };
    if time <= first.time { return first.value; }
    if time >= last.time { return last.value; }
    let low = segment_index(keys, time);
    let (a, b) = (keys[low], keys[low + 1]);
    if a.temporal.is_some() && b.temporal.is_some() { return CurveSegment::new(&a, &b).value(time); }
    let span = (b.time - a.time).0 as f64;
    let f = if span > 0.0 { (time - a.time).0 as f64 / span } else { 1.0 };
    if a.easing == Easing::Hold { return a.value; }
    a.value + (b.value - a.value) * a.easing.progress(f)
}

fn near(a: Time, b: Time, tolerance: Time) -> bool { (a - b).0.abs() < tolerance.0 }

/// The edits of a sorted list of keyframes.
pub trait KeyframeList {
    /// Sorted by time with no time twice, every value finite and inside `low…high`, every curve in range.
    fn is_sound(&self, low: f64, high: f64) -> bool;
    /// Sets the keyframe at a time: one closer than `tolerance` changes in place (keeping its time), else a new one
    /// is added. `easing` None keeps the old one's easing (linear for a new one).
    fn set_key(&mut self, time: Time, value: f64, easing: Option<Easing>, tolerance: Time);
    /// Changes the easing of the keyframe at a time (within `tolerance`), keeping its value. False if there is none.
    fn set_key_easing(&mut self, easing: Easing, time: Time, tolerance: Time) -> bool;
    fn remove_key(&mut self, time: Time, tolerance: Time);
}

impl KeyframeList for Vec<Keyframe> {
    fn is_sound(&self, low: f64, high: f64) -> bool {
        if self.windows(2).any(|w| w[0].time >= w[1].time) { return false; }
        self.iter().all(|k| {
            k.value.is_finite() && k.value >= low && k.value <= high && k.easing == k.easing.normalized()
                && k.temporal.is_none_or(|t| t.is_sound()) && k.spatial.is_none_or(|s| s.is_sound())
        })
    }
    fn set_key(&mut self, time: Time, value: f64, easing: Option<Easing>, tolerance: Time) {
        let easing = easing.map(|e| e.normalized());
        let handles = self.uses_handles();
        if let Some(i) = self.iter().position(|k| near(k.time, time, tolerance)) {
            self[i].value = value;
            if let Some(e) = easing {
                self[i].easing = e;
                if handles { self.apply_easing_to_handles(i); }
            }
        } else {
            self.push(Keyframe::new(time, value, easing.unwrap_or(Easing::Linear)));
            self.sort_by_key(|k| k.time);
            if handles { if let Some(i) = self.iter().position(|k| k.time == time) { self.give_handles(i); } }
        }
        if handles { self.resolve_handles(); }
    }
    fn set_key_easing(&mut self, easing: Easing, time: Time, tolerance: Time) -> bool {
        let Some(i) = self.iter().position(|k| near(k.time, time, tolerance)) else { return false };
        self[i].easing = easing.normalized();
        if self.uses_handles() {
            self.apply_easing_to_handles(i);
            self.resolve_handles();
        }
        true
    }
    fn remove_key(&mut self, time: Time, tolerance: Time) {
        self.retain(|k| !near(k.time, time, tolerance));
        if self.uses_handles() { self.resolve_handles(); }
    }
}

/// A number that may change over a clip; with no keyframes it is `value`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Animatable {
    pub value: f64,
    /// Sorted by time, unique times.
    #[serde(default)]
    pub keyframes: Vec<Keyframe>,
}

impl Animatable {
    pub fn constant(value: f64) -> Animatable { Animatable { value, keyframes: vec![] } }
    pub fn is_animated(&self) -> bool { !self.keyframes.is_empty() }
    /// The value at a SOURCE time.
    pub fn value_at(&self, source: Time) -> f64 { keyframe_value(&self.keyframes, source, self.value) }
}

/// The clip settings that can be animated.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ClipProperty { Opacity, Volume, Scale, X, Y, Rotation }

impl ClipProperty {
    pub const ALL: [ClipProperty; 6] =
        [ClipProperty::Opacity, ClipProperty::Volume, ClipProperty::Scale, ClipProperty::X, ClipProperty::Y, ClipProperty::Rotation];
    /// Its key in the clip's `keyframes`.
    pub fn key(self) -> &'static str {
        match self {
            ClipProperty::Opacity => "opacity", ClipProperty::Volume => "volume", ClipProperty::Scale => "scale",
            ClipProperty::X => "x", ClipProperty::Y => "y", ClipProperty::Rotation => "rotation",
        }
    }
    pub fn title(self) -> &'static str {
        match self {
            ClipProperty::Opacity => "Opacity", ClipProperty::Volume => "Volume", ClipProperty::Scale => "Scale",
            ClipProperty::X => "Position X", ClipProperty::Y => "Position Y", ClipProperty::Rotation => "Rotation",
        }
    }
    /// The values a keyframe can hold.
    pub fn range(self) -> (f64, f64) {
        match self {
            ClipProperty::Opacity => (0.0, 1.0),
            ClipProperty::Volume => (0.0, 4.0),
            ClipProperty::Scale => (0.01, 100.0),
            ClipProperty::X | ClipProperty::Y => (-100.0, 100.0),
            ClipProperty::Rotation => (-36_000.0, 36_000.0),
        }
    }
    pub fn clamp(self, v: f64) -> f64 { let (a, b) = self.range(); clamp(v, a, b) }
    /// Volume is the only one a sound clip has.
    pub fn is_picture(self) -> bool { self != ClipProperty::Volume }
    /// Position X or Y (which a motion path ties together).
    pub fn is_position(self) -> bool { self == ClipProperty::X || self == ClipProperty::Y }
}

/// Animation of a clip's own settings. An empty list means that setting isn't animated.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ClipKeyframes {
    pub opacity: Vec<Keyframe>,
    pub volume: Vec<Keyframe>,
    pub scale: Vec<Keyframe>,
    pub x: Vec<Keyframe>,
    pub y: Vec<Keyframe>,
    pub rotation: Vec<Keyframe>,
    /// None: Position X and Y animate on their own. Set: the position follows a motion path through the keyframes,
    /// curved by their `spatial` tangents (kept on the X keyframes); see keyframe_graph.rs.
    #[serde(skip_serializing_if = "Option::is_none", deserialize_with = "lenient_path")]
    pub motion_path: Option<MotionPathSettings>,
}

// Settings that can't be read open as no motion path, as Swift's `try?` does.
fn lenient_path<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<MotionPathSettings>, D::Error> {
    let v = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(v).ok())
}

impl ClipKeyframes {
    pub fn is_empty(&self) -> bool { ClipProperty::ALL.iter().all(|&p| self.get(p).is_empty()) }
    pub fn get(&self, p: ClipProperty) -> &Vec<Keyframe> {
        match p {
            ClipProperty::Opacity => &self.opacity, ClipProperty::Volume => &self.volume, ClipProperty::Scale => &self.scale,
            ClipProperty::X => &self.x, ClipProperty::Y => &self.y, ClipProperty::Rotation => &self.rotation,
        }
    }
    pub fn get_mut(&mut self, p: ClipProperty) -> &mut Vec<Keyframe> {
        match p {
            ClipProperty::Opacity => &mut self.opacity, ClipProperty::Volume => &mut self.volume,
            ClipProperty::Scale => &mut self.scale, ClipProperty::X => &mut self.x, ClipProperty::Y => &mut self.y,
            ClipProperty::Rotation => &mut self.rotation,
        }
    }
}

impl Clip {
    /// The clip's own keyframes (each setting not animated when it can't be read).
    pub fn clip_keyframes(&self) -> ClipKeyframes {
        let mut out = ClipKeyframes::default();
        for p in ClipProperty::ALL {
            if let Some(list) = self.keyframes.get(p.key()).and_then(|v| serde_json::from_value(v.clone()).ok()) {
                *out.get_mut(p) = list;
            }
        }
        out.motion_path = self.keyframes.get("motionPath").and_then(|v| serde_json::from_value(v.clone()).ok());
        out
    }
    pub fn set_clip_keyframes(&mut self, keys: &ClipKeyframes) {
        self.keyframes = serde_json::to_value(keys).expect("keyframes always encode");
    }
    /// One setting's keyframes (none: not animated).
    pub fn keys_of(&self, property: ClipProperty) -> Vec<Keyframe> {
        self.keyframes.get(property.key()).and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default()
    }
    fn change_keys<T>(&mut self, property: ClipProperty, change: impl FnOnce(&mut Vec<Keyframe>) -> T) -> T {
        let before = self.clip_keyframes();
        let mut all = before.clone();
        let out = change(all.get_mut(property));
        // Written back only when they changed, so a change to nothing is no undo step (as in Swift).
        if all != before { self.set_clip_keyframes(&all); }
        out
    }

    /// The setting without animation.
    pub fn static_value(&self, property: ClipProperty) -> f64 {
        match property {
            ClipProperty::Opacity => self.opacity,
            ClipProperty::Volume => self.volume,
            ClipProperty::Scale => self.transform.scale,
            ClipProperty::X => self.transform.x,
            ClipProperty::Y => self.transform.y,
            ClipProperty::Rotation => self.transform.rotation,
        }
    }

    /// A setting at a TIMELINE time, with its animation applied. A curve that overshoots stays inside the range.
    pub fn value_of(&self, property: ClipProperty, time: Time) -> f64 {
        if property == ClipProperty::X || property == ClipProperty::Y {
            if let Some(p) = self.clip_keyframes().motion_path_position(self.source_time(time)) {
                return property.clamp(if property == ClipProperty::X { p.x } else { p.y });
            }
        }
        let keys = self.keys_of(property);
        let v = keyframe_value(&keys, self.source_time(time), self.static_value(property));
        if keys.is_empty() { v } else { property.clamp(v) }
    }

    /// The speed keyframe tolerances are measured at: the clip's speed, or its fastest with a ramp.
    pub fn keyframe_speed(&self) -> f64 { if self.speed_ramp.is_none() { self.speed } else { self.speed_bounds().1 } }

    /// Keyframes closer than this in source time count as the same one: half a timeline frame.
    pub fn keyframe_tolerance(frame: Time, speed: f64) -> Time { Time(frame.scaled(speed / 2.0).0.max(1)) }

    /// Where a keyframe is on the timeline; None when a trim left it outside the clip (it still shapes the values).
    pub fn key_position(&self, key: &Keyframe) -> Option<Time> {
        if self.speed <= 0.0 || key.time < self.source_start || key.time > self.source_range().end() { return None; }
        Some(self.start + (key.time - self.source_start).scaled(1.0 / self.speed))
    }

    /// Every timeline time the clip has a keyframe at (its settings, effects, masks and look), in order, once each:
    /// for the diamonds drawn on it.
    pub fn keyframe_times(&self) -> Vec<Time> {
        let mut keys: Vec<Keyframe> = ClipProperty::ALL.iter().flat_map(|&p| self.keys_of(p)).collect();
        for effect in self.effect_list().into_iter().flatten() {
            keys.extend(effect.parameters.values().flat_map(|a| a.keyframes.iter().copied()));
        }
        for mask in self.mask_list().into_iter().flatten() {
            for p in crate::masks::MaskParameter::ALL { keys.extend(mask.get(p).keyframes.iter().copied()); }
        }
        if let Some(lut) = self.color_adjustment().lut { keys.extend(lut.intensity_keyframes); }
        let mut times: Vec<Time> = keys.iter().filter_map(|k| self.key_position(k)).collect();
        times.sort();
        times.dedup();
        times
    }
}

/// The keyframes either side of a timeline time (on frames, inside the clip) and the one at it.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Neighbours {
    pub previous: Option<Time>,
    pub current: Option<Keyframe>,
    pub next: Option<Time>,
}

impl Project {
    pub(crate) fn unlocked(&self, clip_id: Id) -> EditResult<(usize, usize)> {
        let at = self.located(clip_id)?;
        if self.tracks[at.0].locked { return Err(EditError::TrackLocked); }
        Ok(at)
    }

    /// Keyframes closer than this in a clip's source time count as the same one.
    pub fn tolerance_for(&self, clip: &Clip) -> Time { Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed()) }

    /// The clip's source time for a timeline time put on the frame grid. Refused outside the clip.
    pub fn keyframe_time(&self, clip: &Clip, time: Time) -> EditResult<Time> {
        let t = self.settings.frame_rate.snap(time);
        if t < clip.start || t > clip.end() { return Err(EditError::OutOfRange); }
        Ok(clip.source_time(t))
    }

    /// Whether a list of keyframes has one at a timeline time of a clip (within half a frame): a filled diamond.
    pub fn has_keyframe(&self, keys: &[Keyframe], clip: &Clip, time: Time) -> bool {
        let t = clip.source_time(self.settings.frame_rate.snap(time));
        let tolerance = self.tolerance_for(clip);
        keys.iter().any(|k| near(k.time, t, tolerance))
    }

    /// The keyframes either side of a timeline time and the one at it, for the keyframe arrows.
    pub fn neighbours(&self, clip: &Clip, keys: &[Keyframe], time: Time) -> Neighbours {
        let rate = self.settings.frame_rate;
        let source = clip.source_time(time);
        let low = keys.partition_point(|k| k.time < source) as isize;
        let current = [low - 1, low].into_iter()
            .filter(|&i| i >= 0 && (i as usize) < keys.len())
            .find(|&i| self.has_keyframe(&keys[i as usize..=i as usize], clip, time))
            .map(|i| keys[i as usize]);
        let adjacent = |from: isize, step: isize| -> Option<Time> {
            let mut i = from;
            while i >= 0 && (i as usize) < keys.len() {
                if let Some(at) = clip.key_position(&keys[i as usize]) {
                    let frame = rate.snap(at);
                    if frame != time { return Some(frame); }
                }
                i += step;
            }
            None
        };
        Neighbours { previous: adjacent(low - 1, -1), current, next: adjacent(low, 1) }
    }

    /// Sets (adds or replaces) a keyframe of a clip setting at a timeline time. The value is kept inside the range.
    pub fn set_keyframe(&mut self, property: ClipProperty, clip_id: Id, time: Time, value: f64, easing: Easing) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        if property.is_picture() && self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if !value.is_finite() { return Err(EditError::OutOfRange); }
        let clip = self.tracks[t].clips[c].clone();
        let at = self.keyframe_time(&clip, time)?;
        let tolerance = self.tolerance_for(&clip);
        self.tracks[t].clips[c].change_keys(property, |keys| keys.set_key(at, property.clamp(value), Some(easing), tolerance));
        if property.is_position() { self.tracks[t].clips[c].sync_motion_path(); }
        Ok(())
    }

    /// Changes how a clip setting goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    pub fn set_keyframe_easing(&mut self, property: ClipProperty, clip_id: Id, time: Time, easing: Easing) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let at = clip.source_time(self.settings.frame_rate.snap(time));
        let tolerance = self.tolerance_for(&clip);
        // On a motion path the position's timing is Position X's (along the path).
        let path = clip.clip_keyframes().motion_path.is_some();
        let timed = if property == ClipProperty::Y && path { ClipProperty::X } else { property };
        self.tracks[t].clips[c].change_keys(timed, |keys| keys.set_key_easing(easing, at, tolerance));
        if property.is_position() { self.tracks[t].clips[c].sync_motion_path(); }
        Ok(())
    }

    /// Removes a clip setting's keyframe at a timeline time, if there is one.
    pub fn remove_keyframe(&mut self, property: ClipProperty, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let at = clip.source_time(self.settings.frame_rate.snap(time));
        let tolerance = self.tolerance_for(&clip);
        self.tracks[t].clips[c].change_keys(property, |keys| keys.remove_key(at, tolerance));
        // On a motion path a point is both: it goes from Position X and Y.
        if property.is_position() && clip.clip_keyframes().motion_path.is_some() {
            let other = if property == ClipProperty::X { ClipProperty::Y } else { ClipProperty::X };
            self.tracks[t].clips[c].change_keys(other, |keys| keys.remove_key(at, tolerance));
            self.tracks[t].clips[c].sync_motion_path();
        }
        Ok(())
    }

    /// Stops animating a clip setting: it goes back to its plain value.
    pub fn clear_keyframes(&mut self, property: ClipProperty, clip_id: Id) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        self.tracks[t].clips[c].change_keys(property, |keys| keys.clear());
        // A motion path is the two together.
        if property.is_position() && self.tracks[t].clips[c].clip_keyframes().motion_path.is_some() {
            let other = if property == ClipProperty::X { ClipProperty::Y } else { ClipProperty::X };
            self.tracks[t].clips[c].change_keys(other, |keys| keys.clear());
        }
        Ok(())
    }

    /// A slider or typed value of a clip setting at the playhead: without keyframes it sets the value (through
    /// `adjust`); with keyframes it sets the keyframe at the playhead, keeping that keyframe's easing.
    pub fn set_clip_value(&mut self, property: ClipProperty, clip_id: Id, value: f64, time: Time) -> EditResult<()> {
        if !value.is_finite() { return Err(EditError::OutOfRange); }
        let (t, c) = self.unlocked(clip_id)?;
        let clip = self.tracks[t].clips[c].clone();
        let v = property.clamp(value);
        let keys = clip.keys_of(property);
        if keys.is_empty() {
            return self.adjust(clip_id, |c| match property {
                ClipProperty::Scale => c.transform.scale = v,
                ClipProperty::Rotation => c.transform.rotation = v,
                ClipProperty::X => c.transform.x = v,
                ClipProperty::Y => c.transform.y = v,
                ClipProperty::Opacity => c.opacity = v,
                ClipProperty::Volume => c.volume = v,
            });
        }
        let frame = self.settings.frame_rate.snap(time);
        let easing = self.neighbours(&clip, &keys, frame).current.map_or(Easing::Linear, |k| k.easing);
        self.set_keyframe(property, clip_id, frame, v, easing)
    }

    /// What is wrong with a clip's own keyframes, for `problems()`.
    pub(crate) fn keyframe_problems(clip: &Clip, track: &Track) -> Vec<String> {
        let mut out = vec![];
        let keys = clip.clip_keyframes();
        for p in ClipProperty::ALL {
            let (low, high) = p.range();
            if !keys.get(p).is_sound(low, high) { out.push(format!("{} keyframes out of order or range on {}", p.key(), track.name)); }
            if track.kind == TrackKind::Audio && p.is_picture() && !keys.get(p).is_empty() {
                out.push(format!("picture keyframes on a sound clip on {}", track.name));
            }
        }
        out
    }
}
