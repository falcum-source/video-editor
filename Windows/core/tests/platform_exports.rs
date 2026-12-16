//! ExportSizeTargetTests, PlatformPresetTests and SafeZoneTests of Core/Tests/EditorCoreTests/ExportQueueTests.swift.

use editor_core::export_settings::*;
use editor_core::export_size::*;
use editor_core::platform_presets::*;
use editor_core::safe_zones::*;
use editor_core::*;

fn s(x: f64) -> Time { Time::seconds(x) }

/// A 30 fps project of that size with a video of `seconds` on the first track.
fn project(seconds: f64, width: i64, height: i64) -> Project {
    let mut p = Project::new("Clips");
    p.settings.width = width;
    p.settings.height = height;
    p.settings.frame_rate = FrameRate::FPS30;
    let mut video = MediaItem::new("game", MediaKind::Video, "game.mov", s(seconds));
    video.width = width;
    video.height = height;
    video.frame_rate = Some(FrameRate::FPS30);
    video.has_audio = true;
    p.media = vec![video.clone()];
    let v1 = p.tracks[0].id;
    p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
    p
}
fn wide(seconds: f64) -> Project { project(seconds, 1920, 1080) }
fn resolved(settings: &ExportSettings, p: &Project) -> Result<ResolvedExport, ExportSettingsError> { settings.resolved(p, p.settings.dynamic_range) }

// MARK: Size targets

#[test]
fn discord_ten_megabytes_for_a_minute() {
    let p = wide(60.0);
    let settings = PlatformPreset::discord10().settings;
    let r = resolved(&settings, &p).unwrap();
    assert_eq!(r.audio, ExportAudio::Aac(AacBitrate::Kbps128), "a tight budget takes the sound down to 128 kbit/s");
    assert!((r.video_bits_per_second as f64 - (76e6 / 1.01 / 60.0 - 128_000.0)).abs() <= 1.0);
    assert_eq!((r.width, r.height), (1280, 720));
    assert!(r.estimated_file_size() <= 10_000_000 && r.estimated_file_size() > 9_000_000);
    assert!((settings.estimated_file_size(s(60.0), &p.settings, p.settings.dynamic_range) - r.estimated_file_size()).abs() <= 1);
}

#[test]
fn long_videos_step_the_size_down() {
    let p = wide(180.0);
    let r = resolved(&PlatformPreset::discord10().settings, &p).unwrap();
    assert_eq!((r.width, r.height), (640, 360));
    assert!(r.estimated_file_size() <= 10_000_000);
    let mut keep = PlatformPreset::discord10().settings;
    keep.size_target.as_mut().unwrap().lower_resolution_if_needed = false;
    let kept = resolved(&keep, &p).unwrap();
    assert_eq!((kept.width, kept.height), (1280, 720));
    assert_eq!(kept.video_bits_per_second, r.video_bits_per_second);
}

#[test]
fn vertical_projects_keep_their_shape_when_stepping() {
    assert_eq!(ExportSizeTarget::step_down(1080, 1920), Some((720, 1280)));
    assert_eq!(ExportSizeTarget::step_down(1920, 1080), Some((1280, 720)));
    assert_eq!(ExportSizeTarget::step_down(3840, 2160), Some((2560, 1440)));
    assert_eq!(ExportSizeTarget::step_down(1080, 1080), Some((720, 720)));
    assert_eq!(ExportSizeTarget::step_down(640, 360), None);
    assert_eq!(ExportSizeTarget::step_down(320, 180), None);
    let odd = ExportSizeTarget::step_down(1920, 804).unwrap();
    assert_eq!((odd.0 % 2, odd.1 % 2), (0, 0));
}

#[test]
fn too_small_a_target_is_refused_with_the_minimum() {
    let p = wide(600.0);
    match resolved(&PlatformPreset::discord10().settings, &p) {
        Err(e @ ExportSettingsError::TargetSizeTooSmall { target, minimum }) => {
            assert_eq!(target, 10_000_000);
            assert!((minimum as f64 - 278_000.0 * 600.0 / 8.0 * 1.01 / 0.95).abs() <= 10.0);
            assert!(!e.message().is_empty());
        }
        other => panic!("{other:?}"),
    }
    assert!(PlatformPreset::discord10().settings.estimated_file_size(s(600.0), &p.settings, p.settings.dynamic_range) > 10_000_000);
    let mut part = PlatformPreset::discord10().settings;
    part.range = ExportRange::Range(TimeRange::new(s(10.0), s(30.0)));
    assert_eq!(resolved(&part, &p).unwrap().range.duration, s(30.0));
}

#[test]
fn a_target_is_a_ceiling_not_a_fill() {
    let p = wide(5.0);
    let r = resolved(&PlatformPreset::discord500().settings, &p).unwrap();
    assert_eq!(r.video_bits_per_second, 12_000_000);
    assert_eq!(r.audio, ExportAudio::Aac(AacBitrate::Kbps192));
    assert_eq!((r.width, r.height), (1920, 1080));
}

