//! The beat, sync, scene and silence analysis must find what the Swift one finds. This gives the same sounds, frame
//! histograms and level curves to both (the Swift side through the helper's `analyze` request, Analysis.swift in
//! Core/Sources/EditorSession) and compares the results. The helper is found as in agrees_with_swift.rs; without
//! it the test says so and passes, unless REQUIRE_SWIFT is set.

mod analysis_support;

use analysis_support::*;
use editor_core::audio_sync;
use editor_core::beats::{self, AnalysisSignal, BeatGrid, BeatSettings};
use editor_core::scenes::{SceneCut, SceneDetectionSettings, SceneSignalBuilder};
use editor_core::silence::{self, SilenceSettings};
use editor_core::*;
use serde_json::{json, Value};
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

    /// Runs an analysis; gives the answer's `analysis`.
    fn analyze(&mut self, analysis: Value) -> Value {
        writeln!(self.input, "{}", json!({"id": 1, "op": "analyze", "analysis": analysis})).unwrap();
        self.input.flush().unwrap();
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        let answer: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(answer["ok"], true, "{answer}");
        answer["analysis"].clone()
    }
}

fn floats(v: &Value) -> Vec<f32> { serde_json::from_value(v.clone()).unwrap_or_default() }

fn largest_difference(a: &[f32], b: &[f32]) -> f32 {
    assert_eq!(a.len(), b.len());
    a.iter().zip(b).map(|(x, y)| (x - y).abs()).fold(0.0, f32::max)
}

#[test]
fn beats_agree_with_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let rate = AnalysisSignal::STANDARD_RATE;
    let cases = [(120.0, 0.0, 4, 1u64), (95.0, 0.3, 4, 2), (140.0, 0.12, 3, 3), (128.0, 0.0, 0, 4), (73.0, 1.1, 4, 5)];
    for (bpm, start, accent, seed) in cases {
        let (signal, _) = click_track(bpm, 12.0, start, accent, rate, seed);
        // The onsets, number for number.
        let theirs = swift.analyze(json!({"kind": "onsets", "sampleRate": rate, "samples": signal.samples}));
        let ours = beats::onset_envelope(&signal);
        // (Swift's JSON writes doubles to about 16 digits.)
        assert!((theirs["rate"].as_f64().unwrap() - ours.rate).abs() < 1e-9);
        let d = largest_difference(&ours.strength, &floats(&theirs["strength"]));
        assert!(d < 1e-4, "{bpm}: onsets differ by {d}");
        assert!(largest_difference(&ours.low, &floats(&theirs["low"])) < 1e-4, "{bpm}: low onsets differ");
        // The grid.
        for settings in [BeatSettings::default(), BeatSettings::new(40.0, 80.0)] {
            let theirs = swift.analyze(json!({"kind": "beats", "sampleRate": rate, "samples": signal.samples,
                                              "beatSettings": settings}));
            let ours = beats::analyze(&signal, &settings);
            let theirs: Option<BeatGrid> = serde_json::from_value(theirs["grid"].clone()).ok();
            let (Some(ours), Some(theirs)) = (ours.clone(), theirs.clone()) else {
                assert_eq!(ours.is_none(), theirs.is_none(), "{bpm}: one found a grid, the other didn't");
                continue;
            };
            assert!((ours.bpm - theirs.bpm).abs() < 1e-6, "{bpm}: {} vs {}", ours.bpm, theirs.bpm);
            assert!((ours.confidence - theirs.confidence).abs() < 1e-6, "{bpm}: confidence");
            assert_eq!(ours.first_downbeat, theirs.first_downbeat, "{bpm}: downbeat");
            assert_eq!(ours.beats.len(), theirs.beats.len(), "{bpm}: beats");
            for (a, b) in ours.beats.iter().zip(&theirs.beats) {
                assert!((a.0 - b.0).abs() <= Time::seconds(1e-6).0, "{bpm}: beat {a:?} vs {b:?}");
            }
        }
    }
    // Too short and silent.
    let silent = AnalysisSignal::new(rate, vec![0.0; 3 * rate as usize]);
    let theirs = swift.analyze(json!({"kind": "beats", "sampleRate": rate, "samples": silent.samples,
                                      "beatSettings": BeatSettings::default()}));
    assert!(theirs["grid"].is_null());
    assert!(beats::analyze(&silent, &BeatSettings::default()).is_none());
}

