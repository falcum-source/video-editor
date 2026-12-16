//! The editor, laid out like desktop editing software: the menu bar on top, the Project and Effects panel on the
//! left, the program monitor in the middle, Effect Controls on the right, the sequence (its toolbar and the
//! timeline) along the bottom and a status bar under it. Panels sit edge to edge with 1-pixel splitters that can be
//! dragged; their sizes and which of them show are remembered between runs (`layout`).
//!
//! Every command (menu item, toolbar button, key, right-click) is an `Action` carried out by `run`, and can be used
//! when `can` says so: the menus grey out what doesn't apply, the keys do nothing then.

use super::export_dialog::ExportDialog;
use super::inspector::Inspector;
use super::layout::{Layout, PreviewQuality};
use super::media_bin::MediaBin;
use super::menu::{self, Chosen, MenuState};
use super::preview::Preview;
use super::shortcuts::{self, Action};
use super::timeline::{Timeline, Tool};
use super::dock::{self, BuiltIn, Panel, Workspaces};
use super::{effects, icons, theme, widgets, Go};
use crate::editor::{Editor, Waker};
use crate::media::{waveform::Waveforms, AudioPlayer, FrameServer};
use crossbeam_channel::Receiver;
use editor_core::{EditDirection, Project, Time, TrackKind, Transition, TransitionKind};
use egui::{Margin, RichText};
use egui_dock::{DockArea, DockState, TabViewer as _};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

/// The kinds of file the import dialog offers (anything can still be dropped on the window).
const MEDIA_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "mts", "m2ts", "webm", "3gp", "mp3", "m4a", "aac", "wav", "wma",
    "flac", "aiff", "aif", "jpg", "jpeg", "png", "heic", "heif", "bmp", "gif", "tif", "tiff", "webp",
];

/// K held with J or L: a quarter of normal speed.
const SLOW: f64 = 0.25;

/// The Window menu's command for each panel (Shift+1 and its neighbours).
/// The actions that open a dialog, for the accessibility audit (nothing here may start a file dialog of Windows').
#[cfg(test)]
const AUDIT_DIALOGS: [Action; 17] = [Action::Export, Action::ExportQueue, Action::ProjectSettings, Action::Preferences, Action::CommandPalette,
    Action::ArchiveProject, Action::Versions, Action::Caches, Action::Speed, Action::PipLayout, Action::RelinkMedia, Action::GettingStarted, Action::DetectBeats, Action::SplitAtScenes, Action::RemoveSilences, Action::CreateMulticam, Action::SoundReview];

/// How many steps the audit has: every panel, then every dialog.
#[cfg(test)]
pub(super) const AUDIT_STEPS: (usize, usize) = (PANEL_ACTIONS.len(), AUDIT_DIALOGS.len());

const PANEL_ACTIONS: [(Action, Panel); 16] = [
    (Action::ToggleHistoryPanel, Panel::History),
    (Action::ToggleSourcePanel, Panel::Source),
    (Action::ToggleProjectPanel, Panel::Project), (Action::ToggleEffectsPanel, Panel::Effects), (Action::ToggleMarkersPanel, Panel::Markers),
    (Action::ToggleProgramPanel, Panel::Program), (Action::ToggleTimelinePanel, Panel::Timeline),
    (Action::ToggleControlsPanel, Panel::EffectControls), (Action::ToggleColorPanel, Panel::Color),
    (Action::ToggleMixer, Panel::Mixer), (Action::ToggleScopesPanel, Panel::Scopes),
    (Action::ShowCaptions, Panel::Captions), (Action::ShowProxies, Panel::Proxies),
    (Action::ShowTranscript, Panel::Transcript), (Action::ShowTemplates, Panel::Templates), (Action::ShowLibrary, Panel::Library),
];

/// What a file dialog running on its own thread gives back.
enum Picked {
    Media(Vec<PathBuf>),
    Project(Option<PathBuf>),
}

pub struct EditorScreen {
    pub editor: Editor,
    timeline: Timeline,
    preview: Preview,
    bin: MediaBin,
    inspector: Inspector,
    voice: super::voice_over::VoiceOver,
    color: super::color::ColorPanel,
    name: String,
    /// A file dialog's answer, which runs on a thread of its own so the window keeps drawing.
    picked: Option<Receiver<Picked>>,
    export: ExportDialog,
    export_queue: super::export_queue::ExportQueue,
    project_settings: super::project_settings::ProjectSettingsWindow,
    sound_review: super::sound_review::SoundReview,
    archive: super::archive_dialog::ArchiveDialog,
    versions: super::archive_dialog::VersionsWindow,
    reframe_copy: super::reframe_copy::ReframeCopy,
    caches: super::caches_dialog::CachesDialog,
    rename_clip: super::clip_rename::RenameClip,
    /// The Voice-over key was pressed: start or stop recording (done where the waveforms are at hand).
    voice_toggle: bool,
    stills: super::stills_dialog::StillsDialog,
    exchange: super::exchange_dialog::ExchangeDialog,
    ducking: super::ducking_dialog::DuckingDialog,
    noise: super::ducking_dialog::NoiseLearner,
    remix: super::remix::RemixDialog,
    masker: super::subject_masker::SubjectMasker,
    models: super::model_download::ModelDownload,
    markers_panel: super::markers_panel::MarkersPanel,
    templates: super::templates_panel::TemplatesPanel,
    library: super::library::LibraryPanel,
    title_edit: super::title_edit::TitleMonitorEdit,
    /// The preview's quality and statistics.
    layout: Layout,
    /// The layout as last written to disk.
    saved_layout: Layout,
    /// The docked panels: every workspace and the one in use (dock.rs).
    workspaces: Workspaces,
    /// The workspaces as last written to disk.
    saved_workspaces: String,
    /// Whether the layout and workspaces are written to disk (not for the build's screenshots).
    remember: bool,
    /// The panel ` maximised to fill the window.
    maximized: Option<Panel>,
    /// Where each panel was drawn last, to find the one under the mouse for `.
    panel_rects: HashMap<Panel, egui::Rect>,
    /// Save as new workspace: the name being typed while its window is open.
    new_workspace: Option<String>,
    /// The Speed window's value (percent) while it is open.
    speed: Option<f64>,
    show_about: bool,
    /// Ctrl+C / Ctrl+X: the clip (and its linked clips) Ctrl+V puts in at the playhead.
    clipboard: super::clipboard::Clipboard,
    /// J / L shuttling at more than normal speed or backwards: how many seconds of the timeline a second (0: not
    /// shuttling; normal-speed forward play is the editor's own, with sound).
    shuttle: f64,
    /// What to ask the window for (open another project, go back to the start page…).
    go: Option<Go>,
    /// Captions, proxies, stabilising, tracking and reversing.
    analysis: super::analysis_panels::AnalysisPanels,
    /// The Source monitor (its own panel): the file opened in it, its marks and its playback.
    source: super::source_monitor::SourceMonitor,
    /// Picture in picture, Paste / Remove attributes and Replace with clip.
    clip_tools: super::clip_tools::ClipTools,
    /// File > Relink media… (relink.rs).
    relink: super::relink::RelinkDialog,
    /// The Audio Track Mixer's levels and settings.
    mixer: super::mixer::Mixer,
    /// The multicam angles in place of the program monitor (`multicam_view` when on), and Create multicam.
    angles: super::multicam::MulticamViewer,
    multicam_view: bool,
    multicam_dialog: super::multicam::MulticamDialog,
    /// The newest backup copy's time, read from the disk now and then (not every frame) for the status bar.
    backup_seen: Option<(std::time::Instant, Option<std::time::SystemTime>)>,
    /// The Timeline panel's sequence tabs (None: the main sequence), the one shown last, where each one's playhead
    /// was, and a tab being renamed.
    seq_tabs: Vec<Option<editor_core::Id>>,
    /// While the dock draws: whether the Timeline is the only tab of its part of the window (its sequence tabs
    /// then go in the dock's tab row, beside it), and where the dock drew its tab this frame.
    timeline_alone: bool,
    /// The panel worked in now (the front tab of the focused place): the only tab that shows its ×.
    closable_tab: Option<Panel>,
    /// The Program monitor's guides for the project open (monitor_guides.rs).
    monitor_guides: super::monitor_guides::GuideState,
    timeline_tab: Option<egui::Rect>,
    tab_shown: Option<editor_core::Id>,
    tab_playheads: HashMap<Option<editor_core::Id>, Time>,
    renaming_tab: Option<(editor_core::Id, String)>,
    /// How the panels' own windows have been moved (to dock one dropped back over the main window).
    window_motion: WindowMotion,
    /// The program shown full screen on a display of its own (program_output.rs).
    output: super::program_output::ProgramOutput,
    /// When K and J (or L) began to be held together, for slow motion.
    slow_since: Option<std::time::Instant>,
    /// The sound of scrubbing and shuttling: where the playhead was last frame, and when the mouse was let go.
    scrub_sound: ScrubSound,
    /// Find a command (Ctrl+Shift+P).
    palette: super::command_palette::CommandPalette,
    /// Edit → Preferences.
    preferences: super::preferences::PreferencesWindow,
    /// Rendered stretches of the timeline: the bar, the files the preview plays, the Render commands.
    render_cache: super::render_cache_ui::CacheUi,
}

impl EditorScreen {
    pub fn new(editor: Editor) -> EditorScreen {
        let name = editor.project().name.clone();
        let layout = Layout::load().unwrap_or_default();
        let workspaces = Workspaces::load().unwrap_or_default();
        let saved_workspaces = workspaces.to_json();
        EditorScreen {
            editor, timeline: Timeline::default(), preview: Preview::default(), bin: MediaBin::default(),
            inspector: Inspector::default(), voice: Default::default(), color: Default::default(), name, picked: None, export: ExportDialog::default(), export_queue: Default::default(), project_settings: Default::default(), sound_review: Default::default(), archive: Default::default(), versions: Default::default(), reframe_copy: Default::default(), caches: Default::default(), rename_clip: Default::default(), voice_toggle: false, stills: Default::default(), exchange: Default::default(), ducking: Default::default(), noise: Default::default(), remix: Default::default(), masker: Default::default(), models: Default::default(), markers_panel: Default::default(), templates: Default::default(), library: Default::default(), title_edit: Default::default(),
            layout, saved_layout: layout, workspaces, saved_workspaces, remember: true, maximized: None, panel_rects: HashMap::new(),
            new_workspace: None, speed: None, show_about: false,
            clipboard: Default::default(), shuttle: 0.0, go: None, analysis: Default::default(), source: Default::default(), clip_tools: Default::default(), relink: Default::default(),
            mixer: Default::default(), angles: Default::default(), multicam_view: false, multicam_dialog: Default::default(),
            preferences: Default::default(), palette: Default::default(), slow_since: None, scrub_sound: Default::default(), window_motion: Default::default(), output: Default::default(), seq_tabs: vec![None], timeline_alone: false, closable_tab: None, monitor_guides: Default::default(), timeline_tab: None, tab_shown: None, tab_playheads: HashMap::new(), renaming_tab: None, backup_seen: None,
            render_cache: Default::default(),
        }
    }

    pub fn close(self) -> AudioPlayer {
        if self.remember {
            if self.layout != self.saved_layout { self.layout.save(); }
            if self.workspaces.to_json() != self.saved_workspaces { self.workspaces.save(); }
        }
        self.editor.close()
    }

