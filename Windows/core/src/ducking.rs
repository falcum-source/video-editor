//! Auto ducking, as in Core/Sources/EditorCore/Ducking.swift: the music goes down while someone speaks. The
//! dialogue track's level is read from its media's waveform peaks (`silence::PeakReader`, the app's waveforms) times
//! each clip's volume; where it stays above a threshold is speech (with hysteresis: it must fall further, for
//! `hold`, before speech is over). Then volume keyframes are written on the music track's clips: down over `attack`
//! before each stretch of speech, back up over `release` after it. Keyframes outside those windows stay as they
//! were; inside them the old volume curve is kept, lowered. One edit.

use crate::beats::range_between;
use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::keyframes::{ClipProperty, Keyframe};
use crate::model::*;
use crate::silence::PeakReader;
use crate::time::{FrameRate, Time, TimeRange};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

/// How auto ducking hears speech and lowers the music.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DuckingSettings {
    /// How much quieter the music gets under speech, in dB (12: to a quarter of its loudness).
    pub amount: f64,
    /// The dialogue level that starts speech, in dB below full scale (peaks).
    pub threshold: f64,
    /// How far under `threshold` the level must fall before speech can end, in dB.
    pub hysteresis: f64,
    /// How long the dialogue must stay quiet before the music comes back up.
    pub hold: Time,
    /// How long the music takes to go down (it starts that long before the speech).
    pub attack: Time,
    /// How long the music takes to come back up after the hold.
    pub release: Time,
    /// Sounds shorter than this (a click, a breath) don't count as speech.
    pub minimum_speech: Time,
}

impl Default for DuckingSettings {
    fn default() -> Self {
        DuckingSettings {
            amount: 12.0, threshold: -30.0, hysteresis: 6.0, hold: Time::seconds(0.3), attack: Time::seconds(0.25),
            release: Time::seconds(0.5), minimum_speech: Time::seconds(0.1),
        }
    }
}

impl DuckingSettings {
    /// The music's gain under speech, 0…1.
    pub fn ducked_gain(&self) -> f64 { 10f64.powf(-(if self.amount.is_finite() { self.amount } else { 0.0 }).max(0.0) / 20.0) }
}

/// How often the dialogue's level is read.
pub fn step() -> Time { Time::seconds(0.02) }

/// Stretches of speech in a level curve (`levels[i]` in dB from `start + i × step`), snapped outwards to frames,
/// stretches closer than `attack + release` joined.
pub fn speech_regions(levels: &[f64], start: Time, step: Time, settings: &DuckingSettings, frame_rate: FrameRate) -> Vec<TimeRange> {
    let mut found: Vec<TimeRange> = vec![];
    let mut open: Option<Time> = None;
    let mut last_loud = Time::ZERO;
    let hold = settings.hold.max(Time::ZERO);
    let close = |open: &mut Option<Time>, last_loud: Time, found: &mut Vec<TimeRange>| {
        if let Some(o) = *open {
            if last_loud - o >= settings.minimum_speech { found.push(range_between(o, last_loud + hold)); }
        }
        *open = None;
    };
    for (i, &level) in levels.iter().enumerate() {
        let t = start + Time(i as i64 * step.0);
        let db = if level.is_finite() { level } else { f64::NEG_INFINITY };
        if db >= settings.threshold || (open.is_some() && db >= settings.threshold - settings.hysteresis.max(0.0)) {
            if open.is_none() { open = Some(t); }
            last_loud = t + step;
        } else if open.is_some() && t - last_loud >= hold {
            close(&mut open, last_loud, &mut found);
        }
    }
    close(&mut open, last_loud, &mut found);
    let gap = settings.attack.max(Time::ZERO) + settings.release.max(Time::ZERO);
    let mut out: Vec<TimeRange> = vec![];
    for r in found {
        let mut r = range_between(frame_rate.floor(r.start).max(Time::ZERO), frame_rate.ceil(r.end()));
        if let Some(last) = out.last().copied() {
            if r.start - last.end() < gap {
                r = range_between(last.start, last.end().max(r.end()));
                out.pop();
            }
        }
        out.push(r);
    }
    out
}

