//! The tests of Core/Tests/EditorCoreTests/ImportTests.swift, with the same files (samples/).

use super::builder::{frame_time, ImportTime};
use super::edl;
use super::*;
use crate::model::*;
use crate::time::{FrameRate, Time};

pub const HOLIDAY_FCPXML: &str = include_str!("samples/holiday.fcpxml");
pub const LANES_FCPXML: &str = include_str!("samples/lanes.fcpxml");
pub const PREMIERE_XML: &str = include_str!("samples/premiere.xml");
pub const FILM_XML: &str = include_str!("samples/film.xml");
pub const TRAILER_EDL: &str = include_str!("samples/trailer.edl");
pub const CUT_EDL: &str = include_str!("samples/cut.edl");
pub const ODD_FCPXML: &str = include_str!("samples/odd.fcpxml");

/// Frames at a rate.
fn f(n: i64, rate: FrameRate) -> Time { frame_time(rate, n) }
/// Frames at 29.97.
fn f30(n: i64) -> Time { f(n, FrameRate::NTSC30) }
fn s(n: i64) -> Time { Time(n * Time::PER_SECOND) }

fn load(text: &str, name: &str, rate: Option<FrameRate>) -> Result<ImportedProject, ImportError> {
    import_project(text.as_bytes(), name, rate)
}

fn no_problems(p: &Project) { assert_eq!(p.problems(), Vec::<String>::new()); }
fn names(p: &Project) -> Vec<&str> { p.tracks.iter().map(|t| t.name.as_str()).collect() }
fn starts(clips: &[Clip]) -> Vec<Time> { clips.iter().map(|c| c.start).collect() }
fn durations(clips: &[Clip]) -> Vec<Time> { clips.iter().map(|c| c.duration).collect() }
fn close(a: f64, b: f64) -> bool { (a - b).abs() < 1e-9 }
fn has_warning(r: &ImportedProject, test: impl Fn(&str) -> bool) -> bool { r.warnings.iter().any(|w| test(w)) }
fn title_field<'a>(c: &'a Clip, key: &str) -> &'a serde_json::Value { &c.title.as_ref().unwrap()[key] }

#[test]
fn fcpxml() {
    let result = load(HOLIDAY_FCPXML, "Holiday.fcpxml", None).unwrap();
    let p = &result.project;
    assert_eq!(result.format, ImportFormat::Fcpxml);
    no_problems(p);
    assert_eq!(p.name, "Holiday");
    assert_eq!((p.settings.width, p.settings.height, p.settings.frame_rate, p.settings.size_chosen), (1920, 1080, FrameRate::NTSC30, true));
    assert_eq!(names(p), ["V1", "V2", "V3", "A1"]);

    let v1 = &p.tracks[0].clips;
    assert_eq!(v1.len(), 3);
    assert_eq!(starts(v1), [f30(0), f30(150), f30(330)]);
    assert_eq!(durations(v1), [f30(150), f30(90), f30(60)]);
    assert_eq!(v1[0].source_start, f30(30));
    assert!(close(v1[0].volume, 10f64.powf(-6.0 / 20.0)));
    assert!(!v1[0].muted);
    // City's file starts at 01:00:00:00; the clip starts 300 frames into it.
    assert_eq!(v1[1].source_start, f30(300));
    assert_eq!(v1[1].transition_in, Some(builder::transition(TransitionKind::CrossDissolve, f30(30))));
    assert!(close(v1[2].speed, 2.0));
    assert_eq!(v1[2].source_start, Time::ZERO);

    let title = &p.tracks[1].clips[0];
    assert_eq!((title.start, title.duration), (f30(30), f30(60)));
    assert_eq!(title.title_text(), Some("Hello world"));
    assert_eq!(title_field(title, "fontName"), "Helvetica-Bold");
    assert!(close(title_field(title, "size").as_f64().unwrap(), 0.1));
    assert_eq!(title_field(title, "color"), &serde_json::json!({"red": 1.0, "green": 0.0, "blue": 0.0, "alpha": 1.0}));
    assert_eq!(title_field(title, "alignment"), "leading");
    assert_eq!(p.media_item(title.media_id).unwrap().kind, MediaKind::Title);

    let logo = &p.tracks[2].clips[0];
    assert_eq!((logo.start, logo.duration), (f30(150), f30(30)));
    assert_eq!(p.media_item(logo.media_id).unwrap().kind, MediaKind::Image);
    assert_eq!(logo.transform.scale, 0.5);
    assert_eq!(logo.transform.rotation, -90.0);
    assert!(close(logo.transform.x, 0.1 * 1080.0 / 1920.0));
    assert!(close(logo.transform.y, 0.2));

    let music = &p.tracks[3].clips[0];
    assert_eq!((music.start, music.duration), (Time::ZERO, f30(120)));
    assert_eq!(p.media_item(music.media_id).unwrap().kind, MediaKind::Audio);

    assert_eq!(p.markers.iter().map(|m| m.time).collect::<Vec<_>>(), [f30(30), f30(60)]);
    assert_eq!(p.markers.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), ["Wave", "Chapter 1"]);
    assert_eq!(p.markers.iter().map(|m| m.color).collect::<Vec<_>>(), [MarkerColor::Blue, MarkerColor::Orange]);

    assert_eq!(result.media.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), ["Beach", "Music", "City", "Logo"]);
    assert_eq!(result.media[0].original_file_name(), "Beach Day.mov");
    assert_eq!(result.media[0].original_path, "file:///Users/me/Movies/Beach%20Day.mov");
    assert_eq!(result.media[0].duration, Some(f30(300)));
    assert_eq!(result.media[0].frame_rate, Some(FrameRate::NTSC30));
    assert!(result.media.iter().all(|m| !m.source_times_are_timecode));
    assert_eq!(p.unlinked_media().iter().map(|m| m.id).collect::<Vec<_>>(), result.media.iter().map(|m| m.id).collect::<Vec<_>>());
    assert!(p.media.iter().all(|m| m.file_name.is_empty()));

    assert!(has_warning(&result, |w| w.contains("Beach 2") && w.contains("disabled")));
    assert!(has_warning(&result, |w| w.contains("Gaussian Blur")));
    assert!(has_warning(&result, |w| w.contains("position")));
    // Survives saving.
    assert_eq!(&Project::decode(&p.encode()).unwrap(), p);
}

