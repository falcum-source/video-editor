//! Files with several sound tracks ("audio streams"), as in Core/Sources/EditorCore/AudioStreams.swift: OBS can put
//! the game, the microphone and voice chat on tracks of their own. Import notes every sound track of a file on its
//! media item; a clip plays one stream (`Clip::audio_stream`, None = the first) or all of them mixed
//! (`Clip::ALL_AUDIO_STREAMS`). Placing a video with N streams gives N linked sound clips on N audio tracks
//! (`AudioStreamLayout::Separate`), or one that plays them all mixed (`Merged`).

use crate::edits::{At, EditError, EditResult};
use crate::model::*;
use crate::time::TimeRange;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::json;
use std::collections::HashSet;

/// One sound track of a media file.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaAudioStream {
    /// Its place among the file's sound tracks (0 = the first): what `Clip::audio_stream` refers to.
    pub index: i64,
    /// The file's own id for the track (0 when unknown).
    #[serde(rename = "trackID")]
    pub track_id: i64,
    /// 1 mono, 2 stereo, … (0 when unknown).
    pub channels: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    pub duration: crate::time::Time,
    /// False for a track the file marks as switched off. It is still playable here.
    pub enabled: bool,
}

impl<'de> Deserialize<'de> for MediaAudioStream {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { index: i64, #[serde(rename = "trackID")] track_id: Option<i64>, channels: Option<i64>, name: Option<String>,
                     language: Option<String>, duration: Option<crate::time::Time>, enabled: Option<bool> }
        let r = Raw::deserialize(d)?;
        Ok(MediaAudioStream { index: r.index, track_id: r.track_id.unwrap_or(0), channels: r.channels.unwrap_or(0), name: r.name,
                              language: r.language, duration: r.duration.unwrap_or_default(), enabled: r.enabled.unwrap_or(true) })
    }
}

impl MediaAudioStream {
    /// Words in a track's name that mean someone talking on it.
    pub(crate) const VOICE_WORDS: [&'static str; 15] = ["mic", "voice", "vocal", "chat", "discord", "commentary", "narrat", "speech", "dialog",
                                             "talk", "party", "comms", "teamspeak", "headset", "microphone"];

    /// Whether its name says it is someone talking (a microphone, voice chat, commentary).
    pub fn named_like_voice(&self) -> bool {
        let Some(name) = self.name.as_ref().map(|n| n.to_lowercase()).filter(|n| !n.is_empty()) else { return false };
        Self::VOICE_WORDS.iter().any(|w| name.contains(w))
    }

    /// For a stream list: "Track 2 · Mic · mono".
    pub fn label(&self) -> String {
        let mut parts = vec![format!("Track {}", self.index + 1)];
        if let Some(n) = self.name.as_ref().filter(|n| !n.trim().is_empty()) { parts.push(n.clone()); }
        match self.channels { 1 => parts.push("mono".into()), 2 => parts.push("stereo".into()), n if n > 2 => parts.push(format!("{n} channels")), _ => {} }
        parts.join(" · ")
    }
}

/// How a file with several sound tracks is placed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AudioStreamLayout {
    /// One linked sound clip per stream, each on an audio track of its own (as Premiere does).
    #[default]
    Separate,
    /// One sound clip that plays every stream mixed together.
    Merged,
}

impl AudioStreamLayout {
    pub fn is_separate(&self) -> bool { *self == AudioStreamLayout::Separate }
    pub fn title(self) -> &'static str {
        match self { AudioStreamLayout::Separate => "Each audio track on its own", AudioStreamLayout::Merged => "All audio tracks in one clip" }
    }
}

impl MediaItem {
    /// Its sound tracks as noted at import (kept in `extra` as the iPad writes them); None for items from before.
    pub fn audio_streams(&self) -> Option<Vec<MediaAudioStream>> {
        serde_json::from_value(self.extra.get("audioStreams")?.clone()).ok()
    }

