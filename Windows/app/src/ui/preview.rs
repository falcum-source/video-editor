//! The picture at the playhead, in the project's shape, and the transport under it. The picture can be drawn at
//! full, half or quarter size (`PreviewQuality`), and a small readout can show how smoothly it plays.

use super::layout::PreviewQuality;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::{Frame, FrameServer};
use editor_core::{Clip, FitMode, MediaKind, Project, Time, TrackKind};
use egui::{Align2, Color32, FontId, Rect, RichText, TextureHandle, TextureOptions};
use std::path::PathBuf;
use std::sync::Arc;
use std::collections::VecDeque;
use std::time::{Duration, Instant};

pub const TRANSPORT_HEIGHT: f32 = 44.0;
/// How long the preview keeps looking for a picture the media engine hasn't sent yet before it waits for the next
/// input instead (so a file that never decodes doesn't keep the computer busy).
const WAIT_LIMIT: Duration = Duration::from_secs(3);
// Only a fallback: the decoders wake the window themselves (set_waker).
const POLL: Duration = Duration::from_millis(250);
/// While playing, full frames are drawn this many frames ahead of the one being shown.
const AHEAD_FRAMES: i64 = 4;

/// The size full frames are drawn at: the preview quality's width, half of it while playing (at least 320) so the
/// processor keeps up when there is no graphics card to draw with.
fn canvas_for(project: &Project, playing: bool, width: u32) -> super::program::Canvas {
    let settings = project.settings;
    let cw = if playing { (width / 2).max(320).min(width) } else { width };
    let ch = ((cw as f64 * settings.height.max(1) as f64 / settings.width.max(1) as f64).round() as u32).max(1);
    super::program::Canvas { width: cw, height: ch, frame: project.frame() }
}

/// A project as the program monitor draws it: its copy, its timeline, and a number that changes with it.
type ProgramTimeline = (Arc<Project>, Arc<crate::export::plan::Timeline>, u64);

#[derive(Default)]
pub struct Preview {
    /// The room at the right end of the transport bar where the panel puts the monitor's View and settings menus
    /// (they belong to the panel, not to the picture), this frame.
    pub settings_slot: Option<Rect>,
    /// Milliseconds the preview's own work took on the window's thread lately (asking for pictures, laying out the
    /// frame, uploading): averaged, for the readout.
    own_ms: f64,
    /// A checkerboard behind the picture instead of black, so its see-through parts show.
    pub transparency_grid: bool,
    /// One texture, updated in place with each new picture.
    texture: Option<TextureHandle>,
    /// The decoded picture on screen, before its look (the Color panel's scopes draw the grade themselves).
    shown: Option<Arc<Frame>>,
    /// What the texture holds: `shown`, or `shown` with its clip's look drawn on it.
    drawn: Option<Arc<Frame>>,
    /// Draws clips' looks on a thread of its own (made with the window's waker on first use).
    looks: Option<super::look_worker::LookWorker>,
    /// Draws full frames (several layers, transitions, blend modes) on a thread of its own.
    program: Option<super::program::Program>,
    /// The project the full frames are drawn from, and its change number.
    project_copy: super::program::ProjectCopy,
    /// Where the texture was last drawn and how strongly, so it stays on screen while the next frame is drawn.
    placed: Option<(Rect, f32)>,
    /// The texture holds a full frame (from `program`), not one clip's picture.
    texture_is_full: bool,
    /// The last full frame, kept while it is on screen (a frame on the graphics card is shown from there).
    full: Option<Arc<super::program::Drawn>>,
    /// The picture asked for and since when, while it hasn't come.
    waiting: Option<(PathBuf, Time, Instant)>,
    files: widgets::FileCheck,
    pub quality: PreviewQuality,
    /// The playback readout (frames per second, dropped frames) over the picture.
    pub show_stats: bool,
    /// The monitor's view (monitor_view.rs): zoom (None: fit) and where it is panned, before/after, overlays.
    pub zoom: Option<f32>,
    pan: egui::Vec2,
    pub compare: super::monitor_view::Compare,
    pub before_shows: super::monitor_view::Before,
    /// Where the split line is, a share of the frame's width (None: the middle).
    pub split: Option<f32>,
    pub safe_margins: bool,
    pub guides: bool,
    /// A tall site whose covered areas are shaded over the picture.
    pub safe_site: Option<editor_core::platform_presets::SocialPlatform>,
    /// The selected clip's picture for "before", what it was made from (the decoded frame, and a key of the clip's
    /// effects and masks and of what "before" shows), and its texture.
    before: Option<(Arc<Frame>, u64, TextureHandle)>,
    stats: PlaybackStats,
    /// Automatic quality made adaptive (editor_core::adaptive_preview): a level down while playing drops frames, back
    /// up after a calm stretch.
    adaptive: Adaptive,
    /// Files played instead of the originals: ready proxies (set by the editor screen each frame).
    pub proxies: std::collections::HashMap<editor_core::Id, PathBuf>,
    /// The render cache's file for the playhead's time, played instead of drawing the layers (set each frame).
    pub cached: Option<crate::render_cache::Cached>,
    /// A rendered file as a timeline of its own (one clip over its stretch), for drawing its pictures that stay on
    /// the graphics card: made once per file.
    cached_timeline: Option<(PathBuf, ProgramTimeline)>,
    /// The picture on screen is the playhead's own frame (not one repeated while the right one is drawn).
    on_time: bool,
    /// `DESTINOVA_PROFILE_PLAYBACK=<seconds>`: plays from the start, prints the readout and quits.
    profile: Profiling,
    /// While profiling playback: every frame shown (`ShownLog`).
    shown_log: ShownLog,
    /// Files whose small scrubbing pictures were asked for (`FrameServer::warm`), once each.
    warmed: std::collections::HashSet<PathBuf>,
}

#[derive(Clone, Copy, Default)]
enum Profiling {
    #[default]
    Unchecked,
    Off,
    /// For this many seconds, not started yet.
    Waiting(f64),
    Running(Instant, f64),
}

/// How smoothly the preview plays: new pictures shown against the frames the playhead passed.
#[derive(Default)]
pub struct PlaybackStats {
    /// Where the playhead was when playing began.
    since: Option<Time>,
    /// When each new picture of the last second or so was shown.
    shown: VecDeque<Instant>,
    /// New pictures shown since playing began.
    count: u64,
    /// Frames the playhead passed without a new picture for them, since playing began.
    pub dropped: u64,
    /// Frames whose own picture never came while the sound was in them (an earlier one stayed on screen).
    pub late: u64,
    /// The frame the sound is in, and whether its picture has been on screen.
    current: Option<(i64, bool)>,
}

impl PlaybackStats {
    /// Called every time the preview is drawn: `new_picture` when a picture not shown before is.
    pub fn update(&mut self, playing: bool, playhead: Time, frame: Time, new_picture: bool, now: Instant) {
        if !playing { self.since = None; self.current = None; return; }
        if self.since.is_none() {
            self.count = 0;
            self.late = 0;
            self.shown.clear();
        }
        let from = *self.since.get_or_insert(playhead);
        if new_picture { self.count += 1; self.shown.push_back(now); }
        while self.shown.front().is_some_and(|t| now.duration_since(*t) > Duration::from_secs(1)) { self.shown.pop_front(); }
        let passed = if frame.0 > 0 { ((playhead - from).0.max(0) / frame.0) as u64 } else { 0 };
        self.dropped = passed.saturating_sub(self.count);
    }

    /// Called with `update` while playing: whether the picture on screen is the playhead's own frame. A frame the
    /// sound leaves without its picture having been shown counts as late.
    pub fn note_on_time(&mut self, playhead: Time, frame: Time, on_time: bool) {
        if frame.0 <= 0 || self.since.is_none() { return; }
        let index = playhead.0.div_euclid(frame.0);
        match &mut self.current {
            Some((i, got)) if *i == index => *got |= on_time,
            Some((_, got)) => {
                if !*got { self.late += 1; }
                self.current = Some((index, on_time));
            }
            None => self.current = Some((index, on_time)),
        }
    }

    /// New pictures a second, over the last second.
    pub fn fps(&self) -> f64 {
        match (self.shown.front(), self.shown.back()) {
            (Some(a), Some(b)) if self.shown.len() > 1 => (self.shown.len() - 1) as f64 / b.duration_since(*a).as_secs_f64().max(1e-3),
            _ => 0.0,
        }
    }

    pub fn playing(&self) -> bool { self.since.is_some() }
}

