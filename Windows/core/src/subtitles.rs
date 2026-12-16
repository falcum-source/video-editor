//! Captions as subtitle files (SRT, WebVTT) or a plain transcript, and as the samples of a soft subtitle track in a
//! video file: Core/Sources/EditorCore/SubtitleExport.swift and SoftSubtitles.swift. Captions are title clips on a
//! captions track; here they are read back as cues.

use crate::export_settings::ExportRange;
use crate::model::{Id, Project, Track, TrackKind};
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The kind of text file the captions are written as.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SubtitleFormat {
    Srt,
    #[serde(rename = "webVTT")]
    WebVtt,
    PlainText,
}

impl SubtitleFormat {
    pub const ALL: [SubtitleFormat; 3] = [SubtitleFormat::Srt, SubtitleFormat::WebVtt, SubtitleFormat::PlainText];
    pub fn title(self) -> &'static str {
        match self {
            SubtitleFormat::Srt => "SRT",
            SubtitleFormat::WebVtt => "WebVTT",
            SubtitleFormat::PlainText => "Plain text transcript",
        }
    }
    pub fn file_extension(self) -> &'static str {
        match self { SubtitleFormat::Srt => "srt", SubtitleFormat::WebVtt => "vtt", SubtitleFormat::PlainText => "txt" }
    }
}

/// One caption as a subtitle: its lines (split by "\n"), when it shows in the exported file, and its look.
#[derive(Clone, Debug, PartialEq)]
pub struct SubtitleCue {
    pub text: String,
    pub range: TimeRange,
    /// The title's look (its `TitleContent`, as saved), kept for formats that can carry some of it; None when
    /// styling is stripped.
    pub style: Option<Value>,
    /// Where the caption sits: the clip's `transform.y` (frame heights down from the centre).
    pub vertical_position: f64,
    /// Who says it, when the words have a speaker and `SubtitleOptions::speaker_names` names them: WebVTT writes it
    /// as a voice (`<v Name>`).
    pub speaker: Option<String>,
}

impl SubtitleCue {
    pub fn new(text: &str, range: TimeRange) -> SubtitleCue {
        SubtitleCue { text: text.into(), range, style: None, vertical_position: 0.38, speaker: None }
    }
}

/// Which captions, and how: the track (None: the top captions track), whether the look is kept, and the part of
/// the timeline (cues are cut to it and timed from its start, as the exported video is).
#[derive(Clone, Debug, PartialEq, Default)]
pub struct SubtitleOptions {
    pub track_id: Option<Id>,
    pub keep_styling: bool,
    pub range: ExportRange,
    /// Added to every cue after the range's start is taken off (e.g. a video that starts with a slate).
    pub offset: Time,
    /// Speakers' names (by the index on the captions' words), for WebVTT voices; empty for none.
    pub speaker_names: std::collections::BTreeMap<i64, String>,
}

/// A video track that holds captions: named "Captions" (also "Captions 2"…) with at least one title clip.
pub fn is_captions(track: &Track) -> bool {
    track.kind == TrackKind::Video && track.name.to_lowercase().starts_with("captions")
        && track.clips.iter().any(|c| c.title.is_some())
}

impl Project {
    /// The tracks with captions, top one first.
    pub fn caption_tracks(&self) -> Vec<&Track> { self.tracks.iter().filter(|t| is_captions(t)).rev().collect() }

    /// Every video track with title clips, top one first: what a subtitle export can be made from.
    pub fn subtitle_source_tracks(&self) -> Vec<&Track> {
        self.tracks.iter().filter(|t| t.kind == TrackKind::Video && t.clips.iter().any(|c| c.title.is_some())).rev().collect()
    }

    /// The same project with its captions tracks hidden: an export without burned-in captions.
    pub fn hiding_captions(&self) -> Project {
        let mut copy = self.clone();
        for t in copy.tracks.iter_mut() {
            if is_captions(t) { t.hidden = true; }
        }
        copy
    }

