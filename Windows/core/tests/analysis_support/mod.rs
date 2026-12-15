//! Synthetic sounds and projects for the analysis tests, as `TestSignals` and `makeProject` in
//! Core/Tests/EditorCoreTests. The noise comes from the same seeded generator as the Swift tests' `Noise`, turned
//! into numbers in this file's own way (Swift's `random(in:)` isn't reproduced), so the sounds have the same shape,
//! not the same samples.
#![allow(dead_code)]

use editor_core::beats::AnalysisSignal;
use editor_core::edits::PlaceMode;
use editor_core::*;

pub struct Noise(pub u64);

impl Noise {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let mut x = self.0;
        x ^= x >> 33;
        x = x.wrapping_mul(0xff51afd7ed558ccd);
        x ^= x >> 33;
        x
    }
    /// 0 ..< 1.
    pub fn unit(&mut self) -> f64 { (self.next() >> 11) as f64 / (1u64 << 53) as f64 }
    pub fn range(&mut self, low: f64, high: f64) -> f64 { low + (high - low) * self.unit() }
    pub fn float(&mut self, low: f32, high: f32) -> f32 { self.range(low as f64, high as f64) as f32 }
    pub fn coin(&mut self) -> bool { self.next() & 1 == 1 }
}

/// Clicks at `bpm` from `start` (a short decaying burst of noise and a 1 kHz tone); every `accent_every`th one louder
/// and with a 60 Hz thump, like a kick on the bar's first beat. A little background noise throughout.
pub fn click_track(bpm: f64, seconds: f64, start: f64, accent_every: usize, rate: f64, seed: u64) -> (AnalysisSignal, Vec<f64>) {
    let mut noise = Noise(seed);
    let n = (seconds * rate) as usize;
    let mut x: Vec<f32> = (0..n).map(|_| noise.float(-0.003, 0.003)).collect();
    let mut times = vec![];
    let (mut t, mut k) = (start, 0);
    while t < seconds - 0.1 {
        times.push(t);
        let accent = accent_every > 0 && k % accent_every == 0;
        let at = (t * rate) as usize;
        let length = (0.08 * rate) as usize;
        for i in 0..length {
            if at + i >= n { break; }
            let s = i as f64 / rate;
            let decay = (-s / 0.012).exp();
            let pi = std::f64::consts::PI;
            let mut v = 0.35 * decay * (noise.range(-1.0, 1.0) + (2.0 * pi * 1000.0 * s).sin());
            if accent { v = 1.6 * v + 0.6 * (-s / 0.04).exp() * (2.0 * pi * 60.0 * s).sin(); }
            x[at + i] += v as f32;
        }
        t += 60.0 / bpm;
        k += 1;
    }
    (AnalysisSignal::new(rate, x), times)
}

/// Noise whose loudness swells and falls irregularly, like speech or a room.
pub fn eventful_noise(seconds: f64, rate: f64, seed: u64) -> Vec<f32> {
    let mut noise = Noise(seed);
    let n = (seconds * rate) as usize;
    let mut out = vec![0f32; n];
    let mut i = 0;
    while i < n {
        // Bursts of 30–300 ms at random levels, sometimes a pause.
        let length = ((noise.range(0.03, 0.3) * rate) as usize).max(1);
        let level = if noise.coin() && noise.next().is_multiple_of(4) { 0.01 } else { noise.float(0.05, 0.8) };
        for v in out.iter_mut().take(n.min(i + length)).skip(i) { *v = level * noise.float(-1.0, 1.0); }
        i += length;
    }
    out
}

pub fn s(seconds: f64) -> Time { Time::seconds(seconds) }

pub fn media(name: &str, kind: MediaKind, file: &str, duration: Time, size: (i64, i64), rate: Option<FrameRate>, has_audio: bool) -> MediaItem {
    MediaItem {
        id: Id::new(), name: name.into(), kind, file_name: file.into(), duration, width: size.0, height: size.1,
        frame_rate: rate, has_audio, extra: Default::default(),
    }
}

/// A project with a 10 s video with sound, a 60 s song and a photo; V1 and A1. As `makeProject` in EditTests.swift.
pub fn make_project() -> (Project, Id, Id, Id, Id, Id) {
    let mut p = Project::new("Test");
    let video = media("clip", MediaKind::Video, "clip.mov", s(10.0), (1920, 1080), Some(FrameRate::FPS30), true);
    let audio = media("song", MediaKind::Audio, "song.m4a", s(60.0), (0, 0), None, true);
    let image = media("photo", MediaKind::Image, "photo.jpg", Time::ZERO, (4000, 3000), None, false);
    let ids = (video.id, audio.id, image.id);
    p.media = vec![video, audio, image];
    let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
    (p, ids.0, ids.1, ids.2, v1, a1)
}

pub fn insert(p: &mut Project, media: Id, track: Id, at: Time) -> Clip {
    p.insert(media, track, at, PlaceMode::NearestFree, true).unwrap()
}
