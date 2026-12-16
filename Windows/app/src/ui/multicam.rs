//! Multicam, as the iPad's EditorModel+Nesting.swift: "Create multicam" lines up media files as the angles of a new
//! multicam sequence (by their starts, their start timecodes or a sync point in each), and the angle viewer shows
//! every angle of the multicam clip under the playhead in a grid. Clicking an angle, or pressing 1–9 (also while
//! playing, as in Premiere's multicam view), cuts to it at the playhead. Each is one undo step, on the timeline
//! being edited (`Editor::project`).


use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::{waveform::Waveforms, FrameServer};
use editor_core::{Clip, FrameRate, Id, MediaKind, MulticamSync, PlaceMode, Project, Time, TimeRange, TrackKind};
use egui::{Align2, Color32, CornerRadius, FontId, Pos2, Rect, RichText, Sense, Stroke, TextureHandle, TextureOptions, Ui, Vec2};
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

// MARK: Reading

/// The multicam clip that switching angles works on: the selected clip if it is multicam and under the playhead,
/// else the multicam clip under the playhead on the highest video track.
pub fn multicam_clip_at_playhead(view: &Project, selection: Option<Id>, time: Time) -> Option<Clip> {
    let is_multicam = |c: &Clip| view.nested_sequence(c.media_id).is_some_and(|s| s.multicam.is_some());
    if let Some(c) = selection.and_then(|id| view.clip(id)).filter(|c| is_multicam(c) && c.range().contains(time)) {
        return Some(c.clone());
    }
    view.tracks.iter().rev().filter(|t| t.kind == TrackKind::Video)
        .filter_map(|t| t.clip_at(time)).find(|c| is_multicam(c)).cloned()
}

/// The angles' names of a multicam clip (empty for any other clip), for the angle buttons.
pub fn multicam_angles(view: &Project, clip: &Clip) -> Vec<String> {
    view.nested_sequence(clip.media_id).and_then(|s| s.multicam.as_ref()).map_or(vec![], |m| m.angles.iter().map(|a| a.name.clone()).collect())
}

/// Where an angle's picture comes from at a time of the multicam clip: the file and the time in it. None when the
/// angle has only sound or nothing plays there.
fn angle_source(view: &Project, clip: &Clip, angle: usize, time: Time) -> Option<(Id, Time)> {
    let info = view.nested_sequence(clip.media_id)?.multicam.as_ref()?;
    let track_id = info.angles.get(angle)?.video_track_id?;
    let inside = clip.source_time(time);
    let track = view.sequence_tracks(clip.media_id)?.iter().find(|t| t.id == track_id)?;
    let shown = track.clip_at(inside)?;
    Some((shown.media_id, shown.source_time(inside)))
}

/// Where an angle's sound comes from at a time of the multicam clip: the file and the time in it. None when the
/// angle has no sound track or nothing plays there.
fn angle_sound(view: &Project, clip: &Clip, angle: usize, time: Time) -> Option<(Id, Time)> {
    let info = view.nested_sequence(clip.media_id)?.multicam.as_ref()?;
    let track_id = info.angles.get(angle)?.audio_track_id?;
    let inside = clip.source_time(time);
    let track = view.sequence_tracks(clip.media_id)?.iter().find(|t| t.id == track_id)?;
    let shown = track.clip_at(inside)?;
    Some((shown.media_id, shown.source_time(inside)))
}

/// How loud an angle's sound is now, 0…1 on a scale of decibels (−60 dB empty, 0 dB full): the loudest sample in
/// the last tenth of a second. None while the file's waveform isn't ready or the angle has no sound.
fn angle_level(view: &Project, editor: &Editor, waveforms: &Waveforms, clip: &Clip, angle: usize, time: Time) -> Option<f32> {
    let (media, at) = angle_sound(view, clip, angle, time)?;
    let path = editor.media_path(view.media_item(media)?);
    let wave = waveforms.waveform(&path)?;
    let from = (at - Time::seconds(0.1)).max(Time::ZERO);
    let peak = wave.peak(TimeRange::new(from, (at - from).max(Time::seconds(0.02))));
    Some(((20.0 * peak.max(1e-6).log10() + 60.0) / 60.0).clamp(0.0, 1.0))
}

