//! Time remapping: speed ramps, reverse and freeze frames, as in Core/Sources/EditorCore/TimeRemap.swift.
//!
//! - `speed_ramp`: the speed changes over the clip. Keys are at clip times (since the clip's start), each with a
//!   speed and how the speed goes on to the next key. Before the first key the speed is the first key's, after the
//!   last the last one's. While there is a ramp `speed` isn't used for playing: it is the speed the clip goes back to
//!   when the ramp is cleared.
//! - `reversed`: the media plays backwards; `source_start` is still the earliest moment of the media used.
//! - `freeze`: one frame of the media (at `source_start`) for the whole clip, with no sound.
//!
//! "Playback offset" is how far the clip has got through its piece of the media at a clip time: the speed curve
//! integrated from the clip's start. Every sum is in the same order as the Swift one, so both sides round alike.

use crate::easing::{smax, smin, Easing};
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use std::collections::BTreeSet;

impl Clip {
    /// Whether the clip's time runs other than at one steady speed forwards (a ramp, reversed or a freeze).
    pub fn is_remapped(&self) -> bool { self.speed_ramp.is_some() || self.reversed || self.freeze }

    fn ramp_keys(&self) -> &[SpeedKey] { self.speed_ramp.as_deref().unwrap_or(&[]) }

    /// The speed at a clip time (time since the clip's start). 0 for a freeze frame.
    pub fn speed_at(&self, t: Time) -> f64 {
        if self.freeze { return 0.0; }
        let keys = self.ramp_keys();
        let (Some(first), Some(last)) = (keys.first(), keys.last()) else { return self.speed };
        if t <= first.time { return first.speed; }
        if t >= last.time { return last.speed; }
        let i = Clip::segment(keys, t.0 as f64);
        let (a, b) = (keys[i], keys[i + 1]);
        let u = (t - a.time).0 as f64 / (b.time - a.time).0 as f64;
        a.speed + (b.speed - a.speed) * a.easing.ramp_shape(u)
    }

    /// The slowest and fastest speed the clip plays at inside itself.
    pub fn speed_bounds(&self) -> (f64, f64) {
        if self.freeze { return (0.0, 0.0); }
        let keys = self.ramp_keys();
        if self.speed_ramp.is_none() || keys.is_empty() { return (self.speed, self.speed); }
        let mut speeds: Vec<f64> = keys.iter().filter(|k| k.time > Time::ZERO && k.time < self.duration).map(|k| k.speed).collect();
        speeds.push(self.speed_at(Time::ZERO));
        speeds.push(self.speed_at(self.duration));
        (speeds.iter().copied().fold(f64::INFINITY, smin), speeds.iter().copied().fold(f64::NEG_INFINITY, smax))
    }

    /// How far into its piece of the media the clip has played at a clip time (negative before its start).
    pub fn source_offset(&self, t: Time) -> Time {
        if self.freeze { return Time::ZERO; }
        if self.speed_ramp.is_none() { return t.scaled(self.speed); }
        Time((self.ramp_integral(t.0 as f64) - self.ramp_integral(0.0)).round() as i64)
    }

    /// The clip time at which a playback offset is reached: the inverse of `source_offset`.
    pub fn clip_time_at_source_offset(&self, offset: Time) -> Time {
        if self.freeze { return Time::ZERO; }
        if self.speed_ramp.is_none() { return offset.scaled(1.0 / self.speed); }
        Time(self.ramp_inverse(offset.0 as f64 + self.ramp_integral(0.0)).round() as i64)
    }

    /// How long on the timeline a length of the media lasts when played from the clip's start.
    pub fn timeline_duration_for_source(&self, length: Time) -> Time { self.clip_time_at_source_offset(length) }

    /// The media's time shown at a timeline time (inside the clip, or past its edges for transitions).
    pub fn remapped_source_time(&self, time: Time) -> Time {
        if self.freeze { return self.source_start; }
        let offset = self.source_offset(time - self.start);
        if self.reversed { return self.source_start + self.source_offset(self.duration) - offset; }
        self.source_start + offset
    }

