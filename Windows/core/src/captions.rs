//! Captions, as Core/Sources/EditorCore/Captions.swift: heard words cut into readable captions and put on the
//! timeline as title clips on a "Captions" track, the same model and project-file form as the iPad's. Also SubRip
//! (.srt) and WebVTT (.vtt) in and out, and the captions laid out (lines, times, each word's moment, the look) for
//! the picture renderer, which draws them.
//!
//! Text lengths are counted in characters (Swift counts what a reader sees as one letter; the two differ only for
//! letters made of several characters, such as some emoji).

use crate::model::{Id, MediaKind, Project, TrackKind};
use crate::time::{FrameRate, Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fmt;

/// One word heard in the timeline's sound, with when it is said (on the timeline).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TranscribedWord {
    pub text: String,
    pub start: Time,
    pub duration: Time,
    /// How sure the recogniser is, 0…1 (1 when it doesn't say).
    #[serde(default = "one")]
    pub confidence: f64,
    /// Who says it (an index into the transcript's speakers); None when not known.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub speaker: Option<i64>,
}

fn one() -> f64 { 1.0 }

impl TranscribedWord {
    pub fn new(text: &str, start: Time, duration: Time, confidence: f64) -> TranscribedWord {
        TranscribedWord { text: text.into(), start, duration, confidence, speaker: None }
    }
    pub fn said_by(self, speaker: Option<i64>) -> TranscribedWord { TranscribedWord { speaker, ..self } }
    pub fn end(&self) -> Time { self.start + self.duration }
}

// MARK: Titles' look (TitleContent in the project file)

/// A colour as the project file has it.
pub fn rgba(red: f64, green: f64, blue: f64, alpha: f64) -> Value { json!({"red": red, "green": green, "blue": blue, "alpha": alpha}) }

/// A title's words and look (TitleContent) with the iPad's defaults, `changes` (some of its keys) on top.
pub fn title_content(changes: Value) -> Value {
    let mut t = json!({
        "text": "Title", "fontName": "HelveticaNeue-Bold", "size": 0.08, "color": rgba(1.0, 1.0, 1.0, 1.0),
        "alignment": "center", "background": rgba(0.0, 0.0, 0.0, 0.0), "backgroundStyle": "box", "outlineWidth": 0.08,
        "shadowRadius": 0.15, "shadowOffsetX": 0.0, "shadowOffsetY": 0.06, "uppercase": false,
        "animation": animation("none", "none", 0.3, 0.2), "words": [],
        "extrudeOffsetX": 0.05, "extrudeOffsetY": 0.05, "glowRadius": 0.25,
    });
    if let (Some(t), Value::Object(c)) = (t.as_object_mut(), changes) {
        for (k, v) in c { t.insert(k, v); }
    }
    t
}

/// How a title comes in and goes out (TitleAnimation).
pub fn animation(in_style: &str, out_style: &str, in_seconds: f64, out_seconds: f64) -> Value {
    json!({"inStyle": in_style, "outStyle": out_style, "inDuration": Time::seconds(in_seconds), "outDuration": Time::seconds(out_seconds)})
}

/// A title with the words and their timing of `title` and every other part of `look`.
pub fn with_look(title: &Value, look: &Value) -> Value {
    let mut out = look.clone();
    out["text"] = title.get("text").cloned().unwrap_or(json!(""));
    out["words"] = title.get("words").cloned().unwrap_or(json!([]));
    out
}


// MARK: Style and presets

/// How much is shown at once.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CaptionMode {
    /// Full captions of up to `max_lines` lines.
    #[default]
    Lines,
    /// A few words at a time on one line (`max_words_per_caption`, 3 when 0).
    ShortPhrases,
    /// One word at a time.
    SingleWord,
}

impl CaptionMode {
    pub const ALL: [CaptionMode; 3] = [CaptionMode::Lines, CaptionMode::ShortPhrases, CaptionMode::SingleWord];
    pub fn title(self) -> &'static str {
        match self { CaptionMode::Lines => "Lines", CaptionMode::ShortPhrases => "Short phrases", CaptionMode::SingleWord => "One word at a time" }
    }
}

// A mode this version doesn't know reads as lines, as Swift reads it.
fn mode_or_lines<'de, D: serde::Deserializer<'de>>(d: D) -> Result<CaptionMode, D::Error> {
    Ok(serde_json::from_value(Value::deserialize(d)?).unwrap_or_default())
}

/// How one speaker's captions look and sit. Anything None keeps the style's own.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CaptionSpeakerStyle {
    pub speaker: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub highlight: Option<Value>,
    /// Frame heights down from the centre (the clip's `transform.y`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub vertical_position: Option<f64>,
    /// Frame widths right of the centre (the clip's `transform.x`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub horizontal_position: Option<f64>,
    /// The outline round this speaker's letters (the title's `outline`); its extrusion is a darker shade of it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outline: Option<Value>,
    /// A glow round this speaker's letters (the title's `glow`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub glow: Option<Value>,
    /// Where this speaker's head is over time (a tracked box, in sequence time), for captions that follow the
    /// speaker (`CaptionStyle::follow_speaker`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub follow_path: Option<crate::tracking::TrackedPath>,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}


impl CaptionSpeakerStyle {
    /// Colours easy to tell apart on video, for speakers in order (white first: the main voice stays plain).
    /// The extrusion's colour for an outline: the same colour, darker.
    pub fn extrusion(outline: &Value) -> Value {
        let c = |k: &str| outline.get(k).and_then(Value::as_f64).unwrap_or(0.0);
        rgba(c("red") * 0.55, c("green") * 0.55, c("blue") * 0.55, outline.get("alpha").and_then(Value::as_f64).unwrap_or(1.0))
    }

    pub fn palette() -> [Value; 6] {
        [rgba(1.0, 1.0, 1.0, 1.0), rgba(1.0, 0.86, 0.1, 1.0), rgba(0.35, 0.85, 1.0, 1.0), rgba(0.45, 1.0, 0.5, 1.0),
         rgba(1.0, 0.55, 0.8, 1.0), rgba(1.0, 0.6, 0.25, 1.0)]
    }
}

/// The limits a style actually cuts by, after its mode.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct CaptionRules {
    pub(crate) per_line: usize,
    pub(crate) lines: usize,
    pub(crate) max_words: usize,
    pub(crate) min_duration: Time,
    pub(crate) max_duration: Time,
    pub(crate) gap_to_split: Time,
    pub(crate) close_gaps: Time,
    pub(crate) keep_together: bool,
}

/// How spoken words are cut into captions and how the captions look.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CaptionStyle {
    pub max_characters_per_line: usize,
    pub max_lines: usize,
    /// A caption stays at least this long (when the next one doesn't start sooner), so it can be read.
    pub min_duration: Time,
    /// A caption never stays longer than this.
    pub max_duration: Time,
    /// A pause at least this long between two words starts a new caption.
    pub gap_to_split: Time,
    /// The look of every caption (TitleContent); its text is replaced by the caption's words.
    pub title: Value,
    /// Where the captions sit: the title clips' `transform.y`, in frame heights down from the centre.
    pub vertical_position: f64,
    /// Full lines, short phrases or one word at a time.
    #[serde(deserialize_with = "mode_or_lines")]
    pub mode: CaptionMode,
    /// At most this many words in a caption; 0 for no limit (`ShortPhrases` then shows 3).
    pub max_words_per_caption: usize,
    /// A gap shorter than this between two captions is closed.
    pub close_gaps_under: Time,
    /// Never break inside a number or a name, and avoid ending on "the".
    pub keep_names_and_numbers_together: bool,
    /// Swear words and filler sounds, in the captions only.
    pub cleanup: crate::censor::CaptionCleanup,
    /// Per-speaker colour and place, for words with speakers.
    pub speaker_styles: Vec<CaptionSpeakerStyle>,
    /// Captions sit just above the speaker's head and follow it while it is on screen (each speaker style's
    /// `follow_path`), and go back to `vertical_position` when it isn't.
    pub follow_speaker: bool,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

impl Default for CaptionStyle {
    fn default() -> Self {
        CaptionStyle { max_characters_per_line: 32, max_lines: 2, min_duration: Time::seconds(0.8), max_duration: Time::seconds(5.0),
            gap_to_split: Time::seconds(0.6), title: Self::default_title(), vertical_position: 0.38, mode: CaptionMode::Lines,
            max_words_per_caption: 0, close_gaps_under: Time::seconds(0.25), keep_names_and_numbers_together: true,
            cleanup: Default::default(), speaker_styles: vec![], follow_speaker: false, extra: Default::default() }
    }
}

impl CaptionStyle {
    /// White words, smaller than a title, on a see-through dark box.
    pub fn default_title() -> Value {
        title_content(json!({"text": "", "size": 0.055, "background": rgba(0.0, 0.0, 0.0, 0.6)}))
    }

    /// This style's cutting rules with the look (`title`, `vertical_position`) of another.
    pub fn with_look_of(&self, other: &CaptionStyle) -> CaptionStyle {
        CaptionStyle { title: other.title.clone(), vertical_position: other.vertical_position, ..self.clone() }
    }

    /// The same look with another way of cutting: short phrases and single words also get one line.
    pub fn with_mode(&self, mode: CaptionMode) -> CaptionStyle {
        let mut out = CaptionStyle { mode, ..self.clone() };
        if mode != CaptionMode::Lines { out.max_lines = 1; }
        out
    }

    /// The style with a colour from the palette for each of `count` speakers (keeping any already set).
    pub fn with_speaker_colors(&self, count: usize) -> CaptionStyle {
        let mut out = self.clone();
        let palette = CaptionSpeakerStyle::palette();
        for speaker in 0..count.min(64) as i64 {
            if out.speaker_styles.iter().any(|s| s.speaker == speaker) { continue; }
            out.speaker_styles.push(CaptionSpeakerStyle { speaker, color: Some(palette[speaker as usize % palette.len()].clone()), ..Default::default() });
        }
        out
    }

    /// The look and place of a caption said by `speaker`: (title, x, y).
    pub fn look(&self, speaker: Option<i64>) -> (Value, Option<f64>, f64) {
        let mut title = self.title.clone();
        let mut y = if self.vertical_position.is_finite() { self.vertical_position } else { 0.0 };
        let mut x = None;
        if let Some(s) = speaker.and_then(|sp| self.speaker_styles.iter().find(|s| s.speaker == sp)) {
            if let Some(c) = &s.color { title["color"] = c.clone(); }
            if let Some(h) = &s.highlight { title["highlight"] = h.clone(); }
            if let Some(o) = &s.outline {
                title["outline"] = o.clone();
                // A title with an extrusion gets it in a darker shade of the speaker's outline.
                if title.get("extrude").is_some_and(|e| !e.is_null()) { title["extrude"] = CaptionSpeakerStyle::extrusion(o); }
            }
            if let Some(g) = &s.glow { title["glow"] = g.clone(); }
            if let Some(v) = s.vertical_position.filter(|v| v.is_finite()) { y = v; }
            if let Some(h) = s.horizontal_position.filter(|v| v.is_finite()) { x = Some(h); }
        }
        (title, x, y)
    }

