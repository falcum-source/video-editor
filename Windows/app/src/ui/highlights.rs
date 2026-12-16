//! The Find highlights window (Clip menu): the selected clip's file is read once in the background (its sound, its
//! picture, and the kill-feed corner if asked: analysis/highlights.rs), then the core scores every second and picks
//! the best stretches (editor_core::highlights) as the settings are moved, with no new reading. The highlights
//! become markers on the timeline, subclips in a "Highlights" bin, or a new sequence of them back to back, each one
//! undo step.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::highlights as reading;
use crate::editor::Editor;
use editor_core::highlights::*;
use editor_core::platform_presets::clock;
use editor_core::{Id, MarkerColor, MediaKind, Time};
use egui::RichText;

/// What the window was opened for.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Ask { clip: Id, media: Id }

pub struct HighlightsPanel {
    ask: Option<Ask>,
    /// Watch the top-right corner (most shooters' kill feed) for new entries.
    watch_feed: bool,
    weights: HighlightWeights,
    settings: HighlightSettings,
    /// Seconds of cross dissolve between highlights in an assembled sequence.
    crossfade: f64,
    signals: Option<HighlightSignals>,
    job: JobSlot<HighlightSignals>,
}

impl Default for HighlightsPanel {
    fn default() -> Self {
        HighlightsPanel { ask: None, watch_feed: false, weights: HighlightWeights::default(), settings: HighlightSettings::default(),
                          crossfade: 0.5, signals: None, job: JobSlot::default() }
    }
}

