//! "Remix music…" on the Clip menu, as the iPad's Remix (EditorModel+Remix.swift): a music clip made a chosen
//! length by cutting the song and joining it again where it sounds the same, so it ends naturally where the video
//! ends (a longer target plays sections again). The window asks where the music should end and how the pieces are
//! joined, works the remix out in the background (the beats are the file's own, found first when it has none and
//! then kept on it), shows where the song is cut and joined, and puts it in as one undo step ("Remix music").
//! The rules are editor_core::music_remix.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::job::{AnalysisError, Job};
use crate::analysis::sound_signal::read_file_signal;
use crate::editor::Editor;
use editor_core::beats::{self, BeatGrid, BeatSettings};
use editor_core::music_remix::{plan_remix, MusicRemixCrossfade, MusicRemixPlan, MusicRemixSettings, MusicRemixTarget};
use editor_core::{Id, Time, TimeRange};
use egui::{Align2, Color32, CornerRadius, FontId, Pos2, Rect, RichText, Sense, Stroke, Vec2};

/// Where the remix should end, as the window offers it.
#[derive(Clone, Copy, Debug, PartialEq)]
enum End {
    Video,
    Playhead,
    Marks,
    /// This many seconds long.
    Length(f64),
    /// Where a music clip's end was dragged on the timeline (with "Remix when trimming music").
    At(Time),
}

impl End {
    fn title(self) -> &'static str {
        match self {
            End::Video => "End of the video",
            End::Playhead => "The playhead",
            End::Marks => "In and out marks",
            End::Length(_) => "A length",
            End::At(_) => "Where you dragged",
        }
    }
}

/// What a worked-out remix was made for: it is only put in while these still hold.
#[derive(Clone, Debug, PartialEq)]
struct Made {
    clip: Id,
    range: TimeRange,
    settings: MusicRemixSettings,
}

pub struct RemixDialog {
    clip: Option<Id>,
    end: End,
    settings: MusicRemixSettings,
    job: JobSlot<(MusicRemixPlan, Option<BeatGrid>)>,
    running_for: Option<Made>,
    plan: Option<(Made, MusicRemixPlan, Option<BeatGrid>)>,
    /// Put the remix in as soon as it is worked out.
    then_apply: bool,
}

impl Default for RemixDialog {
    fn default() -> Self {
        RemixDialog { clip: None, end: End::Video, settings: MusicRemixSettings::default(), job: JobSlot::default(),
                      running_for: None, plan: None, then_apply: false }
    }
}

impl RemixDialog {
    pub fn is_open(&self) -> bool { self.clip.is_some() }
    pub fn is_running(&self) -> bool { self.job.is_running() }

    /// The selected clip (or a video's linked sound), when it is music a remix can work on.
    pub fn remixable(editor: &Editor) -> Option<Id> {
        let id = editor.selection?;
        let p = editor.project();
        let sound = p.clip(id).and_then(|c| p.linked_sound(c)).map(|c| c.id);
        [Some(id), sound].into_iter().flatten().find(|&c| p.music_remix_source(c).is_ok())
    }

    pub fn open(&mut self, editor: &mut Editor) {
        match Self::remixable(editor) {
            Some(id) => {
                self.clip = Some(id);
                self.plan = None;
            }
            None => editor.show_message("Select a music clip on an audio track to remix."),
        }
    }

    /// From the timeline: the clip's end was dragged to `end` with "Remix when trimming music". The window opens
    /// on it, works the remix out and puts it in straight away.
    pub fn remix_to(&mut self, editor: &mut Editor, clip: Id, end: Time) {
        if self.job.is_running() { editor.show_message("A remix is already being worked out."); return; }
        self.clip = Some(clip);
        self.end = End::At(end);
        self.plan = None;
        let range = match editor.project().music_remix_range(clip, MusicRemixTarget::EndingAt(end)) {
            Ok(r) => r,
            Err(e) => { editor.show_message(e.to_string()); return; }
        };
        self.then_apply = true;
        self.start(editor, Made { clip, range, settings: self.settings });
    }

    fn target(&self, editor: &Editor) -> MusicRemixTarget {
        match self.end {
            End::Video => MusicRemixTarget::VideoEnd,
            End::Playhead => MusicRemixTarget::EndingAt(editor.playhead()),
            End::Marks => MusicRemixTarget::Marks,
            End::Length(s) => MusicRemixTarget::Duration(Time::seconds(s.max(0.0))),
            End::At(t) => MusicRemixTarget::EndingAt(t),
        }
    }

