//! Reads FCPXML (Final Cut Pro 10, LumaFusion and DaVinci Resolve write it; versions 1.8 to 1.13), as
//! Core/Sources/EditorCore/Import/FCPXMLImporter.swift does.
//!
//! FCPXML nests time: each element's `offset` is a time in its parent's own timeline, and its `start` is where
//! its own timeline begins. A `Mapping` turns a parent's time into project time as the tree is walked. The
//! primary storyline is lane 0; connected clips and storylines sit on lanes above (video) or below (sound) it,
//! which become extra tracks.

use super::builder::*;
use super::xml_tree::XmlNode;
use crate::easing::Easing;
use crate::keyframes::Keyframe;
use super::ImportError;
use crate::model::*;
use crate::time::{FrameRate, Time, TimeRange};
use std::collections::{BTreeSet, HashMap};

pub fn read(root: &XmlNode, name: &str) -> Result<ImportBuilder, ImportError> {
    if root.name != "fcpxml" { return Err(ImportError::Unreadable("not an FCPXML file".into())); }
    let mut reader = Reader::new(root);
    reader.run(name)?;
    Ok(reader.builder)
}

/// Project time of a time in some element's own timeline.
#[derive(Clone, Copy, Debug)]
struct Mapping { timeline: Time, local: Time, speed: f64 }

impl Mapping {
    fn new(timeline: Time, local: Time) -> Mapping { Mapping { timeline, local, speed: 1.0 } }
    fn at(&self, t: Time) -> Time { self.timeline + (t - self.local).scaled(1.0 / self.speed) }
}

#[derive(Clone, Copy, Debug)]
struct Context {
    map: Mapping,
    lane: i64,
    /// Inside a compound or multicam clip, only what the clip shows of its contents plays.
    window: Option<TimeRange>,
}

/// The clip last added on each lane, for turning a transition next to an empty spot into a fade.
#[derive(Clone, Copy, Debug)]
struct Added { video: bool, key: i64, index: usize }

const TIMELINE_ITEMS: [&str; 11] =
    ["asset-clip", "clip", "video", "audio", "gap", "title", "ref-clip", "sync-clip", "mc-clip", "audition", "spine"];

fn is_item(name: &str) -> bool { TIMELINE_ITEMS.contains(&name) }

fn rational(text: Option<&str>) -> Option<Time> { ImportTime::rational(text) }

/// The range from `start` to `end` (Swift's `TimeRange(start:end:)`).
fn range_to(start: Time, end: Time) -> TimeRange { TimeRange::new(start, end - start) }

fn clipped(range: TimeRange, other: Option<TimeRange>) -> TimeRange {
    let Some(other) = other else { return range };
    let s = range.start.max(other.start);
    let e = range.end().min(other.end());
    range_to(s, s.max(e))
}

/// A frame rate from a frame's length, e.g. "1001/30000s".
pub fn frame_rate(duration: Option<&str>) -> Option<FrameRate> {
    let s = duration?.trim_matches([' ', '\t']);
    if s.is_empty() { return None; }
    let s = s.strip_suffix('s').unwrap_or(s);
    let parts: Vec<i64> = s.split('/').filter(|p| !p.is_empty()).filter_map(parse_int).collect();
    let (n, d) = match parts.len() { 2 => (parts[0], parts[1]), 1 => (parts[0], 1), _ => (0, 0) };
    if n <= 0 || d <= 0 { return None; }
    fn gcd(a: i64, b: i64) -> i64 { if b == 0 { a } else { gcd(b, a % b) } }
    let g = gcd(n, d);
    ImportTime::sensible(Some(FrameRate::new(d / g, n / g)))
}

/// The keyframes of an adjustment's `amount`, at the clip's source times, straight lines between them: empty when it
/// has none, None when it changes over time in a way that can't be read (other parameters, or a keyframe that isn't
/// a number). Fades are read with the transitions.
fn animation(adj: &XmlNode, raw: &RawClip, local_start: Time, value: impl Fn(&str) -> Option<f64>) -> Option<Vec<Keyframe>> {
    let mut out: Vec<Keyframe> = vec![];
    for param in adj.children_named("param") {
        if param.attr("name") != Some("amount") { return None; }
        for child in param.children.iter().filter(|c| c.name != "fadeIn" && c.name != "fadeOut") {
            if child.name != "keyframeAnimation" { return None; }
            for k in child.children_named("keyframe") {
                let time = rational(k.attr("time"))?;
                let v = k.attr("value").and_then(&value).filter(|v| v.is_finite())?;
                let offset = if time > local_start { time - local_start } else { Time::ZERO };
                out.push(Keyframe::new(raw.source_start + offset.scaled(raw.speed), v, Easing::Linear));
            }
        }
    }
    out.sort_by_key(|k| k.time);
    let mut unique: Vec<Keyframe> = vec![];
    for k in out {
        match unique.last_mut() { Some(last) if last.time == k.time => *last = k, _ => unique.push(k) }
    }
    Some(if unique.len() > 1 { unique } else { vec![] })
}

