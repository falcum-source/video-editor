//! Auto censor, in the Transcript tab, as the iPad's AutoCensorPanel: the swear words heard on the timeline (by the
//! transcripts and the profanity list of `editor_core::censor`), each with a tick, a bleep or mute for them, a
//! pitch and level; "Censor" puts them on the clips as censors (one undo step), and the censors already there are
//! listed to jump to or remove. The words' captions are masked too when asked.

use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::censor::{word_id, CaptionCleanup, CensorSound, ProfanityFilter, WordCensor};
use editor_core::transcript::{TimelineWord, Transcript};
use editor_core::{Id, Time, TimeRange};
use egui::RichText;
use std::collections::{HashMap, HashSet};

pub struct CensorSection {
    /// Words left out of the censoring (unticked), by `word_id`.
    skipped: HashSet<String>,
    sound: CensorSound,
    pitch: f64,
    level: f64,
    mask_captions: bool,
    extra: String,
    problem: Option<String>,
    /// A sound chosen for "Your sound": its name and its samples (mono, 24 kHz), and a file dialog being answered.
    custom: Option<(String, Vec<f32>)>,
    picking: Option<crossbeam_channel::Receiver<Option<std::path::PathBuf>>>,
}

impl Default for CensorSection {
    fn default() -> Self {
        CensorSection { skipped: HashSet::new(), sound: CensorSound::Bleep, pitch: 880.0, level: 0.2, mask_captions: true, extra: String::new(), problem: None, custom: None, picking: None }
    }
}

/// A censor already on a clip, with where it is heard on the timeline.
#[derive(Clone, Debug, PartialEq)]
pub struct PlacedCensor { pub clip: Id, pub censor: WordCensor, pub timeline: TimeRange }

/// Every censor on the project's clips, in timeline order.
pub fn placed_censors(p: &editor_core::Project) -> Vec<PlacedCensor> {
    let mut out = vec![];
    for clip in p.tracks.iter().flat_map(|t| &t.clips) {
        for c in clip.censors() {
            if let Some(timeline) = c.interval(clip) { out.push(PlacedCensor { clip: clip.id, censor: c, timeline }); }
        }
    }
    out.sort_by_key(|c| c.timeline.start);
    out
}

/// Takes one censor off its clip (the same word on the same sound track).
pub fn remove_censor(p: &mut editor_core::Project, placed: &PlacedCensor) -> Result<(), editor_core::EditError> {
    p.adjust(placed.clip, |c| {
        let mut all = c.censors();
        all.retain(|e| !(e.stream == placed.censor.stream && e.source == placed.censor.source));
        c.set_censors(all);
    })
}

impl CensorSection {
    fn cleanup(&self) -> CaptionCleanup {
        CaptionCleanup {
            profanity: if self.mask_captions { ProfanityFilter::Mask } else { ProfanityFilter::Off },
            extra_profanity: self.extra.split(',').map(|w| w.trim().to_string()).filter(|w| !w.is_empty()).collect(),
            ..CaptionCleanup::default()
        }
    }

    /// The hits, whatever the caption setting (the words are found by the list either way).
    fn hits(&self, editor: &Editor, transcripts: &HashMap<Id, Transcript>) -> Vec<TimelineWord> {
        let mut finder = self.cleanup();
        finder.profanity = ProfanityFilter::Off;
        editor.project().censor_hits(transcripts, &finder, None, &HashMap::new())
    }

    /// The sound to play in place of each chosen word on each sound track, for "Backwards" (the word itself, reversed)
    /// and "Your sound"; nothing for a bleep or silence.
    fn replacements(&self, editor: &Editor, transcripts: &HashMap<Id, Transcript>, hits: &[TimelineWord], chosen: &HashMap<String, CensorSound>)
        -> Result<HashMap<String, HashMap<i64, Vec<u8>>>, String> {
        let mut out: HashMap<String, HashMap<i64, Vec<u8>>> = HashMap::new();
        if !matches!(self.sound, CensorSound::Reverse | CensorSound::Custom) { return Ok(out); }
        let p = editor.project();
        for hit in hits.iter().filter(|h| chosen.contains_key(&word_id(h.clip_id, h.index))) {
            let (Some(clip), Some(item)) = (p.clip(hit.clip_id), p.media_item(hit.media_id)) else { continue };
            for stream in p.censor_streams(clip, &HashMap::new()) {
                let bytes = if self.sound == CensorSound::Custom {
                    WordCensor::encode(&self.custom.as_ref().map(|c| c.1.clone()).unwrap_or_default(), false)
                } else {
                    let word = transcripts.get(&hit.media_id).and_then(|t| t.words.get(hit.index)).map(|w| w.range()).ok_or("A word has gone from its transcript.")?;
                    let path = crate::media::maths::stream_path(&editor.media_path(item), stream.max(0) as usize);
                    let samples = crate::media::excerpt::word_sound(&path, word.start, word.duration)?;
                    WordCensor::encode(&samples, true)
                };
                out.entry(word_id(hit.clip_id, hit.index)).or_default().insert(stream, bytes);
            }
        }
        Ok(out)
    }

