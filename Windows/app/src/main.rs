//! Destinova Studio for Windows.
//!
//! `DestinovaStudio.exe --self-test <folder>` tests the media side end to end without a window (src/self_test.rs).
//! `DestinovaStudio.exe --benchmark [project folder]` times the graphics card against the processor (src/benchmark.rs).
//! `DestinovaStudio.exe [--demo | --demo-large | --demo-huge] [--export-dialog] [--screenshot <file.png>] [--size WIDTHxHEIGHT]`
//! `--demo` opens a sample project made in a temporary folder; `--screenshot` saves a picture of the window once it
//! has drawn, then quits (exit code 0, or 1 if anything failed); `--size` sets the window's size (1600x900);
//! `--export-dialog` opens the demo's Export window, for the build's screenshot of it; `--click X,Y` and
//! `--right-click X,Y` press the mouse there (one press every few frames, in order) before the screenshot, to show
//! a menu open. `--demo-large` opens a long demo (500 clips on 12 tracks), `--demo-huge` 2,000 clips; with DESTINOVA_PROFILE_TIMELINE=<frames>
//! set, the timeline scrolls and zooms by itself, prints how long its drawing took, and the app quits.
#![cfg_attr(windows, windows_subsystem = "windows")]

mod analysis;
mod applog;
mod archive;
mod automation;
mod autosave;
mod benchmark;
mod editor;
mod export;
mod import_project;
mod media;
mod prefs;
mod render;
mod render_cache;
mod sample;
mod scopes;
mod self_test;
mod startup;
mod store;
mod ui;
mod update;

use eframe::egui_wgpu::{WgpuConfiguration, WgpuSetup, WgpuSetupCreateNew};
use std::path::PathBuf;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;

#[derive(Debug, PartialEq)]
pub struct Args {
    pub demo: bool,
    /// `--demo-large` (1: 500 clips on 12 tracks) or `--demo-huge` (4: 2,000 clips): a long demo, for measuring the
    /// timeline; 0 for the usual demo.
    pub large: usize,
    pub export_dialog: bool,
    pub screenshot: Option<PathBuf>,
    pub size: (f32, f32),
    pub clicks: Vec<DemoClick>,
    /// A project file opened with the app (double-clicked in Explorer, or dropped on the exe): a `.destinova` archive.
    pub open: Option<PathBuf>,
}

/// A press of the mouse made by `--click` or `--right-click`, at a point of the window, on a frame; or with `press`
/// off (`--hover`), only the pointer moved there, to show what hovering looks like.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DemoClick { pub x: f32, pub y: f32, pub right: bool, pub frame: u32, pub press: bool }

impl Args {
    fn parse(args: impl IntoIterator<Item = String>) -> Result<Args, String> {
        let mut out = Args { demo: false, large: 0, export_dialog: false, screenshot: None, size: (1600.0, 900.0), clicks: vec![], open: None };
        let mut args = args.into_iter();
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--demo" => out.demo = true,
                "--demo-large" => { out.demo = true; out.large = 1; }
                "--demo-huge" => { out.demo = true; out.large = 4; }
                "--export-dialog" => out.export_dialog = true,
                "--screenshot" => out.screenshot = Some(args.next().ok_or("--screenshot needs a file name")?.into()),
                "--size" => {
                    let v = args.next().ok_or("--size needs WIDTHxHEIGHT")?;
                    out.size = parse_size(&v).ok_or_else(|| format!("Not a size: {v} (use e.g. 1600x900)"))?;
                }
                "--click" | "--right-click" | "--hover" => {
                    let v = args.next().ok_or("--click needs X,Y")?;
                    let (x, y) = v.split_once(',').and_then(|(x, y)| Some((x.trim().parse().ok()?, y.trim().parse().ok()?)))
                        .ok_or_else(|| format!("Not a point: {v} (use e.g. 120,40)"))?;
                    let frame = 4 + 4 * out.clicks.len() as u32;
                    out.clicks.push(DemoClick { x, y, right: arg == "--right-click", frame, press: arg != "--hover" });
                }
                // Windows passes a file opened with the app (a double-clicked project archive) as a plain argument.
                other if !other.starts_with('-') && other.to_ascii_lowercase().ends_with(".destinova") => out.open = Some(PathBuf::from(other)),
                _ => {}
            }
        }
        Ok(out)
    }
}

