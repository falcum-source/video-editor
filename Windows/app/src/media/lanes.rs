//! The mixer past the faders, played the way the iPad plays it (AudioLaneProgram.swift): each heard track's clips
//! are added into the track's own lane at their clip loudness, then the whole lane goes down each of the track's
//! mix paths (`Project::mix_paths`): the track's effects, fader and pan, a send's level, the submixes it passes,
//! the master's effects and fader. Each path runs its own copy of the effects, as on the iPad.
//!
//! Without routing (no track or master effects, submixes or sends) none of this is used: the fader, master and pan
//! go straight into each clip's gain, as before.

use super::audio_fx::{AudioEffect, EffectChain, STRETCH};
use super::maths::TrackPeaks;
use editor_core::keyframes::{keyframe_value, Keyframe};
use editor_core::Time;
use std::sync::Arc;

/// One stage of a path: switched-on effects (keyframes in timeline time), gain, pan.
#[derive(Clone, Debug, PartialEq)]
pub struct StagePlan {
    pub effects: Vec<AudioEffect>,
    pub gain: f32,
    pub pan: f64,
    /// The meter that shows the sound after this stage (`TrackPeaks`' slot: a track's, or a submix's).
    pub meter: Option<usize>,
    /// Automation (timeline time): when there are keyframes they give the gain and pan over time instead.
    pub gain_keys: Vec<Keyframe>,
    pub pan_keys: Vec<Keyframe>,
}

/// A heard track's lane and the paths it takes.
#[derive(Clone, Debug, PartialEq)]
pub struct LanePlan {
    /// Its track in the played project (`SoundClip::track`).
    pub track: usize,
    /// The timeline track whose meter shows it.
    pub meter: usize,
    pub paths: Vec<Vec<StagePlan>>,
}

/// The routing of a whole mix, worked out from the project (`mix::routing_plan`).
#[derive(Clone, Debug, PartialEq, Default)]
pub struct RoutingPlan {
    pub lanes: Vec<LanePlan>,
}

struct Stage {
    chain: EffectChain,
    gain: f32,
    pan: (f32, f32),
    meter: Option<usize>,
    gain_keys: Vec<Keyframe>,
    pan_keys: Vec<Keyframe>,
}

impl Stage {
    fn new(plan: &StagePlan, rate: u32, ch: usize) -> Stage {
        let (l, r) = super::mix::pan_gains(plan.pan);
        Stage {
            chain: EffectChain::new(&plan.effects, rate, ch), gain: plan.gain, pan: (l as f32, r as f32), meter: plan.meter,
            gain_keys: plan.gain_keys.clone(), pan_keys: plan.pan_keys.clone(),
        }
    }

    /// Takes new settings for the same effects; false when the effects themselves differ.
    fn retune(&mut self, plan: &StagePlan) -> bool {
        if !self.chain.retune(&plan.effects) { return false; }
        let (l, r) = super::mix::pan_gains(plan.pan);
        self.gain = plan.gain;
        self.pan = (l as f32, r as f32);
        self.meter = plan.meter;
        self.gain_keys.clone_from(&plan.gain_keys);
        self.pan_keys.clone_from(&plan.pan_keys);
        true
    }
}

impl Stage {
    /// Gain and pan (left, right) at a timeline time, from the automation where there is some.
    fn at(&self, t: Time) -> (f32, f32, f32) {
        let g = if self.gain_keys.is_empty() { self.gain } else { keyframe_value(&self.gain_keys, t, self.gain as f64).clamp(0.0, 4.0) as f32 };
        let (l, r) = if self.pan_keys.is_empty() { self.pan } else {
            let (l, r) = super::mix::pan_gains(keyframe_value(&self.pan_keys, t, 0.0));
            (l as f32, r as f32)
        };
        (g, l, r)
    }

    /// Automated gain and pan over a block whose first frame is at `start`: in stretches of `STRETCH` frames,
    /// each moving in a straight line from its start's values to its end's, so a moving fader never steps.
    fn ramp(&self, x: &mut [f32], ch: usize, start: Time, flicks_per_frame: f64) {
        let time = |k: usize| start + Time((k as f64 * flicks_per_frame).round() as i64);
        for (n, stretch) in x.chunks_mut(STRETCH * ch).enumerate() {
            let frames = stretch.len() / ch;
            let (g0, l0, r0) = self.at(time(n * STRETCH));
            let (g1, l1, r1) = self.at(time(n * STRETCH + frames));
            for (i, frame) in stretch.chunks_exact_mut(ch).enumerate() {
                let f = i as f32 / frames.max(1) as f32;
                let g = g0 + (g1 - g0) * f;
                let (l, r) = (l0 + (l1 - l0) * f, r0 + (r1 - r0) * f);
                for (c, s) in frame.iter_mut().enumerate() {
                    let pan = if ch >= 2 && c == 0 { l } else if ch >= 2 && c == 1 { r } else { 1.0 };
                    *s *= g * pan;
                }
            }
        }
    }
}