#[test]
fn sync_agrees_with_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let rate = 8_000.0;
    let source = eventful_noise(30.0, rate, 21);
    let mut hiss = Noise(5);
    let pairs: Vec<(Vec<f32>, Vec<f32>, Option<Time>)> = vec![
        (source[(2.0 * rate) as usize..(25.0 * rate) as usize].to_vec(),
         source[(9.1234 * rate) as usize..].iter().map(|v| -0.4 * v + hiss.float(-0.01, 0.01)).collect(), None),
        (source[(9.0 * rate) as usize..].to_vec(), source[..(20.0 * rate) as usize].to_vec(), None),
        (source[..(20.0 * rate) as usize].to_vec(), source[(3.0 * rate) as usize..].to_vec(), Some(s(1.0))),
        (eventful_noise(12.0, rate, 1), eventful_noise(12.0, rate, 2), None),
    ];
    for (i, (reference, other, max_lag)) in pairs.into_iter().enumerate() {
        let theirs = swift.analyze(json!({"kind": "sync", "sampleRate": rate, "samples": reference, "other": other,
                                          "maxLag": max_lag}));
        let ours = audio_sync::offset(&AnalysisSignal::new(rate, other), &AnalysisSignal::new(rate, reference), max_lag);
        match ours {
            None => assert!(theirs["offset"].is_null(), "{i}: Swift found {theirs}"),
            Some(r) => {
                let offset = theirs["offset"].as_i64().unwrap_or_else(|| panic!("{i}: Swift found nothing"));
                assert!((r.offset.0 - offset).abs() <= Time::seconds(1e-6).0, "{i}: offset {:?} vs {offset}", r.offset);
                let c = theirs["confidence"].as_f64().unwrap();
                assert!((r.confidence - c).abs() < 1e-6, "{i}: confidence {} vs {c}", r.confidence);
                let k = theirs["correlation"].as_f64().unwrap();
                assert!((r.correlation - k).abs() < 1e-6, "{i}: correlation {} vs {k}", r.correlation);
            }
        }
    }
}

#[test]
fn scenes_agree_with_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let rate = FrameRate::FPS30;
    let frame = |n: i64| Time(rate.frame().0 * n);
    let mut noise = Noise(17);
    // Shots of random colours and lengths, with flashes and a drifting stretch.
    let mut histograms: Vec<Vec<f32>> = vec![];
    let mut centre = 3usize;
    let mut shot_left = 40;
    for i in 0..400 {
        if shot_left == 0 { centre = (noise.next() % 32) as usize; shot_left = 10 + (noise.next() % 80) as i64; }
        shot_left -= 1;
        let c = if (200..260).contains(&i) { centre + (i as usize - 200) / 4 } else { centre };
        let mut h = vec![0.002f32; 32];
        for k in 0..7usize { h[(c + k + 29) % 32] += (4 - (k as i64 - 3).abs()) as f32; }
        if noise.next().is_multiple_of(97) { h = vec![0.0; 32]; h[(c + 16) % 32] = 5.0; }
        for v in h.iter_mut() { *v *= 1.0 + 0.15 * noise.float(-0.5, 0.5); }
        histograms.push(h);
    }
    let times: Vec<Time> = (0..400).map(frame).collect();
    let range = TimeRange::new(Time::ZERO, frame(400));
    for (window, settings) in [
        (s(0.3), SceneDetectionSettings::default()),
        (s(0.3), SceneDetectionSettings { sensitivity: 0.9, minimum_shot: s(0.2), suppress_flashes: false }),
        (s(0.1), SceneDetectionSettings { sensitivity: 0.2, minimum_shot: Time::ZERO, suppress_flashes: true }),
    ] {
        let theirs = swift.analyze(json!({"kind": "scenes", "times": times, "histograms": histograms, "range": range,
                                          "flashWindow": window, "sceneSettings": settings}));
        let mut b = SceneSignalBuilder::new(Id::new(), range, window);
        for (t, h) in times.iter().zip(&histograms) { b.add(*t, h); }
        let sig = b.finish();
        assert!(largest_difference(&sig.difference, &floats(&theirs["difference"])) < 1e-6);
        assert!(largest_difference(&sig.flash, &floats(&theirs["flash"])) < 1e-6);
        let their_cuts: Vec<SceneCut> = serde_json::from_value(theirs["cuts"].clone()).unwrap();
        let ours = sig.cuts(&settings, None);
        assert_eq!(ours.iter().map(|c| c.time).collect::<Vec<_>>(), their_cuts.iter().map(|c| c.time).collect::<Vec<_>>());
        assert!(!ours.is_empty());
    }
}

