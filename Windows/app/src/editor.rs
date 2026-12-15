//! The open project and everything the screens need to edit it, like the iPad app's EditorModel: the undo history,
//! the selection, the playhead, playing, importing and saving. The screens read it and call its methods; they never
//! change the project themselves, so every change is one undo step with a plain name.

use crate::media::{self, AudioPlayer, SoundClip};
use crate::store;
use crossbeam_channel::{Receiver, Sender};
use editor_core::{EditError, History, Id, MarkerColor, MediaItem, MediaKind, PlaceMode, Project, Time, TrackKind, Transition};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Asks the window to draw again (from any thread), when something finished in the background.
pub type Waker = Arc<dyn Fn() + Send + Sync>;

/// How long after the last change the project is saved: soon enough that nothing is lost, late enough that a burst
/// of changes is written once.
const SAVE_DELAY: Duration = Duration::from_millis(600);
/// How long a message stays on screen.
pub const MESSAGE_TIME: Duration = Duration::from_secs(6);

pub struct Message {
    pub text: String,
    pub shown_at: Instant,
}

/// What an import thread sends back once all its files are copied and read.
struct ImportResult {
    items: Vec<MediaItem>,
    failures: Vec<String>,
}

pub struct Editor {
    history: History,
    pub folder: PathBuf,
    pub selection: Option<Id>,
    playhead: Time,
    playing: bool,
    audio: AudioPlayer,
    /// The mix the player was given last, so it's only told again when the sound really changed.
    sound_given: Vec<SoundClip>,
    message: Option<Message>,
    /// When the oldest change not yet written happened.
    unsaved_since: Option<Instant>,
    saver: Saver,
    imports_tx: Sender<ImportResult>,
    imports_rx: Receiver<ImportResult>,
    importing: usize,
    /// Media that finished importing during a drag: placed when the drag ends, as a drag takes every change into
    /// its own undo step.
    waiting_media: Vec<Vec<MediaItem>>,
    /// The project as it was when the drag going on began.
    drag_origin: Option<Project>,
    waker: Waker,
}

impl Editor {
    pub fn new(folder: PathBuf, project: Project, audio: AudioPlayer, waker: Waker) -> Editor {
        let (imports_tx, imports_rx) = crossbeam_channel::unbounded();
        let saver = Saver::start(folder.clone(), waker.clone());
        Editor {
            history: History::new(project), folder, selection: None, playhead: Time::ZERO, playing: false, audio,
            sound_given: vec![], message: None, unsaved_since: None, saver, imports_tx, imports_rx, importing: 0,
            waiting_media: vec![], drag_origin: None, waker,
        }
    }

    /// Stops playing, writes what isn't saved yet and gives the sound player back for the next project.
    pub fn close(mut self) -> AudioPlayer {
        self.audio.stop();
        self.history.cancel_drag();
        if self.unsaved_since.is_some() { self.saver.save(&self.history.project().encode()); }
        self.saver.finish();
        self.audio
    }

    // MARK: Reading

    pub fn project(&self) -> &Project { self.history.project() }
    pub fn playhead(&self) -> Time { self.playhead }
    pub fn is_playing(&self) -> bool { self.playing }
    pub fn is_dragging(&self) -> bool { self.history.is_dragging() }
    pub fn importing(&self) -> usize { self.importing }
    pub fn undo_name(&self) -> Option<&str> { self.history.undo_name() }
    pub fn redo_name(&self) -> Option<&str> { self.history.redo_name() }
    pub fn can_undo(&self) -> bool { self.history.can_undo() }
    pub fn can_redo(&self) -> bool { self.history.can_redo() }
    pub fn levels(&self) -> (f32, f32) { if self.playing { self.audio.levels() } else { (0.0, 0.0) } }
    pub fn selected_clip(&self) -> Option<&editor_core::Clip> { self.selection.and_then(|id| self.project().clip(id)) }
    pub fn media_path(&self, item: &MediaItem) -> PathBuf { store::media_folder(&self.folder).join(&item.file_name) }

    pub fn message(&self) -> Option<&Message> {
        self.message.as_ref().filter(|m| m.shown_at.elapsed() < MESSAGE_TIME)
    }
    pub fn show_message(&mut self, text: impl Into<String>) {
        self.message = Some(Message { text: text.into(), shown_at: Instant::now() });
    }

    // MARK: Edits

