//! Everything on screen. `StudioApp` is the window: the projects screen or the editor, and the screenshot mode the
//! build uses.

mod color;
mod editor_screen;
mod demo_scene;
mod effects;
mod export_dialog;
mod icons;
mod inspector;
mod keyframes;
mod markers;
mod layout;
mod media_bin;
mod mixer; mod multicam; mod nesting;
mod menu;
mod preview;
mod projects;
mod shortcuts;
mod theme;
mod timeline;
mod titles;
mod voice_over;
mod widgets;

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
    Projects(ProjectsScreen),
    Editor(Box<EditorScreen>),
}

/// What a screen asks the window to do.
pub enum Go {
    Stay,
    Open(PathBuf),
    /// A new, empty project, opened at once.
    NewProject,
    BackToProjects,
}

pub struct StudioApp {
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
    exit_code: Arc<AtomicI32>,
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
        theme::apply(&cc.egui_ctx);
        let ctx = cc.egui_ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        let store = Store::in_documents();
        let mut app = StudioApp {
            screen: Screen::Projects(ProjectsScreen::new(&store)),
            store,
            frames: FrameServer::new(),
            waveforms: Waveforms::new(),
            audio: Some(AudioPlayer::new()),
            waker,
            shot: args.screenshot.map(|path| Screenshot { path, frames: 0, asked: false, started: Instant::now() }),
            clicks: args.clicks.clone(),
            drawn: 0,
            exit_code,
        };
        // The decoders wake the window when a picture arrives, so it sleeps until then instead of polling.
        let ctx = cc.egui_ctx.clone();
        app.frames.set_waker(Box::new(move || ctx.request_repaint()));
        let ctx = cc.egui_ctx.clone();
        app.waveforms.set_waker(Box::new(move || ctx.request_repaint()));
        if args.demo {
            match store::create_demo() {
                Ok((folder, project)) => {
                    app.open_project(folder, Some(project));
                    if let Screen::Editor(e) = &mut app.screen {
                        e.set_up_demo();
                        if args.export_dialog { e.open_export(); }
                    }
                }
                Err(e) => {
                    eprintln!("{e}");
                    app.exit_code.store(1, Ordering::SeqCst);
                }
            }
        }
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

    fn new_project(&mut self) {
        let names: Vec<String> = self.store.list().into_iter().map(|p| p.name).collect();
        match self.store.create(&projects::next_name(&names)) {
            Ok((folder, project)) => self.open_project(folder, Some(project)),
            Err(e) => if let Screen::Projects(p) = &mut self.screen { p.show_error(e) },
        }
    }

    fn close_project(&mut self) {
        let old = std::mem::replace(&mut self.screen, Screen::Projects(ProjectsScreen::empty()));
        if let Screen::Editor(e) = old { self.audio = Some(e.close()); }
        self.screen = Screen::Projects(ProjectsScreen::new(&self.store));
    }

    fn screenshot_step(&mut self, ctx: &egui::Context) {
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
        if shot.frames >= after && !shot.asked {
            shot.asked = true;
            ctx.send_viewport_cmd(egui::ViewportCommand::Screenshot(Default::default()));
        }
        ctx.request_repaint();
    }
}

impl eframe::App for StudioApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.screenshot_step(ctx);
        if self.frames.take_news() | self.waveforms.take_news() { ctx.request_repaint(); }
        let go = match &mut self.screen {
            Screen::Projects(p) => p.ui(ctx, &self.store),
            Screen::Editor(e) => e.ui(ctx, &self.frames, &self.waveforms),
        };
        match go {
            Go::Stay => {}
            Go::Open(folder) => self.open_project(folder, None),
            Go::NewProject => self.new_project(),
            Go::BackToProjects => self.close_project(),
        }
        self.drawn += 1;
    }

    /// The presses of `--click` / `--right-click`, each a press and a release on its frame.
    fn raw_input_hook(&mut self, _ctx: &egui::Context, raw: &mut egui::RawInput) {
        for c in self.clicks.iter().filter(|c| c.frame == self.drawn) {
            let pos = egui::pos2(c.x, c.y);
            let button = if c.right { egui::PointerButton::Secondary } else { egui::PointerButton::Primary };
            raw.events.push(egui::Event::PointerMoved(pos));
            for pressed in [true, false] {
                raw.events.push(egui::Event::PointerButton { pos, button, pressed, modifiers: Default::default() });
            }
        }
    }

    fn on_exit(&mut self) {
        let old = std::mem::replace(&mut self.screen, Screen::Projects(ProjectsScreen::empty()));
        if let Screen::Editor(e) = old { let _ = e.close(); }
    }

    fn clear_color(&self, _visuals: &egui::Visuals) -> [f32; 4] { theme::CLEAR }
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
