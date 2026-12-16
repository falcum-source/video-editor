//! The Transcript tab: the words said on the timeline as text, to edit the timeline by editing the words (as the
//! iPad's text editing). Click a word to put the playhead there, Shift-click to select a run of words; "Delete" takes
//! them out of the timeline and closes the gap, "Lift" leaves a gap. "Remove fillers" cuts the ums and long pauses,
//! shaded on the timeline first. The words come from each file's transcript (analysis/transcripts.rs); files
//! without one are listened to in the background. Every change is one undo step.

use super::analysis_jobs::{Finished, JobSlot};
use super::{theme, widgets};
use crate::analysis::transcripts;
use crate::editor::Editor;
use editor_core::transcript::{FillerSettings, Transcript, TimelineWord, TranscriptCut};
use editor_core::{Id, TimeRange};
use egui::{Color32, RichText};
use std::collections::HashMap;

/// Words to a line of the list (the list draws only the lines on screen).
const WORDS_PER_LINE: usize = 6;

#[derive(Default)]
pub struct TranscriptPanel {
    transcripts: HashMap<Id, Transcript>,
    /// The project folder the transcripts were read for (they are read again for another).
    loaded_for: Option<std::path::PathBuf>,
    job: JobSlot<Vec<Transcript>>,
    /// The words on the timeline now, in the order heard.
    words: Vec<TimelineWord>,
    anchor: Option<usize>,
    focus: Option<usize>,
    query: String,
    fillers: Option<FillerSettings>,
    /// What "Remove fillers" would cut, while its section is open.
    cuts: Vec<TranscriptCut>,
    censor: super::censor_section::CensorSection,
    /// The words and the untranscribed files, worked out for this project (`Editor::project_key`) and these
    /// transcripts (`transcripts_changed`): worked out again only when either changes (it took a millisecond every
    /// frame).
    known: Option<((u64, usize), u64, Vec<Id>)>,
    /// Goes up when transcripts are loaded or added.
    transcripts_changed: u64,
}

impl TranscriptPanel {
    /// Every frame: finished listening is kept, the words follow the timeline.
    pub fn tick(&mut self, editor: &mut Editor) {
        if self.loaded_for.as_deref() != Some(editor.folder.as_path()) {
            let media: Vec<Id> = editor.root_project().media.iter().map(|m| m.id).collect();
            self.transcripts = transcripts::load_all(&editor.folder, &media);
            self.transcripts_changed += 1;
            self.loaded_for = Some(editor.folder.clone());
        }
        if let Some(done) = self.job.poll() {
            match done {
                Finished::Done(made) => {
                    for t in made {
                        let _ = transcripts::save(&editor.folder, &t);
                        self.transcripts.insert(t.media_id, t);
                        self.transcripts_changed += 1;
                    }
                }
                Finished::Failed(why) => editor.show_message(why),
                Finished::Cancelled => {}
            }
        }
    }

    /// For the build's screenshot (DESTINOVA_DEMO_SCENE "transcript"): made-up words for the demo's first video, and
    /// the Remove fillers section open.
    pub fn set_up_demo(&mut self, editor: &Editor) {
        let Some(media) = editor.project().media.iter().find(|m| m.kind == editor_core::MediaKind::Video && m.has_audio) else { return };
        let s = editor_core::Time::seconds;
        let text = "so um welcome back to the channel today we are going to look at the coast um and why it is worth the trip \
                    you know the light here is unlike anywhere else and the water is clear";
        let words: Vec<editor_core::transcript::TranscriptWord> = text.split_whitespace().enumerate()
            .map(|(i, w)| editor_core::transcript::TranscriptWord::new(w, s(0.2 + i as f64 * 0.38), s(0.3), 0.9, None)).collect();
        self.transcripts.insert(media.id, Transcript::new(media.id, "en-US", words, vec![]));
        self.transcripts_changed += 1;
        self.loaded_for = Some(editor.folder.clone());
        self.fillers = Some(FillerSettings::default());
    }

    pub fn progress(&self) -> Option<f64> { self.job.progress() }

