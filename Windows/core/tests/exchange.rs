//! Writing a project for another editor (exchange/), as Core/Tests/EditorCoreTests/ExchangeExportTests.swift: the
//! same sample projects, the files compared byte for byte with what the Swift core writes for them
//! (tests/exchange_expected/, written by the Swift exporters), and read back with the importers. Chapters as
//! ExportExtrasTests.swift checks them.

use editor_core::chapters::{Chapter, ChapterWarning};
use editor_core::edits::PlaceMode;
use editor_core::exchange::{self, edl, package, ExchangeExport, ExchangeFormat, ExchangeOptions};
use editor_core::export_settings::ExportRange;
use editor_core::import::project_importer::{import_project, ImportFormat, ImportedProject};
use editor_core::import::xml_tree::{self, XmlNode};
use editor_core::keyframes::{ClipKeyframes, Keyframe};
use editor_core::title::{Rgba, TitleContent};
use editor_core::*;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

fn fr(n: i64, rate: FrameRate) -> Time { Time(rate.frame().0 * n) }
fn f(n: i64) -> Time { fr(n, FrameRate::NTSC30) }
fn s(x: f64) -> Time { Time::seconds(x) }

struct Sample { project: Project, beach: MediaItem, city: MediaItem, song: MediaItem }

fn item(name: &str, kind: MediaKind, file: &str, duration: Time, size: (i64, i64), rate: Option<FrameRate>, audio: bool) -> MediaItem {
    let mut m = MediaItem::new(name, kind, file, duration);
    m.width = size.0;
    m.height = size.1;
    m.frame_rate = rate;
    m.has_audio = audio;
    m
}

fn clip(media: Id, start: Time, duration: Time, source_start: Time, link: Option<Id>) -> Clip {
    let mut c = Clip::new(media, start, duration);
    c.source_start = source_start;
    c.link_id = link;
    c
}

/// V1: Beach, City (dissolving in), Beach at double speed; V2: a logo; V3: a title. A1: the clips' sound; A2: a
/// song fading in. Two markers.
fn sample(rate: FrameRate) -> Sample {
    let fr = |n: i64| fr(n, rate);
    let mut p = Project::new("Trip & <Friends>");
    p.settings.width = 1920;
    p.settings.height = 1080;
    p.settings.frame_rate = rate;
    let beach = item("Beach", MediaKind::Video, "0A1.mov", fr(1800), (1920, 1080), Some(rate), true);
    let city = item("City.mov", MediaKind::Video, "0B2.mov", fr(1800), (1920, 1080), Some(rate), true);
    let song = item("song", MediaKind::Audio, "0C3.m4a", s(120.0), (0, 0), None, true);
    let logo = item("logo", MediaKind::Image, "0D4.png", Time::ZERO, (800, 600), None, false);
    let title = item("Hello", MediaKind::Title, "", Time::ZERO, (0, 0), None, false);
    p.media = vec![beach.clone(), city.clone(), song.clone(), logo.clone(), title.clone()];
    let (l1, l2, l3) = (Id::new(), Id::new(), Id::new());
    let a = clip(beach.id, fr(0), fr(150), fr(30), Some(l1));
    let mut b = clip(city.id, fr(150), fr(90), fr(300), Some(l2));
    b.transition_in = Some(Transition::new(TransitionKind::CrossDissolve, fr(30)));
    let mut c = clip(beach.id, fr(300), fr(60), fr(600), Some(l3));
    c.speed = 2.0;
    let (mut sa, mut sb, mut sc) = (a.clone(), b.clone(), c.clone());
    sa.id = Id::new();
    sb.id = Id::new();
    sc.id = Id::new();
    sb.volume = 0.5;
    let muted: Vec<Clip> = [a, b, c].into_iter().map(|mut c| { c.muted = true; c }).collect();
    let mut logo_clip = Clip::new(logo.id, fr(60), fr(30));
    logo_clip.transform = ClipTransform { x: 0.1, y: -0.2, scale: 0.5, rotation: 30.0, fit: FitMode::Fit };
    logo_clip.opacity = 0.75;
    let mut title_clip = Clip::new(title.id, fr(10), fr(40));
    let mut content = TitleContent::new("Hello world");
    content.font_name = "HelveticaNeue-Bold".into();
    content.size = 0.1;
    content.color = Rgba::new(1.0, 0.0, 0.0, 1.0);
    title_clip.title = Some(content.to_value());
    let mut music = Clip::new(song.id, fr(30), fr(120));
    music.fade_in = fr(15);
    let track = |kind, name: &str, clips: Vec<Clip>| { let mut t = Track::new(kind, name.into()); t.clips = clips; t };
    p.tracks = vec![
        track(TrackKind::Video, "V1", muted),
        track(TrackKind::Video, "V2", vec![logo_clip]),
        track(TrackKind::Video, "V3", vec![title_clip]),
        track(TrackKind::Audio, "A1", vec![sa, sb, sc]),
        track(TrackKind::Audio, "A2", vec![music]),
    ];
    p.add_marker(fr(45), "Wave", MarkerColor::Blue);
    p.add_marker(fr(90), "Chapter", MarkerColor::Orange);
    assert_eq!(p.problems(), Vec::<String>::new());
    Sample { project: p, beach, city, song }
}

fn export(p: &Project, format: ExchangeFormat) -> ExchangeExport { exchange::export(p, format, &ExchangeOptions::default()) }

