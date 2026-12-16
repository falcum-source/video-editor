//! The self-test's second part (see self_test.rs): the export's other choices (HEVC, AV1, 10-bit, MOV, sound-only
//! WAV and M4A, a loudness target), whether the encoders keep B-frames off, a timeline of looks (colour, an effect,
//! a LUT file, a blend mode with keyframed opacity, an animated title) checked against the CPU render path the
//! preview uses, proxies, reversed copies, subtitles in and out, and a mono 44.1 kHz voice-over-style recording.

use super::win::{self, check_pattern, exact_frame, export_frames_check, export_sound_check, probe_check, secs, wait_for, Files, ProbeWant};
use super::*;
use crate::analysis;
use crate::editor::looks;
use crate::export::{AacBitrate, AudioExportSettings, AudioFormat, Codec, Container, EncodeOptions, ExportJob, ExportSettings};
use crate::media::audio_fx::LoudnessTarget;
use crate::media::{self, FrameServer, Probe};
use crate::render::{self, blend, look::BlendMode, Image, LutLibrary};
use editor_core::{Easing, FrameRate, MediaKind, PlaceMode, Project, Time, TimeRange, TrackKind};
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// What the first part made and read.
pub struct Made {
    pub media: PathBuf,
    pub files: Files,
    pub video: Probe,
    pub still: Probe,
    /// The project the first export was made from.
    pub project: Project,
}

pub fn run_checks(folder: &Path, report: &mut Report, made: &Made) {
    report.group("encoders on this computer");
    let encoders = crate::export::available_encoders();
    report.check("encoders listed", encoders.iter().any(|e| e.codec == Codec::H264),
                 encoders.iter().map(|e| format!("{:?}{} {}", e.codec, if e.ten_bit { " 10-bit" } else { "" }, crate::export::encoders::describe(e)))
                     .collect::<Vec<_>>().join("; "));
    if !encoders.iter().any(|e| e.hardware) {
        log("note: no graphics-chip encoder here, so whether one keeps B-frames off is only checked on a PC that has one");
    }
    report.step("B-frames in the first export", |r| { no_b_frames(r, &folder.join("export.mp4")); Ok(()) });

    report.group("codecs and containers");
    for codec in Codec::ALL {
        let name = match codec { Codec::H264 => "h264", Codec::Hevc => "hevc", Codec::Av1 => "av1" };
        if !codec.usable(&encoders) {
            report.skip(&format!("{} export", codec.title()), "no encoder for it on this computer");
            continue;
        }
        // H.264 in software as well: the first export may have used the graphics chip.
        let runs: &[bool] = if codec == Codec::H264 { &[false] } else { &[true] };
        for &hardware in runs {
            let out = folder.join(format!("export-{name}.mp4"));
            let options = EncodeOptions { hardware, ..Default::default() };
            report.step(&format!("{} export", codec.title()), |r| {
                video_export(r, &format!("{} export", codec.title()), &made.project, &made.media, &out, codec, options)?;
                read_back(r, &out, made.project.duration().as_seconds(), codec);
                Ok(())
            });
        }
    }
    if Codec::Hevc.usable(&encoders) {
        let out = folder.join("export-hevc-10bit.mp4");
        report.step("10-bit HEVC export", |r| {
            let options = EncodeOptions { ten_bit: true, ..Default::default() };
            let encoder = video_export(r, "10-bit HEVC export", &made.project, &made.media, &out, Codec::Hevc, options)?;
            let has_ten = encoders.iter().any(|e| e.codec == Codec::Hevc && e.ten_bit);
            log(&format!("note: 10-bit HEVC encoder here: {has_ten}; the export used: {encoder}"));
            read_back(r, &out, made.project.duration().as_seconds(), Codec::Hevc);
            Ok(())
        });
    } else {
        report.skip("10-bit HEVC export", "no HEVC encoder on this computer");
    }
    let out = folder.join("export.mov");
    report.step("MOV export", |r| {
        let options = EncodeOptions { container: Container::Mov, ..Default::default() };
        video_export(r, "MOV export", &made.project, &made.media, &out, Codec::H264, options)?;
        read_back(r, &out, made.project.duration().as_seconds(), Codec::H264);
        Ok(())
    });

    report.group("sound-only export");
    for (format, file) in [(AudioFormat::Wav, "export-sound.wav"), (AudioFormat::M4a(AacBitrate::Kbps192), "export-sound.m4a")] {
        let out = folder.join(file);
        report.step(&format!("{} export", format.title()), |r| {
            audio_export(r, &format.title(), &made.project, &made.media, &out, AudioExportSettings { format, range: None, loudness_target: None })?;
            if probe_check(r, &out, ProbeWant::audio(made.project.duration().as_seconds())).is_some() {
                export_sound_check(r, &out)?;
            }
            Ok(())
        });
    }

    report.group("loudness target");
    let out = folder.join("export-loud.mp4");
    report.step("export at −14 LUFS", |r| {
        let settings = ExportSettings { loudness_target: Some(LoudnessTarget::Streaming), ..ExportSettings::for_project(&made.project) };
        run_export(r, "export at −14 LUFS", ExportJob::start(made.project.clone(), made.media.clone(), out.clone(), settings))?;
        loudness_check(r, "−14 LUFS video", &out, -14.0)
    });
    let out = folder.join("export-loud.wav");
    report.step("WAV at −16 LUFS", |r| {
        let settings = AudioExportSettings { format: AudioFormat::Wav, range: None, loudness_target: Some(LoudnessTarget::Podcast) };
        audio_export(r, "WAV at −16 LUFS", &made.project, &made.media, &out, settings)?;
        loudness_check(r, "−16 LUFS WAV", &out, -16.0)
    });

    report.group("looks against the CPU render path");
    report.step("looks", |r| looks_check(r, folder, made));

    report.group("proxies");
    report.step("proxy", |r| proxy_check(r, folder, made));

    report.group("reversed copies");
    report.step("reverse", |r| reverse_check(r, made));

    report.group("subtitles");
    report.step("SRT", |r| subtitles_check(r, folder, made));

    report.group("voice-over-style recording");
    report.step("voice-over", |r| voice_over_check(r, folder, made));

    report.group("Remove background models");
    report.step("cutout speed", cutout_speed_check);

    report.group("automatic captions");
    report.step("Whisper on real speech", whisper_check);

    report.group("slow motion");
    report.step("optical flow in-between frame", slow_motion_check);

    super::extra::run_checks(folder, report, made);
}