/// The adaptive preview's policy and when it was last told how playing went.
#[derive(Default)]
struct Adaptive {
    policy: editor_core::adaptive_preview::AdaptivePreviewPolicy,
    clock: Option<Instant>,
    last: Option<Instant>,
    playing: bool,
}

impl Adaptive {
    /// Called every draw: playing starting and stopping, and once a second while playing a measurement.
    /// `render_times` gives how long the full frames drawn since it was last called took (average and slowest, in
    /// milliseconds; None when none was: a single picture is only decoded, which frames skipped tell of).
    fn update(&mut self, stats: &PlaybackStats, playing: bool, rate: f64, now: Instant,
              mut render_times: impl FnMut() -> Option<(f64, f64)>) {
        let seconds = now.duration_since(*self.clock.get_or_insert(now)).as_secs_f64();
        match (playing, self.playing) {
            (true, false) => {
                self.policy.playback_started(seconds);
                self.last = Some(now);
                // Frames drawn while paused or scrubbing don't count.
                render_times();
            }
            (false, true) => self.policy.playback_stopped(),
            _ => {}
        }
        self.playing = playing;
        if !playing || self.last.is_some_and(|l| now.duration_since(l) < Duration::from_secs(1)) { return; }
        self.last = Some(now);
        let (average, slowest) = render_times().unwrap_or((0.0, 0.0));
        let sample = editor_core::adaptive_preview::PlaybackSample {
            frames_per_second: stats.fps(), target_frames_per_second: rate, average_render_milliseconds: average,
            slowest_render_milliseconds: slowest, dropped_frames: stats.dropped as i64, frames_drawn: stats.count as i64,
        };
        self.policy.observe(&sample, seconds);
    }
}

/// What the preview shows at a time: the topmost picture (video or still) and the titles above it, lowest first.
pub struct Layers<'a> {
    pub picture: Option<&'a Clip>,
    pub titles: Vec<&'a Clip>,
}

pub fn layers_at(project: &Project, t: Time) -> Layers<'_> {
    let mut titles = vec![];
    // Video tracks are listed lowest first, so the search goes from the top down.
    for track in project.tracks.iter().filter(|tr| tr.kind == TrackKind::Video && !tr.hidden).rev() {
        let Some(clip) = track.clip_at(t) else { continue };
        let kind = project.media_item(clip.media_id).map(|m| m.kind);
        if kind == Some(MediaKind::Title) {
            titles.push(clip);
            continue;
        }
        titles.reverse();
        return Layers { picture: Some(clip), titles };
    }
    titles.reverse();
    Layers { picture: None, titles }
}

/// How see-through a clip is at a time: its (keyframed) opacity, faded in at its start and out at its end, as the
/// export draws it.
pub fn clip_alpha(clip: &Clip, t: Time) -> f32 { crate::export::plan::strength(clip, t) as f32 }

/// Where a picture of size `w`×`h` goes in the frame `area`, by the clip's fit and position.
pub fn place_picture(area: Rect, w: f32, h: f32, transform: &editor_core::ClipTransform) -> Rect {
    let (aw, ah) = (area.width(), area.height());
    let size = match transform.fit {
        FitMode::Stretch => egui::vec2(aw, ah),
        FitMode::Fill => { let s = (aw / w).max(ah / h); egui::vec2(w * s, h * s) }
        FitMode::Fit | FitMode::Original => { let s = (aw / w).min(ah / h); egui::vec2(w * s, h * s) }
    } * transform.scale as f32;
    let centre = area.center() + egui::vec2(transform.x as f32 * aw, transform.y as f32 * ah);
    Rect::from_center_size(centre, size)
}

/// What the quality box says: a short label ("Auto 70% · proxy · 12 dropped") and, for its tooltip, why.
pub fn quality_indicator(quality: PreviewQuality, scale: f64, reason: editor_core::adaptive_preview::AdaptiveReason, proxies_in_use: bool,
                         playing: bool, dropped: u64) -> (String, String) {
    use editor_core::adaptive_preview::AdaptiveReason as R;
    let lowered = quality == PreviewQuality::Automatic && scale < 0.995;
    let mut label = match quality {
        PreviewQuality::Automatic if lowered => format!("Auto {:.0}%", scale * 100.0),
        q => q.title().to_string(),
    };
    let mut why = match quality {
        PreviewQuality::Automatic if lowered => format!("Automatic quality is drawing at {:.0}% of the usual size{}.", scale * 100.0, match reason {
            R::DroppedFrames => ", because frames were skipped while playing",
            R::SlowFrames => ", because frames took too long to draw",
            R::Heat => ", because the computer is hot",
            R::LowPower => ", because power saving is on",
            R::Memory => ", because memory is short",
            _ => "",
        }),
        PreviewQuality::Automatic => "Automatic quality draws as sharp as the monitor shows, and gets smaller by itself if playing struggles.".to_string(),
        q => format!("The preview is fixed at {} of the project's size.", q.title()),
    };
    if proxies_in_use {
        label.push_str(" · proxy");
        why.push_str(" Smaller proxy files stand in for the originals while you edit; exports use the originals.");
    }
    if playing && dropped > 0 {
        label.push_str(&format!(" · {dropped} dropped"));
        why.push_str(&format!(" {dropped} frame{} skipped since playing began.", if dropped == 1 { " was" } else { "s were" }));
    }
    why.push_str(" Click to change it. Exports are always full quality.");
    (label, why)
}

impl Preview {
    /// The quality box's label and tooltip for what the preview is doing now.
    pub fn quality_status(&self, quality: PreviewQuality) -> (String, String) {
        quality_indicator(quality, self.adaptive.policy.scale(), self.adaptive.policy.reason(), !self.proxies.is_empty(), self.stats.playing(), self.stats.dropped)
    }

    /// The widest picture to ask for: the quality's, and for Automatic smaller while playing struggles.
    fn max_width(&self, project_width: i64, shown: f32) -> u32 {
        let width = self.quality.max_width(project_width, shown);
        if self.quality != PreviewQuality::Automatic { return width; }
        // On the decoders' steps: the full frame's canvas then keeps its size while the window is resized.
        crate::media::width_step(((width as f64 * self.adaptive.policy.scale()).round() as u32).max(64)).min(project_width.clamp(64, 8192) as u32)
    }


    /// The picture on screen (for the Color panel's scopes).
    pub fn shown_frame(&self) -> Option<Arc<Frame>> { self.shown.clone().filter(|f| f.card.is_none() && !f.rgba.is_empty()) }

