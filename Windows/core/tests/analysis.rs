//! The beat, silence, sync and scene analysis (beats.rs, silence.rs, audio_sync.rs, scenes.rs), as the Swift tests
//! check them (Core/Tests/EditorCoreTests/AudioAnalysisTests.swift and SceneToolTests.swift): the same inputs where
//! they are fixed numbers, sounds of the same shape where the Swift ones are random.

mod analysis_support;

use analysis_support::*;
use editor_core::audio_sync::{self, AudioSyncResult};
use editor_core::beats::{self, AnalysisSignal, BeatGrid, BeatSettings};
use editor_core::scenes::{SceneDetectionSettings, SceneSignal, SceneSignalBuilder};
use editor_core::silence::{self, SilenceSettings};
use editor_core::*;
use std::collections::{HashMap, HashSet};

const RATE: f64 = AnalysisSignal::STANDARD_RATE;

fn close(a: f64, b: f64, accuracy: f64, what: &str) {
    assert!((a - b).abs() <= accuracy, "{what}: {a} is not {b} ± {accuracy}");
}

fn range(a: Time, b: Time) -> TimeRange { TimeRange::new(a, b - a) }

// MARK: - Beat detection

#[test]
fn click_track_gives_tempo_beats_and_downbeats() {
    for (bpm, start) in [(120.0, 0.0), (95.0, 0.3), (140.0, 0.12)] {
        let (signal, clicks) = click_track(bpm, 16.0, start, 4, RATE, 1);
        let grid = beats::analyze(&signal, &BeatSettings::default()).unwrap_or_else(|| panic!("{bpm}"));
        close(grid.bpm, bpm, 1.0, "bpm");
        assert!(grid.confidence > 0.3, "{bpm}: confidence {}", grid.confidence);
        // Every beat found is on a click (within 20 ms), and nearly every click is found.
        for beat in &grid.beats {
            let b = beat.as_seconds();
            let nearest = clicks.iter().copied().min_by(|x, y| (x - b).abs().total_cmp(&(y - b).abs())).unwrap();
            close(b, nearest, 0.02, &format!("{bpm}: beat at {b}"));
        }
        assert!(grid.beats.len() + 2 >= clicks.len(), "{bpm}");
        // The accented clicks are the downbeats.
        for (i, beat) in grid.beats.iter().enumerate() {
            if !grid.is_downbeat(i as i64) { continue; }
            let k = clicks.iter().position(|c| (c - beat.as_seconds()).abs() < 0.03).unwrap();
            assert_eq!(k % 4, 0, "{bpm}: downbeat on click {k}");
        }
    }
}

#[test]
fn tempo_prefers_the_beat_not_its_half_or_double() {
    let (signal, _) = click_track(128.0, 12.0, 0.0, 0, RATE, 1);
    let grid = beats::analyze(&signal, &BeatSettings::new(60.0, 200.0)).unwrap();
    close(grid.bpm, 128.0, 1.0, "bpm");
    // A range that only allows the half tempo finds that.
    let slow = beats::analyze(&signal, &BeatSettings::new(40.0, 80.0)).unwrap();
    close(slow.bpm, 64.0, 1.0, "half");
}

#[test]
fn silence_and_tiny_sounds_give_no_grid() {
    let d = BeatSettings::default();
    assert!(beats::analyze(&AnalysisSignal::new(11_025.0, vec![0.0; 11_025 * 5]), &d).is_none());
    assert!(beats::analyze(&AnalysisSignal::new(11_025.0, vec![0.1, -0.1, 0.2]), &d).is_none());
    assert!(beats::analyze(&AnalysisSignal::new(0.0, vec![]), &d).is_none());
}

#[test]
fn beat_settings_are_clamped() {
    let c = BeatSettings { min_bpm: f64::NAN, max_bpm: 10.0, preferred_bpm: 1000.0, beats_per_bar: 0, tightness: -5.0 }.clamped();
    assert_eq!(c.min_bpm, 60.0);
    assert_eq!(c.max_bpm, 120.0);
    assert_eq!(c.preferred_bpm, 120.0);
    assert_eq!(c.beats_per_bar, 1);
    assert_eq!(c.tightness, 1.0);
}

#[test]
fn grid_is_cleaned_and_downbeats_count() {
    let grid = BeatGrid::new(f64::INFINITY, vec![s(3.0), s(1.0), s(1.0), s(-1.0), s(2.0), s(50.0)], 2, 3, 7.0).cleaned(Some(s(10.0)));
    assert_eq!(grid.beats, vec![s(1.0), s(2.0), s(3.0)]);
    assert_eq!(grid.first_downbeat, 1);
    assert_eq!(grid.bpm, 120.0);
    assert_eq!(grid.confidence, 1.0);
    assert_eq!(grid.downbeats(), vec![s(2.0)]);
    assert!(!grid.is_downbeat(0));
    assert!(grid.is_downbeat(1));
    assert!(grid.is_downbeat(-1));
}

