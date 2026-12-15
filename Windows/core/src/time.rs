//! Time as whole flicks (1/705 600 000 s), as in Core/Sources/EditorCore/Time.swift.

use serde::{Deserialize, Serialize};
use std::ops::{Add, AddAssign, Neg, Sub, SubAssign};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Time(pub i64);

impl Time {
    pub const PER_SECOND: i64 = 705_600_000;
    pub const ZERO: Time = Time(0);

    pub fn seconds(s: f64) -> Time { Time((s * Self::PER_SECOND as f64).round() as i64) }
    pub fn as_seconds(self) -> f64 { self.0 as f64 / Self::PER_SECOND as f64 }
    /// Swift's `scaled(by:)`: rounded half away from zero, as `f64::round` does.
    pub fn scaled(self, factor: f64) -> Time { Time((self.0 as f64 * factor).round() as i64) }
    /// Within `low...high`; `low` when the range is empty.
    pub fn clamped(self, low: Time, high: Time) -> Time {
        if high < low { low } else { self.max(low).min(high) }
    }
}

impl Add for Time { type Output = Time; fn add(self, o: Time) -> Time { Time(self.0 + o.0) } }
impl Sub for Time { type Output = Time; fn sub(self, o: Time) -> Time { Time(self.0 - o.0) } }
impl Neg for Time { type Output = Time; fn neg(self) -> Time { Time(-self.0) } }
impl AddAssign for Time { fn add_assign(&mut self, o: Time) { self.0 += o.0 } }
impl SubAssign for Time { fn sub_assign(&mut self, o: Time) { self.0 -= o.0 } }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TimeRange {
    pub start: Time,
    pub duration: Time,
}

impl TimeRange {
    pub fn new(start: Time, duration: Time) -> Self { TimeRange { start, duration } }
    pub fn end(&self) -> Time { self.start + self.duration }
    pub fn contains(&self, t: Time) -> bool { t >= self.start && t < self.end() }
    pub fn overlaps(&self, o: &TimeRange) -> bool { self.start < o.end() && o.start < self.end() }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize)]
pub struct FrameRate {
    pub numerator: i64,
    pub denominator: i64,
}

impl<'de> Deserialize<'de> for FrameRate {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { numerator: i64, denominator: i64 }
        let r = Raw::deserialize(d)?;
        Ok(FrameRate::new(r.numerator, r.denominator))
    }
}

impl FrameRate {
    pub fn new(numerator: i64, denominator: i64) -> Self {
        FrameRate { numerator: numerator.max(1), denominator: denominator.max(1) }
    }
    pub const FPS24: FrameRate = FrameRate { numerator: 24, denominator: 1 };
    pub const FPS25: FrameRate = FrameRate { numerator: 25, denominator: 1 };
    pub const FPS30: FrameRate = FrameRate { numerator: 30, denominator: 1 };
    pub const FPS50: FrameRate = FrameRate { numerator: 50, denominator: 1 };
    pub const FPS60: FrameRate = FrameRate { numerator: 60, denominator: 1 };
    pub const NTSC24: FrameRate = FrameRate { numerator: 24000, denominator: 1001 };
    pub const NTSC30: FrameRate = FrameRate { numerator: 30000, denominator: 1001 };
    pub const NTSC60: FrameRate = FrameRate { numerator: 60000, denominator: 1001 };
    /// The rates a project can have, slowest first.
    pub const STANDARD: [FrameRate; 8] =
        [Self::NTSC24, Self::FPS24, Self::FPS25, Self::NTSC30, Self::FPS30, Self::FPS50, Self::NTSC60, Self::FPS60];

    pub fn per_second(&self) -> f64 { self.numerator as f64 / self.denominator as f64 }
    /// One frame's length.
    pub fn frame(&self) -> Time { Time((Time::PER_SECOND * self.denominator / self.numerator).max(1)) }
    pub fn frame_index(&self, t: Time) -> i64 { (t.0 as f64 / self.frame().0 as f64).floor() as i64 }
    pub fn snap(&self, t: Time) -> Time {
        let f = self.frame().0;
        Time((t.0 as f64 / f as f64).round() as i64 * f)
    }
    pub fn floor(&self, t: Time) -> Time {
        let f = self.frame().0;
        Time((t.0 as f64 / f as f64).floor() as i64 * f)
    }
    pub fn ceil(&self, t: Time) -> Time {
        let f = self.frame().0;
        Time((t.0 as f64 / f as f64).ceil() as i64 * f)
    }
    /// The standard rate nearest to a file's own.
    pub fn nearest_standard(fps: f64) -> FrameRate {
        if !fps.is_finite() || fps <= 0.0 { return Self::FPS30; }
        let mut best = Self::STANDARD[0];
        for r in Self::STANDARD {
            if (r.per_second() - fps).abs() < (best.per_second() - fps).abs() { best = r; }
        }
        best
    }
    /// Hours:minutes:seconds:frames.
    pub fn timecode(&self, t: Time) -> String {
        let index = self.frame_index(t.max(Time::ZERO));
        let per = (self.per_second().round() as i64).max(1);
        let (frames, secs) = (index % per, index / per);
        format!("{:02}:{:02}:{:02}:{:02}", secs / 3600, secs / 60 % 60, secs % 60, frames)
    }
}