fn expected(name: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/exchange_expected").join(name);
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// The file and its notes (warnings, then each file's project name and exported name) as the Swift core wrote them.
fn same_as_swift(name: &str, p: &Project) {
    for format in ExchangeFormat::ALL {
        let out = export(p, format);
        let file = format!("{name}.{}", format.file_extension());
        let text = out.text();
        let want = expected(&file);
        if text != want {
            let line = text.lines().zip(want.lines()).position(|(a, b)| a != b);
            panic!("{file} differs from Swift's at line {line:?}:\n--- rust\n{text}\n--- swift\n{want}");
        }
        let media: Vec<String> = out.media.iter().map(|m| format!("{} {}", m.project_file_name, m.exported_name)).collect();
        let notes = format!("{}\n{}", out.warnings.join("\n"), media.join("\n"));
        assert_eq!(notes, expected(&format!("{file}.notes")), "{file} notes");
    }
}

#[test]
fn the_files_are_the_same_as_swifts() {
    same_as_swift("sample", &sample(FrameRate::NTSC30).project);
    same_as_swift("sample25", &sample(FrameRate::FPS25).project);
    same_as_swift("sample24", &sample(FrameRate::NTSC24).project);

    let mut w = sample(FrameRate::NTSC30).project;
    let mut color = w.tracks[0].clips[0].color_adjustment();
    color.exposure = 1.0;
    w.tracks[0].clips[0].color = color.to_value();
    let mut k = w.tracks[0].clips[0].clip_keyframes();
    k.scale = vec![Keyframe::new(f(30), 1.0, Easing::Linear), Keyframe::new(f(60), 2.0, Easing::Linear)];
    w.tracks[0].clips[0].set_clip_keyframes(&k);
    let k = ClipKeyframes { opacity: vec![Keyframe::new(f(300), 1.0, Easing::EaseIn), Keyframe::new(f(330), 0.0, Easing::Linear)], ..Default::default() };
    w.tracks[0].clips[1].set_clip_keyframes(&k);
    w.tracks[0].clips[1].transition_in.as_mut().unwrap().kind = TransitionKind::Spin;
    let k = ClipKeyframes { volume: vec![Keyframe::new(Time::ZERO, 1.0, Easing::Linear), Keyframe::new(f(60), 0.5, Easing::Linear)], ..Default::default() };
    w.tracks[4].clips[0].set_clip_keyframes(&k);
    let adjustment = MediaItem::new("Look", MediaKind::Adjustment, "", Time::ZERO);
    w.tracks[1].clips.push(Clip::new(adjustment.id, f(200), f(30)));
    w.media.push(adjustment);
    same_as_swift("warnings", &w);

    let mut n = sample(FrameRate::NTSC30).project;
    let ids: Vec<Id> = n.tracks[0].clips[..2].iter().map(|c| c.id).collect();
    n.nest(&ids, Some("Opening")).unwrap();
    same_as_swift("nested", &n);

    let mut r = sample(FrameRate::NTSC30).project;
    r.tracks[0].clips[0].speed = 0.5;
    r.tracks[3].clips[0].speed = 0.5;
    same_as_swift("half", &r);
    r.tracks[0].clips[0].speed = 1.0;
    r.tracks[3].clips[0].speed = 1.0;
    r.tracks[0].clips[0].reversed = true;
    same_as_swift("reversed", &r);
    r.tracks[0].clips[0].reversed = false;
    let v = r.tracks[0].clips[0].id;
    r.set_speed_ramp(v, &[SpeedKey { time: Time::ZERO, speed: 1.0, easing: Easing::EaseInOut }, SpeedKey { time: f(149), speed: 2.0, easing: Easing::EaseInOut }]).unwrap();
    same_as_swift("ramp", &r);

    let mut fo = sample(FrameRate::FPS25).project;
    fo.tracks[0].clips[2].fade_out = fr(10, FrameRate::FPS25);
    fo.tracks[3].clips[2].fade_out = fr(10, FrameRate::FPS25);
    same_as_swift("fadeout25", &fo);

    let mut e = Project::new("Empty \"quoted\" & co");
    e.add_marker(s(2.0), "A <b> & \"c\"", MarkerColor::Blue);
    same_as_swift("empty", &e);
}

/// Each clip as "name start+length @source xspeed" in frames, sorted; titles by their words.
fn clips(p: &Project, kind: TrackKind, rate: FrameRate) -> Vec<String> {
    let n = |t: Time| (t.0 as f64 / rate.frame().0 as f64).round() as i64;
    let mut out = vec![];
    for track in &p.tracks {
        for clip in &track.clips {
            let sounding = track.kind == TrackKind::Audio || (!clip.muted && p.has_sound(clip));
            if !(if kind == TrackKind::Video { track.kind == TrackKind::Video } else { sounding }) { continue; }
            let item = p.media_item(clip.media_id).unwrap();
            let mut name = clip.title_text().map(String::from).unwrap_or_else(|| item.name.clone());
            if let Some(dot) = name.rfind('.') { if name.len() - dot - 1 == 3 && dot > 0 { name.truncate(dot); } }
            let source = if matches!(item.kind, MediaKind::Image | MediaKind::Title) { 0 } else { n(clip.source_start) };
            out.push(format!("{name} {}+{} @{source} x{:?}", n(clip.start), n(clip.duration), clip.speed));
        }
    }
    out.sort();
    out
}

fn reimport(out: &ExchangeExport, rate: Option<FrameRate>) -> ImportedProject {
    import_project(&out.data, &out.file_name, rate).unwrap()
}

fn videos(p: &Project) -> Vec<&Track> { p.tracks.iter().filter(|t| t.kind == TrackKind::Video).collect() }
fn audios(p: &Project) -> Vec<&Track> { p.tracks.iter().filter(|t| t.kind == TrackKind::Audio).collect() }

// MARK: FCPXML

#[test]
fn fcpxml_round_trip() {
    let sample = sample(FrameRate::NTSC30);
    let out = export(&sample.project, ExchangeFormat::Fcpxml);
    assert_eq!(out.file_name, "Trip & -Friends-.fcpxml");
    let text = out.text();
    assert!(text.contains("<fcpxml version=\"1.10\">"));
    assert!(text.contains("frameDuration=\"1001/30000s\""));
    assert_eq!(text.matches("srcEnable=\"audio\"").count(), 0);
    let back = reimport(&out, None);
    assert_eq!(back.format, ImportFormat::Fcpxml);
    assert_eq!(back.project.name, "Trip & <Friends>");
    assert_eq!(back.project.settings.frame_rate, FrameRate::NTSC30);
    assert_eq!(back.project.settings.width, 1920);
    let r = FrameRate::NTSC30;
    assert_eq!(clips(&back.project, TrackKind::Video, r), clips(&sample.project, TrackKind::Video, r));
    assert_eq!(clips(&back.project, TrackKind::Audio, r), clips(&sample.project, TrackKind::Audio, r));
    assert_eq!(back.project.problems(), Vec::<String>::new());
    let p = &back.project;
    let city = videos(p).iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().name == "City.mov").unwrap();
    assert_eq!(city.transition_in.unwrap().kind, TransitionKind::CrossDissolve);
    assert_eq!(city.transition_in.unwrap().duration, f(30));
    assert!((city.volume - 0.5).abs() < 0.001);
    let song = audios(p).iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().kind == MediaKind::Audio).unwrap();
    assert_eq!(song.fade_in, f(15));
    let logo = p.tracks.iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().kind == MediaKind::Image).unwrap();
    assert!((logo.transform.scale - 0.5).abs() < 0.001 && (logo.transform.x - 0.1).abs() < 0.001);
    assert!((logo.transform.y + 0.2).abs() < 0.001 && (logo.transform.rotation - 30.0).abs() < 0.001);
    assert!((logo.opacity - 0.75).abs() < 0.001);
    let title = p.tracks.iter().flat_map(|t| &t.clips).find_map(|c| c.title_content()).unwrap();
    assert_eq!(title.text, "Hello world");
    assert_eq!(title.font_name, "HelveticaNeue-Bold");
    assert!((title.size - 0.1).abs() < 0.0001);
    assert_eq!(title.color, Rgba::new(1.0, 0.0, 0.0, 1.0));
    assert_eq!(p.markers.iter().map(|m| m.time).collect::<Vec<_>>(), vec![f(45), f(90)]);
    assert_eq!(p.markers.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), vec!["Wave", "Chapter"]);
    assert_eq!(p.markers.iter().map(|m| m.color).collect::<Vec<_>>(), vec![MarkerColor::Blue, MarkerColor::Orange]);
    let names: HashSet<String> = back.media.iter().map(|m| m.original_file_name()).collect();
    let want: HashSet<String> = ["Beach.mov", "City.mov", "song.m4a", "logo.png"].iter().map(|s| s.to_string()).collect();
    assert_eq!(names, want);
    assert_eq!(out.media.iter().map(|m| m.exported_name.clone()).collect::<HashSet<_>>(), want);
    assert!(text.contains("src=\"Media/Beach.mov\""));
}

