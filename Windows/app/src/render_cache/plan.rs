//! The render cache's plan, as the iPad's `RenderCachePlan` (Core/Sources/EditorCore/RenderCachePlan.swift): the
//! timeline cut into cache units, each named by everything that decides its picture (a SHA-256 content hash),
//! a guess of how heavy each is to draw live, what the render bar over the timeline shows, which unit to render
//! next, and which files to delete when the cache is too big. Plain rules: the files and the rendering are
//! store.rs and renderer.rs.
//!
//! Where it differs from the iPad: a compound clip's whole content goes into its hash (an edit anywhere inside
//! makes its units new), and its cost counts its content's layers at the unit's start. Names are only compared
//! with names made by this app, so they needn't match the iPad's.

use crate::export::plan::{Layer, LayerTransition, Role, Timeline};
use editor_core::{Clip, MediaItem, MediaKind, Project, SlowMotionQuality, Time, TimeRange};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeSet, HashSet};
use std::time::SystemTime;

/// What the render bar shows for a stretch of the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RenderStatus {
    /// Light enough to draw live: no bar.
    None,
    /// Effects that should play live but may not on a slower PC (yellow, as Premiere's).
    Light,
    /// Heavy and not rendered: the preview may stutter here (red).
    Unrendered,
    /// Being rendered right now.
    Rendering,
    /// A rendered file plays here (green).
    Rendered,
}

/// One coloured stretch of the render bar. Neighbouring units with the same status are one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BarSegment {
    pub range: TimeRange,
    pub status: RenderStatus,
}

/// What the cached files are made at. Anything here that changes changes every unit's name.
#[derive(Clone, Debug, PartialEq)]
pub struct CacheSettings {
    /// The size the files are drawn at (the preview's, not the project's).
    pub width: u32,
    pub height: u32,
    /// Longer stretches with the same clips are cut into units of at most this length (on frames), so an edit
    /// late in a long clip doesn't throw away all of it, and rendering can stop and start often.
    pub max_unit: Time,
    /// Anything else that changes how frames are drawn (the app's version): files made with another salt are
    /// never played.
    pub salt: String,
}

impl CacheSettings {
    pub const DEFAULT_UNIT: Time = Time(5 * Time::PER_SECOND);

    /// Files at the project's size, at most 1920 on the long side, named for this build of the app.
    pub fn for_project(p: &Project) -> CacheSettings {
        let (width, height) = file_size(p.settings.width, p.settings.height, 1.0, 1920);
        CacheSettings { width, height, max_unit: Self::DEFAULT_UNIT, salt: env!("CARGO_PKG_VERSION").into() }
    }
}

/// The files' size for a project: its size times `scale`, the long side at most `max_long_side`, even sides
/// (video is made of 2×2 colour blocks), at least 16 pixels and never above the project's.
pub fn file_size(project_width: i64, project_height: i64, scale: f64, max_long_side: u32) -> (u32, u32) {
    let (w, h) = (project_width.max(1) as f64, project_height.max(1) as f64);
    let mut s = if scale.is_finite() && scale > 0.0 { scale.min(1.0) } else { 1.0 };
    let long = w.max(h);
    if long * s > max_long_side as f64 { s = max_long_side as f64 / long; }
    let side = |v: f64, limit: i64| -> u32 {
        let even = ((v * s / 2.0).round() * 2.0) as i64;
        even.max(16).min((limit - limit % 2).max(2)) as u32
    };
    (side(w, project_width.max(1)), side(h, project_height.max(1)))
}

/// A stretch of the timeline where the same layers are drawn.
#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    pub range: TimeRange,
    pub layers: Vec<Layer>,
}

/// The timeline cut where what is drawn changes: at clip edges and transition edges on visible video tracks.
/// Covers zero to the end without holes; neighbours with the same layers are joined.
pub fn segments(project: &Project) -> Vec<Segment> {
    let timeline = Timeline::new(project);
    let end = project.duration();
    let mut cuts: BTreeSet<Time> = [Time::ZERO, end].into();
    for (i, track) in project.tracks.iter().enumerate() {
        if track.kind != editor_core::TrackKind::Video || track.hidden { continue; }
        for c in &track.clips { cuts.insert(c.start); cuts.insert(c.end()); }
        for p in timeline.transitions(i) { cuts.insert(p.window.start.max(Time::ZERO)); cuts.insert(p.window.end()); }
    }
    let times: Vec<Time> = cuts.into_iter().filter(|t| *t <= end).collect();
    let mut out: Vec<Segment> = vec![];
    for pair in times.windows(2) {
        let range = TimeRange::new(pair[0], pair[1] - pair[0]);
        let layers = timeline.layers_at(project, pair[0]);
        match out.last_mut() {
            Some(last) if last.layers == layers => last.range.duration = range.end() - last.range.start,
            _ => out.push(Segment { range, layers }),
        }
    }
    out
}