    /// The timeline time at which the clip shows a moment of its media. The clip's start for a freeze frame.
    pub fn timeline_time_at_source(&self, source: Time) -> Time {
        if self.freeze { return self.start; }
        if self.speed_ramp.is_none() && !self.reversed {
            return self.start + if self.speed == 1.0 { source - self.source_start } else { (source - self.source_start).scaled(1.0 / self.speed) };
        }
        let offset = if self.reversed { self.source_start + self.source_offset(self.duration) - source } else { source - self.source_start };
        self.start + self.clip_time_at_source_offset(offset)
    }

    /// Whether two clips play their media the same way (linked picture and sound must stay in sync).
    pub fn plays_same_time(&self, other: &Clip) -> bool {
        self.source_start == other.source_start && self.speed == other.speed && self.speed_ramp == other.speed_ramp
            && self.reversed == other.reversed && self.freeze == other.freeze
    }

    /// Makes the clip play only the part [a, b] of its own clip time (a may be negative and b past its end): where
    /// it starts in its media, and its keys moved so the curve stays on the same picture. Call before changing
    /// `start` and `duration`.
    pub(crate) fn rewindow(&mut self, a: Time, b: Time) {
        if self.freeze { return; }
        if self.reversed {
            // The latest moment used is shown first; the earliest (source_start) last, at b.
            self.source_start = (self.source_start + self.source_offset(self.duration) - self.source_offset(b)).max(Time::ZERO);
        } else if self.speed_ramp.is_none() {
            self.source_start = (self.source_start + a.scaled(self.speed)).max(Time::ZERO);
        } else {
            self.source_start = (self.source_start + self.source_offset(a)).max(Time::ZERO);
        }
        if a != Time::ZERO {
            if let Some(keys) = self.speed_ramp.as_mut() {
                for k in keys.iter_mut() { k.time -= a; }
            }
        }
    }

    // MARK: The curve's integral

    /// Index of the key starting the stretch that holds t (between the first and last key).
    fn segment(keys: &[SpeedKey], t: f64) -> usize {
        let (mut low, mut high) = (0, keys.len() - 1);
        while high - low > 1 {
            let mid = (low + high) / 2;
            if keys[mid].time.0 as f64 <= t { low = mid } else { high = mid }
        }
        low
    }

    /// The ramp's integral from its first key to t (in flicks; negative before the first key).
    fn ramp_integral(&self, t: f64) -> f64 {
        let keys = self.ramp_keys();
        let Some(first) = keys.first() else { return t * self.speed };
        let t0 = first.time.0 as f64;
        if t <= t0 || keys.len() == 1 { return (t - t0) * first.speed; }
        let mut sum = 0.0;
        for i in 0..keys.len() - 1 {
            let (a, b) = (keys[i], keys[i + 1]);
            let (ta, tb) = (a.time.0 as f64, b.time.0 as f64);
            let length = tb - ta;
            if t <= tb {
                let u = (t - ta) / length;
                return sum + length * (a.speed * u + (b.speed - a.speed) * a.easing.ramp_area(u));
            }
            sum += length * (a.speed + (b.speed - a.speed) * a.easing.ramp_area(1.0));
        }
        let last = keys[keys.len() - 1];
        sum + (t - last.time.0 as f64) * last.speed
    }