#[test]
fn downmix() {
    let m = AnalysisSignal::downmix(&[1.0, 0.0, 0.5, 0.5, -1.0, 1.0], 2, 100.0);
    assert_eq!(m.samples, vec![0.5, 0.5, 0.0]);
    assert_eq!(m.duration(), s(0.03));
}

#[test]
fn old_media_items_decode_without_beats() {
    let (mut p, _, audio, ..) = make_project();
    let text = serde_json::to_string(p.media_item(audio).unwrap()).unwrap();
    assert!(!text.contains("beats"));
    assert!(p.media_item(audio).unwrap().beat_grid().is_none());
    p.set_beat_grid(Some(&BeatGrid::new(120.0, vec![s(0.5), s(1.0)], 4, 0, 1.0)), audio).unwrap();
    let text = serde_json::to_string(p.media_item(audio).unwrap()).unwrap();
    assert!(text.contains("\"beats\":{"), "{text}");
    let back: MediaItem = serde_json::from_str(&text).unwrap();
    assert_eq!(back.beat_grid().unwrap().beats, vec![s(0.5), s(1.0)]);
}

// MARK: - Beats on the timeline

/// A song with a beat every half second from 0.5 s (downbeats every 4th from the first) on A2, and the video cut
/// into clips on V1 (as `makeBeatProject`).
fn make_beat_project(rate: FrameRate) -> (Project, Clip, Vec<Id>) {
    let (mut p, video, audio, _, v1, _) = make_project();
    p.settings.frame_rate = rate;
    let a2 = p.add_track(TrackKind::Audio);
    let song = p.insert(audio, a2, Time::ZERO, edits::PlaceMode::NearestFree, false).unwrap();
    let grid = BeatGrid::new(120.0, (1..120).map(|i| s(i as f64 * 0.5)).collect(), 4, 0, 1.0);
    p.set_beat_grid(Some(&grid), audio).unwrap();
    let mut ids = vec![];
    let mut at = Time::ZERO;
    for length in [1.3, 2.1, 0.7] {
        let c = insert(&mut p, video, v1, at);
        p.trim_end(c.id, at + rate.snap(s(length)), false).unwrap();
        at = p.clip(c.id).unwrap().end();
        ids.push(c.id);
    }
    (p, song, ids)
}

fn only(id: Id) -> HashSet<Id> { [id].into_iter().collect() }

#[test]
fn timeline_beats_follow_the_clip() {
    let (mut p, song, _) = make_beat_project(FrameRate::FPS30);
    let none = HashSet::new();
    let all = p.timeline_beats(None, &none);
    assert_eq!(all.iter().take(3).map(|b| b.time).collect::<Vec<_>>(), vec![s(0.5), s(1.0), s(1.5)]);
    assert!(all[0].is_downbeat);
    assert!(!all[1].is_downbeat);
    // Moved by 2 s and starting 1 s into the song: beats at 2 + (0.5k − 1).
    let track = p.tracks.iter().find(|t| t.clips.iter().any(|c| c.id == song.id)).unwrap().id;
    p.trim_start(song.id, s(1.0)).unwrap();
    p.move_clip(song.id, track, s(2.0), edits::PlaceMode::NearestFree).unwrap();
    let b = p.timeline_beats(Some(&only(song.id)), &none);
    assert_eq!(b[0].time, s(2.0));
    assert_eq!(b[0].index, 1);
    // At double speed the beats come twice as often.
    p.set_speed(song.id, 2.0).unwrap();
    let fast = p.timeline_beats(Some(&only(song.id)), &none);
    assert_eq!(fast[1].time - fast[0].time, s(0.25));
    // Clearing the grid removes them.
    p.set_beat_grid(None, song.media_id).unwrap();
    assert!(p.timeline_beats(None, &none).is_empty());
    assert!(p.set_beat_grid(Some(&BeatGrid::new(1.0, vec![], 4, 0, 1.0)), Id::new()).is_err());
}

#[test]
fn snap_points_with_beats() {
    let (p, song, clips) = make_beat_project(FrameRate::FPS30);
    let plain = p.snap_points(Some(clips[0]), &[]);
    let with_beats = p.snap_points_with_beats(Some(clips[0]), &[], true);
    assert!(!plain.contains(&s(1.5)));
    assert!(with_beats.contains(&s(1.5)));
    assert_eq!(p.snap_points_with_beats(Some(clips[0]), &[], false), plain);
    // Dragging the song itself: its own beats move with it.
    assert!(!p.snap_points_with_beats(Some(song.id), &[], true).contains(&s(1.5)));
    assert_eq!(Project::snap(s(1.47), &with_beats, s(0.1)), Some(s(1.5)));
}

