//! The editor's layout, remembered between runs: the panels' sizes (dragged at their splitters), which panels show,
//! and the preview's quality. Kept in `%APPDATA%\Destinova Studio\layout.json`; a missing or damaged file just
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
    /// The Project and Effects panel, at the left.
    pub left_width: f32,
    /// Effect Controls, at the right.
    pub right_width: f32,
    /// The sequence (timeline) panel along the bottom.
    pub timeline_height: f32,
    pub left_open: bool,
    pub right_open: bool,
    pub preview_quality: PreviewQuality,
    pub playback_stats: bool,
}

impl Default for Layout {
    fn default() -> Self {
        Layout { left_width: 280.0, right_width: 320.0, timeline_height: 330.0, left_open: true, right_open: true,
            preview_quality: crate::prefs::get().preview_quality, playback_stats: false }
    }
}

/// The smallest each part may be, and the room always kept for the picture.
pub const MIN_SIDE: f32 = 180.0;
pub const MIN_RIGHT: f32 = 220.0;
pub const MIN_TIMELINE: f32 = 150.0;
pub const MIN_CENTRE_WIDTH: f32 = 320.0;
pub const MIN_CENTRE_HEIGHT: f32 = 180.0;

/// The ranges the splitters may be dragged in, for a window `w`×`h` (the room under the menu bar).
pub struct Ranges {
    pub left: std::ops::RangeInclusive<f32>,
    pub right: std::ops::RangeInclusive<f32>,
    pub timeline: std::ops::RangeInclusive<f32>,
}

impl Layout {
    /// The usual layout for a window: panels in proportion to it.
    pub fn for_window(w: f32, h: f32) -> Layout {
        Layout { left_width: (w * 0.17).clamp(220.0, 360.0), right_width: (w * 0.2).clamp(260.0, 420.0), timeline_height: (h * 0.4).clamp(200.0, 520.0), ..Layout::default() }
    }

    pub fn ranges(w: f32, h: f32) -> Ranges {
        let side_max = |min: f32, share: f32| (w * share).max(min);
        let tl_max = (h - MIN_CENTRE_HEIGHT).max(MIN_TIMELINE);
        Ranges { left: MIN_SIDE..=side_max(MIN_SIDE, 0.35), right: MIN_RIGHT..=side_max(MIN_RIGHT, 0.4), timeline: MIN_TIMELINE..=tl_max }
    }

    /// The layout made to fit a window `w`×`h`: each size inside its range, and when the side panels together would
    /// leave the picture less than its minimum width, both shrink in proportion (to their minimums at most).
    pub fn clamped(&self, w: f32, h: f32) -> Layout {
        let r = Layout::ranges(w, h);
        let clamp = |v: f32, range: &std::ops::RangeInclusive<f32>| if v.is_finite() { v.clamp(*range.start(), *range.end()) } else { *range.start() };
        let mut out = *self;
        out.left_width = clamp(self.left_width, &r.left);
        out.right_width = clamp(self.right_width, &r.right);
        out.timeline_height = clamp(self.timeline_height, &r.timeline);
        let sides = (if out.left_open { out.left_width } else { 0.0 }) + (if out.right_open { out.right_width } else { 0.0 });
        let room = (w - MIN_CENTRE_WIDTH).max(0.0);
        if sides > room && sides > 0.0 {
            let k = room / sides;
            out.left_width = (out.left_width * k).max(MIN_SIDE);
            out.right_width = (out.right_width * k).max(MIN_RIGHT);
        }
        out
    }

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
    fn sizes_stay_in_their_ranges() {
        let l = Layout { left_width: 5000.0, right_width: 10.0, timeline_height: -40.0, ..Layout::default() };
        let c = l.clamped(1920.0, 1080.0);
        assert_eq!(c.left_width, 1920.0 * 0.35);
        assert_eq!(c.right_width, MIN_RIGHT);
        assert_eq!(c.timeline_height, MIN_TIMELINE);
        let tall = Layout { timeline_height: 2000.0, ..Layout::default() }.clamped(1920.0, 1080.0);
        assert_eq!(tall.timeline_height, 1080.0 - MIN_CENTRE_HEIGHT);
        let nan = Layout { left_width: f32::NAN, ..Layout::default() }.clamped(1920.0, 1080.0);
        assert_eq!(nan.left_width, MIN_SIDE);
    }

    #[test]
    fn the_picture_keeps_its_room() {
        let l = Layout { left_width: 400.0, right_width: 400.0, ..Layout::default() };
        let c = l.clamped(1000.0, 700.0);
        assert!(1000.0 - c.left_width - c.right_width >= MIN_CENTRE_WIDTH - 0.01);
        // At the smallest window the panels stop at their minimums.
        let c = l.clamped(600.0, 500.0);
        assert_eq!((c.left_width, c.right_width), (MIN_SIDE, MIN_RIGHT));
        // A closed panel leaves its room to the other.
        let c = Layout { left_open: false, ..l }.clamped(1000.0, 700.0);
        assert_eq!(c.right_width, 400.0);
    }

    #[test]
    fn a_saved_layout_reads_back_and_old_files_still_read() {
        let l = Layout { left_width: 250.0, preview_quality: PreviewQuality::Half, playback_stats: true, ..Layout::default() };
        let text = serde_json::to_string(&l).unwrap();
        assert_eq!(serde_json::from_str::<Layout>(&text).unwrap(), l);
        let old: Layout = serde_json::from_str(r#"{"left_width": 300}"#).unwrap();
        assert_eq!(old.left_width, 300.0);
        assert_eq!(old.right_width, Layout::default().right_width);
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
