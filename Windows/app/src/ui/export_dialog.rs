//! The Export window: size, frame rate, quality and format, then where to save; then the progress of the export,
//! and what came of it. The export itself runs on a thread of its own (`crate::export`); this only shows it.

use super::{theme, widgets};
use crate::editor::{Editor, Waker};
use crate::export::{Codec, ExportJob, ExportSettings, Quality};
use crossbeam_channel::Receiver;
use editor_core::Project;
use egui::text::{LayoutJob, TextFormat};
use egui::{Color32, FontId, RichText};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How often the progress is redrawn while exporting: often enough to look alive, without drawing every frame.
const PROGRESS_REDRAW: Duration = Duration::from_millis(250);
const WIDTH: f32 = 480.0;

/// The sizes offered. Each named size is the length of the picture's short side, so a portrait project exported
/// at "1080p" is 1080×1920, as phones label it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SizePreset { Project, Uhd, Hd, Sd }

impl SizePreset {
    const ALL: [SizePreset; 4] = [SizePreset::Project, SizePreset::Uhd, SizePreset::Hd, SizePreset::Sd];

    fn name(self) -> &'static str {
        match self { SizePreset::Project => "Project size", SizePreset::Uhd => "4K", SizePreset::Hd => "1080p", SizePreset::Sd => "720p" }
    }

    /// The exported size for a project of `width`×`height`: the same shape, its short side scaled to the preset's,
    /// in even numbers (encoders only take even sizes), 16 to 8192 pixels.
    pub fn size_for(self, width: u32, height: u32) -> (u32, u32) {
        let short = match self { SizePreset::Project => return (even(width as f64), even(height as f64)), SizePreset::Uhd => 2160.0, SizePreset::Hd => 1080.0, SizePreset::Sd => 720.0 };
        let (w, h) = (width.max(1) as f64, height.max(1) as f64);
        if w >= h { (even(w * short / h), even(short)) } else { (even(short), even(h * short / w)) }
    }
}

fn even(v: f64) -> u32 { (((v / 2.0).round() * 2.0) as u32).clamp(16, 8192) }

/// What the person chose; kept while the project is open, so the next export starts from it.
#[derive(Clone, Copy)]
struct Choice {
    size: SizePreset,
    quality: Quality,
    codec: Codec,
}

impl Choice {
    fn settings(&self, p: &Project) -> ExportSettings {
        let mut s = ExportSettings::for_project(p);
        (s.width, s.height) = self.size.size_for(s.width, s.height);
        s.quality = self.quality;
        s.codec = self.codec;
        s
    }
}

enum Stage {
    Choosing,
    /// Windows' Save dialog is open, on a thread of its own so the window keeps drawing.
    Saving(Receiver<Option<PathBuf>>, ExportSettings),
    Running { job: ExportJob, output: PathBuf, started: Instant, cancelling: bool },
    Done { output: PathBuf, missing: Vec<String> },
    Failed(String),
}

pub struct ExportDialog {
    choice: Choice,
    /// None while the window is closed.
    stage: Option<Stage>,
}

impl Default for ExportDialog {
    fn default() -> Self {
        ExportDialog { choice: Choice { size: SizePreset::Project, quality: Quality::High, codec: Codec::H264 }, stage: None }
    }
}

impl ExportDialog {
    pub fn is_open(&self) -> bool { self.stage.is_some() }

