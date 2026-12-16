//! Files with several sound tracks ("audio streams"), as game recordings often have (AudioStreams.swift): OBS can
//! put the game, the microphone and voice chat on tracks of their own.
//!
//! - Import notes every sound track of a file on its media item (`audioStreams`, kept in its `extra` as the iPad
//!   writes it). Items without the list count as one stream.
//! - A clip plays one stream (`audioStream`, absent = the first) or all of them mixed (`ALL_AUDIO_STREAMS`).
//! - Placing a video with N streams gives N linked sound clips on N audio tracks (`AudioStreamLayout::Separate`) or
//!   one sound clip that plays them all (`Merged`): the project's `audio_stream_layout`.
//! - `set_audio_stream`, `merge_audio_streams` and `separate_audio_streams` change it later.

use crate::edits::{At, EditError, EditResult};
use crate::keyframes::ClipKeyframes;
use crate::model::{Clip, ClipTransform, Id, MediaItem, MediaKind, Project, TrackKind};
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `audioStream` for a clip that plays every stream of its media mixed together.
pub const ALL_AUDIO_STREAMS: i64 = -1;

/// One sound track of a media file.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaAudioStream {
    /// Its place among the file's sound tracks (0 = the first).
    pub index: i64,
    /// The file's own id for the track (0 when unknown).
    #[serde(rename = "trackID", default)]
    pub track_id: i64,
    /// 1 mono, 2 stereo, … (0 when unknown).
    #[serde(default)]
    pub channels: i64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub language: Option<String>,
    #[serde(default)]
    pub duration: Time,
    /// False for a track the file marks as switched off; still playable here.
    #[serde(default = "yes")]
    pub enabled: bool,
}

fn yes() -> bool { true }

impl MediaAudioStream {
    pub fn new(index: i64) -> MediaAudioStream {
        MediaAudioStream { index, track_id: 0, channels: 0, name: None, language: None, duration: Time::ZERO, enabled: true }
    }

    /// Words in a track's name that mean someone talking on it.
    pub const VOICE_WORDS: [&'static str; 15] = ["mic", "voice", "vocal", "chat", "discord", "commentary", "narrat", "speech",
        "dialog", "talk", "party", "comms", "teamspeak", "headset", "microphone"];

    /// Whether its name says it is someone talking (a microphone, voice chat, commentary).
    pub fn named_like_voice(&self) -> bool {
        let Some(name) = self.name.as_ref().map(|n| n.to_lowercase()).filter(|n| !n.is_empty()) else { return false };
        Self::VOICE_WORDS.iter().any(|w| name.contains(w))
    }

    /// For a stream list: "Track 2 · Mic · mono".
    pub fn label(&self) -> String {
        let mut parts = vec![format!("Track {}", self.index + 1)];
        if let Some(name) = self.name.as_ref().filter(|n| !n.trim().is_empty()) { parts.push(name.clone()); }
        match self.channels {
            1 => parts.push("mono".into()),
            2 => parts.push("stereo".into()),
            n if n > 2 => parts.push(format!("{n} channels")),
            _ => {}
        }
        parts.join(" · ")
    }
}

/// How a file with several sound tracks is placed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AudioStreamLayout {
    /// One linked sound clip per stream, each on an audio track of its own.
    #[default]
    Separate,
    /// One sound clip that plays every stream mixed together.
    Merged,
}

impl AudioStreamLayout {
    pub const ALL: [AudioStreamLayout; 2] = [AudioStreamLayout::Separate, AudioStreamLayout::Merged];
    pub fn is_separate(&self) -> bool { *self == AudioStreamLayout::Separate }
    pub fn title(self) -> &'static str {
        match self {
            AudioStreamLayout::Separate => "Each audio track on its own",
            AudioStreamLayout::Merged => "All audio tracks in one clip",
        }
    }
}

impl MediaItem {
    /// The sound streams noted at import (None for items from before streams were noted).
    pub fn audio_streams(&self) -> Option<Vec<MediaAudioStream>> {
        serde_json::from_value(self.extra.get("audioStreams")?.clone()).ok()
    }

    pub fn set_audio_streams(&mut self, streams: Option<Vec<MediaAudioStream>>) {
        match streams {
            Some(s) => { self.extra.insert("audioStreams".into(), serde_json::to_value(s).unwrap_or(Value::Null)); }
            None => { self.extra.remove("audioStreams"); }
        }
    }

    /// How many sound streams it has: those noted at import, else one if it has sound.
    pub fn audio_stream_count(&self) -> usize {
        if !matches!(self.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence) { return 0; }
        if let Some(n) = self.extra.get("audioStreams").and_then(Value::as_array).map(Vec::len).filter(|n| *n > 0) { return n; }
        usize::from(self.has_audio || self.kind == MediaKind::Audio)
    }

    /// A stream by its index, if noted.
    pub fn audio_stream(&self, index: i64) -> Option<MediaAudioStream> {
        self.audio_streams()?.into_iter().find(|s| s.index == index)
    }

