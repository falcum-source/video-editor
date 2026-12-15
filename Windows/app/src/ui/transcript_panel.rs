//! Editing by transcript, as on the iPad: the words said on the timeline as text. Click a word to go to it, drag
//! (or Shift+click) to choose words, then Delete them (the timeline closes up) or Lift them (a gap stays). Search
//! finds words, and Remove fillers cuts "um", "uh" and long pauses. The words follow every edit: they come from each
//! clip's piece of its file (`Project::timeline_words`).
//!
//! Transcripts are kept as the iPad keeps them, one file per media item in the project's "Transcripts" folder
//! (`<media id>.json`), so a project transcribed on one opens transcribed on the other. Windows' own speech
//! recogniser makes them here (analysis/speech.rs).

use super::theme;
use crate::analysis::job::Job;
use crate::analysis::speech;
use crate::editor::Editor;
use editor_core::transcript::{FillerSettings, TimelineWord, Transcript};
use editor_core::{Id, MediaKind, Project, TimeRange};
use egui::RichText;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

#[derive(Default)]
pub struct TranscriptPanel {
    /// The project folder the transcripts were read from.
    loaded_for: Option<PathBuf>,
    transcripts: HashMap<Id, Transcript>,
    job: Option<Job<Vec<Transcript>>>,
    /// The chosen words (first, last), indices into the timeline's words, and where a drag started.
    selection: Option<(usize, usize)>,
    anchor: Option<usize>,
    query: String,
}

/// The folder transcripts are kept in.
pub fn folder(project_folder: &Path) -> PathBuf { project_folder.join("Transcripts") }

/// Every transcript in a project's folder (files that aren't transcripts are passed over).
pub fn read_all(project_folder: &Path) -> HashMap<Id, Transcript> {
    let Ok(files) = std::fs::read_dir(folder(project_folder)) else { return HashMap::new() };
    files.flatten().filter(|f| f.path().extension().is_some_and(|e| e == "json"))
        .filter_map(|f| std::fs::read_to_string(f.path()).ok().and_then(|t| Transcript::decode(&t)))
        .map(|t| (t.media_id, t)).collect()
}

pub fn write(project_folder: &Path, t: &Transcript) -> std::io::Result<()> {
    let dir = folder(project_folder);
    std::fs::create_dir_all(&dir)?;
    std::fs::write(dir.join(format!("{}.json", t.media_id)), t.encoded())
}

/// The ranges of chosen words that Delete or Lift cut: one range from the first word's start to the last one's end.
fn chosen_range(project: &Project, words: &[TimelineWord], sel: (usize, usize)) -> Option<TimeRange> {
    project.timeline_range_of_words(words, sel.0.min(sel.1), sel.0.max(sel.1))
}

impl TranscriptPanel {
    fn load(&mut self, editor: &Editor) {
        if self.loaded_for.as_deref() == Some(editor.folder.as_path()) { return; }
        self.transcripts = read_all(&editor.folder);
        self.loaded_for = Some(editor.folder.clone());
        self.selection = None;
    }

    /// For the build's screenshot ("transcript"): made-up words for the demo's video files (nothing is written), and a
    /// few words chosen.
    pub fn set_up_demo(&mut self, editor: &Editor) {
        let text = "So today we went um down to the beach and uh the light was really beautiful so we stayed until the sun went down and the city lit up";
        self.loaded_for = Some(editor.folder.clone());
        for m in editor.project().media.iter().filter(|m| m.kind == MediaKind::Video) {
            let words = text.split(' ').enumerate().map(|(i, w)| editor_core::transcript::TranscriptWord::new(
                w, editor_core::Time::seconds(0.2 + i as f64 * 0.42), editor_core::Time::seconds(0.36), 0.9, None)).collect();
            self.transcripts.insert(m.id, Transcript::new(m.id, "en", words, vec![]));
        }
        self.selection = Some((10, 14));
        self.query = "beach".into();
    }

