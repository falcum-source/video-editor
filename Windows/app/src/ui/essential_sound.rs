//! The Essential Sound card, like Premiere's: say what a clip is (Dialogue, Music, Sound effect, Ambience) and get a
//! few plain controls for that kind, each built on what is already there: matching loudness (measured on the clip
//! alone, then its volume set), noise reduction, voice clarity, reverb and level, and ducking music under dialogue
//! (the Auto duck window). The kind is kept on the clip as `"audioRole"` in its extra fields: the iPad doesn't use it
//! but keeps it. Every change is one undo step.

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::job::{AnalysisError, Job};
use crate::editor::Editor;
use crate::media::audio_fx::{LoudnessReport, LoudnessTarget};
use editor_core::audio_effects::AudioEffect;
use editor_core::{Clip, EditError, Id, MediaKind, Project, TimeRange};
use egui::RichText;

/// What a clip's sound is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role { Dialogue, Music, Effects, Ambience }

impl Role {
    pub const ALL: [Role; 4] = [Role::Dialogue, Role::Music, Role::Effects, Role::Ambience];
    pub const KEY: &'static str = "audioRole";

    pub fn raw(self) -> &'static str { match self { Role::Dialogue => "dialogue", Role::Music => "music", Role::Effects => "effects", Role::Ambience => "ambience" } }
    pub fn title(self) -> &'static str { match self { Role::Dialogue => "Dialogue", Role::Music => "Music", Role::Effects => "Sound effects", Role::Ambience => "Ambience" } }
    pub fn of(clip: &Clip) -> Option<Role> {
        let raw = clip.extra.get(Role::KEY)?.as_str()?;
        Role::ALL.into_iter().find(|r| r.raw() == raw)
    }
}

/// Gives a clip its kind (None: untagged).
pub fn set_role(p: &mut Project, clip: Id, role: Option<Role>) -> Result<(), EditError> {
    p.adjust(clip, |c| match role { Some(r) => { c.extra.insert(Role::KEY.into(), r.raw().into()); } None => { c.extra.remove(Role::KEY); } })
}

/// The linear gain for decibels.
fn linear(db: f64) -> f64 { 10f64.powf(db / 20.0) }

/// The clip's level in dB (volume 1 is 0 dB; silence is the bottom of the slider).
fn level_db(clip: &Clip) -> f64 { if clip.volume > 0.0 { (20.0 * clip.volume.log10()).clamp(-40.0, 12.0) } else { -40.0 } }

/// The volume that brings a clip measured at `measured` LUFS (with its volume now) to `target`: its volume times
/// the gain, kept within what a clip's volume may be (0…4).
pub fn matched_volume(volume: f64, report: &LoudnessReport, target: LoudnessTarget) -> Option<f64> {
    report.gain_to(target).map(|db| (volume * linear(db)).clamp(0.0, 4.0))
}

/// A project of only this clip, to measure it alone.
fn alone(p: &Project, clip: Id) -> Project {
    let mut only = p.clone();
    for t in only.tracks.iter_mut() { t.clips.retain(|c| c.id == clip); }
    only
}

#[derive(Default)]
pub struct EssentialSound {
    job: JobSlot<LoudnessReport>,
    /// The clip being measured and the loudness it is to reach.
    measuring: Option<(Id, LoudnessTarget)>,
    problem: Option<(Id, String)>,
    /// What the last matching found: the clip, its loudness before, and where it was brought.
    said: Option<(Id, String)>,
    /// "Duck under dialogue" was pressed: the editor screen opens the Auto duck window.
    ask_duck: bool,
}

impl EssentialSound {
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    /// True once after "Duck under dialogue" was pressed.
    pub fn take_duck_request(&mut self) -> bool { std::mem::take(&mut self.ask_duck) }

    fn start(&mut self, editor: &mut Editor, clip: &Clip, target: LoudnessTarget) {
        editor.pause();
        let (project, folder) = (alone(editor.root_project(), clip.id), editor.media_folder());
        let range = TimeRange::new(clip.start, clip.duration);
        self.problem = None;
        self.said = None;
        self.measuring = Some((clip.id, target));
        self.job.start("Measuring the loudness…", Job::spawn("Measure loudness", move |cancel, report| {
            crate::media::measure_loudness(&project, &folder, Some(range), report, &|| cancel.is_cancelled()).map_err(|e| {
                if cancel.is_cancelled() { AnalysisError::Cancelled } else { AnalysisError::Failed(e) }
            })
        }));
    }

