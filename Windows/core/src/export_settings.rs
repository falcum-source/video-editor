//! What an export makes, as Core/Sources/EditorCore/ExportSettings.swift: codec, size, frame rate, bitrate, sound,
//! the part of the timeline, the file type, captions, chapters and SDR or HDR. Plain values that save and read as the
//! iPad's do; the app turns a `ResolvedExport` into encoder settings.
//!
//! Swift writes its enums with values as `{"case": {"_0": value}}` (or `{"case": {}}`, or the labels' names); the
//! hand-written serde below writes the same.

use crate::model::{Id, Project, ProjectSettings};
use crate::time::{FrameRate, Time, TimeRange};
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Map, Value};

pub use crate::hdr::ProjectDynamicRange;

/// The picture's compression.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ExportCodec {
    #[serde(rename = "h264")]
    H264,
    #[serde(rename = "hevc")]
    Hevc,
    /// HEVC with a transparency channel (not offered until the compositor draws transparent frames).
    #[serde(rename = "hevcAlpha")]
    HevcAlpha,
    #[serde(rename = "proRes422")]
    ProRes422,
    #[serde(rename = "proRes422HQ")]
    ProRes422HQ,
}

impl ExportCodec {
    pub const ALL: [ExportCodec; 5] =
        [ExportCodec::H264, ExportCodec::Hevc, ExportCodec::HevcAlpha, ExportCodec::ProRes422, ExportCodec::ProRes422HQ];

    pub fn title(self) -> &'static str {
        match self {
            ExportCodec::H264 => "H.264",
            ExportCodec::Hevc => "HEVC (H.265)",
            ExportCodec::HevcAlpha => "HEVC with transparency",
            ExportCodec::ProRes422 => "Apple ProRes 422",
            ExportCodec::ProRes422HQ => "Apple ProRes 422 HQ",
        }
    }
    pub fn is_pro_res(self) -> bool { matches!(self, ExportCodec::ProRes422 | ExportCodec::ProRes422HQ) }
    /// Whether it can carry HDR (10 bits): HEVC (Main10) and ProRes. H.264 files are always SDR.
    pub fn supports_hdr(self) -> bool { matches!(self, ExportCodec::Hevc | ExportCodec::ProRes422 | ExportCodec::ProRes422HQ) }
    /// ProRes has fixed data rates: no bitrate or keyframe choice.
    pub fn has_bitrate(self) -> bool { !self.is_pro_res() }
    /// Only these can go in an .mp4 (the others need .mov).
    pub fn fits_mp4(self) -> bool { matches!(self, ExportCodec::H264 | ExportCodec::Hevc) }
    /// The largest picture the encoders take (long side, short side).
    pub fn max_size(self) -> (i64, i64) { if self == ExportCodec::H264 { (4096, 2304) } else { (8192, 4320) } }
    /// Bits per pixel per frame at `High` quality; HEVC needs about 60% of H.264 for the same look.
    fn bits_per_pixel(self) -> f64 {
        match self {
            ExportCodec::H264 => 0.10,
            ExportCodec::Hevc | ExportCodec::HevcAlpha => 0.06,
            ExportCodec::ProRes422 | ExportCodec::ProRes422HQ => 0.0,
        }
    }
    /// ProRes target data rate at 1920 × 1080, 29.97 fps (Apple's ProRes white paper), in bits per second.
    fn pro_res_reference_rate(self) -> f64 {
        match self {
            ExportCodec::ProRes422 => 147_000_000.0,
            ExportCodec::ProRes422HQ => 220_000_000.0,
            _ => 0.0,
        }
    }
}

// MARK: Swift's enum coding

/// `{"case": {}}` or `{"case": {"_0": value}}` / `{"case": {labels…}}`.
fn swift_case(name: &str, fields: Value) -> Value {
    let mut m = Map::new();
    m.insert(name.into(), fields);
    Value::Object(m)
}

/// The case's name and its fields, from Swift's coding of an enum with values.
fn read_case<E: serde::de::Error>(v: &Value) -> Result<(&str, &Value), E> {
    let m = v.as_object().filter(|m| m.len() == 1).ok_or_else(|| E::custom("expected one enum case"))?;
    let (k, f) = m.iter().next().expect("one entry");
    Ok((k.as_str(), f))
}

fn field<T: serde::de::DeserializeOwned, E: serde::de::Error>(fields: &Value, key: &str) -> Result<T, E> {
    serde_json::from_value(fields.get(key).cloned().unwrap_or(Value::Null)).map_err(E::custom)
}

