//! Whisper's decoding, the model left out (`Model`): the language heard, then each 30-second window's tokens one by
//! one (the likeliest each time) under OpenAI's rules for timestamps, which come in pairs around each stretch of
//! speech, never go back, and start within the window's first second. The stretches become words with times: each
//! word gets a share of its stretch by its length, as Whisper's own segments are only timed at their ends.
//!
//! As OpenAI's `transcribe` does: a window the model thinks has no speech (its "no speech" chance above 0.6) and
//! whose words it isn't sure of is left out (game sound and music otherwise come out as made-up words), and a
//! window whose words are unsure (average log chance under −1) or repeat themselves (text that compresses more
//! than 2.4 times) is heard again choosing words less strictly (temperature 0.2, 0.4 … 1.0).

use super::mel::{self, CHUNK, SAMPLE_RATE};
use super::tokens::{self, Tokens, END, FIRST_TIME, NO_SPEECH, NO_TIMESTAMPS, START, TIME_STEP, TRANSCRIBE};
use crate::analysis::captions::TranscribedWord;
use crate::analysis::job::{AnalysisResult, Cancel};
use editor_core::Time;

/// The model: a window's sound heard (`hear`), then the scores of the next token after `tokens` (every token so
/// far, the window's start tokens first; it may keep what it worked out for the earlier ones).
pub trait Model {
    /// How many mel rows the model takes (128 for large-v3).
    fn mels(&self) -> usize;
    fn hear(&mut self, mel: &[f32]) -> AnalysisResult<()>;
    fn next(&mut self, tokens: &[u32]) -> AnalysisResult<Vec<f32>>;
}

/// The most tokens a window may give (half the model's 448).
const MOST: usize = 224;
/// The first timestamp may be at most this many steps in (1 s).
const FIRST_LATEST: u32 = 50;
/// Quieter windows (root mean square, full scale 1) are skipped.
const QUIET: f32 = 0.001;

/// The likeliest language among `tokens.languages`, from the scores after the start token.
pub fn language_of(scores: &[f32], tokens: &Tokens) -> u32 {
    tokens.languages.iter().map(|l| l.1).filter(|&id| (id as usize) < scores.len())
        .max_by(|&a, &b| scores[a as usize].total_cmp(&scores[b as usize])).unwrap_or(tokens::FIRST_LANGUAGE)
}

/// Which language the window is in, among `tokens.languages`.
pub fn language(model: &mut dyn Model, tokens: &Tokens) -> AnalysisResult<u32> {
    Ok(language_of(&model.next(&[START])?, tokens))
}

/// The chance of one token among all, from raw scores.
pub fn chance(scores: &[f32], id: u32) -> f64 {
    let top = scores.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    let sum: f64 = scores.iter().map(|&v| ((v - top) as f64).exp()).sum();
    scores.get(id as usize).map_or(0.0, |&v| ((v - top) as f64).exp() / sum)
}

/// How much a text shrinks when compressed: repeated words make it shrink a lot.
pub fn compression_ratio(text: &str) -> f64 {
    use std::io::Write;
    if text.is_empty() { return 0.0; }
    let mut z = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
    let _ = z.write_all(text.as_bytes());
    let packed = z.finish().unwrap_or_default();
    text.len() as f64 / packed.len().max(1) as f64
}

