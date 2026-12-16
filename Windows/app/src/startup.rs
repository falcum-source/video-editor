//! Measuring the app's start (`DESTINOVA_PROFILE_START=1`, best with `--demo-large`): how long from launch to
//! each step (the window made, the project opened, the first frames drawn) and how much memory it holds, printed
//! once a few frames are on screen; then the app quits.

use std::sync::OnceLock;
use std::time::Instant;

static START: OnceLock<Instant> = OnceLock::new();
static ON: OnceLock<bool> = OnceLock::new();

fn on() -> bool { *ON.get_or_init(|| std::env::var_os("DESTINOVA_PROFILE_START").is_some()) }

/// The first thing `main` does.
pub fn begin() { START.get_or_init(Instant::now); }

/// Prints a step's time since launch, and the memory held then (only while measuring).
pub fn mark(step: &str) {
    if !on() { return; }
    let ms = START.get().map_or(0.0, |s| s.elapsed().as_secs_f64() * 1000.0);
    let mb = memory_bytes().map(|b| format!(", {:.0} MB held", b as f64 / 1_048_576.0)).unwrap_or_default();
    eprintln!("start: {step} at {ms:.0} ms{mb}");
}

/// True while measuring: the window then keeps drawing, so the first frames come without anyone moving the mouse.
pub fn measuring() -> bool { on() }

/// Called every frame: after the first few, the summary and quit (only while measuring).
pub fn frame_drawn(n: u64) {
    if !on() { return; }
    // Each of the first frames on its own: a slow one points at work done in the draw instead of before it.
    if n <= 5 { mark(&format!("frame {n} drawn")); }
    if n == 5 {
        mark("fifth frame");
        std::process::exit(0);
    }
}

/// The memory the app holds now (its working set).
pub fn memory_bytes() -> Option<u64> {
    #[cfg(windows)]
    {
        use windows::Win32::System::ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
        use windows::Win32::System::Threading::GetCurrentProcess;
        let mut c = PROCESS_MEMORY_COUNTERS { cb: std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32, ..Default::default() };
        // SAFETY: the counters struct is the size it says, and the handle is this process's own.
        let ok = unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut c, c.cb) }.as_bool();
        ok.then_some(c.WorkingSetSize as u64)
    }
    #[cfg(not(windows))]
    {
        let status = std::fs::read_to_string("/proc/self/status").ok()?;
        let line = status.lines().find(|l| l.starts_with("VmRSS:"))?;
        line.split_whitespace().nth(1)?.parse::<u64>().ok().map(|kb| kb * 1024)
    }
}
