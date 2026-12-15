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
}

/// What an edit points at, by position, so that each side can find its own ids.
#[derive(Clone, Copy, Debug)]
enum Target { Clip(usize), Track(usize), Media(usize), Marker(usize) }

fn resolve(project: &Project, target: Target) -> Value {
    let clips: Vec<&Clip> = project.tracks.iter().flat_map(|t| &t.clips).collect();
    let id = match target {
        Target::Clip(i) => clips.get(i % clips.len().max(1)).map(|c| c.id),
        Target::Track(i) => Some(project.tracks[i % project.tracks.len()].id),
        Target::Media(i) => project.media.get(i % project.media.len().max(1)).map(|m| m.id),
        Target::Marker(i) => project.markers.get(i % project.markers.len().max(1)).map(|m| m.id),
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
            if f.fract() == 0.0 { json!(f) } else { json!(format!("{f:.12e}")) }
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
        return match rng.below(4) {
            0 => (json!({"op": "trimStart", "time": rng.time(30)}), vec![("clipID", clip)]),
            1 => (json!({"op": "trimEnd", "time": rng.time(30), "ripple": rng.chance(30)}), vec![("clipID", clip)]),
            2 => (json!({"op": "endDrag", "name": "Drag"}), vec![]),
            _ => (json!({"op": "move", "start": rng.time(30), "mode": "nearestFree"}),
                  vec![("clipID", clip), ("trackID", Target::Track(rng.below(8)))]),
        };
    }
    match rng.below(22) {
        0 | 1 => (json!({"op": "place", "time": rng.time(30)}), vec![("mediaID", Target::Media(rng.below(4)))]),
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
        13 => (json!({"op": "setTransition", "transition": if rng.chance(70) {
                    json!({"kind": "crossDissolve", "duration": rng.time(3)}) } else { Value::Null }}), vec![("clipID", clip)]),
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
        _ => {
            // Fades, volume, opacity and position through setClip: built on each side from its own clip.
            (json!({"op": "setClip", "name": "Adjust", "volume": rng.unit() * 5.0, "opacity": rng.unit() * 1.2,
                    "fadeIn": rng.time(4), "fadeOut": (rng.unit() * 4.0 * s as f64) as i64, "x": rng.unit() - 0.5}),
             vec![("clip", clip)])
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
    for seed in 1..=runs {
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
        let mut log = vec![];
        for step in 0..80 {
            let (template, targets) = random_request(&mut rng, dragging);
            let rust_request = concrete(&template, &targets, rust.project());
            let swift_request = concrete(&template, &targets, &swift_project);
            log.push(rust_request.to_string());
            let rust_answer: Value = serde_json::from_str(&rust.handle(&rust_request.to_string())).unwrap();
            let swift_answer = swift.send(&swift_request);
            let context = || format!("seed {seed}, step {step}:\n{}", log.join("\n"));
            assert_eq!(rust_answer["ok"], swift_answer["ok"], "one side refused: rust {rust_answer:.300} swift {swift_answer:.300}\n{}", context());
            if let Some(state) = swift_answer.get("state") {
                swift_project = serde_json::from_value(state["project"].clone()).unwrap();
                let rust_state = &rust_answer["state"];
                for key in ["canUndo", "canRedo", "undoName", "redoName", "dragging"] {
                    assert_eq!(rust_state[key], state[key], "{key} differs\n{}", context());
                }
                dragging = state["dragging"].as_bool().unwrap_or(false);
            }
            let (a, b) = (comparable(rust.project()), comparable(&swift_project));
            if a != b {
                let pretty = |v: &Value| serde_json::to_string_pretty(v).unwrap();
                let (pa, pb) = (pretty(&a), pretty(&b));
                let line = pa.lines().zip(pb.lines()).position(|(x, y)| x != y).unwrap_or(0);
                let around = |p: &str| p.lines().skip(line.saturating_sub(12)).take(24).collect::<Vec<_>>().join("\n");
                panic!("the projects differ\n--- rust\n{}\n--- swift\n{}\n{}", around(&pa), around(&pb), context());
            }
            assert_eq!(rust.project().problems(), Vec::<String>::new(), "{}", context());
        }
    }
}

#[test]
fn a_project_file_reads_and_writes_back_the_same() {
    let Some(mut swift) = Swift::start() else { return };
    let mut rust = Session::default();
    swift.send(&json!({"op": "new", "name": "File"}));
    swift.send(&json!({"op": "addMedia", "media": media(Some((24000, 1001))), "time": 0}));
    swift.send(&json!({"op": "addMarker", "time": 3 * Time::PER_SECOND, "name": "Here", "color": "green"}));
    let file = swift.send(&json!({"op": "save"}))["file"].as_str().unwrap().to_string();
    // Swift's file, read and written by Rust, then read by Swift again: the same project, nothing lost.
    let answer: Value = serde_json::from_str(&rust.handle(&json!({"op": "open", "file": file}).to_string())).unwrap();
    assert_eq!(answer["ok"], true);
    let written = rust.project().encode();
    let reread = swift.send(&json!({"op": "open", "file": written}));
    assert_eq!(reread["ok"], true, "{reread}");
    let again = swift.send(&json!({"op": "save"}))["file"].as_str().unwrap().to_string();
    let a: Value = serde_json::from_str(&file).unwrap();
    let b: Value = serde_json::from_str(&again).unwrap();
    assert_eq!(a, b);
}
