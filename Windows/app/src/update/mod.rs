//! The app updating itself, like ordinary desktop software.
//!
//! Every push to `main` that changes the Windows app makes a GitHub release `windows-build-<n>` with the zipped
//! app and an `update.json` (`.github/workflows/windows.yml`). The app built there knows its own number `n`
//! (`DESTINOVA_BUILD`, baked in when it is compiled); a build made anywhere else is a "dev" build and never
//! updates.
//!
//! Once a day at start (and whenever asked) it looks for a newer release in the background. The person chooses
//! to download it: the zip is fetched with progress, checked against `update.json`'s SHA-256 and unpacked into
//! `update-staging` next to the exe. "Restart to update" then swaps the new files in (see [`install`]), closes the
//! window, and once the app has shut down normally starts the new exe with the same arguments. If the exe's folder
//! can't be written (e.g. Program Files), the release's page opens in the browser instead.
//!
//! The screens use [`Updater`] and the two helpers in [`ui`]; `main.rs` calls [`startup`] first thing and
//! [`relaunch_if_pending`] last thing.

// Until the menu and status bar call it (src/ui), parts of this are unused in the app.
#![allow(dead_code)]

mod install;
mod net;
mod release;
mod store;
pub mod ui;

#[allow(unused_imports)]
pub use ui::{about_text, build_label, check_window, open_check_window, update_banner, update_notice};

use parking_lot::Mutex;
use release::Release;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

/// Which build this is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Build {
    /// Built on someone's own computer: no number, never updates.
    Dev,
    /// Built and published by GitHub: the workflow's run number.
    Number(u64),
}

impl Build {
    /// `DESTINOVA_BUILD` as baked in; missing, empty or not a number is a dev build.
    pub fn parse(value: Option<&str>) -> Build {
        match value.map(str::trim).filter(|v| !v.is_empty()).and_then(|v| v.parse::<u64>().ok()) {
            Some(n) if n > 0 => Build::Number(n),
            _ => Build::Dev,
        }
    }

    /// Whether `candidate` is an update for this build: only for published builds, and only a higher number.
    pub fn is_older_than(self, candidate: u64) -> bool {
        matches!(self, Build::Number(n) if candidate > n)
    }

    pub fn number(self) -> Option<u64> {
        match self {
            Build::Number(n) => Some(n),
            Build::Dev => None,
        }
    }
}

impl fmt::Display for Build {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Build::Dev => write!(f, "dev"),
            Build::Number(n) => write!(f, "{n}"),
        }
    }
}

/// This program's build.
pub fn current_build() -> Build {
    Build::parse(option_env!("DESTINOVA_BUILD"))
}

/// The version in Cargo.toml (the build number is what tells builds apart).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Where the updater is, for the screens.
#[derive(Clone, Debug, PartialEq)]
pub enum UpdateState {
    /// Nothing to show.
    Idle,
    Checking,
    UpToDate,
    /// A newer build is on GitHub. `notes` says what changed.
    Available { build: u64, notes: String },
    /// `fraction` goes from 0 to 1.
    Downloading { fraction: f32 },
    /// Downloaded, checked and unpacked: restarting installs it.
    Ready,
    /// In plain words, for the person.
    Failed(String),
}

const ONLY_WINDOWS: &str = "Updates are only for Windows.";
const DEV_BUILD: &str =
    "This copy was built on this computer (a \"dev\" build), so it doesn't update itself. The builds from GitHub do.";

struct Inner {
    state: UpdateState,
    /// The newest build found, with its `update.json` once read.
    release: Option<Release>,
    /// The last check was asked for, so its outcome (even "up to date" or a failure) is worth showing.
    asked: bool,
    /// A check or a download is running in the background.
    busy: bool,
    ctx: Option<egui::Context>,
}

impl Inner {
    fn set(&mut self, state: UpdateState) {
        self.state = state;
        if let Some(ctx) = &self.ctx {
            ctx.request_repaint();
        }
    }
}

/// Where the updater keeps things.
#[derive(Clone, Debug)]
struct Paths {
    /// The folder the running exe is in.
    install_dir: PathBuf,
    /// The running exe's file name (normally DestinovaStudio.exe).
    exe_name: String,
    /// `<install_dir>\update-staging`.
    staging: PathBuf,
    /// `%LOCALAPPDATA%\Destinova Studio\update.json`; `None` if there is no such folder.
    remembered: Option<PathBuf>,
}

