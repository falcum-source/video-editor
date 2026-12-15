//! The same checks as Core/Tests/EditorCoreTests/ExportSettingsTests.swift, and the export parts of
//! ExportExtrasTests.swift and HDRTests.swift.

use editor_core::export_settings::*;
use editor_core::*;
use serde_json::json;

fn s(seconds: f64) -> Time { Time::seconds(seconds) }
const SDR: ProjectDynamicRange = ProjectDynamicRange::Sdr;

fn size(r: ExportResolution, w: i64, h: i64) -> [i64; 2] {
    let (a, b) = r.size(w, h);
    [a, b]
}

/// makeProject() of EditTests.swift: a 10-second video with sound, a song, a photo.
fn make_project() -> (Project, Id, Id) {
    let mut p = Project::new("Test");
    let video: MediaItem = serde_json::from_value(json!({"id": Id::new(), "name": "clip", "kind": "video",
        "fileName": "clip.mov", "duration": s(10.0), "width": 1920, "height": 1080,
        "frameRate": {"numerator": 30, "denominator": 1}, "hasAudio": true})).unwrap();
    let id = video.id;
    p.media = vec![video];
    let v1 = p.tracks[0].id;
    (p, id, v1)
}

fn append(p: &mut Project, media: Id, track: Id) -> Clip {
    let end = p.track(track).unwrap().end();
    p.insert(media, track, end, PlaceMode::NearestFree, true).unwrap()
}

fn settings(w: i64, h: i64, rate: FrameRate) -> ProjectSettings {
    ProjectSettings { width: w, height: h, frame_rate: rate, ..ProjectSettings::default() }
}

#[test]
fn named_sizes_keep_the_shape() {
    use ExportResolution::*;
    assert_eq!(size(Uhd4K, 1920, 1080), [3840, 2160]);
    assert_eq!(size(FullHd1080, 3840, 2160), [1920, 1080]);
    assert_eq!(size(Hd720, 1920, 1080), [1280, 720]);
    assert_eq!(size(Qhd1440, 1920, 1080), [2560, 1440]);
    // Vertical projects turn the box.
    assert_eq!(size(FullHd1080, 1080, 1920), [1080, 1920]);
    assert_eq!(size(Uhd4K, 720, 1280), [2160, 3840]);
    // Square: the short side of the box.
    assert_eq!(size(FullHd1080, 2000, 2000), [1080, 1080]);
    // Wider than 16:9: limited by the width.
    assert_eq!(size(FullHd1080, 1920, 804), [1920, 804]);
    // 4:3: limited by the height.
    assert_eq!(size(FullHd1080, 640, 480), [1440, 1080]);
    assert_eq!(size(Project, 1280, 720), [1280, 720]);
}

#[test]
fn sizes_are_even_and_in_range() {
    use ExportResolution::*;
    let odd = size(Hd720, 1919, 1081);
    assert_eq!(odd[0] % 2, 0);
    assert_eq!(odd[1] % 2, 0);
    assert_eq!(size(Project, 1921, 1079), [1922, 1080]);
    assert_eq!(size(Custom { width: 1, height: 1 }, 100, 100), [16, 16]);
    assert_eq!(size(Custom { width: 20000, height: 9000 }, 100, 100), [8192, 8192]);
    // Zero or bad project sizes don't crash.
    assert_eq!(size(FullHd1080, 0, 0), [1080, 1080]);
}

#[test]
fn custom_sizes() {
    use ExportResolution::Custom;
    assert_eq!(size(Custom { width: 1080, height: 1920 }, 1920, 1080), [1080, 1920]);
    // One side 0: the project's shape.
    assert_eq!(size(Custom { width: 1000, height: 0 }, 1920, 1080), [1000, 562]);
    assert_eq!(size(Custom { width: 0, height: 1280 }, 1080, 1920), [720, 1280]);
    assert_eq!(size(Custom { width: 0, height: 0 }, 1920, 1080), [1920, 1080]);
}

#[test]
fn frame_rates() {
    assert_eq!(ExportFrameRate::Project.rate(FrameRate::NTSC30), FrameRate::NTSC30);
    assert_eq!(ExportFrameRate::Fps60.rate(FrameRate::NTSC30), FrameRate::FPS60);
    assert_eq!(ExportFrameRate::Fps25.rate(FrameRate::FPS24), FrameRate::FPS25);
    assert_eq!(ExportFrameRate::ALL.len(), 6);
}

fn bits(codec: ExportCodec, bitrate: ExportBitrate, w: i64, h: i64, fps: f64) -> i64 {
    ExportSettings::video_bits_per_second(codec, bitrate, w, h, fps, false)
}