    /// The time t at which `ramp_integral(t)` reaches a value.
    fn ramp_inverse(&self, value: f64) -> f64 {
        let keys = self.ramp_keys();
        let Some(first) = keys.first() else { return value / self.speed };
        let t0 = first.time.0 as f64;
        if value <= 0.0 || keys.len() == 1 { return t0 + value / first.speed; }
        let mut sum = 0.0;
        for i in 0..keys.len() - 1 {
            let (a, b) = (keys[i], keys[i + 1]);
            let ta = a.time.0 as f64;
            let length = b.time.0 as f64 - ta;
            let area = length * (a.speed + (b.speed - a.speed) * a.easing.ramp_area(1.0));
            if value <= sum + area {
                // The integral rises steadily (every speed is above zero): halve the stretch until it is found.
                let want = value - sum;
                let (mut low, mut high) = (0.0, 1.0);
                for _ in 0..64 {
                    let mid = (low + high) / 2.0;
                    let got = length * (a.speed * mid + (b.speed - a.speed) * a.easing.ramp_area(mid));
                    if got < want { low = mid } else { high = mid }
                }
                return ta + length * (low + high) / 2.0;
            }
            sum += area;
        }
        let last = keys[keys.len() - 1];
        last.time.0 as f64 + (value - sum) / last.speed
    }

    /// Mean speed over a stretch between two keys.
    fn mean_speed(a: f64, b: f64, easing: Easing) -> f64 { a + (b - a) * easing.ramp_area(1.0) }

    /// Keys made from points on the media (playback offsets from the clip's start) with their speeds: each key is
    /// put at the clip time where the curve the keys make reaches its point. Points sorted, strictly increasing.
    fn keys_anchored_at(points: &[(Time, f64, Easing)]) -> Vec<SpeedKey> {
        let Some(&(offset, speed, easing)) = points.first() else { return vec![] };
        let mut t = offset.0 as f64 / speed;   // the first key's speed holds before it
        let mut out = vec![SpeedKey { time: Time(t.round() as i64), speed, easing }];
        for w in points.windows(2) {
            let (a, b) = (w[0], w[1]);
            t += (b.0 - a.0).0 as f64 / Clip::mean_speed(a.1, b.1, a.2);
            out.push(SpeedKey { time: Time(t.round() as i64), speed: b.1, easing: b.2 });
        }
        out
    }
}

type At = (usize, usize);

impl Project {
    fn whole_frames(&self, t: Time) -> i64 { ((t.0 as f64 / self.frame().0 as f64).floor() as i64).max(0) }

    /// How many whole frames of timeline the clip can last from where it starts now, before its media runs out.
    pub(crate) fn frames_available(&self, clip: &Clip, media_length: Time) -> i64 {
        if !clip.is_remapped() { return self.frames_in(media_length - clip.source_start, clip.speed); }
        if clip.freeze { return i64::MAX / 4; }
        let room = if clip.reversed { clip.source_start + clip.source_duration() } else { media_length - clip.source_start };
        self.whole_frames(clip.clip_time_at_source_offset(room + Time(64)))
    }

    /// How many whole frames the clip can last with its piece of the media starting at `source_start`.
    pub(crate) fn frames_from_source_start(&self, clip: &Clip, media_length: Time) -> i64 {
        if !clip.is_remapped() { return self.frames_in(media_length - clip.source_start, clip.speed); }
        if clip.freeze { return i64::MAX / 4; }
        self.whole_frames(clip.clip_time_at_source_offset(media_length - clip.source_start + Time(64)))
    }

    /// How many whole frames the clip's start can move earlier before its media runs out.
    pub(crate) fn frames_before(&self, clip: &Clip, media_length: Time) -> i64 {
        if !clip.is_remapped() { return self.frames_in(clip.source_start, clip.speed); }
        if clip.freeze { return i64::MAX / 4; }
        let room = if clip.reversed { media_length - clip.source_start - clip.source_duration() } else { clip.source_start };
        self.whole_frames(Time::ZERO - clip.clip_time_at_source_offset(Time::ZERO - room - Time(64)))
    }

    /// The clip's group, with the media length of each clip that plays a piece of a file (None for pictures, titles
    /// and freeze frames, whose timing these edits leave alone).
    fn timed_group(&self, clip_id: Id) -> EditResult<Vec<(At, Option<Time>)>> {
        Ok(self.unlocked_group(clip_id)?.into_iter().map(|at| {
            let clip = &self.tracks[at.0].clips[at.1];
            (at, if clip.freeze { None } else { self.source_length(clip) })
        }).collect())
    }

