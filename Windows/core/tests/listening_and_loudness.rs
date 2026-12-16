//! LoudnessTests, CaptionListeningTests, SpeechPresenceTests (AudioStreamTests.swift) and the custom volume curve
//! of EasingTests, from Core/Tests/EditorCoreTests, in Rust.

use editor_core::audio_streams::{AudioStreamLayout, MediaAudioStream};
use editor_core::caption_listening::*;
use editor_core::loudness::LoudnessPoint;
use editor_core::speech_presence::SpeechPresence;
use editor_core::*;

fn s(x: f64) -> Time { Time::seconds(x) }

/// Swift's `makeProject`: a 10 s video with sound, a minute of music and a photo, V1 and A1.
fn make_project() -> (Project, Id, Id, Id, Id) {
    let mut p = Project::new("Test");
    let mut video = MediaItem::new("clip", MediaKind::Video, "clip.mov", s(10.0));
    video.width = 1920;
    video.height = 1080;
    video.frame_rate = Some(FrameRate::FPS30);
    video.has_audio = true;
    let mut audio = MediaItem::new("song", MediaKind::Audio, "song.m4a", s(60.0));
    audio.has_audio = true;
    p.media = vec![video.clone(), audio.clone()];
    let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
    (p, video.id, audio.id, v1, a1)
}

fn append(p: &mut Project, media: Id, track: Id) -> Clip {
    let at = p.track(track).unwrap().end();
    p.insert(media, track, at, PlaceMode::NearestFree, true).unwrap()
}

fn point(t: f64, gain: f64) -> LoudnessPoint { LoudnessPoint { time: s(t), gain } }

// MARK: Loudness

#[test]
fn plain_clip_is_flat() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    p.adjust(clip.id, |c| c.volume = 0.5).unwrap();
    assert_eq!(p.clip(clip.id).unwrap().loudness(None, None, s(0.05)), [point(0.0, 0.5), point(10.0, 0.5)]);
}

#[test]
fn fades_and_keyframes_multiply() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    p.adjust(clip.id, |c| { c.fade_in = s(2.0); c.fade_out = s(2.0); }).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(4.0), 0.0, Easing::Linear).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(6.0), 2.0, Easing::Linear).unwrap();
    let points = p.clip(clip.id).unwrap().loudness(None, None, s(0.05));
    let gain = |t: f64| points.iter().find(|p| p.time == s(t)).map(|p| p.gain);
    assert_eq!([gain(0.0), gain(2.0), gain(6.0), gain(8.0), gain(10.0)], [Some(0.0), Some(0.0), Some(2.0), Some(2.0), Some(0.0)]);
    assert!(points.windows(2).all(|w| w[0].time < w[1].time));
}

#[test]
fn silent_start_is_still_heard_later() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    p.adjust(clip.id, |c| c.volume = 0.0).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(1.0), 0.0, Easing::Linear).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(3.0), 1.0, Easing::Linear).unwrap();
    assert_eq!(p.clip(clip.id).unwrap().loudness(None, None, s(0.05)).last().map(|p| p.gain), Some(1.0));
}

#[test]
fn eased_keyframes_are_followed() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    p.set_keyframe(ClipProperty::Volume, clip.id, s(1.0), 0.0, Easing::EaseInOut).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(2.0), 1.0, Easing::Linear).unwrap();
    let c = p.clip(clip.id).unwrap();
    let between: Vec<_> = c.loudness(None, None, s(0.05)).into_iter().filter(|p| p.time > s(1.0) && p.time < s(2.0)).collect();
    assert!(between.len() > 10);
    for pt in between { assert!((pt.gain - c.value_of(ClipProperty::Volume, pt.time)).abs() < 1e-9); }
}

#[test]
fn transition_windows_extend_the_curve() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    let points = p.clip(clip.id).unwrap().loudness(Some(TimeRange::new(s(-0.5), s(1.0))), Some(TimeRange::new(s(9.5), s(1.0))), s(0.05));
    assert_eq!(points.first(), Some(&point(-0.5, 0.0)));
    assert_eq!(points.last(), Some(&point(10.5, 0.0)));
    assert_eq!(points.iter().find(|p| p.time == s(0.5)).map(|p| p.gain), Some(1.0));
}

