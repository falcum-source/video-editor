//! The Rust rules must do exactly what the Swift ones do. This sends the same random edits to both, one at a time,
//! and after each one compares the two projects (ids aside, as each side makes its own) and the undo state.
//!
//! The Swift side is the helper program built from Core/: `cd Core && swift build --product EditorService`. Its
//! path comes from SWIFT_EDITOR_SERVICE, else Core/.build/debug/EditorService. Without it the test says so and
//! passes, unless REQUIRE_SWIFT is set (as on GitHub).

use editor_core::session::Session;
use editor_core::*;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

struct Swift { _child: Child, input: ChildStdin, output: BufReader<ChildStdout> }

impl Swift {
    fn start() -> Option<Swift> {
        let path = std::env::var("SWIFT_EDITOR_SERVICE").map(PathBuf::from).unwrap_or_else(|_| {
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/.build/debug/EditorService")
        });
        if !path.exists() {
            assert!(std::env::var("REQUIRE_SWIFT").is_err(), "no Swift helper at {}", path.display());
            eprintln!("Skipped: no Swift helper at {} (cd Core && swift build --product EditorService)", path.display());
            return None;
        }
        let mut child = Command::new(path).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().ok()?;
        let input = child.stdin.take()?;
        let output = BufReader::new(child.stdout.take()?);
        Some(Swift { _child: child, input, output })
    }

    fn send(&mut self, request: &Value) -> Value {
        writeln!(self.input, "{request}").unwrap();
        self.input.flush().unwrap();
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }
}

/// A small random number maker, so a failing run can be repeated from its seed.
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: usize) -> usize { if n == 0 { 0 } else { (self.next() % n as u64) as usize } }
    fn chance(&mut self, percent: u64) -> bool { self.next() % 100 < percent }
    fn time(&mut self, max_seconds: i64) -> i64 { (self.next() % (max_seconds * Time::PER_SECOND) as u64) as i64 }
    fn unit(&mut self) -> f64 { (self.next() % 10_000) as f64 / 10_000.0 }
    /// A time either way of zero, for offsets.
    fn offset(&mut self, max_seconds: i64) -> i64 { self.time(max_seconds) - self.time(max_seconds) }
    fn pick<T: Copy>(&mut self, items: &[T]) -> T { items[self.below(items.len())] }
}

/// A random easing: the named ones, and custom curves with handles in and out of range.
fn easing(rng: &mut Rng) -> Value {
    match rng.below(7) {
        0 => json!("linear"),
        1 => json!("hold"),
        2 => json!("easeIn"),
        3 => json!("easeOut"),
        4 => json!("easeInOut"),
        _ => json!({"cubicBezier": {"x1": rng.unit() * 1.4 - 0.2, "y1": rng.unit() * 3.0 - 1.2,
                                    "x2": rng.unit() * 1.4 - 0.2, "y2": rng.unit() * 3.0 - 1.2}}),
    }
}

/// Random speed ramp keys at clip times (some before the clip or past its end, some too close to count apart).
fn speed_keys(rng: &mut Rng) -> Value {
    let s = Time::PER_SECOND;
    let count = rng.below(5);
    let keys: Vec<Value> = (0..count).map(|_| {
        let time = if rng.chance(15) { rng.time(1) / 50 } else { rng.time(12) - s };
        let speed = rng.pick(&[0.01, 0.05, 0.2, 0.33, 0.5, 1.0, 1.7, 2.0, 4.0, 8.0, 20.0, 40.0]);
        json!({"time": time, "speed": speed, "easing": easing(rng)})
    }).collect();
    json!(keys)
}

/// What an edit points at, by position, so that each side can find its own ids.
#[derive(Clone, Copy, Debug)]
enum Target {
    Clip(usize), Track(usize), VideoTrack(usize), AudioTrack(usize), Media(usize), Marker(usize), Sequence(usize),
    /// Several clips (for `nest`) or media files (for `createMulticam`): the ones whose bit is set, by position.
    Clips(u32), Medias(u32),
    /// Compound clips, multicam clips and nested sequences' media items only, so that the edits made for them
    /// meet them often enough.
    Compound(usize), Multicam(usize), SequenceMedia(usize), MulticamMedia(usize),
    /// The Project panel: bins, smart bins, subclips, and items (media items, then subclips); several items by bit.
    Bin(usize), SmartBin(usize), Subclip(usize), Item(usize), Items(u32),
    /// Graphic clips, and the first shape of one.
    Graphic(usize), ShapeOf(usize),
}

