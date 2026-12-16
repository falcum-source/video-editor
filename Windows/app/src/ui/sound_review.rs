//! Sound review: one window for the two ways of fixing a timeline by its sound, as the iPad's sound tools sheet
//! (TimelineSoundReview.swift). "Silences" lists every pause found (with the settings above it), each to keep or cut
//! and to listen to, and cuts the ticked ones with their gaps closed; "Sync by sound" lines one recording up with
//! another. Each change is one undo step.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::silence;
use crate::analysis::sound_sync::{self, Recording};
use crate::editor::Editor;
use crate::media::waveform::{Waveform, Waveforms};
use editor_core::audio_sync::AudioSyncResult;
use editor_core::silence::SilenceSettings;
use editor_core::{Clip, Id, MediaKind, Project, Time, TimeRange, TrackKind};
use egui::RichText;
use std::collections::HashMap;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum Tab { #[default] Silences, Sync }

#[derive(Default)]
pub struct SoundReview {
    open: bool,
    tab: Tab,
    settings: SilenceSettings,
    /// The track listened to (None: every audible track).
    track: Option<Id>,
    found: Vec<TimeRange>,
    included: Vec<bool>,
    /// What the list was worked out for.
    shown_for: Option<(SilenceSettings, Option<Id>)>,
    running_for: Option<(SilenceSettings, Option<Id>)>,
    job: JobSlot<Vec<TimeRange>>,
    waiting_for_sound: bool,
    /// The pause being listened to.
    playing: Option<TimeRange>,
    confirming: bool,
    // Sync by sound.
    target: Option<Id>,
    reference: Option<Id>,
    sync_job: JobSlot<Vec<(Id, AudioSyncResult)>>,
    matched: Option<(Id, Id, AudioSyncResult)>,
    notice: Option<String>,
}

/// Clips whose own sound can be lined up: a sound of its own, at its own speed, not ramped.
fn sounds(p: &Project) -> Vec<Clip> {
    p.tracks.iter().flat_map(|t| t.clips.iter()).filter(|c| p.plays_own_sound(c) && !c.is_remapped()).cloned().collect()
}

/// "Track · name · time": how a clip is named in the pickers.
fn clip_title(p: &Project, clip: &Clip) -> String {
    let track = p.locate(clip.id).map(|(t, _)| p.tracks[t].name.clone()).unwrap_or_default();
    let name = p.media_item(clip.media_id).map(|m| m.name.clone()).unwrap_or_else(|| "Clip".into());
    format!("{track} · {name} · {}", p.settings.frame_rate.timecode(clip.start))
}

/// The clips a target can be lined up with: not its own linked clips, at the same speed.
fn references(p: &Project, target: Id) -> Vec<Clip> {
    let Some(clip) = p.clip(target) else { return vec![] };
    let own: Vec<Id> = p.linked_clips(target).iter().map(|c| c.id).collect();
    sounds(p).into_iter().filter(|c| c.id != target && !own.contains(&c.id) && c.speed == clip.speed).collect()
}

/// The pause ranges that are ticked.
fn ticked(found: &[TimeRange], included: &[bool]) -> Vec<TimeRange> {
    found.iter().zip(included).filter(|(_, on)| **on).map(|(r, _)| *r).collect()
}

fn total(ranges: &[TimeRange]) -> Time { ranges.iter().fold(Time::ZERO, |a, r| a + r.duration) }

impl SoundReview {
    pub fn is_open(&self) -> bool { self.open }
    pub fn open(&mut self, editor: &Editor) {
        let p = editor.project();
        let all = sounds(p);
        let selected = editor.selection.filter(|id| all.iter().any(|c| c.id == *id));
        self.target = selected.or_else(|| all.first().map(|c| c.id));
        self.reference = self.target.and_then(|t| references(p, t).first().map(|c| c.id));
        self.open = true;
        self.shown_for = None;
        self.matched = None;
        self.notice = None;
    }
    pub fn close(&mut self) { self.open = false; self.playing = None; self.confirming = false; }

    /// For the build's screenshots (DESTINOVA_DEMO_SCENE "sound-review", "sound-review-sync").
    pub fn set_up_demo(&mut self, editor: &Editor, sync: bool) {
        self.open(editor);
        self.tab = if sync { Tab::Sync } else { Tab::Silences };
        if !sync {
            // Pauses made up for the picture: the demo has no sound files to listen to.
            self.found = [(1.2, 0.8), (4.0, 1.5), (7.3, 0.6), (9.0, 2.1)].iter().map(|(a, b)| TimeRange::new(Time::seconds(*a), Time::seconds(*b))).collect();
            self.included = vec![true, true, false, true];
            self.shown_for = Some((self.settings, self.track));
        }
    }

    fn poll(&mut self, editor: &mut Editor) {
        if let Some(done) = self.job.poll() {
            if let Finished::Done(found) = done {
                self.included = vec![true; found.len()];
                self.found = found;
                self.shown_for = self.running_for;
            }
            self.running_for = None;
        }
        if let Some(done) = self.sync_job.poll() {
            match done {
                Finished::Done(found) => match (found.first(), self.target, self.reference) {
                    (Some((_, r)), Some(t), Some(rf)) => self.matched = Some((t, rf, *r)),
                    _ => { self.matched = None; self.notice = Some("The two sounds couldn't be matched. Try another reference.".into()); }
                },
                Finished::Failed(why) => self.notice = Some(why),
                _ => {}
            }
        }
        // A pause being listened to stops a little after it ends.
        if let Some(r) = self.playing {
            if !editor.is_playing() || editor.playhead() >= r.end() + Time::seconds(0.3) {
                if editor.is_playing() { editor.pause(); }
                self.playing = None;
            }
        }
    }

    /// Works the list out again when the settings or the timeline changed (in the background).
    fn refresh(&mut self, editor: &Editor, waveforms: &Waveforms, ctx: &egui::Context) {
        let key = (self.settings, self.track);
        if self.job.is_running() || self.shown_for == Some(key) { return; }
        let project = editor.project();
        let mut map: HashMap<Id, Arc<Waveform>> = HashMap::new();
        self.waiting_for_sound = false;
        for item in project.media.iter().filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio) && (m.kind == MediaKind::Audio || m.has_audio)) {
            match waveforms.waveform(&editor.media_path(item)) {
                Some(w) => { map.insert(item.id, w); }
                None => self.waiting_for_sound = true,
            }
        }
        if self.waiting_for_sound {
            ctx.request_repaint_after(std::time::Duration::from_millis(200));
            if map.is_empty() { return; }
        }
        let (p, settings, track) = (project.clone(), self.settings.clamped(), self.track);
        self.running_for = Some(key);
        self.job.start("Finding silences…", crate::analysis::job::Job::spawn("silence", move |cancel, progress| {
            cancel.check()?;
            progress(0.1);
            let ids = track.map(|t| vec![t]);
            Ok(silence::find_silences(&p, &map, &settings, ids.as_deref(), p.marked_range()))
        }));
    }

    fn start_sync(&mut self, editor: &Editor) {
        let p = editor.project();
        let (Some(t), Some(r)) = (self.target, self.reference) else { return };
        let recording = |c: &Clip| p.media_item(c.media_id).map(|m| Recording { path: editor.media_path(m), length: m.duration });
        let (Some(target), Some(reference)) = (p.clip(t).and_then(recording), p.clip(r).and_then(recording)) else { return };
        self.matched = None;
        self.notice = None;
        // Any match is shown, however weak: whether it can be applied is the window's say.
        self.sync_job.start("Listening…", sound_sync::find_clip_offsets(reference, vec![(t, target)], None, 0.0));
    }

    pub fn ui(&mut self, ctx: &egui::Context, editor: &mut Editor, waveforms: &Waveforms) {
        if !self.open { return; }
        self.poll(editor);
        if self.tab == Tab::Silences { self.refresh(editor, waveforms, ctx); }
        let busy = self.job.is_running() || self.sync_job.is_running();
        let mut open = true;
        egui::Window::new("Sound review").open(&mut open).collapsible(false).resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(440.0);
            ui.horizontal(|ui| {
                for (tab, name) in [(Tab::Silences, "Silences"), (Tab::Sync, "Sync by sound")] {
                    let r = ui.add_enabled(!self.sync_job.is_running(), egui::Button::new(name).selected(self.tab == tab).min_size(egui::vec2(120.0, theme::CONTROL)));
                    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, self.tab == tab, name));
                    if r.clicked() { self.tab = tab; }
                }
            });
            ui.separator();
            match self.tab {
                Tab::Silences => self.silences(ui, editor),
                Tab::Sync => self.sync(ui, editor),
            }
            if let Some(n) = &self.notice { ui.label(RichText::new(n).size(theme::SMALL_SIZE).color(theme::AMBER)); }
        });
        if !open { self.close(); }
        self.confirm_window(ctx, editor);
        let _ = busy;
    }

    fn silences(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let p = editor.project().clone();
        let tracks: Vec<(Id, String)> = p.tracks.iter().filter(|t| t.kind == TrackKind::Audio || t.kind == TrackKind::Video)
            .filter(|t| p.is_audible(t) && t.clips.iter().any(|c| p.plays_own_sound(c))).map(|t| (t.id, t.name.clone())).collect();
        ui.horizontal(|ui| {
            ui.label("Listen to");
            let shown = self.track.and_then(|id| tracks.iter().find(|t| t.0 == id)).map_or("All audible tracks".to_string(), |t| t.1.clone());
            let r = egui::ComboBox::from_id_salt("sound-review-track").selected_text(shown).width(220.0).show_ui(ui, |ui| {
                if ui.selectable_label(self.track.is_none(), "All audible tracks").clicked() { self.track = None; }
                for (id, name) in &tracks { if ui.selectable_label(self.track == Some(*id), name).clicked() { self.track = Some(*id); } }
            });
            r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Track to listen to"));
        });
        ui.label(RichText::new(if p.marked_range().is_some() { "Between the In and Out marks. Cuts affect all unlocked tracks." } else { "The whole timeline. Cuts affect all unlocked tracks." })
            .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        let s = &mut self.settings;
        let (lo, hi) = SilenceSettings::THRESHOLD_RANGE;
        ui.add(egui::Slider::new(&mut s.threshold, lo..=hi).text("Quieter than").suffix(" dB"));
        let mut min = s.min_length.as_seconds();
        if ui.add(egui::Slider::new(&mut min, 0.1..=4.0).text("Longer than").suffix(" s")).changed() { s.min_length = Time::seconds(min); }
        let mut pad = s.padding.as_seconds();
        if ui.add(egui::Slider::new(&mut pad, 0.0..=1.0).text("Keep around speech").suffix(" s")).changed() { s.padding = Time::seconds(pad); }
        ui.add_space(4.0);
        self.job.progress_ui(ui);
        if self.waiting_for_sound { ui.label(RichText::new("Reading the sound…").size(theme::SMALL_SIZE).color(theme::TEXT_DIM)); }
        let rate = p.settings.frame_rate;
        let picked = ticked(&self.found, &self.included);
        ui.horizontal(|ui| {
            ui.label(format!("{} of {} · {}", picked.len(), self.found.len(), rate.timecode(total(&picked))));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let all = self.included.iter().all(|b| *b);
                if widgets::plain_button(ui, if self.included.iter().any(|b| *b) && !all { "Select all" } else if all { "Clear" } else { "Select all" }, "Select or clear every pause", !self.found.is_empty()).clicked() {
                    self.included.iter_mut().for_each(|b| *b = !all);
                }
            });
        });
        egui::ScrollArea::vertical().max_height(200.0).auto_shrink([false, true]).show(ui, |ui| {
            if self.found.is_empty() && !self.job.is_running() && !self.waiting_for_sound {
                ui.label(RichText::new("No pauses found with these settings.").color(theme::TEXT_DIM));
            }
            let mut play: Option<TimeRange> = None;
            for (i, range) in self.found.clone().into_iter().enumerate() {
                ui.horizontal(|ui| {
                    let mut on = self.included.get(i).copied().unwrap_or(false);
                    let label = format!("Cut the pause at {}", rate.timecode(range.start));
                    let r = ui.checkbox(&mut on, format!("{}   {:.2} s", rate.timecode(range.start), range.duration.as_seconds()));
                    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, label.clone()));
                    if let Some(b) = self.included.get_mut(i) { *b = on; }
                    let playing = self.playing == Some(range);
                    let (icon, tip) = if playing { (super::icons::PAUSE, "Stop listening") } else { (super::icons::PLAY, "Listen to this pause") };
                    if widgets::icon_button(ui, icon, tip, true).clicked() { play = Some(range); }
                });
            }
            if let Some(range) = play {
                if self.playing == Some(range) { editor.pause(); self.playing = None; }
                else {
                    editor.pause();
                    editor.seek((range.start - Time::seconds(0.3)).max(Time::ZERO));
                    self.playing = Some(range);
                    editor.play();
                }
            }
        });
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let ready = !picked.is_empty() && !self.job.is_running() && self.shown_for == Some((self.settings, self.track));
            if widgets::accent_button(ui, &format!("Remove {} pause{}", picked.len(), if picked.len() == 1 { "" } else { "s" }), "Remove the ticked pauses and close the gaps", ready).clicked() {
                self.confirming = true;
            }
            if widgets::plain_button(ui, "Close", "Close the sound review", true).clicked() { self.close(); }
        });
    }

    fn confirm_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        if !self.confirming { return; }
        let picked = ticked(&self.found, &self.included);
        let rate = editor.project().settings.frame_rate;
        let (mut yes, mut no) = (false, false);
        let modal = egui::Modal::new(egui::Id::new("sound-review-confirm")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(340.0);
            ui.label(RichText::new(format!("Remove {} pauses ({})?", picked.len(), rate.timecode(total(&picked)))).font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
            ui.add_space(4.0);
            ui.label("This shortens all unlocked tracks, including video. Locked tracks stay in place.");
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if widgets::accent_button(ui, "Remove and close gaps", "Remove the pauses and close the gaps", true).clicked() { yes = true; }
                if widgets::plain_button(ui, "Cancel", "Keep the pauses", true).clicked() { no = true; }
            });
        });
        if yes {
            editor.apply_change("Remove silences", |p| p.remove_silences(&picked, None).map(|_| ()).map_err(|e| e.to_string()));
            self.shown_for = None;
            self.confirming = false;
        }
        if no || modal.should_close() { self.confirming = false; }
    }

    fn sync(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let p = editor.project().clone();
        let all = sounds(&p);
        let refs = self.target.map(|t| references(&p, t)).unwrap_or_default();
        if refs.is_empty() {
            ui.label(RichText::new("Choose two recordings that aren't linked and play at the same speed (a ramped or reversed clip can't be used).").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        }
        let name_of = |id: Option<Id>| id.and_then(|i| p.clip(i)).map(|c| clip_title(&p, c)).unwrap_or_else(|| "None".into());
        egui::Grid::new("sound-review-sync").num_columns(2).spacing([10.0, 6.0]).show(ui, |ui| {
            ui.label("Move");
            let r = egui::ComboBox::from_id_salt("sound-review-target").selected_text(name_of(self.target)).width(320.0).show_ui(ui, |ui| {
                for c in &all { if ui.selectable_label(self.target == Some(c.id), clip_title(&p, c)).clicked() { self.target = Some(c.id); } }
            });
            r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Recording to move"));
            ui.end_row();
            ui.label("Keep fixed");
            let r = egui::ComboBox::from_id_salt("sound-review-reference").selected_text(name_of(self.reference)).width(320.0).show_ui(ui, |ui| {
                for c in &refs { if ui.selectable_label(self.reference == Some(c.id), clip_title(&p, c)).clicked() { self.reference = Some(c.id); } }
            });
            r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Recording to keep fixed"));
            ui.end_row();
        });
        // A new choice forgets an old match; the target's reference is kept valid.
        if self.matched.is_some_and(|(t, r, _)| Some(t) != self.target || Some(r) != self.reference) { self.matched = None; }
        if self.reference.is_some_and(|r| !refs.iter().any(|c| c.id == r)) { self.reference = refs.first().map(|c| c.id); }
        ui.label(RichText::new("The moving recording's linked picture and sound move together.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        self.sync_job.progress_ui(ui);
        let rate = p.settings.frame_rate;
        let mut apply = None;
        if let Some((t, r, m)) = self.matched {
            ui.separator();
            ui.label(format!("Confidence  {:.0}%", m.confidence * 100.0));
            match p.synced_start(t, r, m.offset) {
                Ok(start) => {
                    ui.label(format!("New start  {}", rate.timecode(start.max(Time::ZERO))));
                    if m.confidence < AudioSyncResult::TRUSTWORTHY {
                        ui.label(RichText::new("The match is too weak to apply. Try another reference.").color(theme::AMBER));
                    } else if start < Time::ZERO {
                        ui.label(RichText::new(format!("The first {} will be trimmed before the timeline starts.", rate.timecode(Time::ZERO - start))).color(theme::AMBER));
                    } else if p.clip(t).is_some_and(|c| c.start == start) {
                        ui.label(RichText::new("Already in sync.").color(theme::ACCENT));
                    }
                    if m.confidence >= AudioSyncResult::TRUSTWORTHY { apply = Some((t, r, m.offset)); }
                }
                Err(_) => { ui.label(RichText::new("These two can't be lined up.").color(theme::AMBER)); }
            }
        }
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let can_listen = self.target.is_some() && self.reference.is_some() && !self.sync_job.is_running();
            if widgets::plain_button(ui, "Listen", "Find where the two recordings line up", can_listen).clicked() { self.start_sync(editor); }
            let changes = apply.is_some_and(|(t, r, o)| p.synced_start(t, r, o).ok().is_some_and(|s| p.clip(t).is_some_and(|c| c.start != s)));
            if widgets::accent_button(ui, "Sync", "Move the recording so the two line up", changes).clicked() {
                if let Some((t, r, o)) = apply {
                    editor.apply_change("Sync by sound", |p| p.sync_clips(r, &[(t, o)]).map(|_| ()).map_err(|e| e.to_string()));
                    self.matched = None;
                }
            }
            if widgets::plain_button(ui, "Close", "Close the sound review", true).clicked() { self.close(); }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(a: f64, b: f64) -> TimeRange { TimeRange::new(Time::seconds(a), Time::seconds(b)) }

    #[test]
    fn only_the_ticked_pauses_are_cut_and_counted() {
        let found = vec![r(1.0, 0.5), r(3.0, 1.0), r(6.0, 2.0)];
        let picked = ticked(&found, &[true, false, true]);
        assert_eq!(picked, vec![r(1.0, 0.5), r(6.0, 2.0)]);
        assert_eq!(total(&picked), Time::seconds(2.5));
        assert!(ticked(&found, &[false, false, false]).is_empty());
    }

    #[test]
    fn references_leave_out_the_clip_itself_its_links_and_other_speeds() {
        let p = crate::store::demo_project().unwrap();
        let all = sounds(&p);
        assert!(!all.is_empty());
        let t = all[0].id;
        let refs = references(&p, t);
        assert!(refs.iter().all(|c| c.id != t));
        let own: Vec<Id> = p.linked_clips(t).iter().map(|c| c.id).collect();
        assert!(refs.iter().all(|c| !own.contains(&c.id)));
        assert!(references(&p, Id::new()).is_empty());
    }

    #[test]
    fn removing_the_ticked_pauses_is_one_undo_step() {
        let p = crate::store::demo_project().unwrap();
        let mut e = Editor::new(std::env::temp_dir().join(format!("destinova-sr-{}", Id::new())), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let before = e.project().duration();
        let cut = vec![r(1.0, 0.5)];
        assert!(e.apply_change("Remove silences", |p| p.remove_silences(&cut, None).map(|_| ()).map_err(|e| e.to_string())).is_some());
        assert!(e.project().duration() < before);
        assert!(e.project().problems().is_empty());
        e.undo();
        assert_eq!(e.project().duration(), before);
    }

    #[test]
    fn a_pause_being_played_stops_after_it() {
        let mut s = SoundReview::default();
        let mut e = Editor::new(std::env::temp_dir().join(format!("destinova-sr-{}", Id::new())), crate::store::demo_project().unwrap(),
            crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        s.playing = Some(r(1.0, 0.5));
        s.poll(&mut e);
        assert!(s.playing.is_none(), "nothing is playing, so nothing is being listened to");
    }
}
