//! Transcripts and text-based editing, as in Core/Sources/EditorCore/Transcript.swift and TranscriptEdits.swift. Each
//! media file with speech gets a transcript, its words timed in the file's own time; the timeline's words are found by
//! mapping every clip's piece of its file through the clip's timing, so they follow every edit. Transcripts are kept
//! beside the project, not in it. Deleting words ripples the timeline (`extract_ranges`), lifting them leaves a gap
//! (`lift_ranges`), and words chosen in a file's transcript are put on the timeline as a three-point edit.

use crate::edits::{EditError, EditResult};
use crate::marks::SourceEditMode;
use crate::model::*;
use crate::time::{FrameRate, Time, TimeRange};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeMap, HashMap};

/// One word of a media file's transcript, timed in the file's own time.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct TranscriptWord {
    pub text: String,
    pub start: Time,
    pub duration: Time,
    /// How sure the recogniser is, 0…1 (0 when it doesn't say).
    pub confidence: f64,
    /// Who says it: an index into `Transcript::speakers`; None when not known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker: Option<i64>,
}

impl TranscriptWord {
    pub fn new(text: &str, start: Time, duration: Time, confidence: f64, speaker: Option<i64>) -> TranscriptWord {
        TranscriptWord { text: text.into(), start, duration: duration.max(Time::ZERO),
                         confidence: if confidence.is_finite() { confidence.clamp(0.0, 1.0) } else { 0.0 }, speaker }
    }
    pub fn end(&self) -> Time { self.start + self.duration }
    pub fn range(&self) -> TimeRange { TimeRange::new(self.start, self.duration) }
}

impl<'de> Deserialize<'de> for TranscriptWord {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { text: Option<String>, start: Option<Time>, duration: Option<Time>, confidence: Option<f64>, speaker: Option<i64> }
        let r = Raw::deserialize(d)?;
        Ok(TranscriptWord::new(&r.text.unwrap_or_default(), r.start.unwrap_or_default(), r.duration.unwrap_or_default(),
                               r.confidence.unwrap_or(0.0), r.speaker))
    }
}

/// A stretch said by one speaker, for showing the transcript in paragraphs.
#[derive(Clone, Debug, PartialEq)]
pub struct SpeakerTurn {
    pub speaker: Option<i64>,
    /// The words of the turn (first and last index into the word list it was made from).
    pub words: (usize, usize),
}

/// Everything said in one media file.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Transcript {
    pub format: i64,
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    /// The language it was heard in, as a locale identifier ("en-US").
    pub locale: String,
    /// In time order.
    pub words: Vec<TranscriptWord>,
    /// Speakers' names, for `TranscriptWord::speaker`.
    pub speakers: Vec<String>,
}

impl<'de> Deserialize<'de> for Transcript {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw { format: Option<i64>, #[serde(rename = "mediaID")] media_id: Id, locale: Option<String>,
                     words: Option<Vec<TranscriptWord>>, speakers: Option<Vec<String>> }
        let r = Raw::deserialize(d)?;
        let mut t = Transcript::new(r.media_id, &r.locale.unwrap_or_default(), r.words.unwrap_or_default(), r.speakers.unwrap_or_default());
        t.format = r.format.unwrap_or(Transcript::CURRENT_FORMAT);
        Ok(t)
    }
}

impl Transcript {
    pub const CURRENT_FORMAT: i64 = 1;

    pub fn new(media_id: Id, locale: &str, words: Vec<TranscriptWord>, speakers: Vec<String>) -> Transcript {
        let mut words: Vec<TranscriptWord> = words.into_iter().filter(|w| !w.text.trim().is_empty()).collect();
        words.sort_by_key(|w| w.start);
        Transcript { format: Self::CURRENT_FORMAT, media_id, locale: locale.into(), words, speakers }
    }

    /// The file's text (keys sorted, as the iPad writes it).
    pub fn encoded(&self) -> String {
        serde_json::to_string(&serde_json::to_value(self).expect("a transcript always encodes")).expect("a transcript always encodes")
    }

