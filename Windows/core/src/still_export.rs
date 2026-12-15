//! Settings for exporting pictures instead of a video: a still frame, frames every few seconds, and animated
//! pictures (GIF, APNG, animated WebP), as in Core/Sources/EditorCore/StillExport.swift. Plain values and the
//! planning (which frames, how long each shows); the app draws the frames.

use crate::export_settings::{ExportRange, ExportResolution};
use crate::model::{Project, ProjectSettings};
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// The file type of a still.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum StillImageFormat { #[default] Png, Jpeg, Heic }

impl StillImageFormat {
    pub const ALL: [StillImageFormat; 3] = [StillImageFormat::Png, StillImageFormat::Jpeg, StillImageFormat::Heic];
    pub fn title(self) -> &'static str {
        match self { StillImageFormat::Png => "PNG", StillImageFormat::Jpeg => "JPEG", StillImageFormat::Heic => "HEIC" }
    }
    pub fn file_extension(self) -> &'static str {
        match self { StillImageFormat::Png => "png", StillImageFormat::Jpeg => "jpg", StillImageFormat::Heic => "heic" }
    }
    /// JPEG and HEIC take a quality; PNG is lossless.
    pub fn is_lossy(self) -> bool { self != StillImageFormat::Png }
}

/// One frame as a picture.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct StillExportSettings {
    pub format: StillImageFormat,
    /// `Project` for the project's full size, or any other size (the video export's rules).
    pub resolution: ExportResolution,
    /// 0…1, for JPEG and HEIC.
    pub quality: f64,
}

impl Default for StillExportSettings {
    fn default() -> Self { StillExportSettings { format: StillImageFormat::Png, resolution: ExportResolution::Project, quality: 0.9 } }
}

impl StillExportSettings {
    /// The picture's size for a project: the export size rules (sizes kept even, 16…8192).
    pub fn size(&self, project: &ProjectSettings) -> (i64, i64) { self.resolution.size(project.width, project.height) }

    pub fn clamped_quality(&self) -> f64 { if self.quality.is_finite() { self.quality.clamp(0.0, 1.0) } else { 0.9 } }
}

/// Pictures every so often over a part of the timeline: thumbnails, or a contact sheet.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FrameSequenceSettings {
    pub still: StillExportSettings,
    /// Seconds between pictures (at least one frame).
    pub interval: f64,
    pub range: ExportRange,
    /// Also put the pictures together on one sheet, this many across (None: no sheet).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub contact_sheet_columns: Option<i64>,
}

impl Default for FrameSequenceSettings {
    fn default() -> Self {
        FrameSequenceSettings {
            still: StillExportSettings { format: StillImageFormat::Jpeg, resolution: ExportResolution::Custom { width: 640, height: 0 }, quality: 0.9 },
            interval: 10.0, range: ExportRange::Whole, contact_sheet_columns: None,
        }
    }
}

impl FrameSequenceSettings {
    /// The most pictures one run makes.
    pub const MAX_FRAMES: usize = 1000;

    /// When each picture is taken, on the project's frames: the range's start, then every `interval`, never at or
    /// past the range's end. At most `MAX_FRAMES`.
    pub fn times(&self, project: &Project) -> Vec<Time> {
        let Some(window) = self.range.resolve(project) else { return vec![] };
        let rate = project.settings.frame_rate;
        let interval = if self.interval.is_finite() && self.interval > 0.0 { self.interval } else { 10.0 };
        let step = rate.frame().max(Time::seconds(interval));
        let mut out: Vec<Time> = vec![];
        let mut k: i64 = 0;
        while out.len() < Self::MAX_FRAMES {
            // From the start each time (not added up), so the steps don't drift.
            let t = rate.floor(window.start + Time(step.0 * k));
            if t >= window.end() { break; }
            if out.last() != Some(&t) { out.push(t); }
            k += 1;
        }
        out
    }
}

/// An animated picture format.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
pub enum AnimatedImageFormat {
    #[default]
    #[serde(rename = "gif")]
    Gif,
    #[serde(rename = "apng")]
    Apng,
    #[serde(rename = "webP")]
    WebP,
}

impl AnimatedImageFormat {
    pub const ALL: [AnimatedImageFormat; 3] = [AnimatedImageFormat::Gif, AnimatedImageFormat::Apng, AnimatedImageFormat::WebP];
    pub fn title(self) -> &'static str {
        match self { AnimatedImageFormat::Gif => "GIF", AnimatedImageFormat::Apng => "Animated PNG", AnimatedImageFormat::WebP => "Animated WebP" }
    }
    pub fn file_extension(self) -> &'static str {
        match self { AnimatedImageFormat::Gif => "gif", AnimatedImageFormat::Apng => "png", AnimatedImageFormat::WebP => "webp" }
    }
    /// GIF stores frame delays in hundredths of a second; the others in finer steps.
    pub fn delay_step(self) -> f64 { if self == AnimatedImageFormat::Gif { 0.01 } else { 0.001 } }
}