#[test]
fn fcpxml_times_are_exact_at_ntsc() {
    let out = export(&sample(FrameRate::NTSC30).project, ExchangeFormat::Fcpxml).text();
    assert!(out.contains("offset=\"150150/30000s\""));
    assert!(out.contains("duration=\"90090/30000s\""));
    assert!(out.contains("tcFormat=\"DF\""));
    assert!(out.contains("<transition name=\"Cross Dissolve\" offset=\"135135/30000s\" duration=\"30030/30000s\">"));
    let film = export(&sample(FrameRate::NTSC24).project, ExchangeFormat::Fcpxml).text();
    assert!(film.contains("frameDuration=\"1001/24000s\""));
    assert!(film.contains("offset=\"150150/24000s\""));
    let even = export(&sample(FrameRate::FPS25).project, ExchangeFormat::Fcpxml).text();
    assert!(even.contains("frameDuration=\"1/25s\""));
    assert!(even.contains("offset=\"6s\""));
    assert!(even.contains("tcFormat=\"NDF\""));
}

#[test]
fn fcpxml_round_trip_at_other_rates() {
    for rate in [FrameRate::NTSC24, FrameRate::FPS25, FrameRate::NTSC60, FrameRate::FPS24] {
        let sample = sample(rate);
        let back = reimport(&export(&sample.project, ExchangeFormat::Fcpxml), None);
        assert_eq!(back.project.settings.frame_rate, rate);
        assert_eq!(clips(&back.project, TrackKind::Video, rate), clips(&sample.project, TrackKind::Video, rate), "{rate:?}");
        assert_eq!(clips(&back.project, TrackKind::Audio, rate), clips(&sample.project, TrackKind::Audio, rate), "{rate:?}");
    }
}

