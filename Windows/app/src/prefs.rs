//! The app's preferences (Edit → Preferences), kept on this PC in `%APPDATA%\Destinova Studio\preferences.json`,
//! like Premiere's: how often a backup copy of the project is made and how many are kept, the preview's quality and
//! renderer, the render cache's folder and size, the default transition and still-image lengths, snapping, the
//! interface's size and high contrast, and whether the app looks for updates by itself. (Proxies keep their own setting in proxies.json, which the
//! Preferences window also shows.)
//!
//! `get()` gives them anywhere in the app; a missing or damaged file gives the defaults. The build's screenshots
//! and the tests always use the defaults (`use_defaults`), whatever this PC has.

use editor_core::{FrameRate, Time};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::RwLock;

/// How times are shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum TimeDisplay {
    /// Hours:minutes:seconds:frames.
    #[default]
    Timecode,
    /// The number of the frame, from 0.
    Frames,
}

/// The interface's colours (Preferences > Appearance).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum InterfaceStyle {
    /// Neutral dark greys and square corners, as in Premiere.
    #[default]
    Dark,
    /// The first look: navy panels with rounded corners.
    MidnightBlue,
}

impl InterfaceStyle {
    pub const ALL: [InterfaceStyle; 2] = [InterfaceStyle::Dark, InterfaceStyle::MidnightBlue];
    pub fn title(self) -> &'static str { match self { InterfaceStyle::Dark => "Dark", InterfaceStyle::MidnightBlue => "Midnight blue" } }
}

impl TimeDisplay {
    pub const ALL: [TimeDisplay; 2] = [TimeDisplay::Timecode, TimeDisplay::Frames];
    pub fn title(self) -> &'static str { match self { TimeDisplay::Timecode => "Timecode (00:00:03:12)", TimeDisplay::Frames => "Frames (108)" } }
}

/// True while times are shown as frame numbers; read by every clock, so it is an atomic, not the whole preferences.
static FRAMES: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn frames_display() -> bool { get(); FRAMES.load(std::sync::atomic::Ordering::Relaxed) }

/// What draws the preview.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum Renderer {
    /// The graphics card when it can, else the processor.
    #[default]
    Auto,
    /// The graphics card (the processor still takes over if the card can't start).
    GraphicsCard,
    /// Always the processor: for a card whose drivers draw wrongly.
    Processor,
}

