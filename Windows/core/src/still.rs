//! Moving pictures (animated GIF, APNG, animated WebP), as in Core/Sources/EditorCore/StillAnimation.swift: pictures
//! whose frames play by the clip's own clock, looping as the file says.

use crate::model::{Clip, Project};
use crate::time::Time;
use serde::{Deserialize, Deserializer, Serialize};

/// The frame timing of a moving picture.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StillAnimation {
    /// How long each frame shows, in order.
    pub frame_durations: Vec<Time>,
    /// How many times it plays; 0 for ever. After the last time its last frame stays.
    pub loop_count: i64,
}

impl StillAnimation {
    /// Browsers show frames given no time (or almost none) for a tenth of a second; so does this.
    pub const SHORTEST_FRAME: Time = Time(Time::PER_SECOND / 50);
    pub const STAND_IN: Time = Time(Time::PER_SECOND / 10);

    pub fn new(frame_durations: Vec<Time>, loop_count: i64) -> StillAnimation {
        StillAnimation {
            frame_durations: frame_durations.into_iter().map(|d| if d < Self::SHORTEST_FRAME { Self::STAND_IN } else { d }).collect(),
            loop_count: loop_count.max(0),
        }
    }
    pub fn frame_count(&self) -> usize { self.frame_durations.len() }
    /// One time through.
    pub fn loop_length(&self) -> Time { Time(self.frame_durations.iter().map(|d| d.0).sum()) }
    /// It moves at all (more than one frame).
    pub fn is_animated(&self) -> bool { self.frame_durations.len() > 1 && self.loop_length() > Time::ZERO }

    /// The frame shown a time into the animation (negative: the first).
    pub fn frame_index(&self, time: Time) -> usize {
        if !self.is_animated() || time <= Time::ZERO { return 0; }
        let lp = self.loop_length().0;
        if self.loop_count > 0 && time.0 / lp >= self.loop_count { return self.frame_durations.len() - 1; }
        let mut t = time.0 % lp;
        for (i, d) in self.frame_durations.iter().enumerate() {
            if t < d.0 { return i; }
            t -= d.0;
        }
        self.frame_durations.len() - 1
    }
}

impl<'de> Deserialize<'de> for StillAnimation {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw { frame_durations: Option<Vec<Time>>, loop_count: Option<i64> }
        let r = Raw::deserialize(d)?;
        Ok(StillAnimation::new(r.frame_durations.unwrap_or_default(), r.loop_count.unwrap_or(0)))
    }
}

impl Project {
    /// The frame of a moving picture a clip shows at a timeline time (0 for anything else).
    pub fn animation_frame(&self, clip: &Clip, time: Time) -> usize {
        match self.media_item(clip.media_id).and_then(|m| m.animation()) {
            Some(a) => a.frame_index(clip.source_time(time)),
            None => 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_loop_and_stop_after_their_count() {
        let tenth = Time(Time::PER_SECOND / 10);
        let a = StillAnimation::new(vec![tenth, Time(1), tenth], 2);
        assert_eq!(a.frame_durations[1], StillAnimation::STAND_IN);
        assert_eq!(a.frame_index(Time(-5)), 0);
        assert_eq!(a.frame_index(tenth), 1);
        assert_eq!(a.frame_index(Time(tenth.0 * 4)), 1);
        assert_eq!(a.frame_index(Time(tenth.0 * 7)), 2);
        assert!(!StillAnimation::new(vec![tenth], 0).is_animated());
    }
}