#[test]
fn auto_bitrate() {
    use ExportBitrate::Auto;
    use ExportQuality::*;
    let hd = bits(ExportCodec::H264, Auto(High), 1920, 1080, 60.0);
    assert_eq!(hd, (1920.0 * 1080.0 * 60.0 * 0.1) as i64);
    // Close to YouTube's 12 Mbit/s for 1080p60.
    assert!((11_000_000..=14_000_000).contains(&hd));
    assert!(bits(ExportCodec::Hevc, Auto(High), 1920, 1080, 60.0) < hd);
    assert!(bits(ExportCodec::H264, Auto(Low), 1920, 1080, 60.0) < hd);
    assert!(bits(ExportCodec::H264, Auto(Best), 1920, 1080, 60.0) > hd);
    // Twice the pixels per second, twice the bits.
    let hd30 = bits(ExportCodec::H264, Auto(High), 1920, 1080, 30.0);
    assert!((hd as f64 / hd30 as f64 - 2.0).abs() < 0.001);
    // Tiny pictures still get a usable minimum.
    assert_eq!(bits(ExportCodec::Hevc, Auto(Low), 16, 16, 24.0), 1_000_000);
}

#[test]
fn custom_bitrate_is_clamped() {
    let b = |mbps: f64| bits(ExportCodec::H264, ExportBitrate::Custom { mbps }, 1920, 1080, 30.0);
    assert_eq!(b(20.0), 20_000_000);
    assert_eq!(b(0.0), 500_000);
    assert_eq!(b(10_000.0), 500_000_000);
    assert_eq!(b(f64::NAN), 10_000_000);
}

#[test]
fn pro_res_ignores_the_bitrate_choice() {
    let a = bits(ExportCodec::ProRes422HQ, ExportBitrate::Custom { mbps: 5.0 }, 1920, 1080, 30000.0 / 1001.0);
    assert_eq!(a, 220_000_000);
    let b = bits(ExportCodec::ProRes422, ExportBitrate::Auto(ExportQuality::Low), 3840, 2160, 30000.0 / 1001.0);
    assert_eq!(b, 147_000_000 * 4);
}

#[test]
fn resolved_settings() {
    let (mut p, video, v1) = make_project();
    p.settings = settings(1920, 1080, FrameRate::FPS30);
    append(&mut p, video, v1);
    let r = ExportPreset::youtube_1080p60().settings.resolved(&p, SDR).unwrap();
    assert_eq!((r.width, r.height), (1920, 1080));
    assert_eq!(r.frame_rate, FrameRate::FPS60);
    assert_eq!(r.keyframe_interval_frames, Some(30));
    assert_eq!(r.keyframe_interval_seconds, Some(0.5));
    assert_eq!(r.range, TimeRange::new(Time::ZERO, s(10.0)));
    assert_eq!(r.file_type, ExportFileType::Mp4);
    assert_eq!(r.file_extension(), "mp4");
    assert_eq!(r.audio, ExportAudio::Aac(AacBitrate::Kbps256));

    let master = ExportPreset::pro_res_master().settings.resolved(&p, SDR).unwrap();
    assert_eq!(master.file_type, ExportFileType::Mov);
    assert_eq!(master.keyframe_interval_frames, None);
    assert_eq!(master.frame_rate, FrameRate::FPS30);

    let zero = ExportSettings { keyframe_interval: 0.0, ..ExportSettings::default() };
    assert_eq!(zero.resolved(&p, SDR).unwrap().keyframe_interval_frames, None);
}

#[test]
fn file_type_follows_the_codec() {
    let mut s = ExportSettings { codec: ExportCodec::ProRes422, file_type: ExportFileType::Mp4, ..ExportSettings::default() };
    assert_eq!(s.effective_file_type(), ExportFileType::Mov);
    s.codec = ExportCodec::HevcAlpha;
    assert_eq!(s.effective_file_type(), ExportFileType::Mov);
    s.codec = ExportCodec::Hevc;
    assert_eq!(s.effective_file_type(), ExportFileType::Mp4);
    s.audio = ExportAudio::Pcm;
    assert_eq!(s.effective_file_type(), ExportFileType::Mov);
    s.audio = ExportAudio::None;
    s.file_type = ExportFileType::Mov;
    assert_eq!(s.effective_file_type(), ExportFileType::Mov);
}

