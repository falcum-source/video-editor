//! Trying the graphics card before trusting it. A driver that crashes (an access violation inside it) takes the
//! whole app down, and nothing inside the app can catch that. So the first time the card renderer is wanted, the
//! app runs a copy of itself (`--gpu-probe`) that draws a test frame on the card and compares it with the
//! processor's; only if that copy finishes cleanly is the card used. The answer is kept per app version and card
//! (driver included), so the probe runs once after each update or driver change.

use super::{bench, headless};
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// `--gpu-probe` in the arguments: the probe itself. 0: the card draws as the processor does; 1: it draws
/// differently; 2: no usable card.
pub fn run_from_args() -> Option<i32> {
    if !std::env::args().skip(1).any(|a| a == "--gpu-probe") { return None; }
    let Ok(mut r) = headless(false) else { return Some(2) };
    let (_, _, worst) = bench::measure(&mut r, (256, 144), 1);
    Some(if worst <= 3 { 0 } else { 1 })
}

/// Whether the card renderer can be used on this machine (asked once per run; the probe at most once per app
/// version and card).
pub fn usable() -> bool {
    static ANSWER: OnceLock<bool> = OnceLock::new();
    *ANSWER.get_or_init(|| {
        // The tests use the card directly (and their own binary can't be run as the app).
        if cfg!(test) { return true; }
        let Some(card) = card_key() else { return false };
        let key = format!("{} {card}", env!("CARGO_PKG_VERSION"));
        let file = answers_file();
        let mut answers: std::collections::HashMap<String, bool> = file.as_ref()
            .and_then(|f| std::fs::read_to_string(f).ok())
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        if let Some(a) = answers.get(&key) { return *a; }
        let ok = run_probe();
        answers.insert(key, ok);
        if let Some(f) = file {
            if let Some(dir) = f.parent() { let _ = std::fs::create_dir_all(dir); }
            let _ = std::fs::write(f, serde_json::to_string(&answers).unwrap_or_default());
        }
        ok
    })
}

/// The card the renderer would use, with its driver, without making a device.
fn card_key() -> Option<String> {
    let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
        backends: wgpu::Backends::DX12 | wgpu::Backends::VULKAN | wgpu::Backends::METAL,
        ..Default::default()
    });
    let adapter = super::engine::pollster_free_wait(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance, ..Default::default()
    })).ok()?;
    let i = adapter.get_info();
    if i.device_type == wgpu::DeviceType::Cpu { return None; }
    Some(format!("{} {:?} {} {} {}", i.name, i.backend, i.vendor, i.driver, i.driver_info))
}

fn answers_file() -> Option<PathBuf> {
    Some(dirs::cache_dir()?.join("Destinova Studio").join("graphics-card-probe.json"))
}

/// Runs the probe in a copy of the app; false if it crashes, draws differently or takes over a minute.
fn run_probe() -> bool {
    let Ok(exe) = std::env::current_exe() else { return false };
    let Ok(mut child) = std::process::Command::new(exe).arg("--gpu-probe")
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null())
        .spawn() else { return false };
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.code() == Some(0),
            Ok(None) if start.elapsed() < Duration::from_secs(60) => std::thread::sleep(Duration::from_millis(50)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
    }
}