#[test]
fn custom_volume_curve_is_sampled_finely() {
    let (mut p, video, _, v1, _) = make_project();
    let clip = append(&mut p, video, v1);
    let custom = Easing::CubicBezier { x1: 0.7, y1: 0.0, x2: 0.3, y2: 1.0 };
    p.set_keyframe(ClipProperty::Volume, clip.id, s(1.0), 0.0, custom).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(1.2), 1.0, Easing::EaseOut).unwrap();
    p.set_keyframe(ClipProperty::Volume, clip.id, s(4.0), 0.5, Easing::Linear).unwrap();
    let c = p.clip(clip.id).unwrap();
    let points = c.loudness(None, None, s(0.05));
    assert!(points.iter().filter(|p| p.time > s(1.0) && p.time < s(1.2)).count() >= 30);
    assert!(points.iter().filter(|p| p.time > s(1.2) && p.time < s(4.0)).count() >= 55);
    for pt in &points { assert!((pt.gain - c.value_of(ClipProperty::Volume, pt.time)).abs() < 1e-9); }
    for w in points.windows(2).filter(|w| w[1].time > w[0].time) {
        let mid = Time((w[0].time.0 + w[1].time.0) / 2);
        assert!(((w[0].gain + w[1].gain) / 2.0 - c.value_of(ClipProperty::Volume, mid)).abs() < 0.02);
    }
}

// MARK: What captions listen to

/// A game recording with three sound tracks: the game (stereo), a microphone and voice chat (mono).
fn make_game_project() -> (Project, Id, Id, Id) {
    let (mut p, _, _, v1, a1) = make_project();
    let duration = s(20.0);
    let mut item = MediaItem::new("match", MediaKind::Video, "match.mov", duration);
    item.width = 1920;
    item.height = 1080;
    item.frame_rate = Some(FrameRate::new(60, 1));
    item.has_audio = true;
    let stream = |index: i64, track_id: i64, channels: i64, name: Option<&str>| MediaAudioStream {
        index, track_id, channels, name: name.map(str::to_string), language: None, duration, enabled: true };
    item.set_audio_streams(Some(vec![stream(0, 2, 2, Some("Game")), stream(1, 3, 1, Some("Mic")), stream(2, 4, 1, None)]));
    p.media.push(item.clone());
    (p, item.id, v1, a1)
}

fn heard(p: &Project) -> Vec<(i64, bool)> {
    p.tracks.iter().flat_map(|track| p.sounding_clips(track).into_iter()
        .filter(|c| p.media_item(c.media_id).map_or(0, |m| m.audio_stream_count()) > 1)
        .map(|c| (c.audio_stream.unwrap_or(0), c.muted || track.muted)).collect::<Vec<_>>()).collect()
}
fn unmuted(p: &Project) -> Vec<i64> { heard(p).into_iter().filter(|h| !h.1).map(|h| h.0).collect() }

#[test]
fn automatic_listens_to_the_voice_stream() {
    let (mut p, game, v1, _) = make_game_project();
    p.insert_streams(game, v1, Time::ZERO, PlaceMode::NearestFree, true, None).unwrap();
    assert!(p.captions_prefer_voice_streams());
    assert_eq!(unmuted(&p.caption_listening(&CaptionAudioChoice::Automatic)), [1], "only the microphone");
    assert_eq!(p.caption_listening(&CaptionAudioChoice::Everything), p);
}