    /// Gives where the project's frame is drawn (for what is drawn over the picture).
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer) -> Rect {
        let full = ui.available_rect_before_wrap();
        let screen = Rect::from_min_max(full.min, egui::pos2(full.max.x, full.max.y - TRANSPORT_HEIGHT));
        let settings = editor.project().settings;
        use super::monitor_view::{self as view, Compare};
        let frame_px = egui::vec2(settings.width.max(1) as f32, settings.height.max(1) as f32);
        let room = screen.shrink(12.0);
        // Side by side: "before" takes the left half, the program the right.
        let (before_room, room) = if self.compare == Compare::SideBySide && self.before_clip(editor).is_some() {
            let (l, r) = view::halves(room);
            (Some(l), r)
        } else { (None, room) };
        let ppp = ui.ctx().pixels_per_point();
        // The wheel over the picture zooms around the pointer (out past the fitted size is the fit again).
        if let Some(pointer) = ui.input(|i| i.pointer.hover_pos()).filter(|p| screen.contains(*p) && ui.rect_contains_pointer(screen)) {
            let wheel = ui.input(|i| i.raw_scroll_delta.y);
            if wheel != 0.0 {
                let (zoom, pan) = view::zoom_at(frame_px, room, self.zoom, ppp, self.pan, pointer, (wheel / 400.0).exp());
                self.zoom = zoom;
                self.pan = pan;
                ui.ctx().request_repaint();
            }
        }
        // Zoomed in, the middle button pans (as the hand in Premiere's monitor).
        if self.zoom.is_some() {
            let pan_drag = ui.interact(screen, ui.id().with("monitor-pan"), egui::Sense::drag());
            if pan_drag.dragged_by(egui::PointerButton::Middle) { self.pan += pan_drag.drag_delta(); }
        } else { self.pan = egui::Vec2::ZERO; }
        let size = view::frame_rect(frame_px, room, self.zoom, ppp, egui::Vec2::ZERO).size();
        self.pan = view::clamp_pan(self.pan, size, room);
        let area = view::frame_rect(frame_px, room, self.zoom, ppp, self.pan);
        let painter = ui.painter_at(screen);
        painter.rect_filled(screen, 0, theme::MONITOR);
        // The frame's edge, so a dark picture still shows where it ends.
        painter.rect_stroke(area.expand(1.0), 0, egui::Stroke::new(1.0_f32, theme::SURFACE), egui::StrokeKind::Outside);
        if self.transparency_grid { super::monitor_guides::checkerboard(&painter, area); } else { painter.rect_filled(area, 0, Color32::BLACK); }
        self.profile_step(editor);
        let on_screen = |p: &Self| (p.full.as_ref().map(Arc::as_ptr), p.drawn.as_ref().map(Arc::as_ptr));
        let before = on_screen(self);
        let started = std::time::Instant::now();
        self.picture(ui, &painter, area, editor, frames);
        self.own_ms = self.own_ms * 0.9 + started.elapsed().as_secs_f64() * 1000.0 * 0.1;
        let new_picture = on_screen(self) != before;
        // Before and after, then the overlays, over the picture.
        self.draw_before(ui, &painter, area, before_room, editor, frames);
        if let Some(site) = self.safe_site {
            let size = (editor.project().settings.width, editor.project().settings.height);
            view::draw_site_zones(&painter, area, site, size);
        }
        if self.safe_margins { view::draw_safe_margins(&painter, area); }
        if self.guides { view::draw_guides(&painter, area); }
        // While zoomed: the zoom in the top left corner; double-click it (or the middle button) to fit again.
        if let Some(z) = self.zoom {
            let text = format!("{:.0}%", z * 100.0);
            let galley = painter.layout_no_wrap(text, theme::timecode(theme::SMALL_SIZE), *theme::TEXT);
            let chip = Rect::from_min_size(screen.min + egui::vec2(8.0, 8.0), galley.size() + egui::vec2(12.0, 6.0));
            let r = ui.interact(chip, ui.id().with("monitor-zoom-chip"), egui::Sense::click());
            painter.rect_filled(chip, theme::RADIUS, Color32::from_black_alpha(if r.hovered() { 220 } else { 160 }));
            painter.galley(chip.min + egui::vec2(6.0, 3.0), galley, *theme::TEXT);
            let r = r.on_hover_text("Zoom: the wheel over the picture zooms, the middle button pans. Double-click here to fit");
            let middle = ui.input(|i| i.pointer.button_double_clicked(egui::PointerButton::Middle)) && ui.rect_contains_pointer(screen);
            if r.double_clicked() || middle { self.zoom = None; self.pan = egui::Vec2::ZERO; }
        }
        let frame = editor.project().frame();
        self.stats.update(editor.is_playing(), editor.playhead(), frame, new_picture, Instant::now());
        if editor.is_playing() { self.stats.note_on_time(editor.playhead(), frame, self.on_time); }
        let program = &self.program;
        self.adaptive.update(&self.stats, editor.is_playing(), editor.project().settings.frame_rate.per_second(), Instant::now(),
                             || program.as_ref().and_then(|p| p.take_render_times()));
        if self.show_stats { self.stats_overlay(&painter, screen, editor); }
        let transport = Rect::from_min_max(egui::pos2(full.min.x, screen.max.y), full.max);
        ui.painter().rect_filled(transport, 0, theme::SURFACE);
        ui.painter().hline(transport.x_range(), transport.min.y + 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        self.settings_slot = Some(transport_ui(ui, transport, editor));
        ui.advance_cursor_after_rect(full);
        area
    }

    fn picture(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, editor: &Editor, frames: &FrameServer) {
        let project = editor.project();
        // While playing, the picture is the one of the frame the sound is in: the same frame is shown until the sound
        // moves on to the next (repeated rather than drawn again), and one the sound has passed is never shown.
        let t = if editor.is_playing() { project.settings.frame_rate.floor(editor.playhead()) } else { editor.playhead() };
        self.on_time = true;
        if project.is_empty() {
            painter.text(area.center(), Align2::CENTER_CENTER, "Import media to begin", FontId::proportional(16.0), *theme::TEXT_DIM);
            return;
        }
        let playing = editor.is_playing();
        let width = self.max_width(project.settings.width, area.width() * ui.ctx().pixels_per_point());
        // A rendered stretch plays its file as one plain picture; until its picture is decoded, the layers are drawn.
        if let Some(cached) = self.cached.clone() {
            if let Some(frame) = frames.frame(&cached.file, cached.offset, playing, width) {
                self.waiting = None;
                if frame.card.is_none() {
                    self.show_whole(ui, painter, area, frame);
                } else {
                    // Its picture stays on the graphics card (the window can't upload it): drawn by the program
                    // monitor's renderer as one plain clip of the file, on the card.
                    let timeline = self.cached_timeline(project, &cached);
                    let mut fetch = |path: &std::path::Path, source: Time, _: MediaKind| frames.frame(path, source, playing, width);
                    let layers = super::program::build_layers(&timeline.0, &timeline.1, t, std::path::Path::new(""), false, &mut fetch);
                    self.draw_full(ui, painter, area, editor, t, layers, timeline, width);
                }
                if !cfg!(windows) {
                    for title in layers_at(project, t).titles { draw_title(painter, area, title, clip_alpha(title, t)); }
                }
                return;
            }
        }
        let (copy, timeline, change) = self.project_copy.of(project);
        let folder = editor.media_folder();
        // Titles are drawn into the picture by Windows' text engine; elsewhere the window draws them on top.
        let titles_inside = cfg!(windows);
        // Ready proxies stand in for their files (the layers keep the originals' paths, which the drawer asks for).
        let proxy_of: std::collections::HashMap<PathBuf, PathBuf> = self.proxies.iter()
            .filter_map(|(id, proxy)| Some((editor.media_path(project.media_item(*id)?), proxy.clone()))).collect();
        let file = |path: &std::path::Path| proxy_of.get(path).cloned().unwrap_or_else(|| path.to_path_buf());
        // Which way the frame is drawn decides the size its pictures are decoded at: a full frame drawn at half size
        // while playing needs them no bigger (an effect on a picture costs as much as its pixels).
        let simple = super::program::is_simple(&super::program::build_layers(&copy, &timeline, t, &folder, titles_inside,
            &mut |_: &std::path::Path, _: Time, _: MediaKind| None));
        let decode_width = if simple || !playing { width } else { canvas_for(&copy, true, width).width };
        let mut fetch = |path: &std::path::Path, source: Time, _: MediaKind| frames.frame(&file(path), source, playing, decode_width);
        let layers = super::program::build_layers(&copy, &timeline, t, &folder, titles_inside, &mut fetch);
        // A video shown for the first time: small pictures through it are made in the background, so scrubbing
        // anywhere in it shows one at once.
        for l in layers.iter().filter(|l| l.kind == MediaKind::Video) {
            let Some(path) = l.path.as_deref().map(&file) else { continue };
            if self.warmed.insert(path.clone()) {
                if let Some(item) = project.media_item(l.clip.media_id) { frames.warm(&path, item.duration); }
            }
        }
        if playing {
            // Every layer's next clip gets ready before its cut.
            for l in &layers { prefetch_next(project, editor, frames, &l.clip, t, decode_width); }
        }
        if layers.is_empty() {
            self.waiting = None;
        } else if super::program::is_simple(&layers) {
            let clip = layers[0].clip.clone();
            self.draw_clip(ui, painter, area, editor, frames, &clip, t);
        } else {
            let now = if playing { layers.clone() } else { vec![] };
            self.draw_full(ui, painter, area, editor, t, layers, (copy.clone(), timeline.clone(), change), width);
            if playing {
                // The next few frames, drawn ahead from what reading ahead has decoded (nothing is asked of the
                // decoders for them), so each is ready when the sound gets there.
                let mut cached = |path: &std::path::Path, source: Time, _: MediaKind| frames.cached(&file(path), source, decode_width);
                self.draw_ahead(editor, t, (copy, timeline, change), width, titles_inside, &now, &mut cached);
            }
        }
        if !titles_inside {
            for title in layers_at(project, t).titles { draw_title(painter, area, title, clip_alpha(title, t)); }
        }
    }

    /// A rendered file as a project of its own: the project's size and rate, one clip of the file over the stretch
    /// it was rendered for (so the file's time is the stretch's).
    fn cached_timeline(&mut self, project: &Project, cached: &crate::render_cache::Cached) -> ProgramTimeline {
        if let Some((file, made)) = &self.cached_timeline {
            if *file == cached.file && made.0.settings == project.settings {
                return made.clone();
            }
        }
        let mut p = Project::new("Rendered");
        p.settings = project.settings;
        let mut item = editor_core::MediaItem::new("rendered", MediaKind::Video, &cached.file.to_string_lossy(), cached.unit.duration);
        (item.width, item.height) = (project.settings.width, project.settings.height);
        let clip = editor_core::Clip::new(item.id, cached.unit.start, cached.unit.duration);
        p.tracks[0].clips.push(clip);
        p.media.push(item);
        let timeline = Arc::new(crate::export::plan::Timeline::new(&p));
        // Not a number the editor's project changes give (they count up from 0).
        let change = u64::MAX - (cached.unit.start.0 as u64 & 0xffff_ffff);
        let made = (Arc::new(p), timeline, change);
        self.cached_timeline = Some((cached.file.clone(), made.clone()));
        made
    }

    /// Several layers, a transition, a blend mode or a turn: the whole frame drawn as the export draws it, on its
    /// own thread. Until it is ready the picture already on screen stays. While playing it is drawn at half size
    /// so it keeps up.
    #[allow(clippy::too_many_arguments)]
    fn draw_full(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, editor: &Editor, t: Time,
                 layers: Vec<super::program::LayerInput>,
                 (project, timeline, change): (Arc<Project>, Arc<crate::export::plan::Timeline>, u64), width: u32) {
        use super::program::{Key, Program, Scene, Shown};
        let canvas = canvas_for(&project, editor.is_playing(), width);
        // A layer still waiting for its exact picture: look again shortly (the decoders also wake the window).
        let exact = layers.iter().all(|l| l.path.is_none() || l.kind == MediaKind::Image
            || l.picture.as_ref().is_some_and(|f| (f.time - l.clip.source_time(t)).0.abs() <= project.frame().0));
        if exact { self.waiting = None; } else { ui.ctx().request_repaint_after(POLL); }
        let key = Key::new(t, change, canvas, &layers);
        let ctx = ui.ctx().clone();
        let program = self.program.get_or_insert_with(|| Program::new(Arc::new(move || ctx.request_repaint())));
        let folder = editor.media_folder();
        let read_back = !editor.is_playing();
        let expected = super::program::made_from(&layers);
        let shown = program.show(key, move || Scene { project, timeline, folder, layers, canvas, time: t, read_back });
        if let (Shown::Ready(d), Profiling::Running(at, _)) = (&shown, &self.profile) {
            self.shown_log.note(t, at.elapsed(), d, &expected);
        }
        // Not drawn yet: while playing, the newest frame before it stands in (repeated, counted late).
        let shown = match shown {
            Shown::Drawing if editor.is_playing() => match program.latest_before(&key) {
                Some(d) => { self.on_time = false; Shown::Ready(d) }
                None => Shown::Drawing,
            },
            other => other,
        };
        let stand_in = !self.on_time;
        if let Shown::Ready(drawn) = shown {
            if !self.full.as_ref().is_some_and(|d| Arc::ptr_eq(d, &drawn)) {
                // Drawn on the window's graphics card: shown from there. Otherwise uploaded.
                if let (None, Some(frame)) = (&drawn.card, &drawn.frame) {
                    let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
                    match &mut self.texture {
                        Some(tex) => tex.set(image, TextureOptions::LINEAR),
                        None => self.texture = Some(ui.ctx().load_texture("preview", image, TextureOptions::LINEAR)),
                    }
                    self.drawn = Some(frame.clone());
                }
                if let Some(frame) = &drawn.frame { self.shown = Some(frame.clone()); }
                super::program::set_shown_scopes(drawn.scopes.clone());
                self.full = Some(drawn);
                self.texture_is_full = true;
            }
            self.placed = Some((area, 1.0));
            self.on_time = !stand_in;
        } else {
            self.on_time = false;
        }
        self.draw_texture(painter, area);
    }

    /// While playing: has the frames after `t` drawn on the program monitor's thread when it has nothing more
    /// pressing, from pictures already decoded. Stops at the first frame whose pictures aren't decoded yet.
    #[allow(clippy::too_many_arguments)]
    fn draw_ahead(&mut self, editor: &Editor, t: Time,
                  (project, timeline, change): (Arc<Project>, Arc<crate::export::plan::Timeline>, u64), width: u32,
                  titles_inside: bool, now: &[super::program::LayerInput], cached: &mut super::program::Fetch) {
        use super::program::{Key, Scene};
        let Some(program) = self.program.as_mut() else { return };
        let canvas = canvas_for(&project, true, width);
        let folder = editor.media_folder();
        let frame = project.frame();
        // Files with a picture now must have theirs ahead too; one that has none (missing, not decodable) is drawn
        // without it either way.
        let decoding: std::collections::HashSet<PathBuf> = now.iter().filter(|l| l.picture.is_some())
            .filter_map(|l| l.path.clone()).collect();
        for k in 1..=AHEAD_FRAMES {
            let at = t + Time(frame.0 * k);
            if at >= project.duration() { break; }
            let layers = super::program::build_layers(&project, &timeline, at, &folder, titles_inside, cached);
            if layers.iter().any(|l| l.picture.is_none() && l.path.as_ref().is_some_and(|p| decoding.contains(p))) { break; }
            let key = Key::new(at, change, canvas, &layers);
            let (p, tl, f) = (project.clone(), timeline.clone(), folder.clone());
            program.prepare(key, move || Scene { project: p, timeline: tl, folder: f, layers, canvas, time: at, read_back: false });
        }
    }

    /// A picture that is the whole frame (a rendered file's), uploaded and drawn over the frame's area.
    fn show_whole(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, frame: Arc<Frame>) {
        if !self.drawn.as_ref().is_some_and(|d| Arc::ptr_eq(d, &frame)) || self.texture_is_full {
            let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
            match &mut self.texture {
                Some(tex) => tex.set(image, TextureOptions::LINEAR),
                None => self.texture = Some(ui.ctx().load_texture("preview", image, TextureOptions::LINEAR)),
            }
            self.drawn = Some(frame.clone());
            self.texture_is_full = false;
        }
        self.shown = Some(frame);
        self.placed = Some((area, 1.0));
        self.draw_texture(painter, area);
    }

    /// The picture on screen now, fitted in `room` (the Program output on a second display): the same texture the
    /// Program monitor shows, black when there is none yet.
    pub fn draw_output(&self, painter: &egui::Painter, room: Rect, frame_size: egui::Vec2) {
        let card = self.full.as_ref().filter(|_| self.texture_is_full).and_then(|d| d.card.as_ref()).map(|c| c.id);
        let Some(id) = card.or(self.texture.as_ref().map(|t| t.id())) else { return };
        let uv = Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0));
        painter.image(id, super::program_output::fit(frame_size, room), uv, Color32::WHITE);
    }

    /// The selected clip, if it plays at the playhead and has a picture of its own (for before/after).
    fn before_clip(&self, editor: &Editor) -> Option<Clip> {
        let c = editor.selected_clip()?;
        let p = editor.project();
        let kind = p.media_item(c.media_id)?.kind;
        (matches!(kind, MediaKind::Video | MediaKind::Image) && c.range().contains(editor.playhead())).then(|| c.clone())
    }

    /// "Before": the selected clip's picture without its colour (its effects and masks drawn), or as it comes from
    /// its file, fitted in the left half (side by side) or over the picture left of the split line, which can be
    /// dragged. Nothing when no clip is chosen.
    fn draw_before(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, side: Option<Rect>, editor: &Editor, frames: &FrameServer) {
        use super::monitor_view::{self as view, Compare};
        if self.compare == Compare::Off { self.before = None; return; }
        let Some(clip) = self.before_clip(editor) else { return };
        let p = editor.project();
        let Some(item) = p.media_item(clip.media_id) else { return };
        let path = self.proxies.get(&item.id).cloned().unwrap_or_else(|| editor.media_path(item));
        let width = self.max_width(p.settings.width, area.width() * ui.ctx().pixels_per_point());
        let t = clip.source_time(editor.playhead());
        // Without its colour: the clip's effects and masks drawn on the frame as the export draws them (the frame
        // changes with the playhead, and keyframed effects with it).
        let plain = (self.before_shows == view::Before::WithoutColor).then(|| {
            let mut c = clip.clone();
            c.color = serde_json::json!({});
            c
        });
        let key = {
            use std::hash::{Hash, Hasher};
            let mut h = std::collections::hash_map::DefaultHasher::new();
            if let Some(c) = &plain { (c.effects.len(), serde_json::to_string(&c.effects).ok(), serde_json::to_string(&c.masks).ok(), editor.playhead().0).hash(&mut h); }
            h.finish()
        };
        if let Some(frame) = frames.frame(&path, t, editor.is_playing(), width).filter(|f| f.card.is_none() && !f.rgba.is_empty()) {
            if !self.before.as_ref().is_some_and(|(f, k, _)| Arc::ptr_eq(f, &frame) && *k == key) {
                let mut rgba = frame.rgba.to_vec();
                if let Some(c) = &plain {
                    let luts = crate::render::lut::LutLibrary::new(None);
                    let shown = (p.settings.width.max(1) as u32, p.settings.height.max(1) as u32);
                    crate::render::process_rgba(&mut rgba, frame.width, frame.height, c, editor.playhead(), shown, 1.0, &luts);
                }
                let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &rgba);
                match self.before.take() {
                    Some((_, _, mut tex)) => { tex.set(image, TextureOptions::LINEAR); self.before = Some((frame, key, tex)); }
                    None => { let tex = ui.ctx().load_texture("preview-before", image, TextureOptions::LINEAR); self.before = Some((frame, key, tex)); }
                }
            }
        }
        let Some((frame, _, tex)) = &self.before else { return };
        let full_uv = Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0));
        let picture = egui::vec2(frame.width as f32, frame.height as f32);
        match side {
            Some(left) => {
                let at = view::fit(picture, left);
                painter.rect_filled(left, 0, Color32::BLACK);
                painter.image(tex.id(), at, full_uv, Color32::WHITE);
                view::tag(painter, left.min, "Before", true);
                view::tag(painter, egui::pos2(area.max.x, area.min.y), "After", false);
            }
            None => {
                // Split: left of the line the clip before, right of it after. The line is dragged sideways.
                let at = view::fit(picture, area);
                let x = view::split_x(area, self.split);
                let left = Rect::from_min_max(area.min, egui::pos2(x, area.max.y));
                painter.with_clip_rect(left).rect_filled(left, 0, Color32::BLACK);
                painter.with_clip_rect(left).image(tex.id(), at, full_uv, Color32::WHITE);
                let grip = Rect::from_center_size(egui::pos2(x, area.center().y), egui::vec2(14.0, area.height()));
                let r = ui.interact(grip, ui.id().with("compare-split"), egui::Sense::drag())
                    .on_hover_cursor(egui::CursorIcon::ResizeHorizontal)
                    .on_hover_text("Drag to move the line between before and after; double-click to centre it");
                r.widget_info(|| egui::WidgetInfo::slider(true, self.split.unwrap_or(0.5) as f64, "Before and after split"));
                if let Some(p) = r.interact_pointer_pos().filter(|_| r.dragged()) { self.split = Some(view::split_share(area, p.x)); }
                if r.double_clicked() { self.split = None; }
                let x = view::split_x(area, self.split);
                let strong = r.hovered() || r.dragged();
                painter.vline(x, area.y_range(), egui::Stroke::new(if strong { 2.5_f32 } else { 1.5 }, Color32::WHITE));
                painter.circle(egui::pos2(x, area.center().y), 7.0, Color32::from_black_alpha(170), egui::Stroke::new(1.5_f32, Color32::WHITE));
                view::tag(painter, area.min, "Before", true);
                view::tag(painter, egui::pos2(area.max.x, area.min.y), "After", false);
            }
        }
    }

    /// The texture where it was last placed.
    fn draw_texture(&self, painter: &egui::Painter, area: Rect) {
        let Some((rect, alpha)) = self.placed else { return };
        let card = self.full.as_ref().filter(|_| self.texture_is_full).and_then(|d| d.card.as_ref()).map(|c| c.id);
        let Some(id) = card.or(self.texture.as_ref().map(|t| t.id())) else { return };
        let uv = Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0));
        painter.with_clip_rect(area).image(id, rect, uv, Color32::WHITE.gamma_multiply(alpha));
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_clip(&mut self, ui: &egui::Ui, painter: &egui::Painter, area: Rect, editor: &Editor, frames: &FrameServer, clip: &Clip, t: Time) {
        let project = editor.project();
        let Some(item) = project.media_item(clip.media_id) else { return };
        let path = self.proxies.get(&item.id).cloned().unwrap_or_else(|| editor.media_path(item));
        if !self.files.exists(&path) {
            self.waiting = None;
            // Low in the frame, so a title over it stays readable.
            let at = egui::pos2(area.center().x, area.max.y - area.height() * 0.18);
            // A dark card with a warning icon, the words and the file's name.
            let name = painter.layout_no_wrap(item.file_name.clone(), FontId::proportional(12.0), *theme::TEXT_DIM);
            let card = Rect::from_center_size(at, egui::vec2(name.size().x.max(150.0) + 64.0, 58.0));
            painter.rect_filled(card, theme::PANEL_RADIUS, Color32::from_rgba_unmultiplied(18, 22, 30, 225));
            painter.rect_stroke(card, theme::PANEL_RADIUS, egui::Stroke::new(1.0_f32, theme::AMBER.gamma_multiply(0.35)), egui::StrokeKind::Inside);
            let icon = egui::pos2(card.min.x + 26.0, card.center().y);
            painter.circle_filled(icon, 14.0, Color32::from_rgb(66, 50, 22));
            painter.text(icon, Align2::CENTER_CENTER, super::icons::ALERT, FontId::proportional(15.0), theme::AMBER);
            painter.text(egui::pos2(card.min.x + 50.0, card.center().y - 9.0), Align2::LEFT_CENTER, "Media missing", theme::bold(14.0), *theme::TEXT);
            painter.galley(egui::pos2(card.min.x + 50.0, card.center().y + 2.0), name, *theme::TEXT_DIM);
            return;
        }
        let source = clip.source_time(t);
        let width = self.max_width(project.settings.width, area.width() * ui.ctx().pixels_per_point());
        // (A picture on the graphics card has no bytes to upload; with those on, this path isn't taken.)
        let frame = frames.frame(&path, source, editor.is_playing(), width).filter(|f| f.card.is_none());
        if editor.is_playing() { prefetch_next(project, editor, frames, clip, t, width); }
        let still = item.kind == MediaKind::Image;
        let good_enough = |f: &Frame| still || (f.time - source).0.abs() <= project.frame().0;
        match &frame {
            Some(f) if good_enough(f) => self.waiting = None,
            _ => {
                let key = (path.clone(), source);
                let since = match &self.waiting {
                    Some((p, s, at)) if (p, *s) == (&key.0, key.1) => *at,
                    _ => Instant::now(),
                };
                self.waiting = Some((key.0, key.1, since));
                if since.elapsed() < WAIT_LIMIT { ui.ctx().request_repaint_after(POLL); }
            }
        }
        let Some(frame) = frame else { self.on_time = false; self.draw_texture(painter, area); return };
        if !good_enough(&frame) { self.on_time = false; }
        self.shown = Some(frame.clone());
        // One picture the window draws itself: its scopes are measured from it (crate::ui::color::scopes_view).
        super::program::set_shown_scopes(None);
        // The clip's effects, colour and masks, drawn as the export draws them; until they are, the picture
        // already on screen stays (rather than a flash of the picture without its look).
        let ctx = ui.ctx().clone();
        let looks = self.looks.get_or_insert_with(|| super::look_worker::LookWorker::new(Arc::new(move || ctx.request_repaint())));
        let settings = project.settings;
        let original = if settings.width > 0 && item.width > 0 { item.width as f64 / settings.width as f64 } else { 0.0 };
        let size = (settings.width.max(1) as u32, settings.height.max(1) as u32);
        let hdr = crate::render::hdr::HdrSource::for_clip(project, clip, crate::render::hdr::screen_range(project));
        let subject = crate::render::look::SubjectRef::for_clip(project, clip);
        let show = match looks.look_of_hdr(clip, hdr, subject, &frame, t, size, original, &editor.media_folder()) {
            super::look_worker::Looked::Plain => Some(frame.clone()),
            super::look_worker::Looked::Ready(done) => Some(done),
            super::look_worker::Looked::Drawing => if self.texture.is_none() { Some(frame.clone()) } else { None },
        };
        if let Some(show) = show.filter(|f| !self.drawn.as_ref().is_some_and(|d| Arc::ptr_eq(d, f))) {
            let image = egui::ColorImage::from_rgba_unmultiplied([show.width as usize, show.height as usize], &show.rgba);
            match &mut self.texture {
                Some(tex) => tex.set(image, TextureOptions::LINEAR),
                None => self.texture = Some(ui.ctx().load_texture("preview", image, TextureOptions::LINEAR)),
            }
            self.drawn = Some(show);
            self.texture_is_full = false;
        }
        // A full frame still in the texture (a layer above just ended, and this picture's look is being drawn)
        // stays where it is until this one is ready.
        if !self.texture_is_full {
            let transform = crate::render::keyframes::transform_at(clip, t);
            let rect = place_picture(area, frame.width as f32, frame.height as f32, &transform);
            self.placed = Some((rect, crate::export::plan::strength(clip, t) as f32));
        }
        self.draw_texture(painter, area);
    }
}