/// A stretch of the timeline that is rendered (and played back) as one file.
#[derive(Clone, Debug, PartialEq)]
pub struct Unit {
    pub range: TimeRange,
    /// Everything that decides the stretch's picture, as 64 hex digits. Two units with the same hash look the
    /// same frame for frame, wherever they are: a file made for one plays for both. Empty when not worked out.
    pub hash: String,
    /// How heavy it is to draw live: about 1 for one plain video.
    pub cost: f64,
    /// No picture at all (a gap).
    pub empty: bool,
}

/// Units at or above this cost are worth rendering. One plain video is 1; background removal, motion blur at its
/// higher qualities, optical-flow slow motion, stabilisation over a picture, or four layers reach it.
pub const RENDER_THRESHOLD: f64 = 4.0;
/// Units at or above this cost (and under `RENDER_THRESHOLD`) show yellow: a video with an effect or two, or two
/// layers with a look.
pub const LIGHT_THRESHOLD: f64 = 2.0;

/// Which units a render takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Which {
    /// Only the heavy (red) ones: what is rendered while the app is idle.
    Heavy,
    /// The heavy and the yellow ones: "Render in to out" and "Render selection", as Premiere's.
    Effects,
    /// Every unit with a picture: "Render all".
    All,
}

/// Raised whenever what goes into a hash changes, so files named the old way are never played.
const VERSION: u32 = 1;

impl Unit {
    pub fn needs_render(&self) -> bool { self.cost >= RENDER_THRESHOLD }

    pub fn status(&self, rendered: &HashSet<String>, rendering: &HashSet<String>) -> RenderStatus {
        if rendered.contains(&self.hash) { return RenderStatus::Rendered; }
        if rendering.contains(&self.hash) { return RenderStatus::Rendering; }
        if self.needs_render() { RenderStatus::Unrendered }
        else if self.cost >= LIGHT_THRESHOLD { RenderStatus::Light }
        else { RenderStatus::None }
    }
}

/// The timeline cut into cache units: each segment, longer ones cut every `max_unit` counted from the segment's
/// start (a gap stays whole), so a stretch that moves along the timeline keeps its cuts and its names. In time
/// order, without holes. `hashing`: only units whose range it accepts get a hash (the others have ""), for a
/// quick look at a few stretches while a drag goes on.
pub fn units(project: &Project, settings: &CacheSettings, hashing: Option<&dyn Fn(TimeRange) -> bool>) -> Vec<Unit> {
    let frame = project.settings.frame_rate.frame().0.max(1);
    let step = Time((settings.max_unit.0 / frame * frame).max(frame));
    let mut out = vec![];
    for segment in segments(project) {
        if segment.range.duration <= Time::ZERO { continue; }
        let cost = cost(&segment, project);
        let empty = segment.layers.is_empty();
        let step = if empty { segment.range.duration } else { step };
        let mut at = segment.range.start;
        while at < segment.range.end() {
            let end = segment.range.end().min(at + step);
            let range = TimeRange::new(at, end - at);
            let named = hashing.is_none_or(|f| f(range));
            let hash = if named { hash(&segment, range, project, settings) } else { String::new() };
            out.push(Unit { range, hash, cost, empty });
            at = end;
        }
    }
    out
}

/// The units that overlap a stretch (in to out, for "Render in to out").
pub fn overlapping(units: &[Unit], range: TimeRange) -> Vec<Unit> {
    units.iter().filter(|u| u.range.overlaps(&range)).cloned().collect()
}

/// The bar over the timeline: each unit's status, neighbours with the same status joined.
pub fn bar(units: &[Unit], rendered: &HashSet<String>, rendering: &HashSet<String>) -> Vec<BarSegment> {
    let mut out: Vec<BarSegment> = vec![];
    for u in units {
        let status = u.status(rendered, rendering);
        match out.last_mut() {
            Some(last) if last.status == status && last.range.end() == u.range.start => last.range.duration = u.range.end() - last.range.start,
            _ => out.push(BarSegment { range: u.range, status }),
        }
    }
    out
}

