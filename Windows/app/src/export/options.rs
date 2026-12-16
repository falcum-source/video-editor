//! The export's finer choices, as the iPad's `ExportSettings` offers them: the file type, the bitrate (automatic
//! from the quality, or a number), key frames, 10-bit HEVC or AV1, the colour tags written in the file, and the
//! sound. `EncodeOptions::resolve` checks them against the size and the encoders this PC has (`available_encoders`)
//! and works out the encoders to try, best first, so a missing hardware encoder falls back to Windows' own one and
//! a codec this PC can't write falls back to one it can, with a note saying so.
//!
//! Plain values and rules only: nothing here touches Windows, so the rules are tested everywhere.

// The export dialog's choices: not all of them are on screen yet.
#![allow(dead_code)]

use editor_core::hdr::ProjectDynamicRange;
use super::{Codec, ExportSettings};
use super::encoders::EncoderInfo;

/// The kind of file. Windows' media engine writes the MPEG-4 layout in both: a .mov is the same file under
/// QuickTime's name, which QuickTime, Final Cut, Premiere and Resolve open as a .mov.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum Container {
    #[default]
    Mp4,
    Mov,
}

impl Container {
    pub const ALL: [Container; 2] = [Container::Mp4, Container::Mov];
    pub fn extension(self) -> &'static str { match self { Container::Mp4 => "mp4", Container::Mov => "mov" } }
    pub fn title(self) -> &'static str { match self { Container::Mp4 => "MP4", Container::Mov => "QuickTime (MOV)" } }
}

/// The picture's data rate.
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub enum VideoBitrate {
    /// From the size, frame rate, codec and `ExportSettings::quality` (`ExportSettings::video_bitrate`).
    #[default]
    Auto,
    /// Megabits per second, kept within `MBPS_RANGE`.
    Mbps(f64),
}

/// As low as the core's thinnest picture (editor_core::export_size), so a file-size target can reach it.
pub const MBPS_RANGE: (f64, f64) = (0.15, 500.0);

/// The AAC rates Windows' AAC encoder takes (it refuses others): 96, 128, 160 and 192 kbit/s.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AacBitrate { Kbps96, Kbps128, Kbps160, Kbps192 }

impl AacBitrate {
    pub const ALL: [AacBitrate; 4] = [AacBitrate::Kbps96, AacBitrate::Kbps128, AacBitrate::Kbps160, AacBitrate::Kbps192];
    pub fn kbps(self) -> u32 { match self { AacBitrate::Kbps96 => 96, AacBitrate::Kbps128 => 128, AacBitrate::Kbps160 => 160, AacBitrate::Kbps192 => 192 } }
    /// What the encoder is told (`MF_MT_AUDIO_AVG_BYTES_PER_SECOND`).
    pub fn bytes_per_second(self) -> u32 { self.kbps() * 1000 / 8 }
    pub fn title(self) -> String { format!("AAC {} kbps", self.kbps()) }
}

/// The sound of a video export.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum VideoSound {
    /// AAC at the rate `ExportSettings::quality` picks (`ExportSettings::audio_bytes_per_second`).
    #[default]
    Auto,
    Aac(AacBitrate),
    /// No sound track at all.
    Off,
}

/// The colour standard written in the file's tags, so players show the picture as it was made. The picture path
/// draws SDR Rec. 709 today (`for_project`); the other values are for a picture path that draws in them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ColourTags {
    pub primaries: Primaries,
    pub transfer: Transfer,
    pub matrix: Matrix,
    /// 0–255 levels instead of video's 16–235. Almost every video is video range.
    pub full_range: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Primaries { Bt709, Bt2020 }
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Transfer { Bt709, Srgb, Pq, Hlg }
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Matrix { Bt709, Bt601, Bt2020 }

impl ColourTags {
    pub const REC709: ColourTags = ColourTags { primaries: Primaries::Bt709, transfer: Transfer::Bt709, matrix: Matrix::Bt709, full_range: false };

    /// The tags for what the export draws of this project. Projects carry no colour space yet and the picture path
    /// draws Rec. 709, so this is Rec. 709; it is the one place to change when projects get one.
    pub fn for_project(_project: &editor_core::Project) -> ColourTags { ColourTags::REC709 }