impl Paths {
    fn of_this_program() -> Option<Paths> {
        let exe = std::env::current_exe().ok()?;
        let install_dir = exe.parent()?.to_path_buf();
        let exe_name = exe.file_name()?.to_str()?.to_string();
        let staging = install_dir.join(install::STAGING_DIR);
        Some(Paths { install_dir, exe_name, staging, remembered: store::default_path() })
    }
}

/// Looks for, downloads and installs new builds. Cheap to clone: clones share the same state, so the menu, the
/// status bar and the About box can each hold one.
#[derive(Clone)]
pub struct Updater {
    build: Build,
    paths: Option<Paths>,
    inner: Arc<Mutex<Inner>>,
}

impl Default for Updater {
    fn default() -> Self { Updater::new() }
}

static SHARED: OnceLock<Updater> = OnceLock::new();

/// The app's one updater (made by [`startup`], or now if it wasn't).
pub fn updater() -> Updater {
    SHARED.get_or_init(|| Updater::with(current_build(), Paths::of_this_program(), false)).clone()
}

/// First thing at start: removes what an update left behind (the previous exe, once it has closed), then makes
/// the app's updater, which checks for a new build in the background if a day has passed since the last check.
/// `auto_check` is false for runs that must not go online (`--screenshot`).
pub fn startup(auto_check: bool) {
    if let Some(paths) = Paths::of_this_program() {
        let dir = paths.install_dir.clone();
        std::thread::Builder::new()
            .name("update-cleanup".into())
            .spawn(move || {
                // The exe that started this one may take a moment to close; its file can't be deleted until then.
                for _ in 0..40 {
                    if install::remove_leftovers(&dir) == 0 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(500));
                }
            })
            .ok();
    }
    let _ = SHARED.get_or_init(|| Updater::with(current_build(), Paths::of_this_program(), auto_check));
}

/// An installed update whose exe still has to be started (by [`relaunch_if_pending`], after the window closed).
static PENDING: std::sync::Mutex<Option<install::Swap>> = std::sync::Mutex::new(None);

/// Last thing before the app exits: if "Restart to update" swapped the files in, starts the new exe with the same
/// arguments. If it can't be started, the swap is undone so the old version is still there.
pub fn relaunch_if_pending() {
    let Some(swap) = PENDING.lock().ok().and_then(|mut p| p.take()) else { return };
    let mut cmd = std::process::Command::new(&swap.exe);
    cmd.args(std::env::args_os().skip(1));
    if let Ok(dir) = std::env::current_dir() {
        cmd.current_dir(dir);
    }
    match cmd.spawn() {
        Ok(_) => swap.finish(),
        Err(e) => {
            eprintln!("The updated Destinova Studio couldn't be started ({e}); going back to the previous version.");
            if let Err(e) = swap.rollback() {
                eprintln!("Going back failed too: {e}");
            }
        }
    }
}

impl Updater {
    /// The updater for this program. Prefer [`updater()`], which shares one between the screens.
    pub fn new() -> Updater {
        updater()
    }

    fn with(build: Build, paths: Option<Paths>, auto_check: bool) -> Updater {
        let remembered = paths.as_ref().and_then(|p| p.remembered.as_deref()).map(store::load).unwrap_or_default();
        let mut inner = Inner { state: UpdateState::Idle, release: None, asked: false, busy: false, ctx: None };

        // A download finished in an earlier run and still waiting: ready to install. One that isn't newer than
        // this build (already installed, or this is a dev build) is thrown away.
        if let Some(p) = &paths {
            match install::read_ready(&p.staging) {
                Some(staged) if build.is_older_than(staged.build) => {
                    inner.release = remembered.available.clone().filter(|r| r.build == staged.build);
                    inner.state = UpdateState::Ready;
                }
                _ if p.staging.exists() => {
                    let _ = std::fs::remove_dir_all(&p.staging);
                }
                _ => {}
            }
        }
        // A build found by an earlier check: offered without going online again.
        if inner.state == UpdateState::Idle {
            if let Some(r) = remembered.available.clone().filter(|r| build.is_older_than(r.build)) {
                inner.state = UpdateState::Available { build: r.build, notes: r.notes.clone() };
                inner.release = Some(r);
            }
        }

        let updater = Updater { build, paths, inner: Arc::new(Mutex::new(inner)) };
        let due = remembered.check_due(store::now());
        if auto_check && cfg!(windows) && build != Build::Dev && due && updater.paths.is_some() {
            updater.start_check(false);
        }
        updater
    }

