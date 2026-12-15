//! Project archives and saved versions, as the iPad's App/Sources/Engine/Archive (ProjectArchiver.swift,
//! VersionKeeper.swift): the formats are the core's (editor_core::archive), so a `.destinova` file made on either
//! device opens on the other, and both read each other's `Versions/` folder.
//!
//! - `export_archive` packs a project folder (its project file, the media its project names, its side files) into a
//!   `.destinova` zip; `import_archive` unpacks one as a new project. Trimming media to the used parts needs a
//!   remuxer the Windows app doesn't have yet: a trimmed archive is written with whole media, and says so.
//! - `VersionKeeper` keeps a project's versions: automatic ones every few minutes of editing, named ones, and
//!   the project read back from one.
//!
//! Nothing here touches the screen; archives are slow, so the screens run them on a thread of their own.

use crate::store;
use editor_core::archive::project_archive::{self as pa, ArchiveManifest, ArchiveMediaMode, ArchivedMedia, ManifestError};
use editor_core::archive::versions::{ProjectVersion, VersionIndex, VersionKind};
use editor_core::archive::zip::{path_components, path_is_safe, ZipDeflateCodec, ZipError, ZipReader, ZipWriter};
use editor_core::{Id, MediaItem, Project, Time};
use std::collections::HashSet;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

/// Raw deflate both ways (flate2), for the project file and side files; media is stored as it is.
pub struct Deflate;

impl ZipDeflateCodec for Deflate {
    fn deflate(&self, data: &[u8]) -> Result<Vec<u8>, String> {
        let mut e = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        e.write_all(data).map_err(|e| e.to_string())?;
        e.finish().map_err(|e| e.to_string())
    }

    fn inflate(&self, data: &[u8], uncompressed_size: usize) -> Result<Vec<u8>, String> {
        let mut out = Vec::with_capacity(uncompressed_size);
        flate2::read::DeflateDecoder::new(data).read_to_end(&mut out).map_err(|e| e.to_string())?;
        Ok(out)
    }
}

/// Who made an archive, as its manifest says.
pub fn creator() -> String { format!("Destinova Studio {} (Windows)", env!("CARGO_PKG_VERSION")) }

/// Seconds since 1970, as the core's dates are.
pub fn now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// An archive's error in words for the owner.
fn failure(e: ZipError) -> String {
    match e {
        ZipError::NotAZip => "This isn't a Destinova Studio project file.".into(),
        ZipError::Io(why) => why,
        _ => "This project file is damaged and can't be opened.".into(),
    }
}

fn manifest_failure(e: ManifestError) -> String {
    match e {
        ManifestError::NotAnArchive => "This isn't a Destinova Studio project file.".into(),
        ManifestError::NewerFormat(_) => "This project was made with a newer version of Destinova Studio. Update the app to open it.".into(),
        ManifestError::Damaged(_) => "This project file is damaged and can't be opened.".into(),
    }
}

// MARK: Export

/// A finished archive: where it is, what it holds, and notes for the owner (missing files, media kept whole).
#[derive(Debug)]
pub struct ArchiveDone {
    pub path: PathBuf,
    pub manifest: ArchiveManifest,
    pub notes: Vec<String>,
}

