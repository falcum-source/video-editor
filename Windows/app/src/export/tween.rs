//! A slowed clip's in-between frames for the export: where a clip with frame blending or optical flow plays
//! slower than its media's frames, each frame drawn is the media frame before it mixed with the one after, by how
//! far between the two it falls (`Clip.slowMotionMix` on the iPad), made by render/flow.rs (on the card when
//! there is one). Wraps the clip's video, which it reads one frame ahead.

use super::driver::VideoSource;
use super::picture::Picture;
use crate::render::flow::{self, Made};
use crate::render::gpu::flow::FlowGpu;
use editor_core::{Clip, SlowMotionQuality, Time};
use std::sync::Arc;

/// Whether a clip's frames are mixed: it asks for blending or flow, plays forwards (a reversed clip's frames come
/// in the other order) and somewhere slower than its media. Some(true) for optical flow.
pub fn wanted(clip: &Clip) -> Option<bool> {
    if clip.slow_motion_quality == SlowMotionQuality::FrameSampling || clip.freeze || clip.reversed { return None; }
    if clip.speed_bounds().0 >= 1.0 { return None; }
    Some(clip.slow_motion_quality == SlowMotionQuality::OpticalFlow)
}

/// How far between two media frames a clip is at timeline time `t` (0…1), or None where it shows a media frame as
/// it is (not slowed there).
pub fn mix_at(clip: &Clip, t: Time, media_frame: Time) -> Option<(i64, f64)> {
    if media_frame <= Time::ZERO || clip.speed_at(t - clip.start) >= 1.0 { return None; }
    let shown = clip.source_time(t).max(Time::ZERO);
    let index = shown.0.div_euclid(media_frame.0);
    let mix = (shown.0 - index * media_frame.0) as f64 / media_frame.0 as f64;
    Some((index, mix.clamp(0.0, 1.0)))
}

enum Shown { Inner, Mixed }

pub struct Tweened {
    inner: Box<dyn VideoSource>,
    media_frame: Time,
    flow: bool,
    gpu: Option<Arc<FlowGpu>>,
    /// The media frames read (at most two), by number.
    frames: Vec<(i64, Picture)>,
    /// The last frame made, for which pair and mix.
    made: Option<((i64, u64), Picture)>,
    shown: Shown,
    /// How the last mixed frame was made.
    pub last: Option<Made>,
}

impl Tweened {
    pub fn new(inner: Box<dyn VideoSource>, media_frame: Time, flow: bool, gpu: Option<Arc<FlowGpu>>) -> Tweened {
        Tweened { inner, media_frame, flow, gpu, frames: vec![], made: None, shown: Shown::Inner, last: None }
    }

    /// Media frame `k`, read from the middle of its time (so a time rounded either way still finds it).
    fn frame(&mut self, k: i64) -> Option<Picture> {
        if let Some((_, p)) = self.frames.iter().find(|(n, _)| *n == k) { return Some(p.clone()); }
        self.inner.advance(Time(k * self.media_frame.0 + self.media_frame.0 / 2));
        let p = self.inner.picture()?.clone();
        self.frames.retain(|(n, _)| *n >= k - 1);
        self.frames.push((k, p.clone()));
        Some(p)
    }

    fn mix(&mut self, a: &Picture, b: &Picture, mix: f32) -> (Picture, Made) {
        let (w, h) = (a.width as usize, a.height as usize);
        if (a.width, a.height) != (b.width, b.height) { return (a.clone(), Made::Blended); }
        if let (Some(da), Some(db)) = (&a.deep, &b.deep) {
            // An HDR frame: its 16 bits moved by the motion found in its 8-bit copy, on the processor.
            let found = if self.flow { flow::motion(&a.bgra, &b.bgra, w, h) } else { None };
            let field = found.as_ref().map(|(f, s)| (f, *s as f32));
            let bgra = flow::warp(&a.bgra, &b.bgra, w, h, field, mix, |v: u8| v as f32, flow::byte);
            let deep = flow::in_between_deep(da, db, w, h, mix, found.as_ref().map(|(f, s)| (f, *s)));
            let made = if found.is_some() { Made::FlowOnProcessor } else { Made::Blended };
            return (Picture { width: a.width, height: a.height, bgra, deep: Some(deep) }, made);
        }
        let (bgra, made) = match self.gpu.as_ref().and_then(|g| g.in_between_bgra(&a.bgra, &b.bgra, w, h, mix, self.flow)) {
            Some(done) => done,
            None => flow::in_between_bgra(&a.bgra, &b.bgra, w, h, mix, self.flow),
        };
        (Picture { width: a.width, height: a.height, bgra, deep: None }, made)
    }
}

impl VideoSource for Tweened {
    fn advance(&mut self, source_time: Time) {
        self.shown = Shown::Inner;
        self.inner.advance(source_time);
    }

