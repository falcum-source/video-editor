//! A target file size for any export ("at most 10 MB for Discord"), as in Core/Sources/EditorCore/ExportSizeTarget.swift:
//! the bitrate is worked out from the length of the stretch, the sound and some headroom, the size can step down
//! when the bitrate would be too thin for the picture, and a second pass corrects the budget when the first file
//! still came out too large (`ExportSizeTarget::corrected`).

use crate::export_settings::{bytes, AacBitrate, ExportAudio, ExportCodec, ExportResolution, ExportSettingsError};
use crate::time::Time;
use serde::{Deserialize, Serialize};

/// The most bytes an export may take (`ExportSettings::size_target`).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportSizeTarget {
    /// The limit in bytes (1 MB = 1 000 000 bytes: a little under what sites that count in MiB allow).
    pub bytes: i64,
    /// Step the picture down (1080p, 720p, 540p…, keeping its shape) when the bitrate would be too thin for it.
    #[serde(default = "yes")]
    pub lower_resolution_if_needed: bool,
    /// Fraction of the limit kept free, for the encoder's rate control overshooting.
    #[serde(default = "five_percent")]
    pub headroom: f64,
    /// Scales the budget; below 1 after a first pass came out too large (`corrected`).
    #[serde(default = "one")]
    pub correction: f64,
}

fn yes() -> bool { true }
fn five_percent() -> f64 { 0.05 }
fn one() -> f64 { 1.0 }

/// What a size target works out to for one export.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ExportSizePlan {
    pub width: i64,
    pub height: i64,
    pub video_bits_per_second: i64,
    pub audio: ExportAudio,
    /// The picture was made smaller than asked so the bitrate isn't too thin for it.
    pub lowered_resolution: bool,
    /// The sound went down to AAC 128 kbit/s to leave the picture more.
    pub lowered_audio: bool,
    pub estimated_bytes: i64,
}

