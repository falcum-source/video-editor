//! Motion blur inside the picture (the iPad's `flowBlur`, what RSMB does): a clip with a motion blur of quality 2
//! or 3 has each frame smeared along the movement between it and the media frame before it, measured by the
//! block matching of render/flow.rs (on the card when there is one), over the shutter's share of a frame. It needs
//! only the frame and the one before, so it shows the same paused, playing and exported. The clip's own movement
//! (keyframed position, size, turn) is blurred where it is placed (`place::motion_blurred`), on top of this.
//! Wraps the clip's video, which it reads from the frame before.

use super::driver::VideoSource;
use super::picture::Picture;
use crate::render::flow::{self, Smear};
use crate::render::gpu::flow::FlowGpu;
use crate::render::look::{ClipLook, EffectKind};
use editor_core::{Clip, Time};
use std::sync::Arc;

/// The motion blur's quality at a media time (1 the clip's own movement only, 2 also the picture's at a quarter
/// of its size, 3 at half) and its shutter angle; None without a switched-on motion blur.
fn settings(look: &ClipLook, source_time: Time) -> Option<(u32, f64)> {
    let e = look.effects.iter().find(|e| e.enabled && e.kind == EffectKind::MotionBlur)?;
    Some((e.value("quality", source_time).round().clamp(1.0, 3.0) as u32, e.value("shutterAngle", source_time)))
}

/// Whether a clip's frames are blurred along the movement inside them: a switched-on motion blur of quality 2 or
/// 3, on a clip that plays its media forwards (not frozen, reversed or mixing its slowed frames, `tween`).
pub fn wanted(clip: &Clip) -> bool {
    let has = clip.effects.iter().any(|e| e.get("kind").and_then(|k| k.as_str()) == Some("motionBlur"));
    if !has || clip.freeze || clip.reversed || super::tween::wanted(clip).is_some() { return false; }
    let look = ClipLook::read(clip);
    settings(&look, clip.source_start).is_some_and(|(q, _)| q >= 2)
}

/// How far the shutter smears one media frame's movement at timeline time `t` (the clip's speed and the shutter's
/// share of a drawn frame), with the quality, and the media frame shown; None where nothing is smeared.
pub fn smear_at(clip: &Clip, look: &ClipLook, t: Time, media_frame: Time, output_frame: Time) -> Option<(f32, u32, i64)> {
    if media_frame <= Time::ZERO || output_frame <= Time::ZERO { return None; }
    let source = clip.source_time(t).max(Time::ZERO);
    let (quality, shutter) = settings(look, source)?;
    let index = source.0.div_euclid(media_frame.0);
    // The clip's first media frame has none before it.
    if quality < 2 || shutter <= 0.0 || index < 1 { return None; }
    let per_frame = clip.speed_at(t - clip.start).abs() * output_frame.0 as f64 / media_frame.0 as f64;
    let scale = per_frame * shutter / 360.0;
    (scale > 0.001 && scale.is_finite()).then_some((scale as f32, quality, index))
}

/// `now` smeared along its movement since `before` (`flow::smear`), on the card when `gpu` takes it. As it is when
/// the two don't match well enough (a cut, a flash) or differ in size.
pub fn blur(now: &Picture, before: &Picture, quality: u32, scale: f32, gpu: Option<&FlowGpu>) -> Picture {
    let (w, h) = (now.width as usize, now.height as usize);
    if (now.width, now.height) != (before.width, before.height) || w < 16 || h < 16 { return now.clone(); }
    let step = flow::blur_step(w, quality);
    let s = Smear::new(scale, w, h, quality);
    if now.deep.is_none() {
        if let Some(done) = gpu.and_then(|g| g.smear_bgra(&now.bgra, &before.bgra, w, h, step, quality, scale)) {
            return done.map_or_else(|| now.clone(), |bgra| Picture { bgra, ..now.clone() });
        }
    }
    let Some((field, step)) = flow::motion_at(&now.bgra, &before.bgra, w, h, step) else { return now.clone() };
    let at = (&field, step as f32);
    Picture {
        width: now.width, height: now.height,
        bgra: flow::smear(&now.bgra, w, h, at, s, |v: u8| v as f32, flow::byte),
        // An HDR frame: its 16 bits smeared by the motion found in its 8-bit copy.
        deep: now.deep.as_ref().map(|d| flow::smear(d, w, h, at, s, |v: u16| v as f32, flow::word)),
    }
}

