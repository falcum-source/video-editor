//! A clip's colour (`clip.color`) for the colour screens. The types and the rules are the core's (editor_core::color,
//! a port of Looks.swift, ColorGrade.swift, BuiltInLooks.swift and ColorEdits.swift): read and written exactly as
//! Swift writes them, kept in range as Swift keeps them. What is here only gives the screens the names they use;
//! each edit is a change to one clip that the screen makes one undo step.

use crate::scopes::analysis;
use editor_core::{Easing, EditError, Id, Project, Time};

pub use editor_core::color::{
    BuiltInLook, ColorAdjustment, ColorGrade, ColorMatch, ColorWheel, CurvePoint, HslSecondary, HueCurve,
    LabStats as LabStatsValue, LutReference, ToneCurve, MAX_CURVE_POINTS as MAX_POINTS,
};

type EditResult<T> = Result<T, EditError>;

impl From<analysis::LabStats> for LabStatsValue {
    fn from(s: analysis::LabStats) -> Self { LabStatsValue { mean: s.mean, deviation: s.deviation } }
}

// MARK: Edits

/// Gives a clip a new colour, kept in range as Swift keeps it. Refused on a locked track.
pub fn set_color(project: &mut Project, clip_id: Id, color: &ColorAdjustment) -> EditResult<()> {
    let (t, _) = project.locate(clip_id).ok_or(EditError::NoSuchClip)?;
    if project.tracks[t].locked { return Err(EditError::TrackLocked); }
    project.adjust(clip_id, |c| c.color = color.encode())
}

/// Sets the look's intensity. Without keyframes it sets the value; with keyframes it sets (adds or replaces) the
/// keyframe at `time` (a timeline time inside the clip).
pub fn set_lut_intensity(project: &mut Project, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
    project.set_lut_intensity(value, clip_id, time)
}

/// Turns animation of the look's intensity on (a first keyframe at `time` with its value now) or off (it keeps the
/// value it has at `time`).
pub fn set_lut_keyframing(project: &mut Project, clip_id: Id, on: bool, time: Time) -> EditResult<()> {
    project.set_lut_intensity_keyframing(on, clip_id, time)
}

/// Removes the look's intensity keyframe at a timeline time (if there is one there).
pub fn remove_lut_keyframe(project: &mut Project, clip_id: Id, time: Time) -> EditResult<()> {
    project.remove_lut_intensity_keyframe(clip_id, time)
}

/// How the look's intensity goes on from its keyframe at a timeline time, keeping its value.
pub fn set_lut_keyframe_easing(project: &mut Project, clip_id: Id, easing: Easing, time: Time) -> EditResult<()> {
    project.set_lut_intensity_keyframe_easing(easing, clip_id, time)
}

