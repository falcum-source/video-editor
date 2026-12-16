//! The Source monitor, as Premiere's: a media file opened from the Project panel (double-click) plays beside the
//! Program monitor with its own transport, timecode and in/out marks (I / O while it has the keyboard, kept in the
//! project as `source_marks`). Insert (,) and Overwrite (.) put the marked part on the timeline at the playhead (or
//! the timeline's marks: a three-point edit, `Project::source_edit`) on the patched tracks. Its picture, or the
//! video-only and audio-only handles under it, can be dragged onto a track.
//!
//! Also the track patching and targeting the track headers show: which video and audio track the source goes to,
//! and which tracks Lift (;) and Extract (') take the timeline's marked part from. Each edit is one undo step.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::{AudioPlayer, Frame, FrameServer, SoundClip};
use editor_core::{EditError, Id, MediaKind, Project, SourceEditMode, Time, TrackKind};
use egui::{Color32, Rect, RichText, Sense, TextureHandle, TextureOptions};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

/// What is dragged from the Source monitor: the marked part of a file, its picture, its sound or both.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SourceDrag {
    pub media: Id,
    pub video: bool,
    pub audio: bool,
}

// MARK: Patching and targeting

/// Where the source goes (one video and one audio track: the patch) and which tracks Lift and Extract take from
/// (targeting: every track unless turned off). Kept by the screen, not in the project; tracks that went away are
/// forgotten.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Targets {
    /// The chosen tracks; None, or a track no longer there, means the lowest unlocked track of its kind.
    video: Option<Id>,
    audio: Option<Id>,
    /// Patching turned off for a kind: the source's picture (or sound) isn't placed.
    video_off: bool,
    audio_off: bool,
    /// Tracks turned off for Lift and Extract.
    untargeted: Vec<Id>,
}

impl Targets {
    fn default_track(p: &Project, kind: TrackKind) -> Option<Id> {
        p.tracks.iter().find(|t| t.kind == kind && !t.locked).or_else(|| p.tracks.iter().find(|t| t.kind == kind)).map(|t| t.id)
    }

    /// The track the source's picture (`Video`) or sound goes to; None when patching is off for it.
    pub fn patched(&self, p: &Project, kind: TrackKind) -> Option<Id> {
        let (chosen, off) = if kind == TrackKind::Video { (self.video, self.video_off) } else { (self.audio, self.audio_off) };
        if off { return None; }
        chosen.filter(|id| p.track(*id).is_some_and(|t| t.kind == kind)).or_else(|| Self::default_track(p, kind))
    }

    /// A click on a track's patch button: it becomes the source's track of its kind, or (already it) turns patching
    /// off for that kind; a click on it again turns it back on.
    pub fn toggle_patch(&mut self, p: &Project, track: Id) {
        let Some(kind) = p.track(track).map(|t| t.kind) else { return };
        let now = self.patched(p, kind);
        let (chosen, off) = if kind == TrackKind::Video { (&mut self.video, &mut self.video_off) } else { (&mut self.audio, &mut self.audio_off) };
        if *off { *off = false; *chosen = Some(track); } else if now == Some(track) { *off = true; } else { *chosen = Some(track); }
    }

    pub fn is_targeted(&self, track: Id) -> bool { !self.untargeted.contains(&track) }

    pub fn toggle_target(&mut self, track: Id) {
        if let Some(i) = self.untargeted.iter().position(|t| *t == track) { self.untargeted.remove(i); } else { self.untargeted.push(track); }
    }

    /// The targeted tracks, for Lift and Extract.
    pub fn targeted(&self, p: &Project) -> Vec<Id> {
        p.tracks.iter().filter(|t| self.is_targeted(t.id)).map(|t| t.id).collect()
    }

    /// Where Paste puts clips, as Premiere: the copied video starts on the lowest targeted unlocked video track, the
    /// copied sound on the top targeted unlocked sound track. A kind with no such track: None, so those clips go back
    /// on the tracks they were copied from.
    pub fn paste_tracks(&self, p: &Project) -> (Option<Id>, Option<Id>) {
        // Video tracks are listed lowest first, sound tracks top first: the first of each kind is the one wanted.
        let first = |kind: TrackKind| p.tracks.iter().find(|t| t.kind == kind && !t.locked && self.is_targeted(t.id)).map(|t| t.id);
        (first(TrackKind::Video), first(TrackKind::Audio))
    }

    /// The tracks Match frame and the Up / Down edit jumps look at: the targeted ones, or every track when none is.
    pub fn looked_at<'a>(&self, p: &'a Project) -> Vec<&'a editor_core::Track> {
        let targeted: Vec<&editor_core::Track> = p.tracks.iter().filter(|t| self.is_targeted(t.id)).collect();
        if targeted.is_empty() { p.tracks.iter().collect() } else { targeted }
    }

    /// The next cut after `time`, or the last one before it, on the targeted tracks (the start counts as one).
    pub fn edit_point(&self, p: &Project, direction: editor_core::EditDirection, time: Time) -> Option<Time> {
        let mut points: Vec<Time> = std::iter::once(Time::ZERO)
            .chain(self.looked_at(p).into_iter().flat_map(|t| t.clips.iter().flat_map(|c| [c.start, c.end()]))).collect();
        points.sort();
        points.dedup();
        match direction {
            editor_core::EditDirection::Next => points.into_iter().find(|&x| x > time),
            editor_core::EditDirection::Previous => points.into_iter().rev().find(|&x| x < time),
        }
    }
}

// MARK: Edits

/// Insert or Overwrite from a media file onto the patched tracks (at the timeline's marks, else the playhead). Gives
/// the clips placed, picture first.
/// With `fit_to_fill`, the marked part fills the timeline's in to out exactly, its speed changed (`NoMarks` without
/// both timeline marks).
pub fn source_edit(p: &mut Project, media: Id, mode: SourceEditMode, playhead: Time, targets: &Targets, fit_to_fill: bool) -> Result<Vec<editor_core::Clip>, EditError> {
    let video = targets.patched(p, TrackKind::Video);
    let audio = targets.patched(p, TrackKind::Audio);
    p.source_edit(media, mode, playhead, video, audio, fit_to_fill)
}