#[test]
fn beat_markers() {
    let (mut p, song, _) = make_beat_project(FrameRate::FPS30);
    assert_eq!(p.add_beat_markers(song.id, 1, true, MarkerColor::Purple), Ok(30));
    assert_eq!(p.markers[0].time, s(0.5));
    assert_eq!(p.markers[1].time, s(2.5));
    assert_eq!(p.markers[0].name, "Bar 1");
    // Again: nothing new where markers are.
    assert_eq!(p.add_beat_markers(song.id, 4, false, MarkerColor::Purple), Ok(0));
    assert_eq!(p.add_beat_markers(song.id, 2, false, MarkerColor::Purple), Ok(30));
    assert_eq!(p.problems(), Vec::<String>::new());
    assert_eq!(p.add_beat_markers(Id::new(), 1, false, MarkerColor::Purple), Err(EditError::NoSuchClip));
}

#[test]
fn cut_to_beats_makes_every_cut_land_on_a_beat() {
    for rate in [FrameRate::FPS30, FrameRate::NTSC30, FrameRate::FPS24] {
        let (mut p, _, clips) = make_beat_project(rate);
        let trimmed = p.cut_to_beats(&clips, 2, None).unwrap();
        assert_eq!(trimmed.len(), 3);
        assert_eq!(p.problems(), Vec::<String>::new());
        let beats: HashSet<Time> = p.timeline_beats(None, &HashSet::new()).iter().map(|b| rate.snap(b.time)).collect();
        // The first starts at 0 (no beat there): it ends 2 beats after the first beat at or after its start.
        assert_eq!(p.clip(clips[0]).unwrap().end(), rate.snap(s(1.5)));
        for &id in &clips { assert!(beats.contains(&p.clip(id).unwrap().end()), "{rate:?}: cut off a beat"); }
        assert_eq!(p.clip(clips[1]).unwrap().start, p.clip(clips[0]).unwrap().end());
        assert_eq!(p.clip(clips[1]).unwrap().end(), rate.snap(s(2.5)));
        assert_eq!(p.clip(clips[2]).unwrap().end(), rate.snap(s(3.5)));
        // Linked sound went along.
        for &id in &clips {
            for l in p.linked_clips(id) { assert_eq!(l.range(), p.clip(id).unwrap().range()); }
        }
    }
}

#[test]
fn cut_to_beats_stops_at_the_media_and_needs_beats() {
    let (mut p, song, clips) = make_beat_project(FrameRate::FPS30);
    // Every 40 beats (20 s): the 10 s video can't, so each ends on the last beat it reaches.
    p.cut_to_beats(&[clips[0]], 40, None).unwrap();
    let c = p.clip(clips[0]).unwrap();
    assert!(c.duration <= s(10.0));
    assert_eq!(c.end(), s(10.0));
    assert_eq!(p.problems(), Vec::<String>::new());
    // With the beat source named, the same.
    let mut q = p.clone();
    assert!(q.cut_to_beats(&[clips[1]], 1, Some(song.id)).is_ok());
    // Without beats: OutOfRange, and nothing changes.
    p.set_beat_grid(None, song.media_id).unwrap();
    let before = p.clone();
    assert_eq!(p.cut_to_beats(&clips, 1, None), Err(EditError::OutOfRange));
    assert_eq!(p, before);
    assert_eq!(p.cut_to_beats(&[Id::new()], 1, None), Err(EditError::NoSuchClip));
}

#[test]
fn split_at_beats() {
    let (mut p, _, clips) = make_beat_project(FrameRate::FPS30);
    let second = p.clip(clips[1]).unwrap().clone(); // 1.3 … 3.4
    let pieces = p.split_at_beats(&[clips[1]], 2, None).unwrap();
    // Beats at 1.5, 2, 2.5, 3 inside: every 2nd from 1.5 → cuts at 1.5 and 2.5.
    assert_eq!(pieces.len(), 2);
    assert_eq!(p.clip(clips[1]).unwrap().end(), s(1.5));
    let starts: HashSet<Time> = pieces.iter().map(|&id| p.clip(id).unwrap().start).collect();
    assert_eq!(starts, [s(1.5), s(2.5)].into_iter().collect());
    assert_eq!(pieces.iter().map(|&id| p.clip(id).unwrap().end()).max(), Some(second.end()));
    assert_eq!(p.problems(), Vec::<String>::new());
    // A clip with no beat inside: an error.
    let mut q = p.clone();
    let video = q.clip(clips[0]).unwrap().media_id;
    q.set_beat_grid(Some(&BeatGrid::new(1.0, vec![s(59.0)], 4, 0, 1.0)), video).unwrap();
    assert!(q.split_at_beats(&[pieces[0]], 1, Some(clips[0])).is_err());
}

