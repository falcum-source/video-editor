//! The render cache's files: one H.264 file per unit, named by its hash (`<hash>.mp4`), in a folder of their own
//! (Windows' local cache folder, `Destinova Studio\Render Cache`). A file is only there once it was written whole:
//! rendering writes `<hash>.part.mp4` and renames it at the end. The file's modified time is when it was last
//! played, for deleting the least used when the cache is over its size.

use super::plan::{evictions, FileInfo};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// How big the cache may grow before the least used files go: 20 GB.
pub const DEFAULT_LIMIT: u64 = 20_000_000_000;

#[derive(Clone, Debug)]
pub struct CacheStore {
    folder: PathBuf,
}

fn is_hash(name: &str) -> bool { name.len() == 64 && name.bytes().all(|b| b.is_ascii_hexdigit()) }

impl CacheStore {
    pub fn new(folder: PathBuf) -> CacheStore { CacheStore { folder } }

    /// In Windows' local cache folder (AppData\Local), or the temporary folder when there is none.
    pub fn default_folder() -> PathBuf {
        dirs::cache_dir().unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Render Cache")
    }

    pub fn folder(&self) -> &Path { &self.folder }

    /// Where a unit's finished file is (whether or not it exists).
    pub fn file(&self, hash: &str) -> PathBuf { self.folder.join(format!("{hash}.mp4")) }

    /// Where a unit is written while it renders.
    pub fn partial(&self, hash: &str) -> PathBuf { self.folder.join(format!("{hash}.part.mp4")) }

    /// The hashes of the finished files.
    pub fn rendered(&self) -> HashSet<String> { self.files().into_iter().map(|f| f.id).collect() }

    /// Every finished file, with its size and when it was last used.
    pub fn files(&self) -> Vec<FileInfo> {
        let Ok(dir) = std::fs::read_dir(&self.folder) else { return vec![] };
        dir.flatten().filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            let hash = name.strip_suffix(".mp4").filter(|h| is_hash(h))?;
            let meta = e.metadata().ok()?;
            Some(FileInfo { id: hash.to_string(), bytes: meta.len(), last_used: meta.modified().unwrap_or(SystemTime::UNIX_EPOCH) })
        }).collect()
    }

    /// Makes the folder, and deletes what an interrupted render left.
    pub fn prepare(&self) -> Result<(), String> {
        std::fs::create_dir_all(&self.folder).map_err(|e| format!("Couldn't make the render cache folder: {e}"))?;
        if let Ok(dir) = std::fs::read_dir(&self.folder) {
            for e in dir.flatten() {
                if e.file_name().to_string_lossy().ends_with(".part.mp4") { let _ = std::fs::remove_file(e.path()); }
            }
        }
        Ok(())
    }

    /// Makes a finished partial file the unit's file.
    pub fn finish(&self, hash: &str) -> Result<(), String> {
        std::fs::rename(self.partial(hash), self.file(hash)).map_err(|e| format!("Couldn't keep the rendered file: {e}"))
    }

    /// Marks a file as just used, so it is the last to go.
    pub fn touch(&self, hash: &str) {
        if let Ok(f) = std::fs::File::options().append(true).open(self.file(hash)) { let _ = f.set_modified(SystemTime::now()); }
    }

    /// Deletes the least used files until the cache is at most `limit` bytes, never one in `keep`. Returns how
    /// many went.
    pub fn trim(&self, limit: u64, keep: &HashSet<String>) -> usize {
        let gone = evictions(&self.files(), limit, keep);
        gone.iter().filter(|h| std::fs::remove_file(self.file(h)).is_ok()).count()
    }

    /// Deletes every file ("Delete render files").
    pub fn clear(&self) -> usize { self.trim(0, &HashSet::new()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp() -> CacheStore {
        let dir = std::env::temp_dir().join(format!("render-cache-test-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_dir_all(&dir);
        CacheStore::new(dir)
    }

    #[test]
    fn files_by_hash_finished_ones_only() {
        let store = temp();
        store.prepare().unwrap();
        let (a, b) = ("a".repeat(64), "b".repeat(64));
        std::fs::write(store.partial(&a), [0u8; 10]).unwrap();
        std::fs::write(store.partial(&b), [0u8; 30]).unwrap();
        std::fs::write(store.folder().join("notes.mp4"), [0u8; 5]).unwrap();
        assert!(store.rendered().is_empty());
        store.finish(&a).unwrap();
        store.finish(&b).unwrap();
        assert_eq!(store.rendered(), [a.clone(), b.clone()].into());
        assert_eq!(store.files().iter().map(|f| f.bytes).sum::<u64>(), 40);
        // b used longest ago goes first; a kept.
        let old = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000);
        std::fs::File::options().append(true).open(store.file(&b)).unwrap().set_modified(old).unwrap();
        assert_eq!(store.trim(20, &HashSet::new()), 1);
        assert_eq!(store.rendered(), [a.clone()].into());
        assert_eq!(store.trim(0, &[a.clone()].into()), 0);
        store.touch(&a);
        // A leftover partial file goes when the cache is next prepared.
        std::fs::write(store.partial(&b), [0u8; 1]).unwrap();
        store.prepare().unwrap();
        assert!(!store.partial(&b).exists());
        assert_eq!(store.clear(), 1);
        assert!(store.rendered().is_empty());
        let _ = std::fs::remove_dir_all(store.folder());
    }

    #[test]
    fn the_default_folder() {
        assert!(CacheStore::default_folder().ends_with("Destinova Studio/Render Cache") || CacheStore::default_folder().ends_with("Destinova Studio\\Render Cache"));
    }
}
