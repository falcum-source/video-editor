//! The render cache's planning, as in Core/Sources/EditorCore/RenderCachePlan.swift (and the parts of RenderPlan.swift
//! and NestedRender.swift it stands on): heavy stretches of the timeline are drawn ahead of time into small video
//! files that the preview then plays. This is the pure part: cutting the timeline into cache units, naming each one
//! by everything that decides its picture (a content hash), guessing how heavy each one is to draw live, what the
//! coloured bar over the timeline shows, what to render next and which files to delete.
//!
//! The names are this app's own: they follow the same rules as the iPad's but aren't the same strings (the JSON they
//! digest is written by another encoder), so a file rendered on one is never played by the other.

use crate::easing::Easing;
use crate::hdr::{ColorPipeline, ProjectDynamicRange};
use crate::model::{Clip, MediaItem, MediaKind, Project, SlowMotionQuality, TrackKind};
use crate::nesting::ContentIds;
use crate::time::{Time, TimeRange};
use crate::transitions::TransitionKind;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::time::SystemTime;

// MARK: The timeline in stretches (RenderPlan.videoSegments)

/// A layer's part in a transition.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TransitionRole { Outgoing, Incoming }

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LayerTransition {
    pub kind: TransitionKind,
    pub role: TransitionRole,
    /// The whole transition, which may cover several segments.
    pub window: TimeRange,
    pub easing: Easing,
}

/// One clip drawn in a segment.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderLayer {
    /// The clip's video track, counted from the lowest.
    pub track_index: usize,
    pub clip: Clip,
    /// Set while this clip takes part in a transition (both clips are listed, the outgoing one first).
    pub transition: Option<LayerTransition>,
    /// An adjustment layer: no picture of its own.
    pub is_adjustment: bool,
    /// For a compound clip: the layers of its content at this time (lowest first). None for any other clip.
    pub nested: Option<Vec<RenderLayer>>,
}

impl RenderLayer {
    fn new(track_index: usize, clip: Clip, transition: Option<LayerTransition>) -> RenderLayer {
        RenderLayer { track_index, clip, transition, is_adjustment: false, nested: None }
    }
}

/// A stretch of the timeline with the same clips on screen.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderSegment {
    pub range: TimeRange,
    /// Lowest first; empty for a gap.
    pub layers: Vec<RenderLayer>,
}

/// The transitions of one track as they play (`Project.playedTransitions`): (outgoing index, incoming index,
/// kind, easing, window).
fn played_transitions(project: &Project, track: usize) -> Vec<(usize, usize, TransitionKind, Easing, TimeRange)> {
    let Some(t) = project.tracks.get(track) else { return vec![] };
    let clips = &t.clips;
    let rate = project.settings.frame_rate;
    let frame = rate.frame();
    let mut out: Vec<(usize, usize, TransitionKind, Easing, TimeRange)> = vec![];
    for i in 1..clips.len() {
        let Some(transition) = clips[i].transition_in else { continue };
        if clips[i - 1].end() != clips[i].start { continue; }
        // Never reaching back into the transition before (a short clip between two long transitions).
        let free = clips[i].start - clips[i - 1].start.max(out.last().map(|p| p.4.end()).unwrap_or(Time::ZERO));
        let mut d = rate.floor(transition.duration.min(clips[i - 1].duration).min(clips[i].duration).min(Time(free.0 * 2 + 1)));
        while d > Time::ZERO && rate.floor(Time(d.0 / 2)) > free { d -= frame; }
        if d < frame { continue; }
        let start = clips[i].start - rate.floor(Time(d.0 / 2));
        out.push((i - 1, i, transition.kind, transition.easing, TimeRange::new(start, d)));
    }
    out
}

