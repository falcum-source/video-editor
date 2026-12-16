//! Screens for the build's screenshots, chosen with the environment variable DESTINOVA_DEMO_SCENE when the app
//! starts with `--demo`: "effects" (the Effects tab, a video clip selected), "effect-stack" (a clip with two
//! effects in Effect Controls), "keyframes" (a clip with animated motion and its diamonds on the timeline),
//! "title" (the title selected), "marker" (a marker's window open), "mixer" (the Audio Track Mixer with levels),
//! "multicam" (a multicam clip in the multi-camera view), "workspace-color" and "workspace-audio" (those
//! workspaces), "floating" (the Scopes panel in a window of its own), "maximised" (the timeline maximised with `), "command-palette" (Find a command, "panel" typed), "history"
//! (the History panel with done and undone steps), "sequences" (two sequence tabs, one in the Source monitor), "multi-select" (every other clip selected) and "nested" (a compound clip opened), "audio-effects"
//! (the music with three audio effects). "value-graph" is
//! "keyframes" with every value's graph open and a custom curve on scale; "curve-editor" also opens scale's curve
//! editor.

use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{Easing, Id, MediaKind, Time, TrackKind};

/// Effect Controls cards that start folded in this screenshot, so what it is about shows.
static FOLDED: std::sync::OnceLock<Vec<&'static str>> = std::sync::OnceLock::new();

static MASK: std::sync::Mutex<Option<(Id, Id)>> = std::sync::Mutex::new(None);

/// In "mask-edit", once: the clip and mask whose outline the monitor shows.
pub fn take_mask() -> Option<(Id, Id)> { MASK.lock().unwrap_or_else(|e| e.into_inner()).take() }

/// Whether every animated value's graph starts open ("value-graph" and "curve-editor").
pub fn graphs_open() -> bool {
    GRAPHS.load(std::sync::atomic::Ordering::Relaxed) || matches!(scene().as_deref(), Some("value-graph" | "curve-editor"))
}

static GRAPHS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// True once, for scale, in "curve-editor": its curve editor opens.
pub fn open_curve_editor(target: super::keyframes::Target) -> bool {
    static DONE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    target == super::keyframes::Target::Property(ClipProperty::Scale) && scene().as_deref() == Some("curve-editor")
        && !DONE.swap(true, std::sync::atomic::Ordering::Relaxed)
}

fn scene() -> Option<String> { std::env::var("DESTINOVA_DEMO_SCENE").ok() }

/// Whether the build is showing this screenshot scene.
pub fn scene_is(name: &str) -> bool { scene().as_deref() == Some(name) }

/// Whether a card of Effect Controls starts folded for the screenshot.
pub fn folded(title: &str) -> bool { FOLDED.get().is_some_and(|f| f.contains(&title)) }

#[derive(Default)]
pub struct Scene {
    pub effects_tab: bool,
    /// The scene's name, for panels that set themselves up ("captions", "proxies", "analysis": analysis_panels.rs).
    pub name: String,
    pub marker: Option<Id>,
    /// "mixer": the Audio Track Mixer tab with made-up levels (set up by the editor screen, which keeps the mixer).
    pub mixer: bool,
    /// "multicam": the multi-camera view.
    pub multicam_view: bool,
    /// "key-lines": the timeline shows keyframe lines over its clips.
    pub key_lines: bool,
}

