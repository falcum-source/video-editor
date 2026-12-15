//! Bringing in another editor's timeline (File > Import project…) and finding its footage again, as the iPad app
//! does in App/Sources/Engine/EditorModel+ProjectImport.swift. The reading itself is the core's
//! (editor_core::import); this is the part that touches files.
// The File menu uses these next; until then nothing calls them.
#![allow(dead_code)]

use editor_core::import::{self, ImportFormat, ImportedProject};
use editor_core::{FrameRate, Id, Project, Time};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// Reads an exported timeline (FCPXML, an FCPXMLD package, Final Cut Pro 7 XML or an EDL) into a new project, not
/// saved yet, with what couldn't be brought in or was changed, in plain words. Its media has no files yet: see
/// `FolderIndex` and `Project::relink`.
pub fn import_project(path: &Path) -> Result<(Project, Vec<String>), String> {
    import_project_at_rate(path, None).map(|r| (r.project, r.warnings))
}

/// As `import_project`, with the frame rate for an EDL (which doesn't say its own; it is guessed when None) and the
/// list of files to find.
pub fn import_project_at_rate(path: &Path, frame_rate: Option<FrameRate>) -> Result<ImportedProject, String> {
    let data = read_timeline(path)?;
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    import::import_project(&data, &name, frame_rate).map_err(|e| e.to_string())
}

/// The file name endings to offer in the open dialog.
pub fn file_extensions() -> &'static [&'static str] { &ImportFormat::FILE_EXTENSIONS }

/// The timeline file's contents; for an FCPXMLD package (a folder), its `Info.fcpxml`, or any FCPXML at its top.
fn read_timeline(path: &Path) -> Result<Vec<u8>, String> {
    let read = |p: &Path| std::fs::read(p).map_err(|e| format!("Couldn't read {}: {e}", p.display()));
    if !path.is_dir() { return read(path); }
    let info = path.join("Info.fcpxml");
    if info.is_file() { return read(&info); }
    let other = std::fs::read_dir(path).map_err(|e| format!("Couldn't read {}: {e}", path.display()))?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .find(|p| p.extension().is_some_and(|x| x.eq_ignore_ascii_case("fcpxml")));
    match other {
        Some(p) => read(&p),
        None => Err("The package has no Info.fcpxml.".into()),
    }
}

/// Whether a media item's clips start at source times that are timecodes (an EDL's): then the file's own start
/// timecode is passed to `Project::relink`. Known nowhere else once imported: an EDL's clips start an hour or more
/// into their source, far past any file's length.
pub fn uses_timecode(project: &Project, media_id: Id) -> bool {
    project.tracks.iter().flat_map(|t| &t.clips)
        .any(|c| c.media_id == media_id && c.source_start >= Time::seconds(600.0))
}

/// The files in a folder and the folders in it, by name, for finding an imported project's footage.
pub struct FolderIndex {
    root: PathBuf,
    /// Lower-cased full name ("a001c003.mov") to the files with it, shallowest first.
    by_name: HashMap<String, Vec<PathBuf>>,
    /// Lower-cased name without its extension ("a001c003").
    by_stem: HashMap<String, Vec<PathBuf>>,
    /// The folder had more files than are looked at.
    pub stopped_early: bool,
}

impl FolderIndex {
    /// How deep into folders the search goes, and how many files it looks at: enough for a shoot's card dumps,
    /// without walking a whole drive when the user picks one.
    pub const MAX_DEPTH: usize = 8;
    pub const MAX_FILES: usize = 50_000;

