//! What markers carry besides a time, a name and a colour, kept in the project file's unknown fields (which the
//! model and the iPad write back unchanged), so no new field is needed in the core:
//! - a range marker's length (`duration` on the marker, in flicks), drawn as a band on the ruler;
//! - clip markers: markers on a media file (`markers` on its media item), set in the Source monitor with M and shown
//!   on the file's clips wherever they are on the timeline, as Premiere's clip markers.

use editor_core::{Clip, MarkerColor, MediaItem, Time};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A range marker's length; zero for a marker at one moment.
pub fn duration_of(m: &editor_core::Marker) -> Time {
    m.extra.get("duration").and_then(Value::as_i64).map(Time).filter(|d| d.0 > 0).unwrap_or(Time::ZERO)
}

/// Sets (or, with zero, takes away) a marker's length.
pub fn set_duration(m: &mut editor_core::Marker, d: Time) {
    if d.0 > 0 { m.extra.insert("duration".into(), Value::from(d.0)); } else { m.extra.remove("duration"); }
}

/// What a marker is for (Premiere's marker types). Kept in the marker's unknown fields as `kind`, so the iPad keeps it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarkerKind { Comment, Chapter, FlashCue }

impl MarkerKind {
    pub const ALL: [MarkerKind; 3] = [MarkerKind::Comment, MarkerKind::Chapter, MarkerKind::FlashCue];
    pub fn title(self) -> &'static str { match self { MarkerKind::Comment => "Comment", MarkerKind::Chapter => "Chapter", MarkerKind::FlashCue => "Flash cue" } }
    pub fn key(self) -> &'static str { match self { MarkerKind::Comment => "comment", MarkerKind::Chapter => "chapter", MarkerKind::FlashCue => "flashCue" } }
}

pub fn kind_of(m: &editor_core::Marker) -> MarkerKind {
    let raw = m.extra.get("kind").and_then(Value::as_str);
    MarkerKind::ALL.into_iter().find(|k| Some(k.key()) == raw).unwrap_or(MarkerKind::Comment)
}

pub fn set_kind(m: &mut editor_core::Marker, kind: MarkerKind) {
    if kind == MarkerKind::Comment { m.extra.remove("kind"); } else { m.extra.insert("kind".into(), Value::from(kind.key())); }
}

/// One marker on a media file, at a time in the file.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ClipMarker {
    pub time: Time,
    #[serde(default)]
    pub name: String,
    #[serde(default = "red")]
    pub color: MarkerColor,
}

fn red() -> MarkerColor { MarkerColor::Red }

/// A media file's markers, in time order.
pub fn clip_markers(item: &MediaItem) -> Vec<ClipMarker> {
    let mut list: Vec<ClipMarker> = item.extra.get("markers").and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default();
    list.sort_by_key(|m| m.time);
    list
}

/// Adds a marker to a media file at `time` (in the file), or takes away the one already there. Gives true when
/// one was added.
pub fn toggle_clip_marker(item: &mut MediaItem, time: Time) -> bool {
    let mut list = clip_markers(item);
    let added = match list.iter().position(|m| m.time == time) {
        Some(i) => { list.remove(i); false }
        None => { list.push(ClipMarker { time, name: String::new(), color: MarkerColor::Red }); list.sort_by_key(|m| m.time); true }
    };
    if list.is_empty() { item.extra.remove("markers"); } else { item.extra.insert("markers".into(), serde_json::to_value(&list).unwrap_or_default()); }
    added
}

/// Where a file's markers fall on the timeline in one of its clips: those in the part of the file the clip plays.
pub fn markers_in_clip(item: &MediaItem, clip: &Clip) -> Vec<(Time, ClipMarker)> {
    let range = clip.source_range();
    clip_markers(item).into_iter().filter(|m| range.contains(m.time)).map(|m| (clip.timeline_time_at_source(m.time), m)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marker_kinds_round_trip_and_default_to_comment() {
        let mut p = editor_core::Project::new("t");
        let mut m = p.add_marker(Time::seconds(1.0), "a", MarkerColor::Red);
        assert_eq!(kind_of(&m), MarkerKind::Comment);
        set_kind(&mut m, MarkerKind::Chapter);
        assert_eq!(kind_of(&m), MarkerKind::Chapter);
        m.extra.insert("kind".into(), Value::from("somethingNew"));
        assert_eq!(kind_of(&m), MarkerKind::Comment);
        set_kind(&mut m, MarkerKind::Comment);
        assert!(m.extra.get("kind").is_none());
    }
    use editor_core::{MediaKind, PlaceMode, Project};

    #[test]
    fn a_range_marker_keeps_its_length_through_the_file() {
        let mut p = Project::new("t");
        let m = p.add_marker(Time::seconds(2.0), "Chorus", MarkerColor::Blue);
        assert_eq!(duration_of(&p.markers[0]), Time::ZERO);
        p.update_marker(m.id, |x| set_duration(x, Time::seconds(4.0)));
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(duration_of(&back.markers[0]), Time::seconds(4.0));
        p.update_marker(m.id, |x| set_duration(x, Time::ZERO));
        assert!(!p.markers[0].extra.contains_key("duration"));
    }

    #[test]
    fn clip_markers_follow_the_file_into_its_clips() {
        let s = Time::seconds;
        let mut p = Project::new("t");
        let item = MediaItem::new("v", MediaKind::Video, "v.mp4", s(10.0));
        p.media.push(item.clone());
        assert!(toggle_clip_marker(&mut p.media[0], s(3.0)));
        assert!(toggle_clip_marker(&mut p.media[0], s(8.0)));
        // A clip of the file's 2–6 s placed at 10 s: the 3 s marker is at 11 s, the 8 s one isn't in it.
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, s(10.0), PlaceMode::Overwrite, false).unwrap();
        let mut clip = clip;
        (clip.source_start, clip.duration) = (s(2.0), s(4.0));
        let on: Vec<Time> = markers_in_clip(&p.media[0], &clip).iter().map(|x| x.0).collect();
        assert_eq!(on, vec![s(11.0)]);
        // Kept in the file; pressing M again at the same time takes it away.
        let back = Project::decode(&p.encode()).unwrap();
        assert_eq!(clip_markers(&back.media[0]).len(), 2);
        assert!(!toggle_clip_marker(&mut p.media[0], s(3.0)));
        assert_eq!(clip_markers(&p.media[0]).len(), 1);
    }
}