#[test]
fn fcpxml_speed_reverse_and_ramp() {
    let mut sample = sample(FrameRate::NTSC30);
    let r = FrameRate::NTSC30;
    let v = sample.project.tracks[0].clips[0].id;
    sample.project.tracks[0].clips[0].speed = 0.5;
    sample.project.tracks[3].clips[0].speed = 0.5;
    let out = export(&sample.project, ExchangeFormat::Fcpxml);
    assert!(out.text().contains("<timept time=\"150150/30000s\" value=\"105105/30000s\" interp=\"linear\"/>"));
    let back = reimport(&out, None);
    assert_eq!(clips(&back.project, TrackKind::Video, r), clips(&sample.project, TrackKind::Video, r));

    sample.project.tracks[0].clips[0].speed = 1.0;
    sample.project.tracks[3].clips[0].speed = 1.0;
    sample.project.tracks[0].clips[0].reversed = true;
    let reversed = export(&sample.project, ExchangeFormat::Fcpxml);
    assert!(reversed.text().contains("<timept time=\"0s\" value=\"180180/30000s\" interp=\"linear\"/>"));
    let backwards = reimport(&reversed, None);
    // The same piece of the file, and it comes back playing backwards.
    assert!(!backwards.warnings.iter().any(|w| w.contains("backwards")));
    let first = videos(&backwards.project)[0].clips.iter().find(|c| c.start == Time::ZERO).unwrap();
    assert_eq!(first.source_start, f(30));
    assert!(first.reversed);
    assert_eq!(first.speed, 1.0);

    sample.project.tracks[0].clips[0].reversed = false;
    sample.project.set_speed_ramp(v, &[SpeedKey { time: Time::ZERO, speed: 1.0, easing: Easing::EaseInOut },
                                       SpeedKey { time: f(149), speed: 2.0, easing: Easing::EaseInOut }]).unwrap();
    let ramp = export(&sample.project, ExchangeFormat::Fcpxml).text();
    assert!(ramp.matches("<timept").count() > 9);
}

/// A reversed clip, at normal and double speed, comes back reversed from each format that can say so: the same part
/// of its file, at the same speed.
#[test]
fn reversed_clips_come_back_reversed() {
    for speed in [1.0, 2.0] {
        let mut p = sample(FrameRate::NTSC30).project;
        // Beach (V1's first clip) and its sound, backwards.
        for t in [0, 3] {
            p.tracks[t].clips[0].reversed = true;
            p.tracks[t].clips[0].speed = speed;
            if speed != 1.0 { p.tracks[t].clips[0].duration = f(75); }
        }
        assert_eq!(p.problems(), Vec::<String>::new());
        let original = p.tracks[0].clips[0].clone();
        for format in ExchangeFormat::ALL {
            let back = reimport(&export(&p, format), None);
            assert!(!back.warnings.iter().any(|w| w.contains("backwards")), "{format:?}");
            let clip = videos(&back.project)[0].clips.iter().find(|c| c.start == Time::ZERO).unwrap();
            assert!(clip.reversed, "{format:?} at {speed}");
            assert!((clip.speed - speed).abs() < 0.001, "{format:?}");
            assert_eq!(clip.source_start, original.source_start, "{format:?} at {speed}");
            assert_eq!(clip.duration, original.duration, "{format:?}");
            if format != ExchangeFormat::Fcpxml {
                // Its sound is a clip of its own there, backwards too.
                let sound = audios(&back.project).iter().flat_map(|t| &t.clips).find(|c| c.start == Time::ZERO && c.media_id == clip.media_id);
                assert_eq!(sound.map(|c| c.reversed), Some(true), "{format:?}");
            }
            assert_eq!(back.project.problems(), Vec::<String>::new());
        }
    }
}

#[test]
fn fcpxml_links_and_unlinked_sound() {
    let r = FrameRate::NTSC30;
    let mut sample = sample(r);
    sample.project.tracks[3].clips[1].link_id = None;
    sample.project.tracks[0].clips[1].link_id = None;
    let out = export(&sample.project, ExchangeFormat::Fcpxml);
    assert!(out.text().contains("srcEnable=\"video\""));
    assert!(out.text().contains("srcEnable=\"audio\""));
    let back = reimport(&out, None);
    assert_eq!(clips(&back.project, TrackKind::Audio, r), clips(&sample.project, TrackKind::Audio, r));
    let city = videos(&back.project).iter().flat_map(|t| &t.clips).find(|c| back.project.media_item(c.media_id).unwrap().name == "City.mov").unwrap();
    assert!(city.muted);

    let mut own = self::sample(r).project;
    own.tracks[3].clips.clear();
    for c in own.tracks[0].clips.iter_mut() { c.muted = false; c.link_id = None; }
    let again = reimport(&export(&own, ExchangeFormat::Fcpxml), None);
    assert_eq!(clips(&again.project, TrackKind::Audio, r).len(), 4);
}

#[test]
fn fcpxml_nested_sequence_as_compound_clip() {
    let r = FrameRate::NTSC30;
    let mut sample = sample(r);
    let keep = |list: Vec<String>| list.into_iter().filter(|c| !c.starts_with("Hello") && !c.starts_with("logo")).collect::<Vec<_>>();
    let before = keep(clips(&sample.project, TrackKind::Video, r));
    let ids: Vec<Id> = sample.project.tracks[0].clips[..2].iter().map(|c| c.id).collect();
    let compound = sample.project.nest(&ids, Some("Opening")).unwrap();
    let compound_clip = sample.project.tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == compound || c.id == compound).unwrap();
    assert!(sample.project.is_compound_clip(compound_clip));
    let out = export(&sample.project, ExchangeFormat::Fcpxml).text();
    assert!(out.contains("<ref-clip ref="));
    assert!(out.contains("<media id="));
    assert!(out.contains("name=\"Opening\""));
    // It comes back as a compound clip of a sequence holding the same clips.
    let back = reimport(&export(&sample.project, ExchangeFormat::Fcpxml), None);
    assert_eq!(back.warnings, Vec::<String>::new());
    let q = &back.project;
    assert_eq!(q.problems(), Vec::<String>::new());
    assert_eq!(keep(clips(q, TrackKind::Video, r)), ["Beach 300+60 @600 x2.0", "Opening 0+240 @0 x1.0"]);
    let opening = videos(q).iter().flat_map(|t| &t.clips).find(|c| q.media_item(c.media_id).is_some_and(|m| m.name == "Opening")).unwrap();
    assert!(q.is_compound_clip(opening));
    let inside = q.focused(opening.media_id).unwrap();
    assert_eq!(clips(&inside, TrackKind::Video, r), before.iter().filter(|c| !c.contains("x2.0")).cloned().collect::<Vec<_>>());
    let original = sample.project.focused(compound_clip.media_id).unwrap();
    assert_eq!(clips(&inside, TrackKind::Audio, r), clips(&original, TrackKind::Audio, r));
}

