//! Scene edit detection on a video file, as App/Sources/Engine/Analysis/SceneAnalysis.swift: every frame read very
//! small, its colours counted into a histogram, the histograms made into a `SceneSignal` by the core (which then
//! finds the cuts for any sensitivity without reading again). Signals are kept per media file in the project's
//! analysis folder (`scenes-<media id>.json`, as the iPad names them).

use super::frames::{for_each_frame, fraction, open_video, FrameRequest, FrameSource, Picture};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use editor_core::scenes::{SceneSignal, SceneSignalBuilder};
use editor_core::{Id, Time, TimeRange};
use std::path::{Path, PathBuf};

/// The frames' longer side in pixels: enough to tell shots apart, cheap to count.
pub const READING_SIZE: u32 = 64;

/// A frame's colours: for each quarter of the picture (so two shots with the same colours in different places still
/// differ), how many pixels fall in each of 4 × 4 × 4 colour boxes. 256 counts; empty when the picture is damaged.
pub fn histogram(p: &Picture) -> Vec<f32> {
    let (w, h) = (p.width as usize, p.height as usize);
    if p.rgba.len() < w * h * 4 { return vec![]; }
    let mut bins = vec![0f32; 256];
    for y in 0..h {
        let half = if y < h / 2 { 0 } else { 128 };
        for x in 0..w {
            let px = &p.rgba[(y * w + x) * 4..];
            let colour = (px[0] as usize >> 6) * 16 + (px[1] as usize >> 6) * 4 + (px[2] as usize >> 6);
            bins[half + if x < w / 2 { 0 } else { 64 } + colour] += 1.0;
        }
    }
    bins
}

/// Every frame of a stretch of a source, made into a scene signal.
pub fn read_scenes(source: &mut dyn FrameSource, media_id: Id, range: TimeRange, cancel: &Cancel,
                   progress: &mut dyn FnMut(f64)) -> AnalysisResult<SceneSignal> {
    let window = Time::seconds(SceneSignalBuilder::STANDARD_FLASH_WINDOW);
    let mut builder = SceneSignalBuilder::new(media_id, range, window);
    for_each_frame(source, range, cancel, |frame| {
        builder.add(frame.time, &histogram(&frame));
        progress(fraction(frame.time, range));
        Ok(true)
    })?;
    Ok(builder.finish())
}

/// Reads a stretch of a video file in the background (all of it: `TimeRange::new(0, its length)`).
pub fn detect_scenes(path: PathBuf, media_id: Id, range: TimeRange) -> Job<SceneSignal> {
    Job::spawn("scenes", move |cancel, progress| {
        let mut source = open_video(&path, FrameRequest::analysis(READING_SIZE))?;
        read_scenes(source.as_mut(), media_id, range, cancel, progress)
    })
}

pub fn file_name(media_id: Id) -> String { format!("scenes-{}.json", media_id.to_string().to_uppercase()) }

/// The signal kept for a media file in `folder`, if any (and readable, and of a format this app knows).
pub fn load_signal(folder: &Path, media_id: Id) -> Option<SceneSignal> {
    let text = std::fs::read_to_string(folder.join(file_name(media_id))).ok()?;
    let signal: SceneSignal = serde_json::from_str(&text).ok()?;
    (signal.format <= SceneSignal::CURRENT_FORMAT && signal.media_id == media_id).then_some(signal)
}

/// Keeps a signal in `folder` (in place of an older one of the same media).
pub fn save_signal(folder: &Path, signal: &SceneSignal) -> AnalysisResult<()> {
    let fail = |e: std::io::Error| AnalysisError::Failed(format!("The scene analysis couldn't be saved: {e}"));
    std::fs::create_dir_all(folder).map_err(fail)?;
    let text = serde_json::to_string(signal).map_err(|e| AnalysisError::Failed(e.to_string()))?;
    let path = folder.join(file_name(signal.media_id));
    let temporary = path.with_extension("json.part");
    std::fs::write(&temporary, text).map_err(fail)?;
    std::fs::rename(&temporary, &path).map_err(fail)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::VecSource;
    use editor_core::scenes::SceneDetectionSettings;

    fn frame(i: i64, rgb: [u8; 3]) -> Picture {
        let rgba = (0..16 * 9).flat_map(|_| [rgb[0], rgb[1], rgb[2], 255]).collect();
        let len = Time(Time::PER_SECOND / 30);
        Picture { width: 16, height: 9, rgba, time: Time(len.0 * i), duration: len }
    }

    #[test]
    fn histogram_counts_colour_boxes_per_quarter() {
        let h = histogram(&frame(0, [255, 0, 0]));
        assert_eq!(h.len(), 256);
        assert_eq!(h.iter().sum::<f32>(), 144.0);
        // Red is box 3 × 16 in every quarter: 8 × 4 pixels top left.
        assert_eq!(h[48], 32.0);
        assert_eq!(h[64 + 48], 32.0);
        assert!(histogram(&Picture { width: 4, height: 4, rgba: vec![], time: Time::ZERO, duration: Time::ZERO }).is_empty());
    }

    #[test]
    fn finds_the_cut_between_two_shots_and_keeps_the_signal() {
        let frames: Vec<Picture> = (0..120).map(|i| frame(i, if i < 70 { [200, 30, 30] } else { [20, 40, 220] })).collect();
        let len = frames[0].duration;
        let mut source = VecSource::new(frames);
        let media = Id::new();
        let range = TimeRange::new(Time::ZERO, Time(len.0 * 120));
        let signal = read_scenes(&mut source, media, range, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(signal.count(), 120);
        let cuts = signal.cuts(&SceneDetectionSettings::default(), None);
        assert_eq!(cuts.iter().map(|c| c.time).collect::<Vec<_>>(), vec![Time(len.0 * 70)]);
        let folder = std::env::temp_dir().join(format!("scenes-test-{}", Id::new()));
        save_signal(&folder, &signal).unwrap();
        assert_eq!(load_signal(&folder, media), Some(signal));
        assert_eq!(load_signal(&folder, Id::new()), None);
        let _ = std::fs::remove_dir_all(folder);
    }
}
