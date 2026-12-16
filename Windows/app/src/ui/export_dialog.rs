//! The Export window, a compact desktop dialog: a preset, then the video settings (file type, codec, size, frame
//! rate, quality, bitrate, key frames, 10-bit, the graphics chip's encoder), the sound (AAC rate or none, the
//! loudness finish, or the sound alone as WAV or M4A), the range (all, in to out, the selected clip) and the
//! estimated file size; then where to save, the progress of the export, and what came of it. Codecs this PC can't
//! write are greyed out, and what won't be quite as asked (a fallback, 8 bits) is said before starting. The export
//! itself runs on a thread of its own (`crate::export`); this only shows it.

use super::{icons, theme, widgets};
use crate::editor::{Editor, Waker};
use crate::export::{
    available_encoders, AacBitrate, AudioExportSettings, AudioFormat, Codec, ColourTags, Container, EncodeOptions,
    EncoderInfo, ExportJob, ExportSettings, Quality, VideoBitrate, VideoSound,
};
use editor_core::hdr::ProjectDynamicRange;
use crate::media::audio_fx::LoudnessTarget;
use crossbeam_channel::Receiver;
use editor_core::platform_presets::PlatformPreset;
use editor_core::{FrameRate, Project, TimeRange};
use egui::{Color32, RichText};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How often the progress is redrawn while exporting: often enough to look alive, without drawing every frame.
const PROGRESS_REDRAW: Duration = Duration::from_millis(250);
const WIDTH: f32 = 460.0;

/// The sizes offered. Each named size is the length of the picture's short side, so a portrait project exported
/// at "1080p" is 1080×1920, as phones label it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SizePreset { Project, Uhd, Hd, Sd, Vertical, Square }

impl SizePreset {
    const ALL: [SizePreset; 6] = [SizePreset::Project, SizePreset::Uhd, SizePreset::Hd, SizePreset::Sd, SizePreset::Vertical, SizePreset::Square];

    fn name(self) -> &'static str {
        match self { SizePreset::Project => "Project size", SizePreset::Uhd => "4K", SizePreset::Hd => "1080p", SizePreset::Sd => "720p", SizePreset::Vertical => "Vertical 9:16", SizePreset::Square => "Square 1:1" }
    }

    /// The exported size for a project of `width`×`height`: the same shape, its short side scaled to the preset's,
    /// in even numbers (encoders only take even sizes), 16 to 8192 pixels.
    pub fn size_for(self, width: u32, height: u32) -> (u32, u32) {
        // Phone shapes: the picture is placed inside the frame as each clip's Fit says (bars where the shape differs).
        match self { SizePreset::Vertical => return (1080, 1920), SizePreset::Square => return (1080, 1080), _ => {} }
        let short = match self { SizePreset::Project => return (even(width as f64), even(height as f64)), SizePreset::Uhd => 2160.0, SizePreset::Hd => 1080.0, SizePreset::Sd => 720.0, _ => unreachable!() };
        let (w, h) = (width.max(1) as f64, height.max(1) as f64);
        if w >= h { (even(w * short / h), even(short)) } else { (even(short), even(h * short / w)) }
    }
}

fn even(v: f64) -> u32 { (((v / 2.0).round() * 2.0) as u32).clamp(16, 8192) }

/// Which part of the timeline.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Part { All, InToOut, Clip }

/// Video with its sound, or the sound alone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode { Video, Sound(AudioFormat) }

/// What the person chose; kept while the project is open, so the next export starts from it.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Choice {
    size: SizePreset,
    quality: Quality,
    codec: Codec,
    /// None: the project's own.
    rate: Option<FrameRate>,
    options: EncodeOptions,
    mode: Mode,
    loudness: Option<LoudnessTarget>,
    part: Part,
    /// At most this many megabytes: the bitrate (and if needed the size and the sound) worked out to fit, by the
    /// core's size target (editor_core::export_size). None: as set.
    fit_mb: Option<f64>,
    /// The site the export is checked against (a platform preset's id): its limits and covered areas.
    site: Option<&'static str>,
}

impl Default for Choice {
    fn default() -> Self {
        Choice { size: SizePreset::Project, quality: Quality::High, codec: Codec::H264, rate: None, options: EncodeOptions::default(),
                 mode: Mode::Video, loudness: None, part: Part::All, fit_mb: None, site: None }
    }
}

impl Choice {
    fn settings(&self, p: &Project, range: Option<TimeRange>) -> ExportSettings {
        let mut s = ExportSettings::for_project(p);
        (s.width, s.height) = self.size.size_for(s.width, s.height);
        s.quality = self.quality;
        s.codec = self.codec;
        if let Some(r) = self.rate { s.frame_rate = r; }
        s.loudness_target = self.loudness;
        s.range = range;
        s
    }
}


impl Choice {
    /// The choices a saved preset keeps.
    fn user_preset(&self, name: String) -> super::export_presets::UserPreset {
        use super::export_presets::UserPreset;
        let o = &self.options;
        UserPreset {
            name,
            size: match self.size { SizePreset::Project => "project", SizePreset::Uhd => "uhd", SizePreset::Hd => "hd",
                                    SizePreset::Sd => "sd", SizePreset::Vertical => "vertical", SizePreset::Square => "square" }.into(),
            quality: match self.quality { Quality::High => "high", Quality::Medium => "medium", Quality::Small => "small" }.into(),
            codec: match self.codec { Codec::H264 => "h264", Codec::Hevc => "hevc", Codec::Av1 => "av1" }.into(),
            container: match o.container { Container::Mp4 => "mp4", Container::Mov => "mov" }.into(),
            rate: self.rate.map(|r| (r.numerator, r.denominator)),
            mbps: match o.bitrate { VideoBitrate::Mbps(m) => Some(m), _ => None },
            keyframe_seconds: o.keyframe_seconds,
            ten_bit: o.ten_bit,
            hardware: o.hardware,
            captions: o.captions,
            burn_timecode: o.burn_timecode,
            part: match self.part { Part::All => "all", Part::InToOut => "inToOut", Part::Clip => "clip" }.into(),
        }
    }

    /// Applies a saved preset; a word it doesn't know (a file from a newer version) leaves that choice as it was.
    fn apply_user_preset(&mut self, u: &super::export_presets::UserPreset) {
        match u.size.as_str() { "project" => self.size = SizePreset::Project, "uhd" => self.size = SizePreset::Uhd, "hd" => self.size = SizePreset::Hd,
                                "sd" => self.size = SizePreset::Sd, "vertical" => self.size = SizePreset::Vertical,
                                "square" => self.size = SizePreset::Square, _ => {} }
        match u.quality.as_str() { "high" => self.quality = Quality::High, "medium" => self.quality = Quality::Medium,
                                   "small" => self.quality = Quality::Small, _ => {} }
        match u.codec.as_str() { "h264" => self.codec = Codec::H264, "hevc" => self.codec = Codec::Hevc, "av1" => self.codec = Codec::Av1, _ => {} }
        match u.container.as_str() { "mp4" => self.options.container = Container::Mp4, "mov" => self.options.container = Container::Mov, _ => {} }
        self.rate = u.rate.filter(|(n, d)| *n > 0 && *d > 0).map(|(n, d)| FrameRate::new(n, d));
        self.options.bitrate = match u.mbps {
            Some(m) if m.is_finite() => { let (lo, hi) = crate::export::options::MBPS_RANGE; VideoBitrate::Mbps(m.clamp(lo, hi)) }
            _ => VideoBitrate::Auto,
        };
        self.options.keyframe_seconds = if u.keyframe_seconds.is_finite() { u.keyframe_seconds.clamp(0.0, 60.0) } else { 2.0 };
        (self.options.ten_bit, self.options.hardware, self.options.captions, self.options.burn_timecode) =
            (u.ten_bit, u.hardware, u.captions, u.burn_timecode);
        match u.part.as_str() { "all" => self.part = Part::All, "inToOut" => self.part = Part::InToOut, "clip" => self.part = Part::Clip, _ => {} }
    }
}