// MARK: Final Cut Pro 7 XML

#[test]
fn xmeml_round_trip() {
    let r = FrameRate::NTSC30;
    let sample = sample(r);
    let out = export(&sample.project, ExchangeFormat::Xmeml);
    assert_eq!(out.file_name, "Trip & -Friends-.xml");
    let text = out.text();
    assert!(text.contains("<xmeml version=\"4\">"));
    assert!(text.contains("<timebase>30</timebase>"));
    assert!(text.contains("<ntsc>TRUE</ntsc>"));
    assert_eq!(text.matches("<pathurl>Media/Beach.mov</pathurl>").count(), 1);
    let back = reimport(&out, None);
    assert_eq!(back.format, ImportFormat::Xmeml);
    assert_eq!(back.project.settings.frame_rate, r);
    assert_eq!(clips(&back.project, TrackKind::Video, r), clips(&sample.project, TrackKind::Video, r));
    assert_eq!(clips(&back.project, TrackKind::Audio, r), clips(&sample.project, TrackKind::Audio, r));
    assert_eq!(back.project.problems(), Vec::<String>::new());
    let p = &back.project;
    let city = videos(p).iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().name == "City.mov").unwrap();
    assert_eq!(city.transition_in.unwrap().duration, f(30));
    let city_sound = audios(p).iter().flat_map(|t| &t.clips).find(|c| c.media_id == city.media_id).unwrap();
    assert!((city_sound.volume - 0.5).abs() < 0.001);
    assert_eq!(city_sound.transition_in.unwrap().duration, f(30));
    let song = audios(p).iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().kind == MediaKind::Audio).unwrap();
    assert_eq!(song.fade_in, f(15));
    let title = videos(p).iter().flat_map(|t| &t.clips).find_map(|c| c.title_content()).unwrap();
    assert_eq!(title.text, "Hello world");
    assert_eq!(title.font_name, "HelveticaNeue-Bold");
    assert_eq!(p.markers.iter().map(|m| m.time).collect::<Vec<_>>(), vec![f(45), f(90)]);
}

fn all<'a>(root: &'a XmlNode, name: &str) -> Vec<&'a XmlNode> {
    let mut out = vec![];
    root.all(name, &mut out);
    out
}

#[test]
fn xmeml_links_speed_and_transition_edges() {
    let out = export(&sample(FrameRate::NTSC30).project, ExchangeFormat::Xmeml).text();
    let root = xml_tree::parse(out.as_bytes()).unwrap();
    let items = all(&root, "clipitem");
    let beach: Vec<&&XmlNode> = items.iter().filter(|i| i.value("name").as_deref() == Some("Beach")).collect();
    assert_eq!(beach.len(), 4);
    for i in &beach { assert_eq!(i.children_named("link").count(), 2); }
    let refs: HashSet<String> = beach[0].children_named("link").filter_map(|l| l.value("linkclipref")).collect();
    assert!(refs.contains(beach[0].attr("id").unwrap()));
    let city = items.iter().find(|i| i.value("name").as_deref() == Some("City.mov")).unwrap();
    assert_eq!(city.value("start").as_deref(), Some("-1"));
    assert_eq!(city.value("end").as_deref(), Some("240"));
    assert_eq!(city.value("in").as_deref(), Some("300"));
    assert_eq!(beach[0].value("end").as_deref(), Some("-1"));
    let transitions = all(&root, "transitionitem");
    let dissolve = transitions.iter().find(|t| t.value("alignment").as_deref() == Some("center")).unwrap();
    assert_eq!(dissolve.value("start").as_deref(), Some("135"));
    assert_eq!(dissolve.value("end").as_deref(), Some("165"));
    let fast = beach.iter().find(|i| i.value("start").as_deref() == Some("300")).unwrap();
    assert_eq!(fast.value("in").as_deref(), Some("600"));
    assert_eq!(fast.value("out").as_deref(), Some("720"));
    assert!(out.contains("<effectid>timeremap</effectid>"));
    assert!(out.contains("<value>200</value>"));
}

#[test]
fn xmeml_fades_beside_touching_clips() {
    let mut sample = sample(FrameRate::NTSC30);
    sample.project.tracks[0].clips[1].fade_out = f(10);
    sample.project.tracks[3].clips[1].fade_out = f(10);
    sample.project.tracks[0].clips[2].start = f(240);
    sample.project.tracks[3].clips[2].start = f(240);
    let back = reimport(&export(&sample.project, ExchangeFormat::Xmeml), None);
    let p = &back.project;
    let city = videos(p)[0].clips.iter().find(|c| p.media_item(c.media_id).unwrap().name == "City.mov").unwrap();
    assert_eq!(city.fade_out, f(10));
    let after = videos(p)[0].clips.iter().find(|c| c.start == f(240)).unwrap();
    assert!(after.transition_in.is_none());
    assert_eq!(after.fade_in, Time::ZERO);
}