/// Packs `project` (saved in `folder`) into a new archive at `dest`, replacing what is there; written beside it and
/// moved into place when whole. `progress` gets 0…1; `cancel` stops it (nothing is left behind).
pub fn export_archive(project: &Project, folder: &Path, dest: &Path, media: ArchiveMediaMode, cancel: &AtomicBool,
                      progress: &mut dyn FnMut(f64)) -> Result<ArchiveDone, String> {
    let mut notes = vec![];
    let mode = if media == ArchiveMediaMode::Trimmed {
        notes.push("Trimming media isn't available on Windows yet, so the media is included whole.".to_string());
        ArchiveMediaMode::All
    } else {
        media
    };
    let media_folder = store::media_folder(folder);
    // The media files, with their manifest entries.
    let mut files: Vec<(String, PathBuf)> = vec![];
    let mut entries: Vec<ArchivedMedia> = vec![];
    for item in project.media.iter().filter(|m| m.has_file()) {
        let mut entry = ArchivedMedia {
            media_id: item.id, file_name: String::new(), original_file_name: item.file_name.clone(),
            source_offset: Time::ZERO, duration: item.duration, byte_count: 0,
        };
        let file = media_folder.join(&item.file_name);
        let path = pa::media_path(&item.file_name);
        if mode != ArchiveMediaMode::None && !item.file_name.is_empty() {
            if !file.is_file() {
                notes.push(format!("The file of {} is missing; it is left out.", shown(item)));
            } else if path_is_safe(&path) && !files.iter().any(|f| f.0 == path) {
                entry.file_name = item.file_name.clone();
                entry.byte_count = fs::metadata(&file).map(|m| m.len() as i64).unwrap_or(0);
                files.push((path, file));
            }
        }
        entries.push(entry);
    }
    let side = side_files(folder);
    let manifest = ArchiveManifest::new(now(), &creator(), project, mode, Time::ZERO, entries);
    let total: u64 = files.iter().chain(side.iter()).map(|f| fs::metadata(&f.1).map(|m| m.len()).unwrap_or(0)).sum::<u64>().max(1);

    let dir = dest.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let partial = dir.join(format!(".partial-{}", Id::new()));
    let result = (|| -> Result<(), String> {
        let mut w = ZipWriter::create(&partial, Some(Box::new(Deflate))).map_err(failure)?;
        w.add_data(pa::MANIFEST_PATH, &manifest.encoded(), true, None).map_err(failure)?;
        w.add_data(pa::PROJECT_PATH, project.encode().as_bytes(), true, None).map_err(failure)?;
        let mut done = 0u64;
        for (path, file) in side.iter().chain(files.iter()) {
            if cancel.load(Ordering::Relaxed) { return Err("Cancelled.".into()); }
            let is_media = path.starts_with(pa::MEDIA_FOLDER);
            if is_media {
                w.add_file(path, file, None).map_err(failure)?;
            } else {
                let data = fs::read(file).map_err(|e| store::friendly("Couldn't read a project file", &e))?;
                w.add_data(path, &data, true, None).map_err(failure)?;
            }
            done += fs::metadata(file).map(|m| m.len()).unwrap_or(0);
            progress((done as f64 / total as f64).min(0.99));
        }
        w.finish().map_err(failure)?;
        let _ = fs::remove_file(dest);
        fs::rename(&partial, dest).map_err(|e| store::friendly("Couldn't save the archive", &e))
    })();
    if let Err(e) = result {
        let _ = fs::remove_file(&partial);
        return Err(e);
    }
    progress(1.0);
    Ok(ArchiveDone { path: dest.to_path_buf(), manifest, notes })
}

fn shown(item: &MediaItem) -> &str { if item.name.is_empty() { &item.file_name } else { &item.name } }

/// The side files of a project folder that go in an archive (thumbnail, LUTs, transcripts, analyses), by their path
/// inside the archive.
fn side_files(folder: &Path) -> Vec<(String, PathBuf)> {
    fn walk(dir: &Path, prefix: &str, out: &mut Vec<(String, PathBuf)>) {
        let Ok(entries) = fs::read_dir(dir) else { return };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let relative = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
            let path = e.path();
            if path.is_dir() {
                // Media is chosen by the project, and caches and versions stay: not even walked through.
                if !prefix.is_empty() || pa::SIDE_FOLDERS.contains(&name.as_str()) { walk(&path, &relative, out); }
            } else if pa::includes(&relative) {
                out.push((relative, path));
            }
        }
    }
    let mut out = vec![];
    walk(folder, "", &mut out);
    out.sort();
    out
}

// MARK: Import

/// An archive opened as a new project.
#[derive(Debug)]
#[allow(dead_code)] // the screens use the folder and notes; the rest is for relinking and the tests
pub struct Imported {
    pub folder: PathBuf,
    pub project: Project,
    /// Media whose files weren't in the archive: unlinked, to relink.
    pub unlinked: Vec<MediaItem>,
    pub notes: Vec<String>,
}

/// Only the manifest: what an archive holds, without unpacking it.
#[allow(dead_code)] // for showing an archive before it is opened
pub fn read_manifest(path: &Path) -> Result<ArchiveManifest, String> {
    let reader = ZipReader::open(path, Some(Box::new(Deflate))).map_err(failure)?;
    let entry = reader.entry(pa::MANIFEST_PATH).ok_or("This isn't a Destinova Studio project file.")?;
    ArchiveManifest::decode(&reader.data(entry).map_err(failure)?).map_err(manifest_failure)
}