    pub(crate) fn rules(&self) -> CaptionRules {
        let mut r = CaptionRules {
            per_line: self.max_characters_per_line.max(1), lines: self.max_lines.clamp(1, 2),
            max_words: if self.max_words_per_caption > 0 { self.max_words_per_caption } else { usize::MAX },
            min_duration: self.min_duration.max(Time::ZERO), max_duration: self.max_duration.max(Time::seconds(0.1)),
            gap_to_split: self.gap_to_split.max(Time::ZERO), close_gaps: self.close_gaps_under.max(Time::ZERO),
            keep_together: self.keep_names_and_numbers_together,
        };
        match self.mode {
            CaptionMode::Lines => {}
            CaptionMode::ShortPhrases => { r.lines = 1; if self.max_words_per_caption == 0 { r.max_words = 3; } }
            CaptionMode::SingleWord => r.max_words = 1,
        }
        r
    }
}

/// A ready-made caption look, for a style picker.
#[derive(Clone, Debug, PartialEq)]
pub struct CaptionPreset {
    pub id: &'static str,
    pub name: &'static str,
    pub style: CaptionStyle,
}

/// The iPad's ready-made looks, the plain one first. Each keeps the words and timing; only the look changes.
pub fn presets() -> Vec<CaptionPreset> {
    let yellow = rgba(1.0, 0.86, 0.1, 1.0);
    let soft_shadow = rgba(0.0, 0.0, 0.0, 0.6);
    let black = rgba(0.0, 0.0, 0.0, 1.0);
    let preset = |id, name, vertical: f64, per_line: usize, lines: usize, look: Value| CaptionPreset {
        id, name,
        style: CaptionStyle { max_characters_per_line: per_line, max_lines: lines, title: title_content(look), vertical_position: vertical, ..CaptionStyle::default() },
    };
    vec![
        preset("clean", "Clean", 0.38, 32, 2, json!({"text": "", "size": 0.055, "shadow": soft_shadow, "shadowRadius": 0.2,
            "shadowOffsetY": 0.05, "animation": animation("fade", "fade", 0.15, 0.15)})),
        preset("boxed", "Boxed", 0.38, 32, 2, json!({"text": "", "size": 0.055, "background": rgba(0.0, 0.0, 0.0, 0.65),
            "backgroundStyle": "box", "animation": animation("slideUp", "fade", 0.2, 0.15)})),
        preset("pop", "Pop", 0.38, 20, 2, json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.07, "outline": black,
            "outlineWidth": 0.12, "uppercase": true, "highlight": yellow, "animation": animation("wordPop", "fade", 0.2, 0.1)})),
        preset("karaoke", "Karaoke", 0.38, 32, 2, json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.06, "outline": black,
            "outlineWidth": 0.1, "shadow": soft_shadow, "highlight": rgba(0.2, 0.9, 0.45, 1.0),
            "animation": animation("karaoke", "fade", 0.15, 0.1)})),
        preset("wordBox", "Word box", 0.38, 24, 2, json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.065, "shadow": soft_shadow,
            "uppercase": true, "highlightBackground": rgba(0.55, 0.25, 0.95, 1.0), "animation": animation("scaleUp", "fade", 0.15, 0.1)})),
        preset("boldOutline", "Bold outline", 0.38, 20, 2, json!({"text": "", "fontName": "Futura-CondensedExtraBold", "size": 0.085,
            "outline": black, "outlineWidth": 0.16, "uppercase": true, "animation": animation("pop", "pop", 0.25, 0.15)})),
        preset("gamerPunch", "Gamer punch", 0.38, 16, 2, json!({"text": "", "fontName": "Impact", "size": 0.095, "outline": black,
            "outlineWidth": 0.2, "shadow": rgba(0.0, 0.0, 0.0, 0.8), "shadowRadius": 0.05, "shadowOffsetX": 0.04, "shadowOffsetY": 0.08,
            "uppercase": true, "emphasisColor": yellow, "animation": animation("punch", "none", 0.12, 0.0)})),
        preset("bounce", "Bounce", 0.38, 32, 2, json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.06, "outline": black,
            "outlineWidth": 0.08, "animation": animation("bounce", "slideDown", 0.45, 0.2)})),
        preset("typewriter", "Typewriter", 0.38, 32, 2, json!({"text": "", "fontName": "Menlo-Bold", "size": 0.05,
            "background": rgba(0.0, 0.0, 0.0, 0.7), "backgroundStyle": "box", "animation": animation("typewriter", "fade", 1.0, 0.15)})),
        preset("neon", "Neon", 0.38, 32, 2, json!({"text": "", "fontName": "AvenirNext-DemiBold", "size": 0.06, "color": rgba(1.0, 0.4, 0.9, 1.0),
            "shadow": rgba(1.0, 0.2, 0.85, 1.0), "shadowRadius": 0.5, "shadowOffsetY": 0.0, "highlight": rgba(0.4, 1.0, 1.0, 1.0),
            "animation": animation("scaleUp", "fade", 0.3, 0.2)})),
        preset("pill", "Pill", 0.38, 32, 2, json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.05, "color": black,
            "background": rgba(1.0, 1.0, 1.0, 1.0), "backgroundStyle": "pill", "animation": animation("pop", "fade", 0.2, 0.15)})),
        preset("minimalLower", "Minimal lower", 0.42, 42, 1, json!({"text": "", "fontName": "AvenirNext-DemiBold", "size": 0.04,
            "shadow": soft_shadow, "shadowRadius": 0.25, "shadowOffsetY": 0.04, "animation": animation("fade", "fade", 0.2, 0.2)})),
        game_dialogue(),
    ]
}

/// The speakers' outline colours in the game-dialogue look, in order: red, cyan, then yellow, green, purple,
/// orange.
pub fn speaker_outlines() -> [Value; 6] {
    [rgba(0.878, 0.063, 0.118, 1.0), rgba(0.098, 0.784, 0.902, 1.0), rgba(1.0, 0.82, 0.1, 1.0), rgba(0.2, 0.8, 0.25, 1.0),
     rgba(0.6, 0.3, 0.95, 1.0), rgba(1.0, 0.5, 0.1, 1.0)]
}

/// The owner's reference style (docs/captions-reference-style.md): heavy white capitals, an outline in the
/// speaker's colour with a darker solid offset shadow, a glow for cyan, a soft dark shadow, snapping in word by
/// word, one to three words on one line, following the speaker.
pub fn game_dialogue() -> CaptionPreset {
    let outlines = speaker_outlines();
    let title = title_content(json!({"text": "", "fontName": "AvenirNext-Heavy", "size": 0.055, "backgroundStyle": "none",
        "outline": outlines[0], "outlineWidth": 0.07, "shadow": rgba(0.0, 0.0, 0.0, 0.55), "shadowRadius": 0.3,
        "shadowOffsetX": 0.02, "shadowOffsetY": 0.08, "uppercase": true, "animation": animation("wordSnap", "fade", 0.04, 0.25),
        "extrude": CaptionSpeakerStyle::extrusion(&outlines[0])}));
    let speaker_styles = outlines.iter().enumerate().map(|(n, c)| CaptionSpeakerStyle {
        speaker: n as i64, outline: Some(c.clone()), glow: (n == 1).then(|| c.clone()), ..Default::default()
    }).collect();
    CaptionPreset { id: "gameDialogue", name: "Game dialogue", style: CaptionStyle {
        max_characters_per_line: 24, max_lines: 1, min_duration: Time::seconds(0.5), gap_to_split: Time::seconds(0.5), title,
        vertical_position: 0.3, mode: CaptionMode::ShortPhrases, max_words_per_caption: 3, close_gaps_under: Time::seconds(0.5),
        speaker_styles, follow_speaker: true, ..CaptionStyle::default()
    } }
}

pub fn preset(id: &str) -> Option<CaptionPreset> { presets().into_iter().find(|p| p.id == id) }

// MARK: Captions

/// A caption: its words (lines split by "\n"), when it shows on the timeline, and the heard words it was made of
/// (timed on the timeline; empty when unknown), so word-by-word styles follow the speech.
#[derive(Clone, Debug, PartialEq)]
pub struct TimedCaption {
    pub text: String,
    pub range: TimeRange,
    pub words: Vec<TranscribedWord>,
}

impl TimedCaption {
    pub fn new(text: &str, range: TimeRange) -> TimedCaption { TimedCaption { text: text.into(), range, words: vec![] } }
}

/// A piece of the timeline's sound sent to the recogniser on its own. Pieces overlap a little, so a word cut by a
/// piece's edge is heard whole in the other piece.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TranscriptionChunk {
    /// The stretch of the timeline sent.
    pub range: TimeRange,
    /// The words kept from it: those whose middle falls here. The pieces' `owned` stretches touch and never overlap.
    pub owned: TimeRange,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptionError {
    NothingToCaption,
    /// `restyle_captions` on a track with no title clips.
    NoCaptionsOnTrack,
    NoSuchTrack,
    TrackLocked,
    /// `set_caption_speaker` on a clip that isn't a title.
    NotATitle,
    Edit(crate::EditError),
}

impl From<crate::EditError> for CaptionError { fn from(e: crate::EditError) -> Self { CaptionError::Edit(e) } }

impl fmt::Display for CaptionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            CaptionError::NothingToCaption => "There are no captions to add.",
            CaptionError::NoCaptionsOnTrack => "That track has no captions.",
            CaptionError::NoSuchTrack => "That track is no longer there.",
            CaptionError::TrackLocked => "The track is locked.",
            CaptionError::NotATitle => "That clip isn't a title.",
            CaptionError::Edit(e) => return write!(f, "{e}"),
        })
    }
}

/// The timeline cut into pieces of at most `max_length`, each overlapping the next by `overlap`.
pub fn transcription_chunks(duration: Time, max_length: Time, overlap: Time) -> Vec<TranscriptionChunk> {
    if duration <= Time::ZERO { return vec![]; }
    let max_length = max_length.max(Time(Time::PER_SECOND));
    let overlap = overlap.clamped(Time::ZERO, Time(max_length.0 / 2));
    let step = (max_length - overlap).max(Time(1));
    let mut out: Vec<TranscriptionChunk> = vec![];
    let mut start = Time::ZERO;
    loop {
        let end = duration.min(start + max_length);
        let last = end >= duration;
        // Each boundary is the middle of the overlap: at least half of it heard on either side.
        let owned_start = out.last().map(|c| c.owned.end()).unwrap_or(Time::ZERO);
        let owned_end = if last { Time(i64::MAX / 4) } else { start + step + Time(overlap.0 / 2) };
        out.push(TranscriptionChunk { range: TimeRange::new(start, end - start), owned: TimeRange::new(owned_start, owned_end - owned_start) });
        if last { break; }
        start += step;
    }
    out
}

/// The words of every piece on one timeline: `words` are timed from the start of their piece's sound. Each word is
/// kept only by the piece that owns its middle.
pub fn merge_transcriptions(pieces: &[(TranscriptionChunk, Vec<TranscribedWord>)]) -> Vec<TranscribedWord> {
    let mut out = vec![];
    for (chunk, words) in pieces {
        for word in words {
            let mut w = word.clone();
            w.start += chunk.range.start;
            let middle = w.start + Time(w.duration.0 / 2);
            if chunk.owned.contains(middle) { out.push(w); }
        }
    }
    out.sort_by_key(|w| w.start);
    out
}

