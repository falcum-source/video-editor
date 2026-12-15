//! The keyframe graph's rules (keyframe_graph.rs, keyframe_graph_edits.rs): handles that keep the curve, the
//! interpolation menu, dragging handles, moving and pasting keyframes, and the motion path. The same edits are compared
//! with Swift's at random by agrees_with_swift.rs.

use editor_core::keyframe_graph::*;
use editor_core::keyframe_graph_edits::KeyframedProperty;
use editor_core::*;

fn secs(s: f64) -> Time { Time::seconds(s) }

fn one_clip(rate: FrameRate) -> (Project, Id) {
    let mut p = Project::new("Graph");
    p.settings.frame_rate = rate;
    let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
        duration: secs(10.0), width: 1920, height: 1080, frame_rate: Some(rate), has_audio: false, extra: Default::default() };
    p.media.push(item.clone());
    let v1 = p.tracks[0].id;
    let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
    (p, clip.id)
}

fn x() -> KeyframedProperty { KeyframedProperty::Clip { property: ClipProperty::X } }

#[test]
fn handles_made_from_easing_keep_the_curve() {
    let keys = vec![Keyframe::new(Time::ZERO, 0.0, Easing::EaseIn), Keyframe::new(secs(2.0), 1.0, Easing::EaseOut),
                    Keyframe::new(secs(3.0), -1.0, Easing::Hold), Keyframe::new(secs(4.0), 0.5, Easing::Linear)];
    let with = keys.with_handles();
    assert!(with.iter().all(|k| k.temporal.is_some()));
    for i in 0..=80 {
        let t = secs(i as f64 * 0.05);
        let (a, b) = (keyframes::keyframe_value(&keys, t, 0.0), keyframes::keyframe_value(&with, t, 0.0));
        assert!((a - b).abs() < 1e-9, "at {i}: {a} vs {b}");
    }
}

#[test]
fn the_interpolation_menu_and_dragged_handles() {
    let (mut p, clip) = one_clip(FrameRate::NTSC30);
    for (t, v) in [(1.0, 0.0), (2.0, 1.0), (3.0, 0.0)] { p.set_keyframe(ClipProperty::X, clip, secs(t), v, Easing::Linear).unwrap(); }
    let at = |p: &Project| p.keyframe_times_of(&x(), clip).unwrap();
    let times = at(&p);
    p.set_keyframe_interpolation(KeyframeInterpolation::EasyEase, &x(), clip, &times[1..2]).unwrap();
    let keys = p.clip(clip).unwrap().keys_of(ClipProperty::X);
    let t = keys[1].temporal.unwrap();
    assert_eq!((t.interpolation(), t.in_handle.speed, t.out_handle.speed), (Some(KeyframeInterpolation::EasyEase), 0.0, 0.0));
    // Written for versions without handles too: the easings follow them.
    assert_ne!(keys[0].easing, Easing::Linear);
    // Dragging the outgoing handle of a continuous keyframe turns the other one with it.
    p.set_keyframe_handle_to(&x(), clip, times[1], KeyframeHandleSide::Outgoing, secs(2.5), 1.5, false).unwrap();
    let t = p.clip(clip).unwrap().keys_of(ClipProperty::X)[1].temporal.unwrap();
    assert_eq!(t.mode, HandleMode::Continuous);
    assert_eq!(t.in_handle.speed, t.out_handle.speed);
    assert!(t.out_handle.speed > 0.0 && (t.out_handle.influence - 0.5).abs() < 0.02);
    // Breaking them moves one alone.
    p.set_keyframe_handle(&x(), clip, times[1], KeyframeHandleSide::Incoming, -2.0, 0.25, true).unwrap();
    let t = p.clip(clip).unwrap().keys_of(ClipProperty::X)[1].temporal.unwrap();
    assert_eq!((t.mode, t.in_handle.speed), (HandleMode::Broken, -2.0));
    // The graph shows the keyframes and their handles.
    let range = TimeRange::new(Time::ZERO, secs(4.0));
    let graph = p.graph_samples(&x(), clip, range, 50).unwrap();
    assert_eq!(graph.keyframes.len(), 3);
    assert!(graph.keyframes[1].in_handle.is_some() && graph.keyframes[1].out_handle.is_some());
    assert!(graph.samples.len() >= 50);
    assert!(p.problems().is_empty(), "{:?}", p.problems());
}

