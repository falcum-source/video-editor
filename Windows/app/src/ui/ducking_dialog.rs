//! Clip → Auto duck…, as the iPad's auto ducking: the music track goes down while someone speaks on the dialogue
//! track (the core's `Project::auto_duck`, from the media's waveforms), as volume keyframes on the music clips, in
//! one undo step.

use super::{theme, widgets};
use crate::editor::Editor;
use crate::media::waveform::{Waveform, Waveforms};
use editor_core::ducking::DuckingSettings;
use editor_core::{Id, MediaKind, Time, TrackKind};
use egui::{Align, Color32, Layout, RichText};
use std::collections::HashMap;
use std::sync::Arc;

#[derive(Default)]
pub struct DuckingDialog {
    open: bool,
    dialogue: Option<Id>,
    music: Option<Id>,
    settings: Option<DuckingSettings>,
}

impl DuckingDialog {
    pub fn open(&mut self, editor: &Editor) {
        let audio: Vec<Id> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio && !t.clips.is_empty()).map(|t| t.id).collect();
        // The first audio track is usually the dialogue, the last the music.
        self.dialogue = self.dialogue.filter(|id| audio.contains(id)).or(audio.first().copied());
        self.music = self.music.filter(|id| audio.contains(id)).or(audio.last().copied().filter(|m| Some(*m) != self.dialogue));
        self.open = true;
    }

    pub fn is_open(&self) -> bool { self.open }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor, waveforms: &Waveforms) {
        if !self.open { return; }
        let settings = self.settings.get_or_insert_with(DuckingSettings::default);
        let tracks: Vec<(Id, String)> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| (t.id, t.name.clone())).collect();
        let name = |id: Option<Id>| id.and_then(|id| tracks.iter().find(|t| t.0 == id)).map_or("Choose…".to_string(), |t| t.1.clone());
        let mut close = false;
        let mut go = false;
        let modal = egui::Modal::new(egui::Id::new("ducking-dialog"))
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(14).corner_radius(4))
            .show(ctx, |ui| {
                ui.set_width(400.0);
                ui.label(RichText::new("Auto duck").font(theme::bold(theme::HEADING_SIZE)).color(Color32::WHITE));
                ui.label(RichText::new("The music goes down while someone speaks, as volume keyframes on the music's clips.")
                    .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(8.0);
                egui::Grid::new("ducking-grid").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
                    for (label, slot) in [("Speech on", &mut self.dialogue), ("Music on", &mut self.music)] {
                        ui.label(label);
                        egui::ComboBox::from_id_salt(label).selected_text(name(*slot)).width(200.0).show_ui(ui, |ui| {
                            for (id, n) in &tracks { ui.selectable_value(slot, Some(*id), n); }
                        });
                        ui.end_row();
                    }
                    ui.label("Lower by");
                    ui.add(egui::Slider::new(&mut settings.amount, 3.0..=30.0).suffix(" dB"));
                    ui.end_row();
                    ui.label("Speech above");
                    ui.add(egui::Slider::new(&mut settings.threshold, -60.0..=-10.0).suffix(" dB"))
                        .on_hover_text("How loud the dialogue must be to count as speech");
                    ui.end_row();
                    let seconds = |ui: &mut egui::Ui, label: &str, t: &mut Time, max: f64| {
                        ui.label(label);
                        let mut v = t.as_seconds();
                        if ui.add(egui::Slider::new(&mut v, 0.0..=max).suffix(" s")).changed() { *t = Time::seconds(v); }
                        ui.end_row();
                    };
                    seconds(ui, "Fade down", &mut settings.attack, 2.0);
                    seconds(ui, "Fade up", &mut settings.release, 3.0);
                    seconds(ui, "Hold", &mut settings.hold, 2.0);
                });
                ui.add_space(10.0);
                let ready = self.dialogue.is_some() && self.music.is_some() && self.dialogue != self.music;
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    if widgets::accent_button(ui, "Duck", "Lower the music under the speech", ready).clicked() { go = true; }
                    if widgets::plain_button(ui, "Close", "Close without changing anything", true).clicked() { close = true; }
                });
            });
        if go {
            let (Some(dialogue), Some(music)) = (self.dialogue, self.music) else { return };
            // The dialogue's waveforms; one still being read is asked for again with the next click.
            let project = editor.project().clone();
            let mut map: HashMap<Id, Arc<Waveform>> = HashMap::new();
            let mut waiting = false;
            if let Some(track) = project.track(dialogue) {
                for clip in &track.clips {
                    let Some(item) = project.media_item(clip.media_id) else { continue };
                    if !matches!(item.kind, MediaKind::Video | MediaKind::Audio) { continue; }
                    match waveforms.waveform(&editor.media_path(item)) {
                        Some(w) => { map.insert(item.id, w); }
                        None => waiting = true,
                    }
                }
            }
            if waiting && map.is_empty() {
                editor.show_message("The dialogue's sound is still being read: try again in a moment.");
                return;
            }
            let peak = |id: Id, r: editor_core::TimeRange| map.get(&id).map(|w| crate::analysis::silence::waveform_peak(w, r));
            let settings = *settings;
            let mut found = 0;
            editor.apply_change("Auto duck", |p| {
                let regions = p.auto_duck(dialogue, music, &peak, &settings).map_err(|e| e.to_string())?;
                found = regions.len();
                Ok(())
            });
            editor.show_message(match found {
                0 => "No speech was heard on that track: nothing changed.".to_string(),
                1 => "The music goes down under 1 stretch of speech.".to_string(),
                n => format!("The music goes down under {n} stretches of speech."),
            });
            close = true;
        }
        if close || modal.should_close() { self.open = false; }
    }
}

