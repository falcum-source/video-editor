//! Clip → Source shots…, as the iPad's shot review: the whole recording of the selected clip's file is scanned for
//! cuts (trimmed footage included), the shots are listed, and the chosen ones become subclips in a new bin, without
//! touching the timeline. The scan is kept, so changing the sensitivity afterwards is instant.

use super::analysis_jobs::{Finished, JobSlot};
use super::widgets;
use crate::analysis::scenes;
use crate::editor::Editor;
use editor_core::scenes::{SceneDetectionSettings, SceneSignal};
use editor_core::{Id, MediaKind, Time, TimeRange};
use std::collections::BTreeSet;

struct Review {
    media: Id,
    name: String,
    settings: SceneDetectionSettings,
    signal: Option<SceneSignal>,
    shots: Vec<TimeRange>,
    /// Indexes into `shots`.
    chosen: BTreeSet<usize>,
}

#[derive(Default)]
pub struct ShotReview {
    window: Option<Review>,
    job: JobSlot<SceneSignal>,
}

impl ShotReview {
    pub fn can(&self, editor: &Editor) -> bool {
        editor.selected_clip().and_then(|c| editor.project().media_item(c.media_id)).is_some_and(|m| m.kind == MediaKind::Video)
    }

    pub fn open(&mut self, editor: &Editor) {
        let Some(item) = editor.selected_clip().and_then(|c| editor.project().media_item(c.media_id)).filter(|m| m.kind == MediaKind::Video) else { return };
        self.window = Some(Review { media: item.id, name: item.name.clone(), settings: SceneDetectionSettings::default(), signal: None, shots: vec![], chosen: BTreeSet::new() });
    }

    pub fn close(&mut self) { self.window = None; }

    pub fn busy(&self) -> Option<f64> { self.job.progress() }

    fn scan(&mut self, editor: &Editor) {
        let Some(r) = &mut self.window else { return };
        let Some(item) = editor.project().media_item(r.media).cloned() else { return };
        let range = TimeRange::new(Time::ZERO, item.duration);
        if let Some(signal) = scenes::load_signal(&editor.folder, r.media).filter(|s| s.covers(range)) {
            r.signal = Some(signal);
            r.refresh();
            return;
        }
        self.job.start("Finding shots…", scenes::detect_scenes(editor.media_path(&item), r.media, range));
    }

    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(signal) => {
                    let _ = scenes::save_signal(&editor.folder, &signal);
                    if let Some(r) = &mut self.window { r.signal = Some(signal); r.refresh(); }
                }
                Finished::Failed(why) => editor.show_message(why),
                Finished::Cancelled => {}
            }
        }
        let Some(r) = &mut self.window else { return };
        let (mut close, mut scan, mut make) = (false, false, false);
        let rate = editor.project().settings.frame_rate;
        let mut open = true;
        egui::Window::new("Source shots").open(&mut open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(480.0);
            widgets::dialog_heading(ui, "Recording");
            widgets::dialog_row(ui, "File", |ui| { ui.label(egui::RichText::new(&r.name).color(egui::Color32::WHITE)); });
            if r.signal.is_none() {
                widgets::dialog_hint(ui, "Scans the whole recording, trimmed footage included. Choose shots to save as subclips in a new bin; the timeline is not cut.");
                self.job.progress_ui(ui);
                let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some(("Find shots", !self.job.is_running())));
                if buttons.primary { scan = true; }
                if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
                return;
            }
            widgets::dialog_heading(ui, "Detection");
            let before = r.settings;
            widgets::dialog_row(ui, "Sensitivity", |ui| { ui.add(egui::Slider::new(&mut r.settings.sensitivity, 0.0..=1.0)); });
            widgets::dialog_row(ui, "Shortest shot", |ui| {
                let mut shot = r.settings.minimum_shot.as_seconds();
                let (lo, hi) = SceneDetectionSettings::MINIMUM_SHOT_RANGE;
                if ui.add(egui::Slider::new(&mut shot, lo..=hi).suffix(" s")).changed() { r.settings.minimum_shot = Time::seconds(shot); }
            });
            if r.settings != before { r.refresh(); }
            widgets::dialog_heading(ui, "Shots");
            widgets::dialog_row(ui, "Chosen", |ui| {
                ui.label(format!("{} shots, {} chosen", r.shots.len(), r.chosen.len()));
                if widgets::plain_button(ui, "All", "Choose every shot", true).clicked() { r.chosen = (0..r.shots.len()).collect(); }
                if widgets::plain_button(ui, "None", "Choose no shot", true).clicked() { r.chosen.clear(); }
            });
            egui::ScrollArea::vertical().max_height(260.0).show(ui, |ui| {
                for (i, s) in r.shots.iter().enumerate() {
                    let mut on = r.chosen.contains(&i);
                    let label = format!("{}  {}  ({:.1} s)", i + 1, widgets::time_text(rate, s.start), s.duration.as_seconds());
                    if ui.checkbox(&mut on, label).changed() { if on { r.chosen.insert(i); } else { r.chosen.remove(&i); } }
                }
            });
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Close", Some(("Make subclips", r.chosen.len() >= 2)));
            if buttons.primary { make = true; }
            if buttons.cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { close = true; }
        });
        if scan { self.scan(editor); }
        if make {
            let Some(r) = &self.window else { return };
            let ranges: Vec<TimeRange> = r.chosen.iter().filter_map(|&i| r.shots.get(i).copied()).collect();
            let (media, bin) = (r.media, format!("{} shots", r.name));
            let at = None;
            if editor.apply_change("Make subclips", |p| p.make_subclips(media, &ranges, &[], Some(&bin), at).map(|_| ()).map_err(|e| e.to_string())).is_some() {
                self.window = None;
            }
        }
        if close || !open { self.job.cancel(); self.window = None; }
    }
}

