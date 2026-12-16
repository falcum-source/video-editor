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

/// A number around a range of `low…high`, now and then past either end.
fn around(rng: &mut Rng, low: f64, high: f64) -> f64 { low + (rng.unit() * 1.4 - 0.2) * (high - low) }

fn rgba(rng: &mut Rng) -> Value {
    json!({"red": around(rng, 0.0, 1.0), "green": around(rng, 0.0, 1.0), "blue": around(rng, 0.0, 1.0), "alpha": around(rng, 0.0, 1.0)})
}

/// A title's content with every field, numbers and colours now and then out of range.
fn title_content(rng: &mut Rng) -> Value {
    let texts = ["Hello", "Two\nlines", "", "\n\nThird line first", "A very long title that goes on well past forty characters", "Ünïcødé ✨"];
    let mut t = json!({
        "text": rng.pick(&texts), "fontName": rng.pick(&["Futura-Medium", "HelveticaNeue-Bold", "NoSuchFont"]),
        "size": around(rng, 0.0, 0.5), "color": rgba(rng), "alignment": rng.pick(&["leading", "center", "trailing"]),
        "background": rgba(rng),
    });
    if rng.chance(70) {
        t["backgroundStyle"] = json!(rng.pick(&["none", "box", "pill"]));
        t["outlineWidth"] = json!(around(rng, 0.0, 0.5));
        t["shadowRadius"] = json!(around(rng, 0.0, 2.0));
        t["shadowOffsetX"] = json!(around(rng, -1.0, 1.0));
        t["shadowOffsetY"] = json!(around(rng, -1.0, 1.0));
        t["uppercase"] = json!(rng.chance(30));
        t["animation"] = json!({
            "inStyle": rng.pick(&["none", "fade", "pop", "scaleUp", "slideUp", "bounce", "typewriter", "wordPop", "karaoke", "punch", "snap", "wordSnap"]),
            "outStyle": rng.pick(&["none", "fade", "pop", "slideDown"]),
            "inDuration": rng.offset(14), "outDuration": rng.offset(14),
        });
        let words: Vec<Value> = (0..rng.below(4)).map(|_| json!({"text": "w", "start": rng.offset(3), "duration": rng.offset(2),
                                                                  "emphasis": rng.chance(30)})).collect();
        t["words"] = json!(words);
    }
    for key in ["outline", "shadow", "highlight", "highlightBackground", "emphasisColor", "extrude", "glow"] {
        if rng.chance(30) { t[key] = rgba(rng); }
    }
    // The extrusion's offsets and the glow's spread, past their ranges now and then.
    for (key, low, high) in [("extrudeOffsetX", -1.0, 1.0), ("extrudeOffsetY", -1.0, 1.0), ("glowRadius", 0.0, 2.0)] {
        if rng.chance(30) { t[key] = json!(around(rng, low, high)); }
    }
    t
}

fn curve_points(rng: &mut Rng, y_high: f64) -> Value {
    let points: Vec<Value> = (0..rng.below(20)).map(|_| {
        let x = match rng.below(6) { 0 => 1.0, 1 => 0.0, 2 => 0.5, _ => around(rng, 0.0, 1.0) };
        json!({"x": x, "y": around(rng, 0.0, y_high)})
    }).collect();
    json!({"points": points})
}

/// A frame's colours for Auto: a cast and a brightness, with tones spread round them and noise; now and then
/// nothing, all black or values past 0…1.
fn frame_colors(rng: &mut Rng) -> Value {
    if rng.chance(5) { return json!([]); }
    let cast = [0.8 + rng.unit() * 0.4, 0.8 + rng.unit() * 0.4, 0.8 + rng.unit() * 0.4];
    let (level, spread) = (rng.unit() * 1.4, rng.unit());
    let n = 10 + rng.below(150);
    let colors: Vec<Value> = (0..n).map(|_| {
        if rng.chance(3) { return json!([rng.unit() * 1.4 - 0.2, rng.unit(), rng.unit() * 1.3]); }
        let t = level * (1.0 - spread / 2.0 + spread * rng.unit());
        json!(cast.map(|c| c * t + (rng.unit() - 0.5) * 0.04))
    }).collect();
    json!(colors)
}

fn wheel(rng: &mut Rng) -> Value {
    json!({"red": around(rng, -1.0, 1.0), "green": around(rng, -1.0, 1.0), "blue": around(rng, -1.0, 1.0), "luma": around(rng, -1.0, 1.0)})
}

fn lab_stats(rng: &mut Rng) -> Value {
    json!({"mean": [rng.unit() * 100.0, rng.unit() * 50.0 - 25.0, rng.unit() * 50.0 - 25.0],
           "deviation": [rng.unit() * 30.0, rng.unit() * 20.0, rng.unit() * 20.0]})
}

fn color_match(rng: &mut Rng) -> Value {
    json!({"source": lab_stats(rng), "target": lab_stats(rng), "strength": around(rng, 0.0, 1.0), "matchesLightness": rng.chance(50)})
}

/// A grade with any of its parts, values now and then out of range.
fn grade(rng: &mut Rng) -> Value {
    let mut g = json!({});
    if rng.chance(60) {
        let mut curves = json!({});
        for key in ["luma", "red", "green", "blue"] { if rng.chance(50) { curves[key] = curve_points(rng, 1.0); } }
        if rng.chance(50) { curves["hueVsSaturation"] = curve_points(rng, 2.0); }
        for key in ["hueVsHue", "hueVsLuma", "lumaVsSaturation", "saturationVsSaturation"] {
            if rng.chance(30) { curves[key] = curve_points(rng, 2.0); }
        }
        g["curves"] = curves;
    }
    for key in ["lift", "gamma", "gain"] { if rng.chance(50) { g[key] = wheel(rng); } }
    if rng.chance(40) {
        let mut s = json!({});
        for (key, low, high) in [("hue", -400.0, 800.0), ("hueRange", 0.0, 180.0), ("hueSoftness", 0.0, 180.0),
                                 ("saturationLow", 0.0, 1.0), ("saturationHigh", 0.0, 1.0), ("saturationSoftness", 0.0, 1.0),
                                 ("lumaLow", 0.0, 1.0), ("lumaHigh", 0.0, 1.0), ("lumaSoftness", 0.0, 1.0),
                                 ("hueShift", -180.0, 180.0), ("saturation", 0.0, 2.0), ("brightness", -1.0, 1.0)] {
            if rng.chance(50) { s[key] = json!(around(rng, low, high)); }
        }
        if rng.chance(30) { s["invert"] = json!(true); }
        if rng.chance(20) { s["showMask"] = json!(true); }
        if rng.chance(40) { s["maskPreview"] = json!(rng.pick(&["colorOnGray", "colorOnBlack", "whiteOnBlack", "future"])); }
        for (key, low, high) in [("blur", 0.0, 1.0), ("temperature", -1.0, 1.0), ("tint", -1.0, 1.0), ("contrast", -1.0, 1.0)] {
            if rng.chance(30) { s[key] = json!(around(rng, low, high)); }
        }
        g["secondary"] = s;
    }
    if rng.chance(25) {
        // Several secondaries (now and then the list beside a single one, which the list wins over; or an empty list).
        let list: Vec<Value> = (0..rng.below(4)).map(|_| {
            let mut s = json!({"hue": around(rng, 0.0, 360.0), "hueRange": around(rng, 0.0, 90.0), "hueShift": around(rng, -180.0, 180.0),
                               "saturation": around(rng, 0.0, 2.0), "brightness": around(rng, -1.0, 1.0)});
            if rng.chance(30) { s["temperature"] = json!(around(rng, -1.0, 1.0)); }
            if rng.chance(15) { s["showMask"] = json!(true); }
            s
        }).collect();
        g["secondaries"] = json!(list);
    }
    if rng.chance(25) { g["match"] = color_match(rng); }
    if rng.chance(40) {
        g["tone"] = json!({"highlights": around(rng, -1.0, 1.0), "shadows": around(rng, -1.0, 1.0),
                           "whites": around(rng, -1.0, 1.0), "blacks": around(rng, -1.0, 1.0)});
    }
    if rng.chance(40) {
        let mut c = json!({"vibrance": around(rng, -1.0, 1.0), "fadedFilm": around(rng, 0.0, 1.0), "sharpen": around(rng, -1.0, 1.0)});
        if rng.chance(60) {
            c["shadowTintHue"] = json!(around(rng, -100.0, 500.0));
            c["shadowTintAmount"] = json!(around(rng, 0.0, 1.0));
            c["highlightTintHue"] = json!(around(rng, -100.0, 500.0));
            c["highlightTintAmount"] = json!(around(rng, 0.0, 1.0));
            c["tintBalance"] = json!(around(rng, -1.0, 1.0));
        }
        g["creative"] = c;
    }
    if rng.chance(35) {
        g["vignette"] = json!({"amount": around(rng, -1.0, 1.0), "midpoint": around(rng, 0.0, 1.0),
                               "roundness": around(rng, -1.0, 1.0), "feather": around(rng, 0.0, 1.0)});
    }
    if rng.chance(25) {
        // Out of order, repeated, and a name from a newer version: both sides keep the known ones, in order, once.
        let names = ["tone", "creative", "curves", "wheels", "secondary", "vignette", "future"];
        let off: Vec<&str> = (0..1 + rng.below(4)).map(|_| rng.pick(&names)).collect();
        g["off"] = json!(off);
    }
    g
}

fn lut(rng: &mut Rng) -> Value {
    let mut l = json!({"id": rng.pick(&["builtin.tealOrange", "builtin.mono", "", "8A3C2F1E-0000-4000-8000-000000000001"]),
                       "name": "Look", "intensity": around(rng, 0.0, 1.0)});
    if rng.chance(30) {
        let keys: Vec<Value> = (0..rng.below(4)).map(|_| json!({"time": rng.time(1) * 3, "value": around(rng, 0.0, 1.0),
                                                                 "easing": easing(rng)})).collect();
        l["intensityKeyframes"] = json!(keys);
    }
    l
}

/// A whole mask, as `updateMask` sends it: numbers now and then out of range.
fn mask(rng: &mut Rng) -> Value {
    let mut m = json!({"id": "00000000-0000-0000-0000-000000000000", "shape": rng.pick(&["rectangle", "ellipse"]),
                       "inverted": rng.chance(40), "mode": rng.pick(&["cut", "blur", "pixelate"]), "amount": around(rng, 1.0, 200.0)});
    for (key, low, high) in [("centerX", -2.0, 2.0), ("centerY", -2.0, 2.0), ("width", 0.0, 4.0), ("height", 0.0, 4.0),
                             ("rotation", -400.0, 400.0), ("feather", 0.0, 500.0), ("roundness", 0.0, 1.0), ("opacity", 0.0, 1.0)] {
        if rng.chance(70) { m[key] = json!({"value": around(rng, low, high), "keyframes": []}); }
    }
    m
}

const COLOR_PARAMETERS: [&str; 16] = ["exposure", "contrast", "saturation", "temperature", "tint", "highlights", "shadows",
    "whites", "blacks", "vibrance", "fadedFilm", "sharpen", "vignetteAmount", "vignetteMidpoint", "vignetteRoundness", "vignetteFeather"];
