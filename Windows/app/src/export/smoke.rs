//! One call that exports a project from start to end and says what came of it, for the self-test
//! (src/self_test.rs): the same export the Export window starts, waited for.

// Called by the self-test, which is built on another branch.
#![allow(dead_code)]

use super::{available_encoders, EncodeOptions, ExportJob, ExportSettings};
use editor_core::Project;
use std::path::Path;
use std::time::{Duration, Instant};

/// What a finished smoke export made.
#[derive(Clone, Debug, PartialEq)]
pub struct SmokeReport {
    /// The encoder that wrote it, with notes on what fell back ("NVIDIA H.264 Encoder MFT (graphics chip)").
    pub encoder: Option<String>,
    /// The encoders this PC lists, as `encoders::describe` writes them.
    pub encoders_found: Vec<String>,
    /// The file's size in bytes.
    pub bytes: u64,
    /// Media files that couldn't be read (their clips were exported black and silent).
    pub missing: Vec<String>,
    /// How long the export took.
    pub seconds: f64,
}

/// Exports `project` (its media files in `folder`) to `out` with the project's own settings (H.264, MP4, high
/// quality, the graphics chip's encoder when there is one), waits for it, and checks the file is there and not
/// empty. Gives up after `limit` (the export is cancelled and the half-written file deleted).
pub fn export_smoke(project: &Project, folder: &Path, out: &Path, limit: Duration) -> Result<SmokeReport, String> {
    let settings = ExportSettings::for_project(project);
    let encoders_found = available_encoders().iter().map(super::encoders::describe).collect();
    let started = Instant::now();
    let job = ExportJob::start_with(project.clone(), folder.to_path_buf(), out.to_path_buf(), settings, EncodeOptions::default());
    let result = loop {
        if let Some(r) = job.is_done() { break r; }
        if started.elapsed() > limit {
            job.cancel();
            while job.is_done().is_none() { std::thread::sleep(Duration::from_millis(10)); }
            return Err(format!("The export took longer than {} s and was stopped (at {:.0}%).", limit.as_secs(), job.progress() * 100.0));
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    result?;
    let bytes = std::fs::metadata(out).map(|m| m.len()).map_err(|e| format!("The export said it finished, but its file isn't there: {e}"))?;
    if bytes == 0 { return Err("The export made an empty file.".into()); }
    Ok(SmokeReport { encoder: job.encoder(), encoders_found, bytes, missing: job.missing_files(), seconds: started.elapsed().as_secs_f64() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(not(windows))]
    #[test]
    fn elsewhere_it_reports_why() {
        let dir = std::env::temp_dir().join(format!("smoke-test-{}", std::process::id()));
        let err = export_smoke(&Project::new("T"), &dir, &dir.join("out.mp4"), Duration::from_secs(10)).unwrap_err();
        assert!(err.contains("Windows"), "{err}");
    }
}