impl Renderer {
    pub const ALL: [Renderer; 3] = [Renderer::Auto, Renderer::GraphicsCard, Renderer::Processor];
    pub fn title(self) -> &'static str {
        match self { Renderer::Auto => "Automatic", Renderer::GraphicsCard => "Graphics card", Renderer::Processor => "Processor" }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Prefs {
    /// Every so many minutes a backup copy of the open project is made (0: never).
    pub autosave_minutes: u32,
    /// How many backup copies are kept for each project; the oldest go first.
    pub autosave_keep: u32,
    /// The preview's quality when the app starts fresh or the layout is reset.
    pub preview_quality: crate::ui::layout::PreviewQuality,
    pub renderer: Renderer,
    /// The render cache's folder; None: Windows' local cache folder (`render_cache::CacheStore::default_folder`).
    pub cache_folder: Option<PathBuf>,
    /// How big the render cache may grow, in GB.
    pub cache_limit_gb: f64,
    /// Heavy (red) stretches of the timeline are rendered in the background while the app is idle.
    pub render_while_idle: bool,
    /// The language automatic captions are heard in (a Whisper language code such as "nl"); None: detect it.
    pub caption_language: Option<String>,
    /// A new transition's length, seconds (on the project's frames when used).
    pub transition_seconds: f64,
    /// The video transition Ctrl+D puts on a cut (`TransitionKind::raw`); an unknown name means a cross dissolve.
    pub default_transition: String,
    /// The audio crossfade Ctrl+Shift+D puts on a cut, seconds (on the project's frames when used).
    pub audio_crossfade_seconds: f64,
    /// A picture's or title's length when it is put on the timeline, seconds.
    pub still_seconds: f64,
    /// Clips snap to edits, markers and the playhead while dragged.
    pub snap: bool,
    /// Looks for a new build once a day by itself.
    pub check_updates: bool,
    /// The Library panel's folder of music and sound effects; None: `Documents\Destinova Studio\Library`.
    pub library_folder: Option<PathBuf>,
    /// How big the whole interface is drawn: 1 is the usual size (0.9 … 1.5).
    pub ui_scale: f64,
    /// Brighter words and lines, and edges round every control, for reading more easily.
    pub high_contrast: bool,
    /// The interface's colours and corners.
    pub interface_style: InterfaceStyle,
    /// Windows' id of the microphone voice-overs are recorded from; None: Windows' default.
    pub microphone: Option<String>,
    /// View > Timeline: the pictures on clips, the waveform style and the track size.
    /// "Play around" starts this long before the playhead and stops this long after it, seconds.
    pub pre_roll_seconds: f64,
    pub post_roll_seconds: f64,
    /// How times are written: 00:00:03:12, or the frame's number.
    pub time_display: TimeDisplay,
    /// Windows' id of the speakers or headphones the sound plays on; None: Windows' default.
    pub audio_output: Option<String>,
    /// The Project panel's list columns turned off (their words); None: the usual ones.
    /// The last New project shape: width, height, frame rate's numerator and denominator.
    pub new_project_shape: Option<[i64; 4]>,
    pub project_columns_off: Option<Vec<String>>,
    pub timeline_look: crate::ui::TimelineLook,
    /// Dragging the playhead plays short grains of the sound there (Sequence > Playback > Audio scrubbing).
    pub audio_scrubbing: bool,
    /// How J and L sound at speeds other than 1×.
    pub shuttle_sound: crate::media::scrub_sound::ShuttleSound,
}

impl Default for Prefs {
    fn default() -> Self {
        Prefs {
            autosave_minutes: 5, autosave_keep: 10, preview_quality: Default::default(), renderer: Renderer::Auto,
            cache_folder: None, cache_limit_gb: crate::render_cache::store::DEFAULT_LIMIT as f64 / 1e9, render_while_idle: true, caption_language: None, transition_seconds: 1.0, default_transition: "crossDissolve".into(), audio_crossfade_seconds: 1.0,
            still_seconds: 5.0, snap: true, check_updates: true, ui_scale: 1.0, high_contrast: false, interface_style: InterfaceStyle::Dark, microphone: None, library_folder: None, timeline_look: Default::default(), project_columns_off: None, new_project_shape: None, pre_roll_seconds: 2.0, post_roll_seconds: 2.0, time_display: TimeDisplay::Timecode, audio_output: None,
            audio_scrubbing: true, shuttle_sound: Default::default(),
        }
    }
}

impl Prefs {
    pub const AUTOSAVE_MINUTES: (u32, u32) = (0, 60);
    pub const AUTOSAVE_KEEP: (u32, u32) = (1, 50);
    pub const CACHE_GB: (f64, f64) = (1.0, 2000.0);
    pub const TRANSITION_SECONDS: (f64, f64) = (0.1, 10.0);
    pub const STILL_SECONDS: (f64, f64) = (0.5, 60.0);
    pub const UI_SCALE: (f64, f64) = (0.9, 1.5);
    pub const ROLL_SECONDS: (f64, f64) = (0.0, 30.0);

