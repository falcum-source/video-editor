//! The subtitle, timed text and still parts of ExportExtrasTests.swift, with the same inputs and expected values.

use editor_core::export_settings::{ExportRange, ExportResolution};
use editor_core::still_export::{AnimatedColorQuality, AnimatedExportSettings, AnimatedImageFormat, FrameSequenceSettings,
                                StillExportSettings, StillImageFormat};
use editor_core::subtitles::{is_captions, subtitle_writer, timed_text, SubtitleCue, SubtitleFormat, SubtitleOptions};
use editor_core::title::default_title;
use editor_core::{Clip, FrameRate, Id, MediaItem, MediaKind, PlaceMode, Project, ProjectSettings, Time, TimeRange, TrackKind};
use serde_json::json;
use std::collections::BTreeSet;

fn s(x: f64) -> Time { Time::seconds(x) }
fn span(a: f64, b: f64) -> TimeRange { TimeRange::new(s(a), s(b) - s(a)) }

fn item(name: &str, kind: MediaKind, duration: Time, size: (i64, i64), audio: bool) -> MediaItem {
    MediaItem { id: Id::new(), name: name.into(), kind, file_name: format!("{name}.file"), duration, width: size.0, height: size.1,
                frame_rate: if kind == MediaKind::Video { Some(FrameRate::FPS30) } else { None }, has_audio: audio,
                extra: Default::default() }
}

/// As makeProject() in the Swift tests: a 10 s video with sound, a song and a photo.
fn make_project() -> (Project, Id, Id) {
    let mut p = Project::new("Test");
    let video = item("clip", MediaKind::Video, s(10.0), (1920, 1080), true);
    let audio = item("song", MediaKind::Audio, s(60.0), (0, 0), true);
    let image = item("photo", MediaKind::Image, Time::ZERO, (4000, 3000), false);
    let ids = (video.id, image.id);
    p.media = vec![video, audio, image];
    (p, ids.0, ids.1)
}

/// What `addCaptions` makes: a video track named "Captions" on top, a title clip per caption, 0.38 down.
fn add_captions(p: &mut Project, captions: &[(&str, TimeRange)]) -> Id {
    let track = p.add_track(TrackKind::Video);
    let t = p.tracks.iter().position(|x| x.id == track).unwrap();
    p.tracks[t].name = "Captions".into();
    for (text, range) in captions {
        let title = MediaItem { id: Id::new(), name: text.lines().next().unwrap_or("Title").into(), kind: MediaKind::Title,
            file_name: String::new(), duration: Time::ZERO, width: 0, height: 0, frame_rate: None, has_audio: false,
            extra: Default::default() };
        let mut clip = Clip::new(title.id, range.start, range.duration);
        clip.title = Some(default_title(text));
        clip.transform.y = 0.38;
        p.media.push(title);
        p.tracks[t].clips.push(clip);
    }
    track
}