/// While playing, about a second before a cut: has the next clip's first picture decoded on its own thread, so
/// the cut doesn't wait for a file to open and seek.
fn prefetch_next(project: &Project, editor: &Editor, frames: &FrameServer, clip: &Clip, t: Time, width: u32) {
    let lead = Time(Time::PER_SECOND);
    if clip.end() - t > lead { return; }
    let Some(track) = project.tracks.iter().find(|tr| tr.clips.iter().any(|c| c.id == clip.id)) else { return };
    let Some(next) = track.clips.iter().find(|c| c.start >= clip.end()) else { return };
    if next.start - clip.end() > lead { return; }
    let Some(item) = project.media_item(next.media_id) else { return };
    if item.kind != MediaKind::Video { return; }
    frames.prefetch(&editor.media_path(item), next.source_time(next.start), width);
}

impl Preview {
    /// `DESTINOVA_PROFILE_PLAYBACK=<seconds>` (best with `--demo-large`): plays from the start, and after that long
    /// prints the readout's numbers and quits.
    fn profile_step(&mut self, editor: &mut Editor) {
        if let Profiling::Unchecked = self.profile {
            self.profile = match std::env::var("DESTINOVA_PROFILE_PLAYBACK") {
                Ok(v) => Profiling::Waiting(v.parse().unwrap_or(10.0)),
                Err(_) => Profiling::Off,
            };
        }
        match self.profile {
            Profiling::Waiting(secs) if !editor.project().is_empty() => {
                editor.seek(Time::ZERO);
                if !editor.is_playing() { editor.toggle_play(); }
                self.profile = Profiling::Running(Instant::now(), secs);
            }
            Profiling::Running(at, secs) if at.elapsed().as_secs_f64() >= secs || !editor.is_playing() => {
                let m = crate::media::stats();
                let r = self.program.as_ref().and_then(|p| p.renderer());
                eprintln!("{}", self.shown_log.summary());
                eprintln!("playback: {:.1} s, {:.1} pictures a second ({:.2} fps project), {} dropped, {} late; preview's own work {:.1} ms a frame; decoding {:.0} fps ({:.1} ms a picture, {:.1} ms handing over), {} on the graphics chip, {} on the processor; full frames: {}",
                    at.elapsed().as_secs_f64(), self.stats.fps(), editor.project().settings.frame_rate.per_second(),
                    self.stats.dropped, self.stats.late, self.own_ms, m.decode_fps, m.read_ms, m.picture_ms, m.gpu_decoders, m.cpu_decoders,
                    r.map(|r| format!("{} {:.1} ms {}", r.name, r.last.as_secs_f64() * 1000.0, r.why.unwrap_or_default())).unwrap_or_else(|| "none".into()));
                std::process::exit(0);
            }
            _ => {}
        }
    }

