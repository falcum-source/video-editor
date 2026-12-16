//! The rules of a clip's look (effects, keyframes, masks, titles, colour): edge cases, and the JSON they write. The
//! same edits are compared with Swift's at random by agrees_with_swift.rs; these pin down what matters most.

use editor_core::color::{AutoColorResult, ColorGrade, ColorTone, ColorWheel, CurvePoint, GradeSection, GradeVignette, LutReference, ToneCurve};
use editor_core::masks::MaskMode;
use editor_core::*;
use serde_json::json;

fn secs(s: f64) -> Time { Time::seconds(s) }

/// A project at a frame rate with one ten-second video clip (and its sound), and the clip's id.
fn one_clip(rate: FrameRate) -> (Project, Id) {
    let mut p = Project::new("Looks");
    p.settings.frame_rate = rate;
    let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
        duration: secs(10.0), width: 1920, height: 1080, frame_rate: Some(rate), has_audio: true, extra: Default::default() };
    p.media.push(item.clone());
    let v1 = p.tracks[0].id;
    let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    (p, clip.id)
}

fn sound_of(p: &Project) -> Id { p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().clips[0].id }

#[test]
fn a_new_clip_writes_its_look_as_swift_does() {
    let (p, clip) = one_clip(FrameRate::FPS30);
    let c = p.clip(clip).unwrap();
    // The identity colour leaves out the look and the grade; no keyframes is six empty lists.
    assert_eq!(c.color, json!({"exposure": 0.0, "contrast": 1.0, "saturation": 1.0, "temperature": 0.0, "tint": 0.0}));
    assert_eq!(c.keyframes, json!({"opacity": [], "volume": [], "scale": [], "x": [], "y": [], "rotation": []}));
    assert_eq!(c.blend_mode, json!("normal"));
    assert!(p.problems().is_empty());
}

#[test]
fn effects_stack_adds_moves_and_refuses_what_isnt_there() {
    let (mut p, clip) = one_clip(FrameRate::NTSC30);
    let blur = p.add_effect("gaussianBlur", clip).unwrap().id;
    let glow = p.add_effect("glow", clip).unwrap().id;
    assert_eq!(p.add_effect("sparkle", clip), Err(EditError::OutOfRange));
    assert_eq!(p.add_effect("glow", sound_of(&p)), Err(EditError::WrongTrackKind));
    p.set_effect_parameter("radius", blur, clip, 500.0, None).unwrap();
    assert_eq!(p.clip(clip).unwrap().effect_list()[0].as_ref().unwrap().parameters["radius"].value, 100.0);
    assert_eq!(p.set_effect_parameter("nothing", blur, clip, 1.0, None), Err(EditError::OutOfRange));
    assert_eq!(p.set_effect_parameter("radius", blur, clip, f64::NAN, None), Err(EditError::OutOfRange));
    // Moved past either end: kept inside the list.
    p.move_effect(glow, clip, -5).unwrap();
    p.move_effect(blur, clip, 99).unwrap();
    let kinds: Vec<String> = p.clip(clip).unwrap().effect_list().into_iter().flatten().map(|e| e.kind).collect();
    assert_eq!(kinds, ["glow", "gaussianBlur"]);
    p.remove_effect(glow, clip).unwrap();
    assert_eq!(p.remove_effect(glow, clip), Err(EditError::NoSuchEffect));
    assert_eq!(EditError::NoSuchEffect.to_string(), "That effect is no longer there.");
    assert!(p.problems().is_empty());
}

#[test]
fn effect_keyframes_on_ntsc_frames() {
    let (mut p, clip) = one_clip(FrameRate::NTSC30);
    let e = p.add_effect("vignette", clip).unwrap().id;
    // A value at a time needs keyframes first; turning them on keeps the value, on a frame.
    p.set_effect_keyframing(true, "intensity", e, clip, secs(1.0)).unwrap();
    assert_eq!(p.set_effect_parameter("intensity", e, clip, 2.0, None), Err(EditError::OutOfRange));
    assert_eq!(p.set_effect_parameter("intensity", e, clip, 2.0, Some(secs(11.0))), Err(EditError::OutOfRange));
    p.set_effect_parameter("intensity", e, clip, 2.0, Some(secs(3.0))).unwrap();
    let effect = p.clip(clip).unwrap().effect_list()[0].clone().unwrap();
    let keys = effect.keys("intensity");
    assert_eq!(keys.len(), 2);
    assert_eq!(keys[0].time, p.settings.frame_rate.snap(secs(1.0)));
    let between = effect.value("intensity", secs(2.0));
    assert!(between > 0.8 && between < 2.0, "{between}");
    // Off: it keeps the value it has where it is turned off (past the end counts as the end).
    p.set_effect_keyframing(false, "intensity", e, clip, secs(60.0)).unwrap();
    let a = p.clip(clip).unwrap().effect_list()[0].clone().unwrap().parameters["intensity"].clone();
    assert_eq!((a.value, a.keyframes.len()), (2.0, 0));
    assert!(p.problems().is_empty());
}

