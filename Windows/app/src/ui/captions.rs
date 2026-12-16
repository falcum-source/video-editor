//! The Captions panel, as the iPad's auto-caption sheet and caption styles (AutoCaptionSheet.swift,
//! CaptionStyles.swift, EditorModel+Captions.swift): captions heard from the timeline's speech, subtitle files in
//! and out, ready-made looks, and the caption lines themselves, whose words and times can be typed. Every change is
//! one undo step; hearing the speech runs in the background with a progress bar and Cancel.

use super::analysis_jobs::{hint, FileAsk, Finished, JobSlot};
use super::{icons, theme, widgets};
use crate::analysis::captions::{self, CaptionPreset, CaptionStyle, TimedCaption, TitleWord, TranscribedWord};
use crate::analysis::speech;
use crate::editor::looks;
use crate::editor::Editor;
use editor_core::{Id, Project, Time};
use egui::{Color32, RichText};
use serde_json::{json, Value};

/// Which field of a caption line is being typed in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Field { Start, End, Text }

/// The words being typed in one field, kept until the field is left (then they become one undo step).
#[derive(Clone, Debug, PartialEq)]
struct LineEdit {
    clip: Id,
    field: Field,
    text: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FileKind { Import, Srt, Vtt, VttWords }

/// The panel's own state: the job hearing the speech, the chosen look and caption track, and typing in progress.
pub struct CaptionsPanel {
    /// Set when Generate captions should first offer Whisper's download (the editor opens the models window).
    pub offer_speech_model: bool,
    /// Whisper was offered once this session: the next Generate goes ahead with what there is.
    speech_model_offered: bool,
    job: JobSlot<Vec<TimedCaption>>,
    /// The look the running job's captions get.
    job_style: Option<CaptionStyle>,
    preset: &'static str,
    /// The caption track listed, restyled and exported (None: the first there is).
    track: Option<Id>,
    files: FileAsk<FileKind>,
    editing: Option<LineEdit>,
    /// Why the last automatic captions didn't come, in plain words.
    problem: Option<String>,
    /// What was changed from the chosen look (size, place, case, word highlight); cleared when another look is chosen.
    custom: Custom,
    /// The looks saved by the person (`caption_styles.json`), the one chosen (instead of a ready-made one), and the
    /// name being typed for the next one saved.
    user: Vec<UserStyle>,
    user_choice: Option<usize>,
    new_name: String,
    /// Speakers' names (by their number), read from the project's transcripts when the panel is first shown and kept
    /// in them when changed, so WebVTT export names the voices as the iPad's does.
    speaker_names: std::collections::BTreeMap<i64, String>,
    names_read: bool,
    pub(super) export: super::subtitle_export::SubtitleExport,
    /// Where an imported subtitle file starts on the timeline, seconds (its first second lands here).
    import_offset: f64,
    /// Picking the character a speaker's captions follow.
    pub(super) follow: super::follow_speaker::Picker,
}

/// A caption look the person saved.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct UserStyle {
    pub name: String,
    pub style: CaptionStyle,
}

fn user_styles_file() -> Option<std::path::PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("caption_styles.json")) }

/// The saved looks in a file (none when there is none or it can't be read).
pub fn read_user_styles(file: &std::path::Path) -> Vec<UserStyle> {
    std::fs::read(file).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
}

pub fn write_user_styles(file: &std::path::Path, styles: &[UserStyle]) -> std::io::Result<()> {
    if let Some(dir) = file.parent() { std::fs::create_dir_all(dir)?; }
    std::fs::write(file, serde_json::to_vec_pretty(styles).unwrap_or_default())
}

/// A look saved under a name: one with that name is replaced, else it goes last. Gives its place.
pub fn save_user_style(styles: &mut Vec<UserStyle>, name: &str, style: CaptionStyle) -> usize {
    let name = name.trim();
    match styles.iter().position(|s| s.name.eq_ignore_ascii_case(name)) {
        Some(i) => { styles[i].style = style; i }
        None => { styles.push(UserStyle { name: name.to_string(), style }); styles.len() - 1 }
    }
}

/// Changes on top of a ready-made look. None: the look's own.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Custom {
    size: Option<f64>,
    position: Option<f64>,
    uppercase: Option<bool>,
    /// The colour the spoken word takes (Some(None): no colour change).
    highlight: Option<Option<Color32>>,
    /// A box behind the spoken word.
    word_box: Option<Option<Color32>>,
    /// How words come in: an animation's name (TextAnimationStyle).
    word_effect: Option<&'static str>,
    /// The font (a PostScript name), the words' colour, an outline (Some(None): none) and its width, and the box
    /// behind the whole caption (Some(None): none).
    font: Option<String>,
    colour: Option<Color32>,
    outline: Option<Option<Color32>>,
    outline_width: Option<f64>,
    background: Option<Option<Color32>>,
    /// How the words are cut into captions, and the cleaning of the words (None: the look's own).
    mode: Option<captions::CaptionMode>,
    /// 0: no limit.
    max_words: Option<usize>,
    close_gaps: Option<f64>,
    keep_together: Option<bool>,
    remove_fillers: Option<bool>,
    profanity: Option<editor_core::censor::ProfanityFilter>,
    /// A colour from the palette for this many speakers.
    speaker_colours: Option<usize>,
    /// One speaker's own colour and height, chosen on top of the palette (Speakers, under Apply).
    speakers: Vec<SpeakerEdit>,
    /// "Follow the speaker": captions sit above their speaker's character.
    follow: Option<bool>,
}

/// What was chosen for one speaker's captions.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SpeakerEdit {
    speaker: i64,
    colour: Option<Color32>,
    /// Frame heights down from the centre.
    vertical: Option<f64>,
}

/// How the word-by-word look comes in, in the order of the menu.
const WORD_EFFECTS: [(&str, &str); 6] = [("fade", "Fade"), ("wordPop", "Word by word pop"), ("karaoke", "Karaoke fill"),
    ("scaleUp", "Scale up"), ("typewriter", "Typewriter"), ("none", "None")];

fn json_colour(c: Color32) -> Value {
    let f = |v: u8| v as f64 / 255.0;
    captions::rgba(f(c.r()), f(c.g()), f(c.b()), f(c.a()))
}

impl Custom {
    /// `base` with these changes on top.
    pub fn apply(&self, mut base: CaptionStyle) -> CaptionStyle {
        if let Some(mode) = self.mode { base = base.with_mode(mode); }
        if let Some(n) = self.max_words { base.max_words_per_caption = n; }
        if let Some(s) = self.close_gaps { base.close_gaps_under = Time::seconds(s); }
        if let Some(k) = self.keep_together { base.keep_names_and_numbers_together = k; }
        if let Some(f) = self.remove_fillers { base.cleanup.remove_fillers = f; }
        if let Some(p) = self.profanity { base.cleanup.profanity = p; }
        if let Some(n) = self.speaker_colours { base = base.with_speaker_colors(n); }
        let outlined = super::game_captions::colours_outline(&base);
        for e in &self.speakers {
            let at = match base.speaker_styles.iter().position(|s| s.speaker == e.speaker) {
                Some(i) => i,
                None => { base.speaker_styles.push(captions::CaptionSpeakerStyle { speaker: e.speaker, ..Default::default() }); base.speaker_styles.len() - 1 }
            };
            if let Some(c) = e.colour {
                // The game-dialogue look colours each speaker's outline (and glow), not the letters.
                let s = &mut base.speaker_styles[at];
                if s.outline.is_some() || outlined {
                    s.outline = Some(json_colour(c));
                    if s.glow.is_some() { s.glow = Some(json_colour(c)); }
                } else {
                    s.color = Some(json_colour(c));
                }
            }
            if let Some(v) = e.vertical { base.speaker_styles[at].vertical_position = Some(v); }
        }
        if let Some(f) = self.follow { base.follow_speaker = f; }
        if let Some(s) = self.size { base.title["size"] = serde_json::json!(s); }
        if let Some(u) = self.uppercase { base.title["uppercase"] = serde_json::json!(u); }
        if let Some(p) = self.position { base.vertical_position = p; }
        for (key, wanted) in [("highlight", self.highlight), ("highlightBackground", self.word_box)] {
            match wanted {
                Some(Some(c)) => base.title[key] = json_colour(c),
                Some(None) => { if let Some(o) = base.title.as_object_mut() { o.remove(key); } }
                None => {}
            }
        }
        if let Some(effect) = self.word_effect { base.title["animation"]["inStyle"] = serde_json::json!(effect); }
        if let Some(font) = &self.font { base.title["fontName"] = serde_json::json!(font); }
        if let Some(c) = self.colour { base.title["color"] = json_colour(c); }
        match self.outline {
            Some(Some(c)) => {
                base.title["outline"] = json_colour(c);
                if base.title.get("outlineWidth").and_then(Value::as_f64).is_none_or(|w| w <= 0.0) { base.title["outlineWidth"] = serde_json::json!(0.1); }
            }
            Some(None) => { if let Some(o) = base.title.as_object_mut() { o.remove("outline"); o.remove("outlineWidth"); } }
            None => {}
        }
        if let (Some(w), Some(_)) = (self.outline_width, base.title.get("outline")) { base.title["outlineWidth"] = serde_json::json!(w); }
        match self.background {
            Some(Some(c)) => {
                base.title["background"] = json_colour(c);
                if base.title.get("backgroundStyle").is_none() { base.title["backgroundStyle"] = serde_json::json!("box"); }
            }
            Some(None) => { if let Some(o) = base.title.as_object_mut() { o.remove("background"); o.remove("backgroundStyle"); } }
            None => {}
        }
        base
    }
}

