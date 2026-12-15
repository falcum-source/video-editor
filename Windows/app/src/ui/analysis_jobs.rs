//! What the analysis panels (captions, proxies, stabilise, tracking, reverse) share: a slot for one background job
//! with its progress bar and Cancel button, a change made on a copy of the project and kept as one undo step, and a
//! file dialog that runs on its own thread so the window keeps drawing.

// The editor screen shows these panels once they are hooked in; until then most of this is used only by tests.
#![allow(dead_code)]

use super::{icons, theme};
use crate::analysis::job::{AnalysisError, Job};
use crate::editor::Editor;
use editor_core::{EditError, Project};
use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver};
use std::time::Duration;

/// How a job ended, as the panels show it.
#[derive(Clone, Debug, PartialEq)]
pub enum Finished<T> {
    Done(T),
    /// Stopped by Cancel: nothing to say.
    Cancelled,
    /// In plain words for the screen (a `NotAvailable` reason is passed on as it is).
    Failed(String),
}

/// One background job a panel may be running, with what it is called on screen ("Transcribing…").
pub struct JobSlot<T: Send + 'static> {
    job: Option<Job<T>>,
    label: String,
    cancelling: bool,
}

impl<T: Send + 'static> Default for JobSlot<T> {
    fn default() -> Self { JobSlot { job: None, label: String::new(), cancelling: false } }
}

impl<T: Send + 'static> JobSlot<T> {
    /// Starts watching a job (one already running is cancelled: only the latest counts).
    pub fn start(&mut self, label: impl Into<String>, job: Job<T>) {
        if let Some(old) = self.job.take() { old.cancel(); }
        self.job = Some(job);
        self.label = label.into();
        self.cancelling = false;
    }

    pub fn is_running(&self) -> bool { self.job.is_some() }
    pub fn is_cancelling(&self) -> bool { self.cancelling }
    pub fn label(&self) -> &str { &self.label }
    /// 0…1 while running.
    pub fn progress(&self) -> Option<f64> { self.job.as_ref().map(|j| j.progress()) }

    pub fn cancel(&mut self) {
        if let Some(j) = &self.job { j.cancel(); self.cancelling = true; }
    }

    /// The ending once the job has finished (once only); None while it runs or when there is none.
    pub fn poll(&mut self) -> Option<Finished<T>> {
        let job = self.job.as_mut()?;
        let result = job.take_result()?;
        self.job = None;
        self.cancelling = false;
        Some(match result {
            Ok(v) => Finished::Done(v),
            Err(AnalysisError::Cancelled) => Finished::Cancelled,
            Err(e) => Finished::Failed(e.to_string()),
        })
    }

    /// The progress bar with the job's name and a Cancel button, while it runs; asks for a repaint so the bar moves.
    /// Nothing when no job runs.
    pub fn progress_ui(&mut self, ui: &mut egui::Ui) {
        let Some(progress) = self.progress() else { return };
        ui.ctx().request_repaint_after(Duration::from_millis(100));
        let text = if self.cancelling { "Cancelling…".to_string() } else { format!("{} {:.0}%", self.label, progress * 100.0) };
        ui.horizontal(|ui| {
            ui.set_min_height(theme::ROW);
            let width = (ui.available_width() - theme::CONTROL - 8.0).max(40.0);
            let bar = ui.add(egui::ProgressBar::new(progress as f32).desired_width(width).desired_height(theme::CONTROL - 6.0)
                .text(egui::RichText::new(text.clone()).size(theme::SMALL_SIZE)));
            bar.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ProgressIndicator, true, text.clone()));
            let can = !self.cancelling;
            let r = ui.add_enabled(can, egui::Button::new(egui::RichText::new(icons::CLOSE).size(theme::ICON_SIZE)).frame_when_inactive(false)
                .min_size(egui::vec2(theme::CONTROL, theme::CONTROL)));
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, can, "Cancel"));
            if r.on_hover_text("Cancel").clicked() { self.cancel(); }
        });
    }
}