    pub fn open(&mut self, editor: &mut Editor) {
        if self.stage.is_some() { return; }
        if editor.project().is_empty() {
            editor.show_message("Put something on the timeline to export it.");
            return;
        }
        // The keys that stop playback don't reach the editor while this window is open.
        editor.pause();
        self.stage = Some(Stage::Choosing);
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(stage) = &mut self.stage else { return };
        let mut next: Option<Option<Stage>> = None;
        let mut choice = self.choice;
        let running = matches!(stage, Stage::Running { .. } | Stage::Saving(..));
        let modal = egui::Modal::new(egui::Id::new("export-dialog"))
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(20))
            .show(ctx, |ui| {
                ui.set_width(WIDTH);
                match stage {
                    Stage::Choosing => next = choosing(ui, ctx, editor, &mut choice, None),
                    Stage::Saving(rx, settings) => {
                        let settings = *settings;
                        choosing(ui, ctx, editor, &mut choice, Some("Choosing where to save…"));
                        if let Ok(picked) = rx.try_recv() {
                            next = Some(Some(match picked {
                                Some(output) => start(editor, settings, with_mp4(output)),
                                None => Stage::Choosing,
                            }));
                        }
                    }
                    Stage::Running { job, output, started, cancelling } => {
                        if let Some(result) = job.is_done() {
                            next = Some(match result {
                                Ok(()) => Some(Stage::Done { output: output.clone(), missing: job.missing_files() }),
                                // A cancelled export goes back to the choices, to try again or close.
                                Err(_) if *cancelling => Some(Stage::Choosing),
                                Err(e) => Some(Stage::Failed(e)),
                            });
                        } else {
                            progress(ui, editor, job, output, *started, cancelling);
                            ctx.request_repaint_after(PROGRESS_REDRAW);
                        }
                    }
                    Stage::Done { output, missing } => next = done(ui, output, missing),
                    Stage::Failed(message) => next = failed(ui, message),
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

/// The choices. `busy` (the Save dialog is open) shows why the buttons are off. Gives the next stage when the
/// person moves on.
fn choosing(ui: &mut egui::Ui, ctx: &egui::Context, editor: &Editor, choice: &mut Choice, busy: Option<&str>) -> Option<Option<Stage>> {
    let p = editor.project();
    let enabled = busy.is_none();
    let mut next = None;
    ui.label(RichText::new("Export video").size(18.0).strong());
    ui.label(RichText::new(format!("“{}”, {}", p.name, duration_text(p.duration().as_seconds()))).color(theme::TEXT_DIM));
    ui.add_space(6.0);

    widgets::section(ui, "Size");
    let base = ExportSettings::for_project(p);
    row(ui, SizePreset::ALL.len(), |ui, i, width| {
        let preset = SizePreset::ALL[i];
        let (w, h) = preset.size_for(base.width, base.height);
        let size = format!("{w}×{h}");
        let r = choice_button(ui, width, choice.size == preset, preset.name(), &size, &format!("{} ({size})", preset.name()), enabled);
        if r.clicked() { choice.size = preset; }
    });

    widgets::section(ui, "Frame rate");
    ui.label(format!("{}, the project's", widgets::rate_text(p.settings.frame_rate)));

    widgets::section(ui, "Quality");
    const QUALITIES: [(Quality, &str); 3] = [(Quality::High, "High"), (Quality::Medium, "Medium"), (Quality::Small, "Small file")];
    row(ui, QUALITIES.len(), |ui, i, width| {
        let (quality, name) = QUALITIES[i];
        let estimate = size_estimate(&Choice { quality, ..*choice }.settings(p), p.duration().as_seconds());
        let detail = format!("about {}", bytes_text(estimate));
        let r = choice_button(ui, width, choice.quality == quality, name, &detail, &format!("{name} quality, {detail}"), enabled);
        if r.clicked() { choice.quality = quality; }
    });

    widgets::section(ui, "Format");
    const CODECS: [(Codec, &str, &str); 2] = [(Codec::H264, "H.264", "Plays everywhere"), (Codec::Hevc, "HEVC", "Smaller files")];
    row(ui, CODECS.len(), |ui, i, width| {
        let (codec, name, detail) = CODECS[i];
        let r = choice_button(ui, width, choice.codec == codec, name, detail, &format!("{name}: {detail}"), enabled);
        if r.clicked() { choice.codec = codec; }
    });

    ui.add_space(14.0);
    ui.horizontal(|ui| {
        if let Some(why) = busy {
            ui.spinner();
            ui.label(RichText::new(why).color(theme::TEXT_DIM));
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let empty = p.is_empty();
            let go = accent_button(ui, "Export…", "Choose where to save, then export", enabled && !empty)
                .on_disabled_hover_text(if empty { "The timeline is empty" } else { "The Save window is open" });
            if go.clicked() {
                let settings = choice.settings(p);
                next = Some(Some(Stage::Saving(ask_where(ctx, &p.name), settings)));
            }
            if widgets::tool_button(ui, "", "Close", "Close without exporting", enabled).clicked() { next = Some(None); }
        });
    });
    next
}

fn start(editor: &mut Editor, settings: ExportSettings, output: PathBuf) -> Stage {
    editor.pause();
    let media = crate::store::media_folder(&editor.folder);
    let job = ExportJob::start(editor.project().clone(), media, output.clone(), settings);
    Stage::Running { job, output, started: Instant::now(), cancelling: false }
}

fn progress(ui: &mut egui::Ui, editor: &Editor, job: &ExportJob, output: &Path, started: Instant, cancelling: &mut bool) {
    let p = job.progress();
    ui.label(RichText::new(format!("Exporting “{}”", editor.project().name)).size(18.0).strong());
    ui.label(RichText::new(output.display().to_string()).color(theme::TEXT_DIM).size(12.0));
    ui.add_space(12.0);
    ui.add(egui::ProgressBar::new(p).fill(theme::ACCENT).desired_height(10.0).corner_radius(5));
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
        if widgets::tool_button(ui, "", "Cancel", "Stop the export and delete the unfinished file", !*cancelling).clicked() {
            job.cancel();
            *cancelling = true;
        }
    });
}

fn done(ui: &mut egui::Ui, output: &Path, missing: &[String]) -> Option<Option<Stage>> {
    let mut next = None;
    ui.label(RichText::new("✔  Saved").size(18.0).strong().color(Color32::from_rgb(110, 210, 130)));
    ui.label(RichText::new(output.display().to_string()).color(theme::TEXT_DIM).size(12.0));
    if !missing.is_empty() {
        ui.add_space(10.0);
        let warning = Color32::from_rgb(255, 196, 92);
        ui.label(RichText::new("These files couldn't be read, so their clips are black and silent in the video:").color(warning));
        egui::ScrollArea::vertical().max_height(120.0).show(ui, |ui| {
            for name in missing { ui.label(format!("•  {name}")); }
        });
    }
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if accent_button(ui, "Close", "Close", true).clicked() { next = Some(None); }
        if cfg!(windows) && widgets::tool_button(ui, "", "Show in folder", "Show the video in File Explorer", true).clicked() {
            show_in_folder(output);
        }
    });
    next
}

