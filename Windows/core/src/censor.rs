//! Censoring swear words, as in Core/Sources/EditorCore/AutoCensor.swift, with the part of CaptionRules.swift it
//! needs (`CaptionCleanup`: which words are swear words, and how a caption shows one). A censor is kept on the clip
//! (`"censors"`, read and written through `Clip::censors`) in the time of its media, so it stays on its word when
//! the clip is moved, cut, slowed or reversed. How it sounds is the app's (`WordCensor::gains`).

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::subtitles::word_ranges;
use crate::time::{Time, TimeRange};
use crate::transcript::search::token;
use crate::transcript::Transcript;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

/// How swear words show in captions.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ProfanityFilter {
    #[default]
    Off,
    /// The first letter kept, the rest stars ("f***").
    Mask,
    /// Every letter a star ("****").
    Hide,
}

/// A clean-up of the captions' words only (the sound and the video stay as they are).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CaptionCleanup {
    /// The speech's language ("en", "nl-BE"): picks the filler list. Empty: English.
    pub language: String,
    pub remove_fillers: bool,
    /// The user's own filler list; None for the default.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fillers: Option<Vec<String>>,
    #[serde(deserialize_with = "profanity_or_off")]
    pub profanity: ProfanityFilter,
    /// More words to treat as swear words. A trailing "*" matches the start of a word ("frick*"), "*…*" anywhere.
    pub extra_profanity: Vec<String>,
    /// Words never masked, even when a list has them.
    pub allowed_words: Vec<String>,
}

// A filter this version doesn't know is off, as Swift reads it.
fn profanity_or_off<'de, D: serde::Deserializer<'de>>(d: D) -> Result<ProfanityFilter, D::Error> {
    Ok(serde_json::from_value(Value::deserialize(d)?).unwrap_or_default())
}

/// Common swear words of several languages, all used whatever the language; "*" as in `extra_profanity`.
pub const DEFAULT_PROFANITY: &[&str] = &[
    // English
    "*fuck*", "shit*", "bullshit*", "bitch*", "cunt*", "asshole*", "arsehole*", "ass", "dick", "dicks",
    "dickhead*", "bastard*", "wanker*", "twat*", "bollocks", "piss", "pissed", "prick", "pricks", "cock",
    "cocks", "motherf*", "goddamn*", "slut*", "whore*", "wtf", "stfu", "fck*", "fk",
    // Dutch / Flemish
    "kut*", "klote*", "godverdomme", "godver", "tering*", "kanker*", "lul", "hoer*", "kloot*", "eikel*",
    // French
    "putain*", "merde*", "connard*", "connasse*", "salope*", "enculé*", "encule*", "bordel", "nique*", "pute*",
    // German
    "scheiße*", "scheisse*", "scheiss*", "arschloch*", "fotze*", "wichser*", "verdammt",
    // Spanish
    "mierda*", "puta*", "puto*", "joder", "coño", "cabrón*", "cabron*", "gilipollas", "pendejo*", "chingar*",
    // Italian
    "cazzo*", "stronzo*", "stronza*", "vaffanculo*", "minchia",
    // Portuguese
    "porra*", "caralho*", "foda*", "fodase", "merda*",
];

impl CaptionCleanup {
    /// Nothing is changed.
    pub fn is_off(&self) -> bool { !self.remove_fillers && self.profanity == ProfanityFilter::Off }

