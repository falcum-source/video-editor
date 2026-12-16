//! Auto ducking (ducking.rs), as MarkTests.swift checks it: the same level curves, waveform and keyframes.

mod analysis_support;

use analysis_support::*;
use editor_core::ducking::{self, DuckingSettings};
use editor_core::easing::Easing;
use editor_core::keyframes::ClipProperty;
use editor_core::*;
use std::collections::HashMap;

fn range(a: f64, b: f64) -> TimeRange { TimeRange::new(s(a), s(b) - s(a)) }

/// 10 s of sound at 1 kHz: loud (0.8) from 2 to 4 s and from 6 to 6.2 s, near silence (0.001) elsewhere, as
/// peaks of 10 samples, quantised as the waveform builder does.
fn voice_peak(r: TimeRange) -> f32 {
    let q = |v: f32| (v * 127.0).round() / 127.0;
    let level = |i: usize| { let t = i as f64 / 100.0; if (2.0..4.0).contains(&t) || (6.0..6.2).contains(&t) { q(0.8) } else { q(0.001) } };
    let per = 10.0;
    let a = (r.start.as_seconds() * 1000.0 / per).floor().max(0.0) as usize;
    let b = 1000usize.min(((r.end().as_seconds() * 1000.0 / per).ceil() as usize).max(a + 1));
    if r.duration <= Time::ZERO || a >= b { return 0.0; }
    (a..b).map(level).fold(0.0, f32::max)
}

#[test]
fn speech_regions_with_hysteresis_and_hold() {
    let settings = DuckingSettings { threshold: -20.0, hysteresis: 6.0, hold: s(0.3), attack: s(0.2), release: s(0.4),
                                     minimum_speech: s(0.15), ..Default::default() };
    let mut levels = vec![-60.0; 80];
    for l in &mut levels[10..20] { *l = -10.0; }
    levels[15] = -23.0;
    for l in &mut levels[22..25] { *l = -10.0; }
    levels[40] = -5.0;
    for l in &mut levels[50..60] { *l = -10.0; }
    let regions = ducking::speech_regions(&levels, Time::ZERO, s(0.1), &settings, FrameRate::FPS30);
    assert_eq!(regions, vec![range(1.0, 2.8), range(5.0, 6.3)]);
    assert_eq!(ducking::gain(s(0.5), &regions, &settings), 1.0);
    assert!((ducking::gain(s(0.9), &regions, &settings) - (1.0 + settings.ducked_gain()) / 2.0).abs() < 1e-6);
    assert!((ducking::gain(s(2.0), &regions, &settings) - settings.ducked_gain()).abs() < 1e-9);
    assert!((ducking::gain(s(3.0), &regions, &settings) - (1.0 + settings.ducked_gain()) / 2.0).abs() < 1e-6);
    assert!((DuckingSettings { amount: 20.0, ..Default::default() }.ducked_gain() - 0.1).abs() < 1e-9);
}

#[test]
fn auto_duck_writes_keyframes_on_the_music() {
    let (mut p, _, audio, _, _, a1) = make_project();
    let voice = media("voice", MediaKind::Audio, "v.m4a", s(10.0), (0, 0), None, true);
    let voice_id = voice.id;
    p.media.push(voice);
    insert(&mut p, voice_id, a1, Time::ZERO);
    let a2 = p.add_track(TrackKind::Audio);
    let music = insert(&mut p, audio, a2, Time::ZERO);
    // The music already fades from 1 to 0.5 between 0.5 and 9 s, eased.
    p.set_keyframe(ClipProperty::Volume, music.id, s(0.5), 1.0, Easing::EaseInOut).unwrap();
    p.set_keyframe(ClipProperty::Volume, music.id, s(9.0), 0.5, Easing::Linear).unwrap();
    let before = p.clip(music.id).unwrap().clone();
    let settings = DuckingSettings { amount: 12.0, threshold: -30.0, hold: s(0.3), attack: s(0.25), release: s(0.5), ..Default::default() };
    let peaks: HashMap<Id, ()> = [(voice_id, ())].into_iter().collect();
    let reader = |id: Id, r: TimeRange| peaks.get(&id).map(|_| voice_peak(r));
    let regions = p.auto_duck(a1, a2, &reader, &settings).unwrap();
    assert_eq!(regions.len(), 2);
    let frame = p.frame().0;
    assert!((regions[0].start - s(2.0)).0.abs() <= frame);
    assert!((regions[0].end() - s(4.3)).0.abs() <= 2 * frame);
    let after = p.clip(music.id).unwrap().clone();
    let vol = |c: &Clip, t: f64| c.value_of(ClipProperty::Volume, s(t));
    for t in [2.5, 3.5, 6.1] { assert!((vol(&after, t) - vol(&before, t) * settings.ducked_gain()).abs() < 0.03, "{t}"); }
    for t in [0.5, 1.0, 5.0, 8.0, 9.5] { assert!((vol(&after, t) - vol(&before, t)).abs() < 0.03, "{t}"); }
    // The keyframes outside the ducked windows are still there, easing and all.
    let old = before.keys_of(ClipProperty::Volume);
    let new = after.keys_of(ClipProperty::Volume);
    assert!(new.contains(&old[0]) && new.contains(&old[1]));
    assert_eq!(p.problems(), Vec::<String>::new());
    // The dialogue's own clip isn't touched.
    assert!(p.tracks[1].clips[0].keys_of(ClipProperty::Volume).is_empty());
}

#[test]
fn auto_duck_refusals() {
    let (mut p, _, audio, _, _, a1) = make_project();
    insert(&mut p, audio, a1, Time::ZERO);
    let a2 = p.add_track(TrackKind::Audio);
    insert(&mut p, audio, a2, Time::ZERO);
    let none = |_: Id, _: TimeRange| None;
    let before = p.clone();
    assert_eq!(p.auto_duck(a1, a2, &none, &DuckingSettings::default()), Ok(vec![]));
    assert_eq!(p, before);
    assert_eq!(p.auto_duck(a1, a1, &none, &DuckingSettings::default()), Err(EditError::NoSuchTrack));
    p.tracks[2].locked = true;
    assert_eq!(p.auto_duck(a1, a2, &none, &DuckingSettings::default()), Err(EditError::TrackLocked));
}