    /// Asks for a sound file (on a thread of its own).
    fn pick(&mut self, ctx: &egui::Context) {
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let file = rfd::FileDialog::new().set_title("A sound to play over the words")
                .add_filter("Sound", &["wav", "mp3", "m4a", "aac", "wma", "flac"]).pick_file();
            let _ = tx.send(file);
            ctx.request_repaint();
        });
        self.picking = Some(rx);
    }

    /// Reads the chosen file (up to ten seconds of it) once the dialog is answered.
    fn poll_pick(&mut self) {
        let Some(rx) = &self.picking else { return };
        let Ok(answer) = rx.try_recv() else { return };
        self.picking = None;
        let Some(path) = answer else { return };
        match crate::media::excerpt::word_sound(&path, Time::ZERO, Time::seconds(10.0)) {
            Ok(samples) => {
                // Trailing silence (the rest of the ten seconds) is dropped.
                let end = samples.iter().rposition(|s| s.abs() > 0.001).map_or(0, |i| i + 1);
                if end == 0 { self.problem = Some("That file has no sound to use.".into()); return; }
                let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                self.custom = Some((name, samples[..end].to_vec()));
                self.problem = None;
            }
            Err(why) => self.problem = Some(why),
        }
    }

    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, transcripts: &HashMap<Id, Transcript>) {
        egui::CollapsingHeader::new("Auto censor").show(ui, |ui| {
            let hits = self.hits(editor, transcripts);
            ui.horizontal(|ui| {
                ui.label(RichText::new("Cover with").color(theme::TEXT_DIM));
                ui.selectable_value(&mut self.sound, CensorSound::Bleep, "Bleep");
                ui.selectable_value(&mut self.sound, CensorSound::Mute, "Silence");
                ui.selectable_value(&mut self.sound, CensorSound::Reverse, "Backwards").on_hover_text("The word played backwards");
                ui.selectable_value(&mut self.sound, CensorSound::Custom, "Your sound").on_hover_text("A sound file of your own, stretched over the word");
            });
            self.poll_pick();
            if self.sound == CensorSound::Custom {
                ui.horizontal(|ui| {
                    let name = self.custom.as_ref().map_or("none chosen".to_string(), |c| c.0.clone());
                    ui.label(RichText::new(name).color(theme::TEXT_DIM));
                    if ui.add_enabled(self.picking.is_none(), egui::Button::new("Choose…")).clicked() { self.pick(ui.ctx()); }
                });
            }
            if self.sound == CensorSound::Bleep {
                ui.add(egui::Slider::new(&mut self.pitch, 100.0..=4000.0).text("Pitch").suffix(" Hz"));
                let mut level = self.level * 100.0;
                if ui.add(egui::Slider::new(&mut level, 0.0..=100.0).text("Level").suffix("%")).changed() { self.level = level / 100.0; }
            }
            ui.checkbox(&mut self.mask_captions, "Star the word in captions").on_hover_text("Timed captions saying the word show it as f***");
            ui.horizontal(|ui| {
                ui.label(RichText::new("More words").color(theme::TEXT_DIM));
                ui.add(egui::TextEdit::singleline(&mut self.extra).hint_text("comma separated; frick* matches the start").desired_width(ui.available_width() - 4.0));
            });
            if hits.is_empty() {
                ui.label(RichText::new("No swear words heard on the timeline (the files need transcripts first).").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            }
            let rate = editor.project().settings.frame_rate;
            let mut go_to = None;
            for hit in &hits {
                let id = word_id(hit.clip_id, hit.index);
                ui.horizontal(|ui| {
                    let mut on = !self.skipped.contains(&id);
                    if ui.checkbox(&mut on, "").changed() { if on { self.skipped.remove(&id); } else { self.skipped.insert(id.clone()); } }
                    if ui.link(RichText::new(&hit.text).strong()).on_hover_text("Go to the word").clicked() { go_to = Some(hit.range.start); }
                    ui.label(RichText::new(crate::ui::widgets::time_text(rate, hit.range.start)).font(theme::timecode(theme::SMALL_SIZE)).color(theme::TEXT_DIM));
                });
            }
            let chosen: HashMap<String, CensorSound> = hits.iter().map(|h| word_id(h.clip_id, h.index)).filter(|id| !self.skipped.contains(id))
                .map(|id| (id, self.sound)).collect();
            let cleanup = self.cleanup();
            let (pitch, level) = (self.pitch, self.level);
            let can = !chosen.is_empty() && (self.sound != CensorSound::Custom || self.custom.is_some());
            if widgets::accent_button(ui, &format!("Censor {} word{}", chosen.len(), if chosen.len() == 1 { "" } else { "s" }),
                "Cover the ticked words on the clips; the originals are kept", can).clicked() {
                match self.replacements(editor, transcripts, &hits, &chosen) {
                    Ok(replacements) => {
                        let done = editor.edit("Auto censor", |p| p.auto_censor(transcripts, &chosen, &cleanup, pitch, level, &replacements, &[], &HashMap::new()));
                        self.problem = (!done).then(|| "Couldn't censor those words.".to_string());
                    }
                    Err(why) => self.problem = Some(why),
                }
            }
            if let Some(p) = &self.problem { ui.label(RichText::new(p).color(theme::DANGER).size(theme::SMALL_SIZE)); }

            let placed = placed_censors(editor.project());
            if !placed.is_empty() {
                ui.add_space(4.0);
                ui.label(RichText::new(format!("Censored ({})", placed.len())).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
                let mut remove = None;
                for c in &placed {
                    ui.horizontal(|ui| {
                        let what = match c.censor.sound { CensorSound::Bleep => "bleep", CensorSound::Mute => "silence", CensorSound::Reverse => "backwards", CensorSound::Custom => "your sound" };
                        if ui.link(crate::ui::widgets::time_text(rate, c.timeline.start)).on_hover_text("Go there").clicked() { go_to = Some(c.timeline.start); }
                        ui.label(RichText::new(what).color(theme::TEXT_DIM));
                        if ui.small_button("Remove").on_hover_text("Uncensor this word").clicked() { remove = Some(c.clone()); }
                    });
                }
                if let Some(c) = remove { editor.edit("Remove censor", |p| remove_censor(p, &c)); }
            }
            if let Some(t) = go_to { editor.pause(); editor.seek(rate.snap(t).max(Time::ZERO)); }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::transcript::TranscriptWord;
    use editor_core::{MediaItem, MediaKind, PlaceMode, Project};

    fn s(x: f64) -> Time { Time::seconds(x) }

    #[test]
    fn swear_words_are_found_censored_listed_and_taken_off_again() {
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "talk".into(), kind: MediaKind::Video, file_name: "talk.mp4".into(), duration: s(20.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        let words = vec![
            TranscriptWord::new("well", s(1.0), s(0.3), 0.9, None), TranscriptWord::new("shit", s(1.5), s(0.4), 0.9, None),
            TranscriptWord::new("happens", s(2.0), s(0.4), 0.9, None),
        ];
        let mut transcripts = HashMap::new();
        transcripts.insert(item.id, Transcript::new(item.id, "en-US", words, vec![]));
        let section = CensorSection::default();
        let cleanup = section.cleanup();
        let hits = p.censor_hits(&transcripts, &CaptionCleanup { profanity: ProfanityFilter::Off, ..cleanup.clone() }, None, &HashMap::new());
        assert_eq!(hits.iter().map(|h| h.text.as_str()).collect::<Vec<_>>(), vec!["shit"]);
        let chosen: HashMap<String, CensorSound> = hits.iter().map(|h| (word_id(h.clip_id, h.index), CensorSound::Bleep)).collect();
        p.auto_censor(&transcripts, &chosen, &cleanup, 880.0, 0.2, &HashMap::new(), &[], &HashMap::new()).unwrap();
        let placed = placed_censors(&p);
        assert_eq!(placed.len(), 1);
        assert!((placed[0].timeline.start.as_seconds() - 1.5).abs() < 0.05);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        remove_censor(&mut p, &placed[0]).unwrap();
        assert!(placed_censors(&p).is_empty());
    }

    #[test]
    fn your_own_sound_goes_on_the_word_and_plays_back_as_chosen() {
        let mut p = Project::new("t");
        let item = MediaItem { id: Id::new(), name: "talk".into(), kind: MediaKind::Video, file_name: "talk.mp4".into(), duration: s(20.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, true).unwrap();
        let words = vec![TranscriptWord::new("shit", s(1.5), s(0.4), 0.9, None)];
        let mut transcripts = HashMap::new();
        transcripts.insert(item.id, Transcript::new(item.id, "en-US", words, vec![]));
        let editor = Editor::new(std::path::PathBuf::from("no such folder"), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let mut section = CensorSection { sound: CensorSound::Custom, custom: Some(("honk.wav".into(), vec![0.5, -0.5, 0.25, 0.0])), ..CensorSection::default() };
        let hits = section.hits(&editor, &transcripts);
        let chosen: HashMap<String, CensorSound> = hits.iter().map(|h| (word_id(h.clip_id, h.index), CensorSound::Custom)).collect();
        let replacements = section.replacements(&editor, &transcripts, &hits, &chosen).unwrap();
        assert_eq!(replacements.len(), 1);
        let mut p = editor.project().clone();
        p.auto_censor(&transcripts, &chosen, &section.cleanup(), 880.0, 0.2, &replacements, &[], &HashMap::new()).unwrap();
        let placed = placed_censors(&p);
        assert_eq!(placed.len(), 1);
        let back = placed[0].censor.decoded();
        assert_eq!(back.len(), 4);
        assert!((back[0] - 0.5).abs() < 1e-3 && (back[1] + 0.5).abs() < 1e-3);
        // Without a bleep or silence there is nothing to read.
        section.sound = CensorSound::Bleep;
        assert!(section.replacements(&editor, &transcripts, &hits, &chosen).unwrap().is_empty());
    }
}
