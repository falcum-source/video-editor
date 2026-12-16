//! Backup copies of the open project, and finding out that the app didn't close properly.
//!
//! - The project itself is saved moments after every change (`Editor`'s saver). Besides that, every so many minutes
//!   after a change (Preferences → General) a copy of it goes into the project's `Auto-Save` folder, as Premiere
//!   does; the newest few are kept. A copy is a whole `project.json`, so it opens like any project.
//! - While a project is open, a small note says which (`%LOCALAPPDATA%\Destinova Studio\Open projects\<process
//!   id>.json`); a proper close removes it. Found at the next start while that process isn't running, it means the
//!   app crashed or was killed: the start page then offers to reopen that project, or to go back to its newest copy
//!   (`restore`).

use editor_core::Project;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// The folder in a project's folder that holds its copies.
pub const FOLDER: &str = "Auto-Save";

/// Off for the build's screenshots and for tests: they open and drop projects that aren't the person's.
static OFF: AtomicBool = AtomicBool::new(cfg!(test));

pub fn turn_off() { OFF.store(true, Ordering::Relaxed); }

fn on() -> bool { !OFF.load(Ordering::Relaxed) }

// MARK: Copies

/// One backup copy and when it was made.
#[derive(Clone, Debug, PartialEq)]
pub struct Backup {
    pub file: PathBuf,
    pub made: SystemTime,
}

/// A copy's name: when it was made (UTC), so they sort by time: `project-2026-12-15-220700.json`.
fn backup_name(at: SystemTime) -> String {
    let secs = at.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    let (days, rest) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    // Days since 1970 to a date (Howard Hinnant's civil_from_days).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("project-{year:04}-{month:02}-{day:02}-{:02}{:02}{:02}.json", rest / 3600, rest / 60 % 60, rest % 60)
}

/// The project's copies, newest first.
pub fn backups(project_folder: &Path) -> Vec<Backup> {
    let Ok(entries) = std::fs::read_dir(project_folder.join(FOLDER)) else { return vec![] };
    let mut out: Vec<Backup> = entries.flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("project-") && e.path().extension().is_some_and(|x| x == "json"))
        .map(|e| Backup { made: e.metadata().and_then(|m| m.modified()).unwrap_or(UNIX_EPOCH), file: e.path() })
        .collect();
    // By name, which is the time it was made; a copy made twice in a second keeps one name.
    out.sort_by(|a, b| b.file.file_name().cmp(&a.file.file_name()));
    out
}

/// Writes a copy of the project and deletes the oldest beyond `keep`. Gives the copy's file.
pub fn write_backup(project_folder: &Path, project: &Project, keep: u32) -> Result<PathBuf, String> {
    let dir = project_folder.join(FOLDER);
    std::fs::create_dir_all(&dir).map_err(|e| format!("Couldn't make the Auto-Save folder: {e}"))?;
    let file = dir.join(backup_name(SystemTime::now()));
    let temp = file.with_extension("json.saving");
    std::fs::write(&temp, project.encode()).map_err(|e| format!("Couldn't write a backup copy: {e}"))?;
    std::fs::rename(&temp, &file).map_err(|e| format!("Couldn't write a backup copy: {e}"))?;
    for old in backups(project_folder).into_iter().skip(keep.max(1) as usize) { let _ = std::fs::remove_file(old.file); }
    Ok(file)
}

/// Makes a copy the project again: the project as it is now is kept as a copy first (so going back can be undone
/// by restoring that one), then the copy becomes `project.json`. Checks the copy opens before touching anything.
pub fn restore(project_folder: &Path, backup: &Path) -> Result<(), String> {
    let text = std::fs::read_to_string(backup).map_err(|e| format!("Couldn't read the backup copy: {e}"))?;
    Project::decode(&text).map_err(|_| "The backup copy is damaged and can't be opened.".to_string())?;
    let current = project_folder.join(crate::store::PROJECT_FILE);
    if let Ok(now) = std::fs::read_to_string(&current) {
        let keep = project_folder.join(FOLDER).join(format!("before-restore-{}", backup_name(SystemTime::now())));
        let _ = std::fs::create_dir_all(project_folder.join(FOLDER));
        std::fs::write(keep, now).map_err(|e| format!("Couldn't keep the project as it is: {e}"))?;
    }
    let temp = current.with_extension("json.saving");
    std::fs::write(&temp, text).map_err(|e| format!("Couldn't write the project: {e}"))?;
    std::fs::rename(&temp, &current).map_err(|e| format!("Couldn't write the project: {e}"))
}