/// How long the cutout models (SAM 2.1 + BEN2) take a frame on this computer, and whether they ran on the graphics
/// card (DirectML): the click frame and four frames followed, on a made-up 1280 × 720 picture. Skipped when the
/// models aren't installed.
fn cutout_speed_check(r: &mut Report) -> Result<(), String> {
    use crate::analysis::subject_masks as masks;
    let Some(files) = masks::find_models() else {
        r.skip("cutout speed", masks::missing_models_message());
        return Ok(());
    };
    #[cfg(windows)]
    {
        use cutout::backend::{CancelToken, Prompt};
        let backend = masks::backend().map_err(|e| e.to_string())?;
        let fixture = cutout::fixture::Fixture::constant(1280, 720, FrameRate::FPS30, 5);
        let cancel = CancelToken::new();
        let prompt = Prompt { include: vec![(0.5, 0.45)], exclude: vec![], corrected: None, bbox: None };
        let started = Instant::now();
        let (mut tracker, _) = backend.start(&fixture.frame(0), Time::ZERO, &prompt, false, &cancel).map_err(|e| e.to_string())?;
        let first = started.elapsed().as_secs_f64();
        let following = Instant::now();
        for i in 1..5 {
            tracker.next(&fixture.frame(i), Time::seconds(i as f64 / 30.0), &cancel).map_err(|e| e.to_string())?;
        }
        let per_frame = following.elapsed().as_secs_f64() / 4.0;
        let device = cutout::runtime::Runtime::load(&files.runtime).ok().and_then(|rt| rt.device());
        let on = match device { Some(cutout::runtime::Device::GraphicsCard) => "graphics card (DirectML)", Some(_) => "processor", None => "unknown" };
        r.check("cutout speed", per_frame.is_finite(),
                format!("{first:.1} s for the click frame, {per_frame:.1} s a frame while following, on the {on}"));
    }
    #[cfg(not(windows))]
    {
        let _ = files;
        r.skip("cutout speed", "the cutout models run on Windows");
    }
    Ok(())
}

/// Whisper on this computer: its files load (on a graphics card, checked on real speech first and left for the
/// processor when the card gets it wrong), 11 s of real speech (JFK, public domain) comes out with its words, and
/// 30 s of a buzz comes out with none; the times it takes and where it ran. Skipped without Whisper's files.
fn whisper_check(r: &mut Report) -> Result<(), String> {
    let Some(files) = crate::analysis::whisper::find() else {
        r.skip("Whisper on real speech", "Whisper isn't downloaded (Get Whisper for automatic captions)");
        return Ok(());
    };
    #[cfg(windows)]
    {
        use crate::analysis::speech::Recognizer;
        use crate::analysis::whisper::onnx::{self as w, WhisperRecognizer};
        let cancel = crate::analysis::job::Cancel::new();
        let started = Instant::now();
        let mut whisper = WhisperRecognizer::new(&files, None).map_err(|e| e.to_string())?;
        let loading = started.elapsed().as_secs_f64();
        let hearing = Instant::now();
        let words = whisper.recognize(&w::check_samples(), 16_000, &cancel).map_err(|e| e.to_string())?;
        let seconds = hearing.elapsed().as_secs_f64();
        let text = words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ");
        let first = words.first().map_or(-1.0, |w| w.start.as_seconds());
        r.check("Whisper on real speech", w::heard_check(&words) && (0.0..1.5).contains(&first),
                format!("\"{text}\" (from {first:.2} s), 11 s heard in {seconds:.1} s on the {}; loaded in {loading:.1} s",
                        w::OnnxWhisper::device(&files)));
        let buzz: Vec<i16> = (0..30 * 16_000).map(|i| {
            let t = i as f32 / 16_000.0;
            ((t * std::f32::consts::TAU * 140.0).sin() * 0.6 + (t * std::f32::consts::TAU * 280.0).sin() * 0.3) * (t * 1.3).sin().abs() * 12000.0
        } as i16).collect();
        let made_up = whisper.recognize(&buzz, 16_000, &cancel).map_err(|e| e.to_string())?;
        r.check("Whisper hears no words in a buzz", made_up.is_empty(),
                made_up.iter().map(|w| w.text.as_str()).collect::<Vec<_>>().join(" "));
    }
    #[cfg(not(windows))]
    {
        let _ = files;
        r.skip("Whisper on real speech", "Whisper runs on Windows");
    }
    Ok(())
}

