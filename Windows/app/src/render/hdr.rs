//! HDR pictures, as in Core/Sources/EditorCore/HDR.swift and the iPad's compositor: clips recorded in HDR (PQ or
//! HLG, BT.2020) are brought into the renderer's linear Rec. 709 light, where reference white (203 nits) is 1.
//! In an SDR project or export their highlights are rolled off into 0…1 (`HdrToneMapping`, the clip's own choice
//! or Natural); in an HDR one they are kept above 1. An HDR export turns that light back into PQ or HLG BT.2020
//! (`encode`).
//!
//! An HDR file's values arrive as they are stored (PQ or HLG code values, not Rec. 709): `HdrSource::apply` undoes
//! the renderer's Rec. 709 reading and reads them as what they are. The export decodes such files in 10 bits
//! (P010, export/p010.rs); the preview's 8 bits can show a little banding in smooth skies. A PQ export carries
//! HDR10's static metadata (export/windows_writer.rs `HDR10_LEVELS`).

use super::color::{to_display, to_linear};
use super::image::Image;
use editor_core::hdr::{self, hdr_math, ColorPrimariesKind, HdrToneMapping, ProjectDynamicRange, TransferFunction};
use editor_core::{Clip, Project};

type Matrix = [[f32; 3]; 3];

/// BT.2020 to Rec. 709 primaries (linear light, D65).
const BT2020_TO_709: Matrix = [[1.6605, -0.5876, -0.0728], [-0.1246, 1.1329, -0.0083], [-0.0182, -0.1006, 1.1187]];
/// Display P3 to Rec. 709 primaries.
const P3_TO_709: Matrix = [[1.2249, -0.2247, 0.0], [-0.0420, 1.0419, 0.0], [-0.0197, -0.0786, 1.0979]];
/// Rec. 709 to BT.2020 primaries.
const BT709_TO_2020: Matrix = [[0.6274, 0.3293, 0.0433], [0.0691, 0.9195, 0.0114], [0.0164, 0.0880, 0.8956]];
const IDENTITY: Matrix = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]];

fn mul(m: &Matrix, c: [f32; 3]) -> [f32; 3] {
    std::array::from_fn(|i| m[i][0] * c[0] + m[i][1] * c[1] + m[i][2] * c[2])
}

/// The project's dynamic range (its settings' `dynamic_range`), which the preview draws in; an export chooses its
/// own (`ColourTags`).
pub fn project_range(project: &Project) -> ProjectDynamicRange { project.settings.dynamic_range }

/// What the preview draws in: the window is SDR, so HDR clips are tone-mapped for it whatever the project's range
/// (an HDR project's highlights are kept for its HDR exports).
pub fn screen_range(_project: &Project) -> ProjectDynamicRange { ProjectDynamicRange::Sdr }

/// How one HDR clip's picture is read into the renderer's light.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct HdrSource {
    pub transfer: TransferFunction,
    /// Into Rec. 709 primaries (also read by the GPU renderer, gpu/layer.rs `hdr`).
    pub(crate) to_709: Matrix,
    /// Into 0…1 for an SDR output; None for an HDR one (highlights kept above 1).
    pub mapping: Option<HdrToneMapping>,
}

impl HdrSource {
    /// For a clip whose media was read as HDR (`hdr::media_color`); None for everything else.
    pub fn for_clip(project: &Project, clip: &Clip, output: ProjectDynamicRange) -> Option<HdrSource> {
        let color = hdr::media_color(project.media_item(clip.media_id)?)?;
        if !color.is_hdr() { return None; }
        let mapping = (!output.is_hdr()).then(|| hdr::clip_tone_mapping(clip).unwrap_or(HdrToneMapping::Automatic).drawn());
        Some(HdrSource::new(color.transfer, color.primaries, mapping))
    }

    pub fn new(transfer: TransferFunction, primaries: ColorPrimariesKind, mapping: Option<HdrToneMapping>) -> HdrSource {
        let to_709 = match primaries {
            ColorPrimariesKind::Rec2020 => BT2020_TO_709,
            ColorPrimariesKind::P3 => P3_TO_709,
            ColorPrimariesKind::Rec709 => IDENTITY,
        };
        HdrSource { transfer, to_709, mapping }
    }

    /// One stored colour (0…1 code values of the file's transfer function) to linear Rec. 709 light, reference
    /// white 1: tone-mapped into 0…1 for SDR.
    pub fn convert(&self, code: [f32; 3]) -> [f32; 3] {
        let c = (code[0] as f64, code[1] as f64, code[2] as f64);
        let l = match self.transfer {
            TransferFunction::Pq => hdr_math::pq_decode(c),
            TransferFunction::Hlg => hdr_math::hlg_decode(c),
            TransferFunction::Sdr => (to_linear(code[0]) as f64, to_linear(code[1]) as f64, to_linear(code[2]) as f64),
        };
        let rgb = mul(&self.to_709, [l.0 as f32, l.1 as f32, l.2 as f32]).map(|v| v.max(0.0));
        match self.mapping {
            Some(m) => {
                let (r, g, b) = m.map((rgb[0] as f64, rgb[1] as f64, rgb[2] as f64));
                [r as f32, g as f32, b as f32]
            }
            None => rgb,
        }
    }

