//! Core/Tests/EditorCoreTests/HighlightTests.swift, in Rust.

use editor_core::actions::{ActionEffect, ActionSpec};
use editor_core::highlights::*;
use editor_core::scenes::SceneSignalBuilder;
use editor_core::transcript::TranscriptWord;
use editor_core::transitions::TransitionKind;
use editor_core::*;

const SR: f64 = 11_025.0;

fn s(x: f64) -> Time { Time::seconds(x) }
fn range(a: f64, b: f64) -> TimeRange { TimeRange::new(s(a), s(b) - s(a)) }

/// Repeatable noise, −1…1.
struct Noise(u64);
impl Noise {
    fn next(&mut self) -> f32 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (self.0 >> 40) as f32 / (1u32 << 23) as f32 - 1.0
    }
}

/// `seconds` of quiet noise with bursts of gunfire (ten sharp shots a second) over `bursts` (in seconds).
fn game_sound(seconds: usize, bursts: &[(f64, f64)]) -> Vec<f32> {
    let mut noise = Noise(1);
    let mut out: Vec<f32> = (0..(seconds as f64 * SR) as usize).map(|_| 0.01 * noise.next()).collect();
    for &(a, b) in bursts {
        let mut t = a;
        while t < b {
            let start = (t * SR) as usize;
            for k in 0..(0.04 * SR) as usize {
                if start + k < out.len() { out[start + k] += 0.5 * noise.next() * (-(k as f64) / (0.01 * SR)).exp() as f32; }
            }
            t += 0.1;
        }
    }
    out
}

/// A voice: a 4-harmonic tone at `pitch(second)` Hz and `level(second)` amplitude, with breaks between words.
fn voice(seconds: usize, pitch: impl Fn(usize) -> f64, level: impl Fn(usize) -> f32) -> Vec<f32> {
    let mut phase = 0.0;
    let mut noise = Noise(77);
    (0..(seconds as f64 * SR) as usize).map(|i| {
        let t = i as f64 / SR;
        let sec = t as usize;
        phase += 2.0 * std::f64::consts::PI * pitch(sec) / SR;
        let in_word = t % 0.5 < 0.4;
        let v: f64 = (1..=4).map(|h| (phase * h as f64).sin() / h as f64).sum();
        (if in_word { level(sec) * v as f32 * 0.6 } else { 0.0 }) + 0.002 * noise.next()
    }).collect()
}

fn features(samples: &[f32], pitch: bool, chunk: usize) -> HighlightAudioFeatures {
    let mut a = HighlightAudioAnalyzer::new(SR, pitch);
    for part in samples.chunks(chunk) { a.add(part); }
    a.finish()
}

fn word(text: &str, at: f64) -> TranscriptWord { TranscriptWord::new(text, s(at), s(0.3), 0.0, None) }

#[test]
fn keyword_tokens_and_hits() {
    assert_eq!(HighlightKeywords::tokens("Let's GOOOO!!"), ["lets", "go"]);
    assert_eq!(HighlightKeywords::tokens("Oh mon Dieu, c'est fou"), ["oh", "mon", "dieu", "cest", "fou"]);
    assert_eq!(HighlightKeywords::tokens("good"), ["good"]);
    let words = [word("so", 1.0), word("we", 2.0), word("push", 3.0), word("oh", 10.0), word("my", 10.3), word("god", 10.6),
                 word("CLUTCH!", 11.0), word("kom", 20.0), word("op", 20.3), word("noooo", 30.0), word("let's", 40.0),
                 word("gooo", 40.3), word("table", 50.0)];
    let hits = HighlightKeywords::standard().hits(&words);
    assert_eq!(hits.iter().map(|h| h.phrase.as_str()).collect::<Vec<_>>(), ["oh my god", "clutch", "kom op", "noooo", "lets go"]);
    assert_eq!(hits[0].time, s(10.0));
    assert_eq!(hits[0].duration, s(10.9) - s(10.0));
    assert_eq!(hits[3].weight, 0.5);
    assert_eq!(hits[4].weight, 1.0);
    let own = HighlightKeywords { phrases: [("push".to_string(), 0.7)].into_iter().collect(), stretched_word_weight: 0.0 };
    assert_eq!(own.hits(&words).iter().map(|h| h.phrase.as_str()).collect::<Vec<_>>(), ["push"]);
}

