//! The Proxies panel, as the iPad's proxy settings (Proxies/MediaManager.swift): when proxies are made (Off,
//! Automatic, Always), whether the preview plays them, and the project's videos with each one's proxy: waiting,
//! being made (with progress), ready or failed, with Make, Cancel and Delete. The proxies are made one at a time in
//! the background by `analysis::proxies::ProxyManager`; the preview plays the ready ones (`ProxiesPanel::proxy_for`).

use super::analysis_jobs::hint;
use super::{icons, theme, widgets};
use crate::analysis::proxies::{ProxyMaker, ProxyManager, ProxyMode, ProxySource, ProxyStatus};
use crate::editor::Editor;
use editor_core::Id;
use egui::RichText;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Arc;

/// The settings kept on this PC (not in the project).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ProxySettings {
    pub mode: ProxyMode,
    /// The preview plays ready proxies instead of the originals (export always reads the originals).
    pub use_for_preview: bool,
}

impl Default for ProxySettings {
    fn default() -> Self { ProxySettings { mode: ProxyMode::Auto, use_for_preview: true } }
}

impl ProxySettings {
    fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("proxies.json")) }

    pub fn load() -> ProxySettings {
        Self::file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default()
    }

    pub fn save(&self) {
        let Some(file) = Self::file() else { return };
        if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
        if let Ok(text) = serde_json::to_string_pretty(self) { let _ = std::fs::write(file, text); }
    }
}

/// The panel's state, and the app's one proxy manager (made on first use).
pub struct ProxiesPanel {
    manager: Option<ProxyManager>,
    settings: ProxySettings,
    /// The videos last given to the manager.
    sources: Vec<ProxySource>,
    /// For tests: where proxies go and who makes them, instead of the app's cache and Media Foundation.
    custom: Option<(PathBuf, Arc<dyn ProxyMaker>)>,
    /// Settings are written when they change, not when they are read.
    persist: bool,
    /// When offline originals were last looked for.
    last_recheck: std::time::Instant,
}

impl Default for ProxiesPanel {
    fn default() -> Self { ProxiesPanel { manager: None, settings: ProxySettings::load(), sources: vec![], custom: None, persist: true, last_recheck: std::time::Instant::now() } }
}

impl ProxiesPanel {
    /// A panel with its own cache folder and maker, its settings not kept on disk.
    #[cfg(test)]
    pub fn with_maker(cache: PathBuf, maker: Arc<dyn ProxyMaker>, settings: ProxySettings) -> ProxiesPanel {
        ProxiesPanel { manager: None, settings, sources: vec![], custom: Some((cache, maker)), persist: false, last_recheck: std::time::Instant::now() }
    }

    fn manager(&mut self) -> &ProxyManager {
        let mode = self.settings.mode;
        let custom = self.custom.clone();
        self.manager.get_or_insert_with(|| {
            let (cache, maker) = custom.unwrap_or_else(|| (ProxyManager::default_cache_folder(), crate::analysis::proxies::platform_maker()));
            ProxyManager::new(cache, maker, mode)
        })
    }

    /// Tells the manager the open project's videos when they change, and asks for a repaint whenever a proxy's
    /// status changes. Call every frame while a project is open (cheap when nothing changed), panel shown or not.
    pub fn sync(&mut self, ctx: &egui::Context, editor: &Editor) {
        let fresh = self.manager.is_none();
        let sources = ProxySource::of_project(&editor.project().media, |m| editor.media_path(m));
        if fresh {
            let ctx = ctx.clone();
            self.manager().set_waker(Arc::new(move || ctx.request_repaint()));
        }
        if fresh || sources != self.sources {
            self.manager().set_sources(sources.clone());
            self.sources = sources;
            self.last_recheck = std::time::Instant::now();
        } else if self.last_recheck.elapsed().as_secs() >= 3 {
            // An offline original that is back (a drive plugged in, a file relinked under the same name).
            self.last_recheck = std::time::Instant::now();
            let back: Vec<Id> = self.sources.iter().filter(|s| self.is_offline(s.id) && s.path.is_file()).map(|s| s.id).collect();
            if !back.is_empty() { self.manager().recheck(&back); }
        }
    }