impl Choice {
    /// A site's ready-made export (editor_core::platform_presets) as the dialog's choices, and checked against it.
    fn apply_platform(&mut self, preset: &PlatformPreset) {
        use editor_core::export_settings::{ExportAudio, ExportBitrate, ExportCodec, ExportFrameRate, ExportResolution};
        let st = preset.settings;
        self.size = match st.resolution {
            ExportResolution::Custom { width, height } if width < height => SizePreset::Vertical,
            ExportResolution::Custom { width, height } if width == height => SizePreset::Square,
            ExportResolution::Uhd4K => SizePreset::Uhd,
            ExportResolution::FullHd1080 | ExportResolution::Qhd1440 => SizePreset::Hd,
            ExportResolution::Hd720 => SizePreset::Sd,
            _ => SizePreset::Project,
        };
        self.quality = Quality::High;
        self.codec = if st.codec == ExportCodec::H264 { Codec::H264 } else { Codec::Hevc };
        self.rate = match st.frame_rate {
            ExportFrameRate::Project => None,
            ExportFrameRate::Fps24 => Some(FrameRate::FPS24),
            ExportFrameRate::Fps25 => Some(FrameRate::FPS25),
            ExportFrameRate::Fps30 => Some(FrameRate::FPS30),
            ExportFrameRate::Fps50 => Some(FrameRate::FPS50),
            ExportFrameRate::Fps60 => Some(FrameRate::FPS60),
        };
        self.options.container = Container::Mp4;
        self.options.bitrate = match st.bitrate { ExportBitrate::Custom { mbps } => VideoBitrate::Mbps(mbps), _ => VideoBitrate::Auto };
        self.options.keyframe_seconds = st.keyframe_interval;
        // This app's AAC goes up to 192 kbps: the site's higher rates are 192 here.
        self.options.sound = match st.audio {
            ExportAudio::Aac(r) if r.kbps() <= 128 => VideoSound::Aac(AacBitrate::Kbps128),
            ExportAudio::Aac(_) => VideoSound::Aac(AacBitrate::Kbps192),
            _ => VideoSound::Off,
        };
        self.mode = Mode::Video;
        self.fit_mb = st.size_target.map(|t| t.bytes as f64 / 1_000_000.0);
        self.site = Some(preset.id);
    }
}

/// The export worked out to fit `choice.fit_mb`, with a line saying how (or why it can't). Unchanged without one.
fn fitted(choice: &Choice, mut s: ExportSettings, seconds: f64) -> (ExportSettings, EncodeOptions, Option<Result<String, String>>) {
    use editor_core::export_settings::{AacBitrate as CoreAac, ExportAudio, ExportCodec};
    use editor_core::export_size::{megabytes_text, ExportSizeTarget};
    let mut o = choice.options;
    let Some(mb) = choice.fit_mb.filter(|m| choice.mode == Mode::Video && m.is_finite() && *m > 0.0) else { return (s, o, None) };
    // AV1 needs about what HEVC needs for the same picture.
    let codec = if s.codec == Codec::H264 { ExportCodec::H264 } else { ExportCodec::Hevc };
    let kbps = match o.sound { VideoSound::Off => 0, VideoSound::Aac(r) => r.kbps(), VideoSound::Auto => s.audio_bytes_per_second() * 8 / 1000 };
    let audio = match kbps { 0 => ExportAudio::None, 1..=128 => ExportAudio::Aac(CoreAac::Kbps128), _ => ExportAudio::Aac(CoreAac::Kbps192) };
    let normal = match o.bitrate { VideoBitrate::Mbps(m) => (m * 1e6) as i64, VideoBitrate::Auto => s.video_bitrate() as i64 };
    let target = ExportSizeTarget::megabytes(mb, true);
    match target.plan(codec, s.width as i64, s.height as i64, s.frame_rate.per_second(), audio, editor_core::Time::seconds(seconds), normal) {
        Ok(plan) => {
            let mbps = plan.video_bits_per_second as f64 / 1e6;
            o.bitrate = VideoBitrate::Mbps(mbps);
            let mut note = format!("Fits {}: {mbps:.2} Mb/s", megabytes_text(target.bytes));
            if plan.lowered_resolution {
                (s.width, s.height) = (plan.width as u32, plan.height as u32);
                note += &format!(", made {}×{}", plan.width, plan.height);
            }
            if plan.lowered_audio { o.sound = VideoSound::Aac(AacBitrate::Kbps128); note += ", sound at 128 kbps"; }
            (s, o, Some(Ok(note)))
        }
        Err(e) => (s, o, Some(Err(e.message()))),
    }
}

/// The export as the core's settings, for the sites' checks (platform_presets, safe_zones).
fn core_settings(p: &Project, s: &ExportSettings, o: &EncodeOptions) -> editor_core::export_settings::ExportSettings {
    use editor_core::export_settings::*;
    let fps = s.frame_rate.per_second();
    let frame_rate = if s.frame_rate == p.settings.frame_rate { ExportFrameRate::Project } else {
        [(24.0, ExportFrameRate::Fps24), (25.0, ExportFrameRate::Fps25), (30.0, ExportFrameRate::Fps30), (50.0, ExportFrameRate::Fps50),
         (60.0, ExportFrameRate::Fps60)].into_iter().min_by(|a, b| (a.0 - fps).abs().total_cmp(&(b.0 - fps).abs())).map(|r| r.1).unwrap()
    };
    let video = match o.bitrate { VideoBitrate::Mbps(m) => m, VideoBitrate::Auto => s.video_bitrate() as f64 / 1e6 };
    let audio = match o.sound {
        VideoSound::Off => ExportAudio::None,
        VideoSound::Aac(r) if r.kbps() <= 128 => ExportAudio::Aac(AacBitrate::Kbps128),
        _ => ExportAudio::Aac(AacBitrate::Kbps192),
    };
    ExportSettings {
        codec: if s.codec == Codec::H264 { ExportCodec::H264 } else { ExportCodec::Hevc },
        resolution: ExportResolution::Custom { width: s.width as i64, height: s.height as i64 },
        frame_rate, bitrate: ExportBitrate::Custom { mbps: video }, keyframe_interval: o.keyframe_seconds, audio,
        range: s.range.map_or(ExportRange::Whole, ExportRange::Range),
        file_type: if o.container == Container::Mov { ExportFileType::Mov } else { ExportFileType::Mp4 },
        include_captions: o.captions, embed_subtitles: o.embed_subtitles, embed_chapters: o.embed_chapters, ..ExportSettings::default()
    }
}

/// What the chosen site would object to, and titles under its buttons or near the edge: (words, blocks the upload).
fn site_warnings(p: &Project, choice: &Choice, s: &ExportSettings, o: &EncodeOptions) -> Vec<(String, bool)> {
    let Some(preset) = choice.site.and_then(PlatformPreset::preset) else { return vec![] };
    let core = core_settings(p, s, o);
    // The size target is already worked into the bitrate: its own checks would only repeat it.
    let mut out: Vec<(String, bool)> = preset.warnings(p, Some(&core)).iter().map(|w| (w.message(), w.is_blocking())).collect();
    out.extend(p.safe_zone_warnings(Some(preset.platform), &core).iter().map(|w| (w.message(), false)));
    out
}

/// Frame rates offered besides the project's own.
const RATES: [(FrameRate, &str); 8] = [
    (FrameRate::NTSC24, "23.976 fps"), (FrameRate::FPS24, "24 fps"), (FrameRate::FPS25, "25 fps"), (FrameRate::NTSC30, "29.97 fps"),
    (FrameRate::FPS30, "30 fps"), (FrameRate::FPS50, "50 fps"), (FrameRate::NTSC60, "59.94 fps"), (FrameRate::FPS60, "60 fps"),
];

/// Ready-made sets of choices, as desktop editors offer them.
struct Preset { name: &'static str, size: SizePreset, quality: Quality, codec: Codec, container: Container }

const PRESETS: [Preset; 8] = [
    Preset { name: "Match project (high quality)", size: SizePreset::Project, quality: Quality::High, codec: Codec::H264, container: Container::Mp4 },
    Preset { name: "YouTube 4K", size: SizePreset::Uhd, quality: Quality::High, codec: Codec::Hevc, container: Container::Mp4 },
    Preset { name: "YouTube 1080p", size: SizePreset::Hd, quality: Quality::High, codec: Codec::H264, container: Container::Mp4 },
    Preset { name: "Instagram / TikTok 9:16", size: SizePreset::Vertical, quality: Quality::High, codec: Codec::H264, container: Container::Mp4 },
    Preset { name: "Instagram square 1:1", size: SizePreset::Square, quality: Quality::High, codec: Codec::H264, container: Container::Mp4 },
    Preset { name: "Social 1080p (smaller)", size: SizePreset::Hd, quality: Quality::Medium, codec: Codec::H264, container: Container::Mp4 },
    Preset { name: "High quality master (MOV, project size)", size: SizePreset::Project, quality: Quality::High, codec: Codec::H264, container: Container::Mov },
    Preset { name: "Draft 720p", size: SizePreset::Sd, quality: Quality::Small, codec: Codec::H264, container: Container::Mp4 },
];

/// The presets as plain values, for the self-test: name, size choice, quality, codec, file type.
#[allow(dead_code)]
pub(crate) fn presets() -> Vec<(&'static str, SizePreset, Quality, Codec, Container)> {
    PRESETS.iter().map(|p| (p.name, p.size, p.quality, p.codec, p.container)).collect()
}

/// Seconds between key frames offered (0: the encoder chooses).
const KEYFRAMES: [(f64, &str); 5] = [(0.0, "Automatic"), (0.5, "Every ½ s"), (1.0, "Every second"), (2.0, "Every 2 s"), (5.0, "Every 5 s")];

/// What to export, worked out from the choices.
#[derive(Clone, Copy)]
pub(super) enum Spec {
    Video(ExportSettings, EncodeOptions),
    Sound(AudioExportSettings),
}

impl Spec {
    pub(super) fn extension(&self) -> &'static str {
        match self { Spec::Video(_, o) => o.container.extension(), Spec::Sound(s) => s.format.extension() }
    }
}