    /// The demo opens with a clip selected and the playhead where the title and a picture overlap.
    pub fn set_up_demo(&mut self) {
        let p = self.editor.project();
        let with_transition = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.transition_in.is_some()).map(|c| c.id);
        self.editor.selection = with_transition;
        self.editor.seek(Time::seconds(3.0));
        // The build's screenshots always show the usual layout, whatever this machine remembers, and leave what it
        // remembers alone.
        self.layout = Layout::default();
        self.saved_layout = self.layout;
        self.workspaces = Workspaces::default();
        self.remember = false;
        self.color.set_up_demo();
        // DESTINOVA_DEMO_SCENE sets up a screen for a screenshot (demo_scene.rs).
        let scene = super::demo_scene::apply(&mut self.editor);
        if scene.effects_tab { self.workspaces.focus(Panel::Effects); }
        if scene.name == "markers" { self.workspaces.focus(Panel::Markers); }
        if scene.name == "export-queue" { self.export_queue.set_up_demo(self.editor.project()); }
        if scene.name == "library" { self.workspaces.focus(Panel::Library); }
        if scene.name == "templates" { self.workspaces.focus(Panel::Templates); }
        if scene.name == "template-edit" {
            // A lower third placed and selected: its Template card in Effect Controls.
            use editor_core::templates::{GraphicTemplate, TemplateOptions};
            let mut options = TemplateOptions::defaults(GraphicTemplate::LowerThird);
            options.set_field("text", "Jane Doe");
            options.set_field("detail", "Director of photography");
            super::templates_panel::add(&mut self.editor, GraphicTemplate::LowerThird, &options, Time::seconds(1.0), false);
            self.editor.seek(Time::seconds(3.0));
        }
        if scene.name == "transcript" { self.workspaces.focus(Panel::Transcript); }
        if scene.name == "remix" { self.remix.set_up_demo(&mut self.editor); }
        if scene.name == "track-keys" {
            // The music track's fader written down under the voice and back up, shown as track keyframes.
            if let Some(track) = self.editor.project().tracks.iter().find(|t| t.kind == TrackKind::Audio && !t.clips.is_empty()).map(|t| t.id) {
                let s = Time::seconds;
                let strip = editor_core::mix::MixStrip::Track(track);
                self.editor.edit("Demo", |p| p.set_mix_automation(&[(s(9.0), 1.0), (s(10.0), 0.3), (s(13.0), 0.3), (s(14.0), 1.0)], editor_core::mix::MixAutomation::Volume, strip));
                self.timeline.track_keys = Some(editor_core::mix::MixAutomation::Volume);
            }
        }
        if let Some(marker) = scene.marker { self.timeline.open_marker(&self.editor, marker); }
        self.analysis.set_up_demo(&mut self.editor, &scene.name);
        self.focus_analysis_tab();
        if matches!(scene.name.as_str(), "pip" | "attributes" | "replace" | "relink") {
            // A video clip selected; for Paste Attributes, a changed clip copied first.
            let p = self.editor.project();
            let video = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
                .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == editor_core::MediaKind::Video)).map(|c| c.id);
            if let Some(id) = video {
                super::multi_select::select_only(&mut self.editor, id);
                match scene.name.as_str() {
                    "pip" => self.clip_tools.open_pip(),
                    "relink" => self.relink.open(),
                    "attributes" => {
                        self.editor.edit("Demo", |p| p.adjust(id, |c| { c.opacity = 0.7; c.transform.scale = 0.8; c.fade_in = Time::seconds(0.5); }));
                        self.clipboard = super::clipboard::Clipboard::of(self.editor.project(), id);
                        self.clip_tools.open_paste_attributes(self.editor.project(), &self.clipboard, &[id]);
                    }
                    _ => { let source = self.source.media(); self.clip_tools.open_replace(&self.editor, source); }
                }
            }
        }
        // The dialogs, one scene each, for Windows/design/dialogs-before and -after.
        if let Some(dialog) = scene.name.strip_prefix("dlg-") {
            let first_video = self.editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips).next().map(|c| c.id);
            if let Some(id) = first_video { super::multi_select::select_only(&mut self.editor, id); }
            match dialog {
                "preferences" => self.preferences.open(),
                d if d.starts_with("prefs-") => self.preferences.open_on(&d["prefs-".len()..]),
                "project-settings" => self.project_settings.open(self.editor.project()),
                "archive" => self.archive.open(),
                "versions" => self.versions.open(),
                "reframe-copy" => self.reframe_copy.open(),
                "caches" => self.caches.open(&self.editor),
                "rename" => self.rename_clip.start(&self.editor),
                "stills-frame" => self.stills.open_frame(),
                "stills-gif" => self.stills.open_gif(&self.editor),
                "exchange" => self.exchange.open_editors(),
                "chapters" => self.exchange.open_chapters(&self.editor),
                "ducking" => self.ducking.open(&self.editor),
                "models" => self.models.open(),
                "subtitles" => self.analysis.captions.open_subtitle_export(&self.editor),
                "speed" => self.speed = Some(100.0),
                "workspace" => self.new_workspace = Some("My workspace".into()),
                "about" => self.show_about = true,
                "multicam" => { let ids: Vec<_> = self.editor.project().tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).take(2).collect(); self.multicam_dialog.open(&ids); }
                "luts" => { self.color.open_luts_for_demo(); self.maximized = Some(Panel::Color); }
                "mixer-fx" => { self.mixer.set_up_demo(&mut self.editor); self.mixer.open_master_effects_for_demo(); self.maximized = Some(Panel::Mixer); }
                "noise" => self.noise.start(&self.editor),
                "masker" => self.masker.start(&mut self.editor),
                _ => {}
            }
        }
        if scene.name == "readouts" { self.timeline.set_up_snap_demo(&self.editor); self.shuttle = 4.0; }
        if scene.name == "tracks" { self.timeline.set_up_header_demo(&mut self.editor); }
        if scene.name == "source" {
            // The first video open in the Source monitor, its 2–6 s marked, shown at 3 s.
            let p = self.editor.project();
            if let Some(media) = p.media.iter().find(|m| m.kind == editor_core::MediaKind::Video).map(|m| m.id) {
                self.editor.edit("Demo", |p| { p.set_source_in(media, Some(Time::seconds(2.0)))?; p.set_source_out(media, Some(Time::seconds(6.0))) });
                self.open_source(media);
                let p = self.editor.project().clone();
                self.source.seek(&p, Time::seconds(3.0));
            }
        }
        self.focus_analysis_tab();
        if scene.mixer {
            self.mixer.set_up_demo(&mut self.editor);
            self.workspaces.focus(Panel::Mixer);
        }
        match scene.name.as_str() {
            "workspace-color" => self.workspaces.switch_to(BuiltIn::Color),
            "workspace-audio" => {
                self.mixer.set_up_demo(&mut self.editor);
                self.workspaces.switch_to(BuiltIn::Audio);
            }
            // A panel floating in a window of its own over the Editing workspace.
            "floating" => self.workspaces.focus(Panel::Scopes),
            "maximised" => self.maximized = Some(Panel::Timeline),
            // The Effects tab filling the window, for its previews.
            "effects-browser" => self.maximized = Some(Panel::Effects),
            "timeline-large" => self.timeline.look = super::TimelineLook { size: super::timeline::look::TrackSize::Large, pictures: super::timeline::look::ClipPictures::First,
                wave: super::timeline::look::WaveStyle::Rectified, ..Default::default() },
            "timeline-small" => self.timeline.look = super::TimelineLook { size: super::timeline::look::TrackSize::Small, pictures: super::timeline::look::ClipPictures::None, ..Default::default() },
            "captions" => self.maximized = Some(Panel::Captions),
            "sound-review" => self.sound_review.set_up_demo(&self.editor, false),
            "sound-review-sync" => self.sound_review.set_up_demo(&self.editor, true),
            // Effect Controls filling the window: the keyframes scene's clip, every card open.
            "title-styles" | "graphic-styles" | "inspector" => self.maximized = Some(Panel::EffectControls),
            "project-list" => {
                self.maximized = Some(Panel::Project);
                self.bin.set_up_demo(true);
                // Two items carry labels, so the colour chips show.
                let ids: Vec<editor_core::Id> = self.editor.project().panel_items().iter().map(|i| i.id).take(2).collect();
                for (id, l) in ids.into_iter().zip([editor_core::bins::MediaLabel::ALL[0], editor_core::bins::MediaLabel::ALL[3]]) {
                    self.editor.apply_change("Demo label", |p| p.set_label(Some(l), &[id]).map_err(|e| e.to_string()));
                }
            }
            "project-icons" => { self.maximized = Some(Panel::Project); self.bin.set_up_demo(false); }
            "command-palette" => self.palette.set_up_demo("panel"),
            // A sound file in the Source monitor: its waveform (the demo's file is missing, so it says it is reading).
            "source-sound" => {
                if let Some(m) = self.editor.project().media.iter().find(|m| m.kind == editor_core::MediaKind::Audio).map(|m| m.id) { self.open_source(m); }
            }
            "command-palette-edit" => self.palette.set_up_demo("edit"),
            // A range marker over 6–10 s and clip markers on the first video file, with the Markers panel.
            "range-markers" => {
                let video = self.editor.project().media.iter().find(|m| m.kind == editor_core::MediaKind::Video).map(|m| m.id);
                self.editor.edit("Demo", |p: &mut Project| {
                    let m = p.add_marker(Time::seconds(6.0), "Chorus", editor_core::MarkerColor::Blue);
                    p.update_marker(m.id, |x| super::marker_extras::set_duration(x, Time::seconds(4.0)));
                    if let Some(item) = video.and_then(|v| p.media.iter_mut().find(|i| i.id == v)) {
                        super::marker_extras::toggle_clip_marker(item, Time::seconds(2.0));
                        super::marker_extras::toggle_clip_marker(item, Time::seconds(7.0));
                    }
                    Ok::<_, editor_core::EditError>(())
                });
                self.workspaces.focus(Panel::Markers);
            }
            // Safe margins and guides over the program, side by side with the selected clip before its look.
            "monitor-view" => {
                self.layout.safe_margins = true;
                self.layout.guides = true;
                self.preview.compare = super::monitor_view::Compare::SideBySide;
            }
            "monitor-zoom" => self.preview.zoom = Some(1.5),
            // The program full screen on the (only) display.
            "program-output" => self.output.toggle(),
            "sequences" => {
                // A second sequence with a clip in it, on its own tab beside the main one, and open in the Source
                // monitor to edit into the main sequence.
                let mut made = None;
                self.editor.edit("Demo", |p: &mut Project| { made = Some(p.new_sequence("B-roll")?); Ok(()) });
                if let Some(id) = made {
                    self.go_to_tab(Some(id));
                    let video = self.editor.project().media.iter().find(|m| m.kind == editor_core::MediaKind::Video).map(|m| m.id);
                    if let Some(v) = video {
                        self.editor.edit("Demo", |p: &mut Project| { let t = p.tracks[0].id; p.insert(v, t, Time::ZERO, editor_core::PlaceMode::Overwrite, false).map(|_| ()) });
                    }
                    self.go_to_tab(None);
                    self.open_source(id);
                }
            }
            // High contrast at 120 %, with Preferences open on Appearance.
            "appearance" => {
                crate::prefs::use_for_now(crate::prefs::Prefs { ui_scale: 1.2, high_contrast: true, ..crate::prefs::get() });
                self.preferences.open_on_appearance();
            }
            // The Program monitor with rulers, two guides and the wrench's menu's other overlays.
            "monitor-guides" => {
                self.layout.rulers = true;
                self.layout.safe_margins = true;
                let s = self.editor.project().settings;
                let size = egui::vec2(s.width as f32, s.height as f32);
                self.monitor_guides.follow(&self.editor.folder.clone());
                self.monitor_guides.clear();
                self.monitor_guides.add_middle(size, true);
                self.monitor_guides.add_middle(size, false);
                self.maximized = Some(Panel::Program);
            }
            // Remove background: choosing the subject, with a selection shown (the rest dimmed) and one hovered.
            "cutout-select" => {
                if let Some(v) = self.editor.project().tracks.iter().find(|t| t.kind == editor_core::TrackKind::Video)
                    .and_then(|t| t.clips.iter().find(|c| self.editor.project().media_item(c.media_id).is_some_and(|m| m.kind == editor_core::MediaKind::Video)))
                    .map(|c| (c.id, c.start)) {
                    self.editor.selection = Some(v.0);
                    self.editor.seek(v.1 + editor_core::Time::seconds(0.5));
                    self.masker.cut_out(&mut self.editor);
                    self.masker.set_up_demo(&mut self.editor);
                }
            }
            // The first, navy look (Preferences > Appearance > Style).
            "midnight" => crate::prefs::use_for_now(crate::prefs::Prefs { interface_style: crate::prefs::InterfaceStyle::MidnightBlue, ..crate::prefs::get() }),
            "project-settings" => {
                let p = self.editor.project().clone();
                self.project_settings.open(&p);
                // A new frame rate and size, so the window shows what each does to this project.
                self.project_settings.preview(&p, (1080, 1920), editor_core::FrameRate::FPS25);
            }
            "preferences-audio" => self.preferences.open_on_audio(),
            "history" => {
                // A few changes, the last one undone, so the History panel has done and undone steps to show.
                self.editor.add_marker();
                self.editor.add_title();
                self.editor.split_at_playhead();
                self.editor.undo();
                self.workspaces.focus(Panel::History);
            }
            // The mixer in a real window of its own.
            "panel-window" => {
                self.mixer.set_up_demo(&mut self.editor);
                self.workspaces.pop_out(Panel::Mixer);
            }
            _ => {}
        }
        self.multicam_view = scene.multicam_view;
        self.timeline.key_lines = scene.key_lines;
    }

    /// Opens the Export window (also for the build's screenshot of it).
    pub fn open_export(&mut self) { self.export.open(&mut self.editor); }

    /// `blocked`: a window of the app's own (Keyboard shortcuts, Import project) has the keys.
    pub fn ui(&mut self, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms, blocked: bool) -> Go {
        let wake = self.editor.tick();
        if let Some(w) = wake { ctx.request_repaint_after(w); }
        if self.editor.is_playing() { ctx.request_repaint(); }
        super::frame_profile::section("analysis tick", || self.analysis.tick(ctx, &mut self.editor));
        if self.analysis.essential.take_duck_request() { self.ducking.open(&self.editor); }
        self.analysis.detect.tick(ctx, &mut self.editor, waveforms);
        self.sound_review.ui(ctx, &mut self.editor, waveforms);
        self.ducking.ui(ctx, &mut self.editor, waveforms);
        self.noise.ui(ctx, &mut self.editor);
        if let Some((clip, end)) = self.timeline.remix_request.take() { self.remix.remix_to(&mut self.editor, clip, end); }
        self.remix.ui(ctx, &mut self.editor);
        self.masker.ui(ctx, &mut self.editor);
        if std::mem::take(&mut self.analysis.captions.offer_speech_model) { self.models.open_for(crate::analysis::model_download::Set::Speech); }
        self.models.ui(ctx, &mut self.editor);
        self.timeline.cut_preview = self.analysis.detect.cut_preview().iter().copied()
            .chain(if self.workspaces.in_front(Panel::Transcript) { self.analysis.transcript.cut_preview() } else { vec![] }).collect();
        super::frame_profile::section("proxy files", || self.preview.proxies = self.analysis.preview_files(&self.editor));
        super::frame_profile::section("render cache tick", || self.render_cache.tick(&self.editor, ctx));
        self.preview.cached = self.render_cache.cached_at(&self.editor, self.editor.playhead());
        super::frame_profile::section("render cache bar", || self.timeline.render_bar = self.render_cache.bar(&self.editor));
        if let Some(rx) = &self.picked {
            if let Ok(answer) = rx.try_recv() {
                self.picked = None;
                match answer {
                    Picked::Media(files) => self.editor.import(files),
                    Picked::Project(Some(file)) => {
                        let folder = if file.is_dir() { file } else { file.parent().map(PathBuf::from).unwrap_or(file) };
                        self.go = Some(Go::Open(folder));
                    }
                    Picked::Project(None) => {}
                }
            }
        }
        // While the Export window (or another window that takes the keyboard) is open, the project stays as it is.
        let busy = self.export.is_open() || self.archive.is_open() || self.versions.is_open() || self.reframe_copy.is_open() || self.caches.is_open() || self.rename_clip.is_open() || self.stills.is_open() || self.exchange.is_open() || self.ducking.is_open() || self.remix.is_open() || self.noise.is_running() || self.masker.is_working() || self.models.is_open() || self.masker.is_running() || self.speed.is_some() || self.multicam_dialog.open || self.preferences.is_open() || self.palette.is_open() || blocked;
        self.dropped_files(ctx, busy);
        self.shuttle_step(ctx);
        self.scrub_sound_step(ctx);
        // 1–9 cut between angles while the multicam view shows.
        if self.multicam_view && !busy { super::multicam::multicam_keys(ctx, &mut self.editor); }
        // The project lent, not copied: a copy every frame cost about a millisecond with a few hundred clips.
        if !busy { self.source.angle_keys(ctx, self.editor.project()); }
        let used = shortcuts::pressed(&shortcuts::current(), &ctx.input(|i| i.events.clone()), ctx.wants_keyboard_input() || busy);
        shortcuts::consume(ctx, &used);
        if self.editor.is_dragging() && ctx.input_mut(|i| i.consume_key(egui::Modifiers::NONE, egui::Key::Escape)) { self.editor.cancel_drag(); }
        for s in used {
            if self.can(s.action) { self.run(s.action, ctx); }
        }
        if self.editor.project().name != self.name && !ctx.wants_keyboard_input() {
            self.name = self.editor.project().name.clone();
        }

        let state = super::frame_profile::section("menu state", || self.menu_state());
        egui::TopBottomPanel::top("menu-bar").exact_height(theme::MENU_HEIGHT).show_separator_line(false).frame(menu::frame())
            .show(ctx, |ui| {
                // The project's name at the right first, then the menus in the room left of it.
                let chosen = ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    self.rename_field(ui);
                    ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                        if menu::home_button(ui) { return Some(Chosen::Action(Action::CloseProject)); }
                        menu::bar(ui, &state)
                    }).inner
                }).inner;
                match chosen {
                    Some(Chosen::Action(a)) => self.run(a, ctx),
                    Some(Chosen::Quality(q)) => self.layout.preview_quality = q,
                    Some(Chosen::Look(change)) => self.timeline.choose_look(change),
                    Some(Chosen::Workspace(i)) => { self.workspaces.switch(i); self.maximized = None; }
                    None => {}
                }
            });
        egui::TopBottomPanel::bottom("editor-status")
            .exact_height(theme::STATUS_HEIGHT)
            .show_separator_line(false)
            .frame(egui::Frame::new().fill(*theme::BG).inner_margin(Margin::symmetric(10, 0)))
            .show(ctx, |ui| self.status(ui));
        super::frame_profile::section("workspace (panels and their frames)", || self.workspace_area(ctx, frames, waveforms));
        if std::mem::take(&mut self.voice_toggle) { self.voice.toggle(&mut self.editor, waveforms); }
        // The program full screen on a display of its own, the same picture as the Program monitor's.
        self.output.chooser(ctx);
        let size = { let st = self.editor.project().settings; egui::vec2(st.width.max(1) as f32, st.height.max(1) as f32) };
        let preview = &self.preview;
        self.output.show(ctx, |painter, rect| preview.draw_output(painter, rect, size));
        for (mode, fit) in std::mem::take(&mut self.source.asks) { self.source_edit(mode, fit); }
        self.clip_tools.windows(ctx, &mut self.editor, &self.clipboard);
        let proxies = &self.analysis.proxies;
        self.relink.ui(ctx, &mut self.editor, |id| proxies.is_offline(id));
        self.export.ui(ctx, &mut self.editor);
        let added = self.export.take_queued();
        if !added.is_empty() {
            self.export_queue.add(added);
            self.export_queue.open = true;
            self.editor.show_message("Added to the export queue: it runs in the background.");
        }
        self.export_queue.tick(ctx);
        self.export_queue.ui(ctx);
        self.project_settings.ui(ctx, &mut self.editor);
        self.archive.ui(ctx, &mut self.editor);
        self.stills.ui(ctx, &mut self.editor);
        self.exchange.ui(ctx, &mut self.editor);
        self.versions.ui(ctx, &mut self.editor);
        if let Some(folder) = self.reframe_copy.ui(ctx, &mut self.editor) { self.go = Some(Go::Open(folder)); }
        self.rename_clip.ui(ctx, &mut self.editor);
        let wanted = self.caches.ui(ctx, &self.editor);
        if !wanted.is_empty() {
            use super::caches_dialog::{CachesDialog, Kind};
            for kind in wanted {
                match kind {
                    // These two are held by managers that keep their own lists: they delete their own files.
                    Kind::Render => { self.render_cache.delete_all(); }
                    Kind::Proxies => self.analysis.proxies.delete_all(),
                    _ => { CachesDialog::delete_files(kind, &self.editor); }
                }
            }
            self.caches.done(&self.editor);
        }
        self.versions.tick(&self.editor);
        self.multicam_dialog.ui(ctx, &mut self.editor);
        match self.preferences.ui(ctx) {
            // Snapping, lengths and the renderer are read where they are used; proxies' mode is the panel's.
            Some(super::preferences::Outcome::Applied { proxy_mode, .. }) => self.analysis.proxies.set_mode(proxy_mode),
            Some(super::preferences::Outcome::CleanCache) => {
                let message = self.render_cache.delete_all();
                self.editor.show_message(message);
            }
            Some(super::preferences::Outcome::Shortcuts) => self.go = Some(Go::ShowShortcuts),
            None => {}
        }
        let mut palette = std::mem::take(&mut self.palette);
        let chosen = palette.ui(ctx, |a| if self.can(a) { None } else { Some(super::command_palette::why_not(a)) });
        self.palette = palette;
        if let Some(a) = chosen { self.run(a, ctx); }
        self.speed_window(ctx);
        menu::about_window(ctx, &mut self.show_about);
        self.escape_closes_window(ctx);
        if ctx.input(|i| !i.raw.hovered_files.is_empty()) && !busy { self.drop_hint(ctx); }
        for a in std::mem::take(&mut self.timeline.asks) { if self.can(a) { self.run(a, ctx); } }
        if std::mem::take(&mut self.timeline.wants_controls) { self.workspaces.focus(Panel::EffectControls); }
        self.save_workspace_window(ctx);
        super::frame_profile::section("remember layout", || self.remember_layout(ctx));
        self.go.take().unwrap_or(Go::Stay)
    }

    /// Writes the layout and the workspaces when they changed and no button is held (not on every pixel of a
    /// splitter's or a tab's drag).
    fn remember_layout(&mut self, ctx: &egui::Context) {
        if !self.remember || ctx.input(|i| i.pointer.any_down()) { return; }
        if self.layout != self.saved_layout {
            self.layout.save();
            self.saved_layout = self.layout;
        }
        // Splitters move by fractions of a point: the file is compared as written, and written when it differs.
        let json = self.workspaces.to_json();
        if json != self.saved_workspaces {
            self.workspaces.save();
            self.saved_workspaces = json;
        }
    }

    /// Everything under the menu bar: the docked panels of the workspace in use (or one panel maximised).
    fn workspace_area(&mut self, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms) {
        let mut viewer_out = Requests::default();
        egui::CentralPanel::default().frame(egui::Frame::new().fill(*theme::BG)).show(ctx, |ui| {
            if let Some(panel) = self.maximized.filter(|p| self.workspaces.shows(*p)) {
                // As Premiere's `: the panel fills the window until ` is pressed again.
                let mut viewer = Viewer { s: self, ctx, frames, waveforms, out: &mut viewer_out };
                let mut tab = panel;
                let title = viewer.title(&mut tab);
                widgets::panel_frame(Margin::ZERO).inner_margin(egui::Margin { left: theme::PANEL_PAD, right: theme::PANEL_PAD, top: 0, bottom: 2 })
                    .show(ui, |ui| {
                        ui.set_min_size(ui.available_size());
                        let (_, restore) = widgets::panel_header(ui, &[("", title.text())], 0, |ui| {
                            widgets::icon_button(ui, icons::FIT, &shortcuts::tip("Restore the workspace", Action::MaximizePanel), true).clicked()
                        });
                        if restore { viewer.out.restore = true; }
                        // Below the name strip: panels paint their toolbars from the top of the room they are given.
                        let mut body = ui.new_child(egui::UiBuilder::new().max_rect(ui.available_rect_before_wrap()));
                        viewer.ui(&mut body, &mut tab);
                    });
                return;
            }
            self.maximized = None;
            // The Color panel leaves its scopes to the Scopes panel when there is one.
            self.color.scopes_elsewhere = self.workspaces.shows(Panel::Scopes);
            let mut dock = std::mem::replace(self.workspaces.live_mut(), DockState::new(vec![]));
            self.closable_tab = dock.focused_leaf().and_then(|(s, n)| dock[s][n].get_leaf().and_then(|l| l.tabs.get(l.active.0).copied()));
            self.timeline_alone = dock.find_tab(&Panel::Timeline)
                .is_some_and(|(s, n, _)| dock[s][n].get_leaf().is_some_and(|l| l.tabs.len() == 1));
            self.timeline_tab = None;
            let style = dock::style(ui.style());
            let mut viewer = Viewer { s: self, ctx, frames, waveforms, out: &mut viewer_out };
            // Panels close as Premiere's: a faint × on each tab and "Close panel" in its right-click menu (the
            // Timeline and the Program monitor stay, see is_closeable); the Window menu brings one back where it
            // belongs, and Reset layout brings them all back.
            dock.translations.tab_context_menu.close_button = "Close panel".to_string();
            super::frame_profile::section("panels (dock, all)", || DockArea::new(&mut dock).id(egui::Id::new("workspace")).style(style)
                .show_close_buttons(true).show_leaf_collapse_buttons(false).show_leaf_close_all_buttons(false)
                .show_inside(ui, &mut viewer));
            *self.workspaces.live_mut() = dock;
            // Floating windows and a maximised panel keep the sequence tabs in a row of their own.
            self.timeline_alone = false;
            self.timeline_tab = None;
            // A tab dragged out and let go against the window's edge goes into a window of its own, there.
            if !ui.input(|i| i.pointer.any_down()) {
                let origin = ctx.input(|i| i.viewport().inner_rect.map(|r| r.min)).unwrap_or(egui::Pos2::ZERO);
                if self.workspaces.float_out_at_edges(ctx, ui.max_rect(), origin) > 0 { ctx.request_repaint(); }
            }
        });
        self.panel_windows(ctx, frames, waveforms, &mut viewer_out);
        if let Some(p) = viewer_out.pop_out { self.workspaces.pop_out(p); }
        if let Some(p) = viewer_out.close { self.workspaces.hide(p); }
        for p in viewer_out.dock_back.drain(..) { self.workspaces.dock_back(p); }
        if viewer_out.restore { self.maximized = None; }
        if let Some(p) = viewer_out.maximize { self.maximized = Some(p); }
        for p in viewer_out.focus { self.workspaces.focus(p); }
        if let Some(id) = viewer_out.open_source { self.open_source(id); }
        for a in viewer_out.actions { if self.can(a) { self.run(a, ctx); } }
    }

    /// Panels in real windows of their own (egui viewports: on Windows each is a window that can go on another
    /// screen; where a system can't open more windows, egui shows them inside the main one). Closing one puts its
    /// panel back in the dock.
    fn panel_windows(&mut self, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms, out: &mut Requests) {
        let keys_blocked = self.export.is_open() || self.speed.is_some() || self.multicam_dialog.open || self.preferences.is_open() || self.palette.is_open();
        for panel in self.workspaces.windows().to_vec() {
            let id = egui::ViewportId::from_hash_of(("panel-window", panel));
            // Opens where it was last (or, the first time, near the main window's middle).
            let last = self.workspaces.window_rect(panel);
            let mut builder = egui::ViewportBuilder::default().with_title(format!("{} – Destinova Studio", panel.title()))
                .with_inner_size(last.map_or(egui::vec2(900.0, 560.0), |r| r.size())).with_min_inner_size([320.0, 200.0]);
            if let Some(r) = last { builder = builder.with_position(r.min); }
            let main = ctx.input(|i| i.viewport().inner_rect);
            let mut moved_to = None;
            let mut dock_now = false;
            ctx.show_viewport_immediate(id, builder, |vctx, class| {
                if vctx.input(|i| i.viewport().close_requested()) { out.dock_back.push(panel); }
                // Where the window is now (kept in the workspace), and whether it was moved and left over the main
                // window: dropped back, it docks again.
                if class != egui::ViewportClass::Embedded {
                    if let Some(r) = vctx.input(|i| i.viewport().outer_rect) {
                        // Opened again at its outer corner, with its inner size (not growing by the title bar).
                        let inner = vctx.input(|i| i.viewport().inner_rect).map_or(r.size(), |i| i.size());
                        moved_to = Some(egui::Rect::from_min_size(r.min, inner));
                        dock_now = self.window_motion.settled_over(panel, r, main);
                        if !dock_now { vctx.request_repaint_after(std::time::Duration::from_millis(200)); }
                    }
                }
                // The keys pressed while this window has the keyboard: the same commands as in the main window (not
                // while typing in a field, nor while a dialog of the main window has the keys).
                // Shown inside the main window (a system without more windows), its keys are the main window's.
                let typing = vctx.wants_keyboard_input() || keys_blocked || class == egui::ViewportClass::Embedded;
                let used = shortcuts::pressed(&shortcuts::current(), &vctx.input(|i| i.events.clone()), typing);
                shortcuts::consume(vctx, &used);
                out.actions.extend(used.iter().map(|b| b.action).filter(|a| *a != Action::MaximizePanel));
                egui::CentralPanel::default().frame(widgets::panel_frame(Margin::ZERO)
                    .inner_margin(egui::Margin { left: theme::PANEL_PAD, right: theme::PANEL_PAD, top: 4, bottom: 2 }))
                    .show(vctx, |ui| {
                        let mut viewer = Viewer { s: self, ctx: vctx, frames, waveforms, out };
                        let mut tab = panel;
                        viewer.ui(ui, &mut tab);
                    });
            });
            if let Some(r) = moved_to { if self.workspaces.window_rect(panel) != Some(r) { self.workspaces.set_window_rect(panel, r); } }
            if dock_now { out.dock_back.push(panel); self.window_motion.forget(panel); }
        }
    }

    /// ` (as in Premiere): maximises the panel under the mouse (else the one in use), or puts it back.
    fn toggle_maximized(&mut self, ctx: &egui::Context) {
        if self.maximized.take().is_some() { return; }
        let pointer = ctx.input(|i| i.pointer.latest_pos());
        let under = pointer.and_then(|p| self.panel_rects.iter().find(|(_, r)| r.contains(p)).map(|(panel, _)| *panel));
        self.maximized = under.or_else(|| self.workspaces.live_mut().find_active_focused().map(|(_, p)| *p));
    }

    /// Window → Workspaces → Save as new workspace: asks for its name.
    fn save_workspace_window(&mut self, ctx: &egui::Context) {
        let Some(mut name) = self.new_workspace.take() else { return };
        let (mut save, mut close) = (false, false);
        let modal = egui::Modal::new(egui::Id::new("save-workspace")).frame(super::widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(440.0);
            super::widgets::dialog_title(ui, "New workspace", true);
            widgets::dialog_heading(ui, "Workspace");
            widgets::dialog_row(ui, "Name", |ui| {
                let field = ui.add(egui::TextEdit::singleline(&mut name).hint_text("Name").desired_width(f32::INFINITY));
                field.widget_info(|| egui::WidgetInfo::text_edit(true, name.clone(), "", "Workspace name"));
                if !field.has_focus() && !field.lost_focus() { field.request_focus(); }
                if field.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) { save = true; }
            });
            widgets::dialog_hint(ui, "Keeps this arrangement of panels under this name.");
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Save", !name.trim().is_empty())));
            if buttons.primary { save = true; }
            if buttons.cancel { close = true; }
        });
        if save && self.workspaces.save_as(&name) {
            let said = format!("Saved the workspace “{}”.", self.workspaces.name());
            self.editor.show_message(said);
            close = true;
        }
        if !(close || modal.should_close()) { self.new_workspace = Some(name); }
    }

    /// The project's name in the menu bar, right of the menus; click to rename it.
    fn rename_field(&mut self, ui: &mut egui::Ui) {
        ui.scope(|ui| {
            // As wide as the name (while typing too), within reason.
            let font = egui::FontId::proportional(theme::TEXT_SIZE);
            let text_width = ui.painter().layout_no_wrap(self.name.clone(), font.clone(), *theme::TEXT).size().x;
            let width = (text_width + 12.0).clamp(80.0, 300.0);
            let name = ui.add(egui::TextEdit::singleline(&mut self.name).frame(false).desired_width(width)
                .font(font).text_color(*theme::TEXT_DIM).margin(egui::vec2(2.0, 1.0)).hint_text("Project name"));
            name.widget_info(|| egui::WidgetInfo::text_edit(true, self.name.clone(), "", "Project name"));
            let name = name.on_hover_text("The project's name: click to rename it");
            if name.lost_focus() {
                self.editor.rename_project(&self.name);
                self.name = self.editor.project().name.clone();
            }
            ui.label(RichText::new(icons::FILM).size(theme::ICON_SIZE).color(theme::ACCENT));
        });
    }

    /// Keeps the picture on the preview as the project's thumbnail for the start page.
    pub fn save_thumbnail(&self) {
        let Some(frame) = self.preview.shown_frame() else { return };
        if !frame.rgba.is_empty() { super::recent::save_thumbnail(&self.editor.folder, frame.width, frame.height, &frame.rgba); }
    }

    /// The program monitor: the picture, and under it the transport with the monitor's View and settings menus.
    fn program_panel(&mut self, ui: &mut egui::Ui, frames: &FrameServer, waveforms: &Waveforms) {
        let pad = theme::PANEL_PAD;
        self.preview.quality = self.layout.preview_quality;
        self.preview.show_stats = self.layout.playback_stats;
        self.preview.safe_margins = self.layout.safe_margins;
        self.preview.guides = self.layout.guides;
        self.preview.transparency_grid = self.layout.transparency_grid;
        self.preview.safe_site = self.layout.safe_site;
        // The monitor reaches the panel's sides.
        let mut rect = ui.available_rect_before_wrap();
        rect.min.x -= pad as f32;
        rect.max.x += pad as f32;
        if self.multicam_view {
            // As Premiere's multi-camera monitor: the angles on the left, the program (with its transport) on
            // the right.
            let split = rect.left() + rect.width() / 2.0;
            let (left, right) = (egui::Rect::from_min_max(rect.min, egui::pos2(split - 1.0, rect.max.y)),
                egui::Rect::from_min_max(egui::pos2(split, rect.min.y), rect.max));
            let mut angles = ui.new_child(egui::UiBuilder::new().max_rect(left));
            super::multicam::multicam_viewer(&mut angles, &mut self.angles, &mut self.editor, frames, waveforms);
            let mut program = ui.new_child(egui::UiBuilder::new().max_rect(right));
            let frame = self.preview.ui(&mut program, &mut self.editor, frames);
            self.analysis.preview_overlay(&mut program, &self.editor, frame);
            self.title_edit.overlay(&mut program, &mut self.editor, frame);
            self.monitor_overlays(&mut program, frame);
            self.masker.overlay(&mut program, frame, &mut self.editor);
            shuttle_badge(&program, frame, self.shuttle);
            proxy_tag(&program, frame, &self.editor, &self.preview.proxies);
        } else {
            let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
            let frame = self.preview.ui(&mut child, &mut self.editor, frames);
            self.analysis.preview_overlay(&mut child, &self.editor, frame);
            self.title_edit.overlay(&mut child, &mut self.editor, frame);
            self.monitor_overlays(&mut child, frame);
            self.masker.overlay(&mut child, frame, &mut self.editor);
            shuttle_badge(&child, frame, self.shuttle);
            proxy_tag(&child, frame, &self.editor, &self.preview.proxies);
        }
        ui.advance_cursor_after_rect(rect);
        if let Some(slot) = self.preview.settings_slot.take() { self.monitor_menus(ui, slot); }
    }

    /// Over the Program monitor's picture (at `frame`): the selected clip's handles (when shown), then the rulers and
    /// guides, which take the pointer first where they are.
    fn monitor_overlays(&mut self, ui: &mut egui::Ui, frame: egui::Rect) {
        let full = ui.max_rect();
        let screen = egui::Rect::from_min_max(full.min, egui::pos2(full.max.x, full.max.y - super::preview::TRANSPORT_HEIGHT));
        let settings = self.editor.project().settings;
        let size = egui::vec2(settings.width.max(1) as f32, settings.height.max(1) as f32);
        self.monitor_guides.follow(&self.editor.folder);
        let l = self.layout;
        let snap = if l.snap_to_guides && l.show_guides { self.monitor_guides.snap_lines(frame, size) } else { vec![] };
        ui.data_mut(|d| d.insert_temp(egui::Id::new(super::program_handles::SNAP_GUIDES), snap));
        if !self.masker.is_running() && l.show_handles { super::program_handles::overlay(ui, &mut self.editor, frame); }
        super::monitor_guides::overlay(ui, screen, frame, size, &mut self.monitor_guides, l.rulers, l.show_guides, l.lock_guides);
    }

    /// The Program monitor's two menus, at the right end of its transport bar, as Premiere's: the zoom (Fit, 25 to
    /// 400 %) and the wrench, with the playback quality, what shows over the picture (safe margins, a site's zones,
    /// rulers, guides, the transparency grid, the clip's handles), the comparison and the monitor's other settings.
    fn monitor_menus(&mut self, ui: &mut egui::Ui, slot: egui::Rect) {
        let size = { let s = self.editor.project().settings; egui::vec2(s.width.max(1) as f32, s.height.max(1) as f32) };
        let l = &mut self.layout;
        let multicam = &mut self.multicam_view;
        let proxies = &mut self.analysis.proxies;
        let preview = &mut self.preview;
        let guides = &mut self.monitor_guides;
        let mut row = ui.new_child(egui::UiBuilder::new().max_rect(slot).layout(egui::Layout::left_to_right(egui::Align::Center)));
        row.spacing_mut().item_spacing.x = 2.0;
        let ui = &mut row;
        // The zoom, by its figure.
        let figure = preview.zoom.map_or("Fit".to_string(), |z| format!("{:.0}%", z * 100.0));
        let zoom = egui::Button::new(RichText::new(&figure).font(theme::timecode(theme::SMALL_SIZE)).color(*theme::TEXT_DIM)).frame_when_inactive(false)
            .min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
        let (r, _) = egui::containers::menu::MenuButton::from_button(zoom).ui(ui, |ui| {
            ui.set_min_width(140.0);
            if widgets::menu_check(ui, "Fit", "", preview.zoom.is_none()) { preview.zoom = None; }
            for z in super::monitor_view::ZOOMS {
                if widgets::menu_check(ui, &format!("{:.0}%", z * 100.0), "", preview.zoom == Some(z)) { preview.zoom = Some(z); }
            }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, format!("Zoom: {figure}")));
        r.on_hover_text(format!("Zoom: {figure}. The wheel over the picture zooms too; the middle button pans"));
        // The wrench.
        let (quality_text, quality_why) = preview.quality_status(l.preview_quality);
        let wrench = egui::Button::new(RichText::new(icons::WRENCH).size(theme::ICON_SIZE)).frame_when_inactive(false)
            .min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
        let (r, _) = egui::containers::menu::MenuButton::from_button(wrench).ui(ui, |ui| {
            ui.set_min_width(250.0);
            widgets::submenu(ui, "Playback quality", |ui| {
                ui.set_min_width(160.0);
                for q in PreviewQuality::ALL { if widgets::menu_check(ui, q.title(), "", l.preview_quality == q) { l.preview_quality = q; } }
            });
            widgets::submenu(ui, "Compare the selected clip", |ui| {
                ui.set_min_width(200.0);
                for c in super::monitor_view::Compare::ALL { if widgets::menu_check(ui, c.title(), "", preview.compare == c) { preview.compare = c; } }
                ui.separator();
                for b in super::monitor_view::Before::ALL { if widgets::menu_check(ui, b.title(), "", preview.before_shows == b) { preview.before_shows = b; } }
            });
            ui.separator();
            if widgets::menu_check(ui, "Safe margins", "", l.safe_margins) { l.safe_margins = !l.safe_margins; }
            widgets::submenu(ui, "Social safe zones", |ui| {
                ui.set_min_width(180.0);
                if widgets::menu_check(ui, "None", "", l.safe_site.is_none()) { l.safe_site = None; }
                for p in editor_core::platform_presets::SocialPlatform::ALL.into_iter().filter(|p| p.is_vertical()) {
                    if widgets::menu_check(ui, p.title(), "", l.safe_site == Some(p)) { l.safe_site = Some(p); }
                }
            });
            if widgets::menu_check(ui, "Rule of thirds", "", l.guides) { l.guides = !l.guides; }
            ui.separator();
            if widgets::menu_check(ui, "Show rulers", "", l.rulers) { l.rulers = !l.rulers; }
            if widgets::menu_check(ui, "Show guides", "", l.show_guides) { l.show_guides = !l.show_guides; }
            widgets::submenu(ui, "Guides", |ui| {
                ui.set_min_width(220.0);
                if widgets::menu_item(ui, "Add horizontal guide", "", true) { guides.add_middle(size, true); l.show_guides = true; }
                if widgets::menu_item(ui, "Add vertical guide", "", true) { guides.add_middle(size, false); l.show_guides = true; }
                ui.separator();
                if widgets::menu_check(ui, "Lock guides", "", l.lock_guides) { l.lock_guides = !l.lock_guides; }
                if widgets::menu_check(ui, "Snap to guides", "", l.snap_to_guides) { l.snap_to_guides = !l.snap_to_guides; }
                ui.separator();
                if widgets::menu_item(ui, "Clear guides", "", guides.has_any()) { guides.clear(); }
            });
            ui.separator();
            if widgets::menu_check(ui, "Transparency grid", "", l.transparency_grid) { l.transparency_grid = !l.transparency_grid; }
            if widgets::menu_check(ui, "Show clip handles", "", l.show_handles) { l.show_handles = !l.show_handles; }
            ui.separator();
            let on = proxies.use_for_preview();
            if widgets::menu_check(ui, "Play proxies where ready", "", on) { proxies.set_use_for_preview(!on); }
            if widgets::menu_check(ui, "Multi-camera view", &shortcuts::text(Action::ToggleMulticamView), *multicam) { *multicam = !*multicam; }
            if widgets::menu_check(ui, "Playback statistics", "", l.playback_stats) { l.playback_stats = !l.playback_stats; }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Monitor settings"));
        r.on_hover_text(format!("Monitor settings: quality ({quality_text}; {quality_why}), safe zones, rulers, guides and more"));
    }

    /// The sequence panel: its toolbar (tools, edits, zoom, Export) and the timeline.
    fn sequence(&mut self, ui: &mut egui::Ui, ctx: &egui::Context, frames: &FrameServer, waveforms: &Waveforms) {
        let full = ui.max_rect();
        widgets::header_strip(ui, full.min.y);
        let row = ui.horizontal(|ui| {
            ui.set_min_height(widgets::HEADER_HEIGHT);
            // The dock's tab names the sequence; the toolbar starts with the tools.
            ui.spacing_mut().item_spacing.x = 2.0;
            let current = &mut self.timeline.tool;
            widgets::tool_group(ui, |ui| {
                for tool in Tool::ALL {
                    let label = format!("{} ({}): {}", tool.action().title(), shortcuts::text(tool.action()), tool.hint());
                    if widgets::tool_toggle(ui, tool.icon(), &label, *current == tool).clicked() { *current = tool; }
                }
            });
            ui.add_space(2.0);
            widgets::tool_divider(ui);
            let mut pressed = None;
            let tools: [(Action, &str, Option<egui::Color32>); 7] = [
                (Action::Import, icons::SQUARE_PLUS, None), (Action::AddTitle, icons::TYPE, None), (Action::Split, icons::SCISSORS, None),
                (Action::PrepareRemoveBackground, icons::SQUARE_USER, None),
                (Action::Delete, icons::TRASH, None), (Action::RippleDelete, icons::RIPPLE, None), (Action::AddMarker, icons::BOOKMARK_PLUS, None),
            ];
            for (action, icon, colour) in tools {
                let label = shortcuts::tip(action.title(), action);
                let mut r = widgets::flat_tool(ui, icon, "", &label, self.can(action), false, colour);
                // The cutout says why it can't run, as in the clip's right-click menu.
                if action == Action::PrepareRemoveBackground {
                    let why = if self.masker.is_running() { Some("A cutout is being made") }
                        else { super::subject_masker::SubjectMasker::cutout_blocked(&self.editor, self.editor.selection) };
                    if let Some(why) = why { r = r.on_disabled_hover_text(why); }
                }
                if r.clicked() { pressed = Some(action); }
            }
            let button = egui::Button::new(RichText::new(icons::LAYERS).size(theme::TEXT_SIZE)).frame_when_inactive(false).min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
            let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
                if widgets::menu_item(ui, "Add video track", &shortcuts::text(Action::AddVideoTrack), true) { pressed = Some(Action::AddVideoTrack); }
                if widgets::menu_item(ui, "Add audio track", &shortcuts::text(Action::AddAudioTrack), true) { pressed = Some(Action::AddAudioTrack); }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Add a track"));
            r.on_hover_text("Add a track");
            // Compound clips, adjustment layers, multicam and effect presets.
            let button = egui::Button::new(RichText::new(icons::GRID).size(theme::TEXT_SIZE)).frame_when_inactive(false).min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
            let (r, inner) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| super::nesting::nesting_menu(ui, &mut self.editor));
            let label = "Nest, compound clips, adjustment layers, multicam and effect presets";
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, label));
            r.on_hover_text(label);
            if inner.and_then(|i| i.inner) == Some(super::nesting::NestingCommand::CreateMulticam) { self.multicam_dialog.open(&[]); }
            self.voice.armed = self.timeline.header_state.armed(self.editor.project());
            self.voice.ui(ui, &mut self.editor, waveforms);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.add_space(2.0);
                let empty = self.editor.project().is_empty();
                let export = widgets::flat_tool(ui, icons::SHARE, "Export", &shortcuts::tip("Export the video", Action::Export), !empty, true, Some(theme::ACCENT))
                    .on_disabled_hover_text("Put something on the timeline to export it");
                if export.clicked() { pressed = Some(Action::Export); }
                widgets::tool_divider(ui);
                let on = self.timeline.key_lines;
                let label = if on { "Hide clip keyframes" } else { "Show clip keyframes: a line over each clip to edit its keyframes (right-click a clip to choose the value)" };
                if widgets::toggle(ui, icons::DIAMOND, label, on, theme::CONTROL).clicked() { self.timeline.key_lines = !on; }
                widgets::tool_divider(ui);
                // A group of its exact size (the three buttons, nothing round them), centred in the row: laid out right to
                // left otherwise it sits at the row's top and runs into the zoom figure beside it.
                let button = theme::CONTROL.max(theme::ICON_SIZE + 2.0 * ui.spacing().button_padding.x);
                let size = egui::vec2(3.0 * button + 2.0 * 2.0, theme::CONTROL);
                ui.allocate_ui_with_layout(size, egui::Layout::left_to_right(egui::Align::Center), |ui| {
                    widgets::tool_group(ui, |ui| {
                        for (action, icon) in [(Action::ZoomOut, icons::ZOOM_OUT), (Action::ZoomFit, icons::FIT), (Action::ZoomIn, icons::ZOOM_IN)] {
                            let label = shortcuts::tip(action.title(), action);
                            if widgets::icon_button(ui, icon, &label, true).clicked() { pressed = Some(action); }
                        }
                    });
                });
                ui.add_space(4.0);
                ui.label(RichText::new(format!("{:.0}%", self.timeline.zoom_percent())).font(theme::timecode(theme::SMALL_SIZE)).color(theme::TEXT_DIM))
                    .on_hover_text("How far the timeline is zoomed in: 100% shows the whole sequence");
            });
            pressed
        });
        if let Some(a) = row.inner { if self.can(a) { self.run(a, ctx); } }
        super::nesting::sequence_breadcrumb(ui, &mut self.editor);
        // The timeline reaches the panel's sides.
        let mut rect = ui.available_rect_before_wrap();
        rect.min.x = full.min.x - theme::PANEL_PAD as f32;
        rect.max.x = full.max.x + theme::PANEL_PAD as f32;
        let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
        self.timeline.follow = self.layout.follow;
        self.timeline.ui(&mut child, &mut self.editor, frames, waveforms);
        ui.advance_cursor_after_rect(rect);
    }

    fn status(&mut self, ui: &mut egui::Ui) {
        // The backup copies' folder is looked at every half minute.
        let stale = self.backup_seen.is_none_or(|(at, _)| at.elapsed() > std::time::Duration::from_secs(30));
        if stale {
            let made = crate::autosave::backups(&self.editor.folder).first().map(|b| b.made);
            self.backup_seen = Some((std::time::Instant::now(), made));
        }
        ui.horizontal_centered(|ui| {
            ui.spacing_mut().item_spacing.x = 10.0;
            if self.editor.importing() > 0 {
                ui.spinner();
                let n = self.editor.importing();
                ui.label(RichText::new(format!("Importing {n} file{}…", if n == 1 { "" } else { "s" })).size(theme::SMALL_SIZE));
            }
            if let Some(p) = self.multicam_dialog.listening_progress() {
                ui.spinner();
                ui.label(RichText::new(format!("Lining up by sound {:.0}%", p * 100.0)).size(theme::SMALL_SIZE));
            }
            if let Some(work) = self.export_queue.status() {
                ui.spinner();
                ui.label(RichText::new(work).size(theme::SMALL_SIZE));
            }
            if let Some(work) = self.analysis.busy() {
                ui.spinner();
                ui.label(RichText::new(work).size(theme::SMALL_SIZE));
            }
            if let Some(work) = self.render_cache.status() {
                ui.spinner();
                ui.label(RichText::new(work).size(theme::SMALL_SIZE));
                ui.ctx().request_repaint_after(std::time::Duration::from_millis(250));
            }
            if let Some(range) = super::hdr_prompt::suggestion(ui, &self.editor) { super::hdr_prompt::answer(&mut self.editor, range); }
            let right = |ui: &mut egui::Ui, this: &Self| {
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let s = &this.editor.project().settings;
                    let dim = |t: String| RichText::new(t).color(theme::TEXT_DIM).size(theme::SMALL_SIZE);
                    // Whether the project file has every change, and the newest backup copy (Preferences → General).
                    let backup = this.backup_seen.and_then(|(_, made)| made).map(|m| format!(" · backup {}", crate::autosave::ago(m))).unwrap_or_default();
                    let (saved, tip) = if this.editor.is_saved() { (format!("{} Saved{backup}", icons::CHECK), "Every change is in the project file") }
                        else { ("Saving…".to_string(), "Changes are written to the project file moments after they are made") };
                    ui.label(dim(saved)).on_hover_text(tip);
                    ui.separator();
                    // Which build this is, at the far right; click it to check for updates.
                    let build = crate::update::build_label(crate::update::current_build());
                    if ui.add(egui::Label::new(dim(build)).sense(egui::Sense::click())).on_hover_text("Check for updates").clicked() {
                        crate::update::open_check_window();
                    }
                    ui.separator();
                    crate::update::update_banner(ui, &mut crate::update::updater());
                    ui.label(dim(format!("Zoom {:.0}%", this.timeline.zoom_percent())));
                    ui.separator();
                    ui.label(dim(widgets::rate_text(s.frame_rate)));
                    ui.separator();
                    ui.label(dim(format!("{} × {}", s.width, s.height)));
                    ui.separator();
                    ui.label(dim(this.timeline.tool.action().title().to_string()));
                    if this.shuttle != 0.0 {
                        ui.separator();
                        ui.label(RichText::new(format!("Shuttle {}{:.0}×", if this.shuttle < 0.0 { "◀ " } else { "▶ " }, this.shuttle.abs()))
                            .color(theme::ACCENT).size(theme::SMALL_SIZE));
                    }
                });
            };
            match self.editor.message() {
                Some(m) => {
                    let text = m.text.clone();
                    ui.add(egui::Label::new(RichText::new(text).color(theme::AMBER).size(theme::SMALL_SIZE)).truncate());
                }
                None => {
                    let hint = if self.editor.project().is_empty() {
                        "Import videos, sounds and pictures (Ctrl+I), or drop them on the window."
                    } else {
                        match self.timeline.tool {
                            Tool::Select => "Space plays, J K L shuttle. Drag clips to move them (Alt+drag copies), their edges to trim. Right-click for more.",
                            t => t.hint(),
                        }
                    };
                    ui.add(egui::Label::new(RichText::new(hint).color(theme::TEXT_DIM).size(theme::SMALL_SIZE)).truncate());
                }
            }
            right(ui, self);
        });
    }

    // MARK: Commands

    /// The Source monitor is open and was clicked last: I, O, Space and the arrows are its.
    fn source_has_keys(&self) -> bool { self.source.is_open() && self.source.focused }

    /// A key meant for the Source monitor; false for the others.
    fn source_key(&mut self, a: Action) -> bool {
        use Action::*;
        let p = self.editor.project().clone();
        match a {
            MarkIn => self.source.mark_in(&mut self.editor),
            AddMarker => self.source.toggle_marker(&mut self.editor),
            MarkOut => self.source.mark_out(&mut self.editor),
            ClearInOut => self.source.clear_marks(&mut self.editor),
            PlayPause => self.source.toggle_play(&mut self.editor),
            FrameBack => self.source.step(&p, -1),
            FrameForward => self.source.step(&p, 1),
            GoToStart => self.source.go_to_end(&p, false),
            GoToEnd => self.source.go_to_end(&p, true),
            _ => return false,
        }
        true
    }

    /// The clip Match frame and Reveal work on: the selected one if it is under the playhead (or any selected one for
    /// Reveal), else the topmost picture clip there.
    fn clip_for_match(&self, anywhere: bool) -> Option<editor_core::Clip> {
        let p = self.editor.project();
        let at = self.editor.playhead();
        if let Some(c) = self.editor.selected_clip().filter(|c| anywhere || c.range().contains(at)) { return Some(c.clone()); }
        // The top targeted video track with a clip there (any targeted track when only sound ones have one).
        let tracks = self.timeline.targets.looked_at(p);
        tracks.iter().rev().filter(|t| t.kind == TrackKind::Video).find_map(|t| t.clip_at(at))
            .or_else(|| tracks.iter().filter(|t| t.kind == TrackKind::Audio).find_map(|t| t.clip_at(at))).cloned()
    }

    /// Match frame (F): the clip under the playhead's file in the Source monitor, on the frame the timeline shows.
    /// A multicam clip opens its sequence with the angle it shows.
    fn match_frame(&mut self) {
        let Some(clip) = self.clip_for_match(false) else {
            self.editor.show_message("Put the playhead on a clip (or select one) to match its frame.");
            return;
        };
        let p = self.editor.project();
        let Some(item) = p.media_item(clip.media_id) else { return };
        let multicam = p.nested_sequence(clip.media_id).is_some_and(|s| s.multicam.is_some());
        if !(matches!(item.kind, editor_core::MediaKind::Video | editor_core::MediaKind::Image | editor_core::MediaKind::Audio) || multicam) {
            self.editor.show_message("Match frame works on footage and multicam clips.");
            return;
        }
        let at = clip.source_time(self.editor.playhead().clamped(clip.start, clip.end()));
        self.source.open_at(&self.editor, clip.media_id, at);
        if multicam { self.source.angle = clip.multicam_angle.unwrap_or(0).max(0) as usize; }
        self.workspaces.focus(Panel::Source);
    }

    /// Reverse match frame: the playhead goes to where the timeline shows the moment the Source monitor is on (the
    /// nearest clip of that file that covers it).
    fn reverse_match_frame(&mut self) {
        let Some(media) = self.source.media() else { return };
        let at = self.source.time();
        let playhead = self.editor.playhead();
        let found = self.editor.project().tracks.iter().flat_map(|t| t.clips.iter()).filter(|c| c.media_id == media && c.enabled)
            .filter_map(|c| {
                let (a, b) = (c.source_time(c.start), c.source_time(c.end()));
                if at < a.min(b) || at > a.max(b) { return None; }
                let t = c.timeline_time_at_source(at).clamped(c.start, c.end());
                Some(t)
            })
            .min_by_key(|t| (t.0 - playhead.0).abs());
        match found {
            Some(t) => { self.editor.seek(t); self.workspaces.focus(Panel::Program); }
            None => self.editor.show_message("No clip on the timeline shows that moment of the file."),
        }
    }

    /// Reveal in Project panel: the selected clip's media is shown and selected in the list.
    fn reveal_in_bin(&mut self) {
        let Some(clip) = self.clip_for_match(true) else {
            self.editor.show_message("Select a clip to find it in the Project panel.");
            return;
        };
        self.bin.reveal(self.editor.project(), clip.media_id);
        self.workspaces.focus(Panel::Project);
    }

    /// Insert or Overwrite from the Source monitor onto the patched tracks; the playhead goes to the end of what was
    /// placed, as in Premiere.
    fn source_edit(&mut self, mode: editor_core::SourceEditMode, fit_to_fill: bool) {
        let Some(media) = self.source.media() else { return };
        let targets = self.timeline.targets.clone();
        let playhead = self.editor.playhead();
        let mut placed = None;
        let name = if fit_to_fill { "Fit to fill" } else { mode.title() };
        let angle = self.source.angle as i64;
        self.editor.edit(name, |p| {
            let clips = super::source_monitor::source_edit(p, media, mode, playhead, &targets, fit_to_fill)?;
            // A multicam source goes on showing the angle picked in the grid.
            if p.nested_sequence(media).is_some_and(|s| s.multicam.is_some()) {
                for c in &clips { p.adjust(c.id, |c| c.multicam_angle = Some(angle))?; }
            }
            placed = clips.first().map(|c| (c.id, c.end()));
            Ok(())
        });
        if let Some((id, end)) = placed {
            super::multi_select::select_only(&mut self.editor, id);
            self.editor.seek(end);
        }
    }

    /// Whether an action can be used now.
    fn can(&self, a: Action) -> bool {
        use Action::*;
        let p = self.editor.project();
        let clip = self.editor.selected_clip();
        let track = clip.and_then(|c| p.locate(c.id)).map(|(t, _)| &p.tracks[t]);
        let unlocked = track.is_some_and(|t| !t.locked);
        match a {
            Undo => self.editor.can_undo(),
            Redo => self.editor.can_redo(),
            Delete | RippleDelete | Duplicate | Speed | Cut => unlocked,
            Copy | Deselect => clip.is_some(),
            SelectAll => !p.is_empty(),
            Paste | PasteInsert => !self.clipboard.is_empty(),
            GetCutoutModels => crate::analysis::model_download::OFFERED,
            PrepareRemoveBackground => !self.masker.is_running() && super::subject_masker::SubjectMasker::cutout_blocked(&self.editor, self.editor.selection).is_none(),
            ReduceNoise => !self.noise.is_running() && self.editor.selection.is_some_and(|c| super::ducking_dialog::NoiseLearner::can_learn(&self.editor, c)),
            RemixMusic => !self.remix.is_running() && super::remix::RemixDialog::remixable(&self.editor).is_some(),
            AutoDuck => p.tracks.iter().filter(|t| t.kind == TrackKind::Audio && !t.clips.is_empty()).count() >= 2,
            Split | SplitAll | Export | ExportFrame | ExportGif | ExportForEditors | NextEdit | PreviousEdit => !p.is_empty(),
            OpenArchive => false,
            RippleTrimPrevious | RippleTrimNext => self.trim_target().is_some(),
            DetachAudio => unlocked && clip.is_some_and(|c| c.link_id.is_none() && p.plays_own_sound(c))
                && track.is_some_and(|t| t.kind == TrackKind::Video),
            Unlink => unlocked && clip.is_some_and(|c| c.link_id.is_some()),
            AddTransition => self.nearest_cut(TrackKind::Video).is_some(),
            AddAudioTransition => self.nearest_cut(TrackKind::Audio).is_some(),
            NextMarker | PreviousMarker => !p.markers.is_empty(),
            MarkIn | MarkOut | ClearInOut | PlayPause | FrameBack | FrameForward | GoToStart | GoToEnd if self.source_has_keys() => true,
            ClearInOut => p.in_point.is_some() || p.out_point.is_some(),
            ClearBeats => clip.and_then(|c| p.media_item(c.media_id)).is_some_and(|m| m.beat_grid().is_some()),
            GoToIn | ClearIn => p.in_point.is_some(),
            GoToOut | ClearOut => p.out_point.is_some(),
            RemoveMarker => p.markers.iter().any(|m| (m.time - self.editor.playhead()).0.abs() < p.frame().0),
            SelectClipAtPlayhead => p.tracks.iter().any(|t| t.clip_at(self.editor.playhead()).is_some()),
            InsertSource | OverwriteSource if self.timeline.trim_mode && self.timeline.trim_edit.is_some() => true,
            InsertSource | OverwriteSource => self.source.media().is_some_and(|m| p.source_range_of(m).is_some() || p.media_item(m).is_some_and(|i| !i.has_length())),
            Lift | Extract => p.marked_range().is_some(),
            NudgeBackFive | NudgeForwardFive => self.timeline.trim_edit.is_some(),
            MatchFrame => !p.is_empty(),
            ReverseMatchFrame => self.source.media().is_some(),
            RevealInBin => clip.is_some(),
            PipLayout => self.editor.selected_ids().iter().any(|id| p.locate(*id).is_some_and(|(t, _)| p.tracks[t].kind == TrackKind::Video && !p.tracks[t].locked)),
            Group => self.editor.selected_ids().len() > 1 && unlocked,
            Ungroup => self.editor.selected_ids().iter().any(|id| p.is_grouped(*id)),
            PasteAttributes => clip.is_some() && !self.clipboard.is_empty(),
            RemoveAttributes => unlocked,
            ReplaceClip => unlocked && clip.is_some_and(|c| p.media_item(c.media_id).is_some_and(|m| m.kind != editor_core::MediaKind::Title)),
            MarkClip => clip.is_some(),
            PlayPause | ShuttleForward | PlayAround | SoundReview => p.duration() > Time::ZERO,
            a if super::analysis_panels::ACTIONS.contains(&a) => self.analysis.can(a, &self.editor),
            Nest => super::nesting::can_nest(&self.editor),
            Unnest => super::nesting::can_unnest(&self.editor),
            OpenCompound => super::nesting::can_open_selection(&self.editor),
            CloseCompound => self.editor.open_sequence().is_some(),
            CreateMulticam => super::multicam::can_create_multicam(&self.editor),
            NudgeClipBack | NudgeClipForward | NudgeClipBackFive | NudgeClipForwardFive => unlocked,
            CloseGaps => !p.is_empty(),
            ClearAllMarkers => !p.markers.is_empty(),
            ToggleClipEnabled | RenameClip => unlocked && !self.editor.selected_ids().is_empty(),
            MarkSelection | ExtendEdit => !self.editor.selected_ids().is_empty(),
            NextGap => super::gaps::next_gap(p, self.editor.playhead()).is_some(),
            PreviousGap => super::gaps::previous_gap(p, self.editor.playhead()).is_some(),
            AddRangeMarker => p.marked_range().is_some(),
            MakeSubclip => self.source.media().is_some_and(|m| p.source_marks_of(m).is_some() && p.media_item(m).is_some_and(|i| matches!(i.kind, editor_core::MediaKind::Video | editor_core::MediaKind::Audio | editor_core::MediaKind::Sequence))),
            _ => true,
        }
    }

    fn menu_state(&self) -> MenuState {
        let mut s = MenuState::default();
        for a in Action::ALL { s.enabled.insert(a, self.can(a)); }
        for (a, p) in PANEL_ACTIONS { s.checked.insert(a, self.workspaces.in_front(p)); }
        s.checked.insert(Action::TogglePlaybackStats, self.layout.playback_stats);
        s.checked.insert(Action::BackgroundRender, crate::prefs::get().render_while_idle);
        s.checked.insert(Action::ToggleMulticamView, self.multicam_view);
        s.checked.insert(Action::ProgramOutput, self.output.is_showing());
        {
            use super::timeline::geometry::Follow;
            for (a, f) in [(Action::FollowPage, Follow::Page), (Action::FollowSmooth, Follow::Smooth), (Action::FollowNone, Follow::None)] {
                s.checked.insert(a, self.layout.follow == f);
            }
        }
        s.checked.insert(Action::ToggleSnap, crate::prefs::get().snap);
        s.checked.insert(Action::AudioScrubbing, crate::prefs::get().audio_scrubbing);
        s.checked.insert(Action::SnapToBeats, self.timeline.snap_beats);
        s.checked.insert(Action::RemixTrim, self.timeline.remix_trim);
        s.checked.insert(Action::MaximizePanel, self.maximized.is_some());
        s.workspaces = self.workspaces.names();
        s.workspace = self.workspaces.current;
        for tool in Tool::ALL { s.checked.insert(tool.action(), self.timeline.tool == tool); }
        if let Some(n) = self.editor.undo_name().filter(|n| !n.is_empty()) { s.labels.insert(Action::Undo, format!("Undo {n}")); }
        if let Some(n) = self.editor.redo_name().filter(|n| !n.is_empty()) { s.labels.insert(Action::Redo, format!("Redo {n}")); }
        s.quality = Some(self.layout.preview_quality);
        s.look = Some(self.timeline.look);
        s
    }

    /// Carries out an action (from a menu, a button, a key or a right-click menu).
    /// For the accessibility audit: brings a panel to the front, or opens the dialog an action opens (when it can be
    /// used). Gives false when nothing was done.
    #[cfg(test)]
    pub(super) fn audit_open(&mut self, step: usize, ctx: &egui::Context) -> bool {
        if let Some((_, panel)) = PANEL_ACTIONS.get(step) { self.workspaces.focus(*panel); return true; }
        let Some(a) = AUDIT_DIALOGS.get(step - PANEL_ACTIONS.len()).copied() else { return false };
        // A video clip is selected, so the dialogs that work on a clip can open.
        let p = self.editor.project();
        let video = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
            .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == editor_core::MediaKind::Video)).map(|c| c.id);
        if let Some(id) = video { super::multi_select::select_only(&mut self.editor, id); }
        if !self.can(a) { return true; }
        self.run(a, ctx);
        true
    }

    /// Esc closes the window on top, for the windows that have no Escape of their own (the dialogs that are modal
    /// close themselves).
    fn escape_closes_window(&mut self, ctx: &egui::Context) {
        let Some(top) = ctx.top_layer_id().filter(|l| l.order == egui::Order::Middle) else { return };
        if !ctx.input(|i| i.key_pressed(egui::Key::Escape)) { return; }
        let is = |title: &str| top.id == egui::Id::new(title);
        if is("Detect beats") || is("Split at scene cuts") || is("Remove silences") { self.analysis.detect.close_windows(); }
        else if is("lut-browser") { self.color.close_luts(); }
        else if is("Export queue") { self.export_queue.open = false; }
        else if is("About Destinova Studio") { self.show_about = false; }
        else if is("mixer effects") { self.mixer.close_effects(); }
        else if is("Create multicam") { self.multicam_dialog.open = false; }
        else if is("Sound review") { self.sound_review.close(); }
        else if is("Picture in picture") { self.clip_tools.close_pip(); }
        else if is("Relink media") { self.relink.close_unless_busy(); }
        else { return; }
        ctx.input_mut(|i| i.consume_key(egui::Modifiers::NONE, egui::Key::Escape));
    }

    fn run(&mut self, a: Action, ctx: &egui::Context) {
        use Action::*;
        if self.source_has_keys() && self.source_key(a) { return; }
        let e = &mut self.editor;
        let playhead = e.playhead();
        match a {
            NewProject => self.go = Some(Go::NewProject),
            NewSequence => self.run_new_sequence(),
            OpenProject => self.ask_for_project(ctx),
            Save => {
                let wrote = e.save_now();
                if let Some(f) = self.preview.shown_frame().filter(|f| !f.rgba.is_empty()) {
                    super::recent::save_thumbnail(&e.folder, f.width, f.height, &f.rgba);
                }
                e.show_message(if wrote { "Saved." } else { "Everything is saved: Destinova Studio saves each change as you make it." });
            }
            Import => self.ask_for_media(ctx),
            ImportProject => self.go = Some(Go::ImportProject),
            Export => self.open_export(),
            ArchiveProject => self.archive.open(),
            ExportQueue => self.export_queue.open = !self.export_queue.open,
            SoundReview => self.sound_review.open(&self.editor),
            ProjectSettings => { let p = self.editor.project().clone(); self.project_settings.open(&p); }
            PlayAround => {
                if self.source.is_playing() { let p = self.editor.project().clone(); self.source.pause(&p); }
                self.shuttle = 0.0;
                let prefs = crate::prefs::get();
                self.editor.play_around(Time::seconds(prefs.pre_roll_seconds), Time::seconds(prefs.post_roll_seconds));
            }
            ExportFrame => self.stills.open_frame(),
            ExportGif => self.stills.open_gif(&self.editor),
            ExportForEditors => self.exchange.open_editors(),
            AutoDuck => self.ducking.open(&self.editor),
            RemixMusic => self.remix.open(&mut self.editor),
            ReduceNoise => self.noise.start(&self.editor),
            // The first time, the models aren't there yet: offer the download instead of an error.
            PrepareRemoveBackground if crate::analysis::model_download::OFFERED
                && crate::analysis::subject_masks::find_models().is_none() => self.models.open(),
            PrepareRemoveBackground => self.masker.cut_out(&mut self.editor),
            GetCutoutModels => if crate::analysis::model_download::OFFERED { self.models.open() },
            ExportChapters => self.exchange.open_chapters(&self.editor),
            OpenArchive => {}
            Versions => self.versions.open(),
            ReframeSequence => self.reframe_copy.open(),
            Caches => self.caches.open(&self.editor),
            VoiceOver => self.voice_toggle = true,
            MatchFrame => self.match_frame(),
            ReverseMatchFrame => self.reverse_match_frame(),
            RevealInBin => self.reveal_in_bin(),
            TrimMode => { self.timeline.trim_mode = !self.timeline.trim_mode; if !self.timeline.trim_mode { self.timeline.trim_edit = None; } }
            // In trim mode with an edit picked, the comma and full stop nudge it instead of inserting or overwriting.
            InsertSource | OverwriteSource if self.timeline.trim_mode && self.timeline.trim_edit.is_some() => {
                if let Some(edit) = self.timeline.trim_edit { super::timeline::nudge_edit(&mut self.editor, edit, if a == InsertSource { -1 } else { 1 }); }
            }
            NudgeBackFive | NudgeForwardFive => {
                if let Some(edit) = self.timeline.trim_edit { super::timeline::nudge_edit(&mut self.editor, edit, if a == NudgeBackFive { -5 } else { 5 }); }
            }
            CloseProject => self.go = Some(Go::BackToProjects),
            Exit => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
            Undo => e.undo(),
            Cut | Copy => {
                if e.selection.is_some() {
                    self.clipboard = super::multi_select::copy(e);
                    if a == Cut { super::multi_select::delete(e, false); }
                }
            }
            Paste | PasteInsert => {
                let board = self.clipboard.clone();
                let mut pasted = vec![];
                let (name, mode) = if a == PasteInsert { ("Paste insert", editor_core::PlaceMode::Ripple) } else { ("Paste", editor_core::PlaceMode::Overwrite) };
                // Onto the targeted tracks (the track headers' name badges), as in Premiere.
                let (video, audio) = self.timeline.targets.paste_tracks(e.project());
                if e.edit(name, |p: &mut Project| board.paste_on(p, playhead, video, audio, mode).map(|ids| pasted = ids)) {
                    // As in Premiere, the playhead moves to the end of what was pasted.
                    let end = pasted.iter().filter_map(|&id| e.project().clip(id)).map(|c| c.end()).max();
                    super::multi_select::select(e, pasted);
                    if let Some(end) = end { e.seek(end); }
                }
            }
            Redo => e.redo(),
            Delete => super::multi_select::delete(e, false),
            RippleDelete => super::multi_select::delete(e, true),
            SelectAll => super::multi_select::select_all(e),
            Deselect => super::multi_select::clear(e),
            Split => e.split_at_playhead(),
            SplitAll => {
                let cut = e.project().settings.frame_rate.snap(playhead);
                e.edit("Add edit to all tracks", |p: &mut Project| { p.split_all(cut); Ok::<_, editor_core::EditError>(()) });
            }
            RippleTrimPrevious | RippleTrimNext => {
                if let Some(id) = self.trim_target() {
                    let e = &mut self.editor;
                    let start = a == RippleTrimPrevious;
                    let name = if start { "Ripple trim previous edit" } else { "Ripple trim next edit" };
                    let mut edge = None;
                    e.edit(name, |p: &mut Project| {
                        let c = if start { p.ripple_trim_start(id, playhead)? } else { p.ripple_trim_end(id, playhead)? };
                        edge = Some(if start { c.start } else { c.end() });
                        Ok(())
                    });
                    // The playhead stays on the edit, as in Premiere.
                    if let Some(t) = edge { e.seek(t); }
                }
            }
            Speed => self.speed = e.selected_clip().map(|c| c.speed * 100.0),
            DetachAudio | Unlink => e.detach_or_unlink_selection(),
            Duplicate => super::multi_select::duplicate(e),
            AddTransition | AddAudioTransition => {
                let kind = if a == AddTransition { TrackKind::Video } else { TrackKind::Audio };
                if let Some(id) = self.nearest_cut(kind) {
                    let e = &mut self.editor;
                    // Cross dissolve for pictures and a crossfade for sound, as long as Preferences say (1 s at first,
                    // as Premiere).
                    let rate = e.project().settings.frame_rate;
                    let (kind, length) = if a == AddTransition { (crate::prefs::default_transition(), crate::prefs::transition_length(rate)) }
                        else { (TransitionKind::CrossDissolve, crate::prefs::audio_crossfade_length(rate)) };
                    e.set_transition(id, Some(Transition::new(kind, length)));
                    e.selection = Some(id);
                }
            }
            AddTitle => e.add_title(),
            AddVideoTrack => e.add_track(TrackKind::Video),
            AddAudioTrack => e.add_track(TrackKind::Audio),
            AddMarker => e.add_marker(),
            AddChapterMarker => {
                // A marker of the chapter kind, named in order, at the playhead.
                let n = e.project().markers.iter().filter(|m| super::marker_extras::kind_of(m) == super::marker_extras::MarkerKind::Chapter).count() + 1;
                let at = playhead;
                e.edit("Add chapter marker", |p: &mut Project| {
                    let id = p.add_marker(at, &format!("Chapter {n}"), editor_core::MarkerColor::Green).id;
                    if let Some(m) = p.markers.iter_mut().find(|m| m.id == id) { super::marker_extras::set_kind(m, super::marker_extras::MarkerKind::Chapter); }
                    Ok::<_, editor_core::EditError>(())
                });
            }
            AddRangeMarker => {
                // A marker over the marked part, as long as it: one undo step.
                if let Some(range) = e.project().marked_range() {
                    let n = e.project().markers.len() + 1;
                    e.edit("Add range marker", |p: &mut Project| {
                        let m = p.add_marker(range.start, &format!("Marker {n}"), editor_core::MarkerColor::Blue);
                        p.update_marker(m.id, |x| super::marker_extras::set_duration(x, range.duration));
                        Ok::<_, editor_core::EditError>(())
                    });
                }
            }
            NextEdit | PreviousEdit => {
                let direction = if a == NextEdit { EditDirection::Next } else { EditDirection::Previous };
                // Cuts on the targeted tracks only (all of them when none is targeted), as in Premiere.
                if let Some(t) = self.timeline.targets.edit_point(e.project(), direction, playhead) { e.pause(); e.seek(t); }
            }
            NextMarker => e.go_to_marker(true),
            PreviousMarker => e.go_to_marker(false),
            MarkIn => { e.edit("Mark in", |p: &mut Project| { p.set_in_point(Some(playhead)); Ok::<_, editor_core::EditError>(()) }); }
            MarkOut => { e.edit("Mark out", |p: &mut Project| { p.set_out_point(Some(playhead)); Ok::<_, editor_core::EditError>(()) }); }
            GoToIn => { if let Some(t) = e.project().in_point { e.pause(); e.seek(t); } }
            GoToOut => { if let Some(t) = e.project().out_point { e.pause(); e.seek(t); } }
            ClearIn => { e.edit("Clear in", |p: &mut Project| { p.set_in_point(None); Ok::<_, editor_core::EditError>(()) }); }
            ClearOut => { e.edit("Clear out", |p: &mut Project| { p.set_out_point(None); Ok::<_, editor_core::EditError>(()) }); }
            RemoveMarker => {
                let frame = e.project().frame();
                if let Some(id) = e.project().markers.iter().find(|m| (m.time - playhead).0.abs() < frame.0).map(|m| m.id) { e.remove_marker(id); }
            }
            // The clip under the playhead on the highest track that has one (Premiere's D).
            SelectClipAtPlayhead => {
                let found = e.project().tracks.iter().rev().find_map(|t| t.clip_at(playhead)).map(|c| c.id);
                if let Some(id) = found { super::multi_select::select_only(e, id); }
            }
            RenameClip => self.rename_clip.start(&self.editor),
            ToggleClipEnabled => {
                let ids = e.selected_ids();
                let on = ids.iter().filter_map(|&id| e.project().clip(id)).any(|c| !c.enabled);
                e.edit(if on { "Enable clip" } else { "Disable clip" }, |p: &mut Project| { for id in ids { p.set_clip_enabled(id, on)?; } Ok(()) });
            }
            ClearAllMarkers => { e.edit("Clear all markers", |p: &mut Project| { p.markers.clear(); Ok::<_, editor_core::EditError>(()) }); }
            MarkSelection => {
                let ids = e.selected_ids();
                let span = ids.iter().filter_map(|&id| e.project().clip(id)).fold(None, |s: Option<(Time, Time)>, c| {
                    Some(s.map_or((c.start, c.end()), |(a, b)| (a.min(c.start), b.max(c.end()))))
                });
                if let Some((a, b)) = span {
                    e.edit("Mark selection", |p: &mut Project| { p.set_in_point(Some(a)); p.set_out_point(Some(b)); Ok::<_, editor_core::EditError>(()) });
                }
            }
            NextGap | PreviousGap => {
                let at = if a == NextGap { super::gaps::next_gap(e.project(), playhead) } else { super::gaps::previous_gap(e.project(), playhead) };
                if let Some(t) = at { e.seek(t); }
            }
            ExtendEdit => {
                // As in Premiere: the edge of each selected clip nearest the playhead moves to it, without rippling.
                let ids = e.selected_ids();
                e.edit("Extend edit to playhead", |p: &mut Project| {
                    let at = p.settings.frame_rate.snap(playhead);
                    for id in ids {
                        let Some(c) = p.clip(id).cloned() else { continue };
                        if at == c.start || at == c.end() { continue; }
                        let near_start = (at.0 - c.start.0).abs() < (at.0 - c.end().0).abs();
                        if near_start { p.trim_start(id, at)?; } else { p.trim_end(id, at, false)?; }
                    }
                    Ok(())
                });
            }
            MarkClip => { if let Some(id) = e.selection { e.edit("Mark clip", |p: &mut Project| p.mark_clip(id)); } }
            ClearInOut => {
                e.edit("Clear in and out", |p: &mut Project| { p.set_in_point(None); p.set_out_point(None); Ok::<_, editor_core::EditError>(()) });
            }
            ZoomIn => self.timeline.zoom_around_playhead(1.5, playhead),
            ZoomOut => self.timeline.zoom_around_playhead(1.0 / 1.5, playhead),
            ZoomFit => self.timeline.zoom_to_fit(e.project().duration()),
            RenderSelection => { let said = self.render_cache.render_selection(e); e.show_message(said); }
            RenderInToOut | RenderAll => {
                let said = self.render_cache.render(e, a == RenderInToOut);
                e.show_message(said);
            }
            DeleteRenderFiles => { let said = self.render_cache.delete_all(); e.show_message(said); }
            PlayPause => {
                // One sound at a time: the Source monitor stops when the Program plays.
                if self.source.is_playing() { let p = e.project().clone(); self.source.pause(&p); }
                self.shuttle = 0.0;
                e.toggle_play();
            }
            ShuttleBack | ShuttleForward | Stop => self.shuttle_key(a, ctx),
            FrameBack => e.step_frames(-1),
            FrameForward => e.step_frames(1),
            FiveFramesBack => e.step_frames(-5),
            FiveFramesForward => e.step_frames(5),
            GoToStart => { e.pause(); e.seek(Time::ZERO); }
            GoToEnd => { let end = e.project().duration(); e.pause(); e.seek(end); }
            ToolSelect => self.timeline.tool = Tool::Select,
            ToolRazor => self.timeline.tool = Tool::Razor,
            ToolRipple => self.timeline.tool = Tool::Ripple,
            ToolRoll => self.timeline.tool = Tool::Roll,
            ToolSlip => self.timeline.tool = Tool::Slip,
            ToolSlide => self.timeline.tool = Tool::Slide,
            ToggleProjectPanel | ToggleControlsPanel | ToggleMixer | ToggleEffectsPanel | ToggleProgramPanel | ToggleTimelinePanel
            | ToggleColorPanel | ToggleScopesPanel | ToggleMarkersPanel | ToggleSourcePanel | ToggleHistoryPanel | ShowCaptions | ShowProxies | ShowTranscript | ShowTemplates | ShowLibrary => {
                if let Some((_, p)) = PANEL_ACTIONS.iter().find(|(x, _)| *x == a) { self.workspaces.toggle(*p); }
                if self.maximized.is_some_and(|m| !self.workspaces.shows(m)) { self.maximized = None; }
            }
            MaximizePanel => self.toggle_maximized(ctx),
            WorkspaceEditing | WorkspaceColor | WorkspaceAudio | WorkspaceEffects => {
                let b = match a { WorkspaceColor => BuiltIn::Color, WorkspaceAudio => BuiltIn::Audio, WorkspaceEffects => BuiltIn::Effects, _ => BuiltIn::Editing };
                self.workspaces.switch_to(b);
                self.maximized = None;
            }
            SaveWorkspace => self.new_workspace = Some(String::new()),
            CommandPalette => self.palette.open(),
            TogglePlaybackStats => self.layout.playback_stats = !self.layout.playback_stats,
            Nest => { super::nesting::nest_selection(e, &[]); }
            Unnest => { super::nesting::unnest_selection(e); }
            OpenCompound => { super::nesting::open_selection(e); }
            CloseCompound => { e.close_sequence(); }
            AddAdjustmentLayer => { super::nesting::add_adjustment_layer(e); }
            CreateMulticam => self.multicam_dialog.open(&[]),
            ToggleMulticamView => self.multicam_view = !self.multicam_view,
            ProgramOutput => self.output.toggle(),
            NudgeClipBack | NudgeClipForward | NudgeClipBackFive | NudgeClipForwardFive => {
                let frames = match a { NudgeClipBack => -1, NudgeClipForward => 1, NudgeClipBackFive => -5, _ => 5 };
                let delta = Time(e.project().frame().0 * frames);
                let ids = e.selected_ids();
                e.edit("Nudge", |p: &mut Project| super::multi_select::move_group(p, &ids, delta));
            }
            CloseGaps => {
                // The selected clip's track, else every track that isn't locked.
                let p = e.project();
                let tracks: Vec<editor_core::Id> = match e.selected_clip().and_then(|c| p.locate(c.id)) {
                    Some((t, _)) => vec![p.tracks[t].id],
                    None => p.tracks.iter().filter(|t| !t.locked).map(|t| t.id).collect(),
                };
                let mut closed = 0;
                e.edit("Close gaps", |p: &mut Project| { for t in &tracks { closed += p.close_gaps(*t)?; } Ok(()) });
                if closed == 0 { e.show_message("No gap could be closed (a linked clip in the way leaves its gap)."); }
            }
            FollowPage => self.layout.follow = super::timeline::geometry::Follow::Page,
            FollowSmooth => self.layout.follow = super::timeline::geometry::Follow::Smooth,
            FollowNone => self.layout.follow = super::timeline::geometry::Follow::None,
            Preferences => self.preferences.open(),
            SnapToBeats => self.timeline.snap_beats = !self.timeline.snap_beats,
            RemixTrim => self.timeline.remix_trim = !self.timeline.remix_trim,
            ClearBeats => {
                let media = e.selected_clip().map(|c| c.media_id);
                if let Some(media) = media { e.edit("Clear beats", |p: &mut Project| p.set_beat_grid(None, media)); }
            }
            ToggleSnap => {
                let mut p = crate::prefs::get();
                p.snap = !p.snap;
                if let Err(err) = crate::prefs::set(p) { e.show_message(format!("Couldn't keep the preference: {err}")); }
            }
            AudioScrubbing => {
                let mut p = crate::prefs::get();
                p.audio_scrubbing = !p.audio_scrubbing;
                if !p.audio_scrubbing { e.quiet(); }
                if let Err(err) = crate::prefs::set(p) { e.show_message(format!("Couldn't keep the preference: {err}")); }
            }
            ResetLayout => { self.workspaces.reset(); self.maximized = None; }
            FullScreen => {
                let full = ctx.input(|i| i.viewport().fullscreen.unwrap_or(false));
                ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(!full));
            }
            Shortcuts => self.go = Some(Go::ShowShortcuts),
            GettingStarted => self.go = Some(Go::ShowWelcome),
            CheckUpdates => crate::update::open_check_window(),
            About => self.show_about = true,
            DetectBeats | SplitAtScenes | RemoveSilences | SourceShots | Facecam | FindHighlights | AutoCaptions | Stabilize | TrackObject | ReverseClip | ImportSubtitles | ExportSubtitles => {
                if self.analysis.run(a, &mut self.editor, ctx) { self.focus_analysis_tab(); }
            }
            MakeSubclip => {
                // The Source monitor's marked part as a subclip in the Project panel, in its file's bin.
                if let Some(m) = self.source.media() {
                    if let Some(range) = self.editor.project().source_range_of(m) {
                        let mut made = None;
                        self.editor.edit("Make subclip", |p: &mut Project| {
                            let bin = p.bin_of(m);
                            made = Some(p.make_subclip(m, Some(range), "", bin, None).map_err(|_| editor_core::EditError::NoSuchMedia)?);
                            Ok(())
                        });
                        if made.is_some() { self.editor.show_message("Made a subclip of the marked part: it is in the Project panel."); }
                    }
                }
            }
            InsertSource => self.source_edit(editor_core::SourceEditMode::Insert, false),
            OverwriteSource => self.source_edit(editor_core::SourceEditMode::Overwrite, false),
            PipLayout => self.clip_tools.open_pip(),
            RelinkMedia => self.relink.open(),
            BackgroundRender => {
                let mut prefs = crate::prefs::get();
                prefs.render_while_idle = !prefs.render_while_idle;
                let on = prefs.render_while_idle;
                if let Err(e) = crate::prefs::set(prefs) { self.editor.show_message(e); }
                self.editor.show_message(if on { "Render in background: on. The heavy parts render while you pause." } else { "Render in background: off." });
            }
            Group => self.editor.group_selection(),
            Ungroup => self.editor.ungroup_selection(),
            PasteAttributes => { let ids = self.editor.selected_ids(); self.clip_tools.open_paste_attributes(self.editor.project(), &self.clipboard, &ids); }
            RemoveAttributes => { let ids = self.editor.selected_ids(); self.clip_tools.open_remove_attributes(self.editor.project(), &ids); }
            ReplaceClip => { let source = self.source.media(); self.clip_tools.open_replace(&self.editor, source); }
            Lift | Extract => {
                let tracks = self.timeline.targets.targeted(self.editor.project());
                if a == Lift {
                    self.editor.edit("Lift", |p| p.lift(Some(&tracks)).map(|_| ()));
                } else if self.editor.edit("Extract", |p| p.extract(Some(&tracks)).map(|_| ())) {
                    // As Premiere: the playhead goes to where the gap closed.
                    if let Some(i) = self.editor.project().in_point { self.editor.seek(i); }
                }
            }
        }
    }

    // MARK: Sequence tabs

    /// The Timeline panel's tabs, one per sequence opened (as Premiere's): click one to show it, + for a new sequence,
    /// right-click to rename, duplicate, open in the Source monitor or close it. Each keeps its scroll, zoom and
    /// playhead. A compound clip opened inside a sequence stays on that sequence's tab (its path shows below).
    fn sequence_tabs(&mut self, ui: &mut egui::Ui) {
        let root = self.editor.root_project();
        self.seq_tabs.retain(|t| t.is_none_or(|id| root.nested_sequence(id).is_some()));
        let current = self.editor.sequence_root();
        if !self.seq_tabs.contains(&current) { self.seq_tabs.push(current); }
        if current != self.tab_shown {
            self.timeline.switch_tab(self.tab_shown, current);
            self.tab_shown = current;
        }
        let names: Vec<(Option<editor_core::Id>, String)> = self.seq_tabs.iter().map(|&t| (t, match t {
            None => "Main sequence".to_string(),
            Some(id) => root.nested_sequence(id).map(|s| s.name.clone()).unwrap_or_default(),
        })).collect();
        let mut go = None;
        let mut action: Option<(&str, editor_core::Id)> = None;
        let mut new = false;
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 0.0;
            for (tab, name) in &names {
                if let (Some(id), Some((rid, text))) = (tab, self.renaming_tab.as_mut()) {
                    if id == rid {
                        let field = ui.add(egui::TextEdit::singleline(text).desired_width(140.0));
                        if !field.has_focus() && !field.lost_focus() { field.request_focus(); }
                        if field.lost_focus() { action = Some(("rename", *id)); }
                        continue;
                    }
                }
                let on = *tab == current;
                let r = widgets::tab(ui, if tab.is_some() { icons::LAYERS } else { icons::FILM }, name, on, true);
                if r.clicked() && !on { go = Some(*tab); }
                if let Some(id) = tab {
                    r.context_menu(|ui| {
                        if widgets::menu_item(ui, "Rename", "", true) { action = Some(("start-rename", *id)); ui.close(); }
                        if widgets::menu_item(ui, "Duplicate", "", true) { action = Some(("duplicate", *id)); ui.close(); }
                        if widgets::menu_item(ui, "Open in Source monitor", "", true) { action = Some(("source", *id)); ui.close(); }
                        ui.separator();
                        if widgets::menu_item(ui, "Close tab", "", true) { action = Some(("close", *id)); ui.close(); }
                    });
                }
            }
            ui.add_space(4.0);
            if widgets::icon_button(ui, icons::PLUS, &shortcuts::tip("New sequence", Action::NewSequence), true).clicked() { new = true; }
        });
        if new { self.run_new_sequence(); }
        if let Some(t) = go { self.go_to_tab(t); }
        match action {
            Some(("start-rename", id)) => {
                let name = self.editor.root_project().nested_sequence(id).map(|s| s.name.clone()).unwrap_or_default();
                self.renaming_tab = Some((id, name));
            }
            Some(("rename", id)) => {
                if let Some((_, name)) = self.renaming_tab.take() {
                    self.editor.edit("Rename sequence", |p: &mut Project| p.rename_panel_item(id, &name).map_err(|_| editor_core::EditError::NoSuchSequence));
                }
            }
            Some(("duplicate", id)) => {
                self.go_to_tab(None);
                let mut made = None;
                if self.editor.edit("Duplicate sequence", |p: &mut Project| { made = Some(p.duplicate_sequence(id)?); Ok(()) }) {
                    if let Some(copy) = made { self.go_to_tab(Some(copy)); }
                }
            }
            Some(("source", id)) => self.open_source(id),
            Some(("close", id)) => {
                if current == Some(id) { self.go_to_tab(None); }
                self.seq_tabs.retain(|t| *t != Some(id));
            }
            _ => {}
        }
    }

    /// Shows a sequence's tab (opening the tab if it isn't), with the playhead where it was on it.
    fn go_to_tab(&mut self, tab: Option<editor_core::Id>) {
        let from = self.editor.sequence_root();
        if from == tab && self.editor.open_sequence() == tab { return; }
        self.tab_playheads.insert(from, self.editor.playhead());
        if !self.editor.show_sequence(tab) { return; }
        if !self.seq_tabs.contains(&tab) { self.seq_tabs.push(tab); }
        if let Some(&t) = self.tab_playheads.get(&tab) { self.editor.seek(t); }
        self.workspaces.focus(Panel::Timeline);
    }

    /// File → New sequence: an empty sequence on a tab of its own.
    fn run_new_sequence(&mut self) {
        // Sequences are made from the main timeline (the core's rule), so it is shown first.
        self.go_to_tab(None);
        let mut made = None;
        if self.editor.edit("New sequence", |p: &mut Project| { made = Some(p.new_sequence("")?); Ok(()) }) {
            if let Some(id) = made { self.go_to_tab(Some(id)); }
        }
    }

    /// Opens a file in the Source monitor and brings its panel forward.
    fn open_source(&mut self, media: editor_core::Id) {
        self.source.open(&self.editor, media);
        self.workspaces.focus(Panel::Source);
    }

    /// Brings forward the panel an analysis command works in: Captions, Proxies, or Effect Controls (whose cards
    /// stabilise, track and reverse).
    fn focus_analysis_tab(&mut self) {
        use super::analysis_panels::Tab;
        let panel = match self.analysis.tab {
            Some(Tab::Captions) => Panel::Captions,
            Some(Tab::Proxies) => Panel::Proxies,
            Some(Tab::Transcript) => Panel::Transcript,
            None => Panel::EffectControls,
        };
        self.workspaces.focus(panel);
    }

    /// The clip Q and W trim: the selected clip if the playhead is inside it, else the top clip under the playhead
    /// on a track that isn't locked (video before audio).
    fn trim_target(&self) -> Option<editor_core::Id> {
        let p = self.editor.project();
        let at = p.settings.frame_rate.snap(self.editor.playhead());
        let inside = |c: &editor_core::Clip| c.start < at && at < c.end();
        if let Some(c) = self.editor.selected_clip().filter(|c| inside(c)) {
            if p.locate(c.id).is_some_and(|(t, _)| !p.tracks[t].locked) { return Some(c.id); }
        }
        // Videos are listed lowest first; the top one is the last.
        let videos = p.tracks.iter().rev().filter(|t| t.kind == TrackKind::Video);
        let audios = p.tracks.iter().filter(|t| t.kind == TrackKind::Audio);
        videos.chain(audios).filter(|t| !t.locked).find_map(|t| t.clips.iter().find(|c| inside(c)).map(|c| c.id))
    }

    /// Ctrl+D / Ctrl+Shift+D: the clip after the cut nearest the playhead, on tracks of that kind that aren't
    /// locked (on the selected clip's track first if it is of that kind).
    fn nearest_cut(&self, kind: TrackKind) -> Option<editor_core::Id> {
        let p = self.editor.project();
        let at = self.editor.playhead();
        let selected_track = self.editor.selected_clip().and_then(|c| p.locate(c.id)).map(|(t, _)| t)
            .filter(|&t| p.tracks[t].kind == kind && !p.tracks[t].locked);
        let cuts = |t: usize| p.tracks[t].clips.iter().filter(|c| p.can_have_transition(c.id)).map(|c| ((c.start - at).0.abs(), c.id)).collect::<Vec<_>>();
        if let Some(best) = selected_track.and_then(|t| cuts(t).into_iter().min_by_key(|x| x.0)) { return Some(best.1); }
        (0..p.tracks.len()).filter(|&t| p.tracks[t].kind == kind && !p.tracks[t].locked)
            .flat_map(cuts).min_by_key(|x| x.0).map(|x| x.1)
    }

    /// J, K and L as in Premiere: L plays, pressed again 2×, 4×, 8×; J the same backwards; K stops. With K held,
    /// J and L step a frame. Normal speed forwards is plain playing; other speeds and backwards play their sound
    /// from `scrub_sound_step` (pitch kept or sped up, Preferences > Audio).
    fn shuttle_key(&mut self, a: Action, ctx: &egui::Context) {
        let e = &mut self.editor;
        let k_held = ctx.input(|i| i.key_down(egui::Key::K));
        match a {
            Action::Stop => { self.shuttle = 0.0; e.pause(); }
            _ if k_held => { self.shuttle = 0.0; e.step_frames(if a == Action::ShuttleBack { -1 } else { 1 }); }
            _ => {
                // The rate after the key, by the core's rule (shuttle.rs); 1× forward is plain playing, with sound.
                use editor_core::shuttle::{shuttle_rate, ShuttleKey};
                let now = if self.shuttle != 0.0 { self.shuttle } else if e.is_playing() { 1.0 } else { 0.0 };
                let key = if a == Action::ShuttleForward { ShuttleKey::Forward } else { ShuttleKey::Backward };
                let rate = shuttle_rate(now, key);
                if rate == 1.0 {
                    self.shuttle = 0.0;
                    if !e.is_playing() && e.project().duration() > Time::ZERO { e.play(); }
                } else {
                    e.pause();
                    self.shuttle = rate;
                }
            }
        }
    }

    /// Moves the playhead while shuttling; a click anywhere or reaching an end stops it.
    fn shuttle_step(&mut self, ctx: &egui::Context) {
        // K held with J or L held too: slow motion, backwards or forwards (Premiere's quarter speed), while held.
        let (k, j, l) = ctx.input(|i| (i.key_down(egui::Key::K), i.key_down(egui::Key::J), i.key_down(egui::Key::L)));
        let typing = ctx.wants_keyboard_input();
        if k && (j != l) && !typing {
            let since = *self.slow_since.get_or_insert_with(std::time::Instant::now);
            if since.elapsed() >= std::time::Duration::from_millis(300) {
                self.editor.pause();
                self.shuttle = if l { SLOW } else { -SLOW };
            }
            ctx.request_repaint();
        } else {
            self.slow_since = None;
            if self.shuttle.abs() == SLOW { self.shuttle = 0.0; }
        }
        if self.shuttle == 0.0 { return; }
        if ctx.input(|i| i.pointer.any_pressed()) || self.editor.is_playing() { self.shuttle = 0.0; return; }
        let dt = ctx.input(|i| i.stable_dt).min(0.1) as f64;
        let e = &mut self.editor;
        let end = e.project().duration();
        let next = e.playhead() + Time((dt * self.shuttle * Time::PER_SECOND as f64) as i64);
        e.seek(next);
        if next <= Time::ZERO || next >= end { self.shuttle = 0.0; }
        ctx.request_repaint();
    }

    /// The sound while shuttling (at the shuttle's speed) and while the playhead is dragged (a grain wherever it
    /// goes; Sequence > Playback > Audio scrubbing). It stops when they do.
    fn scrub_sound_step(&mut self, ctx: &egui::Context) {
        let e = &mut self.editor;
        let s = &mut self.scrub_sound;
        let playhead = e.playhead();
        if e.is_playing() {
            *s = ScrubSound::default();
            return;
        }
        if self.shuttle != 0.0 {
            e.shuttle_sound(self.shuttle, playhead);
            s.shuttling = true;
            s.last = Some(playhead);
            return;
        }
        if s.shuttling {
            s.shuttling = false;
            e.quiet();
        }
        let down = ctx.input(|i| i.pointer.primary_down());
        let moved = s.last.is_some_and(|l| l != playhead);
        s.last = Some(playhead);
        if down && moved {
            e.scrub_sound(playhead);
            s.released = None;
            s.scrubbing = true;
        } else if s.scrubbing && !down {
            // Let the last grain play out, then the sound card goes quiet.
            let at = *s.released.get_or_insert_with(std::time::Instant::now);
            if at.elapsed() > std::time::Duration::from_millis(150) {
                s.scrubbing = false;
                s.released = None;
                e.quiet();
            } else {
                ctx.request_repaint_after(std::time::Duration::from_millis(50));
            }
        }
    }

    /// For measuring frame times: where a panel is on screen (the last frame drawn).
    pub fn panel_rect_for_measuring(&self, panel: Panel) -> Option<egui::Rect> { self.panel_rects.get(&panel).copied() }

    /// For measuring frame times: the playhead a frame on, as while playing (without the sound).
    pub fn step_playhead_for_measuring(&mut self) {
        let e = &mut self.editor;
        let t = e.playhead() + e.project().frame();
        e.seek(if t >= e.project().duration() { Time::ZERO } else { t });
    }

    /// Clip → Speed…: the speed as a percentage, a few common ones, OK and Cancel.
    fn speed_window(&mut self, ctx: &egui::Context) {
        let Some(mut value) = self.speed else { return };
        let mut close = false;
        let mut apply = false;
        let modal = egui::Modal::new(egui::Id::new("speed-dialog")).frame(super::widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(440.0);
            super::widgets::dialog_title(ui, "Clip speed", true);
            widgets::dialog_heading(ui, "Speed");
            widgets::dialog_row(ui, "Speed", |ui| {
                let r = widgets::scrub(ui, egui::DragValue::new(&mut value).range(Project::SPEED_MIN * 100.0..=Project::SPEED_MAX * 100.0).suffix(" %").speed(1.0));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, "Speed in percent"));
                if r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) { apply = true; }
            });
            widgets::dialog_row(ui, "Common", |ui| {
                for (v, name) in [(25.0, "25%"), (50.0, "50%"), (100.0, "100%"), (200.0, "200%"), (400.0, "400%")] {
                    if ui.add(egui::Button::new(name).selected((value - v).abs() < 1e-6)).clicked() { value = v; }
                }
            });
            widgets::dialog_hint(ui, "100% is the speed it was filmed at; the clip gets shorter or longer to match.");
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("OK", true)));
            if buttons.primary { apply = true; }
            if buttons.cancel { close = true; }
        });
        if apply { self.editor.set_speed(value / 100.0); close = true; }
        self.speed = if close || modal.should_close() { None } else { Some(value) };
    }

    // MARK: Files

    /// Files dropped from Explorer: imported; over the timeline, the playhead moves to where they were let go, so
    /// they are placed there.
    fn dropped_files(&mut self, ctx: &egui::Context, busy: bool) {
        let dropped: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().filter_map(|f| f.path.clone()).collect());
        if dropped.is_empty() || busy { return; }
        if let Some(pos) = ctx.input(|i| i.pointer.latest_pos()) {
            if let Some(t) = self.timeline.drop_time(pos, self.editor.project()) {
                self.editor.pause();
                self.editor.seek(t);
            }
        }
        self.editor.import(dropped);
    }

    fn ask_for_media(&mut self, ctx: &egui::Context) {
        self.ask(ctx, |tx| {
            let files = rfd::FileDialog::new()
                .set_title("Import media")
                .add_filter("Videos, sounds and pictures", MEDIA_EXTENSIONS)
                .add_filter("All files", &["*"])
                .pick_files()
                .unwrap_or_default();
            let _ = tx.send(Picked::Media(files));
        });
    }

    fn ask_for_project(&mut self, ctx: &egui::Context) {
        let root = crate::store::Store::in_documents().root;
        self.ask(ctx, move |tx| {
            let file = rfd::FileDialog::new().set_title("Open project").add_filter("Destinova Studio project", &["json"])
                .set_directory(root).pick_file();
            let _ = tx.send(Picked::Project(file));
        });
    }

    /// Runs a file dialog on a thread of its own; its answer is picked up when the window next draws.
    fn ask(&mut self, ctx: &egui::Context, dialog: impl FnOnce(crossbeam_channel::Sender<Picked>) + Send + 'static) {
        if self.picked.is_some() { return; }
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        std::thread::spawn(move || {
            dialog(tx);
            waker();
        });
        self.picked = Some(rx);
    }

    /// While files are dragged over the window: where they will go.
    fn drop_hint(&self, ctx: &egui::Context) {
        let rect = ctx.content_rect();
        let over_timeline = ctx.input(|i| i.pointer.latest_pos()).and_then(|p| self.timeline.drop_time(p, self.editor.project()));
        let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::new("drop-hint")));
        painter.rect_filled(rect, 0, egui::Color32::from_black_alpha(120));
        painter.rect_stroke(rect.shrink(4.0), crate::ui::theme::corner(3), egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
        let text = match over_timeline {
            Some(t) => format!("Drop to import and place at {}", crate::ui::widgets::time_text(self.editor.project().settings.frame_rate, t)),
            None => "Drop to import into the project".to_string(),
        };
        painter.text(rect.center(), egui::Align2::CENTER_CENTER, text, egui::FontId::proportional(18.0), egui::Color32::WHITE);
    }
}

