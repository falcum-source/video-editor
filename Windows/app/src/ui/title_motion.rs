//! Motion presets for titles: how a title comes in and goes out, picked from tiles that play the movement when the
//! pointer is over them (Premiere's and CapCut's text animations). Each preset is the core's title animation
//! (`TitleAnimation`: an in style, an out style and their times), so the picture and the export draw it as usual;
//! picking one sets it on every selected title in one undo step. The look (font, colours) stays.

use super::theme;
use crate::editor::{looks, Editor};
use editor_core::{Clip, EditError, Id, Project, Time};
use egui::{Color32, Rect, Sense};
use serde_json::json;

/// A ready-made movement.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MotionPreset {
    pub name: &'static str,
    /// The saved names of the in and out styles (`TextAnimationStyle`, `TextOutStyle`).
    pub in_style: &'static str,
    pub out_style: &'static str,
    pub in_seconds: f64,
    pub out_seconds: f64,
}

pub const PRESETS: [MotionPreset; 10] = [
    MotionPreset { name: "Still", in_style: "none", out_style: "none", in_seconds: 0.3, out_seconds: 0.2 },
    MotionPreset { name: "Fade", in_style: "fade", out_style: "fade", in_seconds: 0.4, out_seconds: 0.3 },
    MotionPreset { name: "Typewriter", in_style: "typewriter", out_style: "fade", in_seconds: 1.2, out_seconds: 0.2 },
    MotionPreset { name: "Slide up", in_style: "slideUp", out_style: "slideDown", in_seconds: 0.45, out_seconds: 0.3 },
    MotionPreset { name: "Word pop", in_style: "wordPop", out_style: "fade", in_seconds: 0.2, out_seconds: 0.2 },
    MotionPreset { name: "Kinetic", in_style: "punch", out_style: "pop", in_seconds: 0.12, out_seconds: 0.15 },
    MotionPreset { name: "Bounce", in_style: "bounce", out_style: "fade", in_seconds: 0.5, out_seconds: 0.2 },
    MotionPreset { name: "Pop", in_style: "pop", out_style: "pop", in_seconds: 0.25, out_seconds: 0.15 },
    MotionPreset { name: "Zoom in", in_style: "scaleUp", out_style: "fade", in_seconds: 0.35, out_seconds: 0.25 },
    MotionPreset { name: "Karaoke", in_style: "karaoke", out_style: "fade", in_seconds: 0.15, out_seconds: 0.1 },
];

/// The preset a title's animation is, if it is one.
pub fn preset_of(clip: &Clip) -> Option<usize> {
    let a = looks::title_animation(clip.title.as_ref()?);
    let style = |k: &str| a.get(k).and_then(|v| v.as_str()).unwrap_or("none").to_string();
    let secs = |k: &str| a.get(k).and_then(|v| v.as_i64()).map_or(0.0, |f| Time(f).as_seconds());
    let near = |x: f64, y: f64| (x - y).abs() < 0.005;
    PRESETS.iter().position(|m| {
        style("inStyle") == m.in_style && style("outStyle") == m.out_style
            && (m.in_style == "none" || near(secs("inDuration"), m.in_seconds))
            && (m.out_style == "none" || near(secs("outDuration"), m.out_seconds))
    })
}

/// Puts a preset on title clips (others are left); refused as a whole when none is a title.
pub fn apply(p: &mut Project, ids: &[Id], preset: &MotionPreset) -> Result<(), EditError> {
    let titles: Vec<Id> = ids.iter().copied().filter(|id| p.clip(*id).is_some_and(|c| c.title.is_some())).collect();
    if titles.is_empty() { return Err(EditError::WrongTrackKind); }
    for id in titles {
        let content = p.clip(id).and_then(|c| c.title.clone()).ok_or(EditError::NoSuchClip)?;
        let mut animation = looks::title_animation(&content);
        animation["inStyle"] = json!(preset.in_style);
        animation["outStyle"] = json!(preset.out_style);
        animation["inDuration"] = json!(Time::seconds(preset.in_seconds));
        animation["outDuration"] = json!(Time::seconds(preset.out_seconds));
        looks::set_title(p, id, &json!({ "animation": animation }))?;
    }
    Ok(())
}

// MARK: The tiles

/// How one word of a tile's sample looks at a moment of the preset's loop: shown or not, how see-through, how far
/// moved up (in tile heights) and how large.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct WordState { pub alpha: f32, pub rise: f32, pub scale: f32, pub lit: bool }

const SHOWN: WordState = WordState { alpha: 1.0, rise: 0.0, scale: 1.0, lit: false };