// MARK: - Silence

/// A waveform's finest level, as `WaveformBuilder` with 40 samples a peak makes it, and its `peak(in:)` (Ducking.swift).
struct TestWave { rate: f64, low: Vec<i8>, high: Vec<i8> }

impl TestWave {
    /// Sound (0.5 peak) except in the given silent stretches (seconds).
    fn new(seconds: f64, silent: &[(f64, f64)]) -> TestWave {
        let rate = 8_000.0;
        let mut noise = Noise(3);
        let samples: Vec<f32> = (0..(seconds * rate) as usize)
            .map(|i| {
                let t = i as f64 / rate;
                if silent.iter().any(|&(a, b)| t >= a && t <= b) { 0.0 } else if noise.coin() { 0.5 } else { -0.5 }
            })
            .collect();
        let q = |v: f32| (v * 127.0).round().clamp(-127.0, 127.0) as i8;
        let (low, high) = samples
            .chunks(40)
            .map(|c| (q(c.iter().copied().fold(f32::INFINITY, f32::min)), q(c.iter().copied().fold(f32::NEG_INFINITY, f32::max))))
            .unzip();
        TestWave { rate, low, high }
    }

    fn peak(&self, r: TimeRange) -> f32 {
        if self.high.is_empty() || r.duration <= Time::ZERO { return 0.0; }
        let a = (r.start.as_seconds() * self.rate / 40.0).floor().max(0.0) as usize;
        let b = self.high.len().min(((r.end().as_seconds() * self.rate / 40.0).ceil() as usize).max(a + 1));
        if a >= b { return 0.0; }
        let mut loudest = 0i32;
        for i in a..b { loudest = loudest.max((self.low[i] as i32).abs()).max((self.high[i] as i32).abs()); }
        loudest as f32 / 127.0
    }
}

fn reader(waves: &HashMap<Id, TestWave>) -> impl Fn(Id, TimeRange) -> Option<f32> + '_ {
    move |id, r| waves.get(&id).map(|w| w.peak(r))
}

#[test]
fn detector_on_a_level_curve() {
    let step = s(0.01);
    let r = FrameRate::FPS30;
    // 1 s loud, 1 s silent (with a 20 ms click in it), 0.5 s loud, 0.3 s at −60, 0.5 s loud, 1 s silent.
    let mut levels: Vec<f64> = [vec![-6.0; 100], vec![f64::NEG_INFINITY; 100]].concat();
    levels[150] = -6.0;
    levels[151] = -6.0;
    levels.extend([vec![-6.0; 50], vec![-60.0; 30], vec![-6.0; 50], vec![f64::NEG_INFINITY; 100]].concat());
    let found = silence::silences(&levels, Time::ZERO, step, &SilenceSettings::default(), r);
    assert_eq!(found, vec![range(r.ceil(s(1.1)), r.floor(s(1.9))), range(r.ceil(s(3.4)), r.floor(s(4.3)))]);
    // A click longer than the ignore time breaks the silence in two halves.
    let strict = SilenceSettings { ignore_sounds_shorter_than: Time::ZERO, min_length: s(0.6), ..Default::default() };
    assert_eq!(silence::silences(&levels, Time::ZERO, step, &strict, r).len(), 1);
    assert!(silence::silences(&[], Time::ZERO, step, &SilenceSettings::default(), r).is_empty());
    // Silence at the very start is cut from 0.
    let lead = silence::silences(&[vec![f64::NEG_INFINITY; 100], vec![0.0; 50]].concat(), Time::ZERO, step,
                                 &SilenceSettings::default(), r);
    assert_eq!(lead, vec![range(Time::ZERO, r.floor(s(0.9)))]);
}

#[test]
fn find_and_remove_silences_across_linked_picture_and_sound() {
    for rate in [FrameRate::FPS30, FrameRate::NTSC30] {
        let (mut p, video, _, _, v1, _) = make_project();
        p.settings.frame_rate = rate;
        insert(&mut p, video, v1, Time::ZERO); // 10 s, its sound linked on A1
        let waves: HashMap<Id, TestWave> = [(video, TestWave::new(10.0, &[(2.0, 4.0), (6.2, 6.5), (8.0, 10.0)]))].into_iter().collect();
        let peak = reader(&waves);
        let found = p.find_silences(&peak, &SilenceSettings::default(), None, None);
        assert_eq!(found.len(), 2, "{rate:?}");
        close(found[0].start.as_seconds(), 2.1, 0.05, "start");
        close(found[0].end().as_seconds(), 3.9, 0.05, "end");
        assert_eq!(found[1].end(), p.duration());
        for r in &found {
            assert_eq!(rate.snap(r.start), r.start);
            assert_eq!(rate.snap(r.end()), r.end());
        }
        let before = p.duration();
        let cut = p.remove_silences(&found, None).unwrap();
        assert_eq!(p.problems(), Vec::<String>::new());
        assert_eq!(p.duration(), before - cut.iter().fold(Time::ZERO, |a, r| a + r.duration));
        // Picture and sound were cut together.
        assert_eq!(p.tracks[0].clips.len(), 2);
        assert_eq!(p.tracks[0].clips.iter().map(|c| c.range()).collect::<Vec<_>>(),
                   p.tracks[1].clips.iter().map(|c| c.range()).collect::<Vec<_>>());
    }
}