impl Default for CaptionsPanel {
    fn default() -> Self {
        CaptionsPanel { offer_speech_model: false, speech_model_offered: false, job: JobSlot::default(), job_style: None, preset: "clean", track: None, files: FileAsk::default(),
            editing: None, problem: None, custom: Custom::default(),
            user: user_styles_file().map(|f| read_user_styles(&f)).unwrap_or_default(), user_choice: None, new_name: String::new(), speaker_names: Default::default(), names_read: false, export: Default::default(), import_offset: 0.0, follow: Default::default() }
    }
}

impl CaptionsPanel {
    /// Whether captions are being heard (for a busy mark on the panel's tab).
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    /// The chosen look.
    pub fn style(&self) -> CaptionStyle {
        self.custom.apply(super::game_captions::upgraded(&self.base_style()))
    }

    /// The look before changes: a saved one when one is chosen, else the ready-made one.
    fn base_style(&self) -> CaptionStyle {
        self.user_choice.and_then(|i| self.user.get(i)).map(|u| u.style.clone())
            .unwrap_or_else(|| super::game_captions::find(self.preset).map(|p| p.style).unwrap_or_default())
    }

    /// Starts hearing the whole timeline in the background ("Auto captions" in the menus can call this too).
    pub fn start_auto_captions(&mut self, editor: &mut Editor) {
        if self.job.is_running() { return; }
        if editor.project().is_empty() { self.problem = Some("Put something with speech on the timeline first.".into()); return; }
        // Without Whisper: offer it once; the next press uses Windows' speech recognition.
        if cfg!(windows) && crate::analysis::model_download::OFFERED && !self.speech_model_offered && crate::analysis::whisper::find().is_none() {
            self.speech_model_offered = true;
            self.offer_speech_model = true;
            self.problem = Some("Whisper hears speech much better than Windows' recogniser. Download it, or press Generate captions \
                                 again to use Windows' speech recognition.".into());
            return;
        }
        editor.pause();
        let folder = editor.media_folder();
        let style = self.style();
        self.problem = None;
        self.job_style = Some(style.clone());
        self.job.start("Listening to the timeline…", speech::captions_job(editor.project().clone(), move |m| folder.join(&m.file_name), style));
    }

    /// For the build's screenshot: a few captions on the demo project, the Pop look chosen.
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        let srt = "1\n00:00:00,500 --> 00:00:02,000\nWelcome back to the channel\n\n2\n00:00:02,200 --> 00:00:03,800\nToday we are editing on Windows\n\n\
                   3\n00:00:04,000 --> 00:00:05,600\nwith automatic captions\n";
        let style = self.style();
        self.track = editor.apply_change("Import captions", |p| captions::import_subtitles(p, srt, &style));
        self.preset = "pop";
    }

    /// Asks for a subtitle file to import as a new Captions track.
    pub fn ask_import(&mut self, ctx: &egui::Context) {
        self.files.ask(ctx, FileKind::Import, || rfd::FileDialog::new().set_title("Import subtitles")
            .add_filter("Subtitles", &["srt", "vtt"]).pick_file());
    }

    /// File → Export subtitles…: the window with every choice (track, format, styling, speaker names, range).
    pub fn open_subtitle_export(&mut self, editor: &Editor) {
        if !self.names_read { self.names_read = true; self.speaker_names = read_speaker_names(editor); }
        self.export.open(editor);
    }

    /// Draws that window; called every frame, whether or not the panel is shown.
    pub fn export_window(&mut self, ctx: &egui::Context, editor: &mut Editor) {
        let names: std::collections::BTreeMap<i64, String> = self.speaker_names.iter().filter(|(_, n)| !n.trim().is_empty()).map(|(k, v)| (*k, v.clone())).collect();
        self.export.tick(ctx, editor, &names);
    }

    /// Asks where to save the shown caption track as SRT (`srt`) or WebVTT.
    pub fn ask_export(&mut self, ctx: &egui::Context, editor: &mut Editor, srt: bool) { self.ask_export_as(ctx, editor, if srt { FileKind::Srt } else { FileKind::Vtt }); }

    fn ask_export_as(&mut self, ctx: &egui::Context, editor: &mut Editor, kind: FileKind) {
        if self.current_track(editor.project()).is_none() { editor.show_message("There are no captions to export."); return; }
        let ext = if kind == FileKind::Srt { "srt" } else { "vtt" };
        let file = format!("{}.{ext}", editor.project().name);
        self.files.ask(ctx, kind, move || rfd::FileDialog::new().set_title("Export subtitles")
            .add_filter(ext.to_uppercase(), &[ext]).set_file_name(file).save_file());
    }

    /// Picks up a finished job and a file dialog's answer. Called by `ui`; also safe to call every frame when the
    /// panel is hidden, so captions still arrive.
    pub fn poll(&mut self, editor: &mut Editor) {
        // A drag takes every change into its own undo step: wait for it to end.
        if editor.is_dragging() { return; }
        let style = self.style();
        self.follow.poll(editor, &style);
        if let Some(end) = self.job.poll() {
            let style = self.job_style.take().unwrap_or_default();
            match end {
                Finished::Done(lines) => {
                    if let Some(track) = editor.apply_change("Add captions", |p| { let t = captions::add_captions(p, &lines, &style).map_err(|e| e.to_string())?; super::game_captions::finish(p, t, &style); Ok(t) }) {
                        self.track = Some(track);
                        editor.show_message(format!("{} captions added on a new Captions track.", lines.len()));
                    }
                }
                Finished::Cancelled => {}
                Finished::Failed(why) => self.problem = Some(why),
            }
        }
        if let Some((kind, Some(path))) = self.files.answer() { self.file_chosen(editor, kind, &path); }
    }

    fn file_chosen(&mut self, editor: &mut Editor, kind: FileKind, path: &std::path::Path) {
        match kind {
            FileKind::Import => {
                let text = match std::fs::read(path) {
                    Ok(bytes) => String::from_utf8_lossy(&bytes).trim_start_matches('\u{feff}').to_string(),
                    Err(e) => { editor.show_message(format!("Couldn't read {}: {e}", path.display())); return; }
                };
                let style = self.style();
                let offset = Time::seconds(self.import_offset);
                if let Some(track) = editor.apply_change("Import captions", |p| import_shifted(p, &text, &style, offset)) {
                    self.track = Some(track);
                }
            }
            FileKind::Srt | FileKind::Vtt | FileKind::VttWords => {
                let Some(track) = self.current_track(editor.project()) else { return };
                let lines = captions::captions_on_track(editor.project(), track);
                let names: std::collections::BTreeMap<i64, String> = self.speaker_names.iter().filter(|(_, n)| !n.trim().is_empty()).map(|(k, v)| (*k, v.clone())).collect();
                let text = if kind == FileKind::Srt { captions::write_srt(&lines) } else { captions::write_vtt_named(&lines, kind == FileKind::VttWords, &names) };
                match std::fs::write(path, text) {
                    Ok(_) => editor.show_message(format!("Saved {} captions to {}.", lines.len(), path.display())),
                    Err(e) => editor.show_message(format!("Couldn't save {}: {e}", path.display())),
                }
            }
        }
    }

    /// The caption track shown: the chosen one while it is still a caption track, else the first.
    pub(super) fn current_caption_track(&self, project: &Project) -> Option<Id> { self.current_track(project) }

    fn current_track(&self, project: &Project) -> Option<Id> {
        let tracks = captions::caption_tracks(project);
        self.track.filter(|t| tracks.contains(t)).or_else(|| tracks.first().copied())
    }
}