    pub fn set_audio_streams(&mut self, streams: Option<Vec<MediaAudioStream>>) {
        match streams {
            Some(s) => { self.extra.insert("audioStreams".into(), json!(s)); }
            None => { self.extra.remove("audioStreams"); }
        }
    }

    /// How many sound streams it has: those noted at import, else one if it has sound.
    pub fn audio_stream_count(&self) -> i64 {
        if !matches!(self.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence) { return 0; }
        if let Some(s) = self.audio_streams().filter(|s| !s.is_empty()) { return s.len() as i64; }
        if self.has_audio || self.kind == MediaKind::Audio { 1 } else { 0 }
    }

    /// A stream by its index, if noted.
    pub fn audio_stream(&self, index: i64) -> Option<MediaAudioStream> { self.audio_streams()?.into_iter().find(|s| s.index == index) }

    /// The streams most likely someone talking, for captions and transcripts (empty when nothing stands out).
    pub fn likely_voice_streams(&self) -> Vec<i64> {
        let Some(streams) = self.audio_streams().filter(|s| s.len() > 1) else { return vec![] };
        let named: Vec<i64> = streams.iter().filter(|s| s.named_like_voice()).map(|s| s.index).collect();
        if !named.is_empty() { return named; }
        let mono: Vec<i64> = streams.iter().filter(|s| s.channels == 1).map(|s| s.index).collect();
        if !mono.is_empty() && mono.len() < streams.len() && streams.iter().any(|s| s.channels >= 2) { return mono; }
        vec![]
    }
}

impl Clip {
    /// `audio_stream` for a clip that plays every stream of its media mixed together.
    pub const ALL_AUDIO_STREAMS: i64 = -1;

    pub fn plays_all_audio_streams(&self) -> bool { self.audio_stream == Some(Clip::ALL_AUDIO_STREAMS) }
    /// The one stream it plays (0 when it plays them all).
    pub fn audio_stream_index(&self) -> i64 { self.audio_stream.unwrap_or(0).max(0) }
    /// The streams it plays of a media item that has `count` of them.
    pub fn audio_streams_of(&self, count: i64) -> Vec<i64> {
        if count <= 0 { return vec![]; }
        if self.plays_all_audio_streams() { return (0..count).collect(); }
        if self.audio_stream_index() < count { vec![self.audio_stream_index()] } else { vec![] }
    }
}

impl Project {
    /// The streams a clip's sound plays (none for a clip without sound).
    pub fn audio_streams_of(&self, clip: &Clip) -> Vec<i64> {
        self.media_item(clip.media_id).map(|m| clip.audio_streams_of(m.audio_stream_count())).unwrap_or_default()
    }

    /// Audio tracks for the sound clips of `count` streams placed together: `first` (or the first track that isn't
    /// locked and, given a range, is free there), then the next ones below it that are likewise, adding tracks at the
    /// bottom when there are no more. Each index is different.
    pub(crate) fn audio_tracks_for_streams(&mut self, count: i64, first: Option<usize>, free_over: Option<TimeRange>) -> Vec<usize> {
        let mut out: Vec<usize> = vec![];
        let mut cursor = 0;
        if let Some(f) = first { out.push(f); cursor = f + 1; }
        while (out.len() as i64) < count.max(1) {
            let usable = |p: &Project, t: usize| p.tracks[t].kind == TrackKind::Audio && !p.tracks[t].locked
                && !free_over.is_some_and(|r| p.tracks[t].clips.iter().any(|c| c.range().overlaps(&r)));
            if let Some(t) = (cursor..self.tracks.len()).find(|&t| usable(self, t) && !out.contains(&t)) {
                out.push(t);
                cursor = t + 1;
            } else {
                let id = self.add_track(TrackKind::Audio);   // after every other track: no index before it changes
                let t = self.tracks.iter().position(|x| x.id == id).unwrap_or(self.tracks.len() - 1);
                out.push(t);
                cursor = t + 1;
            }
        }
        out
    }

