//! RenderCacheTests.swift, with the same inputs and expected values. Edits this crate has no rule for (effect
//! settings, masks, colour, keyframes) are made on the clip's saved values directly, as the Swift tests' `set` does.

use editor_core::effects::new_effect;
use editor_core::render_cache::{self, bar, evictions, queue, units_overlapping, RenderCacheSettings, RenderFileInfo,
                                RenderStatus, RenderUnit};
use editor_core::{Clip, Easing, FrameRate, Id, MediaItem, MediaKind, PlaceMode, Project, SlowMotionQuality, Time, TimeRange,
                  TrackKind, Transition, TransitionKind};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::time::{Duration, UNIX_EPOCH};

fn s(x: f64) -> Time { Time::seconds(x) }
fn span(a: f64, b: f64) -> TimeRange { TimeRange::new(s(a), s(b) - s(a)) }

fn settings() -> RenderCacheSettings { RenderCacheSettings::new(960, 540, "test") }

fn item(name: &str, kind: MediaKind) -> MediaItem {
    let video = kind == MediaKind::Video;
    MediaItem { id: Id::new(), name: name.into(), kind, file_name: format!("{}.mov", name.to_lowercase()), duration: s(60.0),
                width: if video { 1920 } else { 0 }, height: if video { 1080 } else { 0 },
                frame_rate: if video { Some(FrameRate::FPS30) } else { None }, has_audio: !video, extra: Default::default() }
}

fn video_track(p: &Project, n: usize) -> Id { p.tracks.iter().filter(|t| t.kind == TrackKind::Video).nth(n).unwrap().id }
fn audio_track(p: &Project) -> Id { p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id }

fn set(p: &mut Project, id: Id, change: impl FnOnce(&mut Clip)) {
    if let Some((t, c)) = p.locate(id) { change(&mut p.tracks[t].clips[c]); }
}

fn put(p: &mut Project, media: Id, track: Id, at: Time) -> Id { p.insert(media, track, at, PlaceMode::NearestFree, true).unwrap().id }

/// V1: a 20 s video at 0–20 s with background removal (heavy), a plain 4 s video at 30–34 s. An audio clip under
/// all of it.
fn make_project() -> (Project, Id, Id) {
    let mut p = Project::new("Render");
    p.settings.width = 1920;
    p.settings.height = 1080;
    p.settings.frame_rate = FrameRate::FPS30;
    let (video, other, sound) = (item("A", MediaKind::Video), item("B", MediaKind::Video), item("Music", MediaKind::Audio));
    let ids = (video.id, other.id, sound.id);
    p.media = vec![video, other, sound];
    let (v1, a1) = (video_track(&p, 0), audio_track(&p));
    let heavy = put(&mut p, ids.0, v1, Time::ZERO);
    p.trim_end(heavy, s(20.0), false).unwrap();
    set(&mut p, heavy, |c| c.effects.push(new_effect("removeBackground").unwrap()));
    let plain = put(&mut p, ids.1, v1, s(30.0));
    p.trim_end(plain, s(34.0), false).unwrap();
    let music = put(&mut p, ids.2, a1, Time::ZERO);
    p.trim_end(music, s(34.0), false).unwrap();
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    (p, heavy, plain)
}

fn units_with(p: &Project, settings: &RenderCacheSettings) -> Vec<RenderUnit> { render_cache::units(p, settings, None) }
fn units(p: &Project) -> Vec<RenderUnit> { units_with(p, &settings()) }
fn hash(p: &Project, at: Time) -> Option<String> { units(p).into_iter().find(|u| u.range.contains(at)).map(|u| u.hash) }
fn hashes(p: &Project, range: TimeRange) -> BTreeMap<(i64, i64), String> {
    units(p).into_iter().filter(|u| u.range.overlaps(&range)).map(|u| ((u.range.start.0, u.range.duration.0), u.hash)).collect()
}
fn keyframe(t: Time, v: f64) -> Value { json!({"time": t.0, "value": v, "easing": Easing::Linear}) }
fn set_of(list: &[&str]) -> HashSet<String> { list.iter().map(|s| s.to_string()).collect() }