/// A slowed clip's in-between frame by optical flow: a checked square moving 32 pixels between two 1280 × 720
/// frames must come out once, halfway (frame blending would leave two faint copies). On the graphics card when
/// there is one, with the time it takes; the processor's for comparison.
fn slow_motion_check(r: &mut Report) -> Result<(), String> {
    use crate::render::flow::{self, Made};
    let (w, h, side) = (1280, 720, 96);
    let (a, b) = (flow::pattern(w, h, 400, 300, side), flow::pattern(w, h, 432, 300, side));
    let want = 400.0 + 16.0 + (side as f64 - 1.0) / 2.0;
    let check = |r: &mut Report, name: &str, out: &[u8], made: Made, seconds: f64| {
        let (x, n) = flow::bright(out, w);
        let whole = n >= side * side * 8 / 10;
        r.check(name, made != Made::Blended && (x - want).abs() < 2.0 && whole,
                format!("square's middle at {x:.1} (want {want:.1}), {n} bright pixels of {}, by {}, {:.0} ms", side * side, made.title(), seconds * 1000.0));
    };
    let started = Instant::now();
    let (out, made) = flow::in_between_bgra(&a, &b, w, h, 0.5, true);
    check(r, "in-between frame on the processor", &out, made, started.elapsed().as_secs_f64());
    let card = crate::export::card_renderer()
        .and_then(|g| crate::render::gpu::flow::FlowGpu::new(g.device().clone(), g.queue().clone()));
    match card {
        Some(gpu) => {
            // The first run makes the card's pipelines ready; the second is the one timed.
            let _ = gpu.in_between_bgra(&a, &b, w, h, 0.5, true);
            let started = Instant::now();
            let (out, made) = gpu.in_between_bgra(&a, &b, w, h, 0.5, true).ok_or("the frame didn't fit the card's buffers")?;
            check(r, "in-between frame on the graphics card", &out, made, started.elapsed().as_secs_f64());
        }
        None => r.skip("in-between frame on the graphics card", "no hardware graphics card"),
    }
    Ok(())
}

// MARK: Exporting and reading back

pub(super) fn run_export(r: &mut Report, name: &str, job: ExportJob) -> Result<String, String> {
    let t = Instant::now();
    let result = loop {
        if let Some(result) = job.is_done() { break result; }
        if t.elapsed() > Duration::from_secs(600) {
            job.cancel();
            return Err("didn't finish within 10 minutes".into());
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let encoder = job.encoder().unwrap_or_else(|| "(not said)".into());
    r.check(&format!("{name}: finished"), result.is_ok(), format!("{result:?} in {:.1} s, {encoder}", t.elapsed().as_secs_f64()));
    let missing = job.missing_files();
    if !missing.is_empty() { r.check(&format!("{name}: no files missing"), false, format!("{missing:?}")); }
    result.map(|_| encoder)
}

pub(super) fn video_export(r: &mut Report, name: &str, project: &Project, media: &Path, out: &Path, codec: Codec, options: EncodeOptions) -> Result<String, String> {
    let settings = ExportSettings { codec, ..ExportSettings::for_project(project) };
    run_export(r, name, ExportJob::start_with(project.clone(), media.to_path_buf(), out.to_path_buf(), settings, options))
}

fn audio_export(r: &mut Report, name: &str, project: &Project, media: &Path, out: &Path, settings: AudioExportSettings) -> Result<String, String> {
    run_export(r, name, ExportJob::start_audio(project.clone(), media.to_path_buf(), out.to_path_buf(), settings))
}

/// Probes an exported video and, when this computer can decode it, checks its pictures and sound as the first
/// export's; also that it has no B-frames.
fn read_back(r: &mut Report, out: &Path, seconds: f64, codec: Codec) {
    no_b_frames(r, out);
    match media::probe(out) {
        // Windows Server has no HEVC or AV1 decoder unless extensions are installed.
        Err(e) if codec != Codec::H264 => { r.skip("read back", format!("this computer can't decode it: {e}")); }
        _ => {
            if probe_check(r, out, ProbeWant::video(seconds, SRC_W, SRC_H, true)).is_some() {
                export_frames_check(r, &FrameServer::new(), out);
                if let Err(e) = export_sound_check(r, out) { r.check("export sound", false, e); }
            }
        }
    }
}

/// A ctts box's offsets, one per sample (version 0 and 1 alike: read as signed).
fn ctts_offsets(body: &[u8]) -> Vec<i64> {
    let word = |at: usize| body.get(at..at + 4).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]));
    let count = word(4).unwrap_or(0) as usize;
    let mut out = vec![];
    for i in 0..count.min(1 << 20) {
        let (Some(n), Some(o)) = (word(8 + i * 8), word(12 + i * 8)) else { break };
        out.extend(std::iter::repeat_n(o as i32 as i64, n.min(1 << 20) as usize));
    }
    out
}

