//! The timeline: a ruler, track headers, and the clips drawn straight onto the screen (only what is visible, so
//! hundreds of clips stay smooth). As in desktop editors:
//! - Tools (V, C, B, N, Y, U): Selection moves clips and trims their edges (Alt on an end: ripple trim); Razor cuts
//!   where clicked; Ripple trims an edge and moves everything after; Roll moves a cut between two clips; Slip plays
//!   another part of the media in the same place; Slide moves a clip between its neighbours.
//! - Mouse: the wheel scrolls the tracks, Shift+wheel scrolls through time, Ctrl+wheel zooms at the mouse, the
//!   middle button pans; dragging a track's bottom edge resizes it; right-click opens the commands for the clip,
//!   the track or the place clicked; a double-click on a clip selects it and asks for its Effect Controls.

mod draw;

/// A track's colour as the timeline shows it (its label colour, else its kind's), for the mixer's strips.
pub(super) fn track_colour(project: &Project, index: usize) -> egui::Color32 {
    let track = &project.tracks[index];
    super::track_headers::track_colour(track, draw::badge_colour(track.kind, draw::audio_index(project, index)))
}
mod key_lines;
mod track_keys;
pub use draw::marker_colour;
pub mod geometry;
pub(crate) mod profile;
pub mod readouts;
pub use profile::note_whole_frame;
pub(super) mod thumbs;
pub mod look;

use super::media_bin::MediaDrag;
use super::templates_panel::TemplateDrag;
use super::clipboard::Clipboard;
use super::multi_select;
use super::shortcuts::{self, Action};
use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::FrameServer;
use crate::editor::looks::ClipProperty;
use editor_core::{Id, MarkerColor, PlaceMode, Project, Time, TrackKind};
use egui::{CursorIcon, Pos2, Rect, Sense};
use geometry::{Part, Row, View};
use std::collections::HashMap;

/// The timeline's tools, as in Premiere Pro.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Tool {
    #[default]
    Select,
    Razor,
    Ripple,
    Roll,
    Slip,
    Slide,
}

impl Tool {
    pub const ALL: [Tool; 6] = [Tool::Select, Tool::Razor, Tool::Ripple, Tool::Roll, Tool::Slip, Tool::Slide];

    pub fn action(self) -> Action {
        match self {
            Tool::Select => Action::ToolSelect, Tool::Razor => Action::ToolRazor, Tool::Ripple => Action::ToolRipple,
            Tool::Roll => Action::ToolRoll, Tool::Slip => Action::ToolSlip, Tool::Slide => Action::ToolSlide,
        }
    }

    pub fn icon(self) -> &'static str {
        match self {
            Tool::Select => icons::POINTER, Tool::Razor => icons::SCISSORS, Tool::Ripple => icons::RIPPLE_TOOL,
            Tool::Roll => icons::ROLL, Tool::Slip => icons::SLIP, Tool::Slide => icons::SLIDE,
        }
    }

    /// What the tool does, for its tooltip.
    pub fn hint(self) -> &'static str {
        match self {
            Tool::Select => "Move clips (Alt: copy); drag an edge to trim (Alt: ripple)",
            Tool::Razor => "Click a clip to cut it there",
            Tool::Ripple => "Drag an edge: trim and move everything after",
            Tool::Roll => "Drag a cut: one clip longer, its neighbour shorter",
            Tool::Slip => "Drag a clip: another part of its media, same place",
            Tool::Slide => "Drag a clip between its neighbours",
        }
    }
}

/// An edit picked in trim mode: one side of a clip, or the cut between two clips (both sides move together).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrimEdit {
    Start(Id),
    End(Id),
    /// The cut after this clip: a rolling edit.
    Cut(Id),
}

/// What a press on the timeline started.
#[derive(Clone, Debug)]
enum Drag {
    Scrub,
    /// With `copy` (Alt held when it began): a copy goes where the clip is dragged, the clip stays.
    /// With several clips selected, `group` holds them all and `from` is where the grabbed clip began.
    Move { clip: Id, grab: Time, length: Time, kind: TrackKind, home: Id, points: Vec<Time>, copy: Option<Clipboard>, group: Vec<Id>, from: Time },
    Trim { clip: Id, part: Part, ripple: bool, points: Vec<Time> },
    /// Alt on an edge of a linked clip: that clip's edge alone (a J or L cut); the pair is unlinked.
    SplitEdit { clip: Id, part: Part, points: Vec<Time> },
    /// The cut after `left` (Roll tool).
    Roll { left: Id, points: Vec<Time> },
    /// Slip or slide a clip by how far the pointer moved from `origin`.
    Slip { clip: Id, origin: Time },
    Slide { clip: Id, origin: Time },
    /// One of the selected clip's fade handles: the fade out when `out`, else the fade in.
    Fade { clip: Id, out: bool },
    /// One of a clip's keyframes on its keyframe line, dragged up or down.
    Key { clip: Id, property: ClipProperty, at: Time, easing: editor_core::Easing },
    /// A point of a track's automation line (a keyframe, or where the line was grabbed), dragged up or down.
    TrackKey { track: Id, param: editor_core::mix::MixAutomation, at: Time },
    /// A track's bottom edge: its height when the drag began, and where.
    Resize { track: Id, from: f32, y: f32 },
    /// A box drawn over empty space to select the clips it touches (multi_select.rs).
    Box(multi_select::BoxDrag),
    /// Pressed where nothing can be dragged.
    Nothing,
}

/// What a right-click opened a menu for.
#[derive(Clone, Copy, Debug)]
enum MenuFor { Clip(Id, Time), Marker(Id), Track(Id), TrackKey(Id, editor_core::mix::MixAutomation, Time), Empty }

/// What is under the pointer.
#[derive(Clone, Copy, Debug)]
enum Hit {
    Ruler { marker: Option<Id> },
    Clip { id: Id, part: Part },
    Header { track: Id },
    Lane { track: Id },
    Nothing,
}

pub struct Timeline {
    view: View,
    scroll_y: f32,
    drag: Option<Drag>,
    pub tool: Tool,
    /// How the view keeps the playhead in sight while it plays (set from the layout each frame).
    pub follow: geometry::Follow,
    /// Heights of the tracks resized by hand.
    heights: HashMap<Id, f32>,
    /// Alt+wheel's track height, times the chosen track size (1: as chosen).
    row_zoom: f32,
    /// The time a drag snapped to, shown as a line.
    snap_line: Option<Time>,
    /// While an edge, cut or slip is dragged: its timecode and how far it moved, shown by the pointer.
    readout: Option<String>,
    /// Where the dragged edge or cut was when the drag began.
    trim_base: Time,
    /// Trim mode (T): a click on an edge picks the edit to nudge with the keys (see `trim_edit`).
    pub trim_mode: bool,
    /// Snap to the beats of music too (Sequence → Snap to beats).
    pub snap_beats: bool,
    /// "Remix when trimming music": dragging a music clip's end remixes it to end there instead of trimming
    /// (the Remix music window does the work, remix.rs).
    pub remix_trim: bool,
    /// Where such a drag would end the music, while it goes on.
    remix_end: Option<Time>,
    /// A remix asked for by such a drag: the clip and where it should end (the editor screen takes it).
    pub remix_request: Option<(Id, Time)>,
    /// The edit picked in trim mode.
    pub trim_edit: Option<TrimEdit>,
    menu: Option<MenuFor>,
    marker_name: String,
    thumbs: thumbs::Thumbs,
    /// View > Timeline: the pictures on clips, the waveform style and the track size (kept in the preferences).
    pub look: look::TimelineLook,
    files: widgets::FileCheck,
    last_view: (f64, f64, f32),
    last_playhead: Time,
    /// The zoom is fitted to the project the first time it's shown.
    fitted: bool,
    /// Each sequence's tab keeps where it was scrolled and zoomed (None: the main sequence's), while another shows.
    tab_views: HashMap<Option<Id>, (View, f32, bool)>,
    /// The zoom that shows the whole project: 100%.
    fit_zoom: f64,
    /// The window a click on a marker's pin opens (markers.rs).
    markers: super::markers::MarkerPopup,
    /// Where the timeline was drawn last, to tell where files dropped on the window landed.
    last_areas: Option<Areas>,
    last_rows: Vec<Row>,
    /// Commands chosen in its menus (or a double-click) for the editor screen to carry out.
    pub asks: Vec<Action>,
    /// Where the Source monitor's clips go, and which tracks Lift and Extract take from (the headers' toggles).
    pub targets: super::source_monitor::Targets,
    /// Folded tracks and the armed sound track (track_headers.rs).
    pub header_state: super::track_headers::HeaderState,
    /// The small level meters on sound track headers, and whether they show made-up levels (the build's screenshot).
    header_meters: super::track_headers::HeaderMeters,
    meters_demo: bool,
    /// A clip was double-clicked: its Effect Controls should show.
    pub wants_controls: bool,
    /// "Show clip keyframes": a line over each clip for one value (key_lines.rs).
    pub key_lines: bool,
    /// "Show track keyframes": each sound track's volume or pan automation across its lane (track_keys.rs).
    pub track_keys: Option<editor_core::mix::MixAutomation>,
    /// Silences about to be cut (Remove silences), shaded over the tracks.
    pub cut_preview: Vec<editor_core::TimeRange>,
    key_property: ClipProperty,
    /// Measuring the drawing (profile.rs).
    profile: Option<profile::Profile>,
    /// The render cache's bar over the ruler (set by the editor screen each frame).
    pub render_bar: Vec<crate::render_cache::BarSegment>,
}

impl Default for Timeline {
    fn default() -> Self {
        Timeline {
            view: View::default(), scroll_y: 0.0, drag: None, tool: Tool::Select, follow: geometry::Follow::Page, heights: HashMap::new(), row_zoom: 1.0, snap_line: None, readout: None, trim_base: Time::ZERO, trim_mode: false, snap_beats: false, remix_trim: false, remix_end: None, remix_request: None, trim_edit: None,
            menu: None, marker_name: String::new(), thumbs: Default::default(), look: crate::prefs::get().timeline_look, files: Default::default(),
            last_view: (0.0, 0.0, 0.0), last_playhead: Time::ZERO, fitted: false, tab_views: HashMap::new(), fit_zoom: 60.0, markers: Default::default(), last_areas: None,
            last_rows: vec![], asks: vec![], targets: Default::default(), header_state: Default::default(), header_meters: Default::default(), meters_demo: false, wants_controls: false, key_lines: false, track_keys: None, cut_preview: vec![], key_property: ClipProperty::Opacity,
            profile: profile::Profile::from_env(), render_bar: vec![],
        }
    }
}

/// The parts of the timeline's rectangle.
#[derive(Clone, Copy)]
struct Areas {
    whole: Rect,
    ruler: Rect,
    /// Track headers and lanes, below the ruler.
    tracks: Rect,
    /// Where clips are drawn.
    lanes: Rect,
    headers: Rect,
}

impl Areas {
    fn of(whole: Rect) -> Areas {
        let ruler = Rect::from_min_max(egui::pos2(whole.min.x + geometry::HEADER_WIDTH, whole.min.y), egui::pos2(whole.max.x, whole.min.y + geometry::RULER_HEIGHT));
        let tracks = Rect::from_min_max(egui::pos2(whole.min.x, ruler.max.y), whole.max);
        let lanes = Rect::from_min_max(egui::pos2(ruler.min.x, ruler.max.y), whole.max);
        let headers = Rect::from_min_max(tracks.min, egui::pos2(lanes.min.x, whole.max.y));
        Areas { whole, ruler, tracks, lanes, headers }
    }
}

impl Timeline {
    /// Opens a marker's window under its pin, as a click on the pin does.
    pub fn open_marker(&mut self, editor: &Editor, id: Id) {
        if let Some(t) = editor.project().markers.iter().find(|m| m.id == id).map(|m| m.time) { self.view.follow(t); }
        self.markers.open(editor, id);
    }

    pub fn zoom_around_playhead(&mut self, factor: f32, playhead: Time) {
        let x = self.view.x(playhead).clamp(self.view.x0, self.view.x0 + self.view.width);
        self.view.zoom_around(factor as f64, x);
    }

    /// Shows the whole sequence.
    pub fn zoom_to_fit(&mut self, length: Time) { self.view.fit(length); }

    /// How far in the timeline is zoomed, 100 showing the whole project.
    /// Another sequence's tab is shown: this one's scroll and zoom are kept, the other's come back (a tab shown for
    /// the first time is fitted to its sequence).
    pub fn switch_tab(&mut self, from: Option<Id>, to: Option<Id>) {
        if from == to { return; }
        self.tab_views.insert(from, (self.view, self.scroll_y, self.fitted));
        let (view, scroll, fitted) = self.tab_views.remove(&to).unwrap_or((View { x0: self.view.x0, width: self.view.width, ..View::default() }, 0.0, false));
        (self.view, self.scroll_y, self.fitted) = (view, scroll, fitted);
        self.drag = None;
    }

    pub fn zoom_percent(&self) -> f64 { self.view.zoom / self.fit_zoom.max(1e-9) * 100.0 }

    /// Where on the timeline files dropped at `pos` go: the time there (on a frame), if `pos` is over the tracks.
    pub fn drop_time(&self, pos: Pos2, project: &Project) -> Option<Time> {
        let areas = self.last_areas?;
        areas.lanes.contains(pos).then(|| project.settings.frame_rate.snap(self.view.time(pos.x)).max(Time::ZERO))
    }

