//! Screens for the build's screenshots, chosen with the environment variable DESTINOVA_DEMO_SCENE when the app
//! starts with `--demo`: "effects" (the Effects tab, a video clip selected), "effect-stack" (a clip with two
//! effects in Effect Controls), "keyframes" (a clip with animated motion and its diamonds on the timeline),
//! "title" (the title selected), "marker" (a marker's window open), "mixer" (the Audio Track Mixer with levels),
//! "multicam" (a multicam clip in the multi-camera view), "bins" (bins, labels and a rating in the Project panel), "transcript" (made-up words in the Transcript panel), "workspace-color" and "workspace-audio" (those
//! workspaces), "floating" (the Scopes panel in a window of its own), "maximised" (the timeline maximised with `), "command-palette" (Find a command, "panel" typed), "multi-select" (every other clip selected) and "nested" (a compound clip opened). "value-graph" is
//! "keyframes" with every value's graph open and a custom curve on scale; "curve-editor" also opens scale's curve
//! editor.

use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{Easing, Id, MediaKind, Time, TrackKind};

/// Effect Controls cards that start folded in this screenshot, so what it is about shows.
static FOLDED: std::sync::OnceLock<Vec<&'static str>> = std::sync::OnceLock::new();

/// Whether every animated value's graph starts open ("value-graph" and "curve-editor").
pub fn graphs_open() -> bool { matches!(scene().as_deref(), Some("value-graph" | "curve-editor")) }

/// True once, for scale, in "curve-editor": its curve editor opens.
pub fn open_curve_editor(target: super::keyframes::Target) -> bool {
    static DONE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    target == super::keyframes::Target::Property(ClipProperty::Scale) && scene().as_deref() == Some("curve-editor")
        && !DONE.swap(true, std::sync::atomic::Ordering::Relaxed)
}

fn scene() -> Option<String> { std::env::var("DESTINOVA_DEMO_SCENE").ok() }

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
        "effect-stack" | "keyframes" | "value-graph" | "curve-editor" => {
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
        "title" => {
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
        "multi-select" => {
            // The first video clip is the primary one; three more on other tracks are selected with it.
            let ids: Vec<Id> = editor.project().tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
            super::multi_select::select(editor, ids.into_iter().step_by(2).collect());
        }
        "mixer" => scene.mixer = true,
        "bins" => {
            // Two bins (one inside the other), a sound moved into one, labels and a rating on what stays at the top.
            let ids: Vec<(Id, MediaKind)> = editor.project().media.iter().map(|m| (m.id, m.kind)).collect();
            editor.edit("Demo", |p| {
                let err = |_| editor_core::EditError::NoSuchMedia;
                let shots = p.add_bin("Shots", None).map_err(err)?;
                p.add_bin("B-roll", Some(shots)).map_err(err)?;
                let music = p.add_bin("Music", None).map_err(err)?;
                for (id, kind) in &ids {
                    if *kind == MediaKind::Audio { p.move_to_bin(&[*id], Some(music)).map_err(err)?; }
                }
                if let Some((first, _)) = ids.first() {
                    p.set_label(Some(editor_core::bins::MediaLabel::Mango), &[*first]).map_err(err)?;
                    p.set_rating(4, &[*first]).map_err(err)?;
                }
                if let Some((second, _)) = ids.get(1) { p.set_label(Some(editor_core::bins::MediaLabel::Caribbean), &[*second]).map_err(err)?; }
                Ok(())
            });
        }
        "multicam" => scene.multicam_view = super::multicam::set_up_demo(editor),
        "nested" => { super::nesting::set_up_demo(editor); }
        "markers" => {}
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