    pub fn current_build(&self) -> Build {
        self.build
    }

    pub fn state(&self) -> UpdateState {
        self.inner.lock().state.clone()
    }

    /// The build that is available or ready, if any.
    pub fn new_build(&self) -> Option<u64> {
        self.inner.lock().release.as_ref().map(|r| r.build)
    }

    /// The new build's page on GitHub.
    pub fn release_page(&self) -> Option<String> {
        self.inner.lock().release.as_ref().map(|r| r.page_url.clone()).filter(|u| !u.is_empty())
    }

    /// Whether the last check was asked for (Help → Check for updates), so its result should be shown even when it
    /// is "up to date" or a failure. Checks the app makes by itself stay quiet unless they find something.
    pub fn was_asked(&self) -> bool {
        self.inner.lock().asked
    }

    /// Whether an update can be installed here, or only downloaded by hand from its page.
    pub fn installs_in_place(&self) -> bool {
        cfg!(windows) && self.paths.as_ref().is_some_and(|p| install::writable(&p.install_dir))
    }

    /// Lets the background work redraw the window when something changes. The banner does this itself.
    pub fn set_context(&self, ctx: &egui::Context) {
        let mut inner = self.inner.lock();
        if inner.ctx.is_none() {
            inner.ctx = Some(ctx.clone());
        }
    }

    /// Clears a message (a failure, "up to date") from the screen.
    pub fn dismiss(&self) {
        let mut inner = self.inner.lock();
        inner.asked = false;
        if matches!(inner.state, UpdateState::Failed(_) | UpdateState::UpToDate | UpdateState::Checking) && !inner.busy {
            let back = match &inner.release {
                Some(r) if self.build.is_older_than(r.build) => {
                    let ready = self.paths.as_ref().and_then(|p| install::read_ready(&p.staging));
                    if ready.is_some_and(|s| s.build == r.build) {
                        UpdateState::Ready
                    } else {
                        UpdateState::Available { build: r.build, notes: r.notes.clone() }
                    }
                }
                _ => UpdateState::Idle,
            };
            inner.set(back);
        }
    }

    /// Looks for a new build now, in the background (Help → Check for updates).
    pub fn check_now(&self) {
        let mut inner = self.inner.lock();
        if inner.busy || inner.state == UpdateState::Ready {
            inner.asked = true;
            return;
        }
        if !cfg!(windows) {
            inner.asked = true;
            inner.set(UpdateState::Failed(ONLY_WINDOWS.into()));
            return;
        }
        if self.build == Build::Dev {
            inner.asked = true;
            inner.set(UpdateState::Failed(DEV_BUILD.into()));
            return;
        }
        drop(inner);
        self.start_check(true);
    }

    fn start_check(&self, asked: bool) {
        {
            let mut inner = self.inner.lock();
            inner.busy = true;
            inner.asked = asked;
            if asked {
                inner.set(UpdateState::Checking);
            }
        }
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("update-check".into()).spawn(move || {
            let result = me.find_update();
            me.finish_check(result, asked);
        });
        if spawned.is_err() {
            let mut inner = self.inner.lock();
            inner.busy = false;
            inner.set(UpdateState::Idle);
        }
    }

    /// Asks GitHub; `Ok(None)` means up to date.
    fn find_update(&self) -> Result<Option<Release>, String> {
        let list = net::get_text(net::RELEASES_URL)?;
        let Some(mut newest) = release::pick_newest(&list)? else { return Ok(None) };
        if !self.build.is_older_than(newest.build) {
            return Ok(None);
        }
        let manifest = net::get_text(&newest.manifest_url)?;
        newest.manifest = Some(release::parse_manifest(&manifest, &newest)?);
        Ok(Some(newest))
    }

