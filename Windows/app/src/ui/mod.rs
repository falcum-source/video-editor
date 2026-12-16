//! Everything on screen. `StudioApp` is the window: the projects screen or the editor, and the screenshot mode the
//! build uses.

mod archive_dialog;
#[cfg(test)]
pub(crate) mod panel_bench;
pub(crate) mod frame_profile;
mod clipboard;
mod ducking_dialog;
mod effect_previews;
mod hdr_prompt;
mod remix;
mod object_select;
mod subject_masker;
mod model_download;
mod exchange_dialog;
mod stills_dialog;
mod command_palette;
mod color;
mod curve_editor;
mod editor_screen;
mod demo_scene;
mod dock;
mod effects;
pub(crate) mod export_dialog;
mod history_panel;
mod icons;
mod inspector;
mod keyframes;
mod keys_window;
pub(crate) mod marker_extras;
mod markers;
mod mask_controls;
pub mod layout;
mod look_worker;
mod media_bin;
pub(crate) mod export_presets; mod project_settings; mod title_styles; mod graphic_styles; mod sound_review; mod keyboard_map; mod detect; mod export_queue; mod key_overlay; mod welcome; mod title_edit; pub(crate) mod library; mod effect_presets; mod graphics_inspector; mod markers_panel; mod templates_panel; mod transcript_panel; mod mixer; pub(crate) mod multi_select; pub(crate) mod multi_edit; pub(crate) mod recent; mod multicam; mod nesting; mod gaps; mod clip_rename; mod shot_review; mod facecam; mod new_project; mod subtitle_export;
#[cfg(test)]
mod access_audit;
mod menu;
mod monitor_guides;
mod monitor_view;
mod audio_effects;
mod preferences;
mod preview;
pub(crate) mod program;
mod program_handles;
mod program_output;
pub(crate) mod render_cache_ui;
mod project_import;
mod projects;
mod shortcuts;
mod theme;
mod timeline;
pub use timeline::look::TimelineLook;
mod titles;
mod value_graph;
mod voice_over;
mod widgets;
mod analysis_jobs; mod analysis_panels; mod captions; mod source_monitor; pub(crate) mod clip_tools; pub(crate) mod relink; mod track_headers; mod title_motion; mod template_cards;
mod game_captions; mod follow_speaker; mod template_inspector; mod proxies; mod reframe; mod highlights; pub(crate) mod caches_dialog; pub(crate) mod essential_sound; mod censor_section; mod reframe_copy; mod reverse; mod stabilize; mod tracking;

use crate::editor::{Editor, Waker};
use crate::media::{waveform::Waveforms, AudioPlayer, FrameServer};
use crate::store::{self, Store};
use crate::Args;
use editor_screen::EditorScreen;
use projects::ProjectsScreen;
use std::path::PathBuf;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

enum Screen {
    Projects(Box<ProjectsScreen>),
    Editor(Box<EditorScreen>),
}

/// What a screen asks the window to do.
pub enum Go {
    Stay,
    Open(PathBuf),
    /// A new, empty project, opened at once.
    NewProject,
    BackToProjects,
    /// File → Import project…
    ImportProject,
    /// Help → Keyboard shortcuts…
    ShowShortcuts,
    /// Help → Getting started
    ShowWelcome,
}

pub struct StudioApp {
    /// The interface's size and high contrast as last applied (theme::set_look), from the preferences.
    look: Option<(f32, bool, crate::prefs::InterfaceStyle)>,
    store: Store,
    screen: Screen,
    frames: FrameServer,
    /// Sound files' waveforms for the timeline, made in the background and kept for all projects.
    waveforms: Waveforms,
    /// The sound player, kept here while no project is open (opening the sound device can be slow).
    audio: Option<AudioPlayer>,
    waker: Waker,
    shot: Option<Screenshot>,
    /// `--click` and `--right-click`: presses made for the build's screenshots (a menu shown open), and how many
    /// frames have been drawn.
    clicks: Vec<crate::DemoClick>,
    drawn: u32,
    /// Frames drawn since the window opened (for measuring the start).
    drawn_frames: u64,
    exit_code: Arc<AtomicI32>,
    keys: keys_window::KeysWindow,
    welcome: welcome::Welcome,
    importer: project_import::ProjectImport,
    new_project: new_project::NewProjectDialog,
}