    /// The streams most likely someone talking: those named like a microphone or voice chat; else, in a file that
    /// mixes stereo with mono tracks, the mono ones. Empty when nothing stands out.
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
    /// The stream it plays: None for the first, `ALL_AUDIO_STREAMS` for all of them mixed.
    pub fn audio_stream(&self) -> Option<i64> { self.audio_stream }

    pub fn set_audio_stream_value(&mut self, stream: Option<i64>) { self.audio_stream = stream; }

    pub fn plays_all_audio_streams(&self) -> bool { self.audio_stream() == Some(ALL_AUDIO_STREAMS) }

    /// The one stream it plays (0 when it plays them all).
    pub fn audio_stream_index(&self) -> i64 { self.audio_stream().unwrap_or(0).max(0) }

    /// The streams it plays of media with `count` of them.
    pub fn audio_streams_of(&self, count: usize) -> Vec<i64> {
        if count == 0 { return vec![]; }
        if self.plays_all_audio_streams() { return (0..count as i64).collect(); }
        if (self.audio_stream_index() as usize) < count { vec![self.audio_stream_index()] } else { vec![] }
    }
}

impl Project {
    /// The streams a clip's sound plays (none for a clip without sound).
    pub fn audio_streams_of(&self, clip: &Clip) -> Vec<i64> {
        self.media_item(clip.media_id).map_or(vec![], |item| clip.audio_streams_of(item.audio_stream_count()))
    }

    /// Audio tracks for the sound clips of `count` streams placed together: `first` (or the first unlocked track
    /// free over `range`) for the first stream, then the next such ones below it, adding tracks at the bottom.
    pub(crate) fn audio_tracks_for_streams(&mut self, count: usize, first: Option<usize>, range: Option<TimeRange>) -> Vec<usize> {
        let usable = |p: &Project, t: usize| {
            p.tracks[t].kind == TrackKind::Audio && !p.tracks[t].locked
                && !range.is_some_and(|r| p.tracks[t].clips.iter().any(|c| c.range().overlaps(&r)))
        };
        let mut out = vec![];
        let mut cursor = 0;
        if let Some(f) = first { out.push(f); cursor = f + 1; }
        while out.len() < count.max(1) {
            if let Some(t) = (cursor..self.tracks.len()).find(|&t| usable(self, t) && !out.contains(&t)) {
                out.push(t);
                cursor = t + 1;
            } else {
                let id = self.add_track(TrackKind::Audio);
                let t = self.tracks.iter().position(|x| x.id == id).unwrap_or(self.tracks.len() - 1);
                out.push(t);
                cursor = t + 1;
            }
        }
        out
    }

    /// The sound clips for placing a media item's sound from `sound`: one per stream with `Separate`, or one
    /// playing every stream with `Merged`. A file with one stream gives `sound` as it is.
    pub(crate) fn stream_sound_clips(&mut self, sound: Clip, item: &MediaItem, layout: AudioStreamLayout, first: Option<usize>,
                                     range: Option<TimeRange>) -> Vec<(Clip, usize)> {
        let count = item.audio_stream_count();
        if count <= 1 { return vec![(sound, self.audio_tracks_for_streams(1, first, range)[0])]; }
        if layout == AudioStreamLayout::Merged {
            let mut one = sound;
            one.set_audio_stream_value(Some(ALL_AUDIO_STREAMS));
            return vec![(one, self.audio_tracks_for_streams(1, first, range)[0])];
        }
        let ts = self.audio_tracks_for_streams(count, first, range);
        ts.into_iter().enumerate().map(|(i, t)| {
            let mut clip = sound.clone();
            if i > 0 {
                clip.id = Id::new();
                clip.renew_effect_ids();
            }
            clip.set_audio_stream_value(if i == 0 { None } else { Some(i as i64) });
            (clip, t)
        }).collect()
    }

    /// Plays another stream of the clip's media (`ALL_AUDIO_STREAMS` for all, None for the first). `NoSound` for a
    /// clip without sound, `OutOfRange` for a stream the media doesn't have.
    pub fn set_audio_stream(&mut self, clip_id: Id, stream: Option<i64>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let clip = &self.tracks[t].clips[c];
        if !self.has_sound(clip) { return Err(EditError::NoSound); }
        let item = self.media_item(clip.media_id).ok_or(EditError::NoSound)?;
        if let Some(s) = stream {
            if s != ALL_AUDIO_STREAMS && !(0..item.audio_stream_count() as i64).contains(&s) { return Err(EditError::OutOfRange); }
        }
        self.tracks[t].clips[c].set_audio_stream_value(if stream == Some(0) { None } else { stream });
        Ok(())
    }

    /// The sound clips of a clip's link group that play its media (on audio tracks), the clip's own first when it
    /// is one; just the clip when it isn't linked and has sound.
    fn stream_siblings(&self, clip_id: Id) -> EditResult<Vec<At>> {
        let group = self.unlocked_group(clip_id)?;
        let clip = &self.tracks[group[0].0].clips[group[0].1];
        let sounds: Vec<At> = group.iter().copied()
            .filter(|&(t, c)| self.tracks[t].kind == TrackKind::Audio && self.tracks[t].clips[c].media_id == clip.media_id).collect();
        Ok(if sounds.is_empty() { if self.has_sound(clip) { vec![group[0]] } else { vec![] } } else { sounds })
    }

