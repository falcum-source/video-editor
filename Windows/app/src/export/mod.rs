//! Exporting the timeline to an .mp4 file: H.264 (or HEVC) video and AAC sound, written by Windows' own media
//! engine (Media Foundation), on a thread of its own.
//!
//! THE INTERFACE: `ExportSettings` and `ExportJob` below. Start a job with `ExportJob::start`, show its `progress`,
//! check `is_done` now and then; `cancel` stops it and deletes the half-written file. Dropping a job that is still
//! running cancels it.
//!
//! A media file that can't be read (moved, deleted, damaged) doesn't stop the export: its clips are black and
//! silent, the export still succeeds, and `missing_files` names those files so the screen can say so.
//!
//! How it works: every frame is drawn on the processor (picture.rs) from each clip's frames, decoded in order with
//! one seek per clip, never per frame; the sound is mixed at 48 kHz (sound.rs, or media::mix with a loudness target, measured first); the timeline rules are in plan.rs,
//! the same as the iPad app's. Only reading files and encoding are Windows' (windows_media.rs, windows_writer.rs).

// Elsewhere only the platform-neutral parts are built, for their tests: nothing calls them outside the tests.
#![cfg_attr(not(windows), allow(dead_code))]

pub mod audio_only;
mod driver;
pub mod encoders;
mod frame_copy;
pub(crate) mod mp4_text;
mod gif;
pub mod stills;
pub mod options;
pub(crate) mod p010;
mod picture;
pub(crate) mod plan;
pub mod smoke;
mod smart;
mod sound;
mod title;
pub(crate) mod tween;
pub(crate) mod flow_blur;

#[cfg(windows)]
mod windows_media;
#[cfg(windows)]
mod windows_writer;
#[cfg(windows)]
mod windows_card_out;
#[cfg(windows)]
mod windows_smart;

// The preview draws its frames with the export's drawer (ui/program.rs).
#[cfg(windows)]
pub(crate) use driver::measure_export;
pub(crate) use driver::{card_renderer, draw_frame, draw_frame_gpu, draw_frames, time_export, Kept, Media, PatternMedia, VideoSource};
// And the Effects tab's previews (ui/effect_previews.rs).
pub(crate) use sound::SoundSource;
pub(crate) use picture::Picture;
#[cfg(windows)]
pub(crate) use picture::quarter_turns;
#[cfg(windows)]
pub(crate) use windows_media::read_p010;
/// The processor's 10-bit conversions, which the GPU renderer's tests compare with.
#[cfg(test)]
pub(crate) use picture::{to_p010, to_p010_hdr};
pub(crate) use title::TitleLook;

/// Windows' own reading and text drawing, for the preview's titles. Elsewhere: Err.
#[cfg(windows)]
pub(crate) fn system_media() -> Result<Box<dyn Media>, String> {
    windows_media::MfMedia::new().map(|m| Box::new(m) as Box<dyn Media>)
}
#[cfg(not(windows))]
pub(crate) fn system_media() -> Result<Box<dyn Media>, String> { Err("Drawing titles needs Windows.".into()) }

// What the export dialog builds on.
#[allow(unused_imports)]
pub use audio_only::{AudioExportSettings, AudioFormat};
#[allow(unused_imports)]
pub use encoders::{available_encoders, EncoderInfo};
#[allow(unused_imports)]
pub use smoke::{export_smoke, SmokeReport};
#[allow(unused_imports)]
pub use options::{AacBitrate, ColourTags, Container, EncodeOptions, EncodePlan, SettingsError, VideoBitrate, VideoSound};

use editor_core::{FrameRate, Project, Time, TimeRange};
use parking_lot::Mutex;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;

/// How much the file is squeezed: a bigger file looks better.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Quality { High, Medium, Small }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Codec {
    /// Plays everywhere.
    H264,
    /// About a third smaller for the same look; needs a recent computer or phone to play. When this computer can't
    /// write it, H.264 is written instead.
    Hevc,
    /// About half the size of H.264 for the same look; only on graphics chips that have an AV1 encoder (NVIDIA RTX
    /// 40, Intel Arc, AMD RX 7000 and newer). Elsewhere HEVC, then H.264, is written instead.
    Av1,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ExportSettings {
    pub width: u32,
    pub height: u32,
    pub frame_rate: FrameRate,
    pub quality: Quality,
    pub codec: Codec,
    /// Bring the whole mix to this loudness (under a −1 dBTP true-peak ceiling), as the iPad's
    /// `ExportSettings.loudnessTarget`. None: the mix as it is. Costs a first pass over the sound.
    pub loudness_target: Option<crate::media::audio_fx::LoudnessTarget>,
    /// The part of the timeline (in to out, a clip); None: all of it. The file starts at its start.
    pub range: Option<TimeRange>,
}

