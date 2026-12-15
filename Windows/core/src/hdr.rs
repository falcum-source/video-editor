//! HDR, as in Core/Sources/EditorCore/HDR.swift: what a file's picture is (SDR, HLG or PQ), what the project draws
//! in, how HDR pictures are brought down to SDR, and the transfer functions the picture maths follows.
//!
//! One scale is used throughout: linear light where 1.0 is reference white, the white of an SDR picture and of
//! titles and graphics, which an HDR picture shows at 203 nits (ITU-R BT.2408). HDR highlights go above 1.
//!
//! The project file keeps a media item's `color` and a clip's `toneMapping` in fields this crate's model keeps as
//! read (`extra`); they are read and written here. The project's own dynamic range (`settings.dynamicRange`) isn't
//! in `ProjectSettings` here yet, so the functions that need it take it as an argument.

use crate::edits::{EditError, EditResult};
use crate::model::{Clip, Id, MediaItem, MediaKind, Project, TrackKind};
use crate::time::Time;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// How a file's picture values turn into light.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TransferFunction {
    /// Rec. 709 / sRGB (SDR).
    Sdr,
    /// Hybrid log-gamma (ITU-R BT.2100): iPhone HDR video, and Dolby Vision profile 8.4's base layer.
    Hlg,
    /// Perceptual quantizer (SMPTE ST 2084, HDR10 and most Dolby Vision).
    Pq,
}

impl TransferFunction {
    pub const ALL: [TransferFunction; 3] = [TransferFunction::Sdr, TransferFunction::Hlg, TransferFunction::Pq];
    pub fn raw(self) -> &'static str {
        match self { TransferFunction::Sdr => "sdr", TransferFunction::Hlg => "hlg", TransferFunction::Pq => "pq" }
    }
}

/// A file's colour primaries.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ColorPrimariesKind { Rec709, P3, Rec2020 }

/// What a video file's picture is, read at import. Saved on its media item (`color`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaColorInfo {
    pub transfer: TransferFunction,
    pub primaries: ColorPrimariesKind,
    /// Recorded as Dolby Vision (an iPhone's HDR video is Dolby Vision 8.4: HLG underneath, which is what is drawn).
    pub dolby_vision: bool,
    /// Bits per colour value (8 or 10), when the file says.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub bit_depth: Option<i64>,
}

impl Default for MediaColorInfo {
    fn default() -> Self { MediaColorInfo::SDR }
}

impl MediaColorInfo {
    pub const SDR: MediaColorInfo = MediaColorInfo {
        transfer: TransferFunction::Sdr, primaries: ColorPrimariesKind::Rec709, dolby_vision: false, bit_depth: None,
    };

    pub fn is_hdr(&self) -> bool { self.transfer != TransferFunction::Sdr }

    /// What to show for it: "HDR (HLG)", "HDR (Dolby Vision, PQ)", "SDR".
    pub fn title(&self) -> &'static str {
        match (self.transfer, self.dolby_vision) {
            (TransferFunction::Sdr, _) => "SDR",
            (TransferFunction::Hlg, true) => "HDR (Dolby Vision, HLG)",
            (TransferFunction::Hlg, false) => "HDR (HLG)",
            (TransferFunction::Pq, true) => "HDR (Dolby Vision, PQ)",
            (TransferFunction::Pq, false) => "HDR (PQ)",
        }
    }

    /// From what a file's format description says (colour strings such as "ITU_R_2100_HLG", "SMPTE_ST_2084_PQ",
    /// "ITU_R_2020"). `dolby_vision`: the file has a Dolby Vision configuration. Dolby Vision without a transfer
    /// function of its own is taken as PQ, which profiles 5 and 8.1 are; 8.4 (iPhone) says HLG.
    pub fn detect(transfer_function: Option<&str>, primaries: Option<&str>, dolby_vision: bool,
                  bit_depth: Option<i64>) -> MediaColorInfo {
        let t = transfer_function.unwrap_or("").to_uppercase();
        let transfer = if t.contains("HLG") {
            TransferFunction::Hlg
        } else if t.contains("2084") || t.contains("PQ") || (dolby_vision && t.is_empty()) {
            TransferFunction::Pq
        } else {
            TransferFunction::Sdr
        };
        let p = primaries.unwrap_or("").to_uppercase();
        let primaries = if p.contains("2020") {
            ColorPrimariesKind::Rec2020
        } else if p.contains("P3") {
            ColorPrimariesKind::P3
        } else if transfer == TransferFunction::Sdr {
            ColorPrimariesKind::Rec709
        } else {
            ColorPrimariesKind::Rec2020
        };
        MediaColorInfo { transfer, primaries, dolby_vision, bit_depth }
    }
}