/// The units still to render, the most wanted first: the one under the playhead, then those ahead of it by how
/// near they are, then those behind it. Only the units `which` takes, none already rendered, each hash once.
/// `within`: only these.
pub fn queue(units: &[Unit], playhead: Time, rendered: &HashSet<String>, within: Option<TimeRange>, which: Which) -> Vec<Unit> {
    let priority = |u: &Unit| if u.range.end() > playhead { (0, (u.range.start - playhead).0.max(0)) } else { (1, (playhead - u.range.end()).0) };
    let mut ordered: Vec<&Unit> = units.iter().collect();
    ordered.sort_by_key(|u| priority(u));
    let mut seen = rendered.clone();
    ordered.into_iter()
        .filter(|u| match which {
            Which::All => !u.empty,
            Which::Effects => u.cost >= LIGHT_THRESHOLD,
            Which::Heavy => u.needs_render(),
        })
        .filter(|u| within.is_none_or(|w| u.range.overlaps(&w)))
        .filter(|u| !u.hash.is_empty() && seen.insert(u.hash.clone()))
        .cloned()
        .collect()
}

/// A cached file on the disk, for choosing which to delete.
#[derive(Clone, Debug, PartialEq)]
pub struct FileInfo {
    /// Unique among all files (its hash).
    pub id: String,
    pub bytes: u64,
    pub last_used: SystemTime,
}

/// The files to delete so the cache is at most `limit` bytes: the ones used longest ago first, never one in
/// `keep` (the open project's units) even if those alone are over the limit.
pub fn evictions(files: &[FileInfo], limit: u64, keep: &HashSet<String>) -> Vec<String> {
    let mut total: u64 = files.iter().map(|f| f.bytes).sum();
    if total <= limit { return vec![]; }
    let mut sorted: Vec<&FileInfo> = files.iter().collect();
    sorted.sort_by(|a, b| (a.last_used, &a.id).cmp(&(b.last_used, &b.id)));
    let mut out = vec![];
    for f in sorted {
        if total <= limit { break; }
        if keep.contains(&f.id) { continue; }
        out.push(f.id.clone());
        total -= f.bytes;
    }
    out
}

// MARK: How heavy

/// About how much drawing a segment takes, one plain video being 1: a guess from the kinds of work in it.
pub fn cost(segment: &Segment, project: &Project) -> f64 {
    segment.layers.iter().map(|l| {
        let clip = &project.tracks[l.track].clips[l.clip];
        clip_cost(clip, project, segment.range.start, 0) + if l.transition.is_some() { 1.0 } else { 0.0 }
    }).sum()
}

fn clip_cost(clip: &Clip, project: &Project, at: Time, depth: usize) -> f64 {
    let Some(item) = project.media_item(clip.media_id) else { return 0.0 };
    let mut c = match item.kind {
        MediaKind::Video => 1.0,
        MediaKind::Image => if animated(item) { 0.6 } else { 0.3 },
        MediaKind::Title => if clip.extra.contains_key("graphic") { 0.6 } else { 0.5 },
        MediaKind::Adjustment => 0.2,
        MediaKind::Sequence => 0.5 + nested_cost(project, item, clip.source_time(at), depth),
        MediaKind::Audio => return 0.0,
    };
    for e in &clip.effects {
        if e.get("enabled").and_then(Value::as_bool).unwrap_or(true) { c += effect_cost(e); }
    }
    if clip.stabilization.is_some() { c += 3.0; }
    if slows_media(clip) {
        c += match clip.slow_motion_quality {
            SlowMotionQuality::OpticalFlow => 6.0,
            SlowMotionQuality::FrameBlending => 1.5,
            SlowMotionQuality::FrameSampling => 0.0,
        };
    }
    if clip.reversed { c += 0.5; }
    let colour = crate::render::look::ColorAdjustment::read(&clip.color);
    if !colour.is_identity() { c += if colour.lut.is_some() { 0.8 } else { 0.4 }; }
    c += 0.5 * clip.masks.len() as f64;
    if !matches!(clip.blend_mode.as_str(), None | Some("normal")) { c += 0.3; }
    c
}

/// The layers of a compound clip's content at a time of it.
fn nested_cost(project: &Project, item: &MediaItem, t: Time, depth: usize) -> f64 {
    if depth > 8 { return 0.0; }
    let Some(seq) = project.nested_sequence(item.id) else { return 0.0 };
    seq.tracks.iter()
        .filter(|tr| tr.kind == editor_core::TrackKind::Video && !tr.hidden)
        .filter_map(|tr| tr.clips.iter().find(|c| c.start <= t && t < c.end()))
        .map(|c| clip_cost(c, project, t, depth + 1))
        .sum()
}