    /// Filler sounds of each language, as said ("um", "euh").
    pub fn default_fillers(language: &str) -> Option<&'static [&'static str]> {
        Some(match language {
            "en" => &["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "mm", "mhm"],
            "nl" => &["eh", "euh", "uh", "uhm", "ehm", "hm", "hmm"],
            "fr" => &["euh", "heu", "hum", "hmm"],
            "de" => &["äh", "ähm", "öh", "öhm", "hm", "hmm"],
            "es" => &["eh", "em", "ehm", "mmm"],
            "it" => &["ehm", "eh", "mmm"],
            "pt" => &["ãh", "hum", "hmm"],
            _ => return None,
        })
    }

    /// The filler sounds to leave out of captions, as tokens, longest phrase first: the user's own list, else the
    /// language's (or its base language's).
    pub fn filler_phrases(&self) -> Vec<Vec<String>> {
        let list: Vec<String> = match &self.fillers {
            Some(f) => f.clone(),
            None => {
                let code = if self.language.is_empty() { "en".to_string() } else { self.language.to_lowercase() };
                let base = code.split(['-', '_']).next().unwrap_or("").to_string();
                Self::default_fillers(&code).or_else(|| Self::default_fillers(&base)).unwrap_or(&[]).iter().map(|s| s.to_string()).collect()
            }
        };
        let mut out: Vec<Vec<String>> = list.iter().map(|f| crate::transcript::search::tokens(f)).filter(|t| !t.is_empty()).collect();
        out.sort_by_key(|p| std::cmp::Reverse(p.len()));
        out
    }

    /// Whether a word, as said, is a swear word by the lists.
    pub fn is_profane(&self, word: &str) -> bool {
        let t = token(word);
        if t.is_empty() { return false; }
        if self.allowed_words.iter().any(|w| token(w) == t) { return false; }
        for entry in DEFAULT_PROFANITY.iter().copied().chain(self.extra_profanity.iter().map(String::as_str)) {
            let e = entry.trim_matches(|c: char| c.is_whitespace() && c != '\n').to_lowercase();
            let anywhere = e.starts_with('*') && e.ends_with('*') && e.chars().count() > 2;
            let prefix = !anywhere && e.ends_with('*');
            let core = token(&e);
            if core.is_empty() { continue; }
            if if anywhere { t.contains(&core) } else if prefix { t.starts_with(&core) } else { t == core } { return true; }
        }
        false
    }

    /// A swear word with its letters starred, punctuation kept: "Fuck!" → "F***!" (mask) or "****!" (hide).
    pub fn masked(&self, word: &str) -> String {
        if self.profanity == ProfanityFilter::Off { return word.into(); }
        let mut kept_first = self.profanity == ProfanityFilter::Hide;
        word.chars().map(|ch| {
            if ch.is_alphanumeric() { if kept_first { '*' } else { kept_first = true; ch } } else { ch }
        }).collect()
    }
}

/// What is heard in place of a censored word.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CensorSound { Bleep, Mute, Reverse, Custom }

/// One censored word on one sound track of a clip, in the time of its media.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct WordCensor {
    pub source: TimeRange,
    pub stream: i64,
    pub sound: CensorSound,
    /// The bleep's pitch in Hz.
    pub pitch: f64,
    pub level: f64,
    /// For `Reverse` and `Custom`: the sound to play instead, signed mono 16-bit little-endian at 24 kHz, as
    /// base64 (as Swift writes `Data`). Only the replacement, never the whole media.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replacement: Option<String>,
}

impl WordCensor {
    pub const RATE: f64 = 24_000.0;

    /// Samples as the replacement's bytes (reversed for `Reverse`).
    pub fn encode(samples: &[f32], reverse: bool) -> Vec<u8> {
        let mut out = Vec::with_capacity(samples.len() * 2);
        for i in 0..samples.len() {
            let v = samples[if reverse { samples.len() - 1 - i } else { i }];
            let v = if v.is_finite() { v.clamp(-1.0, 1.0) } else { 0.0 };
            out.extend_from_slice(&((v * 32767.0).round() as i16).to_le_bytes());
        }
        out
    }

