//! The Export window, a compact desktop dialog: a preset, then the video settings (file type, codec, size, frame
//! rate, quality, bitrate, key frames, 10-bit, the graphics chip's encoder), the sound (AAC rate or none, the
//! loudness finish, or the sound alone as WAV or M4A), the range (all, in to out, the selected clip) and the
//! estimated file size; then where to save, the progress of the export, and what came of it. Exports can also be
//! added to a queue and run one after the other. Codecs this PC can't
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
        match self {
            SizePreset::Project => "Project size", SizePreset::Uhd => "4K", SizePreset::Hd => "1080p", SizePreset::Sd => "720p",
            SizePreset::Vertical => "Vertical 9:16", SizePreset::Square => "Square 1:1",
        }
    }

    /// The exported size for a project of `width`×`height`: the same shape, its short side scaled to the preset's,
    /// in even numbers (encoders only take even sizes), 16 to 8192 pixels.
    pub fn size_for(self, width: u32, height: u32) -> (u32, u32) {
        let short = match self {
            SizePreset::Project => return (even(width as f64), even(height as f64)),
            // Fixed shapes for phones' feeds, whatever the project's: each clip keeps its Fit in the new frame.
            SizePreset::Vertical => return (1080, 1920),
            SizePreset::Square => return (1080, 1080),
            SizePreset::Uhd => 2160.0, SizePreset::Hd => 1080.0, SizePreset::Sd => 720.0,
        };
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
}

impl Default for Choice {
    fn default() -> Self {
        Choice { size: SizePreset::Project, quality: Quality::High, codec: Codec::H264, rate: None, options: EncodeOptions::default(),
                 mode: Mode::Video, loudness: None, part: Part::All }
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

/// Frame rates offered besides the project's own.
const RATES: [(FrameRate, &str); 8] = [
    (FrameRate::NTSC24, "23.976 fps"), (FrameRate::FPS24, "24 fps"), (FrameRate::FPS25, "25 fps"), (FrameRate::NTSC30, "29.97 fps"),
    (FrameRate::FPS30, "30 fps"), (FrameRate::FPS50, "50 fps"), (FrameRate::NTSC60, "59.94 fps"), (FrameRate::FPS60, "60 fps"),
];

/// A ready-made set of choices, as desktop editors offer them.
#[derive(Clone, Copy)]
struct Preset {
    name: &'static str,
    size: SizePreset,
    quality: Quality,
    codec: Codec,
    container: Container,
    ten_bit: bool,
    /// The loudness the sites play at, so the sound isn't turned down (or up) by them.
    loudness: Option<LoudnessTarget>,
}

const fn preset(name: &'static str, size: SizePreset, quality: Quality, codec: Codec, loudness: Option<LoudnessTarget>) -> Preset {
    Preset { name, size, quality, codec, container: Container::Mp4, ten_bit: false, loudness }
}

const PRESETS: [Preset; 9] = [
    preset("Match project (high quality)", SizePreset::Project, Quality::High, Codec::H264, None),
    preset("YouTube 4K", SizePreset::Uhd, Quality::High, Codec::Hevc, Some(LoudnessTarget::Streaming)),
    preset("YouTube 1080p", SizePreset::Hd, Quality::High, Codec::H264, Some(LoudnessTarget::Streaming)),
    preset("TikTok, Reels, Shorts (9:16)", SizePreset::Vertical, Quality::High, Codec::H264, Some(LoudnessTarget::Streaming)),
    preset("Instagram square (1:1)", SizePreset::Square, Quality::High, Codec::H264, Some(LoudnessTarget::Streaming)),
    preset("Social 1080p (smaller)", SizePreset::Hd, Quality::Medium, Codec::H264, Some(LoudnessTarget::Streaming)),
    // Windows has no ProRes encoder: the nearest master it can write is 10-bit HEVC at high quality in a MOV.
    Preset { name: "Master (10-bit HEVC, MOV)", size: SizePreset::Project, quality: Quality::High, codec: Codec::Hevc,
             container: Container::Mov, ten_bit: true, loudness: None },
    preset("Podcast video 1080p", SizePreset::Hd, Quality::Medium, Codec::H264, Some(LoudnessTarget::Podcast)),
    preset("Draft 720p", SizePreset::Sd, Quality::Small, Codec::H264, None),
];

impl Preset {
    fn matches(&self, c: &Choice) -> bool {
        self.size == c.size && self.quality == c.quality && self.codec == c.codec && c.rate.is_none()
            && self.container == c.options.container && self.ten_bit == c.options.ten_bit && self.loudness == c.loudness
            && c.mode == Mode::Video
    }

    fn apply(&self, c: &mut Choice) {
        (c.size, c.quality, c.codec, c.rate, c.loudness) = (self.size, self.quality, self.codec, None, self.loudness);
        c.options.container = self.container;
        c.options.ten_bit = self.ten_bit;
    }
}

/// Seconds between key frames offered (0: the encoder chooses).
const KEYFRAMES: [(f64, &str); 5] = [(0.0, "Automatic"), (0.5, "Every ½ s"), (1.0, "Every second"), (2.0, "Every 2 s"), (5.0, "Every 5 s")];

/// What to export, worked out from the choices.
#[derive(Clone, Copy)]
enum Spec {
    Video(ExportSettings, EncodeOptions),
    Sound(AudioExportSettings),
}

impl Spec {
    fn extension(&self) -> &'static str {
        match self { Spec::Video(_, o) => o.container.extension(), Spec::Sound(s) => s.format.extension() }
    }
}

/// An export waiting in the queue: its settings and file, and how the list shows it.
struct Queued {
    spec: Spec,
    output: PathBuf,
    what: String,
}

enum Stage {
    Choosing,
    /// Windows' Save dialog is open, on a thread of its own so the window keeps drawing; `queue`: the file is for
    /// an export added to the queue, not started now.
    Saving(Receiver<Option<PathBuf>>, Spec, bool),
    Running { job: ExportJob, output: PathBuf, started: Instant, cancelling: bool },
    Done { output: PathBuf, missing: Vec<String>, encoder: Option<String> },
    Failed(String),
    /// Every export of the queue has run: each file, and what went wrong with it if anything did.
    QueueDone(Vec<(PathBuf, Option<String>)>),
}

#[derive(Default)]
pub struct ExportDialog {
    choice: Choice,
    /// None while the window is closed.
    stage: Option<Stage>,
    /// This PC's video encoders, read when the window opens.
    encoders: Vec<EncoderInfo>,
    /// Exports waiting to run one after the other (Add to queue), and while the queue runs, what came of those done.
    queue: Vec<Queued>,
    queue_results: Option<Vec<(PathBuf, Option<String>)>>,
}

impl ExportDialog {
    pub fn is_open(&self) -> bool { self.stage.is_some() }