    /// The readout in the picture's top-left corner: pictures a second, frames dropped since playing began, and the
    /// size pictures are decoded at.
    fn stats_overlay(&self, painter: &egui::Painter, screen: Rect, editor: &Editor) {
        let fps = editor.project().settings.frame_rate.per_second();
        let lines = if self.stats.playing() {
            let m = crate::media::stats();
            // Which renderer drew the last full frame (several layers, a look, a transition), and why not the card.
            let drawn = match self.program.as_ref().and_then(|p| p.renderer()) {
                Some(r) => format!("\nfull frames: {}, {:.1} ms{}{}", r.name, r.last.as_secs_f64() * 1000.0,
                    if r.pool.1 > 0 { format!(", {:.0} MB kept on the card ({} pictures)", r.pool.0 as f64 / 1_048_576.0, r.pool.1) } else { String::new() },
                    r.why.map(|w| format!("\n  ({w})")).unwrap_or_default()),
                None => String::new(),
            };
            format!("{:.1} / {:.2} fps\n{} dropped, {} late\n{:.1} ms a frame ({:.1} ms of it the preview's own work)\ndecoding {:.0} fps, {} ready ahead\na picture: {:.1} ms decoding, {:.1} ms handing over\n{} on the graphics chip, {} on the processor{drawn}",
                self.stats.fps(), fps, self.stats.dropped, self.stats.late,
                if self.stats.fps() > 0.0 { 1000.0 / self.stats.fps() } else { 0.0 }, self.own_ms,
                m.decode_fps, m.buffered, m.read_ms, m.picture_ms, m.gpu_decoders, m.cpu_decoders)
        } else {
            "Paused\nplay to measure".to_string()
        };
        // Automatic stepped down while playing struggled: how far.
        let scale = self.adaptive.policy.scale();
        let quality = if self.quality == PreviewQuality::Automatic && scale < 1.0 { format!("Automatic at {:.0} %", scale * 100.0) } else { self.quality.title().to_string() };
        let size = self.shown.as_ref().map(|f| format!("\n{}×{} · {quality}", f.width, f.height)).unwrap_or_default();
        let galley = painter.layout(format!("{lines}{size}"), FontId::monospace(10.5), *theme::TEXT, 320.0);
        let at = screen.min + egui::vec2(8.0, 8.0);
        painter.rect_filled(Rect::from_min_size(at, galley.size()).expand(5.0), 3, Color32::from_black_alpha(170));
        let colour = if self.stats.dropped > 0 && self.stats.playing() { theme::AMBER } else { *theme::TEXT };
        painter.galley(at, galley, colour);
    }
}

