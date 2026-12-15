//! "Detect beats" for a media file's sound, as `detectBeats` in App/Sources/Engine/EditorModel+AudioAnalysis.swift:
//! the sound read at the analysis rate (`sound_signal`), the beats found by the core (editor_core::beats). Keep the
//! grid with `Project::set_beat_grid` (one undo step); markers, cut to the beat and split at beats are core edits.

use super::frames::SoundSource;
use super::job::{AnalysisResult, Cancel, Job};
use super::sound_signal::{read_file_signal, read_signal};
use editor_core::beats::{self, BeatGrid, BeatSettings};
use editor_core::Time;
use std::path::PathBuf;

/// Below this the tempo is a guess (speech, noise, free-time music): no grid is kept.
pub const MINIMUM_CONFIDENCE: f64 = 0.05;

/// The beats in a source's sound; None when no steady beat was found.
pub fn detect_in(source: &mut dyn SoundSource, length: Time, settings: &BeatSettings, cancel: &Cancel,
                 progress: &mut dyn FnMut(f64)) -> AnalysisResult<Option<BeatGrid>> {
    let signal = read_signal(source, None, length, cancel, &mut |f| progress(0.8 * f))?;
    cancel.check()?;
    Ok(beats::analyze(&signal, settings).filter(|g| g.confidence >= MINIMUM_CONFIDENCE))
}

/// The beats in a file's sound, read in the background. `length`: the file's length (for the progress).
pub fn detect_beats(path: PathBuf, length: Time, settings: BeatSettings) -> Job<Option<BeatGrid>> {
    Job::spawn("beats", move |cancel, progress| {
        let signal = read_file_signal(&path, length, cancel, &mut |f| progress(0.8 * f))?;
        cancel.check()?;
        Ok(beats::analyze(&signal, &settings).filter(|g| g.confidence >= MINIMUM_CONFIDENCE))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::SoundChunk;
    use crate::analysis::reverse::tests::VecSound;

    #[test]
    fn finds_the_beat_of_clicks_and_none_in_silence() {
        // Clicks at 120 BPM, 8 s, mono at 44.1 kHz.
        let rate = 44_100;
        let mut x = vec![0f32; 8 * rate];
        let mut t = 0;
        while t < x.len() {
            for i in 0..400.min(x.len() - t) { x[t + i] = (-(i as f32) / 60.0).exp() * if i % 2 == 0 { 0.8 } else { -0.8 }; }
            t += rate / 2;
        }
        let mut sound = VecSound { rate: rate as u32, channels: 1, next: 0, chunks: vec![SoundChunk { start: Time::ZERO, samples: x }] };
        let grid = detect_in(&mut sound, Time::seconds(8.0), &BeatSettings::default(), &Cancel::new(), &mut |_| {}).unwrap().unwrap();
        assert!((grid.bpm - 120.0).abs() < 1.0, "{}", grid.bpm);
        assert!(grid.beats.len() >= 12);
        let mut quiet = VecSound { rate: 44_100, channels: 1, next: 0, chunks: vec![SoundChunk { start: Time::ZERO, samples: vec![0.0; 44_100 * 4] }] };
        assert_eq!(detect_in(&mut quiet, Time::seconds(4.0), &BeatSettings::default(), &Cancel::new(), &mut |_| {}), Ok(None));
    }
}