    /// For the build's screenshot ("export-queue" with --export-dialog): two exports waiting in the queue, the
    /// vertical preset chosen.
    pub fn set_up_demo_queue(&mut self, editor: &Editor) {
        let p = editor.root_project();
        for (preset, file) in [(&PRESETS[1], "Demo project (YouTube).mp4"), (&PRESETS[4], "Demo project (square).mp4")] {
            let mut c = Choice::default();
            preset.apply(&mut c);
            let spec = Spec::Video(c.settings(p, None), c.options);
            let output = dirs::video_dir().unwrap_or_default().join(file);
            self.queue.push(Queued { spec, what: spec_text(&spec), output });
        }
        PRESETS[3].apply(&mut self.choice);
    }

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
        let queue = &mut self.queue;
        let results = &mut self.queue_results;
        let running = matches!(stage, Stage::Running { .. } | Stage::Saving(..));
        let modal = egui::Modal::new(egui::Id::new("export-dialog"))
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(18).corner_radius(theme::PANEL_RADIUS + 2))
            .show(ctx, |ui| {
                ui.set_width(WIDTH);
                match stage {
                    Stage::Choosing => {
                        next = choosing(ui, ctx, editor, &mut choice, encoders, None);
                        if next.is_none() && queue_ui(ui, queue) {
                            // Export the queue: the first now, the rest as each one finishes.
                            *results = Some(vec![]);
                            let first = queue.remove(0);
                            next = Some(Some(start(editor, first.spec, first.output)));
                        }
                    }
                    Stage::Saving(rx, spec, to_queue) => {
                        let (spec, to_queue) = (*spec, *to_queue);
                        choosing(ui, ctx, editor, &mut choice, encoders, Some("Choosing where to save…"));
                        if let Ok(picked) = rx.try_recv() {
                            next = Some(Some(match picked {
                                Some(output) if to_queue => {
                                    let output = with_extension(output, spec.extension());
                                    queue.push(Queued { spec, what: spec_text(&spec), output });
                                    Stage::Choosing
                                }
                                Some(output) => start(editor, spec, with_extension(output, spec.extension())),
                                None => Stage::Choosing,
                            }));
                        }
                    }
                    Stage::Running { job, output, started, cancelling } => {
                        if let Some(result) = job.is_done() {
                            if let Some(done) = results.as_mut() {
                                // Running the queue: note this one and go on with the next; a cancel stops the queue
                                // (what is left stays in it).
                                if *cancelling {
                                    *results = None;
                                    next = Some(Some(Stage::Choosing));
                                } else {
                                    done.push((output.clone(), result.err()));
                                    next = Some(Some(if queue.is_empty() {
                                        Stage::QueueDone(results.take().unwrap_or_default())
                                    } else {
                                        let q = queue.remove(0);
                                        start(editor, q.spec, q.output)
                                    }));
                                }
                            } else {
                            next = Some(match result {
                                Ok(()) => Some(Stage::Done { output: output.clone(), missing: job.missing_files(), encoder: job.encoder() }),
                                // A cancelled export goes back to the choices, to try again or close.
                                Err(_) if *cancelling => Some(Stage::Choosing),
                                Err(e) => Some(Stage::Failed(e)),
                            });
                            }
                        } else {
                            if let Some(done) = results.as_ref() {
                                let n = done.len() + 1;
                                ui.label(RichText::new(format!("Queue: export {n} of {}", n + queue.len())).color(theme::ACCENT).size(theme::SMALL_SIZE));
                            }
                            progress(ui, editor, job, output, *started, cancelling);
                            ctx.request_repaint_after(PROGRESS_REDRAW);
                        }
                    }
                    Stage::Done { output, missing, encoder } => next = done(ui, output, missing, encoder.as_deref()),
                    Stage::Failed(message) => next = failed(ui, message),
                    Stage::QueueDone(list) => next = queue_done(ui, list),
                }
            });
        self.choice = choice;
        // Escape or a click beside the window closes it, but never while the export runs: that needs Cancel.
        if modal.should_close() && !running && next.is_none() { next = Some(None); }
        if let Some(n) = next {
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
            busy: Option<&str>) -> Option<Option<Stage>> {
    let p = editor.root_project();
    let enabled = busy.is_none();
    let mut next = None;
    // A part that is gone (marks cleared, selection changed) falls back to all of it.
    if choice.part != Part::All && part_range(choice.part, editor).is_none() { choice.part = Part::All; }
    let range = part_range(choice.part, editor);
    let settings = choice.settings(p, range);
    let seconds = settings.resolved_range(p).map_or(0.0, |r| r.duration.as_seconds());
    ui.label(RichText::new("Export").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
    ui.label(RichText::new(format!("“{}”, {}", p.name, duration_text(seconds))).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    ui.add_space(6.0);
    let base = ExportSettings::for_project(p);
    let video = choice.mode == Mode::Video;
    ui.add_enabled_ui(enabled, |ui| {
        egui::Grid::new("export-grid").num_columns(2).spacing([14.0, 5.0]).min_col_width(96.0).show(ui, |ui| {
            let combo_width = 260.0;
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
            }
            sound_rows(ui, choice, combo_width);
            range_rows(ui, editor, choice);
        });
    });
    ui.add_space(6.0);
    ui.separator();

    let spec = match choice.mode {
        Mode::Video => Spec::Video(settings, choice.options),
        Mode::Sound(format) => Spec::Sound(AudioExportSettings { format, range, loudness_target: choice.loudness }),
    };
    // Settings the encoders can't do stop here, in words; what falls back is said, and the export can go on.
    let checked = match spec {
        Spec::Video(s, o) => o.resolve(&s, encoders).map(|plan| (estimate(&s, &plan, seconds), plan.notes)).map_err(|e| e.to_string()),
        Spec::Sound(a) => Ok((a.estimated_file_size(p) as f64, vec![])),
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
    // A phone shape from a project of another shape: clips are placed by their Fit, so wide shots get bars.
    if video && matches!(choice.size, SizePreset::Vertical | SizePreset::Square) {
        let (w, h) = choice.size.size_for(base.width, base.height);
        if (w as f64 / h as f64 - base.width as f64 / base.height.max(1) as f64).abs() > 0.01 {
            ui.label(RichText::new(format!("{}  The project is another shape: each clip keeps its Fit. Set clips to Fill (Effect Controls → Motion) to fill the frame.", icons::ALERT))
                .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        }
    }
    match &checked {
        Err(why) => { ui.label(RichText::new(why).color(theme::DANGER)); }
        Ok((_, notes)) => for note in notes { ui.label(RichText::new(format!("{}  {note}", icons::ALERT)).color(theme::AMBER).size(theme::SMALL_SIZE)); },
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
            let add = widgets::plain_button(ui, "Add to queue…", "Choose where to save, and keep this export in the queue to run with others", enabled && !empty && ok);
            if add.clicked() { next = Some(Some(Stage::Saving(ask_where(ctx, &p.name, spec), spec, true))); }
            if widgets::plain_button(ui, "Cancel", "Close without exporting", enabled).clicked() { next = Some(None); }
        });
    });
    next
}

fn video_rows(ui: &mut egui::Ui, p: &Project, base: &ExportSettings, settings: &ExportSettings, choice: &mut Choice,
              encoders: &[EncoderInfo], combo_width: f32) {
    ui.label("Preset");
    let current = PRESETS.iter().find(|p| p.matches(choice)).map(|p| p.name).unwrap_or("Custom");
    egui::ComboBox::from_id_salt("export-preset").selected_text(current).width(combo_width).show_ui(ui, |ui| {
        for preset in PRESETS {
            if ui.selectable_label(current == preset.name, preset.name).clicked() { preset.apply(choice); }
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
    ui.label("Encoder");
    ui.checkbox(&mut choice.options.hardware, "Use the graphics chip (faster)")
        .on_hover_text(encoder_list_text(encoders));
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
    ui.label(super::widgets::spaced(&name.to_uppercase(), theme::bold(10.5), theme::ACCENT, 1.2));
    ui.end_row();
}

fn start(editor: &mut Editor, spec: Spec, output: PathBuf) -> Stage {
    editor.pause();
    let media = crate::store::media_folder(&editor.folder);
    let project = editor.root_project().clone();
    let job = match spec {
        Spec::Video(settings, options) => ExportJob::start_with(project, media, output.clone(), settings, options),
        Spec::Sound(settings) => ExportJob::start_audio(project, media, output.clone(), settings),
    };
    Stage::Running { job, output, started: Instant::now(), cancelling: false }
}

fn progress(ui: &mut egui::Ui, editor: &Editor, job: &ExportJob, output: &Path, started: Instant, cancelling: &mut bool) {
    let p = job.progress();
    ui.set_width(WIDTH);
    ui.label(RichText::new(format!("Exporting “{}”", editor.root_project().name)).font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
    ui.label(RichText::new(output.display().to_string()).color(theme::TEXT_DIM).size(12.0));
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

fn done(ui: &mut egui::Ui, output: &Path, missing: &[String], encoder: Option<&str>) -> Option<Option<Stage>> {
    let mut next = None;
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

/// How a queued export reads in the list.
fn spec_text(spec: &Spec) -> String {
    match spec {
        Spec::Video(s, o) => format!("{}×{} · {} · {}", s.width, s.height, codec_name(s.codec), o.container.extension().to_uppercase()),
        Spec::Sound(a) => a.format.title(),
    }
}

fn codec_name(c: Codec) -> &'static str {
    match c { Codec::H264 => "H.264", Codec::Hevc => "HEVC", Codec::Av1 => "AV1" }
}

/// The queue under the choices: each export with a button to take it out, and Export queue. True when Export
/// queue is pressed.
fn queue_ui(ui: &mut egui::Ui, queue: &mut Vec<Queued>) -> bool {
    if queue.is_empty() { return false; }
    let mut start = false;
    ui.add_space(8.0);
    heading(ui, &format!("Queue ({})", queue.len()));
    let mut remove = None;
    for (i, q) in queue.iter().enumerate() {
        ui.horizontal(|ui| {
            let name = q.output.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            ui.label(RichText::new(format!("{}.  {name}", i + 1)).color(theme::TEXT));
            ui.label(RichText::new(&q.what).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if widgets::icon_button(ui, icons::CLOSE, "Take this export out of the queue", true).clicked() { remove = Some(i); }
            });
        });
    }
    if let Some(i) = remove { queue.remove(i); }
    ui.add_space(4.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        let n = queue.len();
        if widgets::accent_button(ui, &format!("Export queue ({n})"), "Export them one after the other", n > 0).clicked() { start = true; }
    });
    start
}

fn queue_done(ui: &mut egui::Ui, list: &[(PathBuf, Option<String>)]) -> Option<Option<Stage>> {
    let mut next = None;
    let failed = list.iter().filter(|(_, e)| e.is_some()).count();
    let title = if failed == 0 { format!("{}  The queue is exported", icons::CHECK) } else { format!("{}  {failed} of {} didn't finish", icons::ALERT, list.len()) };
    ui.label(RichText::new(title).font(theme::bold(theme::HEADING_SIZE)).color(if failed == 0 { Color32::from_rgb(110, 210, 130) } else { theme::AMBER }));
    ui.add_space(6.0);
    for (path, error) in list {
        ui.horizontal(|ui| {
            ui.label(if error.is_none() { icons::CHECK } else { icons::ALERT });
            ui.label(path.display().to_string());
            if cfg!(windows) && error.is_none() && ui.small_button("Show").clicked() { show_in_folder(path); }
        });
        if let Some(e) = error { ui.label(RichText::new(e).color(theme::DANGER).size(theme::SMALL_SIZE)); }
    }
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::accent_button(ui, "Close", "Close", true).clicked() { next = Some(None); }
    });
    next
}

fn failed(ui: &mut egui::Ui, message: &str) -> Option<Option<Stage>> {
    let mut next = None;
    ui.label(RichText::new(format!("{}  The export didn't finish", icons::ALERT)).font(theme::bold(theme::HEADING_SIZE)).color(theme::DANGER));
    ui.add_space(4.0);
    ui.label(message);
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::plain_button(ui, "Close", "Close", true).clicked() { next = Some(None); }
        if widgets::plain_button(ui, "Back", "Back to the export choices", true).clicked() { next = Some(Some(Stage::Choosing)); }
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
fn show_in_folder(path: &Path) {
    use std::os::windows::process::CommandExt;
    let _ = std::process::Command::new("explorer").raw_arg(format!("/select,\"{}\"", path.display())).spawn();
}

#[cfg(not(windows))]
fn show_in_folder(_: &Path) {}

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
fn duration_text(seconds: f64) -> String {
    let s = seconds.max(0.0).round() as u64;
    match s {
        0..=59 => format!("{s} s"),
        60..=3599 if s.is_multiple_of(60) => format!("{} min", s / 60),
        60..=3599 => format!("{} min {} s", s / 60, s % 60),
        _ => format!("{} h {} min", s / 3600, s % 3600 / 60),
    }
}

/// "850 KB", "12 MB", "1.4 GB".
fn bytes_text(bytes: f64) -> String {
    const MB: f64 = 1_000_000.0;
    if bytes < MB { format!("{:.0} KB", (bytes / 1000.0).max(1.0)) }
    else if bytes < 1000.0 * MB { format!("{:.0} MB", bytes / MB) }
    else { format!("{:.1} GB", bytes / (1000.0 * MB)) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::EncoderInfo;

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
        // The phones' shapes are fixed, whatever the project's.
        assert_eq!(SizePreset::Vertical.size_for(1920, 1080), (1080, 1920));
        assert_eq!(SizePreset::Square.size_for(3840, 2160), (1080, 1080));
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

    #[test]
    fn each_preset_is_recognised_after_it_is_chosen() {
        for p in PRESETS {
            let mut c = Choice::default();
            p.apply(&mut c);
            assert_eq!(PRESETS.iter().find(|q| q.matches(&c)).map(|q| q.name), Some(p.name));
        }
        let names: std::collections::HashSet<&str> = PRESETS.iter().map(|p| p.name).collect();
        assert_eq!(names.len(), PRESETS.len());
    }
}
