//! What the updater remembers between runs, in `%LOCALAPPDATA%\Destinova Studio\update.json`: when it last asked
//! GitHub (so it asks at most once a day by itself) and the newest build it found then.

use super::release::Release;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// How long after a check the app waits before checking again by itself.
pub const CHECK_EVERY_SECS: u64 = 24 * 60 * 60;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Remembered {
    /// Seconds since 1970 of the last check that reached GitHub.
    #[serde(default)]
    pub last_check: Option<u64>,
    /// The newest build found then, if it was newer than the app that looked.
    #[serde(default)]
    pub available: Option<Release>,
}

impl Remembered {
    /// Whether a check by itself is due at `now`. A clock set back counts as due.
    pub fn check_due(&self, now: u64) -> bool {
        match self.last_check {
            None => true,
            Some(t) => now < t || now - t >= CHECK_EVERY_SECS,
        }
    }
}

pub fn default_path() -> Option<PathBuf> {
    Some(dirs::data_local_dir()?.join("Destinova Studio").join("update.json"))
}

pub fn load(path: &Path) -> Remembered {
    std::fs::read(path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

pub fn save(path: &Path, r: &Remembered) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_vec_pretty(r).map_err(std::io::Error::other)?)?;
    std::fs::rename(tmp, path)
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn once_a_day() {
        let mut r = Remembered::default();
        assert!(r.check_due(1_000_000));
        r.last_check = Some(1_000_000);
        assert!(!r.check_due(1_000_000));
        assert!(!r.check_due(1_000_000 + CHECK_EVERY_SECS - 1));
        assert!(r.check_due(1_000_000 + CHECK_EVERY_SECS));
        assert!(r.check_due(999_000), "the clock went back");
    }

    #[test]
    fn saves_and_loads() {
        let dir = std::env::temp_dir().join(format!("destinova-update-store-{}", std::process::id()));
        let path = dir.join("sub").join("update.json");
        assert_eq!(load(&path), Remembered::default());
        let r = Remembered { last_check: Some(42), available: None };
        save(&path, &r).unwrap();
        assert_eq!(load(&path), r);
        std::fs::write(&path, "garbage").unwrap();
        assert_eq!(load(&path), Remembered::default());
        let _ = std::fs::remove_dir_all(dir);
    }
}
