//! Auto reframe, as in Core/Sources/EditorCore/Reframe.swift: a wide clip in a tall project (16:9 into 9:16 for
//! TikTok and Shorts) filled to the frame and moved so the subject stays in it. The app finds the subject per frame
//! and gives it here as a `TrackedPath` (only the boxes' centres count) in the clip's media time.

use crate::edits::{EditError, EditResult};
use crate::keyframes::Keyframe;
use crate::model::*;
use crate::tracking::{KeyframeReducer, TrackedPath, TRACK_TOLERANCE};

/// How long the reframing's smoothing reaches (seconds, one standard deviation) at a smoothness 0 … 100.
pub fn reframe_smoothing(smoothness: f64) -> f64 {
    let s = if smoothness.is_finite() { smoothness.clamp(0.0, 100.0) } else { 50.0 };
    0.15 + s / 100.0 * 1.35
}

impl Project {
    /// The position that puts a point of the clip's picture (from its centre, in picture widths and heights) in
    /// the middle of the frame, kept so the picture still covers the frame (its fit, its plain scale, no turn).
    pub fn centring_position(&self, clip: &Clip, picture_x: f64, picture_y: f64) -> (f64, f64) {
        let (pw, ph) = self.picture_size(clip);
        let base = self.fit_scale(clip);
        let scale = clip.transform.scale;
        // The picture's size in frame widths and heights.
        let w = pw * base.0 * scale / self.settings.width as f64;
        let h = ph * base.1 * scale / self.settings.height as f64;
        let (reach_x, reach_y) = (((w - 1.0) / 2.0).max(0.0), ((h - 1.0) / 2.0).max(0.0));
        ((-picture_x * w).max(-reach_x).min(reach_x), (-picture_y * h).max(-reach_y).min(reach_y))
    }

    /// Fills the frame with the clip and keyframes its position so the subject stays in the middle as far as the
    /// picture allows, smoothed by `smoothness` (0 follows every move … 100 calmest). Its position keyframes (and a
    /// motion path) are replaced; its scale and turn are left as they are. No subject at all: the picture is
    /// centred. One edit. Without a zoom (`auto_reframe_zoomed` with one).
    pub fn auto_reframe(&mut self, clip_id: Id, subject: &TrackedPath, smoothness: f64) -> EditResult<()> {
        self.auto_reframe_zoomed(clip_id, subject, smoothness, None)
    }