#[test]
fn an_edit_that_changes_nothing_writes_nothing() {
    let (mut p, clip) = one_clip(FrameRate::FPS25);
    // A file from Swift writes whole numbers without ".0": reading and writing back must not count as a change.
    p.tracks[0].clips[0].color = json!({"exposure": 0, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0});
    let before = p.clone();
    p.remove_lut_intensity_keyframe(clip, secs(1.0)).unwrap();
    p.set_keyframe_easing(ClipProperty::Scale, clip, secs(1.0), Easing::Hold).unwrap();
    p.set_blend_mode(BlendMode::Normal, clip).unwrap();
    assert_eq!(p, before);
}

#[test]
fn clip_keyframes_stay_in_range_and_on_the_clip() {
    let (mut p, clip) = one_clip(FrameRate::NTSC30);
    let sound = sound_of(&p);
    p.set_keyframe(ClipProperty::Opacity, clip, secs(1.0), 7.0, Easing::Linear).unwrap();
    assert_eq!(p.clip(clip).unwrap().keys_of(ClipProperty::Opacity)[0].value, 1.0);
    // The clip's very end is still on it; a frame past it isn't.
    let end = p.clip(clip).unwrap().end();
    p.set_keyframe(ClipProperty::Opacity, clip, end, 0.0, Easing::Linear).unwrap();
    assert_eq!(p.set_keyframe(ClipProperty::Opacity, clip, end + p.frame(), 0.0, Easing::Linear), Err(EditError::OutOfRange));
    // A sound clip has only volume.
    assert_eq!(p.set_keyframe(ClipProperty::Scale, sound, secs(1.0), 2.0, Easing::Linear), Err(EditError::WrongTrackKind));
    p.set_keyframe(ClipProperty::Volume, sound, secs(1.0), 9.0, Easing::Linear).unwrap();
    assert_eq!(p.clip(sound).unwrap().keys_of(ClipProperty::Volume)[0].value, 4.0);
    // A custom curve out of range is kept in range.
    let wild = Easing::CubicBezier { x1: -3.0, y1: 9.0, x2: 0.5, y2: 0.5 };
    p.set_keyframe_easing(ClipProperty::Opacity, clip, secs(1.0), wild).unwrap();
    assert_eq!(p.clip(clip).unwrap().keys_of(ClipProperty::Opacity)[0].easing, wild.normalized());
    // Trimmed off the clip, a keyframe has no place on the timeline but still shapes the values.
    p.trim_start(clip, secs(2.0)).unwrap();
    let c = p.clip(clip).unwrap();
    assert_eq!(c.keyframe_times().len(), 1);
    let shaped = c.value_of(ClipProperty::Opacity, c.start);
    assert!(shaped > 0.0 && shaped < 1.0, "{shaped}");
    assert!(p.problems().is_empty());
    p.clear_keyframes(ClipProperty::Opacity, clip).unwrap();
    assert!(p.clip(clip).unwrap().clip_keyframes().opacity.is_empty());
}

#[test]
fn masks_keep_their_numbers_in_range_and_their_keyframes() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    let m = p.add_mask(MaskShape::Ellipse, clip).unwrap().id;
    assert_eq!(p.add_mask(MaskShape::Ellipse, sound_of(&p)), Err(EditError::WrongTrackKind));
    p.set_mask_keyframe(MaskParameter::Width, m, clip, secs(1.0), 9.0, Easing::Linear).unwrap();
    p.update_mask(m, clip, |mask| {
        mask.id = Id::new();
        mask.feather.value = -4.0;
        mask.amount = f64::INFINITY;
        mask.mode = MaskMode::Blur;
        mask.width.keyframes.clear();
    }).unwrap();
    let mask = p.clip(clip).unwrap().mask_list()[0].clone().unwrap();
    assert_eq!((mask.id, mask.feather.value, mask.amount, mask.mode), (m, 0.0, Mask::DEFAULT_AMOUNT, MaskMode::Blur));
    assert_eq!(mask.width.keyframes[0].value, 4.0);
    p.remove_mask_keyframe(MaskParameter::Width, m, clip, secs(1.0)).unwrap();
    assert_eq!(p.clip(clip).unwrap().mask_list()[0].as_ref().unwrap().width.value, 4.0);
    p.remove_mask(m, clip).unwrap();
    assert_eq!(p.remove_mask(m, clip), Err(EditError::NoSuchMask));
    assert!(p.problems().is_empty());
}

