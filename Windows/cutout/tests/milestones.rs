//! The first milestones end to end, on the synthetic fixture (whose exact matte is known):
//! compositing a supplied matte; saving, reopening and showing a cutout with no segmentation at all; the right
//! matte frame through split, trim, speed, reverse, NTSC and variable frame rates; missing, replaced and damaged
//! files reported; and the job runner's progress, cancellation, memory cap, stale results and scene-change stops.

use cutout::asset::{self, Generator, MatteAsset, PixelMapping, SourceIdentity};
use cutout::backend::{CancelToken, Prompt, Segmentation, SegmentationBackend, SuppliedMattes, Tracker};
use cutout::dmat::{FrameFlags};
use cutout::fixture::{Fixture, FixtureSource};
use cutout::job::{self, JobKey, JobRequest, Propagation, Stop, StopReason};
use cutout::store::{MatteStore, Problem, Quality};
use cutout::timing::{self, Direction};
use cutout::{composite, Background, CutoutLook, Matte, Precision, RgbaImage};
use editor_core::{Clip, FrameRate, Id, Project, Time};
use std::path::{Path, PathBuf};
use std::sync::Arc;

fn temp_project(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cutout-{tag}-{}", Id::new()));
    std::fs::create_dir_all(dir.join("Media")).unwrap();
    dir
}

fn supplied(f: &Fixture, precision: Precision) -> Arc<SuppliedMattes> {
    Arc::new(SuppliedMattes::new(f.width, f.height, (0..f.times.len()).map(|i| (f.times[i].0, f.truth(i, precision)))))
}

fn request(key: JobKey, f: &Fixture, precision: Precision) -> JobRequest {
    JobRequest {
        key, start: 0, prompt: Prompt { include: vec![(0.25, 0.55)], ..Default::default() }, corrections: vec![],
        propagation: Propagation::Forward, first: 0, last: f.times.len() - 1, precision,
        unsure_confidence: 0.6, stop_confidence: 0.2, stop_at_scene_cut: false, memory_cap: 64 << 20,
    }
}

/// Makes and saves a cutout of the fixture for a fake media file; returns the project folder, the asset and the
/// media file's path.
fn saved_cutout(f: &Fixture, precision: Precision, tag: &str) -> (PathBuf, MatteAsset, PathBuf) {
    let project = temp_project(tag);
    let media = project.join("Media").join("clip.mp4");
    std::fs::write(&media, (0..3_000_000u32).map(|i| (i * 31 % 253) as u8).collect::<Vec<u8>>()).unwrap();
    let source = SourceIdentity::of_file(&media).unwrap();
    let media_id = Id::new();
    let key = JobKey { media_id, source_revision: source.revision.clone(), correction_revision: 1 };
    let result = job::start(supplied(f, precision), Box::new(FixtureSource(f.clone())), request(key, f, precision)).wait();
    assert_eq!(result.stop, Stop::Done);
    let asset = MatteAsset {
        format: asset::FORMAT, id: Id::new(), media_id, source,
        mapping: PixelMapping { source_width: f.width, source_height: f.height, orientation: 0, space: "displayedSource".into() },
        width: f.width, height: f.height, bits_per_sample: precision.bits(), correction_revision: 1,
        frames: asset::frames_name(1),
        covered_start: f.times[0].0, covered_end: f.times.last().map(|t| t.0 + t.1).unwrap(),
        seeds: vec![asset::SubjectSeed { time: f.times[0].0, x: 0.25, y: 0.55, exclude: false }], strokes: vec![],
        generator: Generator { name: "Supplied mattes".into(), version: "1".into(), platform: "test".into() },
        extra: Default::default(),
    };
    asset.save(&project, &result.frames).unwrap();
    (project, asset, media)
}

fn mean_abs(a: &[f32], b: &[f32]) -> f32 { a.iter().zip(b).map(|(x, y)| (x - y).abs()).sum::<f32>() / a.len() as f32 }