fn decibels(text: Option<&str>) -> Option<f64> {
    let s = text?.trim_matches([' ', '\t']);
    let s = if s.to_lowercase().ends_with("db") { &s[..s.len() - 2] } else { s };
    parse_double(s)
}

fn numbers(text: &str) -> Vec<f64> { text.split(' ').filter(|p| !p.is_empty()).filter_map(parse_double).collect() }

fn color(text: Option<&str>) -> Option<Rgba> {
    let v = numbers(text.unwrap_or(""));
    if v.len() < 3 { return None; }
    Some(Rgba { red: v[0], green: v[1], blue: v[2], alpha: if v.len() > 3 { v[3] } else { 1.0 } })
}

/// A connected item's lane, kept to a sensible number of tracks.
fn lane(el: &XmlNode) -> i64 { el.attr("lane").and_then(parse_int).unwrap_or(0).clamp(-99, 99) }

/// The kind of transition a name stands for (also used for Final Cut Pro 7 XML).
pub fn transition_kind_named(raw: &str, builder: &mut ImportBuilder) -> TransitionKind {
    let name = raw.to_lowercase();
    if name.contains("black") { return TransitionKind::DipToBlack; }
    if name.contains("white") || name.contains("flash") { return TransitionKind::DipToWhite; }
    if name.contains("wipe") || name.contains("slide") || name.contains("push") {
        builder.warn("Wipes and slides were brought in as a left wipe.");
        return TransitionKind::WipeLeft;
    }
    if name.is_empty() || name.contains("dissolve") || name.contains("cross") || name.contains("fade") {
        return TransitionKind::CrossDissolve;
    }
    builder.warn(format!("The transition \u{201C}{raw}\u{201D} was brought in as a cross dissolve."));
    TransitionKind::CrossDissolve
}

/// Up to `n` characters of a text.
pub fn prefix(text: &str, n: usize) -> String { text.chars().take(n).collect() }

struct AssetInfo { key: String, video: bool, audio: bool, start: Time }

struct Reader<'a> {
    root: &'a XmlNode,
    formats: HashMap<&'a str, &'a XmlNode>,
    assets: HashMap<&'a str, &'a XmlNode>,
    effects: HashMap<&'a str, &'a XmlNode>,
    media: HashMap<&'a str, &'a XmlNode>,
    builder: ImportBuilder,
    /// The compound clips' sequences being read, so one that holds itself isn't read for ever.
    reading: std::collections::HashSet<String>,
}

