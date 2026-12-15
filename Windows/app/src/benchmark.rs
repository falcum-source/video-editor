//! `DestinovaStudio.exe --benchmark [project folder]`: how fast this PC draws on its graphics card against its
//! processor, for the owner to run on their own machine. Three measurements:
//! 1. the renderer alone, on made-up 1080p and 4K frames of three layers with effects (no files needed);
//! 2. the export: the project's first ten seconds decoded and drawn as an export does (nothing is written);
//! 3. the preview: one frame of the project, at 1280 × 720, drawn again and again.
//!
//! The project is the one named, or the most recently changed one in the projects folder. The results are written
//! to "Destinova Studio benchmark.txt" in Documents\Destinova Studio, shown in a message when it ends, and printed.

use crate::export;
use crate::render::gpu;
use crate::render::LutLibrary;
use editor_core::{Time, TimeRange};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

/// `--benchmark [folder]` anywhere in the arguments: runs it and gives the exit code for `main` to end with.
pub fn run_from_args() -> Option<i32> {
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--benchmark" {
            let folder = args.next().filter(|a| !a.starts_with("--")).map(PathBuf::from);
            let report = run(folder);
            println!("{report}");
            let root = crate::store::Store::in_documents().root;
            let file = root.parent().unwrap_or(&root).join("Destinova Studio benchmark.txt");
            let saved = std::fs::write(&file, &report).is_ok();
            #[cfg(windows)]
            {
                let mut text = report.clone();
                if saved { text += &format!("\n\nSaved in {}", file.display()); }
                rfd::MessageDialog::new().set_title("Destinova Studio benchmark").set_description(text)
                    .set_level(rfd::MessageLevel::Info).show();
            }
            let _ = saved;
            return Some(0);
        }
    }
    None
}

/// The whole benchmark, as text.
pub fn run(folder: Option<PathBuf>) -> String {
    let mut out = vec![format!("Destinova Studio {} benchmark", env!("CARGO_PKG_VERSION"))];
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
    out.push(format!("Processor: {threads} threads"));
    // The renderer alone.
    let card = if gpu::probe::usable() { gpu::headless(false) } else { Err("there is no hardware graphics card, or it failed the safety check (a test drawing in a separate copy of the app)".to_string()) };
    match card {
        Ok(mut r) => {
            if let Some(a) = &r.adapter { out.push(format!("Graphics card: {} ({:?}, {:?})", a.name, a.device_type, a.backend)); }
            out.push(String::new());
            out.push("1. The renderer, made-up frames".into());
            for size in [(1920, 1080), (3840, 2160)] { out.push(format!("   {}", gpu::bench::synthetic(&mut r, size, 5))); }
        }
        Err(e) => {
            out.push(format!("Graphics card: none usable ({e}). Everything is drawn on the processor."));
        }
    }
    // A made-up project, so every machine gives comparable numbers without any files.
    out.push(String::new());
    out.push("2a. Export of a made-up 1080p project, one moving video clip with 5 effects and a colour grade, 10 seconds \
              (drawn; nothing written)".into());
    // (Not in the tests' quick run: it is ten seconds of 1080p.)
    if !cfg!(test) { out.extend(made_up_export().into_iter().map(|l| format!("   {l}"))); }
    // The project.
    let folder = folder.or_else(latest_project);
    let Some(folder) = folder else {
        out.push(String::new());
        out.push("2–3. No project to time the export and preview with: make one, or name its folder after --benchmark.".into());
        return out.join("\n");
    };
    let project = match crate::store::open(&folder) {
        Ok(p) => p,
        Err(e) => { out.push(format!("Couldn't open the project at {}: {e}", folder.display())); return out.join("\n"); }
    };
    let media_folder = crate::store::media_folder(&folder);
    out.push(String::new());
    out.push(format!("Project: \u{201c}{}\u{201d}, {}×{} at {:.2} frames a second, {:.1} s long",
                     project.name, project.settings.width, project.settings.height, project.settings.frame_rate.per_second(),
                     project.duration().as_seconds()));
    out.push(String::new());
    out.push("2. Export of the first 10 seconds (decoded and drawn; nothing written)".into());
    let range = TimeRange::new(Time::ZERO, Time::seconds(10.0).min(project.duration()));
    let mut export_line = |label: &str, card: bool| {
        let gpu = if card {
            match export::card_renderer() {
                Some(g) => Some(g),
                None => { out.push(format!("   {label}: no hardware graphics card")); return; }
            }
        } else { None };
        let media = export::system_media();
        let mut media = match media { Ok(m) => m, Err(e) => { out.push(format!("   {label}: {e}")); return; } };
        match export::time_export(&project, &media_folder, range, &mut *media, gpu) {
            Ok((frames, secs)) => out.push(format!("   {label}: {frames} frames in {secs:.2} s, {:.1} frames a second ({:.1} ms a frame)",
                                                   frames as f64 / secs.max(1e-9), secs * 1000.0 / frames.max(1) as f64)),
            Err(e) => out.push(format!("   {label}: failed: {e}")),
        }
    };
    export_line("Processor", false);
    export_line("Graphics card", true);
    out.push(String::new());
    out.push("3. Preview: one frame of the middle of the project at 1280×720, drawn 20 times".into());
    out.extend(preview(&project, &media_folder).into_iter().map(|l| format!("   {l}")));
    out.join("\n")
}