/// The picture size. The named sizes keep the project's shape and fit inside their box turned the project's way.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ExportResolution {
    Project,
    Uhd4K,
    Qhd1440,
    FullHd1080,
    Hd720,
    /// An exact size. Give 0 for one side to keep the project's shape.
    Custom { width: i64, height: i64 },
}

impl ExportResolution {
    pub const NAMED: [ExportResolution; 5] = [ExportResolution::Project, ExportResolution::Uhd4K, ExportResolution::Qhd1440,
        ExportResolution::FullHd1080, ExportResolution::Hd720];
    pub const MIN_SIDE: i64 = 16;
    pub const MAX_SIDE: i64 = 8192;

    pub fn title(self) -> String {
        match self {
            ExportResolution::Project => "Project size".into(),
            ExportResolution::Uhd4K => "4K".into(),
            ExportResolution::Qhd1440 => "1440p".into(),
            ExportResolution::FullHd1080 => "1080p".into(),
            ExportResolution::Hd720 => "720p".into(),
            ExportResolution::Custom { width, height } => format!("{width} × {height}"),
        }
    }

    /// The box (long side, short side) a named size fits in.
    fn r#box(self) -> Option<(f64, f64)> {
        match self {
            ExportResolution::Uhd4K => Some((3840.0, 2160.0)),
            ExportResolution::Qhd1440 => Some((2560.0, 1440.0)),
            ExportResolution::FullHd1080 => Some((1920.0, 1080.0)),
            ExportResolution::Hd720 => Some((1280.0, 720.0)),
            _ => None,
        }
    }

    /// The frame size for a project of this size: even numbers (encoders need them), within 16…8192.
    pub fn size(self, project_width: i64, project_height: i64) -> (i64, i64) {
        let (pw, ph) = (project_width.max(1) as f64, project_height.max(1) as f64);
        let (w, h) = match self {
            ExportResolution::Project => (pw, ph),
            ExportResolution::Custom { width: cw, height: ch } => {
                if cw > 0 && ch > 0 { (cw as f64, ch as f64) }
                else if cw > 0 { (cw as f64, cw as f64 * ph / pw) }
                else if ch > 0 { (ch as f64 * pw / ph, ch as f64) }
                else { (pw, ph) }
            }
            named => {
                let (long, short) = named.r#box().expect("a named size");
                let (bw, bh) = if pw >= ph { (long, short) } else { (short, long) };
                let scale = (bw / pw).min(bh / ph);
                (pw * scale, ph * scale)
            }
        };
        (Self::even(w), Self::even(h))
    }

    pub(crate) fn even(value: f64) -> i64 {
        let v = (value / 2.0).round() as i64 * 2;
        v.clamp(Self::MIN_SIDE, Self::MAX_SIDE)
    }

    fn case_name(self) -> &'static str {
        match self {
            ExportResolution::Project => "project",
            ExportResolution::Uhd4K => "uhd4K",
            ExportResolution::Qhd1440 => "qhd1440",
            ExportResolution::FullHd1080 => "fullHD1080",
            ExportResolution::Hd720 => "hd720",
            ExportResolution::Custom { .. } => "custom",
        }
    }
}