/// The timeline cut into stretches with the same clips on screen, covering it from zero to its end without holes.
pub fn video_segments(project: &Project) -> Vec<RenderSegment> {
    let video: Vec<usize> = (0..project.tracks.len()).filter(|&i| project.tracks[i].kind == TrackKind::Video).collect();
    let mut transitions = vec![];
    let mut cuts: BTreeSet<Time> = [Time::ZERO, project.duration()].into_iter().collect();
    for &i in &video {
        let track = &project.tracks[i];
        let played = if track.hidden { vec![] } else { played_transitions(project, i) };
        if !track.hidden {
            for clip in &track.clips { cuts.insert(clip.start); cuts.insert(clip.end()); }
            for p in &played { cuts.insert(p.4.start.max(Time::ZERO)); cuts.insert(p.4.end()); }
        }
        transitions.push(played);
    }
    let times: Vec<Time> = cuts.into_iter().filter(|t| *t <= project.duration()).collect();
    let mut cursors = vec![0usize; video.len()];
    let mut t_cursors = vec![0usize; video.len()];
    let mut out: Vec<RenderSegment> = vec![];
    for w in times.windows(2) {
        let range = TimeRange::new(w[0], w[1] - w[0]);
        let mut layers = vec![];
        for (t, &ti) in video.iter().enumerate() {
            let track = &project.tracks[ti];
            if track.hidden { continue; }
            let played = &transitions[t];
            while t_cursors[t] < played.len() && played[t_cursors[t]].4.end() <= range.start { t_cursors[t] += 1; }
            if t_cursors[t] < played.len() && played[t_cursors[t]].4.start <= range.start {
                let (o, i, kind, easing, window) = played[t_cursors[t]];
                layers.push(RenderLayer::new(t, track.clips[o].clone(),
                    Some(LayerTransition { kind, role: TransitionRole::Outgoing, window, easing })));
                layers.push(RenderLayer::new(t, track.clips[i].clone(),
                    Some(LayerTransition { kind, role: TransitionRole::Incoming, window, easing })));
                continue;
            }
            while cursors[t] < track.clips.len() && track.clips[cursors[t]].end() <= range.start { cursors[t] += 1; }
            if cursors[t] < track.clips.len() && track.clips[cursors[t]].start <= range.start {
                layers.push(RenderLayer::new(t, track.clips[cursors[t]].clone(), None));
            }
        }
        // Two stretches with the same layers (two gaps, or the cut in the middle of a transition) are one.
        match out.last_mut() {
            Some(last) if last.layers == layers => last.range = TimeRange::new(last.range.start, range.end() - last.range.start),
            _ => out.push(RenderSegment { range, layers }),
        }
    }
    finish_layers(out, project)
}

/// Marks adjustment layers and gives compound clips the layers of their content (NestedRender.swift).
fn finish_layers(segments: Vec<RenderSegment>, project: &Project) -> Vec<RenderSegment> {
    let kinds: HashMap<_, _> = project.media.iter()
        .filter(|m| matches!(m.kind, MediaKind::Adjustment | MediaKind::Sequence)).map(|m| (m.id, m.kind)).collect();
    if kinds.is_empty() { return segments; }
    let mut contents: HashMap<crate::model::Id, Vec<RenderSegment>> = HashMap::new();
    let mut content = |clip: &Clip| -> Vec<RenderSegment> {
        if let Some(made) = contents.get(&clip.id) { return made.clone(); }
        let mut made = vec![];
        // A sequence that holds itself (never made by the edits) is drawn empty rather than forever.
        if !project.sequence_contains(clip.media_id, clip.media_id) {
            let mut view = project.clone();
            view.tracks = project.content_tracks(clip, true, false, ContentIds::Derived).into_iter()
                .filter(|(t, _)| t.kind == TrackKind::Video)
                .map(|(mut t, kept)| { if !kept { t.hidden = true; } t })
                .collect();
            made = video_segments(&view);
        }
        contents.insert(clip.id, made.clone());
        made
    };
    let mut out = vec![];
    for segment in segments {
        let mut layers = segment.layers;
        let mut compounds = vec![];
        for (i, layer) in layers.iter_mut().enumerate() {
            match kinds.get(&layer.clip.media_id) {
                Some(MediaKind::Adjustment) => layer.is_adjustment = true,
                Some(MediaKind::Sequence) => compounds.push(i),
                _ => {}
            }
        }
        if compounds.is_empty() {
            out.push(RenderSegment { range: segment.range, layers });
            continue;
        }
        let inner: Vec<Vec<RenderSegment>> = compounds.iter().map(|&i| content(&layers[i].clip)).collect();
        let mut cuts: BTreeSet<Time> = [segment.range.start, segment.range.end()].into_iter().collect();
        for list in &inner {
            for s in list {
                for t in [s.range.start, s.range.end()] {
                    if t > segment.range.start && t < segment.range.end() { cuts.insert(t); }
                }
            }
        }
        let times: Vec<Time> = cuts.into_iter().collect();
        for w in times.windows(2) {
            let piece = TimeRange::new(w[0], w[1] - w[0]);
            let mut piece_layers = layers.clone();
            for (k, &i) in compounds.iter().enumerate() {
                let found = inner[k].iter().find(|s| s.range.start <= piece.start && s.range.end() > piece.start);
                piece_layers[i].nested = Some(found.map(|s| s.layers.clone()).unwrap_or_default());
            }
            out.push(RenderSegment { range: piece, layers: piece_layers });
        }
    }
    out
}