/// A drag from the Source monitor let go at `time` on `track`: the marked part goes exactly there (the timeline's
/// marks don't move it), its picture on the video track dropped on (or the patched one), its sound on the audio track
/// dropped on (or the patched one). Overwrite, or Insert with Ctrl held.
pub fn source_drop(p: &mut Project, drag: SourceDrag, track: Option<Id>, time: Time, mode: SourceEditMode, targets: &Targets) -> Result<Vec<editor_core::Clip>, EditError> {
    let on = track.and_then(|id| p.track(id)).map(|t| (t.id, t.kind));
    let pick = |kind: TrackKind, wanted: bool| -> Option<Id> {
        if !wanted { return None; }
        match on { Some((id, k)) if k == kind => Some(id), _ => targets.patched(p, kind).or_else(|| Targets::default_track(p, kind)) }
    };
    let (video, audio) = (pick(TrackKind::Video, drag.video), pick(TrackKind::Audio, drag.audio));
    let (i, o) = (p.in_point, p.out_point);
    p.in_point = None;
    p.out_point = None;
    let placed = p.source_edit(drag.media, mode, time, video, audio, false);
    p.in_point = i;
    p.out_point = o;
    placed
}

// MARK: The monitor

/// A drawn frame: its width, height and RGBA bytes (None: it couldn't be drawn).
type DrawnFrame = Option<(u32, u32, Vec<u8>)>;

/// What the Source monitor asked of the sequence drawer, and the answer coming.
#[derive(Default)]
struct SequencePicture {
    /// Which sequence, at which time and width, for which version of the project.
    asked: Option<(Id, Time, u32, (usize, usize))>,
    coming: Option<crossbeam_channel::Receiver<DrawnFrame>>,
    has_picture: bool,
}

#[derive(Default)]
pub struct SourceMonitor {
    media: Option<Id>,
    /// Where it is, in the file's own time.
    time: Time,
    /// Playing since then, from that time.
    playing: Option<(Instant, Time)>,
    texture: Option<TextureHandle>,
    shown: Option<Arc<Frame>>,
    /// The monitor's view, as the Program monitor's (monitor_view.rs): zoom (None: fit), pan, overlays.
    zoom: Option<f32>,
    pan: egui::Vec2,
    safe_margins: bool,
    guides: bool,
    /// Rulers along the picture's top and left, in the file's pixels (monitor_guides.rs).
    rulers: bool,
    /// The clock being typed into (a timecode or a frame number to go to).
    typing: Option<String>,
    /// A sequence's picture, drawn by the export's renderer on a thread of its own (latest asked only).
    sequence: SequencePicture,
    /// The keyboard's I, O, Space and arrows go to the Source monitor (it was clicked last).
    pub focused: bool,
    /// Insert / Overwrite (with fit to fill: true) chosen by its buttons, for the editor screen to carry out.
    pub asks: Vec<(SourceEditMode, bool)>,
    /// Its own sound player (made on first play), and the file it plays: the program's player stays the timeline's.
    sound: Option<AudioPlayer>,
    sound_file: Option<PathBuf>,
    /// A multicam source: the angle that Insert and Overwrite put on the timeline (clicked, or keys 1–9), and the
    /// grid's pictures.
    pub angle: usize,
    angles: super::multicam::MulticamViewer,
}

impl SourceMonitor {
    pub fn media(&self) -> Option<Id> { self.media }
    /// Where the monitor is, in the file's own time.
    pub fn time(&self) -> Time { self.time }
    pub fn is_open(&self) -> bool { self.media.is_some() }

    /// Opens a media file (from the Project panel), at its in mark.
    pub fn open(&mut self, editor: &Editor, media: Id) {
        let p = editor.project();
        if p.media_item(media).is_none() { return; }
        self.media = Some(media);
        self.time = p.source_marks_of(media).and_then(|m| m.in_point).unwrap_or(Time::ZERO);
        self.playing = None;
        self.shown = None;
        self.sequence = SequencePicture::default();
        self.focused = true;
        self.angle = 0;
    }

    /// Match frame: the file open with its playhead on the frame given (the clip's media time under the timeline's
    /// playhead), keeping its marks.
    pub fn open_at(&mut self, editor: &Editor, media: Id, at: Time) {
        self.open(editor, media);
        self.seek(editor.project(), at);
    }

    /// Whether the open source is a multicam sequence (shown as a grid of angles).
    pub fn is_multicam(&self, p: &Project) -> bool {
        self.media.is_some_and(|m| p.nested_sequence(m).is_some_and(|s| s.multicam.is_some()))
    }

    /// The keys 1–9 pick the angle Insert and Overwrite use, while the multicam source has the keyboard.
    pub fn angle_keys(&mut self, ctx: &egui::Context, p: &Project) -> bool {
        if !self.focused || !self.is_multicam(p) || ctx.wants_keyboard_input() { return false; }
        let count = self.media.and_then(|m| p.nested_sequence(m)).and_then(|s| s.multicam.as_ref()).map_or(0, |m| m.angles.len());
        use egui::Key::*;
        for (i, key) in [Num1, Num2, Num3, Num4, Num5, Num6, Num7, Num8, Num9].into_iter().enumerate() {
            if i < count && ctx.input_mut(|input| input.consume_key(egui::Modifiers::NONE, key)) { self.angle = i; return true; }
        }
        false
    }