/// Words grouped into readable captions: a new caption after a pause, after the end of a sentence (or a comma once a
/// line is full), when the words no longer fit in the lines, or when it would stay too long. On frames, in time
/// order, never overlapping.
pub fn caption_lines(words: &[TranscribedWord], style: &CaptionStyle, frame_rate: FrameRate) -> Vec<(String, TimeRange)> {
    timed_caption_lines(words, style, frame_rate).into_iter().map(|c| (c.text, c.range)).collect()
}

/// `caption_lines`, each caption with the heard words it was made of (as shown: cleaned).
pub fn timed_caption_lines(words: &[TranscribedWord], style: &CaptionStyle, rate: FrameRate) -> Vec<TimedCaption> {
    let r = style.rules();
    let words = cleaned_caption_words(&cleaned(words), &style.cleanup);
    if words.is_empty() { return vec![]; }
    let groups = segment(words, &r);
    let frame = rate.frame();
    let shortest = frame.max(rate.ceil(r.min_duration));
    let longest = frame.max(rate.floor(r.max_duration));
    // Starts first, each at least a frame after the one before, so every caption gets a frame or more.
    let mut starts: Vec<Time> = vec![];
    for g in &groups {
        let wanted = rate.snap(g[0].start).max(Time::ZERO);
        let start = match starts.last() { Some(before) => wanted.max(*before + frame), None => wanted };
        starts.push(start);
    }
    groups.into_iter().enumerate().map(|(i, g)| {
        let start = starts[i];
        let mut end = rate.snap(g[g.len() - 1].end()).max(start + shortest);
        end = end.min(start + longest);
        if i + 1 < starts.len() {
            let next = starts[i + 1];
            if next > end && next - end < r.close_gaps { end = next.min(start + longest); }
            end = end.min(next);
        }
        end = end.max(start + frame);
        let texts: Vec<&str> = g.iter().map(|w| w.text.as_str()).collect();
        TimedCaption { text: balanced_keeping(&texts, r.per_line, r.keep_together).join("\n"), range: TimeRange::new(start, end - start), words: g }
    }).collect()
}

/// Clean words cut into captions' groups.
fn segment(words: Vec<TranscribedWord>, r: &CaptionRules) -> Vec<Vec<TranscribedWord>> {
    let fits = |g: &[TranscribedWord]| {
        let texts: Vec<&str> = g.iter().map(|w| w.text.as_str()).collect();
        g.len() <= r.max_words && wrap(&texts, r.per_line).len() <= r.lines
            && (g.len() == 1 || g[g.len() - 1].end() - g[0].start <= r.max_duration)
    };
    let mut groups: Vec<Vec<TranscribedWord>> = vec![];
    let mut group: Vec<TranscribedWord> = vec![];
    for word in words {
        let Some(last) = group.last() else { group = vec![word]; continue };
        let joined: Vec<&str> = group.iter().map(|w| w.text.as_str()).collect();
        let hard = word.start - last.end() >= r.gap_to_split
            || ends_sentence(&last.text)
            || last.speaker != word.speaker
            || (ends_clause(&last.text) && chars(&joined.join(" ")) >= r.per_line);
        if hard { groups.push(std::mem::replace(&mut group, vec![word])); continue; }
        let mut candidate = group.clone();
        candidate.push(word.clone());
        if fits(&candidate) { group = candidate; continue; }
        let k = best_break(&group, &word, r, groups.last().and_then(|g| g.last()));
        groups.push(group[..k].to_vec());
        let mut tail = group[k..].to_vec();
        tail.push(word.clone());
        if fits(&tail) {
            group = tail;
        } else {
            if k < group.len() { groups.push(group[k..].to_vec()); }
            group = vec![word];
        }
    }
    if !group.is_empty() { groups.push(group); }
    groups
}

/// The words as captions show them: filler sounds left out (a sentence end they carried moves to the word before,
/// and the next word gets the capital) and swear words masked. Timing is kept.
pub fn cleaned_caption_words(words: &[TranscribedWord], cleanup: &crate::censor::CaptionCleanup) -> Vec<TranscribedWord> {
    use crate::transcript::search::token;
    if cleanup.is_off() { return words.to_vec(); }
    let mut out: Vec<TranscribedWord> = vec![];
    let mut capitalise_next = false;
    let phrases = if cleanup.remove_fillers { cleanup.filler_phrases() } else { vec![] };
    let tokens: Vec<String> = words.iter().map(|w| token(&w.text)).collect();
    let mut i = 0;
    while i < words.len() {
        if let Some(phrase) = phrases.iter().find(|p| i + p.len() <= tokens.len() && tokens[i..i + p.len()] == p[..]) {
            let dropped = &words[i..i + phrase.len()];
            let last_text = dropped.last().map_or("", |w| w.text.as_str());
            if ends_sentence(last_text) {
                if let Some(before) = out.last_mut().filter(|b| !ends_sentence(&b.text)) {
                    let mark: String = { let mut v: Vec<char> = last_text.chars().rev().take_while(|c| !c.is_alphanumeric()).collect(); v.reverse(); v.into_iter().collect() };
                    before.text = before.text.trim_matches(|c| ",;:—".contains(c)).to_string() + &mark;
                }
            }
            if dropped.first().and_then(|w| w.text.chars().next()).is_some_and(|c| c.is_uppercase())
                && out.last().is_none_or(|w| ends_sentence(&w.text)) { capitalise_next = true; }
            i += phrase.len();
            continue;
        }
        let mut w = words[i].clone();
        if cleanup.profanity != crate::censor::ProfanityFilter::Off && cleanup.is_profane(&w.text) { w.text = cleanup.masked(&w.text); }
        if capitalise_next {
            if let Some(first) = w.text.chars().next().filter(|c| c.is_lowercase()) {
                w.text = first.to_uppercase().collect::<String>() + &w.text[first.len_utf8()..];
            }
        }
        capitalise_next = false;
        out.push(w);
        i += 1;
    }
    out
}

/// Where swear words are said (timeline stretches, not snapped), for bleeps: one per word, in time order.
pub fn profanity_ranges(words: &[TranscribedWord], cleanup: &crate::censor::CaptionCleanup) -> Vec<TimeRange> {
    let mut check = cleanup.clone();
    if check.profanity == crate::censor::ProfanityFilter::Off { check.profanity = crate::censor::ProfanityFilter::Mask; }
    let mut out: Vec<TimeRange> = words.iter().filter(|w| check.is_profane(&w.text)).map(|w| TimeRange::new(w.start, w.duration)).collect();
    out.sort_by_key(|r| r.start);
    out
}

/// Words a number is said with ("20 kills", "5 million", "60 fps").
const UNIT_WORDS: &[&str] = &[
    "percent", "k", "m", "b", "million", "millions", "billion", "billions", "thousand", "thousands", "hundred",
    "hundreds", "fps", "hz", "ms", "kg", "km", "mph", "kph", "gb", "mb", "tb", "hp", "dollars", "dollar", "euros",
    "euro", "pounds", "kills", "kill", "deaths", "dmg", "damage", "points", "pts", "xp", "am", "pm", "seconds",
    "minutes", "hours", "years", "days", "times", "x", "procent", "miljoen", "duizend", "mille",
];

/// Short words that read badly at the end of a line or caption ("the | game").
const LEADING_WORDS: &[&str] = &[
    "a", "an", "the", "to", "of", "in", "on", "at", "for", "and", "or", "but", "my", "your", "his", "her", "our",
    "their", "its", "with", "from", "by", "de", "het", "een", "van", "le", "la", "les", "un", "une", "des", "du",
    "der", "die", "das", "ein", "eine", "el", "los", "las", "il", "lo", "gli", "o", "os", "as",
];

/// How bad a break between two words is: 0 fine, about 1.5 to avoid (after "the"), 4 or more not inside a number
/// or a name. `before` is the word before `a`.
pub(crate) fn break_cost(a: &str, b: &str, before: Option<&str>) -> f64 {
    use crate::transcript::search::token;
    if a.chars().last().is_some_and(|c| ".,;:!?…。，？！—)]\"'”’»".contains(c)) { return 0.0; }
    let (ta, tb) = (token(a), token(b));
    let a_digit = a.chars().last().is_some_and(|c| c.is_numeric());
    let b_digit = b.chars().next().is_some_and(|c| c.is_numeric());
    if a_digit && (b_digit || UNIT_WORDS.contains(&tb.as_str()) || b.starts_with('%')) { return 5.0; }
    if chars(a) <= 2 && a.chars().all(|c| "$€£¥#@+-".contains(c)) { return 5.0; }
    if b_digit && a.chars().last().is_some_and(|c| c.is_alphabetic()) { return 4.0; }
    if a.ends_with('-') || b.starts_with('-') { return 5.0; }
    let a_cap = a.chars().next().is_some_and(|c| c.is_uppercase());
    let b_cap = b.chars().next().is_some_and(|c| c.is_uppercase());
    let pronoun = ["i", "im", "ill", "ive", "id"];
    if a_cap && b_cap && !pronoun.contains(&ta.as_str()) && !pronoun.contains(&tb.as_str()) {
        // A capital after a sentence's end is just its first word, not a name.
        return match before { Some(w) => if ends_sentence(w) { 1.0 } else { 4.0 }, None => 2.0 };
    }
    if LEADING_WORDS.contains(&ta.as_str()) { return 1.5; }
    0.0
}

/// The best place to end a caption in `group` when adding `next` would make it too much: the index of the first
/// word to carry over (`group.len()`: start the next caption with `next` alone).
fn best_break(group: &[TranscribedWord], next: &TranscribedWord, r: &CaptionRules, before: Option<&TranscribedWord>) -> usize {
    let n = group.len();
    if n <= 1 { return n; }
    let capacity = (r.per_line * r.lines) as f64;
    let mut all = group.to_vec();
    all.push(next.clone());
    let (mut best, mut best_score) = (n, f64::NEG_INFINITY);
    for k in 1..=n {
        let head_chars = group[..k].iter().map(|w| chars(&w.text)).sum::<usize>() + k - 1;
        let mut fill = head_chars as f64 / capacity.max(1.0);
        if r.max_words < usize::MAX { fill = fill.max(k as f64 / r.max_words as f64); }
        let tail = &all[k..];
        if k < n {
            let texts: Vec<&str> = tail.iter().map(|w| w.text.as_str()).collect();
            if !(fill >= 0.5 && tail.len() <= r.max_words && wrap(&texts, r.per_line).len() <= r.lines
                 && tail[tail.len() - 1].end() - tail[0].start <= r.max_duration) { continue; }
        }
        let (a, b) = (&all[k - 1], &all[k]);
        let mut score = fill.min(1.0) * 2.0;
        if ends_sentence(&a.text) { score += 3.0 } else if ends_clause(&a.text) { score += 2.0 }
        let gap = b.start - a.end();
        if r.gap_to_split > Time::ZERO && gap > Time::ZERO { score += (gap.0 as f64 / r.gap_to_split.0 as f64).min(1.0) * 1.5; }
        if r.keep_together {
            let prior = if k >= 2 { Some(all[k - 2].text.as_str()) } else { before.map(|w| w.text.as_str()) };
            score -= break_cost(&a.text, &b.text, prior);
        }
        if score >= best_score { best = k; best_score = score; }
    }
    best
}

