//! The timeline: a ruler, track headers, and the clips drawn straight onto the screen (only what is visible, so
//! hundreds of clips stay smooth). Click selects, dragging a clip moves it, dragging near an edge trims, dragging
//! on the ruler scrubs. The wheel scrolls, Ctrl+wheel zooms around the mouse, Shift+wheel scrolls the tracks.

mod draw;
pub mod geometry;
mod thumbs;

use super::media_bin::MediaDrag;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::FrameServer;
use editor_core::{Id, MarkerColor, PlaceMode, Project, Time, TrackKind};
use egui::{Pos2, Rect, Sense};
use geometry::{Part, Row, View};

/// What a press on the timeline started.
#[derive(Clone, Debug)]
enum Drag {
    Scrub,
    Move { clip: Id, grab: Time, length: Time, kind: TrackKind, home: Id, points: Vec<Time> },
    Trim { clip: Id, part: Part, ripple: bool, points: Vec<Time> },
    /// One of the selected clip's fade handles: the fade out when `out`, else the fade in.
    Fade { clip: Id, out: bool },
    /// Pressed where nothing can be dragged.
    Nothing,
}

/// What a right-click opened a menu for.
#[derive(Clone, Copy, Debug)]
enum MenuFor { Clip(Id), Marker(Id), Track(Id), Empty }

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
    /// The time a drag snapped to, shown as a line.
    snap_line: Option<Time>,
    menu: Option<MenuFor>,
    marker_name: String,
    thumbs: thumbs::Thumbs,
    files: widgets::FileCheck,
    last_view: (f64, f64, f32),
    last_playhead: Time,
    /// The zoom is fitted to the project the first time it's shown.
    fitted: bool,
    /// The zoom that shows the whole project: 100%.
    fit_zoom: f64,
}