#[test]
fn units_cover_the_timeline_on_frames() {
    let (p, _, _) = make_project();
    let list = units(&p);
    assert_eq!(list.first().unwrap().range.start, Time::ZERO);
    assert_eq!(list.last().unwrap().range.end(), p.duration());
    for w in list.windows(2) { assert_eq!(w[0].range.end(), w[1].range.start); }
    let frame = p.settings.frame_rate.frame().0;
    for unit in &list {
        assert!(unit.range.duration > Time::ZERO);
        if !unit.is_empty { assert!(unit.range.duration <= settings().max_unit_duration); }
        assert_eq!(unit.range.start.0 % frame, 0);
        assert_eq!(unit.hash.len(), 64);
    }
    assert_eq!(list.iter().map(|u| u.range).collect::<Vec<_>>(),
               vec![span(0.0, 5.0), span(5.0, 10.0), span(10.0, 15.0), span(15.0, 20.0), span(20.0, 30.0), span(30.0, 34.0)]);
    assert!(list[4].is_empty);
    let only = |r: TimeRange| r.start == s(5.0);
    let some = render_cache::units(&p, &settings(), Some(&only));
    assert_eq!(some.iter().map(|u| u.range).collect::<Vec<_>>(), list.iter().map(|u| u.range).collect::<Vec<_>>());
    assert_eq!(some.iter().map(|u| u.hash.clone()).collect::<Vec<_>>(),
               list.iter().map(|u| if u.range.start == s(5.0) { u.hash.clone() } else { String::new() }).collect::<Vec<_>>());
    assert!(!list[0].is_empty);
    assert_eq!(list[..4].iter().map(|u| &u.hash).collect::<HashSet<_>>().len(), 4);
}

#[test]
fn ntsc_units_stay_on_frames() {
    let (mut p, _, _) = make_project();
    p.settings.frame_rate = FrameRate::new(30000, 1001);
    let frame = p.settings.frame_rate.frame().0;
    let step = settings().max_unit_duration.0 / frame * frame;
    let list = units(&p);
    assert_eq!(list.iter().filter(|u| u.range.duration.0 == step).count(), 4);
    for unit in list.iter().filter(|u| !u.is_empty) { assert!(unit.range.duration.0 <= step); }
    let mut one = settings();
    one.max_unit_duration = Time(1);
    one.salt = String::new();
    assert_eq!(units_with(&p, &one)[0].range.duration, p.settings.frame_rate.frame());
}

#[test]
fn hash_is_stable_and_ignores_identity() {
    let (p, _, _) = make_project();
    assert_eq!(units(&p), units(&p));
    let (q, _, _) = make_project();
    assert_ne!(p.id, q.id);
    let (a, b) = (units(&p), units(&q));
    let mut r = q.clone();
    r.media = p.media.clone();
    for t in 0..r.tracks.len() {
        for c in 0..r.tracks[t].clips.len() { r.tracks[t].clips[c].media_id = p.tracks[t].clips[c].media_id; }
    }
    let names = |l: &[RenderUnit]| l.iter().map(|u| u.hash.clone()).collect::<Vec<_>>();
    assert_eq!(names(&units(&r)), names(&a));
    assert_ne!(names(&b), names(&a));
}

type Edit = Box<dyn Fn(&mut Project)>;