#[test]
fn muted_tracks_and_threshold_and_within() {
    let (mut p, video, audio, _, v1, a1) = make_project();
    insert(&mut p, video, v1, Time::ZERO);
    let a2 = p.add_track(TrackKind::Audio);
    insert(&mut p, audio, a2, Time::ZERO);
    let waves: HashMap<Id, TestWave> =
        [(video, TestWave::new(10.0, &[(3.0, 6.0)])), (audio, TestWave::new(60.0, &[]))].into_iter().collect();
    let peak = reader(&waves);
    let d = SilenceSettings::default();
    // The music plays through the video's silence: nothing to cut.
    assert!(p.find_silences(&peak, &d, None, Some(range(Time::ZERO, s(10.0)))).is_empty());
    // Only the dialogue track counted: found (and after the video, to the music's end, nothing plays on it).
    let dialogue = p.find_silences(&peak, &d, Some(&[a1]), None);
    assert_eq!(dialogue.len(), 2);
    close(dialogue[0].start.as_seconds(), 3.1, 0.05, "dialogue");
    assert_eq!(dialogue[1].end(), p.duration());
    // Music track muted: found as well.
    p.set_track_muted(a2, true).unwrap();
    let found = p.find_silences(&peak, &d, None, Some(range(s(4.0), s(10.0))));
    assert_eq!(found[0].start, s(4.0));
    // A threshold above the sound's level: everything is silent.
    let video_only: HashMap<Id, TestWave> = [(video, TestWave::new(10.0, &[(3.0, 6.0)]))].into_iter().collect();
    let loud_only = SilenceSettings { threshold: -1.0, ..Default::default() };
    assert_eq!(p.find_silences(&reader(&video_only), &loud_only, Some(&[a1]), None)[0].start, Time::ZERO);
    assert_eq!(p.remove_silences(&[], None), Err(EditError::OutOfRange));
}

#[test]
fn silence_settings_clamp() {
    let c = SilenceSettings { threshold: f64::NAN, min_length: s(-1.0), padding: s(-1.0), step: Time::ZERO, ..Default::default() }.clamped();
    assert_eq!(c.threshold, -40.0);
    assert_eq!(c.min_length, Time::ZERO);
    assert_eq!(c.padding, Time::ZERO);
    assert_eq!(c.step, s(0.005));
}

// MARK: - Sync by sound

#[test]
fn finds_the_offset_of_two_recordings_of_the_same_sound() {
    let rate = 8_000.0;
    let source = eventful_noise(40.0, rate, 7);
    // The camera recorded 5…35 s of it, the microphone 12.3456…40 s, quieter, with its own hiss, inverted.
    let camera = AnalysisSignal::new(rate, source[(5.0 * rate) as usize..(35.0 * rate) as usize].to_vec());
    let mut hiss = Noise(99);
    let mic_start = (12.3456 * rate) as usize;
    let mic = AnalysisSignal::new(rate, source[mic_start..].iter().map(|v| -0.3 * v + hiss.float(-0.01, 0.01)).collect());
    let result = audio_sync::offset(&mic, &camera, None).unwrap();
    // The mic starts 7.3456 s into the camera's recording.
    close(result.offset.as_seconds(), 7.3456, 0.0005, "offset");
    assert!(result.confidence > 0.6, "confidence {}", result.confidence);
    // The other way round: negative.
    let back = audio_sync::offset(&camera, &mic, None).unwrap();
    close(back.offset.as_seconds(), -7.3456, 0.0005, "back");
    // A limit on how far apart they may be that excludes it: something else, found with little confidence.
    if let Some(limited) = audio_sync::offset(&mic, &camera, Some(s(2.0))) {
        assert!(limited.confidence < AudioSyncResult::TRUSTWORTHY);
    }
}

