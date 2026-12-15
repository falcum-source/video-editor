//! HDRTests.swift, with the same inputs and expected values (the parts this crate has: the project's dynamic range
//! isn't in its model yet, so it is passed in).

use editor_core::hdr::{hdr_math, media_color, set_media_color, ColorPipeline, ColorPrimariesKind, HdrToneMapping,
                       MediaColorInfo, ProjectDynamicRange, TransferFunction};
use editor_core::render_cache::{self, RenderCacheSettings};
use editor_core::{EditError, FrameRate, Id, MediaItem, MediaKind, PlaceMode, Project, Time, TrackKind};

fn s(x: f64) -> Time { Time::seconds(x) }

fn video(name: &str, color: Option<MediaColorInfo>, rate: FrameRate) -> MediaItem {
    let mut item = MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Video, file_name: format!("{name}.mov"),
        duration: s(10.0), width: 1920, height: 1080, frame_rate: Some(rate), has_audio: false, extra: Default::default() };
    set_media_color(&mut item, color);
    item
}

const HLG: MediaColorInfo = MediaColorInfo { transfer: TransferFunction::Hlg, primaries: ColorPrimariesKind::Rec2020,
                                             dolby_vision: true, bit_depth: Some(10) };
const PQ: MediaColorInfo = MediaColorInfo { transfer: TransferFunction::Pq, primaries: ColorPrimariesKind::Rec2020,
                                            dolby_vision: false, bit_depth: Some(10) };

fn v1(p: &Project) -> Id { p.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id }

fn put(p: &mut Project, media: Id, track: Id, at: Time) -> Id {
    p.insert(media, track, at, PlaceMode::NearestFree, true).unwrap().id
}

#[test]
fn detects_transfer_functions_and_primaries() {
    let iphone = MediaColorInfo::detect(Some("ITU_R_2100_HLG"), Some("ITU_R_2020"), true, Some(10));
    assert_eq!(iphone, HLG);
    assert!(iphone.is_hdr());
    assert_eq!(MediaColorInfo::detect(Some("SMPTE_ST_2084_PQ"), Some("ITU_R_2020"), false, None).transfer, TransferFunction::Pq);
    let sdr = MediaColorInfo::detect(Some("ITU_R_709_2"), Some("ITU_R_709_2"), false, None);
    assert_eq!(sdr, MediaColorInfo::SDR);
    assert!(!sdr.is_hdr());
    assert_eq!(MediaColorInfo::detect(None, Some("P3_D65"), false, None).primaries, ColorPrimariesKind::P3);
    assert_eq!(MediaColorInfo::detect(None, None, false, None), MediaColorInfo::SDR);
    assert_eq!(MediaColorInfo::detect(Some("ITU_R_2100_HLG"), None, false, None).primaries, ColorPrimariesKind::Rec2020);
    assert_eq!(MediaColorInfo::detect(None, None, true, None).transfer, TransferFunction::Pq);
    assert_eq!(HLG.title(), "HDR (Dolby Vision, HLG)");
    assert_eq!(PQ.title(), "HDR (PQ)");
}