#[test]
fn edits_to_the_unit_change_its_hash() {
    let (base, heavy, _) = make_project();
    let at = s(7.0);
    let before = hash(&base, at).unwrap();
    let media: Vec<Id> = base.media.iter().map(|m| m.id).collect();
    let h = heavy;
    let edits: Vec<(&str, Edit)> = vec![
        ("effect added", Box::new(move |p| set(p, h, |c| c.effects.push(new_effect("gaussianBlur").unwrap())))),
        ("effect setting", Box::new(move |p| set(p, h, |c| c.effects[0]["parameters"]["feather"]["value"] = json!(0.9)))),
        ("effect off", Box::new(move |p| set(p, h, |c| c.effects[0]["enabled"] = json!(false)))),
        ("effect removed", Box::new(move |p| set(p, h, |c| c.effects.clear()))),
        ("exposure", Box::new(move |p| set(p, h, |c| c.color["exposure"] = json!(0.5)))),
        ("look", Box::new(move |p| set(p, h, |c| c.color["lut"] = json!({"id": "builtin.teal", "name": "Teal"})))),
        ("mask", Box::new(move |p| set(p, h, |c| c.masks.push(json!({"id": Id::new(), "shape": "ellipse"}))))),
        ("scale", Box::new(move |p| set(p, h, |c| c.transform.scale = 1.2))),
        ("position", Box::new(move |p| set(p, h, |c| c.transform.x = 0.1))),
        ("fit", Box::new(move |p| set(p, h, |c| c.transform.fit = editor_core::FitMode::Fill))),
        ("opacity", Box::new(move |p| set(p, h, |c| c.opacity = 0.5))),
        ("blend", Box::new(move |p| set(p, h, |c| c.blend_mode = json!("screen")))),
        ("stabilised", Box::new(move |p| set(p, h, |c| c.stabilization = Some(json!({"analysisID": Id::new(), "clipID": h,
            "sourceRange": {"start": 0, "duration": s(20.0).0}}))))),
        ("slip", Box::new(move |p| set(p, h, |c| c.source_start = s(1.0)))),
        ("speed", Box::new(move |p| { p.set_speed(h, 0.5).unwrap(); })),
        ("reversed", Box::new(move |p| set(p, h, |c| c.reversed = true))),
        ("freeze", Box::new(move |p| set(p, h, |c| c.freeze = true))),
        ("other media", Box::new({ let m = media[1]; move |p| set(p, h, |c| c.media_id = m) })),
        ("media file replaced", Box::new(|p| p.media[0].file_name = "optimised.mov".into())),
        ("media size", Box::new(|p| { p.media[0].width = 3840; p.media[0].height = 2160; })),
        ("track hidden", Box::new(|p| p.tracks[0].hidden = true)),
        ("layer above", Box::new({ let m = media[1]; move |p| { let v2 = p.add_track(TrackKind::Video); put(p, m, v2, s(6.0)); } })),
        ("project size", Box::new(|p| { p.settings.width = 1280; p.settings.height = 720; })),
        ("frame rate", Box::new(|p| p.settings.frame_rate = FrameRate::FPS25)),
        ("fade in reaching it", Box::new(move |p| set(p, h, |c| c.fade_in = s(8.0)))),
    ];
    for (name, edit) in edits {
        let mut p = base.clone();
        edit(&mut p);
        assert_ne!(hash(&p, at).as_deref(), Some(before.as_str()), "{name}");
    }
}

#[test]
fn keyframes_near_the_unit_change_it_and_far_ones_dont() {
    let (mut p, heavy, _) = make_project();
    set(&mut p, heavy, |c| c.keyframes["scale"] = json!([keyframe(s(1.0), 1.0), keyframe(s(12.0), 2.0), keyframe(s(18.0), 1.0)]));
    let before = hash(&p, s(7.0)).unwrap();
    assert_eq!(units(&p).iter().find(|u| u.range.contains(s(7.0))).unwrap().range, span(5.0, 10.0));
    let changed = |change: &dyn Fn(&mut Value)| {
        let mut q = p.clone();
        set(&mut q, heavy, |c| change(&mut c.keyframes["scale"]));
        hash(&q, s(7.0)).unwrap()
    };
    assert_ne!(changed(&|k| k[1]["value"] = json!(3)), before);
    assert_ne!(changed(&|k| k[0]["time"] = json!(s(2.0).0)), before);
    assert_eq!(changed(&|k| k[2]["value"] = json!(5)), before);
    assert_ne!(changed(&|k| k.as_array_mut().unwrap().insert(1, keyframe(s(8.0), 1.5))), before);
    assert_eq!(changed(&|k| k.as_array_mut().unwrap().insert(0, keyframe(s(0.5), 9.0))), before);
    assert_ne!(changed(&|k| k.as_array_mut().unwrap().insert(1, keyframe(s(10.0) + Time(1000), 1.7))), before);

    // The same for an effect's own animation.
    let mut q = p.clone();
    set(&mut q, heavy, |c| c.effects[0]["parameters"]["feather"] =
        json!({"value": 0.2, "keyframes": [keyframe(s(15.0), 0.1), keyframe(s(19.0), 0.8)]}));
    let animated = hash(&q, s(7.0)).unwrap();
    assert_ne!(animated, before);
    let mut r = q.clone();
    set(&mut r, heavy, |c| c.effects[0]["parameters"]["feather"]["keyframes"][1]["value"] = json!(0.9));
    assert_eq!(hash(&r, s(7.0)).unwrap(), animated);
    assert_ne!(hash(&r, s(17.0)), hash(&q, s(17.0)));

    // Volume keyframes never count.
    let mut q = p.clone();
    set(&mut q, heavy, |c| c.keyframes["volume"] = json!([keyframe(s(7.0), 0.0)]));
    assert_eq!(hash(&q, s(7.0)).unwrap(), before);
}