#[test]
fn xmeml_nested_sequence() {
    let mut sample = sample(FrameRate::NTSC30);
    let ids: Vec<Id> = sample.project.tracks[0].clips[..2].iter().map(|c| c.id).collect();
    sample.project.nest(&ids, Some("Opening")).unwrap();
    let out = export(&sample.project, ExchangeFormat::Xmeml).text();
    let root = xml_tree::parse(out.as_bytes()).unwrap();
    let sequences = all(&root, "sequence");
    let nested: Vec<&&XmlNode> = sequences.iter().filter(|s| s.value("name").as_deref() == Some("Opening")).collect();
    assert_eq!(nested.len(), 1);
    let id = nested[0].attr("id").unwrap();
    assert_eq!(sequences.iter().filter(|s| s.attr("id") == Some(id)).count(), 2);
    assert!(nested[0].path(&["media", "video", "track", "clipitem"]).is_some());
    // Read back: a compound clip (picture and its sound) of one sequence holding the same clips.
    let back = reimport(&export(&sample.project, ExchangeFormat::Xmeml), None);
    assert_eq!(back.warnings, Vec::<String>::new());
    let q = &back.project;
    assert_eq!(q.problems(), Vec::<String>::new());
    assert_eq!(q.nested.len(), 1);
    assert_eq!(q.nested[0].name, "Opening");
    let compounds: Vec<&Clip> = q.tracks.iter().flat_map(|t| &t.clips).filter(|c| q.is_compound_clip(c)).collect();
    assert_eq!(compounds.len(), 2);
    assert!(compounds.iter().all(|c| c.media_id == compounds[0].media_id));
    let r = FrameRate::NTSC30;
    let original = sample.project.focused(sample.project.nested[0].id).unwrap();
    let inside = q.focused(compounds[0].media_id).unwrap();
    assert_eq!(clips(&inside, TrackKind::Video, r), clips(&original, TrackKind::Video, r));
    assert_eq!(clips(&inside, TrackKind::Audio, r), clips(&original, TrackKind::Audio, r));
    assert_eq!(clips(q, TrackKind::Video, r), clips(&sample.project, TrackKind::Video, r));
}

// MARK: EDL

#[test]
fn edl_round_trip() {
    let sample = sample(FrameRate::NTSC30);
    let out = export(&sample.project, ExchangeFormat::Edl);
    assert_eq!(out.file_name, "Trip & -Friends-.edl");
    let text = out.text();
    assert!(text.starts_with("TITLE: Trip & <Friends>\nFCM: DROP FRAME\n"));
    assert!(text.contains("001  BEACH    V     C        00:00:01;00 00:00:05;15 01:00:00;00 01:00:04;15"));
    assert!(text.contains("* SOURCE FILE: Beach.mov"));
    assert!(text.contains("D    030"));
    assert!(text.contains("M2   BEACH    060.0"));
    assert!(text.contains("* LOC: 01:00:01;15 BLUE    Wave"));
    assert!(out.warnings.iter().any(|w| w.contains("first video track") && w.contains("logo") && w.contains("Hello world")));
    let back = reimport(&out, Some(FrameRate::NTSC30));
    assert_eq!(back.format, ImportFormat::Edl);
    let p = &back.project;
    let main: Vec<String> = videos(p)[0].clips.iter().map(|c| format!("{} {}+{} @{} x{:?}", p.media_item(c.media_id).unwrap().name,
        c.start.0 / f(1).0, c.duration.0 / f(1).0, c.source_start.0 / f(1).0, c.speed)).collect();
    assert_eq!(main, vec!["Beach 0+150 @30 x1.0", "City.mov 150+90 @300 x1.0", "Beach 300+60 @600 x2.0"]);
    assert_eq!(videos(p)[0].clips[1].transition_in.unwrap().duration, f(30));
    let song = audios(p).iter().flat_map(|t| &t.clips).find(|c| p.media_item(c.media_id).unwrap().name == "song").unwrap();
    assert_eq!(song.start, f(30));
    assert_eq!(song.fade_in, f(15));
    assert_eq!(audios(p).iter().map(|t| t.clips.len()).sum::<usize>(), 4);
}

#[test]
fn edl_fade_out_and_non_drop_frame() {
    let r = FrameRate::FPS25;
    let mut sample = sample(r);
    sample.project.tracks[0].clips[2].fade_out = fr(10, r);
    sample.project.tracks[3].clips[2].fade_out = fr(10, r);
    let out = export(&sample.project, ExchangeFormat::Edl);
    assert!(out.text().contains("FCM: NON-DROP FRAME"));
    assert!(out.text().contains("BL       V     D    010 00:00:00:00 00:00:00:10 01:00:14:00 01:00:14:10"));
    let back = reimport(&out, Some(r));
    let last = videos(&back.project)[0].clips.last().unwrap();
    assert_eq!(last.end(), fr(360, r));
    assert_eq!(last.fade_out, fr(10, r));
}

#[test]
fn drop_frame_timecodes() {
    let tc = |n: i64| edl::timecode(n, 30, true);
    assert_eq!(tc(0), "00:00:00;00");
    assert_eq!(tc(1799), "00:00:59;29");
    assert_eq!(tc(1800), "00:01:00;02");
    assert_eq!(tc(17982), "00:10:00;00");
    assert_eq!(tc(107892), "01:00:00;00");
    for n in [0, 1, 1799, 1800, 1801, 3597, 3598, 17981, 17982, 107892, 123456] {
        assert_eq!(editor_core::import::edl::frames(&tc(n), 30, true), n, "{}", tc(n));
    }
    assert_eq!(edl::timecode(3600 * 25 + 26, 25, false), "01:00:01:01");
    assert_eq!(edl::timecode(215784, 60, true), "01:00:00;00");
}