#[test]
fn silences_agree_with_swift() {
    let Some(mut swift) = Swift::start() else { return };
    let mut noise = Noise(8);
    for (n, rate) in [(0, FrameRate::FPS30), (1, FrameRate::NTSC30), (2, FrameRate::FPS24)] {
        // Runs of loud and quiet levels of random lengths, some −∞.
        let mut levels: Vec<f64> = vec![];
        while levels.len() < 2_000 {
            let len = 1 + (noise.next() % 120) as usize;
            let v = match noise.next() % 4 { 0 => f64::NEG_INFINITY, 1 => noise.range(-80.0, -41.0), _ => noise.range(-30.0, 0.0) };
            levels.extend(std::iter::repeat_n(v, len));
        }
        let settings = SilenceSettings { threshold: -40.0 - 5.0 * n as f64, ..Default::default() };
        let step = s(0.01);
        let start = s(n as f64 * 0.37);
        let sent: Vec<Option<f64>> = levels.iter().map(|&l| l.is_finite().then_some(l)).collect();
        let theirs = swift.analyze(json!({"kind": "silences", "levels": sent, "start": start, "step": step,
                                          "silenceSettings": settings, "frameRate": rate}));
        let their_ranges: Vec<TimeRange> = serde_json::from_value(theirs["ranges"].clone()).unwrap();
        let ours = silence::silences(&levels, start, step, &settings, rate);
        assert!(!ours.is_empty());
        assert_eq!(ours, their_ranges, "{rate:?}");
    }
}

/// A made-up song: a click on every beat (louder on the bar's first) over chords that change every bar in a
/// repeating four-bar pattern, so there are places that sound the same to join.
fn song(bpm: f64, seconds: f64, rate: f64) -> AnalysisSignal {
    let n = (seconds * rate) as usize;
    let beat = 60.0 / bpm;
    let chords: [[f64; 3]; 4] = [[220.0, 277.18, 329.63], [246.94, 311.13, 369.99], [196.0, 246.94, 293.66], [174.61, 220.0, 261.63]];
    let mut samples = vec![0f32; n];
    for (i, s) in samples.iter_mut().enumerate() {
        let t = i as f64 / rate;
        // A little silence before the music starts and after it ends.
        if !(0.5..seconds - 0.7).contains(&t) { continue; }
        let m = t - 0.5;
        let bar = (m / (4.0 * beat)) as usize;
        let chord = chords[bar % 4];
        let mut v = chord.iter().map(|f| (2.0 * std::f64::consts::PI * f * t).sin()).sum::<f64>() * 0.08;
        let into = m % beat;
        if into < 0.03 {
            let accent = if ((m / beat) as usize).is_multiple_of(4) { 0.9 } else { 0.5 };
            v += accent * (1.0 - into / 0.03) * (2.0 * std::f64::consts::PI * 1800.0 * t).sin();
        }
        *s = v as f32;
    }
    AnalysisSignal::new(rate, samples)
}

#[test]
fn music_remix_agrees_with_swift() {
    use editor_core::music_remix::{self, MusicRemixPlan, MusicRemixSettings};
    let Some(mut swift) = Swift::start() else { return };
    let rate = AnalysisSignal::STANDARD_RATE;
    let signal = song(120.0, 40.0, rate);
    let settings = MusicRemixSettings::default();
    let mut planned = 0;
    for (target, keep) in [(20.0, 2), (31.3, 2), (55.0, 2), (12.0, 1), (39.0, 2), (3.0, 2), (95.0, 0)] {
        let settings = MusicRemixSettings { keep_intro_bars: keep, keep_outro_bars: keep, ..settings };
        let theirs = swift.analyze(json!({"kind": "musicRemix", "sampleRate": rate, "samples": signal.samples,
                                          "target": Time::seconds(target), "remixSettings": settings}));
        let ours = music_remix::plan_remix(&signal, None, Time::seconds(target), &settings, &mut |_| {}, &|| false);
        match (ours, theirs["plan"].is_null()) {
            (Ok(ours), false) => {
                let theirs: MusicRemixPlan = serde_json::from_value(theirs["plan"].clone()).unwrap();
                assert_eq!(ours.segments, theirs.segments, "{target}: segments");
                assert_eq!(ours.duration, theirs.duration, "{target}");
                assert_eq!(ours.within_tolerance, theirs.within_tolerance, "{target}");
                assert_eq!(ours.song_range, theirs.song_range, "{target}");
                assert!((ours.beat.0 - theirs.beat.0).abs() <= 1, "{target}: beat");
                for (a, b) in ours.jumps.iter().zip(&theirs.jumps) {
                    assert_eq!((a.from, a.to, a.on_downbeat, a.keeps_bar), (b.from, b.to, b.on_downbeat, b.keeps_bar), "{target}");
                    assert!((a.similarity - b.similarity).abs() < 1e-5, "{target}: similarity");
                }
                planned += 1;
            }
            (Err(e), true) => eprintln!("{target}: both refused ({e}, Swift: {})", theirs["remixError"]),
            (ours, _) => panic!("{target}: one side planned: rust {ours:?}, swift {theirs}"),
        }
    }
    assert!(planned >= 4, "only {planned} remixes were planned");
}