    /// Works the remix out in the background: the song read at the analysis rate, its beats (the file's own, or
    /// found now), then the plan.
    fn start(&mut self, editor: &Editor, made: Made) {
        let p = editor.project();
        let Ok(source) = p.music_remix_source(made.clip) else { return };
        let Some(item) = p.media_item(source.media_id).cloned() else { return };
        let path = editor.media_path(&item);
        let known = item.beat_grid();
        let (length, target, settings) = (item.duration, made.range.duration, made.settings);
        let job = Job::spawn("remix", move |cancel, progress| {
            let signal = read_file_signal(&path, length, cancel, &mut |f| progress(0.4 * f))?;
            cancel.check()?;
            let found = if known.is_some() { None } else { beats::analyze(&signal, &BeatSettings::default()) };
            let grid = known.as_ref().or(found.as_ref());
            let plan = plan_remix(&signal, grid, target, &settings, &mut |f| progress(0.4 + 0.6 * f), &|| cancel.is_cancelled())
                .map_err(|e| if cancel.is_cancelled() { AnalysisError::Cancelled } else { AnalysisError::Failed(e.to_string()) })?;
            Ok((plan, found))
        });
        self.job.start("Working out the remix…", job);
        self.running_for = Some(made);
    }

    fn poll(&mut self, editor: &mut Editor) {
        let Some(done) = self.job.poll() else { return };
        let Some(made) = self.running_for.take() else { return };
        match done {
            Finished::Done((plan, found)) => {
                self.plan = Some((made, plan, found));
                if std::mem::take(&mut self.then_apply) { self.apply(editor); }
            }
            Finished::Failed(why) => { self.then_apply = false; editor.show_message(why) }
            Finished::Cancelled => self.then_apply = false,
        }
    }

    /// Puts the worked-out remix in: one undo step, the beats found kept on the file.
    fn apply(&mut self, editor: &mut Editor) {
        let Some((made, plan, found)) = self.plan.clone() else { return };
        let (clip, start, crossfade) = (made.clip, Some(made.range.start), made.settings.crossfade);
        let mut failed = None;
        let mut pieces = vec![];
        editor.edit("Remix music", |p| {
            if let (Some(grid), Some(media)) = (&found, plan.media_id.or_else(|| p.clip(clip).map(|c| c.media_id))) {
                p.set_beat_grid(Some(grid), media)?;
            }
            match p.apply_music_remix(&plan, clip, start, crossfade) {
                Ok(ids) => { pieces = ids; Ok(()) }
                Err(editor_core::music_remix::MusicRemixError::Edit(e)) => Err(e),
                Err(e) => { failed = Some(e.to_string()); Err(editor_core::EditError::OutOfRange) }
            }
        });
        if let Some(why) = failed { editor.show_message(why); return; }
        if let Some(&first) = pieces.first() {
            editor.selection = Some(first);
            self.clip = Some(first);
        }
        self.plan = None;
    }