fn draw_title(painter: &egui::Painter, area: Rect, clip: &Clip, alpha: f32) {
    let Some(text) = clip.title_text() else { return };
    let look = clip.title.as_ref();
    let get = |key: &str| look.and_then(|l| l.get(key));
    let size = get("size").and_then(|v| v.as_f64()).unwrap_or(0.08).clamp(0.01, 1.0) as f32 * area.height();
    let colour = |v: Option<&serde_json::Value>, default: Color32| -> Color32 {
        let Some(v) = v else { return default };
        let c = |k: &str| (v.get(k).and_then(|x| x.as_f64()).unwrap_or(1.0).clamp(0.0, 1.0) * 255.0) as u8;
        Color32::from_rgba_unmultiplied(c("red"), c("green"), c("blue"), c("alpha"))
    };
    let fg = colour(get("color"), Color32::WHITE).gamma_multiply(alpha);
    let bg = colour(get("background"), Color32::TRANSPARENT).gamma_multiply(alpha);
    let (align, x) = match get("alignment").and_then(|v| v.as_str()) {
        Some("leading") | Some("left") => (egui::Align::LEFT, area.left() + area.width() * 0.06),
        Some("trailing") | Some("right") => (egui::Align::RIGHT, area.right() - area.width() * 0.06),
        _ => (egui::Align::Center, area.center().x),
    };
    let pos = egui::pos2(x + clip.transform.x as f32 * area.width(), area.center().y + clip.transform.y as f32 * area.height());
    let mut job = egui::text::LayoutJob::simple(text.to_string(), FontId::proportional(size), fg, area.width() * 0.9);
    job.halign = align;
    let galley = painter.layout_job(job);
    // Aligned text is laid out around x = 0 (left of it, centred on it or right of it), so the galley goes at the
    // anchor's x either way; only the height is centred here.
    let origin = egui::pos2(pos.x, pos.y - galley.size().y / 2.0);
    if bg.a() > 0 { painter.rect_filled(galley.rect.translate(origin.to_vec2()).expand(size * 0.25), size * 0.15, bg); }
    painter.with_clip_rect(area).galley(origin, galley, fg);
}

/// How the transport is laid out in the width there is.
#[derive(Clone, Copy, Debug, PartialEq)]
struct TransportFit {
    button: f32,
    gap: f32,
    timecode_size: f32,
    total: bool,
    centred: bool,
    /// The previous and next frame buttons (Left and Right arrows do the same).
    frame_steps: bool,
}

const PLAY_SIZE: f32 = 32.0;
const METER_WIDTH: f32 = 12.0;