    /// A sequence's frame at `t`, asked of the drawer when it isn't the one shown (one at a time; while playing it
    /// draws as fast as it can, skipping frames). The answer becomes the monitor's picture.
    fn sequence_frame(&mut self, ctx: &egui::Context, editor: &Editor, media: Id, t: Time, width: u32) {
        if let Some(rx) = &self.sequence.coming {
            match rx.try_recv() {
                Ok(answer) => {
                    self.sequence.coming = None;
                    if let Some((w, h, rgba)) = answer {
                        let image = egui::ColorImage::from_rgba_unmultiplied([w as usize, h as usize], &rgba);
                        match &mut self.texture {
                            Some(tex) => tex.set(image, TextureOptions::LINEAR),
                            None => self.texture = Some(ctx.load_texture("source-monitor", image, TextureOptions::LINEAR)),
                        }
                        self.shown = None;
                        self.sequence.has_picture = true;
                    }
                }
                Err(crossbeam_channel::TryRecvError::Empty) => { ctx.request_repaint_after(std::time::Duration::from_millis(30)); return; }
                Err(_) => self.sequence.coming = None,
            }
        }
        let version = (editor.undo_names().len(), editor.redo_names().len());
        let key = (media, t, width, version);
        if self.sequence.asked == Some(key) { return; }
        let root = editor.root_project();
        let Some(project) = root.focused(media) else { return };
        self.sequence.asked = Some(key);
        let (pw, ph) = (root.settings.width.max(1) as f64, root.settings.height.max(1) as f64);
        let height = ((width as f64 * ph / pw).round() as u32).max(1);
        let folder = editor.media_folder();
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let answer = crate::export::system_media()
                .and_then(|mut m| crate::export::stills::frame_rgba(&project, &folder, t, width, height, m.as_mut()))
                .ok().map(|rgba| (width, height, rgba));
            let _ = tx.send(answer);
            ctx.request_repaint();
        });
        self.sequence.coming = Some(rx);
    }

    /// At the right of the transport bar: the zoom (for a picture) and the wrench, with the overlays and Close.
    fn view_menus(&mut self, ui: &mut egui::Ui, picture: bool) {
        let wrench = egui::Button::new(RichText::new(icons::WRENCH).size(theme::ICON_SIZE)).frame_when_inactive(false)
            .min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
        let mut close = false;
        let (r, _) = egui::containers::menu::MenuButton::from_button(wrench).ui(ui, |ui| {
            ui.set_min_width(220.0);
            if picture {
                if widgets::menu_check(ui, "Safe margins", "", self.safe_margins) { self.safe_margins = !self.safe_margins; }
                if widgets::menu_check(ui, "Rule of thirds", "", self.guides) { self.guides = !self.guides; }
                if widgets::menu_check(ui, "Show rulers", "", self.rulers) { self.rulers = !self.rulers; }
                ui.separator();
            }
            if widgets::menu_item(ui, "Close the Source monitor", "", true) { close = true; }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Source monitor settings"));
        r.on_hover_text("Source monitor settings: safe margins, rule of thirds, rulers; Close");
        if picture {
            let figure = self.zoom.map_or("Fit".to_string(), |z| format!("{:.0}%", z * 100.0));
            let zoom = egui::Button::new(RichText::new(&figure).font(theme::timecode(theme::SMALL_SIZE)).color(*theme::TEXT_DIM)).frame_when_inactive(false)
                .min_size(egui::vec2(theme::CONTROL, theme::CONTROL));
            let (r, _) = egui::containers::menu::MenuButton::from_button(zoom).ui(ui, |ui| {
                ui.set_min_width(140.0);
                if widgets::menu_check(ui, "Fit", "", self.zoom.is_none()) { self.zoom = None; }
                for z in super::monitor_view::ZOOMS {
                    if widgets::menu_check(ui, &format!("{:.0}%", z * 100.0), "", self.zoom == Some(z)) { self.zoom = Some(z); }
                }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, format!("Zoom: {figure}")));
            r.on_hover_text(format!("Zoom: {figure}. The wheel over the picture zooms too; the middle button pans"));
        }
        if close { self.close(); }
    }

    pub fn close(&mut self) {
        self.stop_sound();
        *self = SourceMonitor { texture: self.texture.take(), sound: self.sound.take(), ..Default::default() };
    }

    pub fn is_playing(&self) -> bool { self.playing.is_some() }

    /// Plays the file's sound from `from` (nothing for a file without sound).
    fn start_sound(&mut self, from: Time, length: Time) {
        let Some(path) = self.sound_file.clone() else { return };
        let player = self.sound.get_or_insert_with(AudioPlayer::new);
        player.play(vec![SoundClip::plain(path, Time::ZERO, length, Time::ZERO, 1.0, 1.0)], from);
    }

    fn stop_sound(&mut self) {
        if let Some(player) = &mut self.sound { player.stop(); }
    }

    /// Stops playing (the picture stays on its frame).
    pub fn pause(&mut self, p: &Project) {
        if self.playing.take().is_some() { self.time = p.settings.frame_rate.snap(self.time); }
        self.stop_sound();
    }

    fn length(&self, p: &Project) -> Time {
        self.media.and_then(|m| p.media_item(m)).map(|m| if m.has_length() { m.duration } else { Time::ZERO }).unwrap_or(Time::ZERO)
    }

    /// The time shown, moved on while playing (stopping at the end).
    fn now(&mut self, p: &Project) -> Time {
        let length = self.length(p);
        if let Some((since, from)) = self.playing {
            let t = from + Time::seconds(since.elapsed().as_secs_f64());
            if t >= length - p.frame() { self.pause(p); self.time = (length - p.frame()).max(Time::ZERO); } else { self.time = t; }
        }
        self.time
    }

    pub fn seek(&mut self, p: &Project, t: Time) {
        let last = (self.length(p) - p.frame()).max(Time::ZERO);
        self.time = p.settings.frame_rate.snap(t).clamped(Time::ZERO, last);
        if self.playing.is_some() {
            self.playing = Some((Instant::now(), self.time));
            let length = self.length(p);
            self.start_sound(self.time, length);
        }
    }

    /// Plays or stops, with the file's sound; the Program monitor stops while the Source plays.
    pub fn toggle_play(&mut self, editor: &mut Editor) {
        let p = editor.project().clone();
        if self.playing.is_some() { self.pause(&p); return; }
        let length = self.length(&p);
        if length <= p.frame() { return; }
        editor.pause();
        if self.time >= length - p.frame() { self.time = Time::ZERO; }
        // A sequence has no file of its own to play the sound of: it plays silent here.
        self.sound_file = self.media.and_then(|m| p.media_item(m)).filter(|i| i.kind != MediaKind::Sequence && (i.kind == MediaKind::Audio || i.has_audio))
            .map(|i| editor.media_path(i));
        self.playing = Some((Instant::now(), self.time));
        self.start_sound(self.time, length);
    }

    pub fn step(&mut self, p: &Project, frames: i64) {
        self.pause(p);
        let t = self.time + Time(p.frame().0 * frames);
        self.seek(p, t);
    }

    pub fn go_to_end(&mut self, p: &Project, end: bool) {
        self.pause(p);
        let t = if end { self.length(p) } else { Time::ZERO };
        self.seek(p, t);
    }

    /// M in the Source monitor: a clip marker on the file at the frame shown (or the one there taken away). It shows
    /// on the file's clips on the timeline too.
    pub fn toggle_marker(&mut self, editor: &mut Editor) {
        let (Some(m), t) = (self.media, self.time) else { return };
        let t = editor.project().settings.frame_rate.snap(t);
        editor.edit("Clip marker", |p| {
            let item = p.media.iter_mut().find(|i| i.id == m).ok_or(EditError::NoSuchMedia)?;
            super::marker_extras::toggle_clip_marker(item, t);
            Ok(())
        });
    }

    pub fn mark_in(&mut self, editor: &mut Editor) {
        let (Some(m), t) = (self.media, self.time) else { return };
        editor.edit("Mark source in", |p| p.set_source_in(m, Some(t)));
    }

    /// The out mark goes after the frame shown (the marked part takes it in), as on the timeline.
    pub fn mark_out(&mut self, editor: &mut Editor) {
        let Some(m) = self.media else { return };
        let t = self.time + editor.project().frame();
        editor.edit("Mark source out", |p| p.set_source_out(m, Some(t)));
    }

    pub fn clear_marks(&mut self, editor: &mut Editor) {
        let Some(m) = self.media else { return };
        if editor.project().source_marks_of(m).is_some() {
            editor.edit("Clear source marks", |p| { p.clear_source_marks(m); Ok(()) });
        }
    }

    /// The monitor in `rect`: its title strip, the picture, a strip with the marks and the playhead, and the
    /// transport. `files` gives the file to decode (a ready proxy or the original).
    pub fn ui(&mut self, ui: &mut egui::Ui, rect: Rect, editor: &mut Editor, frames: &FrameServer, proxies: &HashMap<Id, PathBuf>,
              waveforms: &crate::media::waveform::Waveforms) {
        let Some(media) = self.media else { return };
        let Some(item) = editor.project().media_item(media).cloned() else { self.close(); return };
        // A press anywhere gives the keyboard to the monitor clicked.
        if let Some(pos) = ui.input(|i| if i.pointer.any_pressed() { i.pointer.interact_pos() } else { None }) {
            self.focused = rect.contains(pos);
        }
        let rate = editor.project().settings.frame_rate;
        // The Program monitor started playing: the Source stops (one sound at a time).
        if editor.is_playing() && self.playing.is_some() { let p = editor.project().clone(); self.pause(&p); }
        let now = self.now(editor.project());
        if self.playing.is_some() { ui.ctx().request_repaint(); }
        let painter = ui.painter_at(rect);
        painter.rect_filled(rect, 0, theme::MONITOR);

        // No strip of its own over the picture: the dock's tab names the file ("Source: …"), and the view's
        // settings and Close are at the right of the transport bar, as the Program monitor's.
        let picture = matches!(item.kind, MediaKind::Video | MediaKind::Image | MediaKind::Sequence);
        if self.media.is_none() { return; }
        if self.focused { painter.rect_stroke(rect.shrink(0.5), 0, egui::Stroke::new(1.0_f32, theme::ACCENT.gamma_multiply(0.6)), egui::StrokeKind::Inside); }

        // Picture.
        let bar_h = 18.0;
        // As tall as the Program monitor's, so the two bars sit on one line side by side.
        let transport_h = super::preview::TRANSPORT_HEIGHT;
        let screen = Rect::from_min_max(rect.min, egui::pos2(rect.max.x, rect.max.y - transport_h - bar_h));
        let s = editor.project().settings;
        let (w, h) = if item.width > 0 && item.height > 0 { (item.width as f32, item.height as f32) } else { (s.width.max(1) as f32, s.height.max(1) as f32) };
        let room = screen.shrink(10.0);
        // Fitted, or zoomed (the middle button pans), as the Program monitor.
        let ppp = ui.ctx().pixels_per_point();
        // The wheel over the picture zooms around the pointer, as the Program monitor's.
        if let Some(pointer) = ui.input(|i| i.pointer.hover_pos()).filter(|p| picture && screen.contains(*p) && ui.rect_contains_pointer(screen)) {
            let wheel = ui.input(|i| i.raw_scroll_delta.y);
            if wheel != 0.0 {
                let (zoom, pan) = super::monitor_view::zoom_at(egui::vec2(w, h), room, self.zoom, ppp, self.pan, pointer, (wheel / 400.0).exp());
                self.zoom = zoom;
                self.pan = pan;
                ui.ctx().request_repaint();
            }
        }
        if self.zoom.is_some() {
            let pan = ui.interact(screen, ui.id().with("source-pan"), Sense::drag());
            if pan.dragged_by(egui::PointerButton::Middle) { self.pan += pan.drag_delta(); }
        } else { self.pan = egui::Vec2::ZERO; }
        let size = super::monitor_view::frame_rect(egui::vec2(w, h), room, self.zoom, ppp, egui::Vec2::ZERO).size();
        self.pan = super::monitor_view::clamp_pan(self.pan, size, room);
        let area = super::monitor_view::frame_rect(egui::vec2(w, h), room, self.zoom, ppp, self.pan);
        match item.kind {
            MediaKind::Video | MediaKind::Image => {
                let path = proxies.get(&media).cloned().unwrap_or_else(|| editor.media_path(&item));
                let width = (area.width() * ui.ctx().pixels_per_point()).max(64.0) as u32;
                if let Some(frame) = frames.frame(&path, now, self.playing.is_some(), width) {
                    if !self.shown.as_ref().is_some_and(|f| Arc::ptr_eq(f, &frame)) {
                        let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
                        match &mut self.texture {
                            Some(t) => t.set(image, TextureOptions::LINEAR),
                            None => self.texture = Some(ui.ctx().load_texture("source-monitor", image, TextureOptions::LINEAR)),
                        }
                        self.shown = Some(frame);
                    }
                } else if self.shown.is_none() {
                    ui.ctx().request_repaint_after(std::time::Duration::from_millis(200));
                }
                painter.rect_stroke(area.expand(1.0), 0, egui::Stroke::new(1.0_f32, theme::SURFACE), egui::StrokeKind::Outside);
                painter.rect_filled(area, 0, Color32::BLACK);
                match (&self.texture, &self.shown) {
                    (Some(tex), Some(_)) => { painter.image(tex.id(), area, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE); }
                    _ => { painter.text(area.center(), egui::Align2::CENTER_CENTER, &item.file_name, egui::FontId::proportional(13.0), *theme::TEXT_DIM); }
                }
            }
            MediaKind::Sequence if self.is_multicam(editor.project()) => {
                // A multicam source: every angle at the playhead, the one to use framed; click one to pick it.
                let view = editor.project().clone();
                if let Some(info) = view.nested_sequence(media).and_then(|s| s.multicam.clone()) {
                    let angle = self.angle.min(info.angles.len().saturating_sub(1));
                    let mut clip = editor_core::Clip::new(media, Time::ZERO, item.duration);
                    clip.multicam_angle = Some(angle as i64);
                    let heard = if info.audio_follows_video { angle } else { info.audio_angle.max(0) as usize };
                    painter.text(screen.min + egui::vec2(10.0, 8.0), egui::Align2::LEFT_TOP, "Click an angle, or press 1–9, to choose the one Insert and Overwrite use",
                        egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
                    let grid = Rect::from_min_max(screen.min + egui::vec2(0.0, 24.0), screen.max);
                    if let Some(i) = super::multicam::angle_grid(ui, grid, &mut self.angles, editor, frames, None, &view, &clip, &info, now, angle, heard) {
                        self.angle = i;
                        self.focused = true;
                    }
                }
            }
            MediaKind::Sequence => {
                let width = (area.width() * ui.ctx().pixels_per_point()).clamp(64.0, 1280.0) as u32;
                self.sequence_frame(ui.ctx(), editor, media, now, width);
                painter.rect_filled(area, 0, Color32::BLACK);
                match (&self.texture, self.sequence.has_picture) {
                    (Some(tex), true) => { painter.image(tex.id(), area, Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), Color32::WHITE); }
                    _ => { painter.text(area.center(), egui::Align2::CENTER_CENTER, format!("{} {}", icons::LAYERS, item.name), egui::FontId::proportional(13.0), *theme::TEXT_DIM); }
                }
            }
            _ => {
                // Sound only: its waveform across the monitor, the marked part lit and the playhead on it; click or
                // drag it to scrub (drag the sound onto the timeline with the handle at the bottom).
                let wave = screen.shrink2(egui::vec2(10.0, 16.0));
                let length = self.length(editor.project());
                let green = Color32::from_rgb(110, 220, 180);
                let path = editor.media_path(&item);
                let buckets = (wave.width() as usize).clamp(16, 4096);
                match waveforms.peaks(&path, editor_core::TimeRange::new(Time::ZERO, length.max(Time(1))), buckets) {
                    Some((low, high)) => {
                        if let Some(r) = editor.project().source_range_of(media).filter(|_| editor.project().source_marks_of(media).is_some()) {
                            let x = |t: Time| wave.min.x + wave.width() * (t.0 as f64 / length.0.max(1) as f64) as f32;
                            painter.rect_filled(Rect::from_x_y_ranges(x(r.start)..=x(r.end()), wave.y_range()), 0, theme::ACCENT.gamma_multiply(0.12));
                        }
                        let mid = wave.center().y;
                        let half = wave.height() / 2.0;
                        let step = wave.width() / buckets as f32;
                        for (i, (lo, hi)) in low.iter().zip(high.iter()).enumerate() {
                            let x = wave.min.x + i as f32 * step;
                            painter.line_segment([egui::pos2(x, mid - hi.abs().max(lo.abs()).min(1.0) * half), egui::pos2(x, mid + lo.abs().max(hi.abs()).min(1.0) * half)],
                                egui::Stroke::new(step.max(1.0), green.gamma_multiply(0.8)));
                        }
                        painter.hline(wave.x_range(), mid, egui::Stroke::new(1.0_f32, green.gamma_multiply(0.3)));
                    }
                    None if !path.exists() => {
                        painter.text(wave.center(), egui::Align2::CENTER_CENTER, format!("{}  {} is missing", icons::ALERT, item.file_name), egui::FontId::proportional(13.0), *theme::TEXT_DIM);
                    }
                    None => {
                        painter.text(wave.center(), egui::Align2::CENTER_CENTER, format!("{}  Reading the sound…", icons::WAVEFORM), egui::FontId::proportional(13.0), *theme::TEXT_DIM);
                        ui.ctx().request_repaint_after(std::time::Duration::from_millis(250));
                    }
                }
                if length > Time::ZERO {
                    let x = wave.min.x + wave.width() * (now.0 as f64 / length.0 as f64) as f32;
                    painter.vline(x, wave.y_range(), egui::Stroke::new(1.5_f32, theme::PLAYHEAD));
                    let scrub = ui.interact(wave, ui.id().with("source-wave"), Sense::click_and_drag());
                    scrub.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Slider, true, "Sound: click or drag to move through it"));
                    if let Some(pos) = scrub.interact_pointer_pos().filter(|_| scrub.dragged() || scrub.clicked()) {
                        let f = ((pos.x - wave.min.x) / wave.width().max(1.0)).clamp(0.0, 1.0) as f64;
                        let p = editor.project().clone();
                        self.seek(&p, Time((length.0 as f64 * f) as i64));
                    }
                }
                painter.text(egui::pos2(wave.min.x, screen.min.y + 4.0), egui::Align2::LEFT_TOP, &item.name, theme::bold(12.0), *theme::TEXT_DIM);
            }
        }
        // Safe margins and guides over the picture.
        if picture {
            if self.safe_margins { super::monitor_view::draw_safe_margins(&painter, area); }
            if self.guides { super::monitor_view::draw_guides(&painter, area); }
            if self.rulers {
                // Rulers only: guides are the program's, in the sequence's pixels.
                let mut none = super::monitor_guides::GuideState::default();
                super::monitor_guides::overlay(ui, screen, area, egui::vec2(w, h), &mut none, true, false, true);
            }
        }
        // Dragging the picture takes the picture and the sound.
        let has_video = matches!(item.kind, MediaKind::Video | MediaKind::Image | MediaKind::Title | MediaKind::Sequence);
        let has_audio = item.kind == MediaKind::Audio || (item.kind == MediaKind::Video && item.has_audio);
        if picture {
            let drag = ui.interact(screen, ui.id().with("source-picture"), Sense::click_and_drag());
            drag.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Source picture: drag onto the timeline"));
            if drag.drag_started_by(egui::PointerButton::Primary) { drag.dnd_set_drag_payload(SourceDrag { media, video: has_video, audio: has_audio }); }
            if drag.hovered() { ui.ctx().set_cursor_icon(egui::CursorIcon::Grab); }
        }

        // Marks and playhead strip.
        let length = self.length(editor.project());
        let bar = Rect::from_min_size(egui::pos2(rect.min.x + 10.0, screen.max.y), egui::vec2(rect.width() - 20.0, bar_h));
        let x_of = |t: Time| if length > Time::ZERO { bar.min.x + bar.width() * (t.0 as f64 / length.0 as f64) as f32 } else { bar.min.x };
        let rail = Rect::from_center_size(bar.center(), egui::vec2(bar.width(), 6.0));
        painter.rect_filled(rail, crate::ui::theme::corner(3), theme::RAISED);
        // The file's clip markers (M here), as small pins on the bar.
        for m in super::marker_extras::clip_markers(&item) {
            let (colour, _) = super::timeline::marker_colour(m.color);
            let x = x_of(m.time);
            painter.add(egui::Shape::convex_polygon(vec![egui::pos2(x - 4.0, bar.min.y), egui::pos2(x + 4.0, bar.min.y), egui::pos2(x, bar.min.y + 7.0)],
                colour, egui::Stroke::new(1.0_f32, Color32::from_black_alpha(140))));
        }
        if let Some(range) = editor.project().source_range_of(media).filter(|_| editor.project().source_marks_of(media).is_some()) {
            // The marked part in the accent, with a bracket at each end.
            let marked = Rect::from_x_y_ranges(x_of(range.start)..=x_of(range.end()), rail.y_range());
            painter.rect_filled(marked, crate::ui::theme::corner(3), theme::ACCENT.gamma_multiply(0.5));
            let stroke = egui::Stroke::new(2.0_f32, theme::ACCENT);
            for (x, dir) in [(marked.min.x, 1.0), (marked.max.x, -1.0)] {
                painter.line(vec![egui::pos2(x + 3.0 * dir, bar.min.y + 2.0), egui::pos2(x, bar.min.y + 2.0), egui::pos2(x, bar.max.y - 2.0), egui::pos2(x + 3.0 * dir, bar.max.y - 2.0)], stroke);
            }
        }
        if length > Time::ZERO {
            let x = x_of(now);
            painter.vline(x, bar.y_range(), egui::Stroke::new(2.0_f32, theme::PLAYHEAD));
            painter.circle(egui::pos2(x, rail.center().y), 5.0, theme::PLAYHEAD, egui::Stroke::new(1.0_f32, Color32::from_black_alpha(140)));
        }
        let scrub = ui.interact(bar, ui.id().with("source-scrub"), Sense::click_and_drag());
        scrub.widget_info(|| egui::WidgetInfo::slider(true, now.as_seconds(), "Source position"));
        if let Some(pos) = scrub.interact_pointer_pos().filter(|_| scrub.dragged() || scrub.clicked()) {
            let f = ((pos.x - bar.min.x) / bar.width().max(1.0)).clamp(0.0, 1.0) as f64;
            let t = Time((length.0 as f64 * f) as i64);
            self.seek(editor.project(), t);
        }

        // Transport: timecode, the buttons, the drag handles.
        let strip = Rect::from_min_max(egui::pos2(rect.min.x, bar.max.y), rect.max);
        painter.rect_filled(strip, 0, theme::SURFACE);
        painter.hline(strip.x_range(), strip.min.y + 0.5, egui::Stroke::new(1.0_f32, theme::LINE));
        let row = Rect::from_min_max(egui::pos2(rect.min.x + 10.0, bar.max.y), egui::pos2(rect.max.x - 8.0, rect.max.y));
        let mut t = ui.new_child(egui::UiBuilder::new().max_rect(row).layout(egui::Layout::left_to_right(egui::Align::Center)));
        t.spacing_mut().item_spacing.x = 2.0;
        // The clock: click it to type where to go (a timecode, seconds, a frame number, +10 / -10 frames).
        match self.typing.as_mut() {
            Some(text) => {
                let field = t.add(egui::TextEdit::singleline(text).font(theme::timecode(14.0)).desired_width(110.0));
                field.widget_info(|| egui::WidgetInfo::text_edit(true, text.clone(), "", "Go to: timecode or frame number"));
                if !field.has_focus() && !field.lost_focus() { field.request_focus(); }
                if field.lost_focus() {
                    let typed = self.typing.take().unwrap_or_default();
                    if t.input(|i| i.key_pressed(egui::Key::Enter)) {
                        let p = editor.project().clone();
                        match super::monitor_view::parse_position(&typed, rate, now) {
                            Some(at) => self.seek(&p, at),
                            None => editor.show_message(format!("“{typed}” isn't a timecode or a frame number.")),
                        }
                    }
                }
            }
            None => {
                let clock = t.add(egui::Label::new(RichText::new(widgets::time_text(rate, now)).font(theme::timecode(14.0)).color(theme::ACCENT)).sense(Sense::click()));
                if clock.on_hover_text("Where the Source monitor is in the file. Click to type where to go: a timecode, or a frame number").clicked() {
                    self.typing = Some(rate.timecode(now));
                }
            }
        }
        t.add_space(6.0);
        let mut pressed: Option<&str> = None;
        let mut button = |ui: &mut egui::Ui, icon: &str, label: &str, id: &'static str| { if widgets::icon_button(ui, icon, label, true).clicked() { pressed = Some(id); } };
        widgets::tool_divider(&mut t);
        button(&mut t, "{", &super::shortcuts::tip("Mark in", super::shortcuts::Action::MarkIn), "in");
        button(&mut t, "}", &super::shortcuts::tip("Mark out", super::shortcuts::Action::MarkOut), "out");
        widgets::tool_divider(&mut t);
        button(&mut t, icons::FIRST, &super::shortcuts::tip("Go to the start", super::shortcuts::Action::GoToStart), "start");
        button(&mut t, icons::LEFT, &super::shortcuts::tip("Back one frame", super::shortcuts::Action::FrameBack), "back");
        button(&mut t, if self.playing.is_some() { icons::PAUSE } else { icons::PLAY }, &super::shortcuts::tip("Play / stop", super::shortcuts::Action::PlayPause), "play");
        button(&mut t, icons::RIGHT, &super::shortcuts::tip("Forward one frame", super::shortcuts::Action::FrameForward), "fwd");
        button(&mut t, icons::LAST, &super::shortcuts::tip("Go to the end", super::shortcuts::Action::GoToEnd), "end");
        widgets::tool_divider(&mut t);
        button(&mut t, icons::RIPPLE, &super::shortcuts::tip("Insert at the playhead, pushing what follows later", super::shortcuts::Action::InsertSource), "insert");
        button(&mut t, icons::DOWN, &super::shortcuts::tip("Overwrite at the playhead, over what is there", super::shortcuts::Action::OverwriteSource), "overwrite");
        button(&mut t, icons::FIT, "Fit to fill: overwrite the timeline's in to out, the speed changed so the marked part fills it", "fit");
        t.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            self.view_menus(ui, picture);
            if has_audio { drag_handle(ui, icons::WAVEFORM, "Drag only the sound onto the timeline", SourceDrag { media, video: false, audio: true }); }
            if has_video && has_audio { drag_handle(ui, icons::FILM, "Drag only the picture onto the timeline", SourceDrag { media, video: true, audio: false }); }
            // The marked part's length, when there is room for it beside the buttons.
            if let Some(r) = editor.project().source_range_of(media) {
                let text = widgets::time_text(rate, r.duration);
                let needs = ui.painter().layout_no_wrap(text.clone(), theme::timecode(theme::SMALL_SIZE), Color32::WHITE).size().x + 12.0;
                if ui.available_width() > needs {
                    ui.label(RichText::new(text).font(theme::timecode(theme::SMALL_SIZE)).color(*theme::TEXT_DIM)).on_hover_text("Length of the marked part");
                }
            }
        });
        let p = editor.project().clone();
        match pressed {
            Some("in") => self.mark_in(editor),
            Some("out") => self.mark_out(editor),
            Some("start") => self.go_to_end(&p, false),
            Some("back") => self.step(&p, -1),
            Some("play") => self.toggle_play(editor),
            Some("fwd") => self.step(&p, 1),
            Some("end") => self.go_to_end(&p, true),
            Some("insert") => self.asks.push((SourceEditMode::Insert, false)),
            Some("overwrite") => self.asks.push((SourceEditMode::Overwrite, false)),
            Some("fit") => self.asks.push((SourceEditMode::Overwrite, true)),
            _ => {}
        }
        if pressed.is_some() { self.focused = true; }
    }
}

