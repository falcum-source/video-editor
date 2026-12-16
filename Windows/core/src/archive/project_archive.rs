//! A project as one file to share, as Core/Sources/EditorCore/Archive/ProjectArchive.swift: a `.destinova` file,
//! which is an ordinary zip (zip.rs) holding the project folder's lasting parts:
//!
//!   manifest.json        what is inside (`ArchiveManifest`), always the first entry
//!   project.json         the project
//!   thumbnail.jpg        its picture, when it has one
//!   Media/…              the media files (all of them, only the used parts, or none: `ArchiveMediaMode`)
//!   LUTs/…  Transcripts/…  Analysis/…
//!
//! Caches (Waveforms, Cache, proxies), the list's summary.json, the undo-cleanup list and the saved versions stay
//! behind: they are made again, or belong to the device.

use super::date;
use super::zip::{path_components, path_is_safe};
use crate::model::{Clip, Id, MediaItem, MediaKind, Project};
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub const FILE_EXTENSION: &str = "destinova";
/// The exported type (App/project.yml declares it).
pub const TYPE_IDENTIFIER: &str = "com.destinova.studio.project";
pub const MIME_TYPE: &str = "application/vnd.destinova.project+zip";
pub const MANIFEST_PATH: &str = "manifest.json";
pub const PROJECT_PATH: &str = "project.json";
pub const THUMBNAIL_PATH: &str = "thumbnail.jpg";
pub const MEDIA_FOLDER: &str = "Media";
/// The folders of a project folder that travel with it, besides Media.
pub const SIDE_FOLDERS: [&str; 3] = ["LUTs", "Transcripts", "Analysis"];

/// Whether a file of a project folder (its path inside the folder, "/" between folders) goes in an archive. Media
/// files are chosen by the project (only those its media items name), not by this.
pub fn includes(relative_path: &str) -> bool {
    let Ok(parts) = path_components(relative_path) else { return false };
    if parts.len() == 1 { return parts[0] == THUMBNAIL_PATH; }
    // Hidden files (".DS_Store", a half-written "…tmp") never.
    if parts.iter().any(|p| p.starts_with('.')) { return false; }
    SIDE_FOLDERS.contains(&parts[0].as_str())
}

/// "Trip.destinova" for a project named "Trip": the name without what a file name can't hold on any system.
pub fn file_name(project_name: &str) -> String {
    const UNWANTED: &str = "/\\:*?\"<>|";
    let cleaned: String = project_name.chars()
        .map(|c| if c.is_control() || c == '\u{2028}' || c == '\u{2029}' || UNWANTED.contains(c) { ' ' } else { c })
        .collect();
    let joined = cleaned.split(' ').filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
    let mut stem: String = joined.chars().take(60).collect();
    while stem.len() > 180 { stem.pop(); }
    let stem = stem.trim_matches(|c| c == ' ' || c == '.');
    format!("{}.{FILE_EXTENSION}", if stem.is_empty() { "Project" } else { stem })
}

/// The media file's path in the archive.
pub fn media_path(file_name: &str) -> String { format!("{MEDIA_FOLDER}/{file_name}") }

/// The archive's project made ready to be a new project on this device: a new id (so the same archive can be opened
/// twice, and never replaces the project it came from), and every media item whose file isn't in the archive
/// unlinked (`file_name` empty), so the usual relinking finds it. `present` holds the file names found in its Media
/// folder. Gives the items that were unlinked.
pub fn prepare_import(project: &Project, new_id: Id, present: &HashSet<String>) -> (Project, Vec<MediaItem>) {
    let mut p = project.clone();
    p.id = new_id;
    let mut unlinked = vec![];
    for item in p.media.iter_mut() {
        if !item.has_file() || item.file_name.is_empty() { continue; }
        if !present.contains(&item.file_name) || !path_is_safe(&media_path(&item.file_name)) {
            unlinked.push(item.clone());
            item.file_name.clear();
        }
    }
    (p, unlinked)
}