#[test]
fn unrelated_sounds_have_low_confidence() {
    let a = AnalysisSignal::new(8_000.0, eventful_noise(20.0, 8_000.0, 1));
    let b = AnalysisSignal::new(8_000.0, eventful_noise(20.0, 8_000.0, 2));
    let r = audio_sync::offset(&b, &a, None).unwrap();
    assert!(r.confidence < AudioSyncResult::TRUSTWORTHY, "{}", r.confidence);
    assert!(audio_sync::offset(&AnalysisSignal::new(8_000.0, vec![]), &a, None).is_none());
    assert!(audio_sync::offset(&AnalysisSignal::new(8_000.0, vec![0.0; 80_000]), &a, None).is_none());
}

#[test]
fn offsets_against_the_first() {
    let source = eventful_noise(30.0, 8_000.0, 11);
    let a = AnalysisSignal::new(8_000.0, source[..160_000].to_vec());
    let b = AnalysisSignal::new(8_000.0, source[40_000..].to_vec());
    let r = audio_sync::offsets(&[a, b], None);
    assert_eq!(r[0].unwrap().offset, Time::ZERO);
    close(r[1].unwrap().offset.as_seconds(), 5.0, 0.001, "offset");
}

#[test]
fn sync_clips_moves_the_clip_and_its_linked_sound() {
    let (mut p, video, audio, _, v1, _) = make_project();
    let camera = insert(&mut p, video, v1, s(1.0));
    let a2 = p.add_track(TrackKind::Audio);
    let mic = insert(&mut p, audio, a2, s(20.0));
    // The mic's file starts 2.5 s into the camera's file: the camera clip shows its file from 0 at 1 s.
    assert_eq!(p.synced_start(mic.id, camera.id, s(2.5)), Ok(s(3.5)));
    p.sync_clips(camera.id, &[(mic.id, s(2.5))]).unwrap();
    assert_eq!(p.clip(mic.id).unwrap().start, s(3.5));
    assert_eq!(p.problems(), Vec::<String>::new());
    // Started recording 3 s before the camera clip's start: its head is trimmed off at 0.
    p.sync_clips(camera.id, &[(mic.id, s(-3.0))]).unwrap();
    assert_eq!(p.clip(mic.id).unwrap().start, Time::ZERO);
    assert_eq!(p.clip(mic.id).unwrap().source_start, s(2.0));
    // The camera's own linked sound named too: left alone.
    let camera_sound = p.linked_clips(camera.id).into_iter().find(|c| c.id != camera.id).unwrap().id;
    p.sync_clips(camera.id, &[(camera_sound, s(5.0))]).unwrap();
    assert_eq!(p.clip(camera.id).unwrap().start, s(1.0));
    // Different speeds can't be synced.
    p.set_speed(mic.id, 2.0).unwrap();
    assert_eq!(p.sync_clips(camera.id, &[(mic.id, s(1.0))]), Err(EditError::OutOfRange));
}

#[test]
fn sync_refuses_when_something_is_in_the_way() {
    let (mut p, video, audio, _, v1, a1) = make_project();
    let camera = insert(&mut p, video, v1, Time::ZERO);
    let mic = insert(&mut p, audio, a1, s(30.0));
    let before = p.clone();
    // A1 holds the camera's own sound from 0 to 10: the mic can't go to 2 s there.
    assert_eq!(p.sync_clips(camera.id, &[(mic.id, s(2.0))]), Err(EditError::NoRoom));
    assert_eq!(p, before);
}

#[test]
fn multicam_from_offsets() {
    // Swift's `MulticamSync.offsets` is the timecode rule with the offsets found.
    let (mut p, video, audio, ..) = make_project();
    let id = p.create_multicam(&[video, audio], &MulticamSync::Timecode(vec![Time::ZERO, s(-2.0)]), None).unwrap();
    let tracks = &p.nested.iter().find(|n| n.id == id).unwrap().tracks;
    let video_start = tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().clips[0].start;
    assert_eq!(video_start, s(2.0));
    assert!(tracks.iter().filter(|t| t.kind == TrackKind::Audio).any(|t| t.clips[0].media_id == audio && t.clips[0].start == Time::ZERO));
    assert_eq!(p.problems(), Vec::<String>::new());
}

// MARK: - Scene detection

/// A shot's colours: a histogram of 32 bins with most of its weight around one bin, and a little noise (the same
/// numbers as the Swift test's).
fn shot_histogram(centre: i64, noise: f32, frame: i64, seed: i64) -> Vec<f32> {
    let mut h = vec![0.002f32; 32];
    for k in -3i64..=3 {
        let b = ((centre + k + 32) % 32) as usize;
        h[b] += (4 - k.abs()) as f32;
    }
    let mut x = (frame * 7919 + seed * 104729 + 1) as u64;
    for v in h.iter_mut() {
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *v *= 1.0 + noise * ((x >> 40) as f32 / (1u32 << 24) as f32 - 0.5);
    }
    h
}

const F30: FrameRate = FrameRate::FPS30;
fn frame(n: i64) -> Time { Time(F30.frame().0 * n) }