    /// The sound clips for placing a media item's sound from `sound`: one per stream with `Separate`, or one playing
    /// every stream with `Merged`. A file with one stream gives `sound` as it is, on `first`.
    pub(crate) fn stream_sound_clips(&mut self, sound: Clip, item: &MediaItem, layout: AudioStreamLayout, first: Option<usize>,
                                     free_over: Option<TimeRange>) -> Vec<(Clip, usize)> {
        let count = item.audio_stream_count();
        if count <= 1 { return vec![(sound, self.audio_tracks_for_streams(1, first, free_over)[0])]; }
        if layout == AudioStreamLayout::Merged {
            let mut one = sound;
            one.audio_stream = Some(Clip::ALL_AUDIO_STREAMS);
            return vec![(one, self.audio_tracks_for_streams(1, first, free_over)[0])];
        }
        let ts = self.audio_tracks_for_streams(count, first, free_over);
        ts.into_iter().enumerate().map(|(i, t)| {
            let mut clip = sound.clone();
            if i > 0 { clip.id = Id::new(); clip.renew_effect_ids(); }
            clip.audio_stream = if i == 0 { None } else { Some(i as i64) };
            (clip, t)
        }).collect()
    }

    /// Plays another stream of the clip's media (`Clip::ALL_AUDIO_STREAMS` for all of them, None for the first).
    /// `NoSound` for a clip without sound, `OutOfRange` for a stream the media doesn't have.
    pub fn set_audio_stream(&mut self, clip_id: Id, stream: Option<i64>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let clip = &self.tracks[t].clips[c];
        let item = self.media_item(clip.media_id).filter(|_| self.has_sound(clip)).ok_or(EditError::NoSound)?;
        if let Some(s) = stream {
            if s != Clip::ALL_AUDIO_STREAMS && !(0..item.audio_stream_count()).contains(&s) { return Err(EditError::OutOfRange); }
        }
        self.tracks[t].clips[c].audio_stream = if stream == Some(0) { None } else { stream };
        Ok(())
    }

    /// The sound clips of a clip's link group that play its media (on audio tracks), the clip's own first when it is
    /// one; just the clip when it isn't linked and has sound.
    fn stream_siblings(&self, clip_id: Id) -> EditResult<Vec<At>> {
        let group = self.unlocked_group(clip_id)?;
        let clip = &self.tracks[group[0].0].clips[group[0].1];
        let sounds: Vec<At> = group.iter().copied()
            .filter(|&(t, c)| self.tracks[t].kind == TrackKind::Audio && self.tracks[t].clips[c].media_id == clip.media_id).collect();
        Ok(if sounds.is_empty() { if self.has_sound(clip) { vec![group[0]] } else { vec![] } } else { sounds })
    }

    /// Puts the sound of a clip's media into one clip that plays every stream: the sound clip on the highest audio
    /// track stays and plays them all, the others go. Gives the sound clip that stays.
    pub fn merge_audio_streams(&mut self, clip_id: Id) -> EditResult<Clip> {
        let mut sounds = self.stream_siblings(clip_id)?;
        sounds.sort_by_key(|a| a.0);
        let keep = *sounds.first().ok_or(EditError::NoSound)?;
        let keep_id = self.tracks[keep.0].clips[keep.1].id;
        let gone: HashSet<Id> = sounds[1..].iter().map(|a| self.tracks[a.0].clips[a.1].id).collect();
        self.transact(|p| {
            for t in p.tracks.iter_mut() { t.clips.retain(|c| !gone.contains(&c.id)); }
            let (t, c) = p.located(keep_id)?;
            if p.media_item(p.tracks[t].clips[c].media_id).is_some_and(|m| m.audio_stream_count() > 1) {
                p.tracks[t].clips[c].audio_stream = Some(Clip::ALL_AUDIO_STREAMS);
            }
            p.repair_links();
            Ok(p.tracks[t].clips[c].clone())
        })
    }

