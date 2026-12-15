//! Dead-air removal (jump cuts), as in Core/Sources/EditorCore/SilenceRemoval.swift: stretches where the timeline
//! is quieter than a threshold for long enough are found, shown as a preview, then cut out and the gaps closed, on
//! every unlocked track and the tracks of clips linked to what is cut, as one edit.
//!
//! The level is the timeline's own: for each track heard (not muted, soloed if any is), the loudest sample of the
//! clip playing there (its media's waveform peaks) times the clip's volume; the loudest track counts. Waveform peaks
//! are 8-bit, so −42 dBFS is the quietest level told apart from digital silence. The core has no waveforms (the app
//! reads them), so the level functions take `peak`: the loudest sample (0…1) of a media file in a stretch of its own
//! time, None when the file has no waveform (it counts as silent). The clip's volume is its plain `volume`: volume
//! keyframes are not evaluated by this core yet.

use crate::beats::range_between;
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::{FrameRate, Time, TimeRange};
use serde::{Deserialize, Serialize};

/// The loudest sample (0…1) of a media file (by id) in a stretch of the file's time; None without a waveform.
pub type PeakReader<'a> = &'a dyn Fn(Id, TimeRange) -> Option<f32>;

/// What counts as silence.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SilenceSettings {
    /// Quieter than this (dBFS, peak) is silence. −40 suits speech recorded close to a microphone.
    pub threshold: f64,
    /// Silences shorter than this stay (pauses between words and sentences).
    pub min_length: Time,
    /// Kept of each silence on both sides, so speech isn't clipped and the cut breathes.
    pub padding: Time,
    /// A sound shorter than this inside a silence (a click, a breath) doesn't break it.
    pub ignore_sounds_shorter_than: Time,
    /// How finely the level is read.
    pub step: Time,
}

impl Default for SilenceSettings {
    fn default() -> Self {
        SilenceSettings {
            threshold: -40.0, min_length: Time::seconds(0.5), padding: Time::seconds(0.1),
            ignore_sounds_shorter_than: Time::seconds(0.05), step: Time::seconds(0.01),
        }
    }
}

impl SilenceSettings {
    /// The range offered in the interface for the threshold.
    pub const THRESHOLD_RANGE: (f64, f64) = (-70.0, -10.0);

    /// Usable values: threshold −90…0 dB, lengths not negative, a step of 5…100 ms.
    pub fn clamped(&self) -> SilenceSettings {
        SilenceSettings {
            threshold: if self.threshold.is_finite() { self.threshold.clamp(-90.0, 0.0) } else { -40.0 },
            min_length: self.min_length.max(Time::ZERO),
            padding: self.padding.max(Time::ZERO),
            ignore_sounds_shorter_than: self.ignore_sounds_shorter_than.max(Time::ZERO),
            step: self.step.clamped(Time::seconds(0.005), Time::seconds(0.1)),
        }
    }
}

/// The silences in a level curve (`levels[i]` in dB from `start + i × step`; −∞ for nothing): runs below the
/// threshold at least `min_length` long (short sounds inside ignored), shrunk by the padding on each side (not at the
/// curve's very start and end), on whole frames, at least a frame long.
pub fn silences(levels: &[f64], start: Time, step: Time, settings: &SilenceSettings, frame_rate: FrameRate) -> Vec<TimeRange> {
    let s = settings.clamped();
    if step <= Time::ZERO || levels.is_empty() { return vec![]; }
    let time = |i: usize| start + Time(i as i64 * step.0);
    // Runs of silence, as index ranges.
    let mut runs: Vec<(usize, usize)> = vec![];
    let mut from: Option<usize> = None;
    for (i, &level) in levels.iter().enumerate() {
        let quiet = level.partial_cmp(&s.threshold) != Some(std::cmp::Ordering::Greater); // NaN counts as quiet
        if quiet {
            if from.is_none() { from = Some(i); }
        } else if let Some(f) = from.take() {
            runs.push((f, i));
        }
    }
    if let Some(f) = from { runs.push((f, levels.len())); }
    // Short sounds between silences don't count.
    let mut merged: Vec<(usize, usize)> = vec![];
    for r in runs {
        match merged.last_mut() {
            Some(last) if time(r.0) - time(last.1) < s.ignore_sounds_shorter_than => last.1 = r.1,
            _ => merged.push(r),
        }
    }
    let end = time(levels.len());
    let mut out = vec![];
    for (lo, hi) in merged {
        let (a, b) = (time(lo), time(hi));
        if b - a < s.min_length || b - a <= Time::ZERO { continue; }
        let from = if a <= start { a } else { a + s.padding };
        let to = if b >= end { b } else { b - s.padding };
        let (cut_start, cut_end) = (frame_rate.ceil(from), frame_rate.floor(to));
        if cut_end - cut_start >= frame_rate.frame() { out.push(range_between(cut_start, cut_end)); }
    }
    out
}