enum Stage {
    Choosing,
    /// Windows' Save dialog is open, on a thread of its own so the window keeps drawing.
    /// `true`: the file is for the queue, not for exporting now.
    Saving(Receiver<Option<PathBuf>>, Spec, bool),
    Running { job: ExportJob, output: PathBuf, started: Instant, cancelling: bool },
    Done { output: PathBuf, missing: Vec<String>, encoder: Option<String> },
    Failed(String),
}

/// An export waiting its turn: the project as it was when it was queued, so editing on doesn't change it.
#[derive(Clone)]
pub(super) struct Queued { pub(super) project: Project, pub(super) media: PathBuf, pub(super) spec: Spec, pub(super) output: PathBuf }

/// What the choices window asks of the queue.
#[derive(Default)]
struct QueueAsk { start: bool, clear: bool }

#[derive(Default)]
pub struct ExportDialog {
    /// Exports to run one after the other (Add to queue, then Start queue).
    queue: std::collections::VecDeque<Queued>,
    /// What the queue's earlier exports came to: the file and why it failed, if it did.
    log: Vec<(PathBuf, Option<String>)>,
    choice: Choice,
    /// None while the window is closed.
    stage: Option<Stage>,
    /// This PC's video encoders, read when the window opens.
    encoders: Vec<EncoderInfo>,
}

impl ExportDialog {
    pub fn is_open(&self) -> bool { self.stage.is_some() }

    /// The exports added with "Add to queue" since last asked, for the export queue window (export_queue.rs).
    pub(super) fn take_queued(&mut self) -> Vec<Queued> { self.queue.drain(..).collect() }

    pub fn open(&mut self, editor: &mut Editor) {
        if self.stage.is_some() { return; }
        if editor.root_project().is_empty() {
            editor.show_message("Put something on the timeline to export it.");
            return;
        }
        // The keys that stop playback don't reach the editor while this window is open.
        editor.pause();
        // Asked of Windows once per run of the app, then remembered.
        self.encoders = available_encoders();
        // An HDR project exports in HDR unless another range was picked this time.
        let range = crate::render::hdr::project_range(editor.root_project());
        if range.is_hdr() && !self.choice.options.colour.is_hdr() {
            if !self.choice.codec.can_be_ten_bit() { self.choice.codec = Codec::Hevc; }
            self.choice.options.colour = ColourTags::for_range(range);
            self.choice.options.ten_bit = true;
        }
        self.stage = Some(Stage::Choosing);
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(stage) = &mut self.stage else { return };
        let mut next: Option<Option<Stage>> = None;
        let mut choice = self.choice;
        let encoders = &self.encoders;
        let (queue, log) = (&mut self.queue, &mut self.log);
        let mut ask = QueueAsk::default();
        let running = matches!(stage, Stage::Running { .. } | Stage::Saving(..));
        let modal = egui::Modal::new(egui::Id::new("export-dialog"))
            .frame(super::widgets::dialog_frame(ctx))
            .show(ctx, |ui| {
                ui.set_width(WIDTH);
                match stage {
                    Stage::Choosing => next = choosing(ui, ctx, editor, &mut choice, encoders, None, 0, &mut ask),
                    Stage::Saving(rx, spec, to_queue) => {
                        let (spec, to_queue) = (*spec, *to_queue);
                        choosing(ui, ctx, editor, &mut choice, encoders, Some("Choosing where to save…"), 0, &mut ask);
                        if let Ok(picked) = rx.try_recv() {
                            next = Some(Some(match picked {
                                Some(output) if to_queue => {
                                    queue.push_back(snapshot(editor, spec, with_extension(output, spec.extension())));
                                    Stage::Choosing
                                }
                                Some(output) => start(editor, spec, with_extension(output, spec.extension())),
                                None => Stage::Choosing,
                            }));
                        }
                    }
                    Stage::Running { job, output, started, cancelling } => {
                        if let Some(result) = job.is_done() {
                            // Cancelling stops the whole queue; otherwise the next export starts by itself.
                            if *cancelling { queue.clear(); }
                            if !*cancelling && !queue.is_empty() {
                                log.push((output.clone(), result.err()));
                                next = queue.pop_front().map(|q| Some(launch(q)));
                            } else {
                                next = Some(match result {
                                    Ok(()) => Some(Stage::Done { output: output.clone(), missing: job.missing_files(), encoder: job.encoder() }),
                                    // A cancelled export goes back to the choices, to try again or close.
                                    Err(_) if *cancelling => Some(Stage::Choosing),
                                    Err(e) => Some(Stage::Failed(e)),
                                });
                            }
                        } else {
                            progress(ui, editor, job, output, *started, cancelling, 0);
                            ctx.request_repaint_after(PROGRESS_REDRAW);
                        }
                    }
                    Stage::Done { output, missing, encoder } => next = done(ui, output, missing, encoder.as_deref(), log),
                    Stage::Failed(message) => next = failed(ui, message),
                }
            });
        self.choice = choice;
        if ask.clear { self.queue.clear(); }
        if ask.start {
            if let Some(q) = self.queue.pop_front() { self.log.clear(); self.stage = Some(launch(q)); ctx.request_repaint(); return; }
        }
        // Escape or a click beside the window closes it, but never while the export runs: that needs Cancel.
        if modal.should_close() && !running && next.is_none() { next = Some(None); }
        if let Some(n) = next {
            if n.is_none() || matches!(n, Some(Stage::Choosing)) { self.log.clear(); }
            self.stage = n;
            ctx.request_repaint();
        }
    }
}

/// The stretch a part stands for in this project; None for all of it, or when there's no such part.
fn part_range(part: Part, editor: &Editor) -> Option<TimeRange> {
    let p = editor.root_project();
    match part {
        Part::All => None,
        Part::InToOut => p.marked_range(),
        // The selection is in the sequence open on the timeline: only the main one's clips are the export's.
        Part::Clip => editor.selection.and_then(|id| p.clip(id)).map(|c| TimeRange::new(c.start, c.duration)),
    }
}