impl<'a> Reader<'a> {
    fn new(root: &'a XmlNode) -> Reader<'a> {
        let mut r = Reader { root, formats: HashMap::new(), assets: HashMap::new(), effects: HashMap::new(),
                             media: HashMap::new(), builder: ImportBuilder::new(String::new(), ProjectSettings::default()),
                             reading: Default::default() };
        for resources in root.children_named("resources") {
            for res in &resources.children {
                let Some(id) = res.attr("id") else { continue };
                match res.name.as_str() {
                    "format" => { r.formats.insert(id, res); }
                    "asset" => { r.assets.insert(id, res); }
                    "effect" => { r.effects.insert(id, res); }
                    "media" => { r.media.insert(id, res); }
                    _ => {}
                }
            }
        }
        r
    }

    fn run(&mut self, fallback_name: &str) -> Result<(), ImportError> {
        let (mut projects, mut sequences) = (vec![], vec![]);
        for child in self.root.children.iter().filter(|c| c.name != "resources") {
            child.all("project", &mut projects);
            child.all("sequence", &mut sequences);
        }
        let sequence = *sequences.first().ok_or(ImportError::NoSequence)?;
        if projects.len() > 1 {
            self.builder.warn(format!("The file holds {} projects; only the first ({}) was brought in.", projects.len(),
                                      projects[0].attr("name").unwrap_or("unnamed")));
        }
        self.builder.name = projects.first().and_then(|p| p.attr("name")).unwrap_or(fallback_name).to_string();
        // The file's own size, not a default.
        let mut settings = ProjectSettings { size_chosen: true, ..ProjectSettings::default() };
        if let Some(format) = sequence.attr("format").and_then(|f| self.formats.get(f)) {
            if let Some(rate) = frame_rate(format.attr("frameDuration")) { settings.frame_rate = rate; } else {
                self.builder.warn("The timeline's frame rate isn't given; 30 frames per second was used.");
            }
            if let (Some(w), Some(h)) = (format.attr("width").and_then(parse_int), format.attr("height").and_then(parse_int)) {
                if w > 0 && h > 0 { settings.width = w; settings.height = h; }
            }
        }
        self.builder.settings = settings;
        let tc_start = rational(sequence.attr("tcStart")).unwrap_or(Time::ZERO);
        let spine = sequence.child("spine").ok_or(ImportError::NoSequence)?;
        self.walk_spine(spine, Context { map: Mapping::new(Time::ZERO, tc_start), lane: 0, window: None }, 0);
        Ok(())
    }

    // MARK: Walking

    /// A storyline: its items follow each other, transitions sit across the cuts between them.
    fn walk_spine(&mut self, spine: &'a XmlNode, ctx: Context, lane: i64) {
        let mut cursor: Option<Time> = None;
        let mut transition: Option<Transition> = None;
        let mut previous_was_clip = false;
        let mut last_added: Option<Added> = None;
        for el in &spine.children {
            if !is_item(&el.name) && el.name != "transition" {
                self.builder.warn(format!("\u{201C}{}\u{201D} items aren't supported and were left out.", el.name));
                continue;
            }
            let offset = rational(el.attr("offset")).or(cursor).unwrap_or(Time::ZERO);
            let duration = rational(el.attr("duration")).unwrap_or(Time::ZERO);
            if el.name == "transition" {
                let kind = self.transition_kind(el);
                transition = Some(transition_of(kind, duration.scaled(1.0 / ctx.map.speed)));
                continue;
            }
            let mut here = ctx;
            here.lane = lane;
            let pending = transition;
            let incoming = if previous_was_clip && el.name != "gap" { pending } else { None };
            let added = self.item(el, offset, here, incoming);
            if let Some(pending) = pending {
                if incoming.is_none() || added.is_none() {
                    // A transition from or to an empty spot: a fade from or to black.
                    match (added, last_added) {
                        (Some(a), _) if !previous_was_clip => self.set_fade(a, Some(pending.duration), None),
                        (_, Some(last)) if previous_was_clip => self.set_fade(last, None, Some(pending.duration)),
                        _ => {}
                    }
                }
            }
            transition = None;
            previous_was_clip = added.is_some();
            if added.is_some() { last_added = added; }
            cursor = Some(offset + duration);
        }
        if let (Some(t), true, Some(last)) = (transition, previous_was_clip, last_added) {
            self.set_fade(last, None, Some(t.duration));
        }
    }

    fn set_fade(&mut self, at: Added, fade_in: Option<Time>, fade_out: Option<Time>) {
        let tracks = if at.video { &mut self.builder.video } else { &mut self.builder.audio };
        let Some(clip) = tracks.get_mut(&at.key).and_then(|t| t.clips.get_mut(at.index)) else { return };
        if let Some(f) = fade_in { clip.fade_in = f; }
        if let Some(f) = fade_out { clip.fade_out = f; }
    }

    /// One element of a storyline at `offset` in its parent's time. Gives where its main clip went, if any.
    fn item(&mut self, el: &'a XmlNode, offset: Time, ctx: Context, transition: Option<Transition>) -> Option<Added> {
        let label = format!("\u{201C}{}\u{201D}", el.attr("name").unwrap_or(&el.name));
        let start = ctx.map.at(offset);
        let duration = rational(el.attr("duration")).unwrap_or(Time::ZERO).scaled(1.0 / ctx.map.speed);
        if el.attr("enabled") == Some("0") {
            self.builder.warn(format!("The disabled clip {label} was left out."));
            return None;
        }
        let added = match el.name.as_str() {
            "gap" => None,
            "asset-clip" => self.asset_clip(el, start, duration, ctx, transition, &label),
            "clip" | "video" | "audio" => self.plain_clip(el, start, duration, ctx, transition, &label),
            "title" => self.title(el, start, duration, ctx, transition),
            "ref-clip" => self.compound_clip(el, start, duration, ctx, transition, &label),
            "sync-clip" | "mc-clip" => self.container(el, start, duration, ctx, transition, &label),
            "audition" => {
                // The first clip of an audition is the one in use.
                return el.children.iter().find(|c| is_item(&c.name)).and_then(|pick| self.item(pick, offset, ctx, transition));
            }
            "spine" => {
                // A storyline of its own, connected to its parent.
                let first = el.children.iter().find(|c| is_item(&c.name));
                let local = rational(first.and_then(|f| f.attr("offset"))).unwrap_or(Time::ZERO);
                let lane = ctx.lane + lane(el);
                let map = Mapping { timeline: start, local, speed: ctx.map.speed };
                self.walk_spine(el, Context { map, lane, window: ctx.window }, lane);
                return None;
            }
            _ => return None,
        };
        // Connected clips, storylines and markers hang off this element, in its own time.
        let local_start = rational(el.attr("start")).unwrap_or_else(|| self.default_start(el));
        let inner = Mapping::new(start, local_start);
        for child in &el.children {
            if is_item(&child.name) && child.attr("lane").is_some() {
                let mut c = Context { map: inner, lane: ctx.lane + lane(child), window: ctx.window };
                if child.name == "spine" { c.lane = ctx.lane; }
                self.item(child, rational(child.attr("offset")).unwrap_or(Time::ZERO), c, None);
            } else if child.name == "marker" || child.name == "chapter-marker" {
                let Some(at) = rational(child.attr("start")) else { continue };
                let time = inner.at(at);
                if time < start || time >= start + duration.max(Time(1)) { continue; }
                let color = if child.name == "chapter-marker" { MarkerColor::Orange }
                    else if child.attr("completed") == Some("0") { MarkerColor::Red }
                    else if child.attr("completed") == Some("1") { MarkerColor::Green } else { MarkerColor::Blue };
                self.builder.markers.push(MarkerDraft { time, name: child.attr("value").unwrap_or("").into(), color });
            }
        }
        added
    }

    fn default_start(&self, el: &XmlNode) -> Time {
        if el.name == "asset-clip" {
            if let Some(asset) = el.attr("ref").and_then(|r| self.assets.get(r)) {
                return rational(asset.attr("start")).unwrap_or(Time::ZERO);
            }
        }
        Time::ZERO
    }

    // MARK: Clips

    /// The media for an asset, added once.
    fn asset_media(&mut self, id: &str) -> Option<AssetInfo> {
        let asset = *self.assets.get(id)?;
        let key = format!("asset:{id}");
        let rep = asset.children_named("media-rep").find(|r| r.attr("kind") == Some("original-media"))
            .or_else(|| asset.child("media-rep"));
        let path = rep.and_then(|r| r.attr("src")).or_else(|| asset.attr("src")).unwrap_or("").to_string();
        let duration = rational(asset.attr("duration"));
        let has_video = asset.attr("hasVideo") == Some("1");
        let has_audio = asset.attr("hasAudio") == Some("1");
        let image = looks_like_image(&path) || (has_video && duration.unwrap_or(Time::ZERO) == Time::ZERO);
        if !self.builder.has_media(&key) {
            let name = asset.attr("name").map(str::to_string).unwrap_or_else(|| last_path_component(&path).to_string());
            let mut d = MediaDraft::new(key.clone(), name, path.clone());
            d.kind = if image { Some(MediaKind::Image) } else if has_video { Some(MediaKind::Video) }
                else if has_audio { Some(MediaKind::Audio) } else { None };
            d.duration = if image { None } else { duration.filter(|d| *d > Time::ZERO) };
            d.has_audio = Some(has_audio);
            if let Some(format) = asset.attr("format").and_then(|f| self.formats.get(f)) {
                d.width = format.attr("width").and_then(parse_int).unwrap_or(0);
                d.height = format.attr("height").and_then(parse_int).unwrap_or(0);
                if !image { d.frame_rate = frame_rate(format.attr("frameDuration")); }
            }
            self.builder.add_media(d);
        }
        Some(AssetInfo { key, video: has_video || image || !has_audio, audio: has_audio,
                         start: rational(asset.attr("start")).unwrap_or(Time::ZERO) })
    }

    fn asset_clip(&mut self, el: &'a XmlNode, start: Time, duration: Time, ctx: Context, transition: Option<Transition>,
                  label: &str) -> Option<Added> {
        let Some(a) = el.attr("ref").and_then(|r| self.asset_media(r)) else {
            self.builder.warn(format!("The clip {label} points at media the file doesn't describe; it was left out."));
            return None;
        };
        let local_start = rational(el.attr("start")).unwrap_or(a.start);
        let enable = el.attr("srcEnable").unwrap_or("all");
        let (source, speed, reversed) = self.timing(el, local_start, duration, label);
        let mut raw = RawClip::new(Some(a.key.clone()), None, label.into(), start, duration);
        raw.source_start = source - a.start;
        raw.speed = speed;
        raw.reversed = reversed;
        raw.transition_in = transition;
        self.adjustments(el, &mut raw, label, local_start);
        let as_video = a.video && enable != "audio";
        if as_video { raw.muted = raw.muted || enable == "video" || !a.audio; }
        self.add(raw, as_video, ctx)
    }

    /// `clip` (a clip holding `video` and `audio` pieces), or a bare `video` or `audio` element.
    fn plain_clip(&mut self, el: &'a XmlNode, start: Time, duration: Time, ctx: Context, transition: Option<Transition>,
                  label: &str) -> Option<Added> {
        let piece = if el.name == "clip" { el.child("video").or_else(|| el.child("audio")) } else { Some(el) };
        let Some((piece, reference)) = piece.and_then(|p| p.attr("ref").map(|r| (p, r))) else {
            self.builder.warn(format!("The clip {label} holds nothing that could be brought in; it was left out."));
            return None;
        };
        let Some(a) = self.asset_media(reference) else {
            if self.effects.contains_key(reference) {
                self.builder.warn(format!("The generator {label} (a built-in background or shape) isn't supported and was left out."));
            } else {
                self.builder.warn(format!("The clip {label} points at media the file doesn't describe; it was left out."));
            }
            return None;
        };
        let local_start = rational(el.attr("start")).unwrap_or(if el.name == "clip" { Time::ZERO } else { a.start });
        let (timed, speed, reversed) = self.timing(el, local_start, duration, label);
        let mut source = timed;
        if el.name == "clip" {
            // The piece's own `offset` is where it sits in the clip's time; its `start` where it starts in the file.
            let piece_offset = rational(piece.attr("offset")).unwrap_or(Time::ZERO);
            let piece_start = rational(piece.attr("start")).or_else(|| rational(piece.attr("offset"))).unwrap_or(a.start);
            source = piece_start + (timed - piece_offset);
        }
        let mut raw = RawClip::new(Some(a.key.clone()), None, label.into(), start, duration);
        raw.source_start = source - a.start;
        raw.speed = speed;
        raw.reversed = reversed;
        raw.transition_in = transition;
        self.adjustments(el, &mut raw, label, local_start);
        if el.name == "clip" {
            for p in el.children.iter().filter(|p| p.name == "video" || p.name == "audio") { self.adjustments(p, &mut raw, label, local_start); }
        }
        let is_video = (el.name == "video" || (el.name == "clip" && el.child("video").is_some())) && a.video;
        if is_video { raw.muted = raw.muted || !a.audio || el.attr("srcEnable") == Some("video"); }
        self.add(raw, is_video, ctx)
    }

    fn add(&mut self, mut raw: RawClip, video: bool, ctx: Context) -> Option<Added> {
        if let Some(window) = ctx.window {
            // Only the part a compound clip shows.
            let end = (raw.start + raw.duration).min(window.end());
            if raw.start < window.start {
                raw.source_start += (window.start - raw.start).scaled(raw.speed);
                raw.start = window.start;
                raw.transition_in = None;
            }
            raw.duration = end - raw.start;
            if raw.duration <= Time::ZERO { return None; }
        }
        if video {
            self.builder.add_video(raw, ctx.lane);
            return Some(Added { video: true, key: ctx.lane, index: self.builder.video[&ctx.lane].clips.len() - 1 });
        }
        // Sound: the primary storyline's on A1, then each lane below it; lanes above after those.
        let key = if ctx.lane <= 0 { -ctx.lane } else { 100 + ctx.lane };
        self.builder.add_audio(raw, key);
        Some(Added { video: false, key, index: self.builder.audio[&key].clips.len() - 1 })
    }

    /// Where in its file a clip starts and how fast it plays, from its `timeMap` (speed changes) if it has one.
    /// Where a clip starts in its file, its speed, and whether it plays backwards (a time map going down).
    fn timing(&mut self, el: &XmlNode, local_start: Time, duration: Time, label: &str) -> (Time, f64, bool) {
        let Some(map) = el.child("timeMap") else { return (local_start, 1.0, false) };
        let mut points: Vec<(Time, Time)> = map.children_named("timept")
            .filter_map(|p| Some((rational(p.attr("time"))?, rational(p.attr("value"))?))).collect();
        points.sort_by_key(|p| p.0);
        if points.len() < 2 { return (points.first().map_or(local_start, |p| p.1), 1.0, false); }
        let value = |t: Time| -> Time {
            let mut i = 0;
            while i < points.len() - 2 && points[i + 1].0 <= t { i += 1; }
            let ((t0, v0), (t1, v1)) = (points[i], points[i + 1]);
            if t1 <= t0 { return v0; }
            let step = (t - t0).0 as f64 * (v1 - v0).0 as f64 / (t1 - t0).0 as f64;
            if !step.is_finite() || step.abs() >= ImportTime::LIMIT * Time::PER_SECOND as f64 { return v0; }
            v0 + Time(step.round() as i64)
        };
        let (a, b) = (value(local_start), value(local_start + duration));
        let speed = if duration > Time::ZERO { (b - a).0 as f64 / duration.0 as f64 } else { 1.0 };
        let mut slopes = BTreeSet::new();
        for (p, q) in points.iter().zip(points.iter().skip(1)) {
            if q.0 > p.0 && q.0 > local_start && p.0 < local_start + duration {
                let slope = (q.1 - p.1).0 as f64 / (q.0 - p.0).0 as f64;
                if slope.is_finite() && slope.abs() < 1e6 { slopes.insert((slope * 1000.0).round() as i64); }
            }
        }
        if slopes.len() > 1 { self.builder.warn(format!("The speed ramp on {label} was brought in as one steady speed.")); }
        (if speed < 0.0 { b } else { a }, ImportTime::speed(speed), speed < 0.0)
    }

    /// Volume, opacity and position, where simple; anything else is named in a warning.
    /// Volume, opacity and position, where simple; anything else is named in a warning. `local_start` is the clip's
    /// own time at its start, which keyframe times count from.
    fn adjustments(&mut self, el: &XmlNode, raw: &mut RawClip, label: &str, local_start: Time) {
        for adj in &el.children {
            match adj.name.as_str() {
                "adjust-volume" => {
                    if let Some(db) = decibels(adj.attr("amount")) { raw.volume *= 10f64.powf(db / 20.0); }
                    match animation(adj, raw, local_start, |v| decibels(Some(v)).map(|db| 10f64.powf(db / 20.0))) {
                        Some(list) => raw.volume_keyframes = list,
                        None => self.builder.warn(format!("Volume changes over time on {label} weren't brought in.")),
                    }
                }
                "adjust-blend" => {
                    if let Some(a) = adj.attr("amount").and_then(parse_double) { raw.opacity = a; }
                    if adj.attr("mode").is_some() && adj.attr("mode") != Some("0") {
                        self.builder.warn(format!("The blend mode on {label} wasn't brought in."));
                    }
                    match animation(adj, raw, local_start, parse_double) {
                        Some(list) => raw.opacity_keyframes = list,
                        None => self.builder.warn(format!("Opacity changes over time on {label} weren't brought in.")),
                    }
                }
                "adjust-transform" => {
                    // FCPXML positions are in hundredths of the frame's height, y up; turns are anticlockwise.
                    let w = self.builder.settings.width.max(1) as f64;
                    let h = self.builder.settings.height.max(1) as f64;
                    let pos = numbers(adj.attr("position").unwrap_or("0 0"));
                    if pos.len() == 2 { raw.transform.x = pos[0] / 100.0 * h / w; raw.transform.y = -pos[1] / 100.0; }
                    let scale = numbers(adj.attr("scale").unwrap_or("1 1"));
                    if scale.len() == 2 {
                        raw.transform.scale = (scale[0] + scale[1]) / 2.0;
                        if (scale[0] - scale[1]).abs() > 0.001 {
                            self.builder.warn(format!("{label} is stretched unevenly in the original; it keeps its shape here."));
                        }
                    }
                    if let Some(r) = adj.attr("rotation").and_then(parse_double) { raw.transform.rotation = -r; }
                    if adj.child("param").is_some() { self.builder.warn(format!("Movement over time on {label} wasn't brought in.")); }
                }
                "adjust-crop" | "adjust-corners" | "adjust-stabilization" | "adjust-rollingShutter" | "adjust-360-transform"
                | "adjust-colorConform" | "adjust-reorient" | "adjust-orientation" | "adjust-cinematic" | "adjust-panner"
                | "adjust-EQ" | "adjust-matchEQ" | "adjust-noiseReduction" | "adjust-humReduction" | "adjust-loudness"
                | "adjust-voiceIsolation" => {
                    let what = &adj.name["adjust-".len()..];
                    self.builder.warn(format!("The {what} setting on {label} wasn't brought in."));
                }
                "filter-video" | "filter-audio" => {
                    self.builder.warn(format!("The effect \u{201C}{}\u{201D} on {label} wasn't brought in.",
                                              adj.attr("name").unwrap_or("effect")));
                }
                _ => {}
            }
        }
    }

    // MARK: Titles, transitions, compound clips

    fn title(&mut self, el: &XmlNode, start: Time, duration: Time, ctx: Context, transition: Option<Transition>) -> Option<Added> {
        let mut defs = vec![];
        el.all("text-style-def", &mut defs);
        // In document order; a later definition of the same id wins, as in a dictionary.
        let mut styles: Vec<(&str, &XmlNode)> = vec![];
        for def in defs {
            if let (Some(id), Some(style)) = (def.attr("id"), def.child("text-style")) {
                match styles.iter_mut().find(|(k, _)| *k == id) { Some(e) => e.1 = style, None => styles.push((id, style)) }
            }
        }
        let style_of = |id: &str| styles.iter().find(|(k, _)| *k == id).map(|(_, s)| *s);
        let mut lines: Vec<String> = vec![];
        let mut used: Option<&XmlNode> = None;
        for text in el.children_named("text") {
            let mut line = String::new();
            for piece in text.children_named("text-style") {
                line.push_str(&piece.text);
                if used.is_none() { used = piece.attr("ref").and_then(style_of); }
            }
            // Bare words outside any `text-style`.
            if text.children.is_empty() { line.push_str(text.text.trim()); }
            lines.push(line);
        }
        let mut content = TitleDraft::new(lines.join("\n"));
        if content.text.is_empty() { content.text = el.attr("name").unwrap_or("Title").into(); }
        // With no style used, Swift takes any one of them (a dictionary's first); here the first defined.
        if let Some(style) = used.or_else(|| styles.first().map(|s| s.1)) {
            if let Some(font) = style.attr("font") {
                let face = style.attr("fontFace").map(str::to_string)
                    .unwrap_or_else(|| if style.attr("bold") == Some("1") { "Bold".into() } else { "Regular".into() })
                    .replace(' ', "");
                content.font_name = font.replace(' ', "") + &if face == "Regular" { String::new() } else { format!("-{face}") };
            }
            // Final Cut's title sizes are points on a 1080-high frame.
            if let Some(size) = style.attr("fontSize").and_then(parse_double) { content.size = size / 1080.0; }
            if let Some(c) = color(style.attr("fontColor")) { content.color = c; }
            content.alignment = match style.attr("alignment") { Some("left") => "leading", Some("right") => "trailing", _ => "center" };
        }
        if el.children_named("param").next().is_some() {
            self.builder.warn("Titles keep their words, font, size, colour and alignment; their position and animation weren't brought in.");
        }
        let name = format!("the title \u{201C}{}\u{201D}", prefix(&content.text, 30));
        let mut raw = RawClip::new(None, Some(content), name.clone(), start, duration);
        raw.transition_in = transition;
        self.adjustments(el, &mut raw, &name, rational(el.attr("start")).unwrap_or(Time::ZERO));
        self.add(raw, true, ctx)
    }

    fn transition_kind(&mut self, el: &XmlNode) -> TransitionKind {
        let filter = el.child("filter-video");
        let name = el.attr("name").or_else(|| filter.and_then(|f| f.attr("name")))
            .or_else(|| filter.and_then(|f| f.attr("ref")).and_then(|r| self.effects.get(r)).and_then(|e| e.attr("name")))
            .unwrap_or("").to_lowercase();
        transition_kind_named(&name, &mut self.builder)
    }

    /// A compound clip: its sequence read once into a nested sequence of its own, and a clip of it here.
    fn compound_clip(&mut self, el: &'a XmlNode, start: Time, duration: Time, ctx: Context, transition: Option<Transition>,
                     label: &str) -> Option<Added> {
        let found = el.attr("ref").and_then(|r| self.media.get(r).map(|m| (r, *m)))
            .and_then(|(r, m)| m.child("sequence").and_then(|seq| seq.child("spine").map(|spine| (r, m, seq, spine))));
        let Some((reference, resource, seq, spine)) = found else {
            self.builder.warn(format!("The compound clip {label} is missing its contents; it was left out."));
            return None;
        };
        let key = format!("sequence:{reference}");
        // A compound clip's own timeline starts at its sequence's start timecode.
        let tc = rational(seq.attr("tcStart")).unwrap_or(Time::ZERO);
        if !self.builder.has_media(&key) {
            if self.reading.contains(&key) {
                self.builder.warn(format!("The compound clip {label} holds itself; it was left out."));
                return None;
            }
            self.reading.insert(key.clone());
            let outer_video = std::mem::take(&mut self.builder.video);
            let outer_audio = std::mem::take(&mut self.builder.audio);
            let outer_markers = std::mem::take(&mut self.builder.markers);
            self.walk_spine(spine, Context { map: Mapping::new(Time::ZERO, tc), lane: 0, window: None }, 0);
            let name = resource.attr("name").filter(|n| !n.is_empty()).unwrap_or("Compound clip").to_string();
            let has_video = self.builder.video.values().any(|t| !t.clips.is_empty());
            let has_audio = self.builder.audio.values().any(|t| !t.clips.is_empty())
                || self.builder.video.values().any(|t| t.clips.iter().any(|c| {
                    !c.muted && c.media.as_ref().and_then(|m| self.builder.media_for(m)).and_then(|d| d.has_audio) == Some(true)
                }));
            let video = std::mem::replace(&mut self.builder.video, outer_video);
            let audio = std::mem::replace(&mut self.builder.audio, outer_audio);
            self.builder.markers = outer_markers;
            self.builder.sequences.push(SequenceDraft { key: key.clone(), name: name.clone(), video, audio });
            self.reading.remove(&key);
            let mut d = MediaDraft::new(key.clone(), name, String::new());
            d.kind = Some(MediaKind::Sequence);
            d.duration = rational(seq.attr("duration"));
            d.width = self.builder.settings.width;
            d.height = self.builder.settings.height;
            d.frame_rate = Some(self.builder.settings.frame_rate);
            d.has_audio = Some(has_audio);
            d.has_video = Some(has_video);
            self.builder.add_media(d);
        }
        let draft = self.builder.media_for(&key);
        let has_video = draft.and_then(|d| d.has_video).unwrap_or(true);
        let has_audio = draft.and_then(|d| d.has_audio).unwrap_or(false);
        let local_start = rational(el.attr("start")).unwrap_or(tc);
        let enable = el.attr("srcEnable").unwrap_or("all");
        let (source, speed, reversed) = self.timing(el, local_start, duration, label);
        let mut raw = RawClip::new(Some(key), None, label.into(), start, duration);
        raw.source_start = source - tc;
        raw.speed = speed;
        raw.reversed = reversed;
        raw.transition_in = transition;
        self.adjustments(el, &mut raw, label, local_start);
        let as_video = has_video && enable != "audio";
        if as_video { raw.muted = raw.muted || enable == "video" || !has_audio; }
        self.add(raw, as_video, ctx)
    }

    /// Synchronised and multicam clips: their contents are laid out on the timeline in their place.
    fn container(&mut self, el: &'a XmlNode, start: Time, duration: Time, ctx: Context, transition: Option<Transition>,
                 label: &str) -> Option<Added> {
        let local_start = rational(el.attr("start")).unwrap_or(Time::ZERO);
        if el.child("timeMap").is_some() { self.builder.warn(format!("The speed change on {label} wasn't brought in.")); }
        let window = clipped(TimeRange::new(start, duration), ctx.window);
        let mut inner = Context { map: Mapping::new(start, local_start), lane: ctx.lane, window: Some(window) };
        match el.name.as_str() {
            "sync-clip" => {
                if let Some(spine) = el.child("spine") {
                    let first = spine.children.iter().find(|c| is_item(&c.name));
                    let first_offset = rational(first.and_then(|f| f.attr("offset")));
                    let offset = rational(spine.attr("offset")).or(first_offset).unwrap_or(local_start);
                    inner.map = Mapping::new(inner.map.at(offset), first_offset.unwrap_or(offset));
                    self.walk_spine(spine, inner, ctx.lane);
                }
            }
            _ => {
                // mc-clip
                let Some(multicam) = el.attr("ref").and_then(|r| self.media.get(r)).and_then(|m| m.child("multicam")) else {
                    self.builder.warn(format!("The multicam clip {label} is missing its angles; it was left out."));
                    return None;
                };
                let sources: Vec<&XmlNode> = el.children_named("mc-source").collect();
                let pick = |modes: [&str; 2]| sources.iter().find(|s| s.attr("srcEnable").is_some_and(|e| modes.contains(&e)))
                    .and_then(|s| s.attr("angleID"));
                let video_angle = pick(["video", "all"]);
                let audio_angle = pick(["audio", "all"]);
                let found = video_angle.or(audio_angle)
                    .and_then(|id| multicam.children_named("mc-angle").find(|a| a.attr("angleID") == Some(id)).map(|a| (id, a)));
                let Some((angle_id, angle)) = found else {
                    self.builder.warn(format!("The multicam clip {label} has no angle chosen; it was left out."));
                    return None;
                };
                inner.map.local = local_start;
                if rational(el.attr("start")).is_none() { inner.map.local = rational(multicam.attr("tcStart")).unwrap_or(Time::ZERO); }
                self.walk_spine(angle, inner, ctx.lane);
                if audio_angle.is_some() && audio_angle != Some(angle_id) {
                    self.builder.warn(format!("The multicam clip {label} uses the sound of another angle; the shown angle's own sound was used."));
                }
                self.builder.warn("Multicam clips were brought in as the angle in use.");
            }
        }
        if transition.is_some() { self.builder.warn(format!("A transition into {label} wasn't brought in.")); }
        None
    }
}

fn transition_of(kind: TransitionKind, duration: Time) -> Transition { transition(kind, duration) }