#[test]
fn audio_analyzer_finds_shots_and_keeps_seconds() {
    let samples = game_sound(30, &[(12.0, 14.5)]);
    let f = features(&samples, false, 4_000);
    assert_eq!(f.seconds(), 30);
    assert!(f.pitch.is_empty() && f.voiced.is_empty());
    for sec in 12..=13 {
        assert!(f.transients[sec] > 15.0, "second {sec}");
        assert!(f.bursts[sec] >= 7.0, "second {sec}");
    }
    for sec in [0, 5, 20, 29] {
        assert!(f.transients[sec] < 6.0, "second {sec}");
        assert_eq!(f.bursts[sec], 0.0, "second {sec}");
    }
    assert!(f.loudness[13] > f.loudness[5] + 10.0);
    // A sound that is there from the very start isn't a shot.
    let steady: Vec<f32> = (0..(3.0 * SR) as usize).map(|i| (0.5 * (2.0 * std::f64::consts::PI * 440.0 * i as f64 / SR).sin()) as f32).collect();
    assert!(features(&steady, false, 4_000).transients.iter().all(|&t| t < 0.1));
    // The way it is fed doesn't matter.
    assert_eq!(features(&samples, false, 997), f);
}

#[test]
fn pitch_of_a_voice() {
    for f0 in [110.0, 180.0, 320.0] {
        let v = voice(1, |_| f0, |_| 0.2);
        let found = features(&v, true, 4_000);
        assert!((found.pitch[0] as f64 - f0).abs() < f0 * 0.04, "{f0} Hz: {}", found.pitch[0]);
        assert!(found.voiced[0] > 0.5);
    }
    let mut noise = Noise(5);
    let hiss: Vec<f32> = (0..SR as usize).map(|_| 0.2 * noise.next()).collect();
    assert!(features(&hiss, true, 4_000).voiced[0] < 0.2);
}

fn signals(game: Option<&[f32]>, voice: Option<&[f32]>, seconds: usize) -> HighlightSignals {
    let mut sig = HighlightSignals::new(Id::new(), s(seconds as f64));
    sig.audio = game.map(|g| features(g, voice.is_none(), 4_000));
    sig.voice = voice.map(|v| features(v, true, 4_000));
    sig.voice_stream = voice.map(|_| 1);
    sig
}

#[test]
fn bursts_in_noise_become_highlights() {
    let game = game_sound(120, &[(30.0, 32.0), (80.0, 83.5)]);
    let sig = signals(Some(&game), None, 120);
    let scores = HighlightScorer::score(&sig, &[], &HighlightWeights::default());
    assert_eq!(scores.seconds.len(), 120);
    assert!(scores.parts.contains_key(&HighlightCue::Action) && scores.parts.contains_key(&HighlightCue::Intensity));
    assert!(!scores.parts.contains_key(&HighlightCue::Keywords));
    assert!(scores.seconds[31] > 0.5);
    assert!(scores.seconds[50] < 0.2);
    let settings = HighlightSettings { max_count: Some(5), ..Default::default() };
    let found = HighlightFinder::find(&scores, sig.duration, &settings, None, Some(FrameRate::FPS30));
    assert_eq!(found.len(), 2);
    assert!(found[0].range.contains(s(31.0)) && found[1].range.contains(s(82.0)));
    assert!(found[0].cues.contains(&HighlightCue::Action));
    assert!(found[0].range.start <= s(28.0) && found[0].range.start >= s(25.0) && found[0].range.end() >= s(34.0));
    for h in &found {
        assert_eq!(FrameRate::FPS30.snap(h.range.start), h.range.start);
        assert_eq!(FrameRate::FPS30.snap(h.range.end()), h.range.end());
    }
    let one = HighlightSettings { max_count: Some(1), ..Default::default() };
    assert_eq!(HighlightFinder::find(&scores, sig.duration, &one, None, None).len(), 1);
    let part = HighlightFinder::find(&scores, sig.duration, &HighlightSettings::default(), Some(range(60.0, 120.0)), None);
    assert_eq!(part.len(), 1);
    assert!(part[0].range.start >= s(60.0));
}