    /// The replacement's samples (empty when there is none). Decode before playing, not while.
    pub fn decoded(&self) -> Vec<f32> {
        let bytes = self.replacement.as_deref().map(base64_decode).unwrap_or_default();
        bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32767.0).collect()
    }

    /// Where it is heard on the timeline in a clip; None when the clip doesn't play that part (or is a freeze).
    pub fn interval(&self, clip: &Clip) -> Option<TimeRange> {
        let range = clip.source_range();
        if !self.source.overlaps(&range) || clip.freeze { return None; }
        let a = clip.timeline_time_at_source(self.source.start.max(range.start));
        let b = clip.timeline_time_at_source(self.source.end().min(range.end()));
        Some(TimeRange::new(a.min(b), a.max(b) - a.min(b)))
    }

    /// The original sound's gain and the replacement's sample at `elapsed` seconds into the interval (3 ms fades
    /// at both ends).
    pub fn gains(&self, elapsed: f64, duration: f64, samples: &[f32]) -> (f32, f32) {
        let mix = (elapsed.min(duration - elapsed) / 0.003).clamp(0.0, 1.0);
        let value = match self.sound {
            CensorSound::Mute => 0.0,
            CensorSound::Bleep => (2.0 * std::f64::consts::PI * self.pitch * elapsed).sin(),
            CensorSound::Custom | CensorSound::Reverse => {
                if samples.is_empty() || duration <= 0.0 { return ((1.0 - mix) as f32, 0.0); }
                let position = (elapsed / duration).clamp(0.0, 1.0) * (samples.len() - 1) as f64;
                let i = position as usize;
                let (a, b) = (samples[i] as f64, samples[(i + 1).min(samples.len() - 1)] as f64);
                a + (b - a) * (position - i as f64)
            }
        };
        ((1.0 - mix) as f32, (self.level * mix * value) as f32)
    }
}

/// An existing censor without a matching word in the current review. Removed only when asked.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct PreviousCensor {
    pub clip_id: Id,
    pub stream: i64,
    pub source: TimeRange,
    pub timeline: TimeRange,
    pub sound: CensorSound,
}

impl Clip {
    /// The clip's censors (`"censors"`); empty when it has none.
    pub fn censors(&self) -> Vec<WordCensor> {
        self.extra.get("censors").and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default()
    }
    pub fn set_censors(&mut self, censors: Vec<WordCensor>) {
        if censors.is_empty() { self.extra.remove("censors"); } else { self.extra.insert("censors".into(), serde_json::to_value(censors).unwrap()); }
    }
}

/// A word's id in a review: its clip and its place in the transcript.
pub fn word_id(clip_id: Id, index: usize) -> String { format!("{clip_id}#{index}") }

impl Project {
    /// Censors on transcribed clips whose word the transcript no longer calls a swear word.
    pub fn previous_censors(&self, transcripts: &HashMap<Id, Transcript>, cleanup: &CaptionCleanup, clip_id: Option<Id>,
                            source_streams: &HashMap<Id, Vec<i64>>) -> Vec<PreviousCensor> {
        let mut out = vec![];
        for (clip, _) in self.transcribed_clips(false) {
            if clip_id.is_some_and(|id| id != clip.id) { continue; }
            let edits = clip.censors();
            let Some(file) = transcripts.get(&clip.media_id) else { continue };
            if edits.is_empty() || file.words.is_empty() { continue; }
            let streams = self.censor_streams(&clip, source_streams);
            if streams.is_empty() { continue; }
            let current: HashSet<TimeRange> = file.words.iter().filter(|w| cleanup.is_profane(&w.text)).map(|w| w.range()).collect();
            for edit in edits.iter().filter(|e| streams.contains(&e.stream) && !current.contains(&e.source)) {
                let Some(interval) = edit.interval(&clip) else { continue };
                if interval.duration <= Time::ZERO { continue; }
                out.push(PreviousCensor { clip_id: clip.id, stream: edit.stream, source: edit.source, timeline: interval, sound: edit.sound });
            }
        }
        out.sort_by_key(|p| p.timeline.start);
        out
    }

    /// The sound tracks of a clip a censor goes on. A route chosen for the recording wins (all of it refused when
    /// stale); otherwise the voices of a file with several tracks, else every track it plays.
    pub fn censor_streams(&self, clip: &Clip, source_streams: &HashMap<Id, Vec<i64>>) -> Vec<i64> {
        let Some(item) = self.media_item(clip.media_id) else { return vec![] };
        let count = item.audio_stream_count();
        let streams = clip.audio_streams_of(count);
        if let Some(route) = source_streams.get(&clip.media_id) {
            let selected: HashSet<i64> = route.iter().copied().collect();
            if selected.is_empty() || selected.len() != route.len() || !selected.iter().all(|s| (0..count).contains(s)) { return vec![]; }
            return streams.into_iter().filter(|s| selected.contains(s)).collect();
        }
        if count > 1 {
            let voices = item.likely_voice_streams();
            streams.into_iter().filter(|s| voices.contains(s)).collect()
        } else {
            streams
        }
    }