/// What the panels asked for while they were drawn, done once the dock is put back.
#[derive(Default)]
struct Requests {
    focus: Vec<Panel>,
    /// A file double-clicked in the Project panel, for the Source monitor.
    open_source: Option<editor_core::Id>,
    actions: Vec<Action>,
    maximize: Option<Panel>,
    restore: bool,
    /// Into a real window of its own; and panels whose window was closed.
    pop_out: Option<Panel>,
    /// Closed from its tab's right-click menu.
    close: Option<Panel>,
    dock_back: Vec<Panel>,
}

/// Every panel closes but the two an editor can't work without (they come back from the Window menu all the same).
fn can_close(p: Panel) -> bool { !matches!(p, Panel::Timeline | Panel::Program) }

/// Draws each docked panel with the editor's own drawing code (the dock only arranges them).
struct Viewer<'a> {
    s: &'a mut EditorScreen,
    ctx: &'a egui::Context,
    frames: &'a FrameServer,
    waveforms: &'a Waveforms,
    out: &'a mut Requests,
}

impl egui_dock::TabViewer for Viewer<'_> {
    type Tab = Panel;

    fn title(&mut self, tab: &mut Panel) -> egui::WidgetText {
        match tab {
            Panel::Source => match s_name(self.s) { Some(n) => format!("Source: {n}").into(), None => "Source".into() },
            Panel::Program => format!("Program: {}", self.s.editor.project().name).into(),
            // As Premiere names the timeline's tab: after the sequence in it.
            // The sequence tabs under it name the sequence, so the panel's own tab just says what it is.
            Panel::Timeline => "Timeline".into(),
            p => p.title().into(),
        }
    }

    fn id(&mut self, tab: &mut Panel) -> egui::Id { egui::Id::new(("panel", *tab)) }

    /// Every panel closes but the two an editor can't work without: closing either by a stray click would leave an
    /// empty hole (they come back from the Window menu all the same).
    /// Only the panel worked in shows its ×, so a row of tabs doesn't fill up with crosses; any other panel closes
    /// from its tab's right-click menu.
    fn is_closeable(&self, tab: &Panel) -> bool { can_close(*tab) && self.s.closable_tab == Some(*tab) }

    /// Where the Timeline's own tab is, so its sequence tabs can sit beside it in the same row.
    fn on_tab_button(&mut self, tab: &mut Panel, response: &egui::Response) {
        if *tab == Panel::Timeline && self.s.timeline_alone { self.s.timeline_tab = Some(response.rect); }
    }

    /// The panels scroll themselves where they need to (a scroll area around the timeline or the monitor would
    /// fight their own dragging).
    fn scroll_bars(&self, _tab: &Panel) -> [bool; 2] { [false, false] }

    fn context_menu(&mut self, ui: &mut egui::Ui, tab: &mut Panel, _surface: egui_dock::SurfaceIndex, _node: egui_dock::NodeIndex) {
        if widgets::menu_item(ui, "Maximise panel", &shortcuts::text(Action::MaximizePanel), true) {
            self.out.maximize = Some(*tab);
            ui.close();
        }
        if widgets::menu_item(ui, "Float in its own window", "", true) {
            self.out.pop_out = Some(*tab);
            ui.close();
        }
        // The dock adds "Close panel" itself for the panel worked in; the others get it here.
        if can_close(*tab) && self.s.closable_tab != Some(*tab) && widgets::menu_item(ui, "Close panel", "", true) {
            self.out.close = Some(*tab);
            ui.close();
        }
        // The dock adds its own items after these (Eject, Close panel) as plain buttons: give them the menu rows' look.
        widgets::menu_button_style(ui);
    }

    fn ui(&mut self, ui: &mut egui::Ui, tab: &mut Panel) {
        // Only panels in the main window count for ` (the mouse's position is the main window's).
        if ui.ctx().viewport_id() == egui::ViewportId::ROOT { self.s.panel_rects.insert(*tab, ui.clip_rect()); }
        let s = &mut *self.s;
        let (ctx, frames, waveforms) = (self.ctx, self.frames, self.waveforms);
        // The dock's tab names the panel; panels with tools (the monitor, the timeline) keep their toolbar under it.
        if !matches!(tab, Panel::Program | Panel::Timeline) { ui.add_space(4.0); }
        let name = tab.title();
        super::frame_profile::section(name, || match tab {
            Panel::Project => {
                if s.bin.ui(ui, &mut s.editor, frames) { s.ask_for_media(ctx); }
                if let Some(id) = s.bin.opened.take() {
                    // A sequence opens on its own tab in the Timeline, as in Premiere; a file in the Source monitor.
                    if s.editor.project().nested_sequence(id).is_some() { s.go_to_tab(Some(id)); } else { self.out.open_source = Some(id); }
                }
            }
            Panel::Effects => {
                if effects::ui(ui, &mut s.editor) { self.out.focus.push(Panel::EffectControls); }
            }
            Panel::Markers => s.markers_panel.ui(ui, &mut s.editor),
            Panel::History => super::history_panel::ui(ui, &mut s.editor),
            Panel::Templates => s.templates.ui(ui, &mut s.editor),
            Panel::Library => s.library.ui(ui, &mut s.editor, waveforms),
            Panel::Transcript => s.analysis.transcript.ui(ui, &mut s.editor),
            Panel::Program => s.program_panel(ui, frames, waveforms),
            Panel::Source => {
                if s.source.is_open() {
                    let rect = ui.available_rect_before_wrap();
                    let rect = egui::Rect::from_min_max(egui::pos2(rect.min.x - theme::PANEL_PAD as f32, rect.min.y), egui::pos2(rect.max.x + theme::PANEL_PAD as f32, rect.max.y));
                    let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect));
                    s.source.ui(&mut child, rect, &mut s.editor, frames, &s.preview.proxies, waveforms);
                    ui.advance_cursor_after_rect(rect);
                } else {
                    widgets::empty_state(ui, icons::FILM, "No source open",
                        "Double-click a file in the Project panel to open it here, mark its in and out, then Insert (,) or Overwrite (.).");
                }
            }
            Panel::Timeline => {
                match s.timeline_tab.take() {
                    // One row, as Premiere's: the sequence tabs in the dock's tab row, after the panel's own tab.
                    Some(tab) => {
                        let right = ui.max_rect().right() + theme::PANEL_PAD as f32;
                        // Their words on the same line as the dock tab's.
                        let half = widgets::HEADER_HEIGHT / 2.0;
                        let bar = egui::Rect::from_min_max(egui::pos2(tab.right() + 6.0, tab.center().y - half), egui::pos2(right, tab.center().y + half));
                        // Laid out from the bar's top: the tabs are as tall as the bar.
                        let mut row = ui.new_child(egui::UiBuilder::new().max_rect(bar).layout(egui::Layout::left_to_right(egui::Align::Min)));
                        row.set_clip_rect(bar);
                        s.sequence_tabs(&mut row);
                    }
                    None => s.sequence_tabs(ui),
                }
                // The sequence's toolbar and timeline in the room under the tabs (they paint from their top).
                let mut rest = ui.new_child(egui::UiBuilder::new().max_rect(ui.available_rect_before_wrap()));
                s.sequence(&mut rest, ctx, frames, waveforms);
            }
            Panel::EffectControls => {
                let analysis = &mut s.analysis;
                s.inspector.ui(ui, &mut s.editor, |ui, editor| analysis.clip_cards(ui, editor));
                if std::mem::take(&mut s.inspector.wants_cutout) { self.out.actions.push(Action::PrepareRemoveBackground); }
            }
            Panel::Color => {
                s.color.ui(ui, &mut s.editor, frames, s.preview.shown_frame());
            }
            Panel::Scopes => {
                egui::ScrollArea::vertical().id_salt("scopes-panel").auto_shrink([false, false])
                    .show(ui, |ui| s.color.scopes_ui(ui, &s.editor, s.preview.shown_frame()));
            }
            Panel::Mixer => {
                super::mixer::mixer_panel(ui, &mut s.mixer, &mut s.editor);
            }
            Panel::Captions | Panel::Proxies => {
                use super::analysis_panels::Tab;
                let kept = s.analysis.tab;
                s.analysis.tab = Some(if *tab == Panel::Captions { Tab::Captions } else { Tab::Proxies });
                s.analysis.tab_ui(ui, &mut s.editor);
                s.analysis.tab = kept;
            }
        });
    }
}

