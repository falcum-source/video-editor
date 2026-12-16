//! The self-test's playback measurements (see self_test.rs): 4K H.264 and HEVC videos made here, then how long a
//! scrub takes to show a picture, how many frames come late while playing at 30 fps, and how far the sound card's
//! clock (which playback follows) drifts from real time. They are numbers for the report: each passes as long as
//! it could be measured; the detail says how it compares with its target.

use super::win::{pack, wait_for, write};
use super::*;
use crate::media::{self, FrameServer};
use editor_core::Time;
use std::time::Duration;
use windows::core::{GUID, HSTRING};
use windows::Win32::Media::MediaFoundation::*;

const W: u32 = 3840;
const H: u32 = 2160;
const FPS: u32 = 30;
const FRAMES: u32 = 4 * FPS;
/// The preview's usual width: decoders scale 4K down to it.
const PREVIEW_WIDTH: u32 = 1920;
/// Scrubbing should show a picture this fast.
const SCRUB_TARGET_MS: f64 = 100.0;

fn frame_time(n: u32) -> Time { Time(Time::PER_SECOND * n as i64 / FPS as i64) }

pub fn run_checks(folder: &Path, report: &mut Report) {
    let media = folder.join("media");
    let _ = std::fs::create_dir_all(&media);
    for (name, codec) in [("4k-h264.mp4", MFVideoFormat_H264), ("4k-hevc.mp4", MFVideoFormat_HEVC)] {
        report.group(&format!("playback: {name}"));
        let path = media.join(name);
        let made = report.step(&format!("write {name}"), |r| {
            let t = Instant::now();
            // SAFETY: Media Foundation calls on objects made here, on this thread (COM is up from `run_checks`).
            match unsafe { write_4k(&path, &codec) } {
                Ok(()) => {
                    let len = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
                    r.check(&format!("write {name}"), len > 10_000, format!("{W}×{H}, {len} bytes in {:.1} s", t.elapsed().as_secs_f64()));
                    Ok(len > 10_000)
                }
                // Not every Windows has an HEVC encoder (it comes from the Store's HEVC extension).
                Err(e) if codec == MFVideoFormat_HEVC => { r.skip(&format!("write {name}"), format!("no HEVC encoder here ({e})")); Ok(false) }
                Err(e) => Err(format!("{e}")),
            }
        }) == Some(true);
        if !made { continue; }
        report.step("scrub", |r| { scrub_check(r, &path, false); Ok(()) });
        report.step("scrub, warmed", |r| { scrub_check(r, &path, true); Ok(()) });
        report.step("scrub back and forth", |r| { scrub_around_check(r, &path); Ok(()) });
        // As the preview plays (decoded on the graphics chip, kept there), then with the pictures copied to memory,
        // then decoded on the processor (no hardware decoder).
        for how in [Decoding::Card, Decoding::Memory, Decoding::Processor] {
            report.step(&format!("play, {}", how.name()), |r| { play_check(r, &path, 1.0, FRAMES, how); Ok(()) });
            report.step(&format!("play backwards, {}", how.name()), |r| { play_check(r, &path, -1.0, FRAMES, how); Ok(()) });
        }
    }
    // Speeds (ramps reach these) and backwards on a 1080p file long enough to measure at 8×.
    report.group("playback: speeds (1080p H.264)");
    let path = media.join("1080-h264.mp4");
    let long = 12 * FPS;
    let made = report.step("write 1080-h264.mp4", |r| {
        // SAFETY: as for the 4K files above.
        unsafe { write_bars(&path, &MFVideoFormat_H264, 1920, 1080, long, None) }.map_err(|e| format!("{e}"))?;
        r.check("write 1080-h264.mp4", true, format!("1920×1080, {} s", long / FPS));
        Ok(())
    }).is_some();
    if made {
        for speed in [1.0, -1.0, 2.0, 4.0, 8.0, -4.0] {
            report.step(&format!("play at {speed}×"), |r| { play_check(r, &path, speed, long, Decoding::Memory); Ok(()) });
        }
    }
    // The owner's complaint: the preview lagging once a clip has effects. The preview's own drawing thread, as it
    // plays a 1080p clip with three effects and a look.
    if made {
        report.group("playback: effects (1080p, three effects and a look)");
        report.step("play with effects", |r| effects_play_check(r, &media, &path));
        report.step("program frame times", |r| { program_frame_times_check(r); Ok(()) });
        report.step("graded 4K clip", |r| { graded_4k_check(r); Ok(()) });
        report.group("export speed (1080p, three effects and a look)");
        report.step("export speed", |r| export_speed_check(r, folder, &media, &path));
        report.step("export frame times", |r| { export_frame_times_check(r); Ok(()) });
    }
    report.group("proxies (60 s of 4K)");
    let long_4k = media.join("4k-60s-h264.mp4");
    let made_long = report.step("write 4k-60s-h264.mp4", |r| {
        let t = Instant::now();
        // SAFETY: as for the 4K files above.
        unsafe { write_bars(&long_4k, &MFVideoFormat_H264, W, H, 60 * FPS, None) }.map_err(|e| format!("{e}"))?;
        r.check("write 4k-60s-h264.mp4", true, format!("{W}×{H}, 60 s in {:.1} s", t.elapsed().as_secs_f64()));
        Ok(())
    }).is_some();
    if made_long {
        report.step("proxy speed", |r| proxy_speed_check(r, folder, &long_4k));
        report.group("video memory (4K on four tracks)");
        report.step("video memory while playing", |r| video_memory_check(r, &media, &long_4k));
    }
    report.group("export: smart rendering");
    report.step("smart rendering", |r| smart_render_check(r, folder));
    report.step("smart rendering, partly encoded", |r| {
        smart_mixed_check(r, folder, &folder.join("media").join("pattern.mp4"), crate::export::Codec::H264, "smart mixed")
    });
    // The same with HEVC, where Windows has an HEVC encoder (from the Store's extension; GitHub's machine has none).
    let hevc = folder.join("media").join("smart-hevc.mp4");
    // SAFETY: Media Foundation calls on objects made there, on this thread.
    match unsafe { write_bars(&hevc, &MFVideoFormat_HEVC, 640, 360, 4 * FPS, Some(2 * FPS)) } {
        Ok(()) => { report.step("smart rendering, partly encoded, HEVC", |r| smart_mixed_check(r, folder, &hevc, crate::export::Codec::Hevc, "smart mixed HEVC")); }
        Err(e) => report.skip("smart mixed HEVC", format!("no HEVC encoder here ({e})")),
    }
    report.group("playback: clock");
    report.step("sound clock drift", |r| { drift_check(r); Ok(()) });
}

/// A frame of moving bars, NV12, `W`×`H`: every frame differs, so the encoder can't skip any.
fn bars_nv12(n: u32, w: u32, h: u32) -> Vec<u8> {
    let (w, h) = (w as usize, h as usize);
    let mut out = vec![128u8; w * h * 3 / 2];
    let shift = n as usize * 24;
    for y in 0..h {
        let row = &mut out[y * w..(y + 1) * w];
        for (x, v) in row.iter_mut().enumerate() { *v = if ((x + shift) / 240 + y / 270).is_multiple_of(2) { 200 } else { 40 }; }
    }
    out
}

/// `FRAMES` frames of 4K at `FPS`, picture only, in `codec`.
unsafe fn write_4k(path: &Path, codec: &GUID) -> windows::core::Result<()> { write_bars(path, codec, W, H, FRAMES, None) }

/// `frames` frames of moving bars, `w`×`h` at `FPS`, picture only, in `codec`.
/// `key_every`: frames between key frames, when the encoder should be told.
unsafe fn write_bars(path: &Path, codec: &GUID, w: u32, h: u32, frames: u32, key_every: Option<u32>) -> windows::core::Result<()> {
    write_bars_at(path, codec, w, h, frames, key_every, FPS)
}

/// As `write_bars`, at `fps` frames a second.
unsafe fn write_bars_at(path: &Path, codec: &GUID, w: u32, h: u32, frames: u32, key_every: Option<u32>, fps: u32) -> windows::core::Result<()> {
    write_nv12_at(path, codec, w, h, frames, key_every, fps, |n| bars_nv12(n, w, h))
}

/// `frames` frames of video-range NV12 pictures (`picture(n)`) at `fps`, in `codec`.
#[allow(clippy::too_many_arguments)]
unsafe fn write_nv12_at(path: &Path, codec: &GUID, w: u32, h: u32, frames: u32, key_every: Option<u32>, fps: u32,
                        picture: impl Fn(u32) -> Vec<u8>) -> windows::core::Result<()> {
    let _ = std::fs::remove_file(path);
    let mut attributes = None;
    MFCreateAttributes(&mut attributes, 1)?;
    let attributes = attributes.ok_or_else(windows::core::Error::empty)?;
    attributes.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4)?;
    let sink = MFCreateSinkWriterFromURL(&HSTRING::from(path), None, &attributes)?;
    let video_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
        let t = MFCreateMediaType()?;
        t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
        t.SetUINT64(&MF_MT_FRAME_SIZE, pack(w, h))?;
        t.SetUINT64(&MF_MT_FRAME_RATE, pack(fps, 1))?;
        t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
        t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        Ok(t)
    };
    let out = video_type(codec)?;
    out.SetUINT32(&MF_MT_AVG_BITRATE, 40_000_000)?;
    if let Some(n) = key_every { out.SetUINT32(&MF_MT_MAX_KEYFRAME_SPACING, n)?; }
    let stream = sink.AddStream(&out)?;
    let input = video_type(&MFVideoFormat_NV12)?;
    input.SetUINT32(&MF_MT_DEFAULT_STRIDE, w)?;
    sink.SetInputMediaType(stream, &input, None)?;
    sink.BeginWriting()?;
    let hns = |n: u32| (n as u64 * 10_000_000 / fps as u64) as i64;
    for n in 0..frames { write(&sink, stream, &picture(n), hns(n), hns(n + 1) - hns(n))?; }
    sink.Finalize()
}

/// The median and the worst of some times in ms.
fn spread(mut ms: Vec<f64>) -> (f64, f64) {
    if ms.is_empty() { return (f64::NAN, f64::NAN); }
    ms.sort_by(f64::total_cmp);
    (ms[ms.len() / 2], ms[ms.len() - 1])
}