/// `--screenshot`: waits for the window to have drawn a few times, asks for a picture of it, saves it, quits.
struct Screenshot {
    path: PathBuf,
    frames: u32,
    asked: bool,
    started: Instant,
}

/// Frames drawn before the picture is taken: the first ones lay things out and load fonts.
const SCREENSHOT_AFTER_FRAMES: u32 = 8;
const SCREENSHOT_TIMEOUT: Duration = Duration::from_secs(60);

impl StudioApp {
    pub fn new(cc: &eframe::CreationContext<'_>, args: Args, exit_code: Arc<AtomicI32>) -> StudioApp {
        crate::startup::mark("window made");
        theme::apply(&cc.egui_ctx);
        crate::startup::mark("theme and fonts");
        let ctx = cc.egui_ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        let store = Store::in_documents();
        // The build's screenshots show the default keys, whatever this machine has.
        if args.screenshot.is_none() { shortcuts::load_saved(); }
        crate::startup::mark("shortcuts loaded");
        // A screenshot is taken after a few frames: it waits for the list instead of catching it still being read.
        let projects = if args.screenshot.is_some() { ProjectsScreen::new(&store) } else { ProjectsScreen::new_lazy(&store) };
        crate::startup::mark("project list read");
        let frames = FrameServer::new();
        let waveforms = Waveforms::new();
        let audio = AudioPlayer::new();
        crate::startup::mark("media engines made");
        let mut app = StudioApp {
            look: None,
            screen: Screen::Projects(Box::new(projects)),
            store,
            frames,
            waveforms,
            audio: Some(audio),
            waker,
            shot: args.screenshot.map(|path| Screenshot { path, frames: 0, asked: false, started: Instant::now() }),
            clicks: args.clicks.clone(),
            drawn: 0,
            drawn_frames: 0,
            exit_code,
            keys: Default::default(),
            welcome: Default::default(),
            importer: Default::default(),
            new_project: Default::default(),
        };
        // The app didn't close properly last time: the start page offers the project that was open.
        if !args.demo {
            if let (Some(folder), Screen::Projects(p)) = (crate::autosave::take_crashed(), &mut app.screen) { p.offer_recovery(folder); }
        }
        // The first time the app is opened (never in screenshots, except the welcome's own scene).
        if (!args.demo && app.shot.is_none() && welcome::first_run()) || demo_scene::scene_is("welcome") { app.welcome.open(); }
        // Full preview frames are drawn on the window's own graphics device and shown from there.
        program::set_render_state(cc.wgpu_render_state.clone());
        // Decoded video stays on the graphics card, where the card renderer takes it without a copy.
        program::enable_cards(&app.frames);
        // The decoders wake the window when a picture arrives, so it sleeps until then instead of polling.
        let ctx = cc.egui_ctx.clone();
        app.frames.set_waker(Box::new(move || ctx.request_repaint()));
        let ctx = cc.egui_ctx.clone();
        app.waveforms.set_waker(Box::new(move || ctx.request_repaint()));
        if let (Some(file), false, Screen::Projects(p)) = (args.open.clone(), args.demo, &mut app.screen) { p.open_archive_file(file); }
        if args.demo {
            match if args.large > 0 { store::create_large_demo(args.large) } else { store::create_demo() } {
                Ok((folder, project)) => {
                    app.open_project(folder, Some(project));
                    if let Screen::Editor(e) = &mut app.screen {
                        e.set_up_demo();
                        if args.export_dialog { e.open_export(); }
                    }
                    // "shortcuts": the Keyboard Shortcuts window, for the build's screenshot of it.
                    if std::env::var("DESTINOVA_DEMO_SCENE").as_deref() == Ok("shortcuts") { app.keys.show(); }
                    if std::env::var("DESTINOVA_DEMO_SCENE").as_deref() == Ok("shortcuts-key") { app.keys.set_up_key_demo(); }
                }
                Err(e) => {
                    eprintln!("{e}");
                    app.exit_code.store(1, Ordering::SeqCst);
                }
            }
        }
        if demo_scene::scene_is("new-project") { app.new_project.set_up_demo(); }
        if let (Some(scene), Screen::Projects(p)) = (std::env::var("DESTINOVA_DEMO_SCENE").ok(), &mut app.screen) { p.set_up_demo(&scene); }
        crate::startup::mark("project open");
        app
    }