const MASK_PARAMETERS: [&str; 8] = ["centerX", "centerY", "width", "height", "rotation", "feather", "roundness", "opacity"];
const CLIP_PROPERTIES: [&str; 6] = ["opacity", "volume", "scale", "x", "y", "rotation"];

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
    /// A compound clip as a list of one (for `copy` and `cut`).
    Compounds(usize),
    /// The Project panel: bins, smart bins, subclips, and items (media items, then subclips); several items by bit.
    Bin(usize), SmartBin(usize), Subclip(usize), Item(usize), Items(u32),
    /// Graphic clips, and the first shape of one.
    Graphic(usize), ShapeOf(usize),
    /// Title clips only; clips with a creative look only.
    Title(usize), WithLook(usize),
    /// Clips whose position follows a motion path.
    WithPath(usize),
    /// Clips at the same place and length on different tracks (what `link` takes), the i-th such set.
    Aligned(usize),
    /// An effect on a clip (its clip and one of its kind's settings come along: `concrete` sets all three), or a
    /// mask (with its clip).
    Effect(usize, usize), Mask(usize),
    /// The mixer: a submix; a send (with its track); an effect on a strip (with the strip and the k-th setting of
    /// its kind: `concrete` sets them all).
    Submix(usize), Send(usize), MixEffect(usize, usize),
    /// An audio effect on a clip, and one of its kind's settings, as `Effect`.
    AudioEffect(usize, usize),
    /// Clips on audio tracks (what a remix works on).
    Sound(usize),
    /// Video tracks holding only titles (captions tracks).
    CaptionTrack(usize),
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
        Target::Compounds(i) => return json!(resolve(project, Target::Compound(i)).as_str().map(|id| vec![id]).unwrap_or_default()),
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
        Target::CaptionTrack(i) => {
            let tracks: Vec<Id> = project.tracks.iter().filter(|t| t.kind == TrackKind::Video && !t.clips.is_empty()
                && t.clips.iter().all(|c| c.title.is_some())).map(|t| t.id).collect();
            tracks.get(i % tracks.len().max(1)).copied()
        }
        Target::Sound(i) => {
            let sounds: Vec<Id> = project.tracks.iter().filter(|t| t.kind == TrackKind::Audio).flat_map(|t| &t.clips).map(|c| c.id).collect();
            sounds.get(i % sounds.len().max(1)).copied()
        }
        Target::Title(i) => {
            let titles: Vec<&&Clip> = clips.iter().filter(|c| c.title.is_some()).collect();
            titles.get(i % titles.len().max(1)).map(|c| c.id)
        }
        Target::WithPath(i) => {
            let paths: Vec<&&Clip> = clips.iter().filter(|c| c.clip_keyframes().motion_path.is_some()).collect();
            paths.get(i % paths.len().max(1)).map(|c| c.id)
        }
        Target::WithLook(i) => {
            let looks: Vec<&&Clip> = clips.iter().filter(|c| c.color_adjustment().lut.is_some()).collect();
            looks.get(i % looks.len().max(1)).map(|c| c.id)
        }
        Target::Aligned(i) => {
            let mut sets: Vec<Vec<Id>> = vec![];
            for a in &clips {
                let set: Vec<Id> = clips.iter().filter(|b| b.start == a.start && b.duration == a.duration).map(|b| b.id).collect();
                if set.len() > 1 && !sets.contains(&set) { sets.push(set); }
            }
            return json!(sets.get(i % sets.len().max(1)).cloned().unwrap_or_default());
        }
        Target::Submix(i) => { let m = project.mix(); m.submixes.get(i % m.submixes.len().max(1)).map(|s| s.id) }
        Target::Effect(..) | Target::Mask(_) | Target::AudioEffect(..) | Target::Send(_) | Target::MixEffect(..) => unreachable!("set by concrete"),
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

/// Equal, but for numbers a hair apart: the last digit of a calculation can differ between the two languages'
/// maths libraries, and rounding to 13 digits (`canonical`) then sometimes lands on either side of a boundary.
fn same(a: &Value, b: &Value) -> bool {
    let number = |v: &Value| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse::<f64>().ok()));
    match (a, b) {
        (Value::Object(x), Value::Object(y)) => x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w))),
        (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(v, w)| same(v, w)),
        _ if a == b => true,
        _ => match (number(a), number(b)) {
            // Relative, with a floor for rounding noise around zero (a slope of 1e-15 one side, 9e-16 the other).
            (Some(x), Some(y)) => (x - y).abs() <= (1e-11 * x.abs().max(y.abs())).max(1e-12),
            _ => false,
        },
    }
}

fn comparable(project: &Project) -> Value {
    let mut ids = HashMap::new();
    let mut v = canonical(&serde_json::to_value(project).unwrap(), &mut ids);
    v.as_object_mut().unwrap().remove("id");
    v
}