    /// One edit as one undo step, named for the Undo button. False, with the reason shown, if it isn't possible.
    pub fn edit<T>(&mut self, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>) -> bool {
        match self.history.perform(name, change) {
            Ok(_) => { self.changed(); true }
            Err(e) => { self.show_message(e.to_string()); false }
        }
    }

    /// From here to `end_drag` every change is one undo step, and nothing is saved meanwhile.
    pub fn begin_drag(&mut self) {
        if self.history.is_dragging() { return; }
        self.history.begin_drag();
        self.drag_origin = Some(self.history.project().clone());
    }

    /// A change while dragging, always made from where things were when the drag began, so a clip dragged across
    /// others comes back to its place when dragged back, and nothing piles up. If it isn't possible nothing
    /// changes: the drag stays where it last could be.
    pub fn drag_update<T>(&mut self, change: impl FnOnce(&mut Project) -> Result<T, EditError>) -> Result<T, EditError> {
        self.begin_drag();
        let mut next = self.drag_origin.clone().unwrap_or_else(|| self.history.project().clone());
        let result = change(&mut next)?;
        if &next != self.history.project() {
            self.history.perform("", |p| { *p = next; Ok::<_, EditError>(()) })?;
            self.changed();
        }
        Ok(result)
    }

    pub fn end_drag(&mut self, name: &str) {
        if !self.history.is_dragging() { return; }
        self.drag_origin = None;
        self.history.end_drag(name);
        self.changed();
        for items in std::mem::take(&mut self.waiting_media) { self.add_media(items); }
    }

    pub fn cancel_drag(&mut self) {
        if !self.history.is_dragging() { return; }
        self.drag_origin = None;
        self.history.cancel_drag();
        self.changed();
    }

    pub fn undo(&mut self) {
        self.drag_origin = None;
        if self.history.undo() { self.changed(); }
    }
    pub fn redo(&mut self) {
        self.drag_origin = None;
        if self.history.redo() { self.changed(); }
    }

    /// The selected clip if the playhead is in it, else every clip under the playhead.
    pub fn split_at_playhead(&mut self) {
        let cut = self.project().settings.frame_rate.snap(self.playhead);
        match self.selected_clip() {
            Some(clip) if cut > clip.start && cut < clip.end() => {
                let id = clip.id;
                self.edit("Split", |p| p.split(id, cut));
            }
            _ => { self.edit("Split", |p| { p.split_all(cut); Ok(()) }); }
        }
    }

    pub fn delete_selection(&mut self, ripple: bool) {
        let Some(id) = self.selection else { return };
        self.edit(if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove(id, ripple));
    }

    pub fn duplicate_selection(&mut self) {
        let Some(id) = self.selection else { return };
        let mut new_id = None;
        if self.edit("Duplicate", |p| p.duplicate(id).map(|c| new_id = Some(c.id))) { self.selection = new_id; }
    }

    /// Detaches a video's own sound, or unlinks a clip from its linked clips.
    pub fn detach_or_unlink_selection(&mut self) {
        let Some(clip) = self.selected_clip() else { return };
        let id = clip.id;
        if clip.link_id.is_some() {
            self.edit("Unlink", |p| p.unlink(id));
        } else {
            self.edit("Detach audio", |p| p.detach_audio(id));
        }
    }

    pub fn set_speed(&mut self, speed: f64) {
        let Some(id) = self.selection else { return };
        if !speed.is_finite() || speed <= 0.0 { return; }
        self.edit("Change speed", |p| p.set_speed(id, speed));
    }

    /// Volume, opacity, fades, muted… of the selected clip, as one undo step.
    pub fn adjust_selection(&mut self, name: &str, change: impl FnOnce(&mut editor_core::Clip)) {
        let Some(id) = self.selection else { return };
        self.edit(name, |p| p.adjust(id, change));
    }

    pub fn set_transition(&mut self, clip: Id, transition: Option<Transition>) {
        self.edit("Transition", |p| p.set_transition(clip, transition));
    }

    pub fn add_track(&mut self, kind: TrackKind) {
        let name = if kind == TrackKind::Video { "Add video track" } else { "Add audio track" };
        self.edit(name, |p| { p.add_track(kind); Ok(()) });
    }

    pub fn remove_track(&mut self, id: Id) { self.edit("Delete track", |p| p.remove_track(id)); }
    pub fn move_track(&mut self, id: Id, offset: i64) { self.edit("Move track", |p| p.move_track(id, offset)); }