    fn open_project(&mut self, folder: PathBuf, project: Option<editor_core::Project>) {
        let project = match project.map(Ok).unwrap_or_else(|| store::open(&folder)) {
            Ok(p) => p,
            Err(e) => {
                if let Screen::Projects(p) = &mut self.screen { p.show_error(e); }
                return;
            }
        };
        self.close_project();
        let audio = self.audio.take().unwrap_or_else(AudioPlayer::new);
        let editor = Editor::new(folder, project, audio, self.waker.clone());
        self.screen = Screen::Editor(Box::new(EditorScreen::new(editor)));
    }

    /// "Open the sample project": made on the spot with generated media, then opened.
    fn open_sample(&mut self) {
        match crate::sample::create(&self.store) {
            Ok((folder, project)) => self.open_project(folder, Some(project)),
            Err(e) => if let Screen::Projects(p) = &mut self.screen { p.show_error(e) },
        }
    }

    /// New project: the window asks for the name and the shape first.
    fn ask_new_project(&mut self) {
        let names: Vec<String> = self.store.list().into_iter().map(|p| p.name).collect();
        self.new_project.open(projects::next_name(&names), names);
    }

    fn create_project(&mut self, spec: new_project::NewSpec) {
        match self.store.create_with(&spec.name, spec.width, spec.height, spec.rate) {
            Ok((folder, project)) => self.open_project(folder, Some(project)),
            Err(e) => if let Screen::Projects(p) = &mut self.screen { p.show_error(e) },
        }
    }

    fn close_project(&mut self) {
        let old = std::mem::replace(&mut self.screen, Screen::Projects(Box::new(ProjectsScreen::empty())));
        if let Screen::Editor(e) = old {
            e.save_thumbnail();
            self.audio = Some(e.close());
        }
        self.screen = Screen::Projects(Box::new(ProjectsScreen::new(&self.store)));
    }

    /// Another editor's timeline dropped on the window is imported as a project, not as media.
    fn dropped_timelines(&mut self, ctx: &egui::Context) {
        let timelines: Vec<PathBuf> = ctx.input(|i| i.raw.dropped_files.iter().filter_map(|f| f.path.clone())
            .filter(|p| project_import::is_timeline(p)).collect());
        if timelines.is_empty() { return; }
        ctx.input_mut(|i| i.raw.dropped_files.retain(|f| !f.path.as_ref().is_some_and(|p| timelines.contains(p))));
        if let Some(first) = timelines.into_iter().next() { self.importer.open_file(ctx, first); }
    }

    fn screenshot_step(&mut self, ctx: &egui::Context) {
        // A project archive the app was started with is unpacked and opened first; the picture is of that.
        let opening = matches!(&self.screen, Screen::Projects(p) if p.is_opening());
        let Some(shot) = &mut self.shot else { return };
        let picture = ctx.input(|i| {
            i.raw.events.iter().find_map(|e| match e {
                egui::Event::Screenshot { image, .. } => Some(image.clone()),
                _ => None,
            })
        });
        if let Some(image) = picture {
            let ok = match save_png(&shot.path, &image) {
                Ok(()) => true,
                Err(e) => { eprintln!("Couldn't save the screenshot: {e}"); false }
            };
            if !ok { self.exit_code.store(1, Ordering::SeqCst); }
            self.shot = None;
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
            return;
        }
        shot.frames += 1;
        if shot.started.elapsed() > SCREENSHOT_TIMEOUT {
            eprintln!("The window never gave its picture.");
            self.exit_code.store(1, Ordering::SeqCst);
            self.shot = None;
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
            return;
        }
        let after = self.clicks.iter().map(|c| c.frame + 6).max().unwrap_or(0).max(SCREENSHOT_AFTER_FRAMES);
        if shot.frames >= after && !shot.asked && !opening {
            shot.asked = true;
            ctx.send_viewport_cmd(egui::ViewportCommand::Screenshot(Default::default()));
        }
        ctx.request_repaint();
    }
}

