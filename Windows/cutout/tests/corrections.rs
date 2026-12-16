//! Correcting the subject on a later frame: the job starts the subject afresh at each correction and follows it
//! on from there, and only the frames made again replace the saved ones (the earlier, good frames are kept).

use cutout::backend::{BackendError, CancelToken, Prompt, Segmentation, SegmentationBackend, Tracker};
use cutout::dmat::{self, DmatFile, FrameFlags};
use cutout::fixture::{Fixture, FixtureSource};
use cutout::job::{self, JobKey, JobRequest, Propagation, Stop};
use cutout::{Matte, Precision, RgbaImage};
use editor_core::{FrameRate, Id, Time};
use std::sync::Arc;

/// Every frame's matte is one flat value: the x of the first point of the prompt its tracker started from, so a
/// frame tells which prompt it was followed from.
struct FromPrompt { width: u32, height: u32 }

struct Follow { value: f32, width: u32, height: u32 }

fn flat(width: u32, height: u32, value: f32) -> Segmentation {
    Segmentation { matte: Matte::from_coverage(width, height, Precision::Bits8, &vec![value; (width * height) as usize]), confidence: 1.0 }
}

impl Tracker for Follow {
    fn next(&mut self, _: &RgbaImage, _: Time, _: &CancelToken) -> Result<Segmentation, BackendError> {
        Ok(flat(self.width, self.height, self.value))
    }
}

impl SegmentationBackend for FromPrompt {
    fn name(&self) -> &str { "From prompt" }
    fn version(&self) -> &str { "1" }
    fn extracts_subjects(&self) -> bool { true }
    fn start(&self, _: &RgbaImage, _: Time, prompt: &Prompt, _: bool, _: &CancelToken) -> Result<(Box<dyn Tracker>, Segmentation), BackendError> {
        let value = prompt.include.first().map_or(0.0, |p| p.0);
        Ok((Box::new(Follow { value, width: self.width, height: self.height }), flat(self.width, self.height, value)))
    }
}

fn prompt(x: f32) -> Prompt { Prompt { include: vec![(x, 0.5)], ..Default::default() } }

fn request(f: &Fixture, start: usize, first_prompt: Prompt, corrections: Vec<(usize, Prompt)>, propagation: Propagation) -> JobRequest {
    JobRequest {
        key: JobKey { media_id: Id::new(), source_revision: "r".into(), correction_revision: 1 },
        start, prompt: first_prompt, corrections, propagation, first: 0, last: f.times.len() - 1,
        precision: Precision::Bits8, unsure_confidence: 0.5, stop_confidence: 0.05, stop_at_scene_cut: false, memory_cap: 64 << 20,
    }
}

/// Each frame's flat value (0…255) after saving and reading back.
fn values(frames: &[dmat::EncodedFrame], f: &Fixture) -> Vec<u8> {
    let bytes = dmat::write(f.width, f.height, Precision::Bits8, frames).unwrap();
    let file = DmatFile::parse(bytes).unwrap();
    (0..file.entries.len()).map(|i| (file.frame(i).unwrap().values[0] / 257) as u8).collect()
}

#[test]
fn a_correction_starts_the_subject_afresh_from_its_frame() {
    let f = Fixture::constant(16, 8, FrameRate::FPS30, 10);
    let backend = Arc::new(FromPrompt { width: 16, height: 8 });
    // The first pick on frame 0, corrections on frames 4 and 7.
    let r = request(&f, 0, prompt(0.2), vec![(4, prompt(0.6)), (7, prompt(1.0))], Propagation::Forward);
    let result = job::start(backend, Box::new(FixtureSource(f.clone())), r).wait();
    assert_eq!(result.stop, Stop::Done);
    assert_eq!(values(&result.frames, &f), vec![51, 51, 51, 51, 153, 153, 153, 255, 255, 255]);
    let corrected: Vec<bool> = result.frames.iter().map(|x| x.entry.flags.has(FrameFlags::CORRECTED)).collect();
    assert_eq!(corrected, vec![false, false, false, false, true, false, false, true, false, false]);
}

#[test]
fn a_correction_keeps_the_earlier_frames() {
    let f = Fixture::constant(16, 8, FrameRate::FPS30, 10);
    let backend = Arc::new(FromPrompt { width: 16, height: 8 });
    let first = job::start(backend.clone(), Box::new(FixtureSource(f.clone())), request(&f, 0, prompt(0.2), vec![], Propagation::Forward)).wait();
    // Read back as saved, as a correction does.
    let file = DmatFile::parse(dmat::write(f.width, f.height, Precision::Bits8, &first.frames).unwrap()).unwrap();
    let kept: Vec<_> = (0..file.entries.len()).map(|i| file.encoded(i).unwrap()).collect();
    assert_eq!(kept, first.frames);
    // Corrected on frame 6, followed on from there only.
    let again = job::start(backend, Box::new(FixtureSource(f.clone())),
                           request(&f, 6, prompt(0.6), vec![(6, prompt(0.6))], Propagation::Forward)).wait();
    assert_eq!(again.frames.len(), 4);
    let merged = job::merge(kept, again.frames);
    assert_eq!(values(&merged, &f), vec![51, 51, 51, 51, 51, 51, 153, 153, 153, 153]);
    assert!(merged[6].entry.flags.has(FrameFlags::CORRECTED));
    // Nothing made: nothing changes.
    assert_eq!(job::merge(merged.clone(), vec![]), merged);
}
