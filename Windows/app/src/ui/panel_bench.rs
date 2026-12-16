//! Measuring the Project panel and Effect Controls with a big project: `cargo test --release -p destinova-studio
//! panel_frame_times -- --ignored --nocapture`. 1,000 media items (in bins, some labelled, a few with markers), and
//! a selected clip with 30 effects and keyframes on every value. Prints each panel's time per frame (layout,
//! painting and egui's tessellation).

use crate::editor::Editor;
use crate::media::FrameServer;
use editor_core::{effects::EFFECTS, ClipProperty, Easing, Id, MediaItem, MediaKind, PlaceMode, Project, Time};
use std::time::{Duration, Instant};

fn big_project() -> (Project, Id) {
    let s = Time::seconds;
    let mut p = Project::new("Big");
    let kinds = [MediaKind::Video, MediaKind::Video, MediaKind::Audio, MediaKind::Image];
    for i in 0..1000 {
        let kind = kinds[i % kinds.len()];
        let mut item = MediaItem::new(&format!("Clip {i:04}"), kind, &format!("clip{i}.mp4"), s(5.0 + (i % 50) as f64));
        if kind == MediaKind::Video { item.width = 1920; item.height = 1080; item.has_audio = true; }
        p.media.push(item);
    }
    let ids: Vec<Id> = p.media.iter().map(|m| m.id).collect();
    for b in 0..5 {
        let bin = p.add_bin(&format!("Bin {b}"), None).unwrap();
        p.move_to_bin(&ids[b * 100..b * 100 + 50], Some(bin)).unwrap();
    }
    p.set_label(Some(editor_core::bins::MediaLabel::Forest), &ids[600..700]).unwrap();
    let v1 = p.tracks[0].id;
    let clip = p.insert(ids[0], v1, Time::ZERO, PlaceMode::Overwrite, false).unwrap().id;
    for k in 0..30 {
        let kind = &EFFECTS[k % EFFECTS.len()];
        let effect = p.add_effect(kind.raw, clip).unwrap().id;
        for param in kind.params {
            p.set_effect_keyframing(true, param.key, effect, clip, Time::ZERO).unwrap();
            for t in 1..6 { let _ = p.set_effect_parameter(param.key, effect, clip, param.min + (param.max - param.min) * t as f64 / 7.0, Some(s(t as f64 * 0.7))); }
        }
    }
    for prop in ClipProperty::ALL {
        for t in 0..6 { let _ = p.set_keyframe(prop, clip, s(t as f64 * 0.8), 0.5 + t as f64 * 0.05, Easing::Linear); }
    }
    (p, clip)
}

fn measure(ctx: &egui::Context, size: egui::Vec2, frames: usize, mut draw: impl FnMut(&mut egui::Ui)) -> (Vec<Duration>, usize) {
    let mut times = vec![];
    let mut triangles = 0;
    for _ in 0..frames {
        let input = egui::RawInput { screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, size)), ..Default::default() };
        let started = Instant::now();
        let out = ctx.run(input, |ctx| { egui::CentralPanel::default().show(ctx, |ui| draw(ui)); });
        let meshes = ctx.tessellate(out.shapes, out.pixels_per_point);
        times.push(started.elapsed());
        triangles = meshes.iter().map(|m| match &m.primitive { egui::epaint::Primitive::Mesh(m) => m.indices.len() / 3, _ => 0 }).sum();
    }
    (times, triangles)
}

#[test]
#[ignore]
fn panel_frame_times() {
    let (project, clip) = big_project();
    let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
    super::multi_select::select_only(&mut editor, clip);
    let frames = FrameServer::new();
    let ctx = egui::Context::default();
    super::theme::apply(&ctx);
    let summary = super::timeline::profile::summary;

    for icons in [false, true] {
        let mut bin = super::media_bin::MediaBin::default();
        bin.set_up_demo(!icons);
        let n = if std::env::var_os("BENCH_BIN").is_some() { 20_000 } else { 120 };
        let (t, tri) = measure(&ctx, egui::vec2(480.0, 800.0), n, |ui| { bin.ui(ui, &mut editor, &frames); });
        eprintln!("{} ({tri} triangles)", summary(if icons { "Project panel, icons, 1000 items" } else { "Project panel, list, 1000 items" }, &t));
    }
    let mut inspector = super::inspector::Inspector::default();
    let n = std::env::var("BENCH_FRAMES").ok().and_then(|v| v.parse().ok()).unwrap_or(120);
    let (t, tri) = measure(&ctx, egui::vec2(420.0, 900.0), n, |ui| inspector.ui(ui, &mut editor, |_, _| {}));
    eprintln!("{} ({tri} triangles)", summary("Effect Controls, 30 effects with keyframes", &t));
}

#[test]
#[ignore]
fn editor_frame_times_with_the_large_demo() {
    let summary = super::timeline::profile::summary;
    let n = std::env::var("BENCH_FRAMES").ok().and_then(|v| v.parse().ok()).unwrap_or(150);
    let (update, tessellate, triangles) = super::frame_profile::editor_frame_times(n);
    let whole: Vec<Duration> = update.iter().zip(&tessellate).map(|(a, b)| *a + *b).collect();
    eprintln!("{}", summary("editor window, 500 clips, update", &update));
    eprintln!("{}", summary("editor window, 500 clips, tessellation", &tessellate));
    eprintln!("{} ({triangles} triangles)", summary("editor window, 500 clips, both", &whole));
    if let Some(r) = super::frame_profile::report() { eprintln!("{r}"); }
}

#[test]
#[ignore]
fn editor_drag_times_with_the_large_demo() {
    use super::frame_profile::{editor_drag_times, Drag};
    let summary = super::timeline::profile::summary;
    for drag in [Drag::Divider, Drag::PanelTab] {
        match editor_drag_times(150, drag) {
            Some((update, tessellate)) => {
                let whole: Vec<Duration> = update.iter().zip(&tessellate).map(|(a, b)| *a + *b).collect();
                eprintln!("{}", summary(&format!("dragging {drag:?}, update"), &update));
                eprintln!("{}", summary(&format!("dragging {drag:?}, both"), &whole));
            }
            None => eprintln!("dragging {drag:?}: not on screen"),
        }
    }
}