    /// Hide, mute or lock a track.
    pub fn change_track(&mut self, id: Id, change: impl FnOnce(&mut editor_core::Track)) {
        self.edit("Track", |p| {
            let track = p.tracks.iter_mut().find(|t| t.id == id).ok_or(EditError::NoSuchTrack)?;
            change(track);
            Ok(())
        });
    }

    pub fn rename_project(&mut self, name: &str) {
        let name = name.trim();
        if name.is_empty() || name == self.project().name { return; }
        let name = name.to_string();
        self.edit("Rename project", |p| { p.name = name; Ok(()) });
    }

    pub fn add_marker(&mut self) {
        let t = self.playhead;
        let count = self.project().markers.len();
        self.edit("Add marker", |p| { p.add_marker(t, &format!("Marker {}", count + 1), MarkerColor::Red); Ok(()) });
    }

    pub fn update_marker(&mut self, name: &str, id: Id, change: impl FnOnce(&mut editor_core::Marker)) {
        self.edit(name, |p| { p.update_marker(id, change); Ok(()) });
    }

    pub fn remove_marker(&mut self, id: Id) { self.edit("Delete marker", |p| { p.remove_marker(id); Ok(()) }); }

    /// A media item of the project onto the timeline: on `track` at `time` if given and it fits there, else on the
    /// first free track of its kind at the playhead.
    pub fn place_media(&mut self, media: Id, track: Option<Id>, time: Option<Time>) {
        let Some(item) = self.project().media_item(media).cloned() else { return };
        let fits = |p: &Project, t: Id| p.track(t).is_some_and(|tr| Project::fits(&item, tr.kind) && !tr.locked);
        let track = match track.filter(|&t| fits(self.project(), t)) {
            Some(t) => t,
            None => match self.project().track_for(item.kind) {
                Some(t) => t,
                None => { self.show_message(locked_message(item.kind)); return; }
            },
        };
        let start = time.unwrap_or(self.playhead).max(Time::ZERO);
        let mut placed = None;
        let ok = self.edit("Add clip", |p| {
            p.match_first_video(&item);
            p.insert(media, track, start, PlaceMode::NearestFree, true).map(|c| placed = Some(c.id))
        });
        if ok { self.selection = placed; }
    }

    // MARK: Importing

    /// Copies the files into the project's media folder and reads them, in the background; then they go into the
    /// project and onto the timeline at the playhead as one "Add media" step.
    pub fn import(&mut self, files: Vec<PathBuf>) {
        let files: Vec<PathBuf> = files.into_iter().filter(|f| f.is_file()).collect();
        if files.is_empty() { return; }
        self.importing += files.len();
        let media = store::media_folder(&self.folder);
        let tx = self.imports_tx.clone();
        let waker = self.waker.clone();
        std::thread::spawn(move || {
            let mut result = ImportResult { items: vec![], failures: vec![] };
            for file in files {
                match import_one(&file, &media) {
                    Ok(item) => result.items.push(item),
                    Err(e) => result.failures.push(e),
                }
            }
            let _ = tx.send(result);
            waker();
        });
    }

    fn add_media(&mut self, items: Vec<MediaItem>) {
        if items.is_empty() { return; }
        if self.history.is_dragging() { self.waiting_media.push(items); return; }
        let playhead = self.playhead;
        let mut left_out = vec![];
        self.edit("Add media", |p| {
            p.media.extend(items.iter().cloned());
            left_out = p.place_all(&items, playhead);
            Ok(())
        });
        if let Some(kind) = left_out.first().and_then(|id| self.project().media_item(*id)).map(|i| i.kind) {
            self.show_message(locked_message(kind));
        }
    }

    // MARK: Playing

    pub fn play(&mut self) {
        let end = self.project().duration();
        if end <= Time::ZERO { return; }
        if self.playhead >= end - self.project().frame() { self.playhead = Time::ZERO; }
        self.sound_given = sound_clips(self.project(), &store::media_folder(&self.folder));
        self.audio.play(self.sound_given.clone(), self.playhead);
        self.playing = true;
    }

    pub fn pause(&mut self) {
        if !self.playing { return; }
        self.audio.stop();
        self.playing = false;
        // Stops on a whole frame, so stepping and splitting work from a frame the picture shows.
        self.playhead = self.project().settings.frame_rate.floor(self.playhead);
    }