impl ExportSizeTarget {
    /// Below this the picture falls apart whatever its size.
    pub const MINIMUM_VIDEO_BITS_PER_SECOND: i64 = 150_000;
    /// The boxes (long side, short side) stepping down goes through, largest first.
    const STEPS: [(i64, i64); 7] = [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720), (960, 540), (854, 480), (640, 360)];

    pub fn new(bytes: i64) -> ExportSizeTarget { ExportSizeTarget { bytes, lower_resolution_if_needed: true, headroom: 0.05, correction: 1.0 } }

    /// Decimal megabytes.
    pub fn megabytes(mb: f64, lower_resolution_if_needed: bool) -> ExportSizeTarget {
        ExportSizeTarget { lower_resolution_if_needed, ..Self::new((mb * 1_000_000.0).round() as i64) }
    }

    /// The budget's bytes after headroom and correction, kept sane.
    fn budget_bytes(&self) -> f64 {
        let headroom = if self.headroom.is_finite() { self.headroom.clamp(0.0, 0.5) } else { 0.05 };
        let correction = if self.correction.is_finite() { self.correction.clamp(0.1, 1.0) } else { 1.0 };
        self.bytes.max(0) as f64 * (1.0 - headroom) * correction
    }

    /// Works out the picture size, video bitrate and sound for this target. `normal_video_bits_per_second` is what
    /// the settings would give without a target: the target is a ceiling, so a short export isn't blown up to fill
    /// it. `TargetSizeTooSmall` when even the thinnest picture wouldn't fit.
    #[allow(clippy::too_many_arguments)]
    pub fn plan(&self, codec: ExportCodec, width: i64, height: i64, fps: f64, audio: ExportAudio, duration: Time,
                normal_video_bits_per_second: i64) -> Result<ExportSizePlan, ExportSettingsError> {
        let seconds = duration.as_seconds().max(1.0 / 1000.0);
        // The estimate adds 1% for the container: taken off here, so it lands on the budget.
        let total_bits = self.budget_bytes() * 8.0 / 1.01 / seconds;
        let mut sound = audio;
        let mut video = total_bits - sound.bits_per_second() as f64;
        let mut lowered_audio = false;
        // A tight budget: AAC above 128 kbit/s gives way first.
        if let ExportAudio::Aac(rate) = sound {
            if rate != AacBitrate::Kbps128 && video < sound.bits_per_second() as f64 * 8.0 {
                sound = ExportAudio::Aac(AacBitrate::Kbps128);
                video = total_bits - sound.bits_per_second() as f64;
                lowered_audio = true;
            }
        }
        if video < Self::MINIMUM_VIDEO_BITS_PER_SECOND as f64 {
            return Err(ExportSettingsError::TargetSizeTooSmall { target: self.bytes, minimum: self.minimum_bytes(sound, duration) });
        }
        let (mut w, mut h) = (width, height);
        let mut lowered_size = false;
        if self.lower_resolution_if_needed {
            while Self::bits_per_pixel(video, w, h, fps) < codec.minimum_bits_per_pixel() {
                let Some(smaller) = Self::step_down(w, h) else { break };
                (w, h) = smaller;
                lowered_size = true;
            }
        }
        let chosen = (video as i64).min(normal_video_bits_per_second.max(Self::MINIMUM_VIDEO_BITS_PER_SECOND));
        let estimated_bytes = bytes(chosen + sound.bits_per_second(), duration);
        Ok(ExportSizePlan { width: w, height: h, video_bits_per_second: chosen, audio: sound, lowered_resolution: lowered_size,
                            lowered_audio, estimated_bytes })
    }

    /// The smallest target that still works for this sound and length (the thinnest picture), in bytes.
    pub fn minimum_bytes(&self, audio: ExportAudio, duration: Time) -> i64 {
        let bits = (Self::MINIMUM_VIDEO_BITS_PER_SECOND + audio.bits_per_second()) as f64;
        let budget_share = self.budget_bytes() / self.bytes.max(1) as f64;
        (bits * duration.as_seconds().max(0.0) / 8.0 * 1.01 / budget_share.max(0.01)).ceil() as i64
    }

    /// Bits per pixel per frame at a bitrate.
    pub fn bits_per_pixel(bits_per_second: f64, width: i64, height: i64, fps: f64) -> f64 {
        bits_per_second / ((width.max(1) * height.max(1)) as f64 * fps.max(1.0))
    }

    /// The next smaller size that keeps the shape: the picture fitted in the next box that makes it clearly
    /// smaller. None at the smallest box (640 × 360).
    pub fn step_down(width: i64, height: i64) -> Option<(i64, i64)> {
        let (long, short) = (width.max(height).max(1) as f64, width.min(height).max(1) as f64);
        Self::STEPS.iter().find_map(|&(bl, bs)| {
            let scale = (bl as f64 / long).min(bs as f64 / short);
            (scale < 0.95).then(|| (ExportResolution::even(width as f64 * scale), ExportResolution::even(height as f64 * scale)))
        })
    }

    /// The second pass: when the first file came out larger than the limit, a target whose budget is scaled down
    /// by how much it overshot (and a little more). None when the file fits.
    pub fn corrected(&self, actual_bytes: i64) -> Option<ExportSizeTarget> {
        if actual_bytes <= self.bytes || actual_bytes <= 0 { return None; }
        let ratio = self.bytes as f64 / actual_bytes as f64;
        Some(ExportSizeTarget { correction: (self.correction * ratio * 0.97).clamp(0.1, 1.0), ..*self })
    }
}

impl ExportCodec {
    /// Below this many bits per pixel per frame the picture breaks up visibly (fast game footage first): a size
    /// target steps the size down instead. HEVC gets by with about 60% of H.264.
    pub fn minimum_bits_per_pixel(self) -> f64 {
        match self {
            ExportCodec::H264 => 0.035,
            ExportCodec::Hevc | ExportCodec::HevcAlpha => 0.021,
            ExportCodec::ProRes422 | ExportCodec::ProRes422HQ => 0.0,
        }
    }
}

/// "9.5 MB" (decimal megabytes, one decimal under 100).
pub fn megabytes_text(bytes: i64) -> String {
    let mb = bytes as f64 / 1_000_000.0;
    if mb < 100.0 { format!("{mb:.1} MB") } else { format!("{} MB", mb.round() as i64) }
}