/// The boxes of an MP4 or MOV file, nested ones as "moov/trak/…", with their contents.
fn boxes(data: &[u8]) -> Vec<(String, &[u8])> {
    fn walk<'a>(data: &'a [u8], prefix: &str, out: &mut Vec<(String, &'a [u8])>) {
        let mut at = 0usize;
        while at + 8 <= data.len() {
            let size32 = u32::from_be_bytes([data[at], data[at + 1], data[at + 2], data[at + 3]]) as usize;
            let kind = String::from_utf8_lossy(&data[at + 4..at + 8]).into_owned();
            let (header, size) = match size32 {
                1 if at + 16 <= data.len() => (16, u64::from_be_bytes(data[at + 8..at + 16].try_into().unwrap_or([0; 8])) as usize),
                0 => (8, data.len() - at),
                n => (8, n),
            };
            if size < header || at + size > data.len() { break; }
            let path = if prefix.is_empty() { kind.clone() } else { format!("{prefix}/{kind}") };
            out.push((path.clone(), &data[at + header..at + size]));
            if matches!(kind.as_str(), "moov" | "trak" | "mdia" | "minf" | "stbl" | "edts") {
                walk(&data[at + header..at + size], &path, out);
            }
            at += size;
        }
    }
    let mut out = vec![];
    walk(data, "", &mut out);
    out
}

/// B-frames show as composition offsets (a `ctts` box); without an edit list (`elst`) to undo them, players show
/// the picture late.
pub(super) fn no_b_frames(r: &mut Report, path: &Path) {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    match std::fs::read(path) {
        Ok(data) => {
            let all = boxes(&data);
            // A ctts box of zero offsets (the AAC track has one) is harmless; any other offset is a reordered frame.
            let offsets: Vec<i64> = all.iter().filter(|(b, _)| b.ends_with("/ctts")).flat_map(|(_, body)| ctts_offsets(body)).collect();
            let moved = offsets.iter().filter(|&&o| o != 0).count();
            let elst = all.iter().filter(|(b, _)| b.ends_with("/elst")).count();
            r.check(&format!("{name}: no B-frames"), moved == 0,
                    format!("{moved} of {} composition offsets not zero, {elst} edit lists", offsets.len()));
        }
        Err(e) => { r.check(&format!("{name}: no B-frames"), false, e.to_string()); }
    }
}

/// All of a file's sound, interleaved stereo at its rate, numbered from the file's start.
pub(super) fn read_sound(path: &Path) -> Result<(Vec<f32>, u32), String> {
    let mut source = media::open_sound_source(path, Time::ZERO)?;
    let rate = source.rate();
    let mut samples: Vec<f32> = vec![];
    while let Some((first, chunk)) = source.read() {
        let at = first.max(0) as usize * 2;
        let skip = if first < 0 { (-first) as usize * 2 } else { 0 };
        if skip >= chunk.len() { continue; }
        if samples.len() < at { samples.resize(at, 0.0); }
        samples.truncate(at);
        samples.extend_from_slice(&chunk[skip..]);
    }
    Ok((samples, rate))
}

/// Measures a file's loudness as the app does (a project of just that file).
pub(super) fn loudness_check(r: &mut Report, name: &str, path: &Path, target: f64) -> Result<(), String> {
    let probe = media::probe(path)?;
    let folder = path.parent().ok_or("no folder")?;
    let mut p = Project::new("Loudness");
    let item = win::item("measured", path, &probe);
    let id = item.id;
    p.media.push(item);
    let track = if probe.kind == MediaKind::Audio { p.tracks[1].id } else { p.tracks[0].id };
    p.insert(id, track, Time::ZERO, PlaceMode::NearestFree, true).map_err(|e| format!("{e:?}"))?;
    let report = media::measure_loudness(&p, folder, None, &mut |_| {}, &|| false)?;
    let integrated = report.integrated.unwrap_or(f64::NEG_INFINITY);
    r.check(&format!("{name}: integrated loudness"), (integrated - target).abs() <= 1.0, format!("{integrated:.2} LUFS (want {target})"));
    let peak = report.true_peak.unwrap_or(f64::NEG_INFINITY);
    r.check(&format!("{name}: true peak under −1 dBTP"), peak <= -0.7, format!("{peak:.2} dBTP"));
    Ok(())
}

// MARK: Looks

/// A 2-point .cube LUT that swaps red and blue.
const SWAP_CUBE: &str = "TITLE \"Swap\"\nLUT_3D_SIZE 2\n0 0 0\n0 0 1\n0 1 0\n0 1 1\n1 0 0\n1 0 1\n1 1 0\n1 1 1\n";