#[test]
fn transitions_and_titles_change_their_units() {
    let (mut p, _, plain) = make_project();
    let v1 = video_track(&p, 0);
    p.move_clip(plain, v1, s(20.0), PlaceMode::NearestFree).unwrap();
    let before = units(&p);
    p.set_transition(plain, Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)))).unwrap();
    let after = units(&p);
    let mid = after.iter().find(|u| u.range.contains(s(20.0))).unwrap().clone();
    assert!(!before.iter().any(|u| u.hash == mid.hash));
    assert_eq!(hash(&p, s(2.0)), before.iter().find(|u| u.range.contains(s(2.0))).map(|u| u.hash.clone()));
    let mut q = p.clone();
    q.set_transition(plain, Some(Transition::new(TransitionKind::DipToBlack, s(1.0)))).unwrap();
    assert_ne!(hash(&q, s(20.0)), Some(mid.hash.clone()));

    // A title's words.
    let mut t = p.clone();
    let title = MediaItem { id: Id::new(), name: "Title".into(), kind: MediaKind::Title, file_name: String::new(),
                            duration: Time::ZERO, width: 0, height: 0, frame_rate: None, has_audio: false, extra: Default::default() };
    let title_id = title.id;
    t.media.push(title);
    let v2 = t.add_track(TrackKind::Video);
    let placed = put(&mut t, title_id, v2, s(1.0));
    set(&mut t, placed, |c| c.title = Some(editor_core::title::default_title("Hello")));
    let titled = hash(&t, s(2.0)).unwrap();
    set(&mut t, placed, |c| c.title.as_mut().unwrap()["text"] = json!("Hello there"));
    assert_ne!(hash(&t, s(2.0)).unwrap(), titled);
}

#[test]
fn output_settings_change_every_hash() {
    let (p, _, _) = make_project();
    let a: Vec<String> = units(&p).into_iter().map(|u| u.hash).collect();
    for other in [RenderCacheSettings::new(1280, 720, "test"), RenderCacheSettings::new(960, 540, "build 2")] {
        let b: Vec<String> = units_with(&p, &other).into_iter().map(|u| u.hash).collect();
        assert_eq!(a.len(), b.len());
        for (x, y) in a.iter().zip(&b) { assert_ne!(x, y); }
    }
}