/// The Captions panel.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut CaptionsPanel) {
    state.poll(editor);
    let project_empty = editor.project().is_empty();

    // The one thing most people come here for, first: the button, then the speech's language.
    widgets::section(ui, "Auto captions");
    if state.job.is_running() {
        state.job.progress_ui(ui);
    } else {
        let r = widgets::accent_button(ui, &format!("{}  Generate captions", icons::SPARKLES), "Generate captions from the timeline's speech", !project_empty)
            .on_disabled_hover_text("Put something with speech on the timeline first");
        if r.clicked() { state.start_auto_captions(editor); }
    }
    ui.add_space(4.0);
    language_picker(ui, state);
    hint(ui, &format!("Turns the timeline's speech into editable captions on a new Captions track, heard offline by {}.",
                      crate::analysis::speech::recognizer_name()));
    if let Some(problem) = &state.problem {
        ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER));
    }

    widgets::section(ui, "Style");
    let track = state.current_track(editor.project());
    preset_grid(ui, &mut state.preset, state.user_choice.is_none());

    my_styles(ui, state);
    customise(ui, state);
    ui.horizontal(|ui| {
        let r = widgets::plain_button(ui, "Apply to track", "Give every caption on the track this look", track.is_some())
            .on_hover_text("Every caption on the track gets this look; words and times stay");
        if r.clicked() {
            if let Some(track) = track {
                let style = state.style();
                editor.apply_change("Caption style", |p| { captions::restyle_captions(p, track, &style).map_err(|e| e.to_string())?; super::game_captions::finish(p, track, &style); Ok(()) });
            }
        }
        let r = widgets::plain_button(ui, "Cut again", "Cut the track's captions again with these rules", track.is_some())
            .on_hover_text("The words and their timing stay (and any fixes you typed); the captions are cut again by the rules under Customise > Cutting");
        if r.clicked() {
            if let Some(track) = track {
                let style = state.style();
                editor.apply_change("Cut captions again", |p| { captions::resegment_captions(p, track, &style, true).map_err(|e| e.to_string())?; super::game_captions::finish(p, track, &style); Ok(()) });
            }
        }
    });
    if let Some(track) = track {
        let speakers = speaker_count(editor.project(), track);
        if speakers > 0 {
            ui.horizontal(|ui| {
                let on = state.custom.speaker_colours.is_some_and(|n| n >= speakers);
                if ui.checkbox(&mut on.clone(), format!("A colour for each of the {speakers} speakers")).on_hover_text("Each speaker's captions get their own colour when the style is applied").clicked() {
                    state.custom.speaker_colours = if on { None } else { Some(speakers) };
                }
            });
            speakers_ui(ui, editor, state, track, speakers);
            if state.follow.is_drawing() {
                hint(ui, "Draw a box round the character's head and shoulders on the picture, at a moment they are on screen.");
            }
            state.follow.progress_ui(ui);
            if let Some(problem) = &state.follow.problem {
                ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER));
            }
        }
    }

    widgets::section(ui, "Subtitle files");
    ui.horizontal_wrapped(|ui| {
        let busy = state.files.is_open();
        if widgets::flat_tool(ui, icons::DOWNLOAD, "Import SRT / VTT…", "Import a subtitle file (SRT or WebVTT) as a new Captions track", !busy, true, None).clicked() {
            state.ask_import(ui.ctx());
        }
        ui.add(egui::DragValue::new(&mut state.import_offset).range(-3600.0..=36_000.0).speed(0.1).prefix("starting at ").suffix(" s"))
            .on_hover_text("Where the file's first moment lands on the timeline (for a file made for a video with a slate or an intro)");
        for (kind, label, tip) in [(FileKind::Srt, "Export SRT…", "Save the track's captions as a SRT file"),
                                   (FileKind::Vtt, "Export VTT…", "Save the track's captions as a WebVTT file"),
                                   (FileKind::VttWords, "VTT with word times…", "WebVTT with each word's time, so another editor or player can highlight word by word")] {
            if widgets::flat_tool(ui, icons::SHARE, label, tip, !busy && track.is_some(), true, None).clicked() {
                state.ask_export_as(ui.ctx(), editor, kind);
            }
        }
    });

    lines_ui(ui, editor, state, track);
}

/// The person's saved looks: click one to use it, right-click to delete it; and a name field to save the look as it
/// is now (a ready-made one with the changes made).
fn my_styles(ui: &mut egui::Ui, state: &mut CaptionsPanel) {
    egui::CollapsingHeader::new(format!("My styles ({})", state.user.len())).default_open(!state.user.is_empty()).show(ui, |ui| {
        let mut remove = None;
        ui.horizontal_wrapped(|ui| {
            for (i, u) in state.user.iter().enumerate() {
                let on = state.user_choice == Some(i);
                let r = ui.add(egui::Button::new(RichText::new(&u.name).color(if on { theme::ACCENT } else { *theme::TEXT })).selected(on).min_size(egui::vec2(0.0, theme::CONTROL)));
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("My style {}", u.name)));
                if r.clone().on_hover_text("Use this look; right-click to delete it").clicked() { state.user_choice = Some(i); state.custom = Custom::default(); }
                r.context_menu(|ui| { if ui.button(format!("{}  Delete {}", icons::TRASH, u.name)).clicked() { remove = Some(i); ui.close(); } });
            }
        });
        if let Some(i) = remove {
            state.user.remove(i);
            state.user_choice = match state.user_choice { Some(c) if c == i => None, Some(c) if c > i => Some(c - 1), other => other };
            persist(&state.user);
        }
        ui.horizontal(|ui| {
            ui.add(egui::TextEdit::singleline(&mut state.new_name).hint_text("Name for this look").desired_width(150.0))
                .widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Name for the look to save"));
            let can = !state.new_name.trim().is_empty();
            if widgets::plain_button(ui, "Save as my style", "Keep the look as it is now (with the changes below), to use again", can).clicked() {
                let style = state.style();
                let i = save_user_style(&mut state.user, &state.new_name.clone(), style);
                state.user_choice = Some(i);
                state.custom = Custom::default();
                state.new_name.clear();
                persist(&state.user);
            }
        });
    });
}

fn persist(styles: &[UserStyle]) {
    if let Some(f) = user_styles_file() { let _ = write_user_styles(&f, styles); }
}