/// A media item's colour, as saved in its `color` field (kept in `extra` by the model). None when it wasn't read
/// (older projects) or doesn't read.
pub fn media_color(item: &MediaItem) -> Option<MediaColorInfo> {
    serde_json::from_value(item.extra.get("color")?.clone()).ok()
}

/// Sets (or, with None, takes away) a media item's colour, as the iPad saves it.
pub fn set_media_color(item: &mut MediaItem, color: Option<MediaColorInfo>) {
    match color {
        Some(c) => { item.extra.insert("color".into(), serde_json::to_value(c).expect("colour info encodes")); }
        None => { item.extra.remove("color"); }
    }
}

/// True for a video recorded in HDR (HLG or PQ). False when it is SDR or wasn't read.
pub fn media_is_hdr(item: &MediaItem) -> bool { media_color(item).is_some_and(|c| c.is_hdr()) }

/// What the project's picture is drawn and exported in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ProjectDynamicRange {
    /// Rec. 709: what every screen shows. HDR clips are brought down to it (`HdrToneMapping`).
    #[default]
    Sdr,
    /// Rec. 2100 HLG (BT.2020).
    Hlg,
    /// Rec. 2100 PQ (BT.2020), as HDR10.
    Pq,
}

impl ProjectDynamicRange {
    pub const ALL: [ProjectDynamicRange; 3] = [ProjectDynamicRange::Sdr, ProjectDynamicRange::Hlg, ProjectDynamicRange::Pq];
    pub fn is_hdr(self) -> bool { self != ProjectDynamicRange::Sdr }
    /// For `skip_serializing_if`: SDR isn't written.
    pub fn is_sdr(&self) -> bool { *self == ProjectDynamicRange::Sdr }
    pub fn title(self) -> &'static str {
        match self {
            ProjectDynamicRange::Sdr => "SDR (Rec. 709)",
            ProjectDynamicRange::Hlg => "HDR (HLG)",
            ProjectDynamicRange::Pq => "HDR (PQ)",
        }
    }
    /// The transfer function its frames are encoded with.
    pub fn transfer(self) -> TransferFunction {
        match self {
            ProjectDynamicRange::Sdr => TransferFunction::Sdr,
            ProjectDynamicRange::Hlg => TransferFunction::Hlg,
            ProjectDynamicRange::Pq => TransferFunction::Pq,
        }
    }
}

/// How a clip recorded in HDR is brought down to SDR, in an SDR project or an SDR export.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HdrToneMapping {
    /// The system's own conversion. When another clip of the same project uses one of the methods below, every HDR
    /// clip is drawn by the app itself and this is `Natural`.
    Automatic,
    /// Highlights rolled off smoothly above about three quarters of white.
    Natural,
    /// More of the highlights kept (the roll-off starts at half white).
    Highlights,
    /// Everything above reference white cut off, as an SDR camera would.
    Clip,
}

impl HdrToneMapping {
    pub const ALL: [HdrToneMapping; 4] =
        [HdrToneMapping::Automatic, HdrToneMapping::Natural, HdrToneMapping::Highlights, HdrToneMapping::Clip];