/// A 20-second video with captions "Hello there." (1–3 s) and "How are\nyou?" (3.5–6 s).
fn captioned() -> (Project, Id) {
    let (mut p, video, _) = make_project();
    p.settings.frame_rate = FrameRate::FPS30;
    let v1 = p.tracks[0].id;
    p.insert(video, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    p.insert(video, v1, s(10.0), PlaceMode::NearestFree, true).unwrap();
    let id = add_captions(&mut p, &[("Hello there.", span(1.0, 3.0)), ("How are\nyou?", span(3.5, 6.0))]);
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    (p, id)
}

fn options() -> SubtitleOptions { SubtitleOptions::default() }

#[test]
fn srt() {
    let (p, _) = captioned();
    assert_eq!(p.subtitle_text(SubtitleFormat::Srt, &options()),
               "1\n00:00:01,000 --> 00:00:03,000\nHello there.\n\n2\n00:00:03,500 --> 00:00:06,000\nHow are\nyou?\n\n");
}

#[test]
fn web_vtt() {
    let (p, _) = captioned();
    assert_eq!(p.subtitle_text(SubtitleFormat::WebVtt, &options()),
               "WEBVTT\n\n1\n00:00:01.000 --> 00:00:03.000\nHello there.\n\n2\n00:00:03.500 --> 00:00:06.000\nHow are\nyou?\n\n");
}

#[test]
fn timestamps() {
    assert_eq!(subtitle_writer::timestamp(0, ","), "00:00:00,000");
    assert_eq!(subtitle_writer::timestamp(3_723_004, "."), "01:02:03.004");
    assert_eq!(subtitle_writer::timestamp(100 * 3_600_000, ","), "100:00:00,000");
    assert_eq!(subtitle_writer::timestamp(-5, ","), "00:00:00,000");
    let frame = FrameRate::NTSC30.frame();
    assert_eq!(subtitle_writer::milliseconds(TimeRange::new(frame, frame)), (33, 67));
    let tiny = subtitle_writer::milliseconds(TimeRange::new(s(1.0), Time(10)));
    assert_eq!(tiny.1, tiny.0 + 1);
}

#[test]
fn escaping_and_blank_lines() {
    let cue = SubtitleCue::new(&subtitle_writer::clean_lines("a < b && c > d\r\n\r\n\tnext  "), span(0.0, 1.0));
    assert_eq!(cue.text, "a < b && c > d\nnext");
    assert!(subtitle_writer::web_vtt(std::slice::from_ref(&cue)).contains("a &lt; b &amp;&amp; c &gt; d\nnext\n"));
    assert!(subtitle_writer::srt(std::slice::from_ref(&cue)).contains("a < b && c > d\nnext\n"));
    let arrow = SubtitleCue::new("x --> y", span(0.0, 1.0));
    assert_eq!(subtitle_writer::web_vtt(&[arrow]).split("-->").count(), 2);
}

#[test]
fn styling() {
    let (mut p, id) = captioned();
    let t = p.tracks.iter().position(|x| x.id == id).unwrap();
    let title = p.tracks[t].clips[0].title.as_mut().unwrap();
    title["text"] = json!("Hello THERE!");
    title["color"] = json!({"red": 1, "green": 0.8, "blue": 0, "alpha": 1});
    title["uppercase"] = json!(true);
    let styled = SubtitleOptions { keep_styling: true, ..options() };
    let srt = p.subtitle_text(SubtitleFormat::Srt, &styled);
    assert!(srt.contains("<font color=\"#FFCC00\">HELLO <b>THERE!</b></font>"), "{srt}");
    let vtt = p.subtitle_text(SubtitleFormat::WebVtt, &styled);
    assert!(vtt.contains("STYLE\n::cue(.cffcc00) { color: #FFCC00; }"), "{vtt}");
    assert!(vtt.contains("00:00:01.000 --> 00:00:03.000 line:88% align:center\n<c.cffcc00>HELLO <b>THERE!</b></c>"), "{vtt}");
    assert!(p.subtitle_text(SubtitleFormat::Srt, &options()).contains("\nHello THERE!\n"));
}

#[test]
fn range_cuts_and_shifts() {
    let (p, _) = captioned();
    let ranged = SubtitleOptions { range: ExportRange::Range(span(2.0, 5.0)), ..options() };
    let cues = p.subtitle_cues(&ranged);
    assert_eq!(cues.iter().map(|c| c.range).collect::<Vec<_>>(), vec![span(0.0, 1.0), span(1.5, 3.0)]);
    let shifted = p.subtitle_cues(&SubtitleOptions { offset: s(10.0), ..ranged });
    assert_eq!(shifted[0].range.start, s(10.0));
    assert!(p.subtitle_cues(&SubtitleOptions { range: ExportRange::Range(span(7.0, 9.0)), ..options() }).is_empty());
}

#[test]
fn track_choice() {
    let (mut p, first) = captioned();
    let second = add_captions(&mut p, &[("Bonjour", span(1.0, 2.0))]);
    assert_eq!(p.caption_tracks().iter().map(|t| t.id).collect::<Vec<_>>(), vec![second, first]);
    assert_eq!(p.subtitle_cues(&options()).iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), vec!["Bonjour"]);
    assert_eq!(p.subtitle_cues(&SubtitleOptions { track_id: Some(first), ..options() }).len(), 2);
    assert!(p.subtitle_cues(&SubtitleOptions { track_id: Some(Id::new()), ..options() }).is_empty());
    let t = p.tracks.iter().position(|x| x.id == first).unwrap();
    p.tracks[t].name = "English".into();
    assert!(!is_captions(&p.tracks[t]));
    assert!(p.subtitle_source_tracks().iter().any(|x| x.id == first));
    assert_eq!(p.subtitle_cues(&SubtitleOptions { track_id: Some(first), ..options() }).len(), 2);
}

