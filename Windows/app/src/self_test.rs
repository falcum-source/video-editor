//! `DestinovaStudio.exe --self-test <folder>`: runs the media side of the app end to end with real files, without
//! a window, and says whether it all works. The `Windows E2E` workflow runs it on GitHub's Windows machines.
//!
//! It makes its own test media in `<folder>/media` (so nothing is downloaded): a four-second H.264/AAC video of a
//! known moving pattern with a tone, a PNG and a WAV, written with Media Foundation. Then it reads them as the app
//! does (probe, decoded frames, thumbnails, waveforms), builds a project with the core's edit rules (place, trim,
//! split, speed 2×, a transition, fades, a title, a still and a sound), exports it with the real export code to
//! `<folder>/export.mp4`, reads that back and checks its length, its pictures and where its sound is, and plays a
//! second of sound through the sound card when there is one. Everything checked is written to
//! `<folder>/self-test-report.json` and `.txt`; the exit code is 0 only when every check passed.
//!
//! The pattern, frame `n` (30 a second) of the 640×360 video:
//! - top left quarter: one flat colour per second (`SECOND_COLOURS`), so a picture shows which second it is from;
//! - top right quarter: grey `16 + 2n`, so it shows exactly which frame it is;
//! - bottom half: dark grey with a white square at x = 4n, moving right (a mirrored or shifted picture shows);
//! - the sound: a 440 Hz tone at half of full scale, all through.

// Elsewhere than Windows only the arithmetic is built (for its tests); the checks that use it need Windows.
#![cfg_attr(not(windows), allow(dead_code))]

use std::path::{Path, PathBuf};
use std::time::Instant;

/// `--self-test [folder]` anywhere in the arguments: runs the test and gives the exit code for `main` to end with.
pub fn run_from_args() -> Option<i32> {
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--self-test" {
            let folder = args.next().map(PathBuf::from).unwrap_or_else(|| std::env::temp_dir().join("destinova-self-test"));
            return Some(run(&folder));
        }
    }
    None
}

// MARK: The test media, worked out the same way when writing and when checking

const SRC_W: u32 = 640;
const SRC_H: u32 = 360;
const SRC_FPS: u32 = 30;
const SRC_FRAMES: u32 = 4 * SRC_FPS;
const SAMPLE_RATE: u32 = 48_000;
const TONE_HZ: f64 = 440.0;
const TONE_LEVEL: f64 = 0.5;
const WAV_HZ: f64 = 1000.0;
const WAV_LEVEL: f64 = 0.25;
const WAV_SECONDS: f64 = 2.0;
const STILL_W: u32 = 320;
const STILL_H: u32 = 180;
const STILL_COLOUR: [u8; 3] = [180, 60, 160];
const SECOND_COLOURS: [[u8; 3]; 4] = [[200, 40, 40], [40, 200, 40], [40, 40, 200], [200, 200, 40]];
const SQUARE: u32 = 40;
const SQUARE_TOP: u32 = 290;

fn counter_grey(n: u32) -> u8 { (16 + 2 * n).min(254) as u8 }

/// The colour of pixel (x, y) of frame `n` of the test video.
fn pattern(n: u32, x: u32, y: u32) -> [u8; 3] {
    if y < SRC_H / 2 {
        if x < SRC_W / 2 { SECOND_COLOURS[(n / SRC_FPS).min(3) as usize] } else { [counter_grey(n); 3] }
    } else {
        let sx = n * 4;
        if (sx..sx + SQUARE).contains(&x) && (SQUARE_TOP..SQUARE_TOP + SQUARE).contains(&y) { [235; 3] } else { [30; 3] }
    }
}

/// BT.709, video range (16–235), as the export writes and players expect of HD video.
fn rgb_to_ycbcr(c: [u8; 3]) -> (f64, f64, f64) {
    let (r, g, b) = (c[0] as f64 / 255.0, c[1] as f64 / 255.0, c[2] as f64 / 255.0);
    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    let cb = (b - y) / 1.8556;
    let cr = (r - y) / 1.5748;
    (16.0 + 219.0 * y, 128.0 + 224.0 * cb, 128.0 + 224.0 * cr)
}

/// Frame `n` as NV12: the Y plane, then Cb and Cr in turn for each 2×2 block.
fn pattern_nv12(n: u32) -> Vec<u8> {
    let (w, h) = (SRC_W as usize, SRC_H as usize);
    let mut out = vec![0u8; w * h * 3 / 2];
    for y in 0..h {
        for x in 0..w {
            out[y * w + x] = rgb_to_ycbcr(pattern(n, x as u32, y as u32)).0.round().clamp(0.0, 255.0) as u8;
        }
    }
    for by in 0..h / 2 {
        for bx in 0..w / 2 {
            let (mut cb, mut cr) = (0.0, 0.0);
            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                let (_, b, r) = rgb_to_ycbcr(pattern(n, (bx * 2 + dx) as u32, (by * 2 + dy) as u32));
                cb += b / 4.0;
                cr += r / 4.0;
            }
            let at = w * h + by * w + bx * 2;
            out[at] = cb.round().clamp(0.0, 255.0) as u8;
            out[at + 1] = cr.round().clamp(0.0, 255.0) as u8;
        }
    }
    out
}

/// Frame `n` of the colour-cuts clip as NV12: the whole picture in one colour, changing every second.
fn cut_nv12(n: u32) -> Vec<u8> {
    let (w, h) = (SRC_W as usize, SRC_H as usize);
    let (y, cb, cr) = rgb_to_ycbcr(SECOND_COLOURS[(n / SRC_FPS).min(3) as usize]);
    let mut out = vec![y.round() as u8; w * h];
    for _ in 0..w * h / 4 { out.push(cb.round() as u8); out.push(cr.round() as u8); }
    out
}

/// Sample `i` of a sine at `hz` and `level` (of full scale), 48 kHz.
fn tone(i: u64, hz: f64, level: f64) -> f64 { level * (2.0 * std::f64::consts::PI * hz * i as f64 / SAMPLE_RATE as f64).sin() }

/// Stereo 16-bit samples `from..to` of a tone, left and right in turn.
fn tone_pcm16(from: u64, to: u64, hz: f64, level: f64) -> Vec<i16> {
    (from..to).flat_map(|i| {
        let s = (tone(i, hz, level) * 32767.0).round() as i16;
        [s, s]
    }).collect()
}