#[test]
fn h264_too_large_is_refused() {
    let (mut p, video, v1) = make_project();
    append(&mut p, video, v1);
    let s = ExportSettings { codec: ExportCodec::H264, resolution: ExportResolution::Custom { width: 7680, height: 4320 },
        ..ExportSettings::default() };
    let error = s.resolved(&p, SDR).unwrap_err();
    assert_eq!(error, ExportSettingsError::TooLarge { codec: ExportCodec::H264, width: 7680, height: 4320 });
    assert!(!error.message().is_empty());
    let hevc = ExportSettings { codec: ExportCodec::Hevc, ..s };
    assert!(hevc.resolved(&p, SDR).is_ok());
    // Vertical 4K fits H.264 either way round.
    let tall = ExportSettings { codec: ExportCodec::H264, resolution: ExportResolution::Custom { width: 2160, height: 3840 },
        ..ExportSettings::default() };
    assert!(tall.resolved(&p, SDR).is_ok());
}

#[test]
fn ranges() {
    let (mut p, video, v1) = make_project();
    p.settings = settings(1920, 1080, FrameRate::FPS30);
    let first = append(&mut p, video, v1);
    let second = append(&mut p, video, v1);
    assert_eq!(ExportRange::Whole.resolve(&p), Some(TimeRange::new(Time::ZERO, s(20.0))));
    assert_eq!(ExportRange::Clip(second.id).resolve(&p), Some(second.range()));
    assert_eq!(ExportRange::Clip(first.id).resolve(&p), Some(TimeRange::new(Time::ZERO, s(10.0))));
    assert_eq!(ExportRange::Clip(Id::new()).resolve(&p), None);
    // Snapped out to whole frames and kept inside the timeline.
    let r = ExportRange::Range(TimeRange::new(s(1.01), s(25.0) - s(1.01))).resolve(&p).unwrap();
    assert_eq!(r.start, Time(FrameRate::FPS30.frame().0 * 30));
    assert_eq!(r.end(), s(20.0));
    assert_eq!(ExportRange::Range(TimeRange::new(s(21.0), s(2.0))).resolve(&p), None);
    assert_eq!(ExportRange::Range(TimeRange::new(s(3.0), Time::ZERO)).resolve(&p), None);
    assert_eq!(ExportRange::Range(TimeRange::new(s(-5.0), s(1.0))).resolve(&p), None);
    let empty = Project::new("Empty");
    assert_eq!(ExportRange::Whole.resolve(&empty), None);
    assert_eq!(ExportSettings::default().resolved(&empty, SDR).unwrap_err(), ExportSettingsError::EmptyRange);
    assert!(AudioExportSettings::default().resolved_range(&empty).is_err());
}

#[test]
fn ntsc_range() {
    let (mut p, video, v1) = make_project();
    p.settings = settings(1920, 1080, FrameRate::NTSC30);
    append(&mut p, video, v1);
    let r = ExportRange::Range(TimeRange::new(s(2.0), s(2.0))).resolve(&p).unwrap();
    assert_eq!(r.start, FrameRate::NTSC30.floor(s(2.0)));
    assert_eq!(r.end(), FrameRate::NTSC30.ceil(s(4.0)));
    assert_eq!(ExportFrameRate::Project.rate(p.settings.frame_rate), FrameRate::NTSC30);
}

#[test]
fn estimated_file_size() {
    let settings_ = ExportSettings { codec: ExportCodec::H264, resolution: ExportResolution::FullHd1080,
        frame_rate: ExportFrameRate::Fps30, bitrate: ExportBitrate::Custom { mbps: 8.0 },
        audio: ExportAudio::Aac(AacBitrate::Kbps128), ..ExportSettings::default() };
    let project = settings(3840, 2160, FrameRate::FPS60);
    // (8 Mbit/s + 128 kbit/s) × 60 s / 8 ≈ 61 MB, plus 1%.
    let bytes = settings_.estimated_file_size(s(60.0), &project, SDR);
    assert_eq!(bytes, (8_128_000.0 * 60.0 / 8.0 * 1.01_f64).round() as i64);
    assert_eq!(settings_.estimated_file_size(Time::ZERO, &project, SDR), 0);
    assert_eq!(settings_.estimated_file_size(s(-3.0), &project, SDR), 0);

    let (mut p, video, v1) = make_project();
    p.settings = project;
    append(&mut p, video, v1);
    let resolved = settings_.resolved(&p, SDR).unwrap();
    assert_eq!(resolved.estimated_file_size(), settings_.estimated_file_size(s(10.0), &project, SDR));
    assert_eq!(resolved.estimated_file_size_for(s(60.0)), bytes);

    let silent = ExportSettings { audio: ExportAudio::None, ..settings_ };
    assert!(silent.estimated_file_size(s(60.0), &project, SDR) < bytes);
}