// MARK: The cache

/// What the render bar shows for a stretch of the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RenderStatus {
    /// Light enough to draw live.
    None,
    /// Heavy and not rendered: the preview may stutter here.
    Unrendered,
    /// Being rendered right now.
    Rendering,
    /// A rendered file plays here.
    Rendered,
}

/// One coloured stretch of the render bar. Neighbouring units with the same status are one.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RenderBarSegment { pub range: TimeRange, pub status: RenderStatus }

/// What the cached files are made at. Anything here that changes changes every unit's hash.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderCacheSettings {
    /// The size the files are drawn at (the preview's, not the project's).
    pub width: i64,
    pub height: i64,
    /// Longer stretches with the same clips are cut into units of at most this length (on frames).
    pub max_unit_duration: Time,
    /// Anything else that changes how frames are drawn (the renderer's version, the app's build).
    pub salt: String,
    /// The project's dynamic range (`ProjectSettings.dynamicRange` on the iPad; not kept in this app's model yet).
    pub dynamic_range: ProjectDynamicRange,
}

impl RenderCacheSettings {
    pub fn default_unit_duration() -> Time { Time::seconds(5.0) }

    pub fn new(width: i64, height: i64, salt: &str) -> RenderCacheSettings {
        RenderCacheSettings { width, height, max_unit_duration: Self::default_unit_duration(), salt: salt.into(),
                              dynamic_range: ProjectDynamicRange::Sdr }
    }

    /// The files' size for a project: the project's size times `scale`, its long side at most `max_long_side`, even
    /// sides, at least 16 pixels and never above the project's.
    pub fn file_size(project_width: i64, project_height: i64, scale: f64, max_long_side: i64) -> (i64, i64) {
        let w = project_width.max(1) as f64;
        let h = project_height.max(1) as f64;
        let mut s = if scale.is_finite() && scale > 0.0 { scale.min(1.0) } else { 1.0 };
        let long = w.max(h);
        if long * s > max_long_side as f64 { s = max_long_side as f64 / long; }
        let side = |v: f64, limit: i64| {
            let even = ((v * s / 2.0).round() as i64) * 2;
            even.max(16).min((limit - limit % 2).max(2))
        };
        (side(w, project_width), side(h, project_height))
    }
}

/// A stretch of the timeline rendered (and played back) as one file.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderUnit {
    pub range: TimeRange,
    /// Everything that decides the stretch's picture, as 64 hex digits; "" when it wasn't worked out.
    pub hash: String,
    /// How heavy it is to draw live: about 1 for one plain video.
    pub cost: f64,
    /// No picture at all (a gap).
    pub is_empty: bool,
}