    /// Changes how a clip group plays its media (`change`, on each clip that plays a piece of a file), keeping the
    /// same piece of the media: the length follows. Linked clips keep one length (the shortest any of them can
    /// have). Later clips make room when it gets longer.
    pub(crate) fn retime(&mut self, clip_id: Id, change: impl Fn(&mut Clip)) -> EditResult<Clip> {
        let group = self.timed_group(clip_id)?;
        let frame = self.frame();
        let mut changed: Vec<Option<Clip>> = vec![];
        for &(at, length) in &group {
            let mut clip = self.tracks[at.0].clips[at.1].clone();
            let Some(length) = length else { changed.push(None); continue };
            let source = clip.source_duration();
            change(&mut clip);
            let wanted = self.settings.frame_rate.snap(clip.timeline_duration_for_source(source));
            let fits = Time(self.frames_from_source_start(&clip, length).min(i64::MAX / 4 / frame.0) * frame.0);
            // Not even a frame of the media left at this speed.
            if fits < frame && clip.is_remapped() { return Err(EditError::OutOfRange); }
            clip.duration = frame.max(wanted.min(fits));
            if !clip.is_remapped() && clip.source_duration() > length - clip.source_start + Time(64) {
                // One frame at this speed is more than the media has left: a touch slower (as set_speed).
                clip.speed = Project::SPEED_MIN.max((length - clip.source_start).0 as f64 / clip.duration.0 as f64);
            }
            changed.push(Some(clip));
        }
        let Some(duration) = changed.iter().flatten().map(|c| c.duration).min() else {
            return Ok(self.tracks[group[0].0 .0].clips[group[0].0 .1].clone());
        };
        let old_end = self.tracks[group[0].0 .0].clips[group[0].0 .1].end();
        self.transact(|p| {
            let mut overlap = Time::ZERO;
            for (i, &((t, c), _)) in group.iter().enumerate() {
                let mut clip = changed[i].clone().unwrap_or_else(|| p.tracks[t].clips[c].clone());
                if clip.duration != duration {
                    // A reversed clip that plays less of its piece still ends on the piece's first moment.
                    clip.rewindow(Time::ZERO, duration);
                    clip.duration = duration;
                }
                p.clamp_fades(&mut clip);
                let end = clip.end();
                p.tracks[t].clips[c] = clip;
                if let Some(next) = p.tracks[t].clips.get(c + 1) { overlap = overlap.max(end - next.start); }
            }
            if overlap > Time::ZERO {
                let ts: BTreeSet<usize> = group.iter().map(|g| g.0 .0).collect();
                p.ripple_shift(&ts, old_end, overlap)?;
            }
            Ok(p.tracks[group[0].0 .0].clips[group[0].0 .1].clone())
        })
    }

    // MARK: Speed ramps

    /// Gives a clip (and its linked clips, so picture and sound stay in sync) a speed ramp. Key times are read on
    /// the clip as it plays now: each key stays on the picture it was put on, at its new speed. The clip keeps the
    /// same piece of its media, so its length changes; later clips make room. Speeds are kept in range; keys less
    /// than half a frame apart count as one (the later one wins). No keys clears the ramp.
    pub fn set_speed_ramp(&mut self, clip_id: Id, keys: &[SpeedKey]) -> EditResult<Clip> {
        if !keys.iter().all(|k| k.speed.is_finite()) { return Err(EditError::OutOfRange); }
        if keys.is_empty() { return self.clear_speed_ramp(clip_id); }
        let mut sorted = keys.to_vec();
        sorted.sort_by_key(|k| k.time);
        let frame = self.frame();
        let mut cleaned: Vec<SpeedKey> = vec![];
        for mut key in sorted {
            key.speed = smin(smax(key.speed, Project::SPEED_MIN), Project::SPEED_MAX);
            key.easing = key.easing.normalized();
            match cleaned.last_mut() {
                Some(last) if (key.time - last.time).0 * 2 < frame.0 => *last = key,
                _ => cleaned.push(key),
            }
        }
        self.retime(clip_id, |clip| {
            // Each key on the picture the clip shows at its time now.
            let points: Vec<(Time, f64, Easing)> = cleaned.iter().map(|k| (clip.source_offset(k.time), k.speed, k.easing)).collect();
            clip.speed_ramp = Some(Clip::keys_anchored_at(&points));
        })
    }