#[test]
fn presets() {
    let all = ExportPreset::all();
    assert_eq!(all.len(), 6);
    assert_eq!(all.iter().map(|p| p.id).collect::<std::collections::HashSet<_>>().len(), 6);
    assert_eq!(all.iter().map(|p| p.title).collect::<Vec<_>>(), ["YouTube 4K60", "YouTube 1080p60",
        "TikTok / Reels / Shorts 1080×1920", "Instagram square", "ProRes master", "Small file"]);
    let (mut p, video, v1) = make_project();
    p.settings = settings(1920, 1080, FrameRate::FPS30);
    append(&mut p, video, v1);
    let sizes: Vec<[i64; 2]> = all.iter().map(|x| { let r = x.settings.resolved(&p, SDR).unwrap(); [r.width, r.height] }).collect();
    assert_eq!(sizes, [[3840, 2160], [1920, 1080], [1080, 1920], [1080, 1080], [1920, 1080], [1280, 720]]);
    let small = ExportPreset::small_file().settings.resolved(&p, SDR).unwrap();
    let big = ExportPreset::youtube_4k60().settings.resolved(&p, SDR).unwrap();
    assert!(small.estimated_file_size() < big.estimated_file_size());
}

#[test]
fn audio_only() {
    let wav = AudioExportSettings { format: AudioExportFormat::Wav, ..AudioExportSettings::default() };
    assert_eq!(wav.format.file_extension(), "wav");
    // 48 kHz × 2 channels × 3 bytes = 288 000 bytes a second.
    assert_eq!(wav.estimated_file_size(s(10.0)), (2_880_000.0 * 1.01_f64).round() as i64);
    let m4a = AudioExportSettings { format: AudioExportFormat::M4a(AacBitrate::Kbps320), ..AudioExportSettings::default() };
    assert_eq!(m4a.format.file_extension(), "m4a");
    assert_eq!(m4a.estimated_file_size(s(8.0)), (320_000.0 * 8.0 / 8.0 * 1.01_f64).round() as i64);
    assert_eq!(AacBitrate::ALL.map(|r| r.kbps()), [128, 192, 256, 320]);
}

fn round<T: serde::Serialize + serde::de::DeserializeOwned>(v: &T) -> T {
    serde_json::from_str(&serde_json::to_string(v).unwrap()).unwrap()
}

#[test]
fn settings_save_and_load() {
    for preset in ExportPreset::all() {
        let mut settings = preset.settings;
        settings.range = ExportRange::Range(TimeRange::new(s(1.0), s(2.0)));
        assert_eq!(round(&settings), settings);
    }
    let clip = ExportSettings { range: ExportRange::Clip(Id::new()), ..ExportSettings::default() };
    assert_eq!(round(&clip), clip);
    let audio = AudioExportSettings { format: AudioExportFormat::Wav, range: ExportRange::Whole, loudness_target: None };
    assert_eq!(round(&audio), audio);
}

#[test]
fn old_export_settings_decode() {
    let old = ExportSettings { codec: ExportCodec::Hevc, ..ExportSettings::default() };
    let mut json = serde_json::to_value(old).unwrap();
    for key in ["includeCaptions", "embedSubtitles", "subtitleTrackID", "embedChapters", "loudnessTarget"] {
        json.as_object_mut().unwrap().remove(key);
    }
    let decoded: ExportSettings = serde_json::from_value(json).unwrap();
    assert_eq!(decoded, old);
    assert!(decoded.include_captions);
    assert!(!decoded.embed_subtitles);
    // New fields round-trip.
    let new = ExportSettings { include_captions: false, embed_subtitles: true, subtitle_track_id: Some(Id::new()),
        embed_chapters: true, loudness_target: Some(LoudnessTarget::Custom(-20.0)), ..ExportSettings::default() };
    assert_eq!(round(&new), new);
}