#[test]
fn titles_are_kept_in_range_and_name_their_media() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    let v1 = p.tracks[0].id;
    let mut content = TitleContent::new("\n\nA title that is far longer than forty characters in all");
    content.size = 5.0;
    content.color = Rgba::new(2.0, -1.0, f64::NAN, 1.0);
    content.animation.in_duration = secs(-1.0);
    let title = p.insert_title(&content, v1, secs(20.0), Time::ZERO, PlaceMode::NearestFree).unwrap();
    // At least a frame long.
    assert_eq!(title.duration, p.frame());
    let read = title.title_content().unwrap();
    assert_eq!((read.size, read.color, read.animation.in_duration), (1.0, Rgba::new(1.0, 0.0, 0.0, 1.0), Time::ZERO));
    assert_eq!(p.media_item(title.media_id).unwrap().name, "A title that is far longer than forty ch");
    // What Swift leaves out when not set is left out.
    let written = title.title.clone().unwrap();
    assert!(written.get("outline").is_none() && written.get("words") == Some(&json!([])));
    assert_eq!(p.set_title(clip, &TitleContent::new("x")), Err(EditError::NotATitle));
    p.set_title(title.id, &TitleContent::new("")).unwrap();
    assert_eq!(p.media_item(title.media_id).unwrap().name, "Title");
    assert!(p.problems().is_empty());
}

#[test]
fn colour_is_kept_in_range_through_every_edit() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    p.adjust(clip, |c| c.color = json!({"exposure": 9, "contrast": -1, "saturation": 1, "temperature": 0, "tint": 0})).unwrap();
    let color = p.clip(clip).unwrap().color_adjustment();
    assert_eq!((color.exposure, color.contrast), (3.0, 0.0));
    assert_eq!(p.set_lut(Some(&LutReference::new("", "x", 1.0)), clip), Err(EditError::OutOfRange));
    p.set_lut(Some(&LutReference::new("builtin.mono", "Mono", 4.0)), clip).unwrap();
    p.set_lut_intensity_keyframing(true, clip, secs(1.0)).unwrap();
    p.set_lut_intensity(0.25, clip, Some(secs(2.0))).unwrap();
    let lut = p.clip(clip).unwrap().color_adjustment().lut.unwrap();
    assert_eq!(lut.intensity_keyframes.iter().map(|k| k.value).collect::<Vec<_>>(), [1.0, 0.25]);
    let mut grade = ColorGrade::default();
    grade.lift = ColorWheel { red: 3.0, green: 0.0, blue: 0.0, luma: -2.0 };
    grade.curves.luma = ToneCurve { points: vec![CurvePoint { x: 1.0, y: 1.0 }, CurvePoint { x: 0.0, y: 0.2 }, CurvePoint { x: 1.0, y: 0.9 }] };
    p.set_grade(&grade, clip).unwrap();
    let graded = p.clip(clip).unwrap().color_adjustment().grade;
    assert_eq!(graded.lift, ColorWheel { red: 1.0, green: 0.0, blue: 0.0, luma: -1.0 });
    assert_eq!(graded.curves.luma.points, [CurvePoint { x: 0.0, y: 0.2 }, CurvePoint { x: 1.0, y: 0.9 }]);
    // Auto colour keeps the wheels' own brightness.
    p.apply_auto_color(&AutoColorResult { exposure: 0.5, gain: ColorWheel { red: 0.1, green: 0.0, blue: -0.1, luma: 0.9 },
                                          lift: ColorWheel::NEUTRAL }, clip).unwrap();
    let after = p.clip(clip).unwrap().color_adjustment();
    assert_eq!((after.exposure, after.grade.gain.red, after.grade.gain.luma, after.grade.lift.luma), (0.5, 0.1, 0.0, -1.0));
    assert_eq!(p.clips_using_lut("builtin.mono"), vec![clip]);
    assert!(p.problems().is_empty());
}

