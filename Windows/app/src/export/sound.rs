//! Mixing the export's sound: each heard clip's file is decoded once from start to end, played at its speed
//! (resampled to 48 kHz by straight-line interpolation between samples), shaped by its loudness (volume or volume
//! keyframes, fades, transitions), put through its audio effects and added up. The arithmetic is the playback's
//! and the loudness meter's (media::mix), so what is exported is what was heard.

use super::plan::Envelope;
use crate::media::mix::{keyframed_envelope, ClipVoice, TrackMix};
use editor_core::Clip;

/// A file's sound, decoded in order (the same as the loudness measurement reads).
pub use crate::media::mix::SoundSource;

/// One clip's sound being mixed.
pub struct ClipSound(ClipVoice);

impl ClipSound {
    /// Without a track mix: only the tests build clips this way now.
    #[cfg(test)]
    pub fn new(source: Box<dyn SoundSource>, clip: &Clip, envelope: Envelope) -> ClipSound {
        Self::with_mix(source, clip, envelope, TrackMix::UNITY)
    }

    /// With its track's fader (times the master) and pan, from `TrackMix::of(project, track)`.
    pub fn with_mix(source: Box<dyn SoundSource>, clip: &Clip, envelope: Envelope, mix: TrackMix) -> ClipSound {
        let (first, last) = (envelope.first, envelope.last);
        let shape = keyframed_envelope(clip, move |t| envelope.gain(t));
        // The clip's censored words are covered here too, as in playback and the loudness-matched export.
        ClipSound(ClipVoice::new(source, clip, first, last, shape, mix).with_censors_of(clip.audio_stream_index()))
    }

    /// Done with: nothing of it is heard from this 48 kHz sample on.
    pub fn finished_by(&self, sample: i64) -> bool { self.0.finished_by(sample) }

    /// Adds this clip's sound to `out` (stereo), whose first sample is the timeline's 48 kHz sample `first`.
    pub fn mix_into(&mut self, out: &mut [f32], first: i64) { self.0.mix_into(out, first) }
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
    use editor_core::Time;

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
        assert!(s.0.buffered() < 48_000);
        assert!(s.finished_by(sample_index(Time::seconds(10.0))));
        assert!(!s.finished_by(first));
    }

    #[test]
    fn volume_keyframes_and_effects_are_heard() {
        // A steady file at 0.5 with volume keyframes 1 → 0 over the first second (linear).
        struct Steady;
        impl SoundSource for Steady {
            fn rate(&self) -> u32 { 48_000 }
            fn read(&mut self) -> Option<(i64, Vec<f32>)> { Some((0, vec![0.5; 2 * 96_000])) }
        }
        let mut c = clip(0.0, 2.0, 0.0, 1.0);
        c.keyframes = serde_json::json!({ "volume": [{ "time": 0, "value": 1.0 }, { "time": Time::PER_SECOND, "value": 0.0 }] });
        let env = Envelope::new(&c, None, None).unwrap();
        let mut s = ClipSound::new(Box::new(Steady), &c, env);
        let mut out = vec![0.0; 2 * 48_000];
        s.mix_into(&mut out, 0);
        assert!((out[0] - 0.5).abs() < 1e-3);
        assert!((out[2 * 24_000] - 0.25).abs() < 1e-2, "{}", out[2 * 24_000]);
        // A track at −6 dB panned hard left.
        let c = clip(0.0, 2.0, 0.0, 1.0);
        let env = Envelope::new(&c, None, None).unwrap();
        let mut s = ClipSound::with_mix(Box::new(Steady), &c, env, TrackMix { gain: 0.5, pan: -1.0 });
        let mut out = vec![0.0; 8];
        s.mix_into(&mut out, 0);
        assert!((out[0] - 0.25).abs() < 1e-6 && out[1].abs() < 1e-6, "{out:?}");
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