/// The timeline (V1 pattern clips, V2 still and title):
/// - 0–1 s: source 0–1 s with exposure, saturation, warmth and a vignette;
/// - 1–2 s: source 2–3 s (blue) through a LUT file that swaps red and blue;
/// - 2–3 s: source 0–1 s (red) under the still, multiplied, its opacity keyframed from 0 (2.0 s) to 1 (2.9 s);
/// - 3–4 s: a title fading in (0.3 s) and out (0.2 s) over black.
fn looks_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let e = |what: &'static str| move |err: editor_core::EditError| format!("{what}: {err:?}");
    std::fs::create_dir_all(folder.join("LUTs")).map_err(|e| e.to_string())?;
    std::fs::write(folder.join("LUTs").join("selftest-swap.cube"), SWAP_CUBE).map_err(|e| e.to_string())?;

    let mut p = Project::new("Looks");
    p.settings.width = SRC_W as i64;
    p.settings.height = SRC_H as i64;
    p.settings.frame_rate = FrameRate::new(SRC_FPS as i64, 1);
    p.settings.size_chosen = true;
    let video = win::item("pattern", &made.files.video, &made.video);
    let still = win::item("still", &made.files.still, &made.still);
    let (vid, sid) = (video.id, still.id);
    p.media.extend([video, still]);
    let v1 = p.tracks[0].id;
    let v2 = p.add_track(TrackKind::Video);

    let a = p.insert(vid, v1, Time::ZERO, PlaceMode::NearestFree, false).map_err(e("place a"))?.id;
    p.trim_end(a, secs(1.0), false).map_err(e("trim a"))?;
    let b = p.insert(vid, v1, secs(1.0), PlaceMode::NearestFree, false).map_err(e("place b"))?.id;
    p.trim_end(b, secs(2.0), false).map_err(e("trim b"))?;
    p.slip_to_source_start(b, secs(2.0)).map_err(e("slip b"))?;
    let c = p.insert(vid, v1, secs(2.0), PlaceMode::NearestFree, false).map_err(e("place c"))?.id;
    p.trim_end(c, secs(3.0), false).map_err(e("trim c"))?;
    let top = p.insert(sid, v2, secs(2.0), PlaceMode::NearestFree, false).map_err(e("place the still"))?.id;
    p.trim_end(top, secs(3.0), false).map_err(e("trim the still"))?;

    p.add_effect("vignette", a).map_err(e("vignette"))?;
    let set = |p: &mut Project, id, f: &dyn Fn(&mut editor_core::Clip)| {
        if let Some((t, c)) = p.locate(id) { f(&mut p.tracks[t].clips[c]); }
    };
    set(&mut p, a, &|c| c.color = json!({"exposure": 0.4, "saturation": 1.4, "temperature": 0.3}));
    set(&mut p, b, &|c| c.color = json!({"lut": {"id": "selftest-swap", "name": "Swap", "intensity": 1}}));
    set(&mut p, top, &|c| c.blend_mode = json!("multiply"));
    looks::set_keyframe(&mut p, looks::ClipProperty::Opacity, top, secs(2.0), 0.0, Easing::Linear).map_err(e("key 1"))?;
    looks::set_keyframe(&mut p, looks::ClipProperty::Opacity, top, secs(2.9), 1.0, Easing::Linear).map_err(e("key 2"))?;

    let title = looks::add_title(&mut p, secs(3.0)).map_err(e("title"))?;
    p.trim_end(title, secs(4.0), false).map_err(e("trim the title"))?;
    let mut content = p.clip(title).and_then(|c| c.title.clone()).ok_or("the title has no content")?;
    let mut animation = looks::title_animation(&content);
    animation["inStyle"] = json!("fade");
    animation["outStyle"] = json!("fade");
    content["animation"] = animation;
    content["text"] = json!("Fade");
    looks::set_title(&mut p, title, &content).map_err(e("set the title"))?;
    let problems = p.problems();
    r.check("looks project: no problems", problems.is_empty(), format!("{problems:?}"));
    let _ = std::fs::write(folder.join("looks-project.json"), serde_json::to_string_pretty(&p).unwrap_or_default());

    let out = folder.join("export-looks.mp4");
    let settings = ExportSettings::for_project(&p);
    run_export(r, "looks export", ExportJob::start(p.clone(), made.media.clone(), out.clone(), settings))?;
    no_b_frames(r, &out);

    let server = FrameServer::new();
    let source = |t: f64| exact_frame(&server, &made.files.video, t, SRC_W, SRC_FPS);
    let export = |t: f64| exact_frame(&server, &out, t, SRC_W, SRC_FPS);
    let luts = LutLibrary::for_media_folder(&made.media);

    // Colour and vignette, and the LUT: the export against the preview's CPU path on the decoded source frame.
    for (t, clip, src_t) in [(0.5, a, 0.5), (1.5, b, 2.5)] {
        let (Ok(want), Ok(got)) = (source(src_t), export(t)) else {
            r.check(&format!("looks at {t} s: decoded"), false, "a frame didn't come");
            continue;
        };
        let clip = p.clip(clip).cloned().ok_or("lost a clip")?;
        let mut cpu = want.rgba.clone();
        let changed = render::process_rgba(&mut cpu, want.width, want.height, &clip, secs(t), (SRC_W, SRC_H), 1.0, &luts);
        r.check(&format!("looks at {t} s: the CPU path changes the picture"), changed, "");
        let (mean, worst) = difference(&cpu, &got.rgba);
        r.check(&format!("looks at {t} s: export matches the CPU path"), mean < 3.0 && worst < 16.0,
                format!("mean difference {mean:.2}, worst 8×8 block {worst:.1} (of 255)"));
    }
    if let Ok(f) = export(1.5) {
        // Independently of the render code: blue swapped to red, the counter and the square left where they were.
        check_pattern(r, "LUT 1.5 s (blue swapped to red)", &swap_red_blue(&f), 75, 0.0, 30.0);
    }

    // Multiply with keyframed opacity: the export against blend::blend_onto with the opacity at that frame.
    for (t, opacity) in [(2.0, 0.0), (2.5, 0.5 / 0.9), (2.9, 1.0)] {
        let (Ok(base), Ok(got)) = (source(t - 2.0), export(t)) else {
            r.check(&format!("blend at {t} s: decoded"), false, "a frame didn't come");
            continue;
        };
        let mut canvas = Image::from_rgba(base.width as usize, base.height as usize, &base.rgba);
        let flat: Vec<u8> = (0..base.width * base.height).flat_map(|_| [STILL_COLOUR[0], STILL_COLOUR[1], STILL_COLOUR[2], 255]).collect();
        let mut layer = Image::from_rgba(base.width as usize, base.height as usize, &flat);
        let k = opacity as f32;
        layer.px.iter_mut().for_each(|p| *p = p.map(|v| v * k));
        blend::blend_onto(&mut canvas, &layer, BlendMode::Multiply, (0, 0, base.width as usize, base.height as usize));
        let mut want = base.rgba.clone();
        canvas.write_rgba(&mut want);
        let (mean, worst) = difference(&want, &got.rgba);
        r.check(&format!("blend at {t} s (opacity {opacity:.2}): export matches"), mean < 3.0 && worst < 16.0,
                format!("mean difference {mean:.2}, worst 8×8 block {worst:.1}"));
        if t == 2.9 {
            let c = patch(got.width, got.height, &got.rgba, 160.0, 90.0);
            // Multiplying darkens: nothing brighter than either picture.
            r.check("multiply darkens", c[0] <= 185.0 && c[1] <= 45.0 && c[2] <= 45.0, format!("{} from (200, 40, 40) × {STILL_COLOUR:?}", show(c)));
        }
    }

    // The title fades in and out: its brightest pixel, early, in the middle and on its last frame.
    let brightest = |t: f64| export(t).map(|f| {
        let y0 = 140 * f.height as usize / SRC_H as usize;
        let y1 = 220 * f.height as usize / SRC_H as usize;
        f.rgba[y0 * f.width as usize * 4..y1 * f.width as usize * 4].chunks_exact(4).map(|p| p[0].min(p[1]).min(p[2])).max().unwrap_or(0)
    });
    match (brightest(3.0 + 1.0 / 30.0), brightest(3.5), brightest(4.0 - 1.0 / 30.0)) {
        (Ok(early), Ok(middle), Ok(last)) => {
            r.check("title fades in and out", middle >= 230 && early + 60 < middle && last + 60 < middle,
                    format!("brightest {early} at 3.03 s, {middle} at 3.5 s, {last} at 3.97 s"));
        }
        (a, b, c) => { r.check("title fades in and out", false, format!("{a:?} {b:?} {c:?}")); }
    }
    Ok(())
}