    /// None for a file that isn't a transcript, or one written by a newer app.
    pub fn decode(text: &str) -> Option<Transcript> {
        serde_json::from_str::<Transcript>(text).ok().filter(|t| t.format <= Self::CURRENT_FORMAT)
    }

    /// The words as text, spaces between them.
    pub fn text(&self) -> String { self.words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ") }

    /// The part of the file a run of words covers, widened to whole frames and kept inside the file (`media_length`,
    /// when known). None for an empty or out-of-range selection.
    pub fn source_range(&self, first: usize, last: usize, rate: FrameRate, media_length: Option<Time>) -> Option<TimeRange> {
        if first > last || last >= self.words.len() { return None; }
        let chosen = &self.words[first..=last];
        let a = chosen.iter().map(|w| w.start).min()?;
        let b = chosen.iter().map(|w| w.end()).max()?;
        let (mut start, mut end) = (rate.floor(a).max(Time::ZERO), rate.ceil(b));
        if let Some(length) = media_length { end = end.min(length); start = start.min(length); }
        if end > start { Some(TimeRange::new(start, end - start)) } else { None }
    }

    /// Runs of words by one speaker (one turn when no speakers are known).
    pub fn turns(&self) -> Vec<SpeakerTurn> { Self::turns_of(&self.words.iter().map(|w| w.speaker).collect::<Vec<_>>()) }

    pub fn turns_of(speakers: &[Option<i64>]) -> Vec<SpeakerTurn> {
        let mut out = vec![];
        let mut from = 0;
        for i in 1..speakers.len() {
            if speakers[i] != speakers[i - 1] {
                out.push(SpeakerTurn { speaker: speakers[from], words: (from, i - 1) });
                from = i;
            }
        }
        if !speakers.is_empty() { out.push(SpeakerTurn { speaker: speakers[from], words: (from, speakers.len() - 1) }); }
        out
    }
}

/// A word as it is heard on the timeline: where it plays and which clip plays it.
#[derive(Clone, Debug, PartialEq)]
pub struct TimelineWord {
    pub text: String,
    /// Where it is heard on the timeline (not snapped to frames).
    pub range: TimeRange,
    pub clip_id: Id,
    pub track_id: Id,
    pub media_id: Id,
    /// The word's index in its media's transcript.
    pub index: usize,
    pub confidence: f64,
    pub speaker: Option<i64>,
}

impl TimelineWord {
    pub fn start(&self) -> Time { self.range.start }
    pub fn end(&self) -> Time { self.range.end() }
}

fn between(a: Time, b: Time) -> TimeRange { TimeRange::new(a, b - a) }

impl Clip {
    /// The words of a transcript this clip plays, timed on the timeline, in the order they are heard. A word counts
    /// when at least half of it (any of it, for a word of no length) is in the clip's piece of the file.
    pub fn timeline_words(&self, transcript: &Transcript, track_id: Id) -> Vec<TimelineWord> {
        if self.freeze || self.duration <= Time::ZERO { return vec![]; }
        let piece = self.source_range();
        let mut out = vec![];
        for (i, word) in transcript.words.iter().enumerate() {
            if word.start >= piece.end() { break; }
            let (from, to) = (word.start.max(piece.start), word.end().min(piece.end()));
            if word.duration > Time::ZERO {
                if to <= from || (to - from).0 * 2 < word.duration.0 { continue; }
            } else if !piece.contains(word.start) {
                continue;
            }
            let (a, b) = (self.timeline_time_at_source(from), self.timeline_time_at_source(to));
            let lo = a.min(b).clamped(self.start, self.end());
            let hi = a.max(b).clamped(self.start, self.end());
            out.push(TimelineWord { text: word.text.clone(), range: between(lo, hi), clip_id: self.id, track_id,
                                    media_id: self.media_id, index: i, confidence: word.confidence, speaker: word.speaker });
        }
        // A reversed clip plays its words last first.
        if self.reversed { out.sort_by_key(|w| w.start()); }
        out
    }
}

/// How words are compared in a search.
pub mod search {
    use crate::bins::fold_text;

    /// A word as it is compared: lower case, without accents and without punctuation ("Don't," → "dont").
    pub fn token(text: &str) -> String { fold_text(text).chars().filter(|c| c.is_alphanumeric()).collect() }