/// Size, place, case and the word-by-word highlight, on top of the chosen look. "Apply to track" gives it to the
/// captions already made; new captions get it too.
fn customise(ui: &mut egui::Ui, state: &mut CaptionsPanel) {
    let base = state.base_style();
    let now = state.style();
    let c = &mut state.custom;
    egui::CollapsingHeader::new("Customise").default_open(super::demo_scene::scene_is("captions")).show(ui, |ui| {
        let mut size = now.title.get("size").and_then(Value::as_f64).unwrap_or(0.055) * 100.0;
        if ui.add(egui::Slider::new(&mut size, 2.0..=14.0).text("Size").suffix("%")).changed() { c.size = Some(size / 100.0); }
        let mut place = now.vertical_position * 100.0;
        if ui.add(egui::Slider::new(&mut place, -45.0..=45.0).text("Height").suffix("%")).on_hover_text("Down from the middle of the picture").changed() {
            c.position = Some(place / 100.0);
        }
        let mut follow = super::game_captions::follows(&now);
        if ui.checkbox(&mut follow, "Follow the speaker").on_hover_text("Each speaker's captions sit just above their character and follow them; pick each character under Speakers").changed() {
            c.follow = Some(follow);
        }
        // The font and the words' colour.
        let font = now.title.get("fontName").and_then(Value::as_str).unwrap_or("").to_string();
        let shown = looks::TITLE_FONTS.iter().find(|f| f.1 == font).map(|f| f.0.to_string()).unwrap_or_else(|| if font.is_empty() { "System".into() } else { font.clone() });
        ui.horizontal(|ui| {
            egui::ComboBox::from_label("Font").selected_text(shown).show_ui(ui, |ui| {
                for (name, postscript) in looks::TITLE_FONTS { if ui.selectable_label(font == postscript, name).clicked() { c.font = Some(postscript.to_string()); } }
            });
            let mut col = colour_of(now.title.get("color")).unwrap_or(Color32::WHITE);
            if ui.color_edit_button_srgba(&mut col).on_hover_text("Colour of the words").changed() { c.colour = Some(col); }
        });
        // An outline round the letters, and a box behind the caption.
        ui.horizontal(|ui| {
            let current = colour_of(now.title.get("outline"));
            let mut on = current.is_some();
            if ui.checkbox(&mut on, "Outline").changed() { c.outline = Some(if on { Some(Color32::BLACK) } else { None }); }
            if let Some(mut col) = current {
                if ui.color_edit_button_srgba(&mut col).changed() { c.outline = Some(Some(col)); }
                let mut w = now.title.get("outlineWidth").and_then(Value::as_f64).unwrap_or(0.1) * 100.0;
                if ui.add(egui::Slider::new(&mut w, 1.0..=30.0).suffix("%")).on_hover_text("Thickness").changed() { c.outline_width = Some(w / 100.0); }
            }
        });
        ui.horizontal(|ui| {
            let current = colour_of(now.title.get("background"));
            let mut on = current.is_some();
            if ui.checkbox(&mut on, "Box behind").changed() { c.background = Some(if on { Some(Color32::from_rgba_unmultiplied(0, 0, 0, 160)) } else { None }); }
            if let Some(mut col) = current {
                if ui.color_edit_button_srgba(&mut col).changed() { c.background = Some(Some(col)); }
            }
        });
        let mut upper = now.title.get("uppercase").and_then(Value::as_bool).unwrap_or(false);
        if ui.checkbox(&mut upper, "CAPITALS").changed() { c.uppercase = Some(upper); }
        ui.label(RichText::new("The spoken word").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        for (label, key, wanted) in [("Colour", "highlight", true), ("Box", "highlightBackground", false)] {
            ui.horizontal(|ui| {
                let current = colour_of(now.title.get(key));
                let mut on = current.is_some();
                if ui.checkbox(&mut on, label).changed() {
                    let value = if on { Some(Color32::from_rgb(255, 220, 25)) } else { None };
                    if wanted { c.highlight = Some(value) } else { c.word_box = Some(value) }
                }
                if let Some(mut col) = current {
                    if ui.color_edit_button_srgba(&mut col).changed() { if wanted { c.highlight = Some(Some(col)) } else { c.word_box = Some(Some(col)) } }
                }
            });
        }
        let current = now.title["animation"]["inStyle"].as_str().unwrap_or("none").to_string();
        let shown = WORD_EFFECTS.iter().find(|(k, _)| *k == current).map_or("Other", |(_, n)| *n);
        egui::ComboBox::from_label("Comes in").selected_text(shown).show_ui(ui, |ui| {
            for (key, name) in WORD_EFFECTS { if ui.selectable_label(current == key, name).clicked() { c.word_effect = Some(key); } }
        });
        cutting(ui, c, &now);
        if *c != Custom::default() && ui.button("Back to the look's own").clicked() { *c = Custom::default(); }
    });
    let _ = base;
}

/// The ready-made looks, three to a row, each with a small sample; the chosen one lit.
/// Gives true when a look was clicked.
/// How the words are cut into captions and cleaned: a mode, a word limit, closing small gaps, names and numbers
/// kept together, filler sounds and swear words. They count for new captions and for "Cut again".
fn cutting(ui: &mut egui::Ui, c: &mut Custom, now: &CaptionStyle) {
    ui.add_space(4.0);
    ui.label(RichText::new("Cutting and cleaning").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
    egui::ComboBox::from_label("Show").selected_text(now.mode.title()).show_ui(ui, |ui| {
        for m in captions::CaptionMode::ALL { if ui.selectable_label(now.mode == m, m.title()).clicked() { c.mode = Some(m); } }
    });
    let mut words = now.max_words_per_caption as i64;
    ui.horizontal(|ui| {
        if ui.add(egui::DragValue::new(&mut words).range(0..=12).speed(0.1)).on_hover_text("0: no limit").changed() { c.max_words = Some(words.max(0) as usize); }
        ui.label(if words == 0 { "words at most per caption (no limit)" } else { "words at most per caption" });
    });
    let mut gap = now.close_gaps_under.as_seconds();
    ui.horizontal(|ui| {
        if ui.add(egui::DragValue::new(&mut gap).range(0.0..=1.0).speed(0.01).suffix(" s").max_decimals(2)).changed() { c.close_gaps = Some(gap); }
        ui.label("gaps shorter than this are closed");
    });
    let mut keep = now.keep_names_and_numbers_together;
    if ui.checkbox(&mut keep, "Keep names and numbers together").on_hover_text("Never break inside a number or a name, and avoid ending a caption on \"the\"").changed() { c.keep_together = Some(keep); }
    let mut fillers = now.cleanup.remove_fillers;
    if ui.checkbox(&mut fillers, "Leave out filler sounds (um, uh)").changed() { c.remove_fillers = Some(fillers); }
    use editor_core::censor::ProfanityFilter as P;
    let shown = match now.cleanup.profanity { P::Off => "Off", P::Mask => "First letter kept (f***)", P::Hide => "All stars (****)" };
    egui::ComboBox::from_label("Swear words").selected_text(shown).show_ui(ui, |ui| {
        for (p, name) in [(P::Off, "Off"), (P::Mask, "First letter kept (f***)"), (P::Hide, "All stars (****)")] {
            if ui.selectable_label(now.cleanup.profanity == p, name).clicked() { c.profanity = Some(p); }
        }
    }).response.on_hover_text("In the captions only: the sound is not changed");
}

/// The ready-made looks as tiles: as many to a row as the panel's width takes (each at least `MIN_TILE` wide, the
/// row filled edge to edge), two rows at first with "All styles" for the rest, so a tile is never cut in half.
fn preset_grid(ui: &mut egui::Ui, chosen: &mut &'static str, lit: bool) -> bool {
    const MIN_TILE: f32 = 104.0;
    const FIRST_ROWS: usize = 2;
    let mut clicked = false;
    let presets = super::game_captions::presets();
    let gap = 6.0;
    let room = ui.available_width();
    let columns = (((room + gap) / (MIN_TILE + gap)).floor() as usize).clamp(2, 6);
    let width = ((room - gap * (columns as f32 - 1.0)) / columns as f32).floor();
    let all_id = ui.make_persistent_id("caption-styles-all");
    let all = ui.data(|d| d.get_temp::<bool>(all_id)).unwrap_or(false);
    let rows: Vec<_> = presets.chunks(columns).collect();
    // The chosen look always shows, even while folded.
    let chosen_row = rows.iter().position(|r| r.iter().any(|p| p.id == *chosen)).unwrap_or(0);
    let shown = if all { rows.len() } else { FIRST_ROWS.max(chosen_row + 1).min(rows.len()) };
    ui.spacing_mut().item_spacing.y = gap;
    for row in &rows[..shown] {
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = gap;
            for preset in *row {
                let on = lit && *chosen == preset.id;
                if preset_tile(ui, preset, on, width).clicked() { *chosen = preset.id; clicked = true; }
            }
        });
    }
    if rows.len() > FIRST_ROWS {
        let text = if all { format!("{} Fewer styles", icons::UP) } else { format!("{} All {} styles", icons::DOWN, presets.len()) };
        let r = ui.add(egui::Button::new(RichText::new(text).size(theme::SMALL_SIZE).color(*theme::TEXT_DIM)).frame_when_inactive(false));
        if r.clicked() { ui.data_mut(|d| d.insert_temp(all_id, !all)); }
    }
    clicked
}

fn preset_tile(ui: &mut egui::Ui, preset: &CaptionPreset, on: bool, width: f32) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(width, 42.0), egui::Sense::click());
    let p = ui.painter();
    let fill = if on { theme::ACCENT_DIM } else if r.hovered() { theme::HOVER } else { theme::RAISED };
    p.rect_filled(rect, theme::RADIUS, fill);
    p.rect_stroke(rect, theme::RADIUS, egui::Stroke::new(1.0_f32, if on { theme::ACCENT } else { *theme::LINE }), egui::StrokeKind::Inside);
    // The sample: the look's colours on a dark picture.
    let title = &preset.style.title;
    let text = if title.get("uppercase").and_then(Value::as_bool).unwrap_or(false) { "CAPTION" } else { "Caption" };
    let colour = colour_of(title.get("color")).unwrap_or(Color32::WHITE);
    let sample = egui::Rect::from_center_size(egui::pos2(rect.center().x, rect.min.y + 14.0), egui::vec2(width - 10.0, 18.0));
    let galley = p.layout_no_wrap(text.into(), egui::FontId::proportional(11.5), colour);
    let back = colour_of(title.get("background")).filter(|c| c.a() > 0);
    if let Some(back) = back {
        let pill = title.get("backgroundStyle").and_then(Value::as_str) == Some("pill");
        let b = egui::Rect::from_center_size(sample.center(), galley.size() + egui::vec2(10.0, 2.0));
        p.rect_filled(b, if pill { 9 } else { 2 }, back);
    }
    if let Some(outline) = colour_of(title.get("outline")) {
        for d in [egui::vec2(-1.0, 0.0), egui::vec2(1.0, 0.0), egui::vec2(0.0, -1.0), egui::vec2(0.0, 1.0)] {
            p.galley_with_override_text_color(sample.center() - galley.size() / 2.0 + d, galley.clone(), outline);
        }
    }
    p.galley(sample.center() - galley.size() / 2.0, galley, colour);
    p.text(egui::pos2(rect.center().x, rect.max.y - 9.0), egui::Align2::CENTER_CENTER, preset.name,
        egui::FontId::proportional(theme::SMALL_SIZE), if on { Color32::WHITE } else { *theme::TEXT_DIM });
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, on, format!("{} caption style", preset.name)));
    r.on_hover_text(format!("{} style", preset.name))
}