/// The choices. `busy` (the Save dialog is open) shows why the buttons are off. Gives the next stage when the
/// person moves on.
fn choosing(ui: &mut egui::Ui, ctx: &egui::Context, editor: &Editor, choice: &mut Choice, encoders: &[EncoderInfo],
            busy: Option<&str>, queued: usize, ask: &mut QueueAsk) -> Option<Option<Stage>> {
    let p = editor.root_project();
    let enabled = busy.is_none();
    let mut next = None;
    // A part that is gone (marks cleared, selection changed) falls back to all of it.
    if choice.part != Part::All && part_range(choice.part, editor).is_none() { choice.part = Part::All; }
    let range = part_range(choice.part, editor);
    let asked = choice.settings(p, range);
    let seconds = asked.resolved_range(p).map_or(0.0, |r| r.duration.as_seconds());
    let (settings, options, fit) = fitted(choice, asked, seconds);
    super::widgets::dialog_title(ui, "Export", true);
    widgets::dialog_intro(ui, &format!("“{}”, {}", p.name, duration_text(seconds)));
    let base = ExportSettings::for_project(p);
    let video = choice.mode == Mode::Video;
    ui.add_enabled_ui(enabled, |ui| {
        egui::Grid::new("export-grid").num_columns(2).spacing([8.0, 4.0]).min_col_width(widgets::NAME_WIDTH).show(ui, |ui| {
            let combo_width = 260.0;
            ui.label(super::widgets::spaced("WHAT", theme::bold(10.5), *theme::TEXT_DIM, 1.0));
            let (line, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 10.0), egui::Sense::hover());
            ui.painter().hline(line.x_range(), line.center().y, egui::Stroke::new(1.0_f32, theme::LINE));
            ui.end_row();
            ui.label("Export");
            ui.horizontal(|ui| {
                if ui.radio(video, "Video and sound").clicked() { choice.mode = Mode::Video; }
                if ui.radio(!video, "Sound only").on_hover_text("WAV or M4A, without the picture").clicked() && video {
                    choice.mode = Mode::Sound(AudioFormat::Wav);
                }
            });
            ui.end_row();
            if video {
                video_rows(ui, p, &base, &settings, choice, encoders, combo_width);
                size_rows(ui, choice, &fit);
            }
            sound_rows(ui, choice, combo_width);
            range_rows(ui, editor, choice);
        });
    });
    ui.add_space(6.0);
    ui.separator();

    let spec = match choice.mode {
        Mode::Video => Spec::Video(settings, options),
        Mode::Sound(format) => Spec::Sound(AudioExportSettings { format, range, loudness_target: choice.loudness }),
    };
    // Settings the encoders can't do stop here, in words; what falls back is said, and the export can go on.
    let checked = match (spec, &fit) {
        (_, Some(Err(why))) => Err(why.clone()),
        (Spec::Video(s, o), _) => o.resolve(&s, encoders).map(|plan| (estimate(&s, &plan, seconds), plan.notes)).map_err(|e| e.to_string()),
        (Spec::Sound(a), _) => Ok((a.estimated_file_size(p) as f64, vec![])),
    };
    ui.horizontal(|ui| {
        match &checked {
            Ok((bytes, _)) => { ui.label(RichText::new(format!("Estimated size: about {}", bytes_text(*bytes))).color(theme::TEXT)); }
            Err(_) => { ui.label(RichText::new("Can't export with these settings").color(theme::DANGER)); }
        }
        let what = match spec {
            Spec::Video(s, _) => format!("{}×{} · {}", s.width, s.height, widgets::rate_text(s.frame_rate)),
            Spec::Sound(a) => a.format.title(),
        };
        ui.label(RichText::new(what).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    });
    match &checked {
        Err(why) => { ui.label(RichText::new(why).color(theme::DANGER)); }
        Ok((_, notes)) => for note in notes { ui.label(RichText::new(format!("{}  {note}", icons::ALERT)).color(theme::AMBER).size(theme::SMALL_SIZE)); },
    }
    if let Spec::Video(s, o) = spec {
        // The site's limits and covered areas, before exporting (the export can still go ahead).
        for (warning, blocking) in site_warnings(p, choice, &s, &o) {
            let colour = if blocking { theme::DANGER } else { theme::AMBER };
            ui.label(RichText::new(format!("{}  {warning}", icons::ALERT)).color(colour).size(theme::SMALL_SIZE));
        }
    }
    if queued > 0 {
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui.label(RichText::new(format!("{queued} export{} waiting in the queue", if queued == 1 { "" } else { "s" })).color(theme::AMBER));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if widgets::plain_button(ui, "Clear queue", "Forget the queued exports", enabled).clicked() { ask.clear = true; }
                if widgets::accent_button(ui, "Start queue", "Run the queued exports one after the other", enabled).clicked() { ask.start = true; }
            });
        });
    }
    ui.add_space(6.0);
    ui.horizontal(|ui| {
        if let Some(why) = busy {
            ui.spinner();
            ui.label(RichText::new(why).color(theme::TEXT_DIM));
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let empty = p.is_empty() || seconds <= 0.0;
            let ok = checked.is_ok();
            let go = widgets::accent_button(ui, "Export…", "Choose where to save, then export", enabled && !empty && ok)
                .on_disabled_hover_text(if empty { "There is nothing to export" } else if !ok { "Change the settings first" } else { "The Save window is open" });
            if go.clicked() {
                next = Some(Some(Stage::Saving(ask_where(ctx, &p.name, spec), spec, false)));
            }
            let add = widgets::plain_button(ui, "Add to queue", "Choose where to save, and export it later with the others, one after the other", enabled && !empty && ok);
            if add.clicked() { next = Some(Some(Stage::Saving(ask_where(ctx, &p.name, spec), spec, true))); }
            if widgets::plain_button(ui, "Cancel", "Close without exporting", enabled).clicked() { next = Some(None); }
        });
    });
    next
}