impl TransportFit {
    const ALL: [TransportFit; 5] = [
        TransportFit { button: 28.0, gap: 4.0, timecode_size: 17.0, total: true, centred: true, frame_steps: true },
        TransportFit { button: 26.0, gap: 2.0, timecode_size: 16.0, total: false, centred: true, frame_steps: true },
        TransportFit { button: 24.0, gap: 2.0, timecode_size: 14.0, total: false, centred: false, frame_steps: true },
        TransportFit { button: 22.0, gap: 0.0, timecode_size: 12.0, total: false, centred: false, frame_steps: false },
        TransportFit { button: 20.0, gap: 0.0, timecode_size: 11.0, total: false, centred: false, frame_steps: false },
    ];

    fn controls_width(&self) -> f32 {
        let n = if self.frame_steps { 6.0 } else { 4.0 };
        n * self.drawn_button() + PLAY_SIZE + n * self.gap
    }

    /// A button's real width: at least the icon and the theme's button padding on both sides.
    fn drawn_button(&self) -> f32 { self.button.max(theme::ICON_SIZE + 1.0 + 16.0) }

    /// Undo, Redo, the sound meter and the room around them (the strip's padding and the space before the meter).
    fn right_width(&self) -> f32 { 2.0 * self.drawn_button() + 2.0 * self.gap + 6.0 + 10.0 + METER_WIDTH }

    /// Where the controls start, if this fits in `width` with a timecode `left` wide.
    fn place(&self, width: f32, left: f32) -> Option<f32> {
        // Room either side of the controls, so they never touch the timecode or Undo.
        let margin = 16.0;
        let controls = self.controls_width();
        let right = self.right_width();
        if self.centred {
            let x = (width - controls) / 2.0;
            (x >= left + margin && x + controls <= width - right - margin).then_some(x)
        } else {
            (left + margin + controls + margin + right <= width).then_some(left + margin)
        }
    }
}

/// The timecode at the left, the controls in the middle (or just after the timecode when narrow), Undo and Redo
/// and the sound level at the right. Narrower windows get smaller buttons, then lose the length of the project and
/// the frame step buttons, so it always fits.
/// The bar under the picture: the playhead's time at the left, the transport in the middle, the sound level and
/// room for the monitor's menus at the right (given back, for the panel to fill).
fn transport_ui(ui: &mut egui::Ui, rect: Rect, editor: &mut Editor) -> Rect {
    let rate = editor.project().settings.frame_rate;
    let end = editor.project().duration();
    let now = widgets::time_text(rate, editor.playhead());
    let total = format!(" / {}", widgets::time_text(rate, end));
    let measure = |text: &str, size: f32| ui.painter().layout_no_wrap(text.to_string(), FontId::monospace(size), Color32::WHITE).size().x;
    let mut chosen = (TransportFit::ALL[TransportFit::ALL.len() - 1], 0.0);
    for fit in TransportFit::ALL {
        let left = measure(&now, fit.timecode_size) + 8.0 + if fit.total { measure(&total, 11.0) } else { 0.0 };
        if let Some(x) = fit.place(rect.width(), left) { chosen = (fit, x); break; }
        chosen = (fit, left + 6.0);
    }
    let (fit, x) = chosen;

    let row = |r: Rect, ui: &mut egui::Ui| ui.new_child(egui::UiBuilder::new().max_rect(r).layout(egui::Layout::left_to_right(egui::Align::Center)));
    let mut left = row(rect.shrink2(egui::vec2(10.0, 0.0)), ui);
    let tc = left.label(RichText::new(now).font(theme::timecode(fit.timecode_size)).color(theme::ACCENT))
        .on_hover_text("Where the playhead is: hours, minutes, seconds and frames");
    tc.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Label, true, format!("Playhead at {}", widgets::time_text(rate, editor.playhead()))));
    if fit.total {
        left.add_space(-left.spacing().item_spacing.x);
        left.label(RichText::new(total).font(theme::timecode(11.0)).color(theme::TEXT_FAINT)).on_hover_text("The length of the project");
    }

    let controls = Rect::from_min_size(egui::pos2(rect.min.x + x, rect.min.y), egui::vec2(fit.controls_width(), rect.height()));
    let mut c = row(controls, ui);
    c.spacing_mut().item_spacing.x = fit.gap;
    let has_markers = !editor.project().markers.is_empty();
    let w = fit.button;
    if transport_button(&mut c, icons::SKIP_BACK, &super::shortcuts::tip("Go to the start", super::shortcuts::Action::GoToStart), true, w, *theme::TEXT).clicked() { editor.seek(Time::ZERO); }
    if transport_button(&mut c, icons::FIRST, &super::shortcuts::tip("Previous marker", super::shortcuts::Action::PreviousMarker), has_markers, w, *theme::TEXT).clicked() { editor.go_to_marker(false); }
    if fit.frame_steps && transport_button(&mut c, icons::LEFT, &super::shortcuts::tip("Previous frame", super::shortcuts::Action::FrameBack), true, w, *theme::TEXT).clicked() { editor.step_frames(-1); }
    if play_button(&mut c, editor.is_playing()).clicked() { editor.toggle_play(); }
    if fit.frame_steps && transport_button(&mut c, icons::RIGHT, &super::shortcuts::tip("Next frame", super::shortcuts::Action::FrameForward), true, w, *theme::TEXT).clicked() { editor.step_frames(1); }
    if transport_button(&mut c, icons::LAST, &super::shortcuts::tip("Next marker", super::shortcuts::Action::NextMarker), has_markers, w, *theme::TEXT).clicked() { editor.go_to_marker(true); }
    if transport_button(&mut c, icons::SKIP_FORWARD, &super::shortcuts::tip("Go to the end", super::shortcuts::Action::GoToEnd), true, w, *theme::TEXT).clicked() { editor.pause(); editor.seek(end); }

    let mut right = ui.new_child(egui::UiBuilder::new().max_rect(rect.shrink2(egui::vec2(10.0, 0.0))).layout(egui::Layout::right_to_left(egui::Align::Center)));
    right.spacing_mut().item_spacing.x = fit.gap;
    super::voice_over::meter(&mut right, &editor.meters(), egui::vec2(METER_WIDTH, 22.0));
    right.add_space(6.0);
    // Two buttons' room: Premiere keeps its monitor settings at this end of the bar (undo and redo are in the
    // Edit menu, Ctrl+Z and Ctrl+Shift+Z).
    let (slot, _) = right.allocate_exact_size(egui::vec2(2.0 * w + fit.gap, theme::CONTROL), egui::Sense::hover());
    slot
}

fn transport_button(ui: &mut egui::Ui, icon: &str, label: &str, enabled: bool, width: f32, colour: Color32) -> egui::Response {
    let r = ui.add_enabled(enabled, egui::Button::new(RichText::new(icon).size(theme::ICON_SIZE + 1.0).color(if enabled { colour } else { *theme::TEXT_FAINT }))
        .frame_when_inactive(false).corner_radius(width / 2.0).min_size(egui::vec2(width, width.max(theme::CONTROL))));
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, enabled, label));
    r.on_hover_text(label)
}

/// The round play button.
fn play_button(ui: &mut egui::Ui, playing: bool) -> egui::Response {
    let label = &super::shortcuts::tip(if playing { "Pause" } else { "Play" }, super::shortcuts::Action::PlayPause);
    let (rect, r) = ui.allocate_exact_size(egui::vec2(PLAY_SIZE, PLAY_SIZE), egui::Sense::click());
    // A quiet disc with a white symbol: found first by its size and place, not by a loud colour.
    let fill = if r.is_pointer_button_down_on() { *theme::PRESSED } else if r.hovered() { *theme::HOVER } else { *theme::RAISED };
    let p = ui.painter();
    p.circle_filled(rect.center(), PLAY_SIZE / 2.0, fill);
    p.circle_stroke(rect.center(), PLAY_SIZE / 2.0 - 0.5, egui::Stroke::new(1.0_f32, theme::LINE_STRONG));
    if r.has_focus() { p.circle_stroke(rect.center(), PLAY_SIZE / 2.0 + 2.0, egui::Stroke::new(1.5_f32, theme::ACCENT)); }
    // Drawn, not a font's glyph (fonts place it a little differently): the triangle centred on its centroid, which
    // reads as the middle of the disc; the pause sign as two bars.
    let c = rect.center();
    let ink = Color32::WHITE;
    if playing {
        for dx in [-3.5_f32, 3.5] {
            p.rect_filled(Rect::from_center_size(c + egui::vec2(dx, 0.0), egui::vec2(3.0, 11.0)), 1, ink);
        }
    } else {
        // Points around the centroid: the left edge 1/3 of the width left of it, the tip 2/3 right.
        let (w, h) = (11.0_f32, 12.0_f32);
        let pts = vec![c + egui::vec2(-w / 3.0, -h / 2.0), c + egui::vec2(2.0 * w / 3.0, 0.0), c + egui::vec2(-w / 3.0, h / 2.0)];
        p.add(egui::Shape::convex_polygon(pts, ink, egui::Stroke::NONE));
    }
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, label));
    r.on_hover_text(label)
}