    /// The ready proxy the preview should play for a media item, if any: when proxies are used for the preview, or
    /// always when the original is offline (there is nothing else to play).
    pub fn proxy_for(&self, media_id: Id) -> Option<PathBuf> {
        let m = self.manager.as_ref()?;
        if m.is_offline(media_id) { return m.ready_file(media_id); }
        if !self.settings.use_for_preview { return None; }
        m.preview_file(media_id)
    }

    /// Whether a media item's original is missing and its proxy stands in for it.
    pub fn is_offline(&self, media_id: Id) -> bool { self.manager.as_ref().is_some_and(|m| m.is_offline(media_id)) }

    pub fn use_for_preview(&self) -> bool { self.settings.use_for_preview }

    /// "Making 2 of 5 · 40%" while proxies are waiting or being made.
    pub fn queue_summary(&self) -> Option<String> {
        let statuses: Vec<ProxyStatus> = self.sources.iter().map(|s| self.status(s.id)).collect();
        let busy = statuses.iter().filter(|s| s.is_busy()).count();
        if busy == 0 { return None; }
        let done = statuses.iter().filter(|s| s.is_ready()).count();
        let making = statuses.iter().find_map(|s| if let ProxyStatus::Making(p) = s { Some(*p) } else { None });
        let total = done + busy;
        Some(match making {
            Some(p) => format!("Making {} of {total} · {:.0}%", done + 1, p * 100.0),
            None => format!("{busy} waiting"),
        })
    }

    pub fn status(&self, media_id: Id) -> ProxyStatus { self.manager.as_ref().map_or(ProxyStatus::None, |m| m.status(media_id)) }

    /// Proxies being made or waiting (for a busy mark in the status bar).
    pub fn busy(&self) -> usize { self.sources.iter().filter(|s| self.status(s.id).is_busy()).count() }

    pub fn set_mode(&mut self, mode: ProxyMode) {
        if self.settings.mode == mode { return; }
        self.settings.mode = mode;
        if let Some(m) = &self.manager { m.set_mode(mode); }
        if self.persist { self.settings.save(); }
    }

    pub fn set_use_for_preview(&mut self, on: bool) {
        if self.settings.use_for_preview == on { return; }
        self.settings.use_for_preview = on;
        if self.persist { self.settings.save(); }
    }

    pub fn make(&mut self, ids: &[Id]) { self.manager().make(ids); }
    pub fn cancel(&mut self, id: Id) { if let Some(m) = &self.manager { m.cancel(id); } }
    pub fn cancel_all(&mut self) { if let Some(m) = &self.manager { m.cancel_all(); } }
    pub fn delete_all(&mut self) { if let Some(m) = &self.manager { m.delete_proxies(); } }
}

/// How a proxy's status reads in the list.
pub fn status_text(status: ProxyStatus) -> String {
    match status {
        ProxyStatus::None => "No proxy".into(),
        ProxyStatus::Queued => "Waiting".into(),
        ProxyStatus::Making(p) => format!("Making {:.0}%", (p * 100.0).clamp(0.0, 100.0)),
        ProxyStatus::Ready => "Ready".into(),
        ProxyStatus::Failed => "Couldn't make it".into(),
    }
}

