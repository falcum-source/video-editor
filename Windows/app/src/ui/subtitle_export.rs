//! File → Export subtitles…, as the iPad's Subtitles screen: the captions (or any titles) of a track written as SRT,
//! WebVTT or a plain transcript, for the whole timeline or between the in and out marks. WebVTT can keep each
//! caption's look (colour, bold, place) and name who speaks (`<v Name>`). The cues are the track's own clips, so the
//! file always matches the captions burned into the video.

use super::analysis_jobs::FileAsk;
use super::widgets;
use crate::editor::Editor;
use editor_core::export_settings::ExportRange;
use editor_core::subtitles::{SubtitleFormat, SubtitleOptions};
use editor_core::{Id, Project};
use std::collections::BTreeMap;

#[derive(Default)]
pub struct SubtitleExport {
    open: bool,
    track: Option<Id>,
    format: Option<SubtitleFormat>,
    styled: bool,
    voices: bool,
    in_to_out: bool,
    file: FileAsk<Pending>,
}

/// What a save dialog was asked for.
struct Pending(SubtitleFormat, SubtitleOptions);

impl SubtitleExport {
    pub fn open(&mut self, editor: &Editor) {
        let tracks = editor.project().subtitle_source_tracks();
        self.track = self.track.filter(|t| tracks.iter().any(|x| x.id == *t)).or(tracks.first().map(|t| t.id));
        self.open = true;
    }

    pub fn is_open(&self) -> bool { self.open }

    pub fn tick(&mut self, ctx: &egui::Context, editor: &mut Editor, names: &BTreeMap<i64, String>) {
        if let Some((Pending(format, options), Some(path))) = self.file.answer() {
            let text = editor.project().subtitle_text(format, &options);
            match std::fs::write(&path, text) {
                Ok(_) => { editor.show_message(format!("Saved subtitles to {}.", path.display())); self.open = false; }
                Err(e) => editor.show_message(format!("Couldn't save {}: {e}", path.display())),
            }
        }
        if !self.open { return; }
        let tracks: Vec<(Id, String)> = editor.project().subtitle_source_tracks().iter().map(|t| (t.id, t.name.clone())).collect();
        let marked = editor.project().marked_range();
        let format = self.format.unwrap_or(SubtitleFormat::Srt);
        let (mut save, mut close) = (false, false);
        let mut open = true;
        let name_of = |id: Option<Id>| id.and_then(|i| tracks.iter().find(|t| t.0 == i)).map_or("No captions".to_string(), |t| t.1.clone());
        egui::Window::new("Export subtitles").open(&mut open).collapsible(false).resizable(false).anchor(egui::Align2::CENTER_CENTER, [0.0, 0.0]).show(ctx, |ui| {
            ui.set_width(440.0);
            if tracks.is_empty() {
                widgets::dialog_intro(ui, "Add captions or a title to the timeline to export subtitles.");
                if widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel { close = true; }
                return;
            }
            widgets::dialog_heading(ui, "File");
            widgets::dialog_row(ui, "Track", |ui| {
                egui::ComboBox::from_id_salt("subs track").selected_text(name_of(self.track)).width(220.0).show_ui(ui, |ui| {
                    for (id, name) in &tracks { ui.selectable_value(&mut self.track, Some(*id), name); }
                });
            });
            widgets::dialog_row(ui, "Format", |ui| {
                egui::ComboBox::from_id_salt("subs format").selected_text(format.title()).width(220.0).show_ui(ui, |ui| {
                    for f in SubtitleFormat::ALL { ui.selectable_value(&mut self.format, Some(f), f.title()); }
                });
            });
            if format == SubtitleFormat::WebVtt {
                widgets::dialog_row(ui, "Styling", |ui| { ui.checkbox(&mut self.styled, "Keep colour, bold words and place"); });
                if !names.is_empty() { widgets::dialog_row(ui, "Speakers", |ui| { ui.checkbox(&mut self.voices, "Include speaker names"); }); }
            } else if format == SubtitleFormat::PlainText {
                widgets::dialog_row(ui, "Capitals", |ui| { ui.checkbox(&mut self.styled, "Words as drawn"); });
            }
            widgets::dialog_heading(ui, "Range");
            widgets::dialog_row(ui, "Between marks", |ui| {
                ui.add_enabled(marked.is_some(), egui::Checkbox::new(&mut self.in_to_out, "Only between the in and out marks"));
            });
            widgets::dialog_hint(ui, if marked.is_some() { "Off: the whole timeline." } else { "Set in and out marks to export only a part." });
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Save…", !self.file.is_open())));
            if buttons.primary { save = true; }
            if buttons.cancel { close = true; }
        });
        if close || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        if save {
            let options = SubtitleOptions {
                track_id: self.track,
                keep_styling: self.styled && format != SubtitleFormat::Srt,
                range: match (self.in_to_out, marked) { (true, Some(r)) => ExportRange::Range(r), _ => ExportRange::Whole },
                speaker_names: if format == SubtitleFormat::WebVtt && self.voices { names.clone() } else { BTreeMap::new() },
                ..Default::default()
            };
            if editor.project().subtitle_cues(&options).is_empty() {
                editor.show_message("There are no captions to export in that range.");
            } else {
                let file = format!("{}.{}", editor.project().name, format.file_extension());
                let ext = format.file_extension();
                self.file.ask(ctx, Pending(format, options), move || rfd::FileDialog::new().set_title("Export subtitles")
                    .add_filter(ext.to_uppercase(), &[ext]).set_file_name(file).save_file());
            }
        }
        if !open { self.open = false; }
    }
}

/// The text a track's captions give in a format, for tests and for callers with no dialog.
#[allow(dead_code)]
pub fn text_of(p: &Project, format: SubtitleFormat, options: &SubtitleOptions) -> String { p.subtitle_text(format, options) }