/// How much of the media goes in an archive.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ArchiveMediaMode {
    /// Every media file, whole.
    All,
    /// Only the parts of video and sound files the timelines use, plus handles; pictures whole; unused media left
    /// out. Smaller, but trimming can't be undone on the other side.
    Trimmed,
    /// No media: the project file and its side files only. The other side relinks its own copies.
    None,
}

impl ArchiveMediaMode {
    pub const ALL: [ArchiveMediaMode; 3] = [ArchiveMediaMode::All, ArchiveMediaMode::Trimmed, ArchiveMediaMode::None];
    pub fn title(self) -> &'static str {
        match self {
            ArchiveMediaMode::All => "All media",
            ArchiveMediaMode::Trimmed => "Used parts only",
            ArchiveMediaMode::None => "Project only (no media)",
        }
    }
}

/// One media item's file as the archive holds it.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchivedMedia {
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    /// Its name in the archive's Media folder (the media item's `file_name` in the archive's project); empty when
    /// the file isn't in the archive.
    pub file_name: String,
    /// The file's name in the project it came from.
    pub original_file_name: String,
    /// Where the archived file starts in the original file: zero unless trimmed.
    pub source_offset: Time,
    /// How long the archived file plays (zero for a picture).
    pub duration: Time,
    pub byte_count: i64,
}

impl ArchivedMedia {
    pub fn is_included(&self) -> bool { !self.file_name.is_empty() }
}

/// Why a manifest couldn't be read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ManifestError {
    /// Not a project archive (another zip, or no manifest).
    NotAnArchive,
    /// Made by a newer app: its project may hold things this one would lose.
    NewerFormat(i64),
    Damaged(String),
}

fn zero_time() -> Time { Time::ZERO }
fn one() -> i64 { 1 }
fn mode_all() -> ArchiveMediaMode { ArchiveMediaMode::All }

/// `manifest.json`: what an archive holds, readable without the project file. Dates are ISO 8601, times whole
/// flicks, like everywhere else.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveManifest {
    pub format: i64,
    /// Always `KIND`: tells this file from any other zip.
    pub kind: String,
    /// Seconds since 1970.
    #[serde(with = "date::iso", default)]
    pub created: f64,
    /// "Destinova Studio 0.1.0 (Windows)": what wrote it.
    #[serde(default)]
    pub creator: String,
    #[serde(rename = "projectID")]
    pub project_id: Id,
    #[serde(default)]
    pub project_name: String,
    /// The project file's `format`.
    #[serde(default = "one")]
    pub project_format: i64,
    #[serde(default = "zero_time")]
    pub duration: Time,
    #[serde(default = "mode_all")]
    pub media_mode: ArchiveMediaMode,
    /// The extra media kept around each used part, when trimmed.
    #[serde(default = "zero_time")]
    pub handle: Time,
    #[serde(default)]
    pub media: Vec<ArchivedMedia>,
}

impl ArchiveManifest {
    pub const CURRENT_FORMAT: i64 = 1;
    pub const KIND: &'static str = "destinova.project-archive";

    pub fn new(created: f64, creator: &str, project: &Project, media_mode: ArchiveMediaMode, handle: Time,
               media: Vec<ArchivedMedia>) -> Self {
        ArchiveManifest {
            format: Self::CURRENT_FORMAT, kind: Self::KIND.into(), created, creator: creator.into(),
            project_id: project.id, project_name: project.name.clone(), project_format: project.format,
            duration: project.duration(), media_mode, handle, media,
        }
    }

    pub fn total_media_bytes(&self) -> i64 { self.media.iter().map(|m| m.byte_count).sum() }