/// The name of the file open in the Source monitor.
fn s_name(s: &EditorScreen) -> Option<String> {
    s.source.media().and_then(|m| s.editor.project().media_item(m)).map(|m| m.name.clone())
}

/// J / L shuttling faster than normal or backwards: its speed in the Program monitor's top right corner.
fn shuttle_badge(ui: &egui::Ui, frame: egui::Rect, speed: f64) {
    let Some(text) = super::timeline::readouts::shuttle(speed) else { return };
    let painter = ui.painter_at(frame);
    let galley = painter.layout_no_wrap(text, theme::bold(15.0), theme::ACCENT);
    let at = egui::pos2(frame.max.x - galley.size().x - 22.0, frame.min.y + 18.0);
    let badge = egui::Rect::from_min_size(at, galley.size()).expand2(egui::vec2(10.0, 6.0));
    painter.rect_filled(badge.translate(egui::vec2(0.0, 2.0)), 8, egui::Color32::from_black_alpha(100));
    painter.rect_filled(badge, crate::ui::theme::corner(8), egui::Color32::from_rgba_unmultiplied(14, 18, 26, 230));
    painter.rect_stroke(badge, crate::ui::theme::corner(8), egui::Stroke::new(1.0_f32, theme::ACCENT.gamma_multiply(0.5)), egui::StrokeKind::Inside);
    painter.galley(at, galley, theme::ACCENT);
}

