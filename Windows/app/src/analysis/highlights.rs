//! "Find highlights" reading, as App/Sources/Engine/Analysis does it for Core/Sources/EditorCore/Highlights.swift: the
//! file's sound streamed through the core's `HighlightAudioAnalyzer` (shots, loudness, the voice's pitch), and its
//! picture through `HighlightVideoAccumulator` (motion, and new detail in the kill-feed corner), into one
//! `HighlightSignals`. Kept beside the project (`highlights-<media id>.json`) so new settings need no new reading;
//! scoring and picking are the core's and instant.

use super::frames::{for_each_frame, fraction, open_sound, open_video, FrameRequest, Picture};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use editor_core::highlights::{HighlightAudioAnalyzer, HighlightRegion, HighlightSignals, HighlightVideoAccumulator, HighlightVideoFeatures};
use editor_core::{Id, Time, TimeRange};
use std::path::{Path, PathBuf};

/// The frames' longer side in pixels: as scene detection reads them, so a scene signal already read serves too.
const READING_SIZE: u32 = super::scenes::READING_SIZE;

/// The region's grey pixels in a picture, and its width.
fn region_pixels(p: &Picture, region: HighlightRegion) -> (Vec<u8>, usize) {
    let (w, h) = (p.width as usize, p.height as usize);
    if p.rgba.len() < w * h * 4 { return (vec![], 0); }
    let (xs, ys) = region.pixel_bounds(w, h);
    let width = xs.len();
    let mut grey = Vec::with_capacity(width * ys.len());
    for y in ys {
        for x in xs.clone() {
            let px = &p.rgba[(y * w + x) * 4..];
            grey.push(((px[0] as u32 * 77 + px[1] as u32 * 150 + px[2] as u32 * 29) >> 8) as u8);
        }
    }
    (grey, width)
}

/// Reads a whole media file: its sound (and the voice's pitch), and its picture unless it has none (`video`).
/// The motion comes from a scene signal already read for the file when there is one and no region is watched.
#[allow(clippy::too_many_arguments)]
pub fn read_highlights(path: &Path, folder: &Path, media_id: Id, duration: Time, video: bool, region: Option<HighlightRegion>,
                       cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<HighlightSignals> {
    let mut signals = HighlightSignals::new(media_id, duration);
    let seconds = signals.seconds();
    // The sound: half the work (the picture the other half, when there is one).
    let share = if video { 0.5 } else { 1.0 };
    if let Ok(mut sound) = open_sound(path) {
        let (rate, channels) = (sound.rate().max(1), sound.channels().max(1));
        let mut analyzer = HighlightAudioAnalyzer::new(rate as f64, true);
        sound.seek(Time::ZERO)?;
        while let Some(chunk) = sound.next_chunk()? {
            cancel.check()?;
            let mono: Vec<f32> = chunk.samples.chunks_exact(channels).map(|f| f.iter().sum::<f32>() / channels as f32).collect();
            analyzer.add(&mono);
            progress(share * (chunk.start.as_seconds() / duration.as_seconds().max(0.001)).clamp(0.0, 1.0));
        }
        signals.audio = Some(analyzer.finish());
    }
    if video {
        let whole = TimeRange::new(Time::ZERO, duration);
        let scenes = super::scenes::load_signal(folder, media_id).filter(|s| s.covers(whole));
        signals.video = match (scenes, region) {
            (Some(scenes), None) => Some(HighlightVideoFeatures::from_scenes(&scenes, seconds)),
            _ => {
                let mut source = open_video(path, FrameRequest::analysis(READING_SIZE))?;
                let mut acc = HighlightVideoAccumulator::default();
                for_each_frame(source.as_mut(), whole, cancel, |frame| {
                    let histogram = super::scenes::histogram(&frame);
                    match region {
                        Some(r) => { let (grey, width) = region_pixels(&frame, r); acc.add(frame.time, &histogram, Some(&grey), width); }
                        None => acc.add(frame.time, &histogram, None, 0),
                    }
                    progress(share + (1.0 - share) * fraction(frame.time, whole));
                    Ok(true)
                })?;
                Some(acc.finish(Some(seconds)))
            }
        };
        signals.region = region;
    }
    if signals.audio.is_none() && signals.video.is_none() {
        return Err(AnalysisError::Unreadable("Neither the sound nor the picture of the file could be read.".into()));
    }
    Ok(signals)
}

/// Reads a file in the background.
pub fn find_highlights(path: PathBuf, folder: PathBuf, media_id: Id, duration: Time, video: bool, region: Option<HighlightRegion>) -> Job<HighlightSignals> {
    Job::spawn("highlights", move |cancel, progress| read_highlights(&path, &folder, media_id, duration, video, region, cancel, progress))
}

pub fn file_name(media_id: Id) -> String { format!("highlights-{}.json", media_id.to_string().to_uppercase()) }

/// The signals kept for a media file in `folder`, if any (readable, of a format this app knows, read with `region`).
pub fn load_signals(folder: &Path, media_id: Id, region: Option<HighlightRegion>) -> Option<HighlightSignals> {
    let text = std::fs::read_to_string(folder.join(file_name(media_id))).ok()?;
    let signals: HighlightSignals = serde_json::from_str(&text).ok()?;
    (signals.format <= HighlightSignals::CURRENT_FORMAT && signals.media_id == media_id && signals.region == region).then_some(signals)
}

/// Keeps the signals in `folder` (in place of older ones of the same media).
pub fn save_signals(folder: &Path, signals: &HighlightSignals) -> AnalysisResult<()> {
    let fail = |e: std::io::Error| AnalysisError::Failed(format!("The highlight analysis couldn't be saved: {e}"));
    std::fs::create_dir_all(folder).map_err(fail)?;
    let text = serde_json::to_string(signals).map_err(|e| AnalysisError::Failed(e.to_string()))?;
    let path = folder.join(file_name(signals.media_id));
    let temporary = path.with_extension("json.part");
    std::fs::write(&temporary, text).map_err(fail)?;
    std::fs::rename(&temporary, &path).map_err(fail)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_region_is_read_in_grey() {
        // 10 × 4, white in the top-right corner.
        let mut rgba = vec![0u8; 10 * 4 * 4];
        for y in 0..2 { for x in 7..10 { rgba[(y * 10 + x) * 4..][..3].copy_from_slice(&[255, 255, 255]); } }
        let picture = Picture { width: 10, height: 4, rgba, time: Time::ZERO, duration: Time::ZERO };
        let (grey, width) = region_pixels(&picture, HighlightRegion { x: 0.7, y: 0.0, width: 0.3, height: 0.5 });
        assert_eq!((width, grey.len()), (3, 6));
        assert!(grey.iter().all(|&g| g >= 254));
    }

    #[test]
    fn signals_are_kept_per_file_and_region() {
        let folder = std::env::temp_dir().join(format!("highlights-test-{}", Id::new()));
        let mut signals = HighlightSignals::new(Id::new(), Time::seconds(3.0));
        signals.region = Some(HighlightRegion::TOP_RIGHT_FEED);
        save_signals(&folder, &signals).unwrap();
        assert_eq!(load_signals(&folder, signals.media_id, Some(HighlightRegion::TOP_RIGHT_FEED)), Some(signals.clone()));
        assert_eq!(load_signals(&folder, signals.media_id, None), None, "read for another region");
        let _ = std::fs::remove_dir_all(folder);
    }
}