    fn finish_check(&self, result: Result<Option<Release>, String>, asked: bool) {
        let remembered_path = self.paths.as_ref().and_then(|p| p.remembered.clone());
        let mut inner = self.inner.lock();
        inner.busy = false;
        match result {
            Ok(found) => {
                if let Some(path) = &remembered_path {
                    let r = store::Remembered { last_check: Some(store::now()), available: found.clone() };
                    if let Err(e) = store::save(path, &r) {
                        eprintln!("Couldn't remember the update check: {e}");
                    }
                }
                match found {
                    Some(r) => {
                        let state = UpdateState::Available { build: r.build, notes: r.notes.clone() };
                        inner.release = Some(r);
                        inner.set(state);
                    }
                    None => {
                        inner.release = None;
                        inner.set(if asked { UpdateState::UpToDate } else { UpdateState::Idle });
                    }
                }
            }
            // A check the app made by itself fails quietly (no internet, say) and is tried at the next start.
            Err(e) if !asked => {
                eprintln!("Update check failed: {e}");
                let back = match &inner.release {
                    Some(r) => UpdateState::Available { build: r.build, notes: r.notes.clone() },
                    None => UpdateState::Idle,
                };
                inner.set(back);
            }
            Err(e) => inner.set(UpdateState::Failed(e)),
        }
    }

    /// Downloads the available build in the background, then checks and unpacks it (the state goes through
    /// `Downloading` to `Ready`). Where the app can't change its own folder, opens the release's page instead.
    pub fn download(&self) {
        let mut inner = self.inner.lock();
        if inner.busy {
            return;
        }
        if !cfg!(windows) {
            inner.set(UpdateState::Failed(ONLY_WINDOWS.into()));
            return;
        }
        let Some(release) = inner.release.clone().filter(|r| self.build.is_older_than(r.build)) else { return };
        let Some(paths) = self.paths.clone() else { return };
        if !install::writable(&paths.install_dir) {
            let ctx = inner.ctx.clone();
            drop(inner);
            open_in_browser(&release.page_url, ctx.as_ref());
            return;
        }
        inner.busy = true;
        inner.set(UpdateState::Downloading { fraction: 0.0 });
        drop(inner);

        let me = self.clone();
        let spawned = std::thread::Builder::new().name("update-download".into()).spawn(move || {
            let result = me.fetch_and_unpack(&release, &paths);
            let mut inner = me.inner.lock();
            inner.busy = false;
            match result {
                Ok(()) => inner.set(UpdateState::Ready),
                Err(e) => {
                    let _ = std::fs::remove_dir_all(&paths.staging);
                    inner.set(UpdateState::Failed(e));
                }
            }
        });
        if spawned.is_err() {
            let mut inner = self.inner.lock();
            inner.busy = false;
            inner.set(UpdateState::Failed("Couldn't start the download.".into()));
        }
    }

    fn fetch_and_unpack(&self, release: &Release, paths: &Paths) -> Result<(), String> {
        let manifest = match &release.manifest {
            Some(m) => m.clone(),
            None => release::parse_manifest(&net::get_text(&release.manifest_url)?, release)?,
        };
        install::fresh_staging(&paths.staging).map_err(|e| format!("Couldn't make the update's folder ({e})."))?;
        let part = paths.staging.join("download.zip.part");
        let mut shown = -1i32;
        net::download(&release.zip_url, &part, manifest.size, |done, total| {
            let fraction = if total == 0 { 0.0 } else { (done as f64 / total as f64).clamp(0.0, 1.0) as f32 };
            // Redraw only when the whole percentage changes.
            let percent = (fraction * 100.0) as i32;
            if percent != shown {
                shown = percent;
                self.inner.lock().set(UpdateState::Downloading { fraction });
            }
        })?;
        install::verify(&part, &manifest.sha256, manifest.size)?;
        let unpacked_rel = PathBuf::from(format!("build-{}", release.build));
        let unpacked = paths.staging.join(&unpacked_rel);
        install::unpack(&part, &unpacked)?;
        let _ = std::fs::remove_file(&part);
        let root = install::find_app_root(&unpacked).ok_or("The update doesn't contain DestinovaStudio.exe.")?;
        let rel_root = root.strip_prefix(&paths.staging).map(Path::to_path_buf).unwrap_or(unpacked_rel);
        install::write_ready(&paths.staging, &install::Staged { build: release.build, root: rel_root })
            .map_err(|e| format!("Couldn't finish preparing the update ({e})."))?;
        Ok(())
    }