    /// `auto_reframe` with a `zoom`: the share of the frame's height the subject should fill (0.2 … 0.9). The
    /// picture is then also scaled, never below filling the frame and at most 4×, from the subject's (smoothed)
    /// size, and its scale keyframes replaced; the position follows at each moment's scale. None keeps the scale.
    pub fn auto_reframe_zoomed(&mut self, clip_id: Id, subject: &TrackedPath, smoothness: f64, zoom: Option<f64>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let mut clip = self.tracks[t].clips[c].clone();
        clip.transform.fit = FitMode::Fill;
        let mut keys = clip.clip_keyframes();
        keys.x.clear();
        keys.y.clear();
        keys.motion_path = None;   // the subject's own path, not a curve through it
        let range = clip.source_range();
        let path = subject.clipped(range.start, range.end()).smoothed(reframe_smoothing(smoothness));
        let share = zoom.filter(|z| z.is_finite()).map(|z| z.clamp(0.2, 0.9));
        if share.is_some() { keys.scale.clear(); }
        if path.is_empty() {
            clip.transform.x = 0.0;
            clip.transform.y = 0.0;
            if share.is_some() { clip.transform.scale = 1.0; }
        } else {
            // The picture's height in frame heights at its plain fill.
            let tall = self.picture_size(&clip).1 * self.fit_scale(&clip).1 / self.settings.height as f64;
            let scales: Vec<f64> = path.samples().iter().map(|sample| match share {
                None => clip.transform.scale,
                Some(share) => (share / (sample.b.height * tall).max(1e-6)).clamp(1.0, 4.0),
            }).collect();
            let places: Vec<_> = path.samples().iter().zip(&scales).map(|(s, &scale)| {
                let mut scaled = clip.clone();
                scaled.transform.scale = scale;
                (s.time, self.centring_position(&scaled, s.b.center_x, s.b.center_y))
            }).collect();
            let xs = KeyframeReducer::reduce(&places.iter().map(|p| (p.0, p.1 .0)).collect::<Vec<_>>(), TRACK_TOLERANCE * 2.0);
            let ys = KeyframeReducer::reduce(&places.iter().map(|p| (p.0, p.1 .1)).collect::<Vec<_>>(), TRACK_TOLERANCE * 2.0);
            // A subject that stays put needs no animation.
            let settle = |keys: Vec<Keyframe>| -> (f64, Vec<Keyframe>) {
                let lo = keys.iter().map(|k| k.value).fold(f64::INFINITY, f64::min);
                let hi = keys.iter().map(|k| k.value).fold(f64::NEG_INFINITY, f64::max);
                if !keys.is_empty() && hi - lo <= TRACK_TOLERANCE * 2.0 { return ((lo + hi) / 2.0, vec![]); }
                (keys.first().map_or(0.0, |k| k.value), keys)
            };
            let (x, y) = (settle(xs), settle(ys));
            clip.transform.x = x.0;
            keys.x = x.1;
            clip.transform.y = y.0;
            keys.y = y.1;
            if share.is_some() {
                let points: Vec<_> = path.samples().iter().zip(&scales).map(|(s, &v)| (s.time, v)).collect();
                let zoomed = settle(KeyframeReducer::reduce(&points, TRACK_TOLERANCE * 2.0));
                clip.transform.scale = zoomed.0;
                keys.scale = zoomed.1;
            }
        }
        clip.set_clip_keyframes(&keys);
        self.tracks[t].clips[c] = clip;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edits::PlaceMode;
    use crate::keyframes::ClipProperty;
    use crate::time::Time;
    use crate::tracking::{PictureBox, TrackSample};

    fn frame_time(i: i64) -> Time { Time(Time::PER_SECOND / 30 * i) }

    // TrackingTests.testAutoReframeIntoATallFrame.
    #[test]
    fn auto_reframe_into_a_tall_frame() {
        let mut p = Project::new("Tall");
        p.settings.width = 1080;
        p.settings.height = 1920;
        let mut video = MediaItem::new("clip", MediaKind::Video, "clip.mov", Time(10 * Time::PER_SECOND));
        video.width = 1920;
        video.height = 1080;
        p.media.push(video.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let mut filled = p.clip(clip).unwrap().clone();
        filled.transform.fit = FitMode::Fill;
        let w = 1920.0 * (1920.0 / 1080.0) / 1080.0;
        assert!((p.centring_position(&filled, 0.5, 0.0).0 + (w - 1.0) / 2.0).abs() < 1e-9);
        assert!((p.centring_position(&filled, 0.1, 0.3).0 + 0.1 * w).abs() < 1e-9);
        assert_eq!(p.centring_position(&filled, 0.1, 0.3).1, 0.0, "no room up and down");

        // The subject walks from the left third to the right third.
        let subject = TrackedPath::new((0..300).map(|i| TrackSample::new(frame_time(i), PictureBox::new(-0.3 + 0.002 * i as f64, 0.1, 0.1, 0.1))).collect());
        p.auto_reframe(clip, &subject, 0.0).unwrap();
        let r = p.clip(clip).unwrap();
        assert_eq!(r.transform.fit, FitMode::Fill);
        assert!(r.keys_of(ClipProperty::Y).is_empty() && r.transform.y == 0.0);
        for t in [2.0, 5.0, 8.0] {
            let t = Time::seconds(t);
            let sx = subject.box_at(t).unwrap().center_x;
            assert!((r.value_of(ClipProperty::X, t) + sx * w).abs() < 0.01, "the subject is in the middle");
        }
        assert!(r.keys_of(ClipProperty::X).len() < 20);
        assert!(p.problems().is_empty());

        // A subject that stays put: no animation. No subject at all: centred.
        let still = TrackedPath::new((0..30).map(|i| TrackSample::new(frame_time(i), PictureBox::new(0.2, 0.0, 0.1, 0.1))).collect());
        p.auto_reframe(clip, &still, 50.0).unwrap();
        assert!(p.clip(clip).unwrap().keys_of(ClipProperty::X).is_empty());
        assert!((p.clip(clip).unwrap().transform.x + 0.2 * w).abs() < 1e-6);
        p.auto_reframe(clip, &TrackedPath::default(), 50.0).unwrap();
        assert_eq!(p.clip(clip).unwrap().transform.x, 0.0);
        assert!((reframe_smoothing(0.0) - 0.15).abs() < 1e-12);
        assert_eq!(reframe_smoothing(f64::NAN), reframe_smoothing(50.0));
    }

    // TrackingTests.testAutoReframeWithAZoomKeepsTheSubjectsSize.
    #[test]
    fn auto_reframe_with_a_zoom_keeps_the_subjects_size() {
        let mut p = Project::new("Tall");
        p.settings.width = 1080;
        p.settings.height = 1920;
        let mut video = MediaItem::new("clip", MediaKind::Video, "clip.mov", Time(10 * Time::PER_SECOND));
        video.width = 1920;
        video.height = 1080;
        p.media.push(video.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let subject = TrackedPath::new((0..300).map(|i| TrackSample::new(frame_time(i), PictureBox::new(0.1, 0.0, 0.1, 0.25 + 0.25 * i as f64 / 299.0))).collect());
        p.auto_reframe_zoomed(clip, &subject, 0.0, Some(0.5)).unwrap();
        let r = p.clip(clip).unwrap().clone();
        let w = 1920.0 * (1920.0 / 1080.0) / 1080.0;
        for t in [2.0, 5.0, 8.0] {
            let t = Time::seconds(t);
            let h = subject.box_at(t).unwrap().height;
            let scale = r.value_of(ClipProperty::Scale, t);
            assert!((scale - 0.5 / h).abs() < 0.02, "half the frame's height: {scale} at {t:?}");
            assert!((r.value_of(ClipProperty::X, t) + 0.1 * w * scale).abs() < 0.03);
        }
        assert!(!r.keys_of(ClipProperty::Scale).is_empty() && r.keys_of(ClipProperty::Scale).len() < 30);
        assert!(p.problems().is_empty());
        let big = TrackedPath::new((0..30).map(|i| TrackSample::new(frame_time(i), PictureBox::new(0.0, 0.0, 0.5, 0.95))).collect());
        p.auto_reframe_zoomed(clip, &big, 50.0, Some(0.5)).unwrap();
        assert!((p.clip(clip).unwrap().transform.scale - 1.0).abs() < 1e-9);
        assert!(p.clip(clip).unwrap().keys_of(ClipProperty::Scale).is_empty());
        let tiny = TrackedPath::new((0..30).map(|i| TrackSample::new(frame_time(i), PictureBox::new(0.0, 0.0, 0.01, 0.01))).collect());
        p.auto_reframe_zoomed(clip, &tiny, 50.0, Some(7.0)).unwrap();
        assert!((p.clip(clip).unwrap().transform.scale - 4.0).abs() < 1e-9);
        p.auto_reframe(clip, &subject, 0.0).unwrap();
        assert!((p.clip(clip).unwrap().transform.scale - 4.0).abs() < 1e-9, "no zoom: the scale is left alone");
        p.auto_reframe_zoomed(clip, &TrackedPath::new(vec![]), 50.0, Some(0.5)).unwrap();
        assert_eq!(p.clip(clip).unwrap().transform.scale, 1.0);
    }
}
