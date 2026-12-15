//! The Rust importers must read another editor's timeline file into exactly the project the Swift ones make. This
//! imports the same files with both (the Swift side through the helper's `importProject`) and compares the projects
//! (ids aside, as each side makes its own), the warnings and the files to relink.
//!
//! The Swift side is the helper program built from Core/: `cd Core && swift build --product EditorService`. Its path
//! comes from SWIFT_EDITOR_SERVICE, else Core/.build/debug/EditorService. Without it the test says so and passes,
//! unless REQUIRE_SWIFT is set (as on GitHub).

use editor_core::import::{import_project, ImportError, ImportedProject};
use editor_core::*;
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};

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

/// The project and the files to relink, with ids numbered in the same order on both sides.
fn comparable(project: &Project, imported: &Value) -> Value {
    let mut ids = HashMap::new();
    let mut p = canonical(&serde_json::to_value(project).unwrap(), &mut ids);
    p.as_object_mut().unwrap().remove("id");
    json!({"project": p, "imported": canonical(imported, &mut ids)})
}

/// Rust's `ImportedMedia` as the Swift helper writes it.
fn imported_json(result: &ImportedProject) -> Value {
    Value::Array(result.media.iter().map(|m| {
        let mut v = json!({
            "id": m.id, "name": m.name, "originalPath": m.original_path, "originalFileName": m.original_file_name(),
            "kind": m.kind, "width": m.width, "height": m.height, "hasAudio": m.has_audio,
            "sourceTimesAreTimecode": m.source_times_are_timecode,
        });
        if let Some(d) = m.duration { v["duration"] = json!(d); }
        if let Some(r) = m.frame_rate { v["frameRate"] = json!(r); }
        if let Some(r) = &m.reel { v["reel"] = json!(r); }
        v
    }).collect())
}

fn sample(name: &str) -> &'static str {
    match name {
        "holiday.fcpxml" => include_str!("../src/import/samples/holiday.fcpxml"),
        "lanes.fcpxml" => include_str!("../src/import/samples/lanes.fcpxml"),
        "premiere.xml" => include_str!("../src/import/samples/premiere.xml"),
        "film.xml" => include_str!("../src/import/samples/film.xml"),
        "trailer.edl" => include_str!("../src/import/samples/trailer.edl"),
        "cut.edl" => include_str!("../src/import/samples/cut.edl"),
        "odd.fcpxml" => include_str!("../src/import/samples/odd.fcpxml"),
        _ => unreachable!(),
    }
}