struct Lane {
    track: usize,
    meter: usize,
    buf: Vec<f32>,
    paths: Vec<Vec<Stage>>,
}

/// The lanes with their effects' memory, at one rate and number of channels. Made off the sound thread (it
/// allocates); `begin`, `lane` and `finish` don't, for blocks up to the size it was made for.
pub struct LaneMixer {
    plan: Arc<RoutingPlan>,
    ch: usize,
    lanes: Vec<Lane>,
    /// Track index → its lane.
    slot: Vec<Option<usize>>,
    work: Vec<f32>,
    frames: usize,
}

impl LaneMixer {
    /// `max_frames`: the longest block it will be given without allocating.
    pub fn new(plan: Arc<RoutingPlan>, rate: u32, ch: usize, max_frames: usize) -> LaneMixer {
        let ch = ch.max(1);
        let lanes: Vec<Lane> = plan
            .lanes
            .iter()
            .map(|l| Lane {
                track: l.track,
                meter: l.meter,
                buf: Vec::with_capacity(max_frames * ch),
                paths: l.paths.iter().map(|p| p.iter().map(|s| Stage::new(s, rate, ch)).collect()).collect(),
            })
            .collect();
        let mut slot = vec![None; lanes.iter().map(|l| l.track + 1).max().unwrap_or(0)];
        for (i, l) in lanes.iter().enumerate() { slot[l.track] = Some(i); }
        LaneMixer { plan, ch, lanes, slot, work: Vec::with_capacity(max_frames * ch), frames: 0 }
    }

    pub fn plan(&self) -> &Arc<RoutingPlan> { &self.plan }

    /// An edit while playing: when the lanes, paths and effects are the same, takes the new settings and keeps
    /// what the effects hold (reverb tails). False, changing nothing, otherwise: make a new mixer then.
    pub fn retune(&mut self, plan: Arc<RoutingPlan>) -> bool {
        let same_shape = plan.lanes.len() == self.lanes.len()
            && plan.lanes.iter().zip(&self.lanes).all(|(p, l)| {
                p.track == l.track && p.meter == l.meter && p.paths.len() == l.paths.len()
                    && p.paths.iter().zip(&l.paths).all(|(a, b)| a.len() == b.len())
            });
        if !same_shape { return false; }
        // Check every chain first, so a refusal changes nothing.
        let fits = plan.lanes.iter().zip(&self.lanes).all(|(p, l)| {
            p.paths.iter().zip(&l.paths).all(|(a, b)| a.iter().zip(b).all(|(s, stage)| stage.chain.fits(&s.effects)))
        });
        if !fits { return false; }
        for (p, l) in plan.lanes.iter().zip(&mut self.lanes) {
            for (a, b) in p.paths.iter().zip(&mut l.paths) {
                for (s, stage) in a.iter().zip(b) { stage.retune(s); }
            }
        }
        self.plan = plan;
        true
    }

    /// Starts a block of `frames` frames: every lane silent.
    pub fn begin(&mut self, frames: usize) {
        self.frames = frames;
        for l in &mut self.lanes {
            l.buf.clear();
            l.buf.resize(frames * self.ch, 0.0);
        }
    }

    /// The lane of a track for this block; None when the track isn't heard.
    pub fn lane(&mut self, track: usize) -> Option<&mut [f32]> {
        let i = (*self.slot.get(track)?)?;
        Some(&mut self.lanes[i].buf)
    }