#[test]
fn sdr_files_stay_as_they_were_and_hdr_fields_round_trip() {
    let mut p = Project::new("Old");
    p.media = vec![video("a", None, FrameRate::FPS30)];
    let text = p.encode();
    assert!(!text.contains("toneMapping"));
    assert!(!text.contains("\"color\":{\"dolby"));
    let back = Project::decode(&text).unwrap();
    assert_eq!(media_color(&back.media[0]), None);
    assert_eq!(back, p);

    let mut p = Project::new("HDR");
    p.media = vec![video("a", Some(HLG), FrameRate::FPS30)];
    let (m, t) = (p.media[0].id, v1(&p));
    let clip = put(&mut p, m, t, Time::ZERO);
    p.set_tone_mapping(Some(HdrToneMapping::Highlights), clip).unwrap();
    let back = Project::decode(&p.encode()).unwrap();
    assert_eq!(back, p);
    assert_eq!(media_color(&back.media[0]), Some(HLG));
    assert_eq!(editor_core::hdr::clip_tone_mapping(back.clip(clip).unwrap()), Some(HdrToneMapping::Highlights));
    // The same text the iPad writes for the colour.
    assert!(back.encode().contains(r#""color":{"bitDepth":10,"dolbyVision":true,"primaries":"rec2020","transfer":"hlg"}"#));
}

#[test]
fn first_hdr_video_suggests_hdr() {
    let sdr_range = ProjectDynamicRange::Sdr;
    let mut p = Project::new("Suggest");
    assert_eq!(p.suggested_dynamic_range(sdr_range, false), None);
    let item = video("iphone", Some(HLG), FrameRate::NTSC60);
    p.media = vec![item.clone()];
    // Only once it is on the timeline.
    assert_eq!(p.suggested_dynamic_range(sdr_range, false), None);
    p.match_first_video(&item);
    let t = v1(&p);
    put(&mut p, item.id, t, Time::ZERO);
    assert_eq!(p.suggested_dynamic_range(sdr_range, false), Some(ProjectDynamicRange::Hlg));
    // Picked (HDR or SDR): nothing more to suggest.
    assert_eq!(p.suggested_dynamic_range(ProjectDynamicRange::Hlg, true), None);
    assert_eq!(p.suggested_dynamic_range(sdr_range, true), None);
}

#[test]
fn suggestion_follows_the_first_video_only() {
    let mut p = Project::new("Mixed");
    let (sdr, hdr, old) = (video("sdr", Some(MediaColorInfo::SDR), FrameRate::FPS30), video("hdr", Some(PQ), FrameRate::FPS30),
                           video("old", None, FrameRate::FPS30));
    p.media = vec![sdr.clone(), hdr.clone(), old.clone()];
    let t = v1(&p);
    put(&mut p, sdr.id, t, Time::ZERO);
    put(&mut p, hdr.id, t, s(10.0));
    assert_eq!(p.suggested_dynamic_range(ProjectDynamicRange::Sdr, false), None, "the first video is SDR");
    assert_eq!(p.first_video_item().map(|i| i.id), Some(sdr.id));

    let mut q = Project::new("PQ first");
    q.media = vec![hdr.clone(), old.clone()];
    let t = v1(&q);
    put(&mut q, old.id, t, s(5.0));
    assert_eq!(q.suggested_dynamic_range(ProjectDynamicRange::Sdr, false), None, "a video never read counts as SDR");
    let v2 = q.add_track(TrackKind::Video);
    put(&mut q, hdr.id, v2, Time::ZERO);
    assert_eq!(q.first_video_item().map(|i| i.id), Some(hdr.id));
    assert_eq!(q.suggested_dynamic_range(ProjectDynamicRange::Sdr, false), Some(ProjectDynamicRange::Pq));
}

#[test]
fn color_pipeline() {
    let sdr_range = ProjectDynamicRange::Sdr;
    let mut p = Project::new("Pipe");
    assert_eq!(p.color_pipeline(sdr_range), ColorPipeline::Sdr);
    let (sdr, hdr) = (video("sdr", Some(MediaColorInfo::SDR), FrameRate::FPS30), video("hdr", Some(HLG), FrameRate::FPS30));
    p.media = vec![sdr.clone(), hdr.clone()];
    let t = v1(&p);
    put(&mut p, sdr.id, t, Time::ZERO);
    assert_eq!(p.color_pipeline(sdr_range), ColorPipeline::Sdr);
    assert!(!p.has_hdr_clips());
    let clip = put(&mut p, hdr.id, t, s(10.0));
    assert!(p.has_hdr_clips());
    assert_eq!(p.color_pipeline(sdr_range), ColorPipeline::Sdr);
    p.set_tone_mapping(Some(HdrToneMapping::Automatic), clip).unwrap();
    assert_eq!(editor_core::hdr::clip_tone_mapping(p.clip(clip).unwrap()), None);
    p.set_tone_mapping(Some(HdrToneMapping::Natural), clip).unwrap();
    assert_eq!(p.color_pipeline(sdr_range), ColorPipeline::SdrToneMapped);
    // A method on an SDR clip changes nothing.
    p.set_tone_mapping(None, clip).unwrap();
    let first = p.tracks[0].clips[0].id;
    p.set_tone_mapping(Some(HdrToneMapping::Clip), first).unwrap();
    assert_eq!(p.color_pipeline(sdr_range), ColorPipeline::Sdr);

    assert_eq!(p.color_pipeline(ProjectDynamicRange::Hlg), ColorPipeline::Hdr(TransferFunction::Hlg));
    assert!(p.color_pipeline(ProjectDynamicRange::Hlg).is_hdr());
    assert_eq!(p.color_pipeline(ProjectDynamicRange::Pq), ColorPipeline::Hdr(TransferFunction::Pq));
    assert!(p.set_tone_mapping(Some(HdrToneMapping::Clip), Id::new()).is_err());
}

#[test]
fn tone_mapping_on_a_locked_track_is_refused() {
    let mut p = Project::new("Locked");
    p.media = vec![video("hdr", Some(HLG), FrameRate::FPS30)];
    let (m, t) = (p.media[0].id, v1(&p));
    let clip = put(&mut p, m, t, Time::ZERO);
    p.tracks[0].locked = true;
    assert_eq!(p.set_tone_mapping(Some(HdrToneMapping::Clip), clip), Err(EditError::TrackLocked));
}

fn close(a: f64, b: f64, accuracy: f64) { assert!((a - b).abs() <= accuracy, "{a} vs {b}"); }

#[test]
fn tone_mapping_curves() {
    for method in HdrToneMapping::ALL {
        assert_eq!(method.curve(0.0), 0.0);
        close(method.curve(0.25), 0.25, 1e-12);
        let mut last = -1.0;
        for i in 0..=400 {
            let x = i as f64 * 0.05;
            let y = method.curve(x);
            assert!(y <= 1.0, "{method:?} {x}");
            assert!(y >= last - 1e-12, "{method:?} {x}");
            last = y;
        }
        assert!(method.curve(f64::INFINITY) <= 1.0);
    }
    assert_eq!(HdrToneMapping::Clip.curve(0.9), 0.9);
    assert_eq!(HdrToneMapping::Clip.curve(3.0), 1.0);
    let white = HdrToneMapping::Natural.curve(1.0);
    close(white, 0.908, 0.001);
    assert!(HdrToneMapping::Natural.curve(hdr_math::peak(TransferFunction::Hlg)) > 0.99);
    assert!(HdrToneMapping::Natural.curve(2.0) < HdrToneMapping::Natural.curve(3.0));
    assert_eq!(HdrToneMapping::Automatic.curve(1.7), HdrToneMapping::Natural.curve(1.7));
    assert!(HdrToneMapping::Highlights.curve(1.0) < white);
    let (k, e) = (HdrToneMapping::Natural.knee(), 1e-6);
    close((HdrToneMapping::Natural.curve(k + e) - HdrToneMapping::Natural.curve(k)) / e, 1.0, 1e-4);
}

#[test]
fn tone_mapping_keeps_hue() {
    let sky = (0.6, 1.2, 3.0);
    let out = HdrToneMapping::Natural.map(sky);
    assert!(out.0.max(out.1).max(out.2) <= 1.0);
    close(out.0 / out.2, sky.0 / sky.2, 1e-12);
    close(out.1 / out.2, sky.1 / sky.2, 1e-12);
    assert_eq!(HdrToneMapping::Natural.map((0.0, 0.0, 0.0)).0, 0.0);
    close(HdrToneMapping::Natural.map((0.1, 0.5, 0.2)).1, 0.5, 1e-12);
}

#[test]
fn reference_white_lands_where_bt2408_puts_it() {
    let h = hdr_math::hlg_encode((1.0, 1.0, 1.0));
    close(h.0, 0.75, 0.001);
    close(h.1, h.0, 1e-12);
    close(hdr_math::pq_encode((1.0, 1.0, 1.0)).0, 0.5807, 0.001);
    let peak = hdr_math::peak(TransferFunction::Hlg);
    close(hdr_math::hlg_encode((peak, peak, peak)).0, 1.0, 1e-6);
    close(hdr_math::pq_encode_nits(10_000.0), 1.0, 1e-9);
    close(hdr_math::pq_encode_nits(0.0), 0.0, 1e-6);
    close(hdr_math::pq_decode_value(1.0), 10_000.0, 1e-6);
}

#[test]
fn transfer_functions_round_trip() {
    for i in 0..=20 {
        let v = i as f64 * 0.05;
        close(hdr_math::hlg_oetf(hdr_math::hlg_inverse_oetf(v)), v, 1e-9);
        close(hdr_math::pq_encode_nits(hdr_math::pq_decode_value(v)), v, 1e-6);
    }
    close(hdr_math::hlg_oetf(1.0 / 12.0), 0.5, 1e-9);
    close(hdr_math::hlg_oetf(1.0 / 12.0 + 1e-9), 0.5, 1e-6);
    for c in [(0.2, 0.5, 0.7), (0.75, 0.75, 0.75), (0.9, 0.1, 0.3), (0.05, 0.05, 0.6)] {
        let back = hdr_math::hlg_encode(hdr_math::hlg_decode(c));
        close(back.0, c.0, 1e-6);
        close(back.1, c.1, 1e-6);
        close(back.2, c.2, 1e-6);
        let pq = hdr_math::pq_encode(hdr_math::pq_decode(c));
        close(pq.0, c.0, 1e-9);
        close(pq.2, c.2, 1e-9);
    }
    close(hdr_math::hlg_decode((0.75, 0.75, 0.75)).1, 1.0, 0.002);
    assert_eq!(hdr_math::hlg_decode((0.0, 0.0, 0.0)).0, 0.0);
}

#[test]
fn grading_keeps_highlights() {
    close(hdr_math::grade_keeping_highlights(0.3, |x| 1.0 - x), 0.7, 1e-12);
    close(hdr_math::grade_keeping_highlights(2.5, |x| x * 0.9), 0.9 + 1.5, 1e-12);
    assert_eq!(hdr_math::grade_keeping_highlights(-0.2, |x| x), 0.0);
}

#[test]
fn render_cache_names_change_with_the_color_pipeline() {
    let mut p = Project::new("Cache");
    p.media = vec![video("hdr", Some(HLG), FrameRate::FPS30)];
    let (m, t) = (p.media[0].id, v1(&p));
    let clip = put(&mut p, m, t, Time::ZERO);
    let (ti, ci) = p.locate(clip).unwrap();
    p.tracks[ti].clips[ci].effects.push(editor_core::effects::new_effect("removeBackground").unwrap());
    let settings = RenderCacheSettings::new(960, 540, "hdr");
    let name = |p: &Project, range: ProjectDynamicRange| {
        let mut s = settings.clone();
        s.dynamic_range = range;
        render_cache::units(p, &s, None).first().map(|u| u.hash.clone())
    };
    let sdr = name(&p, ProjectDynamicRange::Sdr).unwrap();
    let hdr = name(&p, ProjectDynamicRange::Hlg);
    assert_ne!(hdr.as_deref(), Some(sdr.as_str()));
    let mut mapped = p.clone();
    mapped.set_tone_mapping(Some(HdrToneMapping::Clip), clip).unwrap();
    let mapped_name = name(&mapped, ProjectDynamicRange::Sdr);
    assert_ne!(mapped_name.as_deref(), Some(sdr.as_str()));
    assert_ne!(mapped_name, hdr);
}

#[test]
fn the_projects_range_is_set_and_saved_as_swift_does() {
    let mut p = Project::new("HDR");
    assert_eq!(p.settings.dynamic_range, ProjectDynamicRange::Sdr);
    assert!(!p.encode().contains("dynamicRange"));
    assert!(p.set_dynamic_range(ProjectDynamicRange::Hlg));
    assert!(!p.set_dynamic_range(ProjectDynamicRange::Hlg));
    let text = p.encode();
    assert!(text.contains("\"dynamicRange\":\"hlg\"") && text.contains("\"dynamicRangeChosen\":true"), "{text}");
    let back = Project::decode(&text).unwrap();
    assert_eq!(back.settings.dynamic_range, ProjectDynamicRange::Hlg);
    // The model's name for it is the same type.
    let _: editor_core::model::DynamicRange = ProjectDynamicRange::Pq;
}
