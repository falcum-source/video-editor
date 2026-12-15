//! Saved cutouts opened from a project folder, for preview and export. Nothing here runs segmentation: a cutout
//! that is missing, damaged or made from another file is reported (so the editor can show it and offer to relink
//! or remake it), never quietly made again.

use crate::asset::{AssetError, MatteAsset, SourceIdentity};
use crate::dmat::DmatFile;
use crate::matte::Matte;
use crate::timing::{self, Direction};
use editor_core::{Id, Time};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// Why a clip's cutout can't be shown, in words the editor can put on screen.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Problem {
    /// The cutout's files aren't in the project (not copied over, or deleted).
    Missing,
    /// The media file isn't there: relink it first.
    MediaMissing,
    /// The media file was replaced by a different one since the cutout was made.
    SourceChanged,
    /// Made by a newer version of the app.
    Newer,
    Damaged(String),
}

impl Problem {
    pub fn message(&self) -> String {
        match self {
            Problem::Missing => "Cutout missing: its files aren't in this project.".into(),
            Problem::MediaMissing => "Cutout waiting for its video: relink the media.".into(),
            Problem::SourceChanged => "Cutout out of date: the video was replaced. Remake or relink it.".into(),
            Problem::Newer => "Cutout made by a newer version: update Destinova Studio.".into(),
            Problem::Damaged(why) => format!("Cutout damaged: {why}."),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Quality {
    /// Full resolution, for export and a paused preview.
    Full,
    /// Small (longest side `PREVIEW_SIDE`), while scrubbing or dragging.
    Preview,
}

pub const PREVIEW_SIDE: u32 = 480;

struct Open {
    asset: MatteAsset,
    file: DmatFile,
}

/// Opened cutouts and recently used frames, within a memory budget.
pub struct MatteStore {
    project: PathBuf,
    open: HashMap<Id, Result<Arc<Open>, Problem>>,
    frames: HashMap<(Id, u32, usize, Quality), Arc<Matte>>,
    order: Vec<(Id, u32, usize, Quality)>,
    bytes: usize,
    pub budget: usize,
}

impl MatteStore {
    pub fn new(project: &Path, budget: usize) -> MatteStore {
        MatteStore { project: project.to_path_buf(), open: HashMap::new(), frames: HashMap::new(), order: Vec::new(),
                     bytes: 0, budget }
    }

    /// Opens (or re-checks after `forget`) a cutout, checking it against its media file at `media_path`.
    pub fn status(&mut self, id: Id, media_path: Option<&Path>) -> Result<MatteAsset, Problem> {
        if !self.open.contains_key(&id) {
            let opened = open(&self.project, id, media_path).map(Arc::new);
            self.open.insert(id, opened);
        }
        self.open[&id].as_ref().map(|o| o.asset.clone()).map_err(Clone::clone)
    }

    /// Forgets what is known of a cutout (after a relink, a replaced file, or a new revision saved).
    pub fn forget(&mut self, id: Id) {
        self.open.remove(&id);
        let gone: Vec<_> = self.order.iter().copied().filter(|k| k.0 == id).collect();
        for k in gone { self.drop_frame(k); }
    }

    /// The matte shown at media time `t`; nil where the cutout has no frame there (the clip then shows as it is,
    /// and the editor marks that stretch). The cutout must have been opened with `status`.
    pub fn matte(&mut self, id: Id, t: Time, direction: Direction, quality: Quality) -> Option<Arc<Matte>> {
        let open = self.open.get(&id)?.as_ref().ok()?.clone();
        let index = timing::frame_at(&open.file.entries, t, direction)?;
        let key = (id, open.asset.correction_revision, index, quality);
        if let Some(m) = self.frames.get(&key) {
            let m = m.clone();
            self.order.retain(|k| *k != key);
            self.order.push(key);
            return Some(m);
        }
        let full = open.file.frame(index).ok()?;
        let matte = Arc::new(match quality { Quality::Full => full, Quality::Preview => full.reduced(PREVIEW_SIDE) });
        self.bytes += matte.bytes();
        self.frames.insert(key, matte.clone());
        self.order.push(key);
        while self.bytes > self.budget && self.order.len() > 1 {
            let oldest = self.order[0];
            self.drop_frame(oldest);
        }
        Some(matte)
    }

    pub fn cached_bytes(&self) -> usize { self.bytes }

    fn drop_frame(&mut self, key: (Id, u32, usize, Quality)) {
        if let Some(m) = self.frames.remove(&key) { self.bytes -= m.bytes(); }
        self.order.retain(|k| *k != key);
    }
}

fn open(project: &Path, id: Id, media_path: Option<&Path>) -> Result<Open, Problem> {
    let (asset, file) = match MatteAsset::load(project, id) {
        Ok(found) => found,
        Err(AssetError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => return Err(Problem::Missing),
        Err(AssetError::NewerFormat(_)) | Err(AssetError::Frames(crate::dmat::DmatError::NewerVersion(_))) => {
            return Err(Problem::Newer)
        }
        Err(e) => return Err(Problem::Damaged(e.to_string())),
    };
    let Some(media) = media_path.filter(|p| p.is_file()) else { return Err(Problem::MediaMissing) };
    let identity = SourceIdentity::of_file(media).map_err(|_| Problem::MediaMissing)?;
    if identity != asset.source { return Err(Problem::SourceChanged); }
    Ok(Open { asset, file })
}