    pub fn toggle_play(&mut self) { if self.playing { self.pause() } else { self.play() } }

    /// Moves the playhead; while playing, the sound goes on from there.
    pub fn seek(&mut self, t: Time) {
        let end = self.project().duration();
        self.playhead = t.clamped(Time::ZERO, end.max(Time::ZERO));
        if self.playing {
            self.audio.play(self.sound_given.clone(), self.playhead);
        }
    }

    pub fn step_frames(&mut self, frames: i64) {
        self.pause();
        let rate = self.project().settings.frame_rate;
        let t = rate.floor(self.playhead) + Time(rate.frame().0 * frames);
        self.seek(t);
    }

    pub fn go_to_marker(&mut self, forward: bool) {
        let marker = if forward { self.project().marker_after(self.playhead) } else { self.project().marker_before(self.playhead) };
        if let Some(t) = marker.map(|m| m.time) { self.seek(t); }
    }

    // MARK: Every frame

    /// Picks up finished imports and saves, follows the sound while playing and saves when due. Gives how soon it
    /// wants to be called again when nothing else happens (None: not until the next input).
    pub fn tick(&mut self) -> Option<Duration> {
        while let Ok(result) = self.imports_rx.try_recv() {
            self.importing = self.importing.saturating_sub(result.items.len() + result.failures.len());
            if let Some(first) = result.failures.first() {
                let more = result.failures.len() - 1;
                let text = if more == 0 { first.clone() } else { format!("{first} (and {more} more)") };
                self.show_message(text);
            }
            self.add_media(result.items);
        }
        if let Some(e) = self.saver.take_error() { self.show_message(e); }

        let mut wake: Option<Duration> = None;
        if self.playing {
            match self.audio.position() {
                Some(t) => self.playhead = t.max(Time::ZERO),
                None => self.playing = false,
            }
            let end = self.project().duration();
            if self.playhead >= end {
                self.pause();
                self.playhead = end;
            }
        }
        if let Some(since) = self.unsaved_since {
            if !self.history.is_dragging() {
                let due = since + SAVE_DELAY;
                let now = Instant::now();
                if now >= due {
                    self.saver.save(&self.history.project().encode());
                    self.unsaved_since = None;
                } else {
                    wake = Some(due - now);
                }
            }
        }
        if let Some(m) = &self.message {
            let left = MESSAGE_TIME.saturating_sub(m.shown_at.elapsed());
            if left > Duration::ZERO { wake = Some(wake.map_or(left, |w| w.min(left))); }
        }
        wake
    }

    /// After every change: the selection, the sound and the saving follow the project.
    fn changed(&mut self) {
        if let Some(id) = self.selection { if self.project().clip(id).is_none() { self.selection = None; } }
        if self.unsaved_since.is_none() { self.unsaved_since = Some(Instant::now()); }
        if self.playing {
            let mix = sound_clips(self.project(), &store::media_folder(&self.folder));
            if mix != self.sound_given {
                self.sound_given = mix.clone();
                self.audio.update(mix);
            }
        }
    }
}

fn locked_message(kind: MediaKind) -> String {
    let which = if kind == MediaKind::Audio { "audio" } else { "video" };
    format!("Every {which} track is locked: unlock one to put this on the timeline.")
}

/// Copies one file into the media folder under a name no other file there has, and reads what it is.
fn import_one(file: &Path, media: &Path) -> Result<MediaItem, String> {
    let shown = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "the file".into());
    let probe = media::probe(file).map_err(|e| format!("Couldn't open {shown}: {e}"))?;
    std::fs::create_dir_all(media).map_err(|e| store::friendly(&format!("Couldn't add {shown}"), &e))?;
    let file_name = store::unique_name(media, &shown);
    let target = media.join(&file_name);
    std::fs::copy(file, &target).map_err(|e| {
        let _ = std::fs::remove_file(&target);
        store::friendly(&format!("Couldn't copy {shown}"), &e)
    })?;
    let name = file.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or(shown);
    Ok(MediaItem {
        id: Id::new(), name, kind: probe.kind, file_name, duration: probe.duration, width: probe.width,
        height: probe.height, frame_rate: probe.frame_rate, has_audio: probe.has_audio, extra: Default::default() })
}