    /// A search's words as tokens (empty ones dropped).
    pub fn tokens(query: &str) -> Vec<String> { query.split_whitespace().map(token).filter(|t| !t.is_empty()).collect() }

    /// Where a search is found in a list of words: index runs (first, last), in order, not overlapping. One search
    /// word is found inside a word; with several, the first must end a word, the last start one and the others be
    /// whole words.
    pub fn matches(query: &str, words: &[String]) -> Vec<(usize, usize)> {
        let q = tokens(query);
        if q.is_empty() { return vec![]; }
        let w: Vec<String> = words.iter().map(|x| token(x)).collect();
        let mut out = vec![];
        let mut i = 0;
        while i + q.len() <= w.len() {
            let ok = q.iter().enumerate().all(|(k, part)| {
                let word = &w[i + k];
                if q.len() == 1 { word.contains(part.as_str()) }
                else if k == 0 { word.ends_with(part.as_str()) }
                else if k == q.len() - 1 { word.starts_with(part.as_str()) }
                else { word == part }
            });
            if ok { out.push((i, i + q.len() - 1)); i += q.len(); } else { i += 1; }
        }
        out
    }
}

/// What "remove fillers and pauses" looks for.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct FillerSettings {
    /// The transcript's language ("en", "en-US"): picks the filler list.
    pub language: String,
    /// Filler words and short phrases by language code.
    pub fillers: BTreeMap<String, Vec<String>>,
    pub remove_fillers: bool,
    pub remove_pauses: bool,
    /// A silence at least this long between words is a pause.
    pub min_pause: Time,
    /// How much of each pause is kept (half at each side).
    pub keep_pause: Time,
    /// Below this loudness (0…1 of full scale) the sound counts as quiet, when the sound's shape is known.
    pub quiet_level: f64,
}