#[test]
fn unknown_fields_from_a_newer_app_are_kept() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    p.tracks[0].clips[0].color = json!({"exposure": 1, "contrast": 1, "saturation": 1, "temperature": 0, "tint": 0, "film": {"grain": 2}});
    p.tracks[0].clips[0].effects = vec![json!({"id": Id::new(), "kind": "glow", "enabled": true, "parameters": {}, "blend": "add"})];
    p.set_lut(Some(&LutReference::new("builtin.mono", "Mono", 1.0)), clip).unwrap();
    let effect = p.clip(clip).unwrap().effect_list()[0].clone().unwrap();
    p.set_effect_enabled(effect.id, clip, false).unwrap();
    let c = p.clip(clip).unwrap();
    assert_eq!(c.color["film"], json!({"grain": 2}));
    assert_eq!(c.effects[0]["blend"], json!("add"));
    // A kind from a newer app is kept as it was saved, settings and all.
    let newer = json!({"id": Id::new(), "kind": "hologram", "enabled": true, "parameters": {"shine": {"value": 3, "keyframes": []}}});
    let read: Effect = serde_json::from_value(newer.clone()).unwrap();
    assert!(read.info().is_none());
    assert_eq!(read.parameters["shine"].value, 3.0);
}

#[test]
fn grade_sections_switch_off_without_losing_their_settings() {
    let mut grade = ColorGrade { lift: ColorWheel { red: 0.3, ..Default::default() }, tone: ColorTone { shadows: 0.5, ..Default::default() },
                                 vignette: GradeVignette { amount: -0.5, ..Default::default() }, ..Default::default() };
    assert!(serde_json::to_value(&grade).unwrap().get("off").is_none());
    assert_eq!(grade.active(), grade);
    grade.off = vec![GradeSection::Vignette, GradeSection::Wheels, GradeSection::Vignette];
    let c = grade.clamped();
    assert_eq!(c.off, vec![GradeSection::Wheels, GradeSection::Vignette]);
    assert!(!c.is_on(GradeSection::Wheels) && c.is_on(GradeSection::Tone));
    assert_eq!(c.active(), ColorGrade { tone: ColorTone { shadows: 0.5, ..Default::default() }, ..Default::default() });
    assert_eq!(c.lift.red, 0.3);
    assert_eq!(serde_json::to_value(&c).unwrap()["off"], json!(["wheels", "vignette"]));
    // A section name from a newer version is dropped, the order is fixed.
    let decoded: ColorGrade = serde_json::from_value(json!({"off": ["vignette", "future", "tone"]})).unwrap();
    assert_eq!(decoded.off, vec![GradeSection::Tone, GradeSection::Vignette]);
    assert!(!decoded.is_identity());
}