/// More files that touch other parts of the readers: titles, auditions, sync and multicam clips, speed ramps, Premiere
/// filters and generators, EDL wipes, motion and dissolves to and from black.
fn extra_samples() -> Vec<(&'static str, String)> {
    vec![
        ("more.fcpxml", r#"<?xml version="1.0" encoding="UTF-8"?>
<fcpxml version="1.11">
  <resources>
    <format id="r1" frameDuration="1001/24000s" width="1920" height="1080"/>
    <asset id="a" name="A" start="0s" duration="60s" hasVideo="1" hasAudio="1" format="r1" src="file:///a%20b.mov"/>
    <asset id="m" name="Song" start="0s" duration="60s" hasAudio="1" src="file:///song.wav"/>
    <effect id="e" name="Wipe"/>
    <media id="mc"><multicam tcStart="0s">
      <mc-angle name="Cam 1" angleID="one"><asset-clip ref="a" offset="0s" start="0s" duration="20s"/></mc-angle>
      <mc-angle name="Cam 2" angleID="two"><asset-clip ref="a" offset="0s" start="5s" duration="20s"/></mc-angle>
    </multicam></media>
  </resources>
  <library><event><project name="More"><sequence format="r1" tcStart="0s"><spine>
    <asset-clip ref="a" offset="0s" name="Slow" start="0s" duration="4s">
      <timeMap><timept time="0s" value="0s"/><timept time="2s" value="1s"/><timept time="4s" value="5s"/></timeMap>
      <adjust-blend amount="0.4" mode="2"/>
      <adjust-crop mode="trim"/>
      <adjust-transform position="0 0" scale="1 2"/>
      <marker start="1s" duration="1001/24000s" value="Todo" completed="0"/>
    </asset-clip>
    <transition offset="3s" duration="2s"><filter-video ref="e"/></transition>
    <audition offset="4s">
      <asset-clip ref="a" offset="4s" name="Pick" start="10s" duration="3s"/>
      <asset-clip ref="a" offset="4s" name="Other" start="20s" duration="3s"/>
    </audition>
    <mc-clip ref="mc" offset="7s" name="Multi" start="2s" duration="3s">
      <mc-source angleID="two" srcEnable="video"/><mc-source angleID="one" srcEnable="audio"/>
    </mc-clip>
    <sync-clip offset="10s" name="Synced" start="0s" duration="2s">
      <spine><asset-clip ref="a" offset="0s" start="30s" duration="2s"/></spine>
      <asset-clip ref="m" lane="-1" offset="0s" start="1s" duration="2s"/>
    </sync-clip>
    <title offset="12s" name="Lower third" duration="2s">
      <text>Bare words</text>
      <text-style-def id="x"><text-style font="Avenir Next" bold="1" fontSize="54" fontColor="0 1 0" alignment="right"/></text-style-def>
    </title>
    <clip offset="14s" name="Wrapped" duration="2s" start="0s">
      <video ref="a" offset="0s" start="40s" duration="2s"/>
      <audio ref="m" lane="-2" offset="0s" start="3s" duration="2s"/>
    </clip>
    <transition name="Fade to black" offset="15s" duration="1s"/>
  </spine></sequence></project></event></library>
</fcpxml>"#.to_string()),
        ("more.xml", r#"<?xml version="1.0" encoding="UTF-8"?>
<xmeml version="5">
  <sequence><name>Mixed</name><rate><timebase>25</timebase></rate>
    <media>
      <video>
        <track><locked>TRUE</locked>
          <clipitem id="c1"><name>Wide</name><start>0</start><end>50</end><in>0</in><out>100</out>
            <rate><timebase>50</timebase></rate>
            <file id="f1"><name>wide.mxf</name><pathurl>file://localhost/D:/Media/wide.mxf</pathurl><duration>1000</duration>
              <rate><timebase>50</timebase></rate><media><video/><audio/></media></file>
            <filter><effect><name>Basic Motion</name><effectid>basic</effectid>
              <parameter><parameterid>scale</parameterid><value>120</value></parameter></effect></filter>
          </clipitem>
          <transitionitem><start>50</start><end>60</end><alignment>end-black</alignment>
            <effect><name>Push Slide</name></effect></transitionitem>
          <clipitem id="c2"><name>Reverse</name><start>70</start><end>90</end><in>40</in><out>20</out>
            <file id="f1"/>
            <filter><effect><name>Time Remap</name><effectid>timeremap</effectid>
              <parameter><parameterid>speed</parameterid><value>-100</value></parameter></effect></filter>
            <filter><effect><name>Opacity</name><effectid>opacity</effectid>
              <parameter><parameterid>opacity</parameterid><keyframe><value>20</value></keyframe><keyframe><value>80</value></keyframe></parameter></effect></filter>
          </clipitem>
          <generatoritem id="g1"><name>Slug</name><start>90</start><end>100</end><effect><name>Slug</name></effect></generatoritem>
          <clipitem id="c3"><name>Title</name><start>100</start><end>120</end><file id="f9"><name>t.prtl</name></file></clipitem>
        </track>
        <track><enabled>FALSE</enabled>
          <clipitem id="c4"><name>Hidden</name><start>0</start><end>25</end><in>0</in><out>25</out>
            <file id="f2"><name>song.wav</name><pathurl>file://localhost/D:/Media/song.wav</pathurl><media><audio/></media></file></clipitem>
        </track>
      </video>
      <audio>
        <track><enabled>FALSE</enabled>
          <clipitem id="c5"><name>Song</name><start>10</start><end>60</end><in>0</in><out>50</out><file id="f2"/></clipitem>
        </track>
      </audio>
    </media>
    <marker><name></name><comment>Only a comment</comment><in>30</in></marker>
  </sequence>
  <sequence><name>Unused</name><media/></sequence>
</xmeml>"#.to_string()),
        ("more.edl", "TITLE: Wipes\nFCM: NON-DROP FRAME\n\n\
001  BL       V     C        00:00:00:00 00:00:00:00 01:00:00:00 01:00:00:00\n\
001  REEL1    V     D    025 00:00:10:00 00:00:14:00 01:00:00:00 01:00:04:00\n\
* TO CLIP NAME: one.mov\n\
002  REEL2    A2    C        00:00:00:00 00:00:02:00 01:00:04:00 01:00:06:00\n\
* SOURCE FILE: C:/Footage/two.wav\n\
003  REEL1    B     W001 010 00:00:20:00 00:00:22:00 01:00:04:00 01:00:06:00\n\
004  BL       V     D    012 00:00:00:00 00:00:01:00 01:00:06:00 01:00:07:00\n\
005  PIC      V     C        00:00:00:00 00:00:03:00 01:00:07:00 01:00:08:00\n\
* CLIP NAME: still.png\n\
M2   REEL1       -25.0                00:00:20:00\n".to_string()),
    ]
}

/// Imports a file with both; false when Rust refused XML that Swift read (only allowed with `damaged`).
fn check(swift: &mut Swift, name: &str, text: &str, frame_rate: Option<FrameRate>, damaged: bool) -> bool {
    let dir = std::env::temp_dir().join(format!("imports-agree-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    // Each file its own name: the tests run at the same time.
    static COUNT: AtomicUsize = AtomicUsize::new(0);
    let path = dir.join(COUNT.fetch_add(1, Ordering::Relaxed).to_string()).join(name);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, text).unwrap();
    let mut request = json!({"op": "importProject", "path": path.to_str().unwrap()});
    if let Some(r) = frame_rate { request["frameRate"] = json!(r); }
    let swift_answer = swift.send(&request);
    let rust = import_project(text.as_bytes(), name, frame_rate);
    let Ok(rust) = rust else {
        let error = rust.unwrap_err();
        // Foundation's XML parser on Linux sometimes keeps what it read before a fault in the XML, silently; the
        // Rust reader refuses any such file.
        if damaged && matches!(error, ImportError::Unreadable(_)) && swift_answer["ok"] == true { return false; }
        assert_eq!(swift_answer["ok"], false, "{name}: Rust refused ({error:?}), Swift read it\n{text}");
        return true;
    };
    assert_eq!(swift_answer["ok"], true, "{name}: Swift refused ({}), Rust read it\n{text}", swift_answer["error"]);
    assert_eq!(rust.project.problems(), Vec::<String>::new(), "{name}");
    let swift_project: Project = serde_json::from_value(swift_answer["state"]["project"].clone()).unwrap();
    let a = comparable(&rust.project, &imported_json(&rust));
    let b = comparable(&swift_project, &swift_answer["imported"]);
    if a != b {
        let pretty = |v: &Value| serde_json::to_string_pretty(v).unwrap();
        let (pa, pb) = (pretty(&a), pretty(&b));
        let line = pa.lines().zip(pb.lines()).position(|(x, y)| x != y).unwrap_or(0);
        let around = |p: &str| p.lines().skip(line.saturating_sub(12)).take(24).collect::<Vec<_>>().join("\n");
        panic!("{name}: the projects differ\n--- rust\n{}\n--- swift\n{}\n--- file\n{text}", around(&pa), around(&pb));
    }
    assert_eq!(json!(rust.warnings), swift_answer["warnings"], "{name}: the warnings differ\n{text}");
    std::fs::remove_dir_all(path.parent().unwrap()).ok();
    true
}

#[test]
fn imported_files_give_the_same_project_in_rust_and_swift() {
    let Some(mut swift) = Swift::start() else { return };
    for name in ["holiday.fcpxml", "lanes.fcpxml", "premiere.xml", "film.xml", "trailer.edl", "cut.edl", "odd.fcpxml"] {
        check(&mut swift, name, sample(name), None, false);
    }
    check(&mut swift, "cut.edl", sample("cut.edl"), Some(FrameRate::FPS30), false);
    check(&mut swift, "trailer.edl", sample("trailer.edl"), Some(FrameRate::FPS25), false);
    for (name, text) in extra_samples() { check(&mut swift, name, &text, None, false); }
    // Files that aren't timelines are refused by both.
    check(&mut swift, "a.txt", "nothing here", None, false);
    check(&mut swift, "a.fcpxml", "<fcpxml version=\"1.10\"><resources/></fcpxml>", None, false);
    check(&mut swift, "a.edl", "TITLE: x\n", None, false);
}

/// Damaged copies of the samples (lines dropped, numbers changed): where both sides read one, the same project.
#[test]
fn damaged_files_give_the_same_project_in_rust_and_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let mut state: u64 = std::env::var("IMPORT_AGREE_SEED").ok().and_then(|v| v.parse().ok()).unwrap_or(7);
    let mut next = move || { state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); state >> 33 };
    let names = ["holiday.fcpxml", "premiere.xml", "trailer.edl", "lanes.fcpxml", "film.xml", "cut.edl"];
    let numbers = ["0", "-1", "1", "999999999999999999", "-5", "7/3s", "24", "30000", "2.5", "NaN", "1e300", "1/0s"];
    let runs: usize = std::env::var("IMPORT_AGREE_RUNS").ok().and_then(|v| v.parse().ok()).unwrap_or(200);
    let mut compared = 0;
    for _ in 0..runs {
        let name = names[next() as usize % names.len()];
        let mut lines: Vec<String> = sample(name).split('\n').map(str::to_string).collect();
        for _ in 0..1 + next() % 3 {
            let i = next() as usize % lines.len();
            if next() % 2 == 0 {
                lines.remove(i);
            } else if let Some(start) = lines[i].find(|c: char| c.is_ascii_digit()) {
                let end = start + lines[i][start..].find(|c: char| !c.is_ascii_digit()).unwrap_or(lines[i].len() - start);
                lines[i].replace_range(start..end, numbers[next() as usize % numbers.len()]);
            }
        }
        if check(&mut swift, name, &lines.join("\n"), None, true) { compared += 1; }
    }
    eprintln!("{compared} of {runs} damaged files compared");
    assert!(compared > runs / 2, "only {compared} of {runs} compared");
}