pub fn apply(editor: &mut Editor) -> Scene {
    let mut scene = Scene::default();
    let Ok(name) = std::env::var("DESTINOVA_DEMO_SCENE") else { return scene };
    scene.name = name.clone();
    let p = editor.project();
    let first_video = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
        .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)).map(|c| (c.id, c.start));
    let title = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.title.is_some()).map(|c| c.id);
    let secs = Time::seconds;
    match name.as_str() {
        "effects" => {
            editor.selection = first_video.map(|c| c.0);
            scene.effects_tab = true;
        }
        "transform-handles" | "mask-edit" | "motion-path" => {
            let Some((clip, start)) = first_video else { return scene };
            editor.selection = Some(clip);
            let mut mask = None;
            editor.edit("Demo", |p| {
                p.set_clip_value(ClipProperty::Scale, clip, 0.7, start)?;
                p.set_clip_value(ClipProperty::Rotation, clip, 8.0, start)?;
                p.set_clip_value(ClipProperty::X, clip, -0.08, start)?;
                if name == "motion-path" {
                    // Position through three points on a smooth path, and the graph of X open.
                    p.set_keyframe(ClipProperty::X, clip, start + secs(0.5), -0.25, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::Y, clip, start + secs(0.5), 0.15, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::X, clip, start + secs(2.0), 0.0, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::Y, clip, start + secs(2.0), -0.18, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::X, clip, start + secs(4.0), 0.25, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::Y, clip, start + secs(4.0), 0.12, Easing::Linear)?;
                    p.set_motion_path(true, clip)?;
                    p.set_spatial_interpolation(editor_core::keyframe_graph::SpatialInterpolation::AutoBezier, clip,
                        &[start + secs(0.5), start + secs(2.0), start + secs(4.0)])?;
                    p.set_keyframe(ClipProperty::Scale, clip, start + secs(1.0), 0.6, Easing::Linear)?;
                    p.set_keyframe(ClipProperty::Scale, clip, start + secs(4.0), 0.8, Easing::Linear)?;
                    let s = crate::editor::looks::KeyframedProperty::Clip { property: ClipProperty::Scale };
                    p.set_keyframe_interpolation(editor_core::keyframe_graph::KeyframeInterpolation::EasyEase, &s, clip,
                        &[start + secs(1.0), start + secs(4.0)])?;
                }
                if name == "mask-edit" {
                    use editor_core::masks::{MaskParameter as M, MaskShape};
                    let m = p.add_mask(MaskShape::Ellipse, clip)?.id;
                    p.set_mask_parameter(M::Width, m, clip, 0.45, None)?;
                    p.set_mask_parameter(M::Height, m, clip, 0.6, None)?;
                    p.set_mask_parameter(M::Rotation, m, clip, -15.0, None)?;
                    p.set_mask_parameter(M::Feather, m, clip, 60.0, None)?;
                    p.set_mask_keyframe(M::CenterX, m, clip, start + secs(1.0), -0.15, Easing::EaseInOut)?;
                    p.set_mask_keyframe(M::CenterX, m, clip, start + secs(3.0), 0.15, Easing::Linear)?;
                    mask = Some(m);
                }
                Ok(())
            });
            if let Some(m) = mask { *MASK.lock().unwrap_or_else(|e| e.into_inner()) = Some((clip, m)); }
            editor.seek(start + secs(2.0));
            if name == "mask-edit" { let _ = FOLDED.set(vec!["Motion", "Opacity", "Effects"]); }
            if name == "motion-path" { GRAPHS.store(true, std::sync::atomic::Ordering::Relaxed); }
        }
        "effect-stack" | "keyframes" | "value-graph" | "curve-editor" | "inspector" => {
            let Some((clip, start)) = first_video else { return scene };
            editor.selection = Some(clip);
            let blur = &looks::EFFECT_KINDS[1];
            let vignette = &looks::EFFECT_KINDS[4];
            let (a, b) = (start + secs(1.0), start + secs(3.0));
            editor.edit("Demo", |p| {
                looks::add_effect(p, blur, clip)?;
                let v = looks::add_effect(p, vignette, clip)?;
                looks::set_effect_keyframing(p, true, "intensity", v, clip, a)?;
                looks::set_effect_parameter(p, "intensity", v, clip, 1.6, Some(b))?;
                if name != "effect-stack" {
                    looks::set_keyframe(p, ClipProperty::Scale, clip, a, 1.0, Easing::EaseInOut)?;
                    looks::set_keyframe(p, ClipProperty::Scale, clip, b, 1.4, Easing::Linear)?;
                    looks::set_keyframe(p, ClipProperty::X, clip, b, 0.12, Easing::Linear)?;
                    looks::set_keyframe(p, ClipProperty::Opacity, clip, start + secs(4.0), 0.8, Easing::Hold)?;
                }
                if name == "value-graph" || name == "curve-editor" {
                    // An overshoot: scale goes past 140% and settles back.
                    let bounce = Easing::CubicBezier { x1: 0.3, y1: 0.0, x2: 0.35, y2: 1.45 };
                    looks::set_keyframe_easing(p, ClipProperty::Scale, clip, a, bounce)?;
                    looks::set_keyframe(p, ClipProperty::Scale, clip, start + secs(4.5), 1.2, Easing::EaseOut)?;
                    looks::set_effect_keyframe_easing(p, Easing::EaseInOut, "intensity", v, clip, a)?;
                }
                Ok(())
            });
            editor.seek(if name == "curve-editor" { start + secs(2.0) } else { b });
            if name == "effect-stack" { let _ = FOLDED.set(vec!["Motion", "Opacity"]); }
        }
        "title" | "title-styles" => {
            editor.selection = title;
            if let Some(clip) = editor.project().clip(title.unwrap_or_default()).map(|c| c.start) { editor.seek(clip + secs(1.0)); }
        }
        "key-lines" => {
            let Some((clip, start)) = first_video else { return scene };
            editor.edit("Demo", |p| {
                looks::set_keyframe(p, ClipProperty::Opacity, clip, start + secs(0.5), 1.0, Easing::EaseInOut)?;
                looks::set_keyframe(p, ClipProperty::Opacity, clip, start + secs(2.0), 0.25, Easing::Linear)?;
                looks::set_keyframe(p, ClipProperty::Opacity, clip, start + secs(3.5), 0.8, Easing::Hold)?;
                Ok(())
            });
            editor.set_selection(Some(clip), vec![]);
            editor.seek(start + secs(2.0));
            scene.key_lines = true;
        }
        "detect-beats" | "detect-scenes" => { if let Some((clip, _)) = first_video { editor.selection = Some(clip); } }
        "bins" => {
            editor.apply_change("Demo", |p| {
                use editor_core::bins::{MediaCategory, MediaFilter, MediaLabel, MediaSort};
                let a = p.add_bin("Interviews", None).map_err(|e| e.to_string())?;
                p.add_bin("B-roll", None).map_err(|e| e.to_string())?;
                let sounds = MediaFilter { categories: [MediaCategory::Audio].into_iter().collect(), ..Default::default() };
                p.add_smart_bin("All sound", sounds, MediaSort::default(), None).map_err(|e| e.to_string())?;
                let _ = a;
                let ids: Vec<Id> = p.media.iter().filter(|m| m.kind != MediaKind::Title).map(|m| m.id).collect();
                if let Some(&first) = ids.first() {
                    p.set_label(Some(MediaLabel::Mango), &[first]).map_err(|e| e.to_string())?;
                    p.set_rating(4, &[first]).map_err(|e| e.to_string())?;
                    p.make_subclip(first, Some(editor_core::TimeRange::new(Time::seconds(2.0), Time::seconds(3.0))), "Beach, the wave", None, None)
                        .map_err(|e| e.to_string())?;
                }
                if let Some(&second) = ids.get(1) { p.set_label(Some(MediaLabel::Cerulean), &[second]).map_err(|e| e.to_string())?; }
                Ok(())
            });
        }
        "graphic" | "graphic-styles" => {
            let mut placed = vec![];
            editor.edit("Demo", |p| {
                placed = p.add_template(editor_core::templates::GraphicTemplate::Countdown, None, Time::seconds(1.0), None, false)?;
                Ok(())
            });
            let clip = placed.iter().copied().find(|&i| editor.project().clip(i).is_some_and(|c| c.graphic.as_ref().is_some_and(|g| g.counter.is_some())))
                .or(placed.first().copied());
            editor.selection = clip;
            editor.seek(Time::seconds(3.0));
        }
        "multi-select" => {
            // The first video clip is the primary one; three more on other tracks are selected with it.
            let ids: Vec<Id> = editor.project().tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
            super::multi_select::select(editor, ids.into_iter().step_by(2).collect());
        }
        "mixer" => scene.mixer = true,
        "multicam" => scene.multicam_view = super::multicam::set_up_demo(editor),
        "nested" => { super::nesting::set_up_demo(editor); }
        "markers" | "remix" | "track-keys" => {}
        "audio-effects" => {
            let music = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio).flat_map(|t| &t.clips)
                .find(|c| editor.project().media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Audio)).map(|c| c.id);
            let Some(clip) = music else { return scene };
            editor.selection = Some(clip);
            editor.edit("Demo", |p| {
                let mood = p.add_audio_effect("mood", clip)?;
                p.set_sound_mood("underwater", mood.id, clip)?;
                let eq = p.add_audio_effect("equalizer", clip)?;
                p.set_audio_effect_parameter("low", eq.id, clip, 3.0, None)?;
                p.set_audio_effect_parameter("high", eq.id, clip, -2.5, None)?;
                p.add_audio_effect("compressor", clip)?;
                let de = p.add_audio_effect("deEss", clip)?;
                p.set_audio_effect_enabled(de.id, clip, false)
            });
        }
        "marker" => scene.marker = editor.project().markers.first().map(|m| m.id),
        "captions" => editor.seek(secs(2.5)),
        "analysis" => {
            if let Some((clip, start)) = first_video { editor.selection = Some(clip); editor.seek(start + secs(1.0)); }
            // So the Stabilise, Tracking and Reverse cards show.
            let _ = FOLDED.set(vec!["Motion", "Opacity", "Effects", "Volume", "Fades", "Speed", "Clip", "Transition"]);
        }
        _ => {}
    }
    scene
}