#[test]
fn transcript() {
    let cues: Vec<SubtitleCue> = [("One two", 0.0, 1.0), ("three.", 1.2, 2.0), ("Four\nfive", 5.0, 6.0)]
        .iter().map(|(t, a, b)| SubtitleCue::new(t, span(*a, *b))).collect();
    assert_eq!(subtitle_writer::text(&cues, SubtitleFormat::PlainText), "One two three.\n\nFour five\n");
    assert_eq!(subtitle_writer::text(&[], SubtitleFormat::PlainText), "");
}

#[test]
fn hiding_captions() {
    let (p, id) = captioned();
    let hidden = p.hiding_captions();
    assert!(hidden.tracks.iter().find(|t| t.id == id).unwrap().hidden);
    assert_eq!(hidden.tracks.iter().filter(|t| t.hidden).count(), 1);
    assert!(hidden.problems().is_empty());
}

#[test]
fn timed_text_samples_cover_the_window() {
    let window = span(0.0, 10.0);
    let samples = timed_text::samples(&[("a".into(), span(1.0, 4.0)), ("b".into(), span(3.0, 5.0)), ("c".into(), span(9.0, 12.0))], window);
    assert_eq!(samples.iter().map(|x| x.text.as_str()).collect::<Vec<_>>(), vec!["", "a", "b", "", "c"]);
    assert_eq!(samples.first().unwrap().range.start, window.start);
    assert_eq!(samples.last().unwrap().range.end(), window.end());
    for w in samples.windows(2) { assert_eq!(w[0].range.end(), w[1].range.start); }
    assert_eq!(samples[1].range.end(), s(3.0));
    assert_eq!(timed_text::samples(&[], window).iter().map(|x| x.text.as_str()).collect::<Vec<_>>(), vec![""]);
    assert!(timed_text::samples(&[], TimeRange::new(s(1.0), Time::ZERO)).is_empty());
}

#[test]
fn timed_text_bytes() {
    assert_eq!(timed_text::sample_data(""), vec![0, 0]);
    assert_eq!(timed_text::sample_data("hé"), vec![0, 3, 0x68, 0xC3, 0xA9]);
    let long = "é".repeat(40_000);
    let data = timed_text::sample_data(&long);
    assert_eq!(((data[0] as usize) << 8) | data[1] as usize, data.len() - 2);
    assert_eq!((data.len() - 2) % 2, 0);
    let d = timed_text::sample_description(1920, 1080, None);
    assert_eq!(u32::from_be_bytes([d[0], d[1], d[2], d[3]]) as usize, d.len());
    assert_eq!(&d[4..8], b"tx3g");
    assert_eq!(&d[d.len() - 19..d.len() - 15], b"ftab");
    assert_eq!(d.len(), 8 + 8 + 4 + 2 + 4 + 8 + 12 + 8 + 2 + 2 + 1 + 10);
}