/// Lanes, a secondary storyline, a compound clip, overlapping connected clips and a fade from an empty spot, at 25
/// frames per second.
#[test]
fn fcpxml_lanes_storylines_and_compounds() {
    let result = load(LANES_FCPXML, "lanes.fcpxml", None).unwrap();
    let p = &result.project;
    let rate = FrameRate::FPS25;
    let g = |n| f(n, rate);
    no_problems(p);
    assert_eq!(p.settings.frame_rate, rate);
    assert_eq!(p.settings.width, 3840);
    assert_eq!(names(p), ["V1", "V2", "V3", "A1"]);
    let (v1, v2, v3) = (&p.tracks[0].clips, &p.tracks[1].clips, &p.tracks[2].clips);
    // Main fades in from nothing; the compound clip shows 1–3 s of its contents (InA, then InB).
    assert_eq!(starts(v1), [Time::ZERO, g(250)]);
    assert_eq!(v1[0].fade_in, g(25));
    assert!(p.is_compound_clip(&v1[1]));
    assert_eq!(v1[1].source_start, g(25));
    assert_eq!(v1[1].duration, g(50));
    let nested = p.nested_sequence(v1[1].media_id).unwrap();
    assert_eq!(nested.name, "Compound");
    assert_eq!(p.media_item(v1[1].media_id).map(|m| m.name.as_str()), Some("Compound"));
    let inner: Vec<&Clip> = nested.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips).collect();
    assert_eq!(inner.iter().map(|c| c.start).collect::<Vec<_>>(), [Time::ZERO, g(50)]);
    assert_eq!(inner.iter().map(|c| c.source_start).collect::<Vec<_>>(), [g(250), Time::ZERO]);
    assert_eq!(inner.iter().map(|c| c.duration).collect::<Vec<_>>(), [g(50), g(50)]);
    // No file to relink for it.
    assert!(!result.media.iter().any(|m| m.name == "Compound"));
    // Over2 overlapped Over1 by two seconds: cut back to where Over1 ends.
    assert_eq!(starts(v2), [g(25), g(100)]);
    assert_eq!(v2[1].duration, g(25));
    assert_eq!(v2[1].source_start, g(175));
    assert!(has_warning(&result, |w| w.contains("overlapping")));
    // The storyline's clips follow each other on lane 2.
    assert_eq!(starts(v3), [g(125), g(150)]);
    assert_eq!(v3.iter().map(|c| c.source_start).collect::<Vec<_>>(), [g(25), g(50)]);
    // B has no sound: its clips are silent; Main's sound plays with it.
    assert!(v2.iter().all(|c| c.muted));
    assert!(!v1[0].muted);
    assert!(!has_warning(&result, |w| w.contains("Compound")));
}