    /// The tags of an export drawn in `range`: Rec. 709, or BT.2020 with PQ (HDR10) or HLG.
    pub fn for_range(range: ProjectDynamicRange) -> ColourTags {
        let hdr = |transfer| ColourTags { primaries: Primaries::Bt2020, transfer, matrix: Matrix::Bt2020, full_range: false };
        match range {
            ProjectDynamicRange::Sdr => ColourTags::REC709,
            ProjectDynamicRange::Pq => hdr(Transfer::Pq),
            ProjectDynamicRange::Hlg => hdr(Transfer::Hlg),
        }
    }

    /// The range these tags draw the picture in.
    pub fn range(&self) -> ProjectDynamicRange {
        match self.transfer { Transfer::Pq => ProjectDynamicRange::Pq, Transfer::Hlg => ProjectDynamicRange::Hlg, _ => ProjectDynamicRange::Sdr }
    }

    /// PQ and HLG are HDR: they need 10 bits.
    pub fn is_hdr(&self) -> bool { matches!(self.transfer, Transfer::Pq | Transfer::Hlg) }
}

impl Default for ColourTags {
    fn default() -> Self { ColourTags::REC709 }
}

/// Everything about how the file is encoded beyond `ExportSettings` (size, frame rate, quality, codec).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct EncodeOptions {
    pub container: Container,
    pub bitrate: VideoBitrate,
    /// Seconds between key frames; 0: the encoder chooses. Shorter seeks faster, longer is smaller.
    pub keyframe_seconds: f64,
    /// 10 bits per channel (HEVC Main 10, or AV1 10-bit) when an encoder for it is there; else 8 bits, with a note.
    pub ten_bit: bool,
    pub colour: ColourTags,
    pub sound: VideoSound,
    /// Use the graphics chip's encoder (NVENC, Quick Sync, AMF) when there is one. Off: Windows' own encoder, slower
    /// but the same on every PC.
    pub hardware: bool,
    /// The timeline's timecode burned into the picture (review copies).
    pub burn_timecode: bool,
    /// Caption tracks drawn into the picture; off hides them (as the iPad's `includeCaptions`).
    pub captions: bool,
    /// Also put the captions in the file as a soft subtitle track players can turn on and off, and the markers as
    /// chapters (mp4_text.rs).
    pub embed_subtitles: bool,
    pub embed_chapters: bool,
}

impl Default for EncodeOptions {
    fn default() -> Self {
        EncodeOptions { container: Container::Mp4, bitrate: VideoBitrate::Auto, keyframe_seconds: 2.0, ten_bit: false,
                        colour: ColourTags::REC709, sound: VideoSound::Auto, hardware: true, burn_timecode: false, captions: true, embed_subtitles: false, embed_chapters: false }
    }
}

/// One encoder to try.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Attempt {
    pub codec: Codec,
    pub hardware: bool,
    pub ten_bit: bool,
    /// The encoder's name when the list said which (else empty: whichever Windows picks).
    pub name: String,
}

/// The options worked out for one export: what the writer does.
#[derive(Clone, Debug, PartialEq)]
pub struct EncodePlan {
    /// Best first. The writer takes the first that starts.
    pub attempts: Vec<Attempt>,
    pub container: Container,
    /// Bits per second for each codec (auto bitrates depend on it).
    bitrates: [u32; 3],
    /// A bitrate was asked for (not the automatic one): the encoder keeps to it (constant bitrate).
    pub explicit_bitrate: bool,
    pub keyframe_frames: Option<u32>,
    pub colour: ColourTags,
    /// Bytes per second of AAC; None: no sound track.
    pub audio_bytes_per_second: Option<u32>,
    /// Things that won't be as asked, in words for the user ("This PC has no AV1 encoder: HEVC is written").
    pub notes: Vec<String>,
}

impl EncodePlan {
    pub fn bitrate(&self, codec: Codec) -> u32 { self.bitrates[codec_index(codec)] }
}

fn codec_index(c: Codec) -> usize { match c { Codec::H264 => 0, Codec::Hevc => 1, Codec::Av1 => 2 } }