fn failed(ui: &mut egui::Ui, message: &str) -> Option<Option<Stage>> {
    let mut next = None;
    ui.label(RichText::new("The export didn't finish").size(18.0).strong().color(theme::DANGER));
    ui.add_space(4.0);
    ui.label(message);
    ui.add_space(14.0);
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        if widgets::tool_button(ui, "", "Close", "Close", true).clicked() { next = Some(None); }
        if widgets::tool_button(ui, "", "Back", "Back to the export choices", true).clicked() { next = Some(Some(Stage::Choosing)); }
    });
    next
}

// MARK: Pieces

/// `count` buttons of equal width side by side, filling the window's width.
fn row(ui: &mut egui::Ui, count: usize, mut add: impl FnMut(&mut egui::Ui, usize, f32)) {
    ui.horizontal(|ui| {
        let gap = ui.spacing().item_spacing.x;
        let width = ((ui.available_width() - gap * (count as f32 - 1.0)) / count as f32).floor();
        for i in 0..count { add(ui, i, width); }
    });
}

/// One option of a choice: its name, a dim second line under it, lit when chosen.
fn choice_button(ui: &mut egui::Ui, width: f32, selected: bool, title: &str, detail: &str, label: &str, enabled: bool) -> egui::Response {
    let mut job = LayoutJob::default();
    job.append(title, 0.0, TextFormat { font_id: FontId::proportional(14.0), color: theme::TEXT, ..Default::default() });
    let dim = if selected { Color32::from_rgb(190, 205, 235) } else { theme::TEXT_DIM };
    job.append(&format!("\n{detail}"), 0.0, TextFormat { font_id: FontId::proportional(12.0), color: dim, ..Default::default() });
    let button = egui::Button::new(job)
        .min_size(egui::vec2(width, theme::TOUCH + 6.0))
        .fill(if selected { theme::ACCENT_DIM } else { theme::RAISED })
        .stroke(if selected { egui::Stroke::new(1.0_f32, theme::ACCENT) } else { egui::Stroke::NONE });
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::RadioButton, enabled, selected, label));
    r
}