#[test]
fn compositing_a_known_matte_keeps_exactly_the_subject() {
    let f = Fixture::constant(160, 90, FrameRate::NTSC30, 5);
    for i in 0..5 {
        let frame = f.frame(i);
        let truth = f.truth(i, Precision::Bits16);
        let out = composite(&frame, &truth, &CutoutLook { feather: 0.0, background: Background::SeeThrough }, 90.0 / 1080.0);
        let mut partial = 0;
        for (n, px) in out.data.chunks_exact(4).enumerate() {
            let want = (truth.values[n] as f32 / 65535.0 * 255.0).round() as i32;
            assert!((px[3] as i32 - want).abs() <= 1, "frame {i} pixel {n}: alpha {} want {want}", px[3]);
            if want > 0 && want < 255 { partial += 1; }
            // Fully covered pixels are the subject's own colour.
            if truth.values[n] == 65535 { assert_eq!(&px[..3], &[225, 170, 120]); }
        }
        // The hair strands and soft edges are kept as partial coverage, not lost or made hard.
        assert!(partial > 60, "frame {i}: only {partial} soft pixels");
    }
}

#[test]
fn feather_and_backgrounds_behave_like_the_effect() {
    let f = Fixture::constant(96, 54, FrameRate::FPS30, 2);
    let frame = f.frame(0);
    let truth = f.truth(0, Precision::Bits8);
    // Colour: opaque everywhere, the colour where there is no subject.
    let look = CutoutLook { feather: 0.0, background: Background::Colour([0.0, 1.0, 0.0]) };
    let out = composite(&frame, &truth, &look, 1.0);
    assert!(out.data.chunks_exact(4).all(|p| p[3] == 255));
    assert_eq!(out.pixel(0, 0), [0, 255, 0, 255]);
    // Blur: opaque, and the background is smoother than the original checker.
    let blurred = composite(&frame, &truth, &CutoutLook { feather: 0.0, background: Background::Blur { radius: 30.0 } }, 1.0);
    let roughness = |img: &RgbaImage| (1..20u32).map(|x| (img.pixel(x, 2)[1] as i32 - img.pixel(x - 1, 2)[1] as i32).abs()).sum::<i32>();
    assert!(roughness(&blurred) < roughness(&frame) / 3);
    // Feather softens the edge but keeps the matte's total about the same.
    let soft = composite(&frame, &truth, &CutoutLook { feather: 10.0, background: Background::SeeThrough }, 1.0);
    let total = |img: &RgbaImage| img.data.chunks_exact(4).map(|p| p[3] as f64).sum::<f64>();
    let hard = composite(&frame, &truth, &CutoutLook { feather: 0.0, background: Background::SeeThrough }, 1.0);
    assert!((total(&soft) - total(&hard)).abs() / total(&hard) < 0.03);
    let softs = |img: &RgbaImage| img.data.chunks_exact(4).filter(|p| p[3] > 0 && p[3] < 255).count();
    assert!(softs(&soft) > softs(&hard) * 2);
}

#[test]
fn the_fixture_is_the_same_every_time() {
    let f = Fixture::constant(64, 36, FrameRate::NTSC30, 3);
    let a: Vec<u32> = (0..3).map(|i| cutout::crc32::checksum(&f.frame(i).data)).collect();
    let b: Vec<u32> = (0..3).map(|i| cutout::crc32::checksum(&f.frame(i).data)).collect();
    assert_eq!(a, b);
    assert_ne!(a[0], a[1], "the subject moves");
}

#[test]
fn a_saved_cutout_reopens_and_shows_with_no_segmentation() {
    for precision in [Precision::Bits8, Precision::Bits16] {
        let f = Fixture::constant(80, 45, FrameRate::NTSC30, 12);
        let (project, asset, media) = saved_cutout(&f, precision, "reopen");
        // A new store, as after reopening the project: it only reads files.
        let mut store = MatteStore::new(&project, 8 << 20);
        let opened = store.status(asset.id, Some(&media)).unwrap();
        assert_eq!(opened, asset);
        for i in 0..f.times.len() {
            let m = store.matte(asset.id, f.times[i].0, Direction::Forward, Quality::Full).unwrap();
            assert_eq!(*m, f.truth(i, precision), "frame {i}");
            // The small preview is the same picture, smaller.
            let p = store.matte(asset.id, f.times[i].0, Direction::Forward, Quality::Preview).unwrap();
            assert!(p.width <= 480 && p.height <= 480);
        }
        // The manifest holds no full paths.
        let text = std::fs::read_to_string(asset::folder(&project, asset.id).join(asset::MANIFEST)).unwrap();
        assert!(!text.contains(project.to_str().unwrap()) && !text.contains(":\\\\"));
        std::fs::remove_dir_all(project).unwrap();
    }
}