#[test]
fn voice_excitement_against_the_speakers_own_voice() {
    let shouting = |sec: usize| (40..=43).contains(&sec);
    let mic = voice(90, |sec| if shouting(sec) { 280.0 } else { 140.0 }, |sec| if shouting(sec) { 0.5 } else { 0.08 });
    let game = game_sound(90, &[]);
    let sig = signals(Some(&game), Some(&mic), 90);
    let scores = HighlightScorer::score(&sig, &[], &HighlightWeights::default());
    let excitement = &scores.parts[&HighlightCue::Voice];
    assert!(excitement[41] > 0.7, "{}", excitement[41]);
    assert!(excitement[20] < 0.1 && excitement[70] < 0.1);
    let found = HighlightFinder::find(&scores, sig.duration, &HighlightSettings::default(), None, None);
    assert_eq!(found.len(), 1);
    assert!(found[0].range.contains(s(41.0)));
    assert_eq!(found[0].cues.first(), Some(&HighlightCue::Voice));
    let mut weights = HighlightWeights::default();
    weights.set(HighlightCue::Voice, 0.0);
    let without = HighlightScorer::score(&sig, &[], &weights);
    assert!(HighlightFinder::find(&without, sig.duration, &HighlightSettings::default(), None, None).iter().all(|h| !h.range.contains(s(41.0))));
}

#[test]
fn keyword_hits_score() {
    let sig = HighlightSignals::new(Id::new(), s(60.0));
    let words = [TranscriptWord::new("clutch", s(25.2), s(0.4), 0.0, None), TranscriptWord::new("okay", s(40.0), s(0.4), 0.0, None)];
    let hits = HighlightKeywords::standard().hits(&words);
    let scores = HighlightScorer::score(&sig, &hits, &HighlightWeights::default());
    assert_eq!(scores.parts.keys().copied().collect::<Vec<_>>(), [HighlightCue::Keywords]);
    assert!(scores.seconds[25] > 0.5);
    let found = HighlightFinder::find(&scores, sig.duration, &HighlightSettings::default(), None, None);
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].keywords, ["clutch"]);
    assert!(found[0].summary().contains("clutch"));
    assert!(found[0].range.contains(s(25.0)));
}

#[test]
fn region_change_from_the_kill_feed() {
    let mut acc = HighlightVideoAccumulator::default();
    let hist = [1f32; 16];
    for f in 0..(20 * 8) {
        let t = f as f64 / 8.0;
        let mut luma = vec![20u8; 200];
        if (7.0..12.0).contains(&t) { for x in (0..20).step_by(2) { luma[100 + x] = 230; } }
        acc.add(s(t), &hist, Some(&luma), 20);
    }
    let v = acc.finish(Some(20));
    assert_eq!((v.region.len(), v.motion.len()), (20, 20));
    assert!(v.region[7] > 0.3 && v.region[3] < 0.01 && v.region[12] < v.region[7]);
    let mut sig = HighlightSignals::new(Id::new(), s(20.0));
    sig.video = Some(v);
    sig.region = Some(HighlightRegion::TOP_RIGHT_FEED);
    let scores = HighlightScorer::score(&sig, &[], &HighlightWeights::default());
    assert!(scores.parts[&HighlightCue::Region][7] > 0.9);
    // Motion from a file read for scene detection.
    let mut b = SceneSignalBuilder::new(Id::new(), TimeRange::new(Time::ZERO, s(4.0)), s(0.3));
    for f in 0..120i64 {
        let mut h = [1f32; 16];
        if (60..90).contains(&f) { h[(f % 16) as usize] = 40.0; }
        b.add(Time(Time::PER_SECOND * f / 30), &h);
    }
    let from_scenes = HighlightVideoFeatures::from_scenes(&b.finish(), 5);
    assert_eq!(from_scenes.motion.len(), 5);
    assert!(from_scenes.motion[2] > from_scenes.motion[0] + 0.1);
    assert_eq!(from_scenes.motion[4], 0.0);
    assert!(from_scenes.region.is_empty());
    let mut plain = HighlightVideoAccumulator::default();
    plain.add(Time::ZERO, &hist, None, 0);
    assert!(plain.finish(None).region.is_empty());
    let (px, py) = HighlightRegion::TOP_RIGHT_FEED.pixel_bounds(256, 144);
    assert_eq!((px.start, py.end), (174, 35));
    let odd = HighlightRegion { x: 1.5, y: -1.0, width: 3.0, height: f64::NAN }.clamped();
    assert_eq!((odd.x, odd.y, odd.height), (0.98, 0.0, 1.0));
    assert!((odd.width - 0.02).abs() < 1e-9);
}