/// "Proxy" in the Program monitor's corner while the picture shown comes from a proxy.
fn proxy_tag(ui: &egui::Ui, frame: egui::Rect, editor: &Editor, proxies: &std::collections::HashMap<editor_core::Id, PathBuf>) {
    if proxies.is_empty() { return; }
    let layers = super::preview::layers_at(editor.project(), editor.playhead());
    let Some(clip) = layers.picture.filter(|c| proxies.contains_key(&c.media_id)) else { return };
    let offline = editor.project().media_item(clip.media_id).is_some_and(|m| !editor.media_path(m).is_file());
    let (text, colour) = if offline { ("Proxy · original missing", theme::AMBER) } else { ("Proxy", theme::ACCENT) };
    let painter = ui.painter_at(frame);
    let galley = painter.layout_no_wrap(text.to_string(), theme::bold(11.0), colour);
    let at = egui::pos2(frame.min.x + 12.0, frame.max.y - galley.size().y - 10.0);
    painter.rect_filled(egui::Rect::from_min_size(at, galley.size()).expand2(egui::vec2(6.0, 3.0)), 3, theme::BG.gamma_multiply(0.85));
    painter.galley(at, galley, colour);
}

/// The panels' own windows' movements: a window moved by its title bar and left with its middle over the main
/// window for half a second is "dropped back" there and docks again. A window that opens over the main window
/// isn't: it has to have been moved first.
#[derive(Default)]
struct WindowMotion(HashMap<Panel, (egui::Rect, std::time::Instant, bool)>);