/// The loop a tile plays: coming in, held, going out, a pause.
pub const LOOP_SECONDS: f64 = 2.4;

/// Where each word of `words` is in the loop at `t` seconds (an approximation of the renderer's, for the tiles).
pub fn tile_state(preset: &MotionPreset, words: usize, t: f64) -> Vec<WordState> {
    let t = t.rem_euclid(LOOP_SECONDS);
    let out_at = LOOP_SECONDS - 0.5 - preset.out_seconds;
    let ease = |x: f64| { let x = x.clamp(0.0, 1.0); 1.0 - (1.0 - x).powi(3) } as f32;
    let per_word = matches!(preset.in_style, "typewriter" | "wordPop" | "karaoke" | "punch");
    (0..words).map(|w| {
        // Word by word: each starts after the one before (typewriter spreads the whole in-time over the words).
        let start = if !per_word { 0.0 } else if preset.in_style == "typewriter" { preset.in_seconds * w as f64 / words.max(1) as f64 } else { 0.25 * w as f64 };
        let length = if preset.in_style == "typewriter" { preset.in_seconds / words.max(1) as f64 } else { preset.in_seconds };
        let k = if preset.in_style == "none" { 1.0 } else { ease((t - start) / length.max(0.01)) };
        let before = t < start;
        let mut s = SHOWN;
        match preset.in_style {
            "fade" => s.alpha = k,
            "slideUp" => { s.alpha = k; s.rise = -(1.0 - k) * 0.35; }
            "pop" | "wordPop" => { s.alpha = if before { 0.0 } else { 1.0 }; s.scale = 0.6 + 0.4 * k + 0.12 * (k * std::f32::consts::PI).sin(); }
            "scaleUp" => { s.alpha = k; s.scale = 0.3 + 0.7 * k; }
            "bounce" => { s.alpha = k.min(1.0); s.rise = -(1.0 - k) * 0.4 + 0.08 * (k * 3.0 * std::f32::consts::PI).sin() * (1.0 - k); }
            "typewriter" => s.alpha = if before || k < 0.5 { 0.0 } else { 1.0 },
            "punch" => { s.alpha = if before { 0.0 } else { 1.0 }; s.scale = 1.0 + 0.6 * (1.0 - k); }
            "karaoke" => { s.lit = !before && k > 0.3; }
            _ => {}
        }
        // Going out, all words together.
        if t > out_at && preset.out_style != "none" {
            let o = ease((t - out_at) / preset.out_seconds.max(0.01));
            match preset.out_style {
                "fade" => s.alpha *= 1.0 - o,
                "pop" => { s.scale *= 1.0 + 0.2 * o; s.alpha *= 1.0 - o; }
                "slideDown" => { s.rise += 0.35 * o; s.alpha *= 1.0 - o; }
                _ => {}
            }
        }
        if t > LOOP_SECONDS - 0.5 && preset.out_style != "none" { s.alpha = 0.0; }
        s
    }).collect()
}

/// One tile: a small dark frame with "Your title" in it, playing the preset while the pointer is over it (its
/// settled look otherwise), the preset's name under it.
fn tile(ui: &mut egui::Ui, preset: &MotionPreset, on: bool, width: f32) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, 56.0), Sense::click());
    let frame = Rect::from_min_size(rect.min, egui::vec2(width, 40.0));
    let p = ui.painter();
    p.rect_filled(frame, theme::RADIUS, if r.hovered() { theme::HOVER } else { theme::MONITOR });
    p.rect_stroke(frame, theme::RADIUS, egui::Stroke::new(1.0_f32, if on { theme::ACCENT } else { *theme::LINE }), egui::StrokeKind::Inside);
    let words = ["Your", "title"];
    let t = if r.hovered() { ui.ctx().request_repaint(); ui.input(|i| i.time) } else { 1.4 };
    let states = tile_state(preset, words.len(), t);
    let painter = p.with_clip_rect(frame);
    let font = |scale: f32| theme::bold(13.0 * scale);
    let widths: Vec<f32> = words.iter().map(|w| painter.layout_no_wrap(w.to_string(), font(1.0), Color32::WHITE).size().x).collect();
    let gap = 5.0;
    let total = widths.iter().sum::<f32>() + gap * (words.len() - 1) as f32;
    let mut x = frame.center().x - total / 2.0;
    for ((word, w), s) in words.iter().zip(&widths).zip(&states) {
        let colour = if s.lit { theme::AMBER } else { Color32::WHITE };
        let centre = egui::pos2(x + w / 2.0, frame.center().y + s.rise * frame.height());
        if s.alpha > 0.01 {
            painter.text(centre, egui::Align2::CENTER_CENTER, *word, font(s.scale.max(0.1)), colour.gamma_multiply(s.alpha.clamp(0.0, 1.0)));
        }
        x += w + gap;
    }
    p.text(egui::pos2(rect.center().x, rect.max.y - 7.0), egui::Align2::CENTER_CENTER, preset.name,
        egui::FontId::proportional(theme::SMALL_SIZE), if on { Color32::WHITE } else { *theme::TEXT_DIM });
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, on, format!("{} title motion", preset.name)));
    r.on_hover_text(format!("{}: in {}, out {}", preset.name, preset.in_style, preset.out_style))
}