// MARK: Switching

/// Shows another angle in the whole multicam clip (its cuts stay where they are): the way to change an angle of a
/// cut that is already made. One undo step "Switch angle".
pub fn set_clip_angle(editor: &mut Editor, clip_id: Id, angle: usize) -> bool {
    let Some(start) = editor.project().clip(clip_id).map(|c| c.start) else { return false };
    editor.edit("Switch angle", |p| p.switch_angle(clip_id, angle as i64, start).map(|_| ()))
}

/// Turns every multicam clip of the same multicam as `clip_id` into the plain clips of the angles it shows (what
/// Unnest does for one), so the cut can be edited like any other footage. One undo step "Flatten multicam".
pub fn flatten_multicam(editor: &mut Editor, clip_id: Id) -> bool {
    let project = editor.project();
    let Some(media) = project.clip(clip_id).map(|c| c.media_id) else { return false };
    if project.nested_sequence(media).is_none_or(|s| s.multicam.is_none()) { return false; }
    editor.edit("Flatten multicam", |p| flatten_in(p, media))
}

/// `flatten_multicam` on a project: every clip of the multicam sequence `media`, in time order.
fn flatten_in(p: &mut Project, media: Id) -> Result<(), editor_core::EditError> {
    let mut ids: Vec<(Time, Id)> = p.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.media_id == media).map(|c| (c.start, c.id)).collect();
    ids.sort();
    for (_, id) in ids {
        // A sound clip linked to a picture was already turned into plain clips with it.
        if p.clip(id).is_some() { p.unnest(id)?; }
    }
    Ok(())
}

/// Whether the clip is a multicam clip.
pub fn is_multicam_clip(project: &Project, clip: &Clip) -> bool {
    project.nested_sequence(clip.media_id).is_some_and(|s| s.multicam.is_some())
}

/// Cuts to another angle at the playhead on `multicam_clip_at_playhead`; the angle shown from there on is
/// selected. One undo step "Switch angle". `angle` counts from 0.
pub fn switch_angle(editor: &mut Editor, angle: usize) -> bool {
    let time = editor.playhead();
    let Some(clip) = multicam_clip_at_playhead(editor.project(), editor.selection, time) else { return false };
    if angle >= multicam_angles(editor.project(), &clip).len() { return false; }
    let mut shown = None;
    let done = editor.edit("Switch angle", |p| p.switch_angle(clip.id, angle as i64, time).map(|id| shown = Some(id)));
    if done { editor.selection = shown; }
    done
}

/// The keys 1–9: switch to that angle when a multicam clip is under the playhead (also while playing). Call once a
/// frame before the editor's own shortcuts; the keys are left alone when there is no multicam clip there, or while
/// typing. Gives whether it switched.
pub fn multicam_keys(ctx: &egui::Context, editor: &mut Editor) -> bool {
    if ctx.wants_keyboard_input() { return false; }
    if multicam_clip_at_playhead(editor.project(), editor.selection, editor.playhead()).is_none() { return false; }
    use egui::Key::*;
    for (i, key) in [Num1, Num2, Num3, Num4, Num5, Num6, Num7, Num8, Num9].into_iter().enumerate() {
        if ctx.input_mut(|input| input.consume_key(egui::Modifiers::NONE, key)) { return switch_angle(editor, i); }
    }
    false
}

/// Which angle's sound the clip's sequence plays, or that it follows the angle shown. One undo step.
pub fn set_multicam_audio(editor: &mut Editor, clip_id: Id, angle: usize, follows_video: bool) -> bool {
    let Some(sequence) = editor.project().clip(clip_id).map(|c| c.media_id) else { return false };
    editor.edit("Multicam sound", |p| p.set_multicam_audio(sequence, angle as i64, follows_video))
}

// MARK: The angle viewer

/// What the angle viewer keeps between frames: a texture per angle, replaced when its picture changes.
#[derive(Default)]
pub struct MulticamViewer {
    textures: HashMap<usize, (TextureHandle, *const crate::media::Frame)>,
}