/// Two thin bars, left and right, showing how loud the sound is while playing.
#[cfg(test)]
mod tests {
    #[test]
    fn the_quality_box_says_what_the_preview_is_doing_and_why() {
        use editor_core::adaptive_preview::AdaptiveReason as R;
        let (l, why) = quality_indicator(PreviewQuality::Automatic, 1.0, R::None, false, false, 0);
        assert_eq!(l, "Automatic");
        assert!(why.contains("Click to change"));
        let (l, why) = quality_indicator(PreviewQuality::Automatic, 0.7, R::DroppedFrames, false, true, 0);
        assert_eq!(l, "Auto 70%");
        assert!(why.contains("70%") && why.contains("skipped while playing"));
        let (l, _) = quality_indicator(PreviewQuality::Half, 0.5, R::SlowFrames, true, true, 12);
        assert_eq!(l, "1/2 · proxy · 12 dropped", "a fixed quality ignores the automatic level");
        let (_, why) = quality_indicator(PreviewQuality::Quarter, 1.0, R::None, false, true, 1);
        assert!(why.contains("1 frame was skipped") && why.contains("1/4"));
        // Drops are only reported while playing.
        assert_eq!(quality_indicator(PreviewQuality::Full, 1.0, R::None, false, false, 40).0, "Full");
        let (l, why) = quality_indicator(PreviewQuality::Automatic, 0.5, R::Heat, false, false, 0);
        assert_eq!(l, "Auto 50%");
        assert!(why.contains("hot"));
    }

    use super::*;
    use editor_core::{FrameRate, Id, MediaItem, PlaceMode};

    fn item(kind: MediaKind) -> MediaItem {
        MediaItem { id: Id::new(), name: "x".into(), kind, file_name: "x".into(), duration: Time::seconds(10.0),
            width: 100, height: 100, frame_rate: Some(FrameRate::FPS30), has_audio: false, extra: Default::default() }
    }

    #[test]
    fn topmost_picture_with_titles_above() {
        let mut p = Project::new("t");
        let (video, title) = (item(MediaKind::Video), item(MediaKind::Title));
        p.media.extend([video.clone(), title.clone()]);
        let v1 = p.tracks[0].id;
        let v2 = p.add_track(TrackKind::Video);
        let v3 = p.add_track(TrackKind::Video);
        let pic = p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let words = p.insert(title.id, v3, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let l = layers_at(&p, Time::seconds(1.0));
        assert_eq!(l.picture.map(|c| c.id), Some(pic));
        assert_eq!(l.titles.iter().map(|c| c.id).collect::<Vec<_>>(), vec![words]);
        // A picture on a higher track covers the one below, and a hidden track shows nothing.
        let top = p.insert(video.id, v2, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        assert_eq!(layers_at(&p, Time::seconds(1.0)).picture.map(|c| c.id), Some(top));
        p.tracks.iter_mut().filter(|t| t.id == v2).for_each(|t| t.hidden = true);
        assert_eq!(layers_at(&p, Time::seconds(1.0)).picture.map(|c| c.id), Some(pic));
        assert!(layers_at(&p, Time::seconds(20.0)).picture.is_none());
    }

    #[test]
    fn fades_and_opacity() {
        let mut c = Clip::new(Id::new(), Time::seconds(10.0), Time::seconds(4.0));
        c.fade_in = Time::seconds(1.0);
        c.fade_out = Time::seconds(2.0);
        c.opacity = 0.5;
        assert_eq!(clip_alpha(&c, Time::seconds(10.0)), 0.0);
        assert!((clip_alpha(&c, Time::seconds(10.5)) - 0.25).abs() < 1e-4);
        assert!((clip_alpha(&c, Time::seconds(11.5)) - 0.5).abs() < 1e-4);
        assert!((clip_alpha(&c, Time::seconds(13.0)) - 0.25).abs() < 1e-4);
    }

    #[test]
    fn playback_stats_count_dropped_frames() {
        let mut s = PlaybackStats::default();
        let frame = FrameRate::FPS30.frame();
        let t0 = Instant::now();
        s.update(true, Time::ZERO, frame, true, t0);
        // Ten frames later, only five new pictures came.
        for i in 1..=4 { s.update(true, Time(frame.0 * i * 2), frame, true, t0 + Duration::from_millis(66 * i as u64)); }
        s.update(true, Time(frame.0 * 10), frame, false, t0 + Duration::from_millis(333));
        assert_eq!(s.dropped, 5);
        assert!(s.fps() > 10.0 && s.fps() < 20.0, "{}", s.fps());
        // Pausing starts the count afresh next time.
        s.update(false, Time(frame.0 * 10), frame, false, t0);
        assert!(!s.playing());
        s.update(true, Time(frame.0 * 10), frame, true, t0);
        assert_eq!(s.dropped, 0);
    }

    #[test]
    fn frames_left_without_their_picture_are_late() {
        let mut s = PlaybackStats::default();
        let frame = FrameRate::FPS30.frame();
        let t0 = Instant::now();
        let at = |f: f64| Time((frame.0 as f64 * f) as i64);
        for (f, on_time) in [(0.0, true), (0.5, true), (1.0, false), (1.5, true), (2.0, false), (2.6, false), (3.0, true), (4.0, true)] {
            s.update(true, at(f), frame, true, t0);
            s.note_on_time(at(f), frame, on_time);
        }
        // Frame 2 never had its own picture; frame 1 got it on its second refresh.
        assert_eq!(s.late, 1);
        s.update(false, at(5.0), frame, false, t0);
        s.update(true, at(5.0), frame, true, t0);
        assert_eq!(s.late, 0);
    }

    #[test]
    fn fit_and_fill() {
        let area = Rect::from_min_size(egui::pos2(0.0, 0.0), egui::vec2(160.0, 90.0));
        let mut c = Clip::new(Id::new(), Time::ZERO, Time::seconds(1.0));
        let r = place_picture(area, 100.0, 100.0, &c.transform);
        assert_eq!(r.size(), egui::vec2(90.0, 90.0));
        assert_eq!(r.center(), area.center());
        c.transform.fit = FitMode::Fill;
        assert_eq!(place_picture(area, 100.0, 100.0, &c.transform).size(), egui::vec2(160.0, 160.0));
        c.transform.fit = FitMode::Stretch;
        assert_eq!(place_picture(area, 100.0, 100.0, &c.transform), area);
    }
}

/// The frames the preview showed while profiling playback (`DESTINOVA_PROFILE_PLAYBACK`): each newly shown one is
/// checked against its moment (drawn from that moment's pictures; never before the one shown before it), and with
/// `DESTINOVA_PLAYBACK_FRAMES` set, printed with its media time and when it was shown.
#[derive(Default)]
struct ShownLog {
    last: Option<(Time, usize)>,
    shown: u64,
    wrong: u64,
    backwards: u64,
}

impl ShownLog {
    fn note(&mut self, t: Time, at: std::time::Duration, drawn: &Arc<super::program::Drawn>, expected: &[Option<i64>]) {
        let id = Arc::as_ptr(drawn) as usize;
        if self.last.is_some_and(|(_, last)| last == id) { return; }
        self.shown += 1;
        let wrong = drawn.made_from != expected;
        let backwards = self.last.is_some_and(|(before, _)| t < before);
        self.wrong += wrong as u64;
        self.backwards += backwards as u64;
        if std::env::var_os("DESTINOVA_PLAYBACK_FRAMES").is_some() {
            eprintln!("shown {:.4} s at {:.1} ms{}{}", t.as_seconds(), at.as_secs_f64() * 1000.0,
                      if wrong { " WRONG PICTURES" } else { "" }, if backwards { " BACKWARDS" } else { "" });
        }
        self.last = Some((t, id));
    }

    fn summary(&self) -> String {
        format!("frames shown: {}; drawn from another moment's pictures: {}; shown before the one before them: {}", self.shown, self.wrong, self.backwards)
    }
}