impl HighlightsPanel {
    pub fn can_open(&self, editor: &Editor) -> bool {
        let p = editor.project();
        editor.selected_clip().and_then(|c| p.media_item(c.media_id)).is_some_and(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
            && !self.job.is_running()
    }

    pub fn open(&mut self, editor: &Editor) {
        let Some(clip) = editor.selected_clip() else { return };
        let ask = Ask { clip: clip.id, media: clip.media_id };
        if self.ask.map(|a| a.media) != Some(ask.media) { self.signals = None; }
        self.ask = Some(ask);
        if self.signals.is_none() { self.signals = reading::load_signals(&editor.folder, ask.media, self.region()); }
    }

    fn region(&self) -> Option<HighlightRegion> { self.watch_feed.then_some(HighlightRegion::TOP_RIGHT_FEED) }

    /// Something running, for the status bar.
    pub fn busy(&self) -> Option<f64> { self.job.progress() }

    fn start(&mut self, editor: &Editor, ask: Ask) {
        let Some(item) = editor.project().media_item(ask.media).cloned() else { return };
        let job = reading::find_highlights(editor.media_path(&item), editor.folder.clone(), ask.media, item.duration,
                                           item.kind == MediaKind::Video, self.region());
        self.job.start("Reading for highlights…", job);
    }

    fn poll(&mut self, editor: &mut Editor) {
        let Some(done) = self.job.poll() else { return };
        match done {
            Finished::Done(signals) => {
                // Kept, so another try with other settings needs no new reading.
                let _ = reading::save_signals(&editor.folder, &signals);
                self.signals = Some(signals);
            }
            Finished::Failed(why) => editor.show_message(why),
            Finished::Cancelled => {}
        }
    }

    /// The highlights for the settings now, best moments first in time order.
    fn found(&self, editor: &Editor) -> Vec<Highlight> {
        let Some(signals) = &self.signals else { return vec![] };
        let hits = crate::analysis::transcripts::load(&editor.folder, signals.media_id)
            .map(|t| HighlightKeywords::standard().hits(&t.words)).unwrap_or_default();
        let scores = HighlightScorer::score(signals, &hits, &self.weights);
        HighlightFinder::find(&scores, signals.duration, &self.settings, None, Some(editor.project().settings.frame_rate))
    }

    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        self.poll(editor);
        let Some(ask) = self.ask else { return };
        let name = editor.project().media_item(ask.media).map(|m| m.name.clone()).unwrap_or_default();
        let found = self.found(editor);
        let (mut close, mut read, mut action) = (false, false, None::<&str>);
        egui::Window::new("Find highlights").collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(380.0);
            ui.label(format!("The best moments of “{name}”: shots and bursts of sound, loud stretches, an excited voice or words, a busy picture."));
            ui.add_space(4.0);
            let before = self.watch_feed;
            ui.checkbox(&mut self.watch_feed, "Watch the kill feed (top right of the picture)");
            if self.watch_feed != before { self.signals = reading::load_signals(&editor.folder, ask.media, self.region()); }
            self.job.progress_ui(ui);
            if self.signals.is_none() {
                ui.horizontal(|ui| {
                    if widgets::accent_button(ui, "Read the file", "Read the sound and picture once (it is kept, so other settings are instant)", !self.job.is_running()).clicked() { read = true; }
                    if widgets::plain_button(ui, "Close", "Close", true).clicked() { close = true; }
                });
                return;
            }
            ui.separator();
            settings_ui(ui, &mut self.settings, &mut self.weights);
            ui.separator();
            if found.is_empty() {
                super::analysis_jobs::hint(ui, "Nothing stands out with these settings. Lower the threshold or give the cues more weight.");
            } else {
                ui.label(RichText::new(format!("{} highlight{}", found.len(), if found.len() == 1 { "" } else { "s" })).strong());
                egui::ScrollArea::vertical().max_height(180.0).show(ui, |ui| {
                    for (i, h) in found.iter().enumerate() {
                        let text = format!("{}.  {} – {}   {:.0}%   {}", i + 1, clock(h.range.start), clock(h.range.end()), h.score * 100.0, h.summary());
                        let r = ui.selectable_label(false, RichText::new(text).size(theme::SMALL_SIZE));
                        // Shows the peak where the clip plays it.
                        if r.on_hover_text("Go to its best moment on the timeline").clicked() {
                            if let Some(t) = editor.project().clip(ask.clip).filter(|c| c.source_range().contains(h.peak)).map(|c| c.timeline_time_at_source(h.peak)) {
                                editor.seek(t);
                            }
                        }
                    }
                });
            }
            ui.add_space(4.0);
            let some = !found.is_empty();
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Add markers", "A marker where each highlight starts on the timeline", some).clicked() { action = Some("markers"); }
                if widgets::plain_button(ui, "Make subclips", "A subclip of each in a new “Highlights” bin", some).clicked() { action = Some("subclips"); }
                if widgets::plain_button(ui, "Assemble", "A new sequence of the highlights back to back", some).clicked() { action = Some("assemble"); }
            });
            ui.horizontal(|ui| {
                ui.label("Cross dissolve between them");
                ui.add(egui::DragValue::new(&mut self.crossfade).range(0.0..=3.0).speed(0.05).max_decimals(2).suffix(" s"));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if widgets::plain_button(ui, "Read again", "Read the file again (after replacing it, say)", !self.job.is_running()).clicked() { read = true; }
                    if widgets::plain_button(ui, "Close", "Close", true).clicked() { close = true; }
                });
            });
        });
        if read { self.signals = None; self.start(editor, ask); }
        match action {
            Some("markers") => { editor.apply_change("Add highlight markers", |p| p.add_highlight_markers(&found, ask.media, None, MarkerColor::Red).map(|_| ()).map_err(|e| e.to_string())); }
            Some("subclips") => { editor.apply_change("Make highlight subclips", |p| p.make_highlight_subclips(&found, ask.media, HIGHLIGHT_BIN_NAME, None).map(|_| ()).map_err(|e| e.to_string())); }
            Some("assemble") => {
                if editor.project().focused_sequence.is_some() {
                    editor.show_message("Go back to the main timeline to assemble the highlights into a sequence of their own.");
                } else {
                    let crossfade = Time::seconds(self.crossfade);
                    editor.apply_change("Assemble highlights", |p| p.assemble_highlights(&found, ask.media, None, crossfade).map(|_| ()).map_err(|e| e.to_string()));
                }
            }
            _ => {}
        }
        if close { self.job.cancel(); self.ask = None; }
    }

    /// For tests and the build's screenshots: signals as if read.
    #[cfg(test)]
    fn set_signals(&mut self, ask: (Id, Id), signals: HighlightSignals) {
        self.ask = Some(Ask { clip: ask.0, media: ask.1 });
        self.signals = Some(signals);
    }
}