    pub fn title(self) -> &'static str {
        match self {
            HdrToneMapping::Automatic => "Automatic",
            HdrToneMapping::Natural => "Natural",
            HdrToneMapping::Highlights => "Keep highlights",
            HdrToneMapping::Clip => "Clip highlights",
        }
    }

    /// Where the roll-off starts (linear, reference white 1). 1 for `Clip`: nothing is rolled off.
    pub fn knee(self) -> f64 {
        match self {
            HdrToneMapping::Automatic | HdrToneMapping::Natural => 0.75,
            HdrToneMapping::Highlights => 0.5,
            HdrToneMapping::Clip => 1.0,
        }
    }

    /// The method drawn for a clip set to this when the app draws HDR clips itself.
    pub fn drawn(self) -> HdrToneMapping { if self == HdrToneMapping::Automatic { HdrToneMapping::Natural } else { self } }

    /// One brightness (linear, reference white 1) brought into 0…1: the same below the knee, then a curve that
    /// leaves it at the same slope and comes up to 1 only far above white.
    pub fn curve(self, x: f64) -> f64 {
        let k = self.drawn().knee();
        if !x.is_finite() { return if x > 0.0 { 1.0 } else { 0.0 }; }
        if x <= k { return x; }
        if k >= 1.0 { return 1.0; }
        k + (1.0 - k) * (1.0 - (-(x - k) / (1.0 - k)).exp())
    }

    /// A colour brought down by its brightest component, so its hue and saturation are kept.
    pub fn map(self, rgb: (f64, f64, f64)) -> (f64, f64, f64) {
        let m = rgb.0.max(rgb.1.max(rgb.2));
        if m <= 0.0 || m.is_nan() { return rgb; }
        let s = self.curve(m) / m;
        (rgb.0 * s, rgb.1 * s, rgb.2 * s)
    }
}

/// How a project is drawn: decided from the project and what it is drawn for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ColorPipeline {
    /// Rec. 709 in 8 bits: the system converts every HDR clip (`HdrToneMapping::Automatic`). Fast.
    Sdr,
    /// Rec. 709 out, but HDR clips come in as recorded and are brought down with each clip's method.
    SdrToneMapped,
    /// HDR out (BT.2020, HLG or PQ), drawn in floating point with SDR clips at reference white.
    Hdr(TransferFunction),
}

impl ColorPipeline {
    pub fn is_hdr(self) -> bool { matches!(self, ColorPipeline::Hdr(_)) }
    /// Whether HDR sources come in as recorded (not converted by the system).
    pub fn takes_hdr_sources(self) -> bool { self != ColorPipeline::Sdr }
    /// A short name for caches and logs.
    pub fn key(self) -> &'static str {
        match self {
            ColorPipeline::Sdr => "sdr",
            ColorPipeline::SdrToneMapped => "sdr-tm",
            ColorPipeline::Hdr(t) => t.raw(),
        }
    }
}

/// A clip's tone mapping, as saved in its `toneMapping` field (kept in `extra` by the model); None: automatic.
pub fn clip_tone_mapping(clip: &Clip) -> Option<HdrToneMapping> {
    serde_json::from_value(clip.extra.get("toneMapping")?.clone()).ok()
}

impl Project {
    /// Every clip on the timeline and in compound clips.
    fn all_clips(&self) -> impl Iterator<Item = &Clip> {
        self.tracks.iter().flat_map(|t| t.clips.iter())
            .chain(self.nested.iter().flat_map(|n| n.tracks.iter().flat_map(|t| t.clips.iter())))
    }

    fn hdr_media(&self) -> HashSet<Id> { self.media.iter().filter(|m| media_is_hdr(m)).map(|m| m.id).collect() }

    /// Whether any HDR video is on the timeline (or in a compound clip).
    pub fn has_hdr_clips(&self) -> bool {
        let hdr = self.hdr_media();
        !hdr.is_empty() && self.all_clips().any(|c| hdr.contains(&c.media_id))
    }

    /// How to draw for `output` (the project's own dynamic range, as the preview shows it, or an export's).
    pub fn color_pipeline(&self, output: ProjectDynamicRange) -> ColorPipeline {
        if output.is_hdr() { return ColorPipeline::Hdr(output.transfer()); }
        let hdr = self.hdr_media();
        if hdr.is_empty() { return ColorPipeline::Sdr; }
        let own_method = self.all_clips().any(|c| {
            hdr.contains(&c.media_id) && clip_tone_mapping(c).unwrap_or(HdrToneMapping::Automatic) != HdrToneMapping::Automatic
        });
        if own_method { ColorPipeline::SdrToneMapped } else { ColorPipeline::Sdr }
    }