#[test]
fn colour_numbers_animate_and_are_read_at_a_frame() {
    use editor_core::color_keyframes::ColorParameter as P;
    use editor_core::keyframe_graph_edits::KeyframedProperty;
    let (mut p, clip) = one_clip(FrameRate::NTSC30);
    assert!(p.clip(clip).unwrap().color.get("keyframes").is_none());
    p.set_color_value(P::Exposure, 1.0, clip, None).unwrap();
    p.set_color_keyframing(P::Exposure, true, clip, secs(1.0)).unwrap();
    p.set_color_value(P::Exposure, 9.0, clip, Some(secs(3.0))).unwrap();
    p.set_color_keyframing(P::VignetteAmount, true, clip, secs(0.0)).unwrap();
    p.set_color_value(P::VignetteAmount, -1.0, clip, Some(secs(2.0))).unwrap();
    let color = p.clip(clip).unwrap().color_adjustment();
    assert_eq!(color.keyframes[&P::Exposure].iter().map(|k| k.value).collect::<Vec<_>>(), [1.0, 3.0]);
    let frame = color.at(p.clip(clip).unwrap().source_time(secs(1.0)));
    assert!(frame.keyframes.is_empty());
    assert!((frame.grade.vignette.amount + 0.5).abs() < 1e-3);
    assert_eq!(p.set_color_value(P::Exposure, 1.0, clip, None), Err(EditError::OutOfRange));
    // Written by name.
    assert_eq!(p.clip(clip).unwrap().color["keyframes"].as_object().unwrap().keys().collect::<Vec<_>>(), ["exposure", "vignetteAmount"]);
    // Through the keyframe graph like any other number.
    let k = KeyframedProperty::Color { parameter: P::Exposure };
    assert_eq!(p.keyframe_times_of(&k, clip).unwrap().len(), 2);
    p.set_color_keyframing(P::Exposure, false, clip, secs(3.0)).unwrap();
    let color = p.clip(clip).unwrap().color_adjustment();
    assert!(!color.keyframes.contains_key(&P::Exposure));
    assert!((color.exposure - 3.0).abs() < 1e-9);
    p.remove_color_keyframe(P::VignetteAmount, clip, secs(0.0)).unwrap();
    p.remove_color_keyframe(P::VignetteAmount, clip, secs(2.0)).unwrap();
    let color = p.clip(clip).unwrap().color_adjustment();
    assert!(color.keyframes.is_empty() && color.grade.vignette.amount == -1.0);
    assert!(p.problems().is_empty());
    // Tidied as Swift does; a number from a newer version is dropped.
    let read = editor_core::color::ColorAdjustment::read(&json!({"keyframes": {
        "contrast": [{"time": Time::PER_SECOND, "value": 5, "easing": "linear"}, {"time": 0, "value": -1, "easing": "linear"},
                     {"time": Time::PER_SECOND, "value": 1.5, "easing": "hold"}], "future": [], "tint": []}}));
    assert_eq!(read.keyframes.len(), 2);
    let tidy = read.clamped();
    assert_eq!(tidy.keyframes[&P::Contrast].iter().map(|k| k.value).collect::<Vec<_>>(), [0.0, 1.5]);
    assert!(!tidy.keyframes.contains_key(&P::Tint));
}

#[test]
fn hue_curves_secondary_correction_and_the_eyedropper() {
    use editor_core::color::{hsv_of, luma, ColorCurves, HslSecondary, HueCurve, LevelCurve, SecondaryPreview};
    let red = [0.8, 0.2, 0.2];
    // Old curves are written as before.
    let plain = serde_json::to_value(ColorCurves::default()).unwrap();
    assert_eq!(plain.as_object().unwrap().len(), 5);
    let turn = ColorCurves { hue_vs_hue: HueCurve { points: vec![CurvePoint { x: 0.0, y: 2.0 }] }, ..Default::default() };
    assert!((hsv_of(turn.apply(red)).0 - 180.0).abs() < 1.0);
    let darker = ColorCurves { hue_vs_luma: HueCurve { points: vec![CurvePoint { x: 0.0, y: 0.5 }, CurvePoint { x: 0.5, y: 1.0 }] }, ..Default::default() };
    assert!(luma(darker.apply(red)) < luma(red));
    let tame = ColorCurves { saturation_vs_saturation: LevelCurve { points: vec![CurvePoint { x: 0.5, y: 1.0 }, CurvePoint { x: 1.0, y: 0.5 }] }, ..Default::default() };
    assert!(hsv_of(tame.apply([1.0, 0.0, 0.0])).1 < 1.0);
    // The secondary's correction and previews; newer settings written only when set.
    let mut s = HslSecondary { hue: 0.0, hue_range: 20.0, hue_softness: 10.0, ..Default::default() };
    assert!(serde_json::to_value(s).unwrap().get("temperature").is_none());
    s.temperature = 1.0;
    assert!(s.apply(red)[0] > red[0]);
    assert_eq!(s.apply([0.2, 0.2, 0.8]), [0.2, 0.2, 0.8]);
    s.show_mask = true;
    s.mask_preview = SecondaryPreview::WhiteOnBlack;
    assert_eq!(s.apply(red), [1.0; 3]);
    let read: HslSecondary = serde_json::from_value(json!({"maskPreview": "future", "temperature": 4})).unwrap();
    assert_eq!(read.mask_preview, SecondaryPreview::ColorOnGray);
    assert_eq!(read.clamped().temperature, 1.0);
    // The eyedropper.
    let skin = [[0.9, 0.6, 0.45], [0.8, 0.5, 0.35], [0.95, 0.7, 0.55]];
    let picked = HslSecondary { hue: 200.0, ..Default::default() }.picked(&skin).unwrap();
    assert!((picked.hue - 25.0).abs() < 5.0);
    for c in skin { assert!(picked.mask(c) > 0.99); }
    assert_eq!(HslSecondary::default().picked(&[[0.5; 3]]).unwrap().hue_range, 180.0);
    assert!(HslSecondary::default().picked(&[]).is_none());
}