impl WindowMotion {
    const SETTLE: std::time::Duration = std::time::Duration::from_millis(500);

    fn settled_over(&mut self, panel: Panel, now: egui::Rect, main: Option<egui::Rect>) -> bool {
        let entry = self.0.entry(panel).or_insert((now, std::time::Instant::now(), false));
        if entry.0 != now { *entry = (now, std::time::Instant::now(), true); return false; }
        let over = main.is_some_and(|m| m.shrink(40.0).contains(now.center()));
        entry.2 && over && entry.1.elapsed() >= Self::SETTLE
    }

    fn forget(&mut self, panel: Panel) { self.0.remove(&panel); }
}

#[cfg(test)]
mod window_tests {
    use super::*;

    #[test]
    fn a_window_dropped_back_over_the_main_window_docks_again() {
        let main = Some(egui::Rect::from_min_size(egui::pos2(0.0, 0.0), egui::vec2(1600.0, 900.0)));
        let over = egui::Rect::from_min_size(egui::pos2(500.0, 300.0), egui::vec2(400.0, 300.0));
        let away = over.translate(egui::vec2(2000.0, 0.0));
        let mut m = WindowMotion::default();
        // Opened over the main window and never moved: stays a window.
        assert!(!m.settled_over(Panel::Mixer, over, main));
        std::thread::sleep(WindowMotion::SETTLE + std::time::Duration::from_millis(50));
        assert!(!m.settled_over(Panel::Mixer, over, main));
        // Moved away, then back over it and left there: docks.
        assert!(!m.settled_over(Panel::Mixer, away, main));
        assert!(!m.settled_over(Panel::Mixer, over, main));
        std::thread::sleep(WindowMotion::SETTLE + std::time::Duration::from_millis(50));
        assert!(m.settled_over(Panel::Mixer, over, main));
        // Left beside it: doesn't.
        let mut m = WindowMotion::default();
        m.settled_over(Panel::Scopes, over, main);
        m.settled_over(Panel::Scopes, away, main);
        std::thread::sleep(WindowMotion::SETTLE + std::time::Duration::from_millis(50));
        assert!(!m.settled_over(Panel::Scopes, away, main));
    }
}

/// The sound of scrubbing and shuttling, between frames (`EditorScreen::scrub_sound_step`).
#[derive(Default)]
struct ScrubSound {
    last: Option<Time>,
    shuttling: bool,
    scrubbing: bool,
    released: Option<std::time::Instant>,
}