    /// Every value within its range (a hand-edited file can hold anything).
    pub fn tidied(mut self) -> Prefs {
        let fit = |v: f64, (low, high): (f64, f64), default: f64| if v.is_finite() { v.clamp(low, high) } else { default };
        let d = Prefs::default();
        self.autosave_minutes = self.autosave_minutes.clamp(Self::AUTOSAVE_MINUTES.0, Self::AUTOSAVE_MINUTES.1);
        self.autosave_keep = self.autosave_keep.clamp(Self::AUTOSAVE_KEEP.0, Self::AUTOSAVE_KEEP.1);
        self.cache_limit_gb = fit(self.cache_limit_gb, Self::CACHE_GB, d.cache_limit_gb);
        self.transition_seconds = fit(self.transition_seconds, Self::TRANSITION_SECONDS, d.transition_seconds);
        self.audio_crossfade_seconds = fit(self.audio_crossfade_seconds, Self::TRANSITION_SECONDS, d.audio_crossfade_seconds);
        if editor_core::TransitionKind::from_raw(&self.default_transition).is_none() { self.default_transition = d.default_transition.clone(); }
        self.still_seconds = fit(self.still_seconds, Self::STILL_SECONDS, d.still_seconds);
        self.ui_scale = fit(self.ui_scale, Self::UI_SCALE, d.ui_scale);
        self.pre_roll_seconds = fit(self.pre_roll_seconds, Self::ROLL_SECONDS, d.pre_roll_seconds);
        self.post_roll_seconds = fit(self.post_roll_seconds, Self::ROLL_SECONDS, d.post_roll_seconds);
        if self.audio_output.as_ref().is_some_and(|f| f.is_empty()) { self.audio_output = None; }
        if self.cache_folder.as_ref().is_some_and(|f| f.as_os_str().is_empty()) { self.cache_folder = None; }
        if self.library_folder.as_ref().is_some_and(|f| f.as_os_str().is_empty()) { self.library_folder = None; }
        self
    }

    fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("preferences.json")) }

    fn load() -> Prefs {
        Self::file().and_then(|f| std::fs::read_to_string(f).ok())
            .and_then(|t| serde_json::from_str::<Prefs>(&t).ok()).unwrap_or_default().tidied()
    }

    fn save(&self) -> Result<(), String> {
        let file = Self::file().ok_or("There's no settings folder on this PC.")?;
        if let Some(dir) = file.parent() { std::fs::create_dir_all(dir).map_err(|e| e.to_string())?; }
        let text = serde_json::to_string_pretty(self).map_err(|e| e.to_string())?;
        // Written whole and then renamed, so a crash never leaves half a file.
        let temp = file.with_extension("json.saving");
        std::fs::write(&temp, text).map_err(|e| e.to_string())?;
        std::fs::rename(&temp, &file).map_err(|e| e.to_string())
    }
}

/// None until first read: then the file's, or the defaults with `use_defaults`.
static CURRENT: RwLock<Option<Prefs>> = RwLock::new(None);

/// The preferences in use.
pub fn get() -> Prefs {
    if let Some(p) = CURRENT.read().ok().and_then(|c| c.clone()) { return p; }
    // Tests never read this PC's file.
    let loaded = if cfg!(test) { Prefs::default() } else { Prefs::load() };
    FRAMES.store(loaded.time_display == TimeDisplay::Frames, std::sync::atomic::Ordering::Relaxed);
    if let Ok(mut c) = CURRENT.write() { c.get_or_insert(loaded).clone() } else { loaded }
}

/// Uses these from now on and keeps them in the file.
pub fn set(prefs: Prefs) -> Result<(), String> {
    let prefs = prefs.tidied();
    FRAMES.store(prefs.time_display == TimeDisplay::Frames, std::sync::atomic::Ordering::Relaxed);
    if let Ok(mut c) = CURRENT.write() { *c = Some(prefs.clone()); }
    if cfg!(test) { return Ok(()); }
    prefs.save()
}

/// The defaults, whatever the file says, and nothing written (the build's screenshots).
pub fn use_defaults() {
    if let Ok(mut c) = CURRENT.write() { *c = Some(Prefs::default()); }
}

/// These for now, nothing written (the build's screenshot of the Appearance preferences).
pub fn use_for_now(prefs: Prefs) {
    if let Ok(mut c) = CURRENT.write() { *c = Some(prefs.tidied()); }
}

// MARK: What the rest of the app reads

/// A new transition's length on the project's frames, at least a frame.
pub fn transition_length(rate: FrameRate) -> Time {
    rate.snap(Time::seconds(get().transition_seconds)).max(rate.frame())
}

/// The audio crossfade's length on the project's frames, at least a frame.
pub fn audio_crossfade_length(rate: FrameRate) -> Time {
    rate.snap(Time::seconds(get().audio_crossfade_seconds)).max(rate.frame())
}

