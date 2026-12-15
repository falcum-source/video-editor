//! Paste Attributes and Remove Attributes, as in Core/Sources/EditorCore/Attributes.swift (Premiere's ⌥⌘V): some of
//! one clip's settings onto other clips, or back to their defaults. Keyframes keep their place in the clip (a keyframe
//! one second into the copied clip is one second into each clip it goes on), whatever part of its media each plays.
//! The looks (effects, masks, colour, titles) are kept as the iPad writes them, so this works on their JSON.

use crate::clipboard::ClipClipboard;
use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use serde_json::{json, Value};

/// The kinds of clip settings Paste Attributes and Remove Attributes work on (a set of bits, as the iPad's).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default, serde::Serialize, serde::Deserialize)]
#[serde(transparent)]
pub struct ClipAttributes(pub i64);

impl ClipAttributes {
    /// Position, scale and rotation, with their keyframes (the fit mode stays the clip's own).
    pub const MOTION: ClipAttributes = ClipAttributes(1 << 0);
    /// Opacity with its keyframes, and the blend mode.
    pub const OPACITY: ClipAttributes = ClipAttributes(1 << 1);
    /// The effects on the picture, in order, with their keyframes.
    pub const EFFECTS: ClipAttributes = ClipAttributes(1 << 2);
    /// The basic correction, the look (LUT) and the grade.
    pub const COLOR: ClipAttributes = ClipAttributes(1 << 3);
    /// Speed, speed ramp and reverse (and slow-motion quality on pictures). The length follows.
    pub const SPEED: ClipAttributes = ClipAttributes(1 << 4);
    /// The sound's level with its keyframes.
    pub const VOLUME: ClipAttributes = ClipAttributes(1 << 5);
    /// The effects on the sound, in order, with their keyframes.
    pub const AUDIO_EFFECTS: ClipAttributes = ClipAttributes(1 << 6);
    /// The masks, with their keyframes.
    pub const MASKS: ClipAttributes = ClipAttributes(1 << 7);
    /// A title's look (font, colours, outline, shadow, box, animation), not its words.
    pub const TITLE_STYLE: ClipAttributes = ClipAttributes(1 << 8);
    /// The fade in and fade out.
    pub const FADES: ClipAttributes = ClipAttributes(1 << 9);
    pub const ALL: ClipAttributes = ClipAttributes((1 << 10) - 1);
    /// The ones that belong to the picture (a sound clip has none of them).
    pub const PICTURE: ClipAttributes = ClipAttributes(1 | 2 | 4 | 8 | 128 | 256);
    /// The ones that belong to the sound.
    pub const SOUND: ClipAttributes = ClipAttributes(32 | 64);