/// A colour as the project file writes it ({"red", "green", "blue", "alpha"}, 0…1).
fn colour_of(v: Option<&Value>) -> Option<Color32> {
    let v = v?;
    let c = |k: &str| v.get(k).and_then(Value::as_f64).map(|x| (x.clamp(0.0, 1.0) * 255.0).round() as u8);
    Some(Color32::from_rgba_unmultiplied(c("red")?, c("green")?, c("blue")?, c("alpha").unwrap_or(255)))
}

/// The track's caption lines: number (click to go there), start, end and words, each typed and kept on leaving the
/// field.
/// Who says a caption: its first timed word's speaker.
fn caption_speaker(clip: &editor_core::Clip) -> Option<i64> {
    clip.title.as_ref()?.get("words")?.as_array()?.iter().find_map(|w| w.get("speaker").and_then(Value::as_i64))
}

/// How many speakers the track's captions have (the highest speaker's number plus one; 0 when none is known).
fn speaker_count(p: &Project, track: Id) -> usize {
    p.track(track).map(|t| t.clips.iter().filter_map(caption_speaker).max().map_or(0, |m| m as usize + 1)).unwrap_or(0)
}

fn lines_ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut CaptionsPanel, track: Option<Id>) {
    let tracks = captions::caption_tracks(editor.project());
    widgets::section(ui, "Caption lines");
    let Some(track) = track else {
        hint(ui, "No captions yet: generate them or import a subtitle file.");
        return;
    };
    if tracks.len() > 1 {
        let name = |p: &Project, id: Id| {
            let n = p.tracks.iter().position(|t| t.id == id).unwrap_or(0);
            format!("{} · {}", n + 1, p.track(id).map(|t| t.name.as_str()).unwrap_or(""))
        };
        let shown = name(editor.project(), track);
        let r = egui::ComboBox::from_id_salt("caption-track").selected_text(shown).width(ui.available_width() - 4.0).show_ui(ui, |ui| {
            for id in &tracks {
                if ui.selectable_label(*id == track, name(editor.project(), *id)).clicked() { state.track = Some(*id); }
            }
        });
        r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Caption track"));
    }
    let rate = editor.project().settings.frame_rate;
    let locked = editor.project().track(track).is_some_and(|t| t.locked);
    if locked { hint(ui, &format!("{} The track is locked: unlock it to edit its captions.", icons::LOCK)); }
    let rows: Vec<(Id, Time, Time, String)> = editor.project().track(track).map(|t| t.clips.iter().filter_map(|c| {
        let text = c.title.as_ref()?.get("text")?.as_str()?.to_string();
        Some((c.id, c.start, c.end(), text))
    }).collect()).unwrap_or_default();
    let speakers = speaker_count(editor.project(), track);
    let speaker_of: std::collections::HashMap<Id, Option<i64>> = editor.project().track(track).map(|t| t.clips.iter().map(|c| (c.id, caption_speaker(c))).collect()).unwrap_or_default();
    let mut set_speaker: Option<(Id, Option<i64>)> = None;
    let playhead = editor.playhead();
    let mut commit: Option<(Id, Field, String)> = None;
    let mut go: Option<(Id, Time)> = None;
    egui::ScrollArea::vertical().id_salt("caption-lines").auto_shrink([false, true]).show(ui, |ui| {
        for (i, (id, start, end, text)) in rows.iter().enumerate() {
            let here = *start <= playhead && playhead < *end;
            let selected = editor.selection == Some(*id);
            let frame = egui::Frame::new().inner_margin(egui::Margin::symmetric(2, 2)).corner_radius(theme::RADIUS)
                .fill(if selected { *theme::ACCENT_DIM } else if here { *theme::RAISED } else { Color32::TRANSPARENT });
            frame.show(ui, |ui| {
                ui.horizontal(|ui| {
                    let number = ui.add(egui::Button::new(RichText::new(format!("{}", i + 1)).monospace().size(theme::SMALL_SIZE)
                        .color(if here { theme::ACCENT } else { *theme::TEXT_DIM })).frame_when_inactive(false).min_size(egui::vec2(26.0, theme::CONTROL)));
                    number.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("Go to caption {}", i + 1)));
                    if number.on_hover_text("Go to this caption").clicked() { go = Some((*id, *start)); }
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.spacing_mut().item_spacing.x = 3.0;
                            let s = captions::format_time(*start, '.');
                            if let Some(t) = field(ui, &mut state.editing, *id, Field::Start, &s, 94.0, false, !locked, &format!("Caption {} start", i + 1)) { commit = Some((*id, Field::Start, t)); }
                            ui.label(RichText::new(icons::RIGHT).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                            let e = captions::format_time(*end, '.');
                            if let Some(t) = field(ui, &mut state.editing, *id, Field::End, &e, 94.0, false, !locked, &format!("Caption {} end", i + 1)) { commit = Some((*id, Field::End, t)); }
                            ui.label(RichText::new(crate::ui::widgets::time_text(rate, *end - *start)).monospace().size(theme::SMALL_SIZE - 1.0).color(theme::TEXT_DIM))
                                .on_hover_text("How long it shows");
                        });
                        let width = ui.available_width();
                        if let Some(t) = field(ui, &mut state.editing, *id, Field::Text, text, width, true, !locked, &format!("Caption {} words", i + 1)) { commit = Some((*id, Field::Text, t)); }
                        let who = speaker_of.get(id).copied().flatten();
                        let shown = who.map_or("No speaker".to_string(), |s| format!("Speaker {}", s + 1));
                        let r = ui.add_enabled_ui(!locked, |ui| egui::ComboBox::from_id_salt(("caption-speaker", *id)).selected_text(shown).width(110.0).show_ui(ui, |ui| {
                            if ui.selectable_label(who.is_none(), "No speaker").clicked() { set_speaker = Some((*id, None)); }
                            // The speakers heard so far, and one more.
                            for s in 0..(speakers as i64 + 1).min(9) {
                                if ui.selectable_label(who == Some(s), format!("Speaker {}", s + 1)).clicked() { set_speaker = Some((*id, Some(s))); }
                            }
                        }));
                        r.inner.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, format!("Caption {} speaker", i + 1)));
                    });
                });
            });
        }
    });
    if let Some((id, speaker)) = set_speaker {
        let style = state.style();
        let _ = editor.apply_change("Set speaker", |p| captions::set_caption_speaker(p, id, speaker, Some(&style)).map_err(|e| e.to_string()));
    }
    if let Some((id, start)) = go {
        editor.selection = Some(id);
        editor.seek(start);
    }
    if let Some((id, which, text)) = commit {
        let _ = match which {
            Field::Text => editor.apply_change("Edit caption", |p| set_caption_text(p, id, &text)),
            Field::Start => editor.apply_change("Caption start", |p| set_caption_start(p, id, &text)),
            Field::End => editor.apply_change("Caption end", |p| set_caption_end(p, id, &text)),
        };
    }
}

/// One typed field: shows the project's value until typed in, then the words being typed; gives them when the field
/// is left with something changed.
#[allow(clippy::too_many_arguments)]
fn field(ui: &mut egui::Ui, editing: &mut Option<LineEdit>, clip: Id, which: Field, current: &str, width: f32, multiline: bool,
         enabled: bool, label: &str) -> Option<String> {
    let mine = editing.as_ref().is_some_and(|e| e.clip == clip && e.field == which);
    let mut text = if mine { editing.as_ref().map(|e| e.text.clone()).unwrap_or_default() } else { current.to_string() };
    let edit = if multiline {
        egui::TextEdit::multiline(&mut text).desired_rows(1).desired_width(width)
    } else {
        egui::TextEdit::singleline(&mut text).desired_width(width).font(egui::TextStyle::Monospace)
    };
    let r = ui.add_enabled(enabled, edit.id_salt(("caption-field", clip, which as u8)));
    r.widget_info(|| egui::WidgetInfo::text_edit(enabled, text.clone(), "", label));
    if r.has_focus() || r.changed() {
        *editing = Some(LineEdit { clip, field: which, text: text.clone() });
    }
    let leave = r.lost_focus() || (!multiline && r.has_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)));
    if leave && (mine || r.changed()) {
        let typed = editing.take().map(|e| e.text).unwrap_or(text);
        if typed != current { return Some(typed); }
    }
    None
}

// MARK: The edits the lines make (on a project, for undo steps and tests)