    /// The media item of the video clip that starts first on the main timeline (the lowest track first on a tie).
    pub fn first_video_item(&self) -> Option<&MediaItem> {
        let mut best: Option<(Time, &MediaItem)> = None;
        for track in self.tracks.iter().filter(|t| t.kind == TrackKind::Video) {
            for clip in &track.clips {
                let Some(item) = self.media_item(clip.media_id) else { continue };
                if item.kind != MediaKind::Video { continue; }
                if best.is_none_or(|(start, _)| clip.start < start) { best = Some((clip.start, item)); }
                // Clips are in time order: the first video on the track is its earliest.
                break;
            }
        }
        best.map(|b| b.1)
    }

    /// The HDR the project could switch to, to show the user ("This video is HDR: make the project HDR?"): when
    /// the dynamic range was never picked (`chosen`), the project is SDR and the first video on its timeline is
    /// HDR. HLG for an HLG or Dolby Vision 8.4 video, PQ for a PQ one. None: nothing to suggest.
    pub fn suggested_dynamic_range(&self, current: ProjectDynamicRange, chosen: bool) -> Option<ProjectDynamicRange> {
        if chosen || current != ProjectDynamicRange::Sdr { return None; }
        let color = media_color(self.first_video_item()?)?;
        if !color.is_hdr() { return None; }
        Some(if color.transfer == TransferFunction::Pq { ProjectDynamicRange::Pq } else { ProjectDynamicRange::Hlg })
    }

    /// Sets an HDR clip's tone mapping (None or `Automatic`: the system's). Clips of SDR media take it too (it does
    /// nothing for them), so a choice survives a relink.
    /// Sets what the project is drawn and exported in, and remembers it was chosen (so importing an HDR video no
    /// longer suggests a change). True when something changed.
    pub fn set_dynamic_range(&mut self, range: ProjectDynamicRange) -> bool {
        let before = (self.settings.dynamic_range, self.settings.dynamic_range_chosen);
        self.settings.dynamic_range = range;
        self.settings.dynamic_range_chosen = true;
        before != (range, true)
    }

    pub fn set_tone_mapping(&mut self, method: Option<HdrToneMapping>, clip_id: Id) -> EditResult<()> {
        let (t, c) = self.locate(clip_id).ok_or(EditError::NoSuchClip)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let extra = &mut self.tracks[t].clips[c].extra;
        match method {
            None | Some(HdrToneMapping::Automatic) => { extra.remove("toneMapping"); }
            Some(m) => { extra.insert("toneMapping".into(), serde_json::to_value(m).expect("a method encodes")); }
        }
        Ok(())
    }
}

/// The transfer functions. Linear values are relative to reference white (1 = 203 nits); HLG is shown as on a
/// 1000-nit display (BT.2100's system gamma 1.2), as BT.2408 does.
pub mod hdr_math {
    use super::TransferFunction;

    pub const REFERENCE_WHITE_NITS: f64 = 203.0;
    /// The display HLG is decoded for, and encoded from.
    pub const HLG_DISPLAY_PEAK_NITS: f64 = 1000.0;
    /// BT.2020's luminance weights (for HLG's system gamma).
    pub const LUMA_2020: (f64, f64, f64) = (0.2627, 0.6780, 0.0593);

    // PQ (SMPTE ST 2084)
    const M1: f64 = 2610.0 / 16384.0;
    const M2: f64 = 2523.0 / 4096.0 * 128.0;
    const C1: f64 = 3424.0 / 4096.0;
    const C2: f64 = 2413.0 / 4096.0 * 32.0;
    const C3: f64 = 2392.0 / 4096.0 * 32.0;

    /// Nits (0…10 000) to a PQ value (0…1).
    pub fn pq_encode_nits(nits: f64) -> f64 {
        let y = (nits / 10_000.0).clamp(0.0, 1.0);
        let p = y.powf(M1);
        ((C1 + C2 * p) / (1.0 + C3 * p)).powf(M2)
    }

    /// A PQ value (0…1) to nits.
    pub fn pq_decode_value(e: f64) -> f64 {
        let p = e.clamp(0.0, 1.0).powf(1.0 / M2);
        10_000.0 * ((p - C1).max(0.0) / (C2 - C3 * p)).powf(1.0 / M1)
    }

