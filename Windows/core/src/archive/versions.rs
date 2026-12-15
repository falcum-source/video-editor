//! Saved versions of a project, as Core/Sources/EditorCore/Archive/Versions.swift: copies of its project.json kept
//! in the project's `Versions/` folder, one file per version (`<id>.json`) and a list of them (`index.json`,
//! `VersionIndex`). Automatic ones are pruned (the newest `AUTOMATIC_LIMIT` are kept); named ones stay until the user
//! removes them. The same files as the iPad's, so either app reads the other's.

use super::date;
use crate::model::{Id, Project};
use crate::time::Time;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum VersionKind {
    /// Taken by itself every few minutes of editing.
    Automatic,
    /// Taken right before an operation that changes much at once (nest, remove unused media, normalise…).
    BeforeOperation,
    /// Saved by the user, with a name.
    Manual,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectVersion {
    pub id: Id,
    /// "Before Nest", "Auto-save", or the user's name for it.
    pub name: String,
    pub kind: VersionKind,
    /// Seconds since 1970.
    #[serde(with = "date::iso")]
    pub created: f64,
    /// The project's name and size at the time, for the list.
    pub project_name: String,
    pub duration: Time,
    pub clip_count: i64,
    /// The project file's size in bytes, and a fingerprint of its bytes (`VersionIndex::fingerprint`), so the same
    /// project isn't kept twice in a row.
    pub byte_count: i64,
    pub fingerprint: String,
}

impl ProjectVersion {
    pub fn new(name: &str, kind: VersionKind, created: f64, project: &Project, byte_count: i64, fingerprint: &str) -> Self {
        ProjectVersion {
            id: Id::new(), name: name.into(), kind, created, project_name: project.name.clone(),
            duration: project.duration(), clip_count: project.tracks.iter().map(|t| t.clips.len() as i64).sum(),
            byte_count, fingerprint: fingerprint.into(),
        }
    }

    /// Its file in the Versions folder.
    pub fn file_name(&self) -> String { format!("{}.json", self.id) }

    /// Kept until the user removes it.
    pub fn is_pinned(&self) -> bool { self.kind == VersionKind::Manual }
}

/// Why a version list couldn't be read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VersionIndexError {
    NewerFormat(i64),
    Damaged(String),
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VersionIndex {
    pub format: i64,
    /// Newest first.
    versions: Vec<ProjectVersion>,
}

impl Default for VersionIndex {
    fn default() -> Self { VersionIndex::new(vec![]) }
}

fn trimmed(s: &str) -> &str { s.trim_matches(|c: char| c.is_whitespace()) }

impl VersionIndex {
    pub const CURRENT_FORMAT: i64 = 1;
    pub const FOLDER_NAME: &'static str = "Versions";
    pub const INDEX_FILE_NAME: &'static str = "index.json";
    /// How many automatic and before-operation versions are kept; older ones go first.
    pub const AUTOMATIC_LIMIT: usize = 50;
    /// How often (seconds) an automatic version is taken while the project is being edited.
    pub const AUTOMATIC_INTERVAL: f64 = 5.0 * 60.0;
    pub const AUTOMATIC_NAME: &'static str = "Auto-save";

    pub fn new(mut versions: Vec<ProjectVersion>) -> Self {
        sort_newest_first(&mut versions);
        VersionIndex { format: Self::CURRENT_FORMAT, versions }
    }

    pub fn versions(&self) -> &[ProjectVersion] { &self.versions }
    pub fn newest(&self) -> Option<&ProjectVersion> { self.versions.first() }
    pub fn newest_automatic(&self) -> Option<&ProjectVersion> { self.versions.iter().find(|v| v.kind == VersionKind::Automatic) }
    pub fn version(&self, id: Id) -> Option<&ProjectVersion> { self.versions.iter().find(|v| v.id == id) }

    /// Adds a version (in date order) and prunes. Gives the versions pruned, whose files the caller removes.
    pub fn add(&mut self, version: ProjectVersion, limit: usize, max_age: Option<f64>, now: f64) -> Vec<ProjectVersion> {
        self.versions.retain(|v| v.id != version.id);
        let at = self.versions.iter().position(|v| v.created <= version.created).unwrap_or(self.versions.len());
        self.versions.insert(at, version);
        self.prune(limit, max_age, now)
    }

    pub fn remove(&mut self, id: Id) -> Option<ProjectVersion> {
        let i = self.versions.iter().position(|v| v.id == id)?;
        Some(self.versions.remove(i))
    }

    /// Renames a version (which then counts as the user's own and is kept). False for a blank name or no such
    /// version.
    pub fn rename(&mut self, id: Id, name: &str) -> bool {
        let name = trimmed(name);
        if name.is_empty() { return false; }
        let Some(i) = self.versions.iter().position(|v| v.id == id) else { return false };
        self.versions[i].name = self.unique_name(name, Some(id));
        self.versions[i].kind = VersionKind::Manual;
        true
    }

    /// Keeps the newest `limit` versions that aren't pinned, and drops any of them older than `max_age` seconds.
    /// Pinned (named) versions are never pruned. Gives what went.
    pub fn prune(&mut self, limit: usize, max_age: Option<f64>, now: f64) -> Vec<ProjectVersion> {
        let (mut kept, mut gone) = (vec![], vec![]);
        let mut unpinned = 0;
        for v in std::mem::take(&mut self.versions) {
            if v.is_pinned() { kept.push(v); continue; }
            let too_old = max_age.is_some_and(|age| now - v.created > age);
            if unpinned < limit && !too_old {
                unpinned += 1;
                kept.push(v);
            } else {
                gone.push(v);
            }
        }
        self.versions = kept;
        gone
    }

    /// Whether an automatic version is due: none yet, or the last one is `interval` seconds old.
    pub fn automatic_is_due(&self, now: f64, interval: f64) -> bool {
        match self.newest_automatic().or(self.newest()) {
            None => true,
            Some(last) => now - last.created >= interval,
        }
    }

    /// Whether the newest version already holds exactly these bytes.
    pub fn is_unchanged(&self, fingerprint: &str) -> bool { self.newest().is_some_and(|v| v.fingerprint == fingerprint) }

    /// A name for a new version: the user's (trimmed) or, when blank, "Version N"; made unique with " 2", " 3"…
    pub fn manual_name(&self, wanted: &str) -> String {
        let name = trimmed(wanted);
        if !name.is_empty() { return self.unique_name(name, None); }
        let mut n = self.versions.iter().filter(|v| v.kind == VersionKind::Manual).count() + 1;
        while self.versions.iter().any(|v| v.name == format!("Version {n}")) { n += 1; }
        format!("Version {n}")
    }

    /// "Before Nest" for an operation's name.
    pub fn before_name(operation: &str) -> String {
        let op = trimmed(operation);
        if op.is_empty() { "Before a change".into() } else { format!("Before {op}") }
    }

    /// `name`, or `name 2`, `name 3`… whichever no other version has.
    pub fn unique_name(&self, name: &str, except: Option<Id>) -> String {
        let taken: std::collections::HashSet<&str> =
            self.versions.iter().filter(|v| Some(v.id) != except).map(|v| v.name.as_str()).collect();
        if !taken.contains(name) { return name.into(); }
        let mut n = 2;
        while taken.contains(format!("{name} {n}").as_str()) { n += 1; }
        format!("{name} {n}")
    }

    /// A fingerprint of a project file's bytes (FNV-1a, 64 bits, as hex): enough to notice an unchanged project,
    /// not a security check.
    pub fn fingerprint(data: &[u8]) -> String {
        let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
        for &byte in data {
            hash ^= byte as u64;
            hash = hash.wrapping_mul(0x0000_0100_0000_01B3);
        }
        format!("{hash:016x}")
    }

    pub fn encoded(&self) -> Vec<u8> { serde_json::to_vec(self).expect("a version list always encodes") }

    pub fn decode(data: &[u8]) -> Result<VersionIndex, VersionIndexError> {
        #[derive(Deserialize)]
        struct Head { format: i64 }
        let head: Head = serde_json::from_slice(data).map_err(|e| VersionIndexError::Damaged(e.to_string()))?;
        if head.format > Self::CURRENT_FORMAT { return Err(VersionIndexError::NewerFormat(head.format)); }
        let mut index: VersionIndex = serde_json::from_slice(data).map_err(|e| VersionIndexError::Damaged(e.to_string()))?;
        sort_newest_first(&mut index.versions);
        Ok(index)
    }

    /// The newest version whose file still reads as a project, with that project: what a damaged project can be
    /// brought back to. `read` gives a version's file, None when it can't be read.
    pub fn newest_readable(&self, read: impl Fn(&ProjectVersion) -> Option<Vec<u8>>) -> Option<(ProjectVersion, Project)> {
        for v in &self.versions {
            let Some(data) = read(v) else { continue };
            let Ok(text) = std::str::from_utf8(&data) else { continue };
            if let Ok(project) = Project::decode(text) { return Some((v.clone(), project)); }
        }
        None
    }
}

/// Newest first; equal dates keep their order (Swift's sort is stable too).
fn sort_newest_first(versions: &mut [ProjectVersion]) {
    versions.sort_by(|a, b| b.created.partial_cmp(&a.created).unwrap_or(std::cmp::Ordering::Equal));
}

/// What a project file on disk is like, for the launch check (crash recovery).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ProjectFileHealth {
    Good,
    /// Written by a newer app: not damaged, just not for this one. Never "recovered".
    NewerFormat(i64),
    /// There is none.
    Missing,
    /// It doesn't read as a project (cut short, garbled).
    Damaged,
}

impl ProjectFileHealth {
    pub fn check(data: Option<&[u8]>) -> ProjectFileHealth {
        let Some(data) = data else { return ProjectFileHealth::Missing };
        if data.is_empty() { return ProjectFileHealth::Damaged; }
        #[derive(Deserialize)]
        struct Head { format: i64 }
        let Ok(text) = std::str::from_utf8(data) else { return ProjectFileHealth::Damaged };
        match serde_json::from_str::<Head>(text) {
            Ok(h) if h.format > Project::CURRENT_FORMAT => ProjectFileHealth::NewerFormat(h.format),
            Ok(_) if Project::decode(text).is_ok() => ProjectFileHealth::Good,
            _ => ProjectFileHealth::Damaged,
        }
    }

    pub fn needs_recovery(self) -> bool { matches!(self, ProjectFileHealth::Damaged | ProjectFileHealth::Missing) }
}