fn parse_size(v: &str) -> Option<(f32, f32)> {
    let (w, h) = v.to_ascii_lowercase().split_once('x').map(|(w, h)| (w.trim().parse::<u32>(), h.trim().parse::<u32>()))?;
    let (w, h) = (w.ok()?, h.ok()?);
    (200..=16_384).contains(&w).then_some(())?;
    (200..=16_384).contains(&h).then_some(())?;
    Some((w as f32, h as f32))
}

fn main() {
    startup::begin();
    if let Some(code) = self_test::run_from_args() { std::process::exit(code); }
    if let Some(code) = benchmark::run_from_args() { std::process::exit(code); }
    if let Some(code) = render::gpu::probe::run_from_args() { std::process::exit(code); }
    let args = match Args::parse(std::env::args().skip(1)) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2);
        }
    };
    let exit_code = Arc::new(AtomicI32::new(0));
    let screenshot_mode = args.screenshot.is_some();
    // The build's screenshots show the defaults, whatever this PC's preferences say.
    if screenshot_mode {
        prefs::use_defaults();
        // The demo isn't the person's project: no backup copies, and no crash note to find next time.
        autosave::turn_off();
    }
    // Tidies up after an update and, once a day, looks for a new build in the background (never for screenshots,
    // and not when the preferences say not to).
    startup::mark("arguments read");
    update::startup(!screenshot_mode && prefs::get().check_updates);
    startup::mark("updates and prefs");
    // This run's log (the last run's is kept for the crash report); not for the build's screenshots.
    if !screenshot_mode { applog::start(); }
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            // Which build this is, in the title bar: "Destinova Studio — build 33".
            .with_title(match update::current_build().number() {
                Some(n) => format!("Destinova Studio — build {n}"),
                None => "Destinova Studio — dev build".to_string(),
            })
            // The app's mark in the title bar and taskbar (assets/icon.svg; the exe's own icon is assets/icon.ico).
            .with_icon(eframe::icon_data::from_png_bytes(include_bytes!("../assets/icon-256.png")).unwrap_or_default())
            .with_app_id("DestinovaStudio")
            .with_inner_size([args.size.0, args.size.1])
            .with_min_inner_size([960.0, 600.0])
            .with_drag_and_drop(true),
        renderer: eframe::Renderer::Wgpu,
        wgpu_options: graphics_setup(),
        // The window's place and size are remembered by Windows itself; nothing of egui's is kept between runs.
        persist_window: false,
        centered: true,
        ..Default::default()
    };
    startup::mark("starting the window");
    let code = exit_code.clone();
    let result = eframe::run_native(
        "Destinova Studio",
        options,
        Box::new(move |cc| Ok(Box::new(ui::StudioApp::new(cc, args, code)))),
    );
    if let Err(e) = result {
        exit_code.store(1, Ordering::SeqCst);
        if !screenshot_mode {
            rfd::MessageDialog::new()
                .set_title("Destinova Studio")
                .set_description(format!("Destinova Studio couldn't start its window: {e}"))
                .set_level(rfd::MessageLevel::Error)
                .show();
        } else {
            eprintln!("Couldn't start the window: {e}");
        }
    }
    // After "Restart to update": the window has closed normally, so the new version can start now.
    update::relaunch_if_pending();
    std::process::exit(exit_code.load(Ordering::SeqCst));
}