/// The mean difference per channel of two RGBA pictures the same size, and the worst 8×8 block's mean.
pub(super) fn difference(a: &[u8], b: &[u8]) -> (f64, f64) {
    if a.len() != b.len() || a.is_empty() { return (255.0, 255.0); }
    let (w, h) = (SRC_W as usize, a.len() / 4 / SRC_W as usize);
    let total: f64 = a.iter().zip(b).enumerate().filter(|(i, _)| i % 4 != 3).map(|(_, (x, y))| (*x as f64 - *y as f64).abs()).sum();
    let mean = total / (a.len() / 4 * 3) as f64;
    let mut worst: f64 = 0.0;
    for by in (0..h.saturating_sub(7)).step_by(8) {
        for bx in (0..w.saturating_sub(7)).step_by(8) {
            let mut s = 0.0;
            for y in by..by + 8 {
                for x in bx..bx + 8 {
                    let i = (y * w + x) * 4;
                    for c in 0..3 { s += (a[i + c] as f64 - b[i + c] as f64).abs(); }
                }
            }
            worst = worst.max(s / 192.0);
        }
    }
    (mean, worst)
}

fn swap_red_blue(f: &media::Frame) -> media::Frame {
    let mut g = f.clone();
    g.rgba.chunks_exact_mut(4).for_each(|p| p.swap(0, 2));
    g
}

// MARK: Proxies and reversed copies