    /// A choice from View > Timeline. A new track size starts every track from the usual height again (a height dragged
    /// by hand, or a fold, is given up); the choice is kept in the preferences.
    pub fn choose_look(&mut self, change: look::LookChange) {
        let before = self.look;
        self.look = before.with(change);
        if self.look.size != before.size { self.heights.clear(); self.row_zoom = 1.0; self.header_state.unfold_all(); }
        if self.look != before {
            let mut prefs = crate::prefs::get();
            prefs.timeline_look = self.look;
            let _ = crate::prefs::set(prefs);
        }
    }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer, waveforms: &crate::media::waveform::Waveforms) {
        let whole = ui.available_rect_before_wrap();
        let response = ui.allocate_rect(whole, Sense::click_and_drag());
        let areas = Areas::of(whole);
        self.view.x0 = areas.lanes.min.x;
        self.view.width = areas.lanes.width().max(1.0);
        let mut fit = self.view;
        fit.fit(editor.project().duration());
        self.fit_zoom = fit.zoom;
        if !self.fitted && !editor.project().is_empty() {
            self.view.fit(editor.project().duration());
            self.fitted = true;
        }
        let heights = &self.heights;
        let (mut rows, total) = geometry::sized_rows(editor.project(), self.look.size.scale() * self.row_zoom, |id| heights.get(&id).copied());
        let max_scroll = (total + 24.0 - areas.tracks.height()).max(0.0);

        self.wheel(ui, &response, max_scroll);
        self.middle_pan(ui, &response, max_scroll);
        self.scroll_y = self.scroll_y.clamp(0.0, max_scroll);
        // While playing, and after a jump from the keyboard or the transport, the playhead is kept in sight.
        let jumped = editor.playhead() != self.last_playhead && self.drag.is_none();
        if (editor.is_playing() || jumped) && self.drag.is_none() {
            match self.follow {
                geometry::Follow::Page => self.view.follow(editor.playhead()),
                geometry::Follow::Smooth => self.view.follow_smooth(editor.playhead()),
                geometry::Follow::None => {}
            }
        }
        self.last_playhead = editor.playhead();
        if !self.meters_demo {
            self.header_meters.feed(&editor.meters().tracks, editor.project());
            if self.header_meters.moving() { ui.ctx().request_repaint(); }
        }

        self.pointer(ui, &response, editor, &rows, areas);
        self.drop_target(ui, &response, editor, &rows, areas);
        if response.secondary_clicked() {
            let pos = response.interact_pointer_pos().unwrap_or_default();
            let on_key = match self.track_key_pick(editor.project(), &rows, areas, pos) {
                Some((track, param, track_keys::Pick::Key(at))) => Some(MenuFor::TrackKey(track, param, at)),
                _ => None,
            };
            self.menu = Some(if let Some(m) = on_key { m } else { match self.hit(editor.project(), &rows, areas, pos) {
                Hit::Clip { id, .. } => { multi_select::keep_or_select(editor, id); MenuFor::Clip(id, self.view.time(pos.x)) }
                Hit::Ruler { marker: Some(id) } => {
                    self.marker_name = editor.project().markers.iter().find(|m| m.id == id).map(|m| m.name.clone()).unwrap_or_default();
                    MenuFor::Marker(id)
                }
                Hit::Header { track } | Hit::Lane { track } => MenuFor::Track(track),
                _ => MenuFor::Empty,
            } });
        }
        // The menu can change the tracks themselves (Delete track, Add track above): the rows made above point at tracks
        // that may be gone or moved, so they are made again before anything draws or reads them. (Deleting a track from
        // its menu crashed the app: the drawing still went through the old rows.)
        let tracks_before = editor.project().tracks.iter().map(|t| t.id).collect::<Vec<_>>();
        response.context_menu(|ui| self.menu_ui(ui, editor));
        if editor.project().tracks.iter().map(|t| t.id).ne(tracks_before.iter().copied()) {
            let heights = &self.heights;
            rows = geometry::sized_rows(editor.project(), self.look.size.scale() * self.row_zoom, |id| heights.get(&id).copied()).0;
        }

        if let Some(p) = &self.profile { p.move_view(&mut self.view); ui.ctx().request_repaint(); }
        let drawing = std::time::Instant::now();
        self.thumbs.begin_frame();
        let painter = ui.painter_at(whole);
        draw::paint(&painter, ui.ctx(), &draw::Scene {
            editor, view: self.view, scroll_y: self.scroll_y, rows: &rows, areas,
            snap_line: self.snap_line, frames, waveforms, look: self.look, key_lines: self.key_lines.then_some(self.key_property), track_keys: self.track_keys, cut_preview: &self.cut_preview,
        }, &mut self.thumbs, &mut self.files);
        self.in_out(&painter, editor.project(), areas);
        draw::render_bar(&painter, &self.view, areas.ruler, &self.render_bar);
        if let (Some(Drag::Box(b)), Some(pos)) = (&self.drag, ui.input(|i| i.pointer.latest_pos())) {
            let r = b.rect(&self.view, areas.tracks.min.y, self.scroll_y, pos).intersect(areas.lanes);
            let p = painter.with_clip_rect(areas.lanes);
            p.rect_filled(r, 0, theme::ACCENT.gamma_multiply(0.18));
            p.rect_stroke(r, 0, egui::Stroke::new(1.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
        }
        if self.trim_mode {
            // Trim mode: the picked edit is drawn as an amber bar on its edge, and a label says what the keys do.
            let p = painter.with_clip_rect(areas.lanes);
            if let Some((edit, edge)) = self.trim_edit.and_then(|e| trim_edge(editor.project(), e).map(|t| (e, t))) {
                let id = match edit { TrimEdit::Start(id) | TrimEdit::End(id) | TrimEdit::Cut(id) => id };
                if let Some(r) = self.clip_rect(editor.project(), &rows, areas, id) {
                    let x = self.view.x(edge);
                    p.rect_filled(Rect::from_min_max(egui::pos2(x - 1.5, r.min.y), egui::pos2(x + 1.5, r.max.y)), 0, theme::AMBER);
                    if matches!(edit, TrimEdit::Cut(_)) {
                        p.rect_stroke(Rect::from_center_size(egui::pos2(x, r.center().y), egui::vec2(10.0, r.height())), 2, egui::Stroke::new(1.0_f32, theme::AMBER), egui::StrokeKind::Inside);
                    }
                }
            }
            let note = if self.trim_edit.is_some() { "Trim mode: , and . move the edit a frame, Shift five (T leaves)" } else { "Trim mode: click an edge to pick it (Alt: just this clip's side); T leaves" };
            painter.text(egui::pos2(areas.lanes.max.x - 10.0, areas.ruler.max.y + 12.0), egui::Align2::RIGHT_CENTER, note, egui::FontId::proportional(theme::SMALL_SIZE), theme::AMBER);
        }
        if let (Some(text), Some(pos)) = (&self.readout, ui.input(|i| i.pointer.latest_pos())) {
            // A dark pill by the pointer, the words in even-width digits.
            let job = egui::text::LayoutJob::simple_singleline(text.clone(), theme::timecode(theme::TEXT_SIZE), *theme::TEXT);
            let galley = painter.layout_job(job);
            let at = egui::pos2((pos.x + 16.0).min(whole.max.x - galley.size().x - 14.0), (areas.ruler.max.y + 6.0).max(pos.y - 32.0));
            let r = egui::Rect::from_min_size(at, galley.size()).expand2(egui::vec2(9.0, 5.0));
            painter.rect_filled(r.translate(egui::vec2(0.0, 2.0)), 7, egui::Color32::from_black_alpha(110));
            painter.rect_filled(r, crate::ui::theme::corner(7), egui::Color32::from_rgba_unmultiplied(14, 18, 26, 240));
            painter.rect_stroke(r, crate::ui::theme::corner(7), egui::Stroke::new(1.0_f32, theme::ACCENT_MID), egui::StrokeKind::Inside);
            painter.galley(at, galley, *theme::TEXT);
        }
        self.hover(ui, &response, editor, &rows, areas);
        self.headers(ui, editor, &rows, areas);
        let (view, ruler) = (self.view, areas.ruler);
        self.markers.ui(ui.ctx(), editor, |t| egui::pos2(view.x(t), ruler.max.y));
        let now = (self.view.left, self.view.zoom, self.scroll_y);
        self.thumbs.end_frame(ui.ctx(), now != self.last_view);
        self.last_view = now;
        self.last_areas = Some(areas);
        self.last_rows = rows;
        if self.profile.as_mut().is_some_and(|p| p.note(drawing.elapsed())) { std::process::exit(0); }
    }

    /// The wheel scrolls the tracks, Shift+wheel (or a sideways swipe) scrolls through time, Ctrl+wheel zooms
    /// through time around the mouse, Alt+wheel makes the tracks taller or shorter.
    fn wheel(&mut self, ui: &egui::Ui, response: &egui::Response, max_scroll: f32) {
        if !response.contains_pointer() { return; }
        let (delta, zoom, shift, alt, pointer) = ui.input(|i| (i.smooth_scroll_delta, i.zoom_delta(), i.modifiers.shift, i.modifiers.alt, i.pointer.hover_pos()));
        if alt && zoom == 1.0 {
            let factor = alt_wheel_zoom(delta);
            if factor != 1.0 {
                let before = self.row_zoom;
                self.row_zoom = (self.row_zoom * factor).clamp(MIN_ROW_ZOOM, MAX_ROW_ZOOM);
                let k = self.row_zoom / before;
                // Tracks sized by hand grow with the rest.
                for h in self.heights.values_mut() { *h *= k; }
            }
            return;
        }
        if zoom != 1.0 {
            let x = pointer.map_or(self.view.x0, |p| p.x.max(self.view.x0));
            self.view.zoom_around(zoom as f64, x);
            return;
        }
        if delta == egui::Vec2::ZERO { return; }
        if shift {
            // Windows turns Shift+wheel into sideways scrolling already; either way it moves through time.
            self.view.scroll(-(delta.x + delta.y));
        } else {
            self.view.scroll(-delta.x);
            self.scroll_y = (self.scroll_y - delta.y).clamp(0.0, max_scroll);
        }
    }

    /// Dragging with the middle button pans both ways.
    fn middle_pan(&mut self, ui: &egui::Ui, response: &egui::Response, max_scroll: f32) {
        if response.dragged_by(egui::PointerButton::Middle) {
            let d = response.drag_delta();
            self.view.scroll(-d.x);
            self.scroll_y = (self.scroll_y - d.y).clamp(0.0, max_scroll);
            ui.ctx().set_cursor_icon(CursorIcon::Grabbing);
        }
    }

    fn hit(&self, project: &Project, rows: &[Row], areas: Areas, pos: Pos2) -> Hit {
        if areas.ruler.contains(pos) {
            let marker = project.markers.iter()
                .map(|m| (m.id, (self.view.x(m.time) - pos.x).abs()))
                .filter(|(_, d)| *d <= 7.0)
                .min_by(|a, b| a.1.total_cmp(&b.1))
                .map(|(id, _)| id);
            return Hit::Ruler { marker };
        }
        if !areas.tracks.contains(pos) { return Hit::Nothing; }
        let Some(row) = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y) else { return Hit::Nothing };
        let track = &project.tracks[row.track];
        if areas.headers.contains(pos) { return Hit::Header { track: track.id }; }
        let pad = self.view.span(geometry::EDGE_PIXELS as f64);
        let t = self.view.time(pos.x);
        let range = geometry::visible_clips(&track.clips, t - pad, t + pad);
        let clip = track.clips[range.clone()].iter().find(|c| c.range().contains(t))
            .or_else(|| track.clips[range].iter().min_by_key(|c| (c.start - t).0.abs().min((c.end() - t).0.abs())));
        match clip {
            Some(c) => Hit::Clip { id: c.id, part: geometry::part_at(self.view.x(c.start), self.view.x(c.end()), pos.x) },
            None => Hit::Lane { track: track.id },
        }
    }

    /// The track whose bottom edge is under the pointer, in the headers or the lanes.
    fn row_edge(&self, rows: &[Row], areas: Areas, pos: Pos2) -> Option<Row> {
        if !areas.tracks.contains(pos) { return None; }
        geometry::row_edge_at(rows, pos.y - areas.tracks.min.y + self.scroll_y)
    }

    /// The cut a transition dragged over `pos` would go on: the clip after the cut (the one that gets `transition_in`)
    /// and the rectangle of that clip, for a cut within a few pixels of the pointer. None when nothing there can take one.
    fn cut_target(&self, project: &Project, rows: &[Row], areas: Areas, pos: Pos2) -> Option<(Id, Rect)> {
        const NEAR: f32 = 16.0;
        let Hit::Clip { id, .. } = self.hit(project, rows, areas, pos) else { return None };
        let rect = self.clip_rect(project, rows, areas, id)?;
        let later = if pos.x - rect.min.x <= NEAR {
            Some(id)
        } else if rect.max.x - pos.x <= NEAR {
            let (t, i) = project.locate(id)?;
            let end = project.clip(id)?.end();
            let next = project.tracks[t].clips.get(i + 1).filter(|n| n.start == end)?;
            Some(next.id)
        } else { None }?;
        if !project.can_have_transition(later) { return None; }
        Some((later, self.clip_rect(project, rows, areas, later)?))
    }

    /// A clip's rectangle on screen.
    fn clip_rect(&self, project: &Project, rows: &[Row], areas: Areas, id: Id) -> Option<Rect> {
        let (t, _) = project.locate(id)?;
        let clip = project.clip(id)?;
        let row = rows.iter().find(|r| r.track == t)?;
        let top = areas.tracks.min.y + row.top - self.scroll_y;
        Some(Rect::from_min_max(egui::pos2(self.view.x(clip.start), top + 3.0), egui::pos2(self.view.x(clip.end()), top + row.height - 3.0)))
    }

    /// Presses, clicks and drags with the main button.
    fn pointer(&mut self, ui: &egui::Ui, response: &egui::Response, editor: &mut Editor, rows: &[Row], areas: Areas) {
        let rate = editor.project().settings.frame_rate;
        if response.double_clicked_by(egui::PointerButton::Primary) {
            let pos = response.interact_pointer_pos().unwrap_or_default();
            if let Some(row) = self.row_edge(rows, areas, pos) {
                // A double-click on a track's bottom edge gives it back its usual height.
                let id = editor.project().tracks[row.track].id;
                self.heights.remove(&id);
                self.header_state.resized(id);
                return;
            }
            if let Hit::Clip { id, .. } = self.hit(editor.project(), rows, areas, pos) {
                if super::nesting::open_on_double_click(editor, id) { return; }
                multi_select::keep_or_select(editor, id);
                self.wants_controls = true;
            }
        } else if response.clicked_by(egui::PointerButton::Primary) {
            let pos = response.interact_pointer_pos().unwrap_or_default();
            if ui.input(|i| i.modifiers.command) && self.add_key_at(editor, rows, areas, pos) { return; }
            match self.hit(editor.project(), rows, areas, pos) {
                Hit::Ruler { marker: Some(id) } => {
                    if let Some(t) = editor.project().markers.iter().find(|m| m.id == id).map(|m| m.time) {
                        editor.seek(t);
                        self.markers.open(editor, id);
                    }
                }
                Hit::Ruler { marker: None } => editor.seek(rate.snap(self.view.time(pos.x)).max(Time::ZERO)),
                Hit::Clip { id, part } if self.trim_mode && part != geometry::Part::Body => {
                    // An edge picked for the keys. Where another clip touches it, it is the cut between them (a roll)
                    // unless Alt is held, which picks just this clip's side.
                    let alt = ui.input(|i| i.modifiers.alt);
                    multi_select::select_only(editor, id);
                    self.trim_edit = Some(trim_edit_at(editor.project(), id, part, alt));
                    if let Some(edge) = self.trim_edit.and_then(|e| trim_edge(editor.project(), e)) { editor.seek(edge); }
                }
                Hit::Clip { id, .. } if self.tool == Tool::Razor => {
                    let at = rate.snap(self.view.time(pos.x));
                    multi_select::select_only(editor, id);
                    editor.edit("Split", |p| p.split(id, at));
                }
                Hit::Clip { id, .. } => multi_select::click(editor, id, multi_select::Keys::of(&ui.input(|i| i.modifiers))),
                Hit::Lane { .. } | Hit::Nothing => multi_select::clear(editor),
                Hit::Header { .. } => {}
            }
        }
        if response.drag_started_by(egui::PointerButton::Primary) {
            let origin = ui.input(|i| i.pointer.press_origin()).or(response.interact_pointer_pos()).unwrap_or_default();
            let (alt, keys) = ui.input(|i| (i.modifiers.alt, multi_select::Keys::of(&i.modifiers)));
            self.drag = Some(self.start_drag(editor, rows, areas, origin, alt, keys));
        }
        // A move or trim given up meanwhile (Escape, or Undo) stays given up until the button is let go.
        let edits = matches!(self.drag, Some(Drag::Move { .. } | Drag::Trim { .. } | Drag::SplitEdit { .. } | Drag::Fade { .. } | Drag::Key { .. } | Drag::TrackKey { .. } | Drag::Roll { .. } | Drag::Slip { .. } | Drag::Slide { .. }));
        if edits && !editor.is_dragging() {
            self.drag = Some(Drag::Nothing);
            self.snap_line = None;
            self.readout = None;
        }
        if let (Some(drag), true) = (self.drag.clone(), response.dragged_by(egui::PointerButton::Primary)) {
            if let Some(pos) = response.interact_pointer_pos() {
                if !matches!(drag, Drag::Resize { .. }) { self.edge_scroll(ui, pos, areas); }
                self.continue_drag(&drag, editor, rows, areas, pos);
            }
        }
        if response.drag_stopped_by(egui::PointerButton::Primary) {
            match self.drag.take() {
                Some(Drag::Move { copy, .. }) => editor.end_drag(if copy.is_some() { "Copy" } else { "Move" }),
                Some(Drag::Trim { clip, .. }) if self.remix_end.is_some() => {
                    editor.cancel_drag();
                    self.remix_request = self.remix_end.take().map(|end| (clip, end));
                }
                Some(Drag::Trim { ripple, .. }) => editor.end_drag(if ripple { "Ripple trim" } else { "Trim" }),
                Some(Drag::SplitEdit { .. }) => editor.end_drag("Split edit"),
                Some(Drag::Roll { .. }) => editor.end_drag("Roll"),
                Some(Drag::Slip { .. }) => editor.end_drag("Slip"),
                Some(Drag::Slide { .. }) => editor.end_drag("Slide"),
                Some(Drag::Fade { .. }) => editor.end_drag("Fade"),
                Some(Drag::Key { .. }) => editor.end_drag("Keyframe"),
                Some(Drag::TrackKey { .. }) => editor.end_drag("Track keyframe"),
                _ => {}
            }
            self.snap_line = None;
            self.readout = None;
        }
    }

    fn start_drag(&mut self, editor: &mut Editor, rows: &[Row], areas: Areas, origin: Pos2, alt: bool, keys: multi_select::Keys) -> Drag {
        self.remix_end = None;
        if let Some(row) = self.row_edge(rows, areas, origin) {
            let track = editor.project().tracks[row.track].id;
            return Drag::Resize { track, from: row.height, y: origin.y };
        }
        let project = editor.project();
        let mut extra: Vec<Time> = project.markers.iter().map(|m| m.time).collect();
        extra.push(editor.playhead());
        if self.tool == Tool::Select {
            if let Some((clip, out)) = self.fade_handle_at(project, editor.selection, rows, areas, origin) {
                editor.begin_drag();
                return Drag::Fade { clip, out };
            }
        }
        if let Some((track, param, pick)) = self.track_key_pick(project, rows, areas, origin) {
            if project.track(track).is_some_and(|t| t.locked) {
                editor.show_message("The track is locked: unlock it to change its keyframes.");
                return Drag::Nothing;
            }
            let at = match pick { track_keys::Pick::Key(at) | track_keys::Pick::Line(at) => at };
            editor.pause();
            editor.begin_drag();
            return Drag::TrackKey { track, param, at };
        }
        if let Some((clip, Some(key_lines::Pick::Key { property, at, easing }))) = self.key_pick(project, rows, areas, origin) {
            if !key_lines::editable(project, clip) {
                editor.show_message("The track is locked: unlock it to change its keyframes.");
                return Drag::Nothing;
            }
            multi_select::select_only(editor, clip);
            editor.pause();
            editor.begin_drag();
            return Drag::Key { clip, property, at, easing };
        }
        match self.hit(project, rows, areas, origin) {
            Hit::Ruler { .. } => {
                editor.pause();
                Drag::Scrub
            }
            Hit::Clip { id, part } => {
                let Some(clip) = project.clip(id).cloned() else { return Drag::Nothing };
                let Some((t, _)) = project.locate(id) else { return Drag::Nothing };
                let track = project.tracks[t].clone();
                // Snapping off (Preferences, or Sequence → Snap): nothing to snap to.
                let snap = crate::prefs::get().snap;
                let points = if snap { project.snap_points_with_beats(Some(id), &extra, self.snap_beats) } else { vec![] };
                // The cut before this clip, for the Roll tool: rolled from the clip that ends where this one starts.
                let before = track.clips.iter().find(|c| c.end() == clip.start)
                    .map(|c| (c.id, if snap { project.snap_points_with_beats(Some(c.id), &extra, self.snap_beats) } else { vec![] }));
                // Ctrl or Shift on a clip only changes the selection (the click does it); nothing is dragged.
                if keys.extends() && self.tool == Tool::Select { return Drag::Nothing; }
                multi_select::keep_or_select(editor, id);
                let group = editor.selected_ids();
                let group = if group.len() > 1 { group } else { vec![] };
                let project = editor.project();
                let copy = (alt && self.tool == Tool::Select && part == Part::Body)
                    .then(|| if group.is_empty() { Clipboard::of(project, id) } else { Clipboard::of_many(project, &group) });
                if self.tool == Tool::Razor { return Drag::Nothing; }
                if track.locked {
                    editor.show_message("The track is locked: unlock it to change its clips.");
                    return Drag::Nothing;
                }
                let at = self.view.time(origin.x);
                let drag = match (self.tool, part) {
                    (Tool::Slip, _) => Drag::Slip { clip: id, origin: at },
                    (Tool::Slide, _) => Drag::Slide { clip: id, origin: at },
                    (_, Part::Body) => Drag::Move {
                        clip: id, grab: at - clip.start, length: clip.duration, kind: track.kind, home: track.id, points, copy,
                        group: if self.tool == Tool::Select { group } else { vec![] }, from: clip.start,
                    },
                    (Tool::Roll, Part::End) => Drag::Roll { left: id, points },
                    (Tool::Roll, Part::Start) => {
                        match before {
                            Some((left, points)) => Drag::Roll { left, points },
                            None => {
                                editor.show_message("There's no clip just before this one to roll against.");
                                return Drag::Nothing;
                            }
                        }
                    }
                    (Tool::Ripple, part) => Drag::Trim { clip: id, part, ripple: true, points },
                    (Tool::Select, part) if alt && clip.link_id.is_some() => Drag::SplitEdit { clip: id, part, points },
                    (_, part) => Drag::Trim { clip: id, part, ripple: alt && part == Part::End, points },
                };
                self.trim_base = match &drag {
                    Drag::Trim { part: Part::Start, .. } | Drag::Roll { .. } if self.tool == Tool::Roll && part == Part::Start => clip.start,
                    Drag::Trim { part: Part::Start, .. } => clip.start,
                    _ => clip.end(),
                };
                editor.begin_drag();
                drag
            }
            Hit::Lane { .. } | Hit::Nothing if self.tool == Tool::Select && areas.lanes.contains(origin) => {
                let y = origin.y - areas.tracks.min.y + self.scroll_y;
                Drag::Box(multi_select::BoxDrag::begin(editor, self.view.time(origin.x), y, keys))
            }
            _ => Drag::Nothing,
        }
    }

    /// "00:00:04:12  +00:00:00:05": the edge's timecode and how far it moved from where the drag began.
    fn edge_readout(&self, rate: editor_core::FrameRate, edge: Time) -> String {
        format!("{}  {}", crate::ui::widgets::time_text(rate, edge), signed_timecode(rate, edge - self.trim_base))
    }

    fn continue_drag(&mut self, drag: &Drag, editor: &mut Editor, rows: &[Row], areas: Areas, pos: Pos2) {
        let rate = editor.project().settings.frame_rate;
        let tolerance = self.view.span(geometry::SNAP_PIXELS);
        let at = self.view.time(pos.x);
        let snapped = |points: &[Time]| editor_core::Project::snap(at, points, tolerance);
        match drag {
            Drag::Scrub => editor.seek(rate.snap(at).max(Time::ZERO)),
            Drag::Move { clip, grab, length, kind, home, points, copy, group, from } => {
                let wanted = (at - *grab).max(Time::ZERO);
                let (start, snapped) = geometry::snap_move(wanted, *length, points, tolerance);
                self.snap_line = snapped;
                self.readout = Some(format!("{}  {}", crate::ui::widgets::time_text(rate, start.max(Time::ZERO)), signed_timecode(rate, start.max(Time::ZERO) - *from)));
                let project = editor.project();
                let target = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y)
                    .map(|r| &project.tracks[r.track])
                    .filter(|t| t.kind == *kind && !t.locked)
                    .map(|t| t.id)
                    .unwrap_or(*home);
                let (clip, start) = (*clip, start.max(Time::ZERO));
                if let Some(board) = copy {
                    // A group of copies keeps its clips on their own tracks; the earliest one is where `start` points.
                    let place = if group.is_empty() { start } else { board.first_start().unwrap_or(*from) + (start - *from) };
                    let track = group.is_empty().then_some(target);
                    if let Ok(new) = editor.drag_update(|p| board.paste_many(p, place, track)) {
                        let mut new = new.into_iter();
                        let first = new.next();
                        editor.set_selection(first, new.collect());
                    }
                    return;
                }
                if !group.is_empty() {
                    let ids = group.clone();
                    let delta = start - *from;
                    let _ = editor.drag_update(|p| multi_select::move_group(p, &ids, delta));
                    return;
                }
                // A grouped clip takes its group along.
                if editor.drag_update(|p| p.move_grouped(clip, target, start, PlaceMode::NearestFree)).is_err() && target != *home {
                    let _ = editor.drag_update(|p| p.move_grouped(clip, *home, start, PlaceMode::NearestFree));
                }
                if let Some(c) = editor.project().clip(clip) { self.readout = Some(readouts::moving(rate, c.start, *from)); }
            }
            Drag::Trim { clip, part, ripple, points } => {
                let s = snapped(points);
                self.snap_line = s;
                let t = s.unwrap_or(at).max(Time::ZERO);
                // Remixing instead of trimming: nothing changes while dragging (the song can be made longer than
                // its file), only where it would end is shown.
                if self.remix_trim && *part == Part::End && !*ripple && editor.project().music_remix_source(*clip).is_ok() {
                    let end = rate.snap(t);
                    let start = editor.project().clip(*clip).map_or(Time::ZERO, |c| c.start);
                    if end > start {
                        self.remix_end = Some(end);
                        self.snap_line = Some(end);
                        self.readout = Some(format!("Remix to {}  ({:.1} s)", crate::ui::widgets::time_text(rate, end), (end - start).as_seconds()));
                    }
                    return;
                }
                let (clip, ripple) = (*clip, *ripple);
                let _ = match (*part, ripple) {
                    (Part::Start, true) => editor.drag_update(|p| p.ripple_trim_start(clip, t).map(|_| ())),
                    // A group's outer edges trim together.
                    (Part::Start, false) => editor.drag_update(|p| p.trim_group_start(clip, t).map(|_| ())),
                    (_, true) => editor.drag_update(|p| p.ripple_trim_end(clip, t).map(|_| ())),
                    (_, false) => editor.drag_update(|p| p.trim_group_end(clip, t).map(|_| ())),
                };
                if let Some(c) = editor.project().clip(clip) {
                    let edge = if *part == Part::Start { c.start } else { c.end() };
                    let what = match (*part == Part::Start, ripple) { (true, true) => "Ripple in", (false, true) => "Ripple out", (true, false) => "In", (false, false) => "Out" };
                    self.readout = Some(format!("{what}  {}", self.edge_readout(rate, edge)));
                }
            }
            Drag::SplitEdit { clip, part, points } => {
                let s = snapped(points);
                self.snap_line = s;
                let t = s.unwrap_or(at).max(Time::ZERO);
                let (clip, at_start) = (*clip, *part == Part::Start);
                let _ = editor.drag_update(|p| p.trim_edge_alone(clip, at_start, t).map(|_| ()));
                if let Some(c) = editor.project().clip(clip) {
                    let edge = if at_start { c.start } else { c.end() };
                    self.readout = Some(format!("Split edit {}  {}", if at_start { "in" } else { "out" }, self.edge_readout(rate, edge)));
                }
            }
            Drag::Roll { left, points } => {
                let s = snapped(points);
                self.snap_line = s;
                let t = rate.snap(s.unwrap_or(at).max(Time::ZERO));
                let left = *left;
                let _ = editor.drag_update(|p| p.roll(left, t).map(|_| ()));
                if let Some(c) = editor.project().clip(left) { self.readout = Some(format!("Roll  {}", self.edge_readout(rate, c.end()))); }
            }
            Drag::Slip { clip, origin } => {
                // The media is dragged under the clip: right shows earlier frames, as in Premiere.
                let offset = rate.snap(*origin - at);
                let clip = *clip;
                let _ = editor.drag_update(|p| p.slip(clip, offset).map(|_| ()));
                if let Some(c) = editor.project().clip(clip) { self.readout = Some(readouts::slipping(rate, -offset, c)); }
            }
            Drag::Slide { clip, origin } => {
                let offset = rate.snap(at - *origin);
                let clip = *clip;
                let _ = editor.drag_update(|p| p.slide(clip, offset).map(|_| ()));
                if let Some(c) = editor.project().clip(clip) { self.readout = Some(readouts::sliding(rate, offset, c)); }
            }
            Drag::Fade { clip, out } => {
                let Some(c) = editor.project().clip(*clip).cloned() else { return };
                let t = rate.snap(at);
                let (id, out) = (*clip, *out);
                let fade = if out { c.end() - t } else { t - c.start };
                let fade = Time(fade.0.clamp(0, c.duration.0));
                let _ = editor.drag_update(|p| p.adjust(id, |c| if out { c.fade_out = fade } else { c.fade_in = fade }));
                self.readout = Some(format!("Fade {} {}", if out { "out" } else { "in" }, crate::ui::widgets::time_text(rate, fade)));
            }
            Drag::Key { clip, property, at, easing } => {
                if let Some(rect) = self.clip_rect(editor.project(), rows, areas, *clip) {
                    key_lines::set_value(editor, *clip, *property, *at, *easing, key_lines::value_at_y(*property, rect, pos.y));
                }
            }
            Drag::TrackKey { track, param, at } => {
                if let Some(lane) = self.lane_rect(editor.project(), rows, areas, *track) {
                    let value = track_keys::value_at_y(*param, lane, pos.y);
                    track_keys::set_value(editor, *track, *param, *at, value);
                    self.readout = Some(match param {
                        editor_core::mix::MixAutomation::Volume => format!("{} dB", crate::ui::mixer::db_text(value)),
                        editor_core::mix::MixAutomation::Pan => crate::ui::mixer::pan_text(value),
                    });
                }
            }
            Drag::Box(b) => b.update(editor, rows, at, pos.y - areas.tracks.min.y + self.scroll_y),
            Drag::Resize { track, from, y } => {
                self.heights.insert(*track, geometry::clamp_row(from + pos.y - y));
                self.header_state.resized(*track);
            }
            Drag::Nothing => {}
        }
    }

    /// A sound track's lane on screen.
    fn lane_rect(&self, project: &Project, rows: &[Row], areas: Areas, track: Id) -> Option<Rect> {
        let index = project.tracks.iter().position(|t| t.id == track)?;
        let row = rows.iter().find(|r| r.track == index)?;
        let top = areas.tracks.min.y + row.top - self.scroll_y;
        Some(Rect::from_min_max(egui::pos2(areas.lanes.min.x, top), egui::pos2(areas.lanes.max.x, top + row.height)))
    }

    /// With track keyframes shown: the sound track under `pos` and what is on its line there.
    fn track_key_pick(&self, project: &Project, rows: &[Row], areas: Areas, pos: Pos2) -> Option<(Id, editor_core::mix::MixAutomation, track_keys::Pick)> {
        let param = self.track_keys?;
        if self.tool != Tool::Select || !areas.lanes.contains(pos) { return None; }
        let row = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y)?;
        let track = project.tracks.get(row.track).filter(|t| t.kind == TrackKind::Audio)?;
        let lane = self.lane_rect(project, rows, areas, track.id)?;
        track_keys::pick(&self.view, project, track.id, param, lane, pos).map(|p| (track.id, param, p))
    }

    /// With keyframe lines shown: the clip under `pos` and what is on its line there.
    fn key_pick(&self, project: &Project, rows: &[Row], areas: Areas, pos: Pos2) -> Option<(Id, Option<key_lines::Pick>)> {
        if !self.key_lines || self.tool != Tool::Select || !areas.lanes.contains(pos) { return None; }
        let Hit::Clip { id, .. } = self.hit(project, rows, areas, pos) else { return None };
        let rect = self.clip_rect(project, rows, areas, id)?;
        let clip = project.clip(id)?;
        let kind = project.tracks[project.locate(id)?.0].kind;
        Some((id, key_lines::pick(&self.view, clip, kind, self.key_property, rect, pos)))
    }

    /// Ctrl-click on a keyframe line puts a keyframe there. Gives whether the click was on a line.
    fn add_key_at(&mut self, editor: &mut Editor, rows: &[Row], areas: Areas, pos: Pos2) -> bool {
        let Some((id, Some(key_lines::Pick::Line { property, at }))) = self.key_pick(editor.project(), rows, areas, pos) else { return false };
        if !key_lines::editable(editor.project(), id) {
            editor.show_message("The track is locked: unlock it to change its keyframes.");
            return true;
        }
        let Some(clip) = editor.project().clip(id).cloned() else { return false };
        multi_select::select_only(editor, id);
        key_lines::add_key(editor, &clip, property, at)
    }

    /// The selected clip's fade handle under the pointer, if any: (the clip, whether it is the fade out).
    fn fade_handle_at(&self, project: &Project, selected: Option<Id>, rows: &[Row], areas: Areas, pos: Pos2) -> Option<(Id, bool)> {
        let id = selected?;
        let (t, _) = project.locate(id)?;
        if project.tracks[t].locked { return None; }
        let clip = project.clip(id)?;
        let rect = self.clip_rect(project, rows, areas, id)?;
        if rect.width() < 40.0 || !areas.lanes.contains(pos) { return None; }
        let (a, b) = draw::fade_handle_centres(&self.view, clip, rect);
        let near = |c: Pos2| c.distance(pos) <= 10.0;
        if near(b) { Some((id, true)) } else if near(a) { Some((id, false)) } else { None }
    }

    /// Dragging near the left or right edge scrolls the timeline along.
    fn edge_scroll(&mut self, ui: &egui::Ui, pos: Pos2, areas: Areas) {
        let margin = 28.0;
        let step = if pos.x > areas.lanes.max.x - margin { 10.0 } else if pos.x < areas.lanes.min.x + margin && self.view.left > 0.0 { -10.0 } else { 0.0 };
        if step != 0.0 {
            self.view.scroll(step);
            ui.ctx().request_repaint();
        }
    }

    /// The pointer's shape for what a press would do there, and a faint outline on the clip under it.
    fn hover(&self, ui: &egui::Ui, response: &egui::Response, editor: &Editor, rows: &[Row], areas: Areas) {
        let dragging = self.drag.as_ref().filter(|_| response.dragged());
        let cursor = match dragging {
            Some(Drag::Move { .. }) => Some(CursorIcon::Grabbing),
            Some(Drag::Trim { .. } | Drag::SplitEdit { .. } | Drag::Roll { .. } | Drag::Slip { .. } | Drag::Slide { .. }) => Some(CursorIcon::ResizeHorizontal),
            Some(Drag::Resize { .. }) => Some(CursorIcon::ResizeVertical),
            Some(Drag::Fade { .. }) => Some(CursorIcon::Grabbing),
            Some(Drag::Key { .. } | Drag::TrackKey { .. }) => Some(CursorIcon::ResizeVertical),
            Some(_) => None,
            None => {
                let Some(pos) = response.hover_pos() else { return };
                if self.row_edge(rows, areas, pos).is_some() {
                    Some(CursorIcon::ResizeVertical)
                } else if let Some((_, _, pick)) = self.track_key_pick(editor.project(), rows, areas, pos) {
                    Some(match pick { track_keys::Pick::Key(_) => CursorIcon::ResizeVertical, track_keys::Pick::Line(_) => CursorIcon::Crosshair })
                } else if let Some((_, Some(pick))) = self.key_pick(editor.project(), rows, areas, pos) {
                    Some(match pick { key_lines::Pick::Key { .. } => CursorIcon::ResizeVertical, key_lines::Pick::Line { .. } => CursorIcon::Crosshair })
                } else {
                    match self.hit(editor.project(), rows, areas, pos) {
                        Hit::Clip { id, part } => {
                            if let Some(rect) = self.clip_rect(editor.project(), rows, areas, id) {
                                let p = ui.painter().with_clip_rect(areas.lanes);
                                p.rect_stroke(rect, crate::ui::theme::corner(4), egui::Stroke::new(1.0_f32, egui::Color32::from_white_alpha(70)), egui::StrokeKind::Inside);
                            }
                            let over_fade = self.tool == Tool::Select && self.fade_handle_at(editor.project(), editor.selection, rows, areas, pos).is_some();
                            Some(match (self.tool, part) {
                                _ if over_fade => CursorIcon::Grab,
                                (Tool::Razor, _) => CursorIcon::Crosshair,
                                (Tool::Slip | Tool::Slide, _) => CursorIcon::ResizeHorizontal,
                                (_, Part::Start | Part::End) => CursorIcon::ResizeHorizontal,
                                (_, Part::Body) => CursorIcon::Grab,
                            })
                        }
                        Hit::Ruler { .. } => Some(CursorIcon::PointingHand),
                        _ => None,
                    }
                }
            }
        };
        if let Some(c) = cursor { ui.ctx().set_cursor_icon(c); }
    }

    /// The in and out marks: a light band over the marked part of the ruler, and the marked time faintly lit.
    fn in_out(&self, painter: &egui::Painter, project: &Project, areas: Areas) {
        let Some(range) = project.marked_range() else { return };
        let (x0, x1) = (self.view.x(range.start), self.view.x(range.end()));
        let ruler = painter.with_clip_rect(areas.ruler);
        let band = Rect::from_min_max(egui::pos2(x0, areas.ruler.max.y - 5.0), egui::pos2(x1, areas.ruler.max.y));
        ruler.rect_filled(band, 0, theme::ACCENT.gamma_multiply(0.6));
        let lanes = painter.with_clip_rect(areas.lanes);
        lanes.rect_filled(Rect::from_min_max(egui::pos2(x0, areas.lanes.min.y), egui::pos2(x1, areas.lanes.max.y)), 0, egui::Color32::from_white_alpha(8));
        for (x, t) in [(x0, project.in_point), (x1, project.out_point)] {
            if t.is_none() { continue; }
            painter.with_clip_rect(areas.lanes.union(areas.ruler)).vline(x, areas.ruler.min.y..=areas.whole.max.y, egui::Stroke::new(1.0_f32, theme::ACCENT.gamma_multiply(0.7)));
        }
    }

    /// Media dragged from the bin and let go over a track.
    fn drop_target(&mut self, ui: &egui::Ui, response: &egui::Response, editor: &mut Editor, rows: &[Row], areas: Areas) {
        let Some(pos) = ui.input(|i| i.pointer.hover_pos()) else { return };
        let from_source = response.dnd_hover_payload::<super::source_monitor::SourceDrag>().is_some();
        if (from_source || response.dnd_hover_payload::<MediaDrag>().is_some()) && areas.lanes.contains(pos) {
            let x = pos.x;
            ui.painter().with_clip_rect(areas.lanes).line_segment(
                [egui::pos2(x, areas.lanes.min.y), egui::pos2(x, areas.lanes.max.y)], egui::Stroke::new(2.0_f32, theme::ACCENT));
            ui.ctx().set_cursor_icon(CursorIcon::Copy);
        }
        if response.dnd_hover_payload::<TemplateDrag>().is_some() && areas.lanes.contains(pos) {
            ui.painter().with_clip_rect(areas.lanes).line_segment(
                [egui::pos2(pos.x, areas.lanes.min.y), egui::pos2(pos.x, areas.lanes.max.y)], egui::Stroke::new(2.0_f32, theme::ACCENT));
            ui.ctx().set_cursor_icon(CursorIcon::Copy);
        }
        if response.dnd_hover_payload::<super::effect_presets::PresetDrag>().is_some() && areas.lanes.contains(pos) {
            if let Hit::Clip { id, .. } = self.hit(editor.project(), rows, areas, pos) {
                if let Some(rect) = self.clip_rect(editor.project(), rows, areas, id) {
                    ui.painter().with_clip_rect(areas.lanes).rect_stroke(rect, crate::ui::theme::corner(4), egui::Stroke::new(2.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
                }
            }
            ui.ctx().set_cursor_icon(CursorIcon::Copy);
        }
        if let Some(drag) = release_payload::<super::effect_presets::PresetDrag>(response) {
            if areas.lanes.contains(pos) {
                if let Hit::Clip { id, .. } = self.hit(editor.project(), rows, areas, pos) {
                    multi_select::select_only(editor, id);
                    super::effect_presets::apply_drag(editor, id, &drag);
                }
            }
        }
        // An effect from the Effects panel goes on the clip under the pointer; a transition on the cut it is nearest.
        if let Some(drag) = response.dnd_hover_payload::<super::effects::FxDrag>() {
            if areas.lanes.contains(pos) {
                let accent = egui::Stroke::new(2.0_f32, theme::ACCENT);
                let lanes = ui.painter().with_clip_rect(areas.lanes);
                if let super::effects::FxDrag::Transition(_) = *drag {
                    if let Some((_, rect)) = self.cut_target(editor.project(), rows, areas, pos) {
                        lanes.rect_filled(Rect::from_x_y_ranges(rect.min.x - 3.0..=rect.min.x + 3.0, rect.y_range()), 0, theme::ACCENT);
                        ui.ctx().set_cursor_icon(CursorIcon::Copy);
                    } else {
                        ui.ctx().set_cursor_icon(CursorIcon::NotAllowed);
                    }
                } else if let Hit::Clip { id, .. } = self.hit(editor.project(), rows, areas, pos) {
                    if let Some(rect) = self.clip_rect(editor.project(), rows, areas, id) {
                        lanes.rect_stroke(rect, crate::ui::theme::corner(4), accent, egui::StrokeKind::Inside);
                    }
                    ui.ctx().set_cursor_icon(CursorIcon::Copy);
                } else {
                    ui.ctx().set_cursor_icon(CursorIcon::NotAllowed);
                }
            }
        }
        if let Some(drag) = release_payload::<super::effects::FxDrag>(response) {
            if areas.lanes.contains(pos) {
                let target = if let super::effects::FxDrag::Transition(_) = *drag {
                    self.cut_target(editor.project(), rows, areas, pos).map(|(id, _)| id)
                } else if let Hit::Clip { id, .. } = self.hit(editor.project(), rows, areas, pos) { Some(id) } else { None };
                if let Some(id) = target {
                    // Dropped on a clip of the selection: all the selected clips get it, and the selection stays.
                    let selected = editor.selected_ids();
                    let clips = if selected.contains(&id) { selected } else { multi_select::select_only(editor, id); vec![id] };
                    // The clips are selected and Effect Controls come forward, the new effect open in it.
                    if super::effects::apply_drag_to(editor, &clips, *drag) { self.wants_controls = true; }
                }
            }
        }
        if response.dnd_hover_payload::<super::library::LibraryDrag>().is_some() && areas.lanes.contains(pos) {
            ui.painter().with_clip_rect(areas.lanes).line_segment(
                [egui::pos2(pos.x, areas.lanes.min.y), egui::pos2(pos.x, areas.lanes.max.y)], egui::Stroke::new(2.0_f32, theme::ACCENT));
            ui.ctx().set_cursor_icon(CursorIcon::Copy);
        }
        if let Some(drag) = release_payload::<super::library::LibraryDrag>(response) {
            if areas.lanes.contains(pos) {
                let track = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y).map(|r| editor.project().tracks[r.track].id);
                let time = editor.project().settings.frame_rate.snap(self.view.time(pos.x)).max(Time::ZERO);
                editor.import_at(vec![drag.0.clone()], Some((track, time)));
            }
        }
        if let Some(drag) = release_payload::<TemplateDrag>(response) {
            if areas.lanes.contains(pos) {
                let time = editor.project().settings.frame_rate.snap(self.view.time(pos.x)).max(Time::ZERO);
                super::templates_panel::add(editor, drag.template, &drag.options, time, drag.nest);
            }
        }
        if let Some(payload) = release_payload::<MediaDrag>(response) {
            if !areas.lanes.contains(pos) { return; }
            let rate = editor.project().settings.frame_rate;
            let track = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y).map(|r| editor.project().tracks[r.track].id);
            let time = rate.snap(self.view.time(pos.x)).max(Time::ZERO);
            editor.place_media(payload.0, track, Some(time));
        }
        if let Some(drag) = release_payload::<super::source_monitor::SourceDrag>(response) {
            if !areas.lanes.contains(pos) { return; }
            let track = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y).map(|r| editor.project().tracks[r.track].id);
            let time = editor.project().settings.frame_rate.snap(self.view.time(pos.x)).max(Time::ZERO);
            // Ctrl held: Insert, pushing what follows later; else Overwrite, as in Premiere.
            let mode = if ui.input(|i| i.modifiers.ctrl) { editor_core::SourceEditMode::Insert } else { editor_core::SourceEditMode::Overwrite };
            let targets = self.targets.clone();
            let mut placed = None;
            editor.edit(mode.title(), |p| super::source_monitor::source_drop(p, *drag, track, time, mode, &targets).map(|c| placed = c.first().map(|c| c.id)));
            if let Some(id) = placed { multi_select::select_only(editor, id); }
        }
    }

    fn menu_ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        ui.set_min_width(200.0);
        let Some(menu) = self.menu else { ui.close(); return };
        let item = |ui: &mut egui::Ui, action: Action, enabled: bool| widgets::menu_item(ui, action.title(), &shortcuts::text(action), enabled);
        match menu {
            MenuFor::Clip(id, at) => {
                let Some(clip) = editor.project().clip(id).cloned() else { ui.close(); return };
                let p = editor.project();
                let locked = p.locate(id).is_some_and(|(t, _)| p.tracks[t].locked);
                let on_video = p.locate(id).is_some_and(|(t, _)| p.tracks[t].kind == TrackKind::Video);
                let at = p.settings.frame_rate.snap(at);
                let can_split = at > clip.start && at < clip.end() && !locked;
                let detach = clip.link_id.is_none() && on_video && !locked;
                let can_transition = p.can_have_transition(id) && !locked;
                let plays_own_sound = p.plays_own_sound(&clip);
                multi_select::keep_or_select(editor, id);
                let grouped = editor.project().is_grouped(id);
                let several = editor.project().selection_closure(&editor.selected_ids()).len() > editor.project().linked_clips(id).len();
                if widgets::menu_item(ui, "Split here", "", can_split) { editor.edit("Split", |p| p.split(id, at)); }
                if item(ui, Action::Split, !locked) { self.asks.push(Action::Split); }
                ui.separator();
                if item(ui, Action::Cut, !locked) { self.asks.push(Action::Cut); }
                if item(ui, Action::Copy, true) { self.asks.push(Action::Copy); }
                if item(ui, Action::Duplicate, !locked) { self.asks.push(Action::Duplicate); }
                let enabled = clip.enabled;
                if item(ui, Action::ToggleClipEnabled, !locked) { self.asks.push(Action::ToggleClipEnabled); }
                if widgets::menu_item(ui, "Rename…", "", !locked) { self.asks.push(Action::RenameClip); ui.close(); }
                widgets::submenu(ui, "Label", |ui| {
                    for name in editor_core::clip_appearance::CLIP_LABELS {
                        let on = clip.label.as_deref() == Some(name);
                        if widgets::menu_check(ui, &(name[..1].to_uppercase() + &name[1..]), "", on) {
                            let ids = editor.selected_ids();
                            editor.edit("Label clip", |p| { for id in ids { p.set_clip_label(id, if on { None } else { Some(name) })?; } Ok(()) });
                            ui.close();
                        }
                    }
                });
                let _ = enabled;
                if widgets::menu_item(ui, "Group", "", several && !locked) { editor.group_selection(); }
                if widgets::menu_item(ui, "Ungroup", "", grouped && !locked) { editor.ungroup_selection(); }
                ui.separator();
                if item(ui, Action::Speed, !locked) { self.asks.push(Action::Speed); }
                if item(ui, Action::DetectBeats, !locked) { self.asks.push(Action::DetectBeats); }
                if item(ui, Action::SplitAtScenes, !locked) { self.asks.push(Action::SplitAtScenes); }
                if item(ui, Action::RemoveSilences, true) { self.asks.push(Action::RemoveSilences); }
                // Cutting out the subject (the Clip menu has it too); greyed with the reason when it can't run.
                let blocked = super::subject_masker::SubjectMasker::cutout_blocked(editor, Some(clip.id));
                let r = ui.add_enabled_ui(blocked.is_none(), |ui| item(ui, Action::PrepareRemoveBackground, blocked.is_none()));
                if r.inner { self.asks.push(Action::PrepareRemoveBackground); }
                if let Some(why) = blocked { r.response.on_disabled_hover_text(why); }
                if widgets::menu_item(ui, "Add transition from the clip before", "", can_transition) {
                    let rate = editor.project().settings.frame_rate;
                    let length = crate::prefs::transition_length(rate);
                    editor.set_transition(id, Some(editor_core::Transition::new(editor_core::TransitionKind::CrossDissolve, length)));
                }
                ui.separator();
                if item(ui, Action::DetachAudio, detach && plays_own_sound) { self.asks.push(Action::DetachAudio); }
                if item(ui, Action::Unlink, clip.link_id.is_some() && !locked) { self.asks.push(Action::Unlink); }
                ui.separator();
                if super::nesting::nesting_menu(ui, editor) == Some(super::nesting::NestingCommand::CreateMulticam) {
                    self.asks.push(Action::CreateMulticam);
                }
                ui.separator();
                if item(ui, Action::Delete, !locked) { self.asks.push(Action::Delete); }
                if item(ui, Action::RippleDelete, !locked) { self.asks.push(Action::RippleDelete); }
                ui.separator();
                key_lines::menu(ui, &mut self.key_lines, &mut self.key_property);
                track_keys::menu(ui, &mut self.track_keys);
            }
            MenuFor::TrackKey(track, param, at) => {
                ui.label(egui::RichText::new(track_keys::name(param)).strong());
                if widgets::menu_item(ui, "Delete keyframe", "", true) { track_keys::delete(editor, track, param, at); }
            }
            MenuFor::Marker(id) => {
                let Some(marker) = editor.project().markers.iter().find(|m| m.id == id).cloned() else { ui.close(); return };
                ui.label("Marker name");
                let edit = ui.add(egui::TextEdit::singleline(&mut self.marker_name).desired_width(180.0));
                let enter = edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                if (enter || ui.button("Rename").clicked()) && self.marker_name.trim() != marker.name {
                    let name = self.marker_name.trim().to_string();
                    editor.update_marker("Rename marker", id, |m| m.name = name);
                    ui.close();
                }
                ui.separator();
                ui.horizontal(|ui| {
                    for colour in MarkerColor::ALL {
                        let (fill, label) = draw::marker_colour(colour);
                        let b = ui.add(egui::Button::new("").fill(fill).min_size(egui::vec2(18.0, 18.0))
                            .stroke(if colour == marker.color { egui::Stroke::new(2.0_f32, egui::Color32::WHITE) } else { egui::Stroke::NONE }));
                        b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, colour == marker.color, label));
                        if b.on_hover_text(label).clicked() { editor.update_marker("Marker colour", id, |m| m.color = colour); }
                    }
                });
                ui.separator();
                if widgets::menu_item(ui, "Delete marker", "", true) { editor.remove_marker(id); }
            }
            MenuFor::Track(id) => {
                let Some(track) = editor.project().track(id).cloned() else { ui.close(); return };
                let video = track.kind == TrackKind::Video;
                ui.label(egui::RichText::new(&track.name).strong());
                if widgets::menu_item(ui, "Close gaps", "", !track.locked && !track.clips.is_empty()) {
                    let mut closed = 0;
                    editor.edit("Close gaps", |p| { closed = p.close_gaps(id)?; Ok(()) });
                    if closed == 0 { editor.show_message("No gap could be closed on this track (a linked clip in the way leaves its gap)."); }
                }
                if widgets::menu_item(ui, "Add track above", "", true) { add_track_beside(editor, id, true); }
                if widgets::menu_item(ui, "Add track below", "", true) { add_track_beside(editor, id, false); }
                ui.separator();
                if video {
                    if widgets::menu_check(ui, "Hide track", "", track.hidden) { editor.change_track(id, |t| t.hidden = !t.hidden); }
                } else if widgets::menu_check(ui, "Mute track", "", track.muted) { editor.change_track(id, |t| t.muted = !t.muted); }
                if widgets::menu_check(ui, "Lock track", "", track.locked) { editor.change_track(id, |t| t.locked = !t.locked); }
                if widgets::menu_check(ui, "Sync lock", "", track.sync_locked) { editor.change_track(id, |t| t.sync_locked = !t.sync_locked); }
                ui.separator();
                if widgets::menu_item(ui, "Move up", "", true) { editor.move_track(id, if video { 1 } else { -1 }); }
                if widgets::menu_item(ui, "Move down", "", true) { editor.move_track(id, if video { -1 } else { 1 }); }
                if widgets::menu_item(ui, "Reset height", "", self.heights.contains_key(&id)) { self.heights.remove(&id); self.header_state.resized(id); }
                let same = same_kind(editor.project(), track.kind);
                let all = self.header_state.all_folded(&same);
                let what = if video { "video" } else { "sound" };
                let text = if all { format!("Unfold all {what} tracks") } else { format!("Fold all {what} tracks") };
                if widgets::menu_item(ui, &text, "Alt+click ▾", true) { self.header_state.fold_all(&mut self.heights, &same, geometry::MIN_ROW); }
                super::track_headers::label_menu(ui, editor, &track);
                if !video { ui.separator(); track_keys::menu(ui, &mut self.track_keys); }
                ui.separator();
                let last = editor.project().tracks.iter().filter(|t| t.kind == track.kind).count() <= 1;
                if widgets::menu_item(ui, "Delete track", "", !last) { editor.remove_track(id); }
            }
            MenuFor::Empty => {
                if item(ui, Action::Paste, true) { self.asks.push(Action::Paste); }
                ui.separator();
                if item(ui, Action::AddMarker, true) { self.asks.push(Action::AddMarker); }
                if item(ui, Action::AddVideoTrack, true) { self.asks.push(Action::AddVideoTrack); }
                if item(ui, Action::AddAudioTrack, true) { self.asks.push(Action::AddAudioTrack); }
                ui.separator();
                if item(ui, Action::ZoomFit, true) { self.asks.push(Action::ZoomFit); }
                ui.separator();
                key_lines::menu(ui, &mut self.key_lines, &mut self.key_property);
                track_keys::menu(ui, &mut self.track_keys);
            }
        }
    }

    /// The track headers: the kind's icon, the track's name on a small badge, and its hide or mute and lock
    /// buttons. Real buttons over the painted timeline.
    fn headers(&mut self, ui: &mut egui::Ui, editor: &mut Editor, rows: &[Row], areas: Areas) {
        let clip = areas.headers;
        for row in rows {
            let top = areas.tracks.min.y + row.top - self.scroll_y;
            let rect = Rect::from_min_size(egui::pos2(areas.whole.min.x, top), egui::vec2(geometry::HEADER_WIDTH, row.height));
            if !rect.intersects(clip) { continue; }
            // The header's settings, without the track's clips (a clone of a track of hundreds of clips every frame
            // was most of the timeline's time on big projects).
            let track = {
                let t = &editor.project().tracks[row.track];
                editor_core::Track { id: t.id, kind: t.kind, name: t.name.clone(), clips: vec![], muted: t.muted, hidden: t.hidden, locked: t.locked,
                    volume: t.volume, pan: t.pan, solo: t.solo, sync_locked: t.sync_locked, extra: t.extra.clone() }
            };
            let audio = draw::audio_index(editor.project(), row.track);
            // With track keyframes shown, a tall enough sound track's header reads the value at the playhead.
            if let (Some(param), TrackKind::Audio) = (self.track_keys, track.kind) {
                if row.height >= theme::ROW + 20.0 {
                    let (text, automated) = track_keys::readout(editor.project(), track.id, param, editor.playhead());
                    ui.painter().with_clip_rect(clip).text(egui::pos2(rect.min.x + 18.0, top + theme::ROW + 2.0), egui::Align2::LEFT_TOP, text,
                        egui::FontId::monospace(theme::SMALL_SIZE - 1.0), if automated { track_keys::LINE } else { *theme::TEXT_DIM });
                }
            }
            // The buttons sit in the header's top part on tall tracks, centred on short ones.
            let band = Rect::from_min_size(rect.min, egui::vec2(rect.width(), rect.height().min(theme::ROW + 4.0)));
            let inside = Rect::from_min_max(band.min + egui::vec2(12.0, 3.0), band.max - egui::vec2(8.0, 1.0));
            let mut child = ui.new_child(egui::UiBuilder::new().max_rect(inside).layout(egui::Layout::left_to_right(egui::Align::Center)));
            child.set_clip_rect(clip);
            child.spacing_mut().item_spacing.x = 4.0;
            // Folding: the track down to a thin row, and back.
            let folded = self.header_state.is_folded(track.id);
            let fold = child.add(egui::Button::new(egui::RichText::new(if folded { icons::RIGHT } else { icons::DOWN }).size(theme::SMALL_SIZE).color(theme::TEXT_DIM))
                .frame_when_inactive(false).min_size(egui::vec2(14.0, 18.0)));
            let fold_label = if folded { format!("Unfold {}", track.name) } else { format!("Fold {} to a thin row", track.name) };
            fold.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, fold_label.clone()));
            let what = if track.kind == TrackKind::Video { "video" } else { "sound" };
            if fold.on_hover_text(format!("{fold_label}\nAlt+click: fold or unfold all {what} tracks")).clicked() {
                if child.input(|i| i.modifiers.alt) {
                    let same = same_kind(editor.project(), track.kind);
                    self.header_state.fold_all(&mut self.heights, &same, geometry::MIN_ROW);
                } else {
                    self.header_state.toggle_fold(&mut self.heights, track.id, geometry::MIN_ROW);
                }
            }
            // Source patching, as Premiere's left column: the source's V1 (or A1) sits on the track it goes to.
            let patched = self.targets.patched(editor.project(), track.kind) == Some(track.id);
            let source = if track.kind == TrackKind::Video { "V1" } else { "A1" };
            let label = if patched { format!("The source's {source} goes on {}: Insert (,) and Overwrite (.) put it here. Click to turn it off", track.name) }
                else { format!("Patch the source's {source} to {}: Insert and Overwrite put it here", track.name) };
            if patch_chip(&mut child, source, &label, patched).clicked() { self.targets.toggle_patch(editor.project(), track.id); }
            // Targeting: Lift, Extract, Paste, Match frame and the Up / Down cut jumps use the tracks whose badge is lit.
            let targeted = self.targets.is_targeted(track.id);
            let colour = super::track_headers::track_colour(&track, draw::badge_colour(track.kind, audio));
            let b = badge(&mut child, &track.name, targeted.then_some(colour));
            let tip = if targeted { format!("{}: targeted. Paste, Lift, Extract, Match frame and the Up / Down cut jumps use it. Click to leave it out", track.name) }
                else { format!("{}: not targeted. Click to target it", track.name) };
            if b.on_hover_text(tip).clicked() { self.targets.toggle_target(track.id); }
            // Every toggle the same size and shape, in the same order on every track (right to left: lock, sync
            // lock, then hide or mute, solo, record), lit amber when on (record red).
            child.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.spacing_mut().item_spacing.x = 2.0;
                let (icon, label) = if track.locked { (icons::LOCK, format!("Unlock {}: its clips can be changed again", track.name)) } else { (icons::UNLOCK, format!("Lock {}: its clips can't be changed", track.name)) };
                if header_button(ui, Glyph::Icon(icon), &label, track.locked, theme::AMBER).clicked() {
                    editor.change_track(track.id, |t| t.locked = !t.locked);
                }
                let label = if track.sync_locked { format!("Sync lock on {}: ripple edits on other tracks move its clips too. Click to turn it off", track.name) }
                    else { format!("Sync lock {}: ripple edits on other tracks move its clips too, so it stays in sync", track.name) };
                if header_button(ui, Glyph::Icon(icons::SYNC), &label, track.sync_locked, theme::AMBER).clicked() {
                    editor.change_track(track.id, |t| t.sync_locked = !t.sync_locked);
                }
                if track.kind == TrackKind::Video {
                    let (icon, label) = if track.hidden { (icons::EYE_OFF, format!("Show {}: it is hidden from the picture", track.name)) } else { (icons::EYE, format!("Hide {} from the picture", track.name)) };
                    if header_button(ui, Glyph::Icon(icon), &label, track.hidden, theme::AMBER).clicked() { editor.change_track(track.id, |t| t.hidden = !t.hidden); }
                } else {
                    let (icon, label) = if track.muted { (icons::MUTED, format!("Unmute {}: it is silent", track.name)) } else { (icons::VOLUME, format!("Mute {}", track.name)) };
                    if header_button(ui, Glyph::Icon(icon), &label, track.muted, theme::AMBER).clicked() { editor.change_track(track.id, |t| t.muted = !t.muted); }
                    let label = if track.solo { format!("Stop soloing {}", track.name) } else { format!("Solo {}: hear only the soloed tracks", track.name) };
                    if header_button(ui, Glyph::Letter("S"), &label, track.solo, theme::AMBER).clicked() { editor.change_track(track.id, |t| t.solo = !t.solo); }
                    let armed = self.header_state.is_armed(editor.project(), track.id);
                    let label = if armed { format!("{}: a voice-over goes here. Click to stop", track.name) } else { format!("Record voice-overs onto {}", track.name) };
                    if header_button(ui, Glyph::Dot, &label, armed, theme::DANGER).clicked() { self.header_state.toggle_armed(track.id); }
                }
            });
            // A sound track's level while playing: a thin stereo meter along the bottom of its header.
            if track.kind == TrackKind::Audio && row.height >= 34.0 {
                let m = Rect::from_min_max(egui::pos2(rect.min.x + 14.0, rect.max.y - 9.0), egui::pos2(rect.max.x - 10.0, rect.max.y - 4.0));
                super::track_headers::paint_meter(&ui.painter().with_clip_rect(clip), m, self.header_meters.level(track.id));
            }
        }
    }
}