/// A project with one photo stretched to `length` seconds, at 30 fps (`marked` in the Swift tests, without markers).
fn marked(length: f64) -> Project {
    let (mut p, _, image) = make_project();
    p.settings.frame_rate = FrameRate::FPS30;
    let v1 = p.tracks[0].id;
    p.insert(image, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    p.tracks[0].clips[0].duration = s(length);
    p
}

#[test]
fn still_settings() {
    let project = ProjectSettings { width: 1920, height: 1080, ..ProjectSettings::default() };
    assert_eq!(StillExportSettings::default().size(&project).0, 1920);
    let small = StillExportSettings { resolution: ExportResolution::Custom { width: 640, height: 0 }, ..Default::default() };
    assert_eq!(small.size(&project), (640, 360));
    assert_eq!(StillExportSettings { quality: 7.0, ..Default::default() }.clamped_quality(), 1.0);
    assert_eq!(StillImageFormat::Jpeg.file_extension(), "jpg");
}

#[test]
fn frame_sequence_times() {
    let p = marked(25.0);
    let every = |interval: f64| FrameSequenceSettings { interval, ..Default::default() };
    assert_eq!(every(10.0).times(&p), vec![s(0.0), s(10.0), s(20.0)]);
    assert_eq!(every(0.0).times(&p), vec![s(0.0), s(10.0), s(20.0)]);
    let frames = every(0.001).times(&marked(40.0));
    assert_eq!(frames.len(), FrameSequenceSettings::MAX_FRAMES);
    assert_eq!(frames[1], FrameRate::FPS30.frame());
    let mut ntsc = p.clone();
    ntsc.settings.frame_rate = FrameRate::NTSC30;
    for t in every(1.5).times(&ntsc) { assert_eq!(FrameRate::NTSC30.floor(t), t); }
}

#[test]
fn animated_frames() {
    let p = marked(2.0);
    let gif = AnimatedExportSettings { format: AnimatedImageFormat::Gif, fps: 15.0, ..Default::default() };
    let frames = gif.frames(&p);
    assert_eq!(frames.len(), 30);
    let total: f64 = frames.iter().map(|f| f.1).sum();
    assert!((total - 2.0).abs() <= 0.0051);
    assert!(frames.iter().all(|f| (f.1 * 100.0 - (f.1 * 100.0).round()).abs() < 1e-9));
    let steps: BTreeSet<i64> = frames.iter().map(|f| (f.1 * 100.0).round() as i64).collect();
    assert_eq!(steps, BTreeSet::from([6, 7]));
    assert_eq!(frames[1].0, s(1.0 / 15.0));
    assert_eq!(AnimatedExportSettings { fps: 500.0, ..Default::default() }.clamped_fps(), 50.0);
    assert_eq!(AnimatedExportSettings { fps: f64::NAN, ..Default::default() }.clamped_fps(), 15.0);
    let tall = ProjectSettings { width: 1080, height: 1920, ..ProjectSettings::default() };
    assert_eq!(AnimatedExportSettings { width: 480, ..Default::default() }.size(&tall), (480, 853));
    assert!(gif.estimated_file_size(&p) > 0);
    assert!(AnimatedExportSettings { color_quality: AnimatedColorQuality::Low, dithering: false, ..Default::default() }.estimated_file_size(&p)
            < AnimatedExportSettings { color_quality: AnimatedColorQuality::High, ..Default::default() }.estimated_file_size(&p));
    let ranged = AnimatedExportSettings { fps: 10.0, range: ExportRange::Range(span(1.0, 1.5)), ..Default::default() }.frames(&p);
    assert_eq!(ranged.len(), 5);
    assert_eq!(ranged[0].0, s(1.0));
}

#[test]
fn ranges_and_sizes_save_as_swift_does() {
    // The same JSON as Swift writes (the order of keys doesn't matter to either side).
    let text = |t: &str| -> serde_json::Value { serde_json::from_str(t).unwrap() };
    assert_eq!(serde_json::to_value(ExportRange::Whole).unwrap(), text(r#"{"whole":{}}"#));
    let r = ExportRange::Range(TimeRange::new(Time(1), Time(2)));
    assert_eq!(serde_json::to_value(r).unwrap(), text(r#"{"range":{"_0":{"start":1,"duration":2}}}"#));
    assert_eq!(serde_json::from_str::<ExportRange>(r#"{"range":{"_0":{"start":1,"duration":2}}}"#).unwrap(), r);
    assert_eq!(serde_json::to_value(ExportResolution::Custom { width: 640, height: 0 }).unwrap(), text(r#"{"custom":{"width":640,"height":0}}"#));
    assert_eq!(serde_json::to_value(ExportResolution::FullHd1080).unwrap(), text(r#"{"fullHD1080":{}}"#));
    assert_eq!(ExportResolution::Uhd4K.size(1080, 1920), (2160, 3840));
}


#[test]
fn web_vtt_names_the_speaker_of_a_caption() {
    let (mut p, id) = captioned();
    let t = p.tracks.iter().position(|x| x.id == id).unwrap();
    // The first caption's words are said by speaker 1, the second's by nobody known.
    p.tracks[t].clips[0].title.as_mut().unwrap()["words"] = json!([
        {"text": "Hello", "start": 0, "duration": 1, "speaker": 1}, {"text": "there.", "start": 1, "duration": 1, "speaker": 1}]);
    let names = std::collections::BTreeMap::from([(1, "Ann <A>\nSmith".to_string())]);
    let text = p.subtitle_text(SubtitleFormat::WebVtt, &SubtitleOptions { speaker_names: names.clone(), ..options() });
    assert!(text.contains("\n<v Ann &lt;A&gt; Smith>Hello there.\n"), "{text}");
    assert_eq!(text.matches("<v ").count(), 1);
    // No names: as before. SRT never carries a voice.
    assert!(!p.subtitle_text(SubtitleFormat::WebVtt, &options()).contains("<v "));
    assert!(!p.subtitle_text(SubtitleFormat::Srt, &SubtitleOptions { speaker_names: names, ..options() }).contains("<v "));
}
