//! Putting new media on the timeline, as the iPad app's EditorModel does it (addToTimeline, place).

use crate::model::*;
use crate::time::Time;
use crate::PlaceMode;

impl Project {
    /// The first track of the kind a media file goes on that isn't locked.
    pub fn track_for(&self, kind: MediaKind) -> Option<Id> {
        let want = Project::track_kind_for(kind);
        self.tracks.iter().find(|t| t.kind == want && !t.locked).map(|t| t.id)
    }

    /// New media onto the timeline: the first as near to `playhead` as there is room, each next one after the one
    /// before it on its track. An empty project takes the first video's frame rate and size first. Gives the media
    /// that couldn't go on (every track of its kind locked).
    pub fn place_all(&mut self, items: &[MediaItem], playhead: Time) -> Vec<Id> {
        if let Some(first) = items.iter().find(|i| i.kind == MediaKind::Video) {
            if self.track_for(MediaKind::Video).is_some() { self.match_first_video(first); }
        }
        let mut ends: std::collections::HashMap<Id, Time> = Default::default();
        let mut left_out = vec![];
        for item in items {
            let Some(track_id) = self.track_for(item.kind) else { left_out.push(item.id); continue };
            let mut start = playhead;
            if let (Some(&end), Some(track)) = (ends.get(&track_id), self.track(track_id)) {
                let rate = self.settings.frame_rate;
                let length = if item.kind == MediaKind::Image || item.kind == MediaKind::Title { Project::STILL_DURATION } else { item.duration };
                start = free_start(track, end, rate.frame().max(rate.floor(length)));
            }
            if let Ok(clip) = self.insert(item.id, track_id, start, PlaceMode::NearestFree, true) {
                let placed: Vec<(Id, Time)> = self.linked_clips(clip.id).iter().map(|c| (c.id, c.end())).collect();
                for (id, end) in placed {
                    if let Some((t, _)) = self.locate(id) { ends.insert(self.tracks[t].id, end); }
                }
            }
        }
        left_out
    }
}

/// The first place at or after `time` where a clip of this length fits on the track.
pub fn free_start(track: &Track, time: Time, length: Time) -> Time {
    let mut start = time;
    for clip in track.clips.iter().filter(|c| c.end() > time) {
        if clip.end() <= start { continue; }
        if clip.start - start >= length { break; }
        start = clip.end();
    }
    start
}