impl Timeline {
    /// For the build's screenshot of the snap marker: a snap shown at the second clip's start.
    pub fn set_up_snap_demo(&mut self, editor: &Editor) {
        self.snap_line = editor.project().tracks.iter().flat_map(|t| &t.clips).nth(1).map(|c| c.start);
    }

    /// For the build's screenshot of the headers: V2 folded and coloured, A1 armed and soloed.
    pub fn set_up_header_demo(&mut self, editor: &mut Editor) {
        let p = editor.project();
        let v = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).map(|t| t.id).collect::<Vec<_>>();
        let a = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).map(|t| t.id);
        if let Some(&v2) = v.get(1) {
            self.header_state.toggle_fold(&mut self.heights, v2, geometry::MIN_ROW);
            editor.edit("Demo", |p| super::track_headers::set_label(p, v2, Some(6)));
        }
        if let Some(&v1) = v.first() { editor.edit("Demo", |p| super::track_headers::set_label(p, v1, Some(1))); }
        if let Some(a1) = a {
            self.header_state.toggle_armed(a1);
            editor.change_track(a1, |t| { t.solo = true; t.sync_locked = true; });
        }
        // The first file's clips take its label colour; the second clip on V1 is graded, so it shows the fx badge.
        editor.edit("Demo", |p| {
            if let Some(first) = p.media.first().map(|m| m.id) { let _ = p.set_label(Some(editor_core::bins::MediaLabel::Forest), &[first]); }
            if let Some(clip) = p.tracks.iter_mut().find(|t| t.kind == TrackKind::Video).and_then(|t| t.clips.get_mut(1)) {
                let mut grade = editor_core::ColorAdjustment::of(clip);
                grade.exposure = 0.4;
                clip.color = grade.to_value();
            }
            Ok(())
        });
        // Made-up levels on the sound tracks, as if playing.
        let p = editor.project();
        let mut n = 0;
        let levels: Vec<[f64; 2]> = p.tracks.iter().map(|t| {
            if t.kind != TrackKind::Audio { return [-90.0; 2]; }
            n += 1;
            if n == 1 { [-8.0, -2.0] } else { [-20.0, -24.0] }
        }).collect();
        self.header_meters.feed(&levels, p);
        self.meters_demo = true;
    }
}