impl Editor {
    /// A change worked out on a copy of the project, kept as one undo step named `name` when it works; when it
    /// doesn't, nothing changes and its reason is shown. For the analysis edits, whose errors aren't `EditError`s.
    pub fn apply_change<T>(&mut self, name: &str, change: impl FnOnce(&mut Project) -> Result<T, String>) -> Option<T> {
        let mut next = self.project().clone();
        match change(&mut next) {
            Ok(v) => {
                if &next != self.project() { self.edit(name, |p| { *p = next; Ok::<_, EditError>(()) }); }
                Some(v)
            }
            Err(why) => { self.show_message(why); None }
        }
    }
}

/// A file dialog's answer, asked on a thread of its own.
pub struct FileAsk<K: Send + 'static> {
    waiting: Option<Receiver<(K, Option<PathBuf>)>>,
}

impl<K: Send + 'static> Default for FileAsk<K> {
    fn default() -> Self { FileAsk { waiting: None } }
}

impl<K: Send + 'static> FileAsk<K> {
    pub fn is_open(&self) -> bool { self.waiting.is_some() }

    /// Shows a dialog (`dialog` builds and shows it); `kind` comes back with the answer.
    pub fn ask(&mut self, ctx: &egui::Context, kind: K, dialog: impl FnOnce() -> Option<PathBuf> + Send + 'static) {
        if self.waiting.is_some() { return; }
        let (tx, rx) = channel();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let _ = tx.send((kind, dialog()));
            ctx.request_repaint();
        });
        self.waiting = Some(rx);
    }

    /// The answer once given (None while the dialog is open). A cancelled dialog gives its kind with no file.
    pub fn answer(&mut self) -> Option<(K, Option<PathBuf>)> {
        let got = self.waiting.as_ref()?.try_recv().ok()?;
        self.waiting = None;
        Some(got)
    }
}

/// A greyed hint line, in small print.
pub fn hint(ui: &mut egui::Ui, text: &str) {
    ui.label(egui::RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wait<T: Send + 'static>(slot: &mut JobSlot<T>) -> Finished<T> {
        for _ in 0..2000 {
            if let Some(end) = slot.poll() { return end; }
            std::thread::sleep(Duration::from_millis(1));
        }
        panic!("the job never finished");
    }

    #[test]
    fn a_finished_job_is_given_once_and_the_slot_empties() {
        let mut slot = JobSlot::default();
        assert!(slot.poll().is_none() && slot.progress().is_none());
        slot.start("Counting", Job::spawn("t", |_, report| { report(0.5); Ok(3) }));
        assert!(slot.is_running());
        assert_eq!(slot.label(), "Counting");
        assert_eq!(wait(&mut slot), Finished::Done(3));
        assert!(!slot.is_running());
        assert!(slot.poll().is_none());
    }

    #[test]
    fn progress_shows_while_running_and_cancel_ends_quietly() {
        let mut slot: JobSlot<()> = JobSlot::default();
        slot.start("Waiting", Job::spawn("t", |cancel, report| {
            report(0.25);
            loop { cancel.check()?; std::thread::sleep(Duration::from_millis(1)); }
        }));
        for _ in 0..1000 { if slot.progress() == Some(0.25) { break; } std::thread::sleep(Duration::from_millis(1)); }
        assert_eq!(slot.progress(), Some(0.25));
        assert!(slot.poll().is_none());
        slot.cancel();
        assert!(slot.is_cancelling());
        assert_eq!(wait(&mut slot), Finished::Cancelled);
        assert!(!slot.is_cancelling());
    }

    #[test]
    fn not_available_is_passed_on_in_plain_words() {
        let mut slot: JobSlot<()> = JobSlot::default();
        slot.start("Listening", Job::spawn("t", |_, _| Err(AnalysisError::NotAvailable("Automatic captions need Windows' speech recogniser.".into()))));
        assert_eq!(wait(&mut slot), Finished::Failed("Automatic captions need Windows' speech recogniser.".into()));
    }

    #[test]
    fn a_new_job_replaces_and_cancels_the_old_one() {
        let mut slot: JobSlot<u8> = JobSlot::default();
        slot.start("Old", Job::spawn("t", |cancel, _| loop { cancel.check()?; std::thread::sleep(Duration::from_millis(1)); }));
        slot.start("New", Job::spawn("t", |_, _| Ok(9)));
        assert_eq!(slot.label(), "New");
        assert_eq!(wait(&mut slot), Finished::Done(9));
    }
}