/// The Proxies panel. Call `sync` every frame too (this calls it as well).
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut ProxiesPanel) {
    state.sync(ui.ctx(), editor);

    widgets::section(ui, "Proxies");
    hint(ui, "Small copies of heavy videos (4K, high frame rates, HEVC) that the preview plays so editing stays smooth. \
        Export always uses the original files.");
    ui.horizontal(|ui| {
        ui.set_min_height(theme::ROW);
        ui.label("Make proxies");
        let mut mode = state.settings.mode;
        let r = egui::ComboBox::from_id_salt("proxy-mode").selected_text(mode.title()).width(110.0).show_ui(ui, |ui| {
            for m in ProxyMode::ALL { ui.selectable_value(&mut mode, m, m.title()); }
        });
        r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "When proxies are made"));
        r.response.on_hover_text("Off: none. Automatic: for heavy videos. Always: for every video larger than a proxy.");
        state.set_mode(mode);
    });
    let mut use_them = state.settings.use_for_preview;
    if ui.checkbox(&mut use_them, "Use proxies for preview").on_hover_text("Play the proxies that are ready instead of the originals").changed() {
        state.set_use_for_preview(use_them);
    }

    widgets::section(ui, "Videos");
    if let Some(summary) = state.queue_summary() {
        ui.label(RichText::new(summary).size(theme::SMALL_SIZE).color(theme::ACCENT));
    }
    let videos: Vec<(Id, String)> = state.sources.iter().map(|s| {
        let name = editor.project().media_item(s.id).map(|m| m.name.clone()).unwrap_or_else(|| s.file_name.clone());
        (s.id, name)
    }).collect();
    if videos.is_empty() { hint(ui, "The project has no videos."); }
    let mut busy = false;
    egui::ScrollArea::vertical().id_salt("proxy-list").auto_shrink([false, true]).max_height(ui.available_height() - 30.0).show(ui, |ui| {
        for (id, name) in &videos {
            let status = state.status(*id);
            busy |= status.is_busy();
            ui.horizontal(|ui| {
                ui.set_min_height(theme::ROW);
                ui.label(RichText::new(icons::FILM).size(theme::ICON_SIZE).color(theme::TEXT_DIM));
                ui.vertical(|ui| {
                    ui.add(egui::Label::new(RichText::new(name).size(theme::TEXT_SIZE)).truncate());
                    if let Some(t) = state.manager.as_ref().and_then(|m| m.traits(*id)) {
                        let size = format!("{}×{} · {:.0} fps", t.width, t.height, t.frames_per_second);
                        ui.label(RichText::new(size).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                    }
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    match status {
                        ProxyStatus::Queued | ProxyStatus::Making(_) => {
                            if widgets::icon_button(ui, icons::CLOSE, &format!("Stop making the proxy of {name}"), true).clicked() { state.cancel(*id); }
                        }
                        ProxyStatus::None | ProxyStatus::Failed => {
                            if widgets::icon_button(ui, icons::PLUS, &format!("Make a proxy of {name}"), true).clicked() { state.make(&[*id]); }
                        }
                        ProxyStatus::Ready => {
                            ui.label(RichText::new(icons::CHECK).size(theme::ICON_SIZE).color(theme::ACCENT)).on_hover_text("Proxy ready");
                        }
                    }
                    let colour = match status {
                        ProxyStatus::Ready => theme::ACCENT,
                        ProxyStatus::Failed => theme::AMBER,
                        _ => *theme::TEXT_DIM,
                    };
                    if let ProxyStatus::Making(p) = status {
                        ui.add(egui::ProgressBar::new(p as f32).desired_width(70.0).desired_height(10.0));
                    }
                    let text = if state.is_offline(*id) { "Proxy only: original missing".to_string() } else { status_text(status) };
                    let colour = if state.is_offline(*id) { theme::AMBER } else { colour };
                    ui.label(RichText::new(text).size(theme::SMALL_SIZE).color(colour))
                        .on_hover_text("The original file isn't there: the preview plays its proxy, but exporting needs the original (File > Relink media…)");
                });
            });
        }
    });
    if busy { ui.ctx().request_repaint_after(std::time::Duration::from_millis(250)); }

    ui.separator();
    ui.horizontal_wrapped(|ui| {
        let missing: Vec<Id> = videos.iter().map(|v| v.0).filter(|id| matches!(state.status(*id), ProxyStatus::None | ProxyStatus::Failed)).collect();
        if widgets::flat_tool(ui, icons::PLUS, "Make all", "Make proxies of every video that has none", !missing.is_empty(), true, None).clicked() {
            state.make(&missing);
        }
        if widgets::flat_tool(ui, icons::CLOSE, "Cancel all", "Stop making proxies", busy, true, None).clicked() { state.cancel_all(); }
        let any = videos.iter().any(|v| state.status(v.0) != ProxyStatus::None);
        if widgets::flat_tool(ui, icons::TRASH, "Delete proxies", "Delete this project's proxies (they can be made again)", any, true, Some(theme::DANGER)).clicked() {
            state.delete_all();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::job::{AnalysisResult, Cancel};
    use crate::analysis::proxies::{VideoCodecFamily, VideoTraits};
    use std::path::Path;

    /// Says every file is a heavy 4K video and "makes" a proxy by writing a few bytes.
    struct FakeMaker;
    impl ProxyMaker for FakeMaker {
        fn traits(&self, _: &Path) -> AnalysisResult<VideoTraits> { Ok(VideoTraits::new(3840, 2160, 60.0, VideoCodecFamily::Hevc)) }
        fn make(&self, _: &Path, _: &VideoTraits, _: u32, destination: &Path, _: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<()> {
            progress(0.5);
            std::fs::write(destination, b"proxy").map_err(|e| crate::analysis::job::AnalysisError::Failed(e.to_string()))
        }
    }

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("destinova-proxies-ui-{name}-{}", Id::new()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn panel(dir: &Path, settings: ProxySettings) -> ProxiesPanel {
        let mut p = ProxiesPanel::with_maker(dir.join("cache"), Arc::new(FakeMaker), settings);
        let source = dir.join("clip.mov");
        std::fs::write(&source, b"original").unwrap();
        let id = Id::new();
        let sources = vec![ProxySource { id, file_name: "clip.mov".into(), path: source }];
        p.manager().set_sources(sources.clone());
        p.sources = sources;
        p
    }

    #[test]
    fn the_preview_gets_the_proxy_only_when_ready_and_wanted() {
        let dir = temp("preview");
        let mut p = panel(&dir, ProxySettings::default());
        let id = p.sources[0].id;
        p.manager().wait_idle();
        assert_eq!(p.status(id), ProxyStatus::Ready, "automatic mode makes a proxy of a heavy video");
        let proxy = p.proxy_for(id).expect("a ready proxy");
        assert!(proxy.starts_with(dir.join("cache")));
        p.set_use_for_preview(false);
        assert_eq!(p.proxy_for(id), None);
        p.set_use_for_preview(true);
        p.set_mode(ProxyMode::Off);
        assert_eq!(p.proxy_for(id), None, "off plays the originals");
        p.set_mode(ProxyMode::Auto);
        p.delete_all();
        assert_eq!(p.proxy_for(id), None);
        assert_eq!(p.status(id), ProxyStatus::None);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_proxy_stands_in_for_a_missing_original_until_it_is_back() {
        let dir = temp("offline");
        let mut p = panel(&dir, ProxySettings { mode: ProxyMode::Auto, use_for_preview: false });
        let src = p.sources[0].clone();
        p.manager().wait_idle();
        assert!(p.status(src.id).is_ready());
        assert_eq!(p.proxy_for(src.id), None, "proxies off for the preview");
        // The original goes missing; a manager opening the project again finds the proxy by the item's id.
        std::fs::remove_file(&src.path).unwrap();
        let mut q = ProxiesPanel::with_maker(dir.join("cache"), Arc::new(FakeMaker), ProxySettings { mode: ProxyMode::Off, use_for_preview: false });
        q.manager().set_sources(vec![src.clone()]);
        q.sources = vec![src.clone()];
        q.manager().wait_idle();
        assert!(q.is_offline(src.id));
        assert!(q.proxy_for(src.id).is_some(), "the only picture there is, whatever the settings");
        // Back under the same name and size: it is the original again.
        std::fs::write(&src.path, b"original").unwrap();
        q.manager().recheck(&[src.id]);
        q.manager().wait_idle();
        assert!(!q.is_offline(src.id));
        assert_eq!(q.proxy_for(src.id), None);
        assert_eq!(q.queue_summary(), None);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn off_makes_none_until_asked() {
        let dir = temp("off");
        let mut p = panel(&dir, ProxySettings { mode: ProxyMode::Off, use_for_preview: true });
        let id = p.sources[0].id;
        p.manager().wait_idle();
        assert_eq!(p.status(id), ProxyStatus::None);
        assert_eq!(p.busy(), 0);
        p.make(&[id]);
        p.manager().wait_idle();
        assert_eq!(p.status(id), ProxyStatus::Ready);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn statuses_read_in_plain_words_and_settings_keep_older_files() {
        assert_eq!(status_text(ProxyStatus::Making(0.426)), "Making 43%");
        assert_eq!(status_text(ProxyStatus::Failed), "Couldn't make it");
        let old: ProxySettings = serde_json::from_str(r#"{"mode":"always"}"#).unwrap();
        assert_eq!(old, ProxySettings { mode: ProxyMode::Always, use_for_preview: true });
    }
}