fn resolve(project: &Project, target: Target) -> Value {
    let clips: Vec<&Clip> = project.tracks.iter().flat_map(|t| &t.clips).collect();
    let id = match target {
        Target::Clip(i) => clips.get(i % clips.len().max(1)).map(|c| c.id),
        Target::Track(i) => project.tracks.get(i % project.tracks.len().max(1)).map(|t| t.id),
        Target::VideoTrack(i) | Target::AudioTrack(i) => {
            let kind = if matches!(target, Target::VideoTrack(_)) { TrackKind::Video } else { TrackKind::Audio };
            let of_kind: Vec<&Track> = project.tracks.iter().filter(|t| t.kind == kind).collect();
            // A nested sequence may have no track of a kind.
            of_kind.get(i % of_kind.len().max(1)).map(|t| t.id)
        }
        Target::Media(i) => project.media.get(i % project.media.len().max(1)).map(|m| m.id),
        Target::Marker(i) => project.markers.get(i % project.markers.len().max(1)).map(|m| m.id),
        Target::Compound(i) | Target::Multicam(i) => {
            let multicam = matches!(target, Target::Multicam(_));
            let wanted: Vec<&&Clip> = clips.iter()
                .filter(|c| project.is_compound_clip(c))
                .filter(|c| !multicam || project.nested_sequence(c.media_id).is_some_and(|s| s.multicam.is_some()))
                .collect();
            wanted.get(i % wanted.len().max(1)).map(|c| c.id)
        }
        Target::SequenceMedia(i) | Target::MulticamMedia(i) => {
            let multicam = matches!(target, Target::MulticamMedia(_));
            let items: Vec<&MediaItem> = project.media.iter().filter(|m| m.kind == MediaKind::Sequence)
                .filter(|m| !multicam || project.nested_sequence(m.id).is_some_and(|s| s.multicam.is_some())).collect();
            items.get(i % items.len().max(1)).map(|m| m.id)
        }
        Target::Sequence(i) => project.nested.get(i % project.nested.len().max(1)).map(|s| s.id),
        Target::Bin(i) => { let p = project.panel(); p.bins.get(i % p.bins.len().max(1)).map(|b| b.id) }
        Target::SmartBin(i) => { let p = project.panel(); p.smart_bins.get(i % p.smart_bins.len().max(1)).map(|b| b.id) }
        Target::Subclip(i) => { let p = project.panel(); p.subclips.get(i % p.subclips.len().max(1)).map(|b| b.id) }
        Target::Item(i) => {
            let items: Vec<Id> = project.media.iter().map(|m| m.id).chain(project.panel().subclips.iter().map(|s| s.id)).collect();
            items.get(i % items.len().max(1)).copied()
        }
        Target::Items(bits) => {
            let items: Vec<Id> = project.media.iter().map(|m| m.id).chain(project.panel().subclips.iter().map(|s| s.id))
                .chain(project.panel().bins.iter().map(|b| b.id)).collect();
            return json!(items.iter().enumerate().filter(|(i, _)| bits & (1 << (i % 32)) != 0).map(|(_, id)| id).collect::<Vec<_>>());
        }
        Target::Graphic(i) | Target::ShapeOf(i) => {
            let graphics: Vec<&&Clip> = clips.iter().filter(|c| c.graphic.is_some()).collect();
            let clip = graphics.get(i % graphics.len().max(1));
            if matches!(target, Target::Graphic(_)) { clip.map(|c| c.id) }
            else { clip.and_then(|c| c.graphic.as_ref()?.shapes.first().map(|s| s.id)) }
        }
        Target::Clips(bits) => {
            return json!(clips.iter().enumerate().filter(|(i, _)| bits & (1 << (i % 32)) != 0).map(|(_, c)| c.id).collect::<Vec<_>>());
        }
        Target::Medias(bits) => {
            return json!(project.media.iter().enumerate().filter(|(i, _)| bits & (1 << (i % 32)) != 0).map(|(_, m)| m.id).collect::<Vec<_>>());
        }
    };
    // A request for something that isn't there still goes to both sides: they must both refuse it.
    json!(id.unwrap_or_else(|| Id::parse("00000000-0000-0000-0000-000000000000").unwrap()))
}