fn video_rows(ui: &mut egui::Ui, p: &Project, base: &ExportSettings, settings: &ExportSettings, choice: &mut Choice,
              encoders: &[EncoderInfo], combo_width: f32) {
    ui.label("Preset");
    let saved = super::export_presets::list();
    let matches_saved = |u: &super::export_presets::UserPreset| {
        let mut probe = *choice;
        probe.apply_user_preset(u);
        probe.size == choice.size && probe.quality == choice.quality && probe.codec == choice.codec && probe.rate == choice.rate
            && probe.options == choice.options
    };
    let site = PlatformPreset::all().into_iter().find(|pp| { let mut probe = *choice; probe.apply_platform(pp); probe == *choice });
    let current = site.map(|pp| pp.title.to_string()).or_else(|| saved.iter().find(|u| matches_saved(u)).map(|u| u.name.clone()))
        .or_else(|| PRESETS.iter().find(|x| x.size == choice.size && x.quality == choice.quality && x.codec == choice.codec
            && x.container == choice.options.container && choice.rate.is_none()).map(|x| x.name.to_string()))
        .unwrap_or_else(|| "Custom".into());
    ui.horizontal(|ui| {
        egui::ComboBox::from_id_salt("export-preset").selected_text(current.as_str()).width((combo_width - 34.0).max(80.0)).show_ui(ui, |ui| {
            for x in &PRESETS {
                if ui.selectable_label(current == x.name, x.name).clicked() {
                    (choice.size, choice.quality, choice.codec, choice.rate) = (x.size, x.quality, x.codec, None);
                    choice.options.container = x.container;
                    (choice.fit_mb, choice.site) = (None, None);
                }
            }
            ui.separator();
            ui.weak("For a site");
            for pp in PlatformPreset::all() {
                let r = ui.selectable_label(current == pp.title, pp.title).on_hover_text(pp.note);
                if r.clicked() { choice.apply_platform(&pp); }
            }
            if !saved.is_empty() { ui.separator(); ui.weak("Your presets"); }
            for u in &saved {
                let r = ui.selectable_label(current == u.name, format!("{} {}", icons::STAR, u.name))
                    .on_hover_text("Right-click to delete");
                if r.clicked() { choice.apply_user_preset(u); }
                r.context_menu(|ui| {
                    if ui.button("Delete this preset").clicked() { super::export_presets::remove(&u.name); ui.close(); }
                });
            }
        });
        let save = ui.add_sized([28.0, 24.0], egui::Button::new(icons::STAR)).on_hover_text("Save these choices as a preset of your own");
        let id = ui.id().with("save-preset");
        if save.clicked() { ui.memory_mut(|m| m.data.insert_temp(id, Some(String::new()))); }
        if let Some(Some(mut name)) = ui.memory(|m| m.data.get_temp::<Option<String>>(id)) {
            let mut close = false;
            let mut x_open = true;
            egui::Window::new("Save preset").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ui.ctx(), |ui| {
                ui.set_min_width(420.0);
                widgets::dialog_heading(ui, "Preset");
                let mut entered = false;
                widgets::dialog_row(ui, "Name", |ui| {
                    let r = ui.add(egui::TextEdit::singleline(&mut name).desired_width(f32::INFINITY));
                    if !r.has_focus() && name.is_empty() { r.request_focus(); }
                    entered = r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                });
                widgets::dialog_hint(ui, "Keeps these export choices under this name, in the Preset list.");
                let ok = !name.trim().is_empty();
                let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Save", ok)));
                if buttons.primary || (ok && entered) {
                    super::export_presets::add(choice.user_preset(name.trim().to_string()));
                    close = true;
                }
                if buttons.cancel || ui.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
            });
            // The title bar's close button does what Cancel does.
            if !x_open { close = true; }
            ui.memory_mut(|m| m.data.insert_temp(id, if close { None } else { Some(name) }));
        }
    });
    ui.end_row();

    heading(ui, "Video");
    ui.label("Format");
    ui.horizontal(|ui| {
        ui.radio_value(&mut choice.options.container, Container::Mp4, "MP4").on_hover_text("Plays everywhere");
        ui.radio_value(&mut choice.options.container, Container::Mov, "MOV")
            .on_hover_text("The same video under QuickTime's name, for Final Cut, Premiere and Resolve");
    });
    ui.end_row();
    ui.label("Codec");
    ui.horizontal(|ui| {
        for (codec, tip) in [(Codec::H264, "Plays everywhere"),
                             (Codec::Hevc, "About a third smaller; needs a recent computer or phone to play"),
                             (Codec::Av1, "About half the size of H.264; newer players and sites (YouTube) only")] {
            // An empty list means Windows couldn't say: everything stays on, and the export finds out.
            let can = encoders.is_empty() || codec.usable(encoders);
            let r = ui.add_enabled(can, egui::RadioButton::new(choice.codec == codec, codec.title()))
                .on_hover_text(tip)
                .on_disabled_hover_text(no_encoder_text(codec));
            if r.clicked() { choice.codec = codec; }
        }
    });
    ui.end_row();
    ui.label("Resolution");
    let (w, h) = choice.size.size_for(base.width, base.height);
    egui::ComboBox::from_id_salt("export-size").selected_text(format!("{}  ({w}×{h})", choice.size.name())).width(combo_width).show_ui(ui, |ui| {
        for preset in SizePreset::ALL {
            let (w, h) = preset.size_for(base.width, base.height);
            ui.selectable_value(&mut choice.size, preset, format!("{}  ({w}×{h})", preset.name()));
        }
    });
    ui.end_row();
    ui.label("Frame rate");
    let project_rate = format!("{} (project)", widgets::rate_text(p.settings.frame_rate));
    let shown = choice.rate.map(widgets::rate_text).unwrap_or_else(|| project_rate.clone());
    egui::ComboBox::from_id_salt("export-rate").selected_text(shown).width(combo_width).show_ui(ui, |ui| {
        ui.selectable_value(&mut choice.rate, None, project_rate);
        for (r, name) in RATES { if r != p.settings.frame_rate { ui.selectable_value(&mut choice.rate, Some(r), name); } }
    });
    ui.end_row();
    ui.label("Quality");
    ui.horizontal(|ui| {
        let auto = choice.options.bitrate == VideoBitrate::Auto;
        for (q, name) in [(Quality::High, "High"), (Quality::Medium, "Medium"), (Quality::Small, "Small file")] {
            ui.add_enabled_ui(auto, |ui| ui.radio_value(&mut choice.quality, q, name))
                .response.on_disabled_hover_text("A bitrate of your own is set below");
        }
    });
    ui.end_row();
    ui.label("Bitrate");
    ui.horizontal(|ui| {
        let mut custom = matches!(choice.options.bitrate, VideoBitrate::Mbps(_));
        if ui.checkbox(&mut custom, "Custom").on_hover_text("Set the megabits per second yourself").changed() {
            choice.options.bitrate = if custom {
                VideoBitrate::Mbps(((settings.video_bitrate() as f64 / 1e6) * 10.0).round() / 10.0)
            } else {
                VideoBitrate::Auto
            };
        }
        match &mut choice.options.bitrate {
            VideoBitrate::Mbps(m) => {
                let (lo, hi) = crate::export::options::MBPS_RANGE;
                ui.add(egui::DragValue::new(m).range(lo..=hi).speed(0.2).max_decimals(1).suffix(" Mb/s"));
            }
            VideoBitrate::Auto => {
                ui.label(RichText::new(format!("{:.1} Mb/s", settings.video_bitrate() as f64 / 1e6)).monospace().color(theme::ACCENT));
            }
        }
    });
    ui.end_row();
    ui.label("Keyframes");
    let shown = KEYFRAMES.iter().find(|k| k.0 == choice.options.keyframe_seconds).map_or("Custom", |k| k.1);
    egui::ComboBox::from_id_salt("export-keyframes").selected_text(shown).width(combo_width).show_ui(ui, |ui| {
        for (seconds, name) in KEYFRAMES { ui.selectable_value(&mut choice.options.keyframe_seconds, seconds, name); }
    }).response.on_hover_text("More often seeks faster in editors; less often makes a smaller file");
    ui.end_row();
    ui.label("Colour");
    ui.horizontal(|ui| {
        let can = choice.codec.can_be_ten_bit();
        if !can { choice.options.ten_bit = false; choice.options.colour = ColourTags::REC709; }
        // HDR is drawn in 10 bits: the box stays ticked while it is chosen.
        let hdr = choice.options.colour.is_hdr();
        if hdr { choice.options.ten_bit = true; }
        ui.add_enabled(can && !hdr, egui::Checkbox::new(&mut choice.options.ten_bit, "10-bit"))
            .on_hover_text("Smoother skies and gradients; HEVC Main 10 or AV1 10-bit")
            .on_disabled_hover_text(if hdr { "HDR is always 10-bit" } else { "H.264 is always 8-bit: choose HEVC or AV1 for 10-bit" });
        let mut range = choice.options.colour.range();
        ui.add_enabled_ui(can, |ui| {
            egui::ComboBox::from_id_salt("export-range").selected_text(range_title(range)).show_ui(ui, |ui| {
                for r in [ProjectDynamicRange::Sdr, ProjectDynamicRange::Pq, ProjectDynamicRange::Hlg] {
                    ui.selectable_value(&mut range, r, range_title(r));
                }
            }).response.on_hover_text("HDR keeps the highlights of HDR clips (iPhone and camera HDR video) for HDR screens")
        });
        if range != choice.options.colour.range() {
            choice.options.colour = ColourTags::for_range(range);
            if range.is_hdr() { choice.options.ten_bit = true; }
        }
    });
    ui.end_row();
    ui.label("Burn in");
    ui.horizontal(|ui| {
        ui.checkbox(&mut choice.options.burn_timecode, "Timecode")
            .on_hover_text("The timeline's timecode at the bottom of every frame, for review copies");
        ui.checkbox(&mut choice.options.captions, "Captions")
            .on_hover_text("Draw the caption tracks into the picture; off leaves them out");
    });
    ui.end_row();
    ui.label("In the file");
    ui.horizontal(|ui| {
        let has_text = !p.subtitle_source_tracks().is_empty();
        ui.add_enabled(has_text, egui::Checkbox::new(&mut choice.options.embed_subtitles, "Switchable subtitles"))
            .on_hover_text("Also write the captions as a subtitle track that players can turn on and off (turn Captions off above to avoid showing the words twice)");
        ui.add_enabled(!p.markers.is_empty(), egui::Checkbox::new(&mut choice.options.embed_chapters, "Chapters from markers"))
            .on_hover_text("Write the markers into the file as chapters");
    });
    ui.end_row();
    ui.label("Encoder");
    ui.checkbox(&mut choice.options.hardware, "Use the graphics chip (faster)")
        .on_hover_text(encoder_list_text(encoders));
    ui.end_row();
}

