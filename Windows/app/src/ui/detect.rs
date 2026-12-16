//! The detection tools on the Clip menu, each a small window and a background job with progress in the status bar,
//! and each applied as one undo step (the rules are in editor_core::{beats, scenes, silence}):
//! - Detect beats: beat markers on the selected clip, or "Cut to beats".
//! - Split at scene cuts: the clip is cut where the picture changes.
//! - Remove silences: threshold, minimum length and padding; what would be cut is shown on the timeline first.

use super::analysis_jobs::{Finished, JobSlot};
use super::shortcuts::Action;
use super::{theme, widgets};
use crate::analysis::{beats, scenes, silence};
use crate::editor::Editor;
use crate::media::waveform::{Waveform, Waveforms};
use editor_core::beats::{BeatGrid, BeatSettings};
use editor_core::scenes::{SceneDetectionSettings, SceneSignal};
use editor_core::silence::SilenceSettings;
use editor_core::{EditError, Id, MarkerColor, MediaKind, TimeRange, Time};
use std::collections::HashMap;
use std::sync::Arc;

/// What the Detect beats window asks for.
#[derive(Clone, Copy, Debug, PartialEq)]
struct BeatsAsk {
    clip: Id,
    media: Id,
    /// Every this many beats gets a marker or an end.
    every: i64,
    bars_only: bool,
}

#[derive(Default)]
pub struct DetectPanels {
    beats_window: Option<BeatsAsk>,
    beats: JobSlot<Option<BeatGrid>>,
    /// What the running beat job was started for, and whether it ends in a cut.
    beats_for: Option<(BeatsAsk, bool)>,
    scenes_window: Option<SceneAsk>,
    scenes: JobSlot<SceneSignal>,
    scenes_for: Option<SceneAsk>,
    silence: Option<SilenceDialog>,
    /// Find highlights (highlights.rs).
    highlights: super::highlights::HighlightsPanel,
    shots: super::shot_review::ShotReview,
    facecam: super::facecam::FacecamPanel,
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct SceneAsk {
    clip: Id,
    media: Id,
    settings: SceneDetectionSettings,
}

struct SilenceDialog {
    settings: SilenceSettings,
    /// The settings the preview was worked out for.
    shown_for: Option<SilenceSettings>,
    found: Vec<TimeRange>,
    job: JobSlot<Vec<TimeRange>>,
    /// The settings the running job was started with.
    running_for: Option<SilenceSettings>,
    /// A sound still being read: the preview waits for it.
    waiting_for_sound: bool,
}

impl DetectPanels {
    /// Esc on one of the three windows: it closes, as by its Cancel (a job already running goes on).
    pub fn close_windows(&mut self) {
        self.beats_window = None;
        self.scenes_window = None;
        self.silence = None;
        self.shots.close();
        self.facecam.close();
    }

    pub fn can(&self, a: Action, editor: &Editor) -> bool {
        let p = editor.project();
        let clip = editor.selected_clip();
        let kind = clip.and_then(|c| p.media_item(c.media_id)).map(|m| m.kind);
        let unlocked = clip.and_then(|c| p.locate(c.id)).is_some_and(|(t, _)| !p.tracks[t].locked);
        match a {
            Action::DetectBeats => unlocked && matches!(kind, Some(MediaKind::Video | MediaKind::Audio)) && !self.beats.is_running(),
            Action::SplitAtScenes => unlocked && kind == Some(MediaKind::Video) && !self.scenes.is_running(),
            Action::RemoveSilences => !p.is_empty(),
            Action::FindHighlights => self.highlights.can_open(editor),
            Action::SourceShots => self.shots.can(editor),
            Action::Facecam => self.facecam.can(editor),
            _ => true,
        }
    }