/// Jumps around the file while paused: how long until a picture changes on screen (the nearest key frame,
/// shown at once) and until the exact frame asked for is there.
fn scrub_check(r: &mut Report, path: &Path, warm: bool) {
    let server = FrameServer::new();
    // The decoder opened first (opening a file is a one-off, not part of scrubbing).
    let opened = Instant::now();
    if wait_for(Duration::from_secs(30), || server.frame(path, Time::ZERO, false, PREVIEW_WIDTH).filter(|f| f.time == Time::ZERO)).is_none() {
        r.check("scrub", false, "the first frame never came");
        return;
    }
    let open_ms = opened.elapsed().as_secs_f64() * 1000.0;
    if warm {
        // As the preview does when a file first shows: small pictures through it, in the background. Scrubbing is
        // measured once they are made (an editor has the file on screen for a while before scrubbing it).
        server.warm(path, frame_time(FRAMES));
        std::thread::sleep(Duration::from_secs(4));
    }
    let (mut first, mut exact) = (vec![], vec![]);
    let mut steps: Vec<String> = vec![];
    for n in [102u32, 27, 78, 51, 117, 9, 66] {
        let want = frame_time(n);
        let start = Instant::now();
        let mut shown = None;
        loop {
            let f = server.frame(path, want, false, PREVIEW_WIDTH);
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            // A picture of about the moment asked for (within half a second): what the eye takes as the answer.
            if shown.is_none() && f.as_ref().is_some_and(|f| (f.time - want).0.abs() <= Time::PER_SECOND / 2) { shown = Some(ms); }
            if f.as_ref().is_some_and(|f| f.time == want) {
                first.push(shown.unwrap_or(ms));
                exact.push(ms);
                if let Some(t) = media::stats().last_scrub {
                    steps.push(format!("[jump {:.0}, first decoded {:.0}, stand-in {:.0}, exact {:.0} ms, {} decoded]",
                                       t.seek_ms, t.first_sample_ms, t.stand_in_ms, t.exact_ms, t.samples));
                }
                break;
            }
            if ms > 10_000.0 { break; }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    let (f_med, f_max) = spread(first);
    let (e_med, e_max) = spread(exact);
    let m = media::stats();
    r.check(&format!("scrub{}: first picture", if warm { ", warmed" } else { "" }), f_med.is_finite(),
            format!("median {f_med:.0} ms, worst {f_max:.0} ms (target under {SCRUB_TARGET_MS:.0} ms{})",
                    if f_med <= SCRUB_TARGET_MS { ", met" } else { ", NOT met" }));
    r.check(&format!("scrub{}: where the time goes", if warm { ", warmed" } else { "" }), !steps.is_empty(), steps.join(" "));
    r.check(&format!("scrub{}: exact frame", if warm { ", warmed" } else { "" }), e_med.is_finite(),
            format!("median {e_med:.0} ms, worst {e_max:.0} ms; opening the file took {open_ms:.0} ms; {} on the graphics chip, {} on the processor",
                    m.gpu_decoders, m.cpu_decoders));
}

/// Scrubbing back and forth near one place, as an editor finds a cut: a picture is shown, a moment later the
/// frames a few either side are asked for. How long each takes to show its own picture, and how many pictures
/// that decoded (the ones around a scrub are decoded while nothing else is asked, so none should be).
fn scrub_around_check(r: &mut Report, path: &Path) {
    let server = FrameServer::new();
    let centre = FRAMES / 2;
    if wait_for(Duration::from_secs(30), || server.frame(path, frame_time(centre), false, PREVIEW_WIDTH).filter(|f| f.time == frame_time(centre))).is_none() {
        r.check("scrub back and forth", false, "the first picture never came");
        return;
    }
    // A moment on the picture, as an editor looks at it (4K decodes slowly on GitHub's machine).
    std::thread::sleep(Duration::from_millis(1500));
    let before = media::stats();
    let mut ms = vec![];
    for d in [3i32, -2, 5, -6, 1, -1, 7, -8, 4, -3] {
        let n = (centre as i32 + d) as u32;
        let t = Instant::now();
        if wait_for(Duration::from_secs(10), || server.frame(path, frame_time(n), false, PREVIEW_WIDTH).filter(|f| f.time == frame_time(n))).is_none() {
            r.check("scrub back and forth", false, format!("frame {n} never came"));
            return;
        }
        ms.push(t.elapsed().as_secs_f64() * 1000.0);
        std::thread::sleep(Duration::from_millis(80));
    }
    let decoded = media::stats().frames_decoded.saturating_sub(before.frames_decoded);
    let (median, worst) = spread(ms);
    r.check("scrub back and forth", worst < 50.0,
            format!("10 frames up to 8 either side: median {median:.0} ms, worst {worst:.0} ms to the exact picture; {decoded} pictures decoded meanwhile"));
}

/// Where the preview's pictures are decoded and kept, in a playback check.
#[derive(Clone, Copy, PartialEq)]
enum Decoding {
    /// On the graphics chip, the pictures left there for the card renderer (what the app does when it can).
    Card,
    /// On the graphics chip, each picture copied into memory (the processor renderer's way).
    Memory,
    /// On the processor (`DESTINOVA_DECODE=cpu`): a computer without a hardware decoder.
    Processor,
}

impl Decoding {
    fn name(self) -> &'static str {
        match self { Decoding::Card => "kept on the card", Decoding::Memory => "copied to memory", Decoding::Processor => "decoded on the processor" }
    }
}

/// A Direct3D 12 device for pictures kept on the card, made once (as the window's would be).
fn card_device() -> Option<&'static wgpu::Device> {
    static DEVICE: std::sync::OnceLock<Option<wgpu::Device>> = std::sync::OnceLock::new();
    DEVICE.get_or_init(|| {
        // On the decoders' chip, as a window there would be; else wherever the app's renderer would go.
        match crate::media::CardShare::device_on_decoders_chip() {
            Ok(d) => {
                log("note: the device for pictures kept on the card: on the decoders' graphics chip");
                Some(d)
            }
            Err(why) => {
                let r = crate::render::gpu::headless(true).ok()?;
                log(&format!("note: no device on the decoders' chip ({why}); the renderer's instead: {:?}", r.adapter));
                Some(r.device().clone())
            }
        }
    }).as_ref()
}

/// Processor time this process has used, in seconds (all its threads).
fn cpu_seconds() -> f64 {
    use windows::Win32::Foundation::FILETIME;
    use windows::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes};
    let (mut created, mut ended, mut kernel, mut user) = (FILETIME::default(), FILETIME::default(), FILETIME::default(), FILETIME::default());
    // SAFETY: out-pointers to locals, for this process.
    let _ = unsafe { GetProcessTimes(GetCurrentProcess(), &mut created, &mut ended, &mut kernel, &mut user) };
    let s = |t: FILETIME| ((t.dwHighDateTime as u64) << 32 | t.dwLowDateTime as u64) as f64 / 1e7;
    s(kernel) + s(user)
}

/// Plays the file for its length as the preview does (asking each screen refresh for the frame the clock is in):
/// how many frames' own pictures never came while the clock was in them, and how much processor time it took.
fn play_check(r: &mut Report, path: &Path, speed: f64, frames_in_file: u32, how: Decoding) {
    let name = if how == Decoding::Memory { format!("play at {speed}× (30 fps out)") } else { format!("play at {speed}× (30 fps out, {})", how.name()) };
    let server = FrameServer::new();
    if how == Decoding::Card {
        let Some(device) = card_device() else {
            r.skip(&name, "no graphics device for the pictures here");
            return;
        };
        if let Err(why) = server.send_to_card_or_why(device) {
            r.skip(&name, format!("pictures can't stay on this graphics card: {why}"));
            return;
        }
    }
    if how == Decoding::Processor { std::env::set_var("DESTINOVA_DECODE", "cpu"); }
    let result = play(&server, path, speed, frames_in_file);
    std::env::remove_var("DESTINOVA_DECODE");
    let Some(p) = result else {
        r.check(&name, false, "the first frame never came");
        return;
    };
    let share = if p.frames > 0 { p.late as f64 * 100.0 / p.frames as f64 } else { 100.0 };
    let on_card = if how == Decoding::Card { format!("; {} of {} pictures shown from the card", p.on_card, p.shown) } else { String::new() };
    r.check(&name, p.frames > 0 && (how != Decoding::Card || p.on_card > 0),
            format!("{} of {} frames late ({share:.1}%); processor {:.0}% of one core; {} pictures decoded ({:.0} a second); {} jumps; {} on the graphics chip, {} on the processor{on_card}",
                    p.late, p.frames, p.cpu * 100.0 / p.seconds, p.decoded, p.decoded as f64 / p.seconds, p.seeks, p.gpu_decoders, p.cpu_decoders));
}

/// What playing a file measured.
struct Played { late: u32, frames: u32, decoded: u64, seeks: u64, seconds: f64, cpu: f64, shown: u32, on_card: u32, gpu_decoders: usize, cpu_decoders: usize }

fn play(server: &FrameServer, path: &Path, speed: f64, frames_in_file: u32) -> Option<Played> {
    let length = frames_in_file as f64 / FPS as f64;
    // Forwards from the start, backwards from the last frame.
    let first = if speed < 0.0 { frames_in_file - 1 } else { 0 };
    wait_for(Duration::from_secs(30), || server.frame(path, frame_time(first), true, PREVIEW_WIDTH).filter(|f| f.time == frame_time(first)))?;
    let before = media::stats();
    let cpu_before = cpu_seconds();
    let start = Instant::now();
    let (mut late, mut frames, mut current, mut got) = (0u32, 0u32, u64::MAX, false);
    let (mut shown, mut on_card) = (0u32, 0u32);
    // The output plays at FPS; each output frame shows the file's picture `speed` frames on.
    let playing_for = (length / speed.abs() - 0.1).max(0.2);
    while start.elapsed().as_secs_f64() < playing_for {
        let out = (start.elapsed().as_secs_f64() * FPS as f64) as u64;
        let source = (first as f64 + out as f64 * speed).clamp(0.0, frames_in_file as f64 - 1.0) as u32;
        let want = frame_time(source);
        let picture = server.frame(path, want, true, PREVIEW_WIDTH).filter(|f| f.time == want);
        let on_time = picture.is_some();
        if out != current {
            if current != u64::MAX { frames += 1; if !got { late += 1; } }
            current = out;
            got = on_time;
            if let Some(f) = &picture {
                shown += 1;
                if f.card.is_some() { on_card += 1; }
            }
        } else {
            got |= on_time;
        }
        // About a 240 Hz screen: frequent enough not to miss a frame's window.
        std::thread::sleep(Duration::from_millis(4));
    }
    let seconds = start.elapsed().as_secs_f64();
    let cpu = cpu_seconds() - cpu_before;
    let m = media::stats();
    Some(Played { late, frames, decoded: m.frames_decoded.saturating_sub(before.frames_decoded), seeks: m.seeks.saturating_sub(before.seeks),
                  seconds, cpu, shown, on_card, gpu_decoders: m.gpu_decoders, cpu_decoders: m.cpu_decoders })
}