#[test]
fn unrelated_edits_keep_the_hash() {
    let (base, heavy, plain) = make_project();
    let watched = span(0.0, 20.0);
    let before = hashes(&base, watched);
    assert_eq!(before.len(), 4);
    let music = base.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().clips[0].id;
    let h = heavy;
    let edits: Vec<(&str, Edit)> = vec![
        ("volume", Box::new(move |p| set(p, h, |c| c.volume = 0.2))),
        ("muted", Box::new(move |p| set(p, h, |c| c.muted = true))),
        ("audio effect", Box::new(move |p| set(p, h, |c| c.audio_effects = vec![json!({"id": Id::new(), "kind": "reverb"})]))),
        ("music trimmed", Box::new(move |p| { p.trim_end(music, s(25.0), false).unwrap(); })),
        ("music muted", Box::new(move |p| set(p, music, |c| c.volume = 0.0))),
        ("audio track", Box::new(|p| { p.add_track(TrackKind::Audio); })),
        ("marker", Box::new(|p| { p.add_marker(s(3.0), "Look", editor_core::MarkerColor::Red); })),
        ("project name", Box::new(|p| p.name = "Renamed".into())),
        ("media name", Box::new(|p| p.media[0].name = "Renamed".into())),
        ("other clip's colour", Box::new(move |p| set(p, plain, |c| c.color["exposure"] = json!(1)))),
        ("other clip moved", Box::new(move |p| { let v1 = video_track(p, 0); p.move_clip(plain, v1, s(40.0), PlaceMode::NearestFree).unwrap(); })),
        ("in and out marks", Box::new(|p| { p.set_in_point(Some(s(2.0))); p.set_out_point(Some(s(9.0))); })),
        ("linked", Box::new(move |p| set(p, h, |c| c.link_id = Some(Id::new())))),
        ("new clip id", Box::new(move |p| set(p, h, |c| c.id = Id::new()))),
        ("empty video track above", Box::new(|p| { p.add_track(TrackKind::Video); })),
        ("an unused effect setting", Box::new(move |p| set(p, h, |c| c.effects[0]["enabled"] = json!(true)))),
    ];
    for (name, edit) in edits {
        let mut p = base.clone();
        edit(&mut p);
        assert_eq!(hashes(&p, watched), before, "{name}");
    }
}

#[test]
fn cuts_and_trims_elsewhere_in_the_clip_keep_its_other_units() {
    let (base, heavy, _) = make_project();
    let first = hash(&base, s(1.0)).unwrap();
    let second = hash(&base, s(6.0)).unwrap();
    let mut cut = base.clone();
    cut.split(heavy, s(12.0)).unwrap();
    assert_eq!(hash(&cut, s(1.0)).unwrap(), first);
    assert_eq!(hash(&cut, s(6.0)).unwrap(), second);
    assert_ne!(hash(&cut, s(11.0)), hash(&base, s(11.0)));
    let mut trimmed = base.clone();
    trimmed.trim_end(heavy, s(16.0), false).unwrap();
    assert_eq!(hash(&trimmed, s(1.0)).unwrap(), first);
    assert_eq!(hash(&trimmed, s(6.0)).unwrap(), second);
    let mut faded = base.clone();
    set(&mut faded, heavy, |c| c.fade_out = s(1.0));
    let faded_first = hash(&faded, s(1.0)).unwrap();
    assert_ne!(faded_first, first);
    faded.trim_end(heavy, s(16.0), false).unwrap();
    assert_ne!(hash(&faded, s(1.0)).unwrap(), faded_first);
}

#[test]
fn moved_content_keeps_its_hash() {
    let (base, heavy, _) = make_project();
    let old: Vec<String> = units(&base).into_iter().filter(|u| u.range.end() <= s(20.0)).map(|u| u.hash).collect();
    let in_new_place = |p: &Project| -> Vec<String> {
        units(p).into_iter().filter(|u| u.range.start >= s(40.0) && u.range.end() <= s(61.0)).map(|u| u.hash).collect()
    };
    let mut moved = base.clone();
    let v1 = video_track(&moved, 0);
    let frame = moved.settings.frame_rate.frame();
    moved.move_clip(heavy, v1, s(40.0) + frame, PlaceMode::NearestFree).unwrap();
    assert_eq!(in_new_place(&moved), old);
    let mut off = base.clone();
    off.move_clip(heavy, v1, s(40.0), PlaceMode::NearestFree).unwrap();
    set(&mut off, heavy, |c| c.start = s(40.0) + Time(1001));
    let off_hashes = in_new_place(&off);
    assert_eq!(off_hashes.len(), old.len());
    assert!(off_hashes.iter().all(|h| !old.contains(h)));
}

#[test]
fn transition_units_are_tied_to_their_place() {
    let (mut p, heavy, plain) = make_project();
    let v1 = video_track(&p, 0);
    p.move_clip(plain, v1, s(20.0), PlaceMode::NearestFree).unwrap();
    p.set_transition(plain, Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)))).unwrap();
    let at = hash(&p, s(20.0)).unwrap();
    let mut q = p.clone();
    q.move_clip(plain, v1, s(31.0), PlaceMode::NearestFree).unwrap();
    q.move_clip(heavy, v1, s(1.0), PlaceMode::NearestFree).unwrap();
    q.set_transition(plain, None).unwrap();
    let m = q.media[1].id;
    put(&mut q, m, v1, s(21.0));
    assert_ne!(hash(&q, s(21.0)).unwrap(), at);
}