fn proxy_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let maker = analysis::proxies::platform_maker();
    let traits = maker.traits(&made.files.video).map_err(|e| format!("{e:?}"))?;
    r.check("proxy: the source's size and rate", (traits.width, traits.height) == (SRC_W, SRC_H) && (traits.frames_per_second - 30.0).abs() < 0.01,
            format!("{traits:?}"));
    let out = folder.join("proxy.mov");
    let t = Instant::now();
    maker.make(&made.files.video, &traits, 320, &out, &analysis::job::Cancel::new(), &mut |_| {}).map_err(|e| format!("{e:?}"))?;
    r.check("proxy made", out.is_file(), format!("in {:.1} s", t.elapsed().as_secs_f64()));
    no_b_frames(r, &out);
    // No sound: the preview plays the original's sound with a proxy.
    if probe_check(r, &out, ProbeWant { kind: MediaKind::Video, seconds: 4.0, size: (320, 180), audio: false }).is_some() {
        let server = FrameServer::new();
        for t in [0.5, 2.5] {
            match exact_frame(&server, &out, t, 320, SRC_FPS) {
                Ok(f) => check_pattern(r, &format!("proxy {t} s"), &f, (t * 30.0) as u32, 0.0, 30.0),
                Err(e) => { r.check(&format!("proxy {t} s"), false, e); }
            }
        }
    }
    Ok(())
}

fn reverse_check(r: &mut Report, made: &Made) -> Result<(), String> {
    let item = win::item("pattern", &made.files.video, &made.video);
    let t = Instant::now();
    let copies = analysis::reverse::reverse_job(&item, made.files.video.clone(), &made.media).wait().map_err(|e| format!("{e:?}"))?;
    r.check("reversed copies made", copies.video.is_some() && copies.audio.is_some(), format!("{copies:?} in {:.1} s", t.elapsed().as_secs_f64()));
    if let Some(video) = &copies.video {
        no_b_frames(r, video);
        // The copy is timed against the file's whole length (its sound runs 10.7 ms past its picture), so that a
        // reversed clip reads it at `length − t`: its frames start that much after 0, on a 30 fps step.
        let length = made.video.duration.as_seconds();
        let shift = length - 4.0;
        let p = media::probe(video)?;
        r.check("reversed copy: probe", p.kind == MediaKind::Video && (p.width, p.height) == (SRC_W as i64, SRC_H as i64)
                && (p.duration.as_seconds() - length).abs() < 0.05,
                format!("{:?} {}×{}, {:.4} s, {:?} fps", p.kind, p.width, p.height, p.duration.as_seconds(), p.frame_rate.map(|f| f.per_second())));
        let server = FrameServer::new();
        for t in [0.5, 2.0, 3.5] {
            // The copy's frame j (from `shift + j/30`) is the original's frame 119 − j.
            let j = ((t - shift) * 30.0).floor() as u32;
            match settled_frame(&server, video, t) {
                Ok(f) => check_pattern(r, &format!("reversed {t} s"), &f, SRC_FRAMES - 1 - j, 0.0, 30.0),
                Err(e) => { r.check(&format!("reversed {t} s"), false, e); }
            }
        }
    }
    if let Some(audio) = &copies.audio {
        if probe_check(r, audio, ProbeWant::audio(made.video.duration.as_seconds())).is_some() {
            let (samples, rate) = read_sound(audio)?;
            let v = rms(&samples, rate, 0.5, 3.5);
            let want = TONE_LEVEL / 2f64.sqrt();
            r.check("reversed sound: the tone", (v - want).abs() < want * 0.15, format!("RMS {v:.4} (want {want:.3})"));
            let p = pitch(&samples, rate, 0.5, 3.5);
            r.check("reversed sound: pitch", (p - TONE_HZ).abs() < TONE_HZ * 0.03, format!("{p:.1} Hz"));
        }
    }
    Ok(())
}

