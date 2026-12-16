//! Replace with clip, as in Core/Sources/EditorCore/ReplaceClip.swift (Premiere's "Replace with clip"): a clip shows
//! another media item instead, keeping its place, length, effects, transform, keyframes, masks, colour, speed and
//! fades. Its linked sound follows, so picture and sound stay in sync. "Replace everywhere" does it to every use.
//!
//! - Where in the new media it starts (`ReplaceAlignment`): from its source in mark, at the same media time, or so one
//!   frame of it lands on one time of the timeline (Match Frame).
//! - The clip keeps its length, so the new media must be long enough (`NoRoom`).
//! - Keyframes are kept in the media's time, so they move with the new start: each stays at its place in the clip.
//! - A picture plays at normal speed, from its start, without a ramp or reverse. Stabilising is taken off.
//! - Titles and adjustment layers can neither be replaced nor go in another clip's place (`WrongTrackKind`).

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;
use serde_json::Value;

/// Where a replacing media item starts playing in a clip.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReplaceAlignment {
    /// From the new media's source in mark (its start when unmarked).
    SourceIn,
    /// The same media time the clip plays now.
    SameSourceTime,
    /// The new media's frame at `source_time` shows at `timeline_time` (a time outside the clip counts as its nearer end).
    Match { source_time: Time, timeline_time: Time },
}

/// What `replace_media_everywhere` did.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ReplaceReport {
    /// The clips that show the new media now.
    pub replaced: Vec<Id>,
    /// Clips left as they were: on a locked track, or longer than the new media.
    pub skipped: Vec<Id>,
}

/// The settings a clip's keyframes are kept under, in the iPad's order (ClipProperty).
const CLIP_PROPERTIES: [&str; 6] = ["opacity", "volume", "scale", "x", "y", "rotation"];
/// A mask's animated settings (MaskParameter).
const MASK_PARAMETERS: [&str; 8] = ["centerX", "centerY", "width", "height", "rotation", "feather", "roundness", "opacity"];

/// Keyframes (`[{"time", …}]`) moved to new times; two landing on one time (or out of order): the later one stays.
fn move_keys(keys: &mut Value, map: &dyn Fn(Time) -> Time) {
    let Some(list) = keys.as_array() else { return };
    let mut out: Vec<Value> = vec![];
    for k in list {
        let Some(t) = k.get("time").and_then(|t| t.as_i64()) else { out.push(k.clone()); continue };
        let mut k = k.clone();
        let time = map(Time(t));
        k["time"] = serde_json::json!(time);
        if out.last().and_then(|l| l.get("time")?.as_i64()).is_some_and(|l| l >= time.0) { out.pop(); }
        out.push(k);
    }
    *keys = Value::Array(out);
}

impl Clip {
    /// Every keyframe kept in media time moved by `delta`, so each stays at its place in the clip when the clip's
    /// start in the media moves by `delta`.
    pub(crate) fn shift_source_keyframes(&mut self, delta: Time) {
        if delta == Time::ZERO { return; }
        self.map_source_keyframes(&|t| t + delta);
    }

    /// Every keyframe kept in media time (clip settings, effects, masks, sound effects, the look's intensity) moved
    /// to a new time (`map` keeps their order).
    pub(crate) fn map_source_keyframes(&mut self, map: &dyn Fn(Time) -> Time) {
        for p in CLIP_PROPERTIES { if let Some(k) = self.keyframes.get_mut(p) { move_keys(k, map); } }
        for list in [&mut self.effects, &mut self.audio_effects] {
            for e in list.iter_mut() {
                if let Some(ps) = e.get_mut("parameters").and_then(|p| p.as_object_mut()) {
                    for a in ps.values_mut() { if let Some(k) = a.get_mut("keyframes") { move_keys(k, map); } }
                }
            }
        }
        for m in self.masks.iter_mut() {
            for p in MASK_PARAMETERS { if let Some(k) = m.get_mut(p).and_then(|a| a.get_mut("keyframes")) { move_keys(k, map); } }
        }
        if let Some(k) = self.color.get_mut("lut").and_then(|l| l.get_mut("intensityKeyframes")) { move_keys(k, map); }
        if let Some(all) = self.color.get_mut("keyframes").and_then(|k| k.as_object_mut()) {
            for k in all.values_mut() { move_keys(k, map); }
        }
    }
}