// MARK: Warnings, names, packages

#[test]
fn media_names_are_unique_and_safe() {
    let mut p = Project::new("a/b:c");
    let one = MediaItem::new("Clip", MediaKind::Video, "x1.mov", s(5.0));
    let two = MediaItem::new("Clip.MOV", MediaKind::Video, "x2.mov", s(5.0));
    let three = MediaItem::new("../../etc/passwd", MediaKind::Video, "x3.mp4", s(5.0));
    let unlinked = MediaItem::new("Gone", MediaKind::Video, "", s(5.0));
    p.tracks[0].clips = vec![Clip::new(one.id, Time::ZERO, s(1.0)), Clip::new(two.id, s(1.0), s(1.0)),
                             Clip::new(three.id, s(2.0), s(1.0)), Clip::new(unlinked.id, s(3.0), s(1.0))];
    p.media = vec![one, two, three, unlinked];
    let out = export(&p, ExchangeFormat::Fcpxml);
    assert_eq!(out.file_name, "a-b-c.fcpxml");
    assert_eq!(out.media.iter().map(|m| m.exported_name.as_str()).collect::<Vec<_>>(), vec!["Clip.mov", "Clip 2.mov", "-..-etc-passwd.mp4", "Gone"]);
    assert!(out.media.iter().all(|m| editor_core::archive::zip::path_is_safe(&format!("P/Media/{}", m.exported_name))));
    assert!(out.warnings.iter().any(|w| w.contains("isn't linked")));
}

#[test]
fn package_holds_the_file_and_media() {
    let sample = sample(FrameRate::NTSC30);
    let out = export(&sample.project, ExchangeFormat::Fcpxml);
    let folder = std::env::temp_dir().join(format!("exchange-{}", Id::new()));
    std::fs::create_dir_all(&folder).unwrap();
    let mut files: HashMap<Id, PathBuf> = HashMap::new();
    for item in [&sample.beach, &sample.city, &sample.song] {
        let path = folder.join(&item.file_name);
        std::fs::write(&path, item.name.as_bytes()).unwrap();
        files.insert(item.id, path);
    }
    let zip = folder.join("out.zip");
    package::write_zip(&out, &files, &zip, &ExchangeOptions::default(), None).unwrap();
    let reader = editor_core::archive::zip::ZipReader::open(&zip, None).unwrap();
    let paths: HashSet<&str> = reader.entries.iter().map(|e| e.path.as_str()).collect();
    assert_eq!(paths, ["Trip & -Friends-/Trip & -Friends-.fcpxml", "Trip & -Friends-/Media/Beach.mov",
                       "Trip & -Friends-/Media/City.mov", "Trip & -Friends-/Media/song.m4a"].into_iter().collect());
    let xml = reader.data(reader.entry("Trip & -Friends-/Trip & -Friends-.fcpxml").unwrap()).unwrap();
    assert_eq!(xml, out.data);
    assert_eq!(reader.data(reader.entry("Trip & -Friends-/Media/City.mov").unwrap()).unwrap(), b"City.mov");
    let made = package::write_folder(&out, &files, &folder, &ExchangeOptions::default()).unwrap();
    assert!(made.join("Media").join("song.m4a").is_file());
    let _ = std::fs::remove_dir_all(folder);
}

#[test]
fn empty_project_and_escaping() {
    let mut p = Project::new("Empty \"quoted\" & co");
    p.add_marker(s(2.0), "A <b> & \"c\"", MarkerColor::Blue);
    for format in ExchangeFormat::ALL {
        let out = export(&p, format);
        if format != ExchangeFormat::Edl { assert!(xml_tree::parse(&out.data).is_ok(), "{format:?}"); }
    }
    let back = reimport(&export(&p, ExchangeFormat::Fcpxml), None);
    assert_eq!(back.project.markers[0].name, "A <b> & \"c\"");
}

#[test]
fn formats_and_options() {
    assert_eq!(ExchangeFormat::from_action_id("file.exportEDL"), Some(ExchangeFormat::Edl));
    assert_eq!(ExchangeFormat::Xmeml.file_extension(), "xml");
    let p = sample(FrameRate::NTSC30).project;
    let absolute = exchange::export(&p, ExchangeFormat::Xmeml, &ExchangeOptions::new("Media", Some("file:///D:/My Footage".into()), 1));
    assert!(absolute.text().contains("<pathurl>file:///D:/My Footage/Beach.mov</pathurl>"));
    assert_eq!(ExchangeOptions::new("", None, 40).start_hour, 23);
}

// MARK: Chapters