impl ExportSettings {
    /// The project's own size and frame rate, high quality, H.264.
    pub fn for_project(p: &Project) -> Self {
        ExportSettings {
            width: p.settings.width.clamp(16, 8192) as u32,
            height: p.settings.height.clamp(16, 8192) as u32,
            frame_rate: p.settings.frame_rate,
            quality: Quality::High,
            codec: Codec::H264,
            loudness_target: None,
            range: None,
        }
        .checked()
    }

    /// The stretch to export, as the iPad's `ExportRange.resolve`: on the project's frames (the start down, the end
    /// up but not past the timeline's end) and inside the timeline; None when that is empty.
    pub fn resolved_range(&self, p: &Project) -> Option<TimeRange> {
        let total = p.duration();
        let wanted = self.range.unwrap_or(TimeRange::new(Time::ZERO, total));
        let rate = p.settings.frame_rate;
        let start = rate.floor(wanted.start).max(Time::ZERO).min(total);
        let end = rate.ceil(wanted.end()).min(total);
        (end > start).then(|| TimeRange::new(start, end - start))
    }

    /// Sizes encoders accept: even, 16 to 8192 pixels.
    fn checked(self) -> Self {
        let fix = |v: u32| v.clamp(16, 8192) & !1;
        ExportSettings { width: fix(self.width), height: fix(self.height), ..self }
    }

    /// Bits per second of video: a share of a bit per pixel per frame, less for HEVC, which squeezes better.
    pub fn video_bitrate(&self) -> u32 {
        let pixels_per_second = self.width as f64 * self.height as f64 * self.frame_rate.per_second();
        let bits_per_pixel = match self.quality { Quality::High => 0.3, Quality::Medium => 0.15, Quality::Small => 0.07 };
        let codec = match self.codec { Codec::H264 => 1.0, Codec::Hevc => 0.65, Codec::Av1 => 0.5 };
        (pixels_per_second * bits_per_pixel * codec).clamp(1_000_000.0, 150_000_000.0) as u32
    }

    /// Bytes per second of AAC sound (one of the rates Windows' AAC encoder takes: 12 000, 16 000, 20 000, 24 000).
    pub fn audio_bytes_per_second(&self) -> u32 {
        match self.quality { Quality::High | Quality::Medium => 24_000, Quality::Small => 16_000 }
    }
}

/// What the export's thread and the screen share.
#[derive(Default)]
pub(crate) struct Shared {
    /// f32 bits, 0…1.
    progress: AtomicU32,
    cancel: AtomicBool,
    result: Mutex<Option<Result<(), String>>>,
    missing: Mutex<Vec<String>>,
    /// The encoder that is writing the file, once it has started; with notes on what isn't as asked.
    encoder: Arc<Mutex<Option<String>>>,
    /// Frames handed to the encoder on the graphics card, when the export draws on one (driver::CardOutput).
    card_out: driver::CardOutSlot,
}

impl Shared {
    #[cfg_attr(not(windows), allow(dead_code))]
    fn progress(&self) -> f32 { f32::from_bits(self.progress.load(Ordering::Relaxed)) }
    fn is_cancelled(&self) -> bool { self.cancel.load(Ordering::Relaxed) }
    #[cfg_attr(not(windows), allow(dead_code))]
    fn cancel(&self) { self.cancel.store(true, Ordering::SeqCst); }
    fn set_progress(&self, p: f32) { self.progress.store(p.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed); }
    /// Where the writer, on a thread of its own, says which encoder it got.
    #[cfg_attr(not(windows), allow(dead_code))]
    fn encoder_slot(&self) -> Arc<Mutex<Option<String>>> { self.encoder.clone() }
    /// Where the writer finds the card output.
    #[cfg_attr(not(windows), allow(dead_code))]
    fn card_out_slot(&self) -> driver::CardOutSlot { self.card_out.clone() }
}

/// An export running on its own thread.
pub struct ExportJob {
    shared: Arc<Shared>,
    thread: Option<JoinHandle<()>>,
}

impl ExportJob {
    /// Starts exporting `project` (its media files are in `media_folder`) to `output`, replacing a file there.
    // The dialog uses `start_with`; kept for callers happy with the defaults.
    #[allow(dead_code)]
    pub fn start(project: Project, media_folder: PathBuf, output: PathBuf, settings: ExportSettings) -> ExportJob {
        ExportJob::start_with(project, media_folder, output, settings, EncodeOptions::default())
    }

