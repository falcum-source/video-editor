//! The render cache, like Premiere's "Render In to Out": heavy stretches of the timeline are drawn once, in the
//! background, into small video files that the preview then plays as one plain picture.
//!
//! THE INTERFACE: `RenderCache`. Work out the project's `units` when it changes (cheap enough after an edit, not
//! every frame), then:
//! - the timeline draws `bar(&units)` over the ruler: red where heavy and not rendered, green where rendered;
//! - "Render in to out" / "Render all" call `render(...)`, `cancel` stops; `progress` for a status line;
//! - the preview asks `cached_at(&units, t)`: when it gives a file, it plays that file from `offset` instead of
//!   drawing the layers (the file has no sound: sound is mixed as always);
//! - "Delete render files" is `delete_all`.
//!
//! plan.rs is the rules (from the iPad's RenderCachePlan), store.rs the files, renderer.rs the background work.

// Not on screen yet: the preview and the timeline call it once they show the cache.
#![allow(dead_code)]

pub mod plan;
pub mod renderer;
pub mod store;

#[allow(unused_imports)] // RenderStatus: for the timeline's bar colours
pub use plan::{BarSegment, CacheSettings, RenderStatus, Unit, Which};
pub use renderer::{Progress, Renderer};
pub use store::CacheStore;

use editor_core::{Project, Time, TimeRange};
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// A rendered file that shows the timeline at a time.
#[derive(Clone, Debug, PartialEq)]
pub struct Cached {
    pub file: PathBuf,
    /// Where in the file: the file starts at `unit`'s start.
    pub offset: Time,
    /// The stretch of the timeline it covers.
    pub unit: TimeRange,
}

pub struct RenderCache {
    store: CacheStore,
    renderer: Option<Renderer>,
    /// The finished files, looked at again now and then (the renderer adds to them).
    rendered: HashSet<String>,
    looked: Option<Instant>,
    /// Hashes already marked as used this run, so a file isn't touched on every frame.
    touched: HashSet<String>,
    /// The cache's size limit in bytes.
    pub limit: u64,
}

impl Default for RenderCache {
    /// In the folder and with the size limit of the Preferences (read when a project opens).
    fn default() -> Self {
        let mut cache = RenderCache::new(CacheStore::new(crate::prefs::cache_folder()));
        cache.limit = crate::prefs::cache_limit();
        cache
    }
}

impl RenderCache {
    pub fn new(store: CacheStore) -> RenderCache {
        RenderCache { store, renderer: None, rendered: HashSet::new(), looked: None, touched: HashSet::new(), limit: store::DEFAULT_LIMIT }
    }

    /// The project's cache units, named for the files this app makes for it. Hashing every unit reads every clip:
    /// call it after an edit, not every frame.
    pub fn units(&self, project: &Project) -> Vec<Unit> { plan::units(project, &CacheSettings::for_project(project), None) }

    /// The finished files, looked at again at most once a second.
    fn rendered(&mut self) -> &HashSet<String> {
        if self.looked.is_none_or(|t| t.elapsed() > Duration::from_secs(1)) {
            self.rendered = self.store.rendered();
            self.looked = Some(Instant::now());
        }
        &self.rendered
    }

    /// The render bar for these units.
    pub fn bar(&mut self, units: &[Unit]) -> Vec<BarSegment> {
        let rendering = self.renderer.as_ref().map(Renderer::rendering).unwrap_or_default();
        let rendered = self.rendered().clone();
        plan::bar(units, &rendered, &rendering)
    }

    /// The rendered file that shows time `t`, if there is one.
    pub fn cached_at(&mut self, units: &[Unit], t: Time) -> Option<Cached> {
        let i = units.partition_point(|u| u.range.end() <= t);
        let unit = units.get(i).filter(|u| u.range.start <= t && !u.hash.is_empty())?;
        if !self.rendered().contains(&unit.hash) { return None; }
        if self.touched.insert(unit.hash.clone()) { self.store.touch(&unit.hash); }
        Some(Cached { file: self.store.file(&unit.hash), offset: t - unit.range.start, unit: unit.range })
    }

    /// Starts rendering what needs it (`all`: every stretch with a picture), only within `within` when given (in to
    /// out), nearest the playhead first. Stops a render already going. How many units were queued.
    pub fn render(&mut self, project: &Project, media_folder: PathBuf, units: &[Unit], playhead: Time,
                  within: Option<TimeRange>, which: plan::Which) -> usize {
        self.cancel();
        let rendered = self.store.rendered();
        let queue = plan::queue(units, playhead, &rendered, within, which);
        let n = queue.len();
        if n > 0 {
            // Room for the new files: the least used others go first, never this project's.
            let keep: HashSet<String> = units.iter().map(|u| u.hash.clone()).collect();
            self.store.trim(self.limit, &keep);
            self.renderer = Some(Renderer::start(project.clone(), media_folder, self.store.clone(), CacheSettings::for_project(project), queue));
        }
        n
    }

    /// None when nothing has been rendered this run.
    pub fn progress(&self) -> Option<Progress> { self.renderer.as_ref().map(Renderer::progress) }

    pub fn is_rendering(&self) -> bool { self.renderer.as_ref().is_some_and(|r| !r.is_finished()) }

    /// Stops rendering; what was finished stays.
    pub fn cancel(&mut self) {
        if let Some(r) = self.renderer.take() { r.cancel(); }
        self.looked = None;
    }

    /// Deletes every rendered file. How many.
    pub fn delete_all(&mut self) -> usize {
        self.cancel();
        let n = self.store.clear();
        self.looked = None;
        n
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Clip, FrameRate, MediaItem, MediaKind, TrackKind};

    #[test]
    fn what_plays_from_the_cache() {
        let dir = std::env::temp_dir().join(format!("render-cache-facade-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = CacheStore::new(dir.clone());
        store.prepare().unwrap();
        let mut cache = RenderCache::new(store.clone());
        let mut p = Project::new("P");
        p.settings.frame_rate = FrameRate::FPS25;
        p.tracks.retain(|t| t.kind == TrackKind::Video);
        let item = MediaItem { id: Default::default(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
            duration: Time::seconds(60.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.tracks[0].clips.push(Clip::new(item.id, Time::ZERO, Time::seconds(12.0)));
        p.media.push(item);
        let units = cache.units(&p);
        assert_eq!(units.len(), 3);
        assert_eq!(cache.cached_at(&units, Time::seconds(6.0)), None);
        // The second unit's file appears.
        std::fs::write(store.file(&units[1].hash), b"video").unwrap();
        cache.looked = None;
        let c = cache.cached_at(&units, Time::seconds(6.0)).unwrap();
        assert_eq!((c.offset, c.unit), (Time::seconds(1.0), units[1].range));
        assert_eq!(c.file, store.file(&units[1].hash));
        assert_eq!(cache.cached_at(&units, Time::seconds(1.0)), None);
        assert_eq!(cache.cached_at(&units, Time::seconds(30.0)), None);
        let bar = cache.bar(&units);
        assert_eq!(bar.iter().map(|b| b.status).collect::<Vec<_>>(), vec![RenderStatus::None, RenderStatus::Rendered, RenderStatus::None]);
        // A plain video needs no render: nothing is queued unless asked for all.
        assert_eq!(cache.render(&p, dir.clone(), &units, Time::ZERO, None, plan::Which::Heavy), 0);
        assert!(cache.progress().is_none());
        assert_eq!(cache.delete_all(), 1);
        assert_eq!(cache.cached_at(&units, Time::seconds(6.0)), None);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