    /// Puts the sound of a clip's media into one clip that plays every stream: the sound clip on the highest audio
    /// track stays, the others go. Gives the sound clip that stays.
    pub fn merge_audio_streams(&mut self, clip_id: Id) -> EditResult<Clip> {
        let mut sounds = self.stream_siblings(clip_id)?;
        sounds.sort_by_key(|a| a.0);
        let keep = *sounds.first().ok_or(EditError::NoSound)?;
        let keep_id = self.tracks[keep.0].clips[keep.1].id;
        let gone: Vec<Id> = sounds[1..].iter().map(|&(t, c)| self.tracks[t].clips[c].id).collect();
        self.transact(|p| {
            for track in &mut p.tracks { track.clips.retain(|c| !gone.contains(&c.id)); }
            let (t, c) = p.located(keep_id)?;
            if p.media_item(p.tracks[t].clips[c].media_id).is_some_and(|i| i.audio_stream_count() > 1) {
                p.tracks[t].clips[c].set_audio_stream_value(Some(ALL_AUDIO_STREAMS));
            }
            p.repair_links();
            Ok(p.tracks[t].clips[c].clone())
        })
    }

    /// Every stream of the clip's media as a sound clip of its own, linked with the clip, each on an audio track
    /// free there below the clip's sound. Gives the sound clips in stream order. `NoSound` without sound,
    /// `OutOfRange` when the media has one stream only.
    pub fn separate_audio_streams(&mut self, clip_id: Id) -> EditResult<Vec<Clip>> {
        let group = self.unlocked_group(clip_id)?;
        let main = self.tracks[group[0].0].clips[group[0].1].clone();
        let item = self.media_item(main.media_id).cloned().ok_or(EditError::NoSound)?;
        if !self.has_sound(&main) { return Err(EditError::NoSound); }
        let count = item.audio_stream_count();
        if count <= 1 { return Err(EditError::OutOfRange); }
        self.transact(|p| {
            let sounds = p.stream_siblings(clip_id)?;
            let &(bt, bc) = sounds.first().ok_or(EditError::NoSound)?;
            let base = p.tracks[bt].clips[bc].clone();
            let base_on_video = p.tracks[bt].kind == TrackKind::Video;
            let link = match base.link_id {
                Some(l) => l,
                None => {
                    let l = Id::new();
                    for &(t, c) in &sounds { p.tracks[t].clips[c].link_id = Some(l); }
                    l
                }
            };
            let mut taken = std::collections::HashSet::new();
            if !base_on_video {
                for &(t, c) in &sounds {
                    let s = &mut p.tracks[t].clips[c];
                    if s.plays_all_audio_streams() {
                        s.set_audio_stream_value(None);
                        taken.insert(0);
                    } else {
                        taken.insert(s.audio_stream_index());
                    }
                }
            }
            let missing: Vec<i64> = (0..count as i64).filter(|s| !taken.contains(s)).collect();
            let placed: Vec<usize> = if base_on_video {
                let c = &mut p.tracks[bt].clips[bc];
                c.muted = true;
                c.audio_effects = vec![];
                p.audio_tracks_for_streams(missing.len(), None, Some(base.range()))
            } else {
                let below = sounds.iter().map(|a| a.0).max();
                p.audio_tracks_for_streams(missing.len() + 1, below, Some(base.range()))[1..].to_vec()
            };
            for (i, &stream) in missing.iter().enumerate() {
                let mut copy = base.clone();
                copy.id = Id::new();
                copy.renew_effect_ids();
                copy.link_id = Some(link);
                copy.set_audio_stream_value(if stream == 0 { None } else { Some(stream) });
                copy.transition_in = None;
                copy.opacity = 1.0;
                copy.transform = ClipTransform::default();
                copy.color = Clip::new(copy.media_id, Time::ZERO, Time::ZERO).color;
                copy.title = None;
                copy.effects = vec![];
                copy.masks = vec![];
                copy.blend_mode = Clip::new(copy.media_id, Time::ZERO, Time::ZERO).blend_mode;
                let volume = serde_json::from_value::<ClipKeyframes>(base.keyframes.clone()).unwrap_or_default().volume;
                copy.keyframes = serde_json::to_value(ClipKeyframes { volume, ..Default::default() }).unwrap_or(Value::Null);
                copy.muted = false;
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
        let Some(stream) = clip.audio_stream() else { return vec![] };
        if stream < ALL_AUDIO_STREAMS { return vec!["audio stream below -1".into()]; }
        if stream > 0 && item.extra.contains_key("audioStreams") && stream as usize >= item.audio_stream_count() {
            return vec!["audio stream the media doesn't have".into()];
        }
        vec![]
    }
}