impl RenderUnit {
    /// Heavy enough that it is worth rendering.
    pub fn needs_render(&self) -> bool { self.cost >= RENDER_THRESHOLD }

    pub fn status(&self, rendered: &HashSet<String>, rendering: &HashSet<String>) -> RenderStatus {
        if rendered.contains(&self.hash) { return RenderStatus::Rendered; }
        if rendering.contains(&self.hash) { return RenderStatus::Rendering; }
        if self.needs_render() { RenderStatus::Unrendered } else { RenderStatus::None }
    }
}

/// A cached file on the disk, for choosing which to delete when the cache is over its limit.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderFileInfo { pub id: String, pub bytes: i64, pub last_used: SystemTime }

/// Units at or above this cost are worth rendering. One plain video is 1; background removal, motion blur at its
/// higher qualities, optical-flow slow motion, stabilisation, or four layers reach it.
pub const RENDER_THRESHOLD: f64 = 4.0;
/// Raised whenever what goes into a hash changes.
const VERSION: i64 = 1;

/// The timeline cut into cache units: each segment, longer ones cut every `max_unit_duration` counted from the
/// segment's start (a gap stays whole). Covers the timeline from zero to its end without holes, in time order.
/// `hashing`: only units whose range it accepts get their hash worked out (the others have "").
pub fn units(project: &Project, settings: &RenderCacheSettings, hashing: Option<&dyn Fn(TimeRange) -> bool>) -> Vec<RenderUnit> {
    let frame = project.settings.frame_rate.frame();
    let step = Time(frame.0.max(settings.max_unit_duration.0 / frame.0 * frame.0));
    let mut out = vec![];
    for segment in video_segments(project) {
        if segment.range.duration <= Time::ZERO { continue; }
        let cost = segment_cost(&segment, project);
        // A gap is one unit, however long: there is nothing in it to render.
        let step = if segment.layers.is_empty() { segment.range.duration } else { step };
        let mut at = segment.range.start;
        while at < segment.range.end() {
            let end = segment.range.end().min(at + step);
            let range = TimeRange::new(at, end - at);
            let named = hashing.is_none_or(|f| f(range));
            out.push(RenderUnit { range, hash: if named { hash(&segment, range, project, settings) } else { String::new() },
                                  cost, is_empty: segment.layers.is_empty() });
            at = end;
        }
    }
    out
}

/// The units that overlap a stretch of the timeline (in to out, for "Render In to Out").
pub fn units_overlapping(units: &[RenderUnit], range: TimeRange) -> Vec<RenderUnit> {
    units.iter().filter(|u| u.range.overlaps(&range)).cloned().collect()
}

/// The bar over the timeline: each unit's status, neighbours with the same status joined.
pub fn bar(units: &[RenderUnit], rendered: &HashSet<String>, rendering: &HashSet<String>) -> Vec<RenderBarSegment> {
    let mut out: Vec<RenderBarSegment> = vec![];
    for unit in units {
        let status = unit.status(rendered, rendering);
        match out.last_mut() {
            Some(last) if last.status == status && last.range.end() == unit.range.start => {
                last.range = TimeRange::new(last.range.start, unit.range.end() - last.range.start);
            }
            _ => out.push(RenderBarSegment { range: unit.range, status }),
        }
    }
    out
}

/// The units still to render, the most wanted first: the one under the playhead, then those ahead of it by how
/// near they are, then those behind it. Only units that need rendering (`all`: every unit with a picture), none
/// already rendered, each hash once. `within`: only these.
pub fn queue(units: &[RenderUnit], playhead: Time, rendered: &HashSet<String>, within: Option<TimeRange>, all: bool) -> Vec<RenderUnit> {
    let mut seen = rendered.clone();
    let mut ordered: Vec<&RenderUnit> = units.iter().collect();
    ordered.sort_by_key(|u| priority(u, playhead));
    let mut out = vec![];
    for unit in ordered {
        if !(if all { !unit.is_empty } else { unit.needs_render() }) { continue; }
        if within.is_some_and(|w| !unit.range.overlaps(&w)) { continue; }
        if !seen.insert(unit.hash.clone()) { continue; }
        out.push(unit.clone());
    }
    out
}