impl Default for FillerSettings {
    fn default() -> Self {
        let list = |words: &[&str]| words.iter().map(|w| w.to_string()).collect::<Vec<_>>();
        let fillers = BTreeMap::from([
            ("en".to_string(), list(&["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "mm", "like", "you know", "i mean"])),
            ("nl".to_string(), list(&["eh", "euh", "uh", "uhm", "ehm", "hm", "zeg maar", "weet je"])),
            ("fr".to_string(), list(&["euh", "heu", "hum", "ben", "bah", "genre", "du coup"])),
            ("de".to_string(), list(&["äh", "ähm", "öh", "öhm", "hm", "halt", "sozusagen"])),
            ("es".to_string(), list(&["eh", "em", "este", "pues", "o sea", "bueno"])),
            ("it".to_string(), list(&["ehm", "eh", "cioè", "tipo", "allora"])),
            ("pt".to_string(), list(&["é", "ãh", "tipo", "né", "então"])),
        ]);
        FillerSettings { language: "en".into(), fillers, remove_fillers: true, remove_pauses: true, min_pause: Time::seconds(1.0),
                         keep_pause: Time::seconds(0.25), quiet_level: 0.03 }
    }
}

impl FillerSettings {
    /// The filler phrases for `language` (its own code first, then the part before "-" or "_"), as token lists, the
    /// longest first so "you know" wins over a one-word filler.
    pub fn phrases(&self) -> Vec<Vec<String>> {
        let code = self.language.to_lowercase();
        let base = code.split(['-', '_']).next().unwrap_or("").to_string();
        let list = self.fillers.get(&code).or(self.fillers.get(&self.language)).or(self.fillers.get(&base)).cloned().unwrap_or_default();
        let mut out: Vec<Vec<String>> = list.iter().map(|p| search::tokens(p)).filter(|t| !t.is_empty()).collect();
        out.sort_by_key(|p| std::cmp::Reverse(p.len()));
        out
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CutReason { Filler, Pause }

/// One stretch "remove fillers and pauses" would cut, for its preview.
#[derive(Clone, Debug, PartialEq)]
pub struct TranscriptCut {
    pub reason: CutReason,
    /// On the timeline, on whole frames.
    pub range: TimeRange,
    /// The filler said (empty for a pause).
    pub text: String,
    /// The words it covers (first and last index); None for a pause.
    pub words: Option<(usize, usize)>,
}

impl Project {
    /// The clips whose words are on the timeline's transcript: clips whose sound plays and that aren't muted; with
    /// `audible_only`, not on muted tracks either.
    pub fn transcribed_clips(&self, audible_only: bool) -> Vec<(Clip, Id)> {
        let mut out = vec![];
        for track in &self.tracks {
            if audible_only && track.muted { continue; }
            for clip in &track.clips {
                if clip.muted || !self.has_sound(clip) { continue; }
                if track.kind == TrackKind::Video && !self.plays_own_sound(clip) { continue; }
                out.push((clip.clone(), track.id));
            }
        }
        out
    }

    /// Every transcribed word on the timeline, in the order heard (ties: the higher track first, as in the track
    /// list). `transcripts` by media id; clips of media without one give no words.
    pub fn timeline_words(&self, transcripts: &HashMap<Id, Transcript>, audible_only: bool) -> Vec<TimelineWord> {
        let mut out = vec![];
        for (clip, track_id) in self.transcribed_clips(audible_only) {
            if let Some(t) = transcripts.get(&clip.media_id) { out.extend(clip.timeline_words(t, track_id)); }
        }
        let order: HashMap<Id, usize> = self.tracks.iter().enumerate().map(|(i, t)| (t.id, i)).collect();
        out.sort_by(|a, b| a.start().cmp(&b.start())
            .then_with(|| order.get(&a.track_id).unwrap_or(&0).cmp(order.get(&b.track_id).unwrap_or(&0)))
            .then(a.index.cmp(&b.index)));
        out
    }

    /// The media files on the timeline with speech that have no transcript yet (in timeline order).
    pub fn untranscribed_media(&self, transcripts: &HashMap<Id, Transcript>) -> Vec<Id> {
        let mut out = vec![];
        for (clip, _) in self.transcribed_clips(false) {
            if !transcripts.contains_key(&clip.media_id) && !out.contains(&clip.media_id) { out.push(clip.media_id); }
        }
        out
    }

    /// The timeline stretch a run of words covers, widened to whole frames.
    pub fn timeline_range_of_words(&self, words: &[TimelineWord], first: usize, last: usize) -> Option<TimeRange> {
        if first > last || last >= words.len() { return None; }
        let chosen = &words[first..=last];
        let rate = self.settings.frame_rate;
        let start = rate.floor(chosen.iter().map(|w| w.start()).min()?).max(Time::ZERO);
        let end = rate.ceil(chosen.iter().map(|w| w.end()).max()?);
        if end > start { Some(between(start, end)) } else { None }
    }

    /// Where a search is said on the timeline: the stretches of the matching words (not snapped), in time order.
    pub fn search_transcript(&self, query: &str, words: &[TimelineWord]) -> Vec<TimeRange> {
        let texts: Vec<String> = words.iter().map(|w| w.text.clone()).collect();
        search::matches(query, &texts).into_iter().filter_map(|(a, b)| {
            let chosen = &words[a..=b];
            Some(between(chosen.iter().map(|w| w.start()).min()?, chosen.iter().map(|w| w.end()).max()?))
        }).collect()
    }

    // MARK: Edits

    /// Ranges snapped outwards to frames, without empty ones, merged where they touch, in time order.
    pub fn normalized_cuts(&self, ranges: &[TimeRange]) -> Vec<TimeRange> {
        let rate = self.settings.frame_rate;
        let mut snapped: Vec<TimeRange> = ranges.iter().filter_map(|r| {
            let (a, b) = (rate.floor(r.start).max(Time::ZERO), rate.ceil(r.end()));
            if b > a { Some(between(a, b)) } else { None }
        }).collect();
        snapped.sort_by_key(|r| r.start);
        let mut out: Vec<TimeRange> = vec![];
        for r in snapped {
            match out.last_mut() {
                Some(last) if r.start <= last.end() => { let end = last.end().max(r.end()); last.duration = end - last.start; }
                _ => out.push(r),
            }
        }
        out
    }

    /// Removes stretches of the timeline and closes the gaps (a ripple delete, as `extract` does between the marks):
    /// the chosen tracks (every unlocked one when None) and the tracks of clips linked to what is cut. Gives the
    /// stretches removed, in timeline time before the edit.
    pub fn extract_ranges(&mut self, ranges: &[TimeRange], track_ids: Option<&[Id]>) -> EditResult<Vec<TimeRange>> {
        let cuts = self.normalized_cuts(ranges);
        if cuts.is_empty() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            for &range in cuts.iter().rev() {
                let ts = p.marked_tracks(track_ids, range)?;
                p.carve(&ts.iter().copied().collect::<Vec<_>>(), range);
                p.ripple_shift(&ts, range.end(), -range.duration)?;
            }
            Ok(())
        })?;
        Ok(cuts)
    }

    /// Removes stretches of the timeline and leaves gaps (as `lift` does between the marks).
    pub fn lift_ranges(&mut self, ranges: &[TimeRange], track_ids: Option<&[Id]>) -> EditResult<Vec<TimeRange>> {
        let cuts = self.normalized_cuts(ranges);
        if cuts.is_empty() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            for &range in cuts.iter().rev() {
                let ts = p.marked_tracks(track_ids, range)?;
                p.carve(&ts.into_iter().collect::<Vec<_>>(), range);
            }
            Ok(())
        })?;
        Ok(cuts)
    }

    /// Cuts silences out and closes the gaps (SilenceRemoval.swift's edit): as `extract_ranges`.
    pub fn remove_silences(&mut self, ranges: &[TimeRange], track_ids: Option<&[Id]>) -> EditResult<Vec<TimeRange>> {
        self.extract_ranges(ranges, track_ids)
    }

    /// Where a moment ends up after `cuts` (normalized) are rippled out: for keeping the playhead on the same moment.
    pub fn time_after_cuts(time: Time, cuts: &[TimeRange]) -> Time {
        let mut shift = Time::ZERO;
        for cut in cuts {
            if time >= cut.end() { shift += cut.duration } else if time > cut.start { shift += time - cut.start }
        }
        time - shift
    }

    /// Puts a part of a media file (in the file's own time) on the timeline as a three-point edit: at the timeline's
    /// in mark, else at `playhead`. The file's own source marks and the timeline's out mark are left as they were.
    pub fn insert_source_range(&mut self, media_id: Id, range: TimeRange, mode: SourceEditMode, playhead: Time,
                               video_track: Option<Id>, audio_track: Option<Id>) -> EditResult<Vec<Clip>> {
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?;
        if item.kind != MediaKind::Video && item.kind != MediaKind::Audio { return Err(EditError::WrongTrackKind); }
        let rate = self.settings.frame_rate;
        let (start, end) = (rate.floor(range.start).max(Time::ZERO), item.duration.min(rate.ceil(range.end())));
        if end - start < rate.frame() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            let (kept_source, kept_out) = (p.source_marks.clone(), p.out_point);
            p.source_marks.retain(|m| m.media_id != media_id);
            p.source_marks.push(SourceMarks { media_id, in_point: Some(start), out_point: Some(end) });
            // An out mark alone would place the words to end there; the words' own length is wanted.
            p.out_point = None;
            let placed = p.source_edit(media_id, mode, playhead, video_track, audio_track, false)?;
            p.source_marks = kept_source;
            p.out_point = kept_out;
            if let (Some(i), Some(o)) = (p.in_point, p.out_point) { if o <= i { p.out_point = None; } }
            Ok(placed)
        })
    }

    // MARK: Fillers and pauses

    /// The fillers and pauses in a list of timeline words, for a preview: in time order, not overlapping. `quiet`:
    /// the timeline's quiet stretches when the sound's shape is known; a pause is then cut only where it is quiet.
    pub fn find_fillers(&self, words: &[TimelineWord], s: &FillerSettings, quiet: Option<&[TimeRange]>) -> Vec<TranscriptCut> {
        let rate = self.settings.frame_rate;
        let mut out = vec![];
        if s.remove_fillers {
            let phrases = s.phrases();
            let tokens: Vec<String> = words.iter().map(|w| search::token(&w.text)).collect();
            let mut i = 0;
            while i < words.len() {
                let Some(phrase) = phrases.iter().find(|p| i + p.len() <= tokens.len() && tokens[i..i + p.len()] == p[..]) else { i += 1; continue };
                let last = i + phrase.len() - 1;
                let from = words[i..=last].iter().map(|w| w.start()).min().unwrap();
                let to = words[i..=last].iter().map(|w| w.end()).max().unwrap();
                // Cut on frames without biting into the words either side.
                let (mut a, mut b) = (rate.floor(from), rate.ceil(to));
                if i > 0 { a = a.max(rate.ceil(words[i - 1].end()).min(rate.snap(from))); }
                if last + 1 < words.len() { b = b.min(rate.floor(words[last + 1].start()).max(rate.snap(to))); }
                if b > a {
                    out.push(TranscriptCut { reason: CutReason::Filler, range: between(a, b),
                        text: words[i..=last].iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" "), words: Some((i, last)) });
                }
                i = last + 1;
            }
        }
        if s.remove_pauses && s.min_pause > Time::ZERO {
            let mut gaps: Vec<TimeRange> = vec![];
            if words.is_empty() {
                gaps = quiet.unwrap_or(&[]).iter().copied().filter(|q| q.duration >= s.min_pause).collect();
            } else {
                let mut heard_until = words[0].end();
                for w in &words[1..] {
                    if w.start() - heard_until >= s.min_pause { gaps.push(between(heard_until, w.start())); }
                    heard_until = heard_until.max(w.end());
                }
                if let Some(quiet) = quiet {
                    gaps = gaps.iter().flat_map(|gap| quiet.iter().filter_map(move |q| {
                        let (a, b) = (gap.start.max(q.start), gap.end().min(q.end()));
                        if b - a >= s.min_pause { Some(between(a, b)) } else { None }
                    })).collect();
                }
            }
            let keep = Time(s.keep_pause.0.max(0) / 2);
            for gap in gaps {
                // Inwards to frames, so nothing said is cut.
                let (a, b) = (rate.ceil(gap.start + keep), rate.floor(gap.end() - keep));
                if b > a { out.push(TranscriptCut { reason: CutReason::Pause, range: between(a, b), text: String::new(), words: None }); }
            }
        }
        out.sort_by_key(|c| c.range.start);
        // A filler inside a pause found from the sound alone: the longer one stays.
        let mut kept: Vec<TranscriptCut> = vec![];
        for cut in out {
            match kept.last_mut() {
                Some(last) if cut.range.overlaps(&last.range) => { if cut.range.duration > last.range.duration { *last = cut; } }
                _ => kept.push(cut),
            }
        }
        kept
    }

    /// Maps stretches of a media file (its own time) to the timeline through every clip of it whose sound plays.
    pub fn timeline_ranges_of_media(&self, media_id: Id, ranges: &[TimeRange]) -> Vec<TimeRange> {
        let mut out = vec![];
        for (clip, _) in self.transcribed_clips(false) {
            if clip.media_id != media_id { continue; }
            let piece = clip.source_range();
            for r in ranges {
                let (a, b) = (r.start.max(piece.start), r.end().min(piece.end()));
                if b <= a { continue; }
                let (x, y) = (clip.timeline_time_at_source(a), clip.timeline_time_at_source(b));
                let (lo, hi) = (x.min(y).clamped(clip.start, clip.end()), x.max(y).clamped(clip.start, clip.end()));
                if hi > lo { out.push(between(lo, hi)); }
            }
        }
        out.sort_by_key(|r| r.start);
        out
    }

    /// Where the timeline is quiet: stretches quiet in every file transcribed there. `quiet_by_media`: each file's
    /// quiet stretches in its own time.
    pub fn quiet_timeline(&self, quiet_by_media: &HashMap<Id, Vec<TimeRange>>) -> Vec<TimeRange> {
        let clips = self.transcribed_clips(false);
        if clips.is_empty() { return vec![]; }
        // Loud stretches of the timeline: every clip's piece minus its quiet parts.
        let mut loud = vec![];
        for (clip, _) in &clips {
            let quiet: Vec<TimeRange> = self.timeline_ranges_of_media(clip.media_id, quiet_by_media.get(&clip.media_id).map(|v| v.as_slice()).unwrap_or(&[]))
                .into_iter().filter(|q| q.overlaps(&clip.range())).collect();
            let mut cursor = clip.start;
            for q in quiet {
                if q.end() <= cursor { continue; }
                if q.start > cursor { loud.push(between(cursor, q.start.min(clip.end()))); }
                cursor = cursor.max(q.end());
            }
            if cursor < clip.end() { loud.push(between(cursor, clip.end())); }
        }
        loud.sort_by_key(|r| r.start);
        let mut out = vec![];
        let mut cursor = Time::ZERO;
        for l in loud {
            if l.start > cursor { out.push(between(cursor, l.start)); }
            cursor = cursor.max(l.end());
        }
        if cursor < self.duration() { out.push(between(cursor, self.duration())); }
        out
    }

    // MARK: Scene cuts (SceneDetection.swift's edits)

    /// Where cuts in a clip's media (media times) fall on the timeline inside the clip: on frames, at least a frame
    /// from its ends and from each other, in time order. None for a freeze frame or a clip without media of its own
    /// length.
    pub fn scene_cut_times(&self, clip_id: Id, cuts: &[Time]) -> Vec<Time> {
        let Some(clip) = self.clip(clip_id) else { return vec![] };
        if clip.freeze || self.source_length(clip).is_none() { return vec![]; }
        let range = clip.source_range();
        let frame = self.frame();
        let mut out: Vec<Time> = cuts.iter().filter(|&&c| c > range.start && c < range.end())
            .map(|&c| self.settings.frame_rate.snap(clip.timeline_time_at_source(c)))
            .filter(|&t| t - clip.start >= frame && clip.end() - t >= frame).collect();
        out.sort();
        let mut kept: Vec<Time> = vec![];
        for t in out { if kept.last().is_none_or(|&l| t - l >= frame) { kept.push(t); } }
        kept
    }

    /// Cuts a clip (and its linked clips) at every cut in its media. Gives the ids of its pieces in time order; the
    /// first keeps the clip's id. `OutOfRange` when no cut falls inside it.
    pub fn split_at_scene_cuts(&mut self, clip_id: Id, cuts: &[Time]) -> EditResult<Vec<Id>> {
        self.unlocked_group(clip_id)?;
        let times = self.scene_cut_times(clip_id, cuts);
        if times.is_empty() { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            let mut rights = vec![];
            // Latest first, so the clip keeps its id as the left piece each time.
            for &t in times.iter().rev() { rights.push(p.split(clip_id, t)?.1); }
            rights.reverse();
            Ok(std::iter::once(clip_id).chain(rights).collect())
        })
    }

    /// A timeline marker at every cut in a clip's media, named "Scene 2", "Scene 3"…. A time that already has a
    /// marker gets none. Gives the markers added.
    pub fn add_scene_markers(&mut self, clip_id: Id, cuts: &[Time], color: MarkerColor) -> EditResult<Vec<Marker>> {
        if self.clip(clip_id).is_none() { return Err(EditError::NoSuchClip); }
        let mut added = vec![];
        for (n, t) in self.scene_cut_times(clip_id, cuts).into_iter().enumerate() {
            if self.markers.iter().any(|m| m.time == t) { continue; }
            added.push(self.add_marker(t, &format!("Scene {}", n + 2), color));
        }
        Ok(added)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn searches_find_phrases_across_words() {
        let words: Vec<String> = ["So,", "concatenate", "the", "Café's", "menu"].iter().map(|s| s.to_string()).collect();
        assert_eq!(search::matches("cat", &words), vec![(1, 1)]);
        assert_eq!(search::matches("nate the cafes", &words), vec![(1, 3)]);
        assert_eq!(search::token("Don't,"), "dont");
    }

    #[test]
    fn cuts_move_later_times_back() {
        let s = |x: i64| Time(x * Time::PER_SECOND);
        let cuts = [TimeRange::new(s(1), s(1)), TimeRange::new(s(5), s(2))];
        assert_eq!(Project::time_after_cuts(s(6), &cuts), s(4));
        assert_eq!(Project::time_after_cuts(s(1) + Time(5), &cuts), s(1));
    }
}
