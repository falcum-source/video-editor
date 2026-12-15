//! A file's sound read for the sound analyses (beats, sync by sound): one channel at
//! `AnalysisSignal::STANDARD_RATE`, as the iPad's `AnalysisAudio` reads it.

use super::frames::{open_sound, resample, SoundSource};
use super::job::{AnalysisResult, Cancel};
use editor_core::beats::AnalysisSignal;
use editor_core::{Time, TimeRange};
use std::path::Path;

/// The rate the sound analyses read at, in whole samples a second.
pub const RATE: u32 = AnalysisSignal::STANDARD_RATE as u32;

/// A stretch of a source's sound (all of it when None), its channels averaged, at `RATE`. Silence where the source
/// has none; `progress` gets 0…1 (of the stretch, or of `length` when reading all of an unknown length).
pub fn read_signal(source: &mut dyn SoundSource, range: Option<TimeRange>, length: Time, cancel: &Cancel,
                   progress: &mut dyn FnMut(f64)) -> AnalysisResult<AnalysisSignal> {
    let (rate, channels) = (source.rate().max(1), source.channels().max(1));
    let start = range.map_or(Time::ZERO, |r| r.start);
    let limit = range.map(|r| (r.duration.as_seconds() * rate as f64).floor().max(0.0) as usize);
    let expected = limit.unwrap_or_else(|| (length.as_seconds() * rate as f64).max(1.0) as usize);
    let mut mono: Vec<f32> = Vec::with_capacity(limit.unwrap_or(0));
    source.seek(start)?;
    while let Some(chunk) = source.next_chunk()? {
        cancel.check()?;
        let first = ((chunk.start - start).as_seconds() * rate as f64).round() as i64;
        if limit.is_some_and(|l| first >= l as i64) { break; }
        for (k, frame) in chunk.samples.chunks_exact(channels).enumerate() {
            let at = first + k as i64;
            if at < 0 { continue; }
            let at = at as usize;
            if limit.is_some_and(|l| at >= l) { break; }
            if at >= mono.len() { mono.resize(at + 1, 0.0); }
            mono[at] = frame.iter().sum::<f32>() / channels as f32;
        }
        progress((first.max(0) as f64 / expected.max(1) as f64).min(1.0));
    }
    if let Some(l) = limit { mono.resize(l, 0.0); }
    Ok(AnalysisSignal::new(RATE as f64, resample(&mono, rate, RATE)))
}

/// All of a file's sound (Media Foundation on Windows). `length`: the file's length, for the progress only.
pub fn read_file_signal(path: &Path, length: Time, cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<AnalysisSignal> {
    let mut source = open_sound(path)?;
    read_signal(source.as_mut(), None, length, cancel, progress)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::SoundChunk;
    use crate::analysis::reverse::tests::VecSound;

    #[test]
    fn stereo_is_averaged_and_brought_to_the_analysis_rate() {
        // 1 s of stereo at 22 050 Hz in two chunks: left 0.5, right −0.1.
        let half: Vec<f32> = (0..11_025).flat_map(|_| [0.5, -0.1]).collect();
        let mut sound = VecSound {
            rate: 22_050, channels: 2, next: 0,
            chunks: vec![SoundChunk { start: Time::ZERO, samples: half.clone() }, SoundChunk { start: Time::seconds(0.5), samples: half }],
        };
        let all = read_signal(&mut sound, None, Time::seconds(1.0), &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(all.sample_rate, 11_025.0);
        assert_eq!(all.samples.len(), 11_025);
        assert!(all.samples.iter().all(|v| (v - 0.2).abs() < 1e-6));
        let part = read_signal(&mut sound, Some(TimeRange::new(Time::seconds(0.5), Time::seconds(1.0))), Time::ZERO,
                               &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(part.samples.len(), 11_025);
        // Past the sound's end: silence.
        assert!(part.samples[..5_512].iter().all(|v| (v - 0.2).abs() < 1e-6));
        assert!(part.samples[5_513..].iter().all(|&v| v == 0.0));
        let cancel = Cancel::new();
        cancel.cancel();
        assert!(read_signal(&mut sound, None, Time::ZERO, &cancel, &mut |_| {}).is_err());
    }
}