/// Unpacks an archive as a new project folder in `projects` (the store's folder), with a new id. Made in a hidden
/// folder and then given its name, so a half-unpacked project is never listed.
pub fn import_archive(path: &Path, projects: &Path, progress: &mut dyn FnMut(f64)) -> Result<Imported, String> {
    let new_id = Id::new();
    let making = projects.join(format!(".import-{new_id}"));
    let result = (|| -> Result<Imported, String> {
        let reader = ZipReader::open(path, Some(Box::new(Deflate))).map_err(failure)?;
        let (Some(m), Some(p)) = (reader.entry(pa::MANIFEST_PATH), reader.entry(pa::PROJECT_PATH)) else {
            return Err("This isn't a Destinova Studio project file.".into());
        };
        ArchiveManifest::decode(&reader.data(m).map_err(failure)?).map_err(manifest_failure)?;
        let text = String::from_utf8(reader.data(p).map_err(failure)?).map_err(|_| "This project file is damaged and can't be opened.")?;
        let project = Project::decode(&text)?;
        let wanted: Vec<_> = reader.entries.iter().filter(|e| {
            if e.is_directory() { return false; }
            let Ok(parts) = path_components(&e.path) else { return false };
            if parts.len() == 2 && parts[0] == pa::MEDIA_FOLDER { return !parts[1].starts_with('.'); }
            pa::includes(&e.path)
        }).cloned().collect();
        let total = wanted.iter().map(|e| e.uncompressed_size).sum::<u64>().max(1);
        fs::create_dir_all(making.join(pa::MEDIA_FOLDER)).map_err(|e| store::friendly("Couldn't make the project's folder", &e))?;
        let mut done = 0u64;
        let mut present = HashSet::new();
        for entry in &wanted {
            let parts = path_components(&entry.path).map_err(failure)?;
            let target = parts.iter().fold(making.clone(), |p, part| p.join(part));
            if let Some(parent) = target.parent() { let _ = fs::create_dir_all(parent); }
            let start = done;
            reader.extract(entry, &target, Some(&mut |n: u64| progress(((start + n) as f64 / total as f64).min(0.99)))).map_err(failure)?;
            done += entry.uncompressed_size;
            if parts.len() == 2 && parts[0] == pa::MEDIA_FOLDER { present.insert(parts[1].clone()); }
        }
        let (prepared, unlinked) = pa::prepare_import(&project, new_id, &present);
        store::save(&making, &prepared)?;
        let folder = projects.join(new_id.to_string());
        fs::rename(&making, &folder).map_err(|e| store::friendly("Couldn't add the project", &e))?;
        progress(1.0);
        let mut notes = vec![];
        match unlinked.len() {
            0 => {}
            1 => notes.push("1 media file wasn't in the archive: relink it to use it.".into()),
            n => notes.push(format!("{n} media files weren't in the archive: relink them to use them.")),
        }
        Ok(Imported { folder, project: prepared, unlinked, notes })
    })();
    if result.is_err() { let _ = fs::remove_dir_all(&making); }
    result
}

// MARK: Versions

/// One project's saved versions: copies of its project file in `<project>/Versions/`. Files are small and written
/// at once (a version that can't be written is only a lost safety copy: the project is saved separately).
pub struct VersionKeeper {
    folder: PathBuf,
    index: VersionIndex,
}

impl VersionKeeper {
    /// Automatic versions older than this go even under the limit.
    pub const MAX_AUTOMATIC_AGE: f64 = 60.0 * 24.0 * 60.0 * 60.0;

    pub fn open(project_folder: &Path) -> VersionKeeper {
        let folder = project_folder.join(VersionIndex::FOLDER_NAME);
        let index = read_index(&folder);
        VersionKeeper { folder, index }
    }

    /// Newest first.
    pub fn versions(&self) -> &[ProjectVersion] { self.index.versions() }

    /// Keeps the project as a version now. Nothing new is kept when the newest version already holds exactly this
    /// project (that one is given back), unless it is the user's own (`Manual`).
    pub fn take(&mut self, project: &Project, kind: VersionKind, name: &str, now: f64) -> Result<ProjectVersion, String> {
        let data = project.encode().into_bytes();
        let fingerprint = VersionIndex::fingerprint(&data);
        if kind != VersionKind::Manual && self.index.is_unchanged(&fingerprint) {
            if let Some(v) = self.index.newest() { return Ok(v.clone()); }
        }
        let version = ProjectVersion::new(name, kind, now, project, data.len() as i64, &fingerprint);
        fs::create_dir_all(&self.folder).map_err(|e| store::friendly("Couldn't save a version", &e))?;
        fs::write(self.folder.join(version.file_name()), &data).map_err(|e| store::friendly("Couldn't save a version", &e))?;
        let pruned = self.index.add(version.clone(), VersionIndex::AUTOMATIC_LIMIT, Some(Self::MAX_AUTOMATIC_AGE), now);
        for old in pruned { let _ = fs::remove_file(self.folder.join(old.file_name())); }
        self.write_index();
        Ok(version)
    }