#[test]
fn auto_tone_lifts_dark_opens_flat_balances_casts_and_keeps_strong_colour() {
    use editor_core::auto_tone::{AutoTone, FrameColorStats};
    let frame = |low: f64, high: f64, cast: [f64; 3]| -> Vec<[f64; 3]> {
        (0..400).map(|i| cast.map(|c| c * (low + (high - low) * i as f64 / 399.0))).collect()
    };
    let suggest = |f: Vec<[f64; 3]>| AutoTone::suggest(&FrameColorStats::measure(&f), 0.42);
    assert!(suggest(frame(0.02, 0.35, [1.0; 3])).exposure > 0.5);
    let flat = suggest(frame(0.35, 0.6, [1.0; 3]));
    assert!(flat.contrast > 1.0 && flat.whites > 0.0 && flat.blacks < 0.0);
    assert!(suggest(frame(0.1, 0.9, [0.85, 0.95, 1.1])).temperature > 0.0);
    assert!(suggest(frame(0.1, 0.9, [0.9, 1.1, 0.9])).tint > 0.0);
    let sunset = suggest(frame(0.1, 0.9, [1.1, 0.55, 0.2]));
    assert_eq!((sunset.temperature, sunset.tint), (0.0, 0.0));
    assert_eq!(suggest(vec![]), AutoTone::default());
    // Applied: one edit, in range, a keyframe where the number is animated.
    use editor_core::color_keyframes::ColorParameter as P;
    let (mut p, clip) = one_clip(FrameRate::FPS25);
    p.set_color_keyframing(P::Exposure, true, clip, secs(1.0)).unwrap();
    let tone = AutoTone { exposure: 1.5, contrast: 1.2, whites: 3.0, blacks: -0.4, temperature: 0.3, tint: -0.1 };
    p.apply_auto_tone(&tone, clip, Some(secs(2.0))).unwrap();
    let c = p.clip(clip).unwrap().color_adjustment();
    assert_eq!(c.keyframes[&P::Exposure].iter().map(|k| k.value).collect::<Vec<_>>(), [0.0, 1.5]);
    assert_eq!((c.contrast, c.grade.tone.whites, c.grade.tone.blacks, c.temperature, c.tint), (1.2, 1.0, -0.4, 0.3, -0.1));
    assert!(p.problems().is_empty());
}

#[test]
fn exported_tables_and_several_secondaries() {
    use editor_core::color::{BuiltInLook, ColorAdjustment, ColorGrade, GradeSection, HslSecondary, LutReference};
    use editor_core::color_export::white_balance;
    // The same text the Swift core's test expects, so the two write the same file.
    let identity = "TITLE \"Plain\"\nLUT_3D_SIZE 2\n0.000000 0.000000 0.000000\n1.000000 0.000000 0.000000\n0.000000 1.000000 0.000000\n\
1.000000 1.000000 0.000000\n0.000000 0.000000 1.000000\n1.000000 0.000000 1.000000\n0.000000 1.000000 1.000000\n1.000000 1.000000 1.000000\n";
    assert_eq!(ColorAdjustment::default().exported_lut(2, None, None, Some("Plain".into())).cube_text(), identity);
    let grey = [0.5; 3];
    assert!(ColorAdjustment { exposure: 1.0, ..Default::default() }.color_function(grey, None, None)[0] > 0.6);
    let warm = ColorAdjustment { temperature: 0.5, ..Default::default() }.color_function(grey, None, None);
    assert!(warm[0] > warm[2]);
    let bw = ColorAdjustment { lut: Some(LutReference::built_in(BuiltInLook::BlackAndWhite)), ..Default::default() };
    let table = bw.exported_lut(9, Some(&BuiltInLook::BlackAndWhite.cube(33)), None, None);
    let red = table.apply([0.9, 0.1, 0.1]);
    assert!((red[0] - red[1]).abs() < 0.02 && (red[1] - red[2]).abs() < 0.02);
    let hot = ColorAdjustment { exposure: 3.0, ..Default::default() }.exported_lut(1, None, None, None);
    assert!(hot.size == 2 && hot.values.iter().all(|&v| (0.0..=1.0).contains(&v)));
    let m = white_balance(0.0, 0.0);
    for i in 0..3 { for j in 0..3 { assert!((m[i][j] - if i == j { 1.0 } else { 0.0 }).abs() < 1e-6); } }

    // One secondary reads as a list of one and is written the old way; two write the list and its first.
    let one: ColorGrade = serde_json::from_value(json!({"secondary": {"hue": 120, "hueShift": 30}})).unwrap();
    assert_eq!(one.secondaries.len(), 1);
    let written = serde_json::to_value(&one).unwrap();
    assert!(written.get("secondary").is_some() && written.get("secondaries").is_none());
    let mut two = one.clone();
    two.secondaries.push(HslSecondary { hue: 0.0, ..Default::default() });
    let both = serde_json::to_value(&two).unwrap();
    assert_eq!(both["secondaries"].as_array().unwrap().len(), 2);
    assert_eq!(both["secondary"]["hue"], json!(120.0));
    assert_eq!(serde_json::from_value::<ColorGrade>(both).unwrap(), two);
    // Applied in order: the second is keyed on what the first gave.
    let first = HslSecondary { hue: 0.0, hue_range: 20.0, hue_softness: 5.0, hue_shift: 120.0, ..Default::default() };
    let second = HslSecondary { hue: 120.0, hue_range: 20.0, hue_softness: 5.0, brightness: -0.3, ..Default::default() };
    let grade = ColorGrade { secondaries: vec![first, second], ..Default::default() };
    let r = [0.8, 0.1, 0.1];
    assert!(editor_core::color::luma(grade.apply_after_look(r)) < editor_core::color::luma(first.apply(r)));
    let off = ColorGrade { secondaries: vec![first, second], off: vec![GradeSection::Secondary], ..Default::default() };
    assert!(off.active().secondaries.is_empty());
    let many = ColorGrade { secondaries: vec![first; 12], ..Default::default() };
    assert_eq!(many.clamped().secondaries.len(), ColorGrade::MAX_SECONDARIES);
}