    /// As `start`, with the finer choices (file type, bitrate, key frames, 10-bit, colour tags, sound, hardware).
    /// Settings `EncodeOptions::resolve` refuses end the job at once with its reason.
    pub fn start_with(project: Project, media_folder: PathBuf, output: PathBuf, settings: ExportSettings, options: EncodeOptions) -> ExportJob {
        ExportJob::spawn(output, move |output, s| {
            let settings = settings.checked();
            run(&project, &media_folder, output, settings.clone(), options, s)?;
            // Soft subtitles and chapters go into the finished file. If they can't, the video is still good: it is kept,
            // and the encoder's notes say what is missing.
            if let Err(why) = mp4_text::embed(&project, output, mp4_text::Embed { range: settings.range, subtitles: options.embed_subtitles, chapters: options.embed_chapters }) {
                let mut note = s.encoder.lock();
                let said = format!("subtitles and chapters not added: {why}");
                *note = Some(match note.take() { Some(n) => format!("{n}; {said}"), None => said });
            }
            Ok(())
        })
    }

    /// Runs `work` on the export's thread: the file at `output` is replaced, and deleted if the work fails.
    fn spawn(output: PathBuf, work: impl FnOnce(&Path, &Shared) -> Result<(), String> + Send + 'static) -> ExportJob {
        let shared = Arc::new(Shared::default());
        let s = shared.clone();
        let thread = std::thread::Builder::new().name("export".into()).spawn(move || {
            let _ = std::fs::remove_file(&output);
            let result = work(&output, &s);
            if result.is_err() {
                remove_partial(&output);
            } else {
                s.set_progress(1.0);
            }
            *s.result.lock() = Some(result);
        });
        match thread {
            Ok(t) => ExportJob { shared, thread: Some(t) },
            Err(e) => {
                *shared.result.lock() = Some(Err(format!("Couldn't start the export: {e}")));
                ExportJob { shared, thread: None }
            }
        }
    }

    /// 0…1.
    pub fn progress(&self) -> f32 { f32::from_bits(self.shared.progress.load(Ordering::Relaxed)) }

    /// None while it runs; then Ok, or the reason it stopped (also after `cancel`).
    pub fn is_done(&self) -> Option<Result<(), String>> { self.shared.result.lock().clone() }

    /// Stops the export soon after and deletes the half-written file. `is_done` says when it has.
    pub fn cancel(&self) { self.shared.cancel.store(true, Ordering::SeqCst); }

    /// Media files that couldn't be read: their clips were exported black and silent. Complete once `is_done`.
    #[allow(dead_code)]
    pub fn missing_files(&self) -> Vec<String> { self.shared.missing.lock().clone() }

    /// Which encoder is writing the file ("NVIDIA HEVC Encoder MFT (graphics chip)"), and anything not as asked;
    /// None until it has started.
    #[allow(dead_code)]
    pub fn encoder(&self) -> Option<String> { self.shared.encoder.lock().clone() }
}

impl Drop for ExportJob {
    fn drop(&mut self) {
        if let Some(t) = self.thread.take() {
            if self.is_done().is_none() { self.cancel(); }
            let _ = t.join();
        }
    }
}