/// How many, how sure, how long, and how much each cue counts.
fn settings_ui(ui: &mut egui::Ui, s: &mut HighlightSettings, w: &mut HighlightWeights) {
    egui::Grid::new("highlight-settings").num_columns(2).spacing([12.0, 4.0]).show(ui, |ui| {
        ui.label("At most");
        let mut count = s.max_count.unwrap_or(0);
        ui.horizontal(|ui| {
            ui.add(egui::DragValue::new(&mut count).range(0..=100).custom_formatter(|v, _| if v == 0.0 { "all".into() } else { format!("{v:.0}") }));
            ui.label(RichText::new("highlights (0: every one)").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        });
        s.max_count = (count > 0).then_some(count);
        ui.end_row();
        ui.label("Threshold");
        ui.horizontal(|ui| {
            let mut auto = s.threshold.is_none();
            if ui.checkbox(&mut auto, "Automatic").on_hover_text("Worked out from the recording itself").changed() {
                s.threshold = if auto { None } else { Some(0.5) };
            }
            if let Some(t) = &mut s.threshold { ui.add(egui::Slider::new(t, 0.05..=1.0).show_value(true)); }
        });
        ui.end_row();
        let seconds = |ui: &mut egui::Ui, label: &str, t: &mut Time, max: f64| {
            ui.label(label);
            let mut v = t.as_seconds();
            if ui.add(egui::DragValue::new(&mut v).range(0.0..=max).speed(0.1).max_decimals(1).suffix(" s")).changed() { *t = Time::seconds(v); }
            ui.end_row();
        };
        seconds(ui, "Before the moment", &mut s.pad_before, 30.0);
        seconds(ui, "After it", &mut s.pad_after, 30.0);
        seconds(ui, "Shortest", &mut s.min_length, 600.0);
        seconds(ui, "Longest", &mut s.max_length, 600.0);
        seconds(ui, "Join if closer than", &mut s.merge_gap, 60.0);
    });
    ui.collapsing("How much each cue counts", |ui| {
        egui::Grid::new("highlight-weights").num_columns(2).spacing([12.0, 3.0]).show(ui, |ui| {
            for cue in HighlightCue::ALL {
                ui.label(cue.title());
                let mut v = w.get(cue);
                if ui.add(egui::Slider::new(&mut v, 0.0..=3.0).max_decimals(1)).changed() { w.set(cue, v); }
                ui.end_row();
            }
        });
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::highlights::HighlightAudioFeatures;

    #[test]
    fn the_settings_pick_from_kept_signals_without_reading_again() {
        let folder = std::env::temp_dir().join(format!("highlights-ui-{}", Id::new()));
        let mut editor = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let clip = editor.project().tracks.iter().flat_map(|t| &t.clips).find(|c| editor.project().media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)).cloned().unwrap();
        let mut signals = HighlightSignals::new(clip.media_id, Time::seconds(30.0));
        // A burst of shots over seconds 10 to 12.
        let mut audio = HighlightAudioFeatures { loudness: vec![-40.0; 30], transients: vec![1.0; 30], bursts: vec![0.0; 30], ..Default::default() };
        for s in 10..=12 { audio.loudness[s] = -12.0; audio.transients[s] = 25.0; audio.bursts[s] = 8.0; }
        signals.audio = Some(audio);
        let mut panel = HighlightsPanel::default();
        panel.set_signals((clip.id, clip.media_id), signals);
        let found = panel.found(&editor);
        assert_eq!(found.len(), 1);
        assert!(found[0].range.contains(Time::seconds(11.0)) && found[0].cues.contains(&HighlightCue::Action));
        // Turning the action and intensity cues off leaves nothing.
        panel.weights.set(HighlightCue::Action, 0.0);
        panel.weights.set(HighlightCue::Intensity, 0.0);
        assert!(panel.found(&editor).is_empty());
        let _ = &mut editor;
    }
}