impl Project {
    /// Whether a media item can take a clip's place, or be replaced: a file (video, picture, sound) or a nested
    /// sequence, not a title or an adjustment layer.
    pub fn is_replaceable(item: &MediaItem) -> bool {
        matches!(item.kind, MediaKind::Video | MediaKind::Image | MediaKind::Audio | MediaKind::Sequence)
    }

    /// Whether `replace_clip_media` can put this media item in this clip's place (as far as the kinds go).
    pub fn can_replace(&self, clip_id: Id, media_id: Id) -> bool {
        let Some((t, c)) = self.locate(clip_id) else { return false };
        let (Some(new), Some(old)) = (self.media_item(media_id), self.media_item(self.tracks[t].clips[c].media_id)) else { return false };
        Self::is_replaceable(new) && Self::is_replaceable(old) && Self::fits(new, self.tracks[t].kind) && self.check_placeable(new).is_ok()
    }

    /// The clip as it would be with another media item, or why not.
    pub(crate) fn replaced(&self, clip: &Clip, kind: TrackKind, item: &MediaItem, alignment: ReplaceAlignment) -> EditResult<Clip> {
        let old = self.media_item(clip.media_id).ok_or(EditError::WrongTrackKind)?;
        if !Self::is_replaceable(old) || !Self::is_replaceable(item) || !Self::fits(item, kind) { return Err(EditError::WrongTrackKind); }
        self.check_placeable(item)?;
        let mut out = clip.clone();
        out.media_id = item.id;
        out.multicam_angle = None;
        if old.id != item.id { out.stabilization = None; }
        // Sound effects only on media with sound.
        let sounds = item.kind == MediaKind::Audio || ((item.kind == MediaKind::Video || item.kind == MediaKind::Sequence) && item.has_audio);
        if !sounds || clip.freeze { out.audio_effects.clear(); }
        // A sound track the new media doesn't have: its first.
        if clip.audio_stream.is_some_and(|s| s > 0 && s >= item.audio_stream_count()) { out.audio_stream = None; }
        if item.has_no_length() {
            // A picture: normal speed from its start; keyframes stay where they were in the clip.
            out.speed = 1.0; out.speed_ramp = None; out.reversed = false; out.freeze = false;
            out.source_start = Time::ZERO;
            let before = clip.clone();
            out.map_source_keyframes(&|t| before.timeline_time_at_source(t) - before.start);
            return Ok(out);
        }
        // Media with a length: the clip keeps its speed, ramp, reverse and freeze, so it plays as much as before.
        let need = if clip.freeze { Time::ZERO } else { clip.source_duration() };
        if need > item.duration + Time(64) || item.duration <= Time::ZERO { return Err(EditError::NoRoom); }
        let start = match alignment {
            ReplaceAlignment::SourceIn => self.source_marks_of(item.id).and_then(|m| m.in_point).unwrap_or(Time::ZERO),
            ReplaceAlignment::SameSourceTime => if old.has_no_length() { Time::ZERO } else { clip.source_start },
            ReplaceAlignment::Match { source_time, timeline_time } => {
                let t = timeline_time.clamped(clip.start, clip.end());
                // Media time is the clip's start in the media plus how far it has played by `t` (backwards too).
                source_time - (clip.source_time(t) - clip.source_start)
            }
        };
        let latest = if clip.freeze { (item.duration - self.frame()).max(Time::ZERO) } else { (item.duration - need).max(Time::ZERO) };
        let mut start = start.clamped(Time::ZERO, latest);
        // A nested sequence's time is on the project's frames: a compound clip starts in it on one (or unnesting it
        // would cut its content between frames).
        if item.kind == MediaKind::Sequence { start = self.settings.frame_rate.floor(start).max(Time::ZERO); }
        out.source_start = start;
        out.shift_source_keyframes(start - clip.source_start);
        Ok(out)
    }