/// Ids replaced by their order of first appearance, so two projects made apart can be compared.
fn canonical(value: &Value, ids: &mut HashMap<String, usize>) -> Value {
    match value {
        Value::String(s) if Id::parse(s).is_some() && s.len() == 36 => {
            let n = ids.len();
            json!(format!("#{}", ids.entry(s.to_uppercase()).or_insert(n)))
        }
        Value::Object(map) => {
            let mut out = Map::new();
            for (k, v) in map { out.insert(k.clone(), canonical(v, ids)); }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(items.iter().map(|v| canonical(v, ids)).collect()),
        // Swift's JSON on Linux writes fractions with 15 digits: compare to 12, which is far below anything visible.
        Value::Number(n) => {
            let f = n.as_f64().unwrap();
            // A value that rounds to a whole number (Swift writes 3.9999999999999996 as 4) is that number.
            let short = format!("{f:.12e}");
            let rounded: f64 = short.parse().unwrap();
            if f.fract() == 0.0 || rounded.fract() == 0.0 { json!(rounded) } else { json!(short) }
        }
        other => other.clone(),
    }
}

fn comparable(project: &Project) -> Value {
    let mut ids = HashMap::new();
    let mut v = canonical(&serde_json::to_value(project).unwrap(), &mut ids);
    v.as_object_mut().unwrap().remove("id");
    v
}

fn media(rate: Option<(i64, i64)>) -> Value {
    let s = Time::PER_SECOND;
    let fr = |r: Option<(i64, i64)>| r.map(|(n, d)| json!({"numerator": n, "denominator": d}));
    json!([
        {"id": Id::new(), "name": "a.mp4", "kind": "video", "fileName": "a.mp4", "duration": 10 * s + 12345,
         "width": 1280, "height": 720, "hasAudio": true, "frameRate": fr(rate)},
        {"id": Id::new(), "name": "b.mov", "kind": "video", "fileName": "b.mov", "duration": 6 * s,
         "width": 1920, "height": 1080, "hasAudio": false},
        {"id": Id::new(), "name": "c.m4a", "kind": "audio", "fileName": "c.m4a", "duration": 7 * s + s / 3,
         "width": 0, "height": 0, "hasAudio": true},
        {"id": Id::new(), "name": "d.png", "kind": "image", "fileName": "d.png", "duration": 0,
         "width": 800, "height": 600, "hasAudio": false},
    ])
}

/// A random request, with its targets still to be resolved on each side.
fn random_request(rng: &mut Rng, dragging: bool) -> (Value, Vec<(&'static str, Target)>) {
    let s = Time::PER_SECOND;
    let clip = Target::Clip(rng.below(50));
    let modes = ["nearestFree", "ripple", "overwrite"];
    if dragging {
        // Inside a drag: what the app sends while a finger or the mouse moves.
        return match rng.below(9) {
            0 => (json!({"op": "trimStart", "time": rng.time(30)}), vec![("clipID", clip)]),
            1 => (json!({"op": "trimEnd", "time": rng.time(30), "ripple": rng.chance(30)}), vec![("clipID", clip)]),
            2 | 3 => (json!({"op": "endDrag", "name": "Drag"}), vec![]),
            4 => (json!({"op": "roll", "time": rng.time(30)}), vec![("clipID", clip)]),
            5 => (json!({"op": "slip", "sourceStart": rng.time(10)}), vec![("clipID", clip)]),
            6 => (json!({"op": "slide", "start": rng.time(30)}), vec![("clipID", clip)]),
            7 => (json!({"op": if rng.chance(50) { "rippleTrimStart" } else { "rippleTrimEnd" }, "time": rng.time(30)}),
                  vec![("clipID", clip)]),
            _ => (json!({"op": "move", "start": rng.time(30), "mode": "nearestFree"}),
                  vec![("clipID", clip), ("trackID", Target::Track(rng.below(8)))]),
        };
    }
    match rng.below(80) {
        // Media past the first four are adjustment layers and nested sequences.
        0 | 1 => {
            let media = match rng.below(8) {
                0 => Target::SequenceMedia(rng.below(4)),
                1 | 2 => Target::MulticamMedia(rng.below(4)),
                _ => Target::Media(rng.below(8)),
            };
            (json!({"op": "place", "time": rng.time(30)}), vec![("mediaID", media)])
        }
        2 | 3 => (json!({"op": "move", "start": rng.time(30), "mode": modes[rng.below(3)]}),
                  vec![("clipID", clip), ("trackID", Target::Track(rng.below(8)))]),
        4 => (json!({"op": "trimStart", "time": rng.time(30)}), vec![("clipID", clip)]),
        5 => (json!({"op": "trimEnd", "time": rng.time(30), "ripple": rng.chance(40)}), vec![("clipID", clip)]),
        6 | 7 => {
            let targets = if rng.chance(70) { vec![("clipID", clip)] } else { vec![] };
            (json!({"op": "split", "time": rng.time(30)}), targets)
        }
        8 => (json!({"op": "remove", "ripple": rng.chance(50)}), vec![("clipID", clip)]),
        9 => (json!({"op": "duplicate"}), vec![("clipID", clip)]),
        10 => (json!({"op": "detachAudio"}), vec![("clipID", clip)]),
        11 => (json!({"op": "unlink"}), vec![("clipID", clip)]),
        12 => {
            let speed = [0.25, 0.5, 0.7, 1.0, 1.5, 2.0, 3.3, 25.0][rng.below(8)];
            (json!({"op": "setSpeed", "speed": speed}), vec![("clipID", clip)])
        }
        13 => {
            let transition = if rng.chance(70) {
                let kinds = ["crossDissolve", "dipToBlack", "wipeLeft", "zoomIn", "spin", "glitch", "flash", "lightLeak",
                             "lumaFade", "whipPanLeft", "whipPanDown", "slideUp", "pushRight", "sparkle"];
                let mut t = json!({"kind": rng.pick(&kinds), "duration": rng.time(3)});
                // As a newer file writes it: the older kind in "kind", the real one in "style".
                if rng.chance(15) { t["style"] = json!(rng.pick(&kinds)); }
                if rng.chance(40) { t["easing"] = easing(rng); }
                t
            } else { Value::Null };
            (json!({"op": "setTransition", "transition": transition}), vec![("clipID", clip)])
        }
        14 => (json!({"op": "addTrack", "kind": if rng.chance(50) { "video" } else { "audio" }}), vec![]),
        15 => (json!({"op": "removeTrack"}), vec![("trackID", Target::Track(rng.below(8)))]),
        16 => (json!({"op": "moveTrack", "by": rng.below(3) as i64 - 1}), vec![("trackID", Target::Track(rng.below(8)))]),
        17 => (json!({"op": "setTrack", "locked": rng.chance(30), "muted": rng.chance(30)}), vec![("trackID", Target::Track(rng.below(8)))]),
        18 => if rng.chance(50) {
            (json!({"op": "addMarker", "time": rng.time(30), "name": "m"}), vec![])
        } else {
            (json!({"op": "updateMarker", "time": rng.time(30)}), vec![("markerID", Target::Marker(rng.below(5)))])
        },
        19 => (json!({"op": if rng.chance(60) { "undo" } else { "redo" }}), vec![]),
        20 => (json!({"op": "beginDrag"}), vec![]),
        // Time remapping.
        22 | 23 => (json!({"op": "setSpeedRamp", "keys": speed_keys(rng)}), vec![("clipID", clip)]),
        24 => {
            let preset = rng.pick(&["rampUp", "rampDown", "speedUpMiddle", "slowMoHit"]);
            let mut request = json!({"op": "speedRampPreset", "preset": preset});
            if rng.chance(60) { request["time"] = json!(rng.time(30)); }
            (request, vec![("clipID", clip)])
        }
        25 => (json!({"op": "clearSpeedRamp"}), vec![("clipID", clip)]),
        26 => (json!({"op": "setReversed", "reversed": rng.chance(75)}), vec![("clipID", clip)]),
        27 => (json!({"op": "setSlowMotionQuality", "quality": rng.pick(&["frameSampling", "frameBlending", "opticalFlow"])}),
               vec![("clipID", clip)]),
        28 => {
            let targets = if rng.chance(50) { vec![("clipID", clip)] } else { vec![] };
            (json!({"op": "freezeFrame", "time": rng.time(30), "duration": rng.time(4)}), targets)
        }
        // Trim tools.
        29 => (json!({"op": "roll", "time": rng.time(30)}), vec![("clipID", clip)]),
        30 => if rng.chance(60) {
            (json!({"op": "slip", "offset": rng.offset(5)}), vec![("clipID", clip)])
        } else {
            (json!({"op": "slip", "sourceStart": rng.time(10)}), vec![("clipID", clip)])
        },
        31 => if rng.chance(60) {
            (json!({"op": "slide", "offset": rng.offset(5)}), vec![("clipID", clip)])
        } else {
            (json!({"op": "slide", "start": rng.time(30)}), vec![("clipID", clip)])
        },
        32 => (json!({"op": if rng.chance(50) { "rippleTrimStart" } else { "rippleTrimEnd" }, "time": rng.time(30)}),
               vec![("clipID", clip)]),
        // Marks, lift, extract and three-point edits.
        33 => {
            let op = rng.pick(&["setInPoint", "setInPoint", "setOutPoint", "setOutPoint", "clearInOut", "markClip"]);
            let mut request = json!({"op": op});
            if rng.chance(90) { request["time"] = json!(rng.time(30)); }
            (request, if op == "markClip" { vec![("clipID", clip)] } else { vec![] })
        }
        34 => {
            let op = if rng.chance(50) { "lift" } else { "extract" };
            let targets = if rng.chance(30) { vec![("trackIDs", Target::Track(rng.below(8)))] } else { vec![] };
            (json!({"op": op}), targets)
        }
        35 => {
            let op = rng.pick(&["setSourceIn", "setSourceOut", "setSourceOut", "setSourceIn", "clearSourceMarks"]);
            let mut request = json!({"op": op});
            if rng.chance(90) { request["time"] = json!(rng.time(12)); }
            (request, vec![("mediaID", Target::Media(rng.below(4)))])
        }
        36 | 37 => {
            let mut request = json!({"op": "sourceEdit", "mode": rng.pick(&["insert", "overwrite"]), "time": rng.time(30),
                                     "fitToFill": rng.chance(30)});
            let mut targets = vec![("mediaID", Target::Media(rng.below(4)))];
            match rng.below(10) {
                0 => targets.push(("videoTrackID", Target::Track(rng.below(8)))),
                1 | 2 => targets.push(("videoTrackID", Target::VideoTrack(rng.below(3)))),
                3 | 4 => targets.push(("audioTrackID", Target::AudioTrack(rng.below(3)))),
                _ => {
                    targets.push(("videoTrackID", Target::VideoTrack(rng.below(3))));
                    targets.push(("audioTrackID", Target::AudioTrack(rng.below(3))));
                }
            }
            if rng.chance(5) { request["mode"] = json!("sideways"); }
            (request, targets)
        }
        // Adjustment layers, nested sequences and multicam.
        38 => {
            let mut request = json!({"op": "insertAdjustmentLayer", "time": rng.time(30), "mode": modes[rng.below(3)]});
            if rng.chance(70) { request["duration"] = json!(rng.time(8)); }
            (request, vec![("trackID", Target::Track(rng.below(8)))])
        }
        39 => {
            let mut request = json!({"op": "nest"});
            if rng.chance(30) { request["name"] = json!("Inner"); }
            let bits = if rng.chance(10) { 0 } else { (rng.next() as u32) & (rng.next() as u32) & (rng.next() as u32) };
            (request, vec![("clipIDs", Target::Clips(bits))])
        }
        40 => (json!({"op": "unnest"}), vec![("clipID", if rng.chance(70) { Target::Compound(rng.below(4)) } else { clip })]),
        41 => {
            let bits = if rng.chance(70) { 0b101 | (rng.next() as u32 & 0b11) } else { rng.next() as u32 & 0xff };
            let count = (bits & 0xff).count_ones() as usize;
            let mut request = json!({"op": "createMulticam"});
            match rng.below(4) {
                0 => {}
                1 => request["sync"] = json!("start"),
                2 | 3 => {
                    request["sync"] = json!(if rng.chance(50) { "timecode" } else { "syncPoints" });
                    let n = if rng.chance(90) { count } else { count + 1 };
                    request["times"] = json!((0..n).map(|_| rng.time(5)).collect::<Vec<_>>());
                }
                _ => unreachable!(),
            }
            if rng.chance(5) { request["sync"] = json!("sound"); }
            (request, vec![("mediaIDs", Target::Medias(bits))])
        }
        21 | 42 => (json!({"op": "switchAngle", "angle": rng.below(4) as i64 - i64::from(rng.chance(5)), "time": rng.time(30)}),
               vec![("clipID", if rng.chance(85) { Target::Multicam(rng.below(4)) } else { clip })]),
        43 => (json!({"op": "setMulticamAudio", "angle": rng.below(4), "followsVideo": rng.chance(40)}),
               vec![("sequenceID", Target::Sequence(rng.below(4)))]),
        44 => {
            let ids = ["hitShake", "glitchHit", "velocityPunch", "flashHit", "beatPulse", "cinematicBars", "vhsTape",
                       "fisheyeCam", "neonCutout", "noSuchPreset"];
            let mut request = json!({"op": "applyEffectPreset", "effectPreset": rng.pick(&ids)});
            if rng.chance(85) { request["time"] = json!(rng.time(30)); }
            (request, vec![("clipID", clip)])
        }
        45 => if rng.chance(55) {
            (json!({"op": "openSequence"}), vec![("sequenceID", Target::Sequence(rng.below(4)))])
        } else {
            (json!({"op": "closeSequence"}), vec![])
        },
        // The mixer.
        46 => {
            let track = vec![("trackID", Target::Track(rng.below(8)))];
            match rng.below(5) {
                0 => (json!({"op": "setTrackVolume", "volume": rng.unit() * 5.0 - 0.5}), track),
                1 => (json!({"op": "setTrackPan", "pan": rng.unit() * 2.4 - 1.2}), track),
                2 => (json!({"op": "setTrackMuted", "muted": rng.chance(50)}), track),
                3 => (json!({"op": "setTrackSolo", "solo": rng.chance(60), "exclusive": rng.chance(30)}), track),
                _ => (json!({"op": "setMasterVolume", "volume": rng.unit() * 5.0 - 0.5}), vec![]),
            }
        }
        47 => (json!({"op": "changeClipGain", "decibels": rng.unit() * 40.0 - 20.0}), vec![("clipID", clip)]),
        50..=79 => random_newer_request(rng),
        _ => {
            // Fades, volume, opacity and position through setClip: built on each side from its own clip.
            (json!({"op": "setClip", "name": "Adjust", "volume": rng.unit() * 5.0, "opacity": rng.unit() * 1.2,
                    "fadeIn": rng.time(4), "fadeOut": (rng.unit() * 4.0 * s as f64) as i64, "x": rng.unit() - 0.5}),
             vec![("clip", clip)])
        }
    }
}

/// A random time range on the timeline (or in a media file), some empty or before zero.
fn range(rng: &mut Rng, max_seconds: i64) -> Value {
    let start = if rng.chance(10) { -rng.time(1) } else { rng.time(max_seconds) };
    json!({"start": start, "duration": if rng.chance(5) { 0 } else { rng.time(4) }})
}

/// A random colour, sometimes out of range.
fn colour(rng: &mut Rng) -> Value {
    json!({"red": rng.unit() * 1.4 - 0.2, "green": rng.unit(), "blue": rng.unit(), "alpha": rng.unit() * 1.2})
}

/// Random graphic content: a few shapes with values in and out of range, some animated, maybe a counter.
fn graphic(rng: &mut Rng) -> Value {
    let kinds = ["rectangle", "roundedRectangle", "ellipse", "line", "arrow", "polygon", "star"];
    let keys = ["x", "y", "width", "height", "rotation", "cornerRadius", "strokeWidth", "reveal", "opacity", "bogus"];
    let shapes: Vec<Value> = (0..1 + rng.below(3)).map(|_| {
        let mut parameters = serde_json::Map::new();
        for _ in 0..rng.below(4) {
            let keyframes: Vec<Value> = (0..rng.below(3)).map(|_| {
                json!({"time": rng.time(8), "value": rng.unit() * 6.0 - 3.0, "easing": easing(rng)})
            }).collect();
            parameters.insert(rng.pick(&keys).to_string(), json!({"value": rng.unit() * 6.0 - 3.0, "keyframes": keyframes}));
        }
        let mut shape = json!({"id": Id::new(), "kind": rng.pick(&kinds), "parameters": parameters,
                               "sides": rng.below(30) as i64 - 2, "innerRatio": rng.unit() * 1.2,
                               "arrowHead": rng.unit() * 0.7, "revealFollowsClip": rng.chance(20)});
        if rng.chance(60) { shape["fill"] = colour(rng); }
        if rng.chance(25) { shape["stroke"] = colour(rng); }
        if rng.chance(20) {
            shape["gradient"] = json!({"colors": (0..rng.below(4)).map(|_| colour(rng)).collect::<Vec<_>>(),
                                       "angle": rng.unit() * 360.0, "radial": rng.chance(50)});
        }
        if rng.chance(20) {
            shape["shadow"] = json!({"color": colour(rng), "radius": rng.unit() * 0.4, "offsetX": rng.unit() - 0.5, "offsetY": rng.unit() - 0.5});
        }
        shape
    }).collect();
    let mut g = json!({"shapes": shapes});
    if rng.chance(20) { g["counter"] = json!({"mode": rng.pick(&["countdown", "countUp"]), "format": "seconds", "prefix": "", "suffix": "s"}); }
    g
}

/// A random search of the Project panel (at most one entry in each set, as Swift writes sets in any order).
fn media_filter(rng: &mut Rng) -> Value {
    let mut f = json!({"text": rng.pick(&["", "", "a", "mp4", "subclip", "vid", "shot 2"])});
    if rng.chance(30) { f["categories"] = json!([rng.pick(&["video", "audio", "picture", "graphic", "sequence"])]); }
    if rng.chance(20) { f["usage"] = json!(rng.pick(&["any", "used", "unused"])); }
    if rng.chance(20) { f["minRating"] = json!(rng.below(6)); }
    if rng.chance(15) { f["labels"] = json!([rng.pick(&["violet", "rose", "teal"])]); }
    if rng.chance(15) { f["flags"] = json!([rng.pick(&["none", "favorite", "reject"])]); }
    if rng.chance(15) { f["minDuration"] = json!(rng.time(8)); }
    if rng.chance(10) { f["shape"] = json!(rng.pick(&["landscape", "portrait", "square"])); }
    if rng.chance(20) { f["scope"] = json!({"inside": {}}); }
    if rng.chance(10) { f["includeSubclips"] = json!(false); }
    f
}

/// Requests for groups, the clipboard, bins, transcript edits, scene cuts and graphics.
fn random_newer_request(rng: &mut Rng) -> (Value, Vec<(&'static str, Target)>) {
    let clip = Target::Clip(rng.below(50));
    let modes = ["nearestFree", "ripple", "overwrite"];
    let bits = |rng: &mut Rng| if rng.chance(10) { 0 } else { (rng.next() as u32) & (rng.next() as u32) };
    let tracks = |rng: &mut Rng| rng.below(3) as i64 - 1;
    match rng.below(35) {
        // Replace with clip.
        30 => {
            let mut request = json!({"op": "replaceClipMedia", "linkedSound": rng.chance(70)});
            match rng.below(4) {
                0 => {}
                1 => request["alignment"] = json!("sourceIn"),
                2 => request["alignment"] = json!("sameSourceTime"),
                _ => { request["alignment"] = json!("match"); request["sourceStart"] = json!(rng.time(10)); request["time"] = json!(rng.time(30)); }
            }
            (request, vec![("clipID", clip), ("mediaID", Target::Media(rng.below(6)))])
        }
        31 => (json!({"op": "replaceMediaEverywhere"}), vec![("mediaIDs", Target::Medias(1 << rng.below(5) | 1 << rng.below(5)))]),
        // Graphic templates.
        34 => {
            let mut request = json!({"op": "addTemplate", "time": rng.time(30), "nest": rng.chance(30),
                "template": rng.pick(&["lowerThird", "subscribeButton", "progressBar", "countdown", "killFeed", "facecamFrame"])});
            if rng.chance(40) { request["duration"] = json!(rng.time(8)); }
            if rng.chance(40) {
                request["options"] = json!({"text": rng.pick(&["", "Ann", "Two\nlines"]), "detail": rng.pick(&["", "Host"]),
                                            "accent": colour(rng), "fontName": "Futura"});
            }
            (request, vec![])
        }
        // Paste and remove attributes.
        32 | 33 => {
            let attributes = if rng.chance(30) { 1023 } else { rng.below(1024) as i64 };
            (json!({"op": if rng.chance(70) { "pasteAttributes" } else { "removeAttributes" }, "attributes": attributes}),
             vec![("clipIDs", Target::Clips(bits(rng)))])
        }
        // Groups and several clips at once.
        0 | 1 => (json!({"op": "group"}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        2 => (json!({"op": "ungroup"}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        3 => (json!({"op": "moveClips", "offset": rng.offset(5), "videoTracks": tracks(rng), "audioTracks": tracks(rng),
                     "mode": rng.pick(&modes)}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        4 => (json!({"op": "removeClips", "ripple": rng.chance(50)}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        5 => (json!({"op": "moveGrouped", "start": rng.time(30), "mode": rng.pick(&modes)}),
              vec![("clipID", clip), ("trackID", Target::Track(rng.below(8)))]),
        6 => (json!({"op": rng.pick(&["trimGroupStart", "trimGroupEnd"]), "time": rng.time(30)}), vec![("clipID", clip)]),
        // The clipboard.
        7 => (json!({"op": "copy"}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        8 => (json!({"op": "cut", "ripple": rng.chance(40)}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        9 | 10 => {
            let mut request = json!({"op": "paste", "time": rng.time(30)});
            if rng.chance(70) { request["mode"] = json!(rng.pick(&modes)); }
            let mut targets = vec![];
            if rng.chance(30) { targets.push(("videoTrackID", Target::VideoTrack(rng.below(3)))); }
            if rng.chance(30) { targets.push(("audioTrackID", Target::AudioTrack(rng.below(3)))); }
            if rng.chance(5) { targets.push(("videoTrackID", Target::AudioTrack(0))); }
            (request, targets)
        }
        11 => (json!({"op": "duplicateClips", "start": rng.time(30), "videoTracks": tracks(rng), "audioTracks": tracks(rng),
                      "mode": rng.pick(&modes)}), vec![("clipIDs", Target::Clips(bits(rng)))]),
        // The Project panel.
        12 => {
            let mut request = json!({"op": "addBin"});
            if rng.chance(50) { request["name"] = json!(rng.pick(&["", "  ", "Shots", "bin"])); }
            (request, if rng.chance(40) { vec![("parentID", Target::Bin(rng.below(4)))] } else { vec![] })
        }
        13 => if rng.chance(40) {
            let mut targets = vec![("binID", Target::Bin(rng.below(4)))];
            if rng.chance(70) { targets.push(("parentID", Target::Bin(rng.below(4)))); }
            (json!({"op": "moveBin"}), targets)
        } else {
            let mut targets = vec![("itemIDs", Target::Items(bits(rng)))];
            if rng.chance(70) { targets.push(("binID", Target::Bin(rng.below(4)))); }
            (json!({"op": "moveToBin"}), targets)
        },
        14 => if rng.chance(50) {
            (json!({"op": "removeBin"}), vec![("binID", Target::Bin(rng.below(4)))])
        } else {
            let target = if rng.chance(30) { Target::Bin(rng.below(4)) } else { Target::Item(rng.below(8)) };
            (json!({"op": "renamePanelItem", "name": rng.pick(&["", " New name ", "b"])}), vec![("itemID", target)])
        },
        15 => {
            let items = vec![("itemIDs", Target::Items(bits(rng)))];
            match rng.below(4) {
                0 => {
                    let mut request = json!({"op": "setLabel"});
                    if rng.chance(70) { request["label"] = json!(rng.pick(&["violet", "rose", "teal"])); }
                    (request, items)
                }
                1 => (json!({"op": "setRating", "rating": rng.below(8) as i64 - 1}), items),
                2 => (json!({"op": "setFlag", "flag": rng.pick(&["none", "favorite", "reject"])}), items),
                _ => (json!({"op": "setNotes", "notes": rng.pick(&["", "good take"])}), vec![("itemID", Target::Item(rng.below(8)))]),
            }
        }
        16 => {
            let mut request = json!({"op": "makeSubclip"});
            if rng.chance(70) { request["range"] = range(rng, 10); }
            if rng.chance(30) { request["name"] = json!("Bit"); }
            let mut targets = vec![("itemID", if rng.chance(30) { Target::Subclip(rng.below(4)) } else { Target::Item(rng.below(8)) })];
            if rng.chance(20) { targets.push(("binID", Target::Bin(rng.below(4)))); }
            (request, targets)
        }
        17 => {
            let ranges: Vec<Value> = (0..rng.below(4)).map(|_| range(rng, 10)).collect();
            let mut request = json!({"op": "makeSubclips", "ranges": ranges});
            if rng.chance(30) { request["names"] = json!(["One", ""]); }
            if rng.chance(50) { request["binName"] = json!("Scenes"); }
            (request, vec![("mediaID", Target::Media(rng.below(6)))])
        }
        18 if rng.chance(15) => (json!({"op": "removeUnusedMedia"}), vec![]),
        18 => if rng.chance(60) {
            (json!({"op": "setSubclipRange", "range": range(rng, 10)}), vec![("itemID", Target::Subclip(rng.below(4)))])
        } else {
            (json!({"op": "removePanelItems"}), vec![("itemIDs", Target::Items(bits(rng) & 0xffff_0000 | (bits(rng) & 0x3)))])
        },
        19 => if rng.chance(60) {
            let mut request = json!({"op": "addSmartBin", "name": "Smart", "filter": media_filter(rng)});
            if rng.chance(40) { request["sort"] = json!({"key": rng.pick(&["name", "duration", "rating"]), "ascending": rng.chance(50)}); }
            (request, if rng.chance(30) { vec![("parentID", Target::Bin(rng.below(4)))] } else { vec![] })
        } else {
            (json!({"op": "updateSmartBin", "filter": media_filter(rng)}), vec![("binID", Target::SmartBin(rng.below(3)))])
        },
        20 => (json!({"op": "insertItem", "time": rng.time(30), "mode": rng.pick(&modes)}),
               vec![("itemID", if rng.chance(60) { Target::Subclip(rng.below(4)) } else { Target::Item(rng.below(8)) }),
                    ("trackID", Target::Track(rng.below(8)))]),
        21 => {
            let mut request = json!({"op": "sourceEditItem", "mode": rng.pick(&["insert", "overwrite"]), "time": rng.time(30),
                                     "fitToFill": rng.chance(20)});
            if rng.chance(40) { request["range"] = range(rng, 10); }
            (request, vec![("itemID", if rng.chance(70) { Target::Subclip(rng.below(4)) } else { Target::Item(rng.below(8)) }),
                           ("videoTrackID", Target::VideoTrack(rng.below(3))), ("audioTrackID", Target::AudioTrack(rng.below(3)))])
        }
        // Text-based editing, silences and scene cuts.
        22 | 23 => {
            let ranges: Vec<Value> = (0..rng.below(4)).map(|_| range(rng, 25)).collect();
            let op = rng.pick(&["extractRanges", "extractRanges", "liftRanges", "removeSilences"]);
            (json!({"op": op, "ranges": ranges}), if rng.chance(30) { vec![("trackIDs", Target::Track(rng.below(8)))] } else { vec![] })
        }
        24 => (json!({"op": "insertSourceRange", "range": range(rng, 10), "mode": rng.pick(&["insert", "overwrite"]), "time": rng.time(30)}),
               vec![("mediaID", Target::Media(rng.below(6))), ("videoTrackID", Target::VideoTrack(rng.below(3))),
                    ("audioTrackID", Target::AudioTrack(rng.below(3)))]),
        25 => {
            let times: Vec<i64> = (0..rng.below(5)).map(|_| rng.time(11)).collect();
            (json!({"op": rng.pick(&["splitAtSceneCuts", "splitAtSceneCuts", "addSceneMarkers"]), "times": times}), vec![("clipID", clip)])
        }
        // Graphics.
        26 => {
            let mut request = json!({"op": "insertGraphic", "time": rng.time(30), "mode": rng.pick(&modes),
                                     "shape": rng.pick(&["rectangle", "roundedRectangle", "ellipse", "line", "arrow", "polygon", "star"])});
            if rng.chance(50) { request["duration"] = json!(rng.time(8)); }
            if rng.chance(30) { request["graphic"] = graphic(rng); }
            (request, vec![("trackID", Target::Track(rng.below(8)))])
        }
        27 => {
            let content = if rng.chance(85) { graphic(rng) } else { Value::Null };
            (json!({"op": "setGraphic", "graphic": content}), vec![("clipID", if rng.chance(80) { Target::Graphic(rng.below(4)) } else { clip })])
        }
        _ => {
            let parameter = rng.pick(&["x", "y", "width", "height", "rotation", "cornerRadius", "strokeWidth", "reveal", "opacity"]);
            let g = rng.below(4);
            let targets = vec![("clipID", Target::Graphic(g)), ("shapeID", Target::ShapeOf(g))];
            let mut request = match rng.below(4) {
                0 | 1 => json!({"op": "setShapeParameter", "value": rng.unit() * 8.0 - 4.0}),
                2 => json!({"op": "setShapeKeyframing", "on": rng.chance(60)}),
                _ => json!({"op": rng.pick(&["setShapeKeyframeEasing", "removeShapeKeyframe"]), "easing": easing(rng)}),
            };
            request["parameter"] = json!(parameter);
            if rng.chance(90) { request["time"] = json!(rng.time(30)); }
            (request, targets)
        }
    }
}

/// The request as one side sends it, with its own ids.
fn concrete(template: &Value, targets: &[(&str, Target)], project: &Project) -> Value {
    let mut request = template.clone();
    for &(key, target) in targets {
        if key == "clip" {
            // setClip sends the whole clip with the changes in it.
            let Target::Clip(i) = target else { unreachable!() };
            let clips: Vec<&Clip> = project.tracks.iter().flat_map(|t| &t.clips).collect();
            let Some(c) = clips.get(i % clips.len().max(1)) else { request = json!({"op": "state"}); continue };
            let mut c = serde_json::to_value(c).unwrap();
            for k in ["volume", "opacity", "fadeIn", "fadeOut"] { c[k] = template[k].clone(); }
            c["transform"]["x"] = template["x"].clone();
            request = json!({"op": "setClip", "name": "Adjust", "clip": c});
        } else if (key == "itemIDs" && !matches!(target, Target::Items(_)))
            || (key == "trackIDs" && !matches!(target, Target::Clips(_) | Target::Medias(_))) {
            request[key] = json!([resolve(project, target)]);
        } else {
            request[key] = resolve(project, target);
        }
    }
    request
}

#[test]
fn random_edits_give_the_same_project_in_rust_and_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let runs: u64 = std::env::var("AGREE_RUNS").ok().and_then(|v| v.parse().ok()).unwrap_or(150);
    // How often each kind of request was done and refused, shown with AGREE_STATS set: a request both sides always
    // refuse checks nothing.
    let mut stats: std::collections::BTreeMap<String, (u32, u32)> = Default::default();
    // AGREE_SEED repeats one run (the seed a failure names).
    let only: Option<u64> = std::env::var("AGREE_SEED").ok().and_then(|v| v.parse().ok());
    for seed in only.map(|s| s..=s).unwrap_or(1..=runs) {
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let mut rust = Session::default();
        let rate = [None, Some((25, 1)), Some((30000, 1001)), Some((60, 1))][rng.below(4)];
        let start = [json!({"op": "new", "name": "Agree"}), json!({"op": "addMedia", "media": media(rate), "time": rng.time(5)})];
        let mut swift_project = Project::new("x");
        for request in &start {
            rust.handle(&request.to_string());
            let answer = swift.send(request);
            swift_project = serde_json::from_value(answer["state"]["project"].clone()).unwrap();
        }
        let mut dragging = false;
        // The nested sequence each side has open (their ids differ): targets are found on what edits work on.
        let (mut rust_open, mut swift_open): (Option<Id>, Option<Id>) = (None, None);
        let on = |p: &Project, open: Option<Id>| open.and_then(|id| p.focused(id)).unwrap_or_else(|| p.clone());
        let mut log = vec![];
        for step in 0..80 {
            let (template, targets) = random_request(&mut rng, dragging);
            let rust_request = concrete(&template, &targets, &on(rust.project(), rust_open));
            let swift_request = concrete(&template, &targets, &on(&swift_project, swift_open));
            log.push(rust_request.to_string());
            let rust_answer: Value = serde_json::from_str(&rust.handle(&rust_request.to_string())).unwrap();
            let swift_answer = swift.send(&swift_request);
            let context = || format!("seed {seed}, step {step}:\n{}", log.join("\n"));
            let tally = stats.entry(rust_request["op"].as_str().unwrap_or("").to_string()).or_default();
            if rust_answer["ok"] == true { tally.0 += 1 } else { tally.1 += 1 }
            assert_eq!(rust_answer["ok"], swift_answer["ok"], "one side refused: rust {rust_answer:.300} swift {swift_answer:.300}\n{}", context());
            if let Some(state) = swift_answer.get("state") {
                swift_project = serde_json::from_value(state["project"].clone()).unwrap();
                let rust_state = &rust_answer["state"];
                for key in ["canUndo", "canRedo", "undoName", "redoName", "dragging"] {
                    assert_eq!(rust_state[key], state[key], "{key} differs\n{}", context());
                }
                dragging = state["dragging"].as_bool().unwrap_or(false);
                rust_open = serde_json::from_value(rust_state["open"].clone()).unwrap();
                swift_open = serde_json::from_value(state["open"].clone()).unwrap();
            }
            let place = |p: &Project, open: Option<Id>| open.map(|id| p.nested.iter().position(|s| s.id == id));
            assert_eq!(place(rust.project(), rust_open), place(&swift_project, swift_open), "open sequence differs\n{}", context());
            let (a, b) = (comparable(rust.project()), comparable(&swift_project));
            if a != b {
                let pretty = |v: &Value| serde_json::to_string_pretty(v).unwrap();
                let (pa, pb) = (pretty(&a), pretty(&b));
                let line = pa.lines().zip(pb.lines()).position(|(x, y)| x != y).unwrap_or(0);
                let around = |p: &str| p.lines().skip(line.saturating_sub(12)).take(24).collect::<Vec<_>>().join("\n");
                panic!("the projects differ\n--- rust\n{}\n--- swift\n{}\n{}", around(&pa), around(&pb), context());
            }
            if std::env::var("AGREE_DUMP").is_ok() && !rust.project().problems().is_empty() {
                std::fs::write(std::env::var("AGREE_DUMP").unwrap(), serde_json::to_string_pretty(rust.project()).unwrap()).unwrap();
            }
            assert_eq!(rust.project().problems(), Vec::<String>::new(), "{}", context());
            let checked = swift.send(&json!({"op": "problems"}));
            assert_eq!(checked["ok"], true, "the Swift core finds problems: {}\n{}", checked["error"], context());
        }
    }
    if std::env::var("AGREE_STATS").is_ok() {
        for (op, (done, refused)) in stats { eprintln!("{op:>20}: {done:>6} done, {refused:>6} refused"); }
    }
}

#[test]
fn a_project_file_reads_and_writes_back_the_same() {
    let Some(mut swift) = Swift::start() else { return };
    let mut rust = Session::default();
    swift.send(&json!({"op": "new", "name": "File"}));
    swift.send(&json!({"op": "addMedia", "media": media(Some((24000, 1001))), "time": 0}));
    swift.send(&json!({"op": "addMarker", "time": 3 * Time::PER_SECOND, "name": "Here", "color": "green"}));
    // The newer fields too: marks, a speed ramp with a custom curve, a reversed clip, a freeze frame.
    let s = Time::PER_SECOND;
    let state = swift.send(&json!({"op": "setInPoint", "time": s}));
    let project: Project = serde_json::from_value(state["state"]["project"].clone()).unwrap();
    let (video, media) = (project.tracks[0].clips[0].id, project.media[0].id);
    let curve = json!({"cubicBezier": {"x1": 0.2, "y1": -0.5, "x2": 0.7, "y2": 1.5}});
    for request in [
        json!({"op": "setOutPoint", "time": 4 * s}),
        json!({"op": "setSourceIn", "mediaID": media, "time": s / 2}),
        json!({"op": "setSpeedRamp", "clipID": video, "keys": [
            {"time": 0, "speed": 0.5, "easing": curve}, {"time": 2 * s, "speed": 3, "easing": "hold"}]}),
        json!({"op": "setReversed", "clipID": video, "reversed": true}),
        json!({"op": "setSlowMotionQuality", "clipID": video, "quality": "opticalFlow"}),
        json!({"op": "freezeFrame", "time": s, "duration": 2 * s}),
    ] {
        assert_eq!(swift.send(&request)["ok"], true, "{request}");
    }
    // And the mixer, an adjustment layer with an effect preset, a nested sequence, a multicam clip on another angle
    // and a newer transition with its own curve.
    let mut ok = |request: Value| -> Value {
        let answer = swift.send(&request);
        assert_eq!(answer["ok"], true, "{request} {answer}");
        answer
    };
    let audio_track = project.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
    ok(json!({"op": "setTrackVolume", "trackID": audio_track, "volume": 1.5}));
    ok(json!({"op": "setTrackPan", "trackID": audio_track, "pan": -0.25}));
    ok(json!({"op": "setTrackSolo", "trackID": audio_track, "solo": true}));
    ok(json!({"op": "setMasterVolume", "volume": 0.8}));
    let layer = ok(json!({"op": "insertAdjustmentLayer", "time": 20 * s, "trackID": project.tracks[0].id}))["clipID"].clone();
    ok(json!({"op": "applyEffectPreset", "clipID": layer, "effectPreset": "glitchHit", "time": 20 * s}));
    ok(json!({"op": "nest", "clipIDs": [layer], "name": "Layer"}));
    let angles = json!([project.media[0].id, project.media[2].id]);
    let multicam = ok(json!({"op": "createMulticam", "mediaIDs": angles, "sync": "timecode", "times": [0, s]}))["sequenceID"].clone();
    let placed = ok(json!({"op": "place", "mediaID": multicam, "time": 40 * s}))["clipID"].clone();
    ok(json!({"op": "switchAngle", "clipID": placed, "angle": 1, "time": 42 * s}));
    ok(json!({"op": "setMulticamAudio", "sequenceID": multicam, "angle": 1, "followsVideo": false}));
    let state = ok(json!({"op": "state"}));
    let project: Project = serde_json::from_value(state["state"]["project"].clone()).unwrap();
    let freeze = project.tracks.iter().flat_map(|t| &t.clips).find(|c| c.freeze).unwrap().id;
    ok(json!({"op": "setTransition", "clipID": freeze, "transition": {"kind": "whipPanUp", "duration": s / 2, "easing": curve}}));
    let file = swift.send(&json!({"op": "save"}))["file"].as_str().unwrap().to_string();
    // Swift's file, read and written by Rust, then read by Swift again: the same project, nothing lost.
    let answer: Value = serde_json::from_str(&rust.handle(&json!({"op": "open", "file": file}).to_string())).unwrap();
    assert_eq!(answer["ok"], true);
    // Every field Swift writes is one this side knows (none left over as unknown).
    let clips: Vec<&Clip> = rust.project().tracks.iter().flat_map(|t| &t.clips).collect();
    assert!(rust.project().extra.is_empty() && clips.iter().all(|c| c.extra.is_empty()), "{:?}", rust.project().extra);
    assert!(clips.iter().any(|c| c.speed_ramp.is_some() && c.reversed) && clips.iter().any(|c| c.freeze));
    let read = rust.project();
    assert!(read.nested.len() == 2 && read.nested.iter().all(|n| n.tracks.iter().all(|t| t.extra.is_empty())));
    assert!(clips.iter().any(|c| c.multicam_angle == Some(1)) && read.master_volume == 0.8);
    assert!(clips.iter().any(|c| c.transition_in.is_some_and(|t| t.kind == TransitionKind::WhipPanUp)));
    let written = rust.project().encode();
    let reread = swift.send(&json!({"op": "open", "file": written}));
    assert_eq!(reread["ok"], true, "{reread}");
    let again = swift.send(&json!({"op": "save"}))["file"].as_str().unwrap().to_string();
    let a: Value = serde_json::from_str(&file).unwrap();
    let b: Value = serde_json::from_str(&again).unwrap();
    assert_eq!(a, b);
}