/// The music's gain at a time: 1 away from speech, `ducked_gain` under it, straight ramps over attack and release.
pub fn gain(t: Time, regions: &[TimeRange], settings: &DuckingSettings) -> f64 {
    let low = settings.ducked_gain();
    let mut g = 1.0f64;
    for r in regions {
        let down = r.start - settings.attack.max(Time::ZERO);
        let up = r.end() + settings.release.max(Time::ZERO);
        if !(t > down && t < up) { continue; }
        let mut v = low;
        if t < r.start { v = 1.0 - (1.0 - low) * (t - down).0 as f64 / (r.start - down).0 as f64; }
        if t > r.end() { v = low + (1.0 - low) * (t - r.end()).0 as f64 / (up - r.end()).0 as f64; }
        g = g.min(v);
    }
    g
}

impl Project {
    /// Lowers the music track under the speech on the dialogue track. `peak`: the media's waveform peaks. Gives the
    /// stretches of speech found (none: nothing changes). `TrackLocked` when the music track is locked,
    /// `NoSuchTrack` for a missing track or the same track twice.
    pub fn auto_duck(&mut self, dialogue_track: Id, music_track: Id, peak: PeakReader, settings: &DuckingSettings) -> EditResult<Vec<TimeRange>> {
        let m = self.track_index(music_track)?;
        if dialogue_track == music_track { return Err(EditError::NoSuchTrack); }
        if self.tracks[m].locked { return Err(EditError::TrackLocked); }
        let levels = self.track_levels(dialogue_track, peak, step())?;
        let regions = speech_regions(&levels, Time::ZERO, step(), settings, self.settings.frame_rate);
        if regions.is_empty() { return Ok(vec![]); }
        let (attack, release) = (settings.attack.max(Time::ZERO), settings.release.max(Time::ZERO));
        let (lo, hi) = ClipProperty::Volume.range();
        for i in 0..self.tracks[m].clips.len() {
            let clip = self.tracks[m].clips[i].clone();
            if !self.plays_own_sound(&clip) { continue; }
            // The windows where the volume changes, inside the clip.
            let windows: Vec<TimeRange> = regions.iter().filter_map(|r| {
                let w = range_between(clip.start.max(r.start - attack), clip.end().min(r.end() + release));
                (w.duration > Time::ZERO).then_some(w)
            }).collect();
            if windows.is_empty() { continue; }
            let old = clip.keys_of(ClipProperty::Volume);
            let timeline = |k: &Keyframe| clip.start + (k.time - clip.source_start).scaled(1.0 / clip.speed);
            let inside = |t: Time, w: &TimeRange| t >= w.start && t <= w.end();
            // By source time. Keyframes outside the windows stay as they are, easing and all.
            let mut points: BTreeMap<Time, Keyframe> = BTreeMap::new();
            for k in old.iter().filter(|k| !windows.iter().any(|w| inside(timeline(k), w))) { points.insert(k.time, *k); }
            for w in &windows {
                let mut times: BTreeSet<Time> = [w.start, w.end()].into_iter().collect();
                for r in &regions {
                    for t in [r.start, r.end()] { if t > w.start && t < w.end() { times.insert(t); } }
                }
                for k in &old { let t = timeline(k); if t > w.start && t < w.end() { times.insert(t); } }
                for t in times {
                    let value = clip.value_of(ClipProperty::Volume, t) * gain(t, &regions, settings);
                    let source = clip.source_time(t);
                    points.insert(source, Keyframe::new(source, value.clamp(lo, hi), Easing::Linear));
                }
            }
            let mut keys = clip.clip_keyframes();
            *keys.get_mut(ClipProperty::Volume) = points.into_values().collect();
            self.tracks[m].clips[i].set_clip_keyframes(&keys);
        }
        Ok(regions)
    }
}