fn priority(unit: &RenderUnit, playhead: Time) -> (i32, i64) {
    if unit.range.end() > playhead { (0, (unit.range.start - playhead).0.max(0)) } else { (1, (playhead - unit.range.end()).0) }
}

/// The files to delete so the cache is at most `limit` bytes: the ones used longest ago first, never one in `keep`.
pub fn evictions(files: &[RenderFileInfo], limit: i64, keep: &HashSet<String>) -> Vec<String> {
    let mut total: i64 = files.iter().map(|f| f.bytes.max(0)).sum();
    if total <= limit { return vec![]; }
    let mut sorted: Vec<&RenderFileInfo> = files.iter().collect();
    sorted.sort_by(|a, b| (a.last_used, &a.id).cmp(&(b.last_used, &b.id)));
    let mut out = vec![];
    for file in sorted {
        if keep.contains(&file.id) { continue; }
        if total <= limit { break; }
        out.push(file.id.clone());
        total -= file.bytes.max(0);
    }
    out
}

// MARK: How heavy

/// About how much drawing a segment takes, one plain video being 1. A guess from the kinds of work in it.
pub fn segment_cost(segment: &RenderSegment, project: &Project) -> f64 {
    segment.layers.iter().map(|l| layer_cost(l, project)).sum()
}

fn layer_cost(layer: &RenderLayer, project: &Project) -> f64 {
    let clip = &layer.clip;
    let item = project.media_item(clip.media_id);
    let mut c = match item.map(|m| m.kind) {
        Some(MediaKind::Video) => 1.0,
        Some(MediaKind::Image) => if item.is_some_and(media_is_animated) { 0.6 } else { 0.3 },
        Some(MediaKind::Title) => if clip.extra.get("graphic").is_some_and(|g| !g.is_null()) { 0.6 } else { 0.5 },
        Some(MediaKind::Adjustment) => 0.2,
        Some(MediaKind::Sequence) => 0.5 + layer.nested.iter().flatten().map(|l| layer_cost(l, project)).sum::<f64>(),
        Some(MediaKind::Audio) | None => return 0.0,
    };
    for effect in &clip.effects {
        if effect.get("enabled").and_then(Value::as_bool).unwrap_or(true) { c += effect_cost(effect); }
    }
    if clip.stabilization.as_ref().is_some_and(|s| !s.is_null()) { c += 3.0; }
    if slows_media(clip) {
        match clip.slow_motion_quality {
            SlowMotionQuality::OpticalFlow => c += 6.0,
            SlowMotionQuality::FrameBlending => c += 1.5,
            SlowMotionQuality::FrameSampling => {}
        }
    }
    if clip.reversed { c += 0.5; }
    if !color_is_identity(&clip.color) {
        c += if clip.color.get("lut").is_some_and(|l| !l.is_null()) { 0.8 } else { 0.4 };
    }
    c += 0.5 * clip.masks.len() as f64;
    if clip.blend_mode.as_str().unwrap_or("normal") != "normal" { c += 0.3; }
    if layer.transition.is_some() { c += 1.0; }
    c
}

/// An effect's cost, by its kind (an effect as saved: `kind`, `enabled`, `parameters`).
pub fn effect_cost(effect: &Value) -> f64 {
    match effect.get("kind").and_then(Value::as_str).unwrap_or("") {
        "removeBackground" => 6.0,
        "motionBlur" => {
            // Quality 1 follows only the clip's own movement; 2 and 3 measure movement in the picture.
            let q = effect.get("parameters").and_then(|p| p.get("quality")).and_then(highest).unwrap_or(2.0);
            if q < 1.5 { 1.5 } else if q < 2.5 { 4.0 } else { 8.0 }
        }
        "radialBlur" | "glow" | "outlineGlow" => 1.5,
        "gaussianBlur" | "directionalBlur" | "lensDistortion" | "kaleidoscope" => 1.0,
        "chromaKey" | "glitch" | "vhs" | "rgbSplit" => 0.8,
        "filmGrain" => 0.5,
        k if KNOWN_LIGHT.contains(&k) => 0.3,
        // A kind this version doesn't know: it changes nothing.
        _ => 0.0,
    }
}