    /// After each save: an automatic version when the last one is a few minutes old and the project changed.
    pub fn project_saved(&mut self, project: &Project, now: f64) {
        if self.index.automatic_is_due(now, VersionIndex::AUTOMATIC_INTERVAL) {
            let _ = self.take(project, VersionKind::Automatic, VersionIndex::AUTOMATIC_NAME, now);
        }
    }

    /// The name a manual version gets ("Version 3" when blank; a name in use gets " 2").
    pub fn manual_name(&self, wanted: &str) -> String { self.index.manual_name(wanted) }

    /// A version's project.
    pub fn project_of(&self, version: &ProjectVersion) -> Result<Project, String> {
        let text = fs::read_to_string(self.folder.join(version.file_name()))
            .map_err(|e| store::friendly("Couldn't read that version", &e))?;
        Project::decode(&text)
    }

    pub fn remove(&mut self, id: Id) {
        if let Some(gone) = self.index.remove(id) {
            let _ = fs::remove_file(self.folder.join(gone.file_name()));
            self.write_index();
        }
    }

    /// Renames a version; it then counts as the user's own and is never pruned. False for a blank name.
    pub fn rename(&mut self, id: Id, name: &str) -> bool {
        let ok = self.index.rename(id, name);
        if ok { self.write_index(); }
        ok
    }

    fn write_index(&self) {
        let _ = fs::create_dir_all(&self.folder);
        let file = self.folder.join(VersionIndex::INDEX_FILE_NAME);
        let partial = file.with_extension("json.part");
        if fs::write(&partial, self.index.encoded()).is_ok() { let _ = fs::rename(&partial, &file); }
    }
}

/// The list in a Versions folder. When `index.json` is missing or can't be read, the version files themselves are
/// listed (by their dates), so a damaged list never hides the copies.
fn read_index(folder: &Path) -> VersionIndex {
    if let Ok(data) = fs::read(folder.join(VersionIndex::INDEX_FILE_NAME)) {
        if let Ok(index) = VersionIndex::decode(&data) { return index; }
    }
    let mut found = vec![];
    for e in fs::read_dir(folder).into_iter().flatten().flatten() {
        let path = e.path();
        let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        if path.extension().is_none_or(|x| x != "json") || stem == "index" { continue; }
        let (Some(id), Ok(data)) = (Id::parse(&stem), fs::read(&path)) else { continue };
        let Ok(project) = Project::decode(&String::from_utf8_lossy(&data)) else { continue };
        let created = e.metadata().and_then(|m| m.modified()).ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0.0, |d| d.as_secs_f64());
        let mut v = ProjectVersion::new(VersionIndex::AUTOMATIC_NAME, VersionKind::Automatic, created, &project,
                                        data.len() as i64, &VersionIndex::fingerprint(&data));
        v.id = id;
        found.push(v);
    }
    VersionIndex::new(found)
}