/// A new track of the same kind as `beside`, just above or below it on screen.
fn add_track_beside(editor: &mut Editor, beside: Id, above: bool) {
    editor.edit("Add track", |p| {
        let kind = p.track(beside).ok_or(editor_core::EditError::NoSuchTrack)?.kind;
        let same: Vec<Id> = p.tracks.iter().filter(|t| t.kind == kind).map(|t| t.id).collect();
        let place = same.iter().position(|&t| t == beside).unwrap_or(0) as i64;
        let id = p.add_track(kind);
        // The new track is the last of its kind. Video tracks are listed lowest first and shown top layer first;
        // audio tracks are shown in their order.
        let last = same.len() as i64;
        let wanted = match (kind, above) {
            (TrackKind::Video, true) | (TrackKind::Audio, false) => place + 1,
            _ => place,
        };
        p.move_track(id, wanted - last)
    });
}

/// The tracks of one kind, for folding them all.
fn same_kind(p: &Project, kind: TrackKind) -> Vec<Id> { p.tracks.iter().filter(|t| t.kind == kind).map(|t| t.id).collect() }

/// The source patch of a track header: the source's track name ("V1", "A1") in a lit chip on the patched track, an
/// empty slot on the others (the name shows faintly under the pointer).
fn patch_chip(ui: &mut egui::Ui, source: &str, label: &str, on: bool) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(24.0, 18.0), Sense::click());
    let p = ui.painter();
    // Patched: the source's name in an outline. Not patched: nothing until the pointer is over it, so an unused
    // column doesn't fill every track with empty boxes.
    if on {
        p.rect_stroke(rect, theme::RADIUS, egui::Stroke::new(1.0_f32, theme::ACCENT), egui::StrokeKind::Inside);
        p.text(rect.center(), egui::Align2::CENTER_CENTER, source, theme::bold(10.5), theme::ACCENT);
    } else if r.hovered() {
        p.rect_stroke(rect, theme::RADIUS, egui::Stroke::new(1.0_f32, theme::LINE_STRONG), egui::StrokeKind::Inside);
        p.text(rect.center(), egui::Align2::CENTER_CENTER, source, theme::bold(10.5), *theme::TEXT_DIM);
    }
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// What a header button shows.
enum Glyph { Icon(&'static str), Letter(&'static str), Dot }