/// The other kinds the iPad knows: light. One it doesn't know costs nothing.
const KNOWN_LIGHT: [&str; 10] = ["sharpen", "vignette", "pixelate", "cameraShake", "zoomPunch", "flash", "mirror",
                                  "posterize", "invert", "letterbox"];

/// The highest value an animatable setting (`{"value", "keyframes"}`) reaches.
fn highest(a: &Value) -> Option<f64> {
    let mut best = a.get("value").and_then(Value::as_f64);
    for k in a.get("keyframes").and_then(Value::as_array).into_iter().flatten() {
        if let Some(v) = k.get("value").and_then(Value::as_f64) { best = Some(best.map_or(v, |b| b.max(v))); }
    }
    best
}

/// A media item with an animation of its own (an animated GIF or PNG): more than one frame.
fn media_is_animated(item: &MediaItem) -> bool {
    item.extra.get("animation").and_then(|a| a.get("frameDurations")).and_then(Value::as_array).is_some_and(|d| d.len() > 1)
}

/// Whether a clip's colour (as saved) changes nothing.
fn color_is_identity(color: &Value) -> bool {
    let n = |k: &str, d: f64| color.get(k).and_then(Value::as_f64).unwrap_or(d);
    n("exposure", 0.0) == 0.0 && n("contrast", 1.0) == 1.0 && n("saturation", 1.0) == 1.0 && n("temperature", 0.0) == 0.0
        && n("tint", 0.0) == 0.0 && color.get("lut").is_none_or(Value::is_null) && color.get("grade").is_none_or(Value::is_null)
}

/// Plays slower than its media somewhere: where slow-motion quality makes frames up.
pub fn slows_media(clip: &Clip) -> bool {
    if clip.freeze { return false; }
    if let Some(ramp) = clip.speed_ramp.as_ref().filter(|r| !r.is_empty()) { return ramp.iter().any(|k| k.speed < 1.0); }
    clip.speed < 1.0
}

// MARK: The content hash

/// The unit's name: SHA-256 of everything that decides its picture, and nothing else. Times are counted from the
/// unit's start, so a stretch that moves keeps its name; only a unit with a transition in it is tied to where it is.
/// Clip ids, sound settings, names and markers are left out.
pub fn hash(segment: &RenderSegment, range: TimeRange, project: &Project, settings: &RenderCacheSettings) -> String {
    let print = fingerprint(segment, range, project, settings);
    sha256::hex(print.as_bytes())
}

/// What `hash` digests: JSON with sorted keys.
pub fn fingerprint(segment: &RenderSegment, range: TimeRange, project: &Project, settings: &RenderCacheSettings) -> String {
    let rate = project.settings.frame_rate;
    let frame = rate.frame().0;
    let mut root = Map::new();
    root.insert("v".into(), json!(VERSION));
    root.insert("salt".into(), json!(settings.salt));
    root.insert("file".into(), json!([settings.width, settings.height]));
    root.insert("project".into(), json!([project.settings.width, project.settings.height]));
    root.insert("rate".into(), json!([rate.numerator, rate.denominator]));
    root.insert("length".into(), json!(range.duration.0));
    // Where the unit starts within a frame: frames are drawn on the timeline's frame grid.
    root.insert("phase".into(), json!(range.start.0.rem_euclid(frame)));
    if segment.layers.iter().any(has_transition) { root.insert("at".into(), json!(range.start.0)); }
    let pipeline = project.color_pipeline(settings.dynamic_range);
    if pipeline != ColorPipeline::Sdr { root.insert("color".into(), json!(pipeline.key())); }
    root.insert("layers".into(), Value::Array(segment.layers.iter().map(|l| layer_print(l, range, project)).collect()));
    // serde_json's maps keep their keys sorted, so the text is the same for the same content.
    Value::Object(root).to_string()
}