/// Media items whose file isn't in `media_folder` unlinked (`file_name` empty), so relinking can find them. Gives
/// how many.
pub fn unlink_missing_files(project: &mut Project, media_folder: &Path) -> usize {
    let mut count = 0;
    for item in project.media.iter_mut().filter(|m| m.has_file() && !m.file_name.is_empty()) {
        if !media_folder.join(&item.file_name).is_file() {
            item.file_name.clear();
            count += 1;
        }
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::MediaKind;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("archive-{name}-{}", Id::new()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn project_with_media(folder: &Path) -> Project {
        let mut p = Project::new("Trip: day 1");
        for (name, bytes) in [("a.mov", vec![7u8; 5000]), ("b.wav", vec![1u8; 300])] {
            fs::create_dir_all(store::media_folder(folder)).unwrap();
            fs::write(store::media_folder(folder).join(name), bytes).unwrap();
            p.media.push(MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Video, file_name: name.into(),
                                     duration: Time::seconds(2.0), width: 1, height: 1, frame_rate: None, has_audio: false,
                                     extra: Default::default() });
        }
        p.media.push(MediaItem { file_name: "gone.mov".into(), id: Id::new(), ..p.media[0].clone() });
        store::save(folder, &p).unwrap();
        fs::create_dir_all(folder.join("LUTs")).unwrap();
        fs::write(folder.join("LUTs").join("warm.cube"), "LUT_3D_SIZE 2\n").unwrap();
        fs::create_dir_all(folder.join("Cache")).unwrap();
        fs::write(folder.join("Cache").join("big.bin"), [0u8; 10]).unwrap();
        p
    }

    #[test]
    fn an_archive_opens_as_a_new_project_with_its_media() {
        let (src, out, projects) = (temp("src"), temp("out"), temp("projects"));
        let p = project_with_media(&src);
        let dest = out.join(pa::file_name(&p.name));
        assert!(dest.ends_with("Trip day 1.destinova"));
        let mut last = 0.0;
        let done = export_archive(&p, &src, &dest, ArchiveMediaMode::All, &AtomicBool::new(false), &mut |f| last = f).unwrap();
        assert_eq!(last, 1.0);
        assert!(done.notes.iter().any(|n| n.contains("missing")));
        assert_eq!(done.manifest.media.iter().filter(|m| m.is_included()).count(), 2);
        assert_eq!(read_manifest(&dest).unwrap().project_name, "Trip: day 1");
        // No partial file left beside it.
        assert_eq!(fs::read_dir(&out).unwrap().count(), 1);

        let imported = import_archive(&dest, &projects, &mut |_| {}).unwrap();
        assert_ne!(imported.project.id, p.id);
        assert_eq!(imported.unlinked.len(), 1);
        assert_eq!(fs::read(store::media_folder(&imported.folder).join("a.mov")).unwrap().len(), 5000);
        assert!(imported.folder.join("LUTs").join("warm.cube").is_file());
        assert!(!imported.folder.join("Cache").exists());
        assert_eq!(store::open(&imported.folder).unwrap().name, "Trip: day 1");
        assert!(fs::read_dir(&projects).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().starts_with('.')));

        // Without media: every item comes back unlinked.
        let small = out.join("small.destinova");
        export_archive(&p, &src, &small, ArchiveMediaMode::None, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(fs::metadata(&small).unwrap().len() < 4000);
        assert_eq!(import_archive(&small, &projects, &mut |_| {}).unwrap().unlinked.len(), 3);
        // Not an archive.
        fs::write(out.join("junk.destinova"), b"hello").unwrap();
        assert!(import_archive(&out.join("junk.destinova"), &projects, &mut |_| {}).is_err());
        for d in [src, out, projects] { let _ = fs::remove_dir_all(d); }
    }

    #[test]
    fn versions_are_kept_named_restored_and_survive_a_lost_list() {
        let folder = temp("versions");
        let mut p = Project::new("Film");
        let mut keeper = VersionKeeper::open(&folder);
        keeper.project_saved(&p, 1000.0);
        assert_eq!(keeper.versions().len(), 1);
        // Too soon, and unchanged: nothing new.
        keeper.project_saved(&p, 1010.0);
        p.name = "Film 2".into();
        keeper.project_saved(&p, 1020.0);
        assert_eq!(keeper.versions().len(), 1);
        keeper.project_saved(&p, 1000.0 + VersionIndex::AUTOMATIC_INTERVAL + 1.0);
        assert_eq!(keeper.versions().len(), 2);
        let name = keeper.manual_name("");
        assert_eq!(name, "Version 1");
        let mine = keeper.take(&p, VersionKind::Manual, &name, 2000.0).unwrap();
        assert_eq!(keeper.versions()[0].id, mine.id);
        assert_eq!(keeper.project_of(&mine).unwrap().name, "Film 2");
        assert!(keeper.rename(mine.id, "Final cut"));
        assert!(!keeper.rename(mine.id, "  "));
        // Read again from disk, and with the list gone, from the files.
        assert_eq!(VersionKeeper::open(&folder).versions()[0].name, "Final cut");
        fs::remove_file(folder.join("Versions").join("index.json")).unwrap();
        assert_eq!(VersionKeeper::open(&folder).versions().len(), 3);
        keeper.remove(mine.id);
        assert_eq!(keeper.versions().len(), 2);
        assert!(!folder.join("Versions").join(mine.file_name()).exists());
        // Restoring: files that are gone come back unlinked.
        let mut q = Project::new("Q");
        q.media.push(MediaItem { id: Id::new(), name: "x".into(), kind: MediaKind::Video, file_name: "x.mov".into(),
                                 duration: Time::seconds(1.0), width: 1, height: 1, frame_rate: None, has_audio: false,
                                 extra: Default::default() });
        assert_eq!(unlink_missing_files(&mut q, &folder), 1);
        assert!(q.media[0].file_name.is_empty());
        let _ = fs::remove_dir_all(folder);
    }
}