    /// Opens the window for an action.
    pub fn open(&mut self, a: Action, editor: &Editor) {
        let Some(clip) = editor.selected_clip() else {
            if a == Action::RemoveSilences { self.silence = Some(SilenceDialog::new()); }
            return;
        };
        match a {
            Action::DetectBeats => self.beats_window = Some(BeatsAsk { clip: clip.id, media: clip.media_id, every: 1, bars_only: false }),
            Action::SplitAtScenes => {
                self.scenes_window = Some(SceneAsk { clip: clip.id, media: clip.media_id, settings: SceneDetectionSettings::default() });
            }
            Action::RemoveSilences => self.silence = Some(SilenceDialog::new()),
            Action::FindHighlights => self.highlights.open(editor),
            Action::SourceShots => self.shots.open(editor),
            Action::Facecam => self.facecam.open(editor),
            _ => {}
        }
    }

    /// For the build's screenshots (DESTINOVA_DEMO_SCENE "detect-beats", "detect-scenes", "detect-silences"): the window
    /// open, and for silences made-up cuts, as the demo's media has no sound to read.
    pub fn set_up_demo(&mut self, editor: &Editor, scene: &str) {
        match scene {
            "detect-beats" => self.open(Action::DetectBeats, editor),
            "detect-scenes" => self.open(Action::SplitAtScenes, editor),
            "dlg-highlights" => self.open(Action::FindHighlights, editor),
            "dlg-shots" => self.open(Action::SourceShots, editor),
            "dlg-facecam" => self.open(Action::Facecam, editor),
            "detect-silences" => {
                self.open(Action::RemoveSilences, editor);
                if let Some(d) = &mut self.silence {
                    let s = Time::seconds;
                    d.found = vec![TimeRange::new(s(2.4), s(1.1)), TimeRange::new(s(6.0), s(0.8)), TimeRange::new(s(10.5), s(1.6))];
                    d.shown_for = Some(d.settings);
                }
            }
            _ => {}
        }
    }

    /// Something running, for the status bar.
    pub fn busy(&self) -> Vec<String> {
        let mut parts = vec![];
        let mut add = |name: &str, p: Option<f64>| if let Some(p) = p { parts.push(format!("{name} {:.0}%", p * 100.0)); };
        add("detecting beats", self.beats.progress());
        add("looking for scene cuts", self.scenes.progress());
        add("reading for highlights", self.highlights.busy());
        add("finding shots", self.shots.busy());
        add("looking for the face", self.facecam.busy());
        add("finding silences", self.silence.as_ref().and_then(|s| s.job.progress()));
        parts
    }

    /// The silences that would be cut, while the Remove silences window is open (the timeline shades them).
    pub fn cut_preview(&self) -> &[TimeRange] {
        self.silence.as_ref().map_or(&[], |s| &s.found)
    }

    /// Every frame: finished jobs are applied, the windows are drawn.
    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor, waveforms: &Waveforms) {
        self.poll_beats(editor);
        self.poll_scenes(editor);
        self.beats_ui(ctx, editor);
        self.scenes_ui(ctx, editor);
        self.silence_ui(ctx, editor, waveforms);
        self.highlights.tick(ctx, editor);
        self.shots.tick(ctx, editor);
        self.facecam.tick(ctx, editor);
    }

    // MARK: Beats

    fn start_beats(&mut self, editor: &mut Editor, ask: BeatsAsk, cut: bool) {
        let Some(item) = editor.project().media_item(ask.media).cloned() else { return };
        if item.beat_grid().is_some() {
            apply_beats(editor, ask, cut, None);
            return;
        }
        let job = beats::detect_beats(editor.media_path(&item), item.duration, BeatSettings::default());
        self.beats.start("Detecting beats…", job);
        self.beats_for = Some((ask, cut));
    }

    fn poll_beats(&mut self, editor: &mut Editor) {
        let Some(done) = self.beats.poll() else { return };
        let Some((ask, cut)) = self.beats_for.take() else { return };
        match done {
            Finished::Done(Some(grid)) => apply_beats(editor, ask, cut, Some(grid)),
            Finished::Done(None) => editor.show_message("No steady beat was found in this clip's sound."),
            Finished::Failed(why) => editor.show_message(why),
            Finished::Cancelled => {}
        }
    }