fn caption_title(project: &Project, clip_id: Id) -> Result<Value, String> {
    project.clip(clip_id).ok_or_else(|| "That caption is no longer there.".to_string())?
        .title.clone().ok_or_else(|| "That clip isn't a caption.".to_string())
}

fn title_words_of(title: &Value) -> Vec<TitleWord> {
    title.get("words").cloned().and_then(|w| serde_json::from_value(w).ok()).unwrap_or_default()
}

/// New words for a caption: its title's text, with the timing of the words it had spread over the new ones (so
/// word-by-word styles still follow the speech).
pub fn set_caption_text(project: &mut Project, clip_id: Id, text: &str) -> Result<(), String> {
    let text = text.trim();
    if text.is_empty() { return Err("A caption needs words: to remove it, delete its clip on the timeline.".into()); }
    let mut title = caption_title(project, clip_id)?;
    let heard: Vec<TranscribedWord> = title_words_of(&title).into_iter()
        .map(|w| TranscribedWord::new(&w.text, w.start, w.duration, 1.0)).collect();
    title["text"] = json!(text);
    title["words"] = serde_json::to_value(captions::title_words(&heard, text, Time::ZERO)).map_err(|e| e.to_string())?;
    looks::set_title(project, clip_id, &title).map_err(|e| e.to_string())
}

fn typed_time(text: &str) -> Result<Time, String> {
    captions::parse_time(text.trim()).ok_or_else(|| "Write times as hours:minutes:seconds, for example 00:01:02.500.".into())
}