fn has_transition(layer: &RenderLayer) -> bool {
    layer.transition.is_some() || layer.nested.iter().flatten().any(has_transition)
}

fn layer_print(layer: &RenderLayer, range: TimeRange, project: &Project) -> Value {
    let item = project.media_item(layer.clip.media_id);
    let mut out = Map::new();
    out.insert("clip".into(), clip_print(&layer.clip, item, range, project.settings.frame_rate.frame()));
    if let Some(item) = item { out.insert("media".into(), media_print(item)); }
    if layer.is_adjustment { out.insert("adjustment".into(), json!(true)); }
    if let Some(t) = &layer.transition {
        out.insert("transition".into(), json!({
            "kind": t.kind.raw(),
            "role": if t.role == TransitionRole::Incoming { "in" } else { "out" },
            "start": (t.window.start - range.start).0,
            "end": (t.window.end() - range.start).0,
            "easing": serde_json::to_value(t.easing).unwrap_or(Value::Null),
        }));
    }
    if let Some(nested) = &layer.nested {
        out.insert("nested".into(), Value::Array(nested.iter().map(|l| layer_print(l, range, project)).collect()));
    }
    Value::Object(out)
}

/// The media file as far as its picture goes: not its name.
fn media_print(item: &MediaItem) -> Value {
    let mut out = Map::new();
    out.insert("id".into(), json!(item.id));
    out.insert("kind".into(), serde_json::to_value(item.kind).unwrap_or(Value::Null));
    out.insert("file".into(), json!(item.file_name));
    out.insert("duration".into(), json!(item.duration.0));
    out.insert("size".into(), json!([item.width, item.height]));
    if let Some(rate) = item.frame_rate { out.insert("rate".into(), json!([rate.numerator, rate.denominator])); }
    if let Some(a) = item.extra.get("animation") { out.insert("animation".into(), a.clone()); }
    Value::Object(out)
}

/// The clip as its picture sees it over the unit.
fn clip_print(clip: &Clip, item: Option<&MediaItem>, range: TimeRange, frame: Time) -> Value {
    let Ok(Value::Object(mut out)) = serde_json::to_value(clip) else { return json!({}) };
    // Only the sound and the clip's identity: no part of the picture. How it takes over from the clip before is
    // said by the played transition (`layer.transition`).
    for key in ["id", "volume", "muted", "audioEffects", "linkID", "transitionIn"] { out.remove(key); }
    if let Some(Value::Object(k)) = out.get_mut("keyframes") { k.remove("volume"); }
    // The ids of effects, masks and shapes only tell them apart for editing; the stabilisation's analysis id names
    // its data, the clip it was made for doesn't.
    fn without_ids(list: &mut Value) {
        if let Value::Array(items) = list {
            for e in items.iter_mut() { if let Value::Object(o) = e { o.remove("id"); } }
        }
    }
    for key in ["effects", "masks"] { if let Some(v) = out.get_mut(key) { without_ids(v); } }
    if let Some(Value::Object(g)) = out.get_mut("graphic") { if let Some(s) = g.get_mut("shapes") { without_ids(s); } }
    if let Some(Value::Object(s)) = out.get_mut("stabilization") { s.remove("clipID"); }
    // A plain moving or still picture shows its media by a straight line from timeline to media time: that line
    // over the unit is all that counts. Fades, titles, compound clips, moving pictures and remapped clips use the
    // clip's own start or length, so those stay, counted from the unit's start.
    let kind = item.map(|i| i.kind);
    let still = kind == Some(MediaKind::Image) && !item.is_some_and(|i| i.extra.get("animation").is_some_and(|a| !a.is_null()));
    let linear = !clip.is_remapped() && clip.fade_in == Time::ZERO && clip.fade_out == Time::ZERO
        && (kind == Some(MediaKind::Video) || kind == Some(MediaKind::Adjustment) || still);
    if linear {
        out.remove("start"); out.remove("duration"); out.remove("sourceStart");
        out.insert("sourceAtUnit".into(), json!(clip.source_time(range.start).0));
    } else {
        out.insert("start".into(), json!((clip.start - range.start).0));
    }
    let out = Value::Object(out);
    // Keyframes are in media time: only those that shape the values shown over the unit (a little either side too,
    // for motion blur's shutter and the frame before) count. A remapped clip keeps them all.
    if clip.is_remapped() { return out; }
    let margin = Time(2 * frame.0).scaled(clip.speed.abs().max(1.0));
    let (a, b) = (clip.source_time(range.start), clip.source_time(range.end()));
    trim_keyframes(&out, (a.min(b) - margin).0, (a.max(b) + margin).0)
}