/// Deletes what was written of a file that failed or was cancelled. Windows can hold a file a moment after it is
/// closed, so it tries a few times.
fn remove_partial(output: &Path) {
    for _ in 0..20 {
        if std::fs::remove_file(output).is_ok() || !output.exists() { return; }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

#[cfg(windows)]
fn run(project: &Project, folder: &Path, output: &Path, settings: ExportSettings, options: EncodeOptions, shared: &Shared) -> Result<(), String> {
    // Smart rendering: untouched stretches of files copied as they are, only the rest encoded.
    // `DESTINOVA_SMART_RENDER=off` always encodes.
    if std::env::var("DESTINOVA_SMART_RENDER").map_or(true, |v| v != "off") {
        match smart::parts(project, folder, &settings, &options) {
            Ok(parts) => match windows_smart::run(project, folder, output, &settings, &options, parts, shared) {
                Ok(result) => {
                    *NOT_COPIED.lock() = None;
                    return result;
                }
                // Not copyable after all (no stretch between key frames, streams that can't be joined, …).
                Err(why) => log_not_copied(&why),
            },
            Err(why) => log_not_copied(&why),
        }
    }
    encode(project, folder, output, settings, options, shared)
}

/// The usual export: every frame drawn and encoded.
#[cfg(windows)]
fn encode(project: &Project, folder: &Path, output: &Path, settings: ExportSettings, options: EncodeOptions, shared: &Shared) -> Result<(), String> {
    let plan = options.resolve(&settings, &available_encoders()).map_err(|e| e.to_string())?;
    let mut media = windows_media::MfMedia::new()?;
    // Drawn in 10 bits when the first choice of encoder takes them; a fallback to 8 bits gets them rounded.
    let deep = plan.attempts.first().is_some_and(|a| a.ten_bit);
    let encoder = windows_writer::make_encoder(output.to_path_buf(), settings, plan, shared.encoder_slot(), shared.card_out_slot());
    // Captions off: their tracks are hidden in what is drawn (the soft subtitle track, when there is one, is apart).
    let shown = if options.captions { project.clone() } else { project.hiding_captions() };
    let out = driver::PictureOut { range: options.colour.range(), timecode: options.burn_timecode };
    driver::run_hdr(&shown, folder, &settings, &mut media, encoder, shared, deep, out)
}

/// Why an export wasn't copied (kept for the self-test and the log; nothing to tell the owner).
#[cfg_attr(not(windows), allow(dead_code))]
fn log_not_copied(why: &str) { *NOT_COPIED.lock() = Some(why.to_string()); }

/// Why the last export that could have been copied wasn't.
#[allow(dead_code)]
pub(crate) fn last_not_copied() -> Option<String> { NOT_COPIED.lock().clone() }

static NOT_COPIED: Mutex<Option<String>> = Mutex::new(None);

#[cfg(not(windows))]
fn run(_: &Project, _: &Path, _: &Path, _: ExportSettings, _: EncodeOptions, _: &Shared) -> Result<(), String> {
    Err("Exporting a video needs Windows.".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_from_the_project() {
        let mut p = Project::new("T");
        p.settings.width = 1081;
        p.settings.height = 1921;
        p.settings.frame_rate = FrameRate::NTSC30;
        let s = ExportSettings::for_project(&p);
        assert_eq!((s.width, s.height), (1080, 1920));
        assert_eq!(s.frame_rate, FrameRate::NTSC30);
        assert_eq!((s.quality, s.codec), (Quality::High, Codec::H264));
        p.settings.width = 3;
        assert_eq!(ExportSettings::for_project(&p).width, 16);
    }

    #[test]
    fn ranges_on_frames_inside_the_timeline() {
        let mut p = Project::new("T");
        p.settings.frame_rate = FrameRate::FPS25;
        let item = editor_core::MediaItem { id: Default::default(), name: "a".into(), kind: editor_core::MediaKind::Video,
            file_name: "a.mp4".into(), duration: Time::seconds(10.0), width: 16, height: 8, frame_rate: None,
            has_audio: false, extra: Default::default() };
        p.tracks[0].clips.push(editor_core::Clip::new(item.id, Time::ZERO, Time::seconds(4.0)));
        p.media.push(item);
        let mut s = ExportSettings::for_project(&p);
        assert_eq!(s.resolved_range(&p), Some(TimeRange::new(Time::ZERO, Time::seconds(4.0))));
        // Off the frames: the start goes down a frame, the end up one.
        s.range = Some(TimeRange::new(Time::seconds(1.01), Time::seconds(1.0)));
        assert_eq!(s.resolved_range(&p), Some(TimeRange::new(Time::seconds(1.0), Time::seconds(1.04))));
        s.range = Some(TimeRange::new(Time::seconds(3.0), Time::seconds(9.0)));
        assert_eq!(s.resolved_range(&p), Some(TimeRange::new(Time::seconds(3.0), Time::seconds(1.0))));
        s.range = Some(TimeRange::new(Time::seconds(4.0), Time::seconds(1.0)));
        assert_eq!(s.resolved_range(&p), None);
        s.range = Some(TimeRange::new(Time::seconds(2.0), Time::ZERO));
        assert_eq!(s.resolved_range(&p), None);
    }

    #[test]
    fn bitrates() {
        let p = Project::new("T");
        let mut s = ExportSettings::for_project(&p);
        assert_eq!(s.video_bitrate(), 18_662_400);
        s.quality = Quality::Small;
        let small = s.video_bitrate();
        s.codec = Codec::Hevc;
        assert!(s.video_bitrate() < small);
        assert_eq!(s.audio_bytes_per_second(), 16_000);
        s.width = 16;
        s.height = 16;
        assert_eq!(s.video_bitrate(), 1_000_000);
    }

    #[cfg(not(windows))]
    #[test]
    fn elsewhere_it_says_it_needs_windows() {
        let dir = std::env::temp_dir().join(format!("export-test-{}", std::process::id()));
        let job = ExportJob::start(Project::new("T"), dir.clone(), dir.join("out.mp4"), ExportSettings::for_project(&Project::new("T")));
        while job.is_done().is_none() { std::thread::sleep(std::time::Duration::from_millis(5)); }
        assert!(job.is_done().unwrap().is_err());
        assert_eq!(job.progress(), 0.0);
    }
}