    fn beats_ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(mut ask) = self.beats_window else { return };
        let mut close = false;
        let mut go: Option<bool> = None;
        let mut x_open = true;
        egui::Window::new("Detect beats").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_intro(ui, "Finds the beat of the selected clip's sound and puts markers on it, or trims the clip to a whole number of beats.");
            widgets::dialog_heading(ui, "Beats");
            widgets::dialog_row(ui, "Every", |ui| { widgets::scrub(ui, egui::DragValue::new(&mut ask.every).range(1..=16).suffix(" beat(s)")); });
            widgets::dialog_row(ui, "Bars", |ui| { ui.checkbox(&mut ask.bars_only, "Markers on the first beat of each bar only"); });
            self.beats.progress_ui(ui);
            let idle = !self.beats.is_running();
            let buttons = widgets::dialog_buttons(ui, |ui| {
                if widgets::plain_button(ui, "Cut to beats", "Trim the clip to whole beats", idle).clicked() { go = Some(true); }
            }, "Close", Some(("Add beat markers", idle)));
            if buttons.primary { go = Some(false); }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
        self.beats_window = Some(ask);
        if let Some(cut) = go { self.start_beats(editor, ask, cut); }
        if close { self.beats.cancel(); self.beats_window = None; }
    }

    // MARK: Scenes

    fn start_scenes(&mut self, editor: &mut Editor, ask: SceneAsk) {
        let Some(item) = editor.project().media_item(ask.media).cloned() else { return };
        let range = TimeRange::new(Time::ZERO, item.duration);
        if let Some(signal) = scenes::load_signal(&editor.folder, ask.media).filter(|s| s.covers(range)) {
            apply_scenes(editor, ask, &signal);
            return;
        }
        self.scenes.start("Looking for scene cuts…", scenes::detect_scenes(editor.media_path(&item), ask.media, range));
        self.scenes_for = Some(ask);
    }

    fn poll_scenes(&mut self, editor: &mut Editor) {
        let Some(done) = self.scenes.poll() else { return };
        let Some(ask) = self.scenes_for.take() else { return };
        match done {
            Finished::Done(signal) => {
                // Kept, so another try with other settings is quick.
                let _ = scenes::save_signal(&editor.folder, &signal);
                apply_scenes(editor, ask, &signal);
            }
            Finished::Failed(why) => editor.show_message(why),
            Finished::Cancelled => {}
        }
    }

    fn scenes_ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let Some(mut ask) = self.scenes_window else { return };
        let (mut close, mut go) = (false, false);
        let mut x_open = true;
        egui::Window::new("Split at scene cuts").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_intro(ui, "Cuts the selected clip (and its linked sound) wherever the picture changes.");
            widgets::dialog_heading(ui, "Detection");
            widgets::dialog_row(ui, "Sensitivity", |ui| { widgets::named(ui.add(egui::Slider::new(&mut ask.settings.sensitivity, 0.0..=1.0)), "Sensitivity"); });
            widgets::dialog_row(ui, "Shortest shot", |ui| {
                let mut shot = ask.settings.minimum_shot.as_seconds();
                let (lo, hi) = SceneDetectionSettings::MINIMUM_SHOT_RANGE;
                if widgets::named(ui.add(egui::Slider::new(&mut shot, lo..=hi).suffix(" s")), "Shortest shot").changed() { ask.settings.minimum_shot = Time::seconds(shot); }
            });
            widgets::dialog_row(ui, "Flashes", |ui| { ui.checkbox(&mut ask.settings.suppress_flashes, "Ignore camera flashes"); });
            self.scenes.progress_ui(ui);
            let idle = !self.scenes.is_running();
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some(("Split", idle)));
            if buttons.primary { go = true; }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
        self.scenes_window = Some(ask);
        if go { self.start_scenes(editor, ask); }
        if close { self.scenes.cancel(); self.scenes_window = None; }
    }

    // MARK: Silences

    fn silence_ui(&mut self, ctx: &egui::Context, editor: &mut Editor, waveforms: &Waveforms) {
        let Some(d) = &mut self.silence else { return };
        // The preview follows the settings: worked out again (in the background) whenever they change.
        d.poll();
        d.refresh(editor, waveforms, ctx);
        let (mut close, mut apply) = (false, false);
        let mut x_open = true;
        egui::Window::new("Remove silences").open(&mut x_open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_intro(ui, "Cuts the quiet parts out of the whole timeline and closes the gaps. What would go is shaded on the timeline.");
            widgets::dialog_heading(ui, "Silence");
            let s = &mut d.settings;
            let (lo, hi) = SilenceSettings::THRESHOLD_RANGE;
            widgets::dialog_row(ui, "Quieter than", |ui| { widgets::named(ui.add(egui::Slider::new(&mut s.threshold, lo..=hi).suffix(" dB")), "Quieter than"); });
            widgets::dialog_row(ui, "Longer than", |ui| {
                let mut min = s.min_length.as_seconds();
                if widgets::named(ui.add(egui::Slider::new(&mut min, 0.1..=3.0).suffix(" s")), "Longer than").changed() { s.min_length = Time::seconds(min); }
            });
            widgets::dialog_row(ui, "Keep around speech", |ui| {
                let mut pad = s.padding.as_seconds();
                if widgets::named(ui.add(egui::Slider::new(&mut pad, 0.0..=0.5).suffix(" s")), "Keep around speech").changed() { s.padding = Time::seconds(pad); }
            });
            d.job.progress_ui(ui);
            let total: Time = d.found.iter().fold(Time::ZERO, |a, r| a + r.duration);
            let text = if d.waiting_for_sound { "Reading the sound…".to_string() }
                else if d.found.is_empty() { "No silences found with these settings.".to_string() }
                else { format!("{} cut{}, {:.1} s in all", d.found.len(), if d.found.len() == 1 { "" } else { "s" }, total.as_seconds()) };
            widgets::dialog_hint(ui, &text);
            let ready = !d.found.is_empty() && !d.job.is_running() && d.shown_for == Some(d.settings);
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some(("Remove silences", ready)));
            if buttons.primary { apply = true; }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        // The title bar's close button does what Cancel does.
        if !x_open { close = true; }
        if apply {
            let found = d.found.clone();
            editor.apply_change("Remove silences", |p| p.remove_silences(&found, None).map(|_| ()).map_err(|e| e.to_string()));
            d.shown_for = None;
        }
        if close { self.silence = None; }
    }
}

