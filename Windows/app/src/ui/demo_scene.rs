//! Screens for the build's screenshots, chosen with the environment variable DESTINOVA_DEMO_SCENE when the app
//! starts with `--demo`: "effects" (the Effects tab, a video clip selected), "effect-stack" (a clip with two
//! effects in Effect Controls), "keyframes" (a clip with animated motion and its diamonds on the timeline),
//! "title" (the title selected), "marker" (a marker's window open), "mixer" (the Audio Track Mixer with levels),
//! "multicam" (a multicam clip in the multi-camera view) and "nested" (a compound clip opened).

use crate::editor::looks::{self, ClipProperty};
use crate::editor::Editor;
use editor_core::{Easing, Id, MediaKind, Time, TrackKind};

/// Effect Controls cards that start folded in this screenshot, so what it is about shows.
static FOLDED: std::sync::OnceLock<Vec<&'static str>> = std::sync::OnceLock::new();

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
        "effect-stack" | "keyframes" => {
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
                if name == "keyframes" {
                    looks::set_keyframe(p, ClipProperty::Scale, clip, a, 1.0, Easing::EaseInOut)?;
                    looks::set_keyframe(p, ClipProperty::Scale, clip, b, 1.4, Easing::Linear)?;
                    looks::set_keyframe(p, ClipProperty::X, clip, b, 0.12, Easing::Linear)?;
                    looks::set_keyframe(p, ClipProperty::Opacity, clip, start + secs(4.0), 0.8, Easing::Hold)?;
                }
                Ok(())
            });
            editor.seek(b);
            if name == "effect-stack" { let _ = FOLDED.set(vec!["Motion", "Opacity"]); }
        }
        "title" => {
            editor.selection = title;
            if let Some(clip) = editor.project().clip(title.unwrap_or_default()).map(|c| c.start) { editor.seek(clip + secs(1.0)); }
        }
        "mixer" => scene.mixer = true,
        "multicam" => scene.multicam_view = super::multicam::set_up_demo(editor),
        "nested" => { super::nesting::set_up_demo(editor); }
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