/// A frame-rate change: a compound clip showing only the last bit of its nested sequence (less than a new frame)
/// starts on one of the sequence's frames, so unnesting it leaves no clip shorter than a frame.
#[test]
fn a_compound_clip_at_the_end_of_its_sequence_stays_on_the_new_frames() {
    let (mut p, clip) = one_clip(FrameRate::FPS60);
    let f = FrameRate::FPS60.frame();
    p.trim_end(clip, secs(2.0) + f, false).unwrap();
    let both: Vec<Id> = p.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).collect();
    p.nest(&both, None).unwrap();
    let compound = p.tracks[0].clips[0].clone();
    p.trim_start(compound.id, compound.end() - f).unwrap();
    p.change_settings(None, Some(FrameRate::FPS30)).unwrap();
    let after = p.tracks[0].clips[0].clone();
    assert_eq!(after.source_start, FrameRate::FPS30.snap(after.source_start));
    assert!(p.problems().is_empty(), "{:?}", p.problems());
    p.unnest(after.id).unwrap();
    assert!(p.problems().is_empty(), "{:?}", p.problems());
}

/// The fields for the owner's reference caption style (docs/captions-reference-style.md).
#[test]
fn reference_caption_style_fields_read_old_files_and_round_trip() {
    use editor_core::captions::{CaptionSpeakerStyle, CaptionStyle};
    use editor_core::title::{Rgba, TextAnimationStyle, TitleContent};
    use editor_core::tracking::{PictureBox, TrackSample, TrackedPath};
    // An old title and style: the new fields off, at their defaults.
    let t: TitleContent = serde_json::from_value(json!({"text": "Hi", "fontName": "HelveticaNeue-Bold", "size": 0.08,
        "color": {"red": 1, "green": 1, "blue": 1, "alpha": 1}, "alignment": "center",
        "background": {"red": 0, "green": 0, "blue": 0, "alpha": 0}})).unwrap();
    assert!(t.extrude.is_none() && t.glow.is_none());
    assert_eq!((t.extrude_offset_x, t.extrude_offset_y, t.glow_radius), (0.05, 0.05, 0.25));
    let style: CaptionStyle = serde_json::from_value(json!({"maxLines": 1, "speakerStyles": [{"speaker": 1}], "future": 3})).unwrap();
    assert!(!style.follow_speaker);
    assert!(style.speaker_styles[0].outline.is_none() && style.speaker_styles[0].follow_path.is_none());
    // A field this app doesn't know is kept.
    assert_eq!(serde_json::to_value(&style).unwrap()["future"], json!(3));
    // Kept in range.
    let mut t2 = TitleContent::new("OH");
    t2.extrude = Some(Rgba::new(2.0, 0.1, 0.1, 1.0));
    t2.extrude_offset_x = 3.0;
    t2.extrude_offset_y = f64::NAN;
    t2.glow_radius = -1.0;
    let c = t2.clamped();
    assert_eq!(c.extrude, Some(Rgba::new(1.0, 0.1, 0.1, 1.0)));
    assert_eq!((c.extrude_offset_x, c.extrude_offset_y, c.glow_radius), (1.0, 0.05, 0.0));
    assert_eq!(serde_json::from_value::<TitleContent>(c.to_value()).unwrap(), c);
    assert_eq!((TextAnimationStyle::Snap.title(), TextAnimationStyle::WordSnap.title()), ("Snap", "Word snap"));
    assert!(TextAnimationStyle::WordSnap.is_per_word() && !TextAnimationStyle::Snap.is_per_word());
    assert_eq!(serde_json::to_value(TextAnimationStyle::WordSnap).unwrap(), json!("wordSnap"));
    // A speaker's outline, glow and path; the extrusion follows the outline.
    let red = json!({"red": 0.88, "green": 0.06, "blue": 0.12, "alpha": 1.0});
    let path = TrackedPath::new(vec![TrackSample::new(secs(1.0), PictureBox::new(0.2, -0.1, 0.1, 0.2)),
                                     TrackSample::new(Time::ZERO, PictureBox::new(0.0, 0.0, 0.1, 0.2))]);
    let mut style = CaptionStyle { follow_speaker: true, ..Default::default() };
    style.title["extrude"] = json!({"red": 0, "green": 0, "blue": 0, "alpha": 1});
    style.speaker_styles = vec![CaptionSpeakerStyle { speaker: 0, outline: Some(red.clone()), glow: Some(red.clone()),
                                                      follow_path: Some(path), ..Default::default() }];
    let (title, _, _) = style.look(Some(0));
    assert_eq!(title["outline"], red);
    assert_eq!(title["glow"], red);
    assert_eq!(title["extrude"], CaptionSpeakerStyle::extrusion(&red));
    let written = serde_json::to_value(&style).unwrap();
    assert_eq!(written["followSpeaker"], json!(true));
    let times: Vec<i64> = written["speakerStyles"][0]["followPath"]["samples"].as_array().unwrap().iter().map(|s| s["time"].as_i64().unwrap()).collect();
    assert_eq!(times, [0, Time::PER_SECOND]);
    assert_eq!(serde_json::from_value::<CaptionStyle>(written).unwrap(), style);
}