#[test]
fn xmeml() {
    let result = load(PREMIERE_XML, "Premiere Cut.xml", None).unwrap();
    let p = &result.project;
    assert_eq!(result.format, ImportFormat::Xmeml);
    no_problems(p);
    assert_eq!(p.name, "Premiere Cut");
    assert_eq!((p.settings.width, p.settings.height, p.settings.frame_rate, p.settings.size_chosen), (1280, 720, FrameRate::NTSC30, true));
    assert_eq!(names(p), ["V1", "V2", "A1"]);

    let v1 = &p.tracks[0].clips;
    assert_eq!(starts(v1), [f30(0), f30(100), f30(200), f30(260)]);
    assert_eq!(durations(v1), [f30(100), f30(100), f30(50), f30(60)]);
    assert_eq!(v1[0].source_start, f30(10));
    assert_eq!(v1[1].transition_in, Some(builder::transition(TransitionKind::CrossDissolve, f30(20))));
    assert!(close(v1[2].speed, 2.0));
    assert_eq!(v1[2].source_start, f30(300));
    // Picture clips are silent: their sound is on the audio tracks.
    assert!(v1[0].muted);
    assert_eq!(v1[3].title_text(), Some("Chapter One"));
    assert!(close(title_field(&v1[3], "size").as_f64().unwrap(), 0.1));
    assert_eq!(title_field(&v1[3], "color"), &serde_json::json!({"red": 1.0, "green": 1.0, "blue": 0.0, "alpha": 1.0}));
    assert_eq!(title_field(&v1[3], "alignment"), "trailing");

    let logo = &p.tracks[1].clips[0];
    assert_eq!(logo.opacity, 0.5);
    assert_eq!(p.media_item(logo.media_id).unwrap().kind, MediaKind::Image);

    // The second channel's copy was merged.
    let a1 = &p.tracks[2].clips;
    assert_eq!(a1.len(), 1);
    assert_eq!(a1[0].volume, 0.5);
    assert_eq!(a1[0].media_id, v1[0].media_id);
    assert!(!a1[0].muted);

    assert_eq!(p.markers.iter().map(|m| m.time).collect::<Vec<_>>(), [f30(45)]);
    assert_eq!(p.markers[0].name, "Look: here");

    let a = &result.media[0];
    assert_eq!(a.original_file_name(), "A cam.mov");
    assert_eq!(a.reel.as_deref(), Some("A001"));
    assert_eq!(a.kind, MediaKind::Video);
    assert!(a.has_audio);
    assert_eq!(a.width, 1920);
    assert_eq!(a.duration, Some(f30(900)));
    assert_eq!(result.media.iter().map(|m| m.kind).collect::<Vec<_>>(), [MediaKind::Video, MediaKind::Video, MediaKind::Image]);
    assert!(!result.media[1].has_audio);

    assert!(has_warning(&result, |w| w.contains("Off")));
    assert!(has_warning(&result, |w| w.contains("Gaussian Blur")));
    assert!(has_warning(&result, |w| w.contains("merged")));
}

/// 23.976 with transitions written as -1 ends (the cut is in the transition's middle) and a fade from nothing.
#[test]
fn xmeml_transition_ends_and_ntsc24() {
    let result = load(FILM_XML, "film.xml", None).unwrap();
    let p = &result.project;
    let rate = FrameRate::NTSC24;
    let g = |n| f(n, rate);
    no_problems(p);
    assert_eq!(p.settings.frame_rate, rate);
    let clips = &p.tracks[0].clips;
    assert_eq!(starts(clips), [Time::ZERO, g(48)]);
    assert_eq!(durations(clips), [g(48), g(48)]);
    assert_eq!(clips[0].fade_in, g(12));
    assert_eq!(clips[1].transition_in, Some(builder::transition(TransitionKind::DipToBlack, g(24))));
    assert_eq!(clips[1].source_start, g(100));
}