fn scores(peaks: &[(usize, f64)], count: usize) -> HighlightScores {
    let mut x = vec![0.05; count];
    for &(i, v) in peaks { x[i] = v; }
    HighlightScores { seconds: x, ..Default::default() }
}

#[test]
fn merging_and_padding() {
    let set = HighlightSettings { pad_before: s(3.0), pad_after: s(2.0), min_length: s(4.0), max_length: s(30.0), merge_gap: s(3.0),
                                  max_count: None, threshold: Some(0.5) };
    let find = |sc: &HighlightScores, st: &HighlightSettings| HighlightFinder::find(sc, s(120.0), st, None, None);
    let found = find(&scores(&[(10, 0.9), (14, 0.7), (60, 0.8), (100, 0.3)], 120), &set);
    assert_eq!(found.iter().map(|h| h.range).collect::<Vec<_>>(), [range(7.0, 17.0), range(57.0, 63.0)]);
    assert_eq!(found[0].peak, s(10.5));
    assert_eq!(found[0].score, 0.9);
    let apart = HighlightSettings { merge_gap: Time::ZERO, pad_before: Time::ZERO, pad_after: Time::ZERO, min_length: s(1.0), ..set };
    assert_eq!(find(&scores(&[(10, 0.9), (14, 0.7)], 120), &apart).iter().map(|h| h.range).collect::<Vec<_>>(), [range(10.0, 11.0), range(14.0, 15.0)]);
    let one = HighlightSettings { max_count: Some(1), ..set };
    assert_eq!(find(&scores(&[(10, 0.6), (60, 0.8)], 120), &one).iter().map(|h| h.peak).collect::<Vec<_>>(), [s(60.5)]);
    let edges = find(&scores(&[(0, 0.9), (119, 0.9)], 120), &set);
    assert_eq!(edges.iter().map(|h| h.range).collect::<Vec<_>>(), [range(0.0, 4.0), range(116.0, 120.0)]);
    let mut long: Vec<(usize, f64)> = (20..80).map(|i| (i, 0.7)).collect();
    long.push((50, 0.95));
    let short = HighlightSettings { max_length: s(10.0), ..set };
    let cut = find(&scores(&long, 120), &short);
    assert_eq!(cut.len(), 1);
    assert_eq!(cut[0].range.duration, s(10.0));
    assert!(cut[0].range.contains(s(50.5)));
    let tight = HighlightSettings { max_length: s(6.0), ..set };
    let pair = find(&scores(&[(10, 0.9), (13, 0.8)], 120), &tight);
    for w in pair.windows(2) { assert!(w[0].range.end() <= w[1].range.start); }
    assert!(find(&scores(&[], 120), &set).is_empty());
    assert!(HighlightFinder::find(&HighlightScores::default(), s(10.0), &HighlightSettings::default(), None, None).is_empty());
    assert_eq!(HighlightFinder::automatic_threshold(&[0.0; 10]), 0.25);
    assert_eq!(HighlightFinder::automatic_threshold(&[0.0, 1.0, 0.0, 1.0]), 0.8);
}

