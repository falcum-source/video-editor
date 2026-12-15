//! The interchange files other editors write that a project can be brought in from, as in
//! Core/Sources/EditorCore/Import/ProjectImporter.swift. Premiere Pro and LumaFusion's own project files are
//! undocumented, so their edits come in through one of these: FCPXML (Final Cut Pro, LumaFusion, DaVinci Resolve),
//! Final Cut Pro 7 XML (Premiere Pro, Resolve) or a CMX 3600 EDL (any editor).

use super::builder::{file_stem, last_path_component, path_extension};
use super::{edl, fcpxml, xmeml, xml_tree};
use crate::model::{Id, MediaKind, Project};
use crate::time::{FrameRate, Time};
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ImportFormat { Fcpxml, Xmeml, Edl }

impl ImportFormat {
    pub const ALL: [ImportFormat; 3] = [ImportFormat::Fcpxml, ImportFormat::Xmeml, ImportFormat::Edl];

    pub fn title(self) -> &'static str {
        match self {
            ImportFormat::Fcpxml => "Final Cut Pro XML (FCPXML)",
            ImportFormat::Xmeml => "Final Cut Pro 7 XML",
            ImportFormat::Edl => "EDL (CMX 3600)",
        }
    }

    /// The file name endings a file picker should offer. `.fcpxmld` is a folder: the `Info.fcpxml` inside it is read.
    pub const FILE_EXTENSIONS: [&'static str; 4] = ["fcpxml", "fcpxmld", "xml", "edl"];

    /// What kind of file this is, from its contents first (an `.xml` can be either XML kind) and its name second.
    pub fn detect(data: &[u8], file_name: &str) -> Option<ImportFormat> {
        let head = String::from_utf8_lossy(&data[..data.len().min(4096)]);
        if head.contains("<fcpxml") { return Some(ImportFormat::Fcpxml); }
        if head.contains("<xmeml") { return Some(ImportFormat::Xmeml); }
        let ext = path_extension(file_name).to_lowercase();
        let trimmed = head.trim_matches(|c: char| c.is_whitespace() || c == '\u{FEFF}');
        if trimmed.starts_with('<') {
            // Some other XML: only trust the name.
            return if ext == "fcpxml" || ext == "fcpxmld" { Some(ImportFormat::Fcpxml) } else { None };
        }
        if ext == "edl" { return Some(ImportFormat::Edl); }
        let lines: Vec<&str> = head.split(|c: char| matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}'))
            .filter(|l| !l.is_empty()).collect();
        if lines.iter().any(|l| l.starts_with("TITLE:") || l.starts_with("FCM:")) { return Some(ImportFormat::Edl); }
        if lines.iter().any(|l| edl::is_event_line(l)) { return Some(ImportFormat::Edl); }
        None
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ImportError {
    UnknownFormat,
    /// The file couldn't be read as its format (broken XML, wrong encoding); the reason is for the user.
    Unreadable(String),
    /// The file holds no timeline to bring in.
    NoSequence,
}

impl fmt::Display for ImportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ImportError::UnknownFormat => f.write_str("This isn't a timeline file this app can read (FCPXML, Final Cut Pro 7 XML or an EDL)."),
            ImportError::Unreadable(why) => write!(f, "The file couldn't be read: {why}"),
            ImportError::NoSequence => f.write_str("The file holds no timeline to bring in."),
        }
    }
}

impl std::error::Error for ImportError {}

/// A file the imported project uses. The project's media item with the same `id` has `file_name` "" until the user
/// points the app at the file (`Project::relink`).
#[derive(Clone, Debug, PartialEq)]
pub struct ImportedMedia {
    /// The `MediaItem` id in the imported project.
    pub id: Id,
    pub name: String,
    /// Where the file was on the machine that wrote the project: a `file://` URL or a plain path, as in the file.
    /// Empty when the file doesn't say (an EDL often only names the reel).
    pub original_path: String,
    pub kind: MediaKind,
    /// The file's length as the project file gives it, if it does.
    pub duration: Option<Time>,
    pub width: i64,
    pub height: i64,
    pub frame_rate: Option<FrameRate>,
    pub has_audio: bool,
    /// The tape or camera roll name (EDL, Final Cut Pro 7 XML), when given.
    pub reel: Option<String>,
    /// The clips' places in this file are timecodes (an EDL), not times from the file's start: when relinking, pass
    /// the file's own start timecode (`Project::relink`'s `timecode_start`).
    pub source_times_are_timecode: bool,
}

impl ImportedMedia {
    /// The file's own name, from `original_path` (or `name` when there is no path).
    pub fn original_file_name(&self) -> String {
        if self.original_path.is_empty() { return self.name.clone(); }
        // As Foundation's `URL(string:)?.path` (percent-decoded, "" when that fails), then decoded once more.
        let path = percent_decode(&url_path(&self.original_path), true).unwrap_or_default();
        let decoded = percent_decode(&path, false).unwrap_or(path);
        decoded.split('/').rfind(|p| !p.is_empty()).map(str::to_string).unwrap_or_else(|| self.name.clone())
    }
}

/// The path part of a URL ("file://localhost/a/b.mov" gives "/a/b.mov"); a plain path as it is.
fn url_path(text: &str) -> String {
    let Some(i) = text.find("://") else { return text.to_string() };
    let scheme = &text[..i];
    if scheme.is_empty() || !scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c)) { return text.to_string(); }
    let rest = &text[i + 3..];
    let path = rest.find('/').map_or("", |j| &rest[j..]);
    let end = path.find(['?', '#']).unwrap_or(path.len());
    path[..end].to_string()
}

/// `%20` and the like turned back into the characters; None when that isn't UTF-8. A `%` without two hex digits
/// after it is kept as it is when `lenient` (as in a URL Foundation made from text), refused otherwise.
fn percent_decode(text: &str, lenient: bool) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let byte = text.get(i + 1..i + 3).filter(|h| h.bytes().all(|b| b.is_ascii_hexdigit()))
                .and_then(|h| u8::from_str_radix(h, 16).ok());
            let Some(byte) = byte else {
                if !lenient { return None; }
                out.push(b'%');
                i += 1;
                continue;
            };
            out.push(byte);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[derive(Clone, Debug)]
pub struct ImportedProject {
    pub format: ImportFormat,
    /// Media items keep `file_name` "" until relinked. Titles are part of it but need no file and aren't in `media`.
    pub project: Project,
    /// Every file to relink, in the order first used.
    pub media: Vec<ImportedMedia>,
    /// What couldn't be brought in, or was changed to fit, in plain words for the user.
    pub warnings: Vec<String>,
}

/// Reads an interchange file into a new project. Nothing unsupported fails the import: it becomes a warning.
/// `frame_rate` is only used for an EDL, which doesn't say its rate (it is guessed otherwise, with a warning).
pub fn import_project(data: &[u8], file_name: &str, frame_rate: Option<FrameRate>) -> Result<ImportedProject, ImportError> {
    let format = ImportFormat::detect(data, file_name).ok_or(ImportError::UnknownFormat)?;
    let fallback = file_stem(last_path_component(file_name));
    let name = if fallback.is_empty() { "Imported" } else { fallback };
    let builder = match format {
        ImportFormat::Fcpxml => fcpxml::read(&xml_tree::parse(data)?, name)?,
        ImportFormat::Xmeml => xmeml::read(&xml_tree::parse(data)?, name)?,
        ImportFormat::Edl => edl::read(data, name, frame_rate)?,
    };
    let mut result = builder.build();
    result.format = format;
    Ok(result)
}