/// The file size limit, and the site the export is checked against.
fn size_rows(ui: &mut egui::Ui, choice: &mut Choice, fit: &Option<Result<String, String>>) {
    ui.label("File size");
    ui.horizontal(|ui| {
        let mut on = choice.fit_mb.is_some();
        if ui.checkbox(&mut on, "Fit to").on_hover_text("Work out the bitrate from the length so the file stays under this size (Discord's 10 MB…); the picture gets smaller when the bitrate would be too thin for it").changed() {
            choice.fit_mb = on.then_some(10.0);
        }
        if let Some(mb) = &mut choice.fit_mb {
            ui.add(egui::DragValue::new(mb).range(1.0..=100_000.0).speed(0.5).max_decimals(1).suffix(" MB"));
            for (label, value) in [("10", 10.0), ("50", 50.0), ("500", 500.0)] {
                if ui.small_button(format!("{label} MB")).clicked() { *mb = value; }
            }
        }
    });
    ui.end_row();
    if let Some(Ok(note)) = fit {
        ui.label("");
        ui.label(RichText::new(note).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        ui.end_row();
    }
    ui.label("Check for");
    let shown = choice.site.and_then(PlatformPreset::preset).map_or("No site", |pp| pp.platform.title());
    egui::ComboBox::from_id_salt("export-site").selected_text(shown).show_ui(ui, |ui| {
        ui.selectable_value(&mut choice.site, None, "No site");
        for pp in PlatformPreset::all() { ui.selectable_value(&mut choice.site, Some(pp.id), pp.title); }
    }).response.on_hover_text("Warns, before exporting, about the site's limits (length, file size, shape) and titles under its buttons");
    ui.end_row();
}

fn sound_rows(ui: &mut egui::Ui, choice: &mut Choice, combo_width: f32) {
    heading(ui, "Audio");
    match &mut choice.mode {
        Mode::Video => {
            ui.label("Sound");
            let shown = match choice.options.sound {
                VideoSound::Auto => "AAC, by the quality".to_string(),
                VideoSound::Aac(r) => r.title(),
                VideoSound::Off => "No sound".to_string(),
            };
            egui::ComboBox::from_id_salt("export-sound").selected_text(shown).width(combo_width).show_ui(ui, |ui| {
                ui.selectable_value(&mut choice.options.sound, VideoSound::Auto, "AAC, by the quality");
                for r in AacBitrate::ALL { ui.selectable_value(&mut choice.options.sound, VideoSound::Aac(r), r.title()); }
                ui.selectable_value(&mut choice.options.sound, VideoSound::Off, "No sound");
            });
        }
        Mode::Sound(format) => {
            ui.label("Format");
            egui::ComboBox::from_id_salt("export-audio-format").selected_text(format.title()).width(combo_width).show_ui(ui, |ui| {
                ui.selectable_value(format, AudioFormat::Wav, AudioFormat::Wav.title());
                for r in AacBitrate::ALL { ui.selectable_value(format, AudioFormat::M4a(r), AudioFormat::M4a(r).title()); }
            });
        }
    }
    ui.end_row();
    ui.label("Loudness");
    let silent = choice.mode == Mode::Video && choice.options.sound == VideoSound::Off;
    let shown = choice.loudness.map_or("As mixed".to_string(), |t| t.title());
    ui.add_enabled_ui(!silent, |ui| {
        egui::ComboBox::from_id_salt("export-loudness").selected_text(shown).width(combo_width).show_ui(ui, |ui| {
            ui.selectable_value(&mut choice.loudness, None, "As mixed");
            for t in LoudnessTarget::PRESETS { ui.selectable_value(&mut choice.loudness, Some(t), t.title()); }
        })
    }).response.on_hover_text("Measures the whole mix first, then brings it to this loudness under a −1 dBTP ceiling");
    ui.end_row();
}

fn range_rows(ui: &mut egui::Ui, editor: &Editor, choice: &mut Choice) {
    heading(ui, "Range");
    ui.label("Export");
    ui.vertical(|ui| {
        ui.radio_value(&mut choice.part, Part::All, "Entire sequence");
        let marked = part_range(Part::InToOut, editor);
        let text = match marked { Some(r) => format!("In to out ({})", duration_text(r.duration.as_seconds())), None => "In to out".into() };
        ui.add_enabled_ui(marked.is_some(), |ui| ui.radio_value(&mut choice.part, Part::InToOut, text))
            .response.on_disabled_hover_text("Set in and out marks (I, O) first");
        let clip = part_range(Part::Clip, editor);
        ui.add_enabled_ui(clip.is_some(), |ui| ui.radio_value(&mut choice.part, Part::Clip, "Selected clip"))
            .response.on_disabled_hover_text("Select a clip on the main timeline first");
    });
    ui.end_row();
}

fn no_encoder_text(codec: Codec) -> &'static str {
    match codec {
        Codec::Av1 => "This PC has no AV1 encoder: it needs an NVIDIA RTX 40, Intel Arc or AMD RX 7000 graphics card or newer",
        Codec::Hevc => "This PC has no HEVC encoder: a recent graphics card has one, or Windows' HEVC Video Extensions add it",
        Codec::H264 => "This PC has no H.264 encoder",
    }
}

/// How a dynamic range is offered for export.
fn range_title(r: ProjectDynamicRange) -> &'static str {
    match r { ProjectDynamicRange::Sdr => "SDR", ProjectDynamicRange::Pq => "HDR10 (PQ)", ProjectDynamicRange::Hlg => "HDR (HLG)" }
}

fn encoder_list_text(encoders: &[EncoderInfo]) -> String {
    if encoders.is_empty() { return "Windows didn't list its encoders: the export tries the graphics chip, then the processor".into(); }
    let mut text = "Video encoders on this PC:".to_string();
    for e in encoders { text.push_str(&format!("\n•  {}  ({}{})", e.name, e.codec.title(), if e.ten_bit { ", 10-bit" } else { "" })); }
    text
}

/// A group's name in the settings grid, across both columns.
fn heading(ui: &mut egui::Ui, name: &str) {
    ui.end_row();
    ui.add_space(6.0);
    ui.end_row();
    ui.label(super::widgets::spaced(&name.to_uppercase(), theme::bold(10.5), *theme::TEXT_DIM, 1.0));
    let (line, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 10.0), egui::Sense::hover());
    ui.painter().hline(line.x_range(), line.center().y, egui::Stroke::new(1.0_f32, theme::LINE));
    ui.end_row();
}

fn start(editor: &mut Editor, spec: Spec, output: PathBuf) -> Stage {
    editor.pause();
    launch(snapshot(editor, spec, output))
}

/// The project as it is now, with what to export of it and where.
fn snapshot(editor: &Editor, spec: Spec, output: PathBuf) -> Queued {
    Queued { project: editor.root_project().clone(), media: crate::store::media_folder(&editor.folder), spec, output }
}

/// Starts the export of a queued item on its own thread (the export queue window uses this too).
pub(super) fn start_job(q: Queued) -> (ExportJob, PathBuf) {
    let Queued { project, media, spec, output } = q;
    let job = match spec {
        Spec::Video(settings, options) => ExportJob::start_with(project, media, output.clone(), settings, options),
        Spec::Sound(settings) => ExportJob::start_audio(project, media, output.clone(), settings),
    };
    (job, output)
}

fn launch(q: Queued) -> Stage {
    let (job, output) = start_job(q);
    Stage::Running { job, output, started: Instant::now(), cancelling: false }
}

fn progress(ui: &mut egui::Ui, editor: &Editor, job: &ExportJob, output: &Path, started: Instant, cancelling: &mut bool, waiting: usize) {
    let p = job.progress();
    ui.set_width(WIDTH);
    super::widgets::dialog_title(ui, &format!("Exporting “{}”", editor.root_project().name), false);
    ui.label(RichText::new(output.display().to_string()).color(theme::TEXT_DIM).size(12.0));
    if waiting > 0 { ui.label(RichText::new(format!("{waiting} more waiting in the queue; Cancel stops them all")).color(theme::AMBER).size(theme::SMALL_SIZE)); }
    if let Some(encoder) = job.encoder() {
        ui.label(RichText::new(format!("Encoding with {encoder}")).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
    ui.add_space(12.0);
    ui.add(egui::ProgressBar::new(p).fill(theme::ACCENT).desired_height(8.0).corner_radius(2));
    ui.add_space(4.0);
    ui.horizontal(|ui| {
        ui.label(format!("{:.0}%", p * 100.0));
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let left = if *cancelling {
                "Cancelling…".to_string()
            } else {
                match time_left(started.elapsed(), p) {
                    Some(t) => format!("About {} left", duration_text(t.as_secs_f64())),
                    None => "Working out the time left…".to_string(),
                }
            };
            ui.label(RichText::new(left).color(theme::TEXT_DIM));
        });
    });
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::plain_button(ui, "Cancel", "Stop the export and delete the unfinished file", !*cancelling).clicked() {
            job.cancel();
            *cancelling = true;
        }
    });
}

fn done(ui: &mut egui::Ui, output: &Path, missing: &[String], encoder: Option<&str>, earlier: &[(PathBuf, Option<String>)]) -> Option<Option<Stage>> {
    let mut next = None;
    // The queue's earlier exports, each with what came of it.
    for (file, failure) in earlier {
        let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        match failure {
            None => ui.label(RichText::new(format!("{}  {name}", icons::CHECK)).color(Color32::from_rgb(110, 210, 130))),
            Some(why) => ui.label(RichText::new(format!("{}  {name}: {why}", icons::ALERT)).color(theme::DANGER)),
        };
    }
    if !earlier.is_empty() { ui.add_space(6.0); }
    super::widgets::dialog_title(ui, "Export", true);
    ui.label(RichText::new(format!("{}  Saved", icons::CHECK)).font(theme::bold(theme::HEADING_SIZE)).color(Color32::from_rgb(110, 210, 130)));
    ui.label(RichText::new(output.display().to_string()).color(theme::TEXT_DIM).size(12.0));
    if let Some(encoder) = encoder {
        ui.label(RichText::new(format!("Encoded with {encoder}")).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
    if !missing.is_empty() {
        ui.add_space(10.0);
        ui.label(RichText::new("These files couldn't be read, so their clips are black and silent in the export:").color(theme::AMBER));
        egui::ScrollArea::vertical().max_height(120.0).show(ui, |ui| {
            for name in missing { ui.label(format!("•  {name}")); }
        });
    }
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::accent_button(ui, "Close", "Close", true).clicked() { next = Some(None); }
        if cfg!(windows) && widgets::plain_button(ui, "Show in folder", "Show the file in File Explorer", true).clicked() {
            show_in_folder(output);
        }
    });
    next
}