    /// A picture read as Rec. 709 (`Image::from_rgba` and the like) read again as what it is.
    pub fn apply(&self, img: &mut Image) {
        img.map_colour(|rgb| self.convert(rgb.map(|l| to_display(l).clamp(0.0, 1.0))));
    }
}

/// Linear Rec. 709 light (reference white 1, brighter above) as an HDR file stores it: BT.2020 PQ or HLG code
/// values, 0…1. For an SDR range, Rec. 709's curve.
pub fn encode(rgb: [f32; 3], range: ProjectDynamicRange) -> [f32; 3] {
    let wide = mul(&BT709_TO_2020, rgb.map(|v| if v.is_finite() { v.max(0.0) } else { 0.0 }));
    let l = (wide[0] as f64, wide[1] as f64, wide[2] as f64);
    let e = match range {
        ProjectDynamicRange::Pq => hdr_math::pq_encode(l),
        ProjectDynamicRange::Hlg => hdr_math::hlg_encode(l),
        ProjectDynamicRange::Sdr => return rgb.map(|v| to_display(v.clamp(0.0, 1.0))),
    };
    [e.0 as f32, e.1 as f32, e.2 as f32]
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::hdr::{set_media_color, MediaColorInfo};
    use editor_core::{Id, MediaItem, MediaKind, Time};

    fn close(a: [f32; 3], b: [f32; 3], e: f32) -> bool { a.iter().zip(&b).all(|(x, y)| (x - y).abs() <= e) }

    #[test]
    fn reference_white_is_one_and_highlights_roll_off_in_sdr() {
        let white_pq = hdr_math::pq_encode_nits(203.0) as f32;
        let keep = HdrSource::new(TransferFunction::Pq, ColorPrimariesKind::Rec2020, None);
        assert!(close(keep.convert([white_pq; 3]), [1.0; 3], 2e-3));
        // 1000 nits stays bright in HDR, comes under 1 in SDR, and the darks are untouched.
        let bright = hdr_math::pq_encode_nits(1000.0) as f32;
        assert!(keep.convert([bright; 3])[0] > 4.0);
        let sdr = HdrSource::new(TransferFunction::Pq, ColorPrimariesKind::Rec2020, Some(HdrToneMapping::Natural));
        let mapped = sdr.convert([bright; 3]);
        assert!(mapped.iter().all(|&v| v <= 1.0 && v > 0.9), "{mapped:?}");
        let dark = hdr_math::pq_encode_nits(20.0) as f32;
        assert!(close(sdr.convert([dark; 3]), keep.convert([dark; 3]), 1e-6));
        // HLG's reference white is three quarters of its signal.
        let hlg = HdrSource::new(TransferFunction::Hlg, ColorPrimariesKind::Rec2020, None);
        assert!((hlg.convert([0.75; 3])[1] - 1.0).abs() < 0.03, "{:?}", hlg.convert([0.75; 3]));
    }

    #[test]
    fn encoding_undoes_decoding() {
        for (range, transfer) in [(ProjectDynamicRange::Pq, TransferFunction::Pq), (ProjectDynamicRange::Hlg, TransferFunction::Hlg)] {
            let read = HdrSource::new(transfer, ColorPrimariesKind::Rec2020, None);
            for rgb in [[0.2, 0.5, 0.9], [1.0, 1.0, 1.0], [3.0, 2.0, 0.5]] {
                let back = read.convert(encode(rgb, range));
                assert!(close(back, rgb, 0.01 * rgb[0].max(1.0)), "{range:?} {rgb:?} → {back:?}");
            }
        }
        assert!(close(encode([1.0, 0.0, 0.5], ProjectDynamicRange::Sdr), [1.0, 0.0, to_display(0.5)], 1e-6));
    }

    #[test]
    fn only_hdr_media_gets_a_source() {
        let mut p = Project::new("T");
        let mut item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mov".into(),
            duration: Time::seconds(5.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        let clip = Clip::new(item.id, Time::ZERO, Time::seconds(5.0));
        p.media.push(item.clone());
        assert_eq!(HdrSource::for_clip(&p, &clip, ProjectDynamicRange::Sdr), None);
        set_media_color(&mut item, Some(MediaColorInfo::detect(Some("ITU_R_2100_HLG"), Some("ITU_R_2020"), false, Some(10))));
        p.media[0] = item;
        let sdr = HdrSource::for_clip(&p, &clip, ProjectDynamicRange::Sdr).unwrap();
        assert_eq!(sdr.transfer, TransferFunction::Hlg);
        assert_eq!(sdr.mapping, Some(HdrToneMapping::Natural));
        assert_eq!(HdrSource::for_clip(&p, &clip, ProjectDynamicRange::Hlg).unwrap().mapping, None);
    }
}