    /// Every frame: a finished remix is taken in, the window drawn.
    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        self.poll(editor);
        let Some(clip) = self.clip else { return };
        if editor.project().clip(clip).is_none() { self.clip = None; self.job.cancel(); return; }
        let (mut open, mut close) = (true, false);
        let mut action: Option<bool> = None;
        let range = editor.project().music_remix_range(clip, self.target(editor));
        let made = range.as_ref().ok().map(|&range| Made { clip, range, settings: self.settings });
        let rate = editor.project().settings.frame_rate;
        egui::Window::new("Remix music").open(&mut open).collapsible(false).resizable(false)
            .anchor(Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
                ui.set_width(480.0);
                let name = editor.project().clip(clip).and_then(|c| editor.project().media_item(c.media_id)).map(|m| m.name.clone()).unwrap_or_default();
                widgets::dialog_intro(ui, &format!("Makes \u{201c}{name}\u{201d} the length you need by cutting the song and joining it again where it sounds the same, so it ends naturally."));
                widgets::dialog_heading(ui, "Length");
                widgets::dialog_row(ui, "End at", |ui| {
                    let mut end = self.end;
                    egui::ComboBox::from_id_salt("remix end").selected_text(end.title()).width(170.0).show_ui(ui, |ui| {
                        for e in [End::Video, End::Playhead, End::Marks] { ui.selectable_value(&mut end, e, e.title()); }
                        let length = match self.end { End::Length(s) => s, _ => made.as_ref().map_or(30.0, |m| m.range.duration.as_seconds()) };
                        ui.selectable_value(&mut end, End::Length(length), "A length");
                    });
                    if let End::Length(mut s) = end {
                        widgets::scrub(ui, egui::DragValue::new(&mut s).range(1.0..=3600.0).speed(0.5).suffix(" s").max_decimals(1));
                        end = End::Length(s);
                    }
                    self.end = end;
                });
                match &range {
                    Ok(r) => widgets::dialog_hint(ui, &format!("From {} to {}: {} long.", rate.timecode(r.start), rate.timecode(r.end()), seconds(r.duration))),
                    Err(e) => { ui.horizontal_top(|ui| {
                        ui.add_space(widgets::NAME_WIDTH + ui.spacing().item_spacing.x);
                        ui.label(RichText::new(e.to_string()).color(theme::AMBER).size(theme::SMALL_SIZE));
                    }); }
                };
                widgets::dialog_heading(ui, "Joins");
                widgets::dialog_row(ui, "Join with", |ui| {
                    let c = &mut self.settings.crossfade;
                    for (v, t) in [(MusicRemixCrossfade::None, "Cut"), (MusicRemixCrossfade::Short, "Short fade"), (MusicRemixCrossfade::Beat, "One beat")] {
                        ui.selectable_value(c, v, t);
                    }
                });
                widgets::dialog_row(ui, "Keep the first", |ui| {
                    widgets::scrub(ui, egui::DragValue::new(&mut self.settings.keep_intro_bars).range(0..=16).suffix(" bars"));
                });
                widgets::dialog_row(ui, "Keep the last", |ui| {
                    widgets::scrub(ui, egui::DragValue::new(&mut self.settings.keep_outro_bars).range(0..=16).suffix(" bars"));
                });
                widgets::dialog_row(ui, "Silence", |ui| { ui.checkbox(&mut self.settings.trim_silence, "Leave out the start and end of the song"); });
                if let Some((m, plan, _)) = &self.plan {
                    widgets::dialog_heading(ui, "Plan");
                    if Some(m) == made.as_ref() { plan_view(ui, plan); } else {
                        widgets::dialog_hint(ui, "The settings changed: work it out again to see the remix.");
                    }
                }
                self.job.progress_ui(ui);
                let idle = !self.job.is_running();
                let fresh = self.plan.as_ref().is_some_and(|(m, _, _)| Some(m) == made.as_ref());
                let buttons = widgets::dialog_buttons(ui, |ui| {
                    if widgets::plain_button(ui, "Show the cuts first", "Work the remix out and show where the song is cut", idle && made.is_some() && !fresh).clicked() {
                        action = Some(false);
                    }
                }, "Close", Some(("Remix", idle && made.is_some())));
                if buttons.primary { action = Some(true); }
                if buttons.cancel { close = true; }
            });
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        match (action, made) {
            (Some(true), Some(made)) if self.plan.as_ref().is_some_and(|(m, _, _)| *m == made) => self.apply(editor),
            (Some(apply), Some(made)) => { self.then_apply = apply; self.start(editor, made); }
            _ => {}
        }
        if !open { self.job.cancel(); self.clip = None; self.plan = None; }
    }

    /// For the build's screenshot ("remix"): the window open on the demo's music with a made-up plan.
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        let Some(music) = editor.project().tracks.iter().filter(|t| t.kind == editor_core::TrackKind::Audio)
            .flat_map(|t| &t.clips).find(|c| editor.project().music_remix_source(c.id).is_ok()).map(|c| c.id) else { return };
        editor.selection = Some(music);
        self.clip = Some(music);
        let Ok(range) = editor.project().music_remix_range(music, MusicRemixTarget::VideoEnd) else { return };
        let s = Time::seconds;
        let seg = |a: f64, b: f64| editor_core::music_remix::MusicRemixSegment { source_start: s(a), source_end: s(b) };
        let jump = |from: f64, to: f64, similarity: f64| editor_core::music_remix::MusicRemixJump {
            from: s(from), to: s(to), similarity, on_downbeat: true, keeps_bar: true,
        };
        let plan = MusicRemixPlan {
            media_id: None, segments: vec![seg(0.0, 6.4), seg(3.2, 7.8)], jumps: vec![jump(6.4, 3.2, 0.91)],
            target: range.duration, duration: range.duration, beat: s(0.4), within_tolerance: true, song_range: TimeRange::new(s(0.0), s(8.0)),
        };
        self.plan = Some((Made { clip: music, range, settings: self.settings }, plan, None));
    }
}

fn seconds(t: Time) -> String { format!("{:.1} s", t.as_seconds()) }

fn minutes(t: Time) -> String {
    let s = t.as_seconds().max(0.0);
    format!("{}:{:04.1}", (s / 60.0).floor() as i64, s % 60.0)
}

