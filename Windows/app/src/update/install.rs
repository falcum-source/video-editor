//! The file side of an update: checking the download, unpacking it into the staging folder next to the exe, and
//! swapping the new files in.
//!
//! Windows won't overwrite or delete a program that is running, but it will rename it. So the running
//! `DestinovaStudio.exe` becomes `DestinovaStudio.exe.old`, the new one is moved into its place, and the new one
//! deletes the `.old` files when it starts. Every step can be undone: a failure part-way renames everything back.
//! The exe is swapped last, so whatever happens there is always a `DestinovaStudio.exe` that starts.
//!
//! Nothing in here is Windows-only; the tests run it on plain files in a temporary folder.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

/// The program's name inside the zip.
pub const EXE_NAME: &str = "DestinovaStudio.exe";
/// The folder, next to the exe, where a download is kept and unpacked until the app restarts.
pub const STAGING_DIR: &str = "update-staging";
/// Written last into the staging folder, once a download is complete, checked and unpacked.
const READY_FILE: &str = "ready.json";
const OLD_SUFFIX: &str = ".old";

/// What `ready.json` says: which build is unpacked, and where (relative to the staging folder).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Staged {
    pub build: u64,
    pub root: PathBuf,
}

/// The SHA-256 of a file, as lowercase hex.
pub fn sha256_file(path: &Path) -> io::Result<String> {
    let mut file = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Checks a download is exactly the file `update.json` describes.
pub fn verify(path: &Path, sha256: &str, size: u64) -> Result<(), String> {
    let len = fs::metadata(path).map_err(|e| format!("The download is missing ({e})."))?.len();
    if len != size {
        return Err(format!("The download is {len} bytes, not the {size} expected. Try again."));
    }
    let got = sha256_file(path).map_err(|e| format!("The download couldn't be read ({e})."))?;
    if !got.eq_ignore_ascii_case(sha256.trim()) {
        return Err("The download is damaged (its checksum doesn't match). Try again.".into());
    }
    Ok(())
}

/// Whether the app can change its own folder (not, for example, under Program Files without being an
/// administrator).
pub fn writable(dir: &Path) -> bool {
    let probe = dir.join(".destinova-write-test");
    let ok = fs::write(&probe, b"").is_ok();
    let _ = fs::remove_file(&probe);
    ok
}

/// An empty staging folder (an earlier, unfinished download in it is thrown away).
pub fn fresh_staging(staging: &Path) -> io::Result<()> {
    if staging.exists() {
        fs::remove_dir_all(staging)?;
    }
    fs::create_dir_all(staging)
}

/// Unpacks `zip_path` into `dest`. Entries whose names would land outside `dest` are refused.
pub fn unpack(zip_path: &Path, dest: &Path) -> Result<(), String> {
    let file = fs::File::open(zip_path).map_err(|e| format!("The download couldn't be opened ({e})."))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("The download isn't a valid zip ({e})."))?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| format!("The zip couldn't be read ({e})."))?;
        let Some(rel) = entry.enclosed_name() else {
            let name = entry.name().map(|n| n.to_string()).unwrap_or_default();
            return Err(format!("The zip has an unsafe file name: {name}"));
        };
        let out = dest.join(rel);
        if entry.is_dir() {
            fs::create_dir_all(&out).map_err(|e| format!("Couldn't unpack the update ({e})."))?;
            continue;
        }
        if let Some(parent) = out.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("Couldn't unpack the update ({e})."))?;
        }
        let mut f = fs::File::create(&out).map_err(|e| format!("Couldn't unpack the update ({e})."))?;
        io::copy(&mut entry, &mut f).map_err(|e| format!("Couldn't unpack the update ({e})."))?;
    }
    Ok(())
}

/// The folder in the unpacked zip that holds `DestinovaStudio.exe`: the top, or one folder down (the zip has a
/// "Destinova Studio" folder, so it can also be unpacked by hand).
pub fn find_app_root(unpacked: &Path) -> Option<PathBuf> {
    if unpacked.join(EXE_NAME).is_file() {
        return Some(unpacked.to_path_buf());
    }
    let mut dirs: Vec<PathBuf> =
        fs::read_dir(unpacked).ok()?.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
    dirs.sort();
    dirs.into_iter().find(|d| d.join(EXE_NAME).is_file())
}

pub fn write_ready(staging: &Path, staged: &Staged) -> io::Result<()> {
    let tmp = staging.join(format!("{READY_FILE}.tmp"));
    fs::write(&tmp, serde_json::to_vec_pretty(staged).map_err(io::Error::other)?)?;
    fs::rename(&tmp, staging.join(READY_FILE))
}