    /// Installs the downloaded build and closes the window; the new version starts once this one has shut down
    /// (see [`relaunch_if_pending`]). Call it after the project has been saved. On failure nothing changes and
    /// the state says why.
    pub fn restart_to_update(&self) {
        let mut inner = self.inner.lock();
        if inner.state != UpdateState::Ready || inner.busy {
            return;
        }
        if !cfg!(windows) {
            inner.set(UpdateState::Failed(ONLY_WINDOWS.into()));
            return;
        }
        let Some(paths) = self.paths.clone() else { return };
        let Some(staged) = install::read_ready(&paths.staging).filter(|s| self.build.is_older_than(s.build)) else {
            inner.release = None;
            inner.set(UpdateState::Failed("The downloaded update is gone. Check for updates again.".into()));
            return;
        };
        match install::swap_in(&paths.staging.join(&staged.root), &paths.install_dir, &paths.exe_name) {
            Ok(swap) => {
                if let Ok(mut pending) = PENDING.lock() {
                    *pending = Some(swap);
                }
                // The staging folder stays until the new version starts (a rollback moves the files back into it);
                // the new version finds it emptied and removes it.
                if let Some(ctx) = &inner.ctx {
                    ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                }
            }
            Err(e) => {
                inner.set(UpdateState::Failed(format!(
                    "The update couldn't be installed ({e}). Nothing was changed; you can try again, or download it from GitHub."
                )));
            }
        }
    }
}

fn open_in_browser(url: &str, ctx: Option<&egui::Context>) {
    if url.is_empty() {
        return;
    }
    if let Some(ctx) = ctx {
        ctx.open_url(egui::OpenUrl::new_tab(url));
    } else if cfg!(windows) {
        let _ = std::process::Command::new("explorer").arg(url).spawn();
    }
}