    /// Each kind on its own, in the order a dialog lists them, with its name.
    pub const NAMED: [(ClipAttributes, &'static str); 10] = [
        (Self::MOTION, "Motion"), (Self::OPACITY, "Opacity and Blend Mode"), (Self::EFFECTS, "Effects"),
        (Self::COLOR, "Colour"), (Self::MASKS, "Masks"), (Self::SPEED, "Speed and Time Remapping"),
        (Self::VOLUME, "Volume"), (Self::AUDIO_EFFECTS, "Audio Effects"), (Self::TITLE_STYLE, "Title Style"), (Self::FADES, "Fades"),
    ];

    pub fn contains(self, other: ClipAttributes) -> bool { self.0 & other.0 == other.0 }
    pub fn is_empty(self) -> bool { self.0 == 0 }
    pub fn union(self, other: ClipAttributes) -> ClipAttributes { ClipAttributes(self.0 | other.0) }
    pub fn intersection(self, other: ClipAttributes) -> ClipAttributes { ClipAttributes(self.0 & other.0) }
    pub fn subtracting(self, other: ClipAttributes) -> ClipAttributes { ClipAttributes(self.0 & !other.0) }
    fn insert(&mut self, other: ClipAttributes) { self.0 |= other.0; }

    /// From a list of names separated by commas or spaces (case ignored); None when a name isn't known or none is
    /// given.
    pub fn from_list(list: &str) -> Option<ClipAttributes> {
        let mut out = ClipAttributes(0);
        let mut any = false;
        for word in list.split([',', ' ']).filter(|w| !w.is_empty()) {
            any = true;
            out.insert(match word.to_lowercase().as_str() {
                "motion" => Self::MOTION, "opacity" => Self::OPACITY, "effects" => Self::EFFECTS,
                "color" | "colour" => Self::COLOR, "speed" => Self::SPEED, "volume" => Self::VOLUME,
                "audioeffects" => Self::AUDIO_EFFECTS, "masks" => Self::MASKS, "titlestyle" => Self::TITLE_STYLE,
                "fades" => Self::FADES, "all" => Self::ALL,
                _ => return None,
            });
        }
        if any { Some(out) } else { None }
    }
}

const MASK_PARAMETERS: [&str; 8] = ["centerX", "centerY", "width", "height", "rotation", "feather", "roundness", "opacity"];

fn keys_of(keyframes: &Value, key: &str) -> Value { keyframes.get(key).cloned().unwrap_or(json!([])) }
fn has_keys(keyframes: &Value, key: &str) -> bool { keyframes.get(key).and_then(|k| k.as_array()).is_some_and(|k| !k.is_empty()) }

/// The colour correction with nothing set.
fn color_is_identity(color: &Value) -> bool {
    color.get("lut").is_none() && color.get("grade").is_none()
        && [("exposure", 0.0), ("contrast", 1.0), ("saturation", 1.0), ("temperature", 0.0), ("tint", 0.0)].iter()
            .all(|(k, v)| color.get(*k).and_then(|x| x.as_f64()) == Some(*v))
}

/// A title with another's look and its own words (`TitleContent.withLook(of:)`).
fn with_look(title: &Value, look: &Value) -> Value {
    let mut out = look.clone();
    out["text"] = title.get("text").cloned().unwrap_or(json!(""));
    match title.get("words") { Some(w) => out["words"] = w.clone(), None => { if let Some(o) = out.as_object_mut() { o.remove("words"); } } }
    out
}

/// Keyframes of one clip (in its media's time) moved onto another so each stays as far into the clip as it was;
/// sorted, with no time twice (the later one wins).
fn retimed(keys: &Value, source: &Clip, target: &Clip) -> Value {
    let Some(list) = keys.as_array().filter(|l| !l.is_empty()) else { return json!([]) };
    if source.source_start == target.source_start && source.speed == target.speed && source.speed_ramp == target.speed_ramp
        && source.reversed == target.reversed && source.freeze == target.freeze { return keys.clone(); }
    let mut out: Vec<Value> = list.iter().map(|k| {
        let mut k = k.clone();
        if let Some(t) = k.get("time").and_then(|t| t.as_i64()) {
            let into = source.timeline_time_at_source(Time(t)) - source.start;
            k["time"] = json!(target.source_time(target.start + into));
        }
        k
    }).collect();
    let time = |k: &Value| k.get("time").and_then(|t| t.as_i64()).unwrap_or(0);
    out.sort_by_key(time);
    let mut unique: Vec<Value> = vec![];
    for k in out {
        if unique.last().is_some_and(|l| time(l) == time(&k)) { *unique.last_mut().unwrap() = k; } else { unique.push(k); }
    }
    Value::Array(unique)
}

/// Effects (or sound effects) with new ids and their keyframes moved onto `target`.
fn moved_effects(effects: &[Value], source: &Clip, target: &Clip) -> Vec<Value> {
    effects.iter().map(|e| {
        let mut e = e.clone();
        e["id"] = json!(Id::new());
        if let Some(ps) = e.get_mut("parameters").and_then(|p| p.as_object_mut()) {
            for a in ps.values_mut() {
                let keys = a.get("keyframes").cloned().unwrap_or(json!([]));
                a["keyframes"] = retimed(&keys, source, target);
            }
        }
        e
    }).collect()
}

impl ClipClipboard {
    /// The attributes of the clipboard's attribute clip that aren't at their defaults: what Paste Attributes offers.
    pub fn attributes_set(&self) -> ClipAttributes {
        let Some((picture, sound)) = self.attribute_source() else { return ClipAttributes(0) };
        let out = Project::attributes_of(&picture, &sound);
        // A sound clip on its own has no picture settings to give.
        if self.is_sound(picture.id) { out.subtracting(ClipAttributes::PICTURE) } else { out }
    }
}

impl Project {
    /// The attributes of a clip that aren't at their defaults: what Paste Attributes has to offer from it. For a
    /// picture whose sound is a linked clip, the sound's come from that clip.
    pub fn attributes_set(&self, clip_id: Id) -> ClipAttributes {
        let Some(clip) = self.clip(clip_id) else { return ClipAttributes(0) };
        let sound = self.linked_sound(clip).unwrap_or(clip);
        Self::attributes_of(clip, sound)
    }

