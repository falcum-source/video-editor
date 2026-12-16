//! A remix put on the timeline (MusicRemix.swift's `applyMusicRemix`): pieces grouped, joined with crossfades.

use editor_core::music_remix::{MusicRemixCrossfade, MusicRemixError, MusicRemixPlan, MusicRemixSegment, MusicRemixTarget};
use editor_core::{MediaItem, MediaKind, PlaceMode, Project, Time, TimeRange, TrackKind};

fn s(x: f64) -> Time { Time::seconds(x) }

#[test]
fn a_remix_replaces_the_music_with_grouped_pieces() {
    let mut p = Project::new("Remix");
    let song = MediaItem::new("song.m4a", MediaKind::Audio, "song.m4a", s(60.0));
    let id = song.id;
    p.media.push(song);
    let track = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
    let clip = p.insert(id, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    let plan = MusicRemixPlan {
        media_id: Some(id), jumps: vec![], target: s(30.0), duration: s(30.0), beat: s(0.5), within_tolerance: true,
        segments: vec![MusicRemixSegment { source_start: s(0.0), source_end: s(12.0) }, MusicRemixSegment { source_start: s(42.0), source_end: s(60.0) }],
        song_range: TimeRange::new(Time::ZERO, s(60.0)),
    };
    assert_eq!(p.music_remix_range(clip.id, MusicRemixTarget::Duration(s(30.0))).unwrap().duration, s(30.0));
    let pieces = p.apply_music_remix(&plan, clip.id, None, MusicRemixCrossfade::Short).unwrap();
    assert_eq!(pieces.len(), 2);
    let (a, b) = (p.clip(pieces[0]).unwrap().clone(), p.clip(pieces[1]).unwrap().clone());
    assert_eq!((a.start, a.end(), b.start, b.source_start), (Time::ZERO, s(12.0), s(12.0), s(42.0)));
    assert!(a.group_id.is_some() && a.group_id == b.group_id);
    assert!(b.transition_in.is_some());
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    // A piece of the remix brings the whole remix along next time.
    let source = p.music_remix_source(pieces[1]).unwrap();
    assert!(source.is_remix && source.clip_ids == pieces);
    // No marks: nothing to fit to.
    assert_eq!(p.music_remix_range(pieces[0], MusicRemixTarget::Marks), Err(MusicRemixError::NoTarget));
}