    /// Sorted keys, pretty-printed as Swift's `JSONEncoder` writes it.
    pub fn encoded(&self) -> Vec<u8> {
        let value = serde_json::to_value(self).expect("a manifest always encodes");
        let mut out = String::new();
        apple_pretty(&value, 0, &mut out);
        out.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<ArchiveManifest, ManifestError> {
        #[derive(Deserialize)]
        struct Head { format: Option<i64>, kind: Option<String> }
        let head: Head = serde_json::from_slice(data).map_err(|_| ManifestError::NotAnArchive)?;
        let (Some(format), Some(Self::KIND)) = (head.format, head.kind.as_deref()) else { return Err(ManifestError::NotAnArchive) };
        if format > Self::CURRENT_FORMAT { return Err(ManifestError::NewerFormat(format)); }
        serde_json::from_slice(data).map_err(|e| ManifestError::Damaged(e.to_string()))
    }
}

/// JSON as Apple's `.prettyPrinted, .sortedKeys` writes it: two spaces, `"key" : value`.
fn apple_pretty(v: &Value, indent: usize, out: &mut String) {
    let pad = |n: usize| "  ".repeat(n);
    match v {
        Value::Object(map) if !map.is_empty() => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.push_str("{\n");
            for (i, k) in keys.iter().enumerate() {
                out.push_str(&pad(indent + 1));
                out.push_str(&Value::String((*k).clone()).to_string());
                out.push_str(" : ");
                apple_pretty(&map[*k], indent + 1, out);
                if i + 1 < keys.len() { out.push(','); }
                out.push('\n');
            }
            out.push_str(&pad(indent));
            out.push('}');
        }
        Value::Array(list) if !list.is_empty() => {
            out.push_str("[\n");
            for (i, item) in list.iter().enumerate() {
                out.push_str(&pad(indent + 1));
                apple_pretty(item, indent + 1, out);
                if i + 1 < list.len() { out.push(','); }
                out.push('\n');
            }
            out.push_str(&pad(indent));
            out.push(']');
        }
        // Apple writes "/" as "\/"; both read the same.
        other => out.push_str(&other.to_string()),
    }
}

/// The part of a media file kept in a trimmed archive, and the file name it gets there.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct MediaTrim {
    pub range: TimeRange,
    pub file_name: String,
}

impl Project {
    /// Every clip on every timeline: the main one and each nested sequence (multicam angles included).
    pub fn every_clip(&self) -> Vec<&Clip> {
        self.tracks.iter().flat_map(|t| &t.clips).chain(self.nested.iter().flat_map(|n| n.tracks.iter().flat_map(|t| &t.clips)))
            .collect()
    }

    /// The ids of media items some clip uses, on any timeline (the main one and every nested sequence).
    pub fn media_used_anywhere(&self) -> HashSet<Id> { self.every_clip().iter().map(|c| c.media_id).collect() }

    /// For each video and sound file the timelines use, the one stretch of it that covers every use, widened by
    /// `handle` on both sides and kept inside the file; when that is the whole file, it isn't listed. Pictures,
    /// titles and sequences aren't listed.
    pub fn used_media_ranges(&self, handle: Time) -> HashMap<Id, TimeRange> {
        let mut spans: HashMap<Id, (Time, Time)> = HashMap::new();
        for clip in self.every_clip() {
            let Some(item) = self.media_item(clip.media_id) else { continue };
            if !matches!(item.kind, MediaKind::Video | MediaKind::Audio) || !item.has_file() || item.duration <= Time::ZERO {
                continue;
            }
            let range = clip.source_range();
            // A freeze frame uses one frame at `source_start`.
            let frame = item.frame_rate.unwrap_or(self.settings.frame_rate).frame();
            let end = range.end().max(range.start + frame);
            spans.entry(clip.media_id)
                .and_modify(|s| { s.0 = s.0.min(range.start); s.1 = s.1.max(end); })
                .or_insert((range.start, end));
        }
        let handle = handle.max(Time::ZERO);
        let mut out = HashMap::new();
        for (id, (s, e)) in spans {
            let Some(item) = self.media_item(id) else { continue };
            let start = (s - handle).max(Time::ZERO);
            let end = item.duration.min(e + handle);
            if end <= start || (start <= Time::ZERO && end >= item.duration) { continue; }
            out.insert(id, TimeRange::new(start, end - start));
        }
        out
    }