/// One header toggle. All are the same size and shape: dim when off, a tinted square with the glyph lit in `lit`
/// when on, so lock, hide, mute, solo and record read alike.
fn header_button(ui: &mut egui::Ui, glyph: Glyph, label: &str, on: bool, lit: egui::Color32) -> egui::Response {
    const SIZE: f32 = 18.0;
    let (rect, r) = ui.allocate_exact_size(egui::vec2(SIZE, SIZE), Sense::click());
    let p = ui.painter();
    if on {
        p.rect_filled(rect, theme::RADIUS, lit.gamma_multiply(0.2));
        p.rect_stroke(rect, theme::RADIUS, egui::Stroke::new(1.0_f32, lit.gamma_multiply(0.45)), egui::StrokeKind::Inside);
    } else if r.hovered() {
        p.rect_filled(rect, theme::RADIUS, theme::HOVER);
    }
    let colour = if on { lit } else if r.hovered() { *theme::TEXT } else { *theme::TEXT_DIM };
    match glyph {
        Glyph::Icon(icon) => { p.text(rect.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(theme::LABEL_SIZE - 1.0), colour); }
        Glyph::Letter(letter) => { p.text(rect.center(), egui::Align2::CENTER_CENTER, letter, theme::bold(11.0), colour); }
        Glyph::Dot => { p.circle_filled(rect.center(), 4.5, colour); }
    }
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, label));
    r.on_hover_text(label)
}

