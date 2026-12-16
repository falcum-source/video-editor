//! Where a window frame's time goes (`DESTINOVA_PROFILE_UI=<frames>`, best with `--demo-large`): each panel's
//! layout and painting is timed (`section`), and the whole frame's processor time (eframe's `cpu_usage`: the app,
//! egui's layout and tessellation). After that many frames the means and worst times are printed and the app quits.

use parking_lot::Mutex;
use std::collections::BTreeMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

struct Measured {
    frames: usize,
    wanted: usize,
    whole: Vec<f32>,
    sections: BTreeMap<&'static str, Vec<Duration>>,
}

static STATE: Mutex<Option<Measured>> = Mutex::new(None);

/// The frames to measure, when measuring.
pub fn wanted() -> Option<usize> {
    static W: OnceLock<Option<usize>> = OnceLock::new();
    *W.get_or_init(|| std::env::var("DESTINOVA_PROFILE_UI").ok()?.parse::<usize>().ok().map(|n| n.max(20)))
}

pub fn on() -> bool { wanted().is_some() }

/// Times `f` as part `name` of this frame (nothing is timed when not measuring).
pub fn section<T>(name: &'static str, f: impl FnOnce() -> T) -> T {
    if !on() { return f(); }
    let started = Instant::now();
    let out = f();
    if let Some(m) = STATE.lock().as_mut() { m.sections.entry(name).or_default().push(started.elapsed()); }
    out
}

/// At the start of each frame, with the last frame's processor time. True once enough frames were measured (the
/// summary has been printed then; the caller closes the window).
pub fn frame_started(cpu_seconds: Option<f32>) -> bool {
    let Some(wanted) = wanted() else { return false };
    let mut s = STATE.lock();
    let m = s.get_or_insert_with(|| Measured { frames: 0, wanted, whole: vec![], sections: BTreeMap::new() });
    m.frames += 1;
    if let Some(c) = cpu_seconds { m.whole.push(c); }
    if m.frames < m.wanted { return false; }
    eprintln!("{}", summary(m));
    true
}

/// "whole frame: mean … ms, 95% … ms" and each section's mean per frame, biggest first. The first tenth of the
/// frames (textures and fonts being made) are left out.
fn summary(m: &Measured) -> String {
    let per_frame = |v: &[Duration]| {
        let skip = (v.len() / 10).min(20);
        let v = &v[skip..];
        let total: f64 = v.iter().map(|d| d.as_secs_f64() * 1000.0).sum();
        let worst = v.iter().map(|d| d.as_secs_f64() * 1000.0).fold(0.0, f64::max);
        (total / (m.frames - skip).max(1) as f64, worst)
    };
    let whole: Vec<Duration> = m.whole.iter().map(|s| Duration::from_secs_f32(*s)).collect();
    let mut lines = vec![super::timeline::profile::summary("whole frame", &whole)];
    let mut parts: Vec<(&str, f64, f64)> = m.sections.iter().map(|(k, v)| { let (mean, worst) = per_frame(v); (*k, mean, worst) }).collect();
    parts.sort_by(|a, b| b.1.total_cmp(&a.1));
    for (name, mean, worst) in parts { lines.push(format!("  {name}: {mean:.2} ms a frame, worst {worst:.2} ms")); }
    lines.join("\n")
}

/// `DESTINOVA_COUNT_FRAMES=<seconds>`: how many frames the window draws while nothing happens (it should draw none
/// once settled: every frame drawn while idle is time the processor and graphics card spend for nothing, and a
/// frame waiting for the screen in the middle of moving the window makes the move jerky). Prints the count over
/// the last half of that time and quits.
pub fn count_idle_frames(drawn: u64) -> bool {
    static START: OnceLock<Option<(f64, Instant)>> = OnceLock::new();
    static HALF: Mutex<Option<u64>> = Mutex::new(None);
    let Some((seconds, start)) = *START.get_or_init(|| std::env::var("DESTINOVA_COUNT_FRAMES").ok()?.parse::<f64>().ok().map(|s| (s, Instant::now()))) else { return false };
    let t = start.elapsed().as_secs_f64();
    let mut half = HALF.lock();
    if t >= seconds / 2.0 && half.is_none() { *half = Some(drawn); }
    if t < seconds { return false; }
    let since = drawn - half.unwrap_or(drawn);
    eprintln!("idle frames: {since} in the last {:.1} s ({:.1} a second)", seconds / 2.0, since as f64 / (seconds / 2.0));
    true
}

/// The summary so far (for measuring without a window, `panel_bench`).
#[allow(dead_code)]
pub fn report() -> Option<String> { STATE.lock().as_ref().map(summary) }

/// "what: frames, mean …, median …, 95% …, max …" (the timeline profile's summary).
#[cfg_attr(not(windows), allow(dead_code))]
pub fn times_summary(what: &str, times: &[Duration]) -> String { super::timeline::profile::summary(what, times) }

#[cfg_attr(not(windows), allow(dead_code))]
/// The whole editor window (the 500-clip demo, 1920×1080, the mouse moving over it and the playhead moving on each
/// frame), without a window: for each frame the time to lay out and paint it (the app's `update`) and egui's
/// tessellation, in ms. What a frame costs the processor before the graphics card draws it; at 165 Hz there are
/// 6 ms. For the self-test and `editor_frame_times`.
pub fn editor_frame_times(frames: usize) -> (Vec<Duration>, Vec<Duration>, usize) {
    use super::editor_screen::EditorScreen;
    use crate::editor::Editor;
    use crate::media::FrameServer;
    let project = crate::store::sized_demo_project(1);
    let editor = Editor::new(std::env::temp_dir().join("destinova-frame-times"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
    let mut screen = EditorScreen::new(editor);
    let (server, waveforms) = (FrameServer::new(), crate::media::waveform::Waveforms::new());
    let ctx = egui::Context::default();
    super::theme::apply(&ctx);
    let size = egui::vec2(1920.0, 1080.0);
    let (mut update, mut tessellate, mut triangles) = (vec![], vec![], 0);
    for n in 0..frames {
        let mut input = egui::RawInput { screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, size)), ..Default::default() };
        // The mouse sweeping across the window (hovering clips, tabs, buttons).
        let x = (n as f32 * 23.0) % size.x;
        let y = 120.0 + (n as f32 * 11.0) % (size.y - 160.0);
        input.events.push(egui::Event::PointerMoved(egui::pos2(x, y)));
        frame_started(None);
        let started = Instant::now();
        let out = ctx.run(input, |ctx| {
            let _ = section("editor screen (all of it)", || screen.ui(ctx, &server, &waveforms, false));
        });
        let laid_out = started.elapsed();
        let meshes = ctx.tessellate(out.shapes, out.pixels_per_point);
        tessellate.push(started.elapsed() - laid_out);
        update.push(laid_out);
        triangles = meshes.iter().map(|m| match &m.primitive { egui::epaint::Primitive::Mesh(m) => m.indices.len() / 3, _ => 0 }).sum();
        screen.step_playhead_for_measuring();
    }
    (update, tessellate, triangles)
}

