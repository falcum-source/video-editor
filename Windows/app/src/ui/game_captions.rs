//! The "Game dialogue" caption look (docs/captions-reference-style.md) on Windows. The look itself is the core's
//! preset (`captions::game_dialogue`, as in Captions.swift): each speaker's outline, its darker extrusion and glow
//! come from the style's speaker styles. What is here: the speaker colours for the panel, "Follow the speaker",
//! and reading looks saved before the core had those fields (a style whose title said `"speakerColour":
//! "outline"` and `"followSpeaker": true`), so captions and saved looks made then still come out the same.

use crate::analysis::captions::{self, CaptionPreset, CaptionSpeakerStyle, CaptionStyle};
use editor_core::{Id, Project};
use serde_json::Value;

pub const ID: &str = "gameDialogue";

/// A speaker's outline colour in the game-dialogue look (red, cyan, yellow, green, purple, orange, then again).
pub fn speaker_colour(speaker: i64) -> Value {
    let all = captions::speaker_outlines();
    all[speaker.rem_euclid(all.len() as i64) as usize].clone()
}

/// The ready-made looks (the core's).
pub fn presets() -> Vec<CaptionPreset> { captions::presets() }

pub fn find(id: &str) -> Option<CaptionPreset> { captions::preset(id) }

/// Whether a style was saved before the core's speaker outlines: it marks its title instead.
fn is_old(style: &CaptionStyle) -> bool { style.title.get("speakerColour").and_then(Value::as_str) == Some("outline") }

/// Whether a style puts each speaker's colour on the outline (the game-dialogue look), not on the letters.
pub fn colours_outline(style: &CaptionStyle) -> bool { is_old(style) || style.speaker_styles.iter().any(|s| s.outline.is_some()) }

/// Whether a style's captions follow their speaker's character ("Follow the speaker").
pub fn follows(style: &CaptionStyle) -> bool {
    style.follow_speaker || style.title.get("followSpeaker").and_then(Value::as_bool) == Some(true)
}

/// A style read as the core has it now: an old marked style gets speaker outlines (its speakers' colours, else
/// the palette's, a glow for the second) and the follow switch, and loses the marks.
pub fn upgraded(style: &CaptionStyle) -> CaptionStyle {
    let mut out = style.clone();
    if follows(style) { out.follow_speaker = true; }
    if let Some(o) = out.title.as_object_mut() { o.remove("followSpeaker"); }
    if !is_old(style) { return out; }
    if let Some(o) = out.title.as_object_mut() { o.remove("speakerColour"); }
    for n in 0..captions::speaker_outlines().len() as i64 {
        let colour = style.speaker_styles.iter().find(|s| s.speaker == n).and_then(|s| s.color.clone()).unwrap_or_else(|| speaker_colour(n));
        let glow = (n == 1).then(|| colour.clone());
        match out.speaker_styles.iter_mut().find(|s| s.speaker == n) {
            Some(s) => { s.color = None; s.outline = Some(colour); s.glow = glow; }
            None => out.speaker_styles.push(CaptionSpeakerStyle { speaker: n, outline: Some(colour), glow, ..Default::default() }),
        }
    }
    if out.title.get("extrude").is_none_or(Value::is_null) { out.title["extrude"] = CaptionSpeakerStyle::extrusion(&speaker_colour(0)); }
    out
}

/// After the core has put or restyled the captions on `track` with `style`: following the speakers when the style
/// asks for it.
pub fn finish(p: &mut Project, track: Id, style: &CaptionStyle) {
    if follows(style) { let _ = super::follow_speaker::follow(p, track, style); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::captions::{rgba, TranscribedWord};
    use editor_core::Time;
    use serde_json::json;

    #[test]
    fn preset_is_the_cores() {
        let s = find(ID).unwrap().style;
        assert!(colours_outline(&s) && follows(&s));
        assert_eq!(s.title["animation"]["inStyle"], "wordSnap");
        assert!(crate::render::caption_look::Decor::read(&s.title).is_some());
        assert_eq!(upgraded(&s), s);
    }

    #[test]
    fn each_speaker_gets_their_outline() {
        let mut p = Project::new("Game");
        let s = |x: f64| Time::seconds(x);
        let words = vec![
            TranscribedWord::new("oh", s(0.0), s(0.3), 1.0).said_by(Some(0)),
            TranscribedWord::new("hey", s(2.0), s(0.3), 1.0).said_by(Some(1)),
        ];
        let style = find(ID).unwrap().style;
        let lines = captions::timed_caption_lines(&words, &style, p.settings.frame_rate);
        let track = captions::add_captions(&mut p, &lines, &style).unwrap();
        finish(&mut p, track, &style);
        let clips = &p.track(track).unwrap().clips;
        assert_eq!(clips.len(), 2);
        let (a, b) = (clips[0].title.as_ref().unwrap(), clips[1].title.as_ref().unwrap());
        assert_eq!(a["outline"], speaker_colour(0));
        assert_eq!(b["outline"], speaker_colour(1));
        assert_eq!(a["color"], rgba(1.0, 1.0, 1.0, 1.0));
        assert!(a.get("glow").is_none_or(Value::is_null) && b.get("glow").is_some());
        assert_eq!(a["extrude"], CaptionSpeakerStyle::extrusion(&speaker_colour(0)));
        assert_eq!(b["extrude"], CaptionSpeakerStyle::extrusion(&speaker_colour(1)));
    }

    #[test]
    fn looks_saved_with_the_old_marks_read_as_the_new_fields() {
        let mut old = CaptionStyle::default();
        old.title["speakerColour"] = json!("outline");
        old.title["followSpeaker"] = json!(true);
        old.speaker_styles.push(CaptionSpeakerStyle { speaker: 2, color: Some(rgba(0.0, 1.0, 0.0, 1.0)), ..Default::default() });
        assert!(colours_outline(&old) && follows(&old));
        let new = upgraded(&old);
        assert!(new.follow_speaker && new.title.get("speakerColour").is_none() && new.title.get("followSpeaker").is_none());
        let of = |n: i64| new.speaker_styles.iter().find(|s| s.speaker == n).unwrap().clone();
        assert_eq!(of(0).outline, Some(speaker_colour(0)));
        assert_eq!(of(1).glow, Some(speaker_colour(1)));
        assert_eq!(of(2).outline, Some(rgba(0.0, 1.0, 0.0, 1.0)));
        assert_eq!(of(2).color, None);
        assert!(new.title.get("extrude").is_some());
    }
}
