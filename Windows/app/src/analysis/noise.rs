//! Noise reduction learned from a clip, as the iPad's "Learn noise": the clip's sound read at the file's own rate,
//! the quietest tenth of it taken as what the background noise sounds like (`NoiseProfile::learn`), and kept on the
//! clip's noise reduction effect (made when it has none), so the denoiser takes out exactly that noise.

use super::frames::{open_sound, SoundSource};
use super::job::{AnalysisResult, Cancel, Job};
use crate::media::audio_fx::repair::NoiseProfile;
use editor_core::edits::{EditError, EditResult};
use editor_core::{Id, Project, Time, TimeRange};
use serde_json::{json, Value};
use std::path::PathBuf;

/// A stretch of a source's sound, its channels averaged, at the source's own rate.
pub fn read_mono(source: &mut dyn SoundSource, range: TimeRange, cancel: &Cancel, progress: &mut dyn FnMut(f64))
                 -> AnalysisResult<(f64, Vec<f32>)> {
    let (rate, channels) = (source.rate().max(1), source.channels().max(1));
    let want = (range.duration.as_seconds() * rate as f64).floor().max(0.0) as usize;
    let mut mono = vec![0f32; want];
    source.seek(range.start)?;
    while let Some(chunk) = source.next_chunk()? {
        cancel.check()?;
        let first = ((chunk.start - range.start).as_seconds() * rate as f64).round() as i64;
        if first >= want as i64 { break; }
        for (k, frame) in chunk.samples.chunks_exact(channels).enumerate() {
            let at = first + k as i64;
            if at < 0 { continue; }
            if at >= want as i64 { break; }
            mono[at as usize] = frame.iter().sum::<f32>() / channels as f32;
        }
        progress((first.max(0) as f64 / want.max(1) as f64).min(1.0));
    }
    Ok((rate as f64, mono))
}

/// The noise of a stretch of a file (the part a clip plays), read in the background. None when there is no sound
/// to learn from (silence, too short).
pub fn learn_noise(path: PathBuf, range: TimeRange) -> Job<Option<NoiseProfile>> {
    Job::spawn("learn noise", move |cancel, progress| {
        let mut source = open_sound(&path)?;
        let (rate, samples) = read_mono(source.as_mut(), range, cancel, &mut |f| progress(0.9 * f))?;
        Ok(NoiseProfile::learn(&samples, rate, None))
    })
}

/// A profile as the project keeps it on a noise reduction effect.
pub fn profile_json(p: &NoiseProfile) -> Value {
    json!({ "sampleRate": p.sample_rate, "frameSize": p.frame_size, "power": p.power })
}

/// Puts the learned noise on the clip's noise reduction (the first one; a new one at the usual strength when it has
/// none). `OutOfRange` for a profile with nothing in it.
pub fn set_learned_noise(project: &mut Project, clip_id: Id, profile: &NoiseProfile) -> EditResult<()> {
    if !profile.is_sound() { return Err(EditError::OutOfRange); }
    let value = profile_json(profile);
    let (t, c) = project.locate(clip_id).ok_or(EditError::NoSuchClip)?;
    if project.tracks[t].locked { return Err(EditError::TrackLocked); }
    let clip = &mut project.tracks[t].clips[c];
    match clip.audio_effects.iter_mut().find(|e| e.get("kind").and_then(Value::as_str) == Some("denoise")) {
        Some(effect) => { effect["noiseProfile"] = value; }
        None => clip.audio_effects.push(json!({
            "id": Id::new(), "kind": "denoise", "enabled": true,
            "parameters": { "amount": { "value": 0.6, "keyframes": [] } },
            "noiseProfile": value,
        })),
    }
    Ok(())
}

/// The part of its file a clip plays.
pub fn clip_range(project: &Project, clip_id: Id) -> Option<TimeRange> {
    let clip = project.clip(clip_id)?;
    let range = clip.source_range();
    (range.duration > Time::ZERO).then_some(range)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::SoundChunk;
    use crate::analysis::reverse::tests::VecSound;
    use crate::media::audio_fx::AudioEffect;
    use editor_core::edits::PlaceMode;
    use editor_core::{MediaItem, MediaKind};

    #[test]
    fn noise_is_learned_and_kept_on_the_clip() {
        // A quiet hiss with a loud tone in the middle second.
        let rate = 48_000u32;
        let mut x = 1u32;
        let samples: Vec<f32> = (0..rate as usize * 3).map(|i| {
            x = x.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            let hiss = ((x >> 16) as f32 / 32_768.0 - 1.0) * 0.01;
            let t = i as f32 / rate as f32;
            hiss + if (1.0..2.0).contains(&t) { 0.5 * (t * 440.0 * std::f32::consts::TAU).sin() } else { 0.0 }
        }).collect();
        let mut sound = VecSound { rate, channels: 1, next: 0, chunks: vec![SoundChunk { start: Time::ZERO, samples }] };
        let (r, mono) = read_mono(&mut sound, TimeRange::new(Time::ZERO, Time::seconds(3.0)), &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!((r, mono.len()), (48_000.0, 144_000));
        let profile = NoiseProfile::learn(&mono, r, None).unwrap();
        assert!(profile.is_sound());

        let mut p = Project::new("Noise");
        let item = MediaItem { id: Id::new(), name: "v".into(), kind: MediaKind::Audio, file_name: "v.wav".into(),
            duration: Time::seconds(3.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        let id = item.id;
        p.media.push(item);
        let a1 = p.tracks[1].id;
        let clip = p.insert(id, a1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        assert_eq!(clip_range(&p, clip.id), Some(TimeRange::new(Time::ZERO, Time::seconds(3.0))));
        set_learned_noise(&mut p, clip.id, &profile).unwrap();
        let effects = AudioEffect::of_clip(p.clip(clip.id).unwrap());
        assert_eq!(effects.len(), 1);
        assert_eq!(effects[0].noise_profile.as_ref(), Some(&profile));
        // Again: the same effect gets the new profile, no second one.
        set_learned_noise(&mut p, clip.id, &profile).unwrap();
        assert_eq!(p.clip(clip.id).unwrap().audio_effects.len(), 1);
        let empty = NoiseProfile { sample_rate: 0.0, frame_size: 0, power: vec![] };
        assert_eq!(set_learned_noise(&mut p, clip.id, &empty), Err(EditError::OutOfRange));
    }
}