#[test]
fn automatic_finds_the_voice_the_timeline_doesnt_play() {
    let (mut p, game, v1, _) = make_game_project();
    p.insert_streams(game, v1, Time::ZERO, PlaceMode::NearestFree, true, Some(AudioStreamLayout::Merged)).unwrap();
    assert_eq!(unmuted(&p.caption_listening(&CaptionAudioChoice::Automatic)), [1]);
    // Two voice streams (no names, two mono tracks): the second on a track of its own.
    let (mut q, game2, v, _) = make_game_project();
    let m = q.media.iter().position(|i| i.id == game2).unwrap();
    let streams = q.media[m].audio_streams().unwrap().into_iter().map(|mut s| { s.name = None; s }).collect();
    q.media[m].set_audio_streams(Some(streams));
    let clip = q.insert(game2, v, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
    assert_eq!(clip.audio_stream, Some(Clip::ALL_AUDIO_STREAMS));
    let listening = q.caption_listening(&CaptionAudioChoice::Automatic);
    let mut heard_streams = unmuted(&listening);
    heard_streams.sort();
    assert_eq!(heard_streams, [1, 2]);
    assert_eq!(listening.tracks.len(), q.tracks.len() + 1);
}

#[test]
fn nothing_changes_without_voice_streams() {
    let (mut p, video, audio, v1, a1) = make_project();
    p.insert(video, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    p.insert(audio, a1, s(20.0), PlaceMode::NearestFree, true).unwrap();
    assert!(!p.captions_prefer_voice_streams());
    assert_eq!(p.caption_listening(&CaptionAudioChoice::Automatic), p);
}

#[test]
fn chosen_tracks() {
    let (mut p, game, v1, a1) = make_game_project();
    p.insert_streams(game, v1, Time::ZERO, PlaceMode::NearestFree, true, None).unwrap();
    let sources = p.caption_audio_sources();
    assert_eq!(sources.iter().map(|s| s.kind).collect::<Vec<_>>(), [TrackKind::Audio; 3]);
    assert_eq!(sources.iter().map(|s| s.looks_like_voice).collect::<Vec<_>>(), [false, true, false]);
    assert_eq!(sources[1].streams, ["Track 2 · Mic · mono"]);
    let t = p.tracks.iter().position(|t| t.id == sources[1].track_id).unwrap();
    p.tracks[t].muted = true;
    let listening = p.caption_listening(&CaptionAudioChoice::Tracks(vec![sources[1].track_id]));
    assert_eq!(listening.tracks.iter().filter(|t| !t.muted).map(|t| t.id).collect::<Vec<_>>(), [sources[1].track_id]);
    assert_eq!(sources[0].track_id, a1);
}

// MARK: Whether someone may be talking

const RATE: f64 = 16_000.0;
fn signal(seconds: f64, value: impl Fn(f64) -> f64) -> Vec<f32> { (0..(seconds * RATE) as usize).map(|i| value(i as f64 / RATE) as f32).collect() }

#[test]
fn silence() {
    let quiet = SpeechPresence::analyze(&[0.0; 32_000], RATE);
    assert!(quiet.is_silent() && !quiet.may_have_speech());
    assert!((quiet.seconds - 2.0).abs() < 0.001);
    assert!(SpeechPresence::analyze(&[], RATE).is_silent());
}

#[test]
fn syllables_look_like_speech() {
    use std::f64::consts::PI;
    let voice = signal(4.0, |t| {
        let on = if (2.0 * PI * 4.0 * t).sin() > 0.0 { 1.0 } else { 0.0 };
        on * (1..=20).map(|h| 0.02 * (2.0 * PI * 150.0 * h as f64 * t).sin()).sum::<f64>()
    });
    let found = SpeechPresence::analyze(&voice, RATE);
    assert!(!found.is_silent() && found.may_have_speech(), "{found:?}");
    assert!(found.active_seconds > 1.5);
}

#[test]
fn steady_sound_is_not_speech() {
    use std::f64::consts::PI;
    let hum = SpeechPresence::analyze(&signal(4.0, |t| 0.3 * (2.0 * PI * 1000.0 * t).sin()), RATE);
    assert!(!hum.is_silent() && hum.active_seconds > 3.0 && !hum.may_have_speech(), "{hum:?}");
    let mut state = 7u64;
    let noise: Vec<f32> = (0..64_000).map(|_| {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17;
        (state % 10_000) as f32 / 10_000.0 * 0.4 - 0.2
    }).collect();
    assert!(!SpeechPresence::analyze(&noise, RATE).may_have_speech());
    let rumble = SpeechPresence::analyze(&signal(2.0, |t| 0.5 * (2.0 * PI * 40.0 * t).sin()), RATE);
    assert!(rumble.active_seconds < 0.5);
}

#[test]
fn combined() {
    let a = SpeechPresence { loudest_db: -20.0, active_seconds: 1.0, speech_like_seconds: 0.5, seconds: 2.0 };
    let b = SpeechPresence { loudest_db: -10.0, active_seconds: 2.0, speech_like_seconds: 1.0, seconds: 3.0 };
    assert_eq!(SpeechPresence::combined(&[a, b]), SpeechPresence { loudest_db: -10.0, active_seconds: 3.0, speech_like_seconds: 1.5, seconds: 5.0 });
}
