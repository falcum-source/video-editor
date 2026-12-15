//! Lining recordings up by their sound, as in App/Sources/Engine/EditorModel+AudioAnalysis.swift (`findSync`) and
//! EditorModel+Nesting.swift (multicam by sound): each file's sound read at the analysis rate (`sound_signal`), the
//! offsets found by the core (editor_core::audio_sync). Apply with `Project::sync_clips` (clips) or
//! `Project::create_multicam` with `multicam_sync` (a multicam sequence), each one undo step.

use super::job::{AnalysisResult, Cancel, Job};
use super::sound_signal::read_file_signal;
use editor_core::audio_sync::{self, AudioSyncResult};
use editor_core::beats::AnalysisSignal;
use editor_core::{Id, MulticamSync, Time};
use std::path::PathBuf;

/// A recording to line up: its file and length (the length only for the progress).
#[derive(Clone, Debug, PartialEq)]
pub struct Recording {
    pub path: PathBuf,
    pub length: Time,
}

/// Each signal against the first (the first: zero, sure). `max_lag`: the furthest apart they can be (None: any).
pub fn offsets_of(signals: &[AnalysisSignal], max_lag: Option<Time>) -> Vec<Option<AudioSyncResult>> {
    audio_sync::offsets(signals, max_lag)
}

/// Reads every recording and finds where each starts in the first one's time, in the background. A recording
/// whose sound couldn't be lined up gives None.
pub fn find_offsets(recordings: Vec<Recording>, max_lag: Option<Time>) -> Job<Vec<Option<AudioSyncResult>>> {
    Job::spawn("sync by sound", move |cancel: &Cancel, progress| {
        let signals = read_all(&recordings, cancel, progress)?;
        cancel.check()?;
        Ok(offsets_of(&signals, max_lag))
    })
}

/// Where each other clip's file starts in the reference clip's file, for `Project::sync_clips`: `reference` and
/// `others` are the files of the clips' sound (a video's own sound, or its linked sound clip's file, which shares
/// its timing). Matches less sure than `minimum_confidence` are left out, as on the iPad (see
/// `AudioSyncResult::TRUSTWORTHY`).
pub fn find_clip_offsets(reference: Recording, others: Vec<(Id, Recording)>, max_lag: Option<Time>,
                         minimum_confidence: f64) -> Job<Vec<(Id, AudioSyncResult)>> {
    Job::spawn("sync clips by sound", move |cancel: &Cancel, progress| {
        let mut all = vec![reference];
        all.extend(others.iter().map(|o| o.1.clone()));
        let signals = read_all(&all, cancel, progress)?;
        let results = offsets_of(&signals, max_lag);
        Ok(others
            .iter()
            .zip(results.into_iter().skip(1))
            .filter_map(|((id, _), r)| r.filter(|r| r.confidence >= minimum_confidence).map(|r| (*id, r)))
            .collect())
    })
}

/// The multicam lining-up for offsets found from the files' sound (`MulticamSync.offsets` on the iPad: the
/// timecode rule given those times). None when any of them couldn't be found.
pub fn multicam_sync(results: &[Option<AudioSyncResult>]) -> Option<MulticamSync> {
    let times: Option<Vec<Time>> = results.iter().map(|r| r.map(|r| r.offset)).collect();
    times.filter(|t| t.len() > 1).map(MulticamSync::Timecode)
}

/// The offsets as `Project::sync_clips` takes them.
pub fn clip_offsets(found: &[(Id, AudioSyncResult)]) -> Vec<(Id, Time)> { found.iter().map(|(id, r)| (*id, r.offset)).collect() }

fn read_all(recordings: &[Recording], cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<AnalysisSignal>> {
    let parts = recordings.len().max(1) as f64;
    recordings
        .iter()
        .enumerate()
        .map(|(i, r)| read_file_signal(&r.path, r.length, cancel, &mut |f| progress((i as f64 + f) / parts)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::Project;

    #[test]
    fn multicam_from_found_offsets() {
        let sure = |s: f64| Some(AudioSyncResult { offset: Time::seconds(s), confidence: 0.9, correlation: 0.8 });
        assert_eq!(multicam_sync(&[sure(0.0), None]), None);
        assert_eq!(multicam_sync(&[sure(0.0)]), None);
        let sync = multicam_sync(&[sure(0.0), sure(-2.0)]).unwrap();
        assert_eq!(sync, MulticamSync::Timecode(vec![Time::ZERO, Time::seconds(-2.0)]));
        // Two copies of the same sound, the second starting 1.5 s later.
        // Noise whose loudness changes every 0.1–0.3 s at random, like a room or speech.
        let mut x = 1u64;
        let mut next = move || {
            x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (x >> 40) as f32 / (1u64 << 24) as f32
        };
        let mut source: Vec<f32> = vec![];
        while source.len() < 11_025 * 12 {
            let (length, level) = (1_100 + (next() * 2_200.0) as usize, 0.02 + 0.8 * next());
            for _ in 0..length { source.push(level * (next() - 0.5)); }
        }
        let a = AnalysisSignal::new(11_025.0, source[..11_025 * 10].to_vec());
        let b = AnalysisSignal::new(11_025.0, source[(11_025.0 * 1.5) as usize..].to_vec());
        let found = offsets_of(&[a, b], None);
        assert!((found[1].unwrap().offset.as_seconds() - 1.5).abs() < 0.001);
        let mut p = Project::new("Test");
        assert!(p.create_multicam(&[], &multicam_sync(&found).unwrap(), None).is_err());
        assert_eq!(clip_offsets(&[(Id::new(), found[1].unwrap())])[0].1, found[1].unwrap().offset);
    }
}