/// How many clips use a look, by its id (to refuse deleting an imported table they still use).
pub fn clips_using_lut(project: &Project, id: &str) -> usize { project.clips_using_lut(id).len() }

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use crate::scopes::tests::{close, fixture};
    use serde_json::json;

    #[test]
    fn wheels_curves_and_looks_match_swift() {
        let f = fixture();
        for (i, p) in [[0.0, 0.5, 0.1], [30.0, 1.0, -0.2], [200.0, 0.25, 0.0], [359.0, 0.8, 1.0], [120.0, 0.0, 0.3]].iter().enumerate() {
            let w = ColorWheel::from_puck(p[0], p[1], p[2]);
            let want = &f["wheels"][i];
            let (h, s) = w.puck();
            for (k, v) in [w.red, w.green, w.blue, w.luma, h, s].iter().enumerate() {
                assert!(close(*v, &want[k], 1e-9), "wheel {i} part {k}: {v} vs {}", want[k]);
            }
        }
        let tone = ToneCurve { points: [(0.0, 0.05), (0.3, 0.2), (0.6, 0.75), (1.0, 0.95)].map(|(x, y)| CurvePoint { x, y }).to_vec() };
        let hue = HueCurve { points: [(0.0, 1.0), (0.2, 1.6), (0.5, 0.4), (0.8, 1.2)].map(|(x, y)| CurvePoint { x, y }).to_vec() };
        for i in 0..=20 {
            assert!(close(tone.value(i as f64 / 20.0), &f["tone"][i], 1e-12));
            assert!(close(hue.value(i as f64 / 20.0), &f["hue"][i], 1e-12));
        }
        let samples = [[0.0, 0.0, 0.0], [1.0, 1.0, 1.0], [0.2, 0.5, 0.8], [0.9, 0.4, 0.1], [0.5, 0.5, 0.5], [0.13, 0.35, 0.61], [1.0, 0.6, 0.25]];
        for (i, look) in BuiltInLook::ALL.iter().enumerate() {
            assert_eq!(f["lookNames"][i], look.raw());
            for (j, c) in samples.iter().enumerate() {
                let out = look.transform(*c);
                for k in 0..3 { assert!(close(out[k], &f["looks"][i][j * 3 + k], 1e-12), "{look:?} on {c:?}"); }
            }
        }
    }

    #[test]
    fn written_as_swift_writes_it() {
        // An identity colour: the five numbers only.
        assert_eq!(ColorAdjustment::default().encode(), json!({"exposure": 0.0, "contrast": 1.0, "saturation": 1.0, "temperature": 0.0, "tint": 0.0}));
        // Older files (and Windows' own new clips) read as the identity.
        assert_eq!(ColorAdjustment::read(&json!({"exposure": 0, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0})), ColorAdjustment::default());
        assert_eq!(ColorAdjustment::read(&json!("nonsense")), ColorAdjustment::default());
        let mut c = ColorAdjustment::default();
        c.grade.secondary = Some(HslSecondary::default());
        c.lut = Some(LutReference::built_in(BuiltInLook::WarmFilm));
        let v = c.encode();
        // A grade that isn't exactly the identity is written whole, even when it changes nothing.
        assert_eq!(v["grade"]["curves"]["hueVsSaturation"], json!({"points": []}));
        assert_eq!(v["grade"]["secondary"]["saturationLow"], json!(0.1));
        assert!(v["grade"].get("match").is_none());
        assert_eq!(v["lut"], json!({"id": "builtin.warmFilm", "name": "Warm film", "intensity": 1.0}));
        assert_eq!(ColorAdjustment::read(&v), c);
        // What a newer version keeps is kept.
        let newer = json!({"exposure": 1, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0, "film": {"grain": 2}});
        assert_eq!(ColorAdjustment::read(&newer).encode()["film"], json!({"grain": 2}));
    }

    /// The colour of a clip after Swift's setClip, beside ours: both kept in range the same way.
    #[test]
    fn kept_in_range_as_swift_keeps_it() {
        let messy = json!({
            "exposure": 7.5, "contrast": -1, "saturation": 1.4, "temperature": -3, "tint": 0.25,
            "lut": {"id": "builtin.coolNight", "name": "Cool night", "intensity": 1.7, "intensityKeyframes": [
                {"time": 2000, "value": 2, "easing": "easeIn"}, {"time": 1000, "value": -1, "easing": "linear"},
                {"time": 2000, "value": 0.5, "easing": "hold"}]},
            "grade": {
                "match": {"source": {"mean": [50, 1, 2], "deviation": [10, 3, 4]}, "target": {"mean": [60, -1, 0], "deviation": [12, 2, 5]},
                          "strength": 3, "matchesLightness": false},
                "curves": {"luma": {"points": [{"x": 0.7, "y": 1.4}, {"x": -0.2, "y": 0.1}, {"x": 0.7, "y": 0.6}, {"x": 0.3, "y": 0.2}]},
                           "red": {"points": []}, "green": {"points": [{"x": 0, "y": 0}, {"x": 1, "y": 1}]}, "blue": {"points": []},
                           "hueVsSaturation": {"points": [{"x": 1, "y": 2.5}, {"x": 0.4, "y": -1}, {"x": 1.5, "y": 1.2}]}},
                "lift": {"red": 2, "green": -0.1, "blue": 0, "luma": -4},
                "gamma": {"red": 0, "green": 0, "blue": 0, "luma": 0.3},
                "gain": {"red": 0.1, "green": 0.2, "blue": -0.3, "luma": 0},
                "secondary": {"hue": -30, "hueRange": 200, "hueSoftness": 10, "saturationLow": 0.9, "saturationHigh": 0.2,
                              "saturationSoftness": 0.1, "lumaLow": 0, "lumaHigh": 1, "lumaSoftness": 0.1, "invert": true,
                              "hueShift": 270, "saturation": 3, "brightness": -2, "showMask": false}
            }
        });
        let ours = ColorAdjustment::read(&messy).clamped();
        assert_eq!(ours.exposure, 3.0);
        assert_eq!(ours.grade.curves.luma.points.len(), 3);
        assert_eq!(ours.grade.secondary.unwrap().hue, 330.0);
        let Some(swift_color) = swift_set_clip(&messy) else { return };
        assert!(same_numbers(&ours.encode(), &swift_color), "ours {}\nSwift's {}", ours.encode(), swift_color);
    }

    /// Whether two JSON values are the same, numbers compared as numbers (Swift writes 3, serde 3.0).
    fn same_numbers(a: &Value, b: &Value) -> bool {
        match (a, b) {
            (Value::Number(x), Value::Number(y)) => (x.as_f64().unwrap() - y.as_f64().unwrap()).abs() < 1e-12,
            (Value::Array(x), Value::Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(a, b)| same_numbers(a, b)),
            (Value::Object(x), Value::Object(y)) => x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same_numbers(v, w))),
            _ => a == b,
        }
    }

    /// Sends a project with one clip to the Swift helper (EditorService), then the clip with this colour through
    /// `setClip`, and gives the colour Swift keeps. None (skipped) without the helper.
    fn swift_set_clip(color: &Value) -> Option<Value> {
        use std::io::{BufRead, BufReader, Write};
        let path = std::env::var("SWIFT_EDITOR_SERVICE").map(std::path::PathBuf::from).unwrap_or_else(|_| {
            std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/.build/debug/EditorService")
        });
        if !path.exists() {
            assert!(std::env::var("REQUIRE_SWIFT").is_err(), "no Swift helper at {}", path.display());
            eprintln!("Skipped: no Swift helper at {}", path.display());
            return None;
        }
        let mut child = std::process::Command::new(path).stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped()).spawn().ok()?;
        let mut input = child.stdin.take()?;
        let mut output = BufReader::new(child.stdout.take()?);
        let mut send = |request: Value| -> Value {
            writeln!(input, "{request}").unwrap();
            input.flush().unwrap();
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            serde_json::from_str(&line).unwrap()
        };
        let mut project = Project::new("Colour");
        let item = editor_core::MediaItem {
            id: Id::new(), name: "Shot".into(), kind: editor_core::MediaKind::Video, file_name: "Shot.mp4".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: Some(editor_core::FrameRate::FPS30),
            has_audio: false, extra: Default::default(),
        };
        project.media.push(item.clone());
        project.place_all(&[item], Time::ZERO);
        let opened = send(json!({"op": "open", "file": project.encode()}));
        assert_eq!(opened["ok"], true, "{opened}");
        let mut clip = serde_json::to_value(&project.tracks[0].clips[0]).unwrap();
        clip["color"] = color.clone();
        let answer = send(json!({"op": "setClip", "name": "Colour", "clip": clip}));
        assert_eq!(answer["ok"], true, "{answer}");
        let _ = child.kill();
        Some(answer["state"]["project"]["tracks"][0]["clips"][0]["color"].clone())
    }

    fn project_with_clip() -> (Project, Id) {
        let mut project = Project::new("Colour");
        let item = editor_core::MediaItem {
            id: Id::new(), name: "Shot".into(), kind: editor_core::MediaKind::Video, file_name: "Shot.mp4".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: Some(editor_core::FrameRate::FPS30),
            has_audio: false, extra: Default::default(),
        };
        project.media.push(item.clone());
        project.place_all(&[item], Time::ZERO);
        let id = project.tracks[0].clips[0].id;
        (project, id)
    }

    #[test]
    fn look_intensity_and_its_keyframes() {
        let (mut p, id) = project_with_clip();
        let lut = |p: &Project| ColorAdjustment::of(p.clip(id).unwrap()).lut;
        // No look yet: nothing to set.
        assert_eq!(set_lut_intensity(&mut p, id, 0.5, None), Err(EditError::OutOfRange));
        let c = ColorAdjustment { lut: Some(LutReference::built_in(BuiltInLook::TealOrange)), ..Default::default() };
        set_color(&mut p, id, &c).unwrap();
        set_lut_intensity(&mut p, id, 1.5, None).unwrap();
        assert_eq!(lut(&p).unwrap().intensity, 1.0);
        set_lut_intensity(&mut p, id, 0.4, None).unwrap();
        // Animating starts from the value it has.
        set_lut_keyframing(&mut p, id, true, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_keyframes.len(), 1);
        assert_eq!(lut(&p).unwrap().intensity_keyframes[0].value, 0.4);
        set_lut_intensity(&mut p, id, 0.9, Some(Time::seconds(3.0))).unwrap();
        // Outside the clip: refused.
        assert!(set_lut_intensity(&mut p, id, 0.9, Some(Time::seconds(30.0))).is_err());
        let l = lut(&p).unwrap();
        assert_eq!(l.intensity_keyframes.iter().map(|k| k.value).collect::<Vec<_>>(), vec![0.4, 0.9]);
        assert!((l.intensity_at(Time::seconds(2.0)) - 0.65).abs() < 1e-9);
        set_lut_keyframe_easing(&mut p, id, Easing::Hold, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_at(Time::seconds(2.0)), 0.4);
        remove_lut_keyframe(&mut p, id, Time::seconds(1.0)).unwrap();
        assert_eq!(lut(&p).unwrap().intensity_keyframes.len(), 1);
        // Stopping keeps the value at the playhead.
        set_lut_keyframing(&mut p, id, false, Time::seconds(5.0)).unwrap();
        assert_eq!((lut(&p).unwrap().intensity, lut(&p).unwrap().intensity_keyframes.len()), (0.9, 0));
        assert_eq!(clips_using_lut(&p, "builtin.tealOrange"), 1);
        assert!(p.problems().is_empty());
        // A locked track refuses.
        p.tracks[0].locked = true;
        assert_eq!(set_color(&mut p, id, &ColorAdjustment::default()), Err(EditError::TrackLocked));
    }
}
