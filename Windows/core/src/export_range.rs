//! Which part of the timeline an export covers, and the export sizes: `ExportRange` and `ExportResolution` from
//! Core/Sources/EditorCore/ExportSettings.swift, which subtitles and stills need. Saved as Swift saves them
//! (`{"whole":{}}`, `{"range":{"_0":{…}}}`, `{"custom":{"width":640,"height":0}}`).

use crate::model::{Id, Project};
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};

/// Which part of the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExportRange {
    Whole {},
    Range { #[serde(rename = "_0")] range: TimeRange },
    Clip { #[serde(rename = "_0")] id: Id },
}

impl Default for ExportRange { fn default() -> Self { ExportRange::Whole {} } }

impl ExportRange {
    pub const WHOLE: ExportRange = ExportRange::Whole {};
    pub fn range(range: TimeRange) -> ExportRange { ExportRange::Range { range } }
    pub fn clip(id: Id) -> ExportRange { ExportRange::Clip { id } }

    /// The stretch to render, on the project's frames and inside the timeline; None when it is empty or the clip
    /// is gone.
    pub fn resolve(&self, project: &Project) -> Option<TimeRange> {
        let rate = project.settings.frame_rate;
        let total = project.duration();
        let wanted = match self {
            ExportRange::Whole {} => TimeRange::new(Time::ZERO, total),
            ExportRange::Range { range } => *range,
            ExportRange::Clip { id } => project.clip(*id)?.range(),
        };
        let start = rate.floor(wanted.start).clamped(Time::ZERO, total);
        // The end isn't snapped past the timeline's end (it may not be on a frame).
        let end = rate.ceil(wanted.end()).min(total);
        if end <= start { return None; }
        Some(TimeRange::new(start, end - start))
    }
}

/// An export's picture size.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ExportResolution {
    #[serde(rename = "project")]
    Project {},
    #[serde(rename = "uhd4K")]
    Uhd4K {},
    #[serde(rename = "qhd1440")]
    Qhd1440 {},
    #[serde(rename = "fullHD1080")]
    FullHd1080 {},
    #[serde(rename = "hd720")]
    Hd720 {},
    /// An exact size. 0 for one side keeps the project's shape.
    #[serde(rename = "custom")]
    Custom { width: i64, height: i64 },
}

impl Default for ExportResolution { fn default() -> Self { ExportResolution::Project {} } }

impl ExportResolution {
    pub const MIN_SIDE: i64 = 16;
    pub const MAX_SIDE: i64 = 8192;
    pub const NAMED: [ExportResolution; 5] = [ExportResolution::Project {}, ExportResolution::Uhd4K {},
        ExportResolution::Qhd1440 {}, ExportResolution::FullHd1080 {}, ExportResolution::Hd720 {}];

    pub fn title(&self) -> String {
        match self {
            ExportResolution::Project {} => "Project size".into(),
            ExportResolution::Uhd4K {} => "4K".into(),
            ExportResolution::Qhd1440 {} => "1440p".into(),
            ExportResolution::FullHd1080 {} => "1080p".into(),
            ExportResolution::Hd720 {} => "720p".into(),
            ExportResolution::Custom { width, height } => format!("{width} × {height}"),
        }
    }

    /// The box (long side, short side) a named size fits in.
    fn bounding_box(&self) -> Option<(i64, i64)> {
        match self {
            ExportResolution::Uhd4K {} => Some((3840, 2160)),
            ExportResolution::Qhd1440 {} => Some((2560, 1440)),
            ExportResolution::FullHd1080 {} => Some((1920, 1080)),
            ExportResolution::Hd720 {} => Some((1280, 720)),
            _ => None,
        }
    }

    /// The frame size for a project of this size: even numbers (encoders need them), within 16…8192.
    pub fn size(&self, project_width: i64, project_height: i64) -> (i64, i64) {
        let pw = project_width.max(1) as f64;
        let ph = project_height.max(1) as f64;
        let (w, h) = match *self {
            ExportResolution::Project {} => (pw, ph),
            ExportResolution::Custom { width: cw, height: ch } => {
                if cw > 0 && ch > 0 { (cw as f64, ch as f64) }
                else if cw > 0 { (cw as f64, cw as f64 * ph / pw) }
                else if ch > 0 { (ch as f64 * pw / ph, ch as f64) }
                else { (pw, ph) }
            }
            _ => {
                let (long, short) = self.bounding_box().expect("a named size has a box");
                let (bw, bh) = if pw >= ph { (long as f64, short as f64) } else { (short as f64, long as f64) };
                let scale = (bw / pw).min(bh / ph);
                (pw * scale, ph * scale)
            }
        };
        (Self::even(w), Self::even(h))
    }

    fn even(value: f64) -> i64 { (((value / 2.0).round() as i64) * 2).clamp(Self::MIN_SIDE, Self::MAX_SIDE) }
}