impl SilenceDialog {
    fn new() -> SilenceDialog {
        SilenceDialog { settings: SilenceSettings::default(), shown_for: None, found: vec![], job: JobSlot::default(), running_for: None,
            waiting_for_sound: false }
    }

    fn poll(&mut self) {
        if let Some(done) = self.job.poll() {
            if let Finished::Done(found) = done {
                self.found = found;
                self.shown_for = self.running_for;
            }
            self.running_for = None;
        }
    }

    /// Starts working the preview out when the settings (or the timeline, after a cut) are not what it shows.
    fn refresh(&mut self, editor: &Editor, waveforms: &Waveforms, ctx: &egui::Context) {
        if self.job.is_running() || self.shown_for == Some(self.settings) { return; }
        let project = editor.project();
        let mut map: HashMap<Id, Arc<Waveform>> = HashMap::new();
        self.waiting_for_sound = false;
        for item in project.media.iter().filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio) && (m.kind == MediaKind::Audio || m.has_audio)) {
            match waveforms.waveform(&editor.media_path(item)) {
                Some(w) => { map.insert(item.id, w); }
                // Still being read (or it has no sound: it then counts as silent, as the rules say); look again soon.
                None => self.waiting_for_sound = true,
            }
        }
        // Sounds still being read are left out of this first look; a file that has no readable sound never comes.
        if self.waiting_for_sound {
            ctx.request_repaint_after(std::time::Duration::from_millis(200));
            if map.is_empty() { return; }
        }
        let (p, settings) = (project.clone(), self.settings.clamped());
        self.running_for = Some(self.settings);
        self.job.start("Finding silences…", crate::analysis::job::Job::spawn("silence", move |cancel, progress| {
            cancel.check()?;
            progress(0.1);
            Ok(silence::find_silences(&p, &map, &settings, None, None))
        }));
    }
}