    /// Fails for a folder that can't be read at all, rather than finding nothing.
    pub fn new(root: &Path) -> Result<FolderIndex, String> {
        std::fs::read_dir(root).map_err(|e| format!("Couldn't open {}: {e}", root.display()))?;
        let mut index = FolderIndex { root: root.to_path_buf(), by_name: HashMap::new(), by_stem: HashMap::new(), stopped_early: false };
        // Level by level, so the shallowest copy of a name comes first.
        let mut level = vec![root.to_path_buf()];
        let mut count = 0;
        'walk: for _ in 0..=Self::MAX_DEPTH {
            let mut next = vec![];
            level.sort();
            for folder in &level {
                let Ok(entries) = std::fs::read_dir(folder) else { continue };
                let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path()))
                    .filter(|p| !p.file_name().is_some_and(|n| n.to_string_lossy().starts_with('.'))).collect();
                paths.sort();
                for path in paths {
                    if path.is_dir() { next.push(path); continue; }
                    if !path.is_file() { continue; }
                    count += 1;
                    if count > Self::MAX_FILES { index.stopped_early = true; break 'walk; }
                    let name = path.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
                    index.by_stem.entry(import::builder::file_stem(&name).to_string()).or_default().push(path.clone());
                    index.by_name.entry(name).or_default().push(path);
                }
            }
            if next.is_empty() { break; }
            level = next;
        }
        Ok(index)
    }

    /// The files that match a name (an `ImportedMedia::original_file_name()`): the same full name first, ignoring
    /// case; otherwise the same name without the extension ("A001C003" or "A001C003.MXF" finds "a001c003.mov").
    pub fn files_named(&self, name: &str) -> &[PathBuf] {
        let wanted = name.trim().to_lowercase();
        if wanted.is_empty() { return &[]; }
        if let Some(exact) = self.by_name.get(&wanted) { return exact; }
        let stem = import::builder::file_stem(&wanted);
        self.by_stem.get(stem).or_else(|| self.by_stem.get(&wanted)).map_or(&[], |v| v.as_slice())
    }

    /// The file's place under the chosen folder, for notes.
    pub fn relative_path(&self, file: &Path) -> String {
        file.strip_prefix(&self.root).map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or_else(|_| file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default())
    }
}

/// For each media item still without a file, the file in the folder that matches its original name, if any, with
/// notes for the user (names several files matched, a folder too big to search all of). Each match is then copied
/// in and passed to `Project::relink`, with `uses_timecode` saying whether to give the file's start timecode.
pub fn match_files(project: &Project, imported: &ImportedProject, folder: &FolderIndex) -> (Vec<(Id, PathBuf)>, Vec<String>) {
    let mut found = vec![];
    let mut notes = vec![];
    let mut wanted: Vec<(Id, String)> = imported.media.iter()
        .filter(|m| project.media_item(m.id).is_some_and(|i| i.file_name.is_empty()))
        .map(|m| (m.id, m.original_file_name())).collect();
    // In name order, so the notes come in an order the user can follow.
    wanted.sort_by_key(|w| w.1.to_lowercase());
    for (id, name) in wanted {
        let matches = folder.files_named(&name);
        let Some(first) = matches.first() else { continue };
        if matches.len() > 1 { notes.push(format!("Several files are named {name}; used {}.", folder.relative_path(first))); }
        found.push((id, first.clone()));
    }
    if folder.stopped_early {
        notes.push("The folder has too many files to search all of them; choose the folder the footage is in.".into());
    }
    (found, notes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("import-project-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn imports_an_edl_and_finds_its_files() {
        let dir = temp("edl");
        let edl = dir.join("cut.edl");
        std::fs::write(&edl, "TITLE: Cut\n\
            001  AX       V     C        01:00:00:00 01:00:01:00 01:00:00:00 01:00:01:00\n\
            * FROM CLIP NAME: A001.MXF\n").unwrap();
        let (project, warnings) = import_project(&edl).unwrap();
        assert_eq!(project.name, "Cut");
        assert!(warnings.iter().any(|w| w.contains("frame rate")));
        let id = project.media[0].id;
        assert!(uses_timecode(&project, id));

        let footage = dir.join("card").join("CLIPS");
        std::fs::create_dir_all(&footage).unwrap();
        std::fs::write(footage.join("a001.mov"), b"").unwrap();
        let index = FolderIndex::new(&dir).unwrap();
        let imported = import_project_at_rate(&edl, Some(FrameRate::FPS25)).unwrap();
        let (found, notes) = match_files(&imported.project, &imported, &index);
        assert_eq!(found.len(), 1);
        assert_eq!(index.relative_path(&found[0].1), "card/CLIPS/a001.mov");
        assert!(notes.is_empty());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn reads_the_fcpxml_inside_a_package() {
        let dir = temp("pkg");
        let package = dir.join("Trip.fcpxmld");
        std::fs::create_dir_all(&package).unwrap();
        std::fs::write(package.join("Info.fcpxml"), r#"<fcpxml version="1.10"><resources>
            <format id="r1" frameDuration="1/25s" width="1280" height="720"/>
            <asset id="a" name="A" start="0s" duration="10s" hasVideo="1" format="r1" src="file:///a.mov"/></resources>
            <project name="Trip"><sequence format="r1"><spine><asset-clip ref="a" offset="0s" duration="2s"/></spine></sequence></project></fcpxml>"#).unwrap();
        let (project, _) = import_project(&package).unwrap();
        assert_eq!(project.name, "Trip");
        assert_eq!(project.settings.width, 1280);
        assert!(import_project(&dir.join("missing.edl")).is_err());
        std::fs::remove_dir_all(&dir).ok();
    }
}