#[test]
fn moving_and_pasting_keyframes() {
    let (mut p, clip) = one_clip(FrameRate::FPS25);
    for (t, v) in [(1.0, 0.0), (2.0, 1.0)] { p.set_keyframe(ClipProperty::X, clip, secs(t), v, Easing::Linear).unwrap(); }
    let times = p.keyframe_times_of(&x(), clip).unwrap();
    // Past the clip's end, or onto the other keyframe: refused, nothing changed.
    let before = p.clone();
    assert_eq!(p.move_keyframes(&x(), clip, &times[1..], secs(20.0), 0.0), Err(EditError::OutOfRange));
    assert_eq!(p.move_keyframes(&x(), clip, &times[..1], secs(1.0), 0.0), Err(EditError::OutOfRange));
    assert_eq!(p, before);
    let moved = p.move_keyframes(&x(), clip, &times[1..], secs(0.5), 0.25).unwrap();
    assert_eq!(moved, vec![FrameRate::FPS25.snap(secs(2.5))]);
    assert_eq!(p.clip(clip).unwrap().keys_of(ClipProperty::X)[1].value, 1.25);
    let board = p.copy_keyframes(&x(), clip, &[times[0], moved[0]]).unwrap();
    assert_eq!(board.keyframes[0].time, Time::ZERO);
    let pasted = p.paste_keyframes(&board, &KeyframedProperty::Clip { property: ClipProperty::Opacity }, clip, secs(5.0)).unwrap();
    assert_eq!(pasted.len(), 2);
    // Opacity keeps its range.
    assert_eq!(p.clip(clip).unwrap().keys_of(ClipProperty::Opacity)[1].value, 1.0);
    assert_eq!(p.paste_keyframes(&Default::default(), &x(), clip, Time::ZERO), Err(EditError::NothingToPaste));
}

#[test]
fn the_motion_path() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    for (t, vx, vy) in [(1.0, -0.4, 0.0), (2.0, 0.0, 0.3), (4.0, 0.4, 0.0)] {
        p.set_keyframe(ClipProperty::X, clip, secs(t), vx, Easing::Linear).unwrap();
        p.set_keyframe(ClipProperty::Y, clip, secs(t), vy, Easing::Linear).unwrap();
    }
    // Without a path the edits that need one are refused.
    assert_eq!(p.move_motion_path_point(clip, secs(2.0), PathPoint { x: 0.0, y: 0.0 }), Err(EditError::OutOfRange));
    p.set_motion_path(true, clip).unwrap();
    let k = p.clip(clip).unwrap().clip_keyframes();
    assert!(k.follows_motion_path());
    assert!(k.x.iter().all(|key| key.spatial.is_some()) && k.y.iter().all(|key| key.spatial.is_none()));
    // A smooth curve through the middle point: it passes it, and doesn't go straight.
    let c = p.clip(clip).unwrap().clone();
    assert!((c.value_of(ClipProperty::X, secs(2.0)) - 0.0).abs() < 1e-9);
    let distance = k.path_distance_keys().unwrap();
    assert!(distance.windows(2).all(|w| w[1].value > w[0].value));
    // Roving: the middle point gets a time in step with the distance.
    p.set_motion_path_roving(true, clip, None).unwrap();
    let k = p.clip(clip).unwrap().clip_keyframes();
    assert!(k.x[1].spatial.unwrap().roving && k.x[1].time != secs(2.0));
    let graph = p.motion_path_graph(clip, 100).unwrap();
    assert!(graph.constant_speed && graph.length > 0.0 && graph.curve.len() == 100);
    // A corner, then a tangent dragged on a continuous point turns the other one.
    p.set_spatial_interpolation(SpatialInterpolation::ContinuousBezier, clip, &[secs(1.0)]).unwrap();
    p.set_motion_path_tangent(clip, secs(1.0), KeyframeHandleSide::Outgoing, PathPoint { x: -0.2, y: 0.2 }, false).unwrap();
    let s = p.clip(clip).unwrap().clip_keyframes().x[0].spatial.unwrap();
    assert_eq!(s.interpolation, SpatialInterpolation::ContinuousBezier);
    assert!((s.in_x + s.out_x).abs() < 1e-9 || (s.in_x == 0.0 && s.in_y == 0.0));
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    // Off: X and Y on their own again, the tangents gone.
    p.set_motion_path(false, clip).unwrap();
    let k = p.clip(clip).unwrap().clip_keyframes();
    assert!(k.motion_path.is_none() && k.x.iter().all(|key| key.spatial.is_none() && key.temporal.is_none()));
    assert!(p.problems().is_empty());
}

#[test]
fn handles_are_written_as_swift_writes_them() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    for (t, v) in [(1.0, 0.0), (2.0, 1.0)] { p.set_keyframe(ClipProperty::X, clip, secs(t), v, Easing::Linear).unwrap(); }
    let times = p.keyframe_times_of(&x(), clip).unwrap();
    p.set_keyframe_interpolation(KeyframeInterpolation::AutoBezier, &x(), clip, &times).unwrap();
    let written = &p.clip(clip).unwrap().keyframes["x"][0]["temporal"];
    for key in ["incoming", "outgoing", "mode", "inHandle", "outHandle"] { assert!(written.get(key).is_some(), "{key}"); }
    assert_eq!(written["mode"], "auto");
    // A newer kind of side or mode opens as linear and broken, and a file without handles has none.
    let read: KeyframeTemporal = serde_json::from_value(serde_json::json!({"incoming": "elastic", "mode": "magnetic"})).unwrap();
    assert_eq!((read.incoming, read.mode), (TemporalSide::Linear, HandleMode::Broken));
    let plain: Keyframe = serde_json::from_value(serde_json::json!({"time": 0, "value": 1, "easing": "linear"})).unwrap();
    assert!(plain.temporal.is_none() && serde_json::to_value(plain).unwrap().get("temporal").is_none());
}