/// Puts captions on the timeline: a new video track ("Captions") on top of the others, with each caption a title
/// clip at its exact time (on frames), in the style's look and place (its speaker's, when its words have one), its
/// heard words kept on its title (timed from the clip's start) so word-by-word styles follow the speech. Gives the
/// new track's id. One edit: nothing changes when it fails.
pub fn add_captions(project: &mut Project, captions: &[TimedCaption], style: &CaptionStyle) -> Result<Id, CaptionError> {
    add_captions_named(project, captions, style, "Captions")
}

/// `add_captions` on a track with another name.
pub fn add_captions_named(project: &mut Project, captions: &[TimedCaption], style: &CaptionStyle, name: &str) -> Result<Id, CaptionError> {
    let rate = project.settings.frame_rate;
    if !captions.iter().any(|c| is_usable(c, rate)) { return Err(CaptionError::NothingToCaption); }
    let mut p = project.clone();
    let track_id = p.add_track(TrackKind::Video);
    let t = p.tracks.iter().position(|x| x.id == track_id).expect("just added");
    p.tracks[t].name = name.into();
    place_captions(&mut p, captions, style, track_id, &[])?;
    if p.tracks[t].clips.is_empty() { return Err(CaptionError::NothingToCaption); }
    *project = p;
    Ok(track_id)
}

pub(crate) fn is_usable(caption: &TimedCaption, rate: FrameRate) -> bool {
    !caption.text.trim().is_empty() && rate.floor(caption.range.duration) >= rate.frame() && caption.range.end() > Time::ZERO
}

/// Puts captions as title clips on a video track (over what is there), each in its speaker's look, or in `kept[i]`
/// (a look and place kept from before) when given.
pub(crate) fn place_captions(p: &mut Project, captions: &[TimedCaption], style: &CaptionStyle, track_id: Id,
                             kept: &[Option<(Value, crate::ClipTransform)>]) -> Result<(), CaptionError> {
    let rate = p.settings.frame_rate;
    let t = p.tracks.iter().position(|x| x.id == track_id).ok_or(CaptionError::NoSuchTrack)?;
    let mut order: Vec<usize> = (0..captions.len()).collect();
    order.sort_by_key(|&i| captions[i].range.start);
    for i in order {
        let caption = &captions[i];
        if !is_usable(caption, rate) { continue; }
        let speaker = main_speaker(&caption.words);
        let (look, x, y) = style.look(speaker);
        let keep = kept.get(i).cloned().flatten();
        let mut content: crate::title::TitleContent = serde_json::from_value(keep.as_ref().map_or(look, |k| k.0.clone()))
            .unwrap_or_default();
        content.text = caption.text.trim().to_string();
        let start = rate.snap(caption.range.start).max(Time::ZERO);
        let end = rate.snap(caption.range.end());
        if end <= start { continue; }
        content.words = title_words(&caption.words, &content.text, start);
        // Overwrite: a caption given over the one before cuts that one short, so nothing overlaps.
        let clip = p.insert_title(&content, track_id, start, end - start, crate::PlaceMode::Overwrite).map_err(CaptionError::Edit)?;
        if let Some(c) = p.tracks[t].clips.iter().position(|c| c.id == clip.id) {
            match keep {
                Some((_, transform)) => p.tracks[t].clips[c].transform = transform,
                None => {
                    p.tracks[t].clips[c].transform.y = if y.is_finite() { y } else { 0.0 };
                    if let Some(x) = x.filter(|x| x.is_finite()) { p.tracks[t].clips[c].transform.x = x; }
                }
            }
        }
    }
    Ok(())
}

/// The speaker of most of the words (the first of equals); None when none is known.
pub fn main_speaker(words: &[TranscribedWord]) -> Option<i64> {
    let mut counts: Vec<(i64, usize)> = vec![];
    for w in words {
        let Some(s) = w.speaker else { continue };
        match counts.iter_mut().find(|c| c.0 == s) { Some(c) => c.1 += 1, None => counts.push((s, 1)) }
    }
    let mut best: Option<(i64, usize)> = None;
    for c in counts { if best.is_none_or(|b| c.1 > b.1) { best = Some(c); } }
    best.map(|b| b.0)
}

/// Gives every caption (title clip) on a track another look at once, keeping its words, timing and place across:
/// the style's look and place, or its speaker's. The captions are not cut again.
pub fn restyle_captions(project: &mut Project, track_id: Id, style: &CaptionStyle) -> Result<(), CaptionError> {
    let t = project.tracks.iter().position(|x| x.id == track_id).ok_or(CaptionError::NoSuchTrack)?;
    if project.tracks[t].locked { return Err(CaptionError::TrackLocked); }
    let titles: Vec<usize> = (0..project.tracks[t].clips.len()).filter(|&c| {
        let clip = &project.tracks[t].clips[c];
        clip.title.is_some() && project.media_item(clip.media_id).is_some_and(|m| m.kind == MediaKind::Title)
    }).collect();
    if titles.is_empty() { return Err(CaptionError::NoCaptionsOnTrack); }
    for c in titles {
        let Some(title) = project.tracks[t].clips[c].title_content() else { continue };
        let speaker = main_speaker(&title.words.iter().map(|w| TranscribedWord::new(&w.text, w.start, w.duration, 1.0).said_by(w.speaker)).collect::<Vec<_>>());
        let (look, x, y) = style.look(speaker);
        let look: crate::title::TitleContent = serde_json::from_value(look).unwrap_or_default();
        let clip = &mut project.tracks[t].clips[c];
        clip.title = Some(title.with_look_of(&look.clamped()).to_value());
        clip.transform.y = y;
        if let Some(x) = x { clip.transform.x = x; }
    }
    Ok(())
}

/// When one word of a title is said, in the title clip's own time.
pub use crate::title::TitleWord;

/// The heard words of a caption as its title's word timing, one for each word of `text` (a heard word with a space
/// in it shares its time between its parts). When the counts still differ, each drawn word takes the timing of the
/// heard word at the same place along the caption.
pub fn title_words(heard: &[TranscribedWord], text: &str, clip_start: Time) -> Vec<TitleWord> {
    let tokens: Vec<&str> = crate::subtitles::word_ranges(text).into_iter().map(|r| &text[r]).collect();
    if tokens.is_empty() || heard.is_empty() { return vec![]; }
    let mut parts: Vec<TitleWord> = vec![];
    for word in heard {
        let pieces: Vec<&str> = word.text.split_whitespace().collect();
        if pieces.is_empty() { continue; }
        let each = Time(word.duration.0 / pieces.len() as i64);
        for (k, piece) in pieces.iter().enumerate() {
            parts.push(TitleWord { text: piece.to_string(), start: word.start + Time(each.0 * k as i64) - clip_start, duration: each,
                                   emphasis: false, speaker: word.speaker });
        }
    }
    if parts.is_empty() { return vec![]; }
    tokens.iter().enumerate().map(|(i, token)| {
        let part = if parts.len() == tokens.len() { &parts[i] } else { &parts[(parts.len() - 1).min(i * parts.len() / tokens.len())] };
        TitleWord { text: token.to_string(), start: part.start.max(Time::ZERO), duration: part.duration, emphasis: is_emphatic(token), speaker: part.speaker }
    }).collect()
}

/// Whether a word, as typed, sounds emphasised: it ends with "!", or it is in capitals (two letters or more).
pub fn is_emphatic(word: &str) -> bool {
    if word.trim_matches(|c| QUOTES.contains(c)).ends_with('!') { return true; }
    let letters: String = word.chars().filter(|c| c.is_alphabetic()).collect();
    letters.chars().count() >= 2 && letters == letters.to_uppercase() && letters != letters.to_lowercase()
}

const QUOTES: &str = "\"'”’)]»";

fn chars(s: &str) -> usize { s.chars().count() }

/// Words without blanks, in time order, never before zero, each ending by the time the next starts.
pub fn cleaned(words: &[TranscribedWord]) -> Vec<TranscribedWord> {
    let mut out: Vec<TranscribedWord> = words.iter().filter_map(|word| {
        let text = word.text.split_whitespace().collect::<Vec<_>>().join(" ");
        if text.is_empty() { return None; }
        let mut w = word.clone();
        w.text = text;
        if w.start < Time::ZERO { w.duration = w.end().max(Time::ZERO); w.start = Time::ZERO; }
        w.duration = w.duration.max(Time::ZERO);
        Some(w)
    }).collect();
    out.sort_by_key(|w| w.start);
    for i in 0..out.len().saturating_sub(1) {
        if out[i].end() > out[i + 1].start { out[i].duration = out[i + 1].start - out[i].start; }
    }
    out
}

pub fn ends_sentence(word: &str) -> bool {
    word.trim_matches(|c| QUOTES.contains(c)).chars().last().is_some_and(|c| ".?!…。？！".contains(c))
}

pub fn ends_clause(word: &str) -> bool { word.chars().last().is_some_and(|c| ",;:—，、；：".contains(c)) }

/// Words laid out in lines of at most `per_line` characters, filling each line before the next. A word longer than
/// a line is cut over several lines.
pub fn wrap(words: &[&str], per_line: usize) -> Vec<String> {
    let mut lines = vec![];
    let mut line = String::new();
    for word in words {
        let mut word: Vec<char> = word.chars().collect();
        if line.is_empty() && word.len() <= per_line { line = word.iter().collect(); continue; }
        if !line.is_empty() && chars(&line) + 1 + word.len() <= per_line {
            line.push(' ');
            line.extend(word.iter());
            continue;
        }
        if !line.is_empty() { lines.push(std::mem::take(&mut line)); }
        while word.len() > per_line {
            lines.push(word[..per_line].iter().collect());
            word.drain(..per_line);
        }
        line = word.iter().collect();
    }
    if !line.is_empty() { lines.push(line); }
    lines
}

/// Like `wrap`, but two lines are made about the same length (easier to read than a full line and a short one).
pub fn balanced(words: &[&str], per_line: usize) -> Vec<String> { balanced_keeping(words, per_line, false) }

/// `balanced`; with `keep_together`, the line break also avoids splitting a number or a name and prefers punctuation.
pub fn balanced_keeping(words: &[&str], per_line: usize, keep_together: bool) -> Vec<String> {
    let greedy = wrap(words, per_line);
    if greedy.len() != 2 || words.len() <= 1 { return greedy; }
    let mut best = greedy;
    let mut best_cost = f64::INFINITY;
    for cut in 1..words.len() {
        let (top, bottom) = (words[..cut].join(" "), words[cut..].join(" "));
        if chars(&top) > per_line || chars(&bottom) > per_line { continue; }
        let mut cost = chars(&top).max(chars(&bottom)) as f64;
        if keep_together {
            let a = words[cut - 1];
            cost += break_cost(a, words[cut], if cut >= 2 { Some(words[cut - 2]) } else { None }) * per_line as f64 / 4.0;
            if ends_clause(a) || ends_sentence(a) { cost -= 3.0; }
        }
        if cost < best_cost { best = vec![top, bottom]; best_cost = cost; }
    }
    best
}

