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