/// A small icon that drags part of the source (picture only or sound only).
fn drag_handle(ui: &mut egui::Ui, icon: &str, label: &str, payload: SourceDrag) {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(theme::CONTROL, theme::CONTROL), Sense::drag());
    let colour = if r.hovered() { Color32::WHITE } else { *theme::TEXT_DIM };
    if r.hovered() { ui.painter().rect_filled(rect, theme::RADIUS, theme::HOVER); }
    ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(theme::ICON_SIZE), colour);
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, label));
    if r.drag_started() { r.dnd_set_drag_payload(payload); }
    r.on_hover_text(label).on_hover_cursor(egui::CursorIcon::Grab);
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, PlaceMode};

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// A project with V1, V2, A1 and a 10 s video with sound, a 4 s clip of it already at 0 on V1/A1.
    fn project() -> (Project, Id) {
        let mut p = Project::new("Source");
        p.add_track(TrackKind::Video);
        let item = MediaItem { id: Id::new(), name: "Beach".into(), kind: MediaKind::Video, file_name: "beach.mp4".into(), duration: s(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let v1 = p.tracks[0].id;
        let clip = p.insert(item.id, v1, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        p.trim_end(clip.id, s(4.0), false).unwrap();
        (p, item.id)
    }

    fn track(p: &Project, kind: TrackKind, n: usize) -> Id { p.tracks.iter().filter(|t| t.kind == kind).nth(n).unwrap().id }

    #[test]
    fn patching_falls_back_to_the_lowest_unlocked_track_and_can_be_turned_off() {
        let (mut p, _) = project();
        let mut t = Targets::default();
        let (v1, v2, a1) = (track(&p, TrackKind::Video, 0), track(&p, TrackKind::Video, 1), track(&p, TrackKind::Audio, 0));
        assert_eq!((t.patched(&p, TrackKind::Video), t.patched(&p, TrackKind::Audio)), (Some(v1), Some(a1)));
        t.toggle_patch(&p, v2);
        assert_eq!(t.patched(&p, TrackKind::Video), Some(v2));
        t.toggle_patch(&p, v2);
        assert_eq!(t.patched(&p, TrackKind::Video), None, "a second click turns the picture off");
        t.toggle_patch(&p, v2);
        assert_eq!(t.patched(&p, TrackKind::Video), Some(v2));
        p.remove_track(v2).unwrap();
        assert_eq!(t.patched(&p, TrackKind::Video), Some(v1), "a track that went away is forgotten");
        p.tracks[0].locked = true;
        let p2 = { let mut q = p.clone(); q.add_track(TrackKind::Video); q };
        assert_ne!(t.patched(&p2, TrackKind::Video), Some(v1), "a locked track isn't the default");
    }

    #[test]
    fn paste_goes_on_the_lowest_targeted_tracks() {
        let (mut p, _) = project();
        let mut t = Targets::default();
        let (v1, v2, a1) = (track(&p, TrackKind::Video, 0), track(&p, TrackKind::Video, 1), track(&p, TrackKind::Audio, 0));
        assert_eq!(t.paste_tracks(&p), (Some(v1), Some(a1)), "everything targeted: V1 and A1");
        t.toggle_target(v1);
        assert_eq!(t.paste_tracks(&p).0, Some(v2));
        p.tracks.iter_mut().find(|x| x.id == v2).unwrap().locked = true;
        t.toggle_target(a1);
        assert_eq!(t.paste_tracks(&p), (None, None), "nothing targeted and unlocked: the clips' own tracks");
    }

    #[test]
    fn edit_jumps_and_match_frame_use_the_targeted_tracks() {
        use editor_core::EditDirection::{Next, Previous};
        let (mut p, media) = project();
        let v2 = track(&p, TrackKind::Video, 1);
        // A clip on V2 from 6 s to 8 s; V1 and A1 cut at 4 s.
        let c = p.insert(media, v2, s(6.0), PlaceMode::NearestFree, false).unwrap();
        p.trim_end(c.id, s(8.0), false).unwrap();
        let mut t = Targets::default();
        assert_eq!(t.edit_point(&p, Next, s(1.0)), Some(s(4.0)));
        assert_eq!(t.edit_point(&p, Next, s(4.0)), Some(s(6.0)));
        assert_eq!(t.edit_point(&p, Previous, s(9.0)), Some(s(8.0)));
        // Only V2 targeted: the cuts at 4 s are passed over.
        for id in p.tracks.iter().filter(|x| x.id != v2).map(|x| x.id).collect::<Vec<_>>() { t.toggle_target(id); }
        assert_eq!(t.edit_point(&p, Next, s(1.0)), Some(s(6.0)));
        assert_eq!(t.edit_point(&p, Previous, s(6.0)), Some(Time::ZERO));
        assert_eq!(t.looked_at(&p).len(), 1);
        // Nothing targeted: every track counts again.
        t.toggle_target(v2);
        assert_eq!(t.looked_at(&p).len(), p.tracks.len());
        assert_eq!(t.edit_point(&p, Next, s(1.0)), Some(s(4.0)));
    }

    #[test]
    fn insert_and_overwrite_go_on_the_patched_tracks() {
        let (mut p, media) = project();
        p.set_source_in(media, Some(s(2.0))).unwrap();
        p.set_source_out(media, Some(s(5.0))).unwrap();
        let t = Targets::default();
        let placed = source_edit(&mut p, media, SourceEditMode::Insert, s(1.0), &t, false).unwrap();
        assert_eq!(placed.len(), 2);
        assert_eq!((placed[0].start, placed[0].duration, placed[0].source_start), (s(1.0), s(3.0), s(2.0)));
        assert!(placed[0].link_id.is_some() && placed[0].link_id == placed[1].link_id);
        // Insert cut the old clip at 1 s and pushed its rest to 4 s.
        let v1 = &p.tracks[0];
        assert_eq!(v1.clips.iter().map(|c| (c.start, c.end())).collect::<Vec<_>>(), [(Time::ZERO, s(1.0)), (s(1.0), s(4.0)), (s(4.0), s(7.0))]);
        assert!(p.problems().is_empty());

        // Overwrite with the sound patch off: the picture alone, silent, over what is there.
        let (mut q, media) = project();
        let mut t = Targets::default();
        let a1 = track(&q, TrackKind::Audio, 0);
        t.toggle_patch(&q, a1);
        let placed = source_edit(&mut q, media, SourceEditMode::Overwrite, s(1.0), &t, false).unwrap();
        assert_eq!(placed.len(), 1);
        assert!(placed[0].muted);
        assert_eq!(q.duration(), s(11.0));
        assert!(q.problems().is_empty());
    }

    #[test]
    fn fit_to_fill_fills_the_timeline_marks_at_a_new_speed() {
        let (mut p, media) = project();
        p.set_source_in(media, Some(s(2.0))).unwrap();
        p.set_source_out(media, Some(s(6.0))).unwrap();
        let t = Targets::default();
        assert_eq!(source_edit(&mut p, media, SourceEditMode::Overwrite, s(0.0), &t, true).err(), Some(EditError::NoMarks));
        p.set_in_point(Some(s(5.0)));
        p.set_out_point(Some(s(7.0)));
        let placed = source_edit(&mut p, media, SourceEditMode::Overwrite, s(0.0), &t, true).unwrap();
        assert_eq!((placed[0].start, placed[0].duration, placed[0].source_start), (s(5.0), s(2.0), s(2.0)));
        assert!((placed[0].speed - 2.0).abs() < 1e-9, "4 s of media in 2 s");
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_drop_goes_where_it_is_let_go_whatever_the_timeline_marks() {
        let (mut p, media) = project();
        p.set_in_point(Some(s(2.0)));
        p.set_out_point(Some(s(3.0)));
        let v2 = track(&p, TrackKind::Video, 1);
        let drag = SourceDrag { media, video: true, audio: false };
        let placed = source_drop(&mut p, drag, Some(v2), s(6.0), SourceEditMode::Overwrite, &Targets::default()).unwrap();
        assert_eq!(placed.len(), 1);
        assert_eq!((p.locate(placed[0].id).unwrap().0, placed[0].start, placed[0].duration), (p.tracks.iter().position(|t| t.id == v2).unwrap(), s(6.0), s(10.0)));
        assert_eq!((p.in_point, p.out_point), (Some(s(2.0)), Some(s(3.0))), "the marks are kept");
        // Sound only, dropped on a video track: it goes on the patched audio track.
        let drag = SourceDrag { media, video: false, audio: true };
        let placed = source_drop(&mut p, drag, Some(v2), s(20.0), SourceEditMode::Overwrite, &Targets::default()).unwrap();
        assert_eq!(p.track(p.tracks[p.locate(placed[0].id).unwrap().0].id).unwrap().kind, TrackKind::Audio);
        assert!(p.problems().is_empty());
    }

    #[test]
    fn lift_and_extract_take_only_targeted_tracks() {
        let (mut p, _) = project();
        let a1 = track(&p, TrackKind::Audio, 0);
        let mut t = Targets::default();
        t.toggle_target(a1);
        assert!(!t.is_targeted(a1));
        p.set_in_point(Some(s(1.0)));
        p.set_out_point(Some(s(2.0)));
        // The sound is linked to the picture, so lifting only the picture still cuts its sound (links stay whole).
        let ids = t.targeted(&p);
        assert!(!ids.contains(&a1));
        p.extract(Some(&ids)).unwrap();
        assert_eq!(p.tracks[0].clips.iter().map(|c| c.end()).max(), Some(s(3.0)));
        assert!(p.problems().is_empty());
        t.toggle_target(a1);
        assert!(t.is_targeted(a1));
    }

    #[test]
    fn a_multicam_source_can_be_inserted_and_keeps_the_angle_picked() {
        let mut p = Project::new("Cams");
        let video = |name: &str| MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Video, file_name: format!("{name}.mp4"), duration: s(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        let (a, b) = (video("A"), video("B"));
        p.media.extend([a.clone(), b.clone()]);
        let seq = p.create_multicam(&[a.id, b.id], &editor_core::MulticamSync::Start, None).unwrap();
        let placed = source_edit(&mut p, seq, SourceEditMode::Insert, Time::ZERO, &Targets::default(), false).unwrap();
        let clip = placed.iter().find(|c| c.media_id == seq).expect("the compound clip is placed");
        p.adjust(clip.id, |c| c.multicam_angle = Some(1)).unwrap();
        assert_eq!(p.clip(clip.id).unwrap().multicam_angle, Some(1));
        assert!(p.problems().is_empty(), "{:?}", p.problems());
    }
}
