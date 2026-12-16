//! The program monitor's settings, remembered between runs: the preview's quality and the playback statistics. (The
//! panels' arrangement is the workspace's: dock.rs.) Kept in `%APPDATA%\Destinova Studio\layout.json`; a missing or damaged file just
//! means the usual layout.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// How sharp the preview is drawn: smaller pictures decode and draw faster on slow computers.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum PreviewQuality {
    /// As sharp as the monitor shows it.
    #[default]
    Automatic,
    Full,
    Half,
    Quarter,
}

impl PreviewQuality {
    pub const ALL: [PreviewQuality; 4] = [PreviewQuality::Automatic, PreviewQuality::Full, PreviewQuality::Half, PreviewQuality::Quarter];

    pub fn title(self) -> &'static str {
        match self { PreviewQuality::Automatic => "Automatic", PreviewQuality::Full => "Full", PreviewQuality::Half => "1/2", PreviewQuality::Quarter => "1/4" }
    }

    /// The widest picture to ask the decoders for: the project's width (or a share of it), or what the monitor
    /// shows (`shown`, in pixels) for Automatic. Never more than 4K wide nor less than 64.
    pub fn max_width(self, project_width: i64, shown: f32) -> u32 {
        let full = project_width.max(1) as f32;
        let w = match self {
            PreviewQuality::Automatic => shown.min(full),
            PreviewQuality::Full => full,
            PreviewQuality::Half => full / 2.0,
            PreviewQuality::Quarter => full / 4.0,
        };
        w.clamp(64.0, 3840.0) as u32
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Layout {
    pub preview_quality: PreviewQuality,
    pub playback_stats: bool,
    /// The Program monitor's title and action safe margins, and its guides.
    pub safe_margins: bool,
    pub guides: bool,
    /// A tall site whose buttons and captions are shaded over the Program monitor (None: none).
    pub safe_site: Option<editor_core::platform_presets::SocialPlatform>,
    /// How the timeline follows the playhead while playing.
    pub follow: super::timeline::geometry::Follow,
    /// The Program monitor's rulers; its guides (shown, locked, clips snapping to them); a checkerboard behind
    /// the picture; the selected clip's handles on the picture.
    pub rulers: bool,
    pub show_guides: bool,
    pub lock_guides: bool,
    pub snap_to_guides: bool,
    pub transparency_grid: bool,
    pub show_handles: bool,
}

impl Default for Layout {
    fn default() -> Self {
        Layout { preview_quality: crate::prefs::get().preview_quality, playback_stats: false, safe_margins: false, guides: false, safe_site: None, follow: Default::default(),
            rulers: false, show_guides: true, lock_guides: false, snap_to_guides: true, transparency_grid: false, show_handles: true }
    }
}

impl Layout {
    fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("layout.json")) }

    pub fn load() -> Option<Layout> {
        let text = std::fs::read_to_string(Layout::file()?).ok()?;
        serde_json::from_str(&text).ok()
    }

    /// Writes the file; a failure only means the layout isn't remembered, so it is not reported.
    pub fn save(&self) {
        let Some(file) = Layout::file() else { return };
        if let Some(dir) = file.parent() { let _ = std::fs::create_dir_all(dir); }
        if let Ok(text) = serde_json::to_string_pretty(self) { let _ = std::fs::write(file, text); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_saved_layout_reads_back_and_old_files_still_read() {
        let l = Layout { preview_quality: PreviewQuality::Half, playback_stats: true, safe_margins: true, guides: false, safe_site: None, follow: Default::default(), rulers: true, ..Layout::default() };
        let text = serde_json::to_string(&l).unwrap();
        assert_eq!(serde_json::from_str::<Layout>(&text).unwrap(), l);
        // Files from before the docking workspace kept the panels' sizes too.
        let old: Layout = serde_json::from_str(r#"{"left_width": 300, "right_open": false, "preview_quality": "Quarter"}"#).unwrap();
        assert_eq!(old, Layout { preview_quality: PreviewQuality::Quarter, playback_stats: false, safe_margins: false, guides: false, safe_site: None, follow: Default::default(), ..Layout::default() });
    }

    #[test]
    fn preview_sizes() {
        assert_eq!(PreviewQuality::Full.max_width(3840, 900.0), 3840);
        assert_eq!(PreviewQuality::Half.max_width(3840, 900.0), 1920);
        assert_eq!(PreviewQuality::Quarter.max_width(1920, 900.0), 480);
        assert_eq!(PreviewQuality::Automatic.max_width(1920, 900.0), 900);
        assert_eq!(PreviewQuality::Automatic.max_width(1280, 2000.0), 1280);
        assert_eq!(PreviewQuality::Quarter.max_width(100, 900.0), 64);
    }
}