/// The picture is drawn on the graphics card through Direct3D 12, with Vulkan and OpenGL as fallbacks. The best
/// card is picked, but a machine without one still starts: Windows' software renderer (WARP, as on GitHub's
/// build machines) is accepted when nothing better is there.
fn graphics_setup() -> WgpuConfiguration {
    let mut create = WgpuSetupCreateNew::default();
    create.instance_descriptor.backends =
        wgpu::Backends::from_env().unwrap_or(wgpu::Backends::DX12 | wgpu::Backends::VULKAN | wgpu::Backends::GL);
    create.power_preference = wgpu::PowerPreference::HighPerformance;
    create.native_adapter_selector = Some(Arc::new(|adapters, surface| {
        adapters
            .iter()
            .filter(|a| surface.is_none_or(|s| a.is_surface_supported(s)))
            .max_by_key(|a| {
                let info = a.get_info();
                adapter_rank(info.device_type, info.backend)
            })
            .cloned()
            .ok_or_else(|| "No graphics adapter can draw this window.".to_string())
    }));
    // egui's own device settings, plus NV12 textures where the card has them: decoded video can then be drawn
    // without a copy through memory (media/windows/card.rs).
    let egui_descriptor = create.device_descriptor.clone();
    create.device_descriptor = Arc::new(move |adapter| {
        let mut d = egui_descriptor(adapter);
        d.required_features |= adapter.features() & (wgpu::Features::TEXTURE_FORMAT_NV12 | wgpu::Features::TEXTURE_FORMAT_16BIT_NORM);
        d
    });
    // At most one frame queued for the screen: what is drawn answers the mouse and keys a frame sooner, which shows
    // on a high-refresh monitor. Vsync stays on (the window draws at the monitor's own rate, 144 or 360 Hz alike):
    // a mode without it would have the window draw as fast as it can while playing. Moving the window repaints it
    // for each move Windows reports, each waiting for the screen; DESTINOVA_FRAME_LATENCY=2 queues one frame more,
    // to compare on a given monitor.
    let latency = std::env::var("DESTINOVA_FRAME_LATENCY").ok().and_then(|v| v.parse::<u32>().ok()).filter(|n| (1..=3).contains(n)).unwrap_or(1);
    WgpuConfiguration { wgpu_setup: WgpuSetup::CreateNew(create), desired_maximum_frame_latency: Some(latency), ..Default::default() }
}

/// Higher is better: a real graphics card before a software one, then Direct3D 12 before Vulkan before OpenGL.
fn adapter_rank(device: wgpu::DeviceType, backend: wgpu::Backend) -> (u8, u8) {
    let d = match device {
        wgpu::DeviceType::DiscreteGpu => 4,
        wgpu::DeviceType::IntegratedGpu => 3,
        wgpu::DeviceType::VirtualGpu => 2,
        wgpu::DeviceType::Other => 1,
        wgpu::DeviceType::Cpu => 0,
    };
    let b = match backend {
        wgpu::Backend::Dx12 => 3,
        wgpu::Backend::Vulkan => 2,
        wgpu::Backend::Gl => 1,
        _ => 0,
    };
    (d, b)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(s: &str) -> Result<Args, String> { Args::parse(s.split_whitespace().map(String::from)) }

    #[test]
    fn arguments() {
        let a = parse("").unwrap();
        assert_eq!(a, Args { demo: false, large: 0, export_dialog: false, screenshot: None, size: (1600.0, 900.0), clicks: vec![], open: None });
        let a = parse("--demo --click 10,20 --right-click 30.5,40").unwrap();
        assert_eq!(a.clicks, vec![DemoClick { x: 10.0, y: 20.0, right: false, frame: 4, press: true }, DemoClick { x: 30.5, y: 40.0, right: true, frame: 8, press: true }]);
        assert!(parse("--click 10").is_err());
        assert!(parse("--demo --export-dialog").unwrap().export_dialog);
        let a = parse("--demo --screenshot shot.png --size 1280x720").unwrap();
        assert!(a.demo);
        assert_eq!(a.screenshot, Some(PathBuf::from("shot.png")));
        assert_eq!(a.size, (1280.0, 720.0));
        assert!(parse("--screenshot").is_err());
        // A double-clicked archive arrives as a plain argument; other loose words are ignored.
        assert_eq!(parse("C:\\Users\\me\\Trip.destinova").unwrap().open, Some(PathBuf::from("C:\\Users\\me\\Trip.destinova")));
        assert_eq!(parse("clip.mp4").unwrap().open, None);
        assert_eq!(parse("--demo X.DESTINOVA").unwrap().open, Some(PathBuf::from("X.DESTINOVA")));
        assert!(parse("--size big").is_err());
        assert!(parse("--size 10x10").is_err());
        assert_eq!(parse("--size 1920X1080").unwrap().size, (1920.0, 1080.0));
    }

    #[test]
    fn real_cards_first_then_direct3d() {
        use wgpu::{Backend, DeviceType};
        assert!(adapter_rank(DeviceType::DiscreteGpu, Backend::Gl) > adapter_rank(DeviceType::IntegratedGpu, Backend::Dx12));
        assert!(adapter_rank(DeviceType::Cpu, Backend::Dx12) > adapter_rank(DeviceType::Cpu, Backend::Vulkan));
        assert!(adapter_rank(DeviceType::IntegratedGpu, Backend::Dx12) > adapter_rank(DeviceType::Cpu, Backend::Dx12));
    }
}