/// A track's name on a small badge ("V1", "A2"): filled with the track's colour while targeted, a plain grey chip
/// when not.
fn badge(ui: &mut egui::Ui, name: &str, colour: Option<egui::Color32>) -> egui::Response {
    let font = theme::bold(11.0);
    let ink = if colour.is_some() { egui::Color32::WHITE } else { *theme::TEXT_DIM };
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), font, ink);
    job.wrap = egui::text::TextWrapping::truncate_at_width(40.0);
    let galley = ui.painter().layout_job(job);
    let size = egui::vec2((galley.size().x + 12.0).max(28.0), 19.0);
    let (rect, r) = ui.allocate_exact_size(size, Sense::click());
    let fill = colour.unwrap_or(*theme::RAISED);
    let fill = if r.hovered() { fill.lerp_to_gamma(egui::Color32::WHITE, 0.08) } else { fill };
    ui.painter().rect_filled(rect, theme::RADIUS, fill);
    ui.painter().galley(rect.center() - galley.size() / 2.0, galley, ink);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, name));
    r
}

/// Alt+wheel makes the tracks between half and three times their chosen height.
const MIN_ROW_ZOOM: f32 = 0.5;
const MAX_ROW_ZOOM: f32 = 3.0;

/// Alt+wheel's step: up taller, down shorter; Windows may turn Alt+wheel into a sideways scroll, so either way counts.
/// One notch (about 50 points) is a step of about 20 %.
fn alt_wheel_zoom(delta: egui::Vec2) -> f32 {
    let amount = if delta.y != 0.0 { delta.y } else { delta.x };
    (amount / 250.0).exp()
}