fn animated(item: &MediaItem) -> bool {
    item.extra.get("animation").is_some_and(|a| a.get("isAnimated").and_then(Value::as_bool).unwrap_or(true))
}

pub(crate) fn effect_cost(effect: &Value) -> f64 {
    let kind = effect.get("kind").and_then(Value::as_str).unwrap_or("");
    match kind {
        "removeBackground" => 6.0,
        // Quality 1 follows only the clip's own movement; 2 and 3 measure movement in the picture.
        "motionBlur" => match highest(effect.pointer("/parameters/quality")).unwrap_or(2.0) {
            q if q < 1.5 => 1.5,
            q if q < 2.5 => 4.0,
            _ => 8.0,
        },
        "radialBlur" | "glow" | "outlineGlow" => 1.5,
        "gaussianBlur" | "directionalBlur" | "lensDistortion" | "kaleidoscope" => 1.0,
        "chromaKey" | "glitch" | "vhs" | "rgbSplit" => 0.8,
        "filmGrain" => 0.5,
        k if editor_core::effects::effect_parameters(k).is_none() => 0.0,
        _ => 0.3,
    }
}

/// The highest value a setting reaches: its value or any keyframe's.
fn highest(a: Option<&Value>) -> Option<f64> {
    let a = a?;
    let mut best = a.get("value").and_then(Value::as_f64);
    for k in a.get("keyframes").and_then(Value::as_array).into_iter().flatten() {
        if let Some(v) = k.get("value").and_then(Value::as_f64) { best = Some(best.map_or(v, |b| b.max(v))); }
    }
    best
}

/// Plays slower than its media somewhere: where slow-motion quality makes frames up.
fn slows_media(clip: &Clip) -> bool {
    if clip.freeze { return false; }
    match &clip.speed_ramp {
        Some(ramp) if !ramp.is_empty() => ramp.iter().any(|k| k.speed < 1.0),
        _ => clip.speed < 1.0,
    }
}

// MARK: The content hash

