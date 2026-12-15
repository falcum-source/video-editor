//! Mixing the export's sound: each heard clip's file is decoded once from start to end, played at its speed
//! (resampled to 48 kHz by straight-line interpolation between samples), shaped by its loudness and added up.

use super::plan::{Envelope, FLICKS_PER_SAMPLE};
use editor_core::{Clip, Time};

/// A file's sound, decoded in order.
pub trait SoundSource {
    /// Samples per second of what `read` gives.
    fn rate(&self) -> u32;
    /// The next piece: the index of its first sample (counted from the file's start, at `rate`) and its samples,
    /// stereo, left and right in turn. None at the end (or on a read error, which is taken as the end).
    fn read(&mut self) -> Option<(i64, Vec<f32>)>;
}

/// One clip's sound being mixed.
pub struct ClipSound {
    source: Box<dyn SoundSource>,
    rate: f64,
    /// Decoded stereo samples, the first being the file's sample `buffer_start`.
    buffer: Vec<f32>,
    buffer_start: i64,
    ended: bool,
    envelope: Envelope,
    start: Time,
    source_start: Time,
    speed: f64,
}

impl ClipSound {
    pub fn new(source: Box<dyn SoundSource>, clip: &Clip, envelope: Envelope) -> ClipSound {
        let rate = source.rate().max(1) as f64;
        ClipSound {
            source, rate, buffer: vec![], buffer_start: 0, ended: false, envelope,
            start: clip.start, source_start: clip.source_start, speed: if clip.speed > 0.0 { clip.speed } else { 1.0 },
        }
    }

    /// Done with: nothing of it is heard from this 48 kHz sample on.
    pub fn finished_by(&self, sample: i64) -> bool { sample * FLICKS_PER_SAMPLE >= self.envelope.last.0 }

    fn buffer_end(&self) -> i64 { self.buffer_start + (self.buffer.len() / 2) as i64 }

    /// Reads until the file's sample `index` is decoded (or the file ends).
    fn fill_to(&mut self, index: i64) {
        while !self.ended && self.buffer_end() <= index {
            let Some((first, samples)) = self.source.read() else { self.ended = true; break };
            if self.buffer.is_empty() {
                self.buffer_start = first;
                self.buffer.extend_from_slice(&samples[..samples.len() & !1]);
                continue;
            }
            let end = self.buffer_end();
            // A piece that starts later leaves silence; one that overlaps what is there loses its overlap.
            if first > end { self.buffer.resize(self.buffer.len() + 2 * (first - end) as usize, 0.0); }
            let skip = ((end - first).max(0) as usize * 2).min(samples.len() & !1);
            self.buffer.extend_from_slice(&samples[skip..samples.len() & !1]);
        }
    }

    fn sample(&self, index: i64) -> (f32, f32) {
        if index < self.buffer_start || index >= self.buffer_end() { return (0.0, 0.0); }
        let i = (index - self.buffer_start) as usize * 2;
        (self.buffer[i], self.buffer[i + 1])
    }

    /// Adds this clip's sound to `out` (stereo), whose first sample is the timeline's 48 kHz sample `first`.
    pub fn mix_into(&mut self, out: &mut [f32], first: i64) {
        let mut lowest = i64::MAX;
        for (i, pair) in out.as_chunks_mut::<2>().0.iter_mut().enumerate() {
            let t = Time((first + i as i64) * FLICKS_PER_SAMPLE);
            let gain = self.envelope.gain(t) as f32;
            if gain <= 0.0 { continue; }
            // Where in the file this sample falls, in the file's samples.
            let pos = (self.source_start.0 as f64 + (t - self.start).0 as f64 * self.speed) / Time::PER_SECOND as f64 * self.rate;
            if pos < 0.0 { continue; }
            let index = pos.floor() as i64;
            let frac = (pos - index as f64) as f32;
            self.fill_to(index + 1);
            lowest = lowest.min(index);
            let (l0, r0) = self.sample(index);
            let (l1, r1) = self.sample(index + 1);
            pair[0] += (l0 + (l1 - l0) * frac) * gain;
            pair[1] += (r0 + (r1 - r0) * frac) * gain;
        }
        // What has been played won't be needed again.
        if lowest != i64::MAX {
            let drop = (lowest - 1 - self.buffer_start).clamp(0, (self.buffer.len() / 2) as i64) as usize;
            if drop > 4096 {
                self.buffer.drain(..drop * 2);
                self.buffer_start += drop as i64;
            }
        }
    }
}

/// Stereo float samples as 16-bit, the encoder's input; anything louder than full scale is clipped.
pub fn to_pcm16(mix: &[f32], out: &mut Vec<i16>) {
    out.clear();
    out.extend(mix.iter().map(|&s| (s.clamp(-1.0, 1.0) * 32767.0).round() as i16));
}