// MARK: Captions already on the timeline

/// The captions (title clips) of a track as timeline captions, with their words' timing on the timeline: for
/// exporting them as subtitles.
pub fn captions_on_track(project: &Project, track_id: Id) -> Vec<TimedCaption> {
    let Some(track) = project.track(track_id) else { return vec![] };
    track.clips.iter().filter_map(|clip| {
        let title = clip.title.as_ref()?;
        let text = title.get("text")?.as_str()?.trim().to_string();
        if text.is_empty() { return None; }
        let words: Vec<TitleWord> = title.get("words").cloned().and_then(|w| serde_json::from_value(w).ok()).unwrap_or_default();
        let words = words.into_iter().map(|w| {
            let start = clip.timeline_time_at_source(w.start);
            TranscribedWord { text: w.text, start, duration: clip.timeline_time_at_source(w.start + w.duration) - start, confidence: 1.0, speaker: w.speaker }
        }).collect();
        Some(TimedCaption { text, range: clip.range(), words })
    }).collect()
}

/// The tracks that hold captions: video tracks whose every clip is a title (the "Captions" tracks first).
pub fn caption_tracks(project: &Project) -> Vec<Id> {
    let mut out: Vec<&crate::Track> = project.tracks.iter().filter(|t| t.kind == TrackKind::Video && !t.clips.is_empty()
        && t.clips.iter().all(|c| c.title.is_some() && project.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Title)))
        .collect();
    out.sort_by_key(|t| t.name != "Captions");
    out.into_iter().map(|t| t.id).collect()
}

// MARK: Working on captions already on the timeline (CaptionTracks.swift)

/// The words of a text transcript on the timeline, with their speakers, as caption words.
pub fn caption_words(words: &[crate::transcript::TimelineWord]) -> Vec<TranscribedWord> {
    words.iter().map(|w| TranscribedWord { text: w.text.clone(), start: w.range.start, duration: w.range.duration, confidence: w.confidence, speaker: w.speaker }).collect()
}

/// A text's words spread over a stretch by their length, each word its share of the time: for a translation or a
/// typed caption, which have no heard timing.
pub fn words_by_length(text: &str, range: TimeRange, speaker: Option<i64>) -> Vec<TranscribedWord> {
    let tokens: Vec<&str> = crate::subtitles::word_ranges(text).into_iter().map(|r| &text[r]).collect();
    if tokens.is_empty() || range.duration <= Time::ZERO { return vec![]; }
    let weights: Vec<i64> = tokens.iter().map(|t| chars(t) as i64 + 1).collect();
    let total: i64 = weights.iter().sum();
    let at = |part: i64| range.start + Time((range.duration.0 as f64 * part as f64 / total as f64).floor() as i64);
    let mut out = vec![];
    let mut sum = 0i64;
    for (token, weight) in tokens.iter().zip(&weights) {
        let a = at(sum);
        sum += weight;
        let b = if sum == total { range.end() } else { at(sum) };
        out.push(TranscribedWord { text: token.to_string(), start: a, duration: (b - a).max(Time::ZERO), confidence: 1.0, speaker });
    }
    out
}

/// The title clips of a track, in time order.
fn caption_clips(project: &Project, track_id: Id) -> Result<Vec<crate::Clip>, CaptionError> {
    let track = project.track(track_id).ok_or(CaptionError::NoSuchTrack)?;
    Ok(track.clips.iter().filter(|c| c.title.is_some() && project.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Title)).cloned().collect())
}

/// The words a track's captions show, timed on the timeline, each with its clip: a title's own word timing where it
/// still matches the text, else the text spread over the clip by length.
pub fn caption_track_words(project: &Project, track_id: Id) -> Result<Vec<(TranscribedWord, Id)>, CaptionError> {
    let clips = caption_clips(project, track_id)?;
    if clips.is_empty() { return Err(CaptionError::NoCaptionsOnTrack); }
    let mut out = vec![];
    for clip in &clips {
        let Some(title) = clip.title_content() else { continue };
        let tokens: Vec<&str> = crate::subtitles::word_ranges(&title.text).into_iter().map(|r| &title.text[r]).collect();
        if tokens.is_empty() { continue; }
        if title.words.len() == tokens.len() {
            for (token, w) in tokens.iter().zip(&title.words) {
                let a = clip.timeline_time_at_source(w.start).clamped(clip.start, clip.end());
                let b = clip.timeline_time_at_source(w.start + w.duration).clamped(a, clip.end());
                out.push((TranscribedWord { text: token.to_string(), start: a, duration: b - a, confidence: 1.0, speaker: w.speaker }, clip.id));
            }
        } else {
            let speaker = main_speaker(&title.words.iter().map(|w| TranscribedWord::new(&w.text, w.start, w.duration, 1.0).said_by(w.speaker)).collect::<Vec<_>>());
            for w in words_by_length(&title.text, clip.range(), speaker) { out.push((w, clip.id)); }
        }
    }
    out.sort_by_key(|w| w.0.start);
    Ok(out)
}

/// Cuts a track's captions again with other rules, in the same track: the words keep their timing and any fixes
/// typed into the captions. With `keep_looks`, each new caption keeps the look and place of the caption its first
/// word was in; otherwise it gets the style's (or its speaker's). One edit.
pub fn resegment_captions(project: &mut Project, track_id: Id, style: &CaptionStyle, keep_looks: bool) -> Result<(), CaptionError> {
    let t = project.tracks.iter().position(|x| x.id == track_id).ok_or(CaptionError::NoSuchTrack)?;
    if project.tracks[t].locked { return Err(CaptionError::TrackLocked); }
    let words = caption_track_words(project, track_id)?;
    let clips = caption_clips(project, track_id)?;
    let plain: Vec<TranscribedWord> = words.iter().map(|w| w.0.clone()).collect();
    let captions = timed_caption_lines(&plain, style, project.settings.frame_rate);
    if captions.is_empty() { return Err(CaptionError::NothingToCaption); }
    let mut owner: std::collections::HashMap<i64, Id> = std::collections::HashMap::new();
    for (w, clip) in &words { owner.entry(w.start.0).or_insert(*clip); }
    let kept: Vec<Option<(Value, crate::ClipTransform)>> = captions.iter().map(|caption| {
        if !keep_looks { return None; }
        let first = caption.words.first()?;
        let clip = clips.iter().find(|c| Some(&c.id) == owner.get(&first.start.0))?;
        Some((clip.title.clone()?, clip.transform))
    }).collect();
    let mut p = project.clone();
    let gone: Vec<Id> = clips.iter().map(|c| c.id).collect();
    let links: Vec<Id> = p.tracks[t].clips.iter().filter(|c| gone.contains(&c.id)).filter_map(|c| c.link_id).collect();
    for link in links { p.dissolve_link(link); }
    p.tracks[t].clips.retain(|c| !gone.contains(&c.id));
    place_captions(&mut p, &captions, style, track_id, &kept)?;
    *project = p;
    Ok(())
}

/// Says who speaks in a caption (None: nobody in particular): every word of it gets the speaker, and with a style the
/// caption takes that speaker's look and place. A caption with no word timing gets its words spread over it first.
pub fn set_caption_speaker(project: &mut Project, clip_id: Id, speaker: Option<i64>, style: Option<&CaptionStyle>) -> Result<(), CaptionError> {
    let (t, c) = project.locate(clip_id).ok_or(CaptionError::Edit(crate::EditError::NoSuchClip))?;
    if project.tracks[t].locked { return Err(CaptionError::TrackLocked); }
    let clip = project.tracks[t].clips[c].clone();
    let is_title = project.media_item(clip.media_id).is_some_and(|m| m.kind == MediaKind::Title);
    let Some(mut title) = clip.title_content().filter(|_| is_title) else { return Err(CaptionError::NotATitle) };
    let tokens = crate::subtitles::word_ranges(&title.text).len();
    if title.words.len() != tokens {
        // In the clip's own time (from its source start), as title words are.
        let own = TimeRange::new(clip.source_start, clip.duration);
        title.words = words_by_length(&title.text, own, None).into_iter()
            .map(|w| TitleWord { emphasis: is_emphatic(&w.text), text: w.text, start: w.start, duration: w.duration, speaker: None }).collect();
    }
    for w in &mut title.words { w.speaker = speaker; }
    let mut transform = clip.transform;
    if let Some(style) = style {
        let (look, x, y) = style.look(speaker);
        let look: crate::title::TitleContent = serde_json::from_value(look).unwrap_or_default();
        title = title.with_look_of(&look);
        transform.y = y;
        if let Some(x) = x { transform.x = x; }
    }
    let mut p = project.clone();
    p.set_title(clip_id, &title).map_err(CaptionError::Edit)?;
    let (t, c) = p.locate(clip_id).expect("still there");
    p.tracks[t].clips[c].transform = transform;
    *project = p;
    Ok(())
}

/// A copy of a captions track in another language, as a new captions track on top ("Captions (fr)"): each caption
/// with a translation (by the source clip's id) keeps its time, look and place; its words are timed by length and
/// keep its speaker. Gives the new track's id.
pub fn add_translated_captions(project: &mut Project, track_id: Id, translations: &std::collections::HashMap<Id, String>,
                               language: &str, style: &CaptionStyle) -> Result<Id, CaptionError> {
    let clips = caption_clips(project, track_id)?;
    if clips.is_empty() { return Err(CaptionError::NoCaptionsOnTrack); }
    let rules = style.rules();
    let (mut captions, mut kept) = (vec![], vec![]);
    for clip in &clips {
        let (Some(title), Some(raw)) = (clip.title_content(), translations.get(&clip.id)) else { continue };
        let flat = raw.split_whitespace().collect::<Vec<_>>().join(" ");
        if flat.is_empty() { continue; }
        let speaker = main_speaker(&title.words.iter().map(|w| TranscribedWord::new(&w.text, w.start, w.duration, 1.0).said_by(w.speaker)).collect::<Vec<_>>());
        let tokens: Vec<&str> = flat.split(' ').collect();
        let mut per_line = rules.per_line;
        // Too long for the lines: longer lines rather than cut words.
        if wrap(&tokens, per_line).len() > rules.lines { per_line = per_line.max(chars(&flat).div_ceil(rules.lines) + 4); }
        let text = balanced_keeping(&tokens, per_line, rules.keep_together).join("\n");
        let words = words_by_length(&text, clip.range(), speaker);
        captions.push(TimedCaption { text, range: clip.range(), words });
        kept.push(Some((clip.title.clone().unwrap_or_default(), clip.transform)));
    }
    if captions.is_empty() { return Err(CaptionError::NothingToCaption); }
    let code = language.trim();
    let name = if code.is_empty() { "Captions".to_string() } else { format!("Captions ({code})") };
    let mut p = project.clone();
    let id = p.add_track(TrackKind::Video);
    let t = p.tracks.iter().position(|x| x.id == id).expect("just added");
    p.tracks[t].name = name;
    place_captions(&mut p, &captions, style, id, &kept)?;
    if p.tracks[t].clips.is_empty() { return Err(CaptionError::NothingToCaption); }
    *project = p;
    Ok(id)
}