/// The 60 s 4K file made into a proxy (1280 long) as the app does it (decoded, shrunk and encoded on the graphics
/// chip when there is one), then through memory as before (`DESTINOVA_PROXY=processor`), for the comparison.
fn proxy_speed_check(r: &mut Report, folder: &Path, source: &Path) -> Result<(), String> {
    use crate::analysis::proxies::{platform_maker, ProxyPolicy};
    let maker = platform_maker();
    let traits = maker.traits(source).map_err(|e| e.to_string())?;
    let mut lines = vec![];
    for (what, env) in [("on the graphics chip", None), ("through memory (as before)", Some("processor"))] {
        match env { Some(v) => std::env::set_var("DESTINOVA_PROXY", v), None => std::env::remove_var("DESTINOVA_PROXY") }
        let out = folder.join(format!("proxy-speed-{}.mp4", lines.len()));
        let started = Instant::now();
        let made = maker.make(source, &traits, ProxyPolicy::LONG_SIDE, &out, &crate::analysis::job::Cancel::new(), &mut |_| {});
        std::env::remove_var("DESTINOVA_PROXY");
        let took = started.elapsed().as_secs_f64();
        let size = std::fs::metadata(&out).map(|m| m.len()).unwrap_or(0);
        let line = match made {
            Ok(()) => format!("{what}: {took:.1} s for 60 s ({:.0} frames a second, {:.1}× real time), {} KB",
                              60.0 * FPS as f64 / took, 60.0 / took, size / 1024),
            Err(e) => format!("{what}: failed ({e})"),
        };
        r.check(&format!("proxy {what}"), size > 0, line.clone());
        lines.push(line);
    }
    log(&format!("proxy speed: {}", lines.join("; ")));
    Ok(())
}