#[test]
fn reads_the_ipads_settings() {
    // As Swift's JSONEncoder writes ExportSettings (enums with values as {"case": {"_0": …}}).
    let id = Id::new();
    let text = json!({"codec": "proRes422HQ", "resolution": {"custom": {"width": 1080, "height": 1920}},
        "frameRate": "fps25", "bitrate": {"auto": {"_0": "best"}}, "keyframeInterval": 0.5, "audio": {"aac": {"_0": 192}},
        "range": {"clip": {"_0": id}}, "fileType": "mov", "loudnessTarget": {"podcast": {}}, "includeCaptions": false,
        "embedSubtitles": true, "embedChapters": false, "dynamicRange": "hlg"});
    let s: ExportSettings = serde_json::from_value(text.clone()).unwrap();
    assert_eq!(s.codec, ExportCodec::ProRes422HQ);
    assert_eq!(s.resolution, ExportResolution::Custom { width: 1080, height: 1920 });
    assert_eq!(s.bitrate, ExportBitrate::Auto(ExportQuality::Best));
    assert_eq!(s.audio, ExportAudio::Aac(AacBitrate::Kbps192));
    assert_eq!(s.range, ExportRange::Clip(id));
    assert_eq!(s.loudness_target, Some(LoudnessTarget::Podcast));
    assert_eq!(s.dynamic_range, ExportDynamicRange::Hlg);
    assert_eq!(serde_json::to_value(s).unwrap(), text);
    let named: ExportResolution = serde_json::from_value(json!({"fullHD1080": {}})).unwrap();
    assert_eq!(named, ExportResolution::FullHd1080);
    assert_eq!(serde_json::to_value(ExportBitrate::Custom { mbps: 12.5 }).unwrap(), json!({"custom": {"mbps": 12.5}}));
    assert_eq!(serde_json::to_value(ExportAudio::None).unwrap(), json!({"none": {}}));
}

// MARK: HDR (HDRTests.swift)

#[test]
fn export_dynamic_range() {
    let (mut p, video, v1) = make_project();
    append(&mut p, video, v1);
    // An SDR project: SDR, whatever the codec.
    let hevc_settings = ExportSettings { codec: ExportCodec::Hevc, ..ExportSettings::default() };
    assert_eq!(hevc_settings.resolved(&p, SDR).unwrap().dynamic_range, SDR);

    let hlg = ProjectDynamicRange::Hlg;
    let hevc = hevc_settings.resolved(&p, hlg).unwrap();
    assert_eq!(hevc.dynamic_range, hlg);
    let pro_res = ExportSettings { codec: ExportCodec::ProRes422HQ, ..ExportSettings::default() };
    assert_eq!(pro_res.resolved(&p, hlg).unwrap().dynamic_range, hlg);
    // H.264 as the project: SDR (the presets keep working).
    assert_eq!(ExportSettings::default().resolved(&p, hlg).unwrap().dynamic_range, SDR);
    // H.264 asked for HDR by name: refused, with a reason.
    let named = ExportSettings { dynamic_range: ExportDynamicRange::Pq, ..ExportSettings::default() };
    let error = named.resolved(&p, hlg).unwrap_err();
    assert_eq!(error, ExportSettingsError::HdrNeedsCodec(ExportCodec::H264));
    assert!(!error.message().is_empty());
    // SDR out of an HDR project, and PQ out of an HLG one.
    let sdr = ExportSettings { dynamic_range: ExportDynamicRange::Sdr, ..hevc_settings };
    assert_eq!(sdr.resolved(&p, hlg).unwrap().dynamic_range, SDR);
    let pq = ExportSettings { dynamic_range: ExportDynamicRange::Pq, ..hevc_settings };
    assert_eq!(pq.resolved(&p, hlg).unwrap().dynamic_range, ProjectDynamicRange::Pq);
    // An HDR export gets a quarter more bits; the estimate follows.
    let sdr_bits = sdr.resolved(&p, hlg).unwrap().video_bits_per_second;
    assert!((hevc.video_bits_per_second as f64 - sdr_bits as f64 * ExportSettings::HDR_BITRATE_FACTOR).abs() <= 2.0);
    assert!(hevc_settings.estimated_file_size(s(10.0), &p.settings, hlg) > sdr.estimated_file_size(s(10.0), &p.settings, hlg));
    // A chosen bitrate is kept as it is.
    let fixed = ExportSettings { bitrate: ExportBitrate::Custom { mbps: 20.0 }, ..hevc_settings };
    assert_eq!(fixed.resolved(&p, hlg).unwrap().video_bits_per_second, 20_000_000);
}

#[test]
fn export_settings_decode_without_dynamic_range() {
    let settings: ExportSettings = serde_json::from_str(r#"{"codec":"hevc","fileType":"mov"}"#).unwrap();
    assert_eq!(settings.dynamic_range, ExportDynamicRange::Project);
    let hlg = ExportSettings { dynamic_range: ExportDynamicRange::Hlg, ..ExportSettings::default() };
    assert_eq!(round(&hlg).dynamic_range, ExportDynamicRange::Hlg);
}

#[test]
fn codecs_that_carry_hdr() {
    let hdr: Vec<ExportCodec> = ExportCodec::ALL.into_iter().filter(|c| c.supports_hdr()).collect();
    assert_eq!(hdr, [ExportCodec::Hevc, ExportCodec::ProRes422, ExportCodec::ProRes422HQ]);
}