// MARK: Layout for the picture renderer

/// One word of a laid-out caption.
#[derive(Clone, Debug, PartialEq)]
pub struct LaidWord {
    /// As drawn (in capitals when the look says so).
    pub text: String,
    /// Which line it is on, and its place on that line.
    pub line: usize,
    pub index_in_line: usize,
    /// When it is said, on the timeline.
    pub start: Time,
    pub end: Time,
    pub emphasis: bool,
}

/// A caption (or any title clip) as the renderer draws it: its lines, when it shows, each word's moment and the
/// look. Sizes and offsets in the look are fractions of the frame's height (TitleContent).
#[derive(Clone, Debug, PartialEq)]
pub struct CaptionLayout {
    pub clip_id: Id,
    pub range: TimeRange,
    /// The lines as drawn.
    pub lines: Vec<String>,
    pub words: Vec<LaidWord>,
    /// The whole title (TitleContent): font, size, colours, outline, shadow, box, highlight, animation.
    pub look: Value,
    /// The clip's place: frame widths and heights from the centre (`transform.x`, `transform.y`).
    pub x: f64,
    pub y: f64,
}

impl CaptionLayout {
    /// The word being said at a timeline time (for the highlight and word-by-word styles); None between words.
    pub fn word_at(&self, t: Time) -> Option<usize> { self.words.iter().position(|w| w.start <= t && t < w.end) }

    /// How far into its in-animation a caption is (0…1) and how far out (0 until it starts going), at a time.
    pub fn animation_progress(&self, t: Time) -> (f64, f64) {
        let get = |k: &str| self.look.get("animation").and_then(|a| a.get(k)).and_then(Value::as_i64).map(Time).unwrap_or(Time::ZERO);
        let (inn, out) = (get("inDuration"), get("outDuration"));
        let f_in = if inn > Time::ZERO { ((t - self.range.start).0 as f64 / inn.0 as f64).clamp(0.0, 1.0) } else { 1.0 };
        let f_out = if out > Time::ZERO { (1.0 - (self.range.end() - t).0 as f64 / out.0 as f64).clamp(0.0, 1.0) } else { 0.0 };
        (f_in, f_out)
    }
}

/// A title clip laid out for drawing (None when it isn't a title). Words without timing, or whose count no longer
/// matches the text (it was edited), are spread evenly over the clip, as on the iPad.
pub fn layout(clip: &crate::Clip) -> Option<CaptionLayout> {
    let look = clip.title.as_ref()?;
    let text = look.get("text").and_then(Value::as_str).unwrap_or("");
    let upper = look.get("uppercase").and_then(Value::as_bool).unwrap_or(false);
    let shown = if upper { text.to_uppercase() } else { text.to_string() };
    let lines: Vec<String> = shown.lines().map(str::to_string).collect();
    let timed: Vec<TitleWord> = look.get("words").cloned().and_then(|w| serde_json::from_value(w).ok()).unwrap_or_default();
    let typed: Vec<(usize, usize, &str)> = text.lines().enumerate()
        .flat_map(|(l, line)| line.split_whitespace().enumerate().map(move |(i, w)| (l, i, w))).collect();
    let count = typed.len().max(1) as i64;
    let words = typed.iter().enumerate().map(|(k, (line, index_in_line, word))| {
        let (start, end, emphasis) = match timed.get(k).filter(|_| timed.len() == typed.len()) {
            Some(w) => {
                let s = clip.timeline_time_at_source(w.start);
                (s, clip.timeline_time_at_source(w.start + w.duration).max(s), w.emphasis)
            }
            None => {
                let each = Time(clip.duration.0 / count);
                (clip.start + Time(each.0 * k as i64), clip.start + Time(each.0 * (k as i64 + 1)), is_emphatic(word))
            }
        };
        LaidWord { text: if upper { word.to_uppercase() } else { word.to_string() }, line: *line, index_in_line: *index_in_line, start, end, emphasis }
    }).collect();
    Some(CaptionLayout { clip_id: clip.id, range: clip.range(), lines, words, look: look.clone(), x: clip.transform.x, y: clip.transform.y })
}

/// Every title shown at a timeline time on tracks that aren't hidden, bottom track first (the order to draw them).
pub fn layouts_at(project: &Project, t: Time) -> Vec<CaptionLayout> {
    project.tracks.iter().filter(|tr| tr.kind == TrackKind::Video && !tr.hidden)
        .filter_map(|tr| tr.clip_at(t))
        .filter(|c| project.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Title))
        .filter_map(layout)
        .collect()
}

// MARK: SubRip and WebVTT

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SubtitleError {
    /// Nothing in the file looked like a caption.
    NoCaptions,
    /// A time that can't be read, on this line (counted from 1).
    BadTime(usize),
}

impl fmt::Display for SubtitleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SubtitleError::NoCaptions => f.write_str("The file has no captions in it."),
            SubtitleError::BadTime(line) => write!(f, "The time on line {line} of the file can't be read."),
        }
    }
}

/// Captions from a subtitle file's text: WebVTT when it starts with "WEBVTT", else SubRip.
pub fn parse_subtitles(text: &str) -> Result<Vec<TimedCaption>, SubtitleError> {
    let text = text.trim_start_matches('\u{feff}');
    if text.trim_start().starts_with("WEBVTT") { parse_vtt(text) } else { parse_srt(text) }
}

/// SubRip: numbered blocks of `00:00:01,000 --> 00:00:04,000` and their lines, blank lines between.
pub fn parse_srt(text: &str) -> Result<Vec<TimedCaption>, SubtitleError> { parse_cues(text, false) }

/// WebVTT: a "WEBVTT" header, then cues (an optional name, `00:01.000 --> 00:04.000` with optional settings, the
/// lines). NOTE, STYLE and REGION blocks are skipped; inline `<00:00:01.500>` moments time the words after them.
pub fn parse_vtt(text: &str) -> Result<Vec<TimedCaption>, SubtitleError> { parse_cues(text, true) }

fn parse_cues(text: &str, vtt: bool) -> Result<Vec<TimedCaption>, SubtitleError> {
    let text = text.trim_start_matches('\u{feff}').replace("\r\n", "\n").replace('\r', "\n");
    let lines: Vec<&str> = text.split('\n').collect();
    let mut out = vec![];
    let mut i = 0;
    while i < lines.len() {
        // A block: up to the next blank line.
        while i < lines.len() && lines[i].trim().is_empty() { i += 1; }
        let first = i;
        while i < lines.len() && !lines[i].trim().is_empty() { i += 1; }
        let block = &lines[first..i];
        if block.is_empty() { continue; }
        if vtt {
            let head = block[0].trim_start();
            if head.starts_with("WEBVTT") || head.starts_with("NOTE") || head.starts_with("STYLE") || head.starts_with("REGION") { continue; }
        }
        let Some(at) = block.iter().position(|l| l.contains("-->")) else { continue };
        let line_no = first + at + 1;
        let (a, b) = block[at].split_once("-->").expect("has an arrow");
        let start = parse_time(a.trim()).ok_or(SubtitleError::BadTime(line_no))?;
        let end = parse_time(b.split_whitespace().next().unwrap_or("")).ok_or(SubtitleError::BadTime(line_no))?;
        let body: Vec<&str> = block[at + 1..].to_vec();
        let (caption_text, words) = cue_text(&body, start, end, vtt);
        if caption_text.trim().is_empty() || end <= start { continue; }
        out.push(TimedCaption { text: caption_text, range: TimeRange::new(start, end - start), words });
    }
    if out.is_empty() { return Err(SubtitleError::NoCaptions); }
    out.sort_by_key(|c| c.range.start);
    Ok(out)
}

/// A cue's lines without markup, and its words' timing where WebVTT gives it.
fn cue_text(body: &[&str], start: Time, end: Time, vtt: bool) -> (String, Vec<TranscribedWord>) {
    let mut lines = vec![];
    // (word, when it starts) for every word; None until an inline time is seen.
    let mut timed: Vec<(String, Option<Time>)> = vec![];
    let mut any_time = false;
    for raw in body {
        let mut plain = String::new();
        let mut current: Option<Time> = None;
        let mut rest = *raw;
        let mut pending_word = String::new();
        let flush = |w: &mut String, at: Option<Time>, timed: &mut Vec<(String, Option<Time>)>| {
            for part in w.split_whitespace() { timed.push((decode_entities(part), at)); }
            w.clear();
        };
        while let Some(open) = rest.find(['<', '{']) {
            let (before, tag) = rest.split_at(open);
            plain.push_str(before);
            pending_word.push_str(before);
            let close = if tag.starts_with('<') { '>' } else { '}' };
            let Some(len) = tag.find(close) else { plain.push_str(tag); pending_word.push_str(tag); rest = ""; break };
            let inside = &tag[1..len];
            if vtt && tag.starts_with('<') {
                if let Some(t) = parse_time(inside) {
                    flush(&mut pending_word, current, &mut timed);
                    current = Some(t);
                    any_time = true;
                }
            }
            rest = &tag[len + 1..];
        }
        plain.push_str(rest);
        pending_word.push_str(rest);
        flush(&mut pending_word, current, &mut timed);
        let plain = decode_entities(plain.trim());
        if !plain.is_empty() { lines.push(plain); }
    }
    let text = lines.join("\n");
    if !any_time { return (text, vec![]); }
    // Words before the first time start with the cue; each lasts until the next word's moment.
    let starts: Vec<Time> = {
        let mut last = start;
        timed.iter().map(|(_, t)| { if let Some(t) = t { last = (*t).clamp(start, end); } last }).collect()
    };
    let words = timed.iter().enumerate().map(|(k, (w, _))| {
        let s = starts[k];
        let next = starts[k + 1..].iter().find(|t| **t > s).copied().unwrap_or(end);
        TranscribedWord { text: w.clone(), start: s, duration: (next - s).max(Time::ZERO), confidence: 1.0, speaker: None }
    }).collect();
    (text, words)
}

/// `HH:MM:SS,mmm`, `HH:MM:SS.mmm` or `MM:SS.mmm` (hours may have more digits; a missing fraction is zero).
pub fn parse_time(text: &str) -> Option<Time> {
    let text = text.trim();
    let (clock, fraction) = match text.find([',', '.']) { Some(i) => (&text[..i], &text[i + 1..]), None => (text, "") };
    let parts: Vec<&str> = clock.split(':').collect();
    if parts.len() < 2 || parts.len() > 3 || parts.iter().any(|p| p.is_empty() || !p.chars().all(|c| c.is_ascii_digit())) { return None; }
    if !fraction.chars().all(|c| c.is_ascii_digit()) { return None; }
    let n: Vec<i64> = parts.iter().map(|p| p.parse().ok()).collect::<Option<_>>()?;
    let (h, m, s) = if n.len() == 3 { (n[0], n[1], n[2]) } else { (0, n[0], n[1]) };
    if m >= 60 || s >= 60 { return None; }
    let millis = if fraction.is_empty() { 0 } else { format!("{:0<3}", &fraction[..fraction.len().min(3)]).parse::<i64>().ok()? };
    Some(Time((h * 3600 + m * 60 + s) * Time::PER_SECOND + millis * (Time::PER_SECOND / 1000)))
}