fn marked(times: &[(f64, &str)], length: f64) -> Project {
    let mut p = Project::new("Chapters");
    p.settings.frame_rate = FrameRate::FPS30;
    let image = MediaItem::new("photo", MediaKind::Image, "photo.jpg", Time::ZERO);
    let id = image.id;
    p.media.push(image);
    let v1 = p.tracks[0].id;
    p.insert(id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    p.tracks[0].clips[0].duration = s(length);
    for (time, name) in times { p.add_marker(s(*time), name, MarkerColor::Blue); }
    p
}

#[test]
fn youtube_chapters() {
    let p = marked(&[(0.0, "Intro"), (65.0, "Setup"), (30.6, "Unboxing")], 120.0);
    let (text, warnings) = p.youtube_chapters(ExportRange::Whole);
    assert_eq!(text, "00:00 Intro\n00:30 Unboxing\n01:05 Setup");
    assert!(warnings.is_empty());
}

#[test]
fn youtube_chapter_warnings() {
    let p = marked(&[(5.0, "A"), (12.0, ""), (40.0, "Line\nbreak")], 45.0);
    let (text, warnings) = p.youtube_chapters(ExportRange::Whole);
    assert_eq!(text, "00:00 Intro\n00:05 A\n00:12 Chapter 2\n00:40 Line break");
    assert_eq!(warnings, vec![ChapterWarning::AddedStart, ChapterWarning::TooShort { title: "Intro".into(), seconds: 5.0 },
                              ChapterWarning::TooShort { title: "A".into(), seconds: 7.0 },
                              ChapterWarning::TooShort { title: "Line break".into(), seconds: 5.0 }]);
    assert_eq!(marked(&[], 120.0).youtube_chapters(ExportRange::Whole).1, vec![ChapterWarning::NoMarkers]);
    assert_eq!(marked(&[(0.5, "Only")], 120.0).youtube_chapters(ExportRange::Whole).1, vec![ChapterWarning::TooFew { count: 1 }]);
    assert!(!ChapterWarning::TooFew { count: 2 }.message().is_empty());
}

#[test]
fn chapters_in_a_range_and_long_videos() {
    let p = marked(&[(10.0, "A"), (20.0, "B"), (3700.0, "C")], 4000.0);
    let ranged = p.chapters(ExportRange::Range(TimeRange::new(s(15.0), s(85.0))));
    assert_eq!(ranged, vec![Chapter { start: s(5.0), title: "B".into() }]);
    let (text, _) = p.youtube_chapters(ExportRange::Whole);
    assert!(text.ends_with("1:01:40 C"), "{text}");
    assert!(text.starts_with("0:00:00 Intro"));
}

#[test]
fn chapter_samples() {
    let p = marked(&[(10.0, "A"), (20.0, "B")], 30.0);
    let window = TimeRange::new(Time::ZERO, s(30.0));
    let samples = p.chapter_samples(window);
    assert_eq!(samples.iter().map(|s| s.text.as_str()).collect::<Vec<_>>(), vec!["Intro", "A", "B"]);
    assert_eq!(samples.last().unwrap().range.end(), s(30.0));
    assert!(marked(&[], 30.0).chapter_samples(window).is_empty());
}

/// A typical project through Premiere XML and FCPXML and back: tracks, clips, speed, transitions, markers, a title,
/// opacity and position, fades, and opacity and volume keyframes all come back, with nothing to warn about.
#[test]
fn a_typical_project_round_trips_through_premiere_and_final_cut_xml() {
    let mut p = sample(FrameRate::NTSC30).project;
    // On City (its file from frame 300 on): opacity on the picture, volume on its sound.
    let k = ClipKeyframes { opacity: vec![Keyframe::new(f(310), 1.0, Easing::Linear), Keyframe::new(f(350), 0.2, Easing::Linear)], ..Default::default() };
    p.tracks[0].clips[1].set_clip_keyframes(&k);
    let k = ClipKeyframes { volume: vec![Keyframe::new(f(310), 1.0, Easing::Linear), Keyframe::new(f(350), 0.3, Easing::Linear)], ..Default::default() };
    p.tracks[3].clips[1].set_clip_keyframes(&k);
    let frames = |k: &[Keyframe]| k.iter().map(|k| (k.time.0 / f(1).0, (k.value * 1000.0).round() / 1000.0)).collect::<Vec<_>>();
    for format in [ExchangeFormat::Xmeml, ExchangeFormat::Fcpxml] {
        let out = export(&p, format);
        assert_eq!(out.warnings, Vec::<String>::new(), "{format:?}");
        let back = reimport(&out, None);
        assert_eq!(back.warnings, Vec::<String>::new(), "{format:?}");
        let q = &back.project;
        assert_eq!(q.problems(), Vec::<String>::new());
        assert_eq!(clips(q, TrackKind::Video, FrameRate::NTSC30), clips(&p, TrackKind::Video, FrameRate::NTSC30), "{format:?}");
        assert_eq!(q.markers.iter().map(|m| (m.time, m.name.as_str())).collect::<Vec<_>>(), vec![(f(45), "Wave"), (f(90), "Chapter")]);
        let v = videos(q);
        let city = &v[0].clips[1];
        assert_eq!(city.transition_in.as_ref().map(|t| (t.kind, t.duration)), Some((TransitionKind::CrossDissolve, f(30))), "{format:?}");
        assert_eq!(v[0].clips[2].speed, 2.0);
        assert_eq!(frames(&city.clip_keyframes().opacity), vec![(310, 1.0), (350, 0.2)], "{format:?}");
        // The sound's volume: on City's own sound clip (Premiere), or on City itself (Final Cut keeps them together).
        let sound = audios(q).iter().flat_map(|t| t.clips.iter()).find(|c| c.media_id == city.media_id).unwrap_or(city);
        assert_eq!(frames(&sound.clip_keyframes().volume), vec![(310, 1.0), (350, 0.3)], "{format:?}");
        let logo = &v[1].clips[0];
        assert!((logo.opacity - 0.75).abs() < 1e-9);
        let t = logo.transform;
        assert!((t.x - 0.1).abs() < 1e-6 && (t.y + 0.2).abs() < 1e-6 && (t.scale - 0.5).abs() < 1e-6 && (t.rotation - 30.0).abs() < 1e-6, "{format:?} {t:?}");
        let title = v[2].clips[0].title_content().unwrap();
        assert_eq!((title.text.as_str(), title.font_name.as_str()), ("Hello world", "HelveticaNeue-Bold"), "{format:?}");
        let song = audios(q).iter().flat_map(|t| t.clips.iter()).find(|c| q.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Audio)).unwrap();
        assert_eq!((song.start, song.fade_in), (f(30), f(15)), "{format:?}");
    }
}
