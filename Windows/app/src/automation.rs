//! Mixer automation as in Premiere's Audio Track Mixer: each track or submix strip has a mode, and moving its
//! fader or pan while playing writes the moves as keyframes in timeline time.
//!
//! - Off: the keyframes are ignored (the fader is what it shows).
//! - Read: the fader follows the keyframes; touching it changes nothing written.
//! - Write: from the start of playback to its stop, whatever the control does is written (still: its value).
//! - Touch: written only while the control is held; on release the keyframes already there take over again.
//! - Latch: written from the first touch until playback stops, holding the last value after release.
//!
//! A pass (one playback) gathers points here; when it ends, its stretches are thinned and handed over as one undo
//! step. Where they are kept is the core's business (`Pass::finish` gives what to write).

use editor_core::{Time, TimeRange};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Mode {
    #[default]
    Off,
    Read,
    Write,
    Touch,
    Latch,
}

impl Mode {
    pub const ALL: [Mode; 5] = [Mode::Off, Mode::Read, Mode::Write, Mode::Touch, Mode::Latch];

    pub fn title(self) -> &'static str {
        match self {
            Mode::Off => "Off",
            Mode::Read => "Read",
            Mode::Write => "Write",
            Mode::Touch => "Touch",
            Mode::Latch => "Latch",
        }
    }

    pub fn summary(self) -> &'static str {
        match self {
            Mode::Off => "Keyframes are ignored: the fader stays where it is set.",
            Mode::Read => "The fader follows its keyframes while playing.",
            Mode::Write => "While playing, everything the fader does is written, from start to stop.",
            Mode::Touch => "While playing, moves are written only while you hold the fader.",
            Mode::Latch => "While playing, moves are written from the first touch until playback stops.",
        }
    }

    /// Whether the written keyframes drive the control while playing.
    pub fn reads(self) -> bool { self != Mode::Off }

    /// Whether a pass in this mode can write.
    pub fn writes(self) -> bool { matches!(self, Mode::Write | Mode::Touch | Mode::Latch) }
}

/// One stretch written in a pass: the timeline range it replaces and its points, in time order.
#[derive(Clone, Debug, PartialEq)]
pub struct Stretch {
    pub range: TimeRange,
    pub points: Vec<(Time, f64)>,
}

/// One control's moves during one playback.
#[derive(Clone, Debug)]
pub struct Pass {
    mode: Mode,
    /// How far apart two values may be and still count as the same (for thinning).
    tolerance: f64,
    held: bool,
    /// Writing now, and the stretch being written.
    open: Option<Vec<(Time, f64)>>,
    done: Vec<Vec<(Time, f64)>>,
    /// The control's value now (what Latch holds after release, what Write writes when untouched).
    value: f64,
    last: Option<Time>,
}

impl Pass {
    /// Starts a pass at the playhead with the control's value there.
    pub fn start(mode: Mode, at: Time, value: f64, tolerance: f64) -> Pass {
        let mut p = Pass { mode, tolerance, held: false, open: None, done: vec![], value, last: None };
        if mode == Mode::Write { p.open = Some(vec![(at, value)]); }
        p.last = Some(at);
        p
    }

    pub fn mode(&self) -> Mode { self.mode }

    /// Whether the control's value now comes from this pass (written), not from the keyframes.
    pub fn is_writing(&self) -> bool { self.open.is_some() }

    /// The control was grabbed at `at`.
    pub fn grab(&mut self, at: Time) {
        self.held = true;
        if matches!(self.mode, Mode::Touch | Mode::Latch) && self.open.is_none() {
            self.open = Some(vec![(at, self.value)]);
        }
    }

    /// The control was let go at `at`: Touch stops writing there.
    pub fn release(&mut self, at: Time) {
        self.held = false;
        if self.mode == Mode::Touch {
            if let Some(mut s) = self.open.take() {
                Self::push(&mut s, at, self.value);
                self.done.push(s);
            }
        }
    }

    /// The control's value at `at` (each frame while playing, moved or not).
    pub fn sample(&mut self, at: Time, value: f64) {
        // Playback jumped back (a loop or a seek): what was written so far is one stretch, a new one starts.
        if self.last.is_some_and(|l| at < l) {
            if let Some(s) = self.open.take() {
                self.done.push(s);
                if self.mode == Mode::Write || self.held || self.mode == Mode::Latch { self.open = Some(vec![]); }
            }
        }
        self.last = Some(at);
        if self.held || self.mode == Mode::Write { self.value = value; }
        let v = self.value;
        if let Some(s) = self.open.as_mut() { Self::push(s, at, v); }
    }

    fn push(s: &mut Vec<(Time, f64)>, at: Time, v: f64) {
        match s.last() {
            Some(&(t, _)) if t >= at => {
                if let Some(last) = s.last_mut() { if last.0 == at { last.1 = v; } }
            }
            _ => s.push((at, v)),
        }
    }