fn failed(ui: &mut egui::Ui, message: &str) -> Option<Option<Stage>> {
    let mut next = None;
    super::widgets::dialog_title(ui, "Export", true);
    ui.label(RichText::new(format!("{}  The export didn't finish", icons::ALERT)).font(theme::bold(theme::HEADING_SIZE)).color(theme::DANGER));
    ui.add_space(4.0);
    ui.label(message);
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::accent_button(ui, "Back", "Back to the export choices", true).clicked() { next = Some(Some(Stage::Choosing)); }
        if widgets::plain_button(ui, "Close", "Close", true).clicked() { next = Some(None); }
    });
    next
}

// MARK: Pieces

/// Opens Windows' Save dialog on its own thread, in the Videos (or Music) folder, named after the project.
fn ask_where(ctx: &egui::Context, project_name: &str, spec: Spec) -> Receiver<Option<PathBuf>> {
    let (tx, rx) = crossbeam_channel::bounded(1);
    let ctx = ctx.clone();
    let waker: Waker = Arc::new(move || ctx.request_repaint());
    let ext = spec.extension();
    let name = format!("{}.{ext}", file_name(project_name));
    let (title, kind, folder) = match spec {
        Spec::Video(..) => ("Export video", if ext == "mov" { "QuickTime movie" } else { "MP4 video" }, dirs::video_dir()),
        Spec::Sound(..) => ("Export sound", if ext == "wav" { "WAV sound" } else { "M4A sound" }, dirs::audio_dir()),
    };
    std::thread::spawn(move || {
        let mut dialog = rfd::FileDialog::new().set_title(title).add_filter(kind, &[ext]).set_file_name(name);
        if let Some(folder) = folder { dialog = dialog.set_directory(folder); }
        let _ = tx.send(dialog.save_file());
        waker();
    });
    rx
}

/// Selects the file in a File Explorer window. Explorer wants the path quoted after the comma, which Rust's usual
/// argument quoting doesn't do, so the argument is passed as it is.
#[cfg(windows)]
pub(super) fn show_in_folder(path: &Path) {
    use std::os::windows::process::CommandExt;
    let _ = std::process::Command::new("explorer").raw_arg(format!("/select,\"{}\"", path.display())).spawn();
}

#[cfg(not(windows))]
pub(super) fn show_in_folder(_: &Path) {}

// MARK: Plain rules

/// The project's name as a file name: the characters Windows doesn't allow in file names become dashes.
fn file_name(project_name: &str) -> String {
    let cleaned: String = project_name.trim()
        .chars()
        .map(|c| if c.is_control() || "<>:\"/\\|?*".contains(c) { '-' } else { c })
        .collect();
    // Windows also drops dots and spaces at the end of a name.
    let cleaned = cleaned.trim_end_matches(['.', ' ']);
    if cleaned.is_empty() { "Video".into() } else { cleaned.into() }
}

/// The Save dialog doesn't always add the extension when the name was typed without it.
fn with_extension(path: PathBuf, ext: &str) -> PathBuf {
    let has = path.extension().is_some_and(|e| e.eq_ignore_ascii_case(ext));
    if has { path } else {
        let mut s = path.into_os_string();
        s.push(".");
        s.push(ext);
        PathBuf::from(s)
    }
}

/// Bytes a video takes, from the bit rates the export will use (the first encoder's codec), plus about 1% for
/// the file's own bookkeeping.
fn estimate(s: &ExportSettings, plan: &crate::export::EncodePlan, seconds: f64) -> f64 {
    let codec = plan.attempts.first().map_or(s.codec, |a| a.codec);
    let bytes_per_second = plan.bitrate(codec) as f64 / 8.0 + plan.audio_bytes_per_second.unwrap_or(0) as f64;
    bytes_per_second * seconds.max(0.0) * 1.01
}

/// The time still needed, from how long it has taken so far, once there is enough to tell (a couple of seconds and
/// a little progress): the first moments (opening files, starting the encoder) say little about the rest.
fn time_left(elapsed: Duration, progress: f32) -> Option<Duration> {
    if elapsed < Duration::from_secs(2) || !(0.01..1.0).contains(&progress) { return None; }
    let p = progress as f64;
    Some(Duration::from_secs_f64(elapsed.as_secs_f64() * (1.0 - p) / p))
}

/// "45 s", "3 min 20 s", "1 h 5 min".
pub(super) fn duration_text(seconds: f64) -> String {
    let s = seconds.max(0.0).round() as u64;
    match s {
        0..=59 => format!("{s} s"),
        60..=3599 if s.is_multiple_of(60) => format!("{} min", s / 60),
        60..=3599 => format!("{} min {} s", s / 60, s % 60),
        _ => format!("{} h {} min", s / 3600, s % 3600 / 60),
    }
}