    fn attributes_of(clip: &Clip, sound: &Clip) -> ClipAttributes {
        let mut out = ClipAttributes(0);
        let (k, t) = (&clip.keyframes, &clip.transform);
        if t.x != 0.0 || t.y != 0.0 || t.scale != 1.0 || t.rotation != 0.0 || ["x", "y", "scale", "rotation"].iter().any(|p| has_keys(k, p)) {
            out.insert(ClipAttributes::MOTION);
        }
        if clip.opacity != 1.0 || has_keys(k, "opacity") || clip.blend_mode != json!("normal") { out.insert(ClipAttributes::OPACITY); }
        if !clip.effects.is_empty() { out.insert(ClipAttributes::EFFECTS); }
        if !color_is_identity(&clip.color) { out.insert(ClipAttributes::COLOR); }
        if clip.speed != 1.0 || clip.speed_ramp.is_some() || clip.reversed { out.insert(ClipAttributes::SPEED); }
        if sound.volume != 1.0 || has_keys(&sound.keyframes, "volume") { out.insert(ClipAttributes::VOLUME); }
        if !sound.audio_effects.is_empty() { out.insert(ClipAttributes::AUDIO_EFFECTS); }
        if !clip.masks.is_empty() { out.insert(ClipAttributes::MASKS); }
        if let Some(title) = &clip.title {
            let text = title.get("text").and_then(|t| t.as_str()).unwrap_or("");
            if with_look(title, &crate::title::default_title(text)) != *title { out.insert(ClipAttributes::TITLE_STYLE); }
        }
        if clip.fade_in > Time::ZERO || clip.fade_out > Time::ZERO { out.insert(ClipAttributes::FADES); }
        out
    }

    /// The attributes a clip can take: picture ones on a video track, sound ones where its sound is played, speed on
    /// clips that play a piece of a file, title style on titles.
    pub fn attributes_applicable(&self, clip_id: Id) -> ClipAttributes {
        let Some((t, c)) = self.locate(clip_id) else { return ClipAttributes(0) };
        let clip = &self.tracks[t].clips[c];
        let mut out = ClipAttributes::FADES;
        if self.tracks[t].kind == TrackKind::Video {
            out.insert(ClipAttributes(1 | 2 | 4 | 8 | 128));
            if clip.title.is_some() { out.insert(ClipAttributes::TITLE_STYLE); }
        }
        if self.tracks[t].kind == TrackKind::Audio || self.plays_own_sound(clip) { out.insert(ClipAttributes::SOUND); }
        if self.source_length(clip).is_some() { out.insert(ClipAttributes::SPEED); }
        out
    }

    /// Puts some attributes of the clipboard's attribute clip on clips: each with the clips linked and grouped with
    /// it, each taking what it can. Effects and masks get new ids and replace the clip's own. One edit: refused as a
    /// whole (`TrackLocked`) when a clip is on a locked track.
    pub fn paste_attributes(&mut self, attributes: ClipAttributes, board: &ClipClipboard, clip_ids: &[Id]) -> EditResult<()> {
        let (picture, sound) = board.attribute_source().ok_or(EditError::NothingToPaste)?;
        self.paste_attributes_from(attributes, &picture, &sound, clip_ids)
    }

    /// The same with the attribute clip given; `sound` is the clip whose sound settings to take.
    pub fn paste_attributes_from(&mut self, attributes: ClipAttributes, source: &Clip, sound: &Clip, clip_ids: &[Id]) -> EditResult<()> {
        self.change_attributes(clip_ids, |p, id| p.paste_attributes_now(attributes, source, sound, id))
    }

    /// Puts some attributes of clips back to their defaults (Premiere's Remove Attributes). Each clip with its linked
    /// and grouped clips; one edit.
    pub fn remove_attributes(&mut self, attributes: ClipAttributes, clip_ids: &[Id]) -> EditResult<()> {
        let plain = Clip::new(Id::new(), Time::ZERO, self.frame());
        self.change_attributes(clip_ids, |p, id| p.paste_attributes_now(attributes, &plain, &plain, id))
    }

