//! Ready-made exports for where gaming and social creators post, as in Core/Sources/EditorCore/PlatformPresets.swift:
//! picture size, frame rate, bitrate, codec and sound each site handles well, and the limits each site has (length,
//! file size, shape), checked against a project before it is exported (`PlatformPreset::warnings`). The numbers
//! are what the sites published by the end of 2026, kept in one place so they are easy to update.

use crate::export_settings::*;
use crate::export_size::{megabytes_text, ExportSizeTarget};
use crate::model::Project;
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// Where a video goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SocialPlatform { TikTok, YouTubeShorts, InstagramReels, YouTube, Twitch, Discord, X }

impl SocialPlatform {
    pub const ALL: [SocialPlatform; 7] = [SocialPlatform::TikTok, SocialPlatform::YouTubeShorts, SocialPlatform::InstagramReels,
                                          SocialPlatform::YouTube, SocialPlatform::Twitch, SocialPlatform::Discord, SocialPlatform::X];
    pub fn title(self) -> &'static str {
        match self {
            SocialPlatform::TikTok => "TikTok", SocialPlatform::YouTubeShorts => "YouTube Shorts",
            SocialPlatform::InstagramReels => "Instagram Reels", SocialPlatform::YouTube => "YouTube",
            SocialPlatform::Twitch => "Twitch", SocialPlatform::Discord => "Discord", SocialPlatform::X => "X",
        }
    }
    /// Shown tall (9:16) and full screen, with the app's buttons and captions over the picture (safe_zones.rs).
    pub fn is_vertical(self) -> bool { matches!(self, SocialPlatform::TikTok | SocialPlatform::YouTubeShorts | SocialPlatform::InstagramReels) }
}

/// The shape a site shows best.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PlatformShape { Vertical, Landscape, Any }

/// One ready-made export for a site.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PlatformPreset {
    pub id: &'static str,
    pub platform: SocialPlatform,
    pub title: &'static str,
    pub settings: ExportSettings,
    /// The longest video the site takes (None: no limit worth warning about).
    pub max_duration: Option<Time>,
    /// Shorter than this the site refuses it or treats it badly.
    pub min_duration: Option<Time>,
    /// The largest file the site takes.
    pub max_file_bytes: Option<i64>,
    pub shape: PlatformShape,
    /// Plain words about the site's limits, for a line under the preset.
    pub note: &'static str,
}

const VERTICAL_1080: ExportResolution = ExportResolution::Custom { width: 1080, height: 1920 };

fn settings(codec: ExportCodec, resolution: ExportResolution, frame_rate: ExportFrameRate, mbps: f64, keyframe_interval: f64,
            audio: AacBitrate, size_target: Option<ExportSizeTarget>) -> ExportSettings {
    ExportSettings { codec, resolution, frame_rate, bitrate: ExportBitrate::Custom { mbps }, keyframe_interval,
                     audio: ExportAudio::Aac(audio), file_type: ExportFileType::Mp4, size_target, ..ExportSettings::default() }
}

fn secs(s: f64) -> Option<Time> { Some(Time::seconds(s)) }

impl PlatformPreset {
    /// As one of the export screen's presets.
    pub fn export_preset(&self) -> ExportPreset { ExportPreset { id: self.id, title: self.title, settings: self.settings } }

    pub fn preset(id: &str) -> Option<PlatformPreset> { Self::all().into_iter().find(|p| p.id == id) }
    pub fn presets(platform: SocialPlatform) -> Vec<PlatformPreset> { Self::all().into_iter().filter(|p| p.platform == platform).collect() }