impl eframe::App for StudioApp {
    fn update(&mut self, ctx: &egui::Context, frame: &mut eframe::Frame) {
        timeline::note_whole_frame(frame.info().cpu_usage);
        if frame_profile::frame_started(frame.info().cpu_usage) { ctx.send_viewport_cmd(egui::ViewportCommand::Close); }
        if frame_profile::on() { ctx.request_repaint(); }
        if frame_profile::count_idle_frames(self.drawn_frames) { ctx.send_viewport_cmd(egui::ViewportCommand::Close); }
        if std::env::var_os("DESTINOVA_COUNT_FRAMES").is_some() { ctx.request_repaint_after(std::time::Duration::from_millis(500)); }
        self.drawn_frames += 1;
        crate::startup::frame_drawn(self.drawn_frames);
        if crate::startup::measuring() { ctx.request_repaint(); }
        let prefs = crate::prefs::get();
        let look = (prefs.ui_scale as f32, prefs.high_contrast, prefs.interface_style);
        if self.look != Some(look) {
            theme::set_look(ctx, look.0, look.1, look.2);
            self.look = Some(look);
        }
        self.screenshot_step(ctx);
        if self.frames.take_news() | self.waveforms.take_news() { ctx.request_repaint(); }
        self.dropped_timelines(ctx);
        // While one of these windows is open, the keys are for it.
        let blocked = self.keys.is_open() || self.importer.is_busy() || self.new_project.is_open();
        let go = match &mut self.screen {
            Screen::Projects(p) => p.ui(ctx, &self.store, blocked),
            Screen::Editor(e) => frame_profile::section("editor screen (all of it)", || e.ui(ctx, &self.frames, &self.waveforms, blocked)),
        };
        match go {
            Go::Stay => {}
            Go::Open(folder) => self.open_project(folder, None),
            Go::NewProject => self.ask_new_project(),
            Go::BackToProjects => self.close_project(),
            Go::ImportProject => self.importer.start(ctx),
            Go::ShowShortcuts => self.keys.show(),
            Go::ShowWelcome => self.welcome.open(),
        }
        self.keys.ui(ctx);
        if let Some(spec) = self.new_project.ui(ctx) { self.create_project(spec); }
        match self.welcome.ui(ctx) {
            Some(welcome::Choice::SampleProject) => self.open_sample(),
            Some(welcome::Choice::NewProject) => self.ask_new_project(),
            None => {}
        }
        if !self.welcome.is_open() { key_overlay::ui(ctx); }
        crate::update::check_window(ctx);
        crate::update::update_notice(ctx);
        let editor = match &mut self.screen { Screen::Editor(e) => Some(&mut e.editor), _ => None };
        if let Some(folder) = self.importer.ui(ctx, editor) { self.open_project(folder, None); }
        self.drawn += 1;
    }

    /// The presses of `--click` / `--right-click`, each a press and a release on its frame (`--hover` only moves).
    fn raw_input_hook(&mut self, _ctx: &egui::Context, raw: &mut egui::RawInput) {
        for c in self.clicks.iter().filter(|c| c.frame == self.drawn) {
            let pos = egui::pos2(c.x, c.y);
            let button = if c.right { egui::PointerButton::Secondary } else { egui::PointerButton::Primary };
            raw.events.push(egui::Event::PointerMoved(pos));
            if !c.press { continue; }
            for pressed in [true, false] {
                raw.events.push(egui::Event::PointerButton { pos, button, pressed, modifiers: Default::default() });
            }
        }
    }

    fn on_exit(&mut self) {
        let old = std::mem::replace(&mut self.screen, Screen::Projects(Box::new(ProjectsScreen::empty())));
        if let Screen::Editor(e) = old { let _ = e.close(); }
    }

    fn clear_color(&self, _visuals: &egui::Visuals) -> [f32; 4] { theme::clear() }
}

fn save_png(path: &std::path::Path, image: &egui::ColorImage) -> Result<(), String> {
    let [w, h] = image.size;
    let mut rgb = Vec::with_capacity(w * h * 3);
    for c in &image.pixels { rgb.extend_from_slice(&[c.r(), c.g(), c.b()]); }
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    image::save_buffer(path, &rgb, w as u32, h as u32, image::ColorType::Rgb8).map_err(|e| e.to_string())
}