/// When to make the next copy: so many minutes after the first change since the last one.
#[derive(Debug, Default)]
pub struct BackupClock {
    due: Option<std::time::Instant>,
}

impl BackupClock {
    /// A change was made: a copy is due in `minutes` (0: never), unless one already is.
    pub fn changed(&mut self, minutes: u32) {
        if minutes == 0 { self.due = None; return; }
        self.due.get_or_insert_with(|| std::time::Instant::now() + Duration::from_secs(u64::from(minutes) * 60));
    }

    /// Whether a copy is due now; then the clock waits for the next change.
    pub fn take_due(&mut self) -> bool {
        match self.due {
            Some(at) if std::time::Instant::now() >= at => { self.due = None; true }
            _ => false,
        }
    }

    /// How long until the next copy, to wake the window then.
    pub fn wait(&self) -> Option<Duration> { self.due.map(|at| at.saturating_duration_since(std::time::Instant::now())) }
}

// MARK: Crashes

fn notes_dir() -> Option<PathBuf> { dirs::data_local_dir().map(|d| d.join("Destinova Studio").join("Open projects")) }

/// Each running copy of the app keeps its own note, named by its process id, so a second copy opened beside the
/// first neither takes the first's open project for a crash nor removes its note.
fn note_file(pid: u32) -> Option<PathBuf> { notes_dir().map(|d| d.join(format!("{pid}.json"))) }

/// A project is open now.
pub fn mark_open(project_folder: &Path) {
    if !on() { return; }
    let Some(file) = note_file(std::process::id()) else { return };
    if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
    let note = serde_json::json!({ "folder": project_folder, "pid": std::process::id() });
    let _ = std::fs::write(file, note.to_string());
}

/// The project was closed properly.
pub fn mark_closed() {
    if !on() { return; }
    if let Some(file) = note_file(std::process::id()) { let _ = std::fs::remove_file(file); }
}

/// At start: the project that was open when a copy of the app last stopped without closing properly, if its
/// folder is still there. Notes of copies still running are left alone; the crashed ones are used up.
pub fn take_crashed() -> Option<PathBuf> {
    if !on() { return None; }
    let entries = std::fs::read_dir(notes_dir()?).ok()?;
    let mut found: Option<(SystemTime, PathBuf)> = None;
    for entry in entries.flatten() {
        let file = entry.path();
        let note: Option<serde_json::Value> = std::fs::read_to_string(&file).ok().and_then(|t| serde_json::from_str(&t).ok());
        let pid = note.as_ref().and_then(|n| n.get("pid")).and_then(|p| p.as_u64()).map(|p| p as u32);
        if pid.is_some_and(|p| p != std::process::id() && still_running(p)) { continue; }
        let _ = std::fs::remove_file(&file);
        let folder = note.as_ref().and_then(|n| n.get("folder")).and_then(|f| f.as_str()).map(PathBuf::from);
        let when = entry.metadata().and_then(|m| m.modified()).unwrap_or(UNIX_EPOCH);
        // Of several, the one opened last.
        if let Some(folder) = folder.filter(|f| f.is_dir()) {
            if found.as_ref().is_none_or(|(t, _)| when > *t) { found = Some((when, folder)); }
        }
    }
    found.map(|(_, f)| f)
}

/// Whether a process with this id is running and is this app (an id can be reused by another program).
#[cfg(windows)]
fn still_running(pid: u32) -> bool {
    use windows::core::PWSTR;
    use windows::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
    use windows::Win32::System::Threading::{GetExitCodeProcess, OpenProcess, QueryFullProcessImageNameW,
        PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION};
    // SAFETY: the handle is checked before use and closed once; the buffer outlives the call that fills it.
    unsafe {
        let Ok(handle) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return false };
        let mut code = 0u32;
        let alive = GetExitCodeProcess(handle, &mut code).is_ok() && code == STILL_ACTIVE.0 as u32;
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let named = QueryFullProcessImageNameW(handle, PROCESS_NAME_WIN32, PWSTR(buf.as_mut_ptr()), &mut len).is_ok();
        let _ = CloseHandle(handle);
        if !alive { return false; }
        if !named { return true; }
        let path = PathBuf::from(String::from_utf16_lossy(&buf[..len as usize]));
        same_program(&path)
    }
}