/// OpenAI's `SuppressTokens`, `SuppressBlank` and `ApplyTimestampRules` on one step's scores; `made` is what the
/// window gave so far (its start tokens left out).
pub fn rules(scores: &mut [f32], made: &[u32]) {
    let n = scores.len();
    let block = |s: &mut [f32], range: std::ops::Range<usize>| s[range.start.min(n)..range.end.min(n)].iter_mut().for_each(|v| *v = f32::NEG_INFINITY);
    for &id in &tokens::SUPPRESSED { if (id as usize) < n { scores[id as usize] = f32::NEG_INFINITY; } }
    if (NO_TIMESTAMPS as usize) < n { scores[NO_TIMESTAMPS as usize] = f32::NEG_INFINITY; }
    if made.is_empty() {
        // Nothing blank to begin with.
        scores[220.min(n - 1)] = f32::NEG_INFINITY;
        scores[END as usize] = f32::NEG_INFINITY;
    }
    let ts = FIRST_TIME as usize;
    let is_time = |t: u32| t >= FIRST_TIME;
    let last_was = made.last().is_some_and(|&t| is_time(t));
    let before_was = made.len() < 2 || is_time(made[made.len() - 2]);
    if last_was {
        // A pair of timestamps is followed by words; one after words by its pair (or the end).
        if before_was { block(scores, ts..n) } else { block(scores, 0..END as usize) }
    }
    if let Some(&last) = made.iter().rev().find(|&&t| is_time(t)) {
        // Never back in time; a stretch is never empty.
        let from = if last_was && !before_was { last } else { last + 1 };
        block(scores, ts..from as usize);
    }
    if made.is_empty() {
        block(scores, 0..ts);
        block(scores, ts + FIRST_LATEST as usize + 1..n);
    }
    // When a timestamp is likelier than any single word, it is one.
    let top = scores.iter().copied().fold(f32::NEG_INFINITY, f32::max);
    if top.is_finite() && ts < n {
        let sum = |s: &[f32]| s.iter().map(|v| ((v - top) as f64).exp()).sum::<f64>();
        let times = sum(&scores[ts..]).ln();
        let words = scores[..ts].iter().copied().fold(f32::NEG_INFINITY, f32::max) - top;
        if times > words as f64 { block(scores, 0..ts); }
    }
}

/// One window's tokens after its start tokens until the end token: the likeliest each time at temperature 0, else
/// drawn by chance from the scores softened by `temperature` (`seed` makes the draws repeatable). With the sum of
/// the chosen tokens' log chances.
pub fn decode_at(model: &mut dyn Model, start: &[u32], temperature: f32, seed: u64, cancel: &Cancel) -> AnalysisResult<(Vec<u32>, f64)> {
    let mut all = start.to_vec();
    let mut made: Vec<u32> = vec![];
    let mut logprob = 0.0f64;
    let mut state = seed | 1;
    while made.len() < MOST {
        cancel.check()?;
        let mut scores = model.next(&all)?;
        rules(&mut scores, &made);
        let pick = if temperature <= 0.0 {
            (0..scores.len()).max_by(|&a, &b| scores[a].total_cmp(&scores[b])).unwrap_or(END as usize)
        } else {
            let top = scores.iter().copied().fold(f32::NEG_INFINITY, f32::max);
            let weights: Vec<f64> = scores.iter().map(|&v| (((v - top) / temperature) as f64).exp()).collect();
            let total: f64 = weights.iter().sum();
            state ^= state << 13; state ^= state >> 7; state ^= state << 17;
            let mut at = (state >> 11) as f64 / (1u64 << 53) as f64 * total;
            weights.iter().position(|&w| { at -= w; at <= 0.0 }).unwrap_or(END as usize)
        };
        if scores[pick] == f32::NEG_INFINITY { break; }
        logprob += chance(&scores, pick as u32).max(1e-30).ln();
        let best = pick as u32;
        if best == END { break; }
        made.push(best);
        all.push(best);
        // Stuck saying the same thing: stop the window there.
        if made.len() >= 24 && made[made.len() - 12..] == made[made.len() - 24..made.len() - 12] { break; }
    }
    Ok((made, logprob))
}

/// One window's tokens, the likeliest each time.
pub fn decode(model: &mut dyn Model, start: &[u32], cancel: &Cancel) -> AnalysisResult<Vec<u32>> {
    Ok(decode_at(model, start, 0.0, 0, cancel)?.0)
}

/// The temperatures a window is heard at until its words look right.
const TEMPERATURES: [f32; 6] = [0.0, 0.2, 0.4, 0.6, 0.8, 1.0];
/// Above this chance of no speech (with unsure words) a window is left out.
const NO_SPEECH_CHANCE: f64 = 0.6;
const UNSURE: f64 = -1.0;
const REPEATS: f64 = 2.4;

