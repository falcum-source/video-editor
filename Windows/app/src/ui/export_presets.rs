//! The export presets you save yourself ("Save as preset…" in the Export window), kept with the other settings in
//! `%APPDATA%\Destinova Studio\export-presets.json`. The ready-made ones are in export_dialog.rs.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Mutex;

/// A saved set of export choices, in plain words and numbers so the file stays readable.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UserPreset {
    pub name: String,
    /// "project", "uhd", "hd", "sd", "vertical", "square".
    pub size: String,
    /// "high", "medium", "small".
    pub quality: String,
    /// "h264", "hevc", "av1".
    pub codec: String,
    /// "mp4", "mov".
    pub container: String,
    /// Frames a second as numerator and denominator; None: the project's.
    pub rate: Option<(i64, i64)>,
    /// A bitrate of your own, megabits a second; None: by the quality.
    pub mbps: Option<f64>,
    pub keyframe_seconds: f64,
    pub ten_bit: bool,
    pub hardware: bool,
    pub captions: bool,
    pub burn_timecode: bool,
    /// Which part of the timeline: "all", "inToOut" or "clip" (older files have none: all).
    #[serde(default = "all_part")]
    pub part: String,
}

fn all_part() -> String { "all".into() }

#[derive(Serialize, Deserialize, Default)]
struct File { presets: Vec<UserPreset> }

static STORE: Mutex<Option<Vec<UserPreset>>> = Mutex::new(None);

fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("export-presets.json")) }

fn with_store<T>(f: impl FnOnce(&mut Vec<UserPreset>) -> T) -> T {
    let mut guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(|| {
        file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| serde_json::from_str::<File>(&t).ok()).map(|f| f.presets).unwrap_or_default()
    }))
}

fn save(presets: &[UserPreset]) {
    let Some(path) = file() else { return };
    let Ok(text) = serde_json::to_string_pretty(&File { presets: presets.to_vec() }) else { return };
    if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
    let temp = path.with_extension("json.tmp");
    if std::fs::write(&temp, text).is_ok() { let _ = std::fs::rename(temp, path); }
}

pub fn list() -> Vec<UserPreset> { with_store(|s| s.clone()) }

/// Keeps a preset; one of the same name is replaced.
pub fn add(preset: UserPreset) {
    with_store(|s| {
        match s.iter().position(|p| p.name == preset.name) { Some(i) => s[i] = preset, None => s.push(preset) }
        save(s);
    });
}

pub fn remove(name: &str) { with_store(|s| { s.retain(|p| p.name != name); save(s); }); }