#[test]
fn cost_and_needs_render() {
    let (mut p, _, plain) = make_project();
    let list = units(&p);
    assert!(list.iter().find(|u| u.range.contains(s(1.0))).unwrap().needs_render());
    let plain_unit = list.iter().find(|u| u.range.contains(s(31.0))).unwrap();
    assert_eq!(plain_unit.cost, 1.0);
    assert!(!plain_unit.needs_render());
    let gap = list.iter().find(|u| u.range.contains(s(25.0))).unwrap();
    assert_eq!(gap.cost, 0.0);
    assert!(!gap.needs_render());

    let needs = |edit: &dyn Fn(&mut Clip)| {
        let mut q = p.clone();
        set(&mut q, plain, edit);
        units(&q).into_iter().find(|u| u.range.contains(s(31.0))).unwrap().needs_render()
    };
    let blur = |quality: Value| {
        let mut e = new_effect("motionBlur").unwrap();
        e["parameters"]["quality"] = quality;
        e
    };
    assert!(needs(&|c| c.effects = vec![blur(json!({"value": 3, "keyframes": []}))]));
    assert!(!needs(&|c| c.effects = vec![blur(json!({"value": 1, "keyframes": []}))]));
    assert!(needs(&|c| c.effects = vec![blur(json!({"value": 1, "keyframes": [keyframe(s(30.0), 3.0)]}))]));
    assert!(!needs(&|c| c.effects = vec![new_effect("vignette").unwrap()]));
    let mut off = new_effect("removeBackground").unwrap();
    off["enabled"] = json!(false);
    assert!(!needs(&|c| c.effects = vec![off.clone()]));
    assert!(needs(&|c| c.stabilization = Some(json!({"analysisID": Id::new(), "clipID": plain,
        "sourceRange": {"start": 0, "duration": s(4.0).0}}))));
    assert!(needs(&|c| { c.speed = 0.5; c.slow_motion_quality = SlowMotionQuality::OpticalFlow; }));
    assert!(!needs(&|c| { c.speed = 0.5; c.slow_motion_quality = SlowMotionQuality::FrameSampling; }));
    assert!(!needs(&|c| { c.speed = 2.0; c.slow_motion_quality = SlowMotionQuality::OpticalFlow; }));

    // Many layers.
    let m = p.media[1].id;
    for _ in 0..3 {
        let track = p.add_track(TrackKind::Video);
        put(&mut p, m, track, s(30.0));
    }
    let stacked = units(&p).into_iter().find(|u| u.range.contains(s(31.0))).unwrap();
    assert_eq!(stacked.cost, 4.0);
    assert!(stacked.needs_render());
}

#[test]
fn status_and_bar() {
    let (p, _, _) = make_project();
    let list = units(&p);
    let none = HashSet::new();
    let bar_none = bar(&list, &none, &none);
    assert_eq!(bar_none.iter().map(|b| b.status).collect::<Vec<_>>(), vec![RenderStatus::Unrendered, RenderStatus::None]);
    assert_eq!(bar_none[0].range, span(0.0, 20.0));
    assert_eq!(bar_none[1].range, span(20.0, 34.0));
    let b = bar(&list, &set_of(&[&list[0].hash, &list[1].hash]), &set_of(&[&list[2].hash]));
    assert_eq!(b.iter().map(|x| x.status).collect::<Vec<_>>(),
               vec![RenderStatus::Rendered, RenderStatus::Rendering, RenderStatus::Unrendered, RenderStatus::None]);
    assert_eq!(b.iter().map(|x| x.range.start).collect::<Vec<_>>(), vec![s(0.0), s(10.0), s(15.0), s(20.0)]);
    assert_eq!(b.last().unwrap().range.end(), p.duration());
    assert_eq!(list[5].status(&set_of(&[&list[5].hash]), &none), RenderStatus::Rendered);
    assert_eq!(list[5].status(&none, &none), RenderStatus::None);
    assert!(bar(&[], &none, &none).is_empty());
}