#[test]
fn missing_replaced_and_damaged_files_are_reported_not_remade() {
    let f = Fixture::constant(48, 27, FrameRate::FPS25, 4);
    let (project, asset, media) = saved_cutout(&f, Precision::Bits8, "problems");
    let status = |media: Option<&Path>| MatteStore::new(&project, 1 << 20).status(asset.id, media);
    assert!(status(Some(&media)).is_ok());
    assert_eq!(status(None), Err(Problem::MediaMissing));
    // The same file moved elsewhere (a relink) still matches.
    let moved = project.join("moved.mp4");
    std::fs::copy(&media, &moved).unwrap();
    assert!(status(Some(&moved)).is_ok());
    // A different file under the same name doesn't.
    let mut other = std::fs::read(&media).unwrap();
    let mid = other.len() - 10;
    other[mid] ^= 0xFF;
    std::fs::write(&moved, &other).unwrap();
    assert_eq!(status(Some(&moved)), Err(Problem::SourceChanged));
    assert_eq!(MatteStore::new(&project, 1 << 20).status(Id::new(), Some(&media)), Err(Problem::Missing));
    // Damaged frames.
    let frames = asset::folder(&project, asset.id).join(&asset.frames);
    let mut bytes = std::fs::read(&frames).unwrap();
    bytes.truncate(30);
    std::fs::write(&frames, bytes).unwrap();
    assert!(matches!(status(Some(&media)), Err(Problem::Damaged(_))));
    // From a newer version.
    let manifest = asset::folder(&project, asset.id).join(asset::MANIFEST);
    let text = std::fs::read_to_string(&manifest).unwrap().replacen("\"format\": 1", "\"format\": 7", 1);
    std::fs::write(&manifest, text).unwrap();
    assert_eq!(status(Some(&media)), Err(Problem::Newer));
    for p in [Problem::Missing, Problem::MediaMissing, Problem::SourceChanged, Problem::Newer] { assert!(!p.message().is_empty()); }
    std::fs::remove_dir_all(project).unwrap();
}

#[test]
fn a_saving_keeps_unknown_fields_and_only_the_current_frames() {
    let f = Fixture::constant(32, 18, FrameRate::FPS30, 3);
    let (project, mut asset, _) = saved_cutout(&f, Precision::Bits8, "revisions");
    asset.extra.insert("fromNewerVersion".into(), serde_json::json!({"x": 1}));
    asset.correction_revision = 2;
    asset.frames = asset::frames_name(2);
    let one = cutout::dmat::encode_frame(&f.truth(0, Precision::Bits8), cutout::dmat::FrameEntry {
        time: f.times[0].0, duration: f.times[0].1, flags: FrameFlags(FrameFlags::CORRECTED), confidence: 255 });
    asset.save(&project, &[one]).unwrap();
    let (back, file) = MatteAsset::load(&project, asset.id).unwrap();
    assert_eq!(back.extra.get("fromNewerVersion"), Some(&serde_json::json!({"x": 1})));
    assert_eq!(file.entries.len(), 1);
    let names: Vec<String> = std::fs::read_dir(asset::folder(&project, asset.id)).unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().to_string()).collect();
    assert!(names.contains(&"frames-r2.dmat".to_string()) && !names.contains(&"frames-r1.dmat".to_string()));
    std::fs::remove_dir_all(project).unwrap();
}

/// For every frame a clip shows, the matte the store gives must be the one of the source frame the decoder shows
/// there (the same rule, applied to the video's own frame list).
fn check_clip(store: &mut MatteStore, id: Id, f: &Fixture, clip: &Clip, rate: FrameRate) -> usize {
    let mut shown = 0;
    let mut t = clip.start;
    while t < clip.end() {
        let (source, direction) = timing::clip_source(clip, t);
        let entries: Vec<_> = f.times.iter().map(|&(time, duration)| cutout::dmat::FrameEntry {
            time, duration, flags: FrameFlags::default(), confidence: 255 }).collect();
        let video_frame = timing::frame_at(&entries, source, direction);
        let matte = store.matte(id, source, direction, Quality::Full);
        match video_frame {
            Some(i) => { assert_eq!(matte.as_deref(), Some(&f.truth(i, Precision::Bits8)), "t {t:?} source {source:?}"); shown += 1; }
            None => assert!(matte.is_none()),
        }
        t += rate.frame();
    }
    shown
}