    /// The captions of a track as cues, in time order, cut to the range and timed from its start (plus the
    /// offset). Title clips with no words are left out.
    pub fn subtitle_cues(&self, options: &SubtitleOptions) -> Vec<SubtitleCue> {
        let Some(window) = options.range.resolve(self) else { return vec![] };
        self.subtitle_cues_in(options.track_id, options.keep_styling, window, options.offset - window.start, &options.speaker_names)
    }

    /// Cues in timeline time moved by `shift` (zero for a soft subtitle track, whose samples sit on the
    /// timeline's clock).
    pub fn subtitle_cues_in(&self, track_id: Option<Id>, keep_styling: bool, window: TimeRange, shift: Time,
                           speaker_names: &std::collections::BTreeMap<i64, String>) -> Vec<SubtitleCue> {
        let track = match track_id {
            Some(id) => self.tracks.iter().find(|t| t.id == id),
            None => self.caption_tracks().first().copied(),
        };
        let Some(track) = track else { return vec![] };
        let mut out = vec![];
        for clip in &track.clips {
            let Some(title) = &clip.title else { continue };
            let start = clip.start.max(window.start);
            let end = clip.end().min(window.end());
            if end <= start { continue; }
            let words = if keep_styling { title_display_text(title) } else { title_text(title).to_string() };
            let text = subtitle_writer::clean_lines(&words);
            if text.is_empty() { continue; }
            let y = if clip.transform.y.is_finite() { clip.transform.y } else { 0.0 };
            let speaker = if speaker_names.is_empty() { None } else {
                let words: Vec<crate::captions::TranscribedWord> = title.get("words").and_then(Value::as_array).into_iter().flatten()
                    .map(|w| crate::captions::TranscribedWord::new("", Time::ZERO, Time::ZERO, 1.0).said_by(w.get("speaker").and_then(Value::as_i64))).collect();
                crate::captions::main_speaker(&words).and_then(|s| speaker_names.get(&s).cloned())
            };
            out.push(SubtitleCue { text, range: TimeRange::new(start + shift, end - start),
                                   style: if keep_styling { Some(title.clone()) } else { None }, vertical_position: y, speaker });
        }
        out.sort_by_key(|c| c.range.start);
        out
    }

    /// The captions as the text of a subtitle file.
    pub fn subtitle_text(&self, format: SubtitleFormat, options: &SubtitleOptions) -> String {
        subtitle_writer::text(&self.subtitle_cues(options), format)
    }
}

// MARK: Reading a title's look (TitleContent, kept as saved)

fn title_text(title: &Value) -> &str { title.get("text").and_then(Value::as_str).unwrap_or("") }

/// The text as drawn: in capitals when `uppercase` is on.
fn title_display_text(title: &Value) -> String {
    if title.get("uppercase").and_then(Value::as_bool).unwrap_or(false) { title_text(title).to_uppercase() } else { title_text(title).into() }
}

/// The words of a text, as drawn one by one: what lies between spaces and line breaks (byte ranges).
pub fn word_ranges(text: &str) -> Vec<std::ops::Range<usize>> {
    let mut out = vec![];
    let mut start: Option<usize> = None;
    for (i, ch) in text.char_indices() {
        let blank = ch.is_whitespace();
        if blank { if let Some(s) = start.take() { out.push(s..i); } }
        if !blank && start.is_none() { start = Some(i); }
    }
    if let Some(s) = start { out.push(s..text.len()); }
    out
}

/// Whether a word, as typed, sounds emphasised: it ends with "!", or it is in capitals (two letters or more).
pub fn is_emphatic(word: &str) -> bool {
    let letters: String = word.chars().filter(|c| c.is_alphabetic()).collect();
    if word.trim_matches(|c| "\"'”’)]»".contains(c)).ends_with('!') { return true; }
    letters.chars().count() >= 2 && letters == letters.to_uppercase() && letters != letters.to_lowercase()
}