/// `colors`: a.mp4's and b.mov's recorded colour (0: none saved, 1: SDR, 2: HLG, 3: PQ with Dolby Vision).
fn media(rate: Option<(i64, i64)>, streams: bool, colors: (usize, usize)) -> Value {
    let s = Time::PER_SECOND;
    let fr = |r: Option<(i64, i64)>| r.map(|(n, d)| json!({"numerator": n, "denominator": d}));
    let mut list = json!([
        {"id": Id::new(), "name": "a.mp4", "kind": "video", "fileName": "a.mp4", "duration": 10 * s + 12345,
         "width": 1280, "height": 720, "hasAudio": true, "frameRate": fr(rate)},
        {"id": Id::new(), "name": "b.mov", "kind": "video", "fileName": "b.mov", "duration": 6 * s,
         "width": 1920, "height": 1080, "hasAudio": false},
        {"id": Id::new(), "name": "c.m4a", "kind": "audio", "fileName": "c.m4a", "duration": 7 * s + s / 3,
         "width": 0, "height": 0, "hasAudio": true},
        {"id": Id::new(), "name": "d.png", "kind": "image", "fileName": "d.png", "duration": 0,
         "width": 800, "height": 600, "hasAudio": false},
    ]);
    let color = |c: usize| match c {
        1 => json!({"transfer": "sdr", "primaries": "rec709", "dolbyVision": false, "bitDepth": 8}),
        2 => json!({"transfer": "hlg", "primaries": "rec2020", "dolbyVision": false, "bitDepth": 10}),
        _ => json!({"transfer": "pq", "primaries": "rec2020", "dolbyVision": true, "bitDepth": 10}),
    };
    if colors.0 > 0 { list[0]["color"] = color(colors.0); }
    if colors.1 > 0 { list[1]["color"] = color(colors.1); }
    if streams {
        // A game recording's three sound tracks, and a two-track sound file.
        let stream = |i: i64, name: &str, channels: i64| json!({"index": i, "trackID": i + 2, "channels": channels, "name": name,
                                                                "duration": 10 * s, "enabled": true});
        list[0]["audioStreams"] = json!([stream(0, "Game", 2), stream(1, "Mic", 1), stream(2, "Discord", 2)]);
        list[2]["audioStreams"] = json!([stream(0, "Music", 2), stream(1, "Voice", 1)]);
    }
    list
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
    // Where on its clip a keyframe edit goes: a share of the clip's length ("at", turned into a time by `concrete`),
    // now and then just past either end; else anywhere on the timeline.
    let at = |rng: &mut Rng, request: &mut Value| {
        if rng.chance(85) { request["at"] = json!(rng.unit() * 1.1 - 0.05) } else { request["time"] = json!(rng.time(30)) }
    };
    match rng.below(128) {
        // Media past the first four are adjustment layers and nested sequences.
        0 | 1 => {
            let media = match rng.below(8) {
                0 => Target::SequenceMedia(rng.below(4)),
                1 | 2 => Target::MulticamMedia(rng.below(4)),
                _ => Target::Media(rng.below(8)),
            };
            let mut request = json!({"op": "place", "time": rng.time(30)});
            if rng.chance(30) { request["streams"] = json!(rng.pick(&["separate", "merged"])); }
            (request, vec![("mediaID", media)])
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
            let ids: Vec<&str> = EffectPreset::built_in().iter().map(|p| p.id).chain(["noSuchPreset"]).collect();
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
        // Effects.
        48 | 49 => {
            let kinds: Vec<&str> = editor_core::effects::EFFECTS.iter().map(|k| k.raw).chain(["sparkle", "unsupported"]).collect();
            (json!({"op": "addEffect", "effectKind": rng.pick(&kinds)}), vec![("clipID", clip)])
        }
        50 => {
            let effect = vec![("effect", Target::Effect(rng.below(20), rng.below(8)))];
            match rng.below(3) {
                0 => (json!({"op": "removeEffect"}), effect),
                1 => (json!({"op": "moveEffect", "index": rng.below(6) as i64 - 1}), effect),
                _ => (json!({"op": "setEffectEnabled", "enabled": rng.chance(50)}), effect),
            }
        }
        51 | 52 => {
            let mut request = json!({"op": "setEffectParameter", "value": match rng.below(3) { 0 => rng.unit(), 1 => rng.unit() * 100.0, _ => around(rng, -500.0, 1500.0) }});
            if rng.chance(70) { at(rng, &mut request); }
            if rng.chance(5) { request["key"] = json!("nothing"); }
            (request, vec![("effect", Target::Effect(rng.below(20), rng.below(8)))])
        }
        53 => {
            let mut request = match rng.below(3) {
                0 => json!({"op": "setEffectKeyframing", "on": rng.chance(65)}),
                1 => json!({"op": "setEffectKeyframeEasing", "easing": easing(rng)}),
                _ => json!({"op": "removeEffectKeyframe"}),
            };
            at(rng, &mut request);
            (request, vec![("effect", Target::Effect(rng.below(20), rng.below(8)))])
        }
        // A clip's own keyframes.
        54 | 55 => {
            let property = if rng.chance(3) { "loudness" } else { rng.pick(&CLIP_PROPERTIES) };
            let mut request = match rng.below(6) {
                0 | 1 | 2 => {
                    let mut r = json!({"op": "setKeyframe", "property": property, "value": around(rng, -2.0, 4.0)});
                    if rng.chance(60) { r["easing"] = easing(rng); }
                    r
                }
                3 => json!({"op": "setKeyframeEasing", "property": property, "easing": easing(rng)}),
                4 => json!({"op": "removeKeyframe", "property": property}),
                _ => json!({"op": "clearKeyframes", "property": property}),
            };
            if request["op"] != "clearKeyframes" { at(rng, &mut request); }
            (request, vec![("clipID", clip)])
        }
        // Blend modes and masks.
        56 => if rng.chance(40) {
            let modes = ["normal", "multiply", "screen", "overlay", "softLight", "difference", "luminosity"];
            (json!({"op": "setBlendMode", "blendMode": rng.pick(&modes)}), vec![("clipID", clip)])
        } else {
            (json!({"op": "addMask", "shape": rng.pick(&["rectangle", "ellipse"])}), vec![("clipID", clip)])
        },
        57 | 58 => {
            let parameter = if rng.chance(3) { "radius" } else { rng.pick(&MASK_PARAMETERS) };
            let mut request = match rng.below(8) {
                0 => json!({"op": "removeMask"}),
                1 => json!({"op": "updateMask", "mask": mask(rng)}),
                2 | 3 => json!({"op": "setMaskParameter", "parameter": parameter, "value": around(rng, -3.0, 5.0)}),
                4 | 5 => {
                    let mut r = json!({"op": "setMaskKeyframe", "parameter": parameter, "value": around(rng, -3.0, 5.0)});
                    if rng.chance(50) { r["easing"] = easing(rng); }
                    r
                }
                6 => json!({"op": "setMaskKeyframeEasing", "parameter": parameter, "easing": easing(rng)}),
                _ => json!({"op": if rng.chance(50) { "removeMaskKeyframe" } else { "clearMaskKeyframes" }, "parameter": parameter}),
            };
            let op = request["op"].as_str().unwrap().to_string();
            if op == "setMaskParameter" { if rng.chance(70) { at(rng, &mut request); } }
            else if op != "removeMask" && op != "updateMask" && op != "clearMaskKeyframes" { at(rng, &mut request); }
            (request, vec![("mask", Target::Mask(rng.below(20)))])
        }
        // Titles.
        59 => if rng.chance(45) {
            let mut request = json!({"op": "insertTitle", "time": rng.time(30), "mode": modes[rng.below(3)]});
            if rng.chance(70) { request["title"] = title_content(rng); }
            if rng.chance(60) { request["duration"] = json!(rng.time(8)); }
            (request, vec![("trackID", Target::Track(rng.below(8)))])
        } else {
            let target = if rng.chance(85) { Target::Title(rng.below(6)) } else { clip };
            (json!({"op": "setTitle", "title": title_content(rng)}), vec![("clipID", target)])
        },
        // Project settings and links.
        62 => {
            let mut request = json!({"op": "changeSettings"});
            if rng.chance(70) {
                let rates = [(24, 1), (25, 1), (30, 1), (60, 1), (24000, 1001), (30000, 1001), (60000, 1001), (50, 1)];
                let (n, d) = rng.pick(&rates);
                request["frameRate"] = json!({"numerator": n, "denominator": d});
            }
            if rng.chance(40) {
                request["width"] = json!(rng.pick(&[1280, 1920, 1080, 3840, 0]));
                request["height"] = json!(rng.pick(&[720, 1080, 1920, 2160, -1]));
            }
            (request, vec![])
        }
        63 => {
            let target = if rng.chance(70) { Target::Aligned(rng.below(4)) } else { Target::Clips((rng.next() as u32) & 0x3f) };
            (json!({"op": "link"}), vec![("clipIDs", target)])
        }
        // Colour.
        60 => {
            let mut request = match rng.below(6) {
                0 | 1 => json!({"op": "setLUT", "lut": if rng.chance(80) { lut(rng) } else { Value::Null }}),
                2 => json!({"op": "setLUTIntensity", "value": around(rng, 0.0, 1.0)}),
                3 => json!({"op": "setLUTIntensityKeyframing", "on": rng.chance(65)}),
                4 => json!({"op": "setLUTIntensityKeyframeEasing", "easing": easing(rng)}),
                _ => json!({"op": "removeLUTIntensityKeyframe"}),
            };
            let op = request["op"].as_str().unwrap().to_string();
            if op != "setLUT" && (op != "setLUTIntensity" || rng.chance(70)) { at(rng, &mut request); }
            let target = if op != "setLUT" && rng.chance(80) { Target::WithLook(rng.below(6)) } else { clip };
            (request, vec![("clipID", target)])
        }
        // The Lumetri maths on one colour: both sides must give the same numbers.
        94 | 95 => {
            let grade = loop {
                let g = grade(rng);
                if ["tone", "creative", "vignette", "curves", "secondary"].iter().any(|k| g.get(k).is_some()) { break g }
            };
            if rng.chance(30) {
                // Auto: a frame measured on each side, or statistics given straight (odd ones too).
                let mut request = json!({"op": "autoTone", "colors": frame_colors(rng)});
                if rng.chance(25) {
                    let histogram: Vec<f64> = (0..rng.below(300)).map(|_| if rng.chance(70) { 0.0 } else { (rng.unit() * 50.0).floor() - 2.0 }).collect();
                    let grey = |rng: &mut Rng| json!([rng.unit(), rng.unit(), rng.unit()]);
                    request["colorStats"] = json!({"lumaHistogram": histogram, "shadows": grey(rng), "midtones": grey(rng), "highlights": grey(rng)});
                }
                return (request, vec![]);
            }
            if rng.chance(30) {
                // The eyedropper: a few colours sampled from the picture, some grey, now and then none.
                let colors: Vec<Value> = (0..rng.below(6)).map(|_| if rng.chance(20) {
                    let v = rng.unit(); json!([v, v, v])
                } else {
                    json!([rng.unit() * 1.2 - 0.1, rng.unit(), rng.unit()])
                }).collect();
                return (json!({"op": "pickSecondary", "colors": colors, "grade": grade}), vec![]);
            }
            (json!({"op": "lumetri", "grade": grade, "rgb": [rng.unit() * 1.2 - 0.1, rng.unit(), rng.unit()],
                    "point": {"x": rng.unit() - 0.5, "y": rng.unit() - 0.5}, "aspect": rng.pick(&[16.0 / 9.0, 1.0, 9.0 / 16.0])}), vec![])
        }
        61 => if rng.chance(70) {
            (json!({"op": "setGrade", "grade": grade(rng)}), vec![("clipID", clip)])
        } else {
            (json!({"op": "setColorMatch", "colorMatch": if rng.chance(75) { color_match(rng) } else { Value::Null }}), vec![("clipID", clip)])
        },
        64..=93 => random_newer_request(rng),
        // Audio effects.
        96 => {
            let kinds: Vec<&str> = editor_core::audio_effects::AUDIO_EFFECTS.iter().map(|k| k.raw).chain(["unsupported"]).collect();
            (json!({"op": "addAudioEffect", "effectKind": rng.pick(&kinds)}), vec![("clipID", clip)])
        }
        97 => {
            let effect = vec![("audioEffect", Target::AudioEffect(rng.below(20), rng.below(8)))];
            match rng.below(5) {
                0 => (json!({"op": "removeAudioEffect"}), effect),
                1 => (json!({"op": "moveAudioEffect", "index": rng.below(6) as i64 - 1}), effect),
                2 => {
                    let moods: Vec<&str> = editor_core::audio_effects::SOUND_MOODS.iter().copied().chain(["unknownMood"]).collect();
                    (json!({"op": "setSoundMood", "mood": rng.pick(&moods)}), effect)
                }
                3 => {
                    let mics: Vec<&str> = editor_core::audio_effects::VOICE_MICS.iter().copied().chain(["unknownMic"]).collect();
                    (json!({"op": "setVoiceMic", "voiceMic": rng.pick(&mics)}), effect)
                }
                _ => (json!({"op": "setAudioEffectEnabled", "enabled": rng.chance(50)}), effect),
            }
        }
        98 => {
            let mut request = if rng.chance(65) {
                let value = match rng.below(3) { 0 => rng.unit(), 1 => around(rng, -60.0, 24.0), _ => around(rng, -500.0, 20000.0) };
                let mut r = json!({"op": "setAudioEffectParameter", "value": value});
                if rng.chance(5) { r["key"] = json!("nothing"); }
                r
            } else {
                json!({"op": "setAudioEffectKeyframing", "on": rng.chance(65)})
            };
            if request["op"] == "setAudioEffectKeyframing" || rng.chance(70) { at(rng, &mut request); }
            (request, vec![("audioEffect", Target::AudioEffect(rng.below(20), rng.below(8)))])
        }
        99..=110 => random_graph_request(rng),
        // Remix: a plan of a few pieces of the clip's file (shares of its length, made into times on each side).
        123..=127 => random_caption_request(rng),
        // HDR: the project's dynamic range, then what is suggested and drawn; a clip's tone mapping.
        121 => {
            if rng.chance(50) { return (json!({"op": "hdrState"}), vec![]); }
            (json!({"op": "setDynamicRange", "dynamicRange": rng.pick(&["sdr", "hlg", "pq"])}), vec![])
        }
        122 => {
            let method = if rng.chance(20) { Value::Null } else { json!(rng.pick(&["automatic", "natural", "highlights", "clip"])) };
            (json!({"op": "setToneMapping", "toneMapping": method}), vec![("clipID", clip)])
        }
        // Sync lock: on and off, so ripples meet sync-locked tracks.
        119 | 120 => (json!({"op": "setTrack", "syncLocked": rng.chance(70)}), vec![("trackID", Target::Track(rng.below(8)))]),
        111..=114 => {
            let pieces: Vec<(f64, f64)> = (0..1 + rng.below(4)).map(|_| { let a = rng.unit() * 0.8; (a, (a + 0.05 + rng.unit() * 0.4).min(1.05)) }).collect();
            let mut r = json!({"op": "applyMusicRemix", "remixPieces": pieces,
                               "crossfade": rng.pick(&["none", "short", "beat"]), "beat": rng.time(1)});
            if rng.chance(40) { r["time"] = json!(rng.time(30)); }
            (r, vec![("clipID", if rng.chance(80) { Target::Sound(rng.below(8)) } else { clip })])
        }
        // Colour keyframes, and what the colour is at a time.
        115..=118 => {
            if rng.chance(12) {
                // A clip's colour as a small table, now and then at a time (animated numbers taken there).
                let mut request = json!({"op": "exportLUT", "lutSize": 2 + rng.below(4)});
                if rng.chance(50) { at(rng, &mut request); }
                return (request, vec![("clipID", if rng.chance(30) { Target::Clip(rng.below(6)) } else { clip })]);
            }
            if rng.chance(15) {
                let mut request = json!({"op": "applyAutoTone", "colors": frame_colors(rng)});
                if rng.chance(70) { at(rng, &mut request); }
                return (request, vec![("clipID", if rng.chance(30) { Target::Clip(rng.below(6)) } else { clip })]);
            }
            let mut request = match rng.below(9) {
                0..=2 => json!({"op": "setColorValue", "value": around(rng, -3.0, 3.0)}),
                3 | 4 => json!({"op": "setColorKeyframing", "on": rng.chance(70)}),
                5 => json!({"op": "setColorKeyframeEasing", "easing": easing(rng)}),
                6 => json!({"op": "removeColorKeyframe"}),
                _ => json!({"op": "colorAt"}),
            };
            request["parameter"] = json!(if rng.chance(2) { "future" } else { rng.pick(&COLOR_PARAMETERS) });
            if request["op"] != "setColorValue" || rng.chance(75) { at(rng, &mut request); }
            (request, vec![("clipID", if rng.chance(30) { Target::Clip(rng.below(6)) } else { clip })])
        }
        _ => {
            // Fades, volume, opacity and position through setClip: built on each side from its own clip.
            // Now and then its colour too (values out of range on purpose), and new words for a title.
            let mut request = json!({"op": "setClip", "name": "Adjust", "volume": rng.unit() * 5.0, "opacity": rng.unit() * 1.2,
                    "fadeIn": rng.time(4), "fadeOut": (rng.unit() * 4.0 * s as f64) as i64, "x": rng.unit() - 0.5});
            if rng.chance(40) {
                request["color"] = json!({"exposure": around(rng, -3.0, 3.0), "contrast": around(rng, 0.0, 2.0),
                    "saturation": around(rng, 0.0, 2.0), "temperature": around(rng, -1.0, 1.0), "tint": around(rng, -1.0, 1.0)});
                if rng.chance(30) {
                    // Keyframes out of order, out of range, on one time twice, and for a number from a newer version.
                    let mut all = json!({});
                    for _ in 0..1 + rng.below(3) {
                        let name = if rng.chance(10) { "future" } else { rng.pick(&COLOR_PARAMETERS) };
                        let keys: Vec<Value> = (0..rng.below(4)).map(|_| json!({"time": rng.time(1) * 3, "value": rng.unit() * 8.0 - 4.0,
                            "easing": easing(rng)})).collect();
                        all[name] = json!(keys);
                    }
                    request["color"]["keyframes"] = all;
                }
            }
            if rng.chance(20) { request["title"] = title_content(rng); }
            (request, vec![("clip", clip)])
        }
    }
}

/// Words heard: sentences, commas, pauses, numbers with units, names, filler sounds, swear words, speakers.
fn random_words(rng: &mut Rng) -> Value {
    let vocabulary = ["so", "the", "game", "is", "on", "We", "went", "to", "New", "York,", "and", "then", "um,", "uh", "20",
                      "kills", "level", "5", "GTA", "6", "really?", "Yes!", "fucking", "shit,", "I", "think", "it's", "great.",
                      "$", "100", "percent", "a", "very", "long", "wordwithoutanyspaceatall", "okay.", "erm", "Hello", "World"];
    let mut t = rng.time(2);
    let speakers = rng.below(4) as i64;
    (0..3 + rng.below(40)).map(|_| {
        let duration = (rng.unit() * 0.5 * Time::PER_SECOND as f64) as i64 + 1;
        let mut w = json!({"text": rng.pick(&vocabulary), "start": t, "duration": duration});
        if rng.chance(30) { w["confidence"] = json!(rng.unit()); }
        if speakers > 0 && rng.chance(85) { w["speaker"] = json!(rng.below(speakers as usize) as i64); }
        t += duration + if rng.chance(15) { rng.time(1) } else { rng.time(1) / 8 };
        w
    }).collect()
}

/// A caption style: its limits, mode, clean-up, speakers' looks and a preset's look now and then.
fn random_caption_style(rng: &mut Rng) -> Value {
    let base = editor_core::captions::presets();
    let preset = &base[rng.below(base.len())];
    let mut style = serde_json::to_value(&preset.style).unwrap();
    if rng.chance(70) { style["maxCharactersPerLine"] = json!(4 + rng.below(40)); }
    if rng.chance(50) { style["maxLines"] = json!(rng.below(4)); }
    if rng.chance(50) { style["mode"] = json!(rng.pick(&["lines", "shortPhrases", "singleWord"])); }
    if rng.chance(40) { style["maxWordsPerCaption"] = json!(rng.below(6)); }
    if rng.chance(40) { style["closeGapsUnder"] = json!(rng.time(1)); }
    if rng.chance(30) { style["gapToSplit"] = json!(rng.time(2)); }
    if rng.chance(30) { style["minDuration"] = json!(rng.time(2)); style["maxDuration"] = json!(rng.time(6)); }
    style["keepNamesAndNumbersTogether"] = json!(rng.chance(70));
    style["cleanup"] = json!({"language": rng.pick(&["", "en", "nl-BE", "fr", "xx"]), "removeFillers": rng.chance(50),
        "profanity": rng.pick(&["off", "mask", "hide"]), "extraProfanity": if rng.chance(20) { json!(["great*"]) } else { json!([]) },
        "allowedWords": if rng.chance(20) { json!(["shit"]) } else { json!([]) }});
    if rng.chance(40) {
        style["speakerStyles"] = json!((0..rng.below(3)).map(|i| {
            let mut s = json!({"speaker": i as i64, "color": {"red": rng.unit(), "green": 0.5, "blue": 0.2, "alpha": 1.0},
                               "verticalPosition": rng.unit() - 0.5, "horizontalPosition": rng.unit() - 0.5});
            // The reference style's outline and glow in the speaker's colour, and a head to follow (out of order).
            if rng.chance(50) { s["outline"] = json!({"red": rng.unit(), "green": 0.1, "blue": 0.9, "alpha": 1.0}); }
            if rng.chance(30) { s["glow"] = json!({"red": 0.1, "green": rng.unit(), "blue": 0.9, "alpha": 0.8}); }
            if rng.chance(30) {
                let samples: Vec<Value> = (0..rng.below(4)).map(|_| json!({"time": rng.time(3), "box": {"centerX": rng.unit() - 0.5,
                    "centerY": rng.unit() - 0.5, "width": 0.1, "height": 0.2}, "confidence": rng.unit()})).collect();
                s["followPath"] = json!({"samples": samples});
            }
            s
        }).collect::<Vec<_>>());
    }
    if rng.chance(30) { style["followSpeaker"] = json!(true); }
    if rng.chance(30) { style["title"]["extrude"] = json!({"red": 0.0, "green": 0.0, "blue": 0.0, "alpha": 1.0}); }
    style
}

fn random_caption_request(rng: &mut Rng) -> (Value, Vec<(&'static str, Target)>) {
    let track = Target::CaptionTrack(rng.below(4));
    match rng.below(10) {
        0..=3 => {
            let mut r = json!({"op": "addCaptions", "captionWords": random_words(rng), "captionStyle": random_caption_style(rng)});
            if rng.chance(20) { r["name"] = json!("Captions (nl)"); }
            // A ready-made look by its id, each side's own: the presets must agree (the game-dialogue look often).
            if rng.chance(30) {
                let ids: Vec<&str> = editor_core::captions::presets().iter().map(|p| p.id).collect();
                r.as_object_mut().unwrap().remove("captionStyle");
                r["captionPreset"] = json!(if rng.chance(50) { "gameDialogue" } else { ids[rng.below(ids.len())] });
            }
            (r, vec![])
        }
        4 => (json!({"op": "restyleCaptions", "captionStyle": random_caption_style(rng)}), vec![("trackID", track)]),
        5 | 6 => (json!({"op": "resegmentCaptions", "captionStyle": random_caption_style(rng), "keepLooks": rng.chance(60)}), vec![("trackID", track)]),
        7 | 8 => {
            let mut r = json!({"op": "setCaptionSpeaker"});
            if rng.chance(80) { r["speaker"] = json!(rng.below(4) as i64); }
            if rng.chance(60) { r["captionStyle"] = random_caption_style(rng); }
            (r, vec![("clipID", Target::Title(rng.below(30)))])
        }
        _ => {
            let words = ["Bonjour tout le monde", "  ", "Une très longue traduction qui ne tient pas sur les lignes prévues pour elle",
                         "Oui!", "Le jeu, 20 kills"];
            let texts: Vec<&str> = (0..rng.below(12)).map(|_| rng.pick(&words)).collect();
            (json!({"op": "addTranslatedCaptions", "name": rng.pick(&["fr", " de ", ""]), "translations": texts, "translateTrack": true}),
             vec![("trackID", track)])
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

/// Requests for the keyframe graph (handles, interpolation, moving and pasting keyframes) and the motion path.
fn random_graph_request(rng: &mut Rng) -> (Value, Vec<(&'static str, Target)>) {
    // Where on its clip a keyframe edit goes: a share of the clip's length, turned into a time by `concrete`.
    let at = |rng: &mut Rng, request: &mut Value| {
        if rng.chance(85) { request["at"] = json!(rng.unit() * 1.1 - 0.05) } else { request["time"] = json!(rng.time(30)) }
    };
    let shares = |rng: &mut Rng| -> Value { json!((0..1 + rng.below(3)).map(|_| rng.unit() * 1.1 - 0.05).collect::<Vec<_>>()) };
    // A keyframed number to edit in the graph: a clip setting, an effect's or a mask's, or the look's intensity.
    let keyframed = |rng: &mut Rng, request: &mut Value| -> Vec<(&'static str, Target)> {
        match rng.below(12) {
            0..=4 => {
                request["keyframedKind"] = json!("clip");
                request["property"] = json!(rng.pick(&["x", "x", "y", "y", "opacity", "scale", "rotation", "volume"]));
                vec![("clipID", Target::Clip(rng.below(4)))]
            }
            5 | 6 => { request["keyframedKind"] = json!("effect"); vec![("effect", Target::Effect(rng.below(20), rng.below(8)))] }
            7 | 8 => {
                request["keyframedKind"] = json!("mask");
                request["parameter"] = json!(rng.pick(&MASK_PARAMETERS));
                vec![("mask", Target::Mask(rng.below(20)))]
            }
            9 => { request["keyframedKind"] = json!("lutIntensity"); vec![("clipID", Target::WithLook(rng.below(6)))] }
            _ => {
                request["keyframedKind"] = json!("color");
                request["parameter"] = json!(rng.pick(&COLOR_PARAMETERS));
                vec![("clipID", Target::Clip(rng.below(4)))]
            }
        }
    };
    let clip = if rng.chance(80) { Target::WithPath(rng.below(4)) } else { Target::Clip(rng.below(4)) };
    let point = |rng: &mut Rng| json!({"x": around(rng, -1.0, 1.0), "y": around(rng, -1.0, 1.0)});
    match rng.below(12) {
        0 | 1 => {
            let mut request = json!({"op": "setKeyframeInterpolation",
                "interpolation": rng.pick(&["linear", "bezier", "autoBezier", "continuousBezier", "hold", "easeIn", "easeOut", "easyEase"])});
            if rng.chance(70) { request["pickKeys"] = json!(rng.next() as u32 & 0xff | 1) } else { request["ats"] = shares(rng) }
            let targets = keyframed(rng, &mut request);
            (request, targets)
        }
        2 | 3 => {
            let mut request = json!({"op": "setKeyframeHandle", "side": rng.pick(&["incoming", "outgoing"]), "breakHandles": rng.chance(30)});
            at(rng, &mut request);
            if rng.chance(70) {
                request["handleAt"] = json!(rng.unit() * 1.2 - 0.1);
                request["value"] = json!(around(rng, -2.0, 4.0));
            } else {
                request["speed"] = json!(around(rng, -5.0, 5.0));
                request["influence"] = json!(around(rng, 0.0, 1.0));
            }
            let targets = keyframed(rng, &mut request);
            (request, targets)
        }
        4 => {
            let mut request = json!({"op": "moveKeyframes", "offset": rng.offset(1), "value": if rng.chance(50) { 0.0 } else { around(rng, -1.0, 1.0) }});
            if rng.chance(70) { request["pickKeys"] = json!(rng.next() as u32 & 0xff | 1) } else { request["ats"] = shares(rng) }
            let targets = keyframed(rng, &mut request);
            (request, targets)
        }
        5 => {
            let mut request = json!({"op": "copyPasteKeyframes"});
            if rng.chance(80) { request["pickKeys"] = json!(rng.next() as u32 & 0xff | 1) } else { request["ats"] = shares(rng) }
            at(rng, &mut request);
            let targets = keyframed(rng, &mut request);
            (request, targets)
        }
        6 => (json!({"op": "setMotionPath", "on": rng.chance(75)}), vec![("clipID", clip)]),
        7 => {
            let mut request = json!({"op": "setSpatialInterpolation", "spatial": rng.pick(&["linear", "bezier", "continuousBezier", "autoBezier"])});
            request["ats"] = shares(rng);
            (request, vec![("clipID", clip)])
        }
        8 => {
            let mut request = json!({"op": "setMotionPathTangent", "side": rng.pick(&["incoming", "outgoing"]), "breakHandles": rng.chance(30),
                                     "point": point(rng)});
            at(rng, &mut request);
            (request, vec![("clipID", clip)])
        }
        9 => {
            let mut request = json!({"op": "moveMotionPathPoint", "point": point(rng)});
            at(rng, &mut request);
            (request, vec![("clipID", clip)])
        }
        10 => {
            let mut request = json!({"op": "setMotionPathRoving", "on": rng.chance(70)});
            if rng.chance(50) { request["ats"] = shares(rng); }
            (request, vec![("clipID", clip)])
        }
        _ => {
            // A position keyframe, so paths have points to go through.
            let mut request = json!({"op": "setKeyframe", "property": rng.pick(&["x", "y"]), "value": around(rng, -1.0, 1.0)});
            if rng.chance(50) { request["easing"] = easing(rng); }
            at(rng, &mut request);
            (request, vec![("clipID", clip)])
        }
    }
}

/// A pass of fader or pan automation on a strip (mostly the master or the first tracks, so passes overlap): 1–8
/// points at frames in the timeline, now and then two on one frame, a straight ramp (which thins to its ends) or
/// values in and a little out of range, and rarely one that isn't a number or a parameter that isn't there.
fn automation_request(rng: &mut Rng, op: &str) -> (Value, Vec<(&'static str, Target)>) {
    let parameter = if rng.chance(3) { "nope" } else if rng.chance(55) { "volume" } else { "pan" };
    let mut request = json!({"op": op, "parameter": parameter});
    let targets = match rng.below(5) {
        0 | 1 => { request["strip"] = json!("master"); vec![] }
        2 | 3 => { request["strip"] = json!("track"); vec![("trackID", Target::Track(rng.below(3)))] }
        _ => { request["strip"] = json!("submix"); vec![("submixID", Target::Submix(rng.below(4)))] }
    };
    if op == "setMixAutomation" {
        let (low, high) = if parameter == "pan" { (-1.0, 1.0) } else { (0.0, 4.0) };
        let frame = Time::PER_SECOND / 30;
        let mut times: Vec<i64> = (0..1 + rng.below(8)).map(|_| rng.below(600) as i64 * frame).collect();
        if times.len() > 1 && rng.chance(20) { times[1] = times[0] + rng.below(3) as i64; }
        let ramp = rng.chance(30);
        if ramp { times.sort(); }
        let (from, to) = (around(rng, low, high), around(rng, low, high));
        let (first, span) = (times[0], (times[times.len() - 1] - times[0]).max(1) as f64);
        let points: Vec<Value> = times.iter().map(|&t| {
            let value = if ramp { from + (to - from) * (t - first) as f64 / span } else { around(rng, low, high) };
            json!({"time": t, "value": if rng.chance(2) { f64::NAN } else { value }})
        }).collect();
        request["points"] = json!(points);
    }
    (request, targets)
}

/// Requests for groups, the clipboard, bins, transcript edits, scene cuts and graphics.
fn random_newer_request(rng: &mut Rng) -> (Value, Vec<(&'static str, Target)>) {
    let clip = Target::Clip(rng.below(50));
    let modes = ["nearestFree", "ripple", "overwrite"];
    let bits = |rng: &mut Rng| if rng.chance(10) { 0 } else { (rng.next() as u32) & (rng.next() as u32) };
    let tracks = |rng: &mut Rng| rng.below(3) as i64 - 1;
    match rng.below(61) {
        // Close gaps, and sequences of their own (new, or a copy of one).
        51 => (json!({"op": "closeGaps"}), vec![("trackID", Target::Track(rng.below(8)))]),
        52 => {
            let mut request = json!({"op": "newSequence"});
            if rng.chance(60) { request["name"] = json!(rng.pick(&["", "  ", "B-roll", "Intro"])); }
            (request, vec![])
        }
        53 => (json!({"op": "duplicateSequence"}), vec![("sequenceID", Target::Sequence(rng.below(4)))]),
        // Highlights from random per-second signals (values a 32-bit float holds exactly, as Swift reads them).
        48..=50 => {
            let n = 10 + rng.below(110);
            let q = |rng: &mut Rng, lo: f64, hi: f64| lo + (rng.below(((hi - lo) * 8.0) as usize + 1) as f64) / 8.0;
            let series = |rng: &mut Rng, lo: f64, hi: f64, len: usize| -> Vec<f64> {
                let spike = rng.below(len.max(1));
                (0..len).map(|i| if i == spike || rng.chance(5) { hi } else { q(rng, lo, (lo + hi) / 2.0) }).collect()
            };
            let audio = |rng: &mut Rng, pitch: bool| {
                let len = if rng.chance(15) { n / 2 } else { n };
                let mut a = json!({"loudness": series(rng, -60.0, -10.0, len), "transients": series(rng, 0.0, 30.0, len),
                                   "bursts": series(rng, 0.0, 10.0, len), "pitch": [], "voiced": []});
                if pitch { a["pitch"] = json!(series(rng, 0.0, 400.0, len)); a["voiced"] = json!(series(rng, 0.0, 1.0, len)); }
                a
            };
            let mut signals = json!({"format": 1, "mediaID": "00000000-0000-0000-0000-000000000000", "duration": Time::seconds(n as f64 - rng.unit()).0});
            if rng.chance(80) { let p = rng.chance(40); signals["audio"] = audio(rng, p); }
            if rng.chance(40) { signals["voice"] = audio(rng, true); signals["voiceStream"] = json!(1); }
            if rng.chance(50) {
                let region = if rng.chance(50) { series(rng, 0.0, 1.0, n) } else { vec![] };
                signals["video"] = json!({"motion": series(rng, 0.0, 1.0, n), "region": region});
            }
            let mut request = json!({"op": "highlights", "highlightSignals": signals,
                                     "highlightAction": rng.pick(&["markers", "markers", "subclips", "assemble", "nope"])});
            if rng.chance(50) {
                request["highlightWeights"] = json!({"action": q(rng, -1.0, 3.0), "intensity": q(rng, 0.0, 2.0), "voice": q(rng, 0.0, 2.0),
                                                     "keywords": q(rng, 0.0, 2.0), "motion": q(rng, 0.0, 2.0), "region": q(rng, 0.0, 12.0)});
            }
            if rng.chance(60) {
                let mut settings = json!({"padBefore": rng.time(5) - rng.time(1), "padAfter": rng.time(5), "minLength": rng.time(8),
                                          "maxLength": rng.time(40), "mergeGap": rng.time(6)});
                if rng.chance(70) { settings["maxCount"] = json!(rng.below(6) as i64); }
                if rng.chance(50) { settings["threshold"] = json!(q(rng, 0.0, 1.0)); }
                request["highlightSettings"] = settings;
            }
            if rng.chance(40) {
                let said = ["so", "oh", "my", "god", "CLUTCH!", "let's", "gooo", "noooo", "table", "ace"];
                let words: Vec<Value> = (0..rng.below(12)).map(|_| json!({"text": rng.pick(&said), "start": rng.time(n as i64), "duration": Time::PER_SECOND / 3})).collect();
                request["transcript"] = json!({"mediaID": "00000000-0000-0000-0000-000000000000", "words": words});
            }
            if rng.chance(50) { request["duration"] = json!(rng.time(2)); }
            if rng.chance(30) { request["name"] = json!(rng.pick(&["", "Montage", "  "])); }
            (request, vec![("mediaID", Target::Media(rng.below(6)))])
        }
        // Auto reframe with a zoom: a subject wandering and changing size, the share of the frame it should fill
        // (out of range and not a number now and then).
        59 | 60 => {
            let s = Time::PER_SECOND;
            let (mut x, mut y, mut h) = (rng.unit() - 0.5, rng.unit() - 0.5, 0.05 + rng.unit() * 0.6);
            let subject: Vec<Value> = (0..rng.below(40)).map(|i| {
                x += (rng.unit() - 0.5) * 0.1;
                y += (rng.unit() - 0.5) * 0.05;
                if rng.chance(60) { h = (h + (rng.unit() - 0.5) * 0.08).max(0.0); }
                json!({"time": i as i64 * s / 10 + rng.below(2) as i64 * 1000, "box": {"centerX": x, "centerY": y, "width": h * 0.6, "height": h}})
            }).collect();
            let zoom = match rng.below(8) { 0 => json!(1.5), 1 => json!(0.05), 2 => Value::Null, _ => json!(0.2 + rng.unit() * 0.7) };
            let mut request = json!({"op": "autoReframe", "subject": subject, "zoom": zoom});
            if rng.chance(70) { request["smoothness"] = json!(rng.unit() * 140.0 - 20.0); }
            (request, vec![("clipID", Target::Clip(rng.below(50)))])
        }
        // Auto reframe: a subject wandering (or standing still) through the clip's media time.
        46 | 47 => {
            let s = Time::PER_SECOND;
            let still = rng.chance(20);
            let (mut x, mut y) = (rng.unit() - 0.5, rng.unit() - 0.5);
            let subject: Vec<Value> = (0..rng.below(40)).map(|i| {
                if !still { x += (rng.unit() - 0.5) * 0.1; y += (rng.unit() - 0.5) * 0.05; }
                json!({"time": i as i64 * s / 10 + rng.below(2) as i64 * 1000, "box": {"centerX": x, "centerY": y, "width": 0.2, "height": 0.3}})
            }).collect();
            let mut request = json!({"op": "autoReframe", "subject": subject});
            if rng.chance(70) { request["smoothness"] = json!(rng.unit() * 140.0 - 20.0); }
            (request, vec![("clipID", Target::Clip(rng.below(50)))])
        }
        // Censoring swear words: a transcript said in every file, the clean-up rules and one sound for every hit.
        43 | 44 => {
            let said = ["Well", "fuck", "this", "shit!", "is", "WTF", "nice", "Scheiße", "assess"];
            let s = Time::PER_SECOND;
            let words: Vec<Value> = said.iter().enumerate().map(|(i, w)| {
                let length = if rng.chance(10) { 0 } else { s * 2 / 5 };
                json!({"text": w, "start": i as i64 * s * 3 / 5 + rng.below(3) as i64 * s / 25, "duration": length, "confidence": 0.9})
            }).collect();
            let mut cleanup = json!({"profanity": rng.pick(&["off", "mask", "hide"])});
            if rng.chance(30) { cleanup["extraProfanity"] = json!(["nice*"]); }
            if rng.chance(30) { cleanup["allowedWords"] = json!(["shit"]); }
            let mut request = json!({"op": "autoCensor", "transcript": {"mediaID": "00000000-0000-0000-0000-000000000000", "locale": "en", "words": words},
                "cleanup": cleanup, "censorSound": rng.pick(&["bleep", "mute", "reverse", "custom"]),
                "pitch": rng.unit() * 5000.0, "level": rng.unit() * 2.0 - 0.5, "removePrevious": rng.chance(30)});
            if rng.chance(60) { request["samples"] = json!([0.1, -0.5, 0.9, rng.unit() * 2.0 - 1.0]); }
            (request, vec![])
        }
        // A timed caption saying some of them.
        45 => {
            let s = Time::PER_SECOND;
            let words: Vec<Value> = ["oh", "Fuck!", "this", "shit"].iter().enumerate()
                .map(|(i, w)| json!({"text": w, "start": i as i64 * s * 3 / 5 + s * 3 / 5, "duration": s * 2 / 5})).collect();
            let mut title = title_content(rng);
            title["text"] = json!("oh Fuck! this shit");
            title["words"] = json!(words);
            (json!({"op": "insertTitle", "time": rng.time(2), "title": title}), vec![("trackID", Target::VideoTrack(rng.below(3)))])
        }
        // The mixer's routing: submixes and where tracks and submixes go.
        37 | 40 => {
            let sub = |rng: &mut Rng| ("submixID", Target::Submix(rng.below(4)));
            let output = |rng: &mut Rng, v: &mut Vec<(&'static str, Target)>| if rng.chance(70) { v.push(("output", Target::Submix(rng.below(4)))) };
            match rng.below(10) {
                0 | 1 => {
                    let mut request = json!({"op": "addSubmix"});
                    if rng.chance(50) { request["name"] = json!(rng.pick(&["", "  ", "Music", "Submix 1", "Submix 2"])); }
                    (request, vec![])
                }
                2 => (json!({"op": "removeSubmix"}), vec![sub(rng)]),
                3 => (json!({"op": "renameSubmix", "name": rng.pick(&["", " FX ", "Voices"])}), vec![sub(rng)]),
                4 => (json!({"op": "moveSubmix", "index": rng.below(5) as i64 - 1}), vec![sub(rng)]),
                5 => match rng.below(4) {
                    0 => (json!({"op": "setSubmixVolume", "volume": rng.unit() * 5.0 - 0.5}), vec![sub(rng)]),
                    1 => (json!({"op": "setSubmixPan", "pan": rng.unit() * 3.0 - 1.5}), vec![sub(rng)]),
                    2 => (json!({"op": "setSubmixMuted", "muted": rng.chance(50)}), vec![sub(rng)]),
                    _ => (json!({"op": "setSubmixSolo", "solo": rng.chance(60), "exclusive": rng.chance(30)}), vec![sub(rng)]),
                },
                6 | 7 => { let mut v = vec![sub(rng)]; output(rng, &mut v); (json!({"op": "setSubmixOutput"}), v) }
                _ => { let mut v = vec![("trackID", Target::Track(rng.below(8)))]; output(rng, &mut v); (json!({"op": "setTrackOutput"}), v) }
            }
        }
        // Sends.
        38 | 41 => match rng.below(5) {
            0 | 1 => {
                let mut request = json!({"op": "addSend"});
                if rng.chance(50) { request["level"] = json!(rng.unit() * 5.0 - 0.5); }
                if rng.chance(50) { request["preFader"] = json!(rng.chance(50)); }
                (request, vec![("trackID", Target::Track(rng.below(8))), ("submixID", Target::Submix(rng.below(4)))])
            }
            2 => (json!({"op": "removeSend"}), vec![("send", Target::Send(rng.below(6)))]),
            3 => (json!({"op": "setSendLevel", "level": rng.unit() * 5.0 - 0.5}), vec![("send", Target::Send(rng.below(6)))]),
            _ => (json!({"op": "setSendPreFader", "preFader": rng.chance(50)}), vec![("send", Target::Send(rng.below(6)))]),
        },
        // Effects on the mixer's strips.
        39 | 42 => {
            let effect = vec![("mixEffect", Target::MixEffect(rng.below(10), rng.below(6)))];
            let time = json!(rng.time(30));
            // Fader and pan automation (a recorded pass, or clearing one) takes the place of some of these, drawn
            // from a second stream: the main one goes on as before, so the edits a seed made before still come in
            // the same order and an old failure's seed still finds it.
            let mut side = Rng(rng.0.rotate_left(23) ^ 0x5DEE_CE66_D1CE_4E5B | 1);
            let automation = if side.chance(30) {
                let op = if side.chance(80) { "setMixAutomation" } else { "clearMixAutomation" };
                Some(automation_request(&mut side, op))
            } else { None };
            let request = match rng.below(10) {
                0 | 1 => {
                    let kinds: Vec<&str> = editor_core::audio_effects::AUDIO_EFFECTS.iter().map(|k| k.raw).chain(["nope"]).collect();
                    let mut request = json!({"op": "addMixEffect", "effectKind": rng.pick(&kinds)});
                    let targets = match rng.below(3) {
                        0 => { request["strip"] = json!("master"); vec![] }
                        1 => { request["strip"] = json!("track"); vec![("trackID", Target::Track(rng.below(8)))] }
                        _ => { request["strip"] = json!("submix"); vec![("submixID", Target::Submix(rng.below(4)))] }
                    };
                    (request, targets)
                }
                2 => (json!({"op": "removeMixEffect"}), effect),
                3 => (json!({"op": "moveMixEffect", "index": rng.below(4) as i64 - 1}), effect),
                4 => (json!({"op": "setMixEffectEnabled", "enabled": rng.chance(50)}), effect),
                5 | 6 => {
                    let mut request = json!({"op": "setMixEffectParameter", "value": rng.unit() * 200.0 - 100.0});
                    if rng.chance(60) { request["time"] = time; }
                    (request, effect)
                }
                7 => (json!({"op": "setMixEffectKeyframing", "on": rng.chance(60), "time": time}), effect),
                8 => match rng.below(3) {
                    0 => (json!({"op": "setMixEffectKeyframeEasing", "easing": easing(rng), "time": time}), effect),
                    1 => (json!({"op": "removeMixEffectKeyframe", "time": time}), effect),
                    _ => (json!({"op": "setMixVoiceMic", "voiceMic": rng.pick(&["general", "headset", "deskMic", "laptop", "phone"])}), effect),
                },
                _ => (json!({"op": "setTrackSolo", "solo": rng.chance(60), "exclusive": rng.chance(50)}), vec![("trackID", Target::Track(rng.below(8)))]),
            };
            automation.unwrap_or(request)
        }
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
        // Graphic templates: every design, sometimes with words and colours of its own.
        34 | 35 => {
            let names: Vec<&str> = editor_core::templates::GraphicTemplate::ALL.iter().map(|t| t.raw()).collect();
            let mut request = json!({"op": "addTemplate", "time": rng.time(30), "nest": rng.chance(20), "template": rng.pick(&names)});
            if rng.chance(50) { request["duration"] = json!(rng.time(12)); }
            if rng.chance(50) {
                let words = ["", "Ann", "Two\nlines here", "A MUCH LONGER NAME THAN USUAL FOR THIS", "🔥", "Éclair 42"];
                let mut options = json!({"text": rng.pick(&words), "detail": rng.pick(&words), "accent": colour(rng), "fontName": "Futura"});
                if rng.chance(50) { options["secondary"] = colour(rng); }
                if rng.chance(50) { options["fields"] = json!({rng.pick(&["tag", "third", "second", "score1", "round", "stats", "video1"]): rng.pick(&words)}); }
                request["options"] = options;
            }
            (request, vec![])
        }
        // Switching clips off, naming and labelling them.
        54 => {
            let request = match rng.below(3) {
                0 => json!({"op": "setClipEnabled", "clipEnabled": rng.chance(50)}),
                1 => json!({"op": "renameClip", "name": rng.pick(&["", "  ", "Intro", "  padded  ", "Ünï 🔥", "x".repeat(150).as_str()])}),
                _ => json!({"op": "setClipLabel", "clipLabel": rng.pick(&["red", "teal", "pink", "mauve"])}),
            };
            (request, vec![("clipID", clip)])
        }
        55 => (json!({"op": "setClipLabel"}), vec![("clipID", clip)]),
        // Split edits: one edge of a linked clip alone.
        56 | 57 => (json!({"op": "trimEdgeAlone", "atStart": rng.chance(50), "time": rng.time(30)}), vec![("clipID", clip)]),
        // A compound clip on the clipboard: pasted after the nest that made it is undone, or with its sequence
        // open or edited shorter since, its sequence comes back with new clip ids and lengthens to what it plays.
        58 => (if rng.chance(50) { json!({"op": "copy"}) } else { json!({"op": "cut", "ripple": rng.chance(30)}) },
               vec![("clipIDs", Target::Compounds(rng.below(4)))]),
        // Sound tracks of a file.
        36 => {
            let mut request = json!({"op": rng.pick(&["setAudioStream", "setAudioStream", "mergeAudioStreams", "separateAudioStreams"])});
            if rng.chance(80) { request["audioStream"] = json!(rng.below(5) as i64 - 1); }
            (request, vec![("clipID", clip)])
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
                                     "shapeKind": rng.pick(&["rectangle", "roundedRectangle", "ellipse", "line", "arrow", "polygon", "star"])});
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
            request["shapeParameter"] = json!(parameter);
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
            if let Some(color) = template.get("color").and_then(|v| v.as_object()) {
                for (k, v) in color { c["color"][k] = v.clone(); }
            }
            if let Some(title) = template.get("title") { c["title"] = title.clone(); }
            request = json!({"op": "setClip", "name": "Adjust", "clip": c});
        } else if key == "effect" {
            // The i-th effect on any clip, with its clip and the k-th setting of its kind.
            let Target::Effect(i, k) = target else { unreachable!() };
            let effects: Vec<(&Clip, Effect)> = project.tracks.iter().flat_map(|t| &t.clips)
                .flat_map(|c| c.effect_list().into_iter().flatten().map(move |e| (c, e))).collect();
            match effects.get(i % effects.len().max(1)) {
                Some((c, e)) => {
                    request["clipID"] = json!(c.id);
                    request["effectID"] = json!(e.id);
                    let params = e.info().map(|k| k.params).unwrap_or(&[]);
                    if request.get("key").is_none() {
                        request["key"] = json!(params.get(k % params.len().max(1)).map_or("radius", |p| p.key));
                    }
                }
                None => {
                    request["clipID"] = resolve(project, Target::Clip(i));
                    request["effectID"] = json!("00000000-0000-0000-0000-000000000000");
                    request["key"] = json!("radius");
                }
            }
        } else if key == "audioEffect" {
            // The i-th audio effect on any clip, with its clip and the k-th setting of its kind.
            let Target::AudioEffect(i, k) = target else { unreachable!() };
            let effects: Vec<(&Clip, editor_core::audio_effects::AudioEffect)> = project.tracks.iter().flat_map(|t| &t.clips)
                .flat_map(|c| c.audio_effect_list().into_iter().flatten().map(move |e| (c, e))).collect();
            match effects.get(i % effects.len().max(1)) {
                Some((c, e)) => {
                    request["clipID"] = json!(c.id);
                    request["effectID"] = json!(e.id);
                    let params = e.info().map(|k| k.params).unwrap_or(&[]);
                    if request.get("key").is_none() {
                        request["key"] = json!(params.get(k % params.len().max(1)).map_or("mix", |p| p.key));
                    }
                }
                None => {
                    request["clipID"] = resolve(project, Target::Clip(i));
                    request["effectID"] = json!("00000000-0000-0000-0000-000000000000");
                    request["key"] = json!("mix");
                }
            }
        } else if key == "send" {
            let Target::Send(i) = target else { unreachable!() };
            let m = project.mix();
            let sends: Vec<(Id, Id)> = m.tracks.iter().flat_map(|t| t.sends.iter().map(move |s| (t.track_id, s.id))).collect();
            // With no send yet, mostly make one, so that the edits of sends meet some.
            if sends.is_empty() && !m.submixes.is_empty() && i % 4 != 0 {
                request = json!({"op": "addSend", "trackID": resolve(project, Target::Track(i)), "submixID": m.submixes[0].id});
                break;
            }
            let (track, send) = sends.get(i % sends.len().max(1)).map(|&(t, s)| (json!(t), json!(s)))
                .unwrap_or_else(|| (resolve(project, Target::Track(i)), json!("00000000-0000-0000-0000-000000000000")));
            request["trackID"] = track;
            request["sendID"] = send;
        } else if key == "mixEffect" {
            // The i-th effect on any strip (master, then submixes, then tracks), and the k-th setting of its kind.
            let Target::MixEffect(i, k) = target else { unreachable!() };
            let m = project.mix();
            let mut effects: Vec<(Value, &editor_core::audio_effects::AudioEffect)> =
                m.master_effects.iter().map(|e| (json!({"strip": "master"}), e)).collect();
            for sub in &m.submixes { effects.extend(sub.effects.iter().map(|e| (json!({"strip": "submix", "submixID": sub.id}), e))); }
            for t in &m.tracks { effects.extend(t.effects.iter().map(|e| (json!({"strip": "track", "trackID": t.track_id}), e))); }
            match effects.get(i % effects.len().max(1)) {
                Some((strip, e)) => {
                    for (k, v) in strip.as_object().unwrap() { request[k] = v.clone(); }
                    request["effectID"] = json!(e.id);
                    let params = e.info().map(|k| k.params).unwrap_or(&[]);
                    if request.get("key").is_none() {
                        request["key"] = json!(params.get(k % params.len().max(1)).map_or("amount", |p| p.key));
                    }
                }
                // With no effect yet, mostly add one, so that the edits of strip effects meet some.
                None if i % 4 != 0 => {
                    let kinds = &editor_core::audio_effects::AUDIO_EFFECTS;
                    request = json!({"op": "addMixEffect", "strip": "master", "effectKind": kinds[k * 3 % kinds.len()].raw});
                }
                None => {
                    request["strip"] = json!("master");
                    request["effectID"] = json!("00000000-0000-0000-0000-000000000000");
                    request["key"] = json!("amount");
                }
            }
        } else if matches!(target, Target::Submix(i) if i % 4 != 0) && project.mix().submixes.is_empty() {
            // With no submix yet, mostly make one, so that the edits of submixes meet some.
            request = json!({"op": "addSubmix"});
            break;
        } else if key == "mask" {
            let Target::Mask(i) = target else { unreachable!() };
            let masks: Vec<(&Clip, Mask)> = project.tracks.iter().flat_map(|t| &t.clips)
                .flat_map(|c| c.mask_list().into_iter().flatten().map(move |m| (c, m))).collect();
            match masks.get(i % masks.len().max(1)) {
                Some((c, m)) => { request["clipID"] = json!(c.id); request["maskID"] = json!(m.id); }
                None => {
                    request["clipID"] = resolve(project, Target::Clip(i));
                    request["maskID"] = json!("00000000-0000-0000-0000-000000000000");
                }
            }
        } else if (key == "itemIDs" && !matches!(target, Target::Items(_)))
            || (key == "trackIDs" && !matches!(target, Target::Clips(_) | Target::Medias(_))) {
            request[key] = json!([resolve(project, target)]);
        } else {
            request[key] = resolve(project, target);
        }
    }
    // Shares of the clip's length: the times on the timeline they fall at.
    let clip = request.get("clipID").and_then(|v| serde_json::from_value::<Id>(v.clone()).ok()).and_then(|id| project.clip(id)).cloned();
    // Translations for the clips of the captions track asked for, in order.
    if request.as_object_mut().and_then(|r| r.remove("translateTrack")).is_some() {
        let track = request.get("trackID").and_then(|v| serde_json::from_value::<Id>(v.clone()).ok()).and_then(|id| project.track(id));
        request["clipIDs"] = json!(track.map_or(vec![], |t| t.clips.iter().map(|c| c.id).collect::<Vec<_>>()));
    }
    // A remix plan from shares of the clip's file.
    if let Some(pieces) = request.as_object_mut().and_then(|r| r.remove("remixPieces")) {
        let length = clip.as_ref().and_then(|c| project.media_item(c.media_id)).map_or(Time::seconds(5.0), |m| m.duration);
        let at = |share: f64| Time((share * length.0 as f64) as i64);
        let pieces: Vec<(Time, Time)> = pieces.as_array().unwrap().iter().map(|p| (at(p[0].as_f64().unwrap()), at(p[1].as_f64().unwrap()))).collect();
        let total: i64 = pieces.iter().map(|(a, b)| (*b - *a).0).sum();
        let beat = request.as_object_mut().unwrap().remove("beat").unwrap();
        request["plan"] = json!({"segments": pieces.iter().map(|(a, b)| json!({"sourceStart": a, "sourceEnd": b})).collect::<Vec<_>>(),
            "jumps": [], "target": total, "duration": total, "beat": beat, "withinTolerance": true,
            "songRange": {"start": 0, "duration": length}});
    }
    let time_of = |share: &Value| -> i64 { clip.as_ref().map_or(0, |c| c.start.0 + (share.as_f64().unwrap() * c.duration.0 as f64) as i64) };
    for (from, to) in [("at", "time"), ("handleAt", "handleTime")] {
        if let Some(share) = request.as_object_mut().and_then(|r| r.remove(from)) { request[to] = json!(time_of(&share)); }
    }
    if let Some(shares) = request.as_object_mut().and_then(|r| r.remove("ats")) {
        request["times"] = json!(shares.as_array().unwrap().iter().map(time_of).collect::<Vec<_>>());
    }
    // The keyframed number, from what the targets found.
    if let Some(kind) = request.as_object_mut().and_then(|r| r.remove("keyframedKind")) {
        request["keyframed"] = match kind.as_str().unwrap() {
            "clip" => json!({"kind": "clip", "property": request["property"]}),
            "effect" => json!({"kind": "effect", "id": request["effectID"], "parameter": request["key"]}),
            "mask" => json!({"kind": "mask", "id": request["maskID"], "parameter": request["parameter"]}),
            "color" => json!({"kind": "color", "parameter": request["parameter"]}),
            _ => json!({"kind": "lutIntensity"}),
        };
    }
    // Keyframes that are there: the ones whose bit is set, by position.
    if let Some(bits) = request.as_object_mut().and_then(|r| r.remove("pickKeys")) {
        let bits = bits.as_u64().unwrap();
        let times = match (serde_json::from_value::<editor_core::keyframe_graph_edits::KeyframedProperty>(request["keyframed"].clone()),
                           clip.as_ref()) {
            (Ok(k), Some(c)) => project.keyframe_times_of(&k, c.id).unwrap_or_default(),
            _ => vec![],
        };
        request["times"] = json!(times.iter().enumerate().filter(|(i, _)| bits & (1 << (i % 8)) != 0).map(|(_, t)| *t).collect::<Vec<_>>());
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
        let start = [json!({"op": "new", "name": "Agree"}), json!({"op": "addMedia", "media": media(rate, rng.chance(50), (rng.below(4), rng.below(4))), "time": rng.time(5)})];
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
            // The first steps now and then give the project a mask, a look, a title and effects, so the edits of
            // those meet one often enough.
            let (template, targets) = match step {
                0 if rng.chance(70) => (json!({"op": "addMask", "shape": "ellipse"}), vec![("clipID", Target::Clip(0))]),
                1 if rng.chance(70) => (json!({"op": "setLUT", "lut": {"id": "builtin.mono", "name": "Mono", "intensity": 0.5}}),
                                        vec![("clipID", Target::Clip(0))]),
                2 if rng.chance(60) => (json!({"op": "insertTitle", "time": rng.time(20), "title": title_content(&mut rng)}),
                                        vec![("trackID", Target::VideoTrack(0))]),
                3 if rng.chance(60) => (json!({"op": "addEffect", "effectKind": "glow"}), vec![("clipID", Target::Clip(0))]),
                4..=6 if rng.chance(60) => {
                    let kind = rng.pick(&["equalizer", "compressor", "reverb", "deEss", "mood", "enhanceVoice"]);
                    (json!({"op": "addAudioEffect", "effectKind": kind}), vec![("clipID", Target::Clip(rng.below(8)))])
                }
                // Position keyframes and a motion path through them.
                8..=10 if rng.chance(50) => {
                    let property = if step == 9 { "y" } else { "x" };
                    let share = [0.1, 0.5, 0.9][step - 8];
                    (json!({"op": "setKeyframe", "property": property, "value": around(&mut rng, -1.0, 1.0), "at": share}),
                     vec![("clipID", Target::Clip(0))])
                }
                11 if rng.chance(50) => (json!({"op": "setMotionPath", "on": true}), vec![("clipID", Target::Clip(0))]),
                // And a submix, a send to it and an effect on a track's strip, for the mixer's edits.
                12 if rng.chance(40) => (json!({"op": "addSubmix"}), vec![]),
                13 if rng.chance(40) => (json!({"op": "addSend"}), vec![("trackID", Target::Track(0)), ("submixID", Target::Submix(0))]),
                14 if rng.chance(40) => (json!({"op": "addMixEffect", "strip": "track", "effectKind": rng.pick(&["compressor", "enhanceVoice"])}),
                                        vec![("trackID", Target::Track(1))]),
                _ => random_request(&mut rng, dragging),
            };
            let rust_request = concrete(&template, &targets, &on(rust.project(), rust_open));
            let swift_request = concrete(&template, &targets, &on(&swift_project, swift_open));
            log.push(rust_request.to_string());
            let rust_answer: Value = serde_json::from_str(&rust.handle(&rust_request.to_string())).unwrap();
            let swift_answer = swift.send(&swift_request);
            let context = || format!("seed {seed}, step {step}:\n{}", log.join("\n"));
            let tally = stats.entry(rust_request["op"].as_str().unwrap_or("").to_string()).or_default();
            if rust_answer["ok"] == true { tally.0 += 1 } else { tally.1 += 1 }
            if let (Some(a), Some(b)) = (rust_answer["values"].as_array(), swift_answer["values"].as_array()) {
                let close = a.len() == b.len() && a.iter().zip(b).all(|(x, y)| {
                    let (x, y) = (x.as_f64().unwrap(), y.as_f64().unwrap());
                    (x - y).abs() <= 1e-9 * x.abs().max(y.abs()).max(1.0)
                });
                assert!(close, "the numbers differ: rust {a:?} swift {b:?}\n{}", context());
            }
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
            if !same(&a, &b) {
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
    swift.send(&json!({"op": "addMedia", "media": media(Some((24000, 1001)), true, (0, 0)), "time": 0}));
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

#[test]
fn the_action_list_is_swifts() {
    let Some(mut swift) = Swift::start() else { return };
    let answer = swift.send(&json!({"op": "actions"}));
    let mine = serde_json::to_value(editor_core::actions::ActionCatalog::standard()).unwrap();
    let (mut a, mut b) = (HashMap::new(), HashMap::new());
    assert!(canonical(&answer["actions"], &mut a) == canonical(&mine, &mut b),
            "ActionList.swift changed: write Windows/core/src/actions.json again (how: the top of actions.rs)");
}

/// Pasting a compound clip whose nested sequence went away or got shorter since it was copied: steps the random
/// edits seldom take in this order. Each step is done on both sides and the projects compared after it.
#[test]
fn pasting_a_compound_clip_brings_its_sequence_back_as_swift_does() {
    let Some(mut swift) = Swift::start() else { return };
    let s = Time::PER_SECOND;
    let nest = (json!({"op": "nest"}), vec![("clipIDs", Target::Clips(1))]);
    let copy = (json!({"op": "copy"}), vec![("clipIDs", Target::Compounds(0))]);
    let undo = (json!({"op": "undo"}), vec![]);
    let paste = |time: i64| (json!({"op": "paste", "time": time, "mode": "overwrite"}), vec![]);
    let scripts: Vec<(&str, Vec<(Value, Vec<(&str, Target)>)>)> = vec![
        // The nest undone: the sequence comes back while its clips are on the timeline again.
        ("after an undone nest", vec![nest.clone(), copy.clone(), undo.clone(), paste(20 * s)]),
        // The same into another sequence, open.
        ("into an open sequence", vec![nest.clone(), copy.clone(), undo.clone(), (json!({"op": "newSequence"}), vec![]),
            (json!({"op": "openSequence"}), vec![("sequenceID", Target::Sequence(0))]), paste(0), (json!({"op": "closeSequence"}), vec![])]),
        // Cut, its sequence made shorter inside, then pasted: it plays past where the sequence now ends.
        ("after the sequence got shorter", vec![nest.clone(),
            (json!({"op": "cut", "ripple": false}), vec![("clipIDs", Target::Compounds(0))]),
            (json!({"op": "openSequence"}), vec![("sequenceID", Target::Sequence(0))]),
            (json!({"op": "trimEnd", "time": 2 * s}), vec![("clipID", Target::Clip(0))]),
            (json!({"op": "closeSequence"}), vec![]), paste(20 * s)]),
    ];
    for (name, steps) in scripts {
        let mut rust = Session::default();
        let mut swift_project = Project::new("x");
        for request in [json!({"op": "new", "name": "Paste"}), json!({"op": "addMedia", "media": media(None, false, (0, 0)), "time": 0})] {
            rust.handle(&request.to_string());
            swift_project = serde_json::from_value(swift.send(&request)["state"]["project"].clone()).unwrap();
        }
        let (mut rust_open, mut swift_open): (Option<Id>, Option<Id>) = (None, None);
        let on = |p: &Project, open: Option<Id>| open.and_then(|id| p.focused(id)).unwrap_or_else(|| p.clone());
        for (step, (template, targets)) in steps.iter().enumerate() {
            let rust_request = concrete(template, targets, &on(rust.project(), rust_open));
            let swift_request = concrete(template, targets, &on(&swift_project, swift_open));
            let rust_answer: Value = serde_json::from_str(&rust.handle(&rust_request.to_string())).unwrap();
            let swift_answer = swift.send(&swift_request);
            let context = format!("{name}, step {step}: {rust_request}");
            assert_eq!(rust_answer["ok"], true, "{context}: {rust_answer:.300}");
            assert_eq!(swift_answer["ok"], true, "{context}: {swift_answer:.300}");
            if let Some(state) = swift_answer.get("state") {
                swift_project = serde_json::from_value(state["project"].clone()).unwrap();
                rust_open = serde_json::from_value(rust_answer["state"]["open"].clone()).unwrap();
                swift_open = serde_json::from_value(state["open"].clone()).unwrap();
            }
            assert!(same(&comparable(rust.project()), &comparable(&swift_project)), "the projects differ: {context}");
            assert_eq!(rust.project().problems(), Vec::<String>::new(), "{context}");
            let checked = swift.send(&json!({"op": "problems"}));
            assert_eq!(checked["ok"], true, "the Swift core finds problems: {}\n{context}", checked["error"]);
        }
    }
}

/// Random projects written for other editors: both sides write the same file, word for word, with the same
/// warnings; and reading that file back gives both sides the same project.
#[test]
fn random_projects_export_and_import_the_same_files_in_rust_and_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let runs: u64 = std::env::var("AGREE_RUNS").ok().and_then(|v| v.parse().ok()).unwrap_or(150) / 5;
    let only: Option<u64> = std::env::var("AGREE_SEED").ok().and_then(|v| v.parse().ok());
    let folder = std::env::temp_dir().join(format!("agree-exchange-{}", std::process::id()));
    let mut nested_read: std::collections::BTreeMap<&str, usize> = Default::default();
    std::fs::create_dir_all(&folder).unwrap();
    for seed in only.map(|s| s..=s).unwrap_or(1..=runs.max(1)) {
        let mut rng = Rng(seed.wrapping_mul(0xD1B5_4A32_D192_ED03) | 1);
        let mut rust = Session::default();
        let rate = [None, Some((25, 1)), Some((30000, 1001)), Some((24000, 1001))][rng.below(4)];
        rust.handle(&json!({"op": "new", "name": "Exchange <&> \"one\""}).to_string());
        rust.handle(&json!({"op": "addMedia", "media": media(rate, rng.chance(50), (rng.below(4), rng.below(4))), "time": rng.time(5)}).to_string());
        let mut dragging = false;
        let mut log = vec![];
        let steps = rng.below(60);
        let limit: usize = std::env::var("AGREE_STEPS").ok().and_then(|v| v.parse().ok()).unwrap_or(usize::MAX);
        for step in 0..steps {
            let (template, targets) = random_request(&mut rng, dragging);
            if step >= limit { continue; }
            let request = concrete(&template, &targets, rust.project());
            if request["op"] == "openSequence" { continue; }
            log.push(request.to_string());
            let answer: Value = serde_json::from_str(&rust.handle(&request.to_string())).unwrap();
            dragging = answer["state"]["dragging"].as_bool().unwrap_or(dragging);
        }
        if dragging { rust.handle(&json!({"op": "endDrag", "name": "Drag"}).to_string()); }
        let context = || format!("seed {seed}:\n{}", log.join("\n"));
        let opened = swift.send(&json!({"op": "open", "file": rust.project().encode()}));
        assert_eq!(opened["ok"], true, "Swift can't open the project: {opened}\n{}", context());
        let theirs: Project = serde_json::from_value(opened["state"]["project"].clone()).unwrap();
        let (x, y) = (comparable(rust.project()), comparable(&theirs));
        if !same(&x, &y) {
            let pretty = |v: &Value| serde_json::to_string_pretty(v).unwrap();
            let (pa, pb) = (pretty(&x), pretty(&y));
            let line = pa.lines().zip(pb.lines()).position(|(a, b)| a != b).unwrap_or(0);
            let around = |p: &str| p.lines().skip(line.saturating_sub(8)).take(16).collect::<Vec<_>>().join("\n");
            panic!("Swift opens the project differently\n--- rust\n{}\n--- swift\n{}\n{}", around(&pa), around(&pb), context());
        }
        for format in ["fcpxml", "xmeml", "edl"] {
            // Importing (below) replaced the Swift side's project: the same one again.
            swift.send(&json!({"op": "open", "file": rust.project().encode()}));
            let request = json!({"op": "exportExchange", "exchangeFormat": format});
            let mine: Value = serde_json::from_str(&rust.handle(&request.to_string())).unwrap();
            let theirs = swift.send(&request);
            assert_eq!(mine["ok"], true, "{mine}");
            assert_eq!(theirs["ok"], true, "{theirs}");
            let (a, b) = (mine["file"].as_str().unwrap(), theirs["file"].as_str().unwrap());
            if a != b {
                if let Ok(dir) = std::env::var("AGREE_DUMP_EXCHANGE") {
                    std::fs::write(format!("{dir}/project.json"), rust.project().encode()).unwrap();
                    std::fs::write(format!("{dir}/rust.{format}"), a).unwrap();
                    std::fs::write(format!("{dir}/swift.{format}"), b).unwrap();
                }
                let line = a.lines().zip(b.lines()).position(|(x, y)| x != y).unwrap_or(0);
                let around = |t: &str| t.lines().skip(line.saturating_sub(6)).take(12).collect::<Vec<_>>().join("\n");
                panic!("the {format} files differ at line {line}\n--- rust\n{}\n--- swift\n{}\n{}", around(a), around(b), context());
            }
            let list = |v: &Value| v.as_array().cloned().unwrap_or_default();
            assert_eq!(list(&mine["warnings"]), list(&theirs["warnings"]), "{format} warnings\n{}", context());
            // Read back: the same project on both sides.
            let extension = if format == "xmeml" { "xml" } else { format };
            let path = folder.join(format!("exchange.{extension}"));
            std::fs::write(&path, a).unwrap();
            let read = editor_core::import::import_project(a.as_bytes(), &format!("exchange.{extension}"), None);
            let imported = swift.send(&json!({"op": "importProject", "path": path}));
            let Ok(read) = read else {
                assert_eq!(imported["ok"], false, "only Swift reads the {format} file: {imported:.300}\n{}", context());
                continue;
            };
            assert_eq!(imported["ok"], true, "only Rust reads the {format} file: {imported:.300}\n{}", context());
            let project: Project = serde_json::from_value(imported["state"]["project"].clone()).unwrap();
            assert!(same(&comparable(&read.project), &comparable(&project)), "the {format} file reads differently\n{}", context());
            assert_eq!(json!(read.warnings), json!(list(&imported["warnings"])), "{format} import warnings\n{}", context());
            assert_eq!(read.project.problems(), Vec::<String>::new(), "{format} read back\n{}", context());
            if !read.project.nested.is_empty() { *nested_read.entry(format).or_insert(0) += 1; }
        }
        // The next run starts from a new project on the Swift side too.
        swift.send(&json!({"op": "new", "name": "Agree"}));
    }
    std::fs::remove_dir_all(&folder).ok();
    if std::env::var("AGREE_STATS").is_ok() { eprintln!("read back with nested sequences: {nested_read:?}"); }
}