#[cfg(test)]
mod alt_wheel_tests {
    #[test]
    fn alt_wheel_up_zooms_in_and_down_zooms_out() {
        assert!(super::alt_wheel_zoom(egui::vec2(0.0, 50.0)) > 1.1);
        assert!(super::alt_wheel_zoom(egui::vec2(0.0, -50.0)) < 0.9);
        assert!(super::alt_wheel_zoom(egui::vec2(50.0, 0.0)) > 1.1);
        assert_eq!(super::alt_wheel_zoom(egui::Vec2::ZERO), 1.0);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_trim_readout_signs_how_far_an_edge_moved() {
        let rate = editor_core::FrameRate::FPS30;
        assert_eq!(super::signed_timecode(rate, Time::ZERO), "00:00:00:00");
        assert_eq!(super::signed_timecode(rate, Time::seconds(1.0)), "+00:00:01:00");
        assert_eq!(super::signed_timecode(rate, Time::seconds(-1.0)), "-00:00:01:00");
    }

    use super::*;

    /// A thousand clips on twelve tracks, drawn the way the app draws them with the view scrolled and zoomed: the
    /// time of a whole frame (layout, painting and egui's tessellation) is printed, and must stay far under what
    /// would make dragging feel slow. The target is 8 ms a frame on the build machine; the bound here is looser
    /// because test machines differ (`cargo test -- --nocapture` shows the numbers).
    /// The big-project measure (2,000 clips on 12 tracks, waveforms ready): `cargo test --release -p
    /// destinova-studio two_thousand -- --ignored --nocapture`. Prints the timeline's time per frame (layout,
    /// painting and egui's tessellation) while scrolling and zooming, and with everything in view.
    #[test]
    #[ignore]
    fn two_thousand_clips_frame_times() {
        let project = crate::store::sized_demo_project(4);
        let count: usize = project.tracks.iter().map(|t| t.clips.len()).sum();
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let frames = FrameServer::new();
        let waveforms = crate::media::waveform::Waveforms::with_decoder(None, std::sync::Arc::new(|_: &std::path::Path| Err(String::new())));
        // A minute of made-up sound for each sound file, as if read.
        for item in editor.project().media.clone() {
            let mut b = crate::media::waveform::WaveformBuilder::new(48_000.0, 1);
            let samples: Vec<f32> = (0..48_000 * 60).map(|i| ((i as f32 * 0.01).sin() * ((i / 9000) % 7) as f32 / 7.0)).collect();
            b.append(&samples);
            waveforms.insert(&editor.media_path(&item), b.finish());
        }
        let mut timeline = Timeline::default();
        let ctx = egui::Context::default();
        theme::apply(&ctx);
        let screen = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 700.0));
        let mut run = |timeline: &mut Timeline, editor: &mut Editor, n: usize, moving: bool| {
            let mut times = vec![];
            for i in 0..n {
                if moving {
                    timeline.view.scroll(37.0);
                    if i % 40 == 39 { timeline.view.zoom_around(if (i / 40) % 4 < 2 { 1.6 } else { 1.0 / 1.6 }, timeline.view.x0 + timeline.view.width / 2.0); }
                }
                let input = egui::RawInput { screen_rect: Some(screen), ..Default::default() };
                let started = std::time::Instant::now();
                let out = ctx.run(input, |ctx| { egui::CentralPanel::default().show(ctx, |ui| timeline.ui(ui, editor, &frames, &waveforms)); });
                let laid = started.elapsed();
                let shapes = out.shapes.len();
                let meshes = ctx.tessellate(out.shapes, out.pixels_per_point);
                times.push(started.elapsed());
                if i == n - 1 {
                    let triangles: usize = meshes.iter().map(|m| match &m.primitive { egui::epaint::Primitive::Mesh(m) => m.indices.len() / 3, _ => 0 }).sum();
                    eprintln!("  last frame: drawing {:.2} ms, tessellating {:.2} ms, {shapes} shapes, {triangles} triangles",
                        laid.as_secs_f64() * 1000.0, (started.elapsed() - laid).as_secs_f64() * 1000.0);
                }
            }
            times
        };
        let times = run(&mut timeline, &mut editor, 400, true);
        eprintln!("{}", profile::summary(&format!("{count} clips, scrolling and zooming"), &times));
        timeline.zoom_to_fit(editor.project().duration());
        let times = run(&mut timeline, &mut editor, 120, false);
        eprintln!("{}", profile::summary(&format!("{count} clips, all in view"), &times));
        timeline.view.zoom = 200.0;
        let times = run(&mut timeline, &mut editor, 120, false);
        eprintln!("{}", profile::summary(&format!("{count} clips, zoomed in"), &times));
    }

    #[test]
    fn a_thousand_clips_draw_within_the_frame_budget() {
        let project = crate::store::sized_demo_project(2);
        assert!(project.tracks.iter().map(|t| t.clips.len()).sum::<usize>() >= 1000);
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let (frames, waveforms) = (FrameServer::new(), crate::media::waveform::Waveforms::new());
        let mut timeline = Timeline::default();
        let ctx = egui::Context::default();
        theme::apply(&ctx);
        let screen = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 520.0));
        let mut times = vec![];
        for n in 0..120 {
            // Scrolls on and zooms in and out, as profile.rs does.
            timeline.view.scroll(37.0);
            if n % 30 == 29 { timeline.view.zoom_around(if (n / 30) % 2 == 0 { 1.6 } else { 1.0 / 1.6 }, timeline.view.x0 + timeline.view.width / 2.0); }
            let input = egui::RawInput { screen_rect: Some(screen), ..Default::default() };
            let started = std::time::Instant::now();
            let out = ctx.run(input, |ctx| {
                egui::CentralPanel::default().show(ctx, |ui| timeline.ui(ui, &mut editor, &frames, &waveforms));
            });
            let _ = ctx.tessellate(out.shapes, out.pixels_per_point);
            times.push(started.elapsed());
        }
        let summary = profile::summary("1000 clips, scrolling and zooming", &times);
        eprintln!("{summary}");
        let median = |t: &[std::time::Duration]| { let mut s = t.to_vec(); s.sort(); s[s.len() / 2] };
        assert!(median(&times[10..]) < std::time::Duration::from_millis(40), "{summary}");

        // The worst case: the whole timeline in view, every clip on screen at once.
        timeline.zoom_to_fit(editor.project().duration());
        let mut times = vec![];
        for _ in 0..60 {
            let input = egui::RawInput { screen_rect: Some(screen), ..Default::default() };
            let started = std::time::Instant::now();
            let out = ctx.run(input, |ctx| {
                egui::CentralPanel::default().show(ctx, |ui| timeline.ui(ui, &mut editor, &frames, &waveforms));
            });
            let _ = ctx.tessellate(out.shapes, out.pixels_per_point);
            times.push(started.elapsed());
        }
        let summary = profile::summary("1000 clips, all in view", &times);
        eprintln!("{summary}");
        // 4–5 ms here (8–9 before narrow clips were drawn plainly); the bound leaves room for slow machines.
        assert!(median(&times[10..]) < std::time::Duration::from_millis(20), "{summary}");
    }

    #[test]
    fn nudging_an_edit_moves_it_by_frames_and_a_cut_moves_both_sides() {
        use editor_core::{MediaItem, MediaKind, PlaceMode};
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(), duration: Time::seconds(30.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        let a = p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        // Shorter than its media, so a rolling edit has material to reveal.
        p.trim_group_end(a, Time::seconds(10.0)).unwrap();
        let b = p.insert(item.id, track, p.clip(a).unwrap().end(), PlaceMode::NearestFree, false).unwrap().id;
        let (a_end, b_end) = (p.clip(a).unwrap().end(), p.clip(b).unwrap().end());
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let frame = editor.project().settings.frame_rate.frame();
        // The cut between them, picked from either side's edge, rolls.
        assert_eq!(trim_edit_at(editor.project(), b, geometry::Part::Start, false), TrimEdit::Cut(a));
        assert_eq!(trim_edit_at(editor.project(), a, geometry::Part::End, false), TrimEdit::Cut(a));
        assert_eq!(trim_edit_at(editor.project(), b, geometry::Part::Start, true), TrimEdit::Start(b));
        assert!(nudge_edit(&mut editor, TrimEdit::Cut(a), 5));
        assert_eq!(editor.project().clip(a).unwrap().end(), a_end + Time(frame.0 * 5));
        assert_eq!(editor.project().clip(b).unwrap().start, a_end + Time(frame.0 * 5));
        assert_eq!(editor.project().clip(b).unwrap().end(), b_end, "the far end stays");
        assert!(nudge_edit(&mut editor, TrimEdit::Cut(a), -1));
        assert_eq!(editor.project().clip(a).unwrap().end(), a_end + Time(frame.0 * 4));
        // One side of a clip moves alone, leaving a gap.
        assert!(nudge_edit(&mut editor, TrimEdit::End(b), -2));
        assert_eq!(editor.project().clip(b).unwrap().end(), b_end - Time(frame.0 * 2));
        assert!(editor.project().problems().is_empty());
        // Each nudge is its own undo step.
        editor.undo();
        assert_eq!(editor.project().clip(b).unwrap().end(), b_end);
    }

    #[test]
    fn every_tool_has_its_own_key() {
        let keys: Vec<String> = Tool::ALL.iter().map(|t| shortcuts::text(t.action())).collect();
        assert_eq!(keys, vec!["V", "C", "B", "N", "Y", "U"]);
    }
    /// Drags from the Effects panel's rows over the timeline in a real egui context (several frames: press on the
    /// row, move, release over the target): an effect, an audio effect and a transition.
    fn drag_from_effects(label: &str, to: impl Fn(&Timeline, &Editor) -> Pos2, editor: &mut Editor, tl: &mut Timeline) {
        use crate::media::waveform::Waveforms;
        let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
        let ctx = egui::Context::default();
        theme::apply(&ctx);
        ctx.enable_accesskit();
        let screen = egui::Rect::from_min_size(Pos2::ZERO, egui::vec2(1600.0, 900.0));
        let search = egui::Id::new("effects-search");
        let mut run = |tl: &mut Timeline, editor: &mut Editor, events: Vec<egui::Event>, query: &str| {
            let input = egui::RawInput { screen_rect: Some(screen), events, ..Default::default() };
            ctx.run(input, |ctx| {
                // The panel beside the timeline, as docked panels are (each in its own region of the window).
                ctx.data_mut(|d| d.insert_temp(search, query.to_string()));
                egui::SidePanel::left("effects").exact_width(300.0).show(ctx, |ui| { super::super::effects::ui(ui, editor); });
                egui::CentralPanel::default().show(ctx, |ui| tl.ui(ui, editor, &frames, &waveforms));
            })
        };
        for _ in 0..3 { run(tl, editor, vec![], label); }
        let mut from = None;
        for _ in 0..3 {
            let out = run(tl, editor, vec![], label);
            if let Some(update) = &out.platform_output.accesskit_update {
                for (_, node) in &update.nodes {
                    if node.label() == Some(label) { if let Some(b) = node.bounds() { from = Some(Pos2::new(((b.x0 + b.x1) / 2.0) as f32, ((b.y0 + b.y1) / 2.0) as f32)); } }
                }
            }
            if from.is_some() { break; }
        }
        let from = from.unwrap_or_else(|| panic!("a row named {label} in the Effects panel"));
        let target = to(tl, editor);
        let button = |pos, pressed| egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed, modifiers: Default::default() };
        run(tl, editor, vec![egui::Event::PointerMoved(from)], label);
        run(tl, editor, vec![button(from, true)], label);
        // Across the panels in steps, a frame each.
        for n in 1..=8 {
            let at = from + (target - from) * (n as f32 / 8.0);
            run(tl, editor, vec![egui::Event::PointerMoved(at)], label);
        }
        run(tl, editor, vec![egui::Event::PointerMoved(target)], label);
        run(tl, editor, vec![button(target, false)], label);
        for _ in 0..3 { run(tl, editor, vec![], label); }
    }

    fn clip_centre(tl: &Timeline, editor: &Editor, id: Id) -> Pos2 {
        let (areas, rows) = (tl.last_areas.expect("drawn"), tl.last_rows.clone());
        tl.clip_rect(editor.project(), &rows, areas, id).expect("on screen").center()
    }

    #[test]
    fn dragging_an_effect_from_the_effects_panel_onto_a_clip_adds_it_and_selects_the_clip() {
        use crate::media::AudioPlayer;
        let mut editor = Editor::new(std::env::temp_dir().join("destinova-drag-effect"), crate::store::demo_project().unwrap(), AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut tl = Timeline::default();
        let clips: Vec<Id> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
        // The second clip, so that it isn't the one already selected.
        let target = clips[1];
        drag_from_effects("Blur", |tl, e| clip_centre(tl, e, target), &mut editor, &mut tl);
        let clip = editor.project().clip(target).unwrap();
        assert!(crate::editor::looks::effects(clip).into_iter().flatten().any(|f| f.kind == "gaussianBlur"), "the Blur effect is on the clip");
        assert_eq!(editor.selection, Some(target), "the clip is selected");
        assert!(tl.wants_controls, "Effect Controls are asked for");
    }

    #[test]
    fn dropping_an_effect_on_a_selected_clip_adds_it_to_every_selected_clip_in_one_undo_step() {
        use crate::media::AudioPlayer;
        let mut editor = Editor::new(std::env::temp_dir().join("destinova-drag-many"), crate::store::demo_project().unwrap(), AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut tl = Timeline::default();
        let clips: Vec<Id> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
        editor.set_selection(Some(clips[1]), vec![clips[2]]);
        let before = editor.undo_names().len();
        drag_from_effects("Blur", |tl, e| clip_centre(tl, e, clips[1]), &mut editor, &mut tl);
        for id in [clips[1], clips[2]] {
            assert!(crate::editor::looks::effects(editor.project().clip(id).unwrap()).into_iter().flatten().any(|f| f.kind == "gaussianBlur"), "clip has the effect");
        }
        assert_eq!(editor.selected_ids().len(), 2, "the selection stays");
        assert_eq!(editor.undo_names().len(), before + 1, "one undo step");
    }

    #[test]
    fn dragging_an_audio_effect_onto_an_audio_clip_adds_it() {
        use crate::media::AudioPlayer;
        let mut editor = Editor::new(std::env::temp_dir().join("destinova-drag-audio"), crate::store::demo_project().unwrap(), AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut tl = Timeline::default();
        let target = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio).flat_map(|t| t.clips.iter().map(|c| c.id)).next().unwrap();
        drag_from_effects("Reverb", |tl, e| clip_centre(tl, e, target), &mut editor, &mut tl);
        assert!(editor.project().clip(target).is_some_and(|c| !c.audio_effects.is_empty()), "the audio effect is on the clip");
        assert_eq!(editor.selection, Some(target));
    }

    #[test]
    fn dragging_a_transition_onto_a_cut_adds_it() {
        use crate::media::AudioPlayer;
        let mut editor = Editor::new(std::env::temp_dir().join("destinova-drag-transition"), crate::store::demo_project().unwrap(), AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut tl = Timeline::default();
        let later = editor.project().tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).find(|&id| editor.project().can_have_transition(id)).expect("a cut");
        drag_from_effects("Cross dissolve", |tl, e| {
            let rect = {
                let (areas, rows) = (tl.last_areas.expect("drawn"), tl.last_rows.clone());
                tl.clip_rect(e.project(), &rows, areas, later).unwrap()
            };
            Pos2::new(rect.min.x + 4.0, rect.center().y)
        }, &mut editor, &mut tl);
        assert!(editor.project().clip(later).unwrap().transition_in.is_some(), "the transition is on the cut");
        assert_eq!(editor.selection, Some(later));
    }

    /// The owner's crash: Delete track in a track's menu. The menu removes the track in the middle of the frame, and
    /// the rows made before it must not be used again. Drives the real menu: a right click on the Captions track's
    /// header, then a click on "Delete track"; then undo and redo.
    #[test]
    fn deleting_a_track_from_its_menu_does_not_crash() {
        use crate::analysis::captions::{add_captions, caption_tracks, CaptionStyle, TimedCaption};
        use crate::media::{waveform::Waveforms, AudioPlayer};
        let s = Time::seconds;
        let mut project = crate::store::demo_project().unwrap();
        let lines = vec![TimedCaption::new("Hello there", editor_core::TimeRange::new(s(0.5), s(1.0)))];
        add_captions(&mut project, &lines, &crate::analysis::captions::CaptionStyle::default()).unwrap();
        let _ = CaptionStyle::default();
        let mut editor = Editor::new(std::env::temp_dir().join("destinova-delete-track"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let caption = *caption_tracks(editor.project()).first().expect("a captions track");
        let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
        let mut tl = Timeline::default();
        let ctx = egui::Context::default();
        theme::apply(&ctx);
        ctx.enable_accesskit();
        let screen = egui::Rect::from_min_size(Pos2::ZERO, egui::vec2(1600.0, 900.0));
        let mut run = |tl: &mut Timeline, editor: &mut Editor, events: Vec<egui::Event>| {
            let input = egui::RawInput { screen_rect: Some(screen), events, ..Default::default() };
            ctx.run(input, |ctx| { egui::CentralPanel::default().show(ctx, |ui| tl.ui(ui, editor, &frames, &waveforms)); })
        };
        for _ in 0..3 { run(&mut tl, &mut editor, vec![]); }
        // The header of the Captions track.
        let (areas, rows) = (tl.last_areas.expect("drawn"), tl.last_rows.clone());
        let row = rows.iter().find(|r| editor.project().tracks[r.track].id == caption).expect("a row for it");
        let at = Pos2::new(areas.headers.center().x, areas.tracks.min.y + row.top - tl.scroll_y + row.height / 2.0);
        let button = |pressed| egui::Event::PointerButton { pos: at, button: egui::PointerButton::Secondary, pressed, modifiers: Default::default() };
        run(&mut tl, &mut editor, vec![egui::Event::PointerMoved(at)]);
        run(&mut tl, &mut editor, vec![button(true)]);
        run(&mut tl, &mut editor, vec![button(false)]);
        let mut menu_at = None;
        for _ in 0..4 {
            let out = run(&mut tl, &mut editor, vec![]);
            if let Some(update) = &out.platform_output.accesskit_update {
                for (_, node) in &update.nodes {
                    if node.label() == Some("Delete track") { if let Some(b) = node.bounds() { menu_at = Some(Pos2::new(((b.x0 + b.x1) / 2.0) as f32, ((b.y0 + b.y1) / 2.0) as f32)); } }
                }
            }
            if menu_at.is_some() { break; }
        }
        let menu_at = menu_at.expect("the track menu shows Delete track");
        let click = |pressed| egui::Event::PointerButton { pos: menu_at, button: egui::PointerButton::Primary, pressed, modifiers: Default::default() };
        run(&mut tl, &mut editor, vec![egui::Event::PointerMoved(menu_at)]);
        run(&mut tl, &mut editor, vec![click(true)]);
        run(&mut tl, &mut editor, vec![click(false)]);
        for _ in 0..4 { run(&mut tl, &mut editor, vec![]); }
        assert!(editor.project().track(caption).is_none(), "the menu deleted the track");
        editor.undo();
        for _ in 0..3 { run(&mut tl, &mut editor, vec![]); }
        assert!(editor.project().track(caption).is_some(), "undo brings it back");
        editor.redo();
        for _ in 0..3 { run(&mut tl, &mut editor, vec![]); }
        assert!(editor.project().problems().is_empty());
    }
}

/// What was dropped on `response`, when the pointer was released over it and the payload is of type `T`. egui's own
/// `dnd_release_payload` takes whatever payload there is and drops it when the type isn't the asked one, so the first
/// check in a row of them would eat the others' drops.
fn release_payload<T: std::any::Any + Send + Sync>(response: &egui::Response) -> Option<std::sync::Arc<T>> {
    let ctx = &response.ctx;
    if response.contains_pointer() && ctx.input(|i| i.pointer.any_released()) && egui::DragAndDrop::has_payload_of_type::<T>(ctx) {
        egui::DragAndDrop::take_payload::<T>(ctx)
    } else { None }
}

/// A timecode with its sign: "+00:00:00:05", "-00:00:01:00", or "00:00:00:00" when nothing moved.
fn signed_timecode(rate: editor_core::FrameRate, delta: Time) -> String { readouts::signed(rate, delta) }

/// The edit a click on a clip's edge picks in trim mode.
fn trim_edit_at(p: &Project, id: Id, part: geometry::Part, alone: bool) -> TrimEdit {
    let Some(clip) = p.clip(id) else { return TrimEdit::End(id) };
    let track = p.locate(id).map(|(t, _)| &p.tracks[t]);
    let touching = |at: Time, before: bool| track.and_then(|t| t.clips.iter().find(|c| if before { c.end() == at } else { c.start == at })).map(|c| c.id);
    match part {
        geometry::Part::Start => match (alone, touching(clip.start, true)) { (false, Some(left)) => TrimEdit::Cut(left), _ => TrimEdit::Start(id) },
        _ => match (alone, touching(clip.end(), false)) { (false, Some(_)) => TrimEdit::Cut(id), _ => TrimEdit::End(id) },
    }
}

/// Where an edit is on the timeline now (None when its clip has gone).
pub fn trim_edge(p: &Project, edit: TrimEdit) -> Option<Time> {
    match edit {
        TrimEdit::Start(id) => p.clip(id).map(|c| c.start),
        TrimEdit::End(id) | TrimEdit::Cut(id) => p.clip(id).map(|c| c.end()),
    }
}

/// Moves an edit by `frames` (negative: earlier) as one undo step; the playhead goes to it. False when it can't
/// move (the reason is shown).
pub fn nudge_edit(editor: &mut Editor, edit: TrimEdit, frames: i64) -> bool {
    let rate = editor.project().settings.frame_rate;
    let Some(edge) = trim_edge(editor.project(), edit) else { return false };
    let to = (edge + Time(rate.frame().0 * frames)).max(Time::ZERO);
    let done = match edit {
        TrimEdit::Start(id) => editor.edit("Nudge edit", |p| p.trim_group_start(id, to).map(|_| ())),
        TrimEdit::End(id) => editor.edit("Nudge edit", |p| p.trim_group_end(id, to).map(|_| ())),
        TrimEdit::Cut(left) => editor.edit("Nudge edit", |p| p.roll(left, to).map(|_| ())),
    };
    if done { if let Some(now) = trim_edge(editor.project(), edit) { editor.pause(); editor.seek(now); } }
    done
}