    /// Back to one steady speed (the speed it had before the ramp), keeping the same piece of the media.
    pub fn clear_speed_ramp(&mut self, clip_id: Id) -> EditResult<Clip> { self.retime(clip_id, |clip| clip.speed_ramp = None) }

    /// A ready-made ramp, relative to the clip's steady speed. `time` is the timeline time the slow-mo hit slows
    /// down for (the clip's middle when None or outside the clip). Replaces any ramp the clip has.
    pub fn apply_speed_ramp_preset(&mut self, preset: SpeedRampPreset, clip_id: Id, time: Option<Time>) -> EditResult<Clip> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let base = clip.speed;
        let v = |x: f64| smin(smax(base * x, Project::SPEED_MIN), Project::SPEED_MAX);
        let total = clip.source_duration();
        let share = |x: f64| total.scaled(x);
        let points: Vec<(Time, f64, Easing)> = match preset {
            SpeedRampPreset::RampUp => vec![(Time::ZERO, v(1.0), Easing::EaseInOut), (total, v(3.0), Easing::EaseInOut)],
            SpeedRampPreset::RampDown => vec![(Time::ZERO, v(3.0), Easing::EaseInOut), (total, v(1.0), Easing::EaseInOut)],
            SpeedRampPreset::SpeedUpMiddle => vec![(Time::ZERO, v(1.0), Easing::EaseInOut), (share(0.3), v(4.0), Easing::Linear),
                (share(0.7), v(4.0), Easing::EaseInOut), (total, v(1.0), Easing::EaseInOut)],
            SpeedRampPreset::SlowMoHit => {
                let hit = match time {
                    Some(t) if t > clip.start && t < clip.end() => clip.source_offset(self.settings.frame_rate.snap(t) - clip.start),
                    _ => share(0.5),
                };
                // Media seconds: about half a second of easing each way, a quarter second of media slow around the
                // hit. Keys may fall outside the clip: they still shape the curve.
                let ease = Time::seconds(0.6 * base);
                let slow = Time::seconds(0.125 * base);
                vec![(hit - slow - ease, v(2.5), Easing::EaseInOut), (hit - slow, v(0.25), Easing::Linear),
                     (hit + slow, v(0.25), Easing::EaseInOut), (hit + slow + ease, v(2.5), Easing::EaseInOut)]
            }
        };
        self.retime(clip_id, |clip| clip.speed_ramp = Some(Clip::keys_anchored_at(&points)))
    }

    // MARK: Reverse, slow motion and freeze frames

    /// Plays a clip (and its linked clips: the sound runs backwards too) backwards, or forwards again. Same place,
    /// length and piece of the media. Pictures, titles and freeze frames are left as they are.
    pub fn set_reversed(&mut self, clip_id: Id, on: bool) -> EditResult<Clip> {
        let group = self.timed_group(clip_id)?;
        for &((t, c), length) in &group {
            if length.is_some() { self.tracks[t].clips[c].reversed = on; }
        }
        Ok(self.tracks[group[0].0 .0].clips[group[0].0 .1].clone())
    }

    /// How a clip is drawn where it plays slower than its media's frame rate. Only the picture.
    pub fn set_slow_motion_quality(&mut self, clip_id: Id, quality: SlowMotionQuality) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        self.tracks[t].clips[c].slow_motion_quality = quality;
        Ok(())
    }

    /// Holds the frame at a timeline time for `duration`: the video clip there (`clip_id`, else the clip on the
    /// highest video track that isn't locked or hidden) is cut at that time and a still of that frame put in
    /// between; what comes after moves later, and so does what is linked to it. The still has the clip's look, no
    /// sound and no link. Gives the still.
    pub fn freeze_frame(&mut self, time: Time, duration: Time, clip_id: Option<Id>) -> EditResult<Clip> {
        let rate = self.settings.frame_rate;
        let cut = rate.snap(time);
        let length = self.frame().max(rate.snap(duration));
        let mut target = clip_id;
        if target.is_none() {
            for track in self.tracks.iter().rev() {
                if track.kind != TrackKind::Video || track.locked || track.hidden { continue; }
                if let Some(clip) = track.clip_at(cut) {
                    if self.media_item(clip.media_id).map(|m| m.kind) == Some(MediaKind::Video) && !clip.freeze {
                        target = Some(clip.id);
                        break;
                    }
                }
            }
        }
        let id = target.ok_or(EditError::NoSuchClip)?;
        let (t, c) = self.located(id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let clip = self.tracks[t].clips[c].clone();
        let item = match self.media_item(clip.media_id) {
            Some(item) if item.kind == MediaKind::Video && !clip.freeze => item.clone(),
            _ => return Err(EditError::WrongTrackKind),
        };
        if !(cut >= clip.start && cut < clip.end()) { return Err(EditError::OutOfRange); }
        let media_frame = item.frame_rate.map(|r| r.frame()).unwrap_or(self.frame()).min(item.duration);
        // The frame on screen at the cut. Reversed, the time shown is the end of the frame on screen.
        let mut shown = clip.source_time(cut);
        if clip.reversed { shown -= media_frame; }
        shown = shown.max(Time::ZERO).min((item.duration - media_frame).max(Time::ZERO));
        self.transact(|p| {
            if cut > clip.start { p.split(id, cut)?; }
            let mut still = clip.clone();
            still.id = Id::new();
            still.renew_effect_ids();
            still.start = cut;
            still.duration = length;
            still.source_start = shown;
            still.speed = 1.0;
            still.speed_ramp = None;
            still.reversed = false;
            still.freeze = true;
            still.muted = true;
            still.audio_effects.clear();
            still.fade_in = Time::ZERO;
            still.fade_out = Time::ZERO;
            still.transition_in = None;
            still.link_id = None;
            // Room is made from the cut on, on this track and on the tracks of what is linked to what moves.
            p.ripple_shift(&[t].into_iter().collect(), cut, length)?;
            p.tracks[t].clips.push(still.clone());
            p.tracks[t].clips.sort_by_key(|c| c.start);
            Ok(still)
        })
    }

    // MARK: Checking

    pub(crate) fn remap_problems(clip: &Clip, media_length: Option<Time>) -> Vec<String> {
        let mut out = vec![];
        if let Some(keys) = &clip.speed_ramp {
            if keys.is_empty() { out.push("an empty speed ramp".into()) }
            if keys.windows(2).any(|w| w[0].time >= w[1].time) { out.push("speed ramp keys out of order".into()) }
            if keys.iter().any(|k| !k.speed.is_finite() || k.speed < Project::SPEED_MIN || k.speed > Project::SPEED_MAX) {
                out.push("speed ramp key outside the speed range".into())
            }
        }
        if clip.freeze {
            if clip.speed_ramp.is_some() || clip.reversed { out.push("a freeze frame with a ramp or reversed".into()) }
            if clip.link_id.is_some() { out.push("a linked freeze frame".into()) }
            if let Some(length) = media_length { if clip.source_start >= length { out.push("a freeze frame past its media".into()) } }
        }
        out
    }
}