/// The unit's name: SHA-256 of everything that decides its picture, and nothing else (`fingerprint`).
pub fn hash(segment: &Segment, range: TimeRange, project: &Project, settings: &CacheSettings) -> String {
    let digest = Sha256::digest(canonical(&fingerprint(segment, range, project, settings)).as_bytes());
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

/// What `hash` digests. Its clips' settings, effects, colour, masks, transforms, stabilisation, transitions and
/// blend modes; their keyframes near the unit; which media and which part of it; the project's size and frame
/// rate; the files' size and salt. Times count from the unit's start, so a stretch that moves keeps its name;
/// only a unit with a transition in it is tied to where it is. Clip ids, sound, names and markers are left out.
pub(crate) fn fingerprint(segment: &Segment, range: TimeRange, project: &Project, settings: &CacheSettings) -> Value {
    let rate = project.settings.frame_rate;
    let frame = rate.frame().0.max(1);
    let mut root = json!({
        "v": VERSION,
        "salt": settings.salt,
        "file": [settings.width, settings.height],
        "project": [project.settings.width, project.settings.height],
        "rate": [rate.numerator, rate.denominator],
        "length": range.duration.0,
        // Where the unit starts within a frame: frames are drawn on the timeline's frame grid.
        "phase": range.start.0.rem_euclid(frame),
    });
    if segment.layers.iter().any(|l| l.transition.is_some()) { root["at"] = json!(range.start.0); }
    root["layers"] = Value::Array(segment.layers.iter().map(|l| layer_print(l, range, project)).collect());
    root
}

fn layer_print(layer: &Layer, range: TimeRange, project: &Project) -> Value {
    let clip = &project.tracks[layer.track].clips[layer.clip];
    let item = project.media_item(clip.media_id);
    let mut out = Map::new();
    out.insert("clip".into(), clip_print(clip, item, range, project.settings.frame_rate.frame()));
    if let Some(item) = item {
        out.insert("media".into(), media_print(item));
        if item.kind == MediaKind::Sequence {
            // Its content as a whole (see the top of the file).
            if let Some(seq) = project.nested_sequence(item.id) {
                out.insert("nested".into(), serde_json::to_value(&seq.tracks).unwrap_or(Value::Null));
            }
        }
    }
    if let Some(t) = &layer.transition { out.insert("transition".into(), transition_print(t, range)); }
    Value::Object(out)
}

fn transition_print(t: &LayerTransition, range: TimeRange) -> Value {
    json!({
        "kind": serde_json::to_value(t.kind).unwrap_or(Value::Null),
        "role": if t.role == Role::Incoming { "in" } else { "out" },
        "start": (t.window.start - range.start).0,
        "end": (t.window.end() - range.start).0,
        "easing": serde_json::to_value(t.easing).unwrap_or(Value::Null),
    })
}

/// The media file as far as its picture goes: not its name.
fn media_print(item: &MediaItem) -> Value {
    let mut out = json!({
        "id": item.id, "kind": item.kind, "file": item.file_name, "duration": item.duration.0, "size": [item.width, item.height],
    });
    if let Some(r) = item.frame_rate { out["rate"] = json!([r.numerator, r.denominator]); }
    if let Some(a) = item.extra.get("animation") { out["animation"] = a.clone(); }
    out
}

/// The clip as its picture sees it over the unit.
fn clip_print(clip: &Clip, item: Option<&MediaItem>, range: TimeRange, frame: Time) -> Value {
    let Ok(Value::Object(mut out)) = serde_json::to_value(clip) else { return json!({}) };
    // Only the sound and the clip's identity, no part of the picture; and how it takes over from the clip before
    // (the played transition says that).
    for key in ["id", "volume", "muted", "audioEffects", "linkID", "linkId", "transitionIn"] { out.remove(key); }
    if let Some(Value::Object(k)) = out.get_mut("keyframes") { k.remove("volume"); }
    // Ids of effects, masks and shapes only tell them apart for editing; the stabilisation's clip id neither.
    let without_ids = |v: Option<&mut Value>| {
        if let Some(Value::Array(list)) = v {
            for e in list { if let Value::Object(e) = e { e.remove("id"); } }
        }
    };
    without_ids(out.get_mut("effects"));
    without_ids(out.get_mut("masks"));
    if let Some(Value::Object(g)) = out.get_mut("graphic") { without_ids(g.get_mut("shapes")); }
    if let Some(Value::Object(s)) = out.get_mut("stabilization") { s.remove("clipID"); s.remove("clipId"); }
    // A plain moving or still picture shows its media along a straight line from timeline to media time: only
    // that line over the unit counts, not where the clip starts or ends. Fades, titles, compound clips, moving
    // pictures and remapped clips use the clip's own start or length, so those stay, counted from the unit.
    let kind = item.map(|i| i.kind);
    let linear = !clip.is_remapped() && clip.fade_in == Time::ZERO && clip.fade_out == Time::ZERO
        && (matches!(kind, Some(MediaKind::Video | MediaKind::Adjustment))
            || (kind == Some(MediaKind::Image) && item.is_some_and(|i| !i.extra.contains_key("animation"))));
    if linear {
        for key in ["start", "duration", "sourceStart"] { out.remove(key); }
        out.insert("sourceAtUnit".into(), json!(clip.source_time(range.start).0));
    } else {
        out.insert("start".into(), json!((clip.start - range.start).0));
    }
    let out = Value::Object(out);
    // Keyframes are in media time: only those that shape the values shown over the unit (a little either side,
    // for motion blur's shutter and the frame before) count. A remapped clip keeps them all.
    if clip.is_remapped() { return out; }
    let margin = frame.scaled(clip.speed.abs().max(1.0)).0 * 2;
    let (a, b) = (clip.source_time(range.start).0, clip.source_time(range.end()).0);
    trim_keyframes(out, a.min(b) - margin, a.max(b) + margin)
}

/// Every list of keyframes in a JSON tree (an array of objects with only `time`, `value` and `easing`) cut down to
/// those inside low…high and the nearest one on each side: the values inside depend on nothing else.
pub(crate) fn trim_keyframes(node: Value, low: i64, high: i64) -> Value {
    match node {
        Value::Object(m) => Value::Object(m.into_iter().map(|(k, v)| (k, trim_keyframes(v, low, high))).collect()),
        Value::Array(list) => {
            let times: Option<Vec<i64>> = list.iter().map(|e| {
                let o = e.as_object()?;
                if !o.contains_key("value") || !o.keys().all(|k| matches!(k.as_str(), "time" | "value" | "easing")) { return None; }
                o.get("time")?.as_i64()
            }).collect();
            match times {
                Some(times) if !times.is_empty() => {
                    let before = times.iter().rposition(|&t| t < low);
                    let after = times.iter().position(|&t| t > high);
                    list.into_iter().enumerate()
                        .filter(|(i, _)| (times[*i] >= low && times[*i] <= high) || Some(*i) == before || Some(*i) == after)
                        .map(|(_, v)| v)
                        .collect()
                }
                _ => Value::Array(list.into_iter().map(|v| trim_keyframes(v, low, high)).collect()),
            }
        }
        other => other,
    }
}

/// JSON with every object's keys sorted, whatever map type serde_json was built with.
pub(crate) fn canonical(v: &Value) -> String {
    match v {
        Value::Object(m) => {
            let mut keys: Vec<&String> = m.keys().collect();
            keys.sort();
            let parts: Vec<String> = keys.iter().map(|k| format!("{}:{}", Value::String((*k).clone()), canonical(&m[*k]))).collect();
            format!("{{{}}}", parts.join(","))
        }
        Value::Array(a) => format!("[{}]", a.iter().map(canonical).collect::<Vec<_>>().join(",")),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{FrameRate, Track, TrackKind, Transition, TransitionKind};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn item(kind: MediaKind, name: &str) -> MediaItem {
        MediaItem { id: Default::default(), name: name.into(), kind, file_name: name.into(), duration: s(100.0),
                    width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() }
    }

    /// One video track: a from 0 to 12 s, b from 12 to 14 s; settings with 5 s units.
    fn project() -> (Project, CacheSettings) {
        let mut p = Project::new("Cache");
        p.settings.frame_rate = FrameRate::FPS25;
        p.tracks.retain(|t| t.kind == TrackKind::Video);
        p.tracks.truncate(1);
        let (a, b) = (item(MediaKind::Video, "a.mp4"), item(MediaKind::Video, "b.mp4"));
        p.tracks[0].clips.push(Clip::new(a.id, s(0.0), s(12.0)));
        p.tracks[0].clips.push(Clip::new(b.id, s(12.0), s(2.0)));
        p.media.extend([a, b]);
        let settings = CacheSettings { width: 960, height: 540, max_unit: s(5.0), salt: "test".into() };
        (p, settings)
    }

    fn heavy(clip: &mut Clip) {
        clip.effects.push(json!({"id": "x", "kind": "removeBackground", "enabled": true, "parameters": {}}));
    }

    #[test]
    fn file_sizes() {
        assert_eq!(file_size(3840, 2160, 1.0, 1920), (1920, 1080));
        assert_eq!(file_size(1920, 1080, 0.5, 1920), (960, 540));
        assert_eq!(file_size(1080, 1920, 1.0, 1280), (720, 1280));
        assert_eq!(file_size(1001, 1001, 1.0, 4000), (1000, 1000));
        assert_eq!(file_size(20, 20, 0.1, 1920), (16, 16));
        assert_eq!(file_size(1920, 1080, f64::NAN, 1920), (1920, 1080));
    }

    #[test]
    fn units_cut_segments_every_five_seconds() {
        let (mut p, settings) = project();
        let u = units(&p, &settings, None);
        let ranges: Vec<(f64, f64)> = u.iter().map(|u| (u.range.start.as_seconds(), u.range.end().as_seconds())).collect();
        assert_eq!(ranges, vec![(0.0, 5.0), (5.0, 10.0), (10.0, 12.0), (12.0, 14.0)]);
        assert!(u.iter().all(|u| u.cost == 1.0 && !u.needs_render() && u.hash.len() == 64));
        // A gap is one unit, however long, and empty.
        p.tracks[0].clips[1].start = s(30.0);
        let u = units(&p, &settings, None);
        assert_eq!(u.len(), 5);
        assert!(u[3].empty && u[3].range == TimeRange::new(s(12.0), s(18.0)));
        // Only the units asked about get a name.
        let first = |r: TimeRange| r.start == Time::ZERO;
        let u = units(&p, &settings, Some(&first));
        assert!(!u[0].hash.is_empty() && u[1].hash.is_empty());
    }

    #[test]
    fn names_follow_the_picture_not_the_place_or_the_sound() {
        let (mut p, settings) = project();
        let before = units(&p, &settings, None);
        // Sound and names change nothing.
        p.tracks[0].clips[0].volume = 0.3;
        p.media[0].name = "renamed".into();
        assert_eq!(units(&p, &settings, None), before);
        // Trimming a's end changes only its last unit.
        p.tracks[0].clips[0].duration = s(11.0);
        p.tracks[0].clips[1].start = s(11.0);
        let after = units(&p, &settings, None);
        assert_eq!(after[0].hash, before[0].hash);
        assert_eq!(after[1].hash, before[1].hash);
        assert_ne!(after[2].range, before[2].range);
        // b moved earlier, its picture the same: same name.
        assert_eq!(after[3].hash, before[3].hash);
        // Colour changes the name.
        p.tracks[0].clips[0].color = json!({"exposure": 1});
        assert_ne!(units(&p, &settings, None)[0].hash, before[0].hash);
        // So do the files' size and the salt.
        let (p, _) = project();
        assert_ne!(units(&p, &CacheSettings { width: 640, ..settings.clone() }, None)[0].hash, before[0].hash);
        assert_ne!(units(&p, &CacheSettings { salt: "other".into(), ..settings.clone() }, None)[0].hash, before[0].hash);
        // An effect's id doesn't.
        let (mut p1, _) = project();
        let (mut p2, _) = project();
        p2.media = p1.media.clone();
        for (c1, c2) in p1.tracks[0].clips.iter_mut().zip(p2.tracks[0].clips.iter_mut()) { c2.media_id = c1.media_id; heavy(c1); heavy(c2); }
        p2.tracks[0].clips[0].effects[0]["id"] = json!("y");
        assert_eq!(units(&p1, &settings, None)[0].hash, units(&p2, &settings, None)[0].hash);
    }

    #[test]
    fn keyframes_far_from_a_unit_dont_change_it() {
        let (mut p, settings) = project();
        p.tracks[0].clips[0].keyframes = json!({"opacity": [{"time": 0, "value": 1.0}, {"time": s(20.0).0, "value": 0.5}]});
        let before = units(&p, &settings, None);
        // A keyframe added at 11 s: the 10–12 s unit changes, 0–5 s keeps its neighbours (0 s and the next one).
        p.tracks[0].clips[0].keyframes = json!({"opacity": [{"time": 0, "value": 1.0}, {"time": s(11.0).0, "value": 0.7}, {"time": s(20.0).0, "value": 0.5}]});
        let after = units(&p, &settings, None);
        assert_ne!(after[2].hash, before[2].hash);
        // The 0–5 s unit's nearest keyframe after it changed (11 s instead of 20 s): it changes too.
        assert_ne!(after[0].hash, before[0].hash);
        // A third keyframe past the 11 s one: 0–5 s stays.
        p.tracks[0].clips[0].keyframes = json!({"opacity": [{"time": 0, "value": 1.0}, {"time": s(11.0).0, "value": 0.7}, {"time": s(15.0).0, "value": 0.2}, {"time": s(20.0).0, "value": 0.5}]});
        assert_eq!(units(&p, &settings, None)[0].hash, after[0].hash);
        let trimmed = trim_keyframes(json!({"x": [{"time": 0, "value": 1}, {"time": 5, "value": 2}, {"time": 9, "value": 3}, {"time": 20, "value": 4}],
                                            "other": [1, 2, 3]}), 4, 6);
        assert_eq!(trimmed, json!({"x": [{"time": 0, "value": 1}, {"time": 5, "value": 2}, {"time": 9, "value": 3}], "other": [1, 2, 3]}));
    }

    #[test]
    fn costs() {
        let (mut p, settings) = project();
        heavy(&mut p.tracks[0].clips[0]);
        let u = units(&p, &settings, None);
        assert_eq!(u[0].cost, 7.0);
        assert!(u[0].needs_render() && !u[3].needs_render());
        let c = &mut p.tracks[0].clips[1];
        c.effects.push(json!({"kind": "motionBlur", "enabled": true, "parameters": {"quality": {"value": 1, "keyframes": [{"time": 0, "value": 3}]}}}));
        c.effects.push(json!({"kind": "gaussianBlur", "enabled": false, "parameters": {}}));
        c.effects.push(json!({"kind": "noSuchEffect", "parameters": {}}));
        c.masks.push(json!({}));
        c.speed = 0.5;
        c.slow_motion_quality = SlowMotionQuality::OpticalFlow;
        c.blend_mode = json!("screen");
        c.color = json!({"exposure": 0.5});
        // 1 + 8 (motion blur at quality 3) + 0.5 mask + 6 optical flow + 0.3 blend + 0.4 colour.
        assert!((units(&p, &settings, None)[3].cost - 16.2).abs() < 1e-9);
        // Sound-only clips cost nothing; a transition adds one to each of its clips.
        let mut q = Project::new("A");
        let a = item(MediaKind::Audio, "a.wav");
        let ti = q.tracks.iter().position(|t| t.kind == TrackKind::Audio).unwrap();
        q.tracks[ti].clips.push(Clip::new(a.id, s(0.0), s(1.0)));
        q.media.push(a);
        assert!(units(&q, &settings, None).iter().all(|u| u.cost == 0.0));
        let (mut p, _) = project();
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        let u = units(&p, &settings, None);
        // Both clips are drawn through it, each one more: 2 × (1 + 1).
        assert!(u.iter().any(|u| u.cost == 4.0 && u.needs_render()), "{:?}", u.iter().map(|u| u.cost).collect::<Vec<_>>());
    }

    #[test]
    fn the_bar_the_queue_and_evictions() {
        let (mut p, settings) = project();
        heavy(&mut p.tracks[0].clips[0]);
        let u = units(&p, &settings, None);
        let rendered: HashSet<String> = [u[1].hash.clone()].into();
        let rendering: HashSet<String> = [u[2].hash.clone()].into();
        let b = bar(&u, &rendered, &rendering);
        assert_eq!(b.iter().map(|b| b.status).collect::<Vec<_>>(),
                   vec![RenderStatus::Unrendered, RenderStatus::Rendered, RenderStatus::Rendering, RenderStatus::None]);
        assert_eq!(bar(&u, &HashSet::new(), &HashSet::new())[0].range, TimeRange::new(s(0.0), s(12.0)));
        // From the playhead at 7 s: the unit under it first, then ahead, then behind; rendered ones left out.
        let q = queue(&u, s(7.0), &HashSet::new(), None, Which::Heavy);
        assert_eq!(q.iter().map(|u| u.range.start.as_seconds()).collect::<Vec<_>>(), vec![5.0, 10.0, 0.0]);
        assert_eq!(queue(&u, s(7.0), &rendered, None, Which::Heavy).len(), 2);
        assert_eq!(queue(&u, s(0.0), &HashSet::new(), Some(TimeRange::new(s(11.0), s(1.0))), Which::Heavy).len(), 1);
        assert_eq!(queue(&u, s(0.0), &HashSet::new(), None, Which::All).len(), 4);
        assert_eq!(overlapping(&u, TimeRange::new(s(4.0), s(2.0))).len(), 2);

        let t = |secs: u64| SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(secs);
        let files = vec![FileInfo { id: "a".into(), bytes: 50, last_used: t(3) }, FileInfo { id: "b".into(), bytes: 50, last_used: t(1) },
                         FileInfo { id: "c".into(), bytes: 50, last_used: t(2) }];
        assert!(evictions(&files, 150, &HashSet::new()).is_empty());
        assert_eq!(evictions(&files, 100, &HashSet::new()), vec!["b"]);
        assert_eq!(evictions(&files, 0, &["c".to_string()].into()), vec!["b", "a"]);
    }

    /// Yellow between plain and heavy (as Premiere's bar), and which units each kind of render takes: heavy ones
    /// while idle, heavy and yellow ones for in to out, every one with a picture for "Render all".
    #[test]
    fn yellow_units_and_what_each_render_takes() {
        let unit = |start: f64, cost: f64, empty: bool| Unit { range: TimeRange::new(s(start), s(1.0)), hash: format!("h{start}"), cost, empty };
        let u = vec![unit(0.0, 1.0, false), unit(1.0, 2.5, false), unit(2.0, 5.0, false), unit(3.0, 0.0, true)];
        let none = HashSet::new();
        let statuses: Vec<RenderStatus> = u.iter().map(|x| x.status(&none, &none)).collect();
        assert_eq!(statuses, vec![RenderStatus::None, RenderStatus::Light, RenderStatus::Unrendered, RenderStatus::None]);
        let starts = |w: Which| queue(&u, s(0.0), &none, None, w).iter().map(|x| x.range.start).collect::<Vec<_>>();
        assert_eq!(starts(Which::Heavy), vec![s(2.0)]);
        assert_eq!(starts(Which::Effects), vec![s(1.0), s(2.0)]);
        assert_eq!(starts(Which::All), vec![s(0.0), s(1.0), s(2.0)]);
        // The bar joins neighbours of one colour only.
        assert_eq!(bar(&u, &none, &none).iter().map(|b| b.status).collect::<Vec<_>>(),
                   vec![RenderStatus::None, RenderStatus::Light, RenderStatus::Unrendered, RenderStatus::None]);
    }

    #[test]
    fn canonical_json_sorts_keys() {
        assert_eq!(canonical(&json!({"b": 1, "a": [true, null, "x"], "c": {"z": 1.5, "y": 2}})), r#"{"a":[true,null,"x"],"b":1,"c":{"y":2,"z":1.5}}"#);
        let mut t = Track::new(TrackKind::Video, "V".into());
        t.hidden = true;
        let (mut p, settings) = project();
        let mut hidden = Clip::new(p.media[0].id, s(0.0), s(3.0));
        heavy(&mut hidden);
        t.clips.push(hidden);
        let before = units(&p, &settings, None);
        p.tracks.push(t);
        // A hidden track is not drawn: nothing changes.
        assert_eq!(units(&p, &settings, None), before);
    }
}