    /// The swear words heard on the timeline (on clips a censor can go on), as `TimelineWord`s.
    pub fn censor_hits(&self, transcripts: &HashMap<Id, Transcript>, cleanup: &CaptionCleanup, clip_id: Option<Id>,
                       source_streams: &HashMap<Id, Vec<i64>>) -> Vec<crate::transcript::TimelineWord> {
        let eligible: HashSet<Id> = self.transcribed_clips(false).into_iter()
            .filter(|(c, _)| clip_id.is_none_or(|id| id == c.id) && !self.censor_streams(c, source_streams).is_empty())
            .map(|(c, _)| c.id).collect();
        self.timeline_words(transcripts, false).into_iter()
            .filter(|w| eligible.contains(&w.clip_id) && w.range.duration > Time::ZERO && cleanup.is_profane(&w.text))
            .collect()
    }

    /// Censors the reviewed words (`choices` by `word_id`) and removes the previous censors asked for, checked
    /// against the transcripts as they are now, all as one change; timed captions saying those words are masked.
    #[allow(clippy::too_many_arguments)]
    pub fn auto_censor(&mut self, transcripts: &HashMap<Id, Transcript>, choices: &HashMap<String, CensorSound>,
                       cleanup: &CaptionCleanup, pitch: f64, level: f64, replacements: &HashMap<String, HashMap<i64, Vec<u8>>>,
                       removing: &[PreviousCensor], source_streams: &HashMap<Id, Vec<i64>>) -> EditResult<()> {
        let hits: Vec<_> = self.censor_hits(transcripts, cleanup, None, source_streams).into_iter()
            .filter(|h| choices.contains_key(&word_id(h.clip_id, h.index))).collect();
        let removing: HashSet<&PreviousCensor> = removing.iter().collect();
        let previous = self.previous_censors(transcripts, cleanup, None, source_streams);
        if (hits.is_empty() && removing.is_empty()) || hits.len() != choices.len() || !pitch.is_finite() || !level.is_finite()
            || !removing.iter().all(|r| previous.contains(r)) {
            return Err(EditError::OutOfRange);
        }
        let mut updated = self.clone();
        for t in 0..self.tracks.len() {
            for c in 0..self.tracks[t].clips.len() {
                let clip = &self.tracks[t].clips[c];
                let matches: Vec<_> = hits.iter().filter(|h| h.clip_id == clip.id).collect();
                let removals: Vec<_> = removing.iter().filter(|r| r.clip_id == clip.id).collect();
                if let (true, Some(file)) = (!matches.is_empty() || !removals.is_empty(), transcripts.get(&clip.media_id)) {
                    if self.tracks[t].locked { return Err(EditError::TrackLocked); }
                    let mut edits = clip.censors();
                    for prior in &removals {
                        edits.retain(|e| !(e.stream == prior.stream && e.source == prior.source && e.sound == prior.sound));
                    }
                    let streams = self.censor_streams(clip, source_streams);
                    let mut added = HashSet::new();
                    for hit in &matches {
                        let id = word_id(hit.clip_id, hit.index);
                        let Some(&sound) = choices.get(&id) else { continue };
                        let source = file.words[hit.index].range();
                        if !added.insert(source) { return Err(EditError::NoRoom); }
                        for &stream in &streams {
                            let pcm = replacements.get(&id).and_then(|r| r.get(&stream));
                            if matches!(sound, CensorSound::Reverse | CensorSound::Custom)
                                && !pcm.is_some_and(|p| !p.is_empty() && p.len() % 2 == 0) {
                                return Err(EditError::NoSound);
                            }
                            edits.retain(|e| !(e.source == source && e.stream == stream));
                            if edits.iter().any(|e| e.stream == stream && e.source.overlaps(&source)) { return Err(EditError::NoRoom); }
                            edits.push(WordCensor { source, stream, sound, pitch: pitch.clamp(100.0, 4000.0), level: level.clamp(0.0, 1.0),
                                                    replacement: pcm.map(|p| base64_encode(p)) });
                        }
                    }
                    updated.tracks[t].clips[c].set_censors(edits);
                }
                // Only timed captions: ordinary titles may share the same spelling by coincidence.
                if cleanup.profanity == ProfanityFilter::Off { continue; }
                let Some(mut title) = clip.title_content() else { continue };
                if title.words.is_empty() { continue; }
                let tokens = word_ranges(&title.text);
                if tokens.len() != title.words.len() { continue; }
                let letters = |s: &str| -> String { s.chars().filter(|c| c.is_alphabetic()).collect::<String>().to_lowercase() };
                let mut text = title.text.clone();
                for i in (0..tokens.len()).rev() {
                    let word_text = &title.text[tokens[i].clone()];
                    let word = &title.words[i];
                    let span = TimeRange::new(clip.timeline_time_at_source(word.start),
                                              clip.timeline_time_at_source(word.start + word.duration) - clip.timeline_time_at_source(word.start));
                    if !cleanup.is_profane(word_text)
                        || !hits.iter().any(|h| h.range.overlaps(&span) && letters(&h.text) == letters(word_text)) { continue; }
                    if self.tracks[t].locked { return Err(EditError::TrackLocked); }
                    let masked = cleanup.masked(word_text);
                    text.replace_range(tokens[i].clone(), &masked);
                    title.words[i].text = masked;
                }
                title.text = text;
                updated.tracks[t].clips[c].title = Some(title.to_value());
            }
        }
        *self = updated;
        Ok(())
    }
}

