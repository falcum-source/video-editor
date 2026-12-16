//! A short piece of a file's sound as mono samples at 24 kHz: what a censor plays instead of a word (the word
//! backwards, or a sound the person chose). Read through the same sound sources as the mix.

use super::mix::SoundSource;
use editor_core::censor::WordCensor;
use editor_core::Time;
use std::path::Path;

/// The sound from `from` for `length` (file time) as mono at `WordCensor::RATE`. Past the end of the file is silence.
pub fn excerpt(source: &mut dyn SoundSource, from: Time, length: Time) -> Vec<f32> {
    let rate = source.rate().max(1) as f64;
    let first = (from.as_seconds().max(0.0) * rate).round() as i64;
    let count = (length.as_seconds().max(0.0) * rate).round() as i64;
    let mut mono = vec![0.0f32; count as usize];
    'reading: while let Some((index, samples)) = source.read() {
        for (k, pair) in samples.chunks_exact(2).enumerate() {
            let at = index + k as i64;
            if at < first { continue; }
            if at >= first + count { break 'reading; }
            mono[(at - first) as usize] = (pair[0] + pair[1]) / 2.0;
        }
    }
    // To the censor's rate, by straight lines between samples.
    let out_len = (count as f64 * WordCensor::RATE / rate).round() as usize;
    (0..out_len).map(|i| {
        let pos = i as f64 * rate / WordCensor::RATE;
        let (a, frac) = (pos.floor() as usize, (pos - pos.floor()) as f32);
        let x = mono.get(a).copied().unwrap_or(0.0);
        let y = mono.get(a + 1).copied().unwrap_or(x);
        x + (y - x) * frac
    }).collect()
}

/// `excerpt` of a file (a path from `maths::stream_path` picks one sound track); Err when it can't be read.
pub fn word_sound(path: &Path, from: Time, length: Time) -> Result<Vec<f32>, String> {
    let mut source = super::open_sound_source(path, from)?;
    Ok(excerpt(source.as_mut(), from, length))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A mono ramp at 48 kHz given in pieces of 1000 samples, as a source gives them.
    struct Ramp { next: i64, until: i64 }
    impl SoundSource for Ramp {
        fn rate(&self) -> u32 { 48_000 }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> {
            if self.next >= self.until { return None; }
            let first = self.next;
            self.next += 1000;
            Some((first, (first..first + 1000).flat_map(|i| [i as f32 / 48_000.0; 2]).collect()))
        }
    }

    #[test]
    fn a_piece_is_cut_out_made_mono_and_brought_to_the_censors_rate() {
        // 0.5 s from 0.25 s: the ramp rises from 0.25 to 0.75 over 12 000 samples at 24 kHz.
        let out = excerpt(&mut Ramp { next: 0, until: 96_000 }, Time::seconds(0.25), Time::seconds(0.5));
        assert_eq!(out.len(), 12_000);
        assert!((out[0] - 0.25).abs() < 1e-3 && (out[6000] - 0.5).abs() < 1e-3 && (out[11_999] - 0.75).abs() < 1e-3, "{} {} {}", out[0], out[6000], out[11_999]);
        // Past the end of the file: silence.
        let tail = excerpt(&mut Ramp { next: 0, until: 48_000 }, Time::seconds(0.9), Time::seconds(0.5));
        assert_eq!(tail.len(), 12_000);
        assert!(tail[11_000] == 0.0);
    }
}