enum Shown { Inner, Blurred }

pub struct FlowBlurred {
    inner: Box<dyn VideoSource>,
    look: ClipLook,
    media_frame: Time,
    output_frame: Time,
    gpu: Option<Arc<FlowGpu>>,
    /// The media frames read (at most two), by number.
    frames: Vec<(i64, Picture)>,
    /// The last frame made: for which media frame, scale and quality.
    made: Option<((i64, u32, u32), Picture)>,
    shown: Shown,
}

impl FlowBlurred {
    pub fn new(inner: Box<dyn VideoSource>, clip: &Clip, media_frame: Time, output_frame: Time, gpu: Option<Arc<FlowGpu>>) -> FlowBlurred {
        FlowBlurred { inner, look: ClipLook::read(clip), media_frame, output_frame, gpu, frames: vec![], made: None, shown: Shown::Inner }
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
}

impl VideoSource for FlowBlurred {
    fn advance(&mut self, source_time: Time) {
        self.shown = Shown::Inner;
        self.inner.advance(source_time);
    }

    fn advance_for(&mut self, clip: &Clip, t: Time) {
        let Some((scale, quality, index)) = smear_at(clip, &self.look, t, self.media_frame, self.output_frame) else {
            return self.advance(clip.source_time(t).max(Time::ZERO));
        };
        let key = (index, scale.to_bits(), quality);
        if self.made.as_ref().is_none_or(|(k, _)| *k != key) {
            let Some(before) = self.frame(index - 1) else { return self.advance(clip.source_time(t).max(Time::ZERO)) };
            let Some(now) = self.frame(index) else { return self.advance(clip.source_time(t).max(Time::ZERO)) };
            self.made = Some((key, blur(&now, &before, quality, scale, self.gpu.as_deref())));
        }
        self.shown = Shown::Blurred;
    }

    fn picture(&self) -> Option<&Picture> {
        match self.shown {
            Shown::Inner => self.inner.picture(),
            Shown::Blurred => self.made.as_ref().map(|(_, p)| p),
        }
    }

    fn card(&self) -> Option<&crate::media::CardFrame> {
        match self.shown { Shown::Inner => self.inner.card(), Shown::Blurred => None }
    }