fn signal_of(count: i64, flash_window: Time, histogram: impl Fn(i64) -> Vec<f32>) -> SceneSignal {
    let mut b = SceneSignalBuilder::new(Id::new(), TimeRange::new(Time::ZERO, frame(count)), flash_window);
    for i in 0..count { b.add(frame(i), &histogram(i)); }
    b.finish()
}

fn signal(count: i64, histogram: impl Fn(i64) -> Vec<f32>) -> SceneSignal { signal_of(count, s(0.3), histogram) }

fn shots(starts: &'static [i64], centres: &'static [i64], noise: f32) -> impl Fn(i64) -> Vec<f32> {
    move |i| {
        let shot = starts.iter().rposition(|&st| st <= i).unwrap_or(0);
        shot_histogram(centres[shot], noise, i, shot as i64)
    }
}

fn times(cuts: &[scenes::SceneCut]) -> Vec<Time> { cuts.iter().map(|c| c.time).collect() }

fn settings(sensitivity: f64, minimum_shot: Time, suppress_flashes: bool) -> SceneDetectionSettings {
    SceneDetectionSettings { sensitivity, minimum_shot, suppress_flashes }
}

#[test]
fn finds_hard_cuts_between_shots() {
    let sig = signal(300, shots(&[0, 60, 150, 220], &[2, 12, 22, 7], 0.15));
    assert_eq!(sig.count(), 300);
    assert_eq!(sig.difference[0], 0.0);
    let d = SceneDetectionSettings::default();
    let cuts = sig.cuts(&d, None);
    assert_eq!(times(&cuts), vec![frame(60), frame(150), frame(220)]);
    assert!(cuts.iter().all(|c| c.strength > 0.5));
    // The shots cover everything read, back to back.
    let all = sig.shots(&d, None);
    assert_eq!(all.len(), 4);
    assert_eq!(all[0].start, Time::ZERO);
    assert_eq!(all[3].end(), sig.range.end());
    for w in all.windows(2) { assert_eq!(w[0].end(), w[1].start); }
    // Only part of it.
    let part = range(frame(100), frame(200));
    assert_eq!(times(&sig.cuts(&d, Some(part))), vec![frame(150)]);
    assert_eq!(sig.shots(&d, Some(part)).len(), 2);
}

#[test]
fn flashes_are_not_cuts() {
    // A one-frame flash at 100 and a two-frame one at 200, then the same shot again.
    let base = shots(&[0, 250], &[4, 20], 0.1);
    let flashy = |i: i64| if i == 100 || i == 200 || i == 201 { shot_histogram(28, 0.05, i, 9) } else { base(i) };
    let sig = signal(300, flashy);
    assert_eq!(times(&sig.cuts(&SceneDetectionSettings::default(), None)), vec![frame(250)]);
    // Without flash suppression the flashes count.
    let all = times(&sig.cuts(&settings(0.5, s(0.5), false), None));
    assert!(all.contains(&frame(250)));
    assert!(all.len() >= 3);
    // A flash longer than the window is a shot of its own.
    let long = signal_of(300, s(0.03), |i| if i == 200 || i == 201 { shot_histogram(28, 0.05, i, 9) } else { base(i) });
    assert!(times(&long.cuts(&settings(0.5, Time::ZERO, true), None)).contains(&frame(200)));
}

#[test]
fn moving_camera_is_not_a_cut_but_a_cut_during_it_is() {
    let sig = signal(300, |i| if i < 150 { shot_histogram(i / 3, 0.2, i, 1) } else { shot_histogram(i / 3 + 16, 0.2, i, 2) });
    assert_eq!(times(&sig.cuts(&SceneDetectionSettings::default(), None)), vec![frame(150)]);
}

#[test]
fn minimum_shot_keeps_the_stronger_cut() {
    let sig = signal(300, shots(&[0, 100, 105], &[0, 5, 20], 0.05));
    assert_eq!(times(&sig.cuts(&settings(1.0, s(1.0), true), None)), vec![frame(105)]);
    assert_eq!(times(&sig.cuts(&settings(1.0, Time::ZERO, true), None)), vec![frame(100), frame(105)]);
    // None closer than the minimum to the ends.
    let late = signal(300, shots(&[0, 290], &[0, 20], 0.05));
    assert!(late.cuts(&settings(0.5, s(0.5), true), None).is_empty());
    assert_eq!(times(&late.cuts(&settings(0.5, s(0.2), true), None)), vec![frame(290)]);
}

#[test]
fn sensitivity() {
    let sig = signal(300, shots(&[0, 150], &[10, 12], 0.02));
    let d = sig.difference[150] as f64;
    assert!(d > 0.15 && d < 0.5, "{d}");
    assert!(sig.cuts(&settings(0.0, s(0.5), true), None).is_empty());
    assert_eq!(times(&sig.cuts(&settings(1.0, s(0.5), true), None)), vec![frame(150)]);
    assert_eq!(settings(f64::NAN, s(-3.0), true).clamped(), settings(0.5, Time::ZERO, true));
}