/// The frame showing at `t` in a file whose frames aren't on the project's 30 fps grid: one that starts at or
/// before `t`, less than a frame before it.
fn settled_frame(server: &FrameServer, path: &Path, t: f64) -> Result<Arc<media::Frame>, String> {
    let started = Instant::now();
    let mut last = None;
    while started.elapsed() < Duration::from_secs(20) {
        if let Some(f) = server.frame(path, secs(t), false, SRC_W) {
            let at = f.time.as_seconds();
            if at <= t + 1e-6 && t - at < 1.0 / 30.0 { return Ok(f); }
            last = Some(at);
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    Err(format!("no frame covering {t} s came in 20 s (last given: {last:?})"))
}

// MARK: Subtitles and a recording

fn subtitles_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    use analysis::captions::{import_subtitles, parse_srt, write_srt, CaptionStyle, TimedCaption};
    let range = |a: f64, b: f64| TimeRange::new(secs(a), secs(b - a));
    let captions = vec![TimedCaption::new("Hello there", range(0.5, 1.5)), TimedCaption::new("Second line\nand more", range(2.0, 3.0))];
    let srt = write_srt(&captions);
    let back = parse_srt(&srt).map_err(|e| format!("{e:?}"))?;
    r.check("SRT round trip", back == captions, format!("{srt:?} → {back:?}"));
    // As other programs write it: Windows line ends, a byte-order mark, a stray blank line.
    let foreign = "\u{feff}1\r\n00:00:00,500 --> 00:00:01,500\r\nHello there\r\n\r\n\r\n2\r\n00:00:02,000 --> 00:00:03,000\r\nSecond line\r\nand more\r\n";
    let parsed = parse_srt(foreign).map_err(|e| format!("{e:?}"))?;
    r.check("SRT from another program", parsed == captions, format!("{parsed:?}"));

    let mut p = Project::new("Subtitles");
    p.settings.width = SRC_W as i64;
    p.settings.height = SRC_H as i64;
    p.settings.frame_rate = FrameRate::new(SRC_FPS as i64, 1);
    p.settings.size_chosen = true;
    import_subtitles(&mut p, &srt, &CaptionStyle::default())?;
    let on_track: Vec<String> = p.tracks.iter().flat_map(|t| &t.clips).filter_map(|c| c.title_text().map(String::from)).collect();
    r.check("subtitles on the timeline", on_track.len() == 2, format!("{on_track:?}"));
    let out = folder.join("export-subtitles.mp4");
    run_export(r, "subtitles export", ExportJob::start(p.clone(), made.media.clone(), out.clone(), ExportSettings::for_project(&p)))?;
    let server = FrameServer::new();
    let lit = |t: f64| exact_frame(&server, &out, t, SRC_W, SRC_FPS)
        .map(|f| f.rgba.chunks_exact(4).filter(|p| p[0] > 200 && p[1] > 200 && p[2] > 200).count());
    match (lit(1.0), lit(1.75), lit(2.5)) {
        (Ok(a), Ok(b), Ok(c)) => { r.check("subtitles shown when they should be", a > 100 && b == 0 && c > 100, format!("white pixels {a} at 1.0 s, {b} at 1.75 s, {c} at 2.5 s")); }
        (a, b, c) => { r.check("subtitles shown when they should be", false, format!("{a:?} {b:?} {c:?}")); }
    }
    Ok(())
}

/// A mono 16-bit WAV at 44.1 kHz, as a microphone might record.
fn mono_wav(seconds: f64, rate: u32, hz: f64, level: f64) -> Vec<u8> {
    let n = (seconds * rate as f64) as usize;
    let mut out = Vec::with_capacity(44 + n * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + n as u32 * 2).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    for v in [1u16, 1] { out.extend_from_slice(&v.to_le_bytes()); }
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    for v in [2u16, 16] { out.extend_from_slice(&v.to_le_bytes()); }
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(n as u32 * 2).to_le_bytes());
    for i in 0..n {
        let s = (level * (2.0 * std::f64::consts::PI * hz * i as f64 / rate as f64).sin() * 32767.0).round() as i16;
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

fn voice_over_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let (hz, level) = (700.0, 0.3);
    let path = made.media.join("voice-over.wav");
    std::fs::write(&path, mono_wav(1.5, 44_100, hz, level)).map_err(|e| e.to_string())?;
    let probe = probe_check(r, &path, ProbeWant::audio(1.5)).ok_or("the recording couldn't be read")?;
    let waves = media::waveform::Waveforms::new();
    if let Some(w) = wait_for(Duration::from_secs(30), || waves.waveform(&path)) {
        let (_, high) = w.peaks(TimeRange::new(secs(0.1), secs(1.3)), 4);
        r.check("voice-over waveform", high.iter().all(|&h| (h as f64 - level).abs() < 0.05), format!("{high:?}"));
    } else {
        r.check("voice-over waveform", false, "nothing within 30 s");
    }
    let mut p = Project::new("Voice-over");
    let item = win::item("voice-over", &path, &probe);
    let id = item.id;
    p.media.push(item);
    let track = p.add_track(TrackKind::Audio);
    p.insert(id, track, secs(1.0), PlaceMode::NearestFree, false).map_err(|e| format!("{e:?}"))?;
    let out = folder.join("export-voice-over.wav");
    audio_export(r, "voice-over export", &p, &made.media, &out, AudioExportSettings { format: AudioFormat::Wav, range: None, loudness_target: None })?;
    let (samples, rate) = read_sound(&out)?;
    let seconds = samples.len() as f64 / 2.0 / rate as f64;
    r.check("voice-over export: length", (seconds - 2.5).abs() < 0.02, format!("{seconds:.3} s"));
    let (before, during) = (rms(&samples, rate, 0.1, 0.95), rms(&samples, rate, 1.1, 2.4));
    let want = level / 2f64.sqrt();
    r.check("voice-over export: silent before, heard at 1–2.5 s", before < 0.005 && (during - want).abs() < want * 0.1,
            format!("RMS {before:.4} before, {during:.4} during (want {want:.3})"));
    let p = pitch(&samples, rate, 1.1, 2.4);
    r.check("voice-over export: pitch kept through 44.1 → 48 kHz", (p - hz).abs() < hz * 0.02, format!("{p:.1} Hz (want {hz})"));
    let right = (0..samples.len() / 2).map(|i| (samples[i * 2] - samples[i * 2 + 1]).abs()).fold(0.0f32, f32::max);
    r.check("voice-over export: mono in both ears", right < 0.01, format!("largest left–right difference {right:.4}"));
    Ok(())
}