    fn frame(&self) -> Option<&crate::media::Frame> {
        match self.shown { Shown::Inner => self.inner.frame(), Shown::Blurred => None }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::render::flow::{bright, pattern};

    fn premultiplied(bgra: Vec<u8>, w: u32, h: u32) -> Picture { Picture { width: w, height: h, bgra, deep: None } }

    /// How wide the bright square's edge ramp is along x in the middle row: pixels between the background's
    /// brightest (100) and the square's darker checks (205).
    fn edge_width(px: &[u8], w: usize, h: usize) -> usize {
        let y = h / 2;
        (0..w).filter(|&x| { let v = px[(y * w + x) * 4 + 1]; v > 110 && v < 195 }).count()
    }

    #[test]
    fn a_sideways_move_is_smeared_sideways_and_a_still_picture_stays_sharp() {
        let (w, h) = (320usize, 180usize);
        // The square moved 16 pixels right since the frame before.
        let before = premultiplied(pattern(w, h, 100, 70, 32), w as u32, h as u32);
        let now = premultiplied(pattern(w, h, 116, 70, 32), w as u32, h as u32);
        let blurred = blur(&now, &before, 2, 0.5, None);
        // Smeared along x: soft edges left and right, each a ramp half the movement (180° shutter: 8 px) long, about
        // half of which lies in the counted band.
        let (sharp, soft) = (edge_width(&now.bgra, w, h), edge_width(&blurred.bgra, w, h));
        assert!(sharp == 0 && soft >= 6, "edge ramps: {sharp} sharp, {soft} blurred");
        // Not smeared up and down: the column through the square keeps its top and bottom edges.
        let column = |px: &[u8], y: usize| px[(y * w + 132) * 4 + 1];
        assert!(column(&blurred.bgra, 68) < 110 && column(&blurred.bgra, 72) > 180, "top edge {} {}", column(&blurred.bgra, 68), column(&blurred.bgra, 72));
        // The square's middle stays where it is (the smear is centred on the frame).
        assert!((bright(&blurred.bgra, w).0 - bright(&now.bgra, w).0).abs() < 1.5);
        // A still picture: nothing to smear.
        let still = blur(&now, &now, 2, 0.5, None);
        assert_eq!(still.bgra, now.bgra);
        // A wider shutter smears further.
        let wide = blur(&now, &before, 2, 1.0, None);
        assert!(edge_width(&wide.bgra, w, h) > soft);
    }

    #[test]
    fn the_card_smears_as_the_processor_does() {
        let Some((_turn, r)) = crate::render::gpu::test_renderer() else { return };
        let Some(gpu) = FlowGpu::new(r.device().clone(), r.queue().clone()) else { return };
        let (w, h) = (320usize, 180usize);
        let before = premultiplied(pattern(w, h, 100, 70, 32), w as u32, h as u32);
        let now = premultiplied(pattern(w, h, 116, 70, 32), w as u32, h as u32);
        for (quality, scale) in [(2, 0.5), (3, 1.0)] {
            let cpu = blur(&now, &before, quality, scale, None);
            let card = blur(&now, &before, quality, scale, Some(&gpu));
            let worst = card.bgra.iter().zip(&cpu.bgra).map(|(a, b)| a.abs_diff(*b)).max().unwrap_or(0);
            assert!(worst <= 1, "quality {quality}: {worst}");
            assert_ne!(card.bgra, now.bgra);
        }
    }

    #[test]
    fn what_is_smeared_follows_the_effect_the_speed_and_the_shutter() {
        use serde_json::json;
        let second = Time::PER_SECOND;
        let media_frame = Time(second / 30);
        let mut clip = Clip::new(Default::default(), Time::ZERO, Time::seconds(4.0));
        // No motion blur: nothing.
        assert!(!wanted(&clip));
        // Made on the iPad with only a shutter angle: quality 2 by default, so the picture's movement is blurred.
        clip.effects.push(json!({"kind": "motionBlur", "parameters": {"shutterAngle": {"value": 180, "keyframes": []}}}));
        assert!(wanted(&clip));
        let look = ClipLook::read(&clip);
        let (scale, quality, index) = smear_at(&clip, &look, Time::seconds(1.0), media_frame, media_frame).unwrap();
        assert_eq!((quality, index), (2, 30));
        assert!((scale - 0.5).abs() < 1e-6);
        // A 60 fps project over 30 fps media: half a media frame's movement per drawn frame.
        let (scale, _, _) = smear_at(&clip, &look, Time::seconds(1.0), media_frame, Time(second / 60)).unwrap();
        assert!((scale - 0.25).abs() < 1e-6);
        // The first media frame has none before it.
        assert!(smear_at(&clip, &look, Time::ZERO, media_frame, media_frame).is_none());
        // Quality 1: only the clip's own movement.
        clip.effects[0] = json!({"kind": "motionBlur", "parameters": {"shutterAngle": {"value": 180, "keyframes": []},
                                                                      "quality": {"value": 1, "keyframes": []}}});
        assert!(!wanted(&clip));
        // Switched off, frozen or reversed: nothing.
        clip.effects[0] = json!({"kind": "motionBlur", "enabled": false});
        assert!(!wanted(&clip));
        clip.effects[0] = json!({"kind": "motionBlur"});
        clip.reversed = true;
        assert!(!wanted(&clip));
    }
}