/// The song as it is above, the remix below: each piece of the remix in its own colour, where it comes from in the
/// song lit the same; then the joins with how alike the two places sound.
fn plan_view(ui: &mut egui::Ui, plan: &MusicRemixPlan) {
    const COLOURS: [Color32; 4] = [Color32::from_rgb(86, 156, 214), Color32::from_rgb(214, 160, 86), Color32::from_rgb(118, 196, 120), Color32::from_rgb(196, 120, 196)];
    let width = ui.available_width();
    let (rect, _) = ui.allocate_exact_size(Vec2::new(width, 64.0), Sense::hover());
    let painter = ui.painter();
    let song = plan.song_range;
    let song_bar = Rect::from_min_size(Pos2::new(rect.left(), rect.top() + 12.0), Vec2::new(width, 14.0));
    let mix_bar = Rect::from_min_size(Pos2::new(rect.left(), rect.top() + 44.0), Vec2::new(width, 14.0));
    painter.text(Pos2::new(rect.left(), rect.top()), Align2::LEFT_TOP, "The song", FontId::proportional(theme::SMALL_SIZE - 1.0), *theme::TEXT_DIM);
    painter.text(Pos2::new(rect.left(), rect.top() + 32.0), Align2::LEFT_TOP, "The remix", FontId::proportional(theme::SMALL_SIZE - 1.0), *theme::TEXT_DIM);
    painter.rect_filled(song_bar, CornerRadius::same(2), theme::BG);
    painter.rect_filled(mix_bar, CornerRadius::same(2), theme::BG);
    let x_song = |t: Time| song_bar.left() + width * ((t - song.start).0 as f32 / song.duration.0.max(1) as f32).clamp(0.0, 1.0);
    let total: i64 = plan.segments.iter().map(|s| s.duration().0).sum::<i64>().max(1);
    let mut at = 0i64;
    for (i, seg) in plan.segments.iter().enumerate() {
        let colour = COLOURS[i % COLOURS.len()];
        let lit = Rect::from_x_y_ranges(x_song(seg.source_start)..=x_song(seg.source_end), song_bar.y_range());
        painter.rect_filled(lit, CornerRadius::ZERO, colour.gamma_multiply(0.8));
        let a = mix_bar.left() + width * at as f32 / total as f32;
        at += seg.duration().0;
        let b = mix_bar.left() + width * at as f32 / total as f32;
        painter.rect_filled(Rect::from_x_y_ranges(a..=b, mix_bar.y_range()), CornerRadius::ZERO, colour);
        if i > 0 { painter.line_segment([Pos2::new(a, mix_bar.top() - 2.0), Pos2::new(a, mix_bar.bottom() + 2.0)], Stroke::new(2.0_f32, Color32::WHITE)); }
    }
    let summary = format!("{} long, {} {}{}", seconds(plan.duration), plan.jumps.len(), if plan.jumps.len() == 1 { "join" } else { "joins" },
        if plan.extends() { ", playing parts again" } else { "" });
    ui.label(RichText::new(summary).size(theme::SMALL_SIZE));
    if !plan.within_tolerance {
        ui.label(RichText::new(format!("It ends {} from where you asked: the nearest the song's beats allow.", seconds(Time(plan.error().0.abs()))))
            .color(theme::AMBER).size(theme::SMALL_SIZE));
    }
    for (i, j) in plan.jumps.iter().enumerate().take(6) {
        ui.label(RichText::new(format!("Join {}: from {} to {}, {:.0}% alike", i + 1, minutes(j.from), minutes(j.to), j.similarity * 100.0))
            .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_dragged_end_starts_a_remix_that_goes_straight_in() {
        let project = crate::store::demo_project().unwrap();
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let music = editor.project().tracks.iter().filter(|t| t.kind == editor_core::TrackKind::Audio)
            .flat_map(|t| &t.clips).find(|c| editor.project().music_remix_source(c.id).is_ok()).map(|c| (c.id, c.start)).unwrap();
        let mut dialog = RemixDialog::default();
        // Before the music starts: nothing to fit, nothing started.
        dialog.remix_to(&mut editor, music.0, music.1);
        assert!(!dialog.is_running());
        // Past its end: worked out in the background, then put in.
        dialog.remix_to(&mut editor, music.0, music.1 + Time::seconds(30.0));
        assert!(dialog.is_open() && dialog.is_running() && dialog.then_apply);
        assert_eq!(dialog.end, End::At(music.1 + Time::seconds(30.0)));
        dialog.job.cancel();
    }

    #[test]
    fn a_worked_out_remix_goes_in_as_one_undo_step() {
        let project = crate::store::demo_project().unwrap();
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut dialog = RemixDialog::default();
        dialog.set_up_demo(&mut editor);
        assert!(dialog.is_open() && dialog.plan.is_some());
        let before = editor.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        dialog.apply(&mut editor);
        assert_eq!(editor.undo_name(), Some("Remix music"));
        let after = editor.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        assert_eq!(after, before + 1, "the music became two pieces");
        assert!(editor.project().problems().is_empty(), "{:?}", editor.project().problems());
        editor.undo();
        assert_eq!(editor.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before);
    }
}