/// A 48 kHz stereo 16-bit WAV file of a tone.
fn wav_bytes(seconds: f64, hz: f64, level: f64) -> Vec<u8> {
    let samples = tone_pcm16(0, (seconds * SAMPLE_RATE as f64) as u64, hz, level);
    let data_len = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + data_len as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    out.extend_from_slice(&(SAMPLE_RATE * 4).to_le_bytes());
    out.extend_from_slice(&4u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for s in samples { out.extend_from_slice(&s.to_le_bytes()); }
    out
}

// MARK: Reading pictures and sound back

/// The average colour of a 7×7 patch of an RGBA picture, at a place given in the 640×360 pattern's pixels (scaled
/// to the picture's own size).
fn patch(width: u32, height: u32, rgba: &[u8], x: f64, y: f64) -> [f64; 3] {
    let cx = (x / SRC_W as f64 * width as f64) as i64;
    let cy = (y / SRC_H as f64 * height as f64) as i64;
    let mut sum = [0.0; 3];
    let mut count = 0.0;
    for yy in cy - 3..=cy + 3 {
        for xx in cx - 3..=cx + 3 {
            if xx < 0 || yy < 0 || xx >= width as i64 || yy >= height as i64 { continue; }
            let i = (yy as usize * width as usize + xx as usize) * 4;
            for c in 0..3 { sum[c] += rgba[i + c] as f64; }
            count += 1.0;
        }
    }
    if count == 0.0 { return [0.0; 3]; }
    sum.map(|s| s / count)
}

/// Each channel within `tolerance` of the expected colour.
fn near(got: [f64; 3], want: [u8; 3], tolerance: f64) -> bool { (0..3).all(|c| (got[c] - want[c] as f64).abs() <= tolerance) }

fn show(c: [f64; 3]) -> String { format!("({:.0}, {:.0}, {:.0})", c[0], c[1], c[2]) }

/// The frame number the top right quarter's grey says.
fn frame_from_grey(grey: f64) -> f64 { (grey - 16.0) / 2.0 }

/// Where the white square's left edge is along its row, in the pattern's pixels; None when it isn't found.
fn square_x(width: u32, height: u32, rgba: &[u8]) -> Option<f64> {
    let y = ((SQUARE_TOP + SQUARE / 2) as f64 / SRC_H as f64 * height as f64) as usize;
    if y >= height as usize { return None; }
    (0..width as usize).find(|&x| {
        let i = (y * width as usize + x) * 4;
        (rgba[i] as u32 + rgba[i + 1] as u32 + rgba[i + 2] as u32) / 3 > 150
    }).map(|x| x as f64 / width as f64 * SRC_W as f64)
}

/// Pixels of a band of rows (in the pattern's pixels) that are nearly white: a title's words.
fn white_pixels(width: u32, height: u32, rgba: &[u8], rows: std::ops::Range<f64>) -> usize {
    let y0 = (rows.start / SRC_H as f64 * height as f64) as usize;
    let y1 = ((rows.end / SRC_H as f64 * height as f64) as usize).min(height as usize);
    (y0..y1).map(|y| (0..width as usize).filter(|&x| {
        let i = (y * width as usize + x) * 4;
        rgba[i] > 220 && rgba[i + 1] > 220 && rgba[i + 2] > 220
    }).count()).sum()
}

/// The left channel's RMS between two times of interleaved stereo samples at `rate`.
fn rms(samples: &[f32], rate: u32, from: f64, to: f64) -> f64 {
    let (a, b) = ((from * rate as f64) as usize, (to * rate as f64) as usize);
    let frames = samples.len() / 2;
    let (a, b) = (a.min(frames), b.min(frames));
    if b <= a { return 0.0; }
    let sum: f64 = (a..b).map(|i| (samples[i * 2] as f64).powi(2)).sum();
    (sum / (b - a) as f64).sqrt()
}

/// The left channel's pitch between two times, from how often it rises through zero.
fn pitch(samples: &[f32], rate: u32, from: f64, to: f64) -> f64 {
    let (a, b) = ((from * rate as f64) as usize, (to * rate as f64) as usize);
    let frames = samples.len() / 2;
    let (a, b) = (a.min(frames), b.min(frames));
    if b <= a + 1 { return 0.0; }
    let rises = (a + 1..b).filter(|&i| samples[(i - 1) * 2] < 0.0 && samples[i * 2] >= 0.0).count();
    rises as f64 / ((b - a) as f64 / rate as f64)
}

// MARK: The report

#[derive(Clone, Debug)]
struct Check {
    group: String,
    name: String,
    /// None: skipped (with a note why).
    ok: Option<bool>,
    detail: String,
}

struct Report {
    checks: Vec<Check>,
    started: Instant,
    group: String,
    /// When the current group began, and how long each finished group took.
    group_started: Instant,
    group_times: Vec<(String, f64)>,
}

impl Report {
    fn new() -> Report { Report { checks: vec![], started: Instant::now(), group: String::new(), group_started: Instant::now(), group_times: vec![] } }

    /// Notes how long the group that is ending took.
    fn close_group(&mut self) {
        if !self.group.is_empty() { self.group_times.push((self.group.clone(), self.group_started.elapsed().as_secs_f64())); }
        self.group_started = Instant::now();
    }

    /// The groups' times, slowest first, as lines for the report and the log.
    fn timing_lines(&self) -> Vec<String> {
        let mut times = self.group_times.clone();
        times.sort_by(|a, b| b.1.total_cmp(&a.1));
        let mut out = vec!["Time per group, slowest first:".to_string()];
        out.extend(times.iter().map(|(g, t)| format!("  {t:7.1} s  {g}")));
        out
    }

    fn group(&mut self, name: &str) {
        self.close_group();
        self.group = name.to_string();
        log(&format!("== {name}"));
    }

    fn check(&mut self, name: &str, ok: bool, detail: impl Into<String>) -> bool {
        let detail = detail.into();
        log(&format!("{} {name}: {detail}", if ok { "PASS" } else { "FAIL" }));
        self.checks.push(Check { group: self.group.clone(), name: name.into(), ok: Some(ok), detail });
        ok
    }

    fn skip(&mut self, name: &str, why: impl Into<String>) {
        let why = why.into();
        log(&format!("SKIP {name}: {why}"));
        self.checks.push(Check { group: self.group.clone(), name: name.into(), ok: None, detail: why });
    }

    /// Runs a step that can fail or panic; a failure is recorded as a failed check named after the step.
    fn step<T>(&mut self, name: &str, f: impl FnOnce(&mut Report) -> Result<T, String>) -> Option<T> {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(self)));
        match result {
            Ok(Ok(v)) => Some(v),
            Ok(Err(e)) => { self.check(name, false, e); None }
            Err(panic) => {
                let what = panic.downcast_ref::<String>().cloned()
                    .or_else(|| panic.downcast_ref::<&str>().map(|s| s.to_string()))
                    .unwrap_or_else(|| "a panic".into());
                self.check(name, false, format!("panicked: {what}"));
                None
            }
        }
    }

    fn failures(&self) -> usize { self.checks.iter().filter(|c| c.ok == Some(false)).count() }

    fn write(&self, folder: &Path) -> std::io::Result<()> {
        let passed = self.checks.iter().filter(|c| c.ok == Some(true)).count();
        let skipped = self.checks.iter().filter(|c| c.ok.is_none()).count();
        let json = serde_json::json!({
            "passed": passed,
            "failed": self.failures(),
            "skipped": skipped,
            "seconds": self.started.elapsed().as_secs_f64(),
            "checks": self.checks.iter().map(|c| serde_json::json!({
                "group": c.group, "name": c.name,
                "result": match c.ok { Some(true) => "pass", Some(false) => "fail", None => "skip" },
                "detail": c.detail,
            })).collect::<Vec<_>>(),
        });
        std::fs::write(folder.join("self-test-report.json"), serde_json::to_string_pretty(&json).unwrap_or_default())?;
        let mut text = format!("Destinova Studio self-test: {passed} passed, {} failed, {skipped} skipped, {:.1} s\n",
                               self.failures(), self.started.elapsed().as_secs_f64());
        let mut group = "";
        for c in &self.checks {
            if c.group != group {
                group = &c.group;
                text.push_str(&format!("\n{group}\n"));
            }
            let mark = match c.ok { Some(true) => "PASS", Some(false) => "FAIL", None => "SKIP" };
            text.push_str(&format!("  {mark}  {}: {}\n", c.name, c.detail));
        }
        text.push_str("\n");
        for line in self.timing_lines() { text.push_str(&line); text.push('\n'); }
        std::fs::write(folder.join("self-test-report.txt"), text)
    }
}