/// The multicam angle viewer: every angle of the multicam clip under the playhead in a grid, the one shown framed
/// in the accent colour, the one heard marked with a speaker; click one to cut to it at the playhead. Above the
/// grid, which angle's sound plays.
pub fn multicam_viewer(ui: &mut Ui, viewer: &mut MulticamViewer, editor: &mut Editor, frames: &FrameServer, waveforms: &Waveforms) {
    let time = editor.playhead();
    let view = editor.project().clone();
    let Some(clip) = multicam_clip_at_playhead(&view, editor.selection, time) else {
        let rect = ui.available_rect_before_wrap();
        ui.painter().rect_filled(rect, CornerRadius::ZERO, theme::MONITOR);
        ui.painter().text(rect.center(), Align2::CENTER_CENTER, "Put the playhead on a multicam clip to see its angles",
            FontId::proportional(theme::TEXT_SIZE), theme::TEXT_DIM);
        ui.allocate_rect(rect, Sense::hover());
        viewer.textures.clear();
        return;
    };
    let Some(info) = view.nested_sequence(clip.media_id).and_then(|s| s.multicam.clone()) else { return };
    let shown = clip.multicam_angle.unwrap_or(0).max(0) as usize;
    let heard = if info.audio_follows_video { shown } else { info.audio_angle.max(0) as usize };

    // The sound: follows the angle shown, or one angle's always.
    ui.horizontal(|ui| {
        ui.label(RichText::new(icons::GRID).color(theme::TEXT_DIM));
        let name = view.nested_sequence(clip.media_id).map_or(String::new(), |s| s.name.clone());
        ui.label(RichText::new(name).font(theme::bold(theme::TEXT_SIZE)));
        ui.label(RichText::new("· click an angle or press 1–9 to cut to it; Shift+click changes this whole cut").color(theme::TEXT_DIM));
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let current = if info.audio_follows_video { "Follows the angle shown".to_string() }
                else { info.angles.get(heard).map_or("–".into(), |a| a.name.clone()) };
            let mut choice: Option<(usize, bool)> = None;
            egui::ComboBox::from_id_salt("multicam sound").selected_text(current).width(170.0).show_ui(ui, |ui| {
                if ui.selectable_label(info.audio_follows_video, "Follows the angle shown").clicked() { choice = Some((shown, true)); }
                for (i, a) in info.angles.iter().enumerate().filter(|(_, a)| a.audio_track_id.is_some()) {
                    if ui.selectable_label(!info.audio_follows_video && heard == i, &a.name).clicked() { choice = Some((i, false)); }
                }
            });
            ui.label(RichText::new(format!("{} Sound", icons::VOLUME)).color(theme::TEXT_DIM));
            if let Some((angle, follows)) = choice { set_multicam_audio(editor, clip.id, angle, follows); }
        });
    });

    let area = ui.available_rect_before_wrap();
    let whole = ui.input(|i| i.modifiers.shift);
    let clicked = angle_grid(ui, area, viewer, editor, frames, Some(waveforms), &view, &clip, &info, time, shown, heard);
    if let Some(i) = clicked { if whole { set_clip_angle(editor, clip.id, i); } else { switch_angle(editor, i); } }
}