#[test]
fn radiant_glow_is_added_with_its_defaults_and_keyframes_like_any_effect() {
    let (mut p, clip) = one_clip(FrameRate::FPS30);
    let kind = editor_core::effects::effect_kind("radiantGlow").unwrap();
    assert_eq!(kind.title, "Radiant glow");
    // Offered beside the plain glow, as Swift's allCases.
    let order: Vec<&str> = editor_core::effects::EFFECTS.iter().map(|k| k.raw).collect();
    assert_eq!(order.iter().position(|k| *k == "radiantGlow"), order.iter().position(|k| *k == "glow").map(|i| i + 1));
    assert_eq!(kind.options("blend"), Some(&["Add", "Screen"][..]));
    assert_eq!(kind.options("luminanceOnly"), Some(&["Off", "On"][..]));
    let id = p.add_effect("radiantGlow", clip).unwrap().id;
    let e = p.clip(clip).unwrap().effect_list()[0].clone().unwrap();
    assert_eq!(e.parameters.len(), 13);
    assert_eq!((e.parameters["radius"].value, e.parameters["quality"].value), (150.0, 9.0));
    // Kept in range, and keyframed like any other setting.
    p.set_effect_parameter("exposure", id, clip, 9.0, None).unwrap();
    assert_eq!(p.clip(clip).unwrap().effect_list()[0].as_ref().unwrap().parameters["exposure"].value, 4.0);
    p.set_effect_keyframing(true, "radius", id, clip, secs(1.0)).unwrap();
    p.set_effect_parameter("radius", id, clip, 600.0, Some(secs(2.0))).unwrap();
    let e = p.clip(clip).unwrap().effect_list()[0].clone().unwrap();
    assert_eq!(e.keys("radius").len(), 2);
    let between = e.value("radius", secs(1.5));
    assert!(between > 150.0 && between < 600.0, "{between}");
    assert!(p.problems().is_empty());
}