#[test]
fn pro_res_ignores_the_target() {
    let p = wide(60.0);
    let mut settings = ExportPreset::pro_res_master().settings;
    settings.size_target = Some(ExportSizeTarget::megabytes(10.0, true));
    assert!(resolved(&settings, &p).unwrap().estimated_file_size() > 100_000_000);
}

#[test]
fn second_pass_correction() {
    let target = ExportSizeTarget::megabytes(10.0, true);
    assert_eq!(target.corrected(9_900_000), None, "a file that fits needs no second pass");
    assert_eq!(target.corrected(0), None);
    let next = target.corrected(11_000_000).unwrap();
    assert!((next.correction - 10.0 / 11.0 * 0.97).abs() < 1e-9);
    assert_eq!(target.corrected(1_000_000_000).unwrap().correction, 0.1);
    // A bad correction and too much headroom are kept sane: half the limit at most is kept free.
    let odd = ExportSizeTarget { correction: f64::NAN, headroom: 7.0, ..target };
    assert_eq!(odd.minimum_bytes(ExportAudio::None, Time::ZERO), 0);
    let plan = odd.plan(ExportCodec::H264, 1920, 1080, 30.0, ExportAudio::None, s(1.0), i64::MAX).unwrap();
    assert!((plan.video_bits_per_second as f64 - 10_000_000.0 * 0.5 * 8.0 / 1.01).abs() <= 1.0);
}

#[test]
fn bits_per_pixel_and_megabytes() {
    assert!((ExportSizeTarget::bits_per_pixel(6_220_800.0, 1920, 1080, 30.0) - 0.1).abs() < 1e-9);
    assert_eq!(ExportSizeTarget::megabytes(9.5, true).bytes, 9_500_000);
    assert_eq!(megabytes_text(9_500_000), "9.5 MB");
    assert_eq!(megabytes_text(500_000_000), "500 MB");
}

