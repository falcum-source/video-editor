//! Files with several sound tracks (AudioStreams.swift): placing them, choosing a stream, merging and separating.

use editor_core::audio_streams::{AudioStreamLayout, MediaAudioStream, ALL_AUDIO_STREAMS};
use editor_core::edits::{EditError, PlaceMode};
use editor_core::{MediaItem, MediaKind, Project, Time, TrackKind};

fn project(streams: usize) -> (Project, editor_core::Id) {
    let mut p = Project::new("Streams");
    let mut item = MediaItem::new("game.mp4", MediaKind::Video, "game.mp4", Time::seconds(10.0));
    item.has_audio = true;
    item.set_audio_streams(Some((0..streams as i64).map(|i| MediaAudioStream { channels: if i == 1 { 1 } else { 2 },
        name: [Some("Game".to_string()), Some("Mic".into()), None][i as usize % 3].clone(), ..MediaAudioStream::new(i) }).collect()));
    let id = item.id;
    p.media.push(item);
    (p, id)
}

fn video_track(p: &Project) -> editor_core::Id { p.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id }
fn sound_clips(p: &Project) -> Vec<(usize, Option<i64>)> {
    p.tracks.iter().enumerate().filter(|(_, t)| t.kind == TrackKind::Audio)
        .flat_map(|(i, t)| t.clips.iter().map(move |c| (i, c.audio_stream))).collect()
}

#[test]
fn a_video_with_three_streams_gets_three_linked_sound_clips() {
    let (mut p, media) = project(3);
    let track = video_track(&p);
    let picture = p.insert(media, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    let sounds = sound_clips(&p);
    assert_eq!(sounds.iter().map(|s| s.1).collect::<Vec<_>>(), vec![None, Some(1), Some(2)]);
    // Each on a track of its own, all linked with the picture.
    assert_eq!(sounds.iter().map(|s| s.0).collect::<std::collections::HashSet<_>>().len(), 3);
    assert_eq!(p.linked_clips(picture.id).len(), 4);
    assert!(p.problems().is_empty(), "{:?}", p.problems());

    // Merged back into one clip playing them all; then separated again.
    let kept = p.merge_audio_streams(picture.id).unwrap();
    assert_eq!(kept.audio_stream, Some(ALL_AUDIO_STREAMS));
    assert_eq!(sound_clips(&p).len(), 1);
    let parts = p.separate_audio_streams(picture.id).unwrap();
    assert_eq!(parts.iter().map(|c| c.audio_stream_index()).collect::<Vec<_>>(), vec![0, 1, 2]);
    assert!(p.problems().is_empty(), "{:?}", p.problems());
}

#[test]
fn merged_layout_and_choosing_a_stream() {
    let (mut p, media) = project(2);
    let track = video_track(&p);
    let picture = p.insert_streams(media, track, Time::ZERO, PlaceMode::NearestFree, true, Some(AudioStreamLayout::Merged)).unwrap();
    assert_eq!(sound_clips(&p).iter().map(|s| s.1).collect::<Vec<_>>(), vec![Some(ALL_AUDIO_STREAMS)]);
    let sound = p.linked_clips(picture.id).into_iter().find(|c| c.id != picture.id).unwrap().id;
    p.set_audio_stream(sound, Some(1)).unwrap();
    assert_eq!(p.clip(sound).unwrap().audio_stream, Some(1));
    p.set_audio_stream(sound, Some(0)).unwrap();
    assert_eq!(p.clip(sound).unwrap().audio_stream, None);
    assert_eq!(p.set_audio_stream(sound, Some(2)), Err(EditError::OutOfRange));
    // One stream only: nothing to separate.
    let (mut q, one) = project(1);
    let t = video_track(&q);
    let c = q.insert(one, t, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    assert_eq!(q.separate_audio_streams(c.id).err(), Some(EditError::OutOfRange));
}

#[test]
fn voice_streams_and_labels() {
    let (p, media) = project(3);
    let item = p.media_item(media).unwrap();
    assert_eq!(item.audio_stream_count(), 3);
    assert_eq!(item.likely_voice_streams(), vec![1]);
    assert_eq!(item.audio_stream(1).unwrap().label(), "Track 2 · Mic · mono");
    // Saved and read back with the project.
    let back: Project = serde_json::from_str(&serde_json::to_string(&p).unwrap()).unwrap();
    assert_eq!(back.media_item(media).unwrap().audio_streams(), item.audio_streams());
}