/// The unpacked update waiting in the staging folder, if one is complete and its files are all there.
pub fn read_ready(staging: &Path) -> Option<Staged> {
    let staged: Staged = serde_json::from_slice(&fs::read(staging.join(READY_FILE)).ok()?).ok()?;
    let safe = staged.root.components().all(|c| matches!(c, Component::Normal(_)));
    (safe && staging.join(&staged.root).join(EXE_NAME).is_file()).then_some(staged)
}

/// `name.ext` → `name.ext.old`.
fn backup_path(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(OLD_SUFFIX);
    PathBuf::from(s)
}

/// Every file under `root`, relative to it.
fn files_under(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut out = vec![];
    let mut todo = vec![PathBuf::new()];
    while let Some(rel) = todo.pop() {
        for entry in fs::read_dir(root.join(&rel))? {
            let entry = entry?;
            let rel = rel.join(entry.file_name());
            if entry.file_type()?.is_dir() {
                todo.push(rel);
            } else {
                out.push(rel);
            }
        }
    }
    Ok(out)
}

/// One file put in place by [`swap_in`]: where it went, and where the file it replaced was moved.
#[derive(Debug)]
struct Placed {
    /// Where the new file came from in the staging folder; a rollback moves it back there.
    from: PathBuf,
    dest: PathBuf,
    backup: Option<PathBuf>,
    /// The new file has been moved in (otherwise only the old one was moved aside).
    moved_in: bool,
}

/// A finished swap, which can still be undone until the new exe has started.
#[derive(Debug)]
pub struct Swap {
    placed: Vec<Placed>,
    /// The new program, to be started.
    pub exe: PathBuf,
}