/// Whether each drawn word is emphasised: from the title's timed `words` when they match, else from how it is typed.
fn emphasis(title: &Value, count: usize) -> Vec<bool> {
    if let Some(words) = title.get("words").and_then(Value::as_array) {
        if words.len() == count {
            return words.iter().map(|w| w.get("emphasis").and_then(Value::as_bool).unwrap_or(false)).collect();
        }
    }
    let text = title_text(title);
    let ranges = word_ranges(text);
    if ranges.len() != count { return vec![false; count]; }
    ranges.into_iter().map(|r| is_emphatic(&text[r])).collect()
}

/// Writes cues as SRT, WebVTT or a transcript. Times are rounded to the millisecond; a cue never ends before it
/// starts.
pub mod subtitle_writer {
    use super::{emphasis, word_ranges, SubtitleCue, SubtitleFormat};
    use crate::time::{Time, TimeRange};
    use serde_json::Value;

    pub fn text(cues: &[SubtitleCue], format: SubtitleFormat) -> String {
        match format {
            SubtitleFormat::Srt => srt(cues),
            SubtitleFormat::WebVtt => web_vtt(cues),
            SubtitleFormat::PlainText => transcript(cues, Time::seconds(2.0)),
        }
    }

    /// Numbered cues, "00:01:02,345 --> 00:01:04,000", the lines, a blank line. With styling: bold emphasised
    /// words and a font colour other than white, and `<`, `>` and `&` written as entities.
    pub fn srt(cues: &[SubtitleCue]) -> String {
        let mut out = String::new();
        for (i, cue) in cues.iter().enumerate() {
            let (start, end) = milliseconds(cue.range);
            out += &format!("{}\n{} --> {}\n", i + 1, timestamp(start, ","), timestamp(end, ","));
            if let Some(style) = &cue.style {
                let mut body = emphasised(&cue.text, style, escape);
                if let Some(hex) = style_hex(style) {
                    if hex != "#FFFFFF" { body = format!("<font color=\"{hex}\">{body}</font>"); }
                }
                out += &body;
            } else {
                out += &cue.text;
            }
            out += "\n\n";
        }
        out
    }

    /// "WEBVTT", then cues "00:01:02.345 --> 00:01:04.000". `<`, `>` and `&` are always escaped. With styling: a
    /// STYLE block with a class for each text colour, bold emphasised words, and the caption's place (`line`) and
    /// alignment as cue settings.
    pub fn web_vtt(cues: &[SubtitleCue]) -> String {
        let mut out = String::from("WEBVTT\n\n");
        let colors: std::collections::BTreeSet<String> = cues.iter()
            .filter_map(|c| c.style.as_ref().and_then(style_hex))
            .filter(|h| h != "#FFFFFF").collect();
        if !colors.is_empty() {
            out += "STYLE\n";
            for hex in &colors { out += &format!("::cue(.{}) {{ color: {hex}; }}\n", color_class(hex)); }
            out += "\n";
        }
        for (i, cue) in cues.iter().enumerate() {
            let (start, end) = milliseconds(cue.range);
            out += &format!("{}\n{} --> {}", i + 1, timestamp(start, "."), timestamp(end, "."));
            if let Some(style) = &cue.style {
                // transform.y is frame heights from the centre: 0 is the middle (50%), 0.5 the bottom edge.
                let line = (((0.5 + cue.vertical_position) * 100.0).round() as i64).clamp(0, 100);
                let align = match style.get("alignment").and_then(Value::as_str) {
                    Some("leading") => "start",
                    Some("trailing") => "end",
                    _ => "center",
                };
                out += &format!(" line:{line}% align:{align}");
            }
            out += "\n";
            if let Some(name) = cue.speaker.as_deref().map(|n| n.replace('\n', " ")).filter(|n| !n.is_empty()) {
                out += &format!("<v {}>", escape(&name));
            }
            if let Some(style) = &cue.style {
                let mut body = emphasised(&cue.text, style, escape);
                if let Some(hex) = style_hex(style) {
                    if hex != "#FFFFFF" { body = format!("<c.{}>{body}</c>", color_class(&hex)); }
                }
                out += &body;
            } else {
                out += &escape(&cue.text);
            }
            out += "\n\n";
        }
        out
    }