#[test]
fn actions() {
    for id in ["markers.addHighlightMarkers", "media.highlightSubclips", "sequence.assembleHighlights"] {
        assert_eq!(ActionSpec::find(id).map(|a| a.effect), Some(ActionEffect::Background), "{id}");
    }
}

#[test]
fn settings_are_clamped() {
    let odd = HighlightSettings { pad_before: s(-4.0), pad_after: s(100.0), min_length: s(50.0), max_length: s(20.0), merge_gap: s(-1.0),
                                  max_count: Some(0), threshold: Some(3.0) }.clamped();
    assert_eq!((odd.pad_before, odd.pad_after, odd.min_length, odd.merge_gap), (Time::ZERO, s(30.0), s(20.0), Time::ZERO));
    assert_eq!((odd.max_count, odd.threshold), (Some(1), Some(1.0)));
    let mut w = HighlightWeights::default();
    w.set(HighlightCue::Motion, -3.0);
    assert_eq!(w.get(HighlightCue::Motion), 0.0);
}

#[test]
fn signals_are_saved_and_read() {
    let mut sig = HighlightSignals::new(Id::new(), s(3.5));
    sig.audio = Some(HighlightAudioFeatures { loudness: vec![-40.0, -30.0, -20.0, -35.0], transients: vec![0.0, 3.0, 12.0, 0.0],
                                              bursts: vec![0.0, 0.0, 4.0, 0.0], ..Default::default() });
    sig.video = Some(HighlightVideoFeatures { motion: vec![0.0, 0.1, 0.2, 0.0], region: vec![0.0, 0.0, 0.5, 0.0] });
    sig.region = Some(HighlightRegion::TOP_LEFT_FEED);
    assert_eq!(sig.seconds(), 4);
    let back: HighlightSignals = serde_json::from_str(&serde_json::to_string(&sig).unwrap()).unwrap();
    assert_eq!(back, sig);
}

fn project() -> (Project, Id, Id) {
    let mut p = Project::new("Highlights");
    p.settings.frame_rate = FrameRate::FPS30;
    let mut rec = MediaItem::new("Ranked game", MediaKind::Video, "rec.mp4", s(600.0));
    rec.width = 1920;
    rec.height = 1080;
    rec.frame_rate = Some(FrameRate::new(60, 1));
    rec.has_audio = true;
    p.media = vec![rec.clone()];
    let v1 = p.tracks[0].id;
    let clip = p.insert(rec.id, v1, s(10.0), PlaceMode::NearestFree, true).unwrap();
    (p, rec.id, clip.id)
}

fn picks() -> Vec<Highlight> {
    vec![Highlight { range: range(30.0, 40.0), peak: s(33.0), score: 0.9, cues: vec![HighlightCue::Action], keywords: vec![] },
         Highlight { range: range(100.0, 108.0), peak: s(104.0), score: 0.7, cues: vec![HighlightCue::Voice], keywords: vec!["ace".into()] }]
}

#[test]
fn highlight_markers_follow_the_clip() {
    let (mut p, media, clip) = project();
    p.trim_start(clip, s(45.0)).unwrap();
    assert_eq!(p.clip(clip).unwrap().source_start, s(35.0));
    let added = p.add_highlight_markers(&picks(), media, None, MarkerColor::Red).unwrap();
    assert_eq!(added.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(), ["Highlight 1", "Highlight 2"]);
    assert_eq!((added[0].time, added[1].time), (s(45.0), s(110.0)));
    assert_eq!(added[0].color, MarkerColor::Red);
    assert_eq!(p.add_highlight_markers(&picks(), media, None, MarkerColor::Red), Err(HighlightError::NotOnTimeline));
    assert!(p.add_highlight_markers(&[], media, None, MarkerColor::Red).is_err());
    assert!(p.add_highlight_markers(&picks(), Id::new(), None, MarkerColor::Red).is_err());
    assert!(p.problems().is_empty());
}

