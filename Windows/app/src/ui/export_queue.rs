//! The export queue window: exports added with "Add to queue" in the Export window run one after another in the
//! background, whatever else is being done in the app. Each shows its progress; waiting ones can be moved up and
//! down or removed, the running one cancelled, a failed or cancelled one tried again, a finished one shown in its
//! folder. The export itself is the usual export driver (`crate::export`), unchanged.

use super::export_dialog::{duration_text, show_in_folder, start_job, Queued};
use super::{icons, theme, widgets};
use crate::export::ExportJob;
use egui::{Color32, RichText};
use std::path::PathBuf;
use std::time::Instant;

enum State {
    Waiting,
    Running { job: ExportJob, started: Instant, cancelling: bool },
    Done { missing: usize },
    Failed(String),
    Cancelled,
}

struct Item {
    id: u64,
    /// The project's name when it was queued.
    name: String,
    queued: Queued,
    output: PathBuf,
    state: State,
}

#[derive(Default)]
pub struct ExportQueue {
    items: Vec<Item>,
    next_id: u64,
    pub open: bool,
}

/// What a click on a row asks for.
enum Ask { Up(u64), Down(u64), Remove(u64), Cancel(u64), Retry(u64) }

impl ExportQueue {
    /// Puts exports at the end of the queue; they start by themselves, one at a time.
    pub(super) fn add(&mut self, queued: Vec<Queued>) {
        for q in queued {
            self.next_id += 1;
            let output = q.output.clone();
            self.items.push(Item { id: self.next_id, name: q.project.name.clone(), queued: q, output, state: State::Waiting });
        }
    }

    /// For the build's screenshot (DESTINOVA_DEMO_SCENE "export-queue"): finished, failed and stopped rows. Nothing waits,
    /// because a waiting row would start a real export.
    pub(super) fn set_up_demo(&mut self, p: &editor_core::Project) {
        use super::export_dialog::Spec;
        let spec = Spec::Video(crate::export::ExportSettings::for_project(p), Default::default());
        for (file, state) in [("Wedding highlights - YouTube 1080p.mp4", State::Done { missing: 0 }),
                              ("Wedding highlights - Instagram 9:16.mp4", State::Failed("The disk is full".into())),
                              ("Wedding highlights - 4K master.mov", State::Cancelled)] {
            self.next_id += 1;
            let output = PathBuf::from(r"C:\Users\Demo\Videos").join(file);
            let queued = Queued { project: p.clone(), media: PathBuf::new(), spec, output: output.clone() };
            self.items.push(Item { id: self.next_id, name: p.name.clone(), queued, output, state });
        }
        self.open = true;
    }

    /// "Exporting 2 of 3, 45%" for the status bar while something runs.
    pub fn status(&self) -> Option<String> {
        let total = self.items.iter().filter(|i| !matches!(i.state, State::Cancelled)).count();
        let (n, running) = self.items.iter().filter(|i| !matches!(i.state, State::Cancelled)).enumerate()
            .find_map(|(n, i)| match &i.state { State::Running { job, .. } => Some((n + 1, job.progress())), _ => None })?;
        Some(format!("Exporting {n} of {total}, {:.0}%", running * 100.0))
    }

    /// Every frame: the running export is checked, the next one started.
    pub fn tick(&mut self, ctx: &egui::Context) {
        for item in self.items.iter_mut() {
            let State::Running { job, cancelling, .. } = &item.state else { continue };
            if let Some(result) = job.is_done() {
                item.state = match result {
                    Ok(()) => State::Done { missing: job.missing_files().len() },
                    Err(_) if *cancelling => State::Cancelled,
                    Err(e) => State::Failed(e),
                };
            } else {
                ctx.request_repaint_after(std::time::Duration::from_millis(250));
            }
        }
        if !self.items.iter().any(|i| matches!(i.state, State::Running { .. })) {
            if let Some(item) = self.items.iter_mut().find(|i| matches!(i.state, State::Waiting)) {
                let (job, _) = start_job(item.queued.clone());
                item.state = State::Running { job, started: Instant::now(), cancelling: false };
                ctx.request_repaint();
            }
        }
    }

    fn apply(&mut self, ask: Ask) {
        match ask {
            Ask::Up(id) | Ask::Down(id) => {
                let Some(i) = self.items.iter().position(|x| x.id == id) else { return };
                let j = if matches!(ask, Ask::Up(_)) { i.saturating_sub(1) } else { (i + 1).min(self.items.len() - 1) };
                self.items.swap(i, j);
            }
            Ask::Remove(id) => self.items.retain(|x| x.id != id || matches!(x.state, State::Running { .. })),
            Ask::Cancel(id) => {
                if let Some(Item { state: State::Running { job, cancelling, .. }, .. }) = self.items.iter_mut().find(|x| x.id == id) {
                    job.cancel();
                    *cancelling = true;
                }
            }
            Ask::Retry(id) => {
                if let Some(item) = self.items.iter_mut().find(|x| x.id == id) {
                    if matches!(item.state, State::Failed(_) | State::Cancelled) { item.state = State::Waiting; }
                }
            }
        }
    }