impl Default for Timeline {
    fn default() -> Self {
        Timeline {
            view: View::default(), scroll_y: 0.0, drag: None, snap_line: None, menu: None, marker_name: String::new(),
            thumbs: Default::default(), files: Default::default(), last_view: (0.0, 0.0, 0.0), last_playhead: Time::ZERO, fitted: false, fit_zoom: 60.0,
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
    pub fn zoom_around_playhead(&mut self, factor: f32, playhead: Time) {
        let x = self.view.x(playhead).clamp(self.view.x0, self.view.x0 + self.view.width);
        self.view.zoom_around(factor as f64, x);
    }

    /// How far in the timeline is zoomed, 100 showing the whole project.
    pub fn zoom_percent(&self) -> f64 { self.view.zoom / self.fit_zoom.max(1e-9) * 100.0 }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, frames: &FrameServer) {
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
        let (rows, total) = geometry::rows(editor.project());
        let max_scroll = (total + 24.0 - areas.tracks.height()).max(0.0);

        self.wheel(ui, &response, max_scroll);
        self.scroll_y = self.scroll_y.clamp(0.0, max_scroll);
        // While playing, and after a jump from the keyboard or the transport, the playhead is kept in sight.
        let jumped = editor.playhead() != self.last_playhead && self.drag.is_none();
        if (editor.is_playing() || jumped) && self.drag.is_none() { self.view.follow(editor.playhead()); }
        self.last_playhead = editor.playhead();

        self.pointer(ui, &response, editor, &rows, areas);
        self.drop_target(ui, &response, editor, &rows, areas);
        if response.secondary_clicked() {
            let pos = response.interact_pointer_pos().unwrap_or_default();
            self.menu = Some(match self.hit(editor.project(), &rows, areas, pos) {
                Hit::Clip { id, .. } => { editor.selection = Some(id); MenuFor::Clip(id) }
                Hit::Ruler { marker: Some(id) } => {
                    self.marker_name = editor.project().markers.iter().find(|m| m.id == id).map(|m| m.name.clone()).unwrap_or_default();
                    MenuFor::Marker(id)
                }
                Hit::Header { track } | Hit::Lane { track } => MenuFor::Track(track),
                _ => MenuFor::Empty,
            });
        }
        response.context_menu(|ui| self.menu_ui(ui, editor));

        self.thumbs.begin_frame();
        let painter = ui.painter_at(whole);
        draw::paint(&painter, ui.ctx(), &draw::Scene {
            editor, view: self.view, scroll_y: self.scroll_y, rows: &rows, areas,
            snap_line: self.snap_line, frames,
        }, &mut self.thumbs, &mut self.files);
        self.headers(ui, editor, &rows, areas);
        let now = (self.view.left, self.view.zoom, self.scroll_y);
        self.thumbs.end_frame(ui.ctx(), now != self.last_view);
        self.last_view = now;
    }

    fn wheel(&mut self, ui: &egui::Ui, response: &egui::Response, max_scroll: f32) {
        if !response.contains_pointer() { return; }
        let (delta, zoom, shift, pointer) = ui.input(|i| (i.smooth_scroll_delta, i.zoom_delta(), i.modifiers.shift, i.pointer.hover_pos()));
        if zoom != 1.0 {
            let x = pointer.map_or(self.view.x0, |p| p.x.max(self.view.x0));
            self.view.zoom_around(zoom as f64, x);
            return;
        }
        if delta == egui::Vec2::ZERO { return; }
        if shift {
            // Windows turns Shift+wheel into sideways scrolling; here it moves through the tracks.
            self.scroll_y = (self.scroll_y - delta.x - delta.y).clamp(0.0, max_scroll);
        } else {
            self.view.scroll(-(delta.y + delta.x));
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

    /// Presses, clicks and drags with the main button.
    fn pointer(&mut self, ui: &egui::Ui, response: &egui::Response, editor: &mut Editor, rows: &[Row], areas: Areas) {
        let rate = editor.project().settings.frame_rate;
        if response.clicked() {
            let pos = response.interact_pointer_pos().unwrap_or_default();
            match self.hit(editor.project(), rows, areas, pos) {
                Hit::Ruler { marker: Some(id) } => {
                    if let Some(t) = editor.project().markers.iter().find(|m| m.id == id).map(|m| m.time) { editor.seek(t); }
                }
                Hit::Ruler { marker: None } => editor.seek(rate.snap(self.view.time(pos.x)).max(Time::ZERO)),
                Hit::Clip { id, .. } => editor.selection = Some(id),
                Hit::Lane { .. } | Hit::Nothing => editor.selection = None,
                Hit::Header { .. } => {}
            }
        }
        if response.drag_started() {
            let origin = ui.input(|i| i.pointer.press_origin()).or(response.interact_pointer_pos()).unwrap_or_default();
            let alt = ui.input(|i| i.modifiers.alt);
            self.drag = Some(self.start_drag(editor, rows, areas, origin, alt));
        }
        // A move or trim given up meanwhile (Escape, or Undo) stays given up until the button is let go.
        if matches!(self.drag, Some(Drag::Move { .. }) | Some(Drag::Trim { .. }) | Some(Drag::Fade { .. })) && !editor.is_dragging() {
            self.drag = Some(Drag::Nothing);
            self.snap_line = None;
        }
        if let (Some(drag), true) = (self.drag.clone(), response.dragged()) {
            if let Some(pos) = response.interact_pointer_pos() {
                self.edge_scroll(ui, pos, areas);
                self.continue_drag(&drag, editor, rows, areas, pos);
            }
        }
        if response.drag_stopped() {
            match self.drag.take() {
                Some(Drag::Move { .. }) => editor.end_drag("Move"),
                Some(Drag::Trim { ripple, .. }) => editor.end_drag(if ripple { "Ripple trim" } else { "Trim" }),
                Some(Drag::Fade { .. }) => editor.end_drag("Fade"),
                _ => {}
            }
            self.snap_line = None;
        }
    }

    fn start_drag(&mut self, editor: &mut Editor, rows: &[Row], areas: Areas, origin: Pos2, alt: bool) -> Drag {
        let project = editor.project();
        let mut extra: Vec<Time> = project.markers.iter().map(|m| m.time).collect();
        extra.push(editor.playhead());
        if let Some((clip, out)) = self.fade_handle_at(project, editor.selection, rows, areas, origin) {
            editor.begin_drag();
            return Drag::Fade { clip, out };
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
                let points = project.snap_points(Some(id), &extra);
                editor.selection = Some(id);
                if track.locked {
                    editor.show_message("The track is locked: unlock it to change its clips.");
                    return Drag::Nothing;
                }
                editor.begin_drag();
                match part {
                    Part::Body => Drag::Move {
                        clip: id, grab: self.view.time(origin.x) - clip.start, length: clip.duration, kind: track.kind,
                        home: track.id, points,
                    },
                    _ => Drag::Trim { clip: id, part, ripple: alt && part == Part::End, points },
                }
            }
            _ => Drag::Nothing,
        }
    }

    fn continue_drag(&mut self, drag: &Drag, editor: &mut Editor, rows: &[Row], areas: Areas, pos: Pos2) {
        let rate = editor.project().settings.frame_rate;
        let tolerance = self.view.span(geometry::SNAP_PIXELS);
        let at = self.view.time(pos.x);
        match drag {
            Drag::Scrub => editor.seek(rate.snap(at).max(Time::ZERO)),
            Drag::Move { clip, grab, length, kind, home, points } => {
                let wanted = (at - *grab).max(Time::ZERO);
                let (start, snapped) = geometry::snap_move(wanted, *length, points, tolerance);
                self.snap_line = snapped;
                let project = editor.project();
                let target = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y)
                    .map(|r| &project.tracks[r.track])
                    .filter(|t| t.kind == *kind && !t.locked)
                    .map(|t| t.id)
                    .unwrap_or(*home);
                let (clip, start) = (*clip, start.max(Time::ZERO));
                if editor.drag_update(|p| p.move_clip(clip, target, start, PlaceMode::NearestFree)).is_err() && target != *home {
                    let _ = editor.drag_update(|p| p.move_clip(clip, *home, start, PlaceMode::NearestFree));
                }
            }
            Drag::Trim { clip, part, ripple, points } => {
                let snapped = editor_core::Project::snap(at, points, tolerance);
                self.snap_line = snapped;
                let t = snapped.unwrap_or(at).max(Time::ZERO);
                let (clip, ripple) = (*clip, *ripple);
                let _ = if *part == Part::Start {
                    editor.drag_update(|p| p.trim_start(clip, t).map(|_| ()))
                } else {
                    editor.drag_update(|p| p.trim_end(clip, t, ripple).map(|_| ()))
                };
            }
            Drag::Fade { clip, out } => {
                let Some(c) = editor.project().clip(*clip).cloned() else { return };
                let t = rate.snap(at);
                let (id, out) = (*clip, *out);
                let fade = if out { c.end() - t } else { t - c.start };
                let fade = Time(fade.0.clamp(0, c.duration.0));
                let _ = editor.drag_update(|p| p.adjust(id, |c| if out { c.fade_out = fade } else { c.fade_in = fade }));
            }
            Drag::Nothing => {}
        }
    }

    /// The selected clip's fade handle under the pointer, if any: (the clip, whether it is the fade out).
    fn fade_handle_at(&self, project: &Project, selected: Option<Id>, rows: &[Row], areas: Areas, pos: Pos2) -> Option<(Id, bool)> {
        let id = selected?;
        let (t, _) = project.locate(id)?;
        if project.tracks[t].locked { return None; }
        let clip = project.clip(id)?;
        let row = rows.iter().find(|r| r.track == t)?;
        let top = areas.tracks.min.y + row.top - self.scroll_y;
        let rect = Rect::from_min_max(egui::pos2(self.view.x(clip.start), top + 3.0), egui::pos2(self.view.x(clip.end()), top + row.height - 3.0));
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

    /// Media dragged from the bin and let go over a track.
    fn drop_target(&mut self, ui: &egui::Ui, response: &egui::Response, editor: &mut Editor, rows: &[Row], areas: Areas) {
        let Some(pos) = ui.input(|i| i.pointer.hover_pos()) else { return };
        if response.dnd_hover_payload::<MediaDrag>().is_some() && areas.lanes.contains(pos) {
            let x = pos.x;
            ui.painter().with_clip_rect(areas.lanes).line_segment(
                [egui::pos2(x, areas.lanes.min.y), egui::pos2(x, areas.lanes.max.y)], egui::Stroke::new(2.0_f32, theme::ACCENT));
            ui.ctx().set_cursor_icon(egui::CursorIcon::Copy);
        }
        if let Some(payload) = response.dnd_release_payload::<MediaDrag>() {
            if !areas.lanes.contains(pos) { return; }
            let rate = editor.project().settings.frame_rate;
            let track = geometry::row_at(rows, pos.y - areas.tracks.min.y + self.scroll_y).map(|r| editor.project().tracks[r.track].id);
            let time = rate.snap(self.view.time(pos.x)).max(Time::ZERO);
            editor.place_media(payload.0, track, Some(time));
        }
    }

    fn menu_ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        ui.set_min_width(190.0);
        let Some(menu) = self.menu else { ui.close(); return };
        match menu {
            MenuFor::Clip(id) => {
                let Some(clip) = editor.project().clip(id).cloned() else { ui.close(); return };
                if ui.button(format!("{}  Split at the playhead", icons::SCISSORS)).clicked() { editor.selection = Some(id); editor.split_at_playhead(); ui.close(); }
                if ui.button(format!("{}  Duplicate", icons::COPY)).clicked() { editor.selection = Some(id); editor.duplicate_selection(); ui.close(); }
                let detach = if clip.link_id.is_some() { Some(format!("{}  Unlink", icons::UNLINK)) } else if editor.project().plays_own_sound(&clip)
                    && editor.project().locate(id).is_some_and(|(t, _)| editor.project().tracks[t].kind == TrackKind::Video) { Some(format!("{}  Detach audio", icons::WAVEFORM)) } else { None };
                if let Some(label) = detach {
                    if ui.button(label).clicked() { editor.selection = Some(id); editor.detach_or_unlink_selection(); ui.close(); }
                }
                ui.separator();
                if ui.button(format!("{}  Delete", icons::TRASH)).clicked() { editor.selection = Some(id); editor.delete_selection(false); ui.close(); }
                if ui.button(format!("{}  Ripple delete", icons::RIPPLE)).clicked() { editor.selection = Some(id); editor.delete_selection(true); ui.close(); }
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
                        let b = ui.add(egui::Button::new("").fill(fill).min_size(egui::vec2(24.0, 24.0))
                            .stroke(if colour == marker.color { egui::Stroke::new(2.0_f32, egui::Color32::WHITE) } else { egui::Stroke::NONE }));
                        b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, colour == marker.color, label));
                        if b.on_hover_text(label).clicked() { editor.update_marker("Marker colour", id, |m| m.color = colour); }
                    }
                });
                ui.separator();
                if ui.button(format!("{}  Delete marker", icons::TRASH)).clicked() { editor.remove_marker(id); ui.close(); }
            }
            MenuFor::Track(id) => {
                let Some(track) = editor.project().track(id).cloned() else { ui.close(); return };
                ui.label(egui::RichText::new(&track.name).strong());
                if ui.button(format!("{}  Move up", icons::ARROW_UP)).clicked() { editor.move_track(id, if track.kind == TrackKind::Video { 1 } else { -1 }); ui.close(); }
                if ui.button(format!("{}  Move down", icons::ARROW_DOWN)).clicked() { editor.move_track(id, if track.kind == TrackKind::Video { -1 } else { 1 }); ui.close(); }
                ui.separator();
                if ui.button(format!("{}  Delete track", icons::TRASH)).clicked() { editor.remove_track(id); ui.close(); }
            }
            MenuFor::Empty => {
                if ui.button(format!("{}  Add marker at the playhead", icons::BOOKMARK_PLUS)).clicked() { editor.add_marker(); ui.close(); }
                if ui.button(format!("{}  Add video track", icons::FILM)).clicked() { editor.add_track(TrackKind::Video); ui.close(); }
                if ui.button(format!("{}  Add audio track", icons::WAVEFORM)).clicked() { editor.add_track(TrackKind::Audio); ui.close(); }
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
            let track = editor.project().tracks[row.track].clone();
            let audio = draw::audio_index(editor.project(), row.track);
            let mut child = ui.new_child(egui::UiBuilder::new().max_rect(rect.shrink2(egui::vec2(10.0, 4.0))).layout(egui::Layout::left_to_right(egui::Align::Center)));
            child.set_clip_rect(clip);
            let icon = if track.kind == TrackKind::Video { icons::FILM } else { icons::WAVEFORM };
            child.label(egui::RichText::new(icon).size(17.0).color(theme::TEXT_DIM));
            badge(&mut child, &track.name, draw::badge_colour(track.kind, audio));
            child.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.spacing_mut().item_spacing.x = 4.0;
                let size = 26.0;
                let (icon, label) = if track.locked { (icons::LOCK, format!("Unlock {}", track.name)) } else { (icons::UNLOCK, format!("Lock {}", track.name)) };
                if widgets::toggle(ui, icon, &label, track.locked, size).clicked() {
                    editor.change_track(track.id, |t| t.locked = !t.locked);
                }
                if track.kind == TrackKind::Video {
                    let (icon, label) = if track.hidden { (icons::EYE_OFF, format!("Show {}", track.name)) } else { (icons::EYE, format!("Hide {}", track.name)) };
                    if widgets::toggle(ui, icon, &label, track.hidden, size).clicked() { editor.change_track(track.id, |t| t.hidden = !t.hidden); }
                } else {
                    let (icon, label) = if track.muted { (icons::MUTED, format!("Unmute {}", track.name)) } else { (icons::VOLUME, format!("Mute {}", track.name)) };
                    if widgets::toggle(ui, icon, &label, track.muted, size).clicked() { editor.change_track(track.id, |t| t.muted = !t.muted); }
                }
            });
        }
    }
}

/// A track's name on a small coloured badge, in monospace ("V1", "A2").
fn badge(ui: &mut egui::Ui, name: &str, colour: egui::Color32) {
    let font = egui::FontId::monospace(12.0);
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), font, egui::Color32::WHITE);
    job.wrap = egui::text::TextWrapping::truncate_at_width(44.0);
    let galley = ui.painter().layout_job(job);
    let size = egui::vec2(galley.size().x + 12.0, 22.0);
    let (rect, r) = ui.allocate_exact_size(size, Sense::hover());
    ui.painter().rect_filled(rect, 4, colour);
    ui.painter().galley(rect.center() - galley.size() / 2.0, galley, egui::Color32::WHITE);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Label, true, name));
}