#[test]
fn old_settings_decode_without_a_target() {
    let old = r#"{"codec":"h264","resolution":{"project":{}},"frameRate":"project","bitrate":{"auto":{"_0":"high"}},"keyframeInterval":2,"audio":{"aac":{"_0":256}},"range":{"whole":{}},"fileType":"mp4"}"#;
    let settings: ExportSettings = serde_json::from_str(old).unwrap();
    assert_eq!(settings.size_target, None);
    let target: ExportSizeTarget = serde_json::from_str(r#"{"bytes":50000000}"#).unwrap();
    assert_eq!(target, ExportSizeTarget::new(50_000_000));
    let with_target = ExportSettings { size_target: Some(ExportSizeTarget::megabytes(50.0, true)), ..Default::default() };
    let back: ExportSettings = serde_json::from_str(&serde_json::to_string(&with_target).unwrap()).unwrap();
    assert_eq!(back, with_target);
}

// MARK: Platform presets

#[test]
fn every_preset_is_valid() {
    let (wide, tall) = (wide(20.0), project(20.0, 1080, 1920));
    let all = PlatformPreset::all();
    let ids: std::collections::HashSet<&str> = all.iter().map(|p| p.id).collect();
    assert_eq!(ids.len(), all.len(), "ids are unique");
    assert!(ExportPreset::all().iter().all(|p| !ids.contains(p.id)));
    for platform in SocialPlatform::ALL { assert!(!PlatformPreset::presets(platform).is_empty(), "{}", platform.title()); }
    for preset in &all {
        let st = preset.settings;
        assert!(st.codec.fits_mp4() && st.effective_file_type() == ExportFileType::Mp4, "{}", preset.title);
        assert!(st.audio != ExportAudio::None && st.frame_rate != ExportFrameRate::Project, "{}", preset.title);
        if let ExportBitrate::Custom { mbps } = st.bitrate { assert!(mbps >= ExportBitrate::MBPS_RANGE.0 && mbps <= ExportBitrate::MBPS_RANGE.1); }
        for p in [&wide, &tall] {
            let r = resolved(&st, p).unwrap();
            assert_eq!((r.width % 2, r.height % 2), (0, 0));
            if let Some(max) = preset.max_file_bytes { assert!(r.estimated_file_size() <= max, "{}", preset.title); }
        }
        if preset.shape == PlatformShape::Vertical {
            let r = resolved(&st, &wide).unwrap();
            assert_eq!((r.width, r.height), (1080, 1920), "{}", preset.title);
        }
        assert_eq!(PlatformPreset::preset(preset.id).as_ref(), Some(preset));
        assert_eq!(preset.export_preset().settings, st);
    }
}

#[test]
fn youtube_bitrates_follow_its_guide() {
    assert_eq!(PlatformPreset::youtube_1080p60().settings.bitrate, ExportBitrate::Custom { mbps: 15.0 });
    assert_eq!(PlatformPreset::youtube_4k60().settings.codec, ExportCodec::Hevc);
    assert_eq!(PlatformPreset::youtube_4k60().settings.resolution, ExportResolution::Uhd4K);
}

#[test]
fn warnings() {
    let long = wide(200.0);
    let shorts = PlatformPreset::youtube_shorts().warnings(&long, None);
    assert!(shorts.contains(&PlatformWarning::TooLong { platform: SocialPlatform::YouTubeShorts, length: s(200.0), max: s(180.0) }));
    assert!(shorts.iter().any(|w| matches!(w, PlatformWarning::Reframed { .. })));
    assert!(shorts.iter().any(|w| w.is_blocking()));
    let mut part = PlatformPreset::youtube_shorts().settings;
    part.range = ExportRange::Range(TimeRange::new(s(20.0), s(59.0)));
    assert!(!PlatformPreset::youtube_shorts().warnings(&long, Some(&part)).iter().any(|w| w.is_blocking()));

    let tall = project(2.0, 1080, 1920);
    let reels = PlatformPreset::instagram_reels().warnings(&tall, None);
    assert_eq!(reels, [PlatformWarning::TooShort { platform: SocialPlatform::InstagramReels, length: s(2.0), min: s(3.0) }]);
    assert!(!reels[0].is_blocking());
    assert_eq!(PlatformPreset::youtube_1080p30().warnings(&tall, None), [PlatformWarning::NotLandscape(SocialPlatform::YouTube)]);

    let discord = PlatformPreset::discord10().warnings(&wide(600.0), None);
    assert_eq!(discord.len(), 1);
    assert!(matches!(discord[0], PlatformWarning::SizeTargetTooSmall { .. }));
    assert_eq!(PlatformPreset::discord10().warnings(&wide(180.0), None),
               [PlatformWarning::ResolutionLowered { width: 640, height: 360, target: 10_000_000 }]);

    let mut big = PlatformPreset::twitch_clip();
    big.max_file_bytes = Some(1_000_000);
    assert!(big.warnings(&wide(30.0), None).iter().any(|w| matches!(w, PlatformWarning::FileTooLarge { .. })));
    for w in shorts.iter().chain(&reels).chain(&discord) { assert!(!w.message().is_empty()); }
    assert_eq!(clock(s(140.0)), "2:20");
    assert_eq!(clock(s(3725.0)), "1:02:05");
}

#[test]
fn empty_range_warns() {
    let p = wide(10.0);
    let mut settings = PlatformPreset::tik_tok().settings;
    settings.range = ExportRange::Range(TimeRange::new(s(20.0), s(5.0)));
    assert_eq!(PlatformPreset::tik_tok().warnings(&p, Some(&settings)), [PlatformWarning::EmptyRange]);
}

// MARK: Safe zones

#[test]
fn rect_maths() {
    let a = NormalizedRect::new(0.0, 0.0, 0.5, 0.5);
    let b = NormalizedRect::new(0.25, 0.25, 0.5, 0.5);
    assert_eq!(a.intersection(&b), Some(NormalizedRect::new(0.25, 0.25, 0.25, 0.25)));
    assert!((a.covered_fraction(&b) - 0.25).abs() < 1e-12);
    assert_eq!(a.intersection(&NormalizedRect::new(0.5, 0.0, 0.5, 1.0)), None, "touching edges don't overlap");
    assert_eq!(a.union(&b), NormalizedRect::new(0.0, 0.0, 0.75, 0.75));
    assert!(NormalizedRect::FULL.contains(&b) && !b.contains(&a));
    assert_eq!(SafeZones::title_safe_area(), NormalizedRect::new(0.05, 0.05, 0.9, 0.9));
    assert!((SafeZones::action_safe_area().width - 0.93).abs() < 1e-12);
}

#[test]
fn zones_per_platform() {
    for platform in SocialPlatform::ALL {
        let zones = SafeZones::zones(platform, 1080, 1920);
        assert_eq!(zones.covered.is_empty(), !platform.is_vertical(), "{}", platform.title());
        for area in &zones.covered { assert!(NormalizedRect::FULL.contains(&area.rect) && !area.rect.is_empty()); }
        if platform.is_vertical() {
            let clear = zones.clear_area().unwrap();
            assert!(clear.area() > 0.3, "room is left for the picture");
            for area in &zones.covered { assert_eq!(clear.intersection(&area.rect), None, "{:?} {}", platform, area.id); }
        }
    }
    assert!(SafeZones::zones(SocialPlatform::TikTok, 1920, 1080).covered.is_empty());
}

#[test]
fn check() {
    let id = Id::new();
    let item = |name: &str, x, y, w, h, caption| SafeZoneItem { clip_id: id, name: name.into(), rect: NormalizedRect::new(x, y, w, h), is_caption: caption };
    let zones = SafeZones::zones(SocialPlatform::TikTok, 1080, 1920);
    let middle = item("Hi", 0.3, 0.45, 0.4, 0.05, false);
    assert!(zones.check(std::slice::from_ref(&middle), 0.02).is_empty());
    let warnings = zones.check(&[item("", 0.2, 0.85, 0.6, 0.06, true)], 0.02);
    assert_eq!(warnings.len(), 1);
    let SafeZoneWarningKind::Covered { platform, areas } = &warnings[0].kind else { panic!() };
    assert_eq!(*platform, Some(SocialPlatform::TikTok));
    assert_eq!(areas.iter().map(|a| a.id).collect::<Vec<_>>(), ["bottom"]);
    assert!(warnings[0].message().starts_with("Captions"));
    let side = zones.check(&[item("Score", 0.6, 0.5, 0.35, 0.05, false)], 0.02);
    let SafeZoneWarningKind::Covered { areas, .. } = &side[0].kind else { panic!() };
    assert_eq!(areas.iter().map(|a| a.id).collect::<Vec<_>>(), ["buttons"]);
    assert!(zones.check(&[item("x", 0.3, 0.7, 0.4, 0.081, false)], 0.02).is_empty(), "a hair over the edge is tolerated");
    let edge = item("Edge", 0.01, 0.4, 0.5, 0.1, false);
    assert_eq!(SafeZones::standard().check(&[edge], 0.02).iter().map(|w| w.kind.clone()).collect::<Vec<_>>(), [SafeZoneWarningKind::OutsideTitleSafe]);
    assert!(SafeZones::standard().check(&[middle], 0.02).is_empty());
}

#[test]
fn title_placement_estimate() {
    let mut p = Project::new("Tall");
    p.settings.width = 1080;
    p.settings.height = 1920;
    p.settings.frame_rate = FrameRate::FPS30;
    let v1 = p.tracks[0].id;
    let mut title = TitleContent::new("GG");
    title.size = 0.05;
    let clip = p.insert_title(&title, v1, Time::ZERO, s(3.0), PlaceMode::NearestFree).unwrap();
    let items = p.text_items(None, None, None, true);
    assert_eq!(items.len(), 1);
    let r = items[0].rect;
    assert!((r.x + r.width / 2.0 - 0.5).abs() < 1e-9 && (r.y + r.height / 2.0 - 0.5).abs() < 1e-9);
    assert!((r.height - 0.05 * 1.2).abs() < 1e-9);
    assert!((r.width - 2.0 * 0.55 * 0.05 * 1920.0 / 1080.0).abs() < 1e-9);
    assert!(p.safe_zone_warnings(Some(SocialPlatform::TikTok), &ExportSettings::default()).is_empty());

    let i = p.tracks[0].clips.iter().position(|c| c.id == clip.id).unwrap();
    p.tracks[0].clips[i].transform.y = 0.38;
    let tall = ExportSettings::default();
    assert_eq!(p.safe_zone_warnings(Some(SocialPlatform::TikTok), &tall).len(), 1);
    assert_eq!(p.safe_zone_warnings(Some(SocialPlatform::InstagramReels), &tall).len(), 1);
    assert!(p.safe_zone_warnings(Some(SocialPlatform::YouTube), &tall).is_empty());
    p.tracks[0].clips[i].transform = ClipTransform { x: 0.0, y: 0.1, scale: 2.0, ..ClipTransform::default() };
    let items = p.text_items(None, None, None, true);
    assert!((items[0].rect.y + items[0].rect.height / 2.0 - 0.6).abs() < 1e-9);
    assert!((items[0].rect.height - 0.05 * 1.2 * 2.0).abs() < 1e-9);
    p.tracks[0].clips[i].transform = ClipTransform { rotation: 90.0, ..ClipTransform::default() };
    let turned = p.text_items(None, None, None, true)[0].rect;
    assert!((turned.width * 1080.0 - r.height * 1920.0).abs() < 1e-6);
    assert!((turned.height * 1920.0 - r.width * 1080.0).abs() < 1e-6);

    p.tracks[0].clips[i].transform = ClipTransform::default();
    let mut long = p.tracks[0].clips[i].title_content().unwrap();
    long.text = "word ".repeat(40);
    p.tracks[0].clips[i].title = Some(long.to_value());
    let wrapped = p.text_items(None, None, None, true)[0].rect;
    assert!(wrapped.width <= 0.88 + 1e-9 && wrapped.height > 0.06 * 3.0);
    assert!(p.text_items(Some(TimeRange::new(s(5.0), s(1.0))), None, None, true).is_empty());
    p.tracks[0].hidden = true;
    assert!(p.text_items(None, None, None, true).is_empty());
}