    /// Picks up a finished measurement (also while the card is hidden) and sets the clip's volume.
    pub fn poll(&mut self, editor: &mut Editor) {
        let Some(end) = self.job.poll() else { return };
        let Some((id, target)) = self.measuring.take() else { return };
        match end {
            Finished::Done(report) => {
                let Some(clip) = editor.project().clip(id).cloned() else { return };
                match matched_volume(clip.volume, &report, target) {
                    Some(volume) => {
                        editor.edit("Match loudness", |p| p.adjust(id, |c| c.volume = volume));
                        self.said = Some((id, format!("Was {:.1} LUFS, now about {:.0} LUFS.", report.integrated.unwrap_or(0.0), target.lufs())));
                    }
                    None => self.problem = Some((id, "That clip is silent: there is nothing to match.".into())),
                }
            }
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some((id, why)),
        }
    }
}

/// The effect of a kind on the clip, if it has one.
fn effect(clip: &Clip, raw: &str) -> Option<AudioEffect> { clip.audio_effect_list().into_iter().flatten().find(|e| e.kind == raw) }

/// A switch for an effect with one setting, and that setting's slider while it is on.
fn effect_row(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, label: &str, raw: &str, key: &str, default: f64, tip: &str, locked: bool) {
    let current = effect(clip, raw);
    let mut on = current.as_ref().is_some_and(|e| e.enabled);
    ui.horizontal(|ui| {
        if ui.add_enabled(!locked, egui::Checkbox::new(&mut on, label)).on_hover_text(tip).changed() {
            let id = clip.id;
            match &current {
                Some(e) => { let eid = e.id; editor.edit("Essential sound", |p| p.set_audio_effect_enabled(eid, id, on)); }
                None => { editor.edit("Essential sound", |p| {
                    let e = p.add_audio_effect(raw, id)?;
                    p.set_audio_effect_parameter(key, e.id, id, default, None)
                }); }
            }
        }
    });
    if let Some(e) = current.filter(|e| e.enabled) {
        let mut v = e.value(key, editor_core::Time::ZERO);
        let range = e.info().and_then(|i| i.param(key)).map_or((0.0, 1.0), |p| (p.min, p.max));
        ui.horizontal(|ui| {
            ui.add_space(18.0);
            if ui.add_enabled(!locked, egui::Slider::new(&mut v, range.0..=range.1).show_value(true)).changed() {
                let (id, eid) = (clip.id, e.id);
                editor.edit("Essential sound", |p| p.set_audio_effect_parameter(key, eid, id, v, None));
            }
        });
    }
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut EssentialSound) {
    state.poll(editor);
    widgets::section(ui, "Essential sound");
    let Some(clip) = editor.selected_clip().cloned() else { hint(ui, "Select a clip with sound to tune it."); return };
    let has_sound = editor.project().media_item(clip.media_id).is_some_and(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
        && editor.project().has_sound(&clip);
    if !has_sound { hint(ui, "Only clips with sound can be tuned here."); return; }
    let id = clip.id;
    let locked = editor.project().locate(id).is_some_and(|(t, _)| editor.project().tracks[t].locked);
    let role = Role::of(&clip);
    ui.horizontal_wrapped(|ui| {
        for r in Role::ALL {
            let on = role == Some(r);
            let b = ui.add_enabled(!locked, egui::Button::new(RichText::new(r.title()).color(if on { theme::ACCENT } else { *theme::TEXT })).selected(on).min_size(egui::vec2(0.0, theme::CONTROL)));
            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("This clip is {}", r.title())));
            if b.clicked() { editor.edit("Audio type", |p| set_role(p, id, if on { None } else { Some(r) })); }
        }
    });
    let Some(role) = role else { hint(ui, "Choose what this is to see its controls."); return };

    let measuring = state.job.is_running();
    let loudness = |ui: &mut egui::Ui, state: &mut EssentialSound, editor: &mut Editor| {
        ui.label(RichText::new("Match loudness").color(theme::TEXT_DIM));
        ui.horizontal_wrapped(|ui| {
            for (name, target) in [("−23 LUFS (broadcast)", LoudnessTarget::Broadcast), ("−16 LUFS (online)", LoudnessTarget::Podcast), ("−14 LUFS (streaming)", LoudnessTarget::Streaming)] {
                let b = widgets::plain_button(ui, name, "Measure this clip and set its volume to reach this loudness", !locked && !measuring);
                if b.clicked() { state.start(editor, &clip, target); }
            }
        });
    };
    match role {
        Role::Dialogue => {
            loudness(ui, state, editor);
            effect_row(ui, editor, &clip, "Reduce noise", "denoise", "amount", 0.6, "Takes down hiss and steady background noise", locked);
            effect_row(ui, editor, &clip, "Clarity", "enhanceVoice", "strength", editor_core::audio_effects::VOICE_STRENGTH, "Makes speech clearer and more even", locked);
            effect_row(ui, editor, &clip, "Remove hum", "deHum", "amount", 1.0, "Takes out mains hum and its buzz", locked);
        }
        Role::Music => {
            loudness(ui, state, editor);
            effect_row(ui, editor, &clip, "Stereo width", "stereoWidth", "width", 1.0, "0 is mono, 1 the sound as it is, 2 twice as wide", locked);
            if widgets::plain_button(ui, "Duck under dialogue…", "Lower the music while someone speaks (the Auto duck window)", !locked).clicked() { state.ask_duck = true; }
        }
        Role::Effects | Role::Ambience => {
            let mut db = level_db(&clip);
            ui.horizontal(|ui| {
                ui.label(RichText::new("Level").color(theme::TEXT_DIM));
                if ui.add_enabled(!locked, egui::Slider::new(&mut db, -40.0..=12.0).suffix(" dB")).changed() {
                    editor.edit("Level", |p| p.adjust(id, |c| c.volume = if db <= -40.0 { 0.0 } else { linear(db) }));
                }
            });
            effect_row(ui, editor, &clip, "Reverb", "reverb", "mix", 0.3, "Puts the sound in a room", locked);
            effect_row(ui, editor, &clip, "Stereo width", "stereoWidth", "width", 1.0, "0 is mono, 1 the sound as it is, 2 twice as wide", locked);
            if role == Role::Ambience {
                effect_row(ui, editor, &clip, "Soften the highs", "lowPass", "frequency", 8000.0, "Takes the edge off the top, so it sits behind the dialogue", locked);
            }
        }
    }
    if measuring { state.job.progress_ui(ui); }
    if let Some((c, said)) = &state.said { if *c == id { hint(ui, said); } }
    if let Some((c, why)) = &state.problem { if *c == id { ui.label(RichText::new(why).color(theme::AMBER).size(theme::SMALL_SIZE)); } }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, PlaceMode, Time};

    fn project() -> (Project, Id) {
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "talk".into(), kind: MediaKind::Video, file_name: "talk.mp4".into(), duration: Time::seconds(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        let clip = p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        (p, clip.id)
    }

    #[test]
    fn a_kind_is_kept_on_the_clip_and_taken_off() {
        let (mut p, id) = project();
        assert_eq!(Role::of(p.clip(id).unwrap()), None);
        set_role(&mut p, id, Some(Role::Music)).unwrap();
        assert_eq!(Role::of(p.clip(id).unwrap()), Some(Role::Music));
        assert_eq!(p.clip(id).unwrap().extra.get("audioRole").and_then(|v| v.as_str()), Some("music"));
        set_role(&mut p, id, None).unwrap();
        assert_eq!(Role::of(p.clip(id).unwrap()), None);
        assert!(p.problems().is_empty());
    }

    #[test]
    fn matching_loudness_scales_the_volume_and_keeps_it_in_range() {
        let report = |lufs: f64| LoudnessReport { integrated: Some(lufs), loudness_range: 5.0, true_peak: None, sample_peak: None, max_momentary: None, max_short_term: None, seconds: 10.0 };
        // 6 dB too quiet: the volume doubles (about).
        let v = matched_volume(1.0, &report(-29.0), LoudnessTarget::Broadcast).unwrap();
        assert!((v - 1.995).abs() < 0.01, "{v}");
        // Far too quiet: no more than the clip's volume can be.
        assert_eq!(matched_volume(1.0, &report(-60.0), LoudnessTarget::Streaming), Some(4.0));
        // Silence: nothing to match.
        assert_eq!(matched_volume(1.0, &LoudnessReport { integrated: None, ..report(0.0) }, LoudnessTarget::Broadcast), None);
    }

    #[test]
    fn measuring_a_clip_alone_leaves_only_it() {
        let (mut p, id) = project();
        let track = p.track_for(MediaKind::Video).unwrap();
        let item = p.media[0].id;
        p.insert(item, track, Time::seconds(30.0), PlaceMode::NearestFree, false).unwrap();
        let only = alone(&p, id);
        assert_eq!(only.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).collect::<Vec<_>>(), vec![id]);
    }

    #[test]
    fn the_level_slider_reads_the_volume_in_decibels() {
        let (mut p, id) = project();
        p.adjust(id, |c| c.volume = 0.5).unwrap();
        assert!((level_db(p.clip(id).unwrap()) + 6.02).abs() < 0.05);
        p.adjust(id, |c| c.volume = 0.0).unwrap();
        assert_eq!(level_db(p.clip(id).unwrap()), -40.0);
    }
}