fn preview(project: &editor_core::Project, folder: &Path) -> Vec<String> {
    let timeline = export::plan::Timeline::new(project);
    let t = Time(project.duration().0 / 2);
    let luts = Arc::new(LutLibrary::for_media_folder(folder));
    let frame = project.settings.frame_rate.frame();
    let (w, h) = (1280u32, 720u32);
    let mut lines = vec![];
    let time = |f: &mut dyn FnMut()| {
        f();
        let start = Instant::now();
        for _ in 0..20 { f(); }
        start.elapsed().as_secs_f64() * 1000.0 / 20.0
    };
    match export::system_media() {
        Ok(mut media) => {
            // Pictures and titles kept between frames, as the preview keeps them.
            let mut kept = export::Kept::default();
            let ms = time(&mut || { export::draw_frame(project, &timeline, folder, luts.clone(), w, h, frame, t, &mut *media, &mut kept); });
            lines.push(format!("Processor: {ms:.1} ms a frame ({:.0} frames a second)", 1000.0 / ms.max(1e-6)));
        }
        Err(e) => lines.push(format!("Processor: {e}")),
    }
    let card = if gpu::probe::usable() { gpu::headless(false) } else { Err("failed the safety check".to_string()) };
    match (card, export::system_media()) {
        (Ok(mut g), Ok(mut media)) => {
            let mut rgba = vec![];
            let mut kept = export::Kept::default();
            let ms = time(&mut || {
                let tex = export::draw_frame_gpu(&mut g, project, &timeline, folder, luts.clone(), w, h, frame, t, &mut *media, &mut kept);
                g.read_rgba(&tex, &mut rgba);
            });
            lines.push(format!("Graphics card: {ms:.1} ms a frame ({:.0} frames a second), read back included", 1000.0 / ms.max(1e-6)));
        }
        (Err(e), _) | (_, Err(e)) => lines.push(format!("Graphics card: {e}")),
    }
    lines
}

/// The made-up project's export, on the processor and on the card.
fn made_up_export() -> Vec<String> {
    use editor_core::{Clip, FrameRate, MediaItem, MediaKind, Project};
    let mut p = Project::new("Benchmark");
    p.settings.width = 1920;
    p.settings.height = 1080;
    p.settings.frame_rate = FrameRate::FPS30;
    let mut item = MediaItem::new("Pattern", MediaKind::Video, "pattern.mp4", Time::seconds(10.0));
    item.width = 1920;
    item.height = 1080;
    let mut clip = Clip::new(item.id, Time::ZERO, Time::seconds(10.0));
    let effect = |kind: &str, values: serde_json::Value| {
        let parameters: serde_json::Map<String, serde_json::Value> = values.as_object().into_iter().flatten()
            .map(|(k, v)| (k.clone(), serde_json::json!({"value": v, "keyframes": []}))).collect();
        serde_json::json!({"kind": kind, "parameters": parameters})
    };
    clip.effects = vec![
        effect("gaussianBlur", serde_json::json!({"radius": 4})),
        effect("vignette", serde_json::json!({"intensity": 0.6, "radius": 1})),
        effect("filmGrain", serde_json::json!({"amount": 0.3, "size": 1.5})),
        effect("rgbSplit", serde_json::json!({"amount": 3, "angle": 0})),
        effect("glow", serde_json::json!({"intensity": 0.4, "radius": 12})),
    ];
    clip.color = serde_json::json!({"exposure": 0.3, "contrast": 1.1, "saturation": 1.2,
                                    "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.7}});
    p.tracks[0].clips.push(clip);
    p.media.push(item);
    let range = TimeRange::new(Time::ZERO, Time::seconds(10.0));
    let mut lines = vec![];
    for card in [false, true] {
        let label = if card { "Graphics card" } else { "Processor" };
        let gpu = if card {
            match export::card_renderer() {
                Some(g) => Some(g),
                None => { lines.push(format!("{label}: no usable hardware graphics card")); continue; }
            }
        } else { None };
        match export::time_export(&p, Path::new("."), range, &mut export::PatternMedia, gpu) {
            Ok((frames, secs)) => lines.push(format!("{label}: {frames} frames in {secs:.2} s, {:.1} frames a second ({:.1} ms a frame)",
                                                     frames as f64 / secs.max(1e-9), secs * 1000.0 / frames.max(1) as f64)),
            Err(e) => lines.push(format!("{label}: failed: {e}")),
        }
    }
    lines
}

/// The most recently changed project in the projects folder.
fn latest_project() -> Option<PathBuf> {
    crate::store::Store::in_documents().list().into_iter().filter(|p| p.problem.is_none())
        .max_by_key(|p| p.modified).map(|p| p.folder)
}

#[cfg(test)]
mod tests {
    #[test]
    fn it_runs_without_a_project_or_a_card() {
        let report = super::run(Some(std::env::temp_dir().join("no-such-destinova-project")));
        assert!(report.contains("benchmark") && report.contains("Couldn't open the project"), "{report}");
    }
}