/// Interleaved samples with any number of channels as stereo: mono is copied to both sides, more than two
/// channels keep the front left and right.
pub fn to_stereo(samples: &[f32], channels: usize, out: &mut Vec<f32>) {
    out.clear();
    match channels {
        0 => {}
        1 => out.extend(samples.iter().flat_map(|&s| [s, s])),
        2 => out.extend_from_slice(samples),
        n => out.extend(samples.chunks_exact(n).flat_map(|c| [c[0], c[1]])),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::plan::sample_index;

    /// A file whose left channel counts samples (sample i is i/1000) and right is minus that, given in pieces.
    struct Ramp { rate: u32, next: i64, end: i64, piece: i64 }
    impl SoundSource for Ramp {
        fn rate(&self) -> u32 { self.rate }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> {
            if self.next >= self.end { return None; }
            let first = self.next;
            let n = self.piece.min(self.end - first);
            self.next += n;
            Some((first, (first..first + n).flat_map(|i| [i as f32 / 1000.0, -(i as f32) / 1000.0]).collect()))
        }
    }

    fn clip(start: f64, len: f64, source_start: f64, speed: f64) -> Clip {
        let mut c = Clip::new(Default::default(), Time::seconds(start), Time::seconds(len));
        c.source_start = Time::seconds(source_start);
        c.speed = speed;
        c
    }

    fn mix(c: &Clip, source: Ramp, first: i64, n: usize) -> Vec<f32> {
        let env = Envelope::new(c, None, None).unwrap();
        let mut s = ClipSound::new(Box::new(source), c, env);
        let mut out = vec![0.0; n * 2];
        s.mix_into(&mut out, first);
        out
    }

    #[test]
    fn plays_from_its_place_in_the_file() {
        let c = clip(1.0, 1.0, 0.5, 1.0);
        let out = mix(&c, Ramp { rate: 48_000, next: 0, end: 1_000_000, piece: 1000 }, 47_999, 3);
        // The first sample is before the clip: silent. Then the file's sample at 0.5 s.
        assert_eq!(out[0], 0.0);
        assert!((out[2] - 24.0).abs() < 1e-3, "{}", out[2]);
        assert!((out[3] + 24.0).abs() < 1e-3);
        assert!((out[4] - 24.001).abs() < 1e-3);
    }

    #[test]
    fn other_rates_and_speeds_are_resampled() {
        // 24 kHz file at double speed: one file sample per output sample.
        let c = clip(0.0, 1.0, 0.0, 2.0);
        let out = mix(&c, Ramp { rate: 24_000, next: 0, end: 100_000, piece: 333 }, 0, 4);
        assert!((out[2] - 0.001).abs() < 1e-5 && (out[6] - 0.003).abs() < 1e-5);
        // 96 kHz at half speed: also one to one.
        let c = clip(0.0, 1.0, 0.0, 0.5);
        let out = mix(&c, Ramp { rate: 96_000, next: 0, end: 100_000, piece: 100 }, 0, 4);
        assert!((out[6] - 0.003).abs() < 1e-5);
        // 44.1 kHz: in between samples.
        let c = clip(0.0, 1.0, 0.0, 1.0);
        let out = mix(&c, Ramp { rate: 44_100, next: 0, end: 100_000, piece: 100 }, 0, 49);
        assert!((out[96] - 0.0441).abs() < 1e-5, "{}", out[96]);
    }

    #[test]
    fn a_short_file_ends_in_silence_and_seeks_may_land_late() {
        let c = clip(0.0, 1.0, 0.0, 1.0);
        let out = mix(&c, Ramp { rate: 48_000, next: 0, end: 2, piece: 1 }, 0, 4);
        assert_eq!(&out[4..], &[0.0, 0.0, 0.0, 0.0]);
        let out = mix(&c, Ramp { rate: 48_000, next: 2, end: 10, piece: 4 }, 0, 4);
        assert_eq!(out[0], 0.0);
        assert!((out[4] - 0.002).abs() < 1e-6);
    }

    #[test]
    fn long_mixes_stay_right_after_dropping_what_was_played() {
        let c = clip(0.0, 10.0, 0.0, 1.0);
        let env = Envelope::new(&c, None, None).unwrap();
        let mut s = ClipSound::new(Box::new(Ramp { rate: 48_000, next: 0, end: 480_000, piece: 1024 }), &c, env);
        let mut first = 0;
        for _ in 0..100 {
            let mut out = vec![0.0; 1600 * 2];
            s.mix_into(&mut out, first);
            assert!((out[0] - first as f32 / 1000.0).abs() < 1e-3);
            first += 1600;
        }
        assert!(s.buffer.len() < 48_000);
        assert!(s.finished_by(sample_index(Time::seconds(10.0))));
        assert!(!s.finished_by(first));
    }

    #[test]
    fn channels_and_pcm() {
        let mut out = vec![];
        to_stereo(&[0.1, 0.2], 1, &mut out);
        assert_eq!(out, vec![0.1, 0.1, 0.2, 0.2]);
        to_stereo(&[1.0, 2.0, 3.0, 4.0, 5.0, 6.0], 3, &mut out);
        assert_eq!(out, vec![1.0, 2.0, 4.0, 5.0]);
        let mut pcm = vec![];
        to_pcm16(&[0.0, 1.0, -2.0, 0.5], &mut pcm);
        assert_eq!(pcm, vec![0, 32767, -32767, 16384]);
    }
}