    pub fn ui(&mut self, ctx: &egui::Context) {
        if !self.open { return; }
        let (mut open, mut close) = (true, false);
        let mut asks: Vec<Ask> = vec![];
        let mut clear = false;
        egui::Window::new("Export queue").open(&mut open).collapsible(false).default_width(460.0).anchor(egui::Align2::RIGHT_BOTTOM, [-12.0, -40.0]).show(ctx, |ui| {
            ui.set_min_width(480.0);
            widgets::dialog_intro(ui, "Exports run one after the other, in the background.");
            widgets::dialog_heading(ui, "Queue");
            if self.items.is_empty() {
                widgets::dialog_hint(ui, "Nothing queued. In the Export window, choose \"Add to queue\" to export later, in the background, with the others.");
            }
            let count = self.items.len();
            for (n, item) in self.items.iter().enumerate() {
                widgets::card().show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    ui.horizontal(|ui| {
                        ui.label(RichText::new(item.output.file_name().map(|f| f.to_string_lossy().into_owned()).unwrap_or_else(|| item.name.clone())).strong().color(Color32::WHITE));
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let waiting = matches!(item.state, State::Waiting);
                            let running = matches!(item.state, State::Running { .. });
                            if running {
                                if widgets::plain_button(ui, "Cancel", "Stop this export and delete the unfinished file", !matches!(&item.state, State::Running { cancelling: true, .. })).clicked() { asks.push(Ask::Cancel(item.id)); }
                            } else {
                                if widgets::icon_button(ui, icons::CLOSE, "Take it off the queue", true).clicked() { asks.push(Ask::Remove(item.id)); }
                                if widgets::icon_button(ui, icons::DOWN, "Later", n + 1 < count).clicked() { asks.push(Ask::Down(item.id)); }
                                if widgets::icon_button(ui, icons::UP, "Sooner", n > 0).clicked() { asks.push(Ask::Up(item.id)); }
                            }
                            let _ = waiting;
                            if matches!(item.state, State::Done { .. }) && cfg!(windows) && widgets::plain_button(ui, "Show in folder", "Show the file in File Explorer", true).clicked() {
                                show_in_folder(&item.output);
                            }
                            if matches!(item.state, State::Failed(_) | State::Cancelled) && widgets::plain_button(ui, "Try again", "Put it back in the queue", true).clicked() { asks.push(Ask::Retry(item.id)); }
                        });
                    });
                    ui.label(RichText::new(item.output.display().to_string()).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                    match &item.state {
                        State::Waiting => { ui.label(RichText::new("Waiting").color(theme::AMBER)); }
                        State::Running { job, started, cancelling } => {
                            let p = job.progress();
                            ui.add(egui::ProgressBar::new(p).fill(theme::ACCENT).desired_height(8.0).corner_radius(2));
                            let left = if *cancelling { "Cancelling…".to_string() } else {
                                let e = started.elapsed().as_secs_f64();
                                if e >= 2.0 && (0.01..1.0).contains(&p) { format!("{:.0}%, about {} left", p * 100.0, duration_text(e * (1.0 - p as f64) / p as f64)) } else { format!("{:.0}%", p * 100.0) }
                            };
                            ui.label(RichText::new(left).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                        }
                        State::Done { missing } => {
                            let text = if *missing == 0 { format!("{}  Saved", icons::CHECK) } else { format!("{}  Saved; {missing} file(s) couldn't be read and are black or silent", icons::ALERT) };
                            ui.label(RichText::new(text).color(if *missing == 0 { Color32::from_rgb(110, 210, 130) } else { theme::AMBER }));
                        }
                        State::Failed(why) => { ui.label(RichText::new(format!("{}  {why}", icons::ALERT)).color(theme::DANGER)); }
                        State::Cancelled => { ui.label(RichText::new("Cancelled").color(theme::TEXT_DIM)); }
                    }
                });
                ui.add_space(2.0);
            }
            let any_done = self.items.iter().any(|i| matches!(i.state, State::Done { .. } | State::Cancelled | State::Failed(_)));
            let buttons = widgets::dialog_buttons(ui, |ui| {
                if any_done && widgets::plain_button(ui, "Clear finished", "Take the finished, failed and cancelled ones off the list", true).clicked() { clear = true; }
            }, "Close", None);
            if buttons.cancel { close = true; }
        });
        if close { open = false; }
        for a in asks { self.apply(a); }
        if clear { self.items.retain(|i| matches!(i.state, State::Waiting | State::Running { .. })); }
        self.open = open;
    }
}
