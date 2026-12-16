//! A saved cutout: the matte asset (docs/matte-asset.md). It lives in the project folder at
//! `Analysis/Mattes/<asset id>/`, which project archives already carry between devices:
//!
//! - `matte.json`: what the matte is of and how it maps onto the source ([`MatteAsset`]);
//! - `frames-r<revision>.dmat`: the matte frames for that correction revision (`dmat`).
//!
//! Only paths relative to the project folder are stored, never a full file name.

use crate::dmat::{self, DmatFile, EncodedFrame};
use crate::matte::Precision;
use crate::sha256::{hex, Sha256};
use editor_core::{Id, Time};
use serde::{Deserialize, Serialize};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

pub const FORMAT: i64 = 1;
pub const FOLDER: &str = "Analysis/Mattes";
pub const MANIFEST: &str = "matte.json";

/// How much of the source file the fingerprint reads at each end.
const FINGERPRINT_SPAN: u64 = 1 << 20;

/// Which file the matte was made from: enough to notice the file was replaced, cheap enough to check at every open.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SourceIdentity {
    /// "sha256:<hex>" of: "DSTV-SRC1", the file's length (u64, little-endian), its first MiB and its last MiB
    /// (the whole file when it is 2 MiB or less, each byte once).
    pub revision: String,
    pub byte_count: u64,
}

impl SourceIdentity {
    pub fn of_file(path: &Path) -> std::io::Result<SourceIdentity> {
        let mut file = std::fs::File::open(path)?;
        let size = file.metadata()?.len();
        let mut hash = Sha256::new();
        hash.update(b"DSTV-SRC1");
        hash.update(&size.to_le_bytes());
        let head = size.min(FINGERPRINT_SPAN);
        let mut buf = vec![0u8; head as usize];
        file.read_exact(&mut buf)?;
        hash.update(&buf);
        let tail_start = size.saturating_sub(FINGERPRINT_SPAN).max(head);
        if tail_start < size {
            file.seek(SeekFrom::Start(tail_start))?;
            let mut tail = vec![0u8; (size - tail_start) as usize];
            file.read_exact(&mut tail)?;
            hash.update(&tail);
        }
        Ok(SourceIdentity { revision: format!("sha256:{}", hex(&hash.finish())), byte_count: size })
    }
}

/// How the matte's pixels lie on the source picture.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PixelMapping {
    /// The source picture as shown (after its rotation flag), in pixels.
    pub source_width: u32,
    pub source_height: u32,
    /// The rotation flag of the source's coded frames, in degrees clockwise (0, 90, 180, 270). The matte is
    /// already in the shown orientation; this says how it relates to the coded pixels.
    pub orientation: u16,
    /// Always "displayedSource" in format 1: the matte stretches over the whole shown source picture, pixel
    /// centres at (i + 0.5) / size, whatever the matte's own size.
    pub space: String,
}

/// A point the user clicked to choose the subject, as fractions of the shown picture.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubjectSeed {
    pub time: Time,
    pub x: f64,
    pub y: f64,
    /// A point that isn't the subject (Alt-click). Left out when false, so older readers see only the others.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub exclude: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StrokeMode { Add, Subtract }

/// A correction brush stroke on one frame, as fractions of the shown picture.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CorrectionStroke {
    pub time: Time,
    pub mode: StrokeMode,
    /// Brush radius as a fraction of the picture's height.
    pub radius: f64,
    pub points: Vec<[f64; 2]>,
}

/// What made the frames, for the record (not used to decide anything).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Generator {
    pub name: String,
    pub version: String,
    pub platform: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MatteAsset {
    pub format: i64,
    pub id: Id,
    pub media_id: Id,
    pub source: SourceIdentity,
    pub mapping: PixelMapping,
    pub width: u32,
    pub height: u32,
    pub bits_per_sample: u16,
    /// Raised by every change to the frames (new strokes, propagation, regeneration).
    pub correction_revision: u32,
    /// The frames file for this revision, relative to the asset's folder.
    pub frames: String,
    /// The source range the frames cover (start inclusive, end exclusive), in the media's own time.
    pub covered_start: Time,
    pub covered_end: Time,
    pub seeds: Vec<SubjectSeed>,
    pub strokes: Vec<CorrectionStroke>,
    pub generator: Generator,
    /// Anything a newer version wrote, kept as it was.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Debug)]
pub enum AssetError {
    Io(std::io::Error),
    Manifest(String),
    NewerFormat(i64),
    Frames(dmat::DmatError),
}

impl std::fmt::Display for AssetError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AssetError::Io(e) => write!(f, "{e}"),
            AssetError::Manifest(why) => write!(f, "the cutout's description can't be read: {why}"),
            AssetError::NewerFormat(v) => write!(f, "made by a newer version of Destinova Studio (cutout format {v})"),
            AssetError::Frames(e) => write!(f, "{e}"),
        }
    }
}

impl From<std::io::Error> for AssetError { fn from(e: std::io::Error) -> Self { AssetError::Io(e) } }

pub fn folder(project: &Path, id: Id) -> PathBuf { project.join(FOLDER).join(id.to_string()) }

pub fn frames_name(revision: u32) -> String { format!("frames-r{revision}.dmat") }

impl MatteAsset {
    pub fn precision(&self) -> Option<Precision> { Precision::from_bits(self.bits_per_sample) }

    /// Writes the frames, then the description, each to a temporary file moved into place, so a crash leaves the
    /// previous revision readable. Frames of older revisions are removed afterwards.
    pub fn save(&self, project: &Path, frames: &[EncodedFrame]) -> Result<(), AssetError> {
        let precision = self.precision().ok_or_else(|| AssetError::Manifest("bits per sample".into()))?;
        let dir = folder(project, self.id);
        std::fs::create_dir_all(&dir)?;
        let bytes = dmat::write(self.width, self.height, precision, frames).map_err(AssetError::Frames)?;
        write_replacing(&dir.join(&self.frames), &bytes)?;
        let json = serde_json::to_vec_pretty(self).map_err(|e| AssetError::Manifest(e.to_string()))?;
        write_replacing(&dir.join(MANIFEST), &json)?;
        for entry in std::fs::read_dir(&dir)?.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with("frames-r") && name.ends_with(".dmat") && name != self.frames {
                let _ = std::fs::remove_file(entry.path());
            }
        }
        Ok(())
    }

    pub fn load(project: &Path, id: Id) -> Result<(MatteAsset, DmatFile), AssetError> {
        let dir = folder(project, id);
        let text = std::fs::read(dir.join(MANIFEST))?;
        let raw: serde_json::Value = serde_json::from_slice(&text).map_err(|e| AssetError::Manifest(e.to_string()))?;
        let format = raw.get("format").and_then(|v| v.as_i64()).unwrap_or(0);
        if format > FORMAT { return Err(AssetError::NewerFormat(format)); }
        let asset: MatteAsset = serde_json::from_value(raw).map_err(|e| AssetError::Manifest(e.to_string()))?;
        // The frames file is named in the description: it must stay inside the asset's folder.
        if asset.frames.contains(['/', '\\']) || asset.frames.starts_with('.') {
            return Err(AssetError::Manifest("frames file outside its folder".into()));
        }
        let file = DmatFile::parse(std::fs::read(dir.join(&asset.frames))?).map_err(AssetError::Frames)?;
        if file.width != asset.width || file.height != asset.height || Some(file.precision) != asset.precision() {
            return Err(AssetError::Manifest("frames don't match the description".into()));
        }
        Ok((asset, file))
    }
}

fn write_replacing(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)
}