    /// Whether transcribing is going on (for the status bar).
    pub fn busy(&self) -> Option<String> {
        self.job.as_ref().map(|j| format!("transcribing {:.0}%", j.progress() * 100.0))
    }

    /// Every frame: takes in finished transcripts.
    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        self.load(editor);
        let Some(job) = self.job.as_mut() else { return };
        ctx.request_repaint_after(std::time::Duration::from_millis(250));
        let Some(result) = job.take_result() else { return };
        self.job = None;
        match result {
            Ok(list) => {
                let mut failed = None;
                for t in list {
                    if let Err(e) = write(&editor.folder, &t) { failed = Some(e.to_string()); }
                    self.transcripts.insert(t.media_id, t);
                }
                editor.show_message(match failed {
                    Some(e) => format!("Transcribed, but couldn't keep the transcript: {e}"),
                    None => "Transcribed: the words are in the Transcript panel.".to_string(),
                });
            }
            Err(e) => editor.show_message(e.to_string()),
        }
    }

    /// Starts transcribing the timeline's media that has no transcript yet.
    fn transcribe(&mut self, editor: &Editor) {
        let p = editor.project();
        let files: Vec<_> = p.untranscribed_media(&self.transcripts).into_iter()
            .filter_map(|id| p.media_item(id))
            .filter(|m| matches!(m.kind, MediaKind::Video | MediaKind::Audio))
            .map(|m| (m.id, editor.media_path(m), m.duration)).collect();
        if files.is_empty() { return; }
        self.job = Some(speech::transcripts_job(files));
    }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        self.load(editor);
        let project = editor.project().clone();
        let words = project.timeline_words(&self.transcripts, true);
        let missing = project.untranscribed_media(&self.transcripts).len();
        if self.selection.is_some_and(|(a, b)| a.max(b) >= words.len()) { self.selection = None; }

        // Toolbar: transcribe, search, the cuts.
        let mut cut: Option<bool> = None;
        let mut fillers = false;
        ui.horizontal_wrapped(|ui| {
            if let Some(job) = &self.job {
                ui.spinner();
                ui.label(RichText::new(format!("Listening… {:.0}%", job.progress() * 100.0)).color(theme::TEXT_DIM));
                if ui.button("Stop").clicked() { job.cancel(); }
            } else if missing > 0 {
                let text = format!("Transcribe ({missing} file{})", if missing == 1 { "" } else { "s" });
                let r = ui.button(text).on_hover_text("Listen to the timeline's media with Windows' speech recogniser and keep its words");
                if r.clicked() { self.transcribe(editor); }
            }
            let search = ui.add(egui::TextEdit::singleline(&mut self.query).hint_text("Find words").desired_width(140.0));
            search.widget_info(|| egui::WidgetInfo::text_edit(true, self.query.clone(), "", "Find words in the transcript"));
            let chosen = self.selection.is_some();
            if ui.add_enabled(chosen, egui::Button::new("Delete")).on_hover_text("Cut the chosen words out; the timeline closes up").clicked() { cut = Some(true); }
            if ui.add_enabled(chosen, egui::Button::new("Lift")).on_hover_text("Cut the chosen words out, leaving a gap").clicked() { cut = Some(false); }
            if ui.add_enabled(!words.is_empty(), egui::Button::new("Remove fillers")).on_hover_text("Cut \"um\", \"uh\" and other filler words, and pauses longer than a second").clicked() { fillers = true; }
        });
        ui.separator();

        if let (Some(ripple), Some(sel)) = (cut, self.selection) {
            if let Some(range) = chosen_range(&project, &words, sel) {
                let name = if ripple { "Delete words" } else { "Lift words" };
                editor.edit(name, |p: &mut Project| if ripple { p.extract_ranges(&[range], None) } else { p.lift_ranges(&[range], None) });
                self.selection = None;
            }
        }
        if fillers {
            let cuts: Vec<TimeRange> = project.find_fillers(&words, &FillerSettings::default(), None).into_iter().map(|c| c.range).collect();
            if cuts.is_empty() { editor.show_message("No filler words or long pauses were found."); }
            else {
                let n = cuts.len();
                if editor.edit("Remove fillers", |p: &mut Project| p.extract_ranges(&cuts, None)) {
                    editor.show_message(format!("Removed {n} filler word{} and pause{}.", if n == 1 { "" } else { "s" }, if n == 1 { "" } else { "s" }));
                }
            }
        }

        if words.is_empty() {
            ui.add_space(12.0);
            let text = if self.transcripts.is_empty() && missing > 0 { "Transcribe the timeline to edit it by its words." }
                else { "No words on the timeline yet." };
            ui.label(RichText::new(text).color(theme::TEXT_DIM));
            return;
        }

        // Words matching the search.
        let tokens: Vec<String> = words.iter().map(|w| editor_core::transcript::search::token(&w.text)).collect();
        let found: Vec<(usize, usize)> = if self.query.trim().is_empty() { vec![] } else { editor_core::transcript::search::matches(&self.query, &tokens) };
        let is_found = |i: usize| found.iter().any(|&(a, b)| a <= i && i <= b);
        let playhead = editor.playhead();
        let (lo, hi) = self.selection.map(|(a, b)| (a.min(b), a.max(b))).unwrap_or((usize::MAX, 0));
        let mut seek = None;
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                ui.spacing_mut().item_spacing = egui::vec2(0.0, 4.0);
                for (i, w) in words.iter().enumerate() {
                    let chosen = lo <= i && i <= hi;
                    let now = w.range.contains(playhead);
                    let mut text = RichText::new(format!("{} ", w.text)).size(theme::TEXT_SIZE + 1.0);
                    text = if now { text.color(theme::ACCENT).underline() } else if w.confidence > 0.0 && w.confidence < 0.4 { text.color(theme::TEXT_DIM) } else { text.color(theme::TEXT) };
                    if chosen { text = text.background_color(theme::ACCENT_DIM); } else if is_found(i) { text = text.background_color(theme::AMBER.gamma_multiply(0.35)); }
                    let r = ui.add(egui::Label::new(text).sense(egui::Sense::click_and_drag()));
                    if r.drag_started() || (r.clicked() && !ui.input(|i| i.modifiers.shift)) {
                        self.anchor = Some(i);
                        self.selection = Some((i, i));
                        seek = Some(w.start());
                    }
                    if r.clicked() && ui.input(|i| i.modifiers.shift) {
                        let a = self.anchor.unwrap_or(i);
                        self.selection = Some((a, i));
                    }
                    // While dragging, the word under the pointer ends the choice.
                    if ui.input(|i| i.pointer.primary_down()) && self.anchor.is_some() && r.contains_pointer() && ui.ctx().dragged_id().is_some() {
                        self.selection = Some((self.anchor.unwrap_or(i), i));
                    }
                }
            });
        });
        if let Some(t) = seek { editor.seek(t); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::transcript::TranscriptWord;
    use editor_core::Time;

    #[test]
    fn transcripts_are_kept_as_the_ipad_keeps_them() {
        let dir = std::env::temp_dir().join(format!("transcripts-{}", Id::new()));
        let id = Id::new();
        let t = Transcript::new(id, "en-US", vec![TranscriptWord::new("hello", Time::seconds(1.0), Time::seconds(0.4), 0.9, None)], vec![]);
        write(&dir, &t).unwrap();
        assert!(dir.join("Transcripts").join(format!("{id}.json")).exists());
        // Not a transcript: passed over.
        std::fs::write(dir.join("Transcripts").join("notes.json"), "{}").unwrap();
        let all = read_all(&dir);
        assert_eq!(all.len(), 1);
        assert_eq!(all[&id], t);
        let _ = std::fs::remove_dir_all(dir);
    }
}