/// To the console (when there is one: the app has no console of its own, so this shows when its output is
/// redirected, as on GitHub) and to `<folder>/self-test.log`.
fn log(line: &str) {
    println!("{line}");
    if let Some(path) = LOG.get() {
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{line}");
        }
    }
}

static LOG: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

fn run(folder: &Path) -> i32 {
    if let Err(e) = std::fs::create_dir_all(folder) {
        eprintln!("Couldn't make {}: {e}", folder.display());
        return 2;
    }
    let _ = std::fs::remove_file(folder.join("self-test.log"));
    let _ = LOG.set(folder.join("self-test.log"));
    log(&format!("Destinova Studio self-test in {}", folder.display()));
    let mut report = Report::new();
    startup_checks(folder, &mut report);
    run_checks(folder, &mut report);
    if report.checks.is_empty() { report.check("anything checked", false, "no checks ran"); }
    if let Err(e) = report.write(folder) {
        eprintln!("Couldn't write the report: {e}");
        return 2;
    }
    let failed = report.failures();
    log(&format!("{} checks, {failed} failed", report.checks.len()));
    if failed == 0 { 0 } else { 1 }
}

/// How long opening a project of a hundred clips takes (read the file, make the editor): the number is in the report,
/// and a project taking over 1.5 s fails. The window's own start-up times are printed by DESTINOVA_PROFILE_START=1.
fn startup_checks(folder: &Path, report: &mut Report) {
    report.group("start-up");
    report.step("open a project of 100 clips", |r| {
        let mut project = crate::store::sized_demo_project(1);
        for t in &mut project.tracks { t.clips.truncate(9); }
        let clips: usize = project.tracks.iter().map(|t| t.clips.len()).sum();
        let dir = folder.join("startup-project");
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        crate::store::save(&dir, &project)?;
        let started = Instant::now();
        let opened = crate::store::open(&dir)?;
        let read_ms = started.elapsed().as_secs_f64() * 1000.0;
        let editor = crate::editor::Editor::new(dir.clone(), opened, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let total_ms = started.elapsed().as_secs_f64() * 1000.0;
        r.check("project with 100 clips opens fast", total_ms < 1500.0 && editor.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>() == clips,
            format!("{clips} clips: read {read_ms:.0} ms, editor ready {total_ms:.0} ms"));
        let _ = std::fs::remove_dir_all(&dir);
        Ok(())
    });
}

#[cfg(not(windows))]
fn run_checks(_: &Path, report: &mut Report) {
    report.group("platform");
    report.check("Windows", false, "the self-test reads and writes media with Windows' media engine: run it on Windows");
}

#[cfg(windows)]
fn run_checks(folder: &Path, report: &mut Report) { win::run_checks(folder, report) }

#[cfg(windows)]
#[path = "self_test_more.rs"]
mod more;
#[cfg(windows)]
#[path = "self_test_extra.rs"]
mod extra;
#[cfg(windows)]
#[path = "self_test_playback.rs"]
mod playback;

#[cfg(windows)]
mod win {
    use super::*;
    use crate::export::{ExportJob, ExportSettings};
    use crate::media::{self, FrameServer, Probe};
    use editor_core::{FrameRate, Id, MediaItem, MediaKind, PlaceMode, Project, Time, TimeRange, Transition, TransitionKind};
    use std::sync::Arc;
    use std::time::Duration;
    use windows::core::{GUID, HSTRING};
    use windows::Win32::Media::Audio::{eConsole, eRender, IMMDeviceEnumerator, MMDeviceEnumerator};
    use windows::Win32::Media::MediaFoundation::*;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED};

    pub(super) struct Files {
        pub(super) video: PathBuf,
        pub(super) still: PathBuf,
        pub(super) wav: PathBuf,
    }

    pub fn run_checks(folder: &Path, report: &mut Report) {
        // SAFETY: COM and Media Foundation for this thread, for the rest of the process.
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let _ = MFStartup(MF_VERSION, MFSTARTUP_FULL);
        }
        let media = folder.join("media");
        let _ = std::fs::remove_dir_all(&media);
        let _ = std::fs::create_dir_all(&media);

        report.group("making the test media");
        let files = Files { video: media.join("pattern.mp4"), still: media.join("still.png"), wav: media.join("tone.wav") };
        let made_video = report.step("write pattern.mp4 (H.264 + AAC)", |r| {
            let t = Instant::now();
            // SAFETY: Media Foundation calls on objects made here; see `write_pattern_mp4`.
            unsafe { write_pattern_mp4(&files.video) }.map_err(|e| format!("{e}"))?;
            let len = std::fs::metadata(&files.video).map(|m| m.len()).unwrap_or(0);
            r.check("write pattern.mp4 (H.264 + AAC)", len > 10_000, format!("{len} bytes in {:.1} s", t.elapsed().as_secs_f64()));
            Ok(())
        }).is_some();
        let made_still = report.step("write still.png", |r| {
            let img = image::RgbImage::from_pixel(STILL_W, STILL_H, image::Rgb(STILL_COLOUR));
            img.save(&files.still).map_err(|e| e.to_string())?;
            r.check("write still.png", true, format!("{STILL_W}×{STILL_H}"));
            Ok(())
        }).is_some();
        let made_wav = report.step("write tone.wav", |r| {
            std::fs::write(&files.wav, wav_bytes(WAV_SECONDS, WAV_HZ, WAV_LEVEL)).map_err(|e| e.to_string())?;
            r.check("write tone.wav", true, format!("{WAV_SECONDS} s of {WAV_HZ} Hz"));
            Ok(())
        }).is_some();

        report.group("probing");
        let video_probe = if made_video { probe_check(report, &files.video, ProbeWant::video(4.0, SRC_W, SRC_H, true)) } else { None };
        let still_probe = if made_still { probe_check(report, &files.still, ProbeWant::image(STILL_W, STILL_H)) } else { None };
        let wav_probe = if made_wav { probe_check(report, &files.wav, ProbeWant::audio(WAV_SECONDS)) } else { None };
        let missing = media::probe(&media.join("not-there.mp4"));
        report.check("a missing file is an error", missing.is_err(), format!("{missing:?}"));

        if made_video {
            report.group("decoding pictures (FrameServer)");
            let server = FrameServer::new();
            // In order, then back (a seek backwards), the last frame, and a smaller size.
            for t in [0.5, 1.5, 2.5, 3.5, 0.2, 3.95, 1.0] {
                report.step(&format!("frame at {t} s"), |r| { source_frame_check(r, &server, &files.video, t, 640); Ok(()) });
            }
            report.step("frame at 2.25 s, 320 wide", |r| { source_frame_check(r, &server, &files.video, 2.25, 320); Ok(()) });
            if made_still {
                report.step("still picture", |r| {
                    let f = wait_for(Duration::from_secs(15), || server.frame(&files.still, Time::ZERO, false, 640))
                        .ok_or("no picture came within 15 s")?;
                    r.check("still: size", (f.width, f.height) == (STILL_W, STILL_H), format!("{}×{}", f.width, f.height));
                    let c = patch(f.width, f.height, &f.rgba, 320.0, 180.0);
                    r.check("still: colour", near(c, STILL_COLOUR, 4.0), format!("{} (want {:?})", show(c), STILL_COLOUR));
                    Ok(())
                });
            }

            report.group("thumbnails");
            for t in [0.5, 2.5] {
                report.step(&format!("thumbnail at {t} s"), |r| {
                    // The nearest thumbnail it has stands in until the one asked for is made.
                    let f = wait_for(Duration::from_secs(20), || {
                        server.thumbnail(&files.video, Time::seconds(t), 160).filter(|f| f.time == Time::seconds(t))
                    }).ok_or("the thumbnail asked for didn't come within 20 s")?;
                    let fits = (120..=200).contains(&f.width) && (f.height as i64 - f.width as i64 * 9 / 16).abs() <= 1;
                    r.check(&format!("thumbnail at {t} s: size"), fits,
                            format!("{}×{}", f.width, f.height));
                    let want = SECOND_COLOURS[t as usize];
                    let c = patch(f.width, f.height, &f.rgba, 160.0, 90.0);
                    r.check(&format!("thumbnail at {t} s: colour"), near(c, want, 40.0), format!("{} (want {:?})", show(c), want));
                    Ok(())
                });
            }
        }

        report.group("waveforms");
        let waves = media::waveform::Waveforms::new();
        if made_video {
            report.step("waveform of pattern.mp4", |r| { waveform_check(r, &waves, &files.video, 4.0, TONE_LEVEL); Ok(()) });
        }
        if made_wav {
            report.step("waveform of tone.wav", |r| { waveform_check(r, &waves, &files.wav, WAV_SECONDS, WAV_LEVEL); Ok(()) });
        }

        let (Some(vp), Some(sp), Some(wp)) = (video_probe, still_probe, wav_probe) else {
            report.group("project and export");
            report.skip("export", "the test media couldn't all be made or read");
            return;
        };
        report.group("building the project");
        let Some(project) = report.step("edits", |r| build_project(r, &media, &files, &vp, &sp, &wp)) else { return };
        let _ = std::fs::write(folder.join("project.json"), serde_json::to_string_pretty(&project).unwrap_or_default());

        report.group("export");
        let output = folder.join("export.mp4");
        let exported = report.step("export", |r| {
            let settings = ExportSettings::for_project(&project);
            let t = Instant::now();
            let job = ExportJob::start(project.clone(), media.clone(), output.clone(), settings);
            let result = loop {
                if let Some(result) = job.is_done() { break result; }
                if t.elapsed() > Duration::from_secs(600) {
                    job.cancel();
                    return Err("didn't finish within 10 minutes".into());
                }
                std::thread::sleep(Duration::from_millis(20));
            };
            let len = std::fs::metadata(&output).map(|m| m.len()).unwrap_or(0);
            r.check("export finished", result.is_ok(), format!("{result:?}, {len} bytes in {:.1} s", t.elapsed().as_secs_f64()));
            let missing = job.missing_files();
            r.check("no files reported missing", missing.is_empty(), format!("{missing:?}"));
            Ok(result.is_ok())
        }) == Some(true);
        if !exported { return; }

        report.group("reading the export back");
        let duration = project.duration().as_seconds();
        if probe_check(report, &output, ProbeWant::video(duration, SRC_W, SRC_H, true)).is_some() {
            let server = FrameServer::new();
            report.step("export's pictures", |r| { export_frames_check(r, &server, &output); Ok(()) });
            report.step("export's sound", |r| export_sound_check(r, &output));
        }

        report.group("playing sound (WASAPI)");
        report.step("playback", |r| { playback_check(r, &project, &media); Ok(()) });

        super::playback::ui_frame_check(report);
        super::playback::stacked_check(report, folder);
        super::playback::grey_ramp_check(report, folder);
        super::playback::facecam_check(report, folder);
        super::playback::scrub_sound_check(report, &project, &media);
        super::playback::long_play_check(report, &project, &media);
        super::more::run_checks(folder, report, &super::more::Made { media, files, video: vp, still: sp, project });
        super::playback::run_checks(folder, report);
    }

    // MARK: Writing the test video

    pub(super) fn pack(hi: u32, lo: u32) -> u64 { ((hi as u64) << 32) | lo as u64 }

    /// The pattern and the tone as an H.264/AAC .mp4, through Media Foundation's sink writer.
    pub(super) unsafe fn write_pattern_mp4(path: &Path) -> windows::core::Result<()> { write_pattern_with_silence(path, 0.0) }

    /// The pattern picture with its tone silent until `silent_until` seconds: the tone's start is then a mark in
    /// the sound to line up with the picture's frame counter.
    pub(super) unsafe fn write_pattern_with_silence(path: &Path, silent_until: f64) -> windows::core::Result<()> {
        write_video(path, silent_until, &pattern_nv12)
    }

    /// Four seconds of solid colour, a different one each second, with the tone: hard cuts at 1, 2 and 3 s.
    pub(super) unsafe fn write_cuts_mp4(path: &Path) -> windows::core::Result<()> { write_video(path, 0.0, &cut_nv12) }

    /// Four seconds of random noise in every frame, with the tone: as hard to compress as video gets, so an encoder's
    /// bitrate limit is what decides the file's size.
    pub(super) unsafe fn write_noise_mp4(path: &Path) -> windows::core::Result<()> {
        write_video(path, 0.0, &|n| {
            let mut seed = 0x9E37_79B9_7F4A_7C15u64 ^ (n as u64 + 1).wrapping_mul(0x2545_F491_4F6C_DD1D);
            let (w, h) = (SRC_W as usize, SRC_H as usize);
            let mut out = vec![0u8; w * h * 3 / 2];
            // Random 8×8 blocks, new in every frame: a lot of detail, but not white noise.
            let mut block = |s: &mut u64| { *s ^= *s << 13; *s ^= *s >> 7; *s ^= *s << 17; 16 + (*s >> 56) as u8 % 220 };
            for by in 0..h / 8 { for bx in 0..w / 8 {
                let v = block(&mut seed);
                for y in 0..8 { for x in 0..8 { out[(by * 8 + y) * w + bx * 8 + x] = v; } }
            } }
            for i in w * h..out.len() { out[i] = 128 + (block(&mut seed) / 8).wrapping_sub(14); }
            out
        })
    }

    /// Four seconds of a textured grey background with a bright checked square moving right 4 pixels a frame: what
    /// optical flow can follow (a flat background gives it nothing to match).
    pub(super) unsafe fn write_moving_square_mp4(path: &Path) -> windows::core::Result<()> {
        write_video(path, 0.0, &|n| {
            let (w, h) = (SRC_W as usize, SRC_H as usize);
            let px = crate::render::flow::pattern(w, h, 40 + 4 * n as usize, 140, 48);
            let mut out = vec![128u8; w * h * 3 / 2];
            for i in 0..w * h { out[i] = 16 + (px[i * 4 + 1] as u32 * 219 / 255) as u8; }
            out
        })
    }

    unsafe fn write_video(path: &Path, silent_until: f64, frame: &dyn Fn(u32) -> Vec<u8>) -> windows::core::Result<()> {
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
            t.SetUINT64(&MF_MT_FRAME_SIZE, pack(SRC_W, SRC_H))?;
            t.SetUINT64(&MF_MT_FRAME_RATE, pack(SRC_FPS, 1))?;
            t.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pack(1, 1))?;
            t.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            t.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
            t.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
            t.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            t.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
            Ok(t)
        };
        let out = video_type(&MFVideoFormat_H264)?;
        out.SetUINT32(&MF_MT_AVG_BITRATE, 6_000_000)?;
        let video = sink.AddStream(&out)?;
        let input = video_type(&MFVideoFormat_NV12)?;
        input.SetUINT32(&MF_MT_DEFAULT_STRIDE, SRC_W)?;
        sink.SetInputMediaType(video, &input, None)?;

        let audio_type = |subtype: &GUID| -> windows::core::Result<IMFMediaType> {
            let t = MFCreateMediaType()?;
            t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
            t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
            t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
            t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, SAMPLE_RATE)?;
            t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 2)?;
            Ok(t)
        };
        let out = audio_type(&MFAudioFormat_AAC)?;
        out.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 24_000)?;
        let audio = sink.AddStream(&out)?;
        let input = audio_type(&MFAudioFormat_PCM)?;
        input.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, 4)?;
        input.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, SAMPLE_RATE * 4)?;
        sink.SetInputMediaType(audio, &input, None)?;
        sink.BeginWriting()?;

        let hns = |num: u64, per_second: u64| (num * 10_000_000 / per_second) as i64;
        let per_frame = (SAMPLE_RATE / SRC_FPS) as u64;
        for n in 0..SRC_FRAMES {
            let (t0, t1) = (hns(n as u64, SRC_FPS as u64), hns(n as u64 + 1, SRC_FPS as u64));
            write(&sink, video, &frame(n), t0, t1 - t0)?;
            let (s0, s1) = (n as u64 * per_frame, (n as u64 + 1) * per_frame);
            let silent = (silent_until * SAMPLE_RATE as f64) as u64;
            let pcm: Vec<u8> = tone_pcm16(s0, s1, TONE_HZ, TONE_LEVEL).iter().enumerate()
                .flat_map(|(i, s)| (if s0 + (i as u64 / 2) < silent { 0i16 } else { *s }).to_le_bytes()).collect();
            let (a0, a1) = (hns(s0, SAMPLE_RATE as u64), hns(s1, SAMPLE_RATE as u64));
            write(&sink, audio, &pcm, a0, a1 - a0)?;
        }
        sink.Finalize()
    }

    pub(super) unsafe fn write(sink: &IMFSinkWriter, stream: u32, bytes: &[u8], time: i64, duration: i64) -> windows::core::Result<()> {
        let buffer = MFCreateMemoryBuffer(bytes.len() as u32)?;
        let mut data = std::ptr::null_mut::<u8>();
        buffer.Lock(&mut data, None, None)?;
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), data, bytes.len());
        buffer.Unlock()?;
        buffer.SetCurrentLength(bytes.len() as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buffer)?;
        sample.SetSampleTime(time)?;
        sample.SetSampleDuration(duration)?;
        sink.WriteSample(stream, &sample)
    }

    // MARK: Probing

    pub(super) struct ProbeWant { pub(super) kind: MediaKind, pub(super) seconds: f64, pub(super) size: (u32, u32), pub(super) audio: bool }

    impl ProbeWant {
        pub(super) fn video(seconds: f64, w: u32, h: u32, audio: bool) -> ProbeWant { ProbeWant { kind: MediaKind::Video, seconds, size: (w, h), audio } }
        pub(super) fn image(w: u32, h: u32) -> ProbeWant { ProbeWant { kind: MediaKind::Image, seconds: 0.0, size: (w, h), audio: false } }
        pub(super) fn audio(seconds: f64) -> ProbeWant { ProbeWant { kind: MediaKind::Audio, seconds, size: (0, 0), audio: true } }
    }

    pub(super) fn probe_check(report: &mut Report, path: &Path, want: ProbeWant) -> Option<Probe> {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        report.step(&format!("probe {name}"), |r| {
            let p = media::probe(path)?;
            r.check(&format!("{name}: kind"), p.kind == want.kind, format!("{:?}", p.kind));
            let secs = p.duration.as_seconds();
            // AAC adds a little at the start and end; a frame and a bit is allowed.
            r.check(&format!("{name}: length"), (secs - want.seconds).abs() <= 0.05, format!("{secs:.4} s (want {:.4})", want.seconds));
            r.check(&format!("{name}: size"), (p.width, p.height) == (want.size.0 as i64, want.size.1 as i64),
                    format!("{}×{}", p.width, p.height));
            r.check(&format!("{name}: has sound"), p.has_audio == want.audio, format!("{}", p.has_audio));
            if want.kind == MediaKind::Video {
                let fps = p.frame_rate.map(|f| f.per_second());
                r.check(&format!("{name}: frame rate"), fps.is_some_and(|f| (f - SRC_FPS as f64).abs() < 0.01), format!("{fps:?}"));
            }
            Ok(p)
        })
    }

    // MARK: Pictures

    /// Asks until it gives something, for at most `limit`.
    pub(super) fn wait_for<T>(limit: Duration, mut ask: impl FnMut() -> Option<T>) -> Option<T> {
        let t = Instant::now();
        loop {
            if let Some(v) = ask() { return Some(v); }
            if t.elapsed() > limit { return None; }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// The frame showing at `t`, waiting until the server has exactly that one (it hands out the nearest it has
    /// while it decodes). Err with what it had when it never came.
    pub(super) fn exact_frame(server: &FrameServer, path: &Path, t: f64, max_width: u32, fps: u32) -> Result<Arc<media::Frame>, String> {
        let want = FrameRate::new(fps as i64, 1).floor(Time::seconds(t));
        let started = Instant::now();
        let mut last = None;
        while started.elapsed() < Duration::from_secs(20) {
            if let Some(f) = server.frame(path, Time::seconds(t), false, max_width) {
                if f.time == want { return Ok(f); }
                last = Some(f.time);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        Err(format!("the frame at {:.4} s never came in 20 s (last given: {:?})", want.as_seconds(), last.map(|t| t.as_seconds())))
    }

    pub(super) fn source_frame_check(r: &mut Report, server: &FrameServer, path: &Path, t: f64, max_width: u32) {
        let name = format!("source {t} s @{max_width}");
        let started = Instant::now();
        let f = match exact_frame(server, path, t, max_width, SRC_FPS) {
            Ok(f) => f,
            Err(e) => { r.check(&format!("{name}: decoded"), false, e); return; }
        };
        r.check(&format!("{name}: decoded"), true, format!("in {:.0} ms", started.elapsed().as_secs_f64() * 1000.0));
        let want_size = (max_width.min(SRC_W), max_width.min(SRC_W) * SRC_H / SRC_W);
        r.check(&format!("{name}: size"), (f.width, f.height) == want_size, format!("{}×{} (want {}×{})", f.width, f.height, want_size.0, want_size.1));
        check_pattern(r, &name, &f, (t * SRC_FPS as f64).floor() as u32, 0.0, 30.0);
    }

    /// Checks a picture against pattern frame `n`: its second's colour, its frame counter (±`slack` frames) and
    /// where the square is.
    pub(super) fn check_pattern(r: &mut Report, name: &str, f: &media::Frame, n: u32, slack: f64, tolerance: f64) {
        let want = SECOND_COLOURS[(n / SRC_FPS).min(3) as usize];
        let c = patch(f.width, f.height, &f.rgba, 160.0, 90.0);
        r.check(&format!("{name}: colour"), near(c, want, tolerance), format!("{} (want {want:?})", show(c)));
        let g = patch(f.width, f.height, &f.rgba, 480.0, 90.0);
        let got = frame_from_grey((g[0] + g[1] + g[2]) / 3.0);
        r.check(&format!("{name}: frame number"), (got - n as f64).abs() <= slack + 0.75,
                format!("grey {} reads as frame {got:.1} (want {n})", show(g)));
        let sq = square_x(f.width, f.height, &f.rgba);
        let want_x = (n * 4) as f64;
        r.check(&format!("{name}: moving square"), sq.is_some_and(|x| (x - want_x).abs() <= 3.0 + slack * 4.0),
                format!("left edge at {sq:?} (want {want_x})"));
    }

    // MARK: Waveforms

    pub(super) fn waveform_check(r: &mut Report, waves: &media::waveform::Waveforms, path: &Path, seconds: f64, level: f64) {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let Some(w) = wait_for(Duration::from_secs(30), || waves.waveform(path)) else {
            r.check(&format!("{name}: waveform made"), false, "nothing within 30 s");
            return;
        };
        r.check(&format!("{name}: waveform length"), (w.duration().as_seconds() - seconds).abs() < 0.05,
                format!("{:.3} s (want {seconds})", w.duration().as_seconds()));
        let (low, high) = w.peaks(TimeRange::new(Time::seconds(0.2), Time::seconds(seconds - 0.4)), 8);
        let top = high.iter().cloned().fold(f32::MIN, f32::max) as f64;
        let bottom = low.iter().cloned().fold(f32::MAX, f32::min) as f64;
        let all = high.iter().all(|&h| (h as f64 - level).abs() < level * 0.2);
        r.check(&format!("{name}: peaks"), all && (top - level).abs() < level * 0.2 && (bottom + level).abs() < level * 0.2,
                format!("highest {top:.3}, lowest {bottom:.3} (want ±{level}), columns {high:?}"));
    }

    // MARK: The project

    pub(super) fn item(name: &str, file: &Path, p: &Probe) -> MediaItem {
        MediaItem {
            id: Id::new(), name: name.into(), kind: p.kind,
            file_name: file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            duration: p.duration, width: p.width, height: p.height, frame_rate: p.frame_rate, has_audio: p.has_audio,
            extra: Default::default(),
        }
    }

    pub(super) fn secs(s: f64) -> Time { Time::seconds(s) }

    /// The project the export is checked against (30 fps, 640×360):
    /// - V1 0–1 s: the video's 0–1 s (red), fading in over 0.5 s, its sound fading in too;
    /// - V1 1–2 s: the video's 1–3 s at 2× (green then blue), with a 0.2 s cross dissolve from the clip before;
    /// - V1 2–3 s: the PNG; 3–3.5 s nothing;
    /// - V2 0–1 s: a title;
    /// - A1: the video's sound under its pictures (0–2 s), and tone.wav at 3.5–5.5 s.
    pub(super) fn build_project(r: &mut Report, _media: &Path, files: &Files, vp: &Probe, sp: &Probe, wp: &Probe) -> Result<Project, String> {
        let e = |what: &str| { let what = what.to_string(); move |err: editor_core::EditError| format!("{what}: {err:?}") };
        let mut p = Project::new("Self-test");
        p.settings.width = SRC_W as i64;
        p.settings.height = SRC_H as i64;
        p.settings.frame_rate = FrameRate::new(SRC_FPS as i64, 1);
        p.settings.size_chosen = true;
        let (v1, a1) = (p.tracks[0].id, p.tracks[1].id);
        let video = item("pattern", &files.video, vp);
        let still = item("still", &files.still, sp);
        let wav = item("tone", &files.wav, wp);
        let (video_id, still_id, wav_id) = (video.id, still.id, wav.id);
        p.media.extend([video, still, wav]);

        let placed = p.insert(video_id, v1, Time::ZERO, PlaceMode::NearestFree, true).map_err(e("place the video"))?;
        r.check("place: linked sound", placed.link_id.is_some(), format!("{:?}", placed.link_id));
        p.trim_end(placed.id, secs(3.0), false).map_err(e("trim"))?;
        let (first, second) = p.split(placed.id, secs(1.0)).map_err(e("split"))?;
        p.set_speed(second, 2.0).map_err(e("speed"))?;
        p.set_transition(second, Some(Transition::new(TransitionKind::CrossDissolve, secs(0.2)))).map_err(e("transition"))?;
        // The fade in on both the picture and its sound (the linked clip starting at 0).
        for track in p.tracks.iter_mut() {
            for clip in track.clips.iter_mut() {
                if clip.media_id == video_id && clip.start == Time::ZERO { clip.fade_in = secs(0.5); }
            }
        }
        let still_clip = p.insert(still_id, v1, secs(2.0), PlaceMode::NearestFree, false).map_err(e("place the picture"))?;
        p.trim_end(still_clip.id, secs(3.0), false).map_err(e("trim the picture"))?;
        p.insert(wav_id, a1, secs(3.5), PlaceMode::NearestFree, false).map_err(e("place the sound"))?;
        let title = crate::editor::looks::add_title(&mut p, Time::ZERO).map_err(e("add a title"))?;
        p.trim_end(title, secs(1.0), false).map_err(e("trim the title"))?;

        let problems = p.problems();
        r.check("no problems in the project", problems.is_empty(), format!("{problems:?}"));
        let layout: Vec<String> = p.tracks.iter().map(|t| {
            let clips: Vec<String> = t.clips.iter().map(|c| {
                let name = p.media_item(c.media_id).map(|m| m.name.clone()).unwrap_or_default();
                format!("{name} {:.3}+{:.3} (from {:.3}, ×{}{}{})", c.start.as_seconds(), c.duration.as_seconds(),
                        c.source_start.as_seconds(), c.speed,
                        if c.fade_in > Time::ZERO { format!(", fade in {:.2}", c.fade_in.as_seconds()) } else { String::new() },
                        c.transition_in.map(|t| format!(", {:?} {:.2}", t.kind, t.duration.as_seconds())).unwrap_or_default())
            }).collect();
            format!("{} [{}]", t.name, clips.join("; "))
        }).collect();
        let first_clip = p.clip(first).cloned();
        let second_clip = p.clip(second).cloned();
        r.check("split and speed", first_clip.as_ref().is_some_and(|c| c.start == Time::ZERO && c.duration == secs(1.0))
                && second_clip.as_ref().is_some_and(|c| c.start == secs(1.0) && c.duration == secs(1.0) && c.speed == 2.0
                    && c.source_start == secs(1.0)),
                layout.join(" | "));
        r.check("length", p.duration() == secs(5.5), format!("{:.4} s (want 5.5)", p.duration().as_seconds()));
        Ok(p)
    }

    // MARK: The export

    pub(super) fn export_frames_check(r: &mut Report, server: &FrameServer, path: &Path) {
        // (time, what should be there)
        let pattern_at = |r: &mut Report, t: f64, n: u32| {
            let name = format!("export {t} s");
            match exact_frame(server, path, t, 640, SRC_FPS) {
                Ok(f) => check_pattern(r, &name, &f, n, 0.0, 40.0),
                Err(e) => { r.check(&format!("{name}: decoded"), false, e); }
            }
        };
        // The first clip, faded in by now: three frames in a row (a frame stamped a hair late once repeated the
        // one before), then source frame 18.
        pattern_at(r, 0.5, 15);
        pattern_at(r, 0.5 + 1.0 / 30.0, 16);
        pattern_at(r, 0.5 + 2.0 / 30.0, 17);
        pattern_at(r, 0.6, 18);
        // The second clip at 2×: 1.25 s is in timeline frame 37 (1.233 s), which shows source 1 + 2 × 0.233 s, frame
        // 44; 1.75 s is in frame 52, showing source frame 74.
        pattern_at(r, 1.25, 44);
        pattern_at(r, 1.75, 74);

        let get = |t: f64| exact_frame(server, path, t, 640, SRC_FPS);
        match (get(0.1), get(0.6)) {
            (Ok(a), Ok(b)) => {
                let (ca, cb) = (patch(a.width, a.height, &a.rgba, 160.0, 90.0), patch(b.width, b.height, &b.rgba, 160.0, 90.0));
                r.check("export: fade in", ca[0] < cb[0] * 0.75 && cb[0] > 150.0, format!("red at 0.1 s {}, at 0.6 s {}", show(ca), show(cb)));
            }
            (a, b) => { r.check("export: fade in", false, format!("{:?} / {:?}", a.err(), b.err())); }
        }
        match (get(0.5), get(1.5)) {
            (Ok(a), Ok(b)) => {
                let (wa, wb) = (white_pixels(a.width, a.height, &a.rgba, 140.0..220.0), white_pixels(b.width, b.height, &b.rgba, 140.0..220.0));
                r.check("export: title shown 0–1 s", wa > 100 && wb < 10, format!("white pixels in the middle: {wa} at 0.5 s, {wb} at 1.5 s"));
            }
            (a, b) => { r.check("export: title", false, format!("{:?} / {:?}", a.err(), b.err())); }
        }
        // Each part starts and ends on its own frame: the title's last frame is 29, the picture's first is 60. A
        // picture stored late against its sound fails these.
        let whites = |t: f64| get(t).map(|f| white_pixels(f.width, f.height, &f.rgba, 140.0..220.0));
        match (whites(29.0 / 30.0), whites(1.0)) {
            (Ok(a), Ok(b)) => { r.check("export: the title ends after frame 29", a > 100 && b < 10, format!("white pixels {a} at frame 29, {b} at frame 30")); }
            (a, b) => { r.check("export: the title ends after frame 29", false, format!("{a:?} / {b:?}")); }
        }
        match (get(59.0 / 30.0), get(2.0)) {
            (Ok(a), Ok(b)) => {
                let (ca, cb) = (patch(a.width, a.height, &a.rgba, 160.0, 90.0), patch(b.width, b.height, &b.rgba, 160.0, 90.0));
                r.check("export: the picture starts on frame 60", near(ca, SECOND_COLOURS[2], 40.0) && near(cb, STILL_COLOUR, 30.0),
                        format!("{} at frame 59, {} at frame 60", show(ca), show(cb)));
            }
            (a, b) => { r.check("export: the picture starts on frame 60", false, format!("{:?} / {:?}", a.err(), b.err())); }
        }
        match get(2.5) {
            Ok(f) => {
                let (a, b) = (patch(f.width, f.height, &f.rgba, 160.0, 90.0), patch(f.width, f.height, &f.rgba, 480.0, 270.0));
                r.check("export: picture 2–3 s", near(a, STILL_COLOUR, 30.0) && near(b, STILL_COLOUR, 30.0),
                        format!("{} and {} (want {STILL_COLOUR:?} all over)", show(a), show(b)));
            }
            Err(e) => { r.check("export: picture 2–3 s", false, e); }
        }
        for t in [3.25, 4.5] {
            match get(t) {
                Ok(f) => {
                    let brightest = f.rgba.chunks_exact(4).map(|p| p[0].max(p[1]).max(p[2])).max().unwrap_or(0);
                    r.check(&format!("export: black at {t} s"), brightest < 40, format!("brightest value {brightest}"));
                }
                Err(e) => { r.check(&format!("export: black at {t} s"), false, e); }
            }
        }
    }

    pub(super) fn export_sound_check(r: &mut Report, path: &Path) -> Result<(), String> {
        let mut source = media::open_sound_source(path, Time::ZERO)?;
        let rate = source.rate();
        r.check("export sound: rate", rate == SAMPLE_RATE, format!("{rate} Hz"));
        let mut samples: Vec<f32> = vec![];
        while let Some((first, chunk)) = source.read() {
            // Numbered from the file's start: put each piece where it belongs (AAC's first piece may start early).
            let at = first.max(0) as usize * 2;
            let skip = if first < 0 { (-first) as usize * 2 } else { 0 };
            if skip >= chunk.len() { continue; }
            if samples.len() < at { samples.resize(at, 0.0); }
            samples.truncate(at);
            samples.extend_from_slice(&chunk[skip..]);
        }
        let seconds = samples.len() as f64 / 2.0 / rate as f64;
        r.check("export sound: length", (seconds - 5.5).abs() < 0.1, format!("{seconds:.3} s of sound"));
        let tone_rms = TONE_LEVEL / 2f64.sqrt();
        let wav_rms = WAV_LEVEL / 2f64.sqrt();
        let windows: [(&str, f64, f64, f64, f64); 5] = [
            ("the video's tone", 0.6, 0.9, tone_rms * 0.8, tone_rms * 1.2),
            ("the 2× clip's tone", 1.3, 1.7, tone_rms * 0.8, tone_rms * 1.2),
            ("silence under the picture", 2.2, 2.8, 0.0, 0.01),
            ("silence in the gap", 3.05, 3.45, 0.0, 0.01),
            ("tone.wav", 3.7, 5.3, wav_rms * 0.8, wav_rms * 1.2),
        ];
        for (name, a, b, lo, hi) in windows {
            let v = rms(&samples, rate, a, b);
            r.check(&format!("export sound: {name} ({a}–{b} s)"), v >= lo && v <= hi, format!("RMS {v:.4} (want {lo:.3}–{hi:.3})"));
        }
        let early = rms(&samples, rate, 0.02, 0.1);
        let full = rms(&samples, rate, 0.6, 0.9);
        r.check("export sound: fade in", early < full * 0.5, format!("RMS {early:.4} at 0.02–0.1 s, {full:.4} at 0.6–0.9 s"));
        let p = pitch(&samples, rate, 0.6, 0.9);
        r.check("export sound: pitch of the video's tone", (p - TONE_HZ).abs() < TONE_HZ * 0.03, format!("{p:.1} Hz (want {TONE_HZ})"));
        let p2 = pitch(&samples, rate, 1.3, 1.7);
        log(&format!("note: the 2× clip's tone is at {p2:.1} Hz (440 if its pitch is kept, 880 if not)"));
        let p = pitch(&samples, rate, 3.7, 5.3);
        r.check("export sound: pitch of tone.wav", (p - WAV_HZ).abs() < WAV_HZ * 0.03, format!("{p:.1} Hz (want {WAV_HZ})"));
        // The sound should start with the picture: the tone's start (after the fade) shouldn't be shifted.
        let onset = (0..samples.len() / 2).find(|&i| samples[i * 2].abs() > 0.02).map(|i| i as f64 / rate as f64);
        r.check("export sound: starts at the start", onset.is_some_and(|s| s < 0.1), format!("first sound at {onset:?} s"));
        Ok(())
    }

    // MARK: Playing

    pub(super) fn has_output_device() -> Result<(), String> {
        // SAFETY: COM was started on this thread in `run_checks`.
        unsafe {
            let e: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| e.message())?;
            e.GetDefaultAudioEndpoint(eRender, eConsole).map(|_| ()).map_err(|e| e.message())
        }
    }

    pub(super) fn playback_check(r: &mut Report, project: &Project, media_folder: &Path) {
        let device = has_output_device();
        let clips = media::sound_clips(project, media_folder);
        r.check("sound clips for the player", clips.len() >= 3, format!("{} clips", clips.len()));
        let mut player = media::AudioPlayer::new();
        let from = secs(3.6);
        player.play(clips, from);
        let started = Instant::now();
        let mut loudest = media::AudioLevels::FLOOR;
        std::thread::sleep(Duration::from_millis(300));
        let _ = player.meters();
        while started.elapsed() < Duration::from_millis(1300) {
            std::thread::sleep(Duration::from_millis(100));
            let m = player.meters();
            loudest = loudest.max(m.channels[0].peak).max(m.channels[1].peak);
        }
        let position = player.position();
        let elapsed = started.elapsed().as_secs_f64();
        player.stop();
        let moved = position.map(|p| (p - from).as_seconds());
        r.check("the playhead moves with the sound", moved.is_some_and(|m| m > elapsed * 0.6 && m < elapsed + 0.5),
                format!("moved {moved:?} s in {elapsed:.2} s"));
        match device {
            Ok(()) => {
                // tone.wav is −12 dBFS at its peaks.
                let want = 20.0 * WAV_LEVEL.log10();
                r.check("heard through the sound card (meters)", (loudest - want).abs() < 3.0, format!("loudest peak {loudest:.1} dBFS (want about {want:.1})"));
            }
            Err(e) => r.skip("heard through the sound card", format!("this computer has no sound output ({e})")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_pattern() {
        assert_eq!(pattern(0, 10, 10), SECOND_COLOURS[0]);
        assert_eq!(pattern(45, 10, 10), SECOND_COLOURS[1]);
        assert_eq!(pattern(119, 10, 10), SECOND_COLOURS[3]);
        assert_eq!(pattern(18, 400, 10), [52; 3]);
        assert_eq!(pattern(10, 41, 300), [235; 3]);
        assert_eq!(pattern(10, 39, 300), [30; 3]);
        assert_eq!(frame_from_grey(counter_grey(77) as f64), 77.0);
    }

    #[test]
    fn nv12_of_grey_and_colour() {
        // Neutral greys have no colour; video range puts black at 16 and white at 235.
        let (y, cb, cr) = rgb_to_ycbcr([255, 255, 255]);
        assert!((y - 235.0).abs() < 1e-9 && (cb - 128.0).abs() < 1e-9 && (cr - 128.0).abs() < 1e-9);
        assert!((rgb_to_ycbcr([0, 0, 0]).0 - 16.0).abs() < 1e-9);
        let nv12 = pattern_nv12(0);
        assert_eq!(nv12.len(), (SRC_W * SRC_H * 3 / 2) as usize);
        // Top right is grey 16: Y = 16 + 219·16/255, no colour.
        let w = SRC_W as usize;
        assert_eq!(nv12[10 * w + 400], (16.0 + 219.0 * 16.0 / 255.0f64).round() as u8);
        let uv = w * SRC_H as usize + 5 * w + 400;
        assert_eq!((nv12[uv], nv12[uv + 1]), (128, 128));
        // Top left is red: more red than blue difference.
        let uv = w * SRC_H as usize + 5 * w + 100;
        assert!(nv12[uv + 1] > 170 && nv12[uv] < 128);
    }

    #[test]
    fn wav_file() {
        let b = wav_bytes(0.5, 1000.0, 0.25);
        assert_eq!(&b[0..4], b"RIFF");
        assert_eq!(&b[8..16], b"WAVEfmt ");
        assert_eq!(b.len(), 44 + 24_000 * 4);
        assert_eq!(u32::from_le_bytes([b[4], b[5], b[6], b[7]]) as usize, b.len() - 8);
    }

    #[test]
    fn reading_pictures() {
        let (w, h) = (SRC_W, SRC_H);
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        for y in 0..h {
            for x in 0..w {
                let c = pattern(33, x, y);
                let i = ((y * w + x) * 4) as usize;
                rgba[i..i + 3].copy_from_slice(&c);
                rgba[i + 3] = 255;
            }
        }
        assert!(near(patch(w, h, &rgba, 160.0, 90.0), SECOND_COLOURS[1], 0.5));
        assert_eq!(frame_from_grey(patch(w, h, &rgba, 480.0, 90.0)[0]), 33.0);
        assert_eq!(square_x(w, h, &rgba), Some(132.0));
        assert_eq!(white_pixels(w, h, &rgba, 140.0..220.0), 0);
    }

    #[test]
    fn reading_sound() {
        let samples: Vec<f32> = tone_pcm16(0, 48_000, 440.0, 0.5).iter().map(|&s| s as f32 / 32767.0).collect();
        let v = rms(&samples, 48_000, 0.1, 0.9);
        assert!((v - 0.5 / 2f64.sqrt()).abs() < 0.001, "{v}");
        let p = pitch(&samples, 48_000, 0.1, 0.9);
        assert!((p - 440.0).abs() < 3.0, "{p}");
        assert_eq!(rms(&samples, 48_000, 2.0, 3.0), 0.0);
    }
}