/// Puts the beats found (if any) on the media and the markers or the cut on the clip, as one undo step.
fn apply_beats(editor: &mut Editor, ask: BeatsAsk, cut: bool, grid: Option<BeatGrid>) {
    let name = if cut { "Cut to beats" } else { "Add beat markers" };
    let why = |e: EditError| if e == EditError::OutOfRange { "No beats were heard in this clip.".to_string() } else { e.to_string() };
    editor.apply_change(name, |p| {
        if let Some(g) = &grid { p.set_beat_grid(Some(g), ask.media).map_err(&why)?; }
        if cut {
            p.cut_to_beats(&[ask.clip], ask.every, None).map(|_| ()).map_err(&why)
        } else {
            p.add_beat_markers(ask.clip, ask.every, ask.bars_only, MarkerColor::Blue).map(|_| ()).map_err(&why)
        }
    });
}

/// Cuts the clip at the scene cuts in the signal, as one undo step.
fn apply_scenes(editor: &mut Editor, ask: SceneAsk, signal: &SceneSignal) {
    let times: Vec<Time> = signal.cuts(&ask.settings.clamped(), None).iter().map(|c| c.time).collect();
    editor.apply_change("Split at scene cuts", |p| {
        p.split_at_scene_cuts(ask.clip, &times).map(|_| ())
            .map_err(|e| if e == EditError::OutOfRange { "No scene cuts were found in this clip.".to_string() } else { e.to_string() })
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::scenes::SceneSignalBuilder;

    fn editor() -> (Editor, Id, Id) {
        let folder = std::env::temp_dir().join(format!("destinova-detect-{}", Id::new()));
        let e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), Arc::new(|| {}));
        let clip = e.project().tracks[0].clips[0].clone();
        (e, clip.id, clip.media_id)
    }

    #[test]
    fn beat_markers_and_the_grid_are_one_undo_step() {
        let (mut e, clip, media) = editor();
        let beats: Vec<Time> = (0..8).map(|i| Time::seconds(0.5 * i as f64)).collect();
        let grid = BeatGrid::new(120.0, beats, 4, 0, 0.9);
        let ask = BeatsAsk { clip, media, every: 2, bars_only: false };
        apply_beats(&mut e, ask, false, Some(grid));
        assert!(!e.project().markers.iter().all(|m| !m.name.starts_with("Beat")), "beat markers added");
        assert_eq!(e.undo_name(), Some("Add beat markers"));
        e.undo();
        assert!(e.project().markers.iter().all(|m| !m.name.starts_with("Beat")));
        assert!(e.project().media_item(media).unwrap().beat_grid().is_none(), "the grid went back too");
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn a_scene_cut_splits_the_clip_with_its_linked_sound_in_one_step() {
        let (mut e, clip, media) = editor();
        let range = TimeRange::new(Time::ZERO, Time::seconds(5.0));
        let mut b = SceneSignalBuilder::new(media, range, Time::seconds(0.2));
        for i in 0..150 {
            let t = Time::seconds(i as f64 / 30.0);
            let h = if t < Time::seconds(2.0) { vec![1.0, 0.0, 0.0, 0.0] } else { vec![0.0, 0.0, 0.0, 1.0] };
            b.add(t, &h);
        }
        let signal = b.finish();
        let before: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        let ask = SceneAsk { clip, media, settings: SceneDetectionSettings::default() };
        apply_scenes(&mut e, ask, &signal);
        let after: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        assert!(after > before, "{before} -> {after}");
        assert_eq!(e.undo_name(), Some("Split at scene cuts"));
        e.undo();
        assert_eq!(e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before);
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn silences_found_are_removed_in_one_step() {
        let (mut e, _, _) = editor();
        let end = e.project().duration();
        let before = e.project().duration();
        let cut = TimeRange::new(Time::seconds(1.0), Time::seconds(1.0));
        e.apply_change("Remove silences", |p| p.remove_silences(&[cut], None).map(|_| ()).map_err(|x| x.to_string()));
        assert!(e.project().duration() < end && before == end);
        assert_eq!(e.undo_name(), Some("Remove silences"));
        e.undo();
        assert_eq!(e.project().duration(), before);
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