/// A caption's new start (its end stays), on the frame grid and never over the caption before it. Its words keep
/// their place on the timeline.
pub fn set_caption_start(project: &mut Project, clip_id: Id, typed: &str) -> Result<(), String> {
    let time = typed_time(typed)?;
    let old = project.clip(clip_id).ok_or("That caption is no longer there.")?.start;
    let clip = project.trim_start(clip_id, time).map_err(|e| e.to_string())?;
    let moved = clip.start - old;
    if moved == Time::ZERO { return Ok(()); }
    let Some(mut title) = clip.title.clone() else { return Ok(()) };
    if title.get("words").is_some() {
        // Words are timed from the clip's start: a later start brings them earlier.
        let words: Vec<TitleWord> = title_words_of(&title).into_iter().filter_map(|mut w| {
            let end = w.start + w.duration - moved;
            if end <= Time::ZERO { return None; }
            w.start = (w.start - moved).max(Time::ZERO);
            w.duration = end - w.start;
            Some(w)
        }).collect();
        title["words"] = serde_json::to_value(words).map_err(|e| e.to_string())?;
        looks::set_title(project, clip_id, &title).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// A caption's new end (its start stays), on the frame grid and never over the caption after it.
pub fn set_caption_end(project: &mut Project, clip_id: Id, typed: &str) -> Result<(), String> {
    let time = typed_time(typed)?;
    project.trim_end(clip_id, time, false).map(|_| ()).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(x: f64) -> Time { Time::seconds(x) }

    /// A project with a Captions track of two captions, words timed.
    fn captioned() -> (Project, Id, Vec<Id>) {
        let mut p = Project::new("Captions");
        let words = vec![TranscribedWord::new("Hello", s(1.0), s(0.4), 0.9), TranscribedWord::new("there", s(1.5), s(0.4), 0.9)];
        let lines = vec![
            TimedCaption { text: "Hello there".into(), range: editor_core::TimeRange::new(s(1.0), s(1.0)), words },
            TimedCaption::new("Second line", editor_core::TimeRange::new(s(3.0), s(1.0))),
        ];
        let track = captions::add_captions(&mut p, &lines, &CaptionStyle::default()).unwrap();
        let ids = p.track(track).unwrap().clips.iter().map(|c| c.id).collect();
        (p, track, ids)
    }

    #[test]
    fn new_words_keep_the_heard_timing_and_name_the_title() {
        let (mut p, _, ids) = captioned();
        set_caption_text(&mut p, ids[0], "  Hello, my FRIEND!  ").unwrap();
        let clip = p.clip(ids[0]).unwrap();
        let title = clip.title.as_ref().unwrap();
        assert_eq!(title["text"], json!("Hello, my FRIEND!"));
        let words = title_words_of(title);
        assert_eq!(words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["Hello,", "my", "FRIEND!"]);
        // Three words over two heard ones: each takes the timing of the heard word at the same place.
        assert_eq!(words[0].start, Time::ZERO);
        assert_eq!(words[2].start, s(0.5));
        assert!(words[2].emphasis);
        // The look is kept.
        assert_eq!(title["size"], CaptionStyle::default().title["size"]);
        assert_eq!(p.media_item(clip.media_id).unwrap().name, "Hello, my FRIEND!");
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_caption_without_words_writes_no_word_timing_and_empty_text_is_refused() {
        let (mut p, _, ids) = captioned();
        set_caption_text(&mut p, ids[1], "Two\nlines").unwrap();
        let title = p.clip(ids[1]).unwrap().title.clone().unwrap();
        assert_eq!(title["text"], json!("Two\nlines"));
        assert_eq!(title["words"], json!([]));
        let before = p.clone();
        assert!(set_caption_text(&mut p, ids[1], "   ").is_err());
        assert_eq!(p, before);
    }

    #[test]
    fn times_are_typed_snapped_to_frames_and_stop_at_neighbours() {
        let (mut p, _, ids) = captioned();
        set_caption_end(&mut p, ids[0], "00:00:02.500").unwrap();
        assert_eq!(p.clip(ids[0]).unwrap().end(), s(2.5));
        // Not over the next caption (it starts at 3 s).
        set_caption_end(&mut p, ids[0], "00:00:09.000").unwrap();
        assert_eq!(p.clip(ids[0]).unwrap().end(), s(3.0));
        // Not before the one before.
        set_caption_start(&mut p, ids[1], "00:00:00.000").unwrap();
        assert_eq!(p.clip(ids[1]).unwrap().start, s(3.0));
        // On frames (30 fps by default).
        let rate = p.settings.frame_rate;
        set_caption_start(&mut p, ids[1], "00:00:03.517").unwrap();
        let start = p.clip(ids[1]).unwrap().start;
        assert_eq!(rate.snap(start), start);
        assert!(set_caption_start(&mut p, ids[1], "soon").is_err());
        assert!(p.problems().is_empty());
    }

    #[test]
    fn a_later_start_keeps_the_words_where_they_are_said() {
        let (mut p, _, ids) = captioned();
        // "Hello" at 0…0.4 s and "there" at 0.5…0.9 s of the clip, which starts at 1 s.
        set_caption_start(&mut p, ids[0], "00:00:01.200").unwrap();
        let clip = p.clip(ids[0]).unwrap();
        assert_eq!(clip.start, s(1.2));
        let words = title_words_of(clip.title.as_ref().unwrap());
        assert_eq!(words.len(), 2);
        assert_eq!((words[0].start, words[0].duration), (Time::ZERO, s(0.2)));
        assert_eq!((words[1].start, words[1].duration), (s(0.3), s(0.4)));
        // A start past the first word drops it.
        set_caption_start(&mut p, ids[0], "00:00:01.500").unwrap();
        let words = title_words_of(p.clip(ids[0]).unwrap().title.as_ref().unwrap());
        assert_eq!(words.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(), ["there"]);
        assert_eq!(words[0].start, Time::ZERO);
    }

    #[test]
    fn the_shown_track_follows_the_project() {
        let (p, track, _) = captioned();
        let mut state = CaptionsPanel::default();
        assert_eq!(state.current_track(&p), Some(track));
        state.track = Some(Id::new());
        assert_eq!(state.current_track(&p), Some(track));
        assert_eq!(state.current_track(&Project::new("Empty")), None);
        assert_eq!(state.style(), captions::preset("clean").unwrap().style);
    }

    #[test]
    fn an_imported_file_can_start_later_and_keeps_its_spacing() {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n2\n00:00:04,000 --> 00:00:05,000\nTwo\n";
        let mut p = crate::store::demo_project().unwrap();
        let id = import_shifted(&mut p, srt, &CaptionStyle::default(), Time::seconds(10.0)).unwrap();
        let starts: Vec<Time> = p.track(id).unwrap().clips.iter().map(|c| c.start).collect();
        assert_eq!(starts, vec![Time::seconds(11.0), Time::seconds(14.0)]);
        // Earlier than zero: the first caption is left out.
        let mut q = crate::store::demo_project().unwrap();
        let id = import_shifted(&mut q, srt, &CaptionStyle::default(), Time::seconds(-2.0)).unwrap();
        assert_eq!(q.track(id).unwrap().clips.len(), 1);
        assert_eq!(q.track(id).unwrap().clips[0].start, Time::seconds(2.0));
    }

    #[test]
    fn colours_read_as_the_project_writes_them() {
        assert_eq!(colour_of(Some(&captions::rgba(1.0, 0.0, 0.0, 0.5))), Some(Color32::from_rgba_unmultiplied(255, 0, 0, 128)));
        assert_eq!(colour_of(Some(&json!({"red": 1.0}))), None);
        assert_eq!(colour_of(None), None);
    }

    #[test]
    fn custom_changes_go_on_top_of_a_look_and_clear() {
        let base = captions::preset("pop").unwrap().style;
        let custom = Custom { size: Some(0.1), position: Some(-0.2), uppercase: Some(false), highlight: Some(Some(Color32::from_rgb(0, 255, 0))),
            word_box: Some(Some(Color32::BLUE)), word_effect: Some("karaoke"), ..Custom::default() };
        let s = custom.apply(base.clone());
        assert_eq!(s.title["size"], serde_json::json!(0.1));
        assert_eq!(s.vertical_position, -0.2);
        assert_eq!(s.title["uppercase"], serde_json::json!(false));
        assert_eq!(s.title["animation"]["inStyle"], serde_json::json!("karaoke"));
        assert!(s.title.get("highlightBackground").is_some());
        let off = Custom { highlight: Some(None), ..Custom::default() }.apply(base.clone());
        assert!(off.title.get("highlight").is_none());
        assert_eq!(Custom::default().apply(base.clone()), base);
    }

    #[test]
    fn styled_captions_survive_an_srt_and_a_vtt_round_trip() {
        let srt = "1\n00:00:00,500 --> 00:00:02,000\nWelcome back\n\n2\n00:00:02,500 --> 00:00:04,000\nto the channel\n";
        let style = Custom { size: Some(0.09), highlight: Some(Some(Color32::YELLOW)), ..Custom::default() }.apply(captions::preset("karaoke").unwrap().style);
        let mut p = editor_core::Project::new("t");
        let track = captions::import_subtitles(&mut p, srt, &style).unwrap();
        let lines = captions::captions_on_track(&p, track);
        assert_eq!(lines.len(), 2);
        for (text, kind) in [(captions::write_srt(&lines), "srt"), (captions::write_vtt(&lines, true), "vtt")] {
            let again = captions::parse_subtitles(&text).unwrap_or_else(|e| panic!("{kind}: {e:?}"));
            assert_eq!(again.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), lines.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(), "{kind}");
            assert_eq!(again.iter().map(|c| c.range).collect::<Vec<_>>(), lines.iter().map(|c| c.range).collect::<Vec<_>>(), "{kind}");
        }
        // The look is on the clips: the highlight colour is there.
        let clip = p.tracks.iter().flat_map(|t| &t.clips).next().unwrap();
        assert!(clip.title.as_ref().unwrap().get("highlight").is_some());
    }

    #[test]
    fn font_colour_outline_and_box_go_on_top_and_come_off_again() {
        let base = captions::preset("clean").unwrap().style;
        let s = Custom { font: Some("Impact".into()), colour: Some(Color32::from_rgb(255, 0, 0)), outline: Some(Some(Color32::BLACK)), outline_width: Some(0.2),
            background: Some(Some(Color32::from_rgba_unmultiplied(0, 0, 0, 160))), ..Custom::default() }.apply(base.clone());
        assert_eq!(s.title["fontName"], json!("Impact"));
        assert!(s.title.get("color").is_some() && s.title.get("outline").is_some());
        assert_eq!(s.title["outlineWidth"], json!(0.2));
        assert_eq!(s.title["backgroundStyle"], json!("box"));
        // Off again.
        let off = Custom { outline: Some(None), background: Some(None), ..Custom::default() }.apply(s);
        assert!(off.title.get("outline").is_none() && off.title.get("outlineWidth").is_none() && off.title.get("background").is_none());
        // A width without an outline does nothing.
        let none = Custom { outline_width: Some(0.3), ..Custom::default() }.apply(base.clone());
        assert_eq!(none, base);
    }

    #[test]
    fn saved_looks_keep_their_names_replace_on_a_repeat_and_survive_a_file() {
        let mut list = vec![];
        let a = captions::preset("pop").unwrap().style;
        let b = captions::preset("neon").unwrap().style;
        assert_eq!(save_user_style(&mut list, "  My pop ", a.clone()), 0);
        assert_eq!(save_user_style(&mut list, "Neon", b.clone()), 1);
        assert_eq!(save_user_style(&mut list, "my POP", b.clone()), 0, "the same name is replaced");
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].style, b);
        let file = std::env::temp_dir().join(format!("caption-styles-{}.json", std::process::id()));
        write_user_styles(&file, &list).unwrap();
        assert_eq!(read_user_styles(&file), list);
        let _ = std::fs::remove_file(&file);
        assert!(read_user_styles(&file).is_empty());
    }

    #[test]
    fn a_speakers_own_colour_and_height_go_on_top_of_the_palette() {
        let custom = Custom { speaker_colours: Some(2), speakers: vec![
            SpeakerEdit { speaker: 1, colour: Some(Color32::from_rgb(255, 0, 0)), vertical: Some(0.2) },
            SpeakerEdit { speaker: 3, colour: None, vertical: Some(-0.1) }], ..Default::default() };
        let s = custom.apply(CaptionStyle::default());
        let of = |n: i64| s.speaker_styles.iter().find(|x| x.speaker == n).unwrap();
        assert_eq!(colour_of(of(1).color.as_ref()), Some(Color32::from_rgb(255, 0, 0)));
        assert_eq!((of(1).vertical_position, of(3).vertical_position, of(3).color.clone()), (Some(0.2), Some(-0.1), None));
        // The first speaker kept the palette's.
        assert!(of(0).color.is_some());
    }

    #[test]
    fn cutting_choices_go_on_top_of_the_look() {
        let base = CaptionStyle::default();
        let custom = Custom { mode: Some(captions::CaptionMode::ShortPhrases), max_words: Some(4), close_gaps: Some(0.4), keep_together: Some(false),
            remove_fillers: Some(true), profanity: Some(editor_core::censor::ProfanityFilter::Mask), speaker_colours: Some(2), ..Default::default() };
        let s = custom.apply(base.clone());
        assert_eq!((s.mode, s.max_lines, s.max_words_per_caption), (captions::CaptionMode::ShortPhrases, 1, 4));
        assert_eq!(s.close_gaps_under, Time::seconds(0.4));
        assert!(!s.keep_names_and_numbers_together && s.cleanup.remove_fillers);
        assert_eq!(s.cleanup.profanity, editor_core::censor::ProfanityFilter::Mask);
        assert_eq!(s.speaker_styles.len(), 2);
        // Nothing chosen: the look as it was.
        assert_eq!(Custom::default().apply(base.clone()), base);
    }

    #[test]
    fn cutting_again_and_naming_a_speaker_are_one_undo_step_each() {
        let (p, track, ids) = captioned();
        let mut e = crate::editor::Editor::new(std::env::temp_dir().join(format!("destinova-cap-{}", Id::new())), p, crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let before = e.project().clone();
        let style = Custom { mode: Some(captions::CaptionMode::SingleWord), ..Default::default() }.apply(CaptionStyle::default());
        assert!(e.apply_change("Cut captions again", |p| captions::resegment_captions(p, track, &style, true).map_err(|e| e.to_string())).is_some());
        let words_after = e.project().track(track).unwrap().clips.len();
        assert!(words_after >= ids.len(), "single words make at least as many captions");
        assert!(e.project().problems().is_empty());
        e.undo();
        assert_eq!(e.project().track(track).unwrap().clips.len(), before.track(track).unwrap().clips.len());
        let first = e.project().track(track).unwrap().clips[0].id;
        assert!(e.apply_change("Set speaker", |p| captions::set_caption_speaker(p, first, Some(1), Some(&CaptionStyle::default().with_speaker_colors(2))).map_err(|e| e.to_string())).is_some());
        let c = e.project().track(track).unwrap().clips.iter().find(|c| c.id == first).unwrap().clone();
        assert_eq!(caption_speaker(&c), Some(1));
        assert_eq!(speaker_count(e.project(), track), 2);
        e.undo();
        let c = e.project().track(track).unwrap().clips.iter().find(|c| c.id == first).unwrap().clone();
        assert_eq!(caption_speaker(&c), None);
    }
}

/// One row for each speaker: their captions' colour and height, and buttons to jump to their previous and next line.
fn speakers_ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut CaptionsPanel, track: Id, speakers: usize) {
    let style = state.style();
    let palette = captions::CaptionSpeakerStyle::palette();
    let lines: Vec<(Time, Option<i64>)> = editor.project().track(track).map(|t| t.clips.iter().map(|c| (c.start, caption_speaker(c))).collect()).unwrap_or_default();
    let playhead = editor.playhead();
    if !state.names_read {
        state.names_read = true;
        state.speaker_names = read_speaker_names(editor);
    }
    let mut names_changed = false;
    egui::CollapsingHeader::new("Speakers").default_open(false).show(ui, |ui| {
        for speaker in 0..speakers.min(8) as i64 {
            let now = style.speaker_styles.iter().find(|s| s.speaker == speaker);
            let outlined = super::game_captions::colours_outline(&style);
            let mut colour = now.and_then(|s| colour_of(if outlined { s.outline.as_ref() } else { s.color.as_ref() }))
                .or_else(|| if outlined { colour_of(Some(&super::game_captions::speaker_colour(speaker))) }
                    else { colour_of(Some(&palette[speaker as usize % palette.len()])) }).unwrap_or(Color32::WHITE);
            let mut height = now.and_then(|s| s.vertical_position).unwrap_or(style.vertical_position) * 100.0;
            let edit = |custom: &mut Custom| -> usize {
                match custom.speakers.iter().position(|e| e.speaker == speaker) {
                    Some(i) => i,
                    None => { custom.speakers.push(SpeakerEdit { speaker, colour: None, vertical: None }); custom.speakers.len() - 1 }
                }
            };
            ui.horizontal(|ui| {
                let mut name = state.speaker_names.get(&speaker).cloned().unwrap_or_default();
                let shown = ui.add(egui::TextEdit::singleline(&mut name).hint_text(format!("Speaker {}", speaker + 1)).desired_width(86.0));
                shown.widget_info(|| egui::WidgetInfo::text_edit(true, name.clone(), "", format!("Name of speaker {}", speaker + 1)));
                if shown.changed() { state.speaker_names.insert(speaker, name.clone()); }
                if shown.lost_focus() { names_changed = true; }
                if ui.color_edit_button_srgba(&mut colour).on_hover_text("The colour of this speaker's captions").changed() {
                    let i = edit(&mut state.custom);
                    state.custom.speakers[i].colour = Some(colour);
                }
                if ui.add(egui::DragValue::new(&mut height).range(-45.0..=45.0).speed(0.5).suffix("%")).on_hover_text("How far down from the middle this speaker's captions sit").changed() {
                    let i = edit(&mut state.custom);
                    state.custom.speakers[i].vertical = Some(height / 100.0);
                }
                let first = lines.iter().find(|l| l.1 == Some(speaker)).map(|l| l.0);
                if widgets::icon_button(ui, icons::PLAY, &format!("Play the first line of speaker {}", speaker + 1), first.is_some())
                    .on_hover_text("Play this speaker's first caption, to tell who it is").clicked() {
                    if let Some(t) = first { editor.pause(); editor.seek(t); editor.play(); }
                }
                let before = lines.iter().rev().find(|l| l.1 == Some(speaker) && l.0 < playhead).map(|l| l.0);
                let after = lines.iter().find(|l| l.1 == Some(speaker) && l.0 > playhead).map(|l| l.0);
                if widgets::icon_button(ui, icons::LEFT, &format!("Previous line by speaker {}", speaker + 1), before.is_some()).on_hover_text("Go to this speaker's previous caption").clicked() {
                    if let Some(t) = before { editor.pause(); editor.seek(t); }
                }
                if widgets::icon_button(ui, icons::RIGHT, &format!("Next line by speaker {}", speaker + 1), after.is_some()).on_hover_text("Go to this speaker's next caption").clicked() {
                    if let Some(t) = after { editor.pause(); editor.seek(t); }
                }
                if super::game_captions::follows(&style) {
                    let picking = state.follow.picking.is_some_and(|p| p.0 == speaker);
                    let r = widgets::icon_button(ui, icons::SQUARE_USER, &format!("Pick speaker {}'s character on the picture", speaker + 1), !state.follow.is_busy())
                        .on_hover_text("Draw a box round this speaker's character on the picture (at a moment they are on screen): their captions then follow them");
                    if r.clicked() { if picking { state.follow.cancel(); } else { state.follow.start(speaker, track); } }
                    if picking { r.highlight(); }
                }
            });
        }
        ui.label(RichText::new("Colours and heights are used when you apply the look to the track. Names go into WebVTT files as voices.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
    });
    if names_changed { write_speaker_names(editor, &state.speaker_names); }
}

/// The speakers' names in the project's transcripts (the first real name for each number, as the iPad reads them).
fn read_speaker_names(editor: &Editor) -> std::collections::BTreeMap<i64, String> {
    let media: Vec<Id> = editor.project().media.iter().map(|m| m.id).collect();
    let mut out = std::collections::BTreeMap::new();
    for t in crate::analysis::transcripts::load_all(&editor.folder, &media).values() {
        for (i, name) in t.speakers.iter().take(64).enumerate() {
            let name = name.trim();
            if !name.is_empty() && name != format!("Speaker {}", i + 1) { out.entry(i as i64).or_insert_with(|| name.to_string()); }
        }
    }
    out
}

/// Keeps the names in every transcript of the project (a number without a name is "Speaker N").
fn write_speaker_names(editor: &Editor, names: &std::collections::BTreeMap<i64, String>) {
    let media: Vec<Id> = editor.project().media.iter().map(|m| m.id).collect();
    let count = names.keys().max().map_or(0, |m| *m as usize + 1);
    for (_, mut t) in crate::analysis::transcripts::load_all(&editor.folder, &media) {
        let before = t.speakers.clone();
        let longest = t.speakers.len().max(count);
        t.speakers = (0..longest).map(|i| match names.get(&(i as i64)).map(|n| n.trim()).filter(|n| !n.is_empty()) {
            Some(n) => n.to_string(),
            None => t.speakers.get(i).cloned().filter(|n| !n.trim().is_empty()).unwrap_or_else(|| format!("Speaker {}", i + 1)),
        }).collect();
        if t.speakers != before { let _ = crate::analysis::transcripts::save(&editor.folder, &t); }
    }
}

/// A subtitle file's captions put on the timeline as a new Captions track, all moved `offset` later (or earlier:
/// ones that would start before zero are left out).
fn import_shifted(p: &mut Project, text: &str, style: &CaptionStyle, offset: Time) -> Result<Id, String> {
    if offset == Time::ZERO { return captions::import_subtitles(p, text, style); }
    let mut parsed = captions::parse_subtitles(text).map_err(|e| e.to_string())?;
    for c in &mut parsed {
        c.range = editor_core::TimeRange::new(c.range.start + offset, c.range.duration);
        for w in &mut c.words { w.start = w.start + offset; }
    }
    parsed.retain(|c| c.range.start >= Time::ZERO);
    captions::add_captions(p, &parsed, style).map_err(|e| e.to_string())
}

/// "Language": detect it from the sound, or one of Whisper's languages; kept in the preferences.
/// The speech's language, always shown: with Whisper it can be chosen (or detected); without it the choice is
/// greyed, with a Download button for the speech model (Windows' own recogniser uses Windows' language).
fn language_picker(ui: &mut egui::Ui, state: &mut CaptionsPanel) {
    if crate::analysis::whisper::find().is_none() {
        widgets::dialog_row(ui, "Language", |ui| {
            ui.add_enabled_ui(false, |ui| {
                egui::ComboBox::from_id_salt("captions-language-off").selected_text("Windows' speech language").width(180.0).show_ui(ui, |_| {});
            }).response.on_disabled_hover_text("Download Whisper to choose a language");
        });
        ui.horizontal(|ui| {
            ui.label(RichText::new("Download Whisper to choose a language").size(theme::SMALL_SIZE).color(*theme::TEXT_DIM));
            if crate::analysis::model_download::OFFERED
                && widgets::plain_button(ui, &format!("{} Download", icons::DOWNLOAD), "Download the Whisper speech model", true).clicked() {
                state.offer_speech_model = true;
            }
        });
        return;
    }
    let mut prefs = crate::prefs::get();
    let languages = crate::analysis::whisper::languages();
    let shown = prefs.caption_language.as_deref().and_then(|c| languages.iter().find(|l| l.0 == c)).map_or("Detect automatically", |l| l.1);
    let before = prefs.caption_language.clone();
    widgets::dialog_row(ui, "Language", |ui| {
        let r = egui::ComboBox::from_id_salt("captions-language").selected_text(shown).width(180.0).height(320.0).show_ui(ui, |ui| {
            ui.selectable_value(&mut prefs.caption_language, None, "Detect automatically");
            ui.separator();
            for (code, name) in &languages { ui.selectable_value(&mut prefs.caption_language, Some(code.to_string()), *name); }
        });
        r.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Language of the speech"));
    });
    if prefs.caption_language != before { let _ = crate::prefs::set(prefs); }
}