/// Plays the 60 s 4K file on four tracks at once (each a quarter of the frame, with a blur) through the preview's
/// drawing thread, reading this app's use of the card's memory from Windows each second: where it starts, its
/// peak, where it ends, and whether it kept growing (the last 10 s against seconds 10–20). Seconds:
/// `DESTINOVA_SELFTEST_VRAM_SECONDS` (60; the file loops on the timeline past that).
fn video_memory_check(r: &mut Report, media_dir: &Path, path: &Path) -> Result<(), String> {
    use crate::export::plan::Timeline;
    use crate::ui::program::{build_layers, Canvas, Key, Program, Scene, Shown};
    use editor_core::{FrameRate, PlaceMode, Project, TrackKind};
    use std::sync::Arc;
    let seconds: u64 = std::env::var("DESTINOVA_SELFTEST_VRAM_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(60).max(25);
    let probe = media::probe(path)?;
    let mut p = Project::new("Video memory");
    (p.settings.width, p.settings.height, p.settings.frame_rate) = (1920, 1080, FrameRate::new(FPS as i64, 1));
    p.settings.size_chosen = true;
    let item = super::win::item("4k", path, &probe);
    let id = item.id;
    p.media.push(item);
    let mut tracks: Vec<_> = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).map(|t| t.id).collect();
    while tracks.len() < 4 { tracks.push(p.add_track(TrackKind::Video)); }
    let key = |v: f64| serde_json::json!({"value": v, "keyframes": []});
    for (n, track) in tracks.iter().take(4).enumerate() {
        let mut at = Time::ZERO;
        // Back to back until the play is covered.
        while at.as_seconds() < seconds as f64 + 1.0 {
            let clip = p.insert(id, *track, at, PlaceMode::NearestFree, false).map_err(|e| format!("place: {e:?}"))?;
            p.adjust(clip.id, |c| {
                c.transform.scale = 0.5;
                c.transform.x = if n % 2 == 0 { -0.25 } else { 0.25 };
                c.transform.y = if n < 2 { -0.25 } else { 0.25 };
                c.effects = vec![serde_json::json!({"id": editor_core::Id::new(), "kind": "gaussianBlur", "enabled": true,
                                                    "parameters": {"radius": key(4.0)}})];
            }).map_err(|e| format!("adjust: {e:?}"))?;
            at = clip.end();
        }
    }
    let project = Arc::new(p);
    let timeline = Arc::new(Timeline::new(&project));
    let server = FrameServer::new();
    let mut program = Program::new(Arc::new(|| {}));
    let canvas = Canvas { width: PREVIEW_WIDTH / 2, height: PREVIEW_WIDTH / 2 * 9 / 16, frame: project.frame() };
    let at = |n: u64| Time(Time::PER_SECOND * n as i64 / FPS as i64);
    let memory = || media::video_memory().map(|(used, _)| used);
    let before = memory();
    let mut samples: Vec<u64> = vec![];
    let (mut late, mut frames, mut current, mut got) = (0u32, 0u32, u64::MAX, false);
    let mut pool_peak = 0u64;
    let start = Instant::now();
    while start.elapsed().as_secs() < seconds {
        let out = (start.elapsed().as_secs_f64() * FPS as f64) as u64;
        let t = at(out);
        let layers = build_layers(&project, &timeline, t, media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let k = Key::new(t, 1, canvas, &layers);
        let scene = Scene { project: project.clone(), timeline: timeline.clone(), folder: media_dir.to_path_buf(), layers, canvas,
                            time: t, read_back: false };
        let on_time = matches!(program.show(k, || scene), Shown::Ready(_));
        if out != current {
            if current != u64::MAX { frames += 1; if !got { late += 1; } }
            // Once a second: what the app has on the card.
            if out.is_multiple_of(FPS as u64) {
                if let Some(m) = memory() { samples.push(m); }
                if let Some(info) = program.renderer() { pool_peak = pool_peak.max(info.pool.0); }
            }
            current = out;
            got = on_time;
        } else {
            got |= on_time;
        }
        std::thread::sleep(Duration::from_millis(4));
    }
    let mb = |b: u64| b as f64 / (1 << 20) as f64;
    let renderer = program.renderer().unwrap_or_default();
    let detail = match (before, samples.is_empty()) {
        (Some(b), false) => {
            let mean = |s: &[u64]| s.iter().sum::<u64>() as f64 / s.len().max(1) as f64;
            let early = mean(&samples[10.min(samples.len() - 1)..20.min(samples.len())]);
            let late_part = mean(&samples[samples.len().saturating_sub(10)..]);
            let peak = samples.iter().copied().max().unwrap_or(0);
            format!("before {:.0} MB, peak {:.0} MB, end {:.0} MB; seconds 10–20 {:.0} MB against the last 10 s {:.0} MB ({:+.0} MB{})",
                    mb(b), mb(peak), mb(*samples.last().unwrap_or(&0)), early / (1 << 20) as f64, late_part / (1 << 20) as f64,
                    (late_part - early) / (1 << 20) as f64, if late_part - early > 64.0 * (1 << 20) as f64 { ", STILL GROWING" } else { ", steady" })
        }
        _ => "Windows didn't say (no hardware graphics card)".into(),
    };
    r.check("video memory while playing", true,
            format!("{seconds} s, 4K on four tracks: {detail}; the renderer's own pictures at most {:.0} MB; {late} of {frames} frames late; drawn on the {}",
                    mb(pool_peak), renderer.name));
    Ok(())
}

/// The export's own costs on this PC's card, encoder aside: drawing a frame and reading it back as NV12, at 1080p
/// and 4K with no effects, three, and three with a Lumetri grade. Exports hand frames to the encoder on the card
/// where they can (export/windows_card_out.rs), skipping the read-back: what is left is the drawing.
fn export_frame_times_check(r: &mut Report) {
    let Some(mut card) = crate::render::gpu::headless(false).ok() else {
        r.skip("export frame times", "no graphics card here");
        return;
    };
    for size in [(1920u32, 1080u32), (3840, 2160)] {
        for (effects, grade) in [(0, false), (3, false), (3, true)] {
            let (draw, read, all) = crate::export::measure_export(&mut card, size, effects, grade, 30);
            r.check(&format!("export frame time {}×{}, {effects} effects{}", size.0, size.1, if grade { " and a grade" } else { "" }), true,
                    format!("drawing {draw:.1} ms, reading back {read:.1} ms: {:.0} frames a second with the read-back, {:.0} without",
                            1000.0 / all.max(0.001), 1000.0 / draw.max(0.001)));
        }
    }
}

/// A 4K clip with the whole Lumetri grade (tone, look, creative and sharpen, every curve, wheels, an HSL secondary
/// with a blurred key, vignette) drawn as the program monitor draws it, at 4K (paused) and at the playing size:
/// frame times, and the processor's part before the card draws (it should be nothing: the picture never passes
/// through the processor).
fn graded_4k_check(r: &mut Report) {
    let mut card = crate::render::gpu::headless(false).ok();
    if let Some(g) = card.as_mut() { g.shrink_before_effects = true; }
    let on = if card.is_some() { "graphics card" } else { "processor (no graphics card here)" };
    for (canvas, what) in [((3840u32, 2160u32), "paused, 4K"), ((1920, 1080), "playing, drawn at 1920")] {
        let (mean, p95, late, prep) = crate::ui::program::measure_frame_times(card.as_mut(), canvas, 0, true, 30);
        r.check(&format!("graded 4K clip, {what}"), true,
                format!("mean {mean:.1} ms, 95th percentile {p95:.1} ms, {:.0}% of frames over 33 ms; the processor's part {prep:.1} ms; on the {on}",
                        late * 100.0));
    }
}

/// The Program monitor's frame times on this PC's card (as the preview's renderer: pictures shrunk before their
/// effects, large blurs made small), drawing newly decoded pictures at 1080p and 4K with none, one and three
/// effects, and three with a Lumetri grade: mean, 95th percentile, and frames over 1/30 s.
fn program_frame_times_check(r: &mut Report) {
    let mut card = crate::render::gpu::headless(false).ok();
    if let Some(g) = card.as_mut() { g.shrink_before_effects = true; }
    let on = if card.is_some() { "graphics card" } else { "processor (no graphics card here)" };
    for size in [(1920u32, 1080u32), (3840, 2160)] {
        for (effects, grade) in [(0, false), (1, false), (3, false), (3, true)] {
            let (mean, p95, late) = {
                let (m, p, l, _) = crate::ui::program::measure_frame_times(card.as_mut(), size, effects, grade, 30);
                (m, p, l)
            };
            r.check(&format!("program frame time {}×{}, {effects} effects{}", size.0, size.1, if grade { " and a grade" } else { "" }), true,
                    format!("mean {mean:.1} ms, 95th percentile {p95:.1} ms, {:.0}% of frames over 33 ms, on the {on}", late * 100.0));
        }
    }
}

/// A 1080p, 30 fps project of `path` (from its start) with three effects (blur, vignette, film grain) and a look
/// (exposure, saturation, a built-in LUT): what the playback and export speed checks use.
fn effects_project(path: &Path) -> Result<editor_core::Project, String> {
    use editor_core::{FrameRate, PlaceMode, Project};
    let probe = media::probe(path)?;
    let mut p = Project::new("Effects");
    (p.settings.width, p.settings.height, p.settings.frame_rate) = (1920, 1080, FrameRate::new(FPS as i64, 1));
    p.settings.size_chosen = true;
    let item = super::win::item("bars", path, &probe);
    let id = item.id;
    p.media.push(item);
    let track = p.tracks[0].id;
    let clip = p.insert(id, track, Time::ZERO, PlaceMode::NearestFree, false).map_err(|e| format!("place: {e:?}"))?;
    let key = |v: f64| serde_json::json!({"value": v, "keyframes": []});
    p.adjust(clip.id, |c| {
        c.effects = vec![
            serde_json::json!({"id": editor_core::Id::new(), "kind": "gaussianBlur", "enabled": true, "parameters": {"radius": key(8.0)}}),
            serde_json::json!({"id": editor_core::Id::new(), "kind": "vignette", "enabled": true, "parameters": {"intensity": key(0.8), "radius": key(1.0)}}),
            serde_json::json!({"id": editor_core::Id::new(), "kind": "filmGrain", "enabled": true, "parameters": {"amount": key(0.4), "size": key(1.5)}}),
        ];
        c.color = serde_json::json!({"exposure": 0.3, "saturation": 1.2, "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.7}});
    }).map_err(|e| format!("effects: {e:?}"))?;
    Ok(p)
}

/// The effects project exported from its start, three ways: on the card with the graphics chip's encoder (as the
/// app does when it can), on the card with Windows' own (processor) encoder, and drawn on the processor. Frames a
/// second each, and what a 60 s export would take at that speed.
fn export_speed_check(r: &mut Report, folder: &Path, media_dir: &Path, path: &Path) -> Result<(), String> {
    use crate::export::{EncodeOptions, ExportJob, ExportSettings};
    let project = effects_project(path)?;
    // Encoded, not copied (effects aren't copyable anyway).
    std::env::set_var("DESTINOVA_SMART_RENDER", "off");
    let mut lines = vec![];
    // (what, renderer, the graphics chip's encoder, seconds exported): the processor gets fewer, it is slow.
    for (what, renderer, hardware, seconds) in [("card + graphics-chip encoder", None, true, 10.0),
                                                ("card + processor encoder", None, false, 10.0),
                                                ("processor + graphics-chip encoder", Some("cpu"), true, 3.0)] {
        match renderer { Some(v) => std::env::set_var("DESTINOVA_RENDERER", v), None => std::env::remove_var("DESTINOVA_RENDERER") }
        let settings = ExportSettings { range: Some(editor_core::TimeRange::new(Time::ZERO, Time::seconds(seconds))),
                                        ..ExportSettings::for_project(&project) };
        let out = folder.join(format!("export-speed-{}.mp4", lines.len()));
        let started = Instant::now();
        let options = EncodeOptions { hardware, ..EncodeOptions::default() };
        let job = ExportJob::start_with(project.clone(), media_dir.to_path_buf(), out, settings, options);
        let result = loop {
            if let Some(result) = job.is_done() { break result; }
            if started.elapsed() > Duration::from_secs(600) { job.cancel(); break Err("didn't finish within 10 minutes".into()); }
            std::thread::sleep(Duration::from_millis(20));
        };
        std::env::remove_var("DESTINOVA_RENDERER");
        let took = started.elapsed().as_secs_f64();
        let frames = seconds * FPS as f64;
        let line = match result {
            Ok(()) => format!("{what}: {:.1} frames a second, a 60 s export in {:.0} s ({})", frames / took, 60.0 * FPS as f64 / (frames / took),
                              job.encoder().unwrap_or_default()),
            Err(e) => format!("{what}: failed ({e})"),
        };
        r.check(&format!("export speed: {what}"), true, line.clone());
        lines.push(line);
    }
    std::env::remove_var("DESTINOVA_SMART_RENDER");
    log(&format!("export speed: {}", lines.join("; ")));
    Ok(())
}

/// Plays `path` (1080p, 30 fps) for 4 s in a 1080p project as the preview does when a clip has effects: each screen
/// refresh builds the frame's layers from what is decoded, asks the preview's drawing thread for the frame (on the
/// graphics card when there is one, else the processor) and has the next frames drawn ahead. A frame is late when
/// its own drawing never showed while the clock was in it.
fn effects_play_check(r: &mut Report, media_dir: &Path, path: &Path) -> Result<(), String> {
    use crate::export::plan::Timeline;
    use crate::ui::program::{build_layers, Canvas, Key, Program, Scene, Shown};
    use std::sync::Arc;
    let project = Arc::new(effects_project(path)?);
    let timeline = Arc::new(Timeline::new(&project));
    let server = FrameServer::new();
    let mut program = Program::new(Arc::new(|| {}));
    // While playing the preview draws full frames at half its width (960 for a 1920 preview), from pictures decoded
    // that size.
    let canvas = Canvas { width: PREVIEW_WIDTH / 2, height: PREVIEW_WIDTH / 2 * 9 / 16, frame: project.frame() };
    let at = |n: u64| Time(Time::PER_SECOND * n as i64 / FPS as i64);
    let scene = |t: Time, layers| Scene { project: project.clone(), timeline: timeline.clone(), folder: media_dir.to_path_buf(),
                                          layers, canvas, time: t, read_back: false };
    // The first frame decoded and drawn before the clock starts, as when play is pressed on a frame on screen.
    let first = wait_for(Duration::from_secs(30), || {
        let layers = build_layers(&project, &timeline, at(0), media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let ready = layers.iter().all(|l| l.picture.as_ref().is_some_and(|f| f.time == at(0)));
        let k = Key::new(at(0), 1, canvas, &layers);
        match program.show(k, || scene(at(0), layers)) { Shown::Ready(_) if ready => Some(()), _ => None }
    });
    if first.is_none() { r.check("play with effects", false, "the first frame was never drawn"); return Ok(()); }
    let start = Instant::now();
    let (mut late, mut frames, mut current, mut got) = (0u32, 0u32, u64::MAX, false);
    while start.elapsed().as_secs_f64() < 4.0 {
        let out = (start.elapsed().as_secs_f64() * FPS as f64) as u64;
        let t = at(out);
        let layers = build_layers(&project, &timeline, t, media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let exact = layers.iter().all(|l| l.picture.as_ref().is_some_and(|f| f.time == l.clip.source_time(t)));
        let k = Key::new(t, 1, canvas, &layers);
        let on_time = exact && matches!(program.show(k, || scene(t, layers)), Shown::Ready(_));
        // The next frames, from what reading ahead has decoded, as the preview draws them ahead.
        for n in 1..=4 {
            let ahead = at(out + n);
            let layers = build_layers(&project, &timeline, ahead, media_dir, true, &mut |f: &Path, s: Time, _| server.cached(f, s, canvas.width));
            if layers.iter().all(|l| l.picture.is_some()) {
                let k = Key::new(ahead, 1, canvas, &layers);
                program.prepare(k, || scene(ahead, layers));
            }
        }
        if out != current {
            if current != u64::MAX { frames += 1; if !got { late += 1; } }
            current = out;
            got = on_time;
        } else {
            got |= on_time;
        }
        std::thread::sleep(Duration::from_millis(4));
    }
    let share = if frames > 0 { late as f64 * 100.0 / frames as f64 } else { 100.0 };
    let info = program.renderer().unwrap_or_default();
    r.check("play with effects (30 fps out)", frames > 0,
            format!("{late} of {frames} frames late ({share:.1}%); drawn on the {}{}, the last frame in {:.1} ms ({}×{})",
                    info.name, info.why.map(|w| format!(" ({w})")).unwrap_or_default(), info.last.as_secs_f64() * 1000.0,
                    canvas.width, canvas.height));
    Ok(())
}

/// The self-test's project (video, sound, a title, a still, a transition, a sped-up clip) repeated back to back to
/// `DESTINOVA_SELFTEST_LONG_PLAY_SECONDS` (600) and played through as the preview plays it: the picture is the frame
/// the sound clock is in, drawn on the preview's drawing thread with the next frames drawn ahead. Reports late
/// frames over the whole run and minute by minute, the sound clock against real time, how long the picture stayed
/// behind the sound at worst, and the app's memory from start to end (whether it kept growing).
pub fn long_play_check(report: &mut Report, project: &editor_core::Project, media_dir: &Path) {
    let seconds: f64 = std::env::var("DESTINOVA_SELFTEST_LONG_PLAY_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(600.0_f64).max(30.0);
    report.group(&format!("playback: {:.0} minutes of the test project", seconds / 60.0));
    report.step("long play", |r| long_play(r, project, media_dir, seconds));
}

/// The sound of scrubbing and shuttling, from the test project's own files: the tone clip's stretch mixed (as the
/// app does in the background), then read as J and L read it. Plain shuttling must raise the pitch by the speed;
/// pitch-kept shuttling must keep it, forwards and backwards; a scrub grain is short.
pub fn scrub_sound_check(report: &mut Report, project: &editor_core::Project, media_dir: &Path) {
    use crate::media::scrub_sound::{self, Opener, ShuttleSound, Voice};
    use std::sync::Arc;
    report.group("sound while scrubbing and shuttling");
    report.step("shuttle sound", |r| {
        let open: Arc<Opener> = Arc::new(|p: &Path, t: Time| media::open_sound_source(p, t));
        let frame = |s: f64| (s * 48_000.0) as i64;
        // The tone clip: 3.5 s to 5.5 s.
        let started = Instant::now();
        let window = scrub_sound::render(project, media_dir, &*open, frame(3.55), frame(5.45));
        let took = started.elapsed().as_secs_f64() * 1000.0;
        let loud = window.samples.iter().fold(0.0f32, |m, s| m.max(s.abs()));
        r.check("shuttle sound: the window mixed", loud > 0.05, format!("1.9 s of the timeline's sound in {took:.0} ms, peak {loud:.2}"));
        let hz = |rate: f64, sound: ShuttleSound| -> (f64, f32) {
            let mut v = Voice::default();
            let from = if rate < 0.0 { 5.4 } else { 3.6 };
            v.shuttle(rate, sound, Time::seconds(from));
            let mut out = vec![0.0f32; 4800 * 2];
            v.fill(Some(&window), &mut out, 2, 48_000);
            let left: Vec<f32> = out.chunks(2).map(|f| f[0]).skip(960).collect();
            let crossings = left.windows(2).filter(|w| (w[0] < 0.0) != (w[1] < 0.0)).count();
            let peak = left.iter().fold(0.0f32, |m, s| m.max(s.abs()));
            (crossings as f64 / 2.0 / (left.len() as f64 / 48_000.0), peak)
        };
        let (base, _) = hz(1.0, ShuttleSound::Plain);
        let mut lines = vec![format!("1×: {base:.0} Hz")];
        let mut ok = base > 100.0;
        for (rate, sound) in [(2.0, ShuttleSound::Plain), (4.0, ShuttleSound::Plain), (-1.0, ShuttleSound::Plain),
                              (2.0, ShuttleSound::KeepPitch), (8.0, ShuttleSound::KeepPitch), (-4.0, ShuttleSound::KeepPitch)] {
            let (f, peak) = hz(rate, sound);
            let want = if sound == ShuttleSound::Plain { base * rate.abs() } else { base };
            let good = (f - want).abs() < want * 0.08 && peak > 0.05;
            ok &= good;
            lines.push(format!("{rate}× {}: {f:.0} Hz (want {want:.0}){}", if sound == ShuttleSound::Plain { "sped up" } else { "pitch kept" },
                               if good { "" } else { " WRONG" }));
        }
        r.check("shuttle sound: speeds and pitch", ok, lines.join("; "));
        // A scrub: a 70 ms grain at the playhead, then nothing until it moves.
        let mut v = Voice::default();
        v.scrub(Time::seconds(4.0));
        let mut out = vec![0.0f32; 4800 * 2];
        v.fill(Some(&window), &mut out, 2, 48_000);
        let sounding = out.chunks(2).rposition(|f| f[0].abs() > 1e-3).map_or(0.0, |i| i as f64 / 48.0);
        r.check("shuttle sound: a scrub grain", sounding > 40.0 && sounding < 80.0, format!("sounds for {sounding:.0} ms, then quiet"));
        Ok(())
    });
}

/// Three stacked layers of one high-resolution, high-frame-rate file (the bottom one full frame, two smaller ones over
/// it, each at a different moment of the file) played at the file's frame rate through the preview's drawing thread.
/// Writes the clip first: 4K60 HEVC if this computer can, else the largest that works. Reports dropped frames and
/// where each was lost: decoding (a layer's own picture wasn't there) or drawing (it was, the frame wasn't drawn in
/// time); and decoding alone, without drawing, to see how far decoding goes by itself.
pub fn stacked_check(report: &mut Report, folder: &Path) {
    report.group("playback: three stacked layers at a high frame rate");
    let media_dir = folder.join("media");
    let path = media_dir.join("stacked.mp4");
    let seconds = 6u32;
    let tries: [(&str, GUID, u32, u32, u32); 5] = [
        ("4K60 HEVC", MFVideoFormat_HEVC, 3840, 2160, 60), ("4K60 H.264", MFVideoFormat_H264, 3840, 2160, 60),
        ("4K30 H.264", MFVideoFormat_H264, 3840, 2160, 30), ("1440p60 H.264", MFVideoFormat_H264, 2560, 1440, 60),
        ("1080p60 H.264", MFVideoFormat_H264, 1920, 1080, 60),
    ];
    let mut made = None;
    let mut refused = vec![];
    for (name, codec, w, h, fps) in tries {
        let t = Instant::now();
        // SAFETY: Media Foundation calls on objects made there, on this thread.
        match unsafe { write_bars_at(&path, &codec, w, h, seconds * fps, Some(fps), fps) } {
            Ok(()) => { made = Some((name, w, h, fps, t.elapsed().as_secs_f64())); break; }
            Err(e) => refused.push(format!("{name}: {}", e.message())),
        }
    }
    let Some((name, w, h, fps, took)) = made else {
        report.check("write the stacked clip", false, refused.join("; "));
        return;
    };
    report.check("write the stacked clip", true, format!("{name} ({w}×{h}, {fps} fps, {seconds} s) in {took:.1} s{}",
        if refused.is_empty() { String::new() } else { format!("; not possible here: {}", refused.join("; ")) }));
    // Full frame under two half-size ones, each a second further into the file.
    let layers = [Layer { at: 0.0, scale: 1.0, x: 0.0, y: 0.0 }, Layer { at: 1.0, scale: 0.5, x: -0.25, y: -0.25 },
                  Layer { at: 2.0, scale: 0.5, x: 0.25, y: 0.25 }];
    report.step("stacked: decoding alone", |r| { stacked_decode(r, "stacked", &path, fps, &layers); Ok(()) });
    report.step("stacked: playing", |r| stacked_play(r, "stacked", &media_dir, &path, (w, h, fps), name, &layers));
}

/// The owner's case: a 1440p60 game recording with a facecam over it (a small layer of the same file at another
/// moment, as a second recording would be), played at 60 fps. HEVC where Windows can write it, else H.264.
pub fn facecam_check(report: &mut Report, folder: &Path) {
    report.group("playback: 1440p60 with a facecam layer");
    let media_dir = folder.join("media");
    let path = media_dir.join("game-1440p60.mp4");
    let (w, h, fps, seconds) = (2560u32, 1440u32, 60u32, 6u32);
    let mut made = None;
    let mut refused = vec![];
    for (name, codec) in [("1440p60 HEVC", MFVideoFormat_HEVC), ("1440p60 H.264", MFVideoFormat_H264)] {
        // SAFETY: Media Foundation calls on objects made there, on this thread.
        match unsafe { write_bars_at(&path, &codec, w, h, seconds * fps, Some(fps), fps) } {
            Ok(()) => { made = Some(name); break; }
            Err(e) => refused.push(format!("{name}: {}", e.message())),
        }
    }
    let Some(name) = made else {
        report.check("write the 1440p60 clip", false, refused.join("; "));
        return;
    };
    report.check("write the 1440p60 clip", true, format!("{name}, {seconds} s{}",
        if refused.is_empty() { String::new() } else { format!("; not possible here: {}", refused.join("; ")) }));
    let layers = [Layer { at: 0.0, scale: 1.0, x: 0.0, y: 0.0 }, Layer { at: 0.5, scale: 0.3, x: 0.33, y: 0.33 }];
    report.step("facecam: decoding alone", |r| { stacked_decode(r, "facecam", &path, fps, &layers); Ok(()) });
    report.step("facecam: playing", |r| stacked_play(r, "facecam", &media_dir, &path, (w, h, fps), name, &layers));
}

/// A layer of a stacked check: where in the file it starts, and its size and place (as a clip's transform).
struct Layer { at: f64, scale: f64, x: f64, y: f64 }

/// The pictures' width while playing (the preview draws at half its width).
const STACK_WIDTH: u32 = PREVIEW_WIDTH / 2;

/// The layers' pictures asked for as the preview asks (each output frame), with nothing drawn.
fn stacked_decode(r: &mut Report, tag: &str, path: &Path, fps: u32, layers: &[Layer]) {
    let server = FrameServer::new();
    let offsets: Vec<f64> = layers.iter().map(|l| l.at).collect();
    let width = STACK_WIDTH;
    let at = |n: u64, o: f64| Time(Time::PER_SECOND * n as i64 / fps as i64) + Time::seconds(o);
    if wait_for(Duration::from_secs(30), || offsets.iter().all(|o| server.frame(path, at(0, *o), true, width).is_some_and(|f| f.time == at(0, *o))).then_some(())).is_none() {
        r.check(&format!("{tag}: decoding alone"), false, "the first pictures never came");
        return;
    }
    let before = media::stats();
    let cpu = cpu_seconds();
    let start = Instant::now();
    let (mut late, mut frames, mut current, mut got) = (0u32, 0u32, u64::MAX, false);
    while start.elapsed().as_secs_f64() < 3.9 {
        let out = (start.elapsed().as_secs_f64() * fps as f64) as u64;
        let on_time = offsets.iter().map(|o| server.frame(path, at(out, *o), true, width).is_some_and(|f| f.time == at(out, *o))).fold(true, |a, b| a & b);
        if out != current {
            if current != u64::MAX { frames += 1; if !got { late += 1; } }
            current = out;
            got = on_time;
        } else {
            got |= on_time;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let secs = start.elapsed().as_secs_f64();
    let m = media::stats();
    let decoded = m.frames_decoded.saturating_sub(before.frames_decoded);
    r.check(&format!("{tag}: decoding alone"), frames > 0,
            format!("{late} of {frames} frames late ({:.1}%); {decoded} pictures decoded ({:.0} a second, {} needed), {:.1} ms decoding and {:.1} ms handing over each; processor {:.0}% of one core; {} on the graphics chip, {} on the processor",
                    late as f64 * 100.0 / frames.max(1) as f64, decoded as f64 / secs, layers.len() as u32 * fps, m.read_ms, m.picture_ms,
                    (cpu_seconds() - cpu) * 100.0 / secs, m.gpu_decoders, m.cpu_decoders));
}

/// The layers played through the preview's drawing thread at the file's frame rate.
fn stacked_play(r: &mut Report, tag: &str, media_dir: &Path, path: &Path, (w, h, fps): (u32, u32, u32), name: &str, stack: &[Layer]) -> Result<(), String> {
    use crate::export::plan::Timeline;
    use crate::ui::program::{build_layers, Canvas, Key, Program, Scene, Shown};
    use editor_core::{Clip, FrameRate, Project, TrackKind};
    use std::sync::Arc;
    let probe = media::probe(path)?;
    let mut p = Project::new("Stacked");
    (p.settings.width, p.settings.height, p.settings.frame_rate) = (w as i64, h as i64, FrameRate::new(fps as i64, 1));
    p.settings.size_chosen = true;
    let item = super::win::item("stacked", path, &probe);
    let id = item.id;
    p.media.push(item);
    let mut tracks: Vec<_> = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).map(|t| t.id).collect();
    while tracks.len() < stack.len() { tracks.push(p.add_track(TrackKind::Video)); }
    let width = STACK_WIDTH;
    let n_layers = stack.len();
    for (layer, track) in stack.iter().zip(&tracks) {
        let mut c = Clip::new(id, Time::ZERO, Time::seconds(4.0));
        c.source_start = Time::seconds(layer.at);
        if layer.scale != 1.0 {
            c.transform.scale = layer.scale;
            c.transform.x = layer.x;
            c.transform.y = layer.y;
        }
        let i = p.tracks.iter().position(|t| t.id == *track).ok_or("no track")?;
        p.tracks[i].clips.push(c);
    }
    let project = Arc::new(p);
    let timeline = Arc::new(Timeline::new(&project));
    let server = FrameServer::new();
    let mut program = Program::new(Arc::new(|| {}));
    let canvas = Canvas { width, height: width * h / w, frame: project.frame() };
    let at = |n: u64| Time(Time::PER_SECOND * n as i64 / fps as i64);
    let scene = |t: Time, layers| Scene { project: project.clone(), timeline: timeline.clone(), folder: media_dir.to_path_buf(),
                                          layers, canvas, time: t, read_back: false };
    let exact = |layers: &[crate::ui::program::LayerInput], t: Time| layers.len() == n_layers
        && layers.iter().all(|l| l.picture.as_ref().is_some_and(|f| f.time == l.clip.source_time(t)));
    // The first frame decoded and drawn before the clock starts, as when play is pressed on a frame on screen.
    let first = wait_for(Duration::from_secs(30), || {
        let layers = build_layers(&project, &timeline, at(0), media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let ready = exact(&layers, at(0));
        let k = Key::new(at(0), 1, canvas, &layers);
        match program.show(k, || scene(at(0), layers)) { Shown::Ready(_) if ready => Some(()), _ => None }
    });
    if first.is_none() {
        // Say what there was.
        let layers = build_layers(&project, &timeline, at(0), media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let seen: Vec<String> = layers.iter().map(|l| format!("{:?} for {:.3} s", l.picture.as_ref().map(|f| f.time.as_seconds()),
                                                              l.clip.source_time(at(0)).as_seconds())).collect();
        r.check(&format!("{tag}: playing"), false, format!("the first frame wasn't drawn within 30 s: {} layers, pictures {}; drawn on the {}",
                                           layers.len(), seen.join(", "), program.renderer().unwrap_or_default().name));
        return Ok(());
    }
    let before = media::stats();
    let cpu = cpu_seconds();
    let start = Instant::now();
    let (mut frames, mut current, mut got, mut pictures_in_time) = (0u32, u64::MAX, false, false);
    let (mut waiting_decode, mut waiting_draw) = (0u32, 0u32);
    let mut draw_ms: Vec<f64> = vec![];
    let mut own_ms: Vec<f64> = vec![];
    let mut wrong = 0u32;
    while start.elapsed().as_secs_f64() < 3.9 {
        let began = Instant::now();
        let out = (start.elapsed().as_secs_f64() * fps as f64) as u64;
        let t = at(out);
        let layers = build_layers(&project, &timeline, t, media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let pictures = exact(&layers, t);
        let k = Key::new(t, 1, canvas, &layers);
        let expected = crate::ui::program::made_from(&layers);
        let on_time = pictures && match program.show(k, || scene(t, layers)) {
            // A frame drawn from other pictures than this moment's: another moment shown for a refresh.
            Shown::Ready(d) => { if d.made_from != expected { wrong += 1; } true }
            Shown::Drawing => false,
        };
        // The next frames, from what reading ahead has decoded, as the preview draws them ahead.
        for a in 1..=4 {
            let ahead = at(out + a);
            let layers = build_layers(&project, &timeline, ahead, media_dir, true, &mut |f: &Path, s: Time, _| server.cached(f, s, canvas.width));
            if exact(&layers, ahead) {
                let k = Key::new(ahead, 1, canvas, &layers);
                program.prepare(k, || scene(ahead, layers));
            }
        }
        // What the window's thread did for this refresh (asking for pictures, laying out, sending to be drawn).
        own_ms.push(began.elapsed().as_secs_f64() * 1000.0);
        if out != current {
            if current != u64::MAX {
                frames += 1;
                if !got { if pictures_in_time { waiting_draw += 1 } else { waiting_decode += 1 } }
            }
            current = out;
            got = on_time;
            pictures_in_time = pictures;
            if let Some(info) = program.renderer() { draw_ms.push(info.last.as_secs_f64() * 1000.0); }
        } else {
            got |= on_time;
            pictures_in_time |= pictures;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let secs = start.elapsed().as_secs_f64();
    let m = media::stats();
    let decoded = m.frames_decoded.saturating_sub(before.frames_decoded);
    let dropped = waiting_decode + waiting_draw;
    let (draw_median, draw_worst) = spread(draw_ms);
    let (own_median, own_worst) = spread(own_ms);
    let info = program.renderer().unwrap_or_default();
    r.check(&format!("{tag}: every frame shown is its own moment's"), wrong == 0,
            format!("{wrong} refreshes showed a frame drawn from other pictures than the moment's"));
    r.check(&format!("{tag}: dropped frames"), frames > 0,
            format!("{name}, {n_layers} layers, {fps} fps out: {dropped} of {frames} frames dropped ({:.1}%): {waiting_decode} waiting for decoding, {waiting_draw} for drawing",
                    dropped as f64 * 100.0 / frames.max(1) as f64));
    r.check(&format!("{tag}: where the time goes"), frames > 0,
            format!("decoding {decoded} pictures ({:.0} a second, {} needed; {:.1} ms decoding and {:.1} ms handing over each), {} on the graphics chip, {} on the processor; the window's own work median {own_median:.1} ms, worst {own_worst:.1} ms a refresh; drawing a frame median {draw_median:.1} ms, worst {draw_worst:.1} ms ({} ms a frame at {fps} fps) on the {} ({}×{}); processor {:.0}% of one core",
                    decoded as f64 / secs, n_layers as u32 * fps, m.read_ms, m.picture_ms, m.gpu_decoders, m.cpu_decoders, 1000 / fps, info.name,
                    canvas.width, canvas.height, (cpu_seconds() - cpu) * 100.0 / secs));
    Ok(())
}

/// The editor window's processor time per frame (the 500-clip demo, 1920×1080, the mouse moving over it and the
/// playhead moving on): laying out and painting it, and egui's tessellation; at 165 Hz a frame has 6 ms.
pub fn ui_frame_check(report: &mut Report) {
    report.group("the window: a frame's processor time");
    report.step("window frame time", |r| {
        let (update, tessellate, triangles) = crate::ui::frame_profile::editor_frame_times(150);
        let summary = crate::ui::frame_profile::times_summary;
        let whole: Vec<Duration> = update.iter().zip(&tessellate).map(|(a, b)| *a + *b).collect();
        let mut ms: Vec<f64> = whole.iter().skip(10).map(|d| d.as_secs_f64() * 1000.0).collect();
        ms.sort_by(f64::total_cmp);
        let median = ms.get(ms.len() / 2).copied().unwrap_or(f64::NAN);
        r.check("window frame time (500 clips)", median.is_finite(),
                format!("{}; {}; {} ({triangles} triangles); 165 Hz leaves 6 ms a frame: {}",
                        summary("laying out", &update), summary("tessellating", &tessellate), summary("both", &whole),
                        if median <= 6.0 { "within it" } else { "OVER it" }));
        Ok(())
    });
}

/// `project` repeated back to back until it lasts `seconds`.
fn repeated(project: &editor_core::Project, seconds: f64) -> editor_core::Project {
    let mut p = project.clone();
    let length = project.duration();
    let times = (seconds / length.as_seconds().max(0.1)).ceil() as i64 + 1;
    for (i, track) in project.tracks.iter().enumerate() {
        p.tracks[i].clips = (0..times).flat_map(|k| track.clips.iter().map(move |c| {
            let mut c = c.clone();
            c.id = editor_core::Id::new();
            c.start += Time(length.0 * k);
            c
        })).collect();
    }
    p
}

fn long_play(r: &mut Report, project: &editor_core::Project, media_dir: &Path, seconds: f64) -> Result<(), String> {
    use crate::export::plan::Timeline;
    use crate::ui::program::{build_layers, Canvas, Key, Program, Scene, Shown};
    use editor_core::MediaKind;
    use std::sync::Arc;
    let project = Arc::new(repeated(project, seconds));
    let timeline = Arc::new(Timeline::new(&project));
    let frame = project.frame();
    let server = FrameServer::new();
    let mut program = Program::new(Arc::new(|| {}));
    let width = (project.settings.width as u32).min(PREVIEW_WIDTH / 2);
    let canvas = Canvas { width, height: (width as i64 * project.settings.height / project.settings.width.max(1)) as u32, frame };
    let scene = |t: Time, layers| Scene { project: project.clone(), timeline: timeline.clone(), folder: media_dir.to_path_buf(),
                                          layers, canvas, time: t, read_back: false };
    // A layer shows its own picture for `t` (stills and titles have one picture, or none).
    let exact = |layers: &[crate::ui::program::LayerInput], t: Time| layers.iter().all(|l| match (&l.picture, l.kind) {
        (Some(f), MediaKind::Video) => f.time == l.clip.source_time(t),
        (None, MediaKind::Video | MediaKind::Image) => false,
        _ => true,
    });
    let mut player = media::AudioPlayer::new();
    player.play(media::sound_clips(&project, media_dir), Time::ZERO);
    let Some(first) = wait_for(Duration::from_secs(10), || player.position()) else {
        return Err("the sound clock never started".into());
    };
    let start = Instant::now();
    let memory_start = crate::startup::memory_bytes().unwrap_or(0);
    let (mut memory_peak, mut memory_minute_two, mut memory_end) = (memory_start, None, memory_start);
    let (mut late, mut frames, mut current, mut got) = (0u32, 0u32, i64::MIN, false);
    let (mut run, mut longest_run) = (0u32, 0u32);
    let mut wrong = 0u32;
    let mut by_minute: Vec<(u32, u32)> = vec![];
    let mut clock = first;
    while start.elapsed().as_secs_f64() < seconds {
        let Some(now) = player.position() else { break };
        clock = now;
        let n = clock.0 / frame.0.max(1);
        let t = Time(n * frame.0);
        let layers = build_layers(&project, &timeline, t, media_dir, true, &mut |f: &Path, s: Time, _| server.frame(f, s, true, canvas.width));
        let ready = exact(&layers, t);
        let k = Key::new(t, 1, canvas, &layers);
        let expected = crate::ui::program::made_from(&layers);
        let on_time = ready && match program.show(k, || scene(t, layers)) {
            Shown::Ready(d) => { if d.made_from != expected { wrong += 1; } true }
            Shown::Drawing => false,
        };
        // The next frames, from what reading ahead has decoded, as the preview draws them ahead.
        for a in 1..=3 {
            let ahead = Time((n + a) * frame.0);
            let layers = build_layers(&project, &timeline, ahead, media_dir, true, &mut |f: &Path, s: Time, _| server.cached(f, s, canvas.width));
            if exact(&layers, ahead) {
                let k = Key::new(ahead, 1, canvas, &layers);
                program.prepare(k, || scene(ahead, layers));
            }
        }
        if n != current {
            if current != i64::MIN {
                frames += 1;
                let minute = (start.elapsed().as_secs_f64() / 60.0) as usize;
                if by_minute.len() <= minute { by_minute.resize(minute + 1, (0, 0)); }
                by_minute[minute].1 += 1;
                if got { run = 0 } else {
                    late += 1;
                    by_minute[minute].0 += 1;
                    run += 1;
                    longest_run = longest_run.max(run);
                }
                // Memory once every 300 frames (10 s).
                if frames.is_multiple_of(300) {
                    let m = crate::startup::memory_bytes().unwrap_or(0);
                    memory_peak = memory_peak.max(m);
                    memory_end = m;
                    if memory_minute_two.is_none() && start.elapsed().as_secs_f64() >= 120.0 { memory_minute_two = Some(m); }
                }
            }
            current = n;
            got = on_time;
        } else {
            got |= on_time;
        }
        std::thread::sleep(Duration::from_millis(4));
    }
    let wall = start.elapsed().as_secs_f64();
    player.stop();
    let share = if frames > 0 { late as f64 * 100.0 / frames as f64 } else { 100.0 };
    let minutes: Vec<String> = by_minute.iter().map(|(l, f)| format!("{l}/{f}")).collect();
    r.check("long play: late frames", frames > 0,
            format!("{late} of {frames} frames late ({share:.2}%) over {wall:.0} s; late per minute {}; picture budget {:.0} MB",
                    minutes.join(" "), server.budget() as f64 / (1 << 20) as f64));
    // The picture is always the frame the sound is in (never ahead of it); a late picture leaves the one before up.
    let frame_ms = frame.as_seconds() * 1000.0;
    r.check("long play: every frame shown is its own moment's", wrong == 0,
            format!("{wrong} refreshes showed a frame drawn from other pictures than the moment's"));
    r.check("long play: the picture against the sound", frames > 0,
            format!("the picture is the sound's own frame; at worst it stayed {longest_run} frame(s) behind ({:.0} ms)", longest_run as f64 * frame_ms));
    let sound = (clock - first).as_seconds();
    let drift_ms = (sound - wall) * 1000.0;
    let device = super::win::has_output_device().map(|_| "the sound card's clock").unwrap_or("the system clock (no sound output here)");
    r.check("long play: the sound clock against real time", drift_ms.abs() < 250.0,
            format!("{sound:.3} s of sound in {wall:.3} s: {drift_ms:+.1} ms ({device})"));
    let mb = |b: u64| b as f64 / (1 << 20) as f64;
    let growth = memory_minute_two.map(|m| memory_end as i64 - m as i64);
    r.check("long play: memory", growth.is_none_or(|g| g < 256 << 20),
            format!("{:.0} MB at the start, {:.0} MB at most, {:.0} MB at the end{}", mb(memory_start), mb(memory_peak), mb(memory_end),
                    growth.map(|g| format!("; {:+.0} MB since minute two{}", g as f64 / (1 << 20) as f64,
                                           if g > 128 << 20 { ", growing" } else { ", steady" })).unwrap_or_default()));
    Ok(())
}

/// Playback follows the sound card's clock (the picture is the frame the sound is in), so picture and sound can't
/// drift apart; what can drift is that clock against real time. Measured over 20 s and given per 10 minutes.
fn drift_check(r: &mut Report) {
    if let Err(e) = super::win::has_output_device() {
        r.skip("sound clock drift", format!("this computer has no sound output, so the clock is the system's own ({e})"));
        return;
    }
    let mut player = media::AudioPlayer::new();
    player.play(vec![], Time::ZERO);
    // Past the start-up (the device's first buffer).
    std::thread::sleep(Duration::from_millis(500));
    let (Some(p0), t0) = (player.position(), Instant::now()) else { r.check("sound clock drift", false, "the player didn't start"); return };
    std::thread::sleep(Duration::from_secs(20));
    let (p1, t1) = (player.position(), t0.elapsed());
    player.stop();
    let Some(p1) = p1 else { r.check("sound clock drift", false, "the player stopped"); return };
    let clock = (p1 - p0).as_seconds();
    let real = t1.as_secs_f64();
    let per_10_min = (clock - real) / real * 600.0 * 1000.0;
    r.check("sound clock drift", true,
            format!("{clock:.4} s of sound in {real:.4} s: {per_10_min:+.1} ms per 10 minutes (the picture follows the sound, so it stays in step)"));
}

/// The key frames of a file's video, read from its own (compressed) samples.
fn key_frames(path: &Path) -> Result<Vec<Time>, String> {
    let video = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
    let mut out = vec![];
    // SAFETY: a source reader over a file, handing out its own samples; out-pointers to locals.
    unsafe {
        let reader = MFCreateSourceReaderFromURL(&HSTRING::from(path), None).map_err(|e| e.message())?;
        reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false).map_err(|e| e.message())?;
        reader.SetStreamSelection(video, true).map_err(|e| e.message())?;
        let native = reader.GetNativeMediaType(video, 0).map_err(|e| e.message())?;
        reader.SetCurrentMediaType(video, None, &native).map_err(|e| e.message())?;
        for _ in 0..100_000 {
            let (mut flags, mut time, mut sample) = (0u32, 0i64, None);
            reader.ReadSample(video, 0, None, Some(&mut flags), Some(&mut time), Some(&mut sample)).map_err(|e| e.message())?;
            if let Some(s) = sample {
                if s.GetUINT32(&MFSampleExtension_CleanPoint).unwrap_or(0) != 0 {
                    out.push(Time(time * Time::PER_SECOND / 10_000_000));
                }
            }
            if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 { break; }
        }
    }
    Ok(out)
}

/// Two untouched cuts of the test video, in the other order, exported: the export copies the file's pictures
/// (no re-encoding), is much faster, and every picture is the source's own.
fn smart_render_check(r: &mut Report, folder: &Path) -> Result<(), String> {
    use crate::export::{ExportJob, ExportSettings};
    use editor_core::{Clip, FrameRate, Project};
    let source = folder.join("media").join("pattern.mp4");
    let probe = media::probe(&source)?;
    let keys = key_frames(&source)?;
    let snap = |t: Time| FrameRate::FPS30.snap(t);
    // Cut at the second key frame when there is one: its end first, then its start. Else the whole file twice.
    let length = snap(probe.duration);
    let (first, second) = match keys.get(1).map(|k| snap(*k)) {
        Some(k) if k > Time::ZERO && k < length => ((k, length), (Time::ZERO, k)),
        _ => ((Time::ZERO, length), (Time::ZERO, length)),
    };
    r.check("smart: key frames found", !keys.is_empty(), format!("{} key frames ({:?})", keys.len(), keys.iter().map(|k| k.as_seconds()).collect::<Vec<_>>()));
    let mut p = Project::new("Smart");
    p.settings.width = probe.width;
    p.settings.height = probe.height;
    p.settings.frame_rate = FrameRate::FPS30;
    let item = super::win::item("pattern", &source, &probe);
    let id = item.id;
    p.media.push(item);
    let mut a = Clip::new(id, Time::ZERO, first.1 - first.0);
    a.source_start = first.0;
    let mut b = Clip::new(id, a.end(), second.1 - second.0);
    b.source_start = second.0;
    p.tracks[0].clips = vec![a.clone(), b.clone()];
    let output = folder.join("smart.mp4");
    let settings = ExportSettings::for_project(&p);
    let started = Instant::now();
    let job = ExportJob::start(p.clone(), folder.join("media"), output.clone(), settings);
    let result = loop {
        if let Some(result) = job.is_done() { break result; }
        if started.elapsed() > Duration::from_secs(300) { job.cancel(); return Err("didn't finish within 5 minutes".into()); }
        std::thread::sleep(Duration::from_millis(20));
    };
    let took = started.elapsed().as_secs_f64();
    r.check("smart: export finished", result.is_ok(), format!("{result:?} in {took:.2} s"));
    let how = job.encoder().unwrap_or_default();
    r.check("smart: the pictures were copied, not encoded", how.starts_with("Copied from the source files (no re-encoding)"),
            format!("{how}{}", crate::export::last_not_copied().map(|w| format!(" (not copied: {w})")).unwrap_or_default()));
    // The same export encoded, for the time it takes.
    std::env::set_var("DESTINOVA_SMART_RENDER", "off");
    let encoded = folder.join("smart-encoded.mp4");
    let started = Instant::now();
    let job = ExportJob::start(p.clone(), folder.join("media"), encoded, settings);
    while job.is_done().is_none() && started.elapsed() < Duration::from_secs(300) { std::thread::sleep(Duration::from_millis(20)); }
    std::env::remove_var("DESTINOVA_SMART_RENDER");
    r.check("smart: faster than encoding", true, format!("copied in {took:.2} s, encoded in {:.2} s", started.elapsed().as_secs_f64()));
    // Every few frames: the export's picture against the source's own at the same moment.
    let server = FrameServer::new();
    let total = (a.duration + b.duration).as_seconds();
    let (mut compared, mut worst) = (0, 0u8);
    let mut n = 0.0;
    while n < total - 0.05 {
        let source_at = if n < a.duration.as_seconds() { first.0.as_seconds() + n } else { second.0.as_seconds() + n - a.duration.as_seconds() };
        let out = super::win::exact_frame(&server, &output, n, probe.width as u32, FPS)?;
        let src = super::win::exact_frame(&server, &source, source_at, probe.width as u32, FPS)?;
        if (out.width, out.height) != (src.width, src.height) { return Err(format!("sizes differ at {n:.2} s")); }
        let d = out.rgba.iter().zip(&src.rgba).map(|(x, y)| x.abs_diff(*y)).max().unwrap_or(0);
        worst = worst.max(d);
        compared += 1;
        n += 7.0 / FPS as f64;
    }
    r.check("smart: every picture is the source's own", compared > 5 && worst <= 2,
            format!("{compared} pictures compared, largest difference {worst} (of 255)"));
    Ok(())
}

/// A clip cut a second before a key frame and running to the file's end, then a short clip with no key frame in
/// it: the first second and the second clip are encoded, the rest copied, all in one stream. Every few frames the
/// export is compared with the source: the copied pictures must be the source's own, the encoded ones close.
fn smart_mixed_check(r: &mut Report, folder: &Path, source: &Path, codec: crate::export::Codec, tag: &str) -> Result<(), String> {
    use crate::export::{ExportJob, ExportSettings};
    use editor_core::{Clip, FrameRate, Project};
    let source = source.to_path_buf();
    let probe = media::probe(&source)?;
    let keys = key_frames(&source)?;
    let snap = |t: Time| FrameRate::FPS30.snap(t);
    // The second key frame (2 s in the test video): the cut a second before it.
    let Some(k) = keys.get(1).map(|k| snap(*k)).filter(|k| *k >= Time::seconds(1.5)) else {
        r.skip(tag, format!("the test video has no key frame after 1.5 s ({keys:?})"));
        return Ok(());
    };
    let length = snap(probe.duration);
    let mut p = Project::new("Smart mixed");
    p.settings.width = probe.width;
    p.settings.height = probe.height;
    p.settings.frame_rate = FrameRate::FPS30;
    let item = super::win::item(&source.file_stem().unwrap_or_default().to_string_lossy(), &source, &probe);
    let id = item.id;
    p.media.push(item);
    let a_from = k - Time::seconds(1.0);
    let mut a = Clip::new(id, Time::ZERO, length - a_from);
    a.source_start = a_from;
    let b_from = Time::seconds(0.5);
    let b_len = (k - b_from).min(Time::seconds(1.0));
    let mut b = Clip::new(id, a.end(), b_len);
    b.source_start = b_from;
    p.tracks[0].clips = vec![a.clone(), b.clone()];
    let output = folder.join(format!("{}.mp4", tag.replace(' ', "-")));
    let settings = ExportSettings { codec, ..ExportSettings::for_project(&p) };
    let started = Instant::now();
    let job = ExportJob::start(p.clone(), folder.join("media"), output.clone(), settings);
    let result = loop {
        if let Some(result) = job.is_done() { break result; }
        if started.elapsed() > Duration::from_secs(300) { job.cancel(); return Err("didn't finish within 5 minutes".into()); }
        std::thread::sleep(Duration::from_millis(20));
    };
    let took = started.elapsed().as_secs_f64();
    r.check(&format!("{tag}: export finished"), result.is_ok(), format!("{result:?} in {took:.2} s"));
    let how = job.encoder().unwrap_or_default();
    r.check(&format!("{tag}: copied where it could be, the rest encoded"), how.starts_with("Copied from the source files where it could be"),
            format!("{how}{}", crate::export::last_not_copied().map(|w| format!(" (not copied: {w})")).unwrap_or_default()));
    let total = (a.duration + b.duration).as_seconds();
    let out_probe = media::probe(&output)?;
    r.check(&format!("{tag}: the export's length"), (out_probe.duration.as_seconds() - total).abs() < 0.1,
            format!("{:.3} s (want {total:.3})", out_probe.duration.as_seconds()));
    // The same export encoded, for the time it takes.
    std::env::set_var("DESTINOVA_SMART_RENDER", "off");
    let encoded = folder.join(format!("{}-encoded.mp4", tag.replace(' ', "-")));
    let started = Instant::now();
    let job = ExportJob::start(p.clone(), folder.join("media"), encoded, settings);
    while job.is_done().is_none() && started.elapsed() < Duration::from_secs(300) { std::thread::sleep(Duration::from_millis(20)); }
    std::env::remove_var("DESTINOVA_SMART_RENDER");
    r.check(&format!("{tag}: time"), true, format!("partly copied in {took:.2} s, all encoded in {:.2} s", started.elapsed().as_secs_f64()));
    // Copied: the export's first second (encoded) is a's first second; then a's copy from the key frame; then b.
    let server = FrameServer::new();
    let copied = (1.0, a.duration.as_seconds());
    let (mut copies, mut encodes) = ((0, 0u8), (0, 0.0f64));
    // Counted in whole frames: a sum of fractions lands a hair before a join and asks past the file's end.
    let a_frames = (a.duration.as_seconds() * FPS as f64).round() as u32;
    for f in (0..(total * FPS as f64).round() as u32).step_by(5) {
        let n = f as f64 / FPS as f64;
        let source_at = if f < a_frames { a_from.as_seconds() + n } else { b_from.as_seconds() + (f - a_frames) as f64 / FPS as f64 };
        let out = super::win::exact_frame(&server, &output, n, probe.width as u32, FPS)?;
        let src = super::win::exact_frame(&server, &source, source_at, probe.width as u32, FPS)?;
        if (out.width, out.height) != (src.width, src.height) { return Err(format!("sizes differ at {n:.2} s")); }
        let diffs = || out.rgba.iter().zip(&src.rgba).map(|(x, y)| x.abs_diff(*y));
        // Away from the joins by a frame, so a picture a frame off shows as a difference, not as noise.
        if n > copied.0 + 0.04 && n < copied.1 - 0.04 {
            copies = (copies.0 + 1, copies.1.max(diffs().max().unwrap_or(0)));
        } else {
            let mean = diffs().map(f64::from).sum::<f64>() / out.rgba.len().max(1) as f64;
            encodes = (encodes.0 + 1, encodes.1.max(mean));
        }
    }
    r.check(&format!("{tag}: the copied pictures are the source's own"), copies.0 > 5 && copies.1 <= 2,
            format!("{} pictures compared, largest difference {} (of 255)", copies.0, copies.1));
    r.check(&format!("{tag}: the encoded pictures are the source's, re-encoded"), encodes.0 > 5 && encodes.1 <= 4.0,
            format!("{} pictures compared, largest average difference {:.2} (of 255)", encodes.0, encodes.1));
    Ok(())
}

/// A plain SDR video of 16 grey bands (video range, as cameras and OBS record by default) decoded and drawn as
/// the preview does: in memory (Windows' own conversion) and on the card (the hardware decoder's NV12 drawn by the
/// card renderer). Each band must come out at the grey level it was written as, within 4 (the encoder's rounding):
/// the owner's game footage showed far too dark.
pub fn grey_ramp_check(report: &mut Report, folder: &Path) {
    report.group("colour: a grey ramp video, decoded and drawn");
    let path = folder.join("media").join("grey-ramp.mp4");
    let (w, h, fps, bands) = (1280u32, 720u32, 30u32, 16u32);
    let luma = |b: u32| (16 + (b * 219 + (bands - 1) / 2) / (bands - 1)) as u8;
    let want: Vec<u8> = (0..bands).map(|b| ((luma(b) as f64 - 16.0) * 255.0 / 219.0).round() as u8).collect();
    let picture = |_| {
        let mut out = vec![128u8; (w * h * 3 / 2) as usize];
        for y in 0..h { for x in 0..w { out[(y * w + x) as usize] = luma(x * bands / w); } }
        out
    };
    // SAFETY: Media Foundation calls on objects made there, on this thread.
    if let Err(e) = unsafe { write_nv12_at(&path, &MFVideoFormat_H264, w, h, 30, Some(fps), fps, picture) } {
        report.check("write the grey ramp", false, e.message());
        return;
    }
    // The bands' values along the middle row of an 8-bit frame (`bgra` or RGBA, the same for grey).
    let measure = |pixels: &[u8], fw: u32, fh: u32| -> Vec<u8> {
        (0..bands).map(|b| {
            let (y, x0) = (fh / 2, (b * 2 + 1) * fw / (bands * 2));
            let at = |x: u32| pixels[((y * fw + x) * 4 + 1) as usize] as u32;
            ((at(x0 - 2) + at(x0) + at(x0 + 2)) / 3) as u8
        }).collect()
    };
    let verdict = |r: &mut Report, name: &str, got: Vec<u8>, how: String| {
        let worst = got.iter().zip(&want).map(|(a, b)| a.abs_diff(*b)).max().unwrap_or(255);
        r.check(name, worst <= 4, format!("{how}; bands {got:?}, written as {want:?} (off by up to {worst})"));
    };
    report.step("grey ramp: in memory", |r| {
        let server = FrameServer::new();
        let f = super::win::exact_frame(&server, &path, 0.5, w, fps)?;
        if f.rgba.len() != (f.width * f.height * 4) as usize { return Err("no bytes".into()); }
        verdict(r, "grey ramp: in memory", measure(&f.rgba, f.width, f.height), format!("{}×{}", f.width, f.height));
        Ok(())
    });
    report.step("grey ramp: on the card", |r| {
        use crate::render::gpu::{bench::{clip_with, layer}, LayerSource};
        use crate::render::look::ClipLook;
        use crate::render::lut::LutLibrary;
        let mut g = match crate::render::gpu::headless(false) {
            Ok(g) => g,
            Err(e) => { r.skip("grey ramp: on the card", format!("no graphics card: {e}")); return Ok(()); }
        };
        let server = FrameServer::new();
        if let Err(e) = server.send_to_card_or_why(g.device()) {
            r.skip("grey ramp: on the card", format!("pictures can't stay on the card here: {e}"));
            return Ok(());
        }
        let f = super::win::exact_frame(&server, &path, 0.5, w, fps)?;
        let Some(card) = f.card.as_ref() else { return Err("the decoder gave bytes, not a picture on the card".into()) };
        let (cw, ch) = (card.texture.width(), card.texture.height());
        let luts = LutLibrary::new(None);
        let plain = ClipLook::read(&clip_with(vec![], serde_json::json!({}), vec![], "normal"));
        let tmp = crate::render::Image::new(cw as usize, ch as usize);
        let mut l = layer(&tmp, &plain, &luts, (cw, ch));
        l.source = LayerSource::Nv12Texture { texture: &card.texture, yuv: card.yuv };
        let frame = g.render_frame(&[l], (cw, ch));
        let mut bgra = vec![];
        g.read_bgra(&frame, &mut bgra);
        verdict(r, "grey ramp: on the card", measure(&bgra, cw, ch), format!("{cw}×{ch}, read as {:?}", card.yuv));
        Ok(())
    });
}