/// What the sound player plays: every clip on an audio track and every video clip that plays its own sound,
/// leaving out muted clips and muted tracks, in timeline order.
pub fn sound_clips(project: &Project, media_folder: &Path) -> Vec<SoundClip> {
    let mut out = vec![];
    for track in project.tracks.iter().filter(|t| !t.muted) {
        for clip in track.clips.iter().filter(|c| !c.muted && c.volume > 0.0) {
            let own = match track.kind {
                TrackKind::Audio => project.has_sound(clip),
                TrackKind::Video => project.plays_own_sound(clip),
            };
            if !own { continue; }
            let Some(item) = project.media_item(clip.media_id) else { continue };
            out.push(SoundClip {
                path: media_folder.join(&item.file_name), start: clip.start, duration: clip.duration,
                source_start: clip.source_start, speed: clip.speed, volume: clip.volume, fade_in: clip.fade_in,
                fade_out: clip.fade_out,
            });
        }
    }
    out.sort_by_key(|c| c.start);
    out
}

// MARK: Saving in the background

/// Writes the project file on a thread of its own, so a slow disk never stalls the screen. Saves are written in
/// order; one waiting behind a newer one is skipped.
struct Saver {
    tx: Option<Sender<String>>,
    errors: Receiver<String>,
    thread: Option<JoinHandle<()>>,
}

impl Saver {
    fn start(folder: PathBuf, waker: Waker) -> Saver {
        let (tx, rx) = crossbeam_channel::unbounded::<String>();
        let (err_tx, errors) = crossbeam_channel::unbounded();
        let thread = std::thread::spawn(move || {
            while let Ok(mut text) = rx.recv() {
                while let Ok(newer) = rx.try_recv() { text = newer; }
                if let Err(e) = store::save_text(&folder, &text) {
                    let _ = err_tx.send(e);
                    waker();
                }
            }
        });
        Saver { tx: Some(tx), errors, thread: Some(thread) }
    }

    fn save(&self, text: &str) { if let Some(tx) = &self.tx { let _ = tx.send(text.to_string()); } }

    fn take_error(&self) -> Option<String> { self.errors.try_recv().ok() }

    /// Waits for every save asked for to be written.
    fn finish(&mut self) {
        self.tx = None;
        if let Some(t) = self.thread.take() { let _ = t.join(); }
    }
}

impl Drop for Saver {
    fn drop(&mut self) { self.finish(); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Clip, FrameRate};

    fn item(kind: MediaKind, secs: i64, has_audio: bool) -> MediaItem {
        MediaItem {
            id: Id::new(), name: "x".into(), kind, file_name: format!("{:?}.file", kind), duration: Time(secs * Time::PER_SECOND),
            width: 1920, height: 1080, frame_rate: Some(FrameRate::FPS30), has_audio, extra: Default::default() }
    }

    fn temp_editor(project: Project) -> Editor {
        let folder = std::env::temp_dir().join(format!("destinova-editor-test-{}", Id::new()));
        Editor::new(folder, project, AudioPlayer::new(), Arc::new(|| {}))
    }

    #[test]
    fn sound_list_follows_links_and_mutes() {
        let mut p = Project::new("t");
        let video = item(MediaKind::Video, 4, true);
        let silent = item(MediaKind::Video, 4, false);
        let music = item(MediaKind::Audio, 4, false);
        p.media.extend([video.clone(), silent.clone(), music.clone()]);
        p.place_all(&[video.clone(), silent.clone(), music.clone()], Time::ZERO);
        let folder = Path::new("M");
        let list = sound_clips(&p, folder);
        // The video's sound is its linked clip on an audio track; the silent video has none; the music plays.
        assert_eq!(list.len(), 2);
        assert!(list.iter().all(|c| c.path.starts_with("M")));

        // Unlinked, the video's picture clip is muted and its sound clip plays alone.
        let v1 = p.tracks[0].clips[0].id;
        p.unlink(v1).unwrap();
        assert_eq!(sound_clips(&p, folder).len(), 2);

        // A muted audio track leaves out what is on it.
        for t in p.tracks.iter_mut().filter(|t| t.kind == TrackKind::Audio) { t.muted = true; }
        assert!(sound_clips(&p, folder).is_empty());
    }