#[test]
fn the_right_matte_through_split_trim_speed_and_reverse() {
    for (rate, f) in [
        (FrameRate::NTSC30, Fixture::constant(40, 24, FrameRate::NTSC30, 60)),
        (FrameRate::FPS25, Fixture::constant(40, 24, FrameRate::NTSC24, 60)),
        (FrameRate::NTSC60, Fixture::variable(40, 24, 60)),
    ] {
        let (project_dir, asset, media) = saved_cutout(&f, Precision::Bits8, "edits");
        let mut store = MatteStore::new(&project_dir, 4 << 20);
        store.status(asset.id, Some(&media)).unwrap();
        let length = f.times.last().map(|t| t.0 + t.1).unwrap();

        let mut project = Project::new("Cutout");
        project.settings.frame_rate = rate;
        let mut item = editor_core::MediaItem {
            id: asset.media_id, name: "clip".into(), kind: editor_core::MediaKind::Video, file_name: "clip.mp4".into(),
            duration: length, width: 40, height: 24, frame_rate: Some(rate), has_audio: false, extra: Default::default() };
        item.duration = length;
        project.media.push(item);
        let track = project.add_track(editor_core::TrackKind::Video);
        let clip = project.insert(asset.media_id, track, Time::ZERO, editor_core::PlaceMode::Overwrite, false).unwrap();
        let before: Vec<_> = (0..20).map(|k| timing::clip_source(&clip, Time(rate.frame().0 * k)).0).collect();
        assert!(check_clip(&mut store, asset.id, &f, &clip, rate) > 40);

        // Split: both halves show what the whole clip showed.
        let cut = Time(rate.frame().0 * 7);
        let (left, right) = project.split(clip.id, cut).unwrap();
        let find = |p: &Project, id: Id| p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.id == id).unwrap().clone();
        let (l, r) = (find(&project, left), find(&project, right));
        for k in 0..20 {
            let t = Time(rate.frame().0 * k);
            let half = if t < cut { &l } else { &r };
            assert_eq!(timing::clip_source(half, t).0, before[k as usize]);
        }
        check_clip(&mut store, asset.id, &f, &l, rate);
        check_clip(&mut store, asset.id, &f, &r, rate);

        // Trim the start, then change the speed (faster and slower).
        let trimmed = project.trim_start(r.id, Time(rate.frame().0 * 10)).unwrap();
        check_clip(&mut store, asset.id, &f, &trimmed, rate);
        for speed in [1.5, 0.5, 2.0] {
            let sped = project.set_speed(trimmed.id, speed).unwrap();
            assert!(check_clip(&mut store, asset.id, &f, &sped, rate) > 0, "speed {speed}");
            // Reversed (as an iPad project saves it).
            let mut back = sped.clone();
            back.extra.insert("reversed".into(), serde_json::json!(true));
            let n = check_clip(&mut store, asset.id, &f, &back, rate);
            assert!(n > 0);
            // The first moment of a reversed clip shows the last frame of its range.
            let (s, d) = timing::clip_source(&back, back.start);
            assert_eq!(d, Direction::Reversed);
            assert_eq!(s, sped.source_start + sped.source_duration());
        }
        std::fs::remove_dir_all(project_dir).unwrap();
    }
}

#[test]
fn the_store_stays_within_its_memory_budget() {
    let f = Fixture::constant(120, 68, FrameRate::FPS30, 30);
    let (project, asset, media) = saved_cutout(&f, Precision::Bits16, "budget");
    let one = 120 * 68 * 2;
    let mut store = MatteStore::new(&project, one * 5);
    store.status(asset.id, Some(&media)).unwrap();
    for i in 0..30 {
        store.matte(asset.id, f.times[i].0, Direction::Forward, Quality::Full).unwrap();
        assert!(store.cached_bytes() <= one * 5);
    }
    store.forget(asset.id);
    assert_eq!(store.cached_bytes(), 0);
    std::fs::remove_dir_all(project).unwrap();
}

/// A backend that finds the subject the slow way, so a job can be cancelled while it runs.
struct Slow(Arc<SuppliedMattes>);
struct SlowTracker(Box<dyn Tracker>);
impl Tracker for SlowTracker {
    fn next(&mut self, frame: &RgbaImage, time: Time, cancel: &CancelToken) -> Result<Segmentation, cutout::backend::BackendError> {
        std::thread::sleep(std::time::Duration::from_millis(15));
        self.0.next(frame, time, cancel)
    }
}
impl SegmentationBackend for Slow {
    fn name(&self) -> &str { "slow" }
    fn version(&self) -> &str { "1" }
    fn extracts_subjects(&self) -> bool { false }
    fn start(&self, frame: &RgbaImage, time: Time, prompt: &Prompt, reverse: bool, cancel: &CancelToken)
             -> Result<(Box<dyn Tracker>, Segmentation), cutout::backend::BackendError> {
        let (t, s) = self.0.start(frame, time, prompt, reverse, cancel)?;
        Ok((Box::new(SlowTracker(t)), s))
    }
}