/// How many colours the picture keeps. GIF has at most 256 per frame whatever is chosen; fewer make smaller files.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum AnimatedColorQuality { Low, #[default] Medium, High }

impl AnimatedColorQuality {
    pub const ALL: [AnimatedColorQuality; 3] = [AnimatedColorQuality::Low, AnimatedColorQuality::Medium, AnimatedColorQuality::High];
    pub fn title(self) -> &'static str {
        match self { AnimatedColorQuality::Low => "Low", AnimatedColorQuality::Medium => "Medium", AnimatedColorQuality::High => "High" }
    }
    /// Levels per colour channel the frames are reduced to before encoding (None: left to the encoder).
    pub fn levels_per_channel(self) -> Option<u32> {
        match self {
            AnimatedColorQuality::Low => Some(4),     // 64 colours
            AnimatedColorQuality::Medium => Some(6),  // 216 colours, fits a GIF palette exactly
            AnimatedColorQuality::High => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AnimatedExportSettings {
    pub format: AnimatedImageFormat,
    /// The picture's width in pixels (the height follows the project's shape).
    pub width: i64,
    /// Frames per second, 1…50.
    pub fps: f64,
    /// How many times it plays; 0: for ever.
    pub loop_count: i64,
    pub color_quality: AnimatedColorQuality,
    /// Spread the colour error over neighbouring pixels: smoother gradients, larger files.
    pub dithering: bool,
    pub range: ExportRange,
}

impl Default for AnimatedExportSettings {
    fn default() -> Self {
        AnimatedExportSettings { format: AnimatedImageFormat::Gif, width: 480, fps: 15.0, loop_count: 0,
                                 color_quality: AnimatedColorQuality::Medium, dithering: true, range: ExportRange::Whole }
    }
}

impl AnimatedExportSettings {
    pub const WIDTH_RANGE: (i64, i64) = (16, 2048);
    pub const FPS_RANGE: (f64, f64) = (1.0, 50.0);
    /// The most frames one export makes (memory and file size).
    pub const MAX_FRAMES: usize = 1500;

    pub fn clamped_fps(&self) -> f64 {
        if self.fps.is_finite() { self.fps.clamp(Self::FPS_RANGE.0, Self::FPS_RANGE.1) } else { 15.0 }
    }

    /// The picture's size: `width` (within 16…2048), the height from the project's shape; at least 1 pixel.
    pub fn size(&self, project: &ProjectSettings) -> (i64, i64) {
        let w = self.width.clamp(Self::WIDTH_RANGE.0, Self::WIDTH_RANGE.1);
        let h = (w as f64 * project.height.max(1) as f64 / project.width.max(1) as f64).round() as i64;
        (w, h.max(1))
    }

    /// When each frame is taken (timeline time) and how long each shows, in seconds. Delays are rounded to the
    /// format's step with the rounding error carried on, so the whole plays as long as the range.
    pub fn frames(&self, project: &Project) -> Vec<(Time, f64)> {
        let Some(window) = self.range.resolve(project) else { return vec![] };
        let fps = self.clamped_fps();
        let length = window.duration.as_seconds();
        let count = ((length * fps).ceil() as usize).clamp(1, Self::MAX_FRAMES);
        let step = self.format.delay_step();
        let mut out = vec![];
        let mut shown = 0.0;
        for i in 0..count {
            let time = window.start + Time::seconds(i as f64 / fps);
            if time >= window.end() { break; }
            let end = length.min((i + 1) as f64 / fps);
            // The delay that brings the total to this frame's end, on the format's steps.
            let delay = step.max(((end - shown) / step).round() * step);
            shown += delay;
            out.push((time, delay));
        }
        out
    }

    /// About how many bytes the file takes. Rough: animated pictures compress very differently with the content.
    pub fn estimated_file_size(&self, project: &Project) -> i64 {
        let (w, h) = self.size(&project.settings);
        let frames = self.frames(project).len() as f64;
        let mut bytes_per_pixel = match self.format {
            AnimatedImageFormat::Gif => 0.45,
            AnimatedImageFormat::Apng => 1.2,
            AnimatedImageFormat::WebP => 0.25,
        };
        match self.color_quality {
            AnimatedColorQuality::Low => bytes_per_pixel *= 0.6,
            AnimatedColorQuality::Medium => bytes_per_pixel *= 0.8,
            AnimatedColorQuality::High => {}
        }
        if self.dithering { bytes_per_pixel *= 1.25; }
        ((w * h) as f64 * frames * bytes_per_pixel).round() as i64
    }
}