/// The angles of a multicam clip as a grid of pictures in `area`, the shown one framed in the accent colour, the
/// heard one marked, each with its level meter when `waveforms` is given. Gives the angle clicked, if one was.
#[allow(clippy::too_many_arguments)]
pub fn angle_grid(ui: &mut Ui, area: Rect, viewer: &mut MulticamViewer, editor: &Editor, frames: &FrameServer, waveforms: Option<&Waveforms>,
                  view: &Project, clip: &Clip, info: &editor_core::MulticamInfo, time: Time, shown: usize, heard: usize) -> Option<usize> {
    // The grid: as square as it gets, each cell 16:9.
    let n = info.angles.len().max(1);
    let cols = (n as f32).sqrt().ceil() as usize;
    let rows = n.div_ceil(cols);
    ui.painter().rect_filled(area, CornerRadius::ZERO, theme::MONITOR);
    let gap = 4.0;
    let cell_w = ((area.width() - gap * (cols as f32 + 1.0)) / cols as f32).min(((area.height() - gap * (rows as f32 + 1.0)) / rows as f32) * 16.0 / 9.0);
    let cell = Vec2::new(cell_w.max(40.0), cell_w.max(40.0) * 9.0 / 16.0);
    let grid = Vec2::new(cols as f32 * cell.x + (cols as f32 - 1.0) * gap, rows as f32 * cell.y + (rows as f32 - 1.0) * gap);
    let origin = area.center() - grid / 2.0;
    let playing = editor.is_playing();
    let mut clicked = None;
    for (i, angle) in info.angles.iter().enumerate() {
        let (col, row) = (i % cols, i / cols);
        let rect = Rect::from_min_size(origin + Vec2::new(col as f32 * (cell.x + gap), row as f32 * (cell.y + gap)), cell);
        let r = ui.interact(rect, ui.id().with(("angle", i)), Sense::click());
        r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, i == shown, format!("Angle {}: {}", i + 1, angle.name)));
        let r = r.on_hover_text(format!("Cut to {} at the playhead ({})", angle.name, i + 1));
        if r.clicked() { clicked = Some(i); }

        let painter = ui.painter();
        painter.rect_filled(rect, CornerRadius::same(2), Color32::from_rgb(20, 24, 32));
        let source = angle_source(view, clip, i, time)
            .and_then(|(media, t)| view.media_item(media).map(|m| (editor.media_path(m), t)));
        match source.and_then(|(path, t)| picture(ui, viewer, frames, i, &path, t, playing, cell.x)) {
            Some(tex) => {
                let size = tex.size_vec2();
                let fit = (rect.width() / size.x).min(rect.height() / size.y);
                let shown_rect = Rect::from_center_size(rect.center(), size * fit);
                ui.painter().image(tex.id(), shown_rect, Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)), Color32::WHITE);
            }
            None => {
                let what = if angle.video_track_id.is_none() { icons::MUSIC } else { icons::FILM };
                ui.painter().text(rect.center(), Align2::CENTER_CENTER, what, FontId::proportional(28.0), theme::LINE);
            }
        }
        let painter = ui.painter();
        // The number and the name, on a dark band along the bottom.
        let band = Rect::from_min_max(Pos2::new(rect.left(), rect.bottom() - 18.0), rect.max);
        painter.rect_filled(band, CornerRadius::ZERO, Color32::from_black_alpha(160));
        let caption = format!("{}  {}", i + 1, angle.name);
        painter.text(Pos2::new(band.left() + 6.0, band.center().y), Align2::LEFT_CENTER, caption, FontId::proportional(theme::SMALL_SIZE),
            if i == shown { theme::ACCENT } else { theme::TEXT });
        // A level meter down the cell's right edge, for the angles that have sound.
        if let Some(level) = waveforms.and_then(|w| angle_level(view, editor, w, clip, i, time)) {
            let meter = Rect::from_min_max(Pos2::new(rect.right() - 7.0, rect.top() + 3.0), Pos2::new(rect.right() - 3.0, band.top() - 3.0));
            painter.rect_filled(meter, CornerRadius::same(1), Color32::from_black_alpha(150));
            let lit = Rect::from_min_max(Pos2::new(meter.left(), meter.bottom() - meter.height() * level), meter.max);
            let colour = if level > 0.92 { theme::DANGER } else if level > 0.75 { theme::AMBER } else { Color32::from_rgb(110, 210, 130) };
            painter.rect_filled(lit, CornerRadius::same(1), colour);
        }
        if i == heard && angle.audio_track_id.is_some() {
            painter.text(Pos2::new(band.right() - 6.0, band.center().y), Align2::RIGHT_CENTER, icons::VOLUME,
                FontId::proportional(theme::SMALL_SIZE), theme::AMBER);
        }
        let (stroke, colour) = if i == shown { (2.0_f32, theme::ACCENT) } else if r.hovered() { (1.0, theme::TEXT_DIM) } else { (1.0, theme::LINE) };
        painter.rect_stroke(rect, CornerRadius::same(2), Stroke::new(stroke, colour), egui::StrokeKind::Inside);
    }
    ui.allocate_rect(area, Sense::hover());
    viewer.textures.retain(|&i, _| i < info.angles.len());
    clicked
}