    // HLG (BT.2100)
    const A: f64 = 0.17883277;
    const B: f64 = 1.0 - 4.0 * 0.17883277;
    fn c() -> f64 { 0.5 - A * (4.0 * A).ln() }

    /// Scene light (0…1) to an HLG value.
    pub fn hlg_oetf(e: f64) -> f64 {
        let x = e.max(0.0);
        if x <= 1.0 / 12.0 { (3.0 * x).sqrt() } else { A * (12.0 * x - B).ln() + c() }
    }

    /// An HLG value to scene light (0…1).
    pub fn hlg_inverse_oetf(v: f64) -> f64 {
        let x = v.max(0.0);
        if x <= 0.5 { x * x / 3.0 } else { (((x - c()) / A).exp() + B) / 12.0 }
    }

    const HLG_GAMMA: f64 = 1.2;

    fn luma(c: (f64, f64, f64)) -> f64 { LUMA_2020.0 * c.0 + LUMA_2020.1 * c.1 + LUMA_2020.2 * c.2 }

    /// HLG values (BT.2020) to linear light relative to reference white.
    pub fn hlg_decode(v: (f64, f64, f64)) -> (f64, f64, f64) {
        let e = (hlg_inverse_oetf(v.0), hlg_inverse_oetf(v.1), hlg_inverse_oetf(v.2));
        let ys = luma(e);
        let k = HLG_DISPLAY_PEAK_NITS * ys.max(0.0).powf(HLG_GAMMA - 1.0) / REFERENCE_WHITE_NITS;
        (e.0 * k, e.1 * k, e.2 * k)
    }

    /// Linear light relative to reference white (BT.2020) to HLG values. Above the display's peak it is cut off.
    pub fn hlg_encode(l: (f64, f64, f64)) -> (f64, f64, f64) {
        let nits = (l.0.max(0.0) * REFERENCE_WHITE_NITS, l.1.max(0.0) * REFERENCE_WHITE_NITS, l.2.max(0.0) * REFERENCE_WHITE_NITS);
        let yd = luma(nits);
        if yd <= 0.0 || yd.is_nan() { return (0.0, 0.0, 0.0); }
        let ys = (yd / HLG_DISPLAY_PEAK_NITS).powf(1.0 / HLG_GAMMA);
        let k = HLG_DISPLAY_PEAK_NITS * ys.powf(HLG_GAMMA - 1.0);
        let one = |x: f64| hlg_oetf((x / k).min(1.0));
        (one(nits.0), one(nits.1), one(nits.2))
    }

    /// PQ values to linear light relative to reference white.
    pub fn pq_decode(v: (f64, f64, f64)) -> (f64, f64, f64) {
        (pq_decode_value(v.0) / REFERENCE_WHITE_NITS, pq_decode_value(v.1) / REFERENCE_WHITE_NITS,
         pq_decode_value(v.2) / REFERENCE_WHITE_NITS)
    }

    /// Linear light relative to reference white to PQ values.
    pub fn pq_encode(l: (f64, f64, f64)) -> (f64, f64, f64) {
        (pq_encode_nits(l.0 * REFERENCE_WHITE_NITS), pq_encode_nits(l.1 * REFERENCE_WHITE_NITS),
         pq_encode_nits(l.2 * REFERENCE_WHITE_NITS))
    }

    /// The brightest a transfer function's pictures get, relative to reference white (HLG on its 1000-nit display).
    pub fn peak(transfer: TransferFunction) -> f64 {
        match transfer {
            TransferFunction::Sdr => 1.0,
            TransferFunction::Hlg => HLG_DISPLAY_PEAK_NITS / REFERENCE_WHITE_NITS,
            TransferFunction::Pq => 10_000.0 / REFERENCE_WHITE_NITS,
        }
    }

    /// Grading in an HDR project (looks, curves and wheels are made for SDR): the part of a value up to reference
    /// white is graded, what is above it is added back unchanged. `grade` works on 0…1.
    pub fn grade_keeping_highlights(x: f64, grade: impl Fn(f64) -> f64) -> f64 {
        let base = x.clamp(0.0, 1.0);
        grade(base) + (x - 1.0).max(0.0)
    }
}