#[test]
fn highlight_subclips_in_a_bin() {
    let (mut p, media, _) = project();
    let (bin, subclips) = p.make_highlight_subclips(&picks(), media, HIGHLIGHT_BIN_NAME, None).unwrap();
    assert_eq!(subclips.len(), 2);
    let panel = p.panel();
    assert_eq!(panel.bin(bin.unwrap()).unwrap().name, "Highlights");
    assert_eq!(subclips.iter().map(|id| panel.subclip(*id).unwrap().name.clone()).collect::<Vec<_>>(), ["Highlight 1", "Highlight 2"]);
    assert_eq!(panel.subclip(subclips[1]).unwrap().range, picks()[1].range);
    let (again, _) = p.make_highlight_subclips(&picks(), media, HIGHLIGHT_BIN_NAME, None).unwrap();
    assert_eq!(p.panel().bin(again.unwrap()).unwrap().name, "Highlights 2");
    assert!(p.make_highlight_subclips(&[], media, HIGHLIGHT_BIN_NAME, None).is_err());
}

#[test]
fn assemble_highlights_in_a_new_sequence() {
    let (mut p, media, _) = project();
    let before = p.tracks.clone();
    let id = p.assemble_highlights(&picks(), media, None, s(0.5)).unwrap();
    assert_eq!(p.tracks, before, "the main timeline is untouched");
    let seq = p.nested_sequence(id).unwrap().clone();
    assert_eq!(seq.name, "Ranked game highlights");
    assert_eq!(p.media_item(id).unwrap().kind, MediaKind::Sequence);
    let video = seq.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap();
    let audio = seq.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap();
    assert_eq!(video.clips.iter().map(|c| c.start).collect::<Vec<_>>(), [Time::ZERO, s(10.0)]);
    assert_eq!(video.clips.iter().map(|c| c.duration).collect::<Vec<_>>(), [s(10.0), s(8.0)]);
    assert_eq!(video.clips.iter().map(|c| c.source_start).collect::<Vec<_>>(), [s(30.0), s(100.0)]);
    assert_eq!(audio.clips.iter().map(|c| c.source_start).collect::<Vec<_>>(), [s(30.0), s(100.0)]);
    assert_eq!(audio.clips.iter().map(|c| c.link_id).collect::<Vec<_>>(), video.clips.iter().map(|c| c.link_id).collect::<Vec<_>>());
    assert!(video.clips[0].transition_in.is_none());
    let t = video.clips[1].transition_in.as_ref().unwrap();
    assert_eq!((t.kind, t.duration), (TransitionKind::CrossDissolve, s(0.5)));
    assert!(audio.clips[1].transition_in.is_some());
    assert_eq!(p.media_item(id).unwrap().duration, s(18.0));
    assert_eq!(p.media_item(media).unwrap().duration, s(600.0));
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    let plain = p.assemble_highlights(&picks(), media, Some("Montage"), Time::ZERO).unwrap();
    assert_eq!(p.nested_sequence(plain).unwrap().name, "Montage");
    assert!(p.nested_sequence(plain).unwrap().tracks[0].clips[1].transition_in.is_none());
    let v1 = p.tracks[0].id;
    assert!(p.insert(plain, v1, s(700.0), PlaceMode::NearestFree, true).is_ok());
    assert!(p.problems().is_empty());
    assert!(p.assemble_highlights(&[], media, None, Time::ZERO).is_err());
    assert!(p.assemble_highlights(&picks(), Id::new(), None, Time::ZERO).is_err());
    let outside = [Highlight { range: range(700.0, 710.0), peak: s(705.0), score: 1.0, cues: vec![], keywords: vec![] }];
    assert_eq!(p.assemble_highlights(&outside, media, None, Time::ZERO), Err(HighlightError::NoHighlights));
}

#[test]
fn settings_without_a_count_have_no_limit_as_in_swift() {
    // Swift's decoder reads a missing optional as nil, whatever the default in the code.
    let s: HighlightSettings = serde_json::from_str(r#"{"padBefore":0,"padAfter":0,"minLength":7056000000,
        "maxLength":21168000000,"mergeGap":0}"#).unwrap();
    assert_eq!(s.max_count, None);
    assert_eq!(HighlightSettings::default().max_count, Some(10));
}