    fn advance_for(&mut self, clip: &Clip, t: Time) {
        // Not slowed here: the file's frame as it is.
        let Some((index, mix)) = mix_at(clip, t, self.media_frame) else {
            return self.advance(clip.source_time(t).max(Time::ZERO));
        };
        // Too close to a media frame to need its neighbour: that frame (as read, the file being a frame ahead).
        let (index, mix) = if mix <= 0.01 { (index, 0.0) } else { (index, mix) };
        let key = (index, mix.to_bits());
        if self.made.as_ref().is_none_or(|(k, _)| *k != key) {
            let Some(a) = self.frame(index) else { return self.advance(clip.source_time(t).max(Time::ZERO)) };
            let picture = if mix == 0.0 { a } else {
                let Some(b) = self.frame(index + 1) else { return self.advance(clip.source_time(t).max(Time::ZERO)) };
                let (picture, made) = self.mix(&a, &b, mix as f32);
                self.last = Some(made);
                picture
            };
            self.made = Some((key, picture));
        }
        self.shown = Shown::Mixed;
    }

    fn picture(&self) -> Option<&Picture> {
        match self.shown {
            Shown::Inner => self.inner.picture(),
            Shown::Mixed => self.made.as_ref().map(|(_, p)| p),
        }
    }

    fn card(&self) -> Option<&crate::media::CardFrame> {
        match self.shown { Shown::Inner => self.inner.card(), Shown::Mixed => None }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Id, SpeedKey};

    /// Media at 10 frames a second; frame n is a flat grey of 20 × n.
    struct Grey { frame: Option<i64>, picture: Picture, reads: Arc<parking_lot::Mutex<Vec<i64>>> }
    impl VideoSource for Grey {
        fn advance(&mut self, source_time: Time) {
            let n = (source_time.as_seconds() * 10.0).floor().max(0.0) as i64;
            if self.frame != Some(n) {
                self.frame = Some(n);
                self.reads.lock().push(n);
                let v = (n * 20).min(255) as u8;
                self.picture.fill([v, v, v, 255]);
            }
        }
        fn picture(&self) -> Option<&Picture> { self.frame.map(|_| &self.picture) }
    }

    fn clip(speed: f64, quality: SlowMotionQuality) -> Clip {
        let mut c = Clip::new(Id::new(), Time::ZERO, Time::seconds(4.0));
        c.speed = speed;
        c.slow_motion_quality = quality;
        c
    }

    fn tweened() -> (Tweened, Arc<parking_lot::Mutex<Vec<i64>>>) {
        let reads = Arc::new(parking_lot::Mutex::new(vec![]));
        let grey = Grey { frame: None, picture: Picture::new(16, 8), reads: reads.clone() };
        (Tweened::new(Box::new(grey), Time::seconds(0.1), false, None), reads)
    }

    #[test]
    fn only_slowed_clips_asking_for_it_are_mixed() {
        assert_eq!(wanted(&clip(0.5, SlowMotionQuality::FrameSampling)), None);
        assert_eq!(wanted(&clip(0.5, SlowMotionQuality::FrameBlending)), Some(false));
        assert_eq!(wanted(&clip(0.25, SlowMotionQuality::OpticalFlow)), Some(true));
        assert_eq!(wanted(&clip(1.0, SlowMotionQuality::OpticalFlow)), None);
        let mut reversed = clip(0.5, SlowMotionQuality::OpticalFlow);
        reversed.reversed = true;
        assert_eq!(wanted(&reversed), None);
        // A ramp that slows somewhere is mixed there only.
        let mut ramp = clip(1.0, SlowMotionQuality::FrameBlending);
        ramp.speed_ramp = Some(vec![SpeedKey { time: Time::ZERO, speed: 1.0, easing: editor_core::Easing::Linear }, SpeedKey { time: Time::seconds(4.0), speed: 0.5, easing: editor_core::Easing::Linear }]);
        assert_eq!(wanted(&ramp), Some(false));
        assert_eq!(mix_at(&ramp, Time::ZERO, Time::seconds(0.1)), None);
    }

    #[test]
    fn a_frame_between_two_is_their_mix() {
        let c = clip(0.25, SlowMotionQuality::FrameBlending);
        let (mut v, _) = tweened();
        // At a quarter speed each media frame lasts 0.4 s: 0.1 s in, a quarter of the way to the next.
        v.advance_for(&c, Time::seconds(0.1));
        assert_eq!(v.picture().unwrap().bgra[0], 5);
        v.advance_for(&c, Time::seconds(0.6));
        assert_eq!(v.picture().unwrap().bgra[0], 20 + 10);
        // On a media frame: that frame.
        v.advance_for(&c, Time::seconds(0.8));
        assert_eq!(v.picture().unwrap().bgra[0], 40);
        assert_eq!(v.last, Some(Made::Blended));
    }

    #[test]
    fn each_media_frame_is_read_once() {
        let c = clip(0.25, SlowMotionQuality::FrameBlending);
        let (mut v, reads) = tweened();
        for i in 0..40 { v.advance_for(&c, Time::seconds(i as f64 / 30.0)); }
        // 40 frames at a quarter speed: a third of a second of the media, frames 0 to 4 (and the next to mix with).
        assert_eq!(*reads.lock(), vec![0, 1, 2, 3, 4]);
    }
}
