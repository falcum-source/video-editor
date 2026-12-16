//! Titles: their words and look, as `TitleContent` in Core/Sources/EditorCore/Looks.swift, and how they come in and
//! go out (TitleAnimation.swift). A title clip keeps its content as the JSON Swift writes (`Clip::title`);
//! `TitleContent` reads and writes it in that very shape. Putting a title on a track and changing it.

use crate::edits::{EditError, EditResult, PlaceMode};
use crate::keyframes::clamp;
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// A colour with transparency, each part 0…1.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Rgba { pub red: f64, pub green: f64, pub blue: f64, pub alpha: f64 }

impl Rgba {
    pub const WHITE: Rgba = Rgba { red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0 };
    pub const BLACK: Rgba = Rgba { red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0 };
    pub const CLEAR: Rgba = Rgba { red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0 };
    pub fn new(red: f64, green: f64, blue: f64, alpha: f64) -> Rgba { Rgba { red, green, blue, alpha } }
    pub fn clamped(self) -> Rgba {
        let c = |v: f64| if v.is_finite() { clamp(v, 0.0, 1.0) } else { 0.0 };
        Rgba::new(c(self.red), c(self.green), c(self.blue), c(self.alpha))
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TextAlignment { Leading, #[default] Center, Trailing }

impl TextAlignment {
    pub const ALL: [TextAlignment; 3] = [TextAlignment::Leading, TextAlignment::Center, TextAlignment::Trailing];
}

/// The shape of the box behind a title.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TitleBackgroundStyle {
    /// No box, whatever its colour.
    None,
    /// One box with slightly rounded corners around all the lines.
    #[default]
    Box,
    /// A rounded pill behind each line.
    Pill,
}

impl TitleBackgroundStyle {
    pub const ALL: [TitleBackgroundStyle; 3] = [TitleBackgroundStyle::None, TitleBackgroundStyle::Box, TitleBackgroundStyle::Pill];
    pub fn title(self) -> &'static str {
        match self { TitleBackgroundStyle::None => "None", TitleBackgroundStyle::Box => "Box", TitleBackgroundStyle::Pill => "Pill" }
    }
}

/// How a title comes in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TextAnimationStyle {
    #[default] None, Fade, Pop, ScaleUp, SlideUp, Bounce, Typewriter, WordPop, Karaoke, Punch,
    /// The first frame a little larger (105 %) and motion-blurred, settling to its size over the in-time.
    Snap,
    /// The same snap, word by word: the line builds up as each word is said.
    WordSnap,
}

impl TextAnimationStyle {
    pub const ALL: [TextAnimationStyle; 12] = [
        TextAnimationStyle::None, TextAnimationStyle::Fade, TextAnimationStyle::Pop, TextAnimationStyle::ScaleUp,
        TextAnimationStyle::SlideUp, TextAnimationStyle::Bounce, TextAnimationStyle::Typewriter, TextAnimationStyle::WordPop,
        TextAnimationStyle::Karaoke, TextAnimationStyle::Punch, TextAnimationStyle::Snap, TextAnimationStyle::WordSnap,
    ];
    pub fn title(self) -> &'static str {
        match self {
            TextAnimationStyle::None => "None", TextAnimationStyle::Fade => "Fade", TextAnimationStyle::Pop => "Pop",
            TextAnimationStyle::ScaleUp => "Scale up", TextAnimationStyle::SlideUp => "Slide up",
            TextAnimationStyle::Bounce => "Bounce", TextAnimationStyle::Typewriter => "Typewriter",
            TextAnimationStyle::WordPop => "Word pop", TextAnimationStyle::Karaoke => "Karaoke", TextAnimationStyle::Punch => "Punch",
            TextAnimationStyle::Snap => "Snap", TextAnimationStyle::WordSnap => "Word snap",
        }
    }
    /// Whether it moves word by word (following `TitleContent::words`) rather than the title as a whole.
    pub fn is_per_word(self) -> bool {
        matches!(self, TextAnimationStyle::Typewriter | TextAnimationStyle::WordPop | TextAnimationStyle::Karaoke | TextAnimationStyle::Punch
            | TextAnimationStyle::WordSnap)
    }
}

/// How a title goes out.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TextOutStyle { #[default] None, Fade, Pop, SlideDown }

impl TextOutStyle {
    pub const ALL: [TextOutStyle; 4] = [TextOutStyle::None, TextOutStyle::Fade, TextOutStyle::Pop, TextOutStyle::SlideDown];
    pub fn title(self) -> &'static str {
        match self { TextOutStyle::None => "None", TextOutStyle::Fade => "Fade", TextOutStyle::Pop => "Pop", TextOutStyle::SlideDown => "Slide down" }
    }
}