/// An angle's picture as a texture (the newest the decoder has), made again only when the picture changed.
#[allow(clippy::too_many_arguments)]
fn picture(ui: &Ui, viewer: &mut MulticamViewer, frames: &FrameServer, angle: usize, path: &Path, t: Time, playing: bool, width: f32)
    -> Option<TextureHandle> {
    let frame = frames.frame(path, t, playing, (width * ui.ctx().pixels_per_point()).ceil() as u32)?;
    let ptr = Arc::as_ptr(&frame);
    if let Some((tex, was)) = viewer.textures.get(&angle) {
        if *was == ptr { return Some(tex.clone()); }
    }
    let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
    let tex = match viewer.textures.remove(&angle) {
        Some((mut tex, _)) => { tex.set(image, TextureOptions::LINEAR); tex }
        None => ui.ctx().load_texture(format!("angle {angle}"), image, TextureOptions::LINEAR),
    };
    viewer.textures.insert(angle, (tex.clone(), ptr));
    Some(tex)
}

// MARK: Creating

/// How the "Create multicam" window lines the files up.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum SyncChoice {
    /// All start together.
    #[default]
    Start,
    /// By each file's sound: found by listening (analysis/sound_sync.rs), in the background.
    Sound,
    /// By each file's start timecode, typed in.
    Timecode,
    /// By the same moment (a clap) in each file, typed in as a time of the file.
    SyncPoints,
}

