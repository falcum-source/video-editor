//! Premiere-style keyframe interpolation and motion paths (KeyframeGraph.swift).

use editor_core::keyframe_graph::{keyframe_slope, KeyframeHandles, KeyframeInterpolation, MotionPathSettings, SpatialInterpolation, TemporalSide};
use editor_core::keyframes::{keyframe_value, ClipKeyframes, Keyframe};
use editor_core::{Easing, Time};

fn s(x: f64) -> Time { Time::seconds(x) }

#[test]
fn handles_keep_the_curve_an_easing_made() {
    let keys = vec![Keyframe::new(s(0.0), 0.0, Easing::EaseInOut), Keyframe::new(s(2.0), 10.0, Easing::Linear)];
    let with = keys.with_handles();
    assert!(with.iter().all(|k| k.temporal.is_some()));
    for t in [0.25, 0.5, 1.0, 1.7] {
        assert!((keyframe_value(&keys, s(t), 0.0) - keyframe_value(&with, s(t), 0.0)).abs() < 1e-6, "{t}");
    }
}

#[test]
fn interpolation_menu() {
    let mut keys = vec![Keyframe::new(s(0.0), 0.0, Easing::Linear), Keyframe::new(s(1.0), 10.0, Easing::Linear),
                        Keyframe::new(s(2.0), 0.0, Easing::Linear)];
    keys.set_interpolation(KeyframeInterpolation::EasyEase, 1);
    keys.resolve_handles();
    assert_eq!(keys[1].temporal.unwrap().interpolation(), Some(KeyframeInterpolation::EasyEase));
    // Flat at the peak.
    assert!(keyframe_slope(&keys, s(1.0)).abs() < 1e-6);
    keys.set_interpolation(KeyframeInterpolation::Hold, 1);
    keys.resolve_handles();
    assert_eq!(keys[1].temporal.unwrap().outgoing, TemporalSide::Hold);
    assert_eq!(keyframe_value(&keys, s(1.5), 0.0), 10.0);
    // Auto Bézier at a peak: no overshoot.
    keys.set_interpolation(KeyframeInterpolation::AutoBezier, 1);
    keys.resolve_handles();
    assert!((0..=20).all(|i| keyframe_value(&keys, s(i as f64 / 10.0), 0.0) <= 10.0 + 1e-9));
    // Saved and read back the same.
    let back: Vec<Keyframe> = serde_json::from_value(serde_json::to_value(&keys).unwrap()).unwrap();
    assert_eq!(back, keys);
}

#[test]
fn a_motion_path_curves_through_its_points() {
    let mut k = ClipKeyframes { motion_path: Some(MotionPathSettings::default()), ..Default::default() };
    k.x = vec![Keyframe::new(s(0.0), -0.3, Easing::Linear), Keyframe::new(s(1.0), 0.0, Easing::Linear), Keyframe::new(s(2.0), 0.3, Easing::Linear)];
    k.y = vec![Keyframe::new(s(0.0), 0.0, Easing::Linear), Keyframe::new(s(2.0), 0.0, Easing::Linear)];
    k.y.insert(1, Keyframe::new(s(1.0), 0.2, Easing::Linear));
    k.sync_motion_path((0.0, 0.0));
    assert!(k.follows_motion_path());
    assert!(k.x.iter().all(|key| key.spatial.is_some()) && k.y.iter().all(|key| key.spatial.is_none()));
    assert_eq!(k.x[1].spatial.unwrap().interpolation, SpatialInterpolation::AutoBezier);
    // Through each point at its time; curved (not straight) in between.
    let p = k.motion_path_position(s(1.0)).unwrap();
    assert!((p.x - 0.0).abs() < 1e-9 && (p.y - 0.2).abs() < 1e-9);
    let q = k.motion_path_position(s(0.5)).unwrap();
    assert!(q.y > 0.1, "{q:?}");
    // A Y keyframe missing at a time is filled in.
    k.y.remove(1);
    k.sync_motion_path((0.0, 0.0));
    assert_eq!(k.y.len(), 3);
}
