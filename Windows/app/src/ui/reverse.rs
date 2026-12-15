//! Reverse clip, as on the iPad (ReverseProxy.swift, EditorModel+Speed.swift): a clip plays backwards from reversed
//! copies of its file (picture and sound), made once in the background with progress and Cancel; then the clip (and
//! its linked clips) is turned round as one undo step. Turning it forwards again needs no copies.

// The editor screen shows these panels once they are hooked in; until then most of this is used only by tests.
#![allow(dead_code)]

use super::analysis_jobs::{hint, Finished, JobSlot};
use super::{icons, theme, widgets};
use crate::analysis::reverse::{self, ReversedCopies};
use crate::editor::Editor;
use editor_core::{Id, MediaItem, MediaKind};
use egui::RichText;

#[derive(Default)]
pub struct ReversePanel {
    job: JobSlot<ReversedCopies>,
    job_clip: Option<Id>,
    problem: Option<(Id, String)>,
}

/// Whether a media item's reversed copies are already made (those it needs: picture for a video, sound when it has
/// sound).
pub fn copies_ready(item: &MediaItem, media_folder: &std::path::Path) -> bool {
    let (video, audio) = reverse::reversed_paths(&item.file_name, media_folder);
    let wants_video = item.kind == MediaKind::Video;
    let wants_audio = item.has_audio || item.kind == MediaKind::Audio;
    (wants_video || wants_audio) && (!wants_video || video.is_file()) && (!wants_audio || audio.is_file())
}

/// Whether a media item can play backwards (videos and sound; not pictures or titles).
pub fn can_reverse(item: &MediaItem) -> bool { matches!(item.kind, MediaKind::Video | MediaKind::Audio) }

impl ReversePanel {
    pub fn is_busy(&self) -> bool { self.job.is_running() }

    /// Turns the selected clip round: backwards (making the reversed copies first when needed) or forwards again.
    /// For a menu item as well as the card's button.
    pub fn toggle_selected(&mut self, editor: &mut Editor) {
        let Some(clip) = editor.selected_clip().cloned() else { return };
        let Some(item) = editor.project().media_item(clip.media_id).cloned() else { return };
        if !can_reverse(&item) { editor.show_message("Only video and sound clips can play backwards."); return; }
        if clip.reversed {
            editor.edit("Play forwards", |p| p.set_reversed(clip.id, false).map(|_| ()));
            return;
        }
        if copies_ready(&item, &editor.media_folder()) {
            editor.edit("Reverse clip", |p| p.set_reversed(clip.id, true).map(|_| ()));
            return;
        }
        if self.job.is_running() { return; }
        self.problem = None;
        self.job_clip = Some(clip.id);
        self.job.start("Making the reversed copy…", reverse::reverse_job(&item, editor.media_path(&item), &editor.media_folder()));
    }

    /// Turns the clip round once its copies are made (also while the card is hidden).
    pub fn poll(&mut self, editor: &mut Editor) {
        if editor.is_dragging() { return; }
        let Some(end) = self.job.poll() else { return };
        let Some(clip) = self.job_clip.take() else { return };
        match end {
            Finished::Done(_) => { editor.edit("Reverse clip", |p| p.set_reversed(clip, true).map(|_| ())); }
            Finished::Cancelled => {}
            Finished::Failed(why) => self.problem = Some((clip, why)),
        }
    }
}

/// The Reverse card, for the selected clip.
pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, state: &mut ReversePanel) {
    state.poll(editor);
    widgets::section(ui, "Reverse");
    let Some(clip) = editor.selected_clip().cloned() else { hint(ui, "Select a clip to play it backwards."); return };
    let Some(item) = editor.project().media_item(clip.media_id).cloned() else { return };
    if !can_reverse(&item) { hint(ui, "Only video and sound clips can play backwards."); return; }
    let making = state.job.is_running() && state.job_clip == Some(clip.id);
    if making {
        state.job.progress_ui(ui);
    } else {
        let (text, tip) = if clip.reversed { ("Play forwards", "Play the clip forwards again") } else { ("Reverse clip", "Play the clip backwards") };
        let r = widgets::flat_tool(ui, icons::SWAP, text, tip, !state.job.is_running(), true, None);
        if r.clicked() { state.toggle_selected(editor); }
        if !clip.reversed && !copies_ready(&item, &editor.media_folder()) {
            hint(ui, "The first time, a reversed copy of the file is made; long clips take a while.");
        }
    }
    if let Some((for_clip, problem)) = &state.problem {
        if *for_clip == clip.id { ui.label(RichText::new(format!("{} {problem}", icons::ALERT)).size(theme::SMALL_SIZE).color(theme::AMBER)); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::Time;

    fn item(kind: MediaKind, has_audio: bool) -> MediaItem {
        MediaItem { id: Id::new(), name: "Clip".into(), kind, file_name: "clip.mov".into(), duration: Time::seconds(2.0),
            width: 1920, height: 1080, frame_rate: None, has_audio, extra: Default::default() }
    }

    #[test]
    fn copies_count_as_ready_only_when_every_needed_one_is_there() {
        let project = std::env::temp_dir().join(format!("destinova-reverse-ui-{}", Id::new()));
        let folder = project.join("Media");
        std::fs::create_dir_all(&folder).unwrap();
        let video = item(MediaKind::Video, true);
        assert!(!copies_ready(&video, &folder));
        let (v, a) = reverse::reversed_paths(&video.file_name, &folder);
        std::fs::create_dir_all(v.parent().unwrap()).unwrap();
        std::fs::write(&v, b"v").unwrap();
        assert!(!copies_ready(&video, &folder), "the sound is still missing");
        assert!(copies_ready(&item(MediaKind::Video, false), &folder));
        std::fs::create_dir_all(a.parent().unwrap()).unwrap();
        std::fs::write(&a, b"a").unwrap();
        assert!(copies_ready(&video, &folder));
        assert!(!copies_ready(&item(MediaKind::Image, false), &folder));
        assert!(!can_reverse(&item(MediaKind::Title, false)) && can_reverse(&item(MediaKind::Audio, true)));
        let _ = std::fs::remove_dir_all(project);
    }
}
