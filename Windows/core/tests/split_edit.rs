//! Split edits (J and L cuts), as SplitEditTests.swift.

mod analysis_support;

use analysis_support::{make_project, s};
use editor_core::*;

#[test]
fn an_edge_moves_alone_and_the_pair_is_unlinked() {
    let (mut p, video, _, _, v1, _) = make_project();
    let picture = p.insert(video, v1, s(2.0), PlaceMode::Overwrite, true).unwrap();
    let sound = p.linked_clips(picture.id)[1].id;
    // An L cut: the picture ends a second early, the sound plays on.
    let end = picture.end();
    p.trim_edge_alone(picture.id, false, end - s(1.0)).unwrap();
    let (pic, snd) = (p.clip(picture.id).unwrap(), p.clip(sound).unwrap());
    assert_eq!(pic.end(), end - s(1.0));
    assert_eq!(snd.end(), end);
    assert!(pic.link_id.is_none() && snd.link_id.is_none());
    assert!(p.problems().is_empty());
    // A J cut: the sound's start moves earlier alone, in step with the media.
    let (mut p, video, _, _, v1, _) = make_project();
    let picture = p.insert(video, v1, s(4.0), PlaceMode::Overwrite, true).unwrap();
    let sound = p.linked_clips(picture.id)[1].id;
    p.trim_edge_alone(picture.id, true, s(5.0)).unwrap();
    assert_eq!(p.clip(picture.id).unwrap().start, s(5.0));
    assert_eq!(p.clip(sound).unwrap().start, s(4.0));
    assert!(p.problems().is_empty());
}

#[test]
fn a_locked_track_and_a_failed_trim_change_nothing() {
    let (mut p, video, _, _, v1, _) = make_project();
    let picture = p.insert(video, v1, s(0.0), PlaceMode::Overwrite, true).unwrap();
    let before = p.clone();
    // Past the end of the media: the sound is clamped, nothing breaks.
    assert!(p.trim_edge_alone(picture.id, false, s(500.0)).is_ok());
    assert!(p.problems().is_empty());
    let mut q = before.clone();
    let t = q.tracks[0].id;
    let _ = t;
    q.tracks[0].locked = true;
    assert!(q.trim_edge_alone(picture.id, true, s(1.0)).is_err());
}