/// The button that goes ahead, in the accent colour.
pub fn accent_button(ui: &mut egui::Ui, text: &str, label: &str, enabled: bool) -> egui::Response {
    let button = egui::Button::new(RichText::new(text).size(14.0).color(Color32::WHITE))
        .fill(theme::ACCENT)
        .min_size(egui::vec2(theme::TOUCH * 2.2, theme::TOUCH));
    let r = ui.add_enabled(enabled, button);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, label));
    r
}

/// Opens Windows' Save dialog on its own thread, in the Videos folder, named after the project.
fn ask_where(ctx: &egui::Context, project_name: &str) -> Receiver<Option<PathBuf>> {
    let (tx, rx) = crossbeam_channel::bounded(1);
    let ctx = ctx.clone();
    let waker: Waker = Arc::new(move || ctx.request_repaint());
    let name = format!("{}.mp4", file_name(project_name));
    std::thread::spawn(move || {
        let mut dialog = rfd::FileDialog::new().set_title("Export video").add_filter("MP4 video", &["mp4"]).set_file_name(name);
        if let Some(videos) = dirs::video_dir() { dialog = dialog.set_directory(videos); }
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
fn with_mp4(path: PathBuf) -> PathBuf {
    let is_mp4 = path.extension().is_some_and(|e| e.eq_ignore_ascii_case("mp4"));
    if is_mp4 { path } else {
        let mut s = path.into_os_string();
        s.push(".mp4");
        PathBuf::from(s)
    }
}

/// Bytes the file will take, from the encoder's bit rates.
fn size_estimate(s: &ExportSettings, seconds: f64) -> f64 {
    (s.video_bitrate() as f64 / 8.0 + s.audio_bytes_per_second() as f64) * seconds.max(0.0)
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
    }

    #[test]
    fn file_names_windows_accepts() {
        assert_eq!(file_name("My trip"), "My trip");
        assert_eq!(file_name("A/B: c?"), "A-B- c-");
        assert_eq!(file_name("  End. "), "End");
        assert_eq!(file_name("..."), "Video");
        assert_eq!(with_mp4(PathBuf::from("a/b")), PathBuf::from("a/b.mp4"));
        assert_eq!(with_mp4(PathBuf::from("a/b.MP4")), PathBuf::from("a/b.MP4"));
        assert_eq!(with_mp4(PathBuf::from("a/b.v1")), PathBuf::from("a/b.v1.mp4"));
    }

    #[test]
    fn the_estimate_follows_quality_and_length() {
        let p = Project::new("T");
        let high = Choice { size: SizePreset::Project, quality: Quality::High, codec: Codec::H264 };
        let small = Choice { quality: Quality::Small, ..high };
        let a = size_estimate(&high.settings(&p), 60.0);
        assert!(a > size_estimate(&small.settings(&p), 60.0));
        assert_eq!(size_estimate(&high.settings(&p), 120.0), a * 2.0);
        assert_eq!(size_estimate(&high.settings(&p), 0.0), 0.0);
    }
}