    pub fn tik_tok() -> PlatformPreset {
        PlatformPreset { id: "tiktok", platform: SocialPlatform::TikTok, title: "TikTok 1080×1920",
            settings: settings(ExportCodec::H264, VERTICAL_1080, ExportFrameRate::Fps60, 16.0, 1.0, AacBitrate::Kbps256, None),
            max_duration: secs(600.0), min_duration: secs(3.0), max_file_bytes: Some(4_000_000_000), shape: PlatformShape::Vertical,
            note: "Up to 10 minutes uploaded from the app, 1080×1920, 60 fps." }
    }
    pub fn youtube_shorts() -> PlatformPreset {
        PlatformPreset { id: "youtubeShorts", platform: SocialPlatform::YouTubeShorts, title: "YouTube Shorts 1080×1920",
            settings: settings(ExportCodec::H264, VERTICAL_1080, ExportFrameRate::Fps60, 16.0, 0.5, AacBitrate::Kbps320, None),
            max_duration: secs(180.0), min_duration: None, max_file_bytes: None, shape: PlatformShape::Vertical,
            note: "Up to 3 minutes, vertical or square. Longer videos become regular YouTube videos." }
    }
    pub fn instagram_reels() -> PlatformPreset {
        PlatformPreset { id: "instagramReels", platform: SocialPlatform::InstagramReels, title: "Instagram Reels 1080×1920",
            settings: settings(ExportCodec::H264, VERTICAL_1080, ExportFrameRate::Fps30, 12.0, 1.0, AacBitrate::Kbps256, None),
            max_duration: secs(180.0), min_duration: secs(3.0), max_file_bytes: Some(4_000_000_000), shape: PlatformShape::Vertical,
            note: "Up to 3 minutes, 30 fps; Instagram re-encodes anything above." }
    }
    // YouTube's recommended upload bitrates (SDR, H.264): 1080p 8 / 12 Mbit/s at 30 / 60 fps, 4K 45 / 68.
    pub fn youtube_1080p30() -> PlatformPreset {
        PlatformPreset { id: "youtube1080p30", platform: SocialPlatform::YouTube, title: "YouTube 1080p",
            settings: settings(ExportCodec::H264, ExportResolution::FullHd1080, ExportFrameRate::Fps30, 10.0, 0.5, AacBitrate::Kbps320, None),
            max_duration: secs(12.0 * 3600.0), min_duration: None, max_file_bytes: None, shape: PlatformShape::Landscape, note: "Up to 12 hours." }
    }
    pub fn youtube_1080p60() -> PlatformPreset {
        PlatformPreset { id: "youtube1080p60pf", platform: SocialPlatform::YouTube, title: "YouTube 1080p60",
            settings: settings(ExportCodec::H264, ExportResolution::FullHd1080, ExportFrameRate::Fps60, 15.0, 0.5, AacBitrate::Kbps320, None),
            max_duration: secs(12.0 * 3600.0), min_duration: None, max_file_bytes: None, shape: PlatformShape::Landscape,
            note: "Up to 12 hours; 60 fps for gameplay." }
    }
    pub fn youtube_4k() -> PlatformPreset {
        PlatformPreset { id: "youtube4k30", platform: SocialPlatform::YouTube, title: "YouTube 4K",
            settings: settings(ExportCodec::Hevc, ExportResolution::Uhd4K, ExportFrameRate::Fps30, 45.0, 0.5, AacBitrate::Kbps320, None),
            max_duration: secs(12.0 * 3600.0), min_duration: None, max_file_bytes: None, shape: PlatformShape::Landscape,
            note: "HEVC. YouTube gives 4K uploads a better encode, even when watched at 1080p." }
    }
    pub fn youtube_4k60() -> PlatformPreset {
        PlatformPreset { id: "youtube4k60pf", platform: SocialPlatform::YouTube, title: "YouTube 4K60",
            settings: settings(ExportCodec::Hevc, ExportResolution::Uhd4K, ExportFrameRate::Fps60, 68.0, 0.5, AacBitrate::Kbps320, None),
            max_duration: secs(12.0 * 3600.0), min_duration: None, max_file_bytes: None, shape: PlatformShape::Landscape, note: "HEVC, 60 fps." }
    }
    pub fn twitch_clip() -> PlatformPreset {
        PlatformPreset { id: "twitchClip", platform: SocialPlatform::Twitch, title: "Twitch clip 1080p60",
            settings: settings(ExportCodec::H264, ExportResolution::FullHd1080, ExportFrameRate::Fps60, 8.0, 2.0, AacBitrate::Kbps192, None),
            max_duration: secs(60.0), min_duration: None, max_file_bytes: Some(10_000_000_000), shape: PlatformShape::Landscape,
            note: "Clips are up to a minute; uploads up to 10 GB." }
    }