    /// What "Remove fillers" would cut (the timeline shades it), when its section is open.
    pub fn cut_preview(&self) -> Vec<TimeRange> { self.cuts.iter().map(|c| c.range).collect() }

    /// Media on the timeline with sound but no transcript yet.
    fn untranscribed(&self, editor: &Editor) -> Vec<Id> {
        editor.project().untranscribed_media(&self.transcripts)
    }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let key = (editor.project_key(), self.transcripts_changed);
        if self.known.as_ref().is_none_or(|(k, n, _)| (*k, *n) != key) {
            self.words = editor.project().timeline_words(&self.transcripts, true);
            self.known = Some((key.0, key.1, self.untranscribed(editor)));
        }
        let missing = self.known.as_ref().map(|k| k.2.clone()).unwrap_or_default();
        ui.add_space(4.0);
        if !missing.is_empty() {
            ui.horizontal_wrapped(|ui| {
                ui.label(RichText::new(format!("{} file{} on the timeline {} no transcript yet.", missing.len(),
                    if missing.len() == 1 { "" } else { "s" }, if missing.len() == 1 { "has" } else { "have" })).color(theme::TEXT_DIM));
            });
            let available = crate::analysis::speech::speech_available();
            let ready = available.is_ok() && !self.job.is_running();
            if widgets::accent_button(ui, "Transcribe", "Listen to the files and write their transcripts", ready).clicked() {
                let files: Vec<(Id, std::path::PathBuf)> = missing.iter()
                    .filter_map(|id| editor.project().media_item(*id).map(|m| (*id, editor.media_path(m)))).collect();
                self.job.start("Listening…", transcripts::transcribe_job(files));
            }
            if let Err(why) = available { ui.label(RichText::new(why.to_string()).size(theme::SMALL_SIZE).color(theme::DANGER)); }
        }
        self.job.progress_ui(ui);
        if self.words.is_empty() {
            if missing.is_empty() {
                super::widgets::empty_state(ui, super::icons::TYPE, "No speech on the timeline", "Clips with talking in them show their words here, to edit by text.");
            }
            self.cuts.clear();
            return;
        }
        // Words that went away with an edit are no longer selected.
        let n = self.words.len();
        if self.anchor.is_some_and(|a| a >= n) || self.focus.is_some_and(|f| f >= n) { self.anchor = None; self.focus = None; }
        let found: Vec<(usize, usize)> = if self.query.trim().is_empty() { vec![] } else {
            let texts: Vec<String> = self.words.iter().map(|w| w.text.clone()).collect();
            editor_core::transcript::search::matches(&self.query, &texts)
        };
        ui.horizontal(|ui| {
            let search = ui.add(egui::TextEdit::singleline(&mut self.query).hint_text("Search the words").desired_width(ui.available_width() - 60.0));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.query.clone(), "", "Search the transcript"));
            if !self.query.trim().is_empty() {
                ui.label(RichText::new(format!("{}", found.len())).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            }
        });
        // A search's first find: Enter puts the playhead there.
        if ui.input(|i| i.key_pressed(egui::Key::Enter)) && !self.query.trim().is_empty() {
            if let Some(&(first, _)) = found.first() { self.select(editor, first, first, false); }
        }
        self.edit_bar(ui, editor);
        self.fillers_section(ui, editor);
        self.censor.ui(ui, editor, &self.transcripts);
        ui.add_space(2.0);
        let playhead = editor.playhead();
        let lines = n.div_ceil(WORDS_PER_LINE);
        let selected = self.selected();
        let row_height = theme::ROW + 2.0;
        let mut clicked: Option<(usize, bool)> = None;
        egui::ScrollArea::vertical().id_salt("transcript-words").auto_shrink([false, false]).show_rows(ui, row_height, lines, |ui, range| {
            for line in range {
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 3.0;
                    for i in line * WORDS_PER_LINE..((line + 1) * WORDS_PER_LINE).min(n) {
                        let w = &self.words[i];
                        let is_selected = selected.is_some_and(|(a, b)| i >= a && i <= b);
                        let is_found = found.iter().any(|&(a, b)| i >= a && i <= b);
                        let playing = w.range.contains(playhead);
                        let cut = self.cuts.iter().any(|c| c.words.is_some_and(|(a, b)| i >= a && i <= b));
                        let mut text = RichText::new(&w.text).size(theme::TEXT_SIZE);
                        text = if cut { text.strikethrough().color(theme::DANGER) } else if w.confidence > 0.0 && w.confidence < 0.4 { text.color(theme::TEXT_DIM) } else { text.color(theme::TEXT) };
                        let fill = if is_selected { *theme::ACCENT_DIM } else if is_found { Color32::from_rgb(110, 90, 20) } else if playing { *theme::HOVER } else { Color32::TRANSPARENT };
                        let b = ui.add(egui::Button::new(text).fill(fill).frame(true).min_size(egui::vec2(0.0, row_height - 4.0)));
                        b.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Word {}", w.text)));
                        if b.clicked() { clicked = Some((i, ui.input(|i| i.modifiers.shift))); }
                    }
                });
            }
        });
        if let Some((i, shift)) = clicked {
            let from = if shift { self.anchor.unwrap_or(i) } else { i };
            self.select(editor, from, i, shift);
        }
        // Delete and Backspace act on the selected words when no text box has the keys.
        if !ui.ctx().wants_keyboard_input() && selected.is_some() && ui.rect_contains_pointer(ui.min_rect().expand(300.0)) {
            let (delete, shift) = ui.input(|i| (i.key_pressed(egui::Key::Delete) || i.key_pressed(egui::Key::Backspace), i.modifiers.shift));
            if delete { self.remove_selected(editor, !shift); }
        }
    }

    /// The selected words' first and last index.
    fn selected(&self) -> Option<(usize, usize)> {
        let (a, f) = (self.anchor?, self.focus?);
        Some((a.min(f), a.max(f)))
    }

    fn select(&mut self, editor: &mut Editor, anchor: usize, focus: usize, keep_playhead: bool) {
        self.anchor = Some(anchor);
        self.focus = Some(focus);
        if !keep_playhead {
            if let Some(w) = self.words.get(anchor) { editor.pause(); editor.seek(editor.project().settings.frame_rate.snap(w.start())); }
        }
    }

    fn edit_bar(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let sel = self.selected();
        ui.horizontal(|ui| {
            let text = match sel { Some((a, b)) => format!("{} word{} selected", b - a + 1, if b == a { "" } else { "s" }), None => "Click words to select them".into() };
            ui.label(RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if widgets::plain_button(ui, "Lift", "Remove the selected words and leave a gap", sel.is_some()).clicked() { self.remove_selected(editor, false); }
                if widgets::plain_button(ui, "Delete", &super::shortcuts::tip("Remove the selected words and close the gap", super::shortcuts::Action::Delete), sel.is_some()).clicked() { self.remove_selected(editor, true); }
            });
        });
    }

    /// The selected words taken out of the timeline: the gap closed (`ripple`) or left.
    fn remove_selected(&mut self, editor: &mut Editor, ripple: bool) {
        let Some((a, b)) = self.selected() else { return };
        let Some(range) = editor.project().timeline_range_of_words(&self.words, a, b) else { return };
        let name = if ripple { "Delete words" } else { "Lift words" };
        let done = editor.edit(name, |p| if ripple { p.extract_ranges(&[range], None) } else { p.lift_ranges(&[range], None) });
        if done {
            self.anchor = None;
            self.focus = None;
            // The playhead stays on the same moment of the speech.
            if ripple {
                let cuts = editor.project().normalized_cuts(&[range]);
                let at = editor_core::Project::time_after_cuts(editor.playhead(), &cuts);
                editor.seek(at);
            }
        }
    }

    /// "Remove fillers": the section opens to show what would go (struck through here and shaded on the timeline).
    fn fillers_section(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let open = self.fillers.is_some();
        let mut toggle = false;
        ui.horizontal(|ui| {
            if widgets::plain_button(ui, if open { "Close fillers" } else { "Remove fillers…" }, "Find ums and long pauses and cut them out", true).clicked() { toggle = true; }
            if open { ui.label(RichText::new(format!("{} found", self.cuts.len())).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)); }
        });
        if toggle {
            if open { self.fillers = None; self.cuts.clear(); } else {
                let mut s = FillerSettings::default();
                if let Some(t) = self.transcripts.values().next() { s.language = t.locale.clone(); }
                self.fillers = Some(s);
            }
        }
        let Some(s) = &mut self.fillers else { return };
        ui.horizontal_wrapped(|ui| {
            ui.checkbox(&mut s.remove_fillers, "Ums and ahs");
            ui.checkbox(&mut s.remove_pauses, "Long pauses");
            let mut pause = s.min_pause.as_seconds();
            if ui.add(egui::Slider::new(&mut pause, 0.3..=3.0).text("longer than").suffix(" s")).changed() { s.min_pause = editor_core::Time::seconds(pause); }
        });
        self.cuts = editor.project().find_fillers(&self.words, s, None);
        let total = self.cuts.iter().fold(editor_core::Time::ZERO, |a, c| a + c.range.duration);
        let ready = !self.cuts.is_empty();
        ui.horizontal(|ui| {
            ui.label(RichText::new(if ready { format!("{:.1} s would go", total.as_seconds()) } else { "Nothing to remove.".into() })
                .size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
            if widgets::accent_button(ui, "Remove them", "Cut the fillers and pauses out and close the gaps", ready).clicked() {
                let ranges: Vec<TimeRange> = self.cuts.iter().map(|c| c.range).collect();
                if editor.edit("Remove fillers", |p| p.extract_ranges(&ranges, None)) { self.anchor = None; self.focus = None; }
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::transcript::TranscriptWord;
    use editor_core::{MediaItem, MediaKind, PlaceMode, Project, Time};

    /// A project with 10 s of sound on a clip and a transcript "so um this is um the day" at known times.
    fn setup() -> (Project, HashMap<Id, Transcript>) {
        let mut p = Project::new("t");
        let media = MediaItem { id: Id::new(), name: "talk".into(), kind: MediaKind::Audio, file_name: "talk.wav".into(),
            duration: Time::seconds(10.0), width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default() };
        let id = media.id;
        p.media.push(media);
        let track = p.tracks.iter().find(|t| t.kind == editor_core::TrackKind::Audio).unwrap().id;
        p.insert(id, track, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        let s = Time::seconds;
        let words: Vec<TranscriptWord> = [("so", 0.0), ("um", 1.0), ("this", 2.0), ("is", 3.0), ("um", 4.0), ("the", 5.0), ("day", 6.0)].iter()
            .map(|(t, at)| TranscriptWord::new(t, s(*at), s(0.5), 0.9, None)).collect();
        let t = Transcript::new(id, "en-US", words, vec![]);
        (p, [(id, t)].into_iter().collect())
    }

    #[test]
    fn the_words_follow_the_timeline_and_fillers_are_found_and_cut() {
        let (mut p, transcripts) = setup();
        let words = p.timeline_words(&transcripts, true);
        assert_eq!(words.len(), 7);
        let cuts = p.find_fillers(&words, &FillerSettings { remove_pauses: false, ..FillerSettings::default() }, None);
        assert_eq!(cuts.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), ["um", "um"]);
        let ranges: Vec<TimeRange> = cuts.iter().map(|c| c.range).collect();
        let before = p.duration();
        p.extract_ranges(&ranges, None).unwrap();
        assert!(p.duration() < before);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        // The remaining words are heard earlier, none lost: "so this is the day".
        let after = p.timeline_words(&transcripts, true);
        assert_eq!(after.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["so", "this", "is", "the", "day"]);
    }

    #[test]
    fn deleting_a_run_of_words_closes_the_gap_and_lifting_leaves_one() {
        let (p, transcripts) = setup();
        let words = p.timeline_words(&transcripts, true);
        let range = p.timeline_range_of_words(&words, 2, 3).unwrap();
        let mut deleted = p.clone();
        deleted.extract_ranges(&[range], None).unwrap();
        let mut lifted = p.clone();
        lifted.lift_ranges(&[range], None).unwrap();
        assert!(deleted.duration() < lifted.duration());
        assert_eq!(lifted.duration(), p.duration());
        assert!(deleted.problems().is_empty() && lifted.problems().is_empty());
    }
}