/// One window heard: its tokens and the language they are in, or None when nothing is said in it. `language`:
/// the one to hear in, else the one the window sounds like.
pub fn hear_window(model: &mut dyn Model, tokens: &Tokens, language: Option<u32>, cancel: &Cancel) -> AnalysisResult<Option<(Vec<u32>, u32)>> {
    let first = model.next(&[START])?;
    let silent = chance(&first, NO_SPEECH);
    let lang = language.unwrap_or_else(|| language_of(&first, tokens));
    let start = [START, lang, TRANSCRIBE];
    let mut best: Option<(Vec<u32>, f64)> = None;
    for (i, &t) in TEMPERATURES.iter().enumerate() {
        let (made, sum) = decode_at(model, &start, t, 0x9E37_79B9_7F4A_7C15 ^ i as u64, cancel)?;
        let average = sum / (made.len() + 1) as f64;
        let repeats = compression_ratio(&tokens.text(&made));
        let good = repeats <= REPEATS && average >= UNSURE;
        // Nothing said: no need to try harder.
        if silent > NO_SPEECH_CHANCE && average < UNSURE { return Ok(None); }
        if good { return Ok(Some((made, lang))); }
        if best.as_ref().is_none_or(|b| average > b.1) { best = Some((made, average)); }
    }
    Ok(best.map(|b| (b.0, lang)))
}

/// A stretch of speech in a window: from, to (seconds in the window) and its tokens.
#[derive(Clone, Debug, PartialEq)]
pub struct Stretch { pub from: f64, pub to: f64, pub ids: Vec<u32> }

/// The window's stretches, and how far (seconds) the next window starts: at the start of a stretch cut off by
/// the window's end (so it is heard whole next time), else the whole window.
pub fn stretches(made: &[u32], window: f64) -> (Vec<Stretch>, f64) {
    let time = |t: u32| (t - FIRST_TIME) as f64 * TIME_STEP;
    let (mut out, mut open, mut ids): (Vec<Stretch>, Option<f64>, Vec<u32>) = (vec![], None, vec![]);
    for &t in made {
        if t >= FIRST_TIME {
            match open {
                Some(from) if !ids.is_empty() => { out.push(Stretch { from, to: time(t).max(from), ids: std::mem::take(&mut ids) }); open = None; }
                _ => open = Some(time(t)),
            }
        } else if t < END {
            if open.is_none() { open = Some(out.last().map_or(0.0, |s| s.to)); }
            ids.push(t);
        }
    }
    match open {
        // Words cut off: heard again from their start.
        Some(from) if !ids.is_empty() && from > 0.0 => (out, from),
        Some(from) if !ids.is_empty() => { out.push(Stretch { from, to: window, ids }); (out, window) }
        _ => (out, window),
    }
}

/// Whether a stretch sounds like speech: not a few words spread over a long time (more than 3 s at under half a
/// word a second), which is how Whisper large-v3-turbo makes words up over music and game sound ("Thank you."),
/// its own no-speech chance being of no help there.
pub fn plausible(stretch: &Stretch, tokens: &Tokens) -> bool {
    let length = stretch.to - stretch.from;
    length <= 3.0 || word_count(stretch, tokens) as f64 >= 0.5 * length
}

/// How many words (with a letter or digit) a stretch has.
fn word_count(stretch: &Stretch, tokens: &Tokens) -> usize {
    tokens.text(&stretch.ids).split_whitespace().filter(|w| w.chars().any(char::is_alphanumeric)).count()
}

/// A stretch's words, each timed by its share of the stretch's letters, from `offset` seconds.
pub fn words(stretch: &Stretch, tokens: &Tokens, offset: f64) -> Vec<TranscribedWord> {
    let text = tokens.text(&stretch.ids);
    // Only words: a stretch of "." or "…" (what silence and noise come out as) is no caption.
    let list: Vec<&str> = text.split_whitespace().filter(|w| w.chars().any(char::is_alphanumeric)).collect();
    let letters: usize = list.iter().map(|w| w.chars().count() + 1).sum();
    let span = (stretch.to - stretch.from).max(0.0);
    let mut at = stretch.from;
    list.iter().map(|w| {
        let length = span * (w.chars().count() + 1) as f64 / letters.max(1) as f64;
        let word = TranscribedWord { text: w.to_string(), start: Time::seconds(offset + at), duration: Time::seconds(length),
                                     confidence: 1.0, speaker: None };
        at += length;
        word
    }).collect()
}

