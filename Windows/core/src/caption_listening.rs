//! What automatic captions listen to, as in Core/Sources/EditorCore/CaptionListening.swift. Game recordings often
//! hold the voice on a sound track of its own (a microphone or voice chat, audio_streams.rs), with the game's sound
//! on another, much louder; listening to the whole mix, the recogniser may hear the game and no words at all. So by
//! default captions listen to the voice streams of such files, and the rest of the timeline as it plays; the user
//! can also pick the tracks to listen to, or everything as it plays.

use crate::audio_streams::MediaAudioStream;
use crate::model::*;
use std::collections::{HashMap, HashSet};

/// Which sound automatic captions listen to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CaptionAudioChoice {
    /// The voice streams of files that have them, and everything else as the timeline plays it.
    Automatic,
    /// The timeline's sound exactly as it plays.
    Everything,
    /// Only these tracks (video tracks for the sound of videos playing their own), as they play, muted or not.
    Tracks(Vec<Id>),
}

/// A track with sound, for picking what captions listen to.
#[derive(Clone, Debug, PartialEq)]
pub struct CaptionAudioSource {
    pub track_id: Id,
    pub name: String,
    pub kind: TrackKind,
    /// It plays a voice stream, or its name says it is voice ("Mic", "Voice-over", "Dialogue").
    pub looks_like_voice: bool,
    /// What streams play on it, for showing ("Track 2 · Mic · mono"); empty for one-stream files.
    pub streams: Vec<String>,
}

impl Project {
    /// The clips whose own sound is heard: those on audio tracks, and videos playing their own.
    pub fn sounding_clips<'a>(&self, track: &'a Track) -> Vec<&'a Clip> {
        track.clips.iter().filter(|c| self.has_sound(c) && (track.kind == TrackKind::Audio || self.plays_own_sound(c))).collect()
    }

    /// The tracks with sound on them, in timeline order, for a "listen to" picker.
    pub fn caption_audio_sources(&self) -> Vec<CaptionAudioSource> {
        self.tracks.iter().filter_map(|track| {
            let clips = self.sounding_clips(track);
            if clips.is_empty() { return None; }
            let mut labels: Vec<String> = vec![];
            let lower = track.name.to_lowercase();
            let mut voice = MediaAudioStream::VOICE_WORDS.iter().any(|w| lower.contains(w));
            for clip in clips {
                let Some(item) = self.media_item(clip.media_id).filter(|i| i.audio_stream_count() > 1) else { continue };
                let plays = clip.audio_streams_of(item.audio_stream_count());
                let voices = item.likely_voice_streams();
                if plays.iter().any(|s| voices.contains(s)) { voice = true; }
                for s in plays {
                    let label = item.audio_stream(s).map_or_else(|| format!("Track {}", s + 1), |st| st.label());
                    if !labels.contains(&label) { labels.push(label); }
                }
            }
            Some(CaptionAudioSource { track_id: track.id, name: track.name.clone(), kind: track.kind, looks_like_voice: voice, streams: labels })
        }).collect()
    }

    /// Whether `Automatic` hears anything other than the timeline's mix (some file on it has voice streams).
    pub fn captions_prefer_voice_streams(&self) -> bool {
        self.tracks.iter().any(|t| self.sounding_clips(t).iter()
            .any(|c| self.media_item(c.media_id).is_some_and(|i| !i.likely_voice_streams().is_empty())))
    }

    /// The timeline as captions should hear it: a copy to build the sound from, never saved.
    pub fn caption_listening(&self, choice: &CaptionAudioChoice) -> Project {
        match choice {
            CaptionAudioChoice::Everything => self.clone(),
            CaptionAudioChoice::Tracks(ids) => {
                let mut p = self.clone();
                let wanted: HashSet<Id> = ids.iter().copied().collect();
                for track in p.tracks.iter_mut() {
                    track.solo = false;
                    track.muted = !wanted.contains(&track.id);
                    // Captions hear a chosen track even with its fader all the way down.
                    if wanted.contains(&track.id) && track.volume <= 0.0 { track.volume = 1.0; }
                }
                p
            }
            CaptionAudioChoice::Automatic => self.listening_to_voice_streams(),
        }
    }

    /// For each file with voice streams: its sound clips play only those (a clip playing another stream is
    /// silenced; one playing all of them, or the only one of its link group, plays the first voice stream, the
    /// others on extra tracks). Everything else as it plays.
    fn listening_to_voice_streams(&self) -> Project {
        let mut p = self.clone();
        // The sounding clips of each file with voice streams, per link group (a lone clip is its own group).
        let mut groups: HashMap<(Id, Id), Vec<(usize, usize)>> = HashMap::new();
        let mut order: Vec<(Id, Id)> = vec![];
        for (t, track) in self.tracks.iter().enumerate() {
            let sounding: HashSet<Id> = self.sounding_clips(track).iter().map(|c| c.id).collect();
            for (c, clip) in track.clips.iter().enumerate().filter(|(_, c)| sounding.contains(&c.id)) {
                let Some(item) = self.media_item(clip.media_id).filter(|i| !i.likely_voice_streams().is_empty()) else { continue };
                let key = (clip.link_id.unwrap_or(clip.id), item.id);
                if !groups.contains_key(&key) { order.push(key); }
                groups.entry(key).or_default().push((t, c));
            }
        }
        let mut extra: Vec<Track> = vec![];
        let add_extra = |extra: &mut Vec<Track>, p: &Project, clip: &Clip, stream: i64, like: usize| {
            let mut copy = clip.clone();
            copy.id = Id::new();
            copy.link_id = None;
            copy.group_id = None;
            copy.transition_in = None;
            copy.muted = false;
            copy.audio_stream = if stream == 0 { None } else { Some(stream) };
            let mut track = Track::new(TrackKind::Audio, format!("Voice {}", extra.len() + 1));
            track.clips = vec![copy];
            let like = &p.tracks[like];
            track.muted = like.muted;
            track.volume = like.volume;
            track.pan = like.pan;
            track.solo = like.solo;
            extra.push(track);
        };
        for key in order {
            let members = &groups[&key];
            let (ft, fc) = members[0];
            let Some(item) = self.media_item(p.tracks[ft].clips[fc].media_id).cloned() else { continue };
            let (voice, count) = (item.likely_voice_streams(), item.audio_stream_count());
            let plays: Vec<Vec<i64>> = members.iter().map(|&(t, c)| p.tracks[t].clips[c].audio_streams_of(count)).collect();
            let voice_heard = plays.iter().flatten().any(|s| voice.contains(s));
            for (i, &(t, c)) in members.iter().enumerate() {
                let clip = p.tracks[t].clips[c].clone();
                if clip.plays_all_audio_streams() || (!voice_heard && i == 0) {
                    // Plays the voice streams instead (those no other clip of the group plays): the first here, the
                    // others on tracks of their own.
                    let others: HashSet<i64> = plays.iter().enumerate().filter(|(j, _)| *j != i).flat_map(|(_, s)| s.iter().copied()).collect();
                    let needed: Vec<i64> = voice.iter().copied().filter(|v| !others.contains(v)).collect();
                    let Some(&v) = needed.first() else { p.tracks[t].clips[c].muted = true; continue };
                    p.tracks[t].clips[c].audio_stream = if v == 0 { None } else { Some(v) };
                    for &more in &needed[1..] { add_extra(&mut extra, &p, &clip, more, t); }
                } else if !plays[i].iter().any(|s| voice.contains(s)) {
                    p.tracks[t].clips[c].muted = true;
                }
            }
        }
        p.tracks.extend(extra);
        p
    }
}
