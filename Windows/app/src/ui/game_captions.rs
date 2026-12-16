//! The "Game dialogue" caption look (docs/captions-reference-style.md): heavy white capitals with an outline in the
//! speaker's colour, a darker solid offset shadow in the same colour, a glow for cyan, a soft dark shadow, snapping
//! in word by word, one to three words on one line.
//!
//! The speaker's colour goes on the outline, not the letters: the style's title carries `"speakerColour":
//! "outline"`, and `finish` repaints each caption from its speaker after the core has put the captions on.

use crate::analysis::captions::{self, rgba, CaptionMode, CaptionPreset, CaptionStyle};
use editor_core::{Id, Project, Time};
use serde_json::{json, Value};

pub const ID: &str = "gameDialogue";

/// The speakers' colours in order: red, cyan, then yellow, green, purple and orange.
pub const SPEAKER_COLOURS: [[f64; 3]; 6] = [
    [0xE0 as f64 / 255.0, 0x10 as f64 / 255.0, 0x1E as f64 / 255.0],
    [0x19 as f64 / 255.0, 0xC8 as f64 / 255.0, 0xE6 as f64 / 255.0],
    [1.0, 0.82, 0.1],
    [0.2, 0.8, 0.25],
    [0.6, 0.3, 0.95],
    [1.0, 0.5, 0.1],
];

pub fn speaker_colour(speaker: i64) -> Value {
    let c = SPEAKER_COLOURS[speaker.rem_euclid(SPEAKER_COLOURS.len() as i64) as usize];
    rgba(c[0], c[1], c[2], 1.0)
}

pub fn preset() -> CaptionPreset {
    let title = captions::title_content(json!({
        "text": "", "fontName": "AvenirNext-Heavy", "size": 0.055, "color": rgba(1.0, 1.0, 1.0, 1.0),
        "background": rgba(0.0, 0.0, 0.0, 0.0), "backgroundStyle": "none", "uppercase": true,
        "outline": speaker_colour(0), "outlineWidth": 0.07,
        "extrude": darker(&speaker_colour(0)), "extrudeOffsetX": 0.05, "extrudeOffsetY": 0.05,
        "shadow": rgba(0.0, 0.0, 0.0, 0.55), "shadowRadius": 0.3, "shadowOffsetX": 0.02, "shadowOffsetY": 0.08,
        "animation": captions::animation("wordSnap", "fade", 0.04, 0.25),
        "speakerColour": "outline", "followSpeaker": true,
    }));
    let style = CaptionStyle {
        max_characters_per_line: 24, max_lines: 1, mode: CaptionMode::ShortPhrases, max_words_per_caption: 3,
        min_duration: Time::seconds(0.5), gap_to_split: Time::seconds(0.5), close_gaps_under: Time::seconds(0.5),
        // About 20 % up from the bottom.
        vertical_position: 0.3, title, ..CaptionStyle::default()
    };
    CaptionPreset { id: ID, name: "Game dialogue", style }
}

/// The core's looks and this one.
pub fn presets() -> Vec<CaptionPreset> {
    let mut all = captions::presets();
    all.push(preset());
    all
}

pub fn find(id: &str) -> Option<CaptionPreset> { presets().into_iter().find(|p| p.id == id) }

/// A darker shade of a colour, for the solid offset shadow.
pub fn darker(c: &Value) -> Value {
    let f = |k: &str| c.get(k).and_then(Value::as_f64).unwrap_or(0.0);
    rgba(f("red") * 0.45, f("green") * 0.45, f("blue") * 0.45, 1.0)
}

/// Cyan-like colours glow (as the reference's second speaker does); the others don't.
fn glows(c: &Value) -> bool {
    let f = |k: &str| c.get(k).and_then(Value::as_f64).unwrap_or(0.0);
    f("blue") > 0.6 && f("green") > 0.6 && f("red") < 0.45
}

/// Whether a style puts the speaker's colour on the outline.
pub fn colours_outline(style: &CaptionStyle) -> bool {
    style.title.get("speakerColour").and_then(Value::as_str) == Some("outline")
}

/// A caption title repainted for its speaker: white letters, the colour on the outline, a darker extrude, a glow
/// for cyan.
pub fn paint(title: &mut Value, colour: &Value) {
    title["color"] = rgba(1.0, 1.0, 1.0, 1.0);
    title["outline"] = colour.clone();
    title["extrude"] = darker(colour);
    if glows(colour) {
        title["glow"] = colour.clone();
        title["glowRadius"] = json!(0.35);
    } else if let Some(o) = title.as_object_mut() {
        o.remove("glow");
    }
}

/// The colour a speaker's captions get in `style`: their own, else the palette's.
pub fn colour_for(style: &CaptionStyle, speaker: Option<i64>) -> Value {
    let s = speaker.unwrap_or(0);
    style.speaker_styles.iter().find(|x| x.speaker == s).and_then(|x| x.color.clone()).unwrap_or_else(|| speaker_colour(s))
}

/// After the core has put or restyled the captions on `track` with `style`: each caption painted by its speaker
/// (nothing is done for other looks).
pub fn finish(p: &mut Project, track: Id, style: &CaptionStyle) {
    if !colours_outline(style) { return; }
    let Some(t) = p.tracks.iter_mut().find(|t| t.id == track) else { return };
    for clip in &mut t.clips {
        let Some(title) = clip.title.as_mut() else { continue };
        let speaker = title.get("words").and_then(Value::as_array)
            .and_then(|ws| ws.iter().find_map(|w| w.get("speaker").and_then(Value::as_i64)));
        paint(title, &colour_for(style, speaker));
    }
    if follows(style) { let _ = super::follow_speaker::follow(p, track, style.vertical_position); }
}

/// Whether a style's captions follow their speaker's character ("Follow the speaker").
pub fn follows(style: &CaptionStyle) -> bool { style.title.get("followSpeaker").and_then(Value::as_bool) == Some(true) }

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::captions::TranscribedWord;

    #[test]
    fn preset_is_listed_and_found() {
        assert!(presets().iter().any(|p| p.id == ID));
        let s = find(ID).unwrap().style;
        assert!(colours_outline(&s));
        assert_eq!(s.title["animation"]["inStyle"], "wordSnap");
        assert!(crate::render::caption_look::Decor::read(&s.title).is_some());
    }

    #[test]
    fn each_speaker_gets_their_outline() {
        let mut p = Project::new("Game");
        let s = |x: f64| Time::seconds(x);
        let words = vec![
            TranscribedWord::new("oh", s(0.0), s(0.3), 1.0).said_by(Some(0)),
            TranscribedWord::new("hey", s(2.0), s(0.3), 1.0).said_by(Some(1)),
        ];
        let style = preset().style;
        let lines = captions::timed_caption_lines(&words, &style, p.settings.frame_rate);
        let track = captions::add_captions(&mut p, &lines, &style).unwrap();
        finish(&mut p, track, &style);
        let clips = &p.track(track).unwrap().clips;
        assert_eq!(clips.len(), 2);
        let (a, b) = (clips[0].title.as_ref().unwrap(), clips[1].title.as_ref().unwrap());
        assert_eq!(a["outline"], speaker_colour(0));
        assert_eq!(b["outline"], speaker_colour(1));
        assert_eq!(a["color"], rgba(1.0, 1.0, 1.0, 1.0));
        assert!(a.get("glow").is_none() && b.get("glow").is_some());
        assert_eq!(a["extrude"], darker(&speaker_colour(0)));
    }
}
