//! The audio track mixer, as in Core/Sources/EditorCore/Mixer.swift: each track's fader (`Track::volume`), pan,
//! mute and solo, and the master fader (`Project::master_volume`). Faders are linear gains (1 = as recorded,
//! 4 = +12 dB), like a clip's volume.

use crate::edits::{EditError, EditResult};
use crate::model::*;
use serde_json::Value;

/// Faders go from silence to +12 dB.
pub const VOLUME_MIN: f64 = 0.0;
pub const VOLUME_MAX: f64 = 4.0;

/// A fader value kept in range; a value that isn't a number is 1.
pub fn clamp(v: f64) -> f64 { if v.is_finite() { v.max(VOLUME_MIN).min(VOLUME_MAX) } else { 1.0 } }

/// The left and right gains of a pan, as a balance with equal power: centred both are 1; turned right, the left
/// side fades out along a quarter cosine (and the other way round).
pub fn pan_gains(pan: f64) -> (f64, f64) {
    let p = if pan.is_finite() { pan.max(-1.0).min(1.0) } else { 0.0 };
    let half = std::f64::consts::PI / 2.0;
    (if p > 0.0 { (p * half).cos() } else { 1.0 }, if p < 0.0 { (-p * half).cos() } else { 1.0 })
}

/// dB of a linear gain (minus infinity for 0).
pub fn decibels(gain: f64) -> f64 { if gain > 0.0 { 20.0 * gain.log10() } else { f64::NEG_INFINITY } }
pub fn gain(decibels: f64) -> f64 { if decibels.is_finite() { 10f64.powf(decibels / 20.0) } else { 0.0 } }

impl Project {
    /// Whether any track is soloed: then only soloed tracks are heard.
    pub fn has_solo(&self) -> bool { self.tracks.iter().any(|t| t.solo) }

    /// Whether a track's sound is heard: not muted, and soloed if any track is.
    pub fn is_audible(&self, track: &Track) -> bool { !track.muted && (!self.has_solo() || track.solo) }

    /// What the mix does to a track's sound: its fader times the master, or 0 when it isn't heard.
    pub fn mix_gain(&self, track: &Track) -> f64 {
        if !self.is_audible(track) { return 0.0; }
        clamp(track.volume) * clamp(self.master_volume)
    }

    // Mixer edits are allowed on locked tracks: they change the mix, not the edit.

    pub fn set_track_volume(&mut self, track_id: Id, volume: f64) -> EditResult<()> {
        if !volume.is_finite() { return Err(EditError::OutOfRange); }
        let t = self.track_index(track_id)?;
        self.tracks[t].volume = clamp(volume);
        Ok(())
    }

    pub fn set_track_pan(&mut self, track_id: Id, pan: f64) -> EditResult<()> {
        if !pan.is_finite() { return Err(EditError::OutOfRange); }
        let t = self.track_index(track_id)?;
        self.tracks[t].pan = pan.max(-1.0).min(1.0);
        Ok(())
    }

    pub fn set_track_muted(&mut self, track_id: Id, muted: bool) -> EditResult<()> {
        let t = self.track_index(track_id)?;
        self.tracks[t].muted = muted;
        Ok(())
    }

    /// `exclusive`: every other track's solo goes off (a long press on solo in most mixers).
    pub fn set_track_solo(&mut self, track_id: Id, solo: bool, exclusive: bool) -> EditResult<()> {
        let t = self.track_index(track_id)?;
        if exclusive && solo { for track in self.tracks.iter_mut() { track.solo = false; } }
        self.tracks[t].solo = solo;
        Ok(())
    }

    pub fn set_master_volume(&mut self, volume: f64) -> EditResult<()> {
        if !volume.is_finite() { return Err(EditError::OutOfRange); }
        self.master_volume = clamp(volume);
        Ok(())
    }

    /// Turns a clip's volume (and its volume keyframes) up or down by `decibels`, kept within 0…4. Gives back the
    /// change in dB it really got (less when a value hit the top).
    pub fn change_clip_gain(&mut self, clip_id: Id, by_decibels: f64) -> EditResult<f64> {
        if !by_decibels.is_finite() { return Err(EditError::OutOfRange); }
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let clip = &mut self.tracks[t].clips[c];
        let keys: Vec<f64> = clip.keyframes.get("volume").and_then(Value::as_array).map(|list| {
            list.iter().filter_map(|k| k.get("value").and_then(Value::as_f64)).collect()
        }).unwrap_or_default();
        let loudest = clip.volume.max(keys.into_iter().reduce(f64::max).unwrap_or(0.0));
        let mut factor = gain(by_decibels);
        // The loudest point decides how far up it can go.
        if loudest > 0.0 && loudest * factor > VOLUME_MAX { factor = VOLUME_MAX / loudest; }
        clip.volume = clamp(clip.volume * factor);
        if let Some(list) = clip.keyframes.get_mut("volume").and_then(Value::as_array_mut) {
            for k in list.iter_mut() {
                if let Some(v) = k.get("value").and_then(Value::as_f64) { k["value"] = Value::from(clamp(v * factor)); }
            }
        }
        Ok(decibels(factor))
    }

    pub(crate) fn mixer_problems(&self) -> Vec<String> {
        let in_range = |v: f64, low: f64, high: f64| v.is_finite() && v >= low && v <= high;
        let mut out = vec![];
        if !in_range(self.master_volume, VOLUME_MIN, VOLUME_MAX) { out.push("master volume out of range".into()); }
        for track in &self.tracks {
            if !in_range(track.volume, VOLUME_MIN, VOLUME_MAX) { out.push(format!("volume out of range on {}", track.name)); }
            if !in_range(track.pan, -1.0, 1.0) { out.push(format!("pan out of range on {}", track.name)); }
        }
        out
    }
}