#[test]
fn edl() {
    let result = load(TRAILER_EDL, "trailer.edl", None).unwrap();
    let p = &result.project;
    assert_eq!(result.format, ImportFormat::Edl);
    no_problems(p);
    assert_eq!(p.name, "Trailer Cut");
    assert_eq!(p.settings.frame_rate, FrameRate::NTSC30);
    assert_eq!(names(p), ["V1", "A1"]);

    let v = &p.tracks[0].clips;
    // The dissolve's cut is in its middle: Beach plays 15 frames on, City starts 15 frames in.
    assert_eq!(starts(v), [f30(0), f30(165), f30(510), f30(570)]);
    assert_eq!(durations(v), [f30(165), f30(285), f30(60), f30(4)]);
    assert_eq!(v[1].transition_in, Some(builder::transition(TransitionKind::CrossDissolve, f30(30))));
    assert_eq!(v[1].source_start, f30(615));
    assert!(close(v[2].speed, 2.0));
    // Sources are timecodes, drop-frame: 01:00:10;00 is frame 108192, 01:09:59;28 frame 125872.
    assert_eq!(v[0].source_start, f30(108_192));
    assert_eq!(v[3].source_start, f30(125_872));
    assert_eq!(v[3].media_id, v[0].media_id, "the reel's clip name is used for its unnamed events");
    assert!(v.iter().all(|c| c.muted));

    let a = &p.tracks[1].clips;
    assert_eq!(a.len(), 1);
    assert_eq!(a[0].duration, f30(150));
    assert_eq!(a[0].media_id, v[0].media_id);

    assert_eq!(result.media.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), ["Beach.mov", "City.mov", "Fast.mov"]);
    assert_eq!(result.media[1].original_path, "/Volumes/Media/City.mov");
    assert_eq!(result.media[0].reel.as_deref(), Some("TAPE1"));
    assert!(result.media.iter().all(|m| m.source_times_are_timecode));
    assert!(has_warning(&result, |w| w.contains("key")));
}

#[test]
fn drop_frame_timecode() {
    let df = |tc: &str| edl::frames(tc, 30, true);
    assert_eq!(df("00:00:59;29"), 1799);
    assert_eq!(df("00:01:00;02"), 1800);
    assert_eq!(df("00:10:00;00"), 17982);
    assert_eq!(df("01:00:00;00"), 107_892);
    assert_eq!(edl::frames("00:01:00:00", 30, false), 1800);
    assert_eq!(edl::frames("00:01:00;04", 60, true), 3600);
}

#[test]
fn edl_rate_is_guessed_or_given() {
    let guessed = load(CUT_EDL, "cut.edl", None).unwrap();
    assert_eq!(guessed.project.settings.frame_rate, FrameRate::FPS25);
    assert!(has_warning(&guessed, |w| w.contains("frame rate")));
    no_problems(&guessed.project);
    let given = load(CUT_EDL, "cut.edl", Some(FrameRate::FPS30)).unwrap();
    assert_eq!(given.project.settings.frame_rate, FrameRate::FPS30);
    assert_eq!(starts(&given.project.tracks[0].clips), [Time::ZERO, s(1)]);
    assert!(!has_warning(&given, |w| w.contains("frame rate")));
}

fn file(name: &str, file_name: &str, duration: Time, has_audio: bool) -> MediaItem {
    serde_json::from_value(serde_json::json!({
        "id": Id::new(), "name": name, "kind": "video", "fileName": file_name, "duration": duration, "width": 1920,
        "height": 1080, "frameRate": {"numerator": 30000, "denominator": 1001}, "hasAudio": has_audio,
    })).unwrap()
}

#[test]
fn relink_shifts_timecode_and_trims() {
    let mut p = load(TRAILER_EDL, "trailer.edl", None).unwrap().project;
    let beach = p.media.iter().find(|m| m.name == "Beach.mov").unwrap().id;
    // The real file starts at 01:00:00;00 and is 20 seconds long: the clip at 01:09:59;28 is past its end.
    let notes = p.relink(beach, &file("Beach.mov", "X.mov", s(20), true), Some(f30(107_892))).unwrap();
    no_problems(&p);
    assert_eq!(p.media_item(beach).unwrap().file_name, "X.mov");
    assert_eq!(p.media_item(beach).unwrap().duration, s(20));
    assert_eq!(p.tracks[0].clips[0].source_start, f30(300));
    assert!(!p.tracks[0].clips.iter().any(|c| c.start == f30(570)));
    assert!(notes.iter().any(|n| n.contains("taken out")));
    assert!(!p.unlinked_media().iter().any(|m| m.id == beach));
}

#[test]
fn relink_shortens_and_drops_wrong_kind() {
    let mut p = load(PREMIERE_XML, "x.xml", None).unwrap().project;
    let a = p.media.iter().find(|m| m.name == "A cam.mov").unwrap().id;
    // Shorter than the edit thought, and without sound: its audio clip goes.
    let short = file("", "A.mov", f30(320), false);
    let notes = p.relink(a, &short, None).unwrap();
    no_problems(&p);
    assert_eq!(p.media_item(a).unwrap().name, "A cam.mov");
    assert!(p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().clips.is_empty());
    // The fast clip asked for frames 300–400; the file has 320.
    let fast = p.tracks[0].clips.iter().find(|c| c.start == f30(200)).unwrap();
    assert_eq!(fast.duration, f30(10));
    assert_eq!(notes.len(), 2);
    assert!(p.relink(Id::new(), &short, None).is_err());
}