    /// Discord's upload limits: 10 MB without Nitro, 50 MB with Nitro Basic, 500 MB with Nitro. The bitrate comes
    /// from the length (`ExportSettings::size_target`), and the size steps down when it would be too thin. H.264 in
    /// .mp4: what Discord plays inline on every device.
    fn discord(id: &'static str, megabytes: i64, resolution: ExportResolution, frame_rate: ExportFrameRate, title: &'static str,
               note: &'static str) -> PlatformPreset {
        PlatformPreset { id, platform: SocialPlatform::Discord, title,
            settings: settings(ExportCodec::H264, resolution, frame_rate, 12.0, 2.0, AacBitrate::Kbps192,
                               Some(ExportSizeTarget::megabytes(megabytes as f64, true))),
            max_duration: None, min_duration: None, max_file_bytes: Some(megabytes * 1_000_000), shape: PlatformShape::Any, note }
    }
    pub fn discord10() -> PlatformPreset {
        Self::discord("discord10", 10, ExportResolution::Hd720, ExportFrameRate::Fps30, "Discord 10 MB",
                      "Fits the free upload limit; the picture gets smaller for long videos.")
    }
    pub fn discord50() -> PlatformPreset {
        Self::discord("discord50", 50, ExportResolution::FullHd1080, ExportFrameRate::Fps60, "Discord 50 MB (Nitro Basic)", "Fits Nitro Basic's limit.")
    }
    pub fn discord500() -> PlatformPreset {
        Self::discord("discord500", 500, ExportResolution::FullHd1080, ExportFrameRate::Fps60, "Discord 500 MB (Nitro)", "Fits Nitro's limit.")
    }
    pub fn x() -> PlatformPreset {
        PlatformPreset { id: "x1080p", platform: SocialPlatform::X, title: "X 1080p",
            settings: settings(ExportCodec::H264, ExportResolution::FullHd1080, ExportFrameRate::Fps60, 12.0, 1.0, AacBitrate::Kbps192,
                               Some(ExportSizeTarget::megabytes(512.0, true))),
            max_duration: secs(140.0), min_duration: secs(0.5), max_file_bytes: Some(512_000_000), shape: PlatformShape::Any,
            note: "Up to 2 minutes 20 seconds and 512 MB without Premium." }
    }

    pub fn all() -> Vec<PlatformPreset> {
        vec![Self::tik_tok(), Self::youtube_shorts(), Self::instagram_reels(), Self::youtube_1080p30(), Self::youtube_1080p60(),
             Self::youtube_4k(), Self::youtube_4k60(), Self::twitch_clip(), Self::discord10(), Self::discord50(), Self::discord500(), Self::x()]
    }

