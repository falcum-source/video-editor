//! Switching clips off, naming and labelling them, as ClipAppearanceTests.swift.

mod analysis_support;

use analysis_support::{make_project, s};
use editor_core::clip_appearance::LONGEST_NAME;
use editor_core::*;

#[test]
fn disabling_acts_on_the_link_group_and_keeps_the_length() {
    let (mut p, video, _, image, v1, _) = make_project();
    let picture = p.insert(video, v1, s(2.0), PlaceMode::Overwrite, true).unwrap();
    let still = p.insert(image, v1, s(20.0), PlaceMode::Overwrite, false).unwrap();
    let before = p.duration();
    p.set_clip_enabled(picture.id, false).unwrap();
    assert_eq!(p.linked_clips(picture.id).len(), 2);
    assert!(p.linked_clips(picture.id).iter().all(|c| !c.enabled));
    assert!(p.clip(still.id).unwrap().enabled);
    assert_eq!(p.duration(), before);
    let played = p.flattened_for_playback();
    assert!(p.linked_clips(picture.id).iter().all(|c| played.clip(c.id).unwrap().muted));
    assert!(!p.clip(picture.id).unwrap().muted);
    assert!(p.problems().is_empty());
    p.set_clip_enabled(picture.id, true).unwrap();
    assert!(p.linked_clips(picture.id).iter().all(|c| c.enabled));
}

#[test]
fn name_and_label() {
    let (mut p, video, _, _, v1, _) = make_project();
    let a = p.insert(video, v1, s(0.0), PlaceMode::Overwrite, false).unwrap().id;
    p.rename_clip(a, Some("  Intro  ")).unwrap();
    assert_eq!(p.clip(a).unwrap().name.as_deref(), Some("Intro"));
    p.rename_clip(a, Some("  ")).unwrap();
    assert_eq!(p.clip(a).unwrap().name, None);
    p.rename_clip(a, Some(&"x".repeat(300))).unwrap();
    assert_eq!(p.clip(a).unwrap().name.as_ref().unwrap().chars().count(), LONGEST_NAME);
    p.set_clip_label(a, Some("teal")).unwrap();
    assert_eq!(p.clip(a).unwrap().label.as_deref(), Some("teal"));
    assert!(p.set_clip_label(a, Some("mauve")).is_err());
    p.set_clip_label(a, None).unwrap();
    assert_eq!(p.clip(a).unwrap().label, None);
}

#[test]
fn older_projects_open_switched_on_and_unknown_labels_drop() {
    let (mut p, video, _, _, v1, _) = make_project();
    let a = p.insert(video, v1, s(0.0), PlaceMode::Overwrite, false).unwrap().id;
    let mut json = serde_json::to_value(p.clip(a).unwrap()).unwrap();
    json.as_object_mut().unwrap().remove("enabled");
    json["label"] = serde_json::json!("mauve");
    let back: Clip = serde_json::from_value(json).unwrap();
    assert!(back.enabled && back.label.is_none() && back.name.is_none());
}

#[test]
fn a_disabled_clip_changes_the_render_units_and_drops_its_transitions() {
    let (mut p, video, _, image, v1, _) = make_project();
    let a = p.insert(image, v1, s(0.0), PlaceMode::Overwrite, false).unwrap();
    let b = p.insert(video, v1, a.end(), PlaceMode::Overwrite, false).unwrap();
    p.set_transition(b.id, Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)))).unwrap();
    let on = render_cache::video_segments(&p);
    assert!(on.iter().any(|seg| seg.layers.iter().any(|l| l.transition.is_some())));
    p.set_clip_enabled(a.id, false).unwrap();
    let off = render_cache::video_segments(&p);
    assert_ne!(on, off);
    assert!(off.iter().all(|seg| seg.layers.iter().all(|l| l.transition.is_none() && l.clip.id != a.id)));
    assert_eq!(off.last().unwrap().range.end(), p.duration());
}

#[test]
fn disabled_clips_do_not_feed_speech_or_nested_audio() {
    let (mut p, video, _, _, v1, _) = make_project();
    let first = p.insert(video, v1, s(0.0), PlaceMode::Overwrite, true).unwrap();
    let second = p.insert(video, v1, first.end(), PlaceMode::Overwrite, true).unwrap();
    assert_eq!(p.transcribed_clips(false).len(), 2);
    p.set_clip_enabled(first.id, false).unwrap();
    assert_eq!(p.transcribed_clips(false).len(), 1);
    p.set_clip_enabled(first.id, true).unwrap();
    let compound = p.nest(&[first.id, second.id], None).unwrap();
    let count = p.tracks.len();
    assert!(p.flattened_for_playback().tracks.len() > count);
    p.set_clip_enabled(compound, false).unwrap();
    assert_eq!(p.flattened_for_playback().tracks.len(), count);
    p.set_clip_enabled(compound, true).unwrap();
    assert!(p.flattened_for_playback().tracks.len() > count);
}