#[test]
fn detect() {
    assert_eq!(ImportFormat::detect(HOLIDAY_FCPXML.as_bytes(), "a.xml"), Some(ImportFormat::Fcpxml));
    assert_eq!(ImportFormat::detect(PREMIERE_XML.as_bytes(), "a.xml"), Some(ImportFormat::Xmeml));
    assert_eq!(ImportFormat::detect(TRAILER_EDL.as_bytes(), "a.txt"), Some(ImportFormat::Edl));
    assert_eq!(ImportFormat::detect(b"hello", "a.edl"), Some(ImportFormat::Edl));
    assert_eq!(ImportFormat::detect(b"hello", "a.txt"), None);
    assert_eq!(ImportFormat::detect(b"<plist></plist>", "a.xml"), None);
}

#[test]
fn bad_files_fail_instead_of_crashing() {
    assert_eq!(load("nothing here", "a.txt", None).unwrap_err(), ImportError::UnknownFormat);
    assert!(load("<fcpxml version=\"1.10\"><resources>", "a.fcpxml", None).is_err());
    assert_eq!(load("<fcpxml version=\"1.10\"><resources/></fcpxml>", "a.fcpxml", None).unwrap_err(), ImportError::NoSequence);
    assert_eq!(load("TITLE: x\n", "a.edl", None).unwrap_err(), ImportError::NoSequence);
    // Odd but readable: unknown elements, missing refs and zero lengths only give warnings.
    let result = load(ODD_FCPXML, "odd.fcpxml", None).unwrap();
    no_problems(&result.project);
    assert!(!result.warnings.is_empty());
}

#[test]
fn rational_times() {
    assert_eq!(ImportTime::rational(Some("1001/30000s")), Some(FrameRate::NTSC30.frame()));
    assert_eq!(ImportTime::rational(Some("5s")), Some(s(5)));
    assert_eq!(ImportTime::rational(Some("3600s")), Some(s(3600)));
    assert_eq!(ImportTime::rational(Some("0s")), Some(Time::ZERO));
    assert_eq!(ImportTime::rational(Some("100/2500s")), Some(FrameRate::FPS25.frame()));
    assert_eq!(ImportTime::rational(Some("x")), None);
    assert_eq!(ImportTime::frames(30000, FrameRate::NTSC30), s(1001));
}

/// The first run of digits on a line (with a "/123s" after it), as the Swift test's `[0-9]+(/[0-9]+s)?`.
fn first_number(line: &str) -> Option<std::ops::Range<usize>> {
    let b = line.as_bytes();
    let start = b.iter().position(u8::is_ascii_digit)?;
    let mut end = start + b[start..].iter().take_while(|c| c.is_ascii_digit()).count();
    if b.get(end) == Some(&b'/') {
        let digits = b[end + 1..].iter().take_while(|c| c.is_ascii_digit()).count();
        if digits > 0 && b.get(end + 1 + digits) == Some(&b's') { end += 2 + digits; }
    }
    Some(start..end)
}

/// Damaged files (lines dropped, numbers changed) never crash an import, and what is imported has no problems.
#[test]
fn damaged_files_never_break_the_model() {
    let mut state: u64 = 42;
    let mut next = move || { state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); state >> 33 };
    let samples = [(HOLIDAY_FCPXML, "a.fcpxml"), (PREMIERE_XML, "a.xml"), (TRAILER_EDL, "a.edl")];
    let numbers = ["0", "-1", "1", "999999999999999999", "-5", "1/0s", "7/3s", "NaN", "1e300", "24", "30000"];
    let mut imported = 0;
    for _ in 0..300 {
        let (text, name) = samples[next() as usize % samples.len()];
        let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
        for _ in 0..1 + next() % 4 {
            let i = next() as usize % lines.len();
            if next() % 2 == 0 {
                lines.remove(i);
            } else if let Some(r) = first_number(&lines[i]) {
                // Swap the first number on the line for an odd one.
                lines[i].replace_range(r, numbers[next() as usize % numbers.len()]);
            }
        }
        let text = lines.join("\n");
        let Ok(result) = load(&text, name, None) else { continue };
        imported += 1;
        assert_eq!(result.project.problems(), Vec::<String>::new(), "{text}");
    }
    assert!(imported > 50, "{imported}");
}