/// How a title comes in and goes out.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TitleAnimation {
    pub in_style: TextAnimationStyle,
    pub out_style: TextOutStyle,
    /// How long coming in takes; for word pop and karaoke, how long each word's pop takes.
    pub in_duration: Time,
    pub out_duration: Time,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for TitleAnimation {
    fn default() -> Self {
        TitleAnimation { in_style: TextAnimationStyle::None, out_style: TextOutStyle::None, in_duration: Time::seconds(0.3),
                         out_duration: Time::seconds(0.2), extra: Map::new() }
    }
}

impl TitleAnimation {
    pub fn is_animated(&self) -> bool { self.in_style != TextAnimationStyle::None || self.out_style != TextOutStyle::None }
    pub fn clamped(&self) -> TitleAnimation {
        let mut a = self.clone();
        a.in_duration = a.in_duration.clamped(Time::ZERO, Time::seconds(10.0));
        a.out_duration = a.out_duration.clamped(Time::ZERO, Time::seconds(10.0));
        a
    }
}

/// When one word of a title is said, for word-by-word styles. Matched to the title's words by their order.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TitleWord {
    pub text: String,
    /// In the title clip's own time (its source time, like keyframes).
    pub start: Time,
    pub duration: Time,
    #[serde(default)]
    pub emphasis: bool,
    /// Who says it (an index into the transcript's speakers); None when not known.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub speaker: Option<i64>,
}

fn d_font() -> String { "HelveticaNeue-Bold".into() }
fn d_outline_width() -> f64 { 0.08 }
fn d_shadow_radius() -> f64 { 0.15 }
fn d_shadow_offset_y() -> f64 { 0.06 }
fn d_extrude_offset() -> f64 { 0.05 }
fn d_glow_radius() -> f64 { 0.25 }

/// The words of a title and how they look. Sizes are fractions of the frame's height; outline, shadow and offsets
/// are fractions of the letters' size.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TitleContent {
    pub text: String,
    /// A font's PostScript name; a computer without it uses its own system font.
    pub font_name: String,
    /// The letters' height, as a fraction of the frame's height.
    pub size: f64,
    pub color: Rgba,
    pub alignment: TextAlignment,
    /// The colour of the box behind the text; clear for none.
    pub background: Rgba,
    #[serde(default)]
    pub background_style: TitleBackgroundStyle,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub outline: Option<Rgba>,
    #[serde(default = "d_outline_width")]
    pub outline_width: f64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub shadow: Option<Rgba>,
    #[serde(default = "d_shadow_radius")]
    pub shadow_radius: f64,
    #[serde(default)]
    pub shadow_offset_x: f64,
    #[serde(default = "d_shadow_offset_y")]
    pub shadow_offset_y: f64,
    #[serde(default)]
    pub uppercase: bool,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub highlight: Option<Rgba>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub highlight_background: Option<Rgba>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub emphasis_color: Option<Rgba>,
    #[serde(default)]
    pub animation: TitleAnimation,
    #[serde(default)]
    pub words: Vec<TitleWord>,
    /// A solid offset copy of the letters behind them (thick, 3D letters); None for none.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub extrude: Option<Rgba>,
    /// How far the extrusion falls, as fractions of the letters' size (−1…1), right and down.
    #[serde(default = "d_extrude_offset")]
    pub extrude_offset_x: f64,
    #[serde(default = "d_extrude_offset")]
    pub extrude_offset_y: f64,
    /// A soft glow around the letters (and their outline); None for none.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub glow: Option<Rgba>,
    /// How far the glow spreads, as a fraction of the letters' size (0…2).
    #[serde(default = "d_glow_radius")]
    pub glow_radius: f64,
    /// Fields this app doesn't know yet: kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for TitleContent {
    fn default() -> Self { TitleContent::new("Title") }
}

impl TitleContent {
    /// A new title's content, with the look a new title gets on the iPad.
    pub fn new(text: &str) -> TitleContent {
        TitleContent {
            text: text.into(), font_name: d_font(), size: 0.08, color: Rgba::WHITE, alignment: TextAlignment::Center,
            background: Rgba::CLEAR, background_style: TitleBackgroundStyle::Box, outline: None,
            outline_width: d_outline_width(), shadow: None, shadow_radius: d_shadow_radius(), shadow_offset_x: 0.0,
            shadow_offset_y: d_shadow_offset_y(), uppercase: false, highlight: None, highlight_background: None,
            emphasis_color: None, animation: TitleAnimation::default(), words: vec![], extrude: None,
            extrude_offset_x: d_extrude_offset(), extrude_offset_y: d_extrude_offset(), glow: None, glow_radius: d_glow_radius(),
            extra: Map::new(),
        }
    }

    /// The text as drawn: in capitals when `uppercase` is on.
    pub fn display_text(&self) -> String { if self.uppercase { self.text.to_uppercase() } else { self.text.clone() } }

    /// This title's words and timing with another title's look.
    pub fn with_look_of(&self, look: &TitleContent) -> TitleContent {
        let mut out = look.clone();
        out.text = self.text.clone();
        out.words = self.words.clone();
        out
    }