/// The video transition Ctrl+D applies.
pub fn default_transition() -> editor_core::TransitionKind {
    editor_core::TransitionKind::from_raw(&get().default_transition).unwrap_or(editor_core::TransitionKind::CrossDissolve)
}

/// A picture's or title's length when placed, on the project's frames, at least a frame.
pub fn still_length(rate: FrameRate) -> Time {
    rate.floor(Time::seconds(get().still_seconds)).max(rate.frame())
}

/// Whether the preview is drawn by the processor: DESTINOVA_RENDERER=cpu or =gpu (for testing) wins over the
/// preference. Read when the preview's renderer starts, so a change counts from the next start of the app.
pub fn renderer_is_processor() -> bool {
    match std::env::var("DESTINOVA_RENDERER").map(|v| v.to_ascii_lowercase()).as_deref() {
        Ok("cpu") => true,
        Ok("gpu") => false,
        _ => get().renderer == Renderer::Processor,
    }
}

/// The render cache's folder.
/// The Library panel's folder: the chosen one, else `Documents\Destinova Studio\Library`.
pub fn library_folder() -> PathBuf { library_folder_of(&get()) }

pub fn library_folder_of(p: &Prefs) -> PathBuf {
    p.library_folder.clone().unwrap_or_else(|| dirs::document_dir().or_else(dirs::home_dir).unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Library"))
}

pub fn cache_folder() -> PathBuf { get().cache_folder.unwrap_or_else(crate::render_cache::CacheStore::default_folder) }

/// The render cache's size limit in bytes.
pub fn cache_limit() -> u64 { (get().cache_limit_gb * 1e9) as u64 }
pub fn render_while_idle() -> bool { get().render_while_idle }

#[cfg(test)]
mod tests {
    #[test]
    fn the_new_playback_and_time_preferences_have_defaults_and_limits() {
        let p: Prefs = serde_json::from_str(r#"{"autosaveMinutes": 3}"#).unwrap();
        assert_eq!((p.pre_roll_seconds, p.post_roll_seconds, p.time_display, p.audio_output.clone()), (2.0, 2.0, TimeDisplay::Timecode, None));
        let wild: Prefs = serde_json::from_str(r#"{"preRollSeconds": 900, "postRollSeconds": -4, "timeDisplay": "frames", "audioOutput": ""}"#).unwrap();
        let wild = wild.tidied();
        assert_eq!((wild.pre_roll_seconds, wild.post_roll_seconds, wild.time_display, wild.audio_output), (30.0, 0.0, TimeDisplay::Frames, None));
    }

    use super::*;

    #[test]
    fn the_interface_size_stays_in_its_range() {
        let p: Prefs = serde_json::from_str::<Prefs>(r#"{"uiScale": 9.0, "highContrast": true}"#).unwrap().tidied();
        assert_eq!((p.ui_scale, p.high_contrast), (1.5, true));
        let old: Prefs = serde_json::from_str::<Prefs>(r#"{"snap": false}"#).unwrap().tidied();
        assert_eq!((old.ui_scale, old.high_contrast), (1.0, false), "older files get the usual look");
        let nan = Prefs { ui_scale: f64::NAN, ..Prefs::default() }.tidied();
        assert_eq!(nan.ui_scale, 1.0);
    }

    #[test]
    fn a_damaged_or_old_file_gives_sensible_values() {
        let p: Prefs = serde_json::from_str(r#"{"autosaveMinutes": 999, "stillSeconds": -3, "snap": false}"#).unwrap();
        let p = p.tidied();
        assert_eq!(p.autosave_minutes, 60);
        assert_eq!(p.still_seconds, 0.5);
        assert!(!p.snap);
        assert_eq!(p.autosave_keep, 10);
        assert!(p.check_updates);
        let back: Prefs = serde_json::from_str(&serde_json::to_string(&p).unwrap()).unwrap();
        assert_eq!(back, p);
    }

    #[test]
    fn lengths_are_on_frames() {
        let rate = FrameRate::NTSC30;
        let t = transition_length(rate);
        assert_eq!(rate.snap(t), t);
        assert!(still_length(rate) <= Time::seconds(5.0) && still_length(rate) > Time::seconds(4.9));
    }
}