    /// What the site would object to for this project exported with `settings` (None: the preset's own). Empty
    /// when all is well.
    pub fn warnings(&self, project: &Project, settings: Option<&ExportSettings>) -> Vec<PlatformWarning> {
        let settings = settings.copied().unwrap_or(self.settings);
        let mut found = vec![];
        let Some(range) = settings.range.resolve(project) else { return vec![PlatformWarning::EmptyRange] };
        let length = range.duration;
        if let Some(max) = self.max_duration.filter(|m| length > *m) { found.push(PlatformWarning::TooLong { platform: self.platform, length, max }); }
        if let Some(min) = self.min_duration.filter(|m| length < *m) { found.push(PlatformWarning::TooShort { platform: self.platform, length, min }); }
        let (w, h) = settings.resolution.size(project.settings.width, project.settings.height);
        match self.shape {
            PlatformShape::Vertical if w >= h => found.push(PlatformWarning::NotVertical(self.platform)),
            PlatformShape::Landscape if w < h => found.push(PlatformWarning::NotLandscape(self.platform)),
            _ => {}
        }
        // The output frame differs in shape from the project: clips are laid out again (fit mode), which may crop.
        let (pw, ph) = (project.settings.width, project.settings.height);
        if (w >= h) != (pw >= ph) && pw != ph { found.push(PlatformWarning::Reframed { from: (pw, ph), to: (w, h) }); }
        let mut target_too_small = false;
        if let Some(target) = settings.size_target.filter(|_| settings.codec.has_bitrate()) {
            match settings.resolved(project, project.settings.dynamic_range) {
                Ok(r) if r.width < w || r.height < h =>
                    found.push(PlatformWarning::ResolutionLowered { width: r.width, height: r.height, target: target.bytes }),
                Err(ExportSettingsError::TargetSizeTooSmall { minimum, .. }) => {
                    target_too_small = true;
                    found.push(PlatformWarning::SizeTargetTooSmall { minimum });
                }
                _ => {}
            }
        }
        if let Some(max) = self.max_file_bytes.filter(|_| !target_too_small) {
            let estimate = settings.estimated_file_size(length, &project.settings, project.settings.dynamic_range);
            if estimate > max { found.push(PlatformWarning::FileTooLarge { platform: self.platform, estimate, max }); }
        }
        found
    }
}

/// Something a site would object to, in words for the user.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlatformWarning {
    EmptyRange,
    TooLong { platform: SocialPlatform, length: Time, max: Time },
    TooShort { platform: SocialPlatform, length: Time, min: Time },
    NotVertical(SocialPlatform),
    NotLandscape(SocialPlatform),
    /// The export's shape isn't the project's: every clip is laid out again by its fit mode.
    Reframed { from: (i64, i64), to: (i64, i64) },
    FileTooLarge { platform: SocialPlatform, estimate: i64, max: i64 },
    SizeTargetTooSmall { minimum: i64 },
    /// A size target made the picture smaller than the preset's.
    ResolutionLowered { width: i64, height: i64, target: i64 },
}

impl PlatformWarning {
    /// True for what makes the site refuse the video (the others are advice).
    pub fn is_blocking(&self) -> bool {
        matches!(self, PlatformWarning::EmptyRange | PlatformWarning::TooLong { .. } | PlatformWarning::FileTooLarge { .. }
                       | PlatformWarning::SizeTargetTooSmall { .. })
    }

    pub fn message(&self) -> String {
        match *self {
            PlatformWarning::EmptyRange => "The part of the timeline to export is empty.".into(),
            PlatformWarning::TooLong { platform, length, max } => format!("{} takes videos up to {}; this one is {}. Export a shorter part (set in and out).",
                                                                          platform.title(), clock(max), clock(length)),
            PlatformWarning::TooShort { platform, length, min } => format!("{} wants at least {}; this one is {}.", platform.title(), clock(min), clock(length)),
            PlatformWarning::NotVertical(platform) => format!("{} shows tall videos full screen; this export isn't tall.", platform.title()),
            PlatformWarning::NotLandscape(platform) => format!("{} shows wide videos best; this export is tall.", platform.title()),
            PlatformWarning::Reframed { from: (pw, ph), to: (w, h) } => format!(
                "The project is {pw} × {ph} and the export {w} × {h}: clips are laid out again by their fit mode, so edges may be cut off. Check the preview in that shape."),
            PlatformWarning::FileTooLarge { platform, estimate, max } => format!(
                "About {}: more than {}'s {}. Choose a lower bitrate or a target size.", megabytes_text(estimate), platform.title(), megabytes_text(max)),
            PlatformWarning::SizeTargetTooSmall { minimum } => format!(
                "The target size is too small for this length: it needs at least {}. Export a shorter part.", megabytes_text(minimum)),
            PlatformWarning::ResolutionLowered { width, height, target } => format!(
                "To stay under {} the video is made {width} × {height}.", megabytes_text(target)),
        }
    }
}

/// "1:05" or "1:02:03".
pub fn clock(time: Time) -> String {
    let total = time.as_seconds().round() as i64;
    let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60);
    if h > 0 { format!("{h}:{m:02}:{s:02}") } else { format!("{m}:{s:02}") }
}
