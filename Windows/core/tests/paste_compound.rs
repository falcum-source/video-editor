//! Pasting a compound clip whose nested sequence is gone or has changed since it was copied (clipboard.rs); the
//! same as Swift's PasteCompoundTests.

use editor_core::*;
use std::collections::HashSet;

fn secs(s: f64) -> Time { Time::seconds(s) }

/// V1: a ten-second video with its sound on A1, nested: the project, the one before the nest, the compound clip,
/// its sequence's id and the ids of the two clips inside.
fn nested() -> (Project, Project, Id, Id, [Id; 2]) {
    let mut p = Project::new("Paste");
    let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
        duration: secs(10.0), width: 1920, height: 1080, frame_rate: Some(FrameRate::FPS30), has_audio: true, extra: Default::default() };
    p.media.push(item.clone());
    let v1 = p.tracks[0].id;
    let picture = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    let sound = p.linked_sound(&picture).unwrap().id;
    let before = p.clone();
    let compound = p.nest(&[picture.id], None).unwrap();
    let sequence = p.clip(compound).unwrap().media_id;
    (p, before, compound, sequence, [picture.id, sound])
}

#[test]
fn a_sequence_brought_back_after_its_nest_was_undone_gets_new_clip_ids() {
    let (p, before, compound, sequence, inner) = nested();
    let board = p.copy_clips(&[compound]).unwrap();
    let mut q = before;
    assert!(q.nested_sequence(sequence).is_none());
    q.paste(&board, secs(20.0), None, None, PlaceMode::Overwrite).unwrap();
    assert_eq!(q.problems(), Vec::<String>::new());
    let seq = q.nested_sequence(sequence).unwrap();
    let ids: Vec<Id> = seq.tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
    assert_eq!(ids.len(), 2);
    assert!(ids.iter().all(|id| !inner.contains(id)));
    assert!(inner.iter().all(|&id| q.clip(id).is_some()));
    let links: HashSet<Id> = seq.tracks.iter().flat_map(|t| t.clips.iter().filter_map(|c| c.link_id)).collect();
    assert_eq!(links.len(), 1);
    assert_ne!(links.iter().next().copied(), q.clip(inner[0]).unwrap().link_id);
}

#[test]
fn the_same_with_the_sequence_open() {
    let (p, before, compound, _, _) = nested();
    let board = p.copy_clips(&[compound]).unwrap();
    let mut q = before;
    let other = q.new_sequence("Other").unwrap();
    let mut view = q.focused(other).unwrap();
    view.paste(&board, Time::ZERO, None, None, PlaceMode::Overwrite).unwrap();
    q.absorb(view);
    assert_eq!(q.problems(), Vec::<String>::new());
}

#[test]
fn a_compound_clip_copied_before_its_sequence_got_shorter_lengthens_it() {
    let (mut p, _, compound, sequence, inner) = nested();
    let board = p.copy_clips(&[compound]).unwrap();
    p.remove_clips(&[compound], false).unwrap();
    let mut view = p.focused(sequence).unwrap();
    view.trim_end(inner[0], secs(4.0), false).unwrap();
    p.absorb(view);
    assert_eq!(p.media_item(sequence).unwrap().duration, secs(4.0));
    p.paste(&board, secs(20.0), None, None, PlaceMode::Overwrite).unwrap();
    assert_eq!(p.problems(), Vec::<String>::new());
    assert_eq!(p.media_item(sequence).unwrap().duration, secs(10.0));
    assert_eq!(p.nested_sequence(sequence).unwrap().duration(), secs(4.0));
}