/// Every list of keyframes in a JSON tree (an array of objects with only `time`, `value` and `easing`) cut down to
/// the ones inside low…high and the nearest one on each side.
pub fn trim_keyframes(node: &Value, low: i64, high: i64) -> Value {
    match node {
        Value::Object(o) => Value::Object(o.iter().map(|(k, v)| (k.clone(), trim_keyframes(v, low, high))).collect()),
        Value::Array(list) => {
            let times: Option<Vec<i64>> = list.iter().map(|e| {
                let o = e.as_object()?;
                if !o.contains_key("value") || !o.keys().all(|k| matches!(k.as_str(), "time" | "value" | "easing")) { return None; }
                o.get("time")?.as_i64()
            }).collect();
            let Some(times) = times.filter(|t| !t.is_empty()) else {
                return Value::Array(list.iter().map(|e| trim_keyframes(e, low, high)).collect());
            };
            let before = times.iter().rposition(|&t| t < low);
            let after = times.iter().position(|&t| t > high);
            Value::Array(times.iter().enumerate()
                .filter(|&(i, &t)| (t >= low && t <= high) || Some(i) == before || Some(i) == after)
                .map(|(i, _)| list[i].clone()).collect())
        }
        _ => node.clone(),
    }
}

/// SHA-256 (FIPS 180-4), for the units' names.
mod sha256 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    pub fn hex(data: &[u8]) -> String {
        let mut h: [u32; 8] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
        let mut msg = data.to_vec();
        msg.push(0x80);
        while msg.len() % 64 != 56 { msg.push(0); }
        msg.extend_from_slice(&((data.len() as u64) * 8).to_be_bytes());
        for block in msg.chunks(64) {
            let mut w = [0u32; 64];
            for i in 0..16 { w[i] = u32::from_be_bytes([block[4 * i], block[4 * i + 1], block[4 * i + 2], block[4 * i + 3]]); }
            for i in 16..64 {
                let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
                let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
                w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
            }
            let mut v = h;
            for i in 0..64 {
                let s1 = v[4].rotate_right(6) ^ v[4].rotate_right(11) ^ v[4].rotate_right(25);
                let ch = (v[4] & v[5]) ^ (!v[4] & v[6]);
                let t1 = v[7].wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
                let s0 = v[0].rotate_right(2) ^ v[0].rotate_right(13) ^ v[0].rotate_right(22);
                let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
                let t2 = s0.wrapping_add(maj);
                v = [t1.wrapping_add(t2), v[0], v[1], v[2], v[3].wrapping_add(t1), v[4], v[5], v[6]];
            }
            for (a, b) in h.iter_mut().zip(v) { *a = a.wrapping_add(b); }
        }
        h.iter().map(|x| format!("{x:08x}")).collect()
    }

    #[cfg(test)]
    mod tests {
        #[test]
        fn known_answers() {
            assert_eq!(super::hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
            assert_eq!(super::hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
            assert_eq!(super::hex(&[0x61; 1000]).len(), 64);
        }
    }
}
