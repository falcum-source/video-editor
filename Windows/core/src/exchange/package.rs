//! An exported file with its media, as one folder, as Core/Sources/EditorCore/Exchange/ExchangePackage.swift:
//! `<Name>/<Name>.fcpxml` (or `.xml`, `.edl`) and `<Name>/Media/…`, the paths in the file being relative to it.
//! Written as a zip or as a folder.

use super::{split_extension, ExchangeExport, ExchangeOptions};
use crate::archive::zip::{path_components, path_is_safe, ZipDeflateCodec, ZipResult, ZipWriter};
use crate::model::Id;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

/// The folder's name for a project.
pub fn folder_name(export: &ExchangeExport) -> String { split_extension(&export.file_name).0.to_string() }

/// One file of the package: its path inside, and either the exported file's bytes or a media file on disk.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    pub path: String,
    pub data: Option<Vec<u8>>,
    pub file: Option<PathBuf>,
}

/// The paths in the package, each with what goes there. `files` gives each media id's file (the one in the
/// project); ids without one are left out (the exported file still names them).
pub fn contents(export: &ExchangeExport, files: &HashMap<Id, PathBuf>, options: &ExchangeOptions) -> Vec<Entry> {
    let folder = folder_name(export);
    let mut out = vec![Entry { path: format!("{folder}/{}", export.file_name), data: Some(export.data.clone()), file: None }];
    let mut seen = HashSet::new();
    for media in &export.media {
        let Some(file) = files.get(&media.media_id) else { continue };
        let sub = if options.media_folder.is_empty() { String::new() } else { format!("{}/", options.media_folder) };
        let path = format!("{folder}/{sub}{}", media.exported_name);
        if !path_is_safe(&path) || !seen.insert(path.to_lowercase()) { continue; }
        out.push(Entry { path, data: None, file: Some(file.clone()) });
    }
    out
}

/// Writes the package as a zip at `to` (replacing what is there). Media files are stored as they are; the
/// exported file is deflated when `codec` is given.
pub fn write_zip(export: &ExchangeExport, files: &HashMap<Id, PathBuf>, to: &Path, options: &ExchangeOptions,
                 codec: Option<Box<dyn ZipDeflateCodec>>) -> ZipResult<()> {
    let compress = codec.is_some();
    let mut writer = ZipWriter::create(to, codec)?;
    for entry in contents(export, files, options) {
        if let Some(data) = &entry.data { writer.add_data(&entry.path, data, compress, None)?; }
        if let Some(file) = &entry.file { writer.add_file(&entry.path, file, None)?; }
    }
    writer.finish()
}

/// Writes the package as a folder inside `parent` (replacing one of the same name); media is copied. Gives the
/// folder.
pub fn write_folder(export: &ExchangeExport, files: &HashMap<Id, PathBuf>, parent: &Path, options: &ExchangeOptions)
                    -> std::io::Result<PathBuf> {
    let root = parent.join(folder_name(export));
    let _ = std::fs::remove_dir_all(&root);
    for entry in contents(export, files, options) {
        let parts = path_components(&entry.path).map_err(|e| std::io::Error::other(format!("{e:?}")))?;
        let target = parts.iter().fold(parent.to_path_buf(), |p, part| p.join(part));
        if let Some(dir) = target.parent() { std::fs::create_dir_all(dir)?; }
        if let Some(data) = &entry.data { std::fs::write(&target, data)?; }
        if let Some(file) = &entry.file { std::fs::copy(file, &target)?; }
    }
    Ok(root)
}