    /// Playback stopped at `at`: the stretches written, thinned. Empty when nothing was written.
    pub fn finish(mut self, at: Time) -> Vec<Stretch> {
        if let Some(mut s) = self.open.take() {
            Self::push(&mut s, at, self.value);
            self.done.push(s);
        }
        self.done
            .into_iter()
            .filter(|s| s.len() >= 2)
            .map(|s| {
                let (a, b) = (s[0].0, s[s.len() - 1].0);
                Stretch { range: TimeRange::new(a, b - a), points: thin(&s, self.tolerance) }
            })
            .collect()
    }
}

/// Fewer points for the same line: keeps the ends and every point the straight line between its neighbours kept
/// would miss by more than `tolerance` (Ramer–Douglas–Peucker, on the value).
pub fn thin(points: &[(Time, f64)], tolerance: f64) -> Vec<(Time, f64)> {
    if points.len() <= 2 { return points.to_vec(); }
    let mut keep = vec![false; points.len()];
    keep[0] = true;
    keep[points.len() - 1] = true;
    let mut todo = vec![(0usize, points.len() - 1)];
    while let Some((a, b)) = todo.pop() {
        if b <= a + 1 { continue; }
        let (ta, va) = (points[a].0 .0 as f64, points[a].1);
        let (tb, vb) = (points[b].0 .0 as f64, points[b].1);
        let mut worst = (0.0f64, a);
        for (i, &(t, v)) in points.iter().enumerate().take(b).skip(a + 1) {
            let f = if tb > ta { (t.0 as f64 - ta) / (tb - ta) } else { 0.0 };
            let miss = (v - (va + (vb - va) * f)).abs();
            if miss > worst.0 { worst = (miss, i); }
        }
        if worst.0 > tolerance {
            keep[worst.1] = true;
            todo.push((a, worst.1));
            todo.push((worst.1, b));
        }
    }
    points.iter().zip(keep).filter(|(_, k)| *k).map(|(p, _)| *p).collect()
}

/// How close two fader values must be to count as one when thinning: a quarter of a dB, as a linear gain near
/// unity.
pub const VOLUME_TOLERANCE: f64 = 0.03;
/// For a pan (−1…1).
pub const PAN_TOLERANCE: f64 = 0.01;

#[cfg(test)]
mod tests {
    use super::*;

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn thinning_keeps_the_shape_and_drops_the_straight_parts() {
        let line: Vec<(Time, f64)> = (0..=100).map(|i| (s(i as f64 / 10.0), i as f64 / 100.0)).collect();
        assert_eq!(thin(&line, 0.001), vec![line[0], line[100]], "a straight ramp is its two ends");
        let mut bend = line.clone();
        for p in bend.iter_mut().skip(50) { p.1 = 0.5; }
        let t = thin(&bend, 0.001);
        assert_eq!(t, vec![bend[0], bend[50], bend[100]]);
        assert_eq!(thin(&line[..2], 0.1), line[..2].to_vec());
    }

    #[test]
    fn write_writes_the_whole_pass() {
        let mut p = Pass::start(Mode::Write, s(0.0), 1.0, 0.0);
        p.sample(s(1.0), 1.0);
        p.sample(s(2.0), 0.5);
        let out = p.finish(s(3.0));
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].range, TimeRange::new(s(0.0), s(3.0)));
        assert_eq!(out[0].points, vec![(s(0.0), 1.0), (s(1.0), 1.0), (s(2.0), 0.5), (s(3.0), 0.5)]);
    }

    #[test]
    fn touch_writes_only_while_held_and_latch_holds_until_the_stop() {
        let mut p = Pass::start(Mode::Touch, s(0.0), 1.0, 0.0);
        p.sample(s(1.0), 1.0);
        p.grab(s(2.0));
        assert!(p.is_writing());
        p.sample(s(2.5), 0.25);
        p.release(s(3.0));
        assert!(!p.is_writing());
        p.sample(s(4.0), 0.9);
        let out = p.finish(s(5.0));
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].range, TimeRange::new(s(2.0), s(1.0)));

        let mut p = Pass::start(Mode::Latch, s(0.0), 1.0, 0.0);
        assert!(!p.is_writing());
        p.grab(s(1.0));
        p.sample(s(1.5), 0.5);
        p.release(s(2.0));
        p.sample(s(3.0), 0.8); // the keyframes' value now, not written: it holds 0.5
        let out = p.finish(s(4.0));
        assert_eq!(out[0].range, TimeRange::new(s(1.0), s(3.0)));
        assert_eq!(out[0].points.last(), Some(&(s(4.0), 0.5)));
    }

    #[test]
    fn read_and_off_never_write() {
        for mode in [Mode::Off, Mode::Read] {
            let mut p = Pass::start(mode, s(0.0), 1.0, 0.0);
            p.grab(s(1.0));
            p.sample(s(1.5), 0.2);
            p.release(s(2.0));
            assert!(p.finish(s(3.0)).is_empty());
        }
    }

    #[test]
    fn a_jump_back_splits_the_pass() {
        let mut p = Pass::start(Mode::Write, s(5.0), 1.0, 0.0);
        p.sample(s(6.0), 0.5);
        p.sample(s(1.0), 0.5);
        p.sample(s(2.0), 0.7);
        let out = p.finish(s(2.5));
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].range, TimeRange::new(s(5.0), s(1.0)));
        assert_eq!(out[1].range, TimeRange::new(s(1.0), s(1.5)));
    }
}