/// Whether there is a file a multicam sequence can be made of.
pub fn can_create_multicam(editor: &Editor) -> bool {
    editor.project().media.iter().any(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
}

/// Reads "HH:MM:SS:FF" (";" for drop frame is read the same), "MM:SS:FF", or seconds ("12.5"), as a time on the
/// project's frames. None when it isn't one.
pub fn parse_timecode(text: &str, rate: FrameRate) -> Option<Time> {
    let text = text.trim();
    if text.is_empty() { return Some(Time::ZERO); }
    if !text.contains([':', ';']) {
        let seconds: f64 = text.parse().ok().filter(|s: &f64| s.is_finite() && *s >= 0.0)?;
        return Some(rate.snap(Time::seconds(seconds)));
    }
    let parts: Vec<i64> = text.split([':', ';']).map(|p| p.trim().parse::<i64>().ok().filter(|n| *n >= 0)).collect::<Option<_>>()?;
    let per = (rate.per_second().round() as i64).max(1);
    let (h, m, s, f) = match parts.as_slice() {
        [h, m, s, f] => (*h, *m, *s, *f),
        [m, s, f] => (0, *m, *s, *f),
        _ => return None,
    };
    if m >= 60 || s >= 60 || f >= per { return None; }
    Some(Time(((h * 3600 + m * 60 + s) * per + f) * rate.frame().0))
}

/// The "Create multicam" window: the project's video and sound files to tick (in the order of the angles), how to
/// line them up, a name, and whether to put the new multicam clip on the timeline at the playhead.
#[derive(Default)]
pub struct MulticamDialog {
    pub open: bool,
    /// Ticked files, in the order ticked: angle 1 first.
    chosen: Vec<Id>,
    sync: SyncChoice,
    /// What was typed for each file (timecode or sync point).
    times: HashMap<Id, String>,
    name: String,
    /// Don't put it on the timeline (it is in the media list either way).
    leave_off_timeline: bool,
    problem: Option<String>,
    /// The sound being lined up, for "Sync by sound", and the name it is for.
    listening: super::analysis_jobs::JobSlot<Vec<Option<editor_core::audio_sync::AudioSyncResult>>>,
}

impl MulticamDialog {
    /// Opens the window; `chosen` are ticked to start with (e.g. the media selected in the bin).
    pub fn open(&mut self, chosen: &[Id]) {
        *self = MulticamDialog { open: true, chosen: chosen.to_vec(), ..Default::default() };
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.open { return; }
        let mut open = self.open;
        let mut create = false;
        let mut cancel = false;
        egui::Window::new("Create multicam").open(&mut open).collapsible(false).resizable(false).default_width(460.0)
            .anchor(Align2::CENTER_CENTER, Vec2::ZERO).show(ctx, |ui| {
            let p = editor.project();
            let rate = p.settings.frame_rate;
            ui.label(RichText::new("Tick the recordings of the same moment, angle 1 first.").color(theme::TEXT_DIM));
            ui.add_space(4.0);
            widgets::section(ui, "Line them up by");
            ui.horizontal(|ui| {
                ui.radio_value(&mut self.sync, SyncChoice::Start, "Their starts");
                ui.radio_value(&mut self.sync, SyncChoice::Sound, "Sync by sound");
                ui.radio_value(&mut self.sync, SyncChoice::Timecode, "Timecode");
                ui.radio_value(&mut self.sync, SyncChoice::SyncPoints, "Sync points");
            });
            let hint = match self.sync {
                SyncChoice::Start => "Every file starts at the same time.",
                SyncChoice::Sound => "Listens to every file's sound and lines up the same moment in each (angle 1 is the reference).",
                SyncChoice::Timecode => "Type each file's start timecode (HH:MM:SS:FF).",
                SyncChoice::SyncPoints => "Type when the same moment (a clap) happens in each file.",
            };
            ui.label(RichText::new(hint).small().color(theme::TEXT_DIM));
            widgets::section(ui, "Files");
            let files: Vec<(Id, String, MediaKind, Time)> = p.media.iter().filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
                .map(|m| (m.id, m.name.clone(), m.kind, m.duration)).collect();
            if files.is_empty() { ui.label(RichText::new("Import video or sound files first.").color(theme::TEXT_DIM)); }
            egui::ScrollArea::vertical().max_height(260.0).show(ui, |ui| {
                egui::Grid::new("multicam files").num_columns(4).spacing([8.0, 4.0]).show(ui, |ui| {
                    for (id, name, kind, duration) in &files {
                        let place = self.chosen.iter().position(|c| c == id);
                        let mut on = place.is_some();
                        let label = match place { Some(n) => format!("{}  {name}", n + 1), None => format!("    {name}") };
                        if ui.checkbox(&mut on, label).changed() {
                            if on { self.chosen.push(*id) } else { self.chosen.retain(|c| c != id) }
                        }
                        let icon = if *kind == MediaKind::Audio { icons::MUSIC } else { icons::FILM };
                        ui.label(RichText::new(icon).color(theme::TEXT_DIM));
                        ui.label(RichText::new(crate::ui::widgets::time_text(rate, *duration)).monospace().small().color(theme::TEXT_DIM));
                        if matches!(self.sync, SyncChoice::Timecode | SyncChoice::SyncPoints) && on {
                            let text = self.times.entry(*id).or_insert_with(|| "00:00:00:00".into());
                            let ok = parse_timecode(text, rate).is_some();
                            let field = egui::TextEdit::singleline(text).desired_width(96.0).font(egui::TextStyle::Monospace)
                                .text_color(if ok { theme::TEXT } else { theme::DANGER });
                            ui.add(field).on_hover_text(if self.sync == SyncChoice::Timecode { "The file's start timecode" } else { "When the sync moment is, in the file" });
                        } else {
                            ui.label("");
                        }
                        ui.end_row();
                    }
                });
            });
            widgets::section(ui, "Name");
            let placeholder = format!("Multicam {}", p.nested.iter().filter(|s| s.multicam.is_some()).count() + 1);
            ui.add(egui::TextEdit::singleline(&mut self.name).hint_text(placeholder).desired_width(f32::INFINITY));
            let mut on_timeline = !self.leave_off_timeline;
            ui.checkbox(&mut on_timeline, "Put it on the timeline at the playhead");
            self.leave_off_timeline = !on_timeline;
            if let Some(problem) = &self.problem { ui.label(RichText::new(problem).color(theme::DANGER)); }
            self.listening.progress_ui(ui);
            ui.add_space(6.0);
            ui.allocate_ui_with_layout(Vec2::new(ui.available_width(), theme::CONTROL), egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let label = format!("Create multicam of {} angle{}", self.chosen.len(), if self.chosen.len() == 1 { "" } else { "s" });
                let idle = !self.listening.is_running();
                if widgets::accent_button(ui, "Create", &label, !self.chosen.is_empty() && idle).clicked() { create = true; }
                if widgets::plain_button(ui, "Cancel", "Close without making anything", true).clicked() { cancel = true; }
            });
        });
        if create { self.create(editor); }
        self.poll_listening(editor);
        self.open = open && !cancel && self.open;
    }

    /// Makes the sequence (and its clip at the playhead) as one undo step; closes the window when it worked.
    fn create(&mut self, editor: &mut Editor) {
        let rate = editor.project().settings.frame_rate;
        let times: Option<Vec<Time>> = self.chosen.iter()
            .map(|id| parse_timecode(self.times.get(id).map_or("", String::as_str), rate)).collect();
        let sync = match (self.sync, times) {
            (SyncChoice::Start, _) => MulticamSync::Start,
            (SyncChoice::Sound, _) => { self.listen(editor); return; }
            (SyncChoice::Timecode, Some(t)) => MulticamSync::Timecode(t),
            (SyncChoice::SyncPoints, Some(t)) => MulticamSync::SyncPoints(t),
            (_, None) => {
                self.problem = Some("A time isn't readable: type HH:MM:SS:FF or seconds.".into());
                return;
            }
        };
        self.make(editor, sync);
    }

    /// Starts reading every ticked file's sound in the background; `poll_listening` makes the multicam when done.
    fn listen(&mut self, editor: &Editor) {
        self.problem = None;
        let recordings: Option<Vec<crate::analysis::sound_sync::Recording>> = self.chosen.iter().map(|id| {
            let item = editor.project().media_item(*id)?;
            Some(crate::analysis::sound_sync::Recording { path: editor.media_path(item), length: item.duration })
        }).collect();
        match recordings {
            Some(r) if r.len() > 1 => self.listening.start("Listening…", crate::analysis::sound_sync::find_offsets(r, None)),
            _ => self.problem = Some("Tick at least two files to line up by their sound.".into()),
        }
    }

    /// How far the sound lining-up has got, while it runs (for the status bar).
    pub fn listening_progress(&self) -> Option<f64> { self.listening.progress() }

    fn poll_listening(&mut self, editor: &mut Editor) {
        match self.listening.poll() {
            Some(super::analysis_jobs::Finished::Done(results)) => match crate::analysis::sound_sync::multicam_sync(&results) {
                Some(sync) => self.make(editor, sync),
                None => self.problem = Some("Couldn't line up every file by its sound: use timecode or sync points for the others.".into()),
            },
            Some(super::analysis_jobs::Finished::Failed(why)) => self.problem = Some(why),
            _ => {}
        }
    }

    fn make(&mut self, editor: &mut Editor, sync: MulticamSync) {
        let rate = editor.project().settings.frame_rate;
        let name = Some(self.name.trim()).filter(|n| !n.is_empty()).map(String::from);
        let ids = self.chosen.clone();
        let place = !self.leave_off_timeline;
        let at = rate.snap(editor.playhead()).max(Time::ZERO);
        let mut placed = None;
        let done = editor.edit("Create multicam", |p| {
            let id = p.create_multicam(&ids, &sync, name.as_deref())?;
            if place {
                if let Some(track) = p.track_for(MediaKind::Sequence) {
                    placed = Some(p.insert(id, track, at, PlaceMode::NearestFree, true)?.id);
                }
            }
            Ok(id)
        });
        if done {
            if placed.is_some() { editor.selection = placed; }
            self.open = false;
        } else {
            self.problem = Some("Couldn't make a multicam sequence of these files.".into());
        }
    }
}