    /// The project as it reads once each file in `trims` is cut down to its range and renamed: media lengths, clips'
    /// `source_start`, stabilisation ranges, source marks and subclips all move back by the range's start, so every
    /// clip shows the same frames. Media no clip uses, on any timeline, goes (with its source marks).
    pub fn trimming_media(&self, trims: &HashMap<Id, MediaTrim>) -> Project {
        let mut p = self.clone();
        let used = self.media_used_anywhere();
        p.media.retain(|m| !(m.has_file() && !used.contains(&m.id)));
        let kept: HashSet<Id> = p.media.iter().map(|m| m.id).collect();
        p.source_marks.retain(|m| kept.contains(&m.media_id));
        for item in p.media.iter_mut() {
            let Some(trim) = trims.get(&item.id) else { continue };
            item.file_name = trim.file_name.clone();
            item.duration = trim.range.duration;
            if let Some(streams) = item.audio_streams() {
                item.set_audio_streams(Some(streams.into_iter().map(|mut st| {
                    st.duration = (st.duration - trim.range.start).max(Time::ZERO).min(trim.range.duration);
                    st
                }).collect()));
            }
        }
        let shift = |clip: &mut Clip| {
            let Some(trim) = trims.get(&clip.media_id) else { return };
            let offset = trim.range.start;
            clip.source_start -= offset;
            if let Some(start) = clip.stabilization.as_mut().and_then(|s| s.pointer_mut("/sourceRange/start")) {
                if let Some(v) = start.as_i64() { *start = json!(v - offset.0); }
            }
        };
        for track in p.tracks.iter_mut() { track.clips.iter_mut().for_each(shift); }
        for seq in p.nested.iter_mut() {
            for track in seq.tracks.iter_mut() { track.clips.iter_mut().for_each(shift); }
        }
        for marks in p.source_marks.iter_mut() {
            let Some(trim) = trims.get(&marks.media_id) else { continue };
            let moved = |t: Option<Time>| t.map(|t| (t - trim.range.start).max(Time::ZERO).min(trim.range.duration));
            marks.in_point = moved(marks.in_point);
            marks.out_point = moved(marks.out_point);
        }
        trim_panel(&mut p, trims);
        p
    }
}

/// Subclips (in the bins, kept as read in `extra["panel"]`) move with their media and keep only what is left of it;
/// one with nothing left goes, as do subclips of media that went and the bin entries of items that went.
fn trim_panel(p: &mut Project, trims: &HashMap<Id, MediaTrim>) {
    let media: HashSet<String> = p.media.iter().map(|m| m.id.to_string()).collect();
    let Some(panel) = p.extra.get_mut("panel").and_then(|v| v.as_object_mut()) else { return };
    let id_of = |v: &Value, key: &str| v.get(key).and_then(|s| s.as_str()).map(|s| s.to_uppercase());
    if let Some(subclips) = panel.get_mut("subclips").and_then(|v| v.as_array_mut()) {
        subclips.retain_mut(|sub| {
            let Some(media_id) = id_of(sub, "mediaID") else { return true };
            if !media.contains(&media_id) { return false; }
            let Some(trim) = Id::parse(&media_id).and_then(|id| trims.get(&id)) else { return true };
            let Ok(range) = serde_json::from_value::<TimeRange>(sub["range"].clone()) else { return true };
            let start = range.start.max(trim.range.start);
            let end = range.end().min(trim.range.end());
            if end <= start { return false; }
            sub["range"] = json!(TimeRange::new(start - trim.range.start, end - start));
            true
        });
    }
    let mut items = media;
    if let Some(subclips) = panel.get("subclips").and_then(|v| v.as_array()) {
        items.extend(subclips.iter().filter_map(|s| id_of(s, "id")));
    }
    if let Some(entries) = panel.get_mut("entries").and_then(|v| v.as_array_mut()) {
        entries.retain(|e| id_of(e, "id").is_none_or(|id| items.contains(&id)));
    }
    let empty = ["bins", "smartBins", "subclips", "entries"].iter()
        .all(|k| panel.get(*k).and_then(|v| v.as_array()).is_none_or(|a| a.is_empty()));
    if empty { p.extra.remove("panel"); }
}