/// A time as `HH:MM:SS` and milliseconds after `separator` (',' for SubRip, '.' for WebVTT).
pub fn format_time(t: Time, separator: char) -> String {
    let millis = (t.max(Time::ZERO).0 as f64 / (Time::PER_SECOND / 1000) as f64).round() as i64;
    let (h, m, s, ms) = (millis / 3_600_000, millis / 60_000 % 60, millis / 1000 % 60, millis % 1000);
    format!("{h:02}:{m:02}:{s:02}{separator}{ms:03}")
}

/// Captions as a SubRip file.
pub fn write_srt(captions: &[TimedCaption]) -> String {
    let mut out = String::new();
    for (i, c) in captions.iter().filter(|c| !c.text.trim().is_empty()).enumerate() {
        out.push_str(&format!("{}\n{} --> {}\n{}\n\n", i + 1, format_time(c.range.start, ','), format_time(c.range.end(), ','), c.text.trim()));
    }
    out
}

/// Captions as a WebVTT file; with `word_times`, each word that has its own moment is marked with it (`<…>`), as
/// karaoke-style players read them.
pub fn write_vtt(captions: &[TimedCaption], word_times: bool) -> String { write_vtt_named(captions, word_times, &Default::default()) }

/// `write_vtt`, naming the speaker of each caption that has one (`<v Name>`, by the index on its words); a speaker
/// without a name in `names` is written without a voice.
pub fn write_vtt_named(captions: &[TimedCaption], word_times: bool, names: &std::collections::BTreeMap<i64, String>) -> String {
    let mut out = String::from("WEBVTT\n\n");
    for c in captions.iter().filter(|c| !c.text.trim().is_empty()) {
        out.push_str(&format!("{} --> {}\n", format_time(c.range.start, '.'), format_time(c.range.end(), '.')));
        let lines: Vec<&str> = c.text.trim().lines().collect();
        let tokens: usize = lines.iter().map(|l| l.split_whitespace().count()).sum();
        let timed = word_times && c.words.len() == tokens && tokens > 0;
        let mut k = 0;
        let voice = main_speaker(&c.words).and_then(|s| names.get(&s)).map(|n| n.replace('\n', " ")).filter(|n| !n.trim().is_empty());
        for (row, line) in lines.into_iter().enumerate() {
            if row == 0 { if let Some(name) = &voice { out.push_str(&format!("<v {}>", encode_entities(name.trim()))); } }
            let words: Vec<String> = line.split_whitespace().map(|w| {
                let w = encode_entities(w);
                let marked = if timed && k > 0 && c.words[k].start > c.range.start { format!("<{}>{w}", format_time(c.words[k].start, '.')) } else { w };
                k += 1;
                marked
            }).collect();
            out.push_str(&words.join(" "));
            out.push('\n');
        }
        out.push('\n');
    }
    out
}

fn decode_entities(s: &str) -> String {
    s.replace("&lt;", "<").replace("&gt;", ">").replace("&nbsp;", " ").replace("&lrm;", "").replace("&rlm;", "").replace("&amp;", "&")
}