    /// Every number and colour in range.
    pub fn clamped(&self) -> TitleContent {
        let c = |v: f64, low: f64, high: f64, normal: f64| if v.is_finite() { clamp(v, low, high) } else { normal };
        let mut t = self.clone();
        t.size = c(t.size, 0.01, 1.0, 0.08);
        t.color = t.color.clamped();
        t.background = t.background.clamped();
        t.outline = t.outline.map(Rgba::clamped);
        t.outline_width = c(t.outline_width, 0.0, 0.5, 0.08);
        t.shadow = t.shadow.map(Rgba::clamped);
        t.shadow_radius = c(t.shadow_radius, 0.0, 2.0, 0.15);
        t.shadow_offset_x = c(t.shadow_offset_x, -1.0, 1.0, 0.0);
        t.shadow_offset_y = c(t.shadow_offset_y, -1.0, 1.0, 0.06);
        t.highlight = t.highlight.map(Rgba::clamped);
        t.highlight_background = t.highlight_background.map(Rgba::clamped);
        t.emphasis_color = t.emphasis_color.map(Rgba::clamped);
        t.extrude = t.extrude.map(Rgba::clamped);
        t.extrude_offset_x = c(t.extrude_offset_x, -1.0, 1.0, 0.05);
        t.extrude_offset_y = c(t.extrude_offset_y, -1.0, 1.0, 0.05);
        t.glow = t.glow.map(Rgba::clamped);
        t.glow_radius = c(t.glow_radius, 0.0, 2.0, 0.25);
        t.animation = t.animation.clamped();
        for w in &mut t.words {
            w.start = w.start.max(Time::ZERO);
            w.duration = w.duration.max(Time::ZERO);
        }
        t
    }

    pub fn to_value(&self) -> Value { serde_json::to_value(self).expect("a title always encodes") }
}

/// A new title's content as JSON, with the look a new title gets on the iPad.
pub fn default_title(text: &str) -> Value { TitleContent::new(text).to_value() }

/// A title's media name: its first line that isn't empty (40 characters at most), or "Title".
pub fn title_name(text: &str) -> String {
    let newline = |c: char| matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}');
    match text.split(newline).find(|l| !l.is_empty()) {
        Some(line) => line.chars().take(40).collect(),
        None => "Title".into(),
    }
}

/// Fonts offered for titles (`TitleFont.choices`): the name to show and the PostScript name saved.
pub const TITLE_FONTS: [(&str, &str); 12] = [
    ("Helvetica Bold", "HelveticaNeue-Bold"), ("Avenir Heavy", "AvenirNext-Heavy"), ("Avenir", "AvenirNext-DemiBold"),
    ("Futura Condensed", "Futura-CondensedExtraBold"), ("Futura", "Futura-Medium"), ("Gill Sans", "GillSans-SemiBold"),
    ("Georgia", "Georgia-Bold"), ("Typewriter", "AmericanTypewriter-Bold"), ("Mono", "Menlo-Bold"),
    ("Marker", "MarkerFelt-Wide"), ("Chalkboard", "ChalkboardSE-Bold"), ("Rounded", "ArialRoundedMTBold"),
];

impl Clip {
    /// A title clip's words and look; None for any other clip (or one that can't be read).
    pub fn title_content(&self) -> Option<TitleContent> { serde_json::from_value(self.title.clone()?).ok() }
    pub fn title_text(&self) -> Option<&str> { self.title.as_ref()?.get("text")?.as_str() }
}

impl Project {
    /// Puts a title on a video track. It is a clip like any other: moved, trimmed and cut the same way.
    pub fn insert_title(&mut self, content: &TitleContent, track_id: Id, start: Time, duration: Time, mode: PlaceMode) -> EditResult<Clip> {
        let t = self.track_index(track_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let content = content.clamped();
        let item = MediaItem { id: Id::new(), name: title_name(&content.text), kind: MediaKind::Title, file_name: String::new(),
            duration: Time::ZERO, width: 0, height: 0, frame_rate: None, has_audio: false, extra: Default::default() };
        let length = self.frame().max(self.settings.frame_rate.floor(duration));
        let mut clip = Clip::new(item.id, start, length);
        clip.title = Some(content.to_value());
        self.media.push(item);
        Ok(self.place(clip, t, mode))
    }

    /// Changes the words or look of a title clip (kept in range); its media is named after its first line.
    pub fn set_title(&mut self, clip_id: Id, content: &TitleContent) -> EditResult<()> {
        let (t, c) = self.unlocked(clip_id)?;
        let media = self.tracks[t].clips[c].media_id;
        if self.media_item(media).map(|m| m.kind) != Some(MediaKind::Title) { return Err(EditError::NotATitle); }
        let content = content.clamped();
        if self.tracks[t].clips[c].title_content().as_ref() != Some(&content) { self.tracks[t].clips[c].title = Some(content.to_value()); }
        if let Some(m) = self.media.iter_mut().find(|m| m.id == media) { m.name = title_name(&content.text); }
        Ok(())
    }
}