/// For the build's screenshot (the demo project): a multicam sequence of the demo's video files after the end of
/// the timeline, the playhead in it and angle 2 switched to there. Gives whether it worked.
pub fn set_up_demo(editor: &mut Editor) -> bool {
    let videos: Vec<Id> = editor.project().media.iter().filter(|m| m.kind == MediaKind::Video).map(|m| m.id).collect();
    if videos.is_empty() { return false; }
    let at = editor.project().duration();
    let mut placed = None;
    let done = editor.edit("Demo", |p| {
        let id = p.create_multicam(&videos, &MulticamSync::Start, Some("Interview"))?;
        let track = p.track_for(MediaKind::Sequence).ok_or(editor_core::EditError::NoSuchTrack)?;
        placed = Some(p.insert(id, track, at, PlaceMode::NearestFree, true)?.id);
        Ok(())
    });
    if !done { return false; }
    editor.selection = placed;
    editor.seek(at + Time::seconds(2.0));
    switch_angle(editor, 1.min(videos.len() - 1));
    editor.seek(at + Time::seconds(3.0));
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::MediaItem;

    #[test]
    fn timecodes_read_back() {
        let rate = FrameRate::FPS30;
        assert_eq!(parse_timecode("", rate), Some(Time::ZERO));
        let t = parse_timecode("00:01:02:15", rate).unwrap();
        assert_eq!(rate.timecode(t), "00:01:02:15");
        assert_eq!(parse_timecode("01:02:15", rate), Some(t));
        assert_eq!(parse_timecode("00:00:00:30", rate), None);
        assert_eq!(parse_timecode("abc", rate), None);
        assert_eq!(parse_timecode("2", rate), Some(Time::seconds(2.0)));
    }

    fn video(name: &str) -> MediaItem {
        MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Video, file_name: format!("{name}.mp4"),
            duration: Time::seconds(20.0), width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() }
    }

    #[test]
    fn finds_and_switches_the_clip_under_the_playhead() {
        let mut p = Project::new("Test");
        let (a, b) = (video("A"), video("B"));
        p.media.extend([a.clone(), b.clone()]);
        let seq = p.create_multicam(&[a.id, b.id], &MulticamSync::Start, None).unwrap();
        let track = p.track_for(MediaKind::Sequence).unwrap();
        let clip = p.insert(seq, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        assert_eq!(multicam_angles(&p, &clip), vec!["Angle 1".to_string(), "Angle 2".to_string()]);
        let found = multicam_clip_at_playhead(&p, None, Time::seconds(5.0)).unwrap();
        assert_eq!(found.id, clip.id);
        assert_eq!(angle_source(&p, &found, 1, Time::seconds(5.0)).map(|s| s.0), Some(b.id));
        let shown = p.switch_angle(clip.id, 1, Time::seconds(5.0)).unwrap();
        assert_eq!(p.clip(shown).unwrap().multicam_angle, Some(1));
        assert!(multicam_clip_at_playhead(&p, None, Time::seconds(30.0)).is_none());
    }

    #[test]
    fn flattening_leaves_plain_clips_of_the_angles_shown() {
        let mut p = Project::new("Test");
        let (a, b) = (video("A"), video("B"));
        p.media.extend([a.clone(), b.clone()]);
        let seq = p.create_multicam(&[a.id, b.id], &MulticamSync::Start, None).unwrap();
        let track = p.track_for(MediaKind::Sequence).unwrap();
        let clip = p.insert(seq, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        p.switch_angle(clip.id, 1, Time::seconds(5.0)).unwrap();
        flatten_in(&mut p, seq).unwrap();
        let clips: Vec<&Clip> = p.tracks.iter().flat_map(|t| &t.clips).collect();
        assert!(clips.iter().all(|c| c.media_id != seq), "no compound clip is left");
        // First half angle A, second half angle B, each on picture tracks.
        let first: Vec<_> = clips.iter().filter(|c| c.start < Time::seconds(5.0) && c.media_id == a.id).collect();
        let second: Vec<_> = clips.iter().filter(|c| c.start >= Time::seconds(5.0) && c.media_id == b.id).collect();
        assert!(!first.is_empty() && !second.is_empty());
        assert!(!clips.iter().any(|c| c.start < Time::seconds(5.0) && c.media_id == b.id));
        assert!(p.problems().is_empty(), "{:?}", p.problems());
    }
}
