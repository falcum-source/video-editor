//! Clip → Fit music to length…, as the iPad's Remix: the selected music is cut and rejoined where it sounds the same,
//! so it is as long as asked (the video's end, the in and out marks, or a length) and ends where the song does.
//! The song is read and planned in the background (the core's `plan_remix`); the result goes in as one undo step.

use super::analysis_jobs::{Finished, JobSlot};
use super::widgets;
use crate::analysis::job::Job;
use crate::analysis::sound_signal::read_file_signal;
use crate::editor::Editor;
use editor_core::music_remix::{MusicRemixCrossfade, MusicRemixPlan, MusicRemixSettings, MusicRemixTarget};
use editor_core::{Id, MediaKind, Time, TimeRange, TrackKind};

#[derive(Clone, Copy, Debug, PartialEq)]
enum Goal { VideoEnd, Marks, Length }

#[derive(Clone, Copy, Debug)]
struct Ask {
    clip: Id,
    goal: Goal,
    seconds: f64,
    settings: MusicRemixSettings,
}

#[derive(Default)]
pub struct RemixPanel {
    window: Option<Ask>,
    job: JobSlot<Result<MusicRemixPlan, String>>,
    /// What the running job was started for, and where its result goes.
    running: Option<(Ask, TimeRange)>,
}

impl RemixPanel {
    pub fn can(&self, editor: &Editor) -> bool {
        editor.selected_clip().is_some_and(|c| editor.project().music_remix_source(c.id).is_ok()) && !self.job.is_running()
    }

    pub fn open(&mut self, editor: &Editor) {
        let Some(clip) = editor.selected_clip() else { return };
        let p = editor.project();
        let has_video = p.tracks.iter().any(|t| t.kind == TrackKind::Video && !t.clips.is_empty());
        let goal = if has_video { Goal::VideoEnd } else { Goal::Length };
        self.window = Some(Ask { clip: clip.id, goal, seconds: 60.0, settings: MusicRemixSettings::default() });
    }

    pub fn close(&mut self) { self.window = None; }

    pub fn busy(&self) -> Option<f64> { self.job.progress() }

    fn target(goal: Goal, seconds: f64) -> MusicRemixTarget {
        match goal {
            Goal::VideoEnd => MusicRemixTarget::VideoEnd,
            Goal::Marks => MusicRemixTarget::Marks,
            Goal::Length => MusicRemixTarget::Duration(Time::seconds(seconds)),
        }
    }

    fn start(&mut self, editor: &mut Editor, ask: Ask) {
        let p = editor.project();
        let range = match p.music_remix_range(ask.clip, Self::target(ask.goal, ask.seconds)) {
            Ok(r) => r,
            Err(e) => { editor.show_message(e.to_string()); return; }
        };
        let Some(source) = p.music_remix_source(ask.clip).ok() else { return };
        let Some(item) = p.media_item(source.media_id).cloned().filter(|m| matches!(m.kind, MediaKind::Audio | MediaKind::Video)) else { return };
        let grid = item.beat_grid();
        let path = editor.media_path(&item);
        let (length, settings, target) = (item.duration, ask.settings, range.duration);
        let job = Job::spawn("remix", move |cancel, progress| {
            let signal = read_file_signal(&path, length, cancel, &mut |f| progress(0.3 * f))?;
            cancel.check()?;
            let plan = editor_core::music_remix::plan_remix(&signal, grid.as_ref(), target, &settings, &mut |f| progress(0.3 + 0.7 * f), &|| cancel.is_cancelled());
            Ok(plan.map_err(|e| e.to_string()))
        });
        self.job.start("Fitting the music…", job);
        self.running = Some((ask, range));
    }

    /// Every frame: a finished plan goes in, the window is drawn.
    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            let running = self.running.take();
            match (done, running) {
                (Finished::Done(Ok(plan)), Some((ask, range))) => {
                    let mut said = None;
                    let ok = editor.edit("Fit music to length", |p| {
                        p.apply_music_remix(&plan, ask.clip, Some(range.start), ask.settings.crossfade).map(|_| ()).map_err(|e| { said = Some(e.to_string()); editor_core::EditError::OutOfRange })
                    });
                    if !ok { if let Some(why) = said { editor.show_message(why); } }
                    else { self.window = None; }
                }
                (Finished::Done(Err(why)), _) | (Finished::Failed(why), _) => editor.show_message(why),
                _ => {}
            }
        }
        let Some(mut ask) = self.window else { return };
        let (mut close, mut go) = (false, false);
        egui::Window::new("Fit music to length").collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(330.0);
            ui.label("Cuts the selected music where it sounds the same and joins it again, so it is as long as you ask and ends where the song does.");
            ui.add_space(6.0);
            for (goal, text) in [(Goal::VideoEnd, "To the end of the video"), (Goal::Marks, "Between the in and out marks"), (Goal::Length, "A length")] {
                ui.radio_value(&mut ask.goal, goal, text);
            }
            if ask.goal == Goal::Length {
                ui.horizontal(|ui| {
                    ui.add_space(20.0);
                    ui.add(egui::DragValue::new(&mut ask.seconds).range(1.0..=3600.0).speed(0.5).suffix(" s"));
                });
            }
            ui.add_space(4.0);
            let s = &mut ask.settings;
            ui.horizontal(|ui| { ui.label("Keep the first"); ui.add(egui::DragValue::new(&mut s.keep_intro_bars).range(0..=16).suffix(" bars")); });
            ui.horizontal(|ui| { ui.label("Keep the last"); ui.add(egui::DragValue::new(&mut s.keep_outro_bars).range(0..=16).suffix(" bars")); });
            ui.checkbox(&mut s.trim_silence, "Trim silence at the start and end of the song");
            ui.horizontal(|ui| {
                ui.label("Joins");
                for (c, t) in [(MusicRemixCrossfade::None, "Hard"), (MusicRemixCrossfade::Short, "Short fade"), (MusicRemixCrossfade::Beat, "One beat")] {
                    ui.selectable_value(&mut s.crossfade, c, t);
                }
            });
            ui.add_space(6.0);
            self.job.progress_ui(ui);
            let idle = !self.job.is_running();
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Fit", "Fit the music to the length", idle).clicked() { go = true; }
                if widgets::plain_button(ui, "Close", "Close", true).clicked() { close = true; }
            });
        });
        self.window = Some(ask);
        if go { self.start(editor, ask); }
        if close { self.job.cancel(); self.window = None; }
    }
}