#[cfg(not(windows))]
fn still_running(pid: u32) -> bool {
    match std::fs::read_link(format!("/proc/{pid}/exe")) {
        Ok(path) => same_program(&path),
        Err(_) => Path::new(&format!("/proc/{pid}")).exists(),
    }
}

/// Whether an exe is this app (by its file name).
fn same_program(exe: &Path) -> bool {
    let ours = std::env::current_exe().ok().and_then(|e| e.file_name().map(|n| n.to_ascii_lowercase()));
    ours.is_none_or(|o| exe.file_name().map(|n| n.to_ascii_lowercase()) == Some(o))
}

/// "3 minutes ago", for the start page.
pub fn ago(when: SystemTime) -> String {
    let secs = SystemTime::now().duration_since(when).unwrap_or_default().as_secs();
    match secs {
        0..=59 => "less than a minute ago".into(),
        60..=119 => "a minute ago".into(),
        120..=3599 => format!("{} minutes ago", secs / 60),
        3600..=7199 => "an hour ago".into(),
        7200..=86_399 => format!("{} hours ago", secs / 3600),
        _ => format!("{} days ago", secs / 86_400),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("destinova-autosave-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn names_sort_by_time() {
        assert_eq!(backup_name(UNIX_EPOCH), "project-1970-01-01-000000.json");
        let t = UNIX_EPOCH + Duration::from_secs(1_797_372_427); // 2026-12-15 22:07:07 UTC
        assert_eq!(backup_name(t), "project-2026-12-15-220707.json");
        assert!(backup_name(t) < backup_name(t + Duration::from_secs(1)));
    }

    #[test]
    fn keeps_the_newest_and_restores_one() {
        let folder = temp("keep");
        let mut p = Project::new("First");
        std::fs::write(folder.join(crate::store::PROJECT_FILE), p.encode()).unwrap();
        let dir = folder.join(FOLDER);
        std::fs::create_dir_all(&dir).unwrap();
        // Older copies, by name.
        for i in 0..4 { std::fs::write(dir.join(format!("project-2020-01-01-00000{i}.json")), p.encode()).unwrap(); }
        p.name = "Newest".into();
        let newest = write_backup(&folder, &p, 3).unwrap();
        let list = backups(&folder);
        assert_eq!(list.len(), 3);
        assert_eq!(list[0].file, newest);
        assert!(!dir.join("project-2020-01-01-000000.json").exists());

        restore(&folder, &newest).unwrap();
        assert_eq!(crate::store::open(&folder).unwrap().name, "Newest");
        // The project as it was is kept, and isn't counted as a copy.
        assert!(std::fs::read_dir(&dir).unwrap().flatten().any(|e| e.file_name().to_string_lossy().starts_with("before-restore-")));
        assert_eq!(backups(&folder).len(), 3);

        std::fs::write(dir.join("project-2030-01-01-000000.json"), "not a project").unwrap();
        assert!(restore(&folder, &dir.join("project-2030-01-01-000000.json")).is_err());
        assert_eq!(crate::store::open(&folder).unwrap().name, "Newest");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn this_process_is_running_and_a_finished_one_isnt() {
        assert!(still_running(std::process::id()));
        let mut child = std::process::Command::new(std::env::current_exe().unwrap()).arg("--list").spawn().unwrap();
        let pid = child.id();
        let _ = child.wait();
        assert!(!still_running(pid));
    }

    #[test]
    fn the_clock_waits_for_a_change() {
        let mut c = BackupClock::default();
        assert!(!c.take_due());
        c.changed(0);
        assert!(c.wait().is_none());
        c.changed(5);
        assert!(c.wait().is_some_and(|w| w > Duration::from_secs(290)));
        c.due = Some(std::time::Instant::now());
        assert!(c.take_due());
        assert!(!c.take_due());
    }
}
