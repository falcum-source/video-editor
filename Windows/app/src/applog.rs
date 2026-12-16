//! A small log of what the app did, for finding out what went wrong after a crash: when it started, the messages it
//! showed the person (they are the errors that matter), and a panic's words and where it happened. Kept in
//! `%LOCALAPPDATA%\Destinova Studio\logs\app.log`; at each start the last run's log becomes `app.previous.log`, which
//! the start page shows after a crash. A log that can't be written is no reason to stop, so nothing here fails.

use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Instant;

static LOG: Mutex<Option<(std::fs::File, Instant)>> = Mutex::new(None);
/// The longest a log grows before what follows is left out (a run that loops on an error shouldn't fill the disk).
const MAX_BYTES: u64 = 2 * 1024 * 1024;

pub fn folder() -> Option<PathBuf> { dirs::data_local_dir().map(|d| d.join("Destinova Studio").join("logs")) }
fn current() -> Option<PathBuf> { folder().map(|f| f.join("app.log")) }
pub fn previous_file() -> Option<PathBuf> { folder().map(|f| f.join("app.previous.log")) }

/// Starts this run's log (the last run's is kept as the previous one) and writes panics into it.
pub fn start() {
    let (Some(dir), Some(file), Some(prev)) = (folder(), current(), previous_file()) else { return };
    let _ = std::fs::create_dir_all(&dir);
    let _ = std::fs::rename(&file, &prev);
    let Ok(f) = std::fs::File::create(&file) else { return };
    if let Ok(mut log) = LOG.lock() { *log = Some((f, Instant::now())); }
    line(&format!("Destinova Studio {} started ({} {})", env!("CARGO_PKG_VERSION"), std::env::consts::OS, std::env::consts::ARCH));
    let before = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let thread = std::thread::current().name().unwrap_or("unnamed").to_string();
        line(&format!("PANIC on thread {thread}: {info}\n{}", std::backtrace::Backtrace::force_capture()));
        before(info);
    }));
}

/// One line, after the seconds since the start.
pub fn line(text: &str) {
    let Ok(mut guard) = LOG.lock() else { return };
    let Some((file, started)) = guard.as_mut() else { return };
    if file.metadata().map(|m| m.len()).unwrap_or(0) > MAX_BYTES { return; }
    let _ = writeln!(file, "[{:>9.1}s] {text}", started.elapsed().as_secs_f64());
    let _ = file.flush();
}

/// The last run's log, its last `lines` lines (for the crash report); None when there is none.
pub fn previous(lines: usize) -> Option<String> {
    let text = std::fs::read_to_string(previous_file()?).ok()?;
    Some(tail(&text, lines))
}

/// The last `lines` lines of a text.
fn tail(text: &str, lines: usize) -> String {
    let all: Vec<&str> = text.lines().collect();
    all[all.len().saturating_sub(lines)..].join("\n")
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_report_shows_the_end_of_the_log() {
        assert_eq!(super::tail("a\nb\nc\n", 2), "b\nc");
        assert_eq!(super::tail("a", 5), "a");
        assert_eq!(super::tail("", 5), "");
    }
}