/// "850 KB", "12 MB", "1.4 GB".
pub(super) fn bytes_text(bytes: f64) -> String {
    const MB: f64 = 1_000_000.0;
    if bytes < MB { format!("{:.0} KB", (bytes / 1000.0).max(1.0)) }
    else if bytes < 1000.0 * MB { format!("{:.0} MB", bytes / MB) }
    else { format!("{:.1} GB", bytes / (1000.0 * MB)) }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_saved_preset_brings_the_choices_back() {
        let mut c = Choice::default();
        c.size = SizePreset::Vertical; c.quality = Quality::Medium; c.codec = Codec::Hevc;
        c.rate = Some(FrameRate::FPS30);
        c.options.container = Container::Mov; c.options.bitrate = VideoBitrate::Mbps(12.5);
        c.options.keyframe_seconds = 1.0; c.options.ten_bit = true; c.options.hardware = false;
        c.part = Part::InToOut;
        let u = c.user_preset("Mine".into());
        let text = serde_json::to_string(&u).unwrap();
        let back: super::super::export_presets::UserPreset = serde_json::from_str(&text).unwrap();
        let mut d = Choice::default();
        d.apply_user_preset(&back);
        assert_eq!((d.size, d.quality, d.codec, d.rate), (c.size, c.quality, c.codec, c.rate));
        assert_eq!(d.options, c.options);
        assert_eq!(d.part, Part::InToOut, "the part of the timeline comes back too");
        // A preset saved before parts existed means the whole timeline.
        let old: super::super::export_presets::UserPreset = serde_json::from_str(&text.replace(",\"part\":\"inToOut\"", "")).unwrap();
        assert_eq!(old.part, "all");
    }

    #[test]
    fn a_saved_preset_with_unknown_words_or_bad_numbers_is_tamed() {
        let mut u = Choice::default().user_preset("x".into());
        u.size = "8k".into(); u.codec = "vp9".into(); u.rate = Some((0, 0)); u.mbps = Some(f64::NAN); u.keyframe_seconds = f64::INFINITY;
        let mut c = Choice::default();
        c.size = SizePreset::Hd;
        c.apply_user_preset(&u);
        assert_eq!(c.size, SizePreset::Hd);
        assert_eq!(c.codec, Codec::H264);
        assert_eq!(c.rate, None);
        assert_eq!(c.options.bitrate, VideoBitrate::Auto);
        assert_eq!(c.options.keyframe_seconds, 2.0);
    }

    use super::*;
    use crate::export::EncoderInfo;

    #[test]
    fn phone_presets_have_their_own_shape_and_every_preset_is_found_again() {
        assert_eq!(SizePreset::Vertical.size_for(1920, 1080), (1080, 1920));
        assert_eq!(SizePreset::Square.size_for(3840, 2160), (1080, 1080));
        // Each preset is told apart from the others by what it sets.
        for (i, a) in PRESETS.iter().enumerate() {
            for b in &PRESETS[i + 1..] {
                assert!((a.size, a.quality, a.codec, a.container) != (b.size, b.quality, b.codec, b.container), "{} and {}", a.name, b.name);
            }
        }
    }

    #[test]
    fn preset_sizes_keep_the_shape() {
        assert_eq!(SizePreset::Project.size_for(1920, 1080), (1920, 1080));
        assert_eq!(SizePreset::Uhd.size_for(1920, 1080), (3840, 2160));
        assert_eq!(SizePreset::Hd.size_for(3840, 2160), (1920, 1080));
        assert_eq!(SizePreset::Sd.size_for(1920, 1080), (1280, 720));
        // Portrait: the short side is the preset's.
        assert_eq!(SizePreset::Hd.size_for(1080, 1920), (1080, 1920));
        assert_eq!(SizePreset::Sd.size_for(1080, 1920), (720, 1280));
        // Not 16:9: the long side is scaled and made even.
        assert_eq!(SizePreset::Sd.size_for(1000, 1000), (720, 720));
        assert_eq!(SizePreset::Sd.size_for(2048, 858), (1718, 720));
        assert_eq!(SizePreset::Hd.size_for(1440, 1080), (1440, 1080));
        // Never odd, never past what encoders take.
        assert_eq!(SizePreset::Project.size_for(1081, 1921), (1082, 1922));
        assert_eq!(SizePreset::Uhd.size_for(8000, 1000), (8192, 2160));
        assert_eq!(SizePreset::Sd.size_for(0, 0), (720, 720));
    }

    #[test]
    fn time_left_from_the_time_so_far() {
        assert_eq!(time_left(Duration::from_secs(1), 0.5), None);
        assert_eq!(time_left(Duration::from_secs(10), 0.0), None);
        assert_eq!(time_left(Duration::from_secs(10), 1.0), None);
        assert_eq!(time_left(Duration::from_secs(10), 0.25), Some(Duration::from_secs(30)));
        assert_eq!(time_left(Duration::from_secs(60), 0.5), Some(Duration::from_secs(60)));
    }

    #[test]
    fn texts() {
        assert_eq!(duration_text(0.4), "0 s");
        assert_eq!(duration_text(45.0), "45 s");
        assert_eq!(duration_text(120.0), "2 min");
        assert_eq!(duration_text(200.0), "3 min 20 s");
        assert_eq!(duration_text(3900.0), "1 h 5 min");
        assert_eq!(bytes_text(850_000.0), "850 KB");
        assert_eq!(bytes_text(12_400_000.0), "12 MB");
        assert_eq!(bytes_text(1_400_000_000.0), "1.4 GB");
        assert!(encoder_list_text(&[]).contains("didn't list"));
        let list = encoder_list_text(&[EncoderInfo { codec: Codec::Hevc, hardware: true, name: "NVIDIA HEVC Encoder MFT".into(), ten_bit: true }]);
        assert!(list.contains("NVIDIA HEVC Encoder MFT  (HEVC (H.265), 10-bit)"));
    }

    #[test]
    fn file_names_windows_accepts() {
        assert_eq!(file_name("My trip"), "My trip");
        assert_eq!(file_name("A/B: c?"), "A-B- c-");
        assert_eq!(file_name("  End. "), "End");
        assert_eq!(file_name("..."), "Video");
        assert_eq!(with_extension(PathBuf::from("a/b"), "mp4"), PathBuf::from("a/b.mp4"));
        assert_eq!(with_extension(PathBuf::from("a/b.MP4"), "mp4"), PathBuf::from("a/b.MP4"));
        assert_eq!(with_extension(PathBuf::from("a/b.v1"), "mov"), PathBuf::from("a/b.v1.mov"));
        assert_eq!(with_extension(PathBuf::from("a/b.wav"), "wav"), PathBuf::from("a/b.wav"));
        let video = Spec::Video(ExportSettings::for_project(&Project::new("T")), EncodeOptions { container: Container::Mov, ..Default::default() });
        assert_eq!(video.extension(), "mov");
        let sound = Spec::Sound(AudioExportSettings { format: AudioFormat::M4a(AacBitrate::Kbps128), ..Default::default() });
        assert_eq!(sound.extension(), "m4a");
    }

    #[test]
    fn the_estimate_follows_quality_codec_sound_and_length() {
        let p = Project::new("T");
        let high = Choice::default();
        let small = Choice { quality: Quality::Small, ..high };
        let est = |c: &Choice, seconds: f64| {
            let s = c.settings(&p, None);
            estimate(&s, &c.options.resolve(&s, &[]).unwrap(), seconds)
        };
        let a = est(&high, 60.0);
        assert!(a > est(&small, 60.0));
        assert!((est(&high, 120.0) - a * 2.0).abs() < 1.0);
        assert_eq!(est(&high, 0.0), 0.0);
        // A higher frame rate than the project's makes a bigger file.
        let sixty = Choice { rate: Some(FrameRate::FPS60), ..high };
        assert_eq!(sixty.settings(&p, None).frame_rate, FrameRate::FPS60);
        assert!(est(&sixty, 60.0) > a);
        // HEVC is smaller; no sound is smaller; a bitrate of one's own is what is used.
        assert!(est(&Choice { codec: Codec::Hevc, ..high }, 60.0) < a);
        let silent = Choice { options: EncodeOptions { sound: VideoSound::Off, ..high.options }, ..high };
        assert!(est(&silent, 60.0) < a);
        let fixed = Choice { options: EncodeOptions { bitrate: VideoBitrate::Mbps(8.0), sound: VideoSound::Off, ..high.options }, ..high };
        assert!((est(&fixed, 10.0) - 10_100_000.0).abs() < 1.0);
    }

    #[test]
    fn the_settings_carry_the_range_and_loudness() {
        let p = Project::new("T");
        let r = TimeRange::new(editor_core::Time::seconds(1.0), editor_core::Time::seconds(2.0));
        let c = Choice { loudness: Some(LoudnessTarget::Podcast), ..Choice::default() };
        let s = c.settings(&p, Some(r));
        assert_eq!(s.range, Some(r));
        assert_eq!(s.loudness_target, Some(LoudnessTarget::Podcast));
    }

    /// A 1080p30 project with a minute (or `seconds`) of video on it.
    fn game(seconds: f64) -> Project {
        use editor_core::{MediaItem, MediaKind, PlaceMode, Time};
        let mut p = Project::new("Clips");
        p.settings.frame_rate = FrameRate::FPS30;
        let mut v = MediaItem::new("game", MediaKind::Video, "game.mov", Time::seconds(seconds));
        (v.width, v.height, v.has_audio) = (1920, 1080, true);
        p.media.push(v.clone());
        let v1 = p.tracks[0].id;
        p.insert(v.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        p
    }

    #[test]
    fn a_site_preset_sets_the_choices_and_a_size_limit() {
        let mut c = Choice::default();
        c.apply_platform(&PlatformPreset::discord10());
        assert_eq!((c.size, c.codec, c.rate, c.fit_mb, c.site), (SizePreset::Sd, Codec::H264, Some(FrameRate::FPS30), Some(10.0), Some("discord10")));
        let mut tall = Choice::default();
        tall.apply_platform(&PlatformPreset::tik_tok());
        assert_eq!((tall.size, tall.options.bitrate, tall.fit_mb), (SizePreset::Vertical, VideoBitrate::Mbps(16.0), None));
    }

    #[test]
    fn fitting_to_a_size_lowers_the_bitrate_then_the_size() {
        let p = game(180.0);
        let mut c = Choice::default();
        c.apply_platform(&PlatformPreset::discord10());
        let asked = c.settings(&p, None);
        let (s, o, fit) = fitted(&c, asked, 180.0);
        assert!(matches!(fit, Some(Ok(_))), "{fit:?}");
        assert_eq!((s.width, s.height), (640, 360), "three minutes in 10 MB: the smallest size");
        let VideoBitrate::Mbps(m) = o.bitrate else { panic!() };
        // What it comes to stays under the limit.
        let sound = match o.sound { VideoSound::Aac(r) => r.kbps() as f64 * 1000.0, _ => 0.0 };
        assert!((m * 1e6 + sound) * 180.0 / 8.0 * 1.01 <= 10_000_000.0, "{m}");
        // Ten minutes don't fit at all: said in words.
        assert!(matches!(fitted(&c, c.settings(&game(600.0), None), 600.0).2, Some(Err(_))));
        // Without a limit nothing changes.
        let plain = Choice::default();
        let (s2, o2, none) = fitted(&plain, plain.settings(&p, None), 180.0);
        assert!(none.is_none() && (s2.width, s2.height) == (1920, 1080) && o2 == plain.options);
    }

    #[test]
    fn a_site_warns_before_the_export() {
        let p = game(200.0);
        let mut c = Choice::default();
        c.apply_platform(&PlatformPreset::youtube_shorts());
        let (s, o, _) = fitted(&c, c.settings(&p, None), 200.0);
        let warnings = site_warnings(&p, &c, &s, &o);
        assert!(warnings.iter().any(|(w, blocking)| *blocking && w.contains("3:00")), "{warnings:?}");
        c.site = None;
        assert!(site_warnings(&p, &c, &s, &o).is_empty());
    }
}