    /// The words alone: each caption's lines joined, captions run on in a paragraph, and a new paragraph after a
    /// pause of `paragraph_gap` or more (two seconds in `text`).
    pub fn transcript(cues: &[SubtitleCue], paragraph_gap: Time) -> String {
        let mut paragraphs: Vec<Vec<String>> = vec![];
        let mut last_end: Option<Time> = None;
        for cue in cues {
            let line = cue.text.split('\n').filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
            match (last_end, paragraphs.last_mut()) {
                (Some(end), Some(last)) if cue.range.start - end < paragraph_gap => last.push(line),
                _ => paragraphs.push(vec![line]),
            }
            last_end = Some(cue.range.end());
        }
        if paragraphs.is_empty() { return String::new(); }
        paragraphs.iter().map(|p| p.join(" ")).collect::<Vec<_>>().join("\n\n") + "\n"
    }

    /// "HH:MM:SS,mmm" (SRT) or "HH:MM:SS.mmm" (WebVTT).
    pub fn timestamp(milliseconds: i64, separator: &str) -> String {
        let ms = milliseconds.max(0);
        format!("{:02}:{:02}:{:02}{separator}{:03}", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// The cue's start and end in whole milliseconds (rounded), the end at least 1 ms after the start.
    pub fn milliseconds(range: TimeRange) -> (i64, i64) {
        let per_ms = Time::PER_SECOND as f64 / 1000.0;
        let start = ((range.start.0 as f64 / per_ms).round() as i64).max(0);
        let end = ((range.end().0 as f64 / per_ms).round() as i64).max(start + 1);
        (start, end)
    }

    /// Lines without blanks: a blank line would end the cue early in SRT and WebVTT. Carriage returns and tabs
    /// become plain line breaks and spaces.
    pub fn clean_lines(text: &str) -> String {
        text.replace("\r\n", "\n").replace('\r', "\n").replace('\t', " ")
            .split('\n')
            .map(|l| l.trim_matches(|c: char| c.is_whitespace() && c != '\n'))
            .filter(|l| !l.is_empty())
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn escape(text: &str) -> String { text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;") }

    /// The text with emphasised words (as the title marks them) wrapped in bold; every piece escaped.
    fn emphasised(text: &str, style: &Value, escape: fn(&str) -> String) -> String {
        let ranges = word_ranges(text);
        // The emphasis is worked out on the words as typed, which match the drawn ones one for one.
        let marks = emphasis(style, ranges.len());
        let mut out = String::new();
        let mut cursor = 0;
        for (i, r) in ranges.into_iter().enumerate() {
            out += &escape(&text[cursor..r.start]);
            let word = escape(&text[r.clone()]);
            if marks[i] { out += &format!("<b>{word}</b>"); } else { out += &word; }
            cursor = r.end;
        }
        out += &escape(&text[cursor..]);
        out
    }

    fn style_hex(style: &Value) -> Option<String> { hex_color(style.get("color")?) }

    /// "#RRGGBB" of an opaque-enough colour (an RGBA as saved); None when it is mostly see-through.
    pub fn hex_color(color: &Value) -> Option<String> {
        let part = |k: &str| {
            let v = color.get(k).and_then(Value::as_f64).unwrap_or(0.0);
            if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 }
        };
        if part("alpha") < 0.5 { return None; }
        let byte = |v: f64| (v * 255.0).round() as i64;
        Some(format!("#{:02X}{:02X}{:02X}", byte(part("red")), byte(part("green")), byte(part("blue"))))
    }

    fn color_class(hex: &str) -> String { format!("c{}", hex.trim_start_matches('#').to_lowercase()) }
}

/// The bytes of a 3GPP timed text ("tx3g", mov_text) track: the format a soft subtitle track and a chapter track use
/// in .mp4 and .mov files. Spec: 3GPP TS 26.245.
pub mod timed_text {
    use crate::time::TimeRange;

    /// One sample of the track: its text ("" for nothing shown) and when.
    #[derive(Clone, Debug, PartialEq, Eq, Hash)]
    pub struct Sample { pub text: String, pub range: TimeRange }

    /// Samples that cover the whole window, end to end, as a text track must: each cue's text, cut where the next
    /// one starts (samples can't overlap), with empty samples in the gaps. Cues outside the window are left out.
    pub fn samples(cues: &[(String, TimeRange)], window: TimeRange) -> Vec<Sample> {
        if window.duration <= crate::time::Time::ZERO { return vec![]; }
        let mut sorted: Vec<&(String, TimeRange)> = cues.iter()
            .filter(|c| c.1.end() > window.start && c.1.start < window.end() && c.1.duration > crate::time::Time::ZERO)
            .collect();
        sorted.sort_by_key(|c| c.1.start);
        let mut out = vec![];
        let mut cursor = window.start;
        for (i, cue) in sorted.iter().enumerate() {
            let start = cue.1.start.max(cursor);
            let mut end = cue.1.end().min(window.end());
            if let Some(next) = sorted.get(i + 1) { end = end.min(next.1.start.max(start)); }
            if end <= start { continue; }
            if start > cursor { out.push(Sample { text: String::new(), range: TimeRange::new(cursor, start - cursor) }); }
            out.push(Sample { text: cue.0.clone(), range: TimeRange::new(start, end - start) });
            cursor = end;
        }
        if cursor < window.end() {
            out.push(Sample { text: String::new(), range: TimeRange::new(cursor, window.end() - cursor) });
        }
        out
    }

    /// A sample's data: the text's length in UTF-8 bytes (16 bits, big-endian), then the text. Longer texts are
    /// cut (on a character) to 65 535 bytes.
    pub fn sample_data(text: &str) -> Vec<u8> {
        let mut cut = text.len();
        if cut > u16::MAX as usize {
            cut = 0;
            for (i, ch) in text.char_indices() {
                if i + ch.len_utf8() > u16::MAX as usize { break; }
                cut = i + ch.len_utf8();
            }
        }
        let bytes = &text.as_bytes()[..cut];
        let mut out = be16(bytes.len() as u16);
        out.extend_from_slice(bytes);
        out
    }

    /// The "tx3g" sample description (with its size and type header): white text on nothing, centred at the
    /// bottom of a box the size of the picture, in the default sans-serif font.
    pub fn sample_description(width: i64, height: i64, font_size: Option<i64>) -> Vec<u8> {
        let w = width.clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let h = height.clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let size = font_size.unwrap_or((height / 18).max(12)).clamp(0, 255) as u8;
        let mut body: Vec<u8> = vec![0, 0, 0, 0, 0, 0];   // reserved
        body.extend(be16(1));                               // data reference index
        body.extend(be32(0));                               // display flags
        body.push(1);                                       // horizontal justification: centre
        body.push(0xFF);                                    // vertical justification: bottom (-1)
        body.extend([0, 0, 0, 0]);                          // background colour: none
        for v in [0, 0, h as u16, w as u16] { body.extend(be16(v)); }   // text box
        // Default style: every character, font 1, plain, the size, opaque white.
        for v in [0, 0, 1] { body.extend(be16(v)); }
        body.extend([0, size, 255, 255, 255, 255]);
        let name = b"Sans-Serif";
        let mut ftab = be16(1);
        ftab.extend(be16(1));
        ftab.push(name.len() as u8);
        ftab.extend_from_slice(name);
        body.extend(be32(8 + ftab.len() as u32));
        body.extend_from_slice(b"ftab");
        body.extend(ftab);
        let mut out = be32(8 + body.len() as u32);
        out.extend_from_slice(b"tx3g");
        out.extend(body);
        out
    }

    fn be16(v: u16) -> Vec<u8> { v.to_be_bytes().to_vec() }
    fn be32(v: u32) -> Vec<u8> { v.to_be_bytes().to_vec() }
}