const BASE64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Bytes as base64, padded (how Swift writes `Data` in JSON).
pub fn base64_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16 | (*chunk.get(1).unwrap_or(&0) as u32) << 8 | *chunk.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            out.push(if i <= chunk.len() { BASE64[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    out
}

/// Base64 back to bytes; what can't be read is skipped.
pub fn base64_decode(text: &str) -> Vec<u8> {
    let (mut out, mut acc, mut bits) = (vec![], 0u32, 0);
    for c in text.bytes() {
        let Some(v) = BASE64.iter().position(|&b| b == c) else { continue };
        acc = acc << 6 | v as u32;
        bits += 6;
        if bits >= 8 { bits -= 8; out.push((acc >> bits) as u8); acc &= (1 << bits) - 1; }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn swear_words_by_the_lists_and_how_captions_show_them() {
        let mut cleanup = CaptionCleanup { profanity: ProfanityFilter::Mask, ..Default::default() };
        for w in ["Fuck!", "motherfucker", "Scheiße", "shitty", "WTF"] { assert!(cleanup.is_profane(w), "{w}"); }
        for w in ["class", "assess", "Dickens", ""] { assert!(!cleanup.is_profane(w), "{w}"); }
        assert_eq!(cleanup.masked("Fuck!"), "F***!");
        cleanup.profanity = ProfanityFilter::Hide;
        assert_eq!(cleanup.masked("shit,"), "****,");
        cleanup.allowed_words = vec!["ass".into()];
        cleanup.extra_profanity = vec!["frick*".into()];
        assert!(!cleanup.is_profane("ass") && cleanup.is_profane("fricking"));
    }

    #[test]
    fn replacements_round_trip_as_base64() {
        for bytes in [vec![], vec![1u8], vec![1, 2], vec![1, 2, 3], vec![255, 0, 128, 7]] {
            assert_eq!(base64_decode(&base64_encode(&bytes)), bytes);
        }
        assert_eq!(base64_encode(b"Ma"), "TWE=");
        let censor = WordCensor { source: TimeRange::new(Time::ZERO, Time(Time::PER_SECOND)), stream: 0, sound: CensorSound::Custom,
            pitch: 1000.0, level: 1.0, replacement: Some(base64_encode(&WordCensor::encode(&[0.5, -1.0], true))) };
        let back = censor.decoded();
        assert!((back[0] + 1.0).abs() < 1e-4 && (back[1] - 0.5).abs() < 1e-4);
    }
}