/// Ranges snapped outwards to frames, without empty ones, merged where they touch, in time order (as
/// `normalizedCuts` in TranscriptEdits.swift).
pub fn normalized_cuts(frame_rate: FrameRate, ranges: &[TimeRange]) -> Vec<TimeRange> {
    let mut snapped: Vec<TimeRange> = ranges
        .iter()
        .filter_map(|r| {
            let a = frame_rate.floor(r.start).max(Time::ZERO);
            let b = frame_rate.ceil(r.end());
            (b > a).then(|| range_between(a, b))
        })
        .collect();
    snapped.sort_by_key(|r| r.start);
    let mut out: Vec<TimeRange> = vec![];
    for r in snapped {
        match out.last_mut() {
            Some(last) if r.start <= last.end() => *last = range_between(last.start, last.end().max(r.end())),
            _ => out.push(r),
        }
    }
    out
}

impl Project {
    /// A track's level over the timeline in dB, every `step` from zero to the track's end: the loudest sample of the
    /// clip there times the clip's volume. Silence (−∞) where nothing plays, a clip or the track is muted, or a
    /// waveform is missing (as `trackLevels` in Ducking.swift).
    pub fn track_levels(&self, track_id: Id, peak: PeakReader, step: Time) -> EditResult<Vec<f64>> {
        let t = self.track_index(track_id)?;
        let track = &self.tracks[t];
        if step <= Time::ZERO || track.muted { return Ok(vec![]); }
        let count = ((track.end().0 + step.0 - 1) / step.0).max(0) as usize;
        let mut out = vec![f64::NEG_INFINITY; count];
        let mut c = 0;
        for (i, level) in out.iter_mut().enumerate() {
            let time = Time(i as i64 * step.0);
            while c < track.clips.len() && track.clips[c].end() <= time { c += 1; }
            let Some(clip) = track.clips.get(c) else { continue };
            if clip.start > time || clip.muted || !self.plays_own_sound(clip) { continue; }
            let Some(p) = peak(clip.media_id, TimeRange::new(clip.source_time(time), step.scaled(clip.speed))) else { continue };
            let v = p as f64 * clip.volume.max(0.0);
            *level = if v > 0.0 { 20.0 * v.log10() } else { f64::NEG_INFINITY };
        }
        Ok(out)
    }

    /// The timeline's level in dB every `step` from zero to its end: the loudest of the tracks heard (`track_ids`
    /// only, when given).
    pub fn timeline_levels(&self, peak: PeakReader, track_ids: Option<&[Id]>, step: Time) -> Vec<f64> {
        if step <= Time::ZERO { return vec![]; }
        let count = ((self.duration().0 + step.0 - 1) / step.0).max(0) as usize;
        let mut out = vec![f64::NEG_INFINITY; count];
        for track in self.tracks.iter().filter(|t| self.is_audible(t)) {
            if track_ids.is_some_and(|only| !only.contains(&track.id)) { continue; }
            let Ok(levels) = self.track_levels(track.id, peak, step) else { continue };
            for (o, l) in out.iter_mut().zip(levels) { if l > *o { *o = l; } }
        }
        out
    }

    /// The silences on the timeline (inside `within` when given), as cuts to preview and pass to `remove_silences`.
    pub fn find_silences(&self, peak: PeakReader, settings: &SilenceSettings, track_ids: Option<&[Id]>,
                         within: Option<TimeRange>) -> Vec<TimeRange> {
        let s = settings.clamped();
        let rate = self.settings.frame_rate;
        let levels = self.timeline_levels(peak, track_ids, s.step);
        let duration = self.duration();
        // The curve runs a little past the end (whole steps): no cut goes beyond the timeline.
        let mut found: Vec<TimeRange> = silences(&levels, Time::ZERO, s.step, &s, rate)
            .into_iter()
            .filter_map(|r| {
                let b = r.end().min(duration);
                (b > r.start).then(|| range_between(r.start, b))
            })
            .collect();
        if let Some(within) = within {
            let frame = self.frame();
            found = found
                .into_iter()
                .filter_map(|r| {
                    let a = r.start.max(rate.ceil(within.start));
                    let b = r.end().min(rate.floor(within.end()));
                    (b - a >= frame).then(|| range_between(a, b))
                })
                .collect();
        }
        found
    }

    /// Cuts the silences out and closes the gaps: every unlocked track, or only `track_ids`, and the tracks of clips
    /// linked to what is cut (as `extract(ranges:)` in TranscriptEdits.swift). Gives what was cut (timeline before
    /// the edit). `OutOfRange` when there is nothing to cut; nothing changes when it fails.
    pub fn remove_silences(&mut self, ranges: &[TimeRange], track_ids: Option<&[Id]>) -> EditResult<Vec<TimeRange>> {
        let cuts = normalized_cuts(self.settings.frame_rate, ranges);
        if cuts.is_empty() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            for &range in cuts.iter().rev() {
                let ts = p.marked_tracks(track_ids, range)?;
                p.carve(&ts.iter().copied().collect::<Vec<_>>(), range);
                p.ripple_shift(&ts, range.end(), Time::ZERO - range.duration)?;
            }
            Ok(())
        })?;
        Ok(cuts)
    }
}