/// Why the settings can't be exported, in words for the user.
#[derive(Clone, Debug, PartialEq)]
pub enum SettingsError {
    TooLarge { codec: Codec, width: u32, height: u32 },
    /// HDR tags on a picture that can't be 10-bit.
    HdrNeedsTenBit,
    /// No encoder on this PC can write the picture at all.
    NoEncoder,
}

impl std::fmt::Display for SettingsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SettingsError::TooLarge { codec, width, height } => {
                let (long, short) = codec.max_size();
                write!(f, "{} can't make a {width} × {height} video (at most {long} × {short}). Choose a smaller size or another codec.", codec.title())
            }
            SettingsError::HdrNeedsTenBit => write!(f, "HDR (PQ or HLG) needs 10-bit HEVC or AV1, and this PC has no encoder for it."),
            SettingsError::NoEncoder => write!(f, "This PC has no video encoder that can write this size."),
        }
    }
}

impl Codec {
    pub const ALL: [Codec; 3] = [Codec::H264, Codec::Hevc, Codec::Av1];

    pub fn title(self) -> &'static str {
        match self { Codec::H264 => "H.264", Codec::Hevc => "HEVC (H.265)", Codec::Av1 => "AV1" }
    }

    /// The largest picture (long side, short side), as the iPad's `ExportCodec.maxSize`; AV1 as HEVC.
    pub fn max_size(self) -> (u32, u32) {
        match self { Codec::H264 => (4096, 2304), Codec::Hevc | Codec::Av1 => (8192, 4320) }
    }

    pub fn fits(self, width: u32, height: u32) -> bool {
        let (long, short) = self.max_size();
        width.max(height) <= long && width.min(height) <= short
    }

    /// H.264 has no 10-bit profile Windows' encoders write.
    pub fn can_be_ten_bit(self) -> bool { self != Codec::H264 }

    /// What to write when this one can't be: AV1 → HEVC → H.264.
    fn fallback(self) -> Option<Codec> {
        match self { Codec::Av1 => Some(Codec::Hevc), Codec::Hevc => Some(Codec::H264), Codec::H264 => None }
    }

    /// Whether the encoder list has one for this codec (the export dialog greys out the rest). AV1 needs a hardware
    /// encoder: Windows' own AV1 encoder, where installed, is far too slow for whole videos.
    pub fn usable(self, encoders: &[EncoderInfo]) -> bool {
        encoders.iter().any(|e| e.codec == self && (e.hardware || self != Codec::Av1))
    }
}

impl EncodeOptions {
    /// Checks the options and works out the encoders to try. `encoders` is `available_encoders()`; an empty list
    /// (the list couldn't be read) still tries the codec asked for, on hardware and then in software, and H.264.
    pub fn resolve(&self, settings: &ExportSettings, encoders: &[EncoderInfo]) -> Result<EncodePlan, SettingsError> {
        let (w, h) = (settings.width, settings.height);
        let wanted = settings.codec;
        if !wanted.fits(w, h) {
            return Err(SettingsError::TooLarge { codec: wanted, width: w, height: h });
        }
        let mut notes = vec![];
        let attempts = attempts(wanted, self.ten_bit, self.hardware, w, h, encoders, &mut notes);
        if attempts.is_empty() { return Err(SettingsError::NoEncoder); }
        if self.colour.is_hdr() && !attempts.iter().any(|a| a.ten_bit) {
            return Err(SettingsError::HdrNeedsTenBit);
        }
        // HDR may only fall back to encoders that keep 10 bits.
        let attempts: Vec<Attempt> = if self.colour.is_hdr() { attempts.into_iter().filter(|a| a.ten_bit).collect() } else { attempts };

        let fps = settings.frame_rate.per_second();
        let keyframe_frames = (self.keyframe_seconds.is_finite() && self.keyframe_seconds > 0.0)
            .then(|| ((self.keyframe_seconds * fps).round() as u32).max(1));
        let mut bitrates = [0; 3];
        for c in Codec::ALL {
            bitrates[codec_index(c)] = match self.bitrate {
                VideoBitrate::Auto => ExportSettings { codec: c, ..*settings }.video_bitrate(),
                VideoBitrate::Mbps(m) => {
                    let m = if m.is_finite() { m } else { 10.0 };
                    (m.clamp(MBPS_RANGE.0, MBPS_RANGE.1) * 1_000_000.0).round() as u32
                }
            };
        }
        let audio_bytes_per_second = match self.sound {
            VideoSound::Auto => Some(settings.audio_bytes_per_second()),
            VideoSound::Aac(rate) => Some(rate.bytes_per_second()),
            VideoSound::Off => None,
        };
        Ok(EncodePlan { attempts, container: self.container, bitrates, explicit_bitrate: matches!(self.bitrate, VideoBitrate::Mbps(_)), keyframe_frames, colour: self.colour, audio_bytes_per_second, notes })
    }
}