/// For the self-test (self_test_extra.rs): the whole update path against the real release feed on GitHub. The
/// second-newest build is installed into `work\\install` from its zip, then an updater that believes it is that
/// build checks for, downloads, verifies and swaps in the newest one; both programs are started. Each line is
/// (check, passed, what was seen).
#[cfg(windows)]
pub fn feed_self_test(work: &Path) -> Vec<(String, bool, String)> {
    let mut out: Vec<(String, bool, String)> = vec![];
    let mut add = |name: &str, ok: bool, detail: String| out.push((name.to_string(), ok, detail));
    macro_rules! need { ($e:expr, $name:expr) => { match $e { Ok(v) => v, Err(e) => { add($name, false, format!("{e}")); return out; } } } }

    let list = need!(net::get_text(net::RELEASES_URL), "the release feed is reachable");
    add("the release feed is reachable", true, format!("{} bytes", list.len()));
    let newest = need!(release::pick_newest(&list).and_then(|r| r.ok_or("no Windows build in the feed".to_string())), "the feed has a newest build");
    add("the feed has a newest build", true, format!("{} ({})", newest.tag, newest.zip_url));
    // The second-newest build, from the same feed, is "the older one".
    let all: Vec<serde_json::Value> = need!(serde_json::from_str(&list), "the feed is JSON");
    let mut builds: Vec<(u64, String, String)> = all.iter().filter_map(|r| {
        let build = release::build_of_tag(r["tag_name"].as_str()?)?;
        let url = r["assets"].as_array()?.iter().find(|a| a["name"] == release::ZIP_NAME)?["browser_download_url"].as_str()?.to_string();
        Some((build, r["tag_name"].as_str()?.to_string(), url))
    }).collect();
    builds.sort_by(|a, b| b.0.cmp(&a.0));
    let Some(old) = builds.get(1).cloned() else {
        add("an older build to update from", false, "the feed has only one Windows build".into());
        return out;
    };
    add("an older build to update from", true, old.1.clone());
    add("the older build counts as older", Build::Number(old.0).is_older_than(newest.build) && !Build::Number(newest.build).is_older_than(newest.build) && !Build::Dev.is_older_than(newest.build), String::new());

    let install_dir = work.join("install");
    let _ = std::fs::remove_dir_all(&install_dir);
    let zip = work.join("old-build.zip");
    let unpacked = work.join("old-build");
    let _ = std::fs::remove_dir_all(&unpacked);
    need!(net::download(&old.2, &zip, u64::MAX / 2, |_, _| {}), "the older build downloads");
    need!(install::unpack(&zip, &unpacked), "the older build unpacks");
    let root = need!(install::find_app_root(&unpacked).ok_or("no DestinovaStudio.exe in the zip"), "the older build has its exe");
    need!(std::fs::create_dir_all(&install_dir).map_err(|e| e.to_string()), "the install folder");
    // As if installed by hand: its files moved into the folder.
    for rel in need!(std::fs::read_dir(&root).map_err(|e| e.to_string()), "the older build's files").flatten() {
        let _ = std::fs::rename(rel.path(), install_dir.join(rel.file_name()));
    }
    let old_exe = install_dir.join(install::EXE_NAME);
    let old_hash = need!(install::sha256_file(&old_exe), "the older build's exe is readable");
    add("the older build is installed", true, format!("{} bytes", std::fs::metadata(&old_exe).map(|m| m.len()).unwrap_or(0)));
    let started = |name: &str, exe: &Path, add: &mut dyn FnMut(&str, bool, String)| {
        let shot = work.join(format!("{name}.png"));
        let _ = std::fs::remove_file(&shot);
        let child = std::process::Command::new(exe).args(["--demo", "--screenshot"]).arg(&shot).current_dir(work).spawn();
        let Ok(mut child) = child else { add(&format!("{name} starts"), false, "couldn't be started".into()); return };
        let t = std::time::Instant::now();
        let status = loop {
            match child.try_wait() {
                Ok(Some(st)) => break Some(st),
                Ok(None) if t.elapsed() > std::time::Duration::from_secs(120) => { let _ = child.kill(); break None; }
                Ok(None) => std::thread::sleep(std::time::Duration::from_millis(200)),
                Err(_) => break None,
            }
        };
        let saved = std::fs::metadata(&shot).map(|m| m.len() > 0).unwrap_or(false);
        add(&format!("{name} starts"), status.is_some_and(|s| s.success()) && saved, format!("{status:?}, picture saved: {saved}"));
    };
    started("the older build", &old_exe, &mut add);

    let paths = Paths { install_dir: install_dir.clone(), exe_name: install::EXE_NAME.into(), staging: install_dir.join(install::STAGING_DIR), remembered: None };
    let updater = Updater::with(Build::Number(old.0), Some(paths), false);
    let wait = |until: &dyn Fn(&UpdateState) -> bool, secs: u64| {
        let t = std::time::Instant::now();
        while t.elapsed() < std::time::Duration::from_secs(secs) {
            let st = updater.state();
            if until(&st) || matches!(st, UpdateState::Failed(_)) { return st; }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        updater.state()
    };
    updater.check_now();
    let st = wait(&|s| matches!(s, UpdateState::Available { .. }), 60);
    add("the older build finds the newer one", matches!(st, UpdateState::Available { build, .. } if build == newest.build), format!("{st:?}").chars().take(160).collect());
    updater.download();
    let st = wait(&|s| *s == UpdateState::Ready, 600);
    add("the newer build downloads, checks out and unpacks", st == UpdateState::Ready, format!("{st:?}"));
    if st != UpdateState::Ready { return out; }
    updater.restart_to_update();
    let swap = PENDING.lock().ok().and_then(|mut p| p.take());
    let Some(swap) = swap else { add("the swap is made", false, format!("{:?}", updater.state())); return out };
    let new_hash = install::sha256_file(&install_dir.join(install::EXE_NAME)).unwrap_or_default();
    add("the swap puts the newer exe in place", !new_hash.is_empty() && new_hash != old_hash, format!("{} → {}", &old_hash[..12.min(old_hash.len())], &new_hash[..12.min(new_hash.len())]));
    add("the old exe is kept aside until the new one runs", install_dir.join("DestinovaStudio.exe.old").is_file(), String::new());
    started("the updated build", &install_dir.join(install::EXE_NAME), &mut add);
    swap.finish();
    let left = install::remove_leftovers(&install_dir);
    add("leftovers removed once the new exe has run", !install_dir.join("DestinovaStudio.exe.old").exists() && left == 0, format!("{left} left"));
    // Now up to date: asking again says so.
    let again = Updater::with(Build::Number(newest.build), Some(Paths { install_dir: install_dir.clone(), exe_name: install::EXE_NAME.into(), staging: install_dir.join(install::STAGING_DIR), remembered: None }), false);
    again.check_now();
    let t = std::time::Instant::now();
    while again.state() == UpdateState::Checking && t.elapsed() < std::time::Duration::from_secs(60) { std::thread::sleep(std::time::Duration::from_millis(100)); }
    add("the newest build finds nothing newer", again.state() == UpdateState::UpToDate, format!("{:?}", again.state()));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_numbers() {
        assert_eq!(Build::parse(None), Build::Dev);
        assert_eq!(Build::parse(Some("")), Build::Dev);
        assert_eq!(Build::parse(Some("  ")), Build::Dev);
        assert_eq!(Build::parse(Some("abc")), Build::Dev);
        assert_eq!(Build::parse(Some("0")), Build::Dev);
        assert_eq!(Build::parse(Some("-3")), Build::Dev);
        assert_eq!(Build::parse(Some("42")), Build::Number(42));
        assert_eq!(Build::parse(Some(" 42\n")), Build::Number(42));
        assert_eq!(Build::Number(42).to_string(), "42");
        assert_eq!(Build::Dev.to_string(), "dev");
    }

    #[test]
    fn version_comparison() {
        let b = Build::Number(41);
        assert!(b.is_older_than(42));
        assert!(b.is_older_than(1000), "numbers, not text: 1000 is newer than 41");
        assert!(!b.is_older_than(41));
        assert!(!b.is_older_than(40));
        assert!(Build::Number(9).is_older_than(10));
    }

    #[test]
    fn dev_builds_never_update() {
        for n in [0, 1, 42, u64::MAX] {
            assert!(!Build::Dev.is_older_than(n));
        }
        // A tree built here (no DESTINOVA_BUILD) is a dev build.
        if option_env!("DESTINOVA_BUILD").is_none() {
            assert_eq!(current_build(), Build::Dev);
        }
        let u = Updater::with(Build::Dev, None, true);
        assert_eq!(u.state(), UpdateState::Idle);
        u.check_now();
        let UpdateState::Failed(msg) = u.state() else { panic!("expected a message") };
        assert!(msg.contains("dev") || msg.contains("only for Windows"), "{msg}");
        assert!(!u.inner.lock().busy, "nothing went online");
        u.download();
        u.restart_to_update();
        assert!(matches!(u.state(), UpdateState::Failed(_)));
    }

    /// A dev build finds a download staged by a published build and throws it away rather than "updating" to it.
    #[test]
    fn staged_downloads_on_start() {
        let dir = std::env::temp_dir().join(format!("destinova-update-start-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let staging = dir.join(install::STAGING_DIR);
        let root = PathBuf::from("build-7").join("Destinova Studio");
        std::fs::create_dir_all(staging.join(&root)).unwrap();
        std::fs::write(staging.join(&root).join(install::EXE_NAME), "new").unwrap();
        install::write_ready(&staging, &install::Staged { build: 7, root }).unwrap();
        let paths = |staging: &Path| Paths {
            install_dir: dir.clone(),
            exe_name: install::EXE_NAME.into(),
            staging: staging.to_path_buf(),
            remembered: Some(dir.join("remembered.json")),
        };

        let older = Updater::with(Build::Number(6), Some(paths(&staging)), false);
        assert_eq!(older.state(), UpdateState::Ready);
        assert!(staging.exists());

        let same = Updater::with(Build::Number(7), Some(paths(&staging)), false);
        assert_eq!(same.state(), UpdateState::Idle);
        assert!(!staging.exists(), "already installed: the staging folder is removed");
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A build remembered from an earlier check is offered at start, but only to older builds.
    #[test]
    fn remembered_builds() {
        let dir = std::env::temp_dir().join(format!("destinova-update-remembered-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("update.json");
        let release = Release {
            build: 9,
            tag: "windows-build-9".into(),
            notes: "Better".into(),
            page_url: "https://github.com/x".into(),
            zip_url: "https://x/9.zip".into(),
            manifest_url: "https://x/9.json".into(),
            manifest: None,
        };
        store::save(&file, &store::Remembered { last_check: Some(store::now()), available: Some(release) }).unwrap();
        let paths = Paths {
            install_dir: dir.clone(),
            exe_name: install::EXE_NAME.into(),
            staging: dir.join(install::STAGING_DIR),
            remembered: Some(file),
        };
        let u = Updater::with(Build::Number(8), Some(paths.clone()), true);
        assert_eq!(u.state(), UpdateState::Available { build: 9, notes: "Better".into() });
        assert_eq!(u.new_build(), Some(9));
        assert!(!u.inner.lock().busy, "checked less than a day ago: no new check");
        assert_eq!(Updater::with(Build::Number(9), Some(paths.clone()), true).state(), UpdateState::Idle);
        assert_eq!(Updater::with(Build::Dev, Some(paths), true).state(), UpdateState::Idle);
        let _ = std::fs::remove_dir_all(dir);
    }
}