impl Swap {
    /// Puts every replaced file back and the new ones back into the staging folder, last first.
    pub fn rollback(&self) -> io::Result<()> {
        let mut first_error = None;
        for p in self.placed.iter().rev() {
            let result = (|| {
                if p.moved_in && p.dest.exists() && fs::rename(&p.dest, &p.from).is_err() {
                    fs::remove_file(&p.dest)?;
                }
                if let Some(b) = &p.backup {
                    fs::rename(b, &p.dest)?;
                }
                Ok::<_, io::Error>(())
            })();
            if let Err(e) = result {
                first_error.get_or_insert(e);
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    /// Once the new exe runs: deletes the replaced files that can be deleted now. The old exe, still running,
    /// can't be; the new one removes it at start ([`remove_leftovers`]).
    pub fn finish(&self) {
        for b in self.placed.iter().filter_map(|p| p.backup.as_ref()) {
            let _ = fs::remove_file(b);
        }
    }
}

/// Moves every file of `new_root` into `install_dir`, setting aside each file it replaces as `<name>.old`. The zip's
/// `DestinovaStudio.exe` is installed as `exe_name` (the running exe's own name) and is moved last. On any failure
/// everything done so far is undone and the error returned.
pub fn swap_in(new_root: &Path, install_dir: &Path, exe_name: &str) -> io::Result<Swap> {
    if !new_root.join(EXE_NAME).is_file() {
        return Err(io::Error::new(io::ErrorKind::NotFound, "the update has no DestinovaStudio.exe"));
    }
    let mut files = files_under(new_root)?;
    // Everything else first, the program last; otherwise a fixed order.
    files.sort_by_key(|rel| (rel == Path::new(EXE_NAME), rel.clone()));
    let mut swap = Swap { placed: vec![], exe: install_dir.join(exe_name) };
    for rel in files {
        let from = new_root.join(&rel);
        let dest = if rel == Path::new(EXE_NAME) { install_dir.join(exe_name) } else { install_dir.join(&rel) };
        if let Err(e) = place(&from, &dest, &mut swap) {
            let _ = swap.rollback();
            return Err(e);
        }
    }
    Ok(swap)
}

fn place(from: &Path, dest: &Path, swap: &mut Swap) -> io::Result<()> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let backup = if dest.exists() {
        let b = backup_path(dest);
        if b.exists() {
            fs::remove_file(&b)?;
        }
        fs::rename(dest, &b)?;
        Some(b)
    } else {
        None
    };
    swap.placed.push(Placed { from: from.to_path_buf(), dest: dest.to_path_buf(), backup, moved_in: false });
    fs::rename(from, dest)?;
    if let Some(last) = swap.placed.last_mut() {
        last.moved_in = true;
    }
    Ok(())
}

/// At start: deletes the `<name>.old` files an update left in `dir` (only where `<name>` itself is there, so
/// nothing else is touched). Returns how many couldn't be deleted yet (the previous exe may still be closing).
pub fn remove_leftovers(dir: &Path) -> usize {
    let Ok(entries) = fs::read_dir(dir) else { return 0 };
    let mut left = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else { continue };
        let Some(base) = name.strip_suffix(OLD_SUFFIX) else { continue };
        if base.is_empty() || !dir.join(base).is_file() || !path.is_file() {
            continue;
        }
        if fs::remove_file(&path).is_err() {
            left += 1;
        }
    }
    left
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// A new, empty folder for one test.
    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("destinova-update-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn read(p: &Path) -> String { fs::read_to_string(p).unwrap() }

    /// The app's folder with the running version, and an unpacked update next to it.
    fn setup(name: &str) -> (PathBuf, PathBuf, PathBuf) {
        let dir = temp(name);
        let install = dir.join("Destinova Studio");
        fs::create_dir_all(&install).unwrap();
        fs::write(install.join(EXE_NAME), "old exe").unwrap();
        fs::write(install.join("How to run.txt"), "old notes").unwrap();
        fs::write(install.join("my-notes.txt"), "the owner's own file").unwrap();
        let new_root = install.join(STAGING_DIR).join("build-7").join("Destinova Studio");
        fs::create_dir_all(new_root.join("data")).unwrap();
        fs::write(new_root.join(EXE_NAME), "new exe").unwrap();
        fs::write(new_root.join("How to run.txt"), "new notes").unwrap();
        fs::write(new_root.join("data").join("extra.bin"), "new data").unwrap();
        (dir, install, new_root)
    }

    #[test]
    fn checksums() {
        let dir = temp("sha");
        let f = dir.join("a.zip");
        fs::write(&f, b"abc").unwrap();
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        assert_eq!(sha256_file(&f).unwrap(), abc);
        assert!(verify(&f, abc, 3).is_ok());
        assert!(verify(&f, &abc.to_uppercase(), 3).is_ok());
        assert!(verify(&f, abc, 4).is_err(), "wrong size");
        assert!(verify(&f, &"0".repeat(64), 3).is_err(), "wrong checksum");
        assert!(verify(&dir.join("missing.zip"), abc, 3).is_err());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn unpacks_and_finds_the_app() {
        let dir = temp("unpack");
        let zip_path = dir.join("u.zip");
        {
            let mut w = zip::ZipWriter::new(fs::File::create(&zip_path).unwrap());
            let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
            w.add_directory("Destinova Studio/", opts).unwrap();
            w.start_file("Destinova Studio/DestinovaStudio.exe", opts).unwrap();
            w.write_all(b"new exe").unwrap();
            w.start_file("Destinova Studio/How to run.txt", opts).unwrap();
            w.write_all(b"notes").unwrap();
            w.finish().unwrap();
        }
        let out = dir.join("out");
        unpack(&zip_path, &out).unwrap();
        let root = find_app_root(&out).unwrap();
        assert_eq!(root, out.join("Destinova Studio"));
        assert_eq!(read(&root.join(EXE_NAME)), "new exe");
        assert_eq!(find_app_root(&root).unwrap(), root);
        assert!(find_app_root(&dir.join("nothing")).is_none());

        // A name that climbs out of the folder is refused.
        let evil = dir.join("evil.zip");
        {
            let mut w = zip::ZipWriter::new(fs::File::create(&evil).unwrap());
            let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
            w.start_file("../escaped.txt", opts).unwrap();
            w.write_all(b"x").unwrap();
            w.finish().unwrap();
        }
        assert!(unpack(&evil, &dir.join("out2")).is_err());
        assert!(!dir.join("escaped.txt").exists());
        assert!(unpack(&dir.join("missing.zip"), &out).is_err());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn ready_marker() {
        let dir = temp("ready");
        assert!(read_ready(&dir).is_none());
        let staged = Staged { build: 7, root: PathBuf::from("build-7").join("Destinova Studio") };
        write_ready(&dir, &staged).unwrap();
        assert!(read_ready(&dir).is_none(), "the files aren't there");
        fs::create_dir_all(dir.join(&staged.root)).unwrap();
        fs::write(dir.join(&staged.root).join(EXE_NAME), "x").unwrap();
        assert_eq!(read_ready(&dir), Some(staged));
        write_ready(&dir, &Staged { build: 7, root: PathBuf::from("..") }).unwrap();
        assert!(read_ready(&dir).is_none(), "a root outside the staging folder");
        fresh_staging(&dir).unwrap();
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn swap_then_finish_then_cleanup() {
        let (dir, install, new_root) = setup("swap");
        let swap = swap_in(&new_root, &install, EXE_NAME).unwrap();
        assert_eq!(swap.exe, install.join(EXE_NAME));
        assert_eq!(read(&install.join(EXE_NAME)), "new exe");
        assert_eq!(read(&install.join("How to run.txt")), "new notes");
        assert_eq!(read(&install.join("data").join("extra.bin")), "new data");
        assert_eq!(read(&install.join("DestinovaStudio.exe.old")), "old exe");
        assert_eq!(read(&install.join("How to run.txt.old")), "old notes");
        assert_eq!(read(&install.join("my-notes.txt")), "the owner's own file");

        swap.finish();
        assert!(!install.join("How to run.txt.old").exists());
        assert!(!install.join("DestinovaStudio.exe.old").exists());

        // What the new exe does at start, when the old one couldn't be deleted yet.
        fs::write(install.join("DestinovaStudio.exe.old"), "old exe").unwrap();
        fs::write(install.join("unrelated.old"), "kept: there's no 'unrelated' next to it").unwrap();
        assert_eq!(remove_leftovers(&install), 0);
        assert!(!install.join("DestinovaStudio.exe.old").exists());
        assert!(install.join("unrelated.old").exists());
        assert!(install.join(EXE_NAME).exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rollback_restores_everything() {
        let (dir, install, new_root) = setup("rollback");
        let swap = swap_in(&new_root, &install, EXE_NAME).unwrap();
        // The new exe wouldn't start: undo.
        swap.rollback().unwrap();
        assert_eq!(read(&install.join(EXE_NAME)), "old exe");
        assert_eq!(read(&install.join("How to run.txt")), "old notes");
        assert!(!install.join("data").join("extra.bin").exists());
        assert!(!install.join("DestinovaStudio.exe.old").exists());
        assert!(!install.join("How to run.txt.old").exists());
        // The new files are back in the staging folder, ready for another try.
        assert_eq!(read(&new_root.join(EXE_NAME)), "new exe");
        assert_eq!(read(&new_root.join("data").join("extra.bin")), "new data");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn failure_part_way_is_undone() {
        let (dir, install, new_root) = setup("partway");
        // A file named "data" where the update needs a folder: "How to run.txt" is swapped first, then
        // "data/extra.bin" fails, before the exe is reached.
        fs::write(install.join("data"), "in the way").unwrap();
        assert!(swap_in(&new_root, &install, EXE_NAME).is_err());
        assert_eq!(read(&install.join("How to run.txt")), "old notes", "the earlier file was put back");
        assert_eq!(read(&install.join(EXE_NAME)), "old exe");
        assert_eq!(read(&install.join("data")), "in the way");
        assert!(!install.join("How to run.txt.old").exists());
        assert!(!install.join("DestinovaStudio.exe.old").exists());
        // The update is still staged, untouched, for another try.
        assert_eq!(read(&new_root.join(EXE_NAME)), "new exe");
        assert_eq!(read(&new_root.join("How to run.txt")), "new notes");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn installs_under_the_exes_own_name() {
        let (dir, install, new_root) = setup("renamed");
        fs::rename(install.join(EXE_NAME), install.join("Studio.exe")).unwrap();
        let swap = swap_in(&new_root, &install, "Studio.exe").unwrap();
        assert_eq!(swap.exe, install.join("Studio.exe"));
        assert_eq!(read(&install.join("Studio.exe")), "new exe");
        assert_eq!(read(&install.join("Studio.exe.old")), "old exe");
        assert!(!install.join(EXE_NAME).exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn no_exe_no_swap() {
        let (dir, install, new_root) = setup("noexe");
        fs::remove_file(new_root.join(EXE_NAME)).unwrap();
        assert!(swap_in(&new_root, &install, EXE_NAME).is_err());
        assert_eq!(read(&install.join("How to run.txt")), "old notes");
        assert!(!install.join("How to run.txt.old").exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn writable_folders() {
        let dir = temp("writable");
        assert!(writable(&dir));
        assert!(!writable(&dir.join("missing")));
        let _ = fs::remove_dir_all(dir);
    }
}