impl Review {
    /// The shots for the chosen settings, from the scan.
    fn refresh(&mut self) {
        self.shots = self.signal.as_ref().map(|s| s.shots(&self.settings.clamped(), None)).unwrap_or_default();
        self.chosen.retain(|&i| i < self.shots.len());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::scenes::SceneSignalBuilder;

    #[test]
    fn chosen_shots_become_subclips_in_a_new_bin_in_one_undo_step() {
        let folder = std::env::temp_dir().join(format!("destinova-shots-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let media = e.project().tracks[0].clips[0].media_id;
        let mut b = SceneSignalBuilder::new(media, TimeRange::new(Time::ZERO, Time::seconds(6.0)), Time::seconds(0.2));
        for i in 0..180 {
            let t = Time::seconds(i as f64 / 30.0);
            let h = if t < Time::seconds(2.0) { vec![1.0, 0.0, 0.0, 0.0] } else if t < Time::seconds(4.0) { vec![0.0, 1.0, 0.0, 0.0] } else { vec![0.0, 0.0, 0.0, 1.0] };
            b.add(t, &h);
        }
        let mut r = Review { media, name: "demo".into(), settings: SceneDetectionSettings::default(), signal: Some(b.finish()), shots: vec![], chosen: BTreeSet::new() };
        r.refresh();
        assert!(r.shots.len() >= 3, "{:?}", r.shots);
        let ranges = vec![r.shots[0], r.shots[2]];
        let before = e.project().media.len();
        assert!(e.apply_change("Make subclips", |p| p.make_subclips(media, &ranges, &[], Some("demo shots"), None).map(|_| ()).map_err(|x| x.to_string())).is_some());
        let panel = e.project().panel();
        assert_eq!(panel.subclips.len(), 2);
        assert!(panel.bins.iter().any(|b| b.name == "demo shots"));
        assert_eq!(e.project().media.len(), before);
        assert_eq!(e.undo_name(), Some("Make subclips"));
    }
}
