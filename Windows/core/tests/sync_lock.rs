//! Sync lock: a ripple edit on one track moves the later clips of sync-locked tracks too (as Premiere's), and
//! refuses when a clip on one of them is in the way. The same rules as Core/Tests/EditorCoreTests/SyncLockTests.swift.

use editor_core::*;

fn s(x: f64) -> Time { Time::seconds(x) }

/// V1: picture clips at 0 s and 2 s (2 s each, no sound). A1: music clips at 1 s (0.5 s long) and 5 s.
fn sample() -> (Project, Id, Id, Id) {
    let mut p = Project::new("Sync");
    let video = MediaItem::new("v", MediaKind::Video, "v.mp4", s(2.0));
    let music = MediaItem::new("m", MediaKind::Audio, "m.wav", s(0.5));
    p.media.push(video.clone());
    p.media.push(music.clone());
    let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
    for at in [0.0, 2.0] { p.insert(video.id, v1, s(at), PlaceMode::Overwrite, false).unwrap(); }
    for at in [1.0, 5.0] { p.insert(music.id, a1, s(at), PlaceMode::Overwrite, false).unwrap(); }
    let second = p.tracks[0].clips[1].id;
    (p, v1, a1, second)
}

fn starts(p: &Project, t: usize) -> Vec<Time> { p.tracks[t].clips.iter().map(|c| c.start).collect() }

#[test]
fn without_sync_lock_other_tracks_stay_where_they_are() {
    let (mut p, _, _, _) = sample();
    let first = p.tracks[0].clips[0].id;
    p.remove(first, true).unwrap();
    assert_eq!(starts(&p, 0), vec![s(0.0)]);
    assert_eq!(starts(&p, 1), vec![s(1.0), s(5.0)]);
}

#[test]
fn a_ripple_delete_moves_a_sync_locked_track_or_refuses_when_its_clip_is_in_the_way() {
    let (mut p, _, a1, second) = sample();
    p.tracks.iter_mut().find(|t| t.id == a1).unwrap().sync_locked = true;
    // Taking out 2–4 s: the music at 5 s comes back to 3 s; the one at 1 s is before it.
    p.remove(second, true).unwrap();
    assert_eq!(starts(&p, 1), vec![s(1.0), s(3.0)]);
    assert!(p.problems().is_empty());
    // Taking out 0–2 s would push the music at 3 s back into the one at 1 s (which is inside the cut): refused,
    // and nothing changes.
    let (mut q, _, a1, _) = sample();
    q.tracks.iter_mut().find(|t| t.id == a1).unwrap().sync_locked = true;
    let before = q.clone();
    let first = q.tracks[0].clips[0].id;
    assert_eq!(q.remove(first, true), Err(EditError::SyncLockedClipInTheWay));
    assert_eq!(q, before);
}

#[test]
fn a_ripple_insert_makes_room_on_sync_locked_tracks() {
    let (mut p, v1, a1, _) = sample();
    p.tracks.iter_mut().find(|t| t.id == a1).unwrap().sync_locked = true;
    let video = p.media[0].id;
    // 2 s put in at 1.2 s: V1 is split there; on A1 the music at 1 s (1–1.5 s) spans the point and stays, the
    // one at 5 s moves to 7 s.
    p.insert(video, v1, s(1.2), PlaceMode::Ripple, false).unwrap();
    assert_eq!(starts(&p, 1), vec![s(1.0), s(7.0)]);
    assert!(p.problems().is_empty());
}

#[test]
fn a_locked_track_stays_put_even_when_sync_locked() {
    let (mut p, _, a1, second) = sample();
    let t = p.tracks.iter_mut().find(|t| t.id == a1).unwrap();
    t.sync_locked = true;
    t.locked = true;
    p.remove(second, true).unwrap();
    assert_eq!(starts(&p, 1), vec![s(1.0), s(5.0)]);
}

#[test]
fn close_gaps_and_ripple_trim_move_sync_locked_tracks() {
    let (mut p, v1, a1, second) = sample();
    p.tracks.iter_mut().find(|t| t.id == a1).unwrap().sync_locked = true;
    // Ripple trim the second clip's end back by 1 s: the music at 5 s moves to 4 s.
    p.ripple_trim_end(second, s(3.0)).unwrap();
    assert_eq!(starts(&p, 1), vec![s(1.0), s(4.0)]);
    // A 0–2 s gap on V1. Closing it would pull A1 back by 2 s, but the music at 1 s sits inside the gap's time
    // and doesn't move: that gap stays.
    let first = p.tracks[0].clips[0].id;
    p.remove(first, false).unwrap();
    assert_eq!(p.close_gaps(v1), Ok(0));
    assert_eq!(starts(&p, 0), vec![s(2.0)]);
}

#[test]
fn the_flag_is_written_only_when_on_and_read_back() {
    let (mut p, _, a1, _) = sample();
    let plain = serde_json::to_value(&p.tracks[1]).unwrap();
    assert!(plain.get("syncLocked").is_none(), "a project that never uses it saves as before");
    p.tracks.iter_mut().find(|t| t.id == a1).unwrap().sync_locked = true;
    assert_eq!(serde_json::to_value(&p.tracks[1]).unwrap()["syncLocked"], serde_json::json!(true));
    let back = Project::decode(&p.encode()).unwrap();
    assert!(back.tracks[1].sync_locked && !back.tracks[0].sync_locked);
}