fn encode_entities(s: &str) -> String { s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;") }

/// A subtitle file's captions put on the timeline as a new "Captions" track (`add_captions`).
pub fn import_subtitles(project: &mut Project, text: &str, style: &CaptionStyle) -> Result<Id, String> {
    let captions = parse_subtitles(text).map_err(|e| e.to_string())?;
    add_captions(project, &captions, style).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// Words said one after another, each `length` seconds with `gap` seconds between (the Swift tests' helper).
    fn words(text: &str, from: f64, length: f64, gap: f64) -> Vec<TranscribedWord> {
        let mut at = from;
        text.split(' ').map(|w| { let word = TranscribedWord::new(w, s(at), s(length), 0.9); at += length + gap; word }).collect()
    }
    fn said(text: &str) -> Vec<TranscribedWord> { words(text, 0.0, 0.3, 0.1) }

    fn assert_well_formed(c: &[(String, TimeRange)], rate: FrameRate) {
        for (i, (_, r)) in c.iter().enumerate() {
            assert_eq!(rate.snap(r.start), r.start, "start on a frame");
            assert_eq!(rate.snap(r.end()), r.end(), "end on a frame");
            assert!(r.duration >= rate.frame() && r.start >= Time::ZERO);
            if i > 0 { assert!(r.start >= c[i - 1].1.end()); }
        }
    }

    fn style() -> CaptionStyle { CaptionStyle::default() }
    fn texts(c: &[(String, TimeRange)]) -> Vec<&str> { c.iter().map(|x| x.0.as_str()).collect() }

    // The Swift tests (Core/Tests/EditorCoreTests/CaptionTests.swift), with the same numbers.

    #[test]
    fn nothing_said_no_captions() {
        assert!(caption_lines(&[], &style(), FrameRate::FPS30).is_empty());
        let blanks = [TranscribedWord::new("  ", s(1.0), s(0.2), 1.0), TranscribedWord::new("", s(2.0), s(0.2), 1.0)];
        assert!(caption_lines(&blanks, &style(), FrameRate::FPS30).is_empty());
    }

    #[test]
    fn short_sentence_is_one_caption() {
        let c = caption_lines(&said("Hello there world"), &style(), FrameRate::FPS30);
        assert_eq!(texts(&c), vec!["Hello there world"]);
        assert_eq!((c[0].1.start, c[0].1.end()), (Time::ZERO, s(1.1)));
    }

    #[test]
    fn splits_on_pauses_and_sentences() {
        let mut all = said("We went home.");
        all.extend(words("Then it rained", 1.2, 0.3, 0.1));
        all.extend(words("all night", 3.0, 0.3, 0.1));
        let c = caption_lines(&all, &style(), FrameRate::FPS30);
        assert_eq!(texts(&c), vec!["We went home.", "Then it rained", "all night"]);
        assert_well_formed(&c, FrameRate::FPS30);
    }

    #[test]
    fn long_speech_fits_the_lines() {
        let text = (1..=60).map(|i| format!("word{i}")).collect::<Vec<_>>().join(" ");
        let st = style();
        let c = caption_lines(&words(&text, 0.0, 0.2, 0.05), &st, FrameRate::FPS25);
        assert!(c.len() > 3);
        for (t, r) in &c {
            let lines: Vec<&str> = t.split('\n').collect();
            assert!(lines.len() <= st.max_lines);
            for l in lines { assert!(l.chars().count() <= st.max_characters_per_line); }
            assert!(r.duration <= st.max_duration);
        }
        let back: Vec<&str> = c.iter().flat_map(|(t, _)| t.split([' ', '\n'])).collect();
        assert_eq!(back, text.split(' ').collect::<Vec<_>>());
        assert_well_formed(&c, FrameRate::FPS25);
    }

    #[test]
    fn two_lines_are_balanced() {
        let c = caption_lines(&said("one two three four five six seven eight nine"), &style(), FrameRate::FPS30);
        assert_eq!(c.len(), 1);
        let lines: Vec<&str> = c[0].0.split('\n').collect();
        assert_eq!(lines.len(), 2);
        assert!((lines[0].len() as i64 - lines[1].len() as i64).abs() <= 8);
    }

    #[test]
    fn word_longer_than_a_line_is_cut_not_lost() {
        let long = "x".repeat(80);
        let c = caption_lines(&[TranscribedWord::new(&long, s(1.0), s(1.0), 1.0)], &style(), FrameRate::FPS30);
        assert_eq!(c.len(), 1);
        assert_eq!(c[0].0.replace('\n', ""), long);
        assert!(c[0].0.split('\n').all(|l| l.len() <= 32));
    }

    #[test]
    fn overlapping_and_unsorted_input() {
        let input = [TranscribedWord::new("second", s(0.5), s(0.5), 1.0), TranscribedWord::new("first", s(0.2), s(1.0), 1.0),
                     TranscribedWord::new("early", s(-0.5), s(0.6), 1.0), TranscribedWord::new("same", s(0.5), s(0.1), 1.0)];
        let c = caption_lines(&input, &style(), FrameRate::FPS30);
        assert!(!c.is_empty());
        assert_eq!(c.iter().map(|x| x.0.clone()).collect::<Vec<_>>().join(" ").split_whitespace().count(), 4);
        assert_well_formed(&c, FrameRate::FPS30);
    }

    #[test]
    fn short_captions_last_long_enough_but_never_overlap() {
        let input = [TranscribedWord::new("Hi.", s(1.0), s(0.1), 1.0), TranscribedWord::new("Yes.", s(1.3), s(0.1), 1.0),
                     TranscribedWord::new("Go.", s(5.0), s(0.1), 1.0)];
        let c = caption_lines(&input, &style(), FrameRate::FPS30);
        assert_eq!(texts(&c), vec!["Hi.", "Yes.", "Go."]);
        assert_eq!(c[0].1.end(), c[1].1.start);
        assert_eq!(c[2].1.duration, s(0.8));
        assert_well_formed(&c, FrameRate::FPS30);
    }

    #[test]
    fn many_words_in_one_frame_still_get_a_frame_each() {
        let input: Vec<TranscribedWord> = (0..5).map(|i| TranscribedWord::new(&format!("a{i}."), s(1.0 + i as f64 * 0.001), s(0.001), 1.0)).collect();
        let c = caption_lines(&input, &style(), FrameRate::FPS30);
        assert_eq!(c.len(), 5);
        assert_well_formed(&c, FrameRate::FPS30);
    }

    #[test]
    fn ntsc() {
        let text = (1..=40).map(|i| format!("w{i}")).collect::<Vec<_>>().join(" ");
        let c = caption_lines(&words(&text, 0.017, 0.31, 0.37), &style(), FrameRate::NTSC30);
        assert!(!c.is_empty());
        assert_well_formed(&c, FrameRate::NTSC30);
    }

    fn timed(c: &[(String, TimeRange)]) -> Vec<TimedCaption> { c.iter().map(|(t, r)| TimedCaption::new(t, *r)).collect() }

    #[test]
    fn add_captions_makes_a_track_on_top() {
        let mut p = Project::new("Captions");
        let mut all = said("Hello there.");
        all.extend(words("How are you", 2.0, 0.3, 0.1));
        let c = caption_lines(&all, &style(), FrameRate::FPS30);
        let st = style();
        let id = add_captions(&mut p, &timed(&c), &st).unwrap();
        let videos: Vec<&crate::Track> = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).collect();
        assert_eq!(videos.last().unwrap().id, id);
        assert_eq!(videos.last().unwrap().name, "Captions");
        let clips = &p.track(id).unwrap().clips;
        assert_eq!(clips.len(), 2);
        assert_eq!(clips.iter().map(|c| c.range()).collect::<Vec<_>>(), c.iter().map(|x| x.1).collect::<Vec<_>>());
        assert_eq!(clips.iter().map(|c| c.title_text().unwrap().to_string()).collect::<Vec<_>>(), c.iter().map(|x| x.0.clone()).collect::<Vec<_>>());
        assert!(clips.iter().all(|c| c.transform.y == st.vertical_position));
        assert!(clips.iter().all(|c| p.media_item(c.media_id).unwrap().kind == MediaKind::Title));
        assert_eq!(clips[0].title.as_ref().unwrap()["background"], st.title["background"]);
        // The project file reads back the same.
        assert_eq!(Project::decode(&p.encode()).unwrap(), p);
        assert_eq!(caption_tracks(&p), vec![id]);
    }

    #[test]
    fn add_captions_keeps_them_apart_and_on_frames() {
        let mut p = Project::new("NTSC");
        p.settings.frame_rate = FrameRate::NTSC30;
        let given = [TimedCaption::new("one", TimeRange::new(s(0.01), s(2.0))), TimedCaption::new("two", TimeRange::new(s(1.5), s(1.5))),
                     TimedCaption::new("  ", TimeRange::new(s(4.0), s(1.0))), TimedCaption::new("tiny", TimeRange::new(s(6.0), s(0.001)))];
        let id = add_captions(&mut p, &given, &style()).unwrap();
        let clips = &p.track(id).unwrap().clips;
        assert_eq!(clips.iter().map(|c| c.title_text().unwrap()).collect::<Vec<_>>(), vec!["one", "two"]);
        assert_eq!(clips[0].end(), clips[1].start);
        // A short caption inside a long one cuts it in two.
        let id = add_captions(&mut p, &[TimedCaption::new("long", TimeRange::new(s(0.0), s(4.0))), TimedCaption::new("mid", TimeRange::new(s(1.0), s(1.0)))], &style()).unwrap();
        let clips = &p.track(id).unwrap().clips;
        assert_eq!(clips.iter().map(|c| c.title_text().unwrap()).collect::<Vec<_>>(), vec!["long", "mid", "long"]);
        assert!(clips.windows(2).all(|w| w[0].end() <= w[1].start));
    }

    #[test]
    fn add_no_captions_changes_nothing() {
        let mut p = Project::new("Empty");
        let before = p.clone();
        assert_eq!(add_captions(&mut p, &[], &style()), Err(CaptionError::NothingToCaption));
        assert_eq!(p, before);
    }

    #[test]
    fn chunks_cover_everything_once() {
        let chunks = transcription_chunks(s(130.0), s(55.0), s(2.0));
        assert_eq!(chunks.len(), 3);
        assert_eq!(chunks[0].range.start, Time::ZERO);
        assert_eq!(chunks.last().unwrap().range.end(), s(130.0));
        for c in &chunks { assert!(c.range.duration <= s(55.0)); }
        for w in chunks.windows(2) {
            assert_eq!(w[0].owned.end(), w[1].owned.start);
            assert_eq!(w[0].range.end() - w[1].range.start, s(2.0));
            assert_eq!(w[0].owned.end(), w[1].range.start + s(1.0));
        }
        assert!(transcription_chunks(Time::ZERO, s(55.0), s(2.0)).is_empty());
        assert_eq!(transcription_chunks(s(10.0), s(55.0), s(2.0)).len(), 1);
        assert_eq!(transcription_chunks(s(55.0), s(55.0), s(2.0)).len(), 1);
    }

    #[test]
    fn merge_keeps_a_word_heard_twice_once() {
        let chunks = transcription_chunks(s(100.0), s(55.0), s(2.0));
        assert_eq!(chunks.len(), 2);
        let a = vec![TranscribedWord::new("start", s(1.0), s(0.4), 1.0), TranscribedWord::new("edge", s(53.5), s(0.4), 1.0)];
        let b = vec![TranscribedWord::new("edge", s(0.5), s(0.4), 1.0), TranscribedWord::new("late", s(10.0), s(0.4), 1.0)];
        let merged = merge_transcriptions(&[(chunks[0], a), (chunks[1], b)]);
        assert_eq!(merged.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), vec!["start", "edge", "late"]);
        assert_eq!(merged.last().unwrap().start, s(63.0));
    }

    // Windows-only parts: word timing, restyling, presets, subtitle files and the layout.

    #[test]
    fn heard_words_time_the_titles_and_restyle_keeps_them() {
        let mut p = Project::new("Words");
        let c = timed_caption_lines(&words("Hello WORLD again!", 1.0, 0.3, 0.1), &style(), FrameRate::FPS30);
        let id = add_captions(&mut p, &c, &style()).unwrap();
        let clip = p.track(id).unwrap().clips[0].clone();
        let w: Vec<TitleWord> = serde_json::from_value(clip.title.as_ref().unwrap()["words"].clone()).unwrap();
        assert_eq!(w.iter().map(|w| (w.text.as_str(), w.emphasis)).collect::<Vec<_>>(), vec![("Hello", false), ("WORLD", true), ("again!", true)]);
        assert_eq!(w[1].start, s(1.4) - clip.start);
        let pop = preset("pop").unwrap();
        restyle_captions(&mut p, id, &pop.style).unwrap();
        let after = &p.track(id).unwrap().clips[0];
        let title = after.title.as_ref().unwrap();
        assert_eq!(title["fontName"], "AvenirNext-Heavy");
        assert_eq!(title["text"], clip.title.as_ref().unwrap()["text"]);
        assert_eq!(title["words"], clip.title.as_ref().unwrap()["words"]);
        assert_eq!(presets().len(), 13);
        assert_eq!(presets()[12].id, "gameDialogue");
        assert!(preset("gameDialogue").unwrap().style.follow_speaker);
        assert_eq!(presets()[0].id, "clean");
        assert_eq!(preset("minimalLower").unwrap().style.max_lines, 1);
        // The layout times each word on the timeline, and finds the one being said.
        let lay = layout(after).unwrap();
        assert_eq!(lay.lines, vec!["HELLO WORLD AGAIN!"]);
        assert_eq!(lay.words[1].start, s(1.4));
        assert_eq!(lay.word_at(s(1.5)), Some(1));
        assert_eq!(lay.word_at(s(1.35)), None);
        assert_eq!(layouts_at(&p, s(1.5)).len(), 1);
        let (fin, fout) = lay.animation_progress(lay.range.start + Time::seconds(0.1));
        assert!((fin - 0.5).abs() < 1e-9 && fout == 0.0);
        let id2 = p.tracks[0].id;
        assert_eq!(restyle_captions(&mut p, id2, &pop.style), Err(CaptionError::NoCaptionsOnTrack));
        // Exported back with the words on the timeline.
        let back = captions_on_track(&p, id);
        assert_eq!(back[0].words[1].start, s(1.4));
    }

    #[test]
    fn styles_read_and_write_as_on_the_ipad() {
        let json = serde_json::to_value(CaptionStyle::default()).unwrap();
        for key in ["maxCharactersPerLine", "maxLines", "minDuration", "maxDuration", "gapToSplit", "title", "verticalPosition"] {
            assert!(json.get(key).is_some(), "{key}");
        }
        assert_eq!(json["minDuration"], Time::seconds(0.8).0);
        assert_eq!(json["title"]["background"]["alpha"], 0.6);
        assert_eq!(serde_json::from_value::<CaptionStyle>(json).unwrap(), CaptionStyle::default());
        let w = serde_json::to_value(TranscribedWord::new("hi", s(1.0), s(0.5), 0.5)).unwrap();
        assert_eq!(w, json!({"text": "hi", "start": s(1.0).0, "duration": s(0.5).0, "confidence": 0.5}));
    }

    #[test]
    fn srt_round_trip() {
        let srt = "\u{feff}1\r\n00:00:01,000 --> 00:00:04,250\r\nHello <i>there</i>\r\nsecond line\r\n\r\n2\r\n00:00:05,5 --> 00:00:06,000\r\nBye &amp; thanks\r\n\r\n3\r\n00:00:07,000 --> 00:00:08,000\r\n\r\n";
        let c = parse_srt(srt).unwrap();
        assert_eq!(c.len(), 2);
        assert_eq!(c[0].text, "Hello there\nsecond line");
        assert_eq!((c[0].range.start, c[0].range.end()), (s(1.0), s(4.25)));
        assert_eq!(c[1].range.start, s(5.5));
        assert_eq!(c[1].text, "Bye & thanks");
        let written = write_srt(&c);
        assert_eq!(written, "1\n00:00:01,000 --> 00:00:04,250\nHello there\nsecond line\n\n2\n00:00:05,500 --> 00:00:06,000\nBye & thanks\n\n");
        assert_eq!(parse_subtitles(&written).unwrap(), c);
        assert_eq!(parse_srt("1\n00:00:xx,000 --> 00:00:01,000\nHi\n"), Err(SubtitleError::BadTime(2)));
        assert_eq!(parse_srt("nothing here"), Err(SubtitleError::NoCaptions));
        // Long times and hours.
        assert_eq!(format_time(s(3725.5), ','), "01:02:05,500");
        assert_eq!(parse_time("01:02:05,500"), Some(s(3725.5)));
        assert_eq!(parse_time("02:05.5"), Some(s(125.5)));
        assert_eq!(parse_time("1:75:00.000"), None);
    }

    #[test]
    fn vtt_round_trip_with_word_times() {
        let vtt = "WEBVTT - made by hand\n\nNOTE a comment\nthat runs on\n\nSTYLE\n::cue { color: red }\n\ncue-1\n00:01.000 --> 00:03.000 align:center line:90%\n<v Ann>Hello <00:01.500>big <00:02.000>world\n\n00:00:04.000 --> 00:00:05.000\nA &lt;tag&gt; &amp; more\n";
        let c = parse_vtt(vtt).unwrap();
        assert_eq!(c.len(), 2);
        assert_eq!(c[0].text, "Hello big world");
        assert_eq!(c[0].words.iter().map(|w| (w.text.as_str(), w.start)).collect::<Vec<_>>(),
                   vec![("Hello", s(1.0)), ("big", s(1.5)), ("world", s(2.0))]);
        assert_eq!(c[0].words[2].end(), s(3.0));
        assert_eq!(c[1].text, "A <tag> & more");
        assert!(c[1].words.is_empty());
        let written = write_vtt(&c, true);
        assert!(written.starts_with("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHello <00:00:01.500>big <00:00:02.000>world\n"));
        assert!(written.contains("A &lt;tag&gt; &amp; more"));
        assert_eq!(parse_subtitles(&written).unwrap(), c);
        assert!(!write_vtt(&c, false).contains("<00:"));
        // A speaker with a name is written as a voice; one without isn't.
        let mut named = c.clone();
        named[0].words.iter_mut().for_each(|w| w.speaker = Some(1));
        let names = std::collections::BTreeMap::from([(1, "Ann <B>".to_string())]);
        assert!(write_vtt_named(&named, false, &names).contains("\n<v Ann &lt;B&gt;>"));
        assert!(!write_vtt_named(&named, false, &Default::default()).contains("<v "));
        assert!(!write_vtt_named(&c, false, &names).contains("<v "));
        // Imported onto the timeline, then exported again.
        let mut p = Project::new("Subtitles");
        let id = import_subtitles(&mut p, &written, &CaptionStyle::default()).unwrap();
        let back = captions_on_track(&p, id);
        assert_eq!(back.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), vec!["Hello big world", "A <tag> & more"]);
        assert_eq!(back[0].words[1].start, s(1.5));
        assert_eq!(parse_srt(&write_srt(&back)).unwrap().iter().map(|c| c.range).collect::<Vec<_>>(), c.iter().map(|c| c.range).collect::<Vec<_>>());
    }
}
