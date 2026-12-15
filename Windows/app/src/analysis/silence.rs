//! Silence removal on the timeline, as in App/Sources/Engine/EditorModel+AudioAnalysis.swift: the level comes from
//! the media's waveforms (`media::waveform`), the silences from the core (editor_core::silence). Show what
//! `find_silences` gives as a preview, then cut with `Project::remove_silences` (one undo step).

use crate::media::waveform::Waveform;
use editor_core::silence::SilenceSettings;
use editor_core::{Id, Project, TimeRange};
use std::collections::HashMap;
use std::sync::Arc;

/// The loudest sample (0…1) of a waveform in a stretch of its file's time, from its finest level (as `peak(in:)` in
/// Core/Sources/EditorCore/Ducking.swift).
pub fn waveform_peak(w: &Waveform, range: TimeRange) -> f32 {
    let Some(level) = w.levels.first() else { return 0.0 };
    if w.sample_rate <= 0.0 || level.high.is_empty() || range.duration.0 <= 0 { return 0.0; }
    let per = level.samples_per_peak.max(1) as f64;
    let a = (range.start.as_seconds() * w.sample_rate / per).floor().max(0.0) as usize;
    let b = level.high.len().min(((range.end().as_seconds() * w.sample_rate / per).ceil().max(0.0) as usize).max(a + 1));
    if a >= b { return 0.0; }
    let mut loudest = 0i32;
    for i in a..b { loudest = loudest.max((level.low[i] as i32).abs()).max((level.high[i] as i32).abs()); }
    loudest as f32 / 127.0
}

/// The silences on the timeline (inside `within` when given; only `tracks` counted when given). `waveforms`: the
/// media's waveforms by media id; a file without one counts as silent.
pub fn find_silences(project: &Project, waveforms: &HashMap<Id, Arc<Waveform>>, settings: &SilenceSettings,
                     tracks: Option<&[Id]>, within: Option<TimeRange>) -> Vec<TimeRange> {
    let peak = |id: Id, r: TimeRange| waveforms.get(&id).map(|w| waveform_peak(w, r));
    project.find_silences(&peak, settings, tracks, within)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::waveform::WaveformLevel;
    use editor_core::edits::PlaceMode;
    use editor_core::{FrameRate, MediaItem, MediaKind, Time};

    fn wave(seconds: f64, silent: (f64, f64)) -> Waveform {
        let rate = 8_000.0;
        let n = (seconds * rate) as usize / 40;
        let loud = |i: usize| { let t = (i * 40) as f64 / rate; !(t >= silent.0 && t < silent.1) };
        let low = (0..n).map(|i| if loud(i) { -64 } else { 0 }).collect();
        let high = (0..n).map(|i| if loud(i) { 64 } else { 0 }).collect();
        Waveform { sample_rate: rate, sample_count: (seconds * rate) as u64, levels: vec![WaveformLevel { samples_per_peak: 40, low, high }] }
    }

    #[test]
    fn a_quiet_stretch_is_found_and_cut_with_its_linked_sound() {
        let mut p = Project::new("Test");
        let video = MediaItem {
            id: Id::new(), name: "clip".into(), kind: MediaKind::Video, file_name: "clip.mov".into(), duration: Time::seconds(10.0),
            width: 1920, height: 1080, frame_rate: Some(FrameRate::FPS30), has_audio: true, extra: Default::default(),
        };
        let id = video.id;
        p.media.push(video);
        let v1 = p.tracks[0].id;
        p.insert(id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        let waves: HashMap<Id, Arc<Waveform>> = [(id, Arc::new(wave(10.0, (3.0, 6.0))))].into_iter().collect();
        assert!((waveform_peak(&waves[&id], TimeRange::new(Time::ZERO, Time::seconds(0.01))) - 64.0 / 127.0).abs() < 1e-6);
        let found = find_silences(&p, &waves, &SilenceSettings::default(), None, None);
        assert_eq!(found.len(), 1);
        assert!((found[0].start.as_seconds() - 3.1).abs() < 0.05);
        assert!((found[0].end().as_seconds() - 5.9).abs() < 0.05);
        p.remove_silences(&found, None).unwrap();
        assert_eq!(p.tracks[0].clips.len(), 2);
        assert_eq!(p.tracks[1].clips.len(), 2);
        assert!(p.problems().is_empty());
        // Nothing known about the file: it counts as silent all through.
        assert_eq!(find_silences(&p, &HashMap::new(), &SilenceSettings::default(), None, None).len(), 1);
    }
}