    /// Puts another media item in a clip's place. With `linked_sound`, the clips linked to it that play the same
    /// media are replaced the same way; a sound clip goes when the new media has no sound, and a picture stays
    /// (unlinked, silent) when the new media is sound only. Without, only the clip changes and comes out of its link
    /// group. Gives the ids of the clips replaced.
    pub fn replace_clip_media(&mut self, clip_id: Id, media_id: Id, alignment: ReplaceAlignment, linked_sound: bool) -> EditResult<Vec<Id>> {
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?.clone();
        let group = self.unlocked_group(clip_id)?;
        let main = self.tracks[group[0].0].clips[group[0].1].clone();
        let next = self.replaced(&main, self.tracks[group[0].0].kind, &item, alignment)?;
        self.transact(|p| {
            let link = match main.link_id { Some(link) if linked_sound => link, _ => {
                if let Some(link) = main.link_id { p.dissolve_link(link); }
                let (t, c) = p.located(clip_id)?;
                let mut clip = next;
                clip.link_id = None;
                clip.muted = p.tracks[t].clips[c].muted;
                p.tracks[t].clips[c] = clip;
                return Ok(vec![clip_id]);
            } };
            let (mut done, mut gone, mut unlink_all) = (vec![], vec![], false);
            for &(t, c) in &group {
                let member = p.tracks[t].clips[c].clone();
                if member.media_id != main.media_id { continue; }
                let kind = p.tracks[t].kind;
                if kind == TrackKind::Audio && member.id != main.id && !member.plays_all_audio_streams()
                    && member.audio_stream_index() > 0 && member.audio_stream_index() >= item.audio_stream_count() {
                    // The sound clip of a stream the new media doesn't have goes.
                    gone.push(member.id);
                } else if Self::fits(&item, kind) {
                    // Members play the same part of the same media, so they get the same start and stay in sync.
                    p.tracks[t].clips[c] = p.replaced(&member, kind, &item, alignment)?;
                    done.push(member.id);
                } else if kind == TrackKind::Audio {
                    // The new picture has no sound: its old sound goes.
                    gone.push(member.id);
                } else {
                    // Sound replaced under a picture: the picture stays as it was, silent and on its own.
                    p.tracks[t].clips[c].muted = true;
                    unlink_all = true;
                }
            }
            for track in p.tracks.iter_mut() { track.clips.retain(|c| !gone.contains(&c.id)); }
            if unlink_all { for (t, c) in p.link_locations(link) { p.tracks[t].clips[c].link_id = None; } }
            p.repair_links();
            Ok(done)
        })
    }

    /// Puts another media item in place of every use of one, in the timeline being edited and every nested
    /// sequence: each clip at the same media time, its linked sound with it. Clips on locked tracks, or longer than
    /// the new media, stay as they were (`skipped`).
    pub fn replace_media_everywhere(&mut self, old_id: Id, new_id: Id) -> EditResult<ReplaceReport> {
        let (Some(old), Some(new)) = (self.media_item(old_id), self.media_item(new_id)) else { return Err(EditError::NoSuchMedia) };
        if !Self::is_replaceable(old) || !Self::is_replaceable(new) { return Err(EditError::WrongTrackKind); }
        if old_id == new_id { return Ok(ReplaceReport::default()); }
        let mut report = ReplaceReport::default();
        let run = |view: &mut Project, report: &mut ReplaceReport| {
            let mut pending: Vec<Id> = view.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.media_id == old_id).map(|c| c.id).collect();
            while !pending.is_empty() {
                let id = pending.remove(0);
                if view.clip(id).is_none_or(|c| c.media_id != old_id) { continue; }
                match view.replace_clip_media(id, new_id, ReplaceAlignment::SameSourceTime, true) {
                    Ok(ids) => { pending.retain(|x| !ids.contains(x)); report.replaced.extend(ids); }
                    Err(_) => report.skipped.push(id),
                }
            }
        };
        let mut p = self.clone();
        run(&mut p, &mut report);
        for i in 0..p.nested.len() {
            if Some(p.nested[i].id) == p.focused_sequence { continue; }
            let mut view = p.clone();
            view.tracks = p.nested[i].tracks.clone();
            view.focused_sequence = Some(p.nested[i].id);
            run(&mut view, &mut report);
            p.nested[i].tracks = view.tracks;
        }
        p.refresh_nested_media();
        *self = p;
        Ok(report)
    }
}