    fn change_attributes(&mut self, clip_ids: &[Id], change: impl Fn(&mut Project, Id)) -> EditResult<()> {
        for &id in clip_ids { self.located(id)?; }
        let ids = self.selection_closure(clip_ids);
        if ids.iter().any(|&id| self.locate(id).is_none_or(|(t, _)| self.tracks[t].locked)) { return Err(EditError::TrackLocked); }
        let mut next = self.clone();
        for id in ids { change(&mut next, id); }
        *self = next;
        Ok(())
    }

    /// One clip takes the attributes it can from `source` (its sound ones from `sound`).
    fn paste_attributes_now(&mut self, attributes: ClipAttributes, source: &Clip, sound: &Clip, clip_id: Id) {
        let wanted = attributes.intersection(self.attributes_applicable(clip_id));
        if wanted.is_empty() { return; }
        // Speed first: it changes the clip's length, which the keyframes below are placed on. A clip that can't take
        // it (its media too short for the ramp) keeps its own.
        if wanted.contains(ClipAttributes::SPEED) {
            if let Some(clip) = self.clip(clip_id) {
                if clip.speed != source.speed || clip.speed_ramp != source.speed_ramp || clip.reversed != source.reversed {
                    let mut copy = self.clone();
                    let ok = copy.retime(clip_id, |c| {
                        c.speed = source.speed.clamp(Project::SPEED_MIN, Project::SPEED_MAX);
                        c.speed_ramp = source.speed_ramp.clone();
                        c.reversed = source.reversed;
                    }).is_ok();
                    if ok { *self = copy; }
                }
            }
        }
        let Some((t, c)) = self.locate(clip_id) else { return };
        let mut clip = self.tracks[t].clips[c].clone();
        if wanted.contains(ClipAttributes::SPEED) && self.tracks[t].kind == TrackKind::Video { clip.slow_motion_quality = source.slow_motion_quality; }

        let timing = clip.clone();   // the settings below don't change where it plays its media
        let moved = |keys: &Value, from: &Clip| retimed(keys, from, &timing);
        if wanted.contains(ClipAttributes::MOTION) {
            clip.transform.x = source.transform.x;
            clip.transform.y = source.transform.y;
            clip.transform.scale = source.transform.scale;
            clip.transform.rotation = source.transform.rotation;
            for p in ["x", "y", "scale", "rotation"] { clip.keyframes[p] = moved(&keys_of(&source.keyframes, p), source); }
        }
        if wanted.contains(ClipAttributes::OPACITY) {
            clip.opacity = source.opacity;
            clip.keyframes["opacity"] = moved(&keys_of(&source.keyframes, "opacity"), source);
            clip.blend_mode = source.blend_mode.clone();
        }
        if wanted.contains(ClipAttributes::EFFECTS) { clip.effects = moved_effects(&source.effects, source, &timing); }
        if wanted.contains(ClipAttributes::COLOR) {
            clip.color = source.color.clone();
            if let Some(keys) = source.color.get("lut").and_then(|l| l.get("intensityKeyframes")) {
                clip.color["lut"]["intensityKeyframes"] = moved(keys, source);
            }
        }
        if wanted.contains(ClipAttributes::MASKS) {
            clip.masks = source.masks.iter().map(|m| {
                let mut m = m.clone();
                m["id"] = json!(Id::new());
                for p in MASK_PARAMETERS {
                    if let Some(keys) = m.get(p).and_then(|a| a.get("keyframes")).cloned() { m[p]["keyframes"] = moved(&keys, source); }
                }
                m
            }).collect();
        }
        if wanted.contains(ClipAttributes::VOLUME) {
            clip.volume = sound.volume;
            clip.keyframes["volume"] = moved(&keys_of(&sound.keyframes, "volume"), sound);
        }
        if wanted.contains(ClipAttributes::AUDIO_EFFECTS) { clip.audio_effects = moved_effects(&sound.audio_effects, sound, &timing); }
        if wanted.contains(ClipAttributes::TITLE_STYLE) {
            if let Some(title) = &clip.title {
                let text = title.get("text").and_then(|t| t.as_str()).unwrap_or("").to_string();
                let look = source.title.clone().unwrap_or_else(|| crate::title::default_title(&text));
                // The iPad also keeps the look's values in range here (TitleContent.clamped); titles made there
                // always are.
                clip.title = Some(with_look(title, &look));
            }
        }
        if wanted.contains(ClipAttributes::FADES) {
            clip.fade_in = source.fade_in;
            clip.fade_out = source.fade_out;
            self.clamp_fades(&mut clip);
        }
        self.tracks[t].clips[c] = clip;
    }
}