    /// Every stream of the clip's media as a sound clip of its own, linked with the clip, each on an audio track free
    /// there below the clip's sound. Streams already played by a sound clip of the group aren't added twice. Gives the
    /// sound clips, in stream order. `NoSound` without sound, `OutOfRange` when the media has one stream only.
    pub fn separate_audio_streams(&mut self, clip_id: Id) -> EditResult<Vec<Clip>> {
        let group = self.unlocked_group(clip_id)?;
        let main = self.tracks[group[0].0].clips[group[0].1].clone();
        let item = self.media_item(main.media_id).filter(|_| self.has_sound(&main)).cloned().ok_or(EditError::NoSound)?;
        let count = item.audio_stream_count();
        if count <= 1 { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            // The sound clip to copy: one of the group's on an audio track, else a picture playing its own sound.
            let sounds = p.stream_siblings(clip_id)?;
            let base = sounds.first().map(|&(t, c)| p.tracks[t].clips[c].clone()).ok_or(EditError::NoSound)?;
            let base_on_video = p.tracks[sounds[0].0].kind == TrackKind::Video;
            let mut link = base.link_id;
            if link.is_none() {
                link = Some(Id::new());
                for &(t, c) in &sounds { p.tracks[t].clips[c].link_id = link; }
            }
            let mut taken = HashSet::new();
            if !base_on_video {
                for &(t, c) in &sounds {
                    let s = &mut p.tracks[t].clips[c];
                    if s.plays_all_audio_streams() { s.audio_stream = None; taken.insert(0); } else { taken.insert(s.audio_stream_index()); }
                }
            }
            let missing: Vec<i64> = (0..count).filter(|s| !taken.contains(s)).collect();
            let placed = if base_on_video {
                // A picture playing its own sound: it goes silent and its sound becomes clips (every stream).
                let (t, c) = sounds[0];
                p.tracks[t].clips[c].muted = true;
                p.tracks[t].clips[c].audio_effects.clear();
                p.audio_tracks_for_streams(missing.len() as i64, None, Some(base.range()))
            } else {
                // Below the group's lowest sound clip (that track itself is taken).
                let below = sounds.iter().map(|a| a.0).max();
                p.audio_tracks_for_streams(missing.len() as i64 + 1, below, Some(base.range()))[1..].to_vec()
            };
            for (i, &stream) in missing.iter().enumerate() {
                let mut copy = base.clone();
                copy.id = Id::new();
                copy.renew_effect_ids();
                copy.link_id = link;
                copy.audio_stream = if stream == 0 { None } else { Some(stream) };
                copy.transition_in = None;
                copy.muted = false;
                // A sound clip: none of the picture's look, its volume keyframes kept.
                copy.reset_look();
                let t = placed[i];
                p.tracks[t].clips.push(copy);
                p.tracks[t].clips.sort_by_key(|c| c.start);
            }
            p.repair_links();
            let mut all: Vec<Clip> = p.linked_clips(base.id).into_iter()
                .filter(|c| c.media_id == base.media_id && p.locate(c.id).is_some_and(|(t, _)| p.tracks[t].kind == TrackKind::Audio))
                .cloned().collect();
            all.sort_by_key(|c| c.audio_stream_index());
            Ok(all)
        })
    }

    pub(crate) fn audio_stream_problems(clip: &Clip, item: &MediaItem) -> Vec<String> {
        let Some(stream) = clip.audio_stream else { return vec![] };
        if stream < Clip::ALL_AUDIO_STREAMS { return vec!["audio stream below -1".into()]; }
        if stream > 0 && item.audio_streams().is_some() && stream >= item.audio_stream_count() {
            return vec!["audio stream the media doesn't have".into()];
        }
        vec![]
    }
}