impl Serialize for ExportResolution {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let fields = match self {
            ExportResolution::Custom { width, height } => json!({"width": width, "height": height}),
            _ => json!({}),
        };
        swift_case(self.case_name(), fields).serialize(s)
    }
}
impl<'de> Deserialize<'de> for ExportResolution {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        Ok(match name {
            "project" => ExportResolution::Project,
            "uhd4K" => ExportResolution::Uhd4K,
            "qhd1440" => ExportResolution::Qhd1440,
            "fullHD1080" => ExportResolution::FullHd1080,
            "hd720" => ExportResolution::Hd720,
            "custom" => ExportResolution::Custom { width: field(f, "width")?, height: field(f, "height")? },
            other => return Err(D::Error::custom(format!("unknown resolution {other}"))),
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExportFrameRate { Project, Fps24, Fps25, Fps30, Fps50, Fps60 }

impl ExportFrameRate {
    pub const ALL: [ExportFrameRate; 6] = [ExportFrameRate::Project, ExportFrameRate::Fps24, ExportFrameRate::Fps25,
        ExportFrameRate::Fps30, ExportFrameRate::Fps50, ExportFrameRate::Fps60];

    pub fn title(self) -> &'static str {
        match self {
            ExportFrameRate::Project => "Project rate",
            ExportFrameRate::Fps24 => "24 fps",
            ExportFrameRate::Fps25 => "25 fps",
            ExportFrameRate::Fps30 => "30 fps",
            ExportFrameRate::Fps50 => "50 fps",
            ExportFrameRate::Fps60 => "60 fps",
        }
    }

    pub fn rate(self, project: FrameRate) -> FrameRate {
        match self {
            ExportFrameRate::Project => project,
            ExportFrameRate::Fps24 => FrameRate::FPS24,
            ExportFrameRate::Fps25 => FrameRate::FPS25,
            ExportFrameRate::Fps30 => FrameRate::FPS30,
            ExportFrameRate::Fps50 => FrameRate::FPS50,
            ExportFrameRate::Fps60 => FrameRate::FPS60,
        }
    }
}

/// How hard the automatic bitrate works.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExportQuality { Low, Medium, High, Best }

impl ExportQuality {
    pub const ALL: [ExportQuality; 4] = [ExportQuality::Low, ExportQuality::Medium, ExportQuality::High, ExportQuality::Best];
    pub fn title(self) -> &'static str {
        match self { ExportQuality::Low => "Low", ExportQuality::Medium => "Medium", ExportQuality::High => "High", ExportQuality::Best => "Best" }
    }
    fn factor(self) -> f64 {
        match self { ExportQuality::Low => 0.5, ExportQuality::Medium => 0.75, ExportQuality::High => 1.0, ExportQuality::Best => 1.5 }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ExportBitrate {
    /// From the picture: width × height × frames per second × bits per pixel for the codec × the quality.
    Auto(ExportQuality),
    /// Megabits per second, kept within 0.5…500.
    Custom { mbps: f64 },
}

impl ExportBitrate {
    pub const MBPS_RANGE: (f64, f64) = (0.5, 500.0);
}

impl Serialize for ExportBitrate {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            ExportBitrate::Auto(q) => swift_case("auto", json!({"_0": q})),
            ExportBitrate::Custom { mbps } => swift_case("custom", json!({"mbps": mbps})),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for ExportBitrate {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        match name {
            "auto" => Ok(ExportBitrate::Auto(field(f, "_0")?)),
            "custom" => Ok(ExportBitrate::Custom { mbps: field(f, "mbps")? }),
            other => Err(D::Error::custom(format!("unknown bitrate {other}"))),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AacBitrate { Kbps128, Kbps192, Kbps256, Kbps320 }

impl AacBitrate {
    pub const ALL: [AacBitrate; 4] = [AacBitrate::Kbps128, AacBitrate::Kbps192, AacBitrate::Kbps256, AacBitrate::Kbps320];
    pub fn kbps(self) -> i64 {
        match self { AacBitrate::Kbps128 => 128, AacBitrate::Kbps192 => 192, AacBitrate::Kbps256 => 256, AacBitrate::Kbps320 => 320 }
    }
    pub fn from_kbps(k: i64) -> Option<AacBitrate> { Self::ALL.into_iter().find(|r| r.kbps() == k) }
    pub fn title(self) -> String { format!("{} kbps", self.kbps()) }
}

impl Serialize for AacBitrate {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> { s.serialize_i64(self.kbps()) }
}
impl<'de> Deserialize<'de> for AacBitrate {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let k = i64::deserialize(d)?;
        AacBitrate::from_kbps(k).ok_or_else(|| D::Error::custom(format!("not an AAC bitrate: {k}")))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ExportAudio {
    None,
    Aac(AacBitrate),
    /// Uncompressed 24-bit, 48 kHz stereo; .mov only (for masters).
    Pcm,
}

impl ExportAudio {
    pub fn title(self) -> String {
        match self {
            ExportAudio::None => "No sound".into(),
            ExportAudio::Aac(r) => format!("AAC {}", r.title()),
            ExportAudio::Pcm => "Uncompressed (PCM)".into(),
        }
    }
    /// Bits per second (48 kHz stereo).
    pub fn bits_per_second(self) -> i64 {
        match self { ExportAudio::None => 0, ExportAudio::Aac(r) => r.kbps() * 1000, ExportAudio::Pcm => 48_000 * 2 * 24 }
    }
}

impl Serialize for ExportAudio {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            ExportAudio::None => swift_case("none", json!({})),
            ExportAudio::Aac(r) => swift_case("aac", json!({"_0": r})),
            ExportAudio::Pcm => swift_case("pcm", json!({})),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for ExportAudio {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        match name {
            "none" => Ok(ExportAudio::None),
            "aac" => Ok(ExportAudio::Aac(field(f, "_0")?)),
            "pcm" => Ok(ExportAudio::Pcm),
            other => Err(D::Error::custom(format!("unknown sound {other}"))),
        }
    }
}

/// Which part of the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ExportRange {
    Whole,
    Range(TimeRange),
    Clip(Id),
}

impl Default for ExportRange { fn default() -> Self { ExportRange::Whole } }

impl ExportRange {
    /// The stretch to render, on the project's frames and inside the timeline; None when it is empty or the clip is
    /// gone.
    pub fn resolve(self, project: &Project) -> Option<TimeRange> {
        let rate = project.settings.frame_rate;
        let total = project.duration();
        let wanted = match self {
            ExportRange::Whole => TimeRange::new(Time::ZERO, total),
            ExportRange::Range(r) => r,
            ExportRange::Clip(id) => project.clip(id)?.range(),
        };
        let start = rate.floor(wanted.start).clamped(Time::ZERO, total);
        // The end isn't snapped past the timeline's end (it may not be on a frame).
        let end = rate.ceil(wanted.end()).min(total);
        if end <= start { return None; }
        Some(TimeRange::new(start, end - start))
    }
}

impl Serialize for ExportRange {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            ExportRange::Whole => swift_case("whole", json!({})),
            ExportRange::Range(r) => swift_case("range", json!({"_0": r})),
            ExportRange::Clip(id) => swift_case("clip", json!({"_0": id})),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for ExportRange {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        match name {
            "whole" => Ok(ExportRange::Whole),
            "range" => Ok(ExportRange::Range(field(f, "_0")?)),
            "clip" => Ok(ExportRange::Clip(field(f, "_0")?)),
            other => Err(D::Error::custom(format!("unknown range {other}"))),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExportFileType { Mp4, Mov }

impl ExportFileType {
    pub fn file_extension(self) -> &'static str { if self == ExportFileType::Mp4 { "mp4" } else { "mov" } }
    pub fn title(self) -> &'static str { if self == ExportFileType::Mp4 { "MP4" } else { "QuickTime (MOV)" } }
}

/// Where loudness is aimed (LoudnessMeter.swift's `LoudnessTarget`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum LoudnessTarget {
    /// −14 LUFS: YouTube, Spotify, most streaming.
    Streaming,
    /// −16 LUFS: podcasts, Apple Music and Apple Podcasts.
    Podcast,
    /// −23 LUFS: EBU R128 broadcast.
    Broadcast,
    /// Any loudness, LUFS (kept within −40…−5).
    Custom(f64),
}

impl LoudnessTarget {
    pub const PRESETS: [LoudnessTarget; 3] = [LoudnessTarget::Streaming, LoudnessTarget::Podcast, LoudnessTarget::Broadcast];
    /// The true peak a normalised export never goes over, dBTP.
    pub const TRUE_PEAK_CEILING: f64 = -1.0;
    pub const CUSTOM_RANGE: (f64, f64) = (-40.0, -5.0);

    pub fn lufs(self) -> f64 {
        match self {
            LoudnessTarget::Streaming => -14.0,
            LoudnessTarget::Podcast => -16.0,
            LoudnessTarget::Broadcast => -23.0,
            LoudnessTarget::Custom(v) => if v.is_finite() { v.clamp(Self::CUSTOM_RANGE.0, Self::CUSTOM_RANGE.1) } else { -14.0 },
        }
    }

    pub fn title(self) -> String {
        match self {
            LoudnessTarget::Streaming => "YouTube / Spotify (−14 LUFS)".into(),
            LoudnessTarget::Podcast => "Podcast / Apple (−16 LUFS)".into(),
            LoudnessTarget::Broadcast => "Broadcast EBU R128 (−23 LUFS)".into(),
            LoudnessTarget::Custom(_) => format!("Custom ({} LUFS)", self.lufs().round() as i64),
        }
    }
}

impl Serialize for LoudnessTarget {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            LoudnessTarget::Streaming => swift_case("streaming", json!({})),
            LoudnessTarget::Podcast => swift_case("podcast", json!({})),
            LoudnessTarget::Broadcast => swift_case("broadcast", json!({})),
            LoudnessTarget::Custom(v) => swift_case("custom", json!({"_0": v})),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for LoudnessTarget {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        match name {
            "streaming" => Ok(LoudnessTarget::Streaming),
            "podcast" => Ok(LoudnessTarget::Podcast),
            "broadcast" => Ok(LoudnessTarget::Broadcast),
            "custom" => Ok(LoudnessTarget::Custom(field(f, "_0")?)),
            other => Err(D::Error::custom(format!("unknown loudness target {other}"))),
        }
    }
}

/// SDR or HDR in the file.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExportDynamicRange {
    /// What the project is; SDR when the codec can't carry HDR (H.264).
    #[default]
    Project,
    /// SDR (Rec. 709), HDR clips brought down by their tone mapping.
    Sdr,
    Hlg,
    Pq,
}

impl ExportDynamicRange {
    pub const ALL: [ExportDynamicRange; 4] =
        [ExportDynamicRange::Project, ExportDynamicRange::Sdr, ExportDynamicRange::Hlg, ExportDynamicRange::Pq];

    pub fn title(self) -> &'static str {
        match self {
            ExportDynamicRange::Project => "As the project",
            ExportDynamicRange::Sdr => ProjectDynamicRange::Sdr.title(),
            ExportDynamicRange::Hlg => ProjectDynamicRange::Hlg.title(),
            ExportDynamicRange::Pq => ProjectDynamicRange::Pq.title(),
        }
    }

    /// What is written, for a project in `project` with `codec`. `HdrNeedsCodec` when HDR is asked for by name and
    /// the codec can't carry it.
    pub fn resolve(self, project: ProjectDynamicRange, codec: ExportCodec) -> Result<ProjectDynamicRange, ExportSettingsError> {
        let wanted = match self {
            ExportDynamicRange::Project => project,
            ExportDynamicRange::Sdr => ProjectDynamicRange::Sdr,
            ExportDynamicRange::Hlg => ProjectDynamicRange::Hlg,
            ExportDynamicRange::Pq => ProjectDynamicRange::Pq,
        };
        if !wanted.is_hdr() || codec.supports_hdr() { return Ok(wanted); }
        if self == ExportDynamicRange::Project { return Ok(ProjectDynamicRange::Sdr); }
        Err(ExportSettingsError::HdrNeedsCodec(codec))
    }
}

/// Why settings can't be exported, in words for the user (`message`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExportSettingsError {
    EmptyRange,
    TooLarge { codec: ExportCodec, width: i64, height: i64 },
    /// HDR asked for with a codec that is 8-bit only (H.264).
    HdrNeedsCodec(ExportCodec),
    /// A target file size (`ExportSettings::size_target`) too small for this length: `minimum` bytes would do.
    TargetSizeTooSmall { target: i64, minimum: i64 },
}

impl ExportSettingsError {
    pub fn message(self) -> String {
        match self {
            ExportSettingsError::EmptyRange => "The part of the timeline to export is empty.".into(),
            ExportSettingsError::TooLarge { codec, width, height } => {
                let (long, short) = codec.max_size();
                format!("{} can't make a {width} × {height} video (at most {long} × {short}). Choose a smaller size or another codec.",
                        codec.title())
            }
            ExportSettingsError::HdrNeedsCodec(codec) =>
                format!("{} can't carry HDR. Choose HEVC or ProRes, or export in SDR.", codec.title()),
            ExportSettingsError::TargetSizeTooSmall { target, minimum } => {
                use crate::export_size::megabytes_text;
                format!("{} is too small for this length: it needs at least {}. Export a shorter part, or choose a larger size.",
                        megabytes_text(target), megabytes_text(minimum))
            }
        }
    }
}

impl std::fmt::Display for ExportSettingsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str(&self.message()) }
}
impl std::error::Error for ExportSettingsError {}

fn default_codec() -> ExportCodec { ExportCodec::H264 }
fn default_resolution() -> ExportResolution { ExportResolution::Project }
fn default_frame_rate() -> ExportFrameRate { ExportFrameRate::Project }
fn default_bitrate() -> ExportBitrate { ExportBitrate::Auto(ExportQuality::High) }
fn default_keyframes() -> f64 { 2.0 }
fn default_audio() -> ExportAudio { ExportAudio::Aac(AacBitrate::Kbps256) }
fn default_range() -> ExportRange { ExportRange::Whole }
fn default_file_type() -> ExportFileType { ExportFileType::Mp4 }
fn yes() -> bool { true }

/// Settings saved before a field was an export option read with its default.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportSettings {
    #[serde(default = "default_codec")]
    pub codec: ExportCodec,
    #[serde(default = "default_resolution")]
    pub resolution: ExportResolution,
    #[serde(default = "default_frame_rate")]
    pub frame_rate: ExportFrameRate,
    #[serde(default = "default_bitrate")]
    pub bitrate: ExportBitrate,
    /// Seconds between key frames (0: the encoder chooses). Ignored for ProRes, where every frame is one.
    #[serde(default = "default_keyframes")]
    pub keyframe_interval: f64,
    #[serde(default = "default_audio")]
    pub audio: ExportAudio,
    #[serde(default = "default_range")]
    pub range: ExportRange,
    #[serde(default = "default_file_type")]
    pub file_type: ExportFileType,
    /// Measure the mix first, then bring it to this loudness with a true-peak limiter at −1 dBTP; None: as mixed.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub loudness_target: Option<LoudnessTarget>,
    /// Captions tracks drawn into the picture (they are titles); false hides them in the export only.
    #[serde(default = "yes")]
    pub include_captions: bool,
    /// Also put the captions in the file as a soft subtitle track that players can turn on and off.
    #[serde(default)]
    pub embed_subtitles: bool,
    /// The track the soft subtitles come from; None: the top captions track.
    #[serde(rename = "subtitleTrackID", skip_serializing_if = "Option::is_none", default)]
    pub subtitle_track_id: Option<Id>,
    /// Write the markers into the file as chapters.
    #[serde(default)]
    pub embed_chapters: bool,
    /// SDR or HDR in the file (`Project`: as the project, SDR with H.264).
    #[serde(default)]
    pub dynamic_range: ExportDynamicRange,
    /// At most this many bytes (Discord's 10 MB…): the bitrate comes from the length, the size may step down
    /// (export_size.rs). Ignored for ProRes, whose data rate is fixed. None: the bitrate as set.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub size_target: Option<crate::export_size::ExportSizeTarget>,
}

impl Default for ExportSettings {
    fn default() -> Self {
        ExportSettings {
            codec: ExportCodec::H264, resolution: ExportResolution::Project, frame_rate: ExportFrameRate::Project,
            bitrate: default_bitrate(), keyframe_interval: 2.0, audio: default_audio(), range: ExportRange::Whole,
            file_type: ExportFileType::Mp4, loudness_target: None, include_captions: true, embed_subtitles: false,
            subtitle_track_id: None, embed_chapters: false, dynamic_range: ExportDynamicRange::Project, size_target: None,
        }
    }
}

impl ExportSettings {
    /// How much more an automatic bitrate gives an HDR picture: 10 bits and highlights need about a quarter more.
    pub const HDR_BITRATE_FACTOR: f64 = 1.25;

    /// The file type it will really be written as: .mov when the codec or the sound can't go in an .mp4.
    pub fn effective_file_type(&self) -> ExportFileType {
        if !self.codec.fits_mp4() || self.audio == ExportAudio::Pcm { ExportFileType::Mov } else { self.file_type }
    }

    /// Everything worked out for one project, whose picture is `project_range` (the iPad keeps it in the project's
    /// settings; this app's project model doesn't yet, so SDR projects pass `Sdr`).
    pub fn resolved(&self, project: &Project, project_range: ProjectDynamicRange) -> Result<ResolvedExport, ExportSettingsError> {
        let range = self.range.resolve(project).ok_or(ExportSettingsError::EmptyRange)?;
        let (width, height) = self.resolution.size(project.settings.width, project.settings.height);
        let (long, short) = self.codec.max_size();
        if width.max(height) > long || width.min(height) > short {
            return Err(ExportSettingsError::TooLarge { codec: self.codec, width, height });
        }
        let picture = self.dynamic_range.resolve(project_range, self.codec)?;
        let rate = self.frame_rate.rate(project.settings.frame_rate);
        let fps = rate.per_second();
        let mut video_bits = Self::video_bits_per_second(self.codec, self.bitrate, width, height, fps, picture.is_hdr());
        let (mut width, mut height, mut sound) = (width, height, self.audio);
        if let Some(target) = self.size_target.filter(|_| self.codec.has_bitrate()) {
            let plan = target.plan(self.codec, width, height, fps, self.audio, range.duration, video_bits)?;
            (width, height, video_bits, sound) = (plan.width, plan.height, plan.video_bits_per_second, plan.audio);
        }
        let key_frames = (self.codec.has_bitrate() && self.keyframe_interval > 0.0)
            .then(|| ((self.keyframe_interval * fps).round() as i64).max(1));
        Ok(ResolvedExport {
            codec: self.codec, width, height, frame_rate: rate, video_bits_per_second: video_bits,
            keyframe_interval_frames: key_frames, keyframe_interval_seconds: key_frames.map(|_| self.keyframe_interval),
            audio: sound, range, file_type: self.effective_file_type(), dynamic_range: picture,
        })
    }

    /// The picture's data rate in bits per second. `hdr`: an automatic bitrate is `HDR_BITRATE_FACTOR` higher.
    pub fn video_bits_per_second(codec: ExportCodec, bitrate: ExportBitrate, width: i64, height: i64, fps: f64, hdr: bool) -> i64 {
        let pixels_per_second = (width * height) as f64 * fps;
        if codec.is_pro_res() {
            return (codec.pro_res_reference_rate() * pixels_per_second / (1920.0 * 1080.0 * 30000.0 / 1001.0)) as i64;
        }
        match bitrate {
            ExportBitrate::Auto(quality) => {
                // At least 1 Mbit/s: small pictures still need some.
                let more = if hdr { Self::HDR_BITRATE_FACTOR } else { 1.0 };
                1_000_000.max((pixels_per_second * codec.bits_per_pixel() * quality.factor() * more) as i64)
            }
            ExportBitrate::Custom { mbps } => {
                let (lo, hi) = ExportBitrate::MBPS_RANGE;
                let clamped = (if mbps.is_finite() { mbps } else { 10.0 }).max(lo).min(hi);
                (clamped * 1_000_000.0) as i64
            }
        }
    }

    /// About how many bytes the file takes for this long, for a project of this size and dynamic range.
    pub fn estimated_file_size(&self, duration: Time, project: &ProjectSettings, project_range: ProjectDynamicRange) -> i64 {
        let (w, h) = self.resolution.size(project.width, project.height);
        let fps = self.frame_rate.rate(project.frame_rate).per_second();
        let hdr = self.dynamic_range.resolve(project_range, self.codec).map(|r| r.is_hdr()).unwrap_or(false);
        let video = Self::video_bits_per_second(self.codec, self.bitrate, w, h, fps, hdr);
        if let Some(target) = self.size_target.filter(|_| self.codec.has_bitrate()) {
            // Too small a target: the file can't be made, but the estimate is what it would at least take.
            return match target.plan(self.codec, w, h, fps, self.audio, duration, video) {
                Ok(plan) => plan.estimated_bytes,
                Err(_) => target.minimum_bytes(self.audio, duration),
            };
        }
        bytes(video + self.audio.bits_per_second(), duration)
    }
}

/// Bits per second over a duration, plus about 1% for the container.
pub(crate) fn bytes(bits_per_second: i64, duration: Time) -> i64 {
    (bits_per_second as f64 * duration.as_seconds().max(0.0) / 8.0 * 1.01).round() as i64
}

/// Settings worked out for one project: what the app writes.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ResolvedExport {
    pub codec: ExportCodec,
    pub width: i64,
    pub height: i64,
    pub frame_rate: FrameRate,
    pub video_bits_per_second: i64,
    /// None: the encoder chooses (or ProRes, all key frames).
    pub keyframe_interval_frames: Option<i64>,
    pub keyframe_interval_seconds: Option<f64>,
    pub audio: ExportAudio,
    pub range: TimeRange,
    pub file_type: ExportFileType,
    /// What the picture is written in: SDR, or HDR (HEVC Main10 / ProRes tagged BT.2020 HLG or PQ).
    pub dynamic_range: ProjectDynamicRange,
}

impl ResolvedExport {
    pub fn file_extension(&self) -> &'static str { self.file_type.file_extension() }
    pub fn estimated_file_size(&self) -> i64 { self.estimated_file_size_for(self.range.duration) }
    pub fn estimated_file_size_for(&self, duration: Time) -> i64 {
        bytes(self.video_bits_per_second + self.audio.bits_per_second(), duration)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ExportPreset {
    pub id: &'static str,
    pub title: &'static str,
    pub settings: ExportSettings,
}

impl ExportPreset {
    #[allow(clippy::too_many_arguments)]
    fn make(id: &'static str, title: &'static str, codec: ExportCodec, resolution: ExportResolution,
            frame_rate: ExportFrameRate, quality: ExportQuality, keyframe_interval: f64, audio: ExportAudio,
            file_type: ExportFileType) -> ExportPreset {
        ExportPreset { id, title, settings: ExportSettings { codec, resolution, frame_rate, bitrate: ExportBitrate::Auto(quality),
            keyframe_interval, audio, file_type, ..ExportSettings::default() } }
    }

    pub fn youtube_4k60() -> ExportPreset {
        Self::make("youtube4k60", "YouTube 4K60", ExportCodec::Hevc, ExportResolution::Uhd4K, ExportFrameRate::Fps60,
                   ExportQuality::High, 0.5, ExportAudio::Aac(AacBitrate::Kbps320), ExportFileType::Mp4)
    }
    pub fn youtube_1080p60() -> ExportPreset {
        Self::make("youtube1080p60", "YouTube 1080p60", ExportCodec::H264, ExportResolution::FullHd1080, ExportFrameRate::Fps60,
                   ExportQuality::High, 0.5, ExportAudio::Aac(AacBitrate::Kbps256), ExportFileType::Mp4)
    }
    pub fn vertical() -> ExportPreset {
        Self::make("vertical1080x1920", "TikTok / Reels / Shorts 1080×1920", ExportCodec::H264,
                   ExportResolution::Custom { width: 1080, height: 1920 }, ExportFrameRate::Fps30, ExportQuality::High, 1.0,
                   ExportAudio::Aac(AacBitrate::Kbps256), ExportFileType::Mp4)
    }
    pub fn instagram_square() -> ExportPreset {
        Self::make("instagramSquare", "Instagram square", ExportCodec::H264, ExportResolution::Custom { width: 1080, height: 1080 },
                   ExportFrameRate::Fps30, ExportQuality::High, 1.0, ExportAudio::Aac(AacBitrate::Kbps192), ExportFileType::Mp4)
    }
    pub fn pro_res_master() -> ExportPreset {
        Self::make("proResMaster", "ProRes master", ExportCodec::ProRes422HQ, ExportResolution::Project, ExportFrameRate::Project,
                   ExportQuality::Best, 0.0, ExportAudio::Pcm, ExportFileType::Mov)
    }
    pub fn small_file() -> ExportPreset {
        Self::make("smallFile", "Small file", ExportCodec::Hevc, ExportResolution::Hd720, ExportFrameRate::Fps30,
                   ExportQuality::Low, 2.0, ExportAudio::Aac(AacBitrate::Kbps128), ExportFileType::Mp4)
    }

    pub fn all() -> [ExportPreset; 6] {
        [Self::youtube_4k60(), Self::youtube_1080p60(), Self::vertical(), Self::instagram_square(), Self::pro_res_master(),
         Self::small_file()]
    }
}

// MARK: Sound only

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AudioExportFormat {
    M4a(AacBitrate),
    /// 24-bit, 48 kHz stereo.
    Wav,
}

impl AudioExportFormat {
    pub fn file_extension(self) -> &'static str { match self { AudioExportFormat::M4a(_) => "m4a", AudioExportFormat::Wav => "wav" } }
    pub fn title(self) -> String {
        match self {
            AudioExportFormat::M4a(r) => format!("M4A (AAC {})", r.title()),
            AudioExportFormat::Wav => "WAV (uncompressed)".into(),
        }
    }
    pub fn bits_per_second(self) -> i64 {
        match self { AudioExportFormat::M4a(r) => r.kbps() * 1000, AudioExportFormat::Wav => 48_000 * 2 * 24 }
    }
}

impl Serialize for AudioExportFormat {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            AudioExportFormat::M4a(r) => swift_case("m4a", json!({"_0": r})),
            AudioExportFormat::Wav => swift_case("wav", json!({})),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for AudioExportFormat {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let (name, f) = read_case::<D::Error>(&v)?;
        match name {
            "m4a" => Ok(AudioExportFormat::M4a(field(f, "_0")?)),
            "wav" => Ok(AudioExportFormat::Wav),
            other => Err(D::Error::custom(format!("unknown sound format {other}"))),
        }
    }
}

/// The soundtrack alone.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioExportSettings {
    pub format: AudioExportFormat,
    pub range: ExportRange,
    /// As `ExportSettings::loudness_target`.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub loudness_target: Option<LoudnessTarget>,
}

impl Default for AudioExportSettings {
    fn default() -> Self {
        AudioExportSettings { format: AudioExportFormat::M4a(AacBitrate::Kbps256), range: ExportRange::Whole, loudness_target: None }
    }
}

impl AudioExportSettings {
    pub fn resolved_range(&self, project: &Project) -> Result<TimeRange, ExportSettingsError> {
        self.range.resolve(project).ok_or(ExportSettingsError::EmptyRange)
    }
    pub fn estimated_file_size(&self, duration: Time) -> i64 { bytes(self.format.bits_per_second(), duration) }
}