#[test]
fn jobs_report_progress_and_can_be_cancelled() {
    let f = Fixture::constant(40, 24, FrameRate::FPS30, 200);
    let key = JobKey { media_id: Id::new(), source_revision: "sha256:x".into(), correction_revision: 3 };
    let handle = job::start(Arc::new(Slow(supplied(&f, Precision::Bits8))), Box::new(FixtureSource(f.clone())),
                            request(key.clone(), &f, Precision::Bits8));
    assert_eq!(handle.total, 200);
    while handle.progress().0 < 3 { std::thread::sleep(std::time::Duration::from_millis(5)); }
    handle.cancel.cancel();
    let result = handle.wait();
    assert_eq!(result.stop, Stop::Cancelled);
    assert!(result.frames.len() < 200);
    // A result for an older revision is thrown away.
    assert!(result.is_current(&key));
    assert!(!result.is_current(&JobKey { correction_revision: 4, ..key }));
}

#[test]
fn jobs_stop_at_the_memory_cap() {
    let f = Fixture::constant(64, 36, FrameRate::FPS30, 40);
    let key = JobKey { media_id: Id::new(), source_revision: "r".into(), correction_revision: 1 };
    let mut req = request(key, &f, Precision::Bits16);
    req.memory_cap = 4000;
    let result = job::start(supplied(&f, Precision::Bits16), Box::new(FixtureSource(f.clone())), req).wait();
    assert_eq!(result.stop, Stop::MemoryCap);
    assert!(result.frames.iter().map(|f| f.payload.len()).sum::<usize>() <= 4000);
}

#[test]
fn jobs_flag_or_stop_at_occlusion_and_scene_cuts_both_ways() {
    let mut f = Fixture::constant(64, 36, FrameRate::FPS30, 30);
    f.hidden = vec![12];
    f.cut_at = Some(20);
    let key = JobKey { media_id: Id::new(), source_revision: "r".into(), correction_revision: 1 };
    // From frame 5 both ways, stopping at a lost subject: forward stops at 12, backward reaches the start.
    let mut req = request(key.clone(), &f, Precision::Bits8);
    req.start = 5;
    req.propagation = Propagation::Both;
    let result = job::start(supplied(&f, Precision::Bits8), Box::new(FixtureSource(f.clone())), req.clone()).wait();
    assert_eq!(result.stop, Stop::Early(vec![(12, StopReason::Lost)]));
    let times: Vec<Time> = result.frames.iter().map(|x| x.entry.time).collect();
    assert_eq!(times, (0..=12).map(|i| f.times[i].0).collect::<Vec<_>>());
    assert!(result.frames[12].entry.flags.has(FrameFlags::LOST));

    // With occlusion only flagged (confidence never under the stop line because the supplied answer is sure, so
    // use a start after it): the scene cut at 20 stops a forward pass when asked to.
    req.start = 14;
    req.propagation = Propagation::Forward;
    req.stop_at_scene_cut = true;
    let result = job::start(supplied(&f, Precision::Bits8), Box::new(FixtureSource(f.clone())), req.clone()).wait();
    assert_eq!(result.stop, Stop::Early(vec![(20, StopReason::SceneCut)]));
    assert_eq!(result.frames.len(), 6);
    // Not asked to stop: the cut frame is marked and the pass goes on.
    req.stop_at_scene_cut = false;
    let result = job::start(supplied(&f, Precision::Bits8), Box::new(FixtureSource(f.clone())), req).wait();
    assert_eq!(result.stop, Stop::Done);
    let cut = result.frames.iter().find(|x| x.entry.time == f.times[20].0).unwrap();
    assert!(cut.entry.flags.has(FrameFlags::SCENE_CUT));
}

#[test]
fn preview_and_export_use_the_same_frame_and_agree() {
    let f = Fixture::constant(960, 540, FrameRate::FPS30, 2);
    let full = f.truth(1, Precision::Bits8);
    let preview = full.reduced(480);
    assert_eq!((preview.width, preview.height), (480, 270));
    // Drawn at full size, the preview's matte is close to the full one (soft edges a pixel wider).
    let up = preview.coverage_at_size(960, 540);
    assert!(mean_abs(&up, &full.coverage()) < 0.01);
    let _ = Matte::empty(1, 1, Precision::Bits8);
}