#[test]
fn queue_starts_at_the_playhead_and_looks_ahead() {
    let (mut p, heavy, _) = make_project();
    set(&mut p, heavy, |c| c.keyframes["x"] = json!([keyframe(Time::ZERO, 0.0), keyframe(s(20.0), 1.0)]));
    let list = units(&p);
    let none = HashSet::new();
    let starts = |l: Vec<RenderUnit>| l.into_iter().map(|u| u.range.start).collect::<Vec<_>>();
    assert_eq!(starts(queue(&list, s(11.0), &none, None, false)), vec![s(10.0), s(15.0), s(5.0), s(0.0)]);
    assert_eq!(starts(queue(&list, s(11.0), &set_of(&[&list[2].hash]), None, false)), vec![s(15.0), s(5.0), s(0.0)]);
    assert_eq!(starts(queue(&list, Time::ZERO, &none, Some(span(6.0, 12.0)), false)), vec![s(5.0), s(10.0)]);
    assert_eq!(starts(queue(&list, Time::ZERO, &none, None, true)), vec![s(0.0), s(5.0), s(10.0), s(15.0), s(30.0)]);
}

#[test]
fn queue_renders_a_hash_once() {
    let (p, _, _) = make_project();
    let mut list = units(&p);
    list[3].hash = list[0].hash.clone();
    let q = queue(&list, Time::ZERO, &HashSet::new(), None, false);
    assert_eq!(q.len(), 3);
    assert_eq!(q.iter().map(|u| &u.hash).collect::<HashSet<_>>().len(), 3);
    assert_eq!(units_overlapping(&list, span(4.0, 6.0)).len(), 2);
}

#[test]
fn evictions_go_oldest_first_and_keep_the_open_project() {
    let now = UNIX_EPOCH + Duration::from_secs(1_000_000);
    let file = |id: &str, bytes: i64, ago: u64| RenderFileInfo { id: id.into(), bytes, last_used: now - Duration::from_secs(ago) };
    let files = [file("a", 400, 300), file("b", 300, 100), file("c", 300, 200), file("d", 200, 0)];
    let none = HashSet::new();
    assert!(evictions(&files, 2000, &none).is_empty());
    assert!(evictions(&files, 1200, &none).is_empty());
    assert_eq!(evictions(&files, 1000, &none), vec!["a"]);
    assert_eq!(evictions(&files, 600, &none), vec!["a", "c"]);
    assert_eq!(evictions(&files, 600, &set_of(&["a"])), vec!["c", "b"]);
    assert_eq!(evictions(&files, 0, &set_of(&["d"])), vec!["a", "c", "b"]);
    assert!(evictions(&[], 0, &none).is_empty());
}

#[test]
fn file_size() {
    let size = |w, h, scale| RenderCacheSettings::file_size(w, h, scale, 1920);
    assert_eq!(size(1920, 1080, 0.5), (960, 540));
    assert_eq!(size(1920, 1080, 1.0), (1920, 1080));
    assert_eq!(size(3840, 2160, 1.0), (1920, 1080));
    assert_eq!(size(1080, 1920, 0.25), (270, 480));
    assert_eq!(size(1001, 999, 0.5), (500, 500));
    assert_eq!(size(40, 20, 0.1), (16, 16));
    assert_eq!(size(1920, 1080, f64::NAN), (1920, 1080));
}

#[test]
fn compound_clips_and_adjustment_layers_are_drawn_from_their_content() {
    let (mut p, heavy, _) = make_project();
    let nested = p.nest(&[heavy], None).unwrap();
    assert!(p.problems().is_empty());
    let list = units(&p);
    // The compound clip shows the heavy clip inside it: still worth rendering, and costing its content.
    let first = list.iter().find(|u| u.range.contains(s(1.0))).unwrap();
    assert!(first.needs_render(), "{}", first.cost);
    assert_eq!(first.cost, 0.5 + 1.0 + 6.0);
    let segments = render_cache::video_segments(&p);
    assert!(segments[0].layers[0].nested.as_ref().is_some_and(|n| !n.is_empty()));
    let _ = nested;
}