#[test]
fn builder_and_distance() {
    assert_eq!(SceneSignal::distance(&[1.0, 0.0], &[0.0, 1.0]), 1.0);
    assert_eq!(SceneSignal::distance(&[0.5, 0.5], &[0.5, 0.5]), 0.0);
    assert_eq!(SceneSignal::distance(&[1.0], &[0.5, 0.5]), 1.0);
    assert_eq!(SceneSignal::normalized(&[2.0, 2.0, f32::NAN, -1.0]), vec![0.5, 0.5, 0.0, 0.0]);
    assert!(SceneSignal::normalized(&[0.0, 0.0]).is_empty());
    let mut b = SceneSignalBuilder::new(Id::new(), TimeRange::new(Time::ZERO, s(1.0)), s(0.3));
    b.add(s(0.1), &[1.0, 0.0]);
    b.add(s(0.1), &[0.0, 1.0]); // not later: ignored
    b.add(s(0.05), &[0.0, 1.0]);
    b.add(s(0.2), &[0.0, 1.0]);
    assert_eq!(b.frame_count(), 2);
    let sig = b.finish();
    assert_eq!(sig.difference, vec![0.0, 1.0]);
    assert!(sig.covers(range(s(0.2), s(0.9))));
    assert!(!sig.covers(range(s(0.2), s(1.5))));
    // Saved and read back, with the Swift names.
    let text = serde_json::to_string(&sig).unwrap();
    assert!(text.contains("\"mediaID\"") && text.contains("\"flashWindow\""), "{text}");
    assert_eq!(serde_json::from_str::<SceneSignal>(&text).unwrap(), sig);
    // Too little to decide on.
    let empty = SceneSignalBuilder::new(Id::new(), TimeRange::new(Time::ZERO, s(1.0)), s(0.3)).finish();
    assert!(empty.cuts(&SceneDetectionSettings::default(), None).is_empty());
}

#[test]
fn split_at_scene_cuts_splits_linked_sound_too() {
    let (mut p, video, _, _, v1, _) = make_project();
    let clip = insert(&mut p, video, v1, s(1.0));
    p.trim_start(clip.id, s(2.0)).unwrap(); // plays the media from 1 s
    let pieces = p.split_at_scene_cuts(clip.id, &[s(0.5), s(3.0), s(7.5), s(9.9999), s(20.0)]).unwrap();
    assert_eq!(pieces.len(), 3);
    assert_eq!(pieces[0], clip.id);
    assert_eq!(p.clip(pieces[1]).unwrap().start, s(4.0)); // media 3 s is timeline 4 s
    assert_eq!(p.clip(pieces[2]).unwrap().start, s(8.5));
    assert_eq!(p.clip(pieces[2]).unwrap().source_start, s(7.5));
    for &id in &pieces { assert_eq!(p.linked_clips(id).len(), 2); }
    assert_eq!(p.problems(), Vec::<String>::new());

    // Twice as fast: media 5 s is a second after the start.
    let (mut q, video2, _, _, w1, _) = make_project();
    let fast = insert(&mut q, video2, w1, Time::ZERO);
    q.set_speed(fast.id, 2.0).unwrap();
    assert_eq!(q.scene_cut_times(fast.id, &[s(2.0), s(2.01), s(9.99)]), vec![s(1.0)]);
    // Backwards: media 2 s comes 4 s in.
    q.set_reversed(fast.id, true).unwrap();
    assert_eq!(q.scene_cut_times(fast.id, &[s(2.0)]), vec![s(4.0)]);
    assert_eq!(q.split_at_scene_cuts(fast.id, &[s(30.0)]), Err(EditError::OutOfRange));
}

#[test]
fn scene_markers() {
    let (mut p, video, _, image, v1, _) = make_project();
    let clip = insert(&mut p, video, v1, Time::ZERO);
    p.add_marker(s(4.0), "", MarkerColor::Red);
    let added = p.add_scene_markers(clip.id, &[s(2.0), s(4.0), s(6.0)], MarkerColor::Orange).unwrap();
    assert_eq!(added.iter().map(|m| m.time).collect::<Vec<_>>(), vec![s(2.0), s(6.0)]);
    assert_eq!(added.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), vec!["Scene 2", "Scene 4"]);
    assert_eq!(p.markers.len(), 3);
    // A picture has no scenes.
    let still = insert(&mut p, image, v1, s(20.0));
    assert!(p.add_scene_markers(still.id, &[s(1.0)], MarkerColor::Orange).unwrap().is_empty());
}