    /// Runs every lane down its paths and adds them to `out` (as long as the block). `start` is the timeline time
    /// of the block's first frame, for the effects' keyframes. Track meters get the level after their own stage.
    pub fn finish(&mut self, out: &mut [f32], start: Time, flicks_per_frame: f64, mut peaks: Option<&mut TrackPeaks>) {
        let ch = self.ch;
        let n = (self.frames * ch).min(out.len());
        for lane in &mut self.lanes {
            for path in &mut lane.paths {
                self.work.clear();
                self.work.extend_from_slice(&lane.buf[..n]);
                for stage in path.iter_mut() {
                    stage.chain.run_timeline(&mut self.work, start, flicks_per_frame);
                    let (g, (pl, pr)) = (stage.gain, stage.pan);
                    if !stage.gain_keys.is_empty() || !stage.pan_keys.is_empty() {
                        stage.ramp(&mut self.work, ch, start, flicks_per_frame);
                    } else if g != 1.0 || pl != 1.0 || pr != 1.0 {
                        for frame in self.work.chunks_exact_mut(ch) {
                            for (c, s) in frame.iter_mut().enumerate() {
                                let pan = if ch >= 2 && c == 0 { pl } else if ch >= 2 && c == 1 { pr } else { 1.0 };
                                *s *= g * pan;
                            }
                        }
                    }
                    if let Some(meter) = stage.meter {
                        if let Some(slot) = peaks.as_deref_mut().and_then(|p| p.0.get_mut(meter)) {
                            for frame in self.work.chunks_exact(ch) {
                                slot[0] = slot[0].max(frame[0].abs());
                                slot[1] = slot[1].max(frame[if ch >= 2 { 1 } else { 0 }].abs());
                            }
                        }
                    }
                }
                for (o, s) in out[..n].iter_mut().zip(&self.work) { *o += s; }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::audio_fx::AudioEffectKind;

    fn stage(gain: f32, pan: f64) -> StagePlan { StagePlan { effects: vec![], gain, pan, meter: None, gain_keys: vec![], pan_keys: vec![] } }

    #[test]
    fn each_path_is_added_with_its_gains_and_pans() {
        // Track 1: its own path (fader 0.5, then master 0.8) and a send panned hard left at 0.25.
        let plan = Arc::new(RoutingPlan {
            lanes: vec![LanePlan {
                track: 1,
                meter: 1,
                paths: vec![vec![stage(0.5, 0.0), stage(0.8, 0.0)], vec![stage(1.0, 0.0), stage(0.25, -1.0)]],
            }],
        });
        let mut m = LaneMixer::new(plan, 48_000, 2, 16);
        m.begin(4);
        assert!(m.lane(0).is_none());
        m.lane(1).unwrap().iter_mut().for_each(|s| *s = 1.0);
        let mut out = vec![0.0f32; 8];
        let mut peaks = TrackPeaks::new();
        m.finish(&mut out, Time::ZERO, 14_700.0, Some(&mut peaks));
        // Left: 0.4 + 0.25; right: 0.4 + 0 (hard left).
        assert!((out[0] - 0.65).abs() < 1e-6, "{out:?}");
        assert!((out[1] - 0.4).abs() < 1e-6, "{out:?}");
        // No stage is the track's meter here.
        assert_eq!(peaks.0[1], [0.0, 0.0]);
    }

    #[test]
    fn automation_ramps_the_gain_without_steps() {
        let key = |t: f64, v: f64| Keyframe::new(Time::seconds(t), v, editor_core::easing::Easing::Linear);
        let mut ramp = stage(0.5, 0.0);
        ramp.gain_keys = vec![key(0.0, 1.0), key(1.0, 0.0)];
        let plan = Arc::new(RoutingPlan { lanes: vec![LanePlan { track: 0, meter: 0, paths: vec![vec![ramp]] }] });
        let mut m = LaneMixer::new(plan, 48_000, 1, 48_000);
        m.begin(48_000);
        m.lane(0).unwrap().iter_mut().for_each(|s| *s = 1.0);
        let mut out = vec![0.0f32; 48_000];
        m.finish(&mut out, Time::ZERO, 14_700.0, None);
        // From 1 down to 0 over the second, never stepping by more than a little, ignoring the static 0.5.
        assert!((out[0] - 1.0).abs() < 1e-3 && (out[24_000] - 0.5).abs() < 1e-3 && out[47_999] < 1e-3, "{} {} {}", out[0], out[24_000], out[47_999]);
        assert!(out.windows(2).all(|w| (w[0] - w[1]).abs() < 1e-3));
    }

    #[test]
    fn the_track_meter_reads_after_its_own_stage_and_retune_keeps_the_shape() {
        let mut own = stage(0.5, 0.0);
        own.meter = Some(0);
        let plan = Arc::new(RoutingPlan { lanes: vec![LanePlan { track: 0, meter: 0, paths: vec![vec![own.clone(), stage(0.5, 0.0)]] }] });
        let mut m = LaneMixer::new(plan.clone(), 48_000, 2, 16);
        m.begin(2);
        m.lane(0).unwrap().iter_mut().for_each(|s| *s = 1.0);
        let mut out = vec![0.0f32; 4];
        let mut peaks = TrackPeaks::new();
        m.finish(&mut out, Time::ZERO, 14_700.0, Some(&mut peaks));
        assert_eq!(peaks.0[0], [0.5, 0.5]);
        assert!((out[0] - 0.25).abs() < 1e-6);
        // A new fader: retuned in place. A new effect: refused.
        let mut louder = (*plan).clone();
        louder.lanes[0].paths[0][0].gain = 1.0;
        assert!(m.retune(Arc::new(louder.clone())));
        louder.lanes[0].paths[0][0].effects.push(AudioEffect::new(AudioEffectKind::Reverb));
        assert!(!m.retune(Arc::new(louder)));
    }
}