/// The presets as tiles, four to a row, in the title's Effect Controls. A click sets it on the selected titles.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, locked: bool) {
    ui.add_space(2.0);
    ui.label(egui::RichText::new("Motion presets").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    let current = preset_of(clip);
    let columns = 4;
    let gap = ui.spacing().item_spacing.x;
    let width = ((ui.available_width() - gap * (columns as f32 - 1.0)) / columns as f32).max(54.0);
    let mut chosen = None;
    ui.add_enabled_ui(!locked, |ui| {
        for (row, presets) in PRESETS.chunks(columns).enumerate() {
            ui.horizontal(|ui| {
                for (k, preset) in presets.iter().enumerate() {
                    let n = row * columns + k;
                    if tile(ui, preset, current == Some(n), width).clicked() { chosen = Some(n); }
                }
            });
        }
    });
    if let Some(n) = chosen {
        let mut ids = editor.selected_ids();
        if !ids.contains(&clip.id) { ids.push(clip.id); }
        editor.edit(&format!("Title motion: {}", PRESETS[n].name), |p| apply(p, &ids, &PRESETS[n]));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{PlaceMode, TitleContent};

    #[test]
    fn a_preset_sets_the_animation_and_is_recognised() {
        let mut p = Project::new("Motion");
        let v1 = p.tracks[0].id;
        let a = p.insert_title(&TitleContent::default(), v1, Time::ZERO, Time::seconds(4.0), PlaceMode::NearestFree).unwrap().id;
        let b = p.insert_title(&TitleContent::default(), v1, Time::seconds(5.0), Time::seconds(4.0), PlaceMode::NearestFree).unwrap().id;
        assert_eq!(preset_of(p.clip(a).unwrap()), Some(0), "a new title is still");
        apply(&mut p, &[a, b], &PRESETS[2]).unwrap();
        for id in [a, b] {
            let clip = p.clip(id).unwrap();
            assert_eq!(preset_of(clip), Some(2));
            let anim = &clip.title.as_ref().unwrap()["animation"];
            assert_eq!((anim["inStyle"].as_str(), anim["outStyle"].as_str()), (Some("typewriter"), Some("fade")));
            assert_eq!(anim["inDuration"], json!(Time::seconds(1.2)));
        }
        // The renderer reads it the same way.
        let read = crate::render::look::TitleAnimation::read(p.clip(a).unwrap().title.as_ref());
        assert_eq!(read.in_style, crate::render::look::TitleIn::Typewriter);
        // A slightly changed time is no preset any more.
        let mut t = p.clip(a).unwrap().title.clone().unwrap();
        t["animation"]["inDuration"] = json!(Time::seconds(2.0));
        looks::set_title(&mut p, a, &t).unwrap();
        assert_eq!(preset_of(p.clip(a).unwrap()), None);
        assert!(apply(&mut p, &[Id::new()], &PRESETS[1]).is_err());
        assert!(p.problems().is_empty());
    }

    #[test]
    fn tiles_come_in_hold_and_go_out() {
        for preset in &PRESETS {
            let held = tile_state(preset, 2, 1.4);
            assert!(held.iter().all(|s| s.alpha > 0.99 && (s.scale - 1.0).abs() < 0.05 && s.rise.abs() < 0.02 || preset.in_style == "karaoke"), "{}", preset.name);
            if preset.out_style != "none" {
                assert!(tile_state(preset, 2, LOOP_SECONDS - 0.2).iter().all(|s| s.alpha < 0.01), "{} goes out", preset.name);
            }
        }
        // Word by word: the second word comes after the first.
        let pop = tile_state(&PRESETS[4], 2, 0.1);
        assert!(pop[0].alpha > 0.5 && pop[1].alpha < 0.5);
        let typed = tile_state(&PRESETS[2], 2, 0.4);
        assert!(typed[0].alpha > 0.5 && typed[1].alpha < 0.5);
    }
}