/// Clip → Reduce noise…, as the iPad's "Learn noise": the selected clip's background noise is learned in the
/// background (`analysis::noise`) and kept on its noise reduction, which is made when the clip has none. One undo
/// step; a small window shows the progress with a Cancel button.
#[derive(Default)]
pub struct NoiseLearner {
    clip: Option<Id>,
    job: super::analysis_jobs::JobSlot<Option<crate::media::audio_fx::repair::NoiseProfile>>,
}

impl NoiseLearner {
    /// Whether the clip has sound to learn from (a video or audio clip whose file part isn't empty).
    pub fn can_learn(editor: &Editor, clip: Id) -> bool {
        let p = editor.project();
        p.clip(clip).and_then(|c| p.media_item(c.media_id)).is_some_and(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
            && crate::analysis::noise::clip_range(p, clip).is_some()
    }

    pub fn start(&mut self, editor: &Editor) {
        let Some(clip) = editor.selection.filter(|&c| Self::can_learn(editor, c)) else { return };
        let p = editor.project();
        let (Some(item), Some(range)) = (p.clip(clip).and_then(|c| p.media_item(c.media_id)), crate::analysis::noise::clip_range(p, clip)) else { return };
        self.clip = Some(clip);
        self.job.start("Listening to the noise…", crate::analysis::noise::learn_noise(editor.media_path(item), range));
    }

    pub fn is_running(&self) -> bool { self.job.is_running() }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        use super::analysis_jobs::Finished;
        if let Some(done) = self.job.poll() {
            let Some(clip) = self.clip.take() else { return };
            match done {
                Finished::Done(Some(profile)) => {
                    let kept = editor.apply_change("Learn noise", |p| crate::analysis::noise::set_learned_noise(p, clip, &profile).map_err(|e| e.to_string()));
                    if kept.is_some() { editor.show_message("The clip's background noise is learned: its noise reduction takes out just that."); }
                }
                Finished::Done(None) => editor.show_message("The clip has no sound to learn the noise from."),
                Finished::Cancelled => {}
                Finished::Failed(why) => editor.show_message(why),
            }
            return;
        }
        if !self.job.is_running() { return; }
        egui::Window::new("Reduce noise").id(egui::Id::new("noise-learner")).collapsible(false).resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO)
            .frame(egui::Frame::popup(&ctx.style()).fill(theme::PANEL).inner_margin(14).corner_radius(4))
            .show(ctx, |ui| {
                ui.set_width(360.0);
                ui.label(RichText::new("The quietest moments of the clip are taken as its background noise.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                ui.add_space(6.0);
                self.job.progress_ui(ui);
            });
    }
}
