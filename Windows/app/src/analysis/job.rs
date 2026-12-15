//! Background work with progress and cancelling, shared by every analysis.

use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;

/// Why an analysis or a copy didn't finish.
#[derive(Clone, Debug, PartialEq)]
pub enum AnalysisError {
    /// Stopped by `cancel`: nothing to tell the owner.
    Cancelled,
    /// This PC can't do it (no recogniser, not Windows, …); the words say why, for the screen.
    NotAvailable(String),
    /// The clip or file has no picture to analyse.
    NoVideo,
    /// The file couldn't be read; the words say why.
    Unreadable(String),
    /// Anything else, in words for the screen.
    Failed(String),
}

impl fmt::Display for AnalysisError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AnalysisError::Cancelled => f.write_str("It was cancelled."),
            AnalysisError::NotAvailable(why) | AnalysisError::Unreadable(why) | AnalysisError::Failed(why) => f.write_str(why),
            AnalysisError::NoVideo => f.write_str("The clip has no video to analyse."),
        }
    }
}

impl std::error::Error for AnalysisError {}

pub type AnalysisResult<T> = Result<T, AnalysisError>;

/// Asks a job to stop, from any thread. Clones share the same flag.
#[derive(Clone, Debug, Default)]
pub struct Cancel(Arc<AtomicBool>);

impl Cancel {
    pub fn new() -> Cancel { Cancel::default() }
    pub fn cancel(&self) { self.0.store(true, Ordering::Relaxed) }
    pub fn is_cancelled(&self) -> bool { self.0.load(Ordering::Relaxed) }
    /// `Err(Cancelled)` once cancelled, for `?` between steps.
    pub fn check(&self) -> AnalysisResult<()> { if self.is_cancelled() { Err(AnalysisError::Cancelled) } else { Ok(()) } }
}

/// How far a job has got, 0…1, readable from any thread. It only moves forward.
#[derive(Clone, Debug, Default)]
pub struct ProgressCell(Arc<AtomicU64>);

impl ProgressCell {
    pub fn get(&self) -> f64 { f64::from_bits(self.0.load(Ordering::Relaxed)) }
    pub fn set(&self, value: f64) {
        let value = if value.is_finite() { value.clamp(0.0, 1.0) } else { return };
        // Non-negative floats order the same as their bit patterns, so the larger bits are the larger value.
        self.0.fetch_max(value.to_bits(), Ordering::Relaxed);
    }
}

/// One piece of work on a thread of its own. The screen keeps it, shows `progress()`, may `cancel()`, and picks up
/// the answer with `take_result()` once `is_finished()`.
pub struct Job<T: Send + 'static> {
    cancel: Cancel,
    progress: ProgressCell,
    handle: Option<JoinHandle<AnalysisResult<T>>>,
}

impl<T: Send + 'static> Job<T> {
    /// Runs `work(cancel, report)` on a new thread; `report(fraction)` moves the progress forward.
    pub fn spawn(name: &str, work: impl FnOnce(&Cancel, &mut dyn FnMut(f64)) -> AnalysisResult<T> + Send + 'static) -> Job<T> {
        let cancel = Cancel::new();
        let progress = ProgressCell::default();
        let (c, p) = (cancel.clone(), progress.clone());
        let handle = std::thread::Builder::new()
            .name(name.to_string())
            .spawn(move || {
                let mut report = |v: f64| p.set(v);
                let out = work(&c, &mut report);
                if out.is_ok() { p.set(1.0); }
                out
            })
            .ok();
        Job { cancel, progress, handle }
    }

    pub fn progress(&self) -> f64 { self.progress.get() }
    pub fn cancel(&self) { self.cancel.cancel() }
    pub fn is_cancelled(&self) -> bool { self.cancel.is_cancelled() }
    pub fn is_finished(&self) -> bool { self.handle.as_ref().is_none_or(|h| h.is_finished()) }

    /// The answer once finished (None while running, and after it was taken). A cancelled job answers `Cancelled`.
    pub fn take_result(&mut self) -> Option<AnalysisResult<T>> {
        if !self.is_finished() { return None; }
        let handle = self.handle.take()?;
        let out = handle.join().unwrap_or_else(|_| Err(AnalysisError::Failed("The analysis stopped unexpectedly.".into())));
        Some(if self.cancel.is_cancelled() { Err(AnalysisError::Cancelled) } else { out })
    }

    /// Waits for the answer (for tests and for work that is already off the screen's thread).
    pub fn wait(mut self) -> AnalysisResult<T> {
        let Some(handle) = self.handle.take() else { return Err(AnalysisError::Cancelled) };
        let out = handle.join().unwrap_or_else(|_| Err(AnalysisError::Failed("The analysis stopped unexpectedly.".into())));
        if self.cancel.is_cancelled() { Err(AnalysisError::Cancelled) } else { out }
    }
}

impl<T: Send + 'static> Drop for Job<T> {
    /// A job nobody waits for any more stops (its thread finishes on its own).
    fn drop(&mut self) { if self.handle.is_some() { self.cancel.cancel(); } }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jobs_report_progress_and_can_be_cancelled() {
        let job = Job::spawn("test", |_, report| {
            report(0.5);
            report(0.2); // never goes back
            Ok(7)
        });
        assert_eq!(job.wait(), Ok(7));

        let job: Job<()> = Job::spawn("test", |cancel, _| loop {
            cancel.check()?;
            std::thread::sleep(std::time::Duration::from_millis(1));
        });
        job.cancel();
        assert_eq!(job.wait(), Err(AnalysisError::Cancelled));

        let cell = ProgressCell::default();
        cell.set(0.4);
        cell.set(0.3);
        cell.set(f64::NAN);
        assert_eq!(cell.get(), 0.4);
        cell.set(3.0);
        assert_eq!(cell.get(), 1.0);
    }
}