    #[test]
    fn video_without_linked_sound_plays_its_own() {
        let mut p = Project::new("t");
        let video = item(MediaKind::Video, 4, true);
        p.media.push(video.clone());
        let v = p.tracks[0].id;
        p.insert(video.id, v, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        let list = sound_clips(&p, Path::new("M"));
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].duration, Time(4 * Time::PER_SECOND));
        p.tracks[0].clips[0].muted = true;
        assert!(sound_clips(&p, Path::new("M")).is_empty());
    }

    #[test]
    fn drag_is_one_step_and_restarts_from_its_beginning() {
        let mut p = Project::new("t");
        let a = item(MediaKind::Video, 4, false);
        p.media.push(a.clone());
        let v = p.tracks[0].id;
        let clip = p.insert(a.id, v, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let mut e = temp_editor(p);
        e.begin_drag();
        for s in 1..5 {
            e.drag_update(|p| p.move_clip(clip, v, Time(s * Time::PER_SECOND), PlaceMode::NearestFree)).unwrap();
        }
        // Back to 2 s: made from the start of the drag, not from 4 s.
        e.drag_update(|p| p.move_clip(clip, v, Time(2 * Time::PER_SECOND), PlaceMode::NearestFree)).unwrap();
        e.end_drag("Move");
        assert_eq!(e.project().clip(clip).unwrap().start, Time(2 * Time::PER_SECOND));
        assert_eq!(e.undo_name(), Some("Move"));
        e.undo();
        assert_eq!(e.project().clip(clip).unwrap().start, Time::ZERO);
        assert!(!e.can_undo());
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn split_prefers_the_selected_clip() {
        let mut p = Project::new("t");
        let a = item(MediaKind::Video, 4, true);
        p.media.push(a.clone());
        p.place_all(&[a], Time::ZERO);
        let mut e = temp_editor(p);
        e.seek(Time(2 * Time::PER_SECOND));
        e.split_at_playhead();
        // Linked picture and sound are both cut: two clips on each track.
        assert!(e.project().tracks.iter().all(|t| t.clips.len() == 2));
        assert_eq!(e.undo_name(), Some("Split"));
        e.selection = Some(e.project().tracks[0].clips[0].id);
        e.delete_selection(true);
        assert!(e.selection.is_none());
        assert_eq!(e.project().tracks[0].clips[0].start, Time::ZERO);
        assert_eq!(e.undo_name(), Some("Ripple delete"));
        assert!(e.project().problems().is_empty());
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn failed_edit_shows_why_and_changes_nothing() {
        let mut p = Project::new("t");
        let a = item(MediaKind::Video, 4, false);
        p.media.push(a.clone());
        p.place_all(&[a], Time::ZERO);
        p.tracks[0].locked = true;
        let before = p.clone();
        let mut e = temp_editor(p);
        e.selection = Some(e.project().tracks[0].clips[0].id);
        e.delete_selection(false);
        assert_eq!(e.project(), &before);
        assert!(e.message().is_some());
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn saves_after_a_change_and_on_close() {
        let p = Project::new("Saved");
        let mut e = temp_editor(p);
        let folder = e.folder.clone();
        e.rename_project("Renamed");
        let _ = e.close();
        assert_eq!(store::open(&folder).unwrap().name, "Renamed");
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn unreadable_import_says_so_and_adds_nothing() {
        // Off Windows the media engine reads nothing, which is the same as a file it can't read.
        let mut e = temp_editor(Project::new("t"));
        let file = std::env::temp_dir().join(format!("destinova-not-media-{}.txt", Id::new()));
        std::fs::write(&file, b"not a video").unwrap();
        e.import(vec![file.clone(), PathBuf::from("/no/such/file.mp4")]);
        assert_eq!(e.importing(), 1);
        let deadline = Instant::now() + Duration::from_secs(5);
        while e.importing() > 0 && Instant::now() < deadline {
            e.tick();
            std::thread::sleep(Duration::from_millis(10));
        }
        if !cfg!(windows) {
            assert!(e.message().is_some_and(|m| m.text.starts_with("Couldn't open")));
            assert!(e.project().media.is_empty());
            assert!(!e.can_undo());
        }
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn steps_whole_frames() {
        let mut p = Project::new("t");
        let a = item(MediaKind::Video, 4, false);
        p.media.push(a.clone());
        p.place_all(&[a], Time::ZERO);
        let mut e = temp_editor(p);
        e.step_frames(3);
        assert_eq!(e.playhead(), Time(3 * FrameRate::FPS30.frame().0));
        e.step_frames(-10);
        assert_eq!(e.playhead(), Time::ZERO);
        let _ = Clip::new(Id::new(), Time::ZERO, Time::ZERO);
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