/// Every word heard in `samples` (16 kHz), window after window. `language`: a language token, or None to hear
/// which in the first window with sound.
pub fn transcribe(model: &mut dyn Model, tokens: &Tokens, samples: &[f32], mut language: Option<u32>, cancel: &Cancel,
                  progress: &mut dyn FnMut(f64)) -> AnalysisResult<Vec<TranscribedWord>> {
    let mut out = vec![];
    let mut seek = 0usize;
    while seek < samples.len() {
        cancel.check()?;
        progress(seek as f64 / samples.len() as f64);
        let window = &samples[seek..(seek + CHUNK).min(samples.len())];
        let seconds = window.len() as f64 / SAMPLE_RATE as f64;
        if mel::loudness(window) < QUIET { seek += CHUNK; continue; }
        model.hear(&mel::log_mel(window, model.mels()))?;
        let Some((made, lang)) = hear_window(model, tokens, language, cancel)? else { seek += CHUNK; continue };
        let (found, next) = stretches(&made, seconds);
        // Words spread over most of the window: the speech starts later than the window (its first timestamp must
        // be within a second), so it is heard again from shortly before where those words can have begun.
        if let Some(first) = found.first().filter(|s| !plausible(s, tokens)) {
            let begun = first.to - word_count(first, tokens) as f64 / 1.5 - 2.0;
            if begun >= 2.0 { seek += (begun * SAMPLE_RATE as f64) as usize; continue; }
        }
        let offset = seek as f64 / SAMPLE_RATE as f64;
        let heard: Vec<TranscribedWord> = found.iter().filter(|s| plausible(s, tokens)).flat_map(|s| words(s, tokens, offset)).collect();
        // The language is heard in each window until one has clearly said something; then it stays.
        if language.is_none() && heard.len() >= 5 { language = Some(lang); }
        out.extend(heard);
        // Always on by at least a second, so a window that keeps being cut off can't hold everything up.
        seek += ((next.max(1.0) * SAMPLE_RATE as f64) as usize).min(CHUNK);
    }
    progress(1.0);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::tokens::tests::small;

    fn t(seconds: f64) -> u32 { FIRST_TIME + (seconds / TIME_STEP).round() as u32 }

    #[test]
    fn the_first_token_is_an_early_timestamp_and_pairs_are_kept() {
        let n = 51866;
        // Words are likeliest, but the window must start with a timestamp within its first second.
        let mut s = vec![0f32; n];
        s[0] = 10.0;
        s[t(5.0) as usize] = 5.0;
        s[t(0.5) as usize] = 1.0;
        rules(&mut s, &[]);
        let best = (0..n).max_by(|&a, &b| s[a].total_cmp(&s[b])).unwrap() as u32;
        assert_eq!(best, t(0.5));
        // After words and a closing timestamp: only another timestamp (not earlier) or the end.
        let mut s = vec![0f32; n];
        s[0] = 10.0;
        s[t(1.0) as usize] = 3.0;
        s[END as usize] = 20.0;
        rules(&mut s, &[t(0.0), 0, 11, t(2.0)]);
        assert_eq!(s[0], f32::NEG_INFINITY);
        assert_eq!(s[t(1.0) as usize], f32::NEG_INFINITY, "not back in time");
        assert!(s[t(2.0) as usize].is_finite() && s[END as usize].is_finite());
        // When the timestamps together outweigh every word (the end too), a timestamp it is.
        let mut s = vec![0f32; n];
        rules(&mut s, &[t(0.0), 0, 11, t(2.0)]);
        assert_eq!(s[END as usize], f32::NEG_INFINITY);
        // After a pair: words.
        let mut s = vec![0f32; n];
        rules(&mut s, &[t(0.0), 0, t(2.0), t(2.0)]);
        assert!(s[t(4.0) as usize] == f32::NEG_INFINITY && s[3].is_finite());
        // Suppressed tokens and "no timestamps" are never given.
        assert_eq!(s[NO_TIMESTAMPS as usize], f32::NEG_INFINITY);
        assert_eq!(s[3], 0.0);
        assert_eq!(s[2], f32::NEG_INFINITY);
    }

    #[test]
    fn stretches_and_where_the_next_window_starts() {
        let (s, next) = stretches(&[t(0.0), 0, 1, t(2.4), t(2.4), 2, t(5.0)], 30.0);
        assert_eq!(s, vec![Stretch { from: 0.0, to: 2.4, ids: vec![0, 1] }, Stretch { from: 2.4, to: 5.0, ids: vec![2] }]);
        assert_eq!(next, 30.0);
        // Cut off at the window's end: heard again from 26 s.
        let (s, next) = stretches(&[t(0.0), 0, t(3.0), t(26.0), 1, 2], 30.0);
        assert_eq!((s.len(), next), (1, 26.0));
        // A window that is all one unfinished stretch from its start keeps it to the window's end.
        let (s, next) = stretches(&[t(0.0), 0, 1], 12.0);
        assert_eq!((s, next), (vec![Stretch { from: 0.0, to: 12.0, ids: vec![0, 1] }], 12.0));
    }

    #[test]
    fn words_share_their_stretch_by_length() {
        let tokens = small();
        // "Hello world!" from 1 s to 3 s, in a window starting at 60 s.
        let w = words(&Stretch { from: 1.0, to: 3.0, ids: vec![0, 11, 12] }, &tokens, 60.0);
        assert_eq!(w.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), vec!["Hello", "world!"]);
        assert_eq!(w[0].start, Time::seconds(61.0));
        assert_eq!(w[1].start + w[1].duration, Time::seconds(63.0));
        assert!(w[0].duration < w[1].duration + Time::seconds(0.01));
        // Two words over 16 s: made up, not said. Two words in 2 s, or ten in 16 s: said.
        assert!(!plausible(&Stretch { from: 0.0, to: 16.0, ids: vec![0, 11] }, &tokens));
        assert!(plausible(&Stretch { from: 0.0, to: 2.0, ids: vec![0, 11] }, &tokens));
        assert!(plausible(&Stretch { from: 0.0, to: 16.0, ids: vec![11; 10] }, &tokens));
        // A stretch with no letters (silence comes out as ".") gives no words.
        assert!(words(&Stretch { from: 0.0, to: 20.0, ids: vec![12] }, &tokens, 0.0).is_empty());
    }

    /// Says "Hello world!" between 0.5 s and 2 s of every window that has sound, in German.
    struct Fake { heard: usize }
    impl Model for Fake {
        fn mels(&self) -> usize { 80 }
        fn hear(&mut self, mel: &[f32]) -> AnalysisResult<()> { assert_eq!(mel.len(), 80 * 3000); self.heard += 1; Ok(()) }
        fn next(&mut self, tokens: &[u32]) -> AnalysisResult<Vec<f32>> {
            let mut s = vec![0f32; 51866];
            let script = [t(0.5), 0, 11, 12, t(2.0), END];
            if tokens == [START] { s[(tokens::FIRST_LANGUAGE + 1) as usize] = 9.0; return Ok(s); }
            let made = tokens.len() - 3;
            s[script[made.min(script.len() - 1)] as usize] = 9.0;
            Ok(s)
        }
    }

    #[test]
    fn a_recording_is_heard_window_by_window_and_silence_skipped() {
        let tokens = small();
        // 40 s: speech-like noise in the first 30 s, silence after.
        let mut samples: Vec<f32> = (0..CHUNK).map(|i| ((i * 7919) % 100) as f32 / 1000.0 - 0.05).collect();
        samples.extend(std::iter::repeat_n(0.0, 10 * SAMPLE_RATE));
        let mut model = Fake { heard: 0 };
        let words = transcribe(&mut model, &tokens, &samples, None, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(model.heard, 1, "the silent window isn't listened to");
        assert_eq!(words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), vec!["Hello", "world!"]);
        assert_eq!(words[0].start, Time::seconds(0.5));
        assert_eq!(words[1].start + words[1].duration, Time::seconds(2.0));
    }
}