/// The encoders to try for `wanted`, best first: its hardware encoders (unless `hardware` is off), then Windows'
/// own, then the same for the codecs it falls back to. Encoders that can't take the size are left out.
fn attempts(wanted: Codec, ten_bit: bool, hardware: bool, w: u32, h: u32, encoders: &[EncoderInfo], notes: &mut Vec<String>) -> Vec<Attempt> {
    let mut out: Vec<Attempt> = vec![];
    let mut codec = Some(wanted);
    while let Some(c) = codec {
        codec = c.fallback();
        if !c.fits(w, h) { continue; }
        let tb = ten_bit && c.can_be_ten_bit();
        if encoders.is_empty() {
            // The list couldn't be read: let Windows find one.
            if hardware { out.push(Attempt { codec: c, hardware: true, ten_bit: tb, name: String::new() }); }
            if c != Codec::Av1 { out.push(Attempt { codec: c, hardware: false, ten_bit: tb, name: String::new() }); }
            continue;
        }
        let mut found: Vec<&EncoderInfo> = encoders.iter()
            .filter(|e| e.codec == c && (hardware || !e.hardware) && (e.hardware || c != Codec::Av1))
            .collect();
        // Hardware first; among each, those that take 10 bits first when 10 bits are wanted.
        found.sort_by_key(|e| (!e.hardware, tb && !e.ten_bit));
        for e in found {
            out.push(Attempt { codec: c, hardware: e.hardware, ten_bit: tb && e.ten_bit, name: e.name.clone() });
        }
    }
    if let Some(first) = out.first() {
        if first.codec != wanted {
            notes.push(format!("This PC can't write {}: {} is written instead.", wanted.title(), first.codec.title()));
        } else if ten_bit && wanted.can_be_ten_bit() && !first.ten_bit {
            notes.push(format!("This PC has no 10-bit {} encoder: the video is 8-bit.", wanted.title()));
        }
        if hardware && !first.hardware && !encoders.is_empty() {
            notes.push("No graphics-chip encoder: Windows' own encoder is used (slower).".into());
        }
    }
    if ten_bit && wanted == Codec::H264 {
        notes.push("H.264 is always 8-bit: choose HEVC or AV1 for 10-bit.".into());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{FrameRate, Project};

    fn enc(codec: Codec, hardware: bool, ten_bit: bool, name: &str) -> EncoderInfo {
        EncoderInfo { codec, hardware, ten_bit, name: name.into() }
    }

    fn settings(codec: Codec, w: u32, h: u32) -> ExportSettings {
        let mut s = ExportSettings::for_project(&Project::new("T"));
        (s.codec, s.width, s.height) = (codec, w, h);
        s
    }

    /// A PC with an NVIDIA card that does everything, and Windows' own H.264 and HEVC encoders.
    fn full_pc() -> Vec<EncoderInfo> {
        vec![
            enc(Codec::H264, false, false, "H264 Encoder MFT"),
            enc(Codec::Hevc, false, true, "HEVCVideoExtensionEncoder"),
            enc(Codec::H264, true, false, "NVIDIA H.264 Encoder MFT"),
            enc(Codec::Hevc, true, true, "NVIDIA HEVC Encoder MFT"),
            enc(Codec::Av1, true, true, "NVIDIA AV1 Encoder MFT"),
        ]
    }

    #[test]
    fn hardware_first_then_software_then_the_fallback_codec() {
        let plan = EncodeOptions::default().resolve(&settings(Codec::Hevc, 1920, 1080), &full_pc()).unwrap();
        let order: Vec<(Codec, bool)> = plan.attempts.iter().map(|a| (a.codec, a.hardware)).collect();
        assert_eq!(order, vec![(Codec::Hevc, true), (Codec::Hevc, false), (Codec::H264, true), (Codec::H264, false)]);
        assert_eq!(plan.attempts[0].name, "NVIDIA HEVC Encoder MFT");
        assert!(plan.notes.is_empty());
    }

    #[test]
    fn hardware_off_uses_windows_own_encoders_only() {
        let o = EncodeOptions { hardware: false, ..Default::default() };
        let plan = o.resolve(&settings(Codec::H264, 1920, 1080), &full_pc()).unwrap();
        assert!(plan.attempts.iter().all(|a| !a.hardware));
        assert_eq!(plan.attempts.len(), 1);
        // AV1 has no software encoder worth using: it falls back to HEVC, with a note.
        let plan = o.resolve(&settings(Codec::Av1, 1920, 1080), &full_pc()).unwrap();
        assert_eq!(plan.attempts[0].codec, Codec::Hevc);
        assert!(plan.notes[0].contains("can't write AV1"));
    }

    #[test]
    fn av1_falls_back_without_a_hardware_encoder() {
        let pc = vec![enc(Codec::H264, false, false, "H264 Encoder MFT"), enc(Codec::Av1, false, false, "AV1 software")];
        assert!(!Codec::Av1.usable(&pc));
        assert!(Codec::H264.usable(&pc));
        assert!(!Codec::Hevc.usable(&pc));
        let plan = EncodeOptions::default().resolve(&settings(Codec::Av1, 1920, 1080), &pc).unwrap();
        assert_eq!(plan.attempts, vec![Attempt { codec: Codec::H264, hardware: false, ten_bit: false, name: "H264 Encoder MFT".into() }]);
        assert!(plan.notes.iter().any(|n| n.contains("H.264 is written")));
        assert!(plan.notes.iter().any(|n| n.contains("Windows' own encoder")));
    }

    #[test]
    fn ten_bit_where_an_encoder_takes_it() {
        let o = EncodeOptions { ten_bit: true, ..Default::default() };
        let plan = o.resolve(&settings(Codec::Hevc, 3840, 2160), &full_pc()).unwrap();
        assert!(plan.attempts[0].ten_bit && plan.attempts[0].hardware);
        // The H.264 fallback is 8-bit.
        assert!(!plan.attempts.last().unwrap().ten_bit);

        let pc = vec![enc(Codec::Hevc, true, false, "Old HEVC"), enc(Codec::H264, true, false, "Old H.264")];
        let plan = o.resolve(&settings(Codec::Hevc, 1920, 1080), &pc).unwrap();
        assert!(!plan.attempts[0].ten_bit);
        assert!(plan.notes[0].contains("8-bit"));

        let plan = o.resolve(&settings(Codec::H264, 1920, 1080), &full_pc()).unwrap();
        assert!(!plan.attempts[0].ten_bit);
        assert!(plan.notes.iter().any(|n| n.contains("always 8-bit")));
    }

    #[test]
    fn tags_for_each_range() {
        assert_eq!(ColourTags::for_range(ProjectDynamicRange::Sdr), ColourTags::REC709);
        for r in [ProjectDynamicRange::Sdr, ProjectDynamicRange::Pq, ProjectDynamicRange::Hlg] {
            assert_eq!(ColourTags::for_range(r).range(), r);
            assert_eq!(ColourTags::for_range(r).is_hdr(), r.is_hdr());
        }
        assert_eq!(ColourTags::for_range(ProjectDynamicRange::Hlg).primaries, Primaries::Bt2020);
    }

    #[test]
    fn hdr_needs_ten_bit_and_keeps_it() {
        let hdr = ColourTags { primaries: Primaries::Bt2020, transfer: Transfer::Pq, matrix: Matrix::Bt2020, full_range: false };
        let o = EncodeOptions { ten_bit: true, colour: hdr, ..Default::default() };
        let plan = o.resolve(&settings(Codec::Hevc, 3840, 2160), &full_pc()).unwrap();
        assert!(plan.attempts.iter().all(|a| a.ten_bit));
        assert_eq!(plan.colour, hdr);
        assert_eq!(o.resolve(&settings(Codec::H264, 1920, 1080), &full_pc()), Err(SettingsError::HdrNeedsTenBit));
        let o8 = EncodeOptions { ten_bit: false, ..o };
        assert_eq!(o8.resolve(&settings(Codec::Hevc, 1920, 1080), &full_pc()), Err(SettingsError::HdrNeedsTenBit));
    }

    #[test]
    fn sizes_each_codec_takes() {
        let e = EncodeOptions::default().resolve(&settings(Codec::H264, 7680, 4320), &full_pc()).unwrap_err();
        assert_eq!(e, SettingsError::TooLarge { codec: Codec::H264, width: 7680, height: 4320 });
        assert!(e.to_string().contains("at most 4096 × 2304"));
        // Turned either way.
        assert!(Codec::H264.fits(2160, 3840) && Codec::H264.fits(2304, 4096) && !Codec::H264.fits(2400, 4096));
        // 8K HEVC can't fall back to H.264.
        let plan = EncodeOptions::default().resolve(&settings(Codec::Hevc, 7680, 4320), &full_pc()).unwrap();
        assert!(plan.attempts.iter().all(|a| a.codec == Codec::Hevc));
        let only_h264 = vec![enc(Codec::H264, true, false, "x")];
        assert_eq!(EncodeOptions::default().resolve(&settings(Codec::Hevc, 7680, 4320), &only_h264), Err(SettingsError::NoEncoder));
    }

    #[test]
    fn an_unreadable_list_still_tries() {
        let plan = EncodeOptions::default().resolve(&settings(Codec::Av1, 1920, 1080), &[]).unwrap();
        let order: Vec<(Codec, bool)> = plan.attempts.iter().map(|a| (a.codec, a.hardware)).collect();
        assert_eq!(order, vec![(Codec::Av1, true), (Codec::Hevc, true), (Codec::Hevc, false), (Codec::H264, true), (Codec::H264, false)]);
        assert!(plan.notes.is_empty());
    }

    #[test]
    fn bitrates_key_frames_and_sound() {
        let mut s = settings(Codec::H264, 1920, 1080);
        s.frame_rate = FrameRate::NTSC30;
        let plan = EncodeOptions::default().resolve(&s, &full_pc()).unwrap();
        assert_eq!(plan.bitrate(Codec::H264), s.video_bitrate());
        assert!(plan.bitrate(Codec::Hevc) < plan.bitrate(Codec::H264));
        assert!(plan.bitrate(Codec::Av1) < plan.bitrate(Codec::Hevc));
        assert_eq!(plan.keyframe_frames, Some(60));
        assert_eq!(plan.audio_bytes_per_second, Some(24_000));
        assert_eq!(plan.container, Container::Mp4);

        let o = EncodeOptions { bitrate: VideoBitrate::Mbps(1000.0), keyframe_seconds: 0.0, sound: VideoSound::Off,
                                container: Container::Mov, ..Default::default() };
        let plan = o.resolve(&s, &full_pc()).unwrap();
        assert_eq!(plan.bitrate(Codec::H264), 500_000_000);
        assert_eq!(plan.bitrate(Codec::Hevc), 500_000_000);
        assert_eq!(plan.keyframe_frames, None);
        assert_eq!(plan.audio_bytes_per_second, None);
        assert_eq!(plan.container.extension(), "mov");

        let o = EncodeOptions { bitrate: VideoBitrate::Mbps(f64::NAN), keyframe_seconds: 0.001, sound: VideoSound::Aac(AacBitrate::Kbps128), ..Default::default() };
        let plan = o.resolve(&s, &full_pc()).unwrap();
        assert_eq!(plan.bitrate(Codec::H264), 10_000_000);
        assert_eq!(plan.keyframe_frames, Some(1));
        assert_eq!(plan.audio_bytes_per_second, Some(16_000));
        assert_eq!(AacBitrate::ALL.map(|a| a.bytes_per_second()), [12_000, 16_000, 20_000, 24_000]);
    }
}
