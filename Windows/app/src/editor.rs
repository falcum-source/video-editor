//! The open project and everything the screens need to edit it, like the iPad app's EditorModel: the undo history,
//! the selection, the playhead, playing, importing and saving. The screens read it and call its methods; they never
//! change the project themselves, so every change is one undo step with a plain name.

use crate::media::{self, AudioPlayer};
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
    /// Where to put them: a track and a time (None: where `add_media` puts media, at the playhead).
    place: Option<(Option<Id>, Time)>,
}

pub struct Editor {
    history: History,
    pub folder: PathBuf,
    pub selection: Option<Id>,
    /// The other selected clips (multi-select, `ui/multi_select.rs`); they only count while `extra_for` is still the
    /// primary clip, so code that picks one clip with `selection = Some(..)` drops them without knowing about them.
    pub extra_selection: Vec<Id>,
    extra_for: Option<Id>,
    playhead: Time,
    playing: bool,
    audio: AudioPlayer,
    /// The mix the player was given last, so it's only told again when the sound really changed.
    sound_given: media::SoundMix,
    /// "Play around": where to stop, and where the playhead goes back to.
    play_around: Option<(Time, Time)>,
    message: Option<Message>,
    /// When the oldest change not yet written happened.
    unsaved_since: Option<Instant>,
    saver: Saver,
    imports_tx: Sender<ImportResult>,
    imports_rx: Receiver<ImportResult>,
    importing: usize,
    /// Media that finished importing during a drag: placed when the drag ends, as a drag takes every change into
    /// its own undo step.
    waiting_media: Vec<(Vec<MediaItem>, Option<(Option<Id>, Time)>)>,
    /// The project as it was when the drag going on began.
    drag_origin: Option<Project>,
    waker: Waker,
    /// The nested sequences opened for editing (compound clips), outermost first; empty on the main timeline, and
    /// where the playhead was on each timeline left. As the iPad's `timelinePath`.
    sequence_path: Vec<Id>,
    sequence_times: Vec<Time>,
    /// Inside a nested sequence, the timeline being edited: a view of the project whose `tracks` are that
    /// sequence's (`Project::focused`), made again after every change.
    view: Option<Project>,
    /// When the next backup copy is due (crate::autosave, Preferences → General).
    backups: crate::autosave::BackupClock,
    /// The sound of scrubbing and shuttling (media::scrub_sound) for the project as it is; made when first needed
    /// after a change. `scrub_on`: the sound player is playing it.
    scrub_feed: Option<media::scrub_sound::FeedHandle>,
    scrub_on: bool,
    /// Counts the changes (`changed`): panels that work something out from the project keep it until this moves.
    changes: u64,
}

impl Editor {
    pub fn new(folder: PathBuf, project: Project, audio: AudioPlayer, waker: Waker) -> Editor {
        // Remove background's saved cutouts are read from this project's folder.
        crate::analysis::subject_masks::Mattes::open_project(&folder, &store::media_folder(&folder));
        let (imports_tx, imports_rx) = crossbeam_channel::unbounded();
        let saver = Saver::start(folder.clone(), waker.clone());
        // Found at the next start if the app doesn't get to `close`: then the start page offers this project back.
        crate::autosave::mark_open(&folder);
        Editor {
            history: History::new(project), folder, selection: None, extra_selection: vec![], extra_for: None, playhead: Time::ZERO, playing: false, audio,
            sound_given: Default::default(), play_around: None, message: None, unsaved_since: None, saver, imports_tx, imports_rx, importing: 0,
            waiting_media: vec![], drag_origin: None, waker, sequence_path: vec![], sequence_times: vec![], view: None,
            backups: Default::default(), scrub_feed: None, scrub_on: false, changes: 0,
        }
    }

    /// Stops playing, writes what isn't saved yet and gives the sound player back for the next project.
    pub fn close(mut self) -> AudioPlayer {
        self.audio.stop();
        self.history.cancel_drag();
        if self.unsaved_since.is_some() { self.saver.save(&self.history.project().encode()); }
        self.saver.finish();
        crate::autosave::mark_closed();
        self.audio
    }

    // MARK: Reading

    /// The timeline being edited: the whole project, or inside a nested sequence a view of it whose `tracks` are
    /// that sequence's. Every edit goes through it (`edit`).
    pub fn project(&self) -> &Project { self.view.as_ref().unwrap_or_else(|| self.history.project()) }

    /// Different whenever `project()` may have changed: the project, its change count and the sequence open. What a
    /// panel works out from the project can be kept while this stays the same.
    pub fn revision(&self) -> (Id, u64, Option<Id>) { (self.history.project().id, self.history.revision(), self.open_sequence()) }
    /// The whole project, as it is saved and exported.
    pub fn root_project(&self) -> &Project { self.history.project() }
    pub fn playhead(&self) -> Time { self.playhead }
    pub fn is_playing(&self) -> bool { self.playing }

    /// A key that changes whenever the project shown does (an edit, undo, a nested sequence opened or closed):
    /// what a panel works out from the project can be kept until it changes.
    pub fn project_key(&self) -> (u64, usize) { (self.changes, self.project() as *const Project as usize) }
    pub fn is_dragging(&self) -> bool { self.history.is_dragging() }
    pub fn importing(&self) -> usize { self.importing }
    pub fn undo_name(&self) -> Option<&str> { self.history.undo_name() }
    pub fn redo_name(&self) -> Option<&str> { self.history.redo_name() }
    pub fn can_undo(&self) -> bool { self.history.can_undo() }
    /// The History panel's list: the steps done (oldest first) and those redo would put back (next first).
    pub fn undo_names(&self) -> Vec<&str> { self.history.undo_names() }
    pub fn redo_names(&self) -> Vec<&str> { self.history.redo_names() }
    /// Whether every change is written to the project file (it is written moments after each change).
    pub fn is_saved(&self) -> bool { self.unsaved_since.is_none() }
    pub fn can_redo(&self) -> bool { self.history.can_redo() }
    /// The sound meters (dBFS per channel, loudness, each track): silent while stopped.
    pub fn meters(&self) -> media::AudioLevels { if self.playing { self.audio.meters() } else { media::AudioLevels::silent() } }
    /// Where the project's media files are kept (a voice-over is recorded straight into it).
    pub fn media_folder(&self) -> PathBuf { store::media_folder(&self.folder) }
    /// Every selected clip that is still there: the primary one first.
    pub fn selected_ids(&self) -> Vec<Id> {
        let Some(primary) = self.selection else { return vec![] };
        let mut ids = vec![primary];
        if self.extra_for == Some(primary) {
            ids.extend(self.extra_selection.iter().copied().filter(|&id| id != primary && self.project().clip(id).is_some()));
        }
        ids
    }
    /// Selects `primary` and `extra` together.
    pub fn set_selection(&mut self, primary: Option<Id>, extra: Vec<Id>) {
        self.selection = primary;
        self.extra_for = primary;
        self.extra_selection = if primary.is_some() { extra } else { vec![] };
    }
    pub fn selected_clip(&self) -> Option<&editor_core::Clip> { self.selection.and_then(|id| self.project().clip(id)) }
    pub fn media_path(&self, item: &MediaItem) -> PathBuf { store::media_folder(&self.folder).join(&item.file_name) }

    pub fn message(&self) -> Option<&Message> {
        self.message.as_ref().filter(|m| m.shown_at.elapsed() < MESSAGE_TIME)
    }
    pub fn show_message(&mut self, text: impl Into<String>) {
        let text = text.into();
        crate::applog::line(&format!("Said: {text}"));
        self.message = Some(Message { text, shown_at: Instant::now() });
    }

    /// File → Save: writes what isn't saved yet now rather than after the usual short wait (not during a drag,
    /// whose changes are written when it ends). Gives false when there was nothing to write.
    pub fn save_now(&mut self) -> bool {
        if self.unsaved_since.is_none() || self.history.is_dragging() { return false; }
        self.saver.save(&self.history.project().encode());
        self.unsaved_since = None;
        true
    }

    // MARK: Edits

    /// One edit as one undo step, named for the Undo button. False, with the reason shown, if it isn't possible.
    pub fn edit<T>(&mut self, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>) -> bool {
        let open = self.open_sequence();
        match perform(&mut self.history, open, name, change) {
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
        let result = match self.open_sequence() {
            None => change(&mut next)?,
            Some(open) => {
                let mut inside = next.focused(open).ok_or(EditError::NoSuchSequence)?;
                let result = change(&mut inside)?;
                next.absorb(inside);
                result
            }
        };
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
        for (items, place) in std::mem::take(&mut self.waiting_media) { self.add_media(items, place); }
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

    /// Deletes the selected clip with the clips linked and grouped with it.
    pub fn delete_selection(&mut self, ripple: bool) {
        let Some(id) = self.selection else { return };
        self.edit(if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove_clips(&[id], ripple));
    }

    /// Makes the selected clips one group: they move, trim at the outer edges, copy and delete together.
    pub fn group_selection(&mut self) {
        let ids = self.selected_ids();
        self.edit("Group", |p| p.group(&ids));
    }

    /// Takes apart the groups the selected clips are in.
    pub fn ungroup_selection(&mut self) {
        let ids = self.selected_ids();
        self.edit("Ungroup", |p| p.ungroup(&ids));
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

    /// Changes every selected clip in one edit (one undo step).
    pub fn adjust_selected(&mut self, name: &str, change: impl Fn(&mut editor_core::Clip)) {
        let ids = self.selected_ids();
        if ids.is_empty() { return; }
        self.edit(name, |p| { for &id in &ids { p.adjust(id, &change)?; } Ok(()) });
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

    /// A title at the playhead, as the iPad's "Add title": placed, then selected.
    pub fn add_title(&mut self) {
        let at = self.playhead;
        let mut made = None;
        let placed = |p: &mut Project| looks::add_title(p, at).inspect(|&id| { fit_stills(p, &[id]); made = Some(id); });
        if self.edit("Add title", placed) {
            self.selection = made;
        } else {
            self.show_message("Couldn't add a title here.");
        }
    }

    /// A finished voice-over onto the timeline where recording began, as the iPad's: a new sound item named
    /// "Voice-over N", on the first unlocked audio track that is free there (a new one when none is), one undo
    /// step. If it can't be placed its file is deleted. Gives whether it was placed.
    pub fn place_voice_over(&mut self, recording: &media::recording::Recording, start: Time, armed: Option<Id>) -> bool {
        let open = self.open_sequence();
        let placed = perform(&mut self.history, open, "Record voice-over", |p| place_voice_over(p, recording, start, armed));
        match placed {
            Ok(_) => { self.changed(); true }
            Err(_) => {
                let _ = std::fs::remove_file(&recording.path);
                self.show_message("Couldn't put the voice-over on the timeline.");
                false
            }
        }
    }

    pub fn remove_marker(&mut self, id: Id) { self.edit("Delete marker", |p| { p.remove_marker(id); Ok(()) }); }

    /// A media item of the project onto the timeline: on `track` at `time` if given and it fits there, else on the
    /// first free track of its kind at the playhead.
    pub fn place_media(&mut self, media: Id, track: Option<Id>, time: Option<Time>) {
        // A subclip (Project panel) is placed with its own range; its item is the media it is part of.
        let subclip = self.project().panel().subclip(media).is_some();
        let item_id = self.project().panel().subclip(media).map_or(media, |s| s.media_id);
        let Some(item) = self.project().media_item(item_id).cloned() else { return };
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
            let id = if subclip {
                p.insert_item(media, track, start, PlaceMode::NearestFree, true).map_err(|e| match e {
                    editor_core::bins::BinError::Edit(x) => x,
                    _ => EditError::NoSuchMedia,
                })?.id
            } else {
                p.insert(media, track, start, PlaceMode::NearestFree, true)?.id
            };
            fit_stills(p, &[id]);
            placed = Some(id);
            Ok(())
        });
        if ok { self.selection = placed; }
    }

    // MARK: Importing

    /// Copies the files into the project's media folder and reads them, in the background; then they go into the
    /// project and onto the timeline at the playhead as one "Add media" step.
    pub fn import(&mut self, files: Vec<PathBuf>) { self.import_at(files, None); }

    /// As `import`, putting the media at a time (on a track when it fits there) instead of at the playhead: for
    /// files dragged onto the timeline from the Library.
    pub fn import_at(&mut self, files: Vec<PathBuf>, place: Option<(Option<Id>, Time)>) {
        let files: Vec<PathBuf> = files.into_iter().filter(|f| f.is_file()).collect();
        if files.is_empty() { return; }
        self.importing += files.len();
        let media = store::media_folder(&self.folder);
        let tx = self.imports_tx.clone();
        let waker = self.waker.clone();
        std::thread::spawn(move || {
            let mut result = ImportResult { items: vec![], failures: vec![], place };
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

    fn add_media(&mut self, items: Vec<MediaItem>, place: Option<(Option<Id>, Time)>) {
        if items.is_empty() { return; }
        if self.history.is_dragging() { self.waiting_media.push((items, place)); return; }
        let playhead = place.map_or(self.playhead, |(_, at)| at.max(Time::ZERO));
        let mut left_out = vec![];
        // The codecs found when the files were read go to the Project panel's details, not into the saved item.
        let mut items = items;
        let details: Vec<_> = items.iter_mut().filter_map(|i| media::take_codecs(i).map(|d| (i.id, d))).collect();
        self.edit("Add media", |p| {
            p.media.extend(items.iter().cloned());
            for (id, d) in &details { p.set_details(Some(d.clone()), *id); }
            let before: std::collections::HashSet<Id> = p.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).collect();
            let wanted = place.and_then(|(t, _)| t).filter(|&t| items.len() == 1 && p.track(t).is_some_and(|tr| Project::fits(&items[0], tr.kind) && !tr.locked));
            left_out = match wanted {
                Some(track) => match p.insert(items[0].id, track, playhead, PlaceMode::NearestFree, true) { Ok(_) => vec![], Err(_) => vec![items[0].id] },
                None => p.place_all(&items, playhead),
            };
            let new: Vec<Id> = p.tracks.iter().flat_map(|t| &t.clips).map(|c| c.id).filter(|id| !before.contains(id)).collect();
            fit_stills(p, &new);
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
        self.scrub_on = false;
        if self.playhead >= end - self.project().frame() { self.playhead = Time::ZERO; }
        self.sound_given = media::sound_mix(self.project(), &store::media_folder(&self.folder));
        self.audio.play(self.sound_given.clone(), self.playhead);
        self.playing = true;
    }

    pub fn pause(&mut self) {
        self.play_around = None;
        if !self.playing { return; }
        self.audio.stop();
        self.playing = false;
        // Stops on a whole frame, so stepping and splitting work from a frame the picture shows.
        self.playhead = self.project().settings.frame_rate.floor(self.playhead);
    }

    /// Plays from `pre` before the playhead to `post` after it, then stops with the playhead back where it was.
    pub fn play_around(&mut self, pre: Time, post: Time) {
        let end = self.project().duration();
        if end <= Time::ZERO { return; }
        let rate = self.project().settings.frame_rate;
        let back = self.playhead;
        let stop = rate.floor((back + post.max(Time::ZERO)).min(end));
        let start = rate.floor((back - pre.max(Time::ZERO)).max(Time::ZERO));
        self.pause();
        self.playhead = start;
        self.play();
        self.play_around = (self.playing && stop > start).then_some((stop, back));
    }

    /// Dragging the playhead: a short grain of the sound at `t` (when Audio scrubbing is on and nothing plays).
    pub fn scrub_sound(&mut self, t: Time) {
        if self.playing || !crate::prefs::get().audio_scrubbing { return; }
        self.scrub_feed().scrub(t);
        self.start_scrub_sound();
    }

    /// Shuttling (J, L, K with J or L) at `rate` with the playhead at `t`: the sound at that speed, backwards when
    /// negative, as Preferences > Audio says (pitch kept or sped up).
    pub fn shuttle_sound(&mut self, rate: f64, t: Time) {
        if self.playing { return; }
        let sound = crate::prefs::get().shuttle_sound;
        self.scrub_feed().shuttle(rate, sound, t);
        self.start_scrub_sound();
    }

    /// Scrubbing or shuttling has stopped: its sound too.
    pub fn quiet(&mut self) {
        if !self.scrub_on { return; }
        self.scrub_on = false;
        if let Some(f) = &self.scrub_feed { f.0.quiet(); }
        if !self.playing { self.audio.stop(); }
    }

    fn scrub_feed(&mut self) -> Arc<media::scrub_sound::ScrubFeed> {
        if self.scrub_feed.is_none() {
            let open: Arc<media::scrub_sound::Opener> = Arc::new(|p: &std::path::Path, t: Time| media::open_sound_source(p, t));
            let project = Arc::new(self.project().clone());
            self.scrub_feed = Some(media::scrub_sound::FeedHandle(media::scrub_sound::ScrubFeed::new(project, store::media_folder(&self.folder), open)));
        }
        self.scrub_feed.as_ref().map(|f| f.0.clone()).expect("made above")
    }

    fn start_scrub_sound(&mut self) {
        if self.scrub_on { return; }
        if let Some(f) = self.scrub_feed.as_ref().map(|f| f.0.clone()) { self.audio.scrub(f); }
        self.scrub_on = true;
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
            self.add_media(result.items, result.place);
        }
        if let Some(e) = self.saver.take_error() { self.show_message(e); }

        let mut wake: Option<Duration> = None;
        if self.playing {
            match self.audio.position() {
                Some(t) => self.playhead = t.max(Time::ZERO),
                None => self.playing = false,
            }
            let end = self.project().duration();
            if let Some((stop, back)) = self.play_around.filter(|(stop, _)| self.playhead >= *stop) {
                let _ = stop;
                self.pause();
                self.playhead = back;
            } else if self.playhead >= end {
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
        // A backup copy now and then (never in the middle of a drag, whose changes aren't one step yet).
        if !self.history.is_dragging() && self.backups.take_due() {
            let keep = crate::prefs::get().autosave_keep;
            if let Err(e) = crate::autosave::write_backup(&self.folder, self.history.project(), keep) { self.show_message(e); }
        }
        if let Some(w) = self.backups.wait() { wake = Some(wake.map_or(w, |x| x.min(w))); }
        if let Some(m) = &self.message {
            let left = MESSAGE_TIME.saturating_sub(m.shown_at.elapsed());
            if left > Duration::ZERO { wake = Some(wake.map_or(left, |w| w.min(left))); }
        }
        wake
    }

    // MARK: Nested sequences

    /// The nested sequence being edited, if any.
    pub fn open_sequence(&self) -> Option<Id> { self.sequence_path.last().copied() }

    /// The names of the timelines from the main one to the open one, for a path bar.
    pub fn timeline_names(&self) -> Vec<String> {
        let root = self.history.project();
        std::iter::once("Main sequence".to_string())
            .chain(self.sequence_path.iter().map(|&id| root.nested_sequence(id).map_or("Sequence".into(), |s| s.name.clone())))
            .collect()
    }

    /// Edits a nested sequence on its own timeline (as double-clicking a nested sequence in Premiere): from now on
    /// `project` is that sequence, it plays, and every edit changes it. Give a nested sequence's id, or a compound
    /// clip's on the timeline being edited; one already open further out is gone back to. False when there is no
    /// such sequence or a drag is going on.
    pub fn open_sequence_for_editing(&mut self, id: Id) -> bool {
        if self.history.is_dragging() { return false; }
        let sequence = self.project().clip(id).map(|c| c.media_id).unwrap_or(id);
        if self.history.project().nested_sequence(sequence).is_none() { return false; }
        if let Some(at) = self.sequence_path.iter().position(|&s| s == sequence) { return self.close_sequence_to(at + 1); }
        self.pause();
        self.sequence_times.push(self.playhead);
        self.sequence_path.push(sequence);
        self.selection = None;
        self.refresh_view();
        self.playhead = Time::ZERO;
        true
    }

    /// The sequence the open timeline belongs to, as a Timeline panel's tab: the outermost of the opened ones (a
    /// compound clip opened inside it stays on its tab); None: the main sequence.
    pub fn sequence_root(&self) -> Option<Id> { self.sequence_path.first().copied() }

    /// Shows a sequence on its own (a Timeline tab chosen): the main one (None) or a nested sequence, opened straight
    /// from the main timeline. False when there is no such sequence or a drag is going on.
    pub fn show_sequence(&mut self, sequence: Option<Id>) -> bool {
        if self.history.is_dragging() { return false; }
        if self.sequence_path.len() == 1 && self.sequence_path.first().copied() == sequence { return true; }
        if !self.sequence_path.is_empty() { self.close_sequence_to(0); }
        match sequence { None => true, Some(id) => self.open_sequence_for_editing(id) }
    }

    /// Back to the timeline at `depth` (0: the main one), the playhead where it was there.
    pub fn close_sequence_to(&mut self, depth: usize) -> bool {
        if depth >= self.sequence_path.len() || self.history.is_dragging() { return false; }
        self.pause();
        let time = self.sequence_times.get(depth).copied().unwrap_or(Time::ZERO);
        self.sequence_path.truncate(depth);
        self.sequence_times.truncate(depth);
        self.selection = None;
        self.refresh_view();
        self.seek(time);
        true
    }

    /// Back to the timeline the open sequence was opened from.
    pub fn close_sequence(&mut self) -> bool {
        match self.sequence_path.len() { 0 => false, n => self.close_sequence_to(n - 1) }
    }

    /// Makes the view of the open sequence again; an undo can take a sequence away, and then the timeline goes
    /// back out to the last one still there.
    fn refresh_view(&mut self) {
        let root = self.history.project();
        if let Some(gone) = self.sequence_path.iter().position(|&s| root.nested_sequence(s).is_none()) {
            self.sequence_path.truncate(gone);
            self.sequence_times.truncate(gone);
            self.selection = None;
        }
        self.view = self.open_sequence().and_then(|id| self.history.project().focused(id));
        if self.view.is_none() { self.sequence_path.clear(); self.sequence_times.clear(); }
    }

    /// After every change: the selection, the sound and the saving follow the project.
    fn changed(&mut self) {
        self.changes += 1;
        if !self.sequence_path.is_empty() { self.refresh_view(); }
        // Scrubbing sound is mixed again from the project as it now is.
        if self.scrub_feed.take().is_some() {
            if self.scrub_on { self.scrub_on = false; if !self.playing { self.audio.stop(); } }
        }
        if let Some(id) = self.selection { if self.project().clip(id).is_none() { self.selection = None; } }
        if self.unsaved_since.is_none() { self.unsaved_since = Some(Instant::now()); }
        self.backups.changed(crate::prefs::get().autosave_minutes);
        if self.playing {
            let mix = media::sound_mix(self.project(), &store::media_folder(&self.folder));
            if mix != self.sound_given {
                self.sound_given = mix.clone();
                self.audio.update(mix);
            }
        }
    }
}

// MARK: Effects, keyframes and titles

/// Effects, keyframes and titles for the screens, under the names they call. The rules are the core's
/// (editor_core: effects.rs, keyframes.rs, masks.rs, color.rs, title.rs), which follow the Swift ones exactly; what is
/// here only adapts them to the screens: the effects the effects panel offers, a title edited as JSON. Each one
/// changes the project in place, for `Editor::edit` or `Editor::drag_update`, so it is one undo step.
pub mod looks {
    use editor_core::{Clip, Easing, EditError, Id, PlaceMode, Project, Time, TitleContent, TrackKind};
    use serde_json::{json, Value};

    pub use editor_core::effects::{Effect, EffectKind};
    pub use editor_core::keyframes::{keyframe_value, ClipProperty, Keyframe, Neighbours};
    /// The keyframe graph and the motion path (editor_core: keyframe_graph.rs, keyframe_graph_edits.rs), for the
    /// graph editor: `graph_samples` to draw, and `move_keyframes`, `set_keyframe_interpolation`,
    /// `set_keyframe_handle_to`, `set_keyframe_handle`, `copy_keyframes` / `paste_keyframes`, `set_motion_path`,
    /// `set_spatial_interpolation`, `set_motion_path_tangent`, `move_motion_path_point`, `set_motion_path_roving` and
    /// `motion_path_graph` on `Project`, each through `Editor::edit` (or `drag_update` while dragging) as one undo
    /// step.
    #[allow(unused_imports)]
    pub use editor_core::keyframe_graph::{HandleMode, KeyframeHandleSide, KeyframeInterpolation, PathPoint, SpatialInterpolation};
    #[allow(unused_imports)]
    pub use editor_core::keyframe_graph_edits::{KeyframeClipboard, KeyframeGraph, KeyframedProperty, MotionPathGraph};

    type EditResult<T> = Result<T, EditError>;

    /// The effects the effects panel offers, in its order: every kind of `editor_core::effects::EFFECTS` but the last,
    /// Remove background, which needs a segmentation model the Windows app doesn't have yet.
    pub const EFFECT_COUNT: usize = editor_core::effects::EFFECTS.len() - 1;
    pub static EFFECT_KINDS: [EffectKind; EFFECT_COUNT] = {
        let k = editor_core::effects::EFFECTS;
        let mut out = [k[0]; EFFECT_COUNT];
        let mut i = 0;
        while i < EFFECT_COUNT { out[i] = k[i]; i += 1; }
        out
    };

    // MARK: Keyframes and animated values

    /// The share of the way from one keyframe's value to the next at a share `x` of the time between them.
    pub fn progress(easing: Easing, x: f64) -> f64 { easing.progress(x) }

    /// Keyframes closer than this in source time count as the same one: half a timeline frame.
    pub fn tolerance(project: &Project, clip: &Clip) -> Time { project.tolerance_for(clip) }

    /// Whether a list of keyframes has one at a timeline time of a clip (within half a frame): a filled diamond.
    pub fn has_keyframe(project: &Project, keys: &[Keyframe], clip: &Clip, time: Time) -> bool { project.has_keyframe(keys, clip, time) }

    /// Where a keyframe is on the timeline; None when a trim left it outside the clip (it still shapes the values).
    pub fn key_position(key: &Keyframe, clip: &Clip) -> Option<Time> { clip.key_position(key) }

    /// The keyframes either side of the playhead (on frames, inside the clip) and the one at it.
    pub fn neighbours(project: &Project, clip: &Clip, keys: &[Keyframe], time: Time) -> Neighbours { project.neighbours(clip, keys, time) }

    // MARK: A clip's own animated settings

    /// A clip setting's keyframes (none: not animated).
    pub fn clip_keys(clip: &Clip, property: ClipProperty) -> Vec<Keyframe> { clip.keys_of(property) }

    /// The setting without animation.
    pub fn static_value(clip: &Clip, property: ClipProperty) -> f64 { clip.static_value(property) }

    /// A setting at a TIMELINE time, animation applied, kept inside its range.
    pub fn clip_value(clip: &Clip, property: ClipProperty, time: Time) -> f64 { clip.value_of(property, time) }

    pub fn set_keyframe(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time, value: f64, easing: Easing) -> EditResult<()> {
        project.set_keyframe(property, clip_id, time, value, easing)
    }
    pub fn set_keyframe_easing(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time, easing: Easing) -> EditResult<()> {
        project.set_keyframe_easing(property, clip_id, time, easing)
    }
    pub fn remove_keyframe(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time) -> EditResult<()> {
        project.remove_keyframe(property, clip_id, time)
    }
    pub fn clear_keyframes(project: &mut Project, property: ClipProperty, clip_id: Id) -> EditResult<()> {
        project.clear_keyframes(property, clip_id)
    }
    /// A slider or typed value at the playhead: the plain value, or the keyframe there when it is animated.
    pub fn set_clip_value(project: &mut Project, property: ClipProperty, clip_id: Id, value: f64, time: Time) -> EditResult<()> {
        project.set_clip_value(property, clip_id, value, time)
    }

    // MARK: Effects

    /// The clip's effects in order; None for one this app can't read (it is kept as it is).
    pub fn effects(clip: &Clip) -> Vec<Option<Effect>> { clip.effect_list() }

    /// One of the clip's effects, by its id: only that one is read (reading all of a clip's effects for each of
    /// their values was most of Effect Controls' time with many effects).
    /// Effects read lately, with the saved form each was read from: Effect Controls asks for the same effect
    /// several times for each of its values, every frame. Comparing the saved form is far cheaper than reading it
    /// again, and a changed effect is simply read anew.
    pub fn effect(clip: &Clip, id: Id) -> Option<Effect> {
        thread_local! { static READ: std::cell::RefCell<Vec<(serde_json::Value, Effect)>> = const { std::cell::RefCell::new(Vec::new()) }; }
        let raw = clip.effects.iter().find(|v| v.get("id").and_then(|x| serde_json::from_value::<Id>(x.clone()).ok()) == Some(id))?;
        READ.with_borrow_mut(|read| {
            if let Some((_, e)) = read.iter().find(|(v, e)| e.id == id && v == raw) { return Some(e.clone()); }
            let e = serde_json::from_value::<Effect>(raw.clone()).ok()?;
            read.retain(|(_, x)| x.id != id);
            if read.len() >= 128 { read.remove(0); }
            read.push((raw.clone(), e.clone()));
            Some(e)
        })
    }

    /// Adds an effect at its defaults after the clip's other effects; only on clips that show a picture.
    pub fn add_effect(project: &mut Project, kind: &EffectKind, clip_id: Id) -> EditResult<Id> {
        project.add_effect(kind.raw, clip_id).map(|e| e.id)
    }
    pub fn remove_effect(project: &mut Project, effect_id: Id, clip_id: Id) -> EditResult<()> { project.remove_effect(effect_id, clip_id) }
    /// Puts an effect at another place in the clip's order (kept inside the list).
    pub fn move_effect(project: &mut Project, effect_id: Id, clip_id: Id, to: usize) -> EditResult<()> {
        project.move_effect(effect_id, clip_id, to.min(i64::MAX as usize) as i64)
    }
    pub fn set_effect_enabled(project: &mut Project, effect_id: Id, clip_id: Id, enabled: bool) -> EditResult<()> {
        project.set_effect_enabled(effect_id, clip_id, enabled)
    }
    pub fn set_effect_parameter(project: &mut Project, key: &str, effect_id: Id, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
        project.set_effect_parameter(key, effect_id, clip_id, value, time)
    }
    pub fn set_effect_keyframing(project: &mut Project, on: bool, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        project.set_effect_keyframing(on, key, effect_id, clip_id, time)
    }
    pub fn set_effect_keyframe_easing(project: &mut Project, easing: Easing, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        project.set_effect_keyframe_easing(easing, key, effect_id, clip_id, time)
    }
    pub fn remove_effect_keyframe(project: &mut Project, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        project.remove_effect_keyframe(key, effect_id, clip_id, time)
    }

    /// Every timeline time a clip has a keyframe at (its settings, effects, masks and look), in order.
    #[cfg(test)]
    pub fn keyframe_times(clip: &Clip) -> Vec<Time> { clip.keyframe_times() }

    /// Every keyframe of a clip: its settings', its effects', its masks' and its look's (for the marks drawn on it).
    pub fn all_keyframes(clip: &Clip) -> Vec<Keyframe> {
        let mut keys: Vec<Keyframe> = ClipProperty::ALL.iter().flat_map(|&p| clip.keys_of(p)).collect();
        for effect in clip.effect_list().into_iter().flatten() {
            keys.extend(effect.parameters.values().flat_map(|a| a.keyframes.iter().copied()));
        }
        for mask in clip.mask_list().into_iter().flatten() {
            for p in editor_core::MaskParameter::ALL { keys.extend(mask.get(p).keyframes.iter().copied()); }
        }
        if let Some(lut) = clip.color_adjustment().lut { keys.extend(lut.intensity_keyframes); }
        if let Some(g) = &clip.graphic {
            for shape in &g.shapes { keys.extend(shape.parameters.values().flat_map(|a| a.keyframes.iter().copied())); }
        }
        keys
    }

    // MARK: Titles

    /// Fonts offered for titles on Windows: the name to show and the PostScript name saved (`fontName`). A device
    /// without the font uses its own system font.
    pub const TITLE_FONTS: [(&str, &str); 6] = [
        ("Segoe UI", "SegoeUI"), ("Arial", "ArialMT"), ("Georgia", "Georgia"), ("Impact", "Impact"),
        ("Consolas", "Consolas"), ("Times New Roman", "TimesNewRomanPSMT"),
    ];

    /// How a title comes in (`TextAnimationStyle`): the saved name and the name to show.
    pub const IN_STYLES: [(&str, &str); 10] = [
        ("none", "None"), ("fade", "Fade"), ("pop", "Pop"), ("scaleUp", "Scale up"), ("slideUp", "Slide up"),
        ("bounce", "Bounce"), ("typewriter", "Typewriter"), ("wordPop", "Word pop"), ("karaoke", "Karaoke"), ("punch", "Punch"),
    ];
    /// How a title goes out (`TextOutStyle`).
    pub const OUT_STYLES: [(&str, &str); 4] = [("none", "None"), ("fade", "Fade"), ("pop", "Pop"), ("slideDown", "Slide down")];
    /// A new title animation's times (TitleAnimation's defaults).
    pub const IN_DURATION: f64 = 0.3;
    pub const OUT_DURATION: f64 = 0.2;

    /// Adds a title at a time, as the iPad's "Add title" does: on the topmost unlocked video track above the first
    /// (a new video track when there is none), five seconds long. Gives the new clip.
    pub fn add_title(project: &mut Project, at: Time) -> EditResult<Id> {
        let videos: Vec<&editor_core::Track> = project.tracks.iter().filter(|t| t.kind == TrackKind::Video).collect();
        let track = match videos.iter().skip(1).rev().find(|t| !t.locked) {
            Some(t) => t.id,
            None => project.add_track(TrackKind::Video),
        };
        let clip = project.insert_title(&TitleContent::default(), track, at, Project::STILL_DURATION, PlaceMode::NearestFree)?;
        Ok(clip.id)
    }

    /// Changes the words or look of a title clip, given as the JSON the screens edit (what is left out keeps the
    /// clip's own); numbers and colours are kept in range.
    pub fn set_title(project: &mut Project, clip_id: Id, content: &Value) -> EditResult<()> {
        let current = project.clip(clip_id).ok_or(EditError::NoSuchClip)?.title_content().unwrap_or_default();
        let mut merged = current.to_value();
        if let (Some(to), Some(from)) = (merged.as_object_mut(), content.as_object()) {
            for (k, v) in from { to.insert(k.clone(), v.clone()); }
        }
        let content: TitleContent = serde_json::from_value(merged).map_err(|_| EditError::OutOfRange)?;
        project.set_title(clip_id, &content)
    }

    /// An RGBA of a title (0…1 each); black and clear when missing.
    pub fn rgba(content: &Value, key: &str) -> [f64; 4] {
        let c = content.get(key);
        let part = |p: &str, normal: f64| c.and_then(|c| c.get(p)).and_then(|v| v.as_f64()).unwrap_or(normal);
        [part("red", 0.0), part("green", 0.0), part("blue", 0.0), part("alpha", if c.is_some() { 1.0 } else { 0.0 })]
    }

    pub fn rgba_value([red, green, blue, alpha]: [f64; 4]) -> Value { json!({"red": red, "green": green, "blue": blue, "alpha": alpha}) }

    /// A title's animation, with Swift's defaults for whatever is missing.
    pub fn title_animation(content: &Value) -> Value {
        let animation = serde_json::from_value::<TitleContent>(content.clone()).map(|t| t.animation).unwrap_or_default();
        serde_json::to_value(animation).unwrap_or(json!({}))
    }
}

/// The voice-over's media item and clip, in one change of the project (see `Editor::place_voice_over`). Gives the clip.
/// `armed`: the track armed on its header, used when it is free there.
fn place_voice_over(project: &mut Project, recording: &media::recording::Recording, start: Time, armed: Option<Id>) -> Result<Id, EditError> {
    let prefix = "Voice-over ";
    let highest = project.media.iter().filter_map(|m| m.name.strip_prefix(prefix)?.parse::<u64>().ok()).max().unwrap_or(0);
    let item = MediaItem {
        id: recording.id, name: format!("{prefix}{}", highest + 1), kind: MediaKind::Audio, file_name: recording.file_name.clone(),
        duration: recording.duration, width: 0, height: 0, frame_rate: None, has_audio: true, extra: Default::default(),
    };
    project.media.push(item);
    let rate = project.settings.frame_rate;
    let start = start.max(Time::ZERO);
    let range = editor_core::TimeRange::new(start, rate.frame().max(rate.floor(recording.duration)));
    let is_free = |t: &editor_core::Track| t.kind == TrackKind::Audio && !t.locked && !t.clips.iter().any(|c| c.range().overlaps(&range));
    let free = armed.and_then(|a| project.track(a)).filter(|t| is_free(t)).or_else(|| project.tracks.iter().find(|t| is_free(t)))
        .map(|t| t.id);
    let track = match free { Some(t) => t, None => project.add_track(TrackKind::Audio) };
    // The track is free there, so nothing is cut: it lands exactly where it was recorded.
    Ok(project.insert(recording.id, track, start, PlaceMode::Overwrite, false)?.id)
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
    Ok(probe.media_item(name, file_name))
}

/// Gives pictures, titles and adjustment layers just placed the length the Preferences ask for (the core places
/// them at `Project::STILL_DURATION`), as far as there is room: a longer one stops at the next clip.
pub fn fit_stills(p: &mut Project, ids: &[Id]) {
    let length = crate::prefs::still_length(p.settings.frame_rate);
    for &id in ids {
        let Some(clip) = p.clip(id).cloned() else { continue };
        let still = p.media_item(clip.media_id).is_some_and(|m| m.has_no_length());
        if !still || clip.duration == length { continue; }
        // Can't fail half way: `trim_end` changes nothing when it can't be done.
        let _ = p.trim_end(id, clip.start + length, false);
    }
}

/// One undo step, made inside the open nested sequence when there is one: on a view whose tracks are that
/// sequence's, written back with `absorb` (as the session's `perform` in core/src/session.rs).
fn perform<T>(history: &mut History, open: Option<Id>, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>)
    -> Result<T, EditError> {
    let Some(open) = open else { return history.perform(name, change) };
    history.perform(name, |root| {
        let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
        let result = change(&mut inside)?;
        root.absorb(inside);
        Ok(result)
    })
}

/// Every heard clip with its loudness, track mix and effects (`media::sound_clips`), for the tests.
#[cfg(test)]
pub fn sound_clips(project: &Project, media_folder: &Path) -> Vec<crate::media::SoundClip> { media::sound_clips(project, media_folder) }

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
    fn play_around_starts_before_the_playhead_and_pausing_forgets_it() {
        let mut p = Project::new("x");
        p.media.push(item(MediaKind::Video, 20, false));
        let m = p.media[0].id;
        p.place_all(&[p.media[0].clone()], Time::ZERO);
        let _ = m;
        let mut e = temp_editor(p);
        e.seek(Time::seconds(10.0));
        e.play_around(Time::seconds(2.0), Time::seconds(3.0));
        assert_eq!(e.playhead(), Time::seconds(8.0));
        assert!(e.is_playing());
        assert_eq!(e.play_around, Some((Time::seconds(13.0), Time::seconds(10.0))));
        e.pause();
        assert_eq!(e.play_around, None);
        // Near the start the pre-roll stops at zero.
        e.seek(Time::seconds(1.0));
        e.play_around(Time::seconds(5.0), Time::seconds(1.0));
        assert_eq!(e.playhead(), Time::ZERO);
    }

    #[test]
    fn probed_codecs_land_in_the_panel_details_not_the_saved_item() {
        let mut e = temp_editor(Project::new("Codecs"));
        let probe = media::Probe { kind: MediaKind::Video, duration: Time(2 * Time::PER_SECOND), width: 1920, height: 1080,
            frame_rate: Some(FrameRate::FPS30), has_audio: true, color: None, audio_streams: vec![], video_codec: Some("HEVC".into()), audio_codec: Some("AAC".into()) };
        let item = probe.media_item("clip".into(), "clip.mp4".into());
        let id = item.id;
        e.add_media(vec![item], None);
        let shown = e.project().panel_items_matching(&Default::default(), Default::default());
        let d = shown.iter().find(|i| i.id == id).and_then(|i| i.details.clone()).expect("details set");
        assert_eq!((d.video_codec.as_deref(), d.audio_codec.as_deref()), (Some("HEVC"), Some("AAC")));
        assert!(e.project().media_item(id).unwrap().extra.get("probedVideoCodec").is_none());
        // One undo step takes the media and its details away together.
        e.undo();
        assert!(e.project().media_item(id).is_none());
    }

    #[test]
    fn sequences_show_on_their_own_and_edit_into_each_other() {
        let mut p = Project::new("t");
        let video = item(MediaKind::Video, 6, false);
        p.media.push(video.clone());
        let mut e = temp_editor(p);
        let mut seq = None;
        assert!(e.edit("New sequence", |p: &mut Project| { seq = Some(p.new_sequence("B")?); Ok(()) }));
        let seq = seq.unwrap();
        // Shown on its own (a tab): edits go into it, the main timeline stays empty.
        assert!(e.show_sequence(Some(seq)));
        assert_eq!((e.open_sequence(), e.sequence_root()), (Some(seq), Some(seq)));
        let v1 = e.project().tracks[0].id;
        assert!(e.edit("Place", |p: &mut Project| p.insert(video.id, v1, Time::ZERO, PlaceMode::Overwrite, false).map(|_| ())));
        // It can't be put inside itself.
        assert!(!e.edit("Place", |p: &mut Project| p.insert(seq, v1, Time::seconds(10.0), PlaceMode::Overwrite, false).map(|_| ())));
        assert!(e.show_sequence(None));
        assert!(e.project().is_empty());
        assert_eq!(e.root_project().nested_sequence(seq).unwrap().duration(), Time::seconds(6.0));
        // Into the main sequence, as the Source monitor's Insert does; then nesting from a selection still works.
        let main_v1 = e.project().tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id;
        assert!(e.edit("Insert", |p: &mut Project| p.insert(seq, main_v1, Time::ZERO, PlaceMode::Overwrite, false).map(|_| ())));
        let compound = e.project().tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == seq).unwrap().id;
        assert!(e.edit("Nest", |p: &mut Project| p.nest(&[compound], Some("Outer")).map(|_| ())));
        assert!(e.root_project().problems().is_empty());
        // Showing a sequence again from inside another goes straight to it.
        assert!(e.show_sequence(Some(seq)));
        assert_eq!(e.timeline_names().len(), 2);
    }

    #[test]
    fn edits_inside_an_open_compound_clip_change_its_sequence() {
        let mut p = Project::new("t");
        let video = item(MediaKind::Video, 10, false);
        p.media.push(video.clone());
        let v1 = p.tracks.iter().find(|t| t.kind == TrackKind::Video).unwrap().id;
        let clip = p.insert(video.id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        let compound = p.nest(&[clip], Some("Inner")).unwrap();
        let seq = p.clip(compound).unwrap().media_id;
        let mut e = temp_editor(p);
        e.seek(Time::seconds(3.0));
        let inner_clips = |e: &Editor| e.root_project().nested_sequence(seq).unwrap().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        let main_clips = |e: &Editor| e.root_project().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        let (inner_before, main_before) = (inner_clips(&e), main_clips(&e));

        assert!(e.open_sequence_for_editing(compound));
        assert_eq!(e.open_sequence(), Some(seq));
        assert_eq!(e.timeline_names(), vec!["Main sequence".to_string(), "Inner".to_string()]);
        assert_eq!(e.playhead(), Time::ZERO);
        let inside = e.project().tracks.iter().flat_map(|t| &t.clips).next().unwrap().id;
        assert!(e.project().clip(inside).is_some() && e.root_project().clip(inside).is_none());

        // A split inside changes the sequence, not the main timeline; one undo step takes it back.
        assert!(e.edit("Split", |p| p.split(inside, Time::seconds(2.0))));
        assert_eq!(inner_clips(&e), inner_before + 1);
        assert_eq!(main_clips(&e), main_before);
        e.undo();
        assert_eq!(inner_clips(&e), inner_before);

        // A drag inside is one step too.
        e.begin_drag();
        assert!(e.drag_update(|p| p.adjust(inside, |c| c.volume = 0.5)).is_ok());
        e.end_drag("Volume");
        assert_eq!(e.root_project().nested_sequence(seq).unwrap().tracks.iter().flat_map(|t| &t.clips).next().unwrap().volume, 0.5);
        assert!(e.root_project().problems().is_empty());

        // Back out: the playhead where it was, the main timeline shown again.
        assert!(e.close_sequence());
        assert_eq!(e.open_sequence(), None);
        assert_eq!(e.playhead(), Time::seconds(3.0));
        assert!(e.project().clip(compound).is_some());

        // An undo that takes the sequence away goes back out to the main timeline.
        let mut made = None;
        assert!(e.edit("Nest", |p| p.nest(&[compound], Some("Outer")).map(|id| made = Some(id))));
        assert!(e.open_sequence_for_editing(made.unwrap()));
        e.undo();
        assert_eq!(e.open_sequence(), None);
        assert!(e.project().clip(compound).is_some());
    }

    #[test]
    fn voice_overs_land_where_recorded_on_a_free_track() {
        let mut p = Project::new("t");
        let music = item(MediaKind::Audio, 10, false);
        p.media.push(music.clone());
        let a1 = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
        p.insert(music.id, a1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        let folder = std::env::temp_dir().join(format!("destinova-voice-test-{}", Id::new()));
        std::fs::create_dir_all(&folder).unwrap();
        let recording = |secs: f64| {
            let id = Id::new();
            let path = folder.join(format!("{id}.wav"));
            std::fs::write(&path, b"RIFF").unwrap();
            media::recording::Recording { id, path, file_name: format!("{id}.wav"), duration: Time::seconds(secs) }
        };
        let mut e = temp_editor(p);
        let tracks = |e: &Editor| e.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio).count();
        let before = tracks(&e);

        // A1 has music there: a new audio track, the clip exactly where recording began, a frame-floored length.
        let first = recording(2.51);
        assert!(e.place_voice_over(&first, Time::seconds(1.0), None));
        assert_eq!(tracks(&e), before + 1);
        let clip = e.project().tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == first.id).unwrap().clone();
        assert_eq!(clip.start, Time::seconds(1.0));
        assert_eq!(clip.duration, e.project().settings.frame_rate.floor(Time::seconds(2.51)));
        assert_eq!(e.project().media_item(first.id).unwrap().name, "Voice-over 1");
        assert_eq!(e.undo_name(), Some("Record voice-over"));

        // After the music ends A1 is free: the next one goes there, named one more than the highest.
        let second = recording(1.0);
        assert!(e.place_voice_over(&second, Time::seconds(12.0), None));
        assert_eq!(tracks(&e), before + 1);
        let on_a1 = e.project().track(a1).unwrap().clips.iter().any(|c| c.media_id == second.id);
        assert!(on_a1);
        assert_eq!(e.project().media_item(second.id).unwrap().name, "Voice-over 2");
        assert!(e.project().problems().is_empty());

        // A track armed on its header takes it when it is free there.
        let armed = e.project().tracks.iter().rfind(|t| t.kind == TrackKind::Audio).unwrap().id;
        let third = recording(1.0);
        assert!(e.place_voice_over(&third, Time::seconds(20.0), Some(armed)));
        assert!(e.project().track(armed).unwrap().clips.iter().any(|c| c.media_id == third.id));
        e.undo();

        // One undo step takes away both the clip and its media item.
        e.undo();
        assert!(e.project().media_item(second.id).is_none());
        let _ = std::fs::remove_dir_all(&folder);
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

    // MARK: Effects, keyframes and titles

    use editor_core::Easing;
    use looks::{ClipProperty, EFFECT_KINDS};
    use serde_json::json;

    /// A project with one 4 s video clip at 0 on V1 (30 fps), and that clip.
    fn one_clip() -> (Project, Id) {
        let mut p = Project::new("t");
        let a = item(MediaKind::Video, 4, false);
        p.media.push(a.clone());
        let v = p.tracks[0].id;
        let clip = p.insert(a.id, v, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        (p, clip)
    }

    fn secs(s: f64) -> Time { Time::seconds(s) }

    #[test]
    fn effects_are_written_as_swift_writes_them() {
        let (mut p, clip) = one_clip();
        let blur = looks::add_effect(&mut p, &EFFECT_KINDS[1], clip).unwrap();
        let glow = looks::add_effect(&mut p, &EFFECT_KINDS[5], clip).unwrap();
        let written = &p.clip(clip).unwrap().effects;
        assert_eq!(written[0], json!({"id": blur.to_string(), "kind": "gaussianBlur", "enabled": true,
            "parameters": {"radius": {"value": 10.0, "keyframes": []}}}));
        assert_eq!(written[1]["kind"], "glow");
        assert_eq!(written[1]["parameters"]["intensity"], json!({"value": 0.6, "keyframes": []}));

        // Values are kept in range; the order, switch and removal work by id.
        looks::set_effect_parameter(&mut p, "radius", blur, clip, 500.0, None).unwrap();
        assert_eq!(p.clip(clip).unwrap().effects[0]["parameters"]["radius"]["value"], json!(100.0));
        assert!(looks::set_effect_parameter(&mut p, "nothing", blur, clip, 1.0, None).is_err());
        looks::move_effect(&mut p, glow, clip, 0).unwrap();
        assert_eq!(p.clip(clip).unwrap().effects[0]["kind"], "glow");
        looks::set_effect_enabled(&mut p, glow, clip, false).unwrap();
        assert_eq!(p.clip(clip).unwrap().effects[0]["enabled"], json!(false));
        looks::remove_effect(&mut p, glow, clip).unwrap();
        assert_eq!(looks::effects(p.clip(clip).unwrap()).len(), 1);
        assert!(p.problems().is_empty());

        // Not on a sound clip, nor on a locked track.
        let music = item(MediaKind::Audio, 4, false);
        p.media.push(music.clone());
        let a1 = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
        let sound = p.insert(music.id, a1, Time::ZERO, PlaceMode::NearestFree, false).unwrap().id;
        assert_eq!(looks::add_effect(&mut p, &EFFECT_KINDS[0], sound), Err(EditError::WrongTrackKind));
        p.tracks[0].locked = true;
        assert_eq!(looks::add_effect(&mut p, &EFFECT_KINDS[0], clip), Err(EditError::TrackLocked));
    }

    #[test]
    fn effect_settings_from_the_ipad_are_read_and_tidied() {
        let (mut p, clip) = one_clip();
        let id = Id::new();
        // An older file: a missing setting opens at its default, an unknown one is dropped when it is written.
        p.tracks[0].clips[0].effects.push(json!({"id": id.to_string(), "kind": "vignette",
            "parameters": {"radius": {"value": 1.5, "keyframes": []}, "old": {"value": 1, "keyframes": []}}}));
        let e = looks::effects(p.clip(clip).unwrap())[0].clone().unwrap();
        assert!(e.enabled);
        assert_eq!(e.value("intensity", Time::ZERO), 0.8);
        assert_eq!(e.value("radius", Time::ZERO), 1.5);
        // Written back tidied when it changes (a change to nothing writes nothing: no undo step).
        looks::set_effect_enabled(&mut p, id, clip, false).unwrap();
        let params = p.clip(clip).unwrap().effects[0]["parameters"].as_object().unwrap().clone();
        assert_eq!(params.keys().collect::<Vec<_>>(), vec!["intensity", "radius"]);
        // One from a newer app is shown as unreadable and left alone.
        p.tracks[0].clips[0].effects.push(json!({"id": Id::new().to_string(), "kind": "hologram"}));
        let all = looks::effects(p.clip(clip).unwrap());
        assert!(all[1].as_ref().is_some_and(|e| e.info().is_none()));
    }

    #[test]
    fn clip_keyframes_add_remove_and_jump() {
        let (mut p, clip) = one_clip();
        let rate = p.settings.frame_rate;
        // Without keyframes a value is set plainly.
        looks::set_clip_value(&mut p, ClipProperty::Scale, clip, 2.0, secs(1.0)).unwrap();
        assert_eq!(p.clip(clip).unwrap().transform.scale, 2.0);
        assert!(looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Scale).is_empty());

        looks::set_keyframe(&mut p, ClipProperty::Scale, clip, secs(1.0), 1.0, Easing::Linear).unwrap();
        looks::set_keyframe(&mut p, ClipProperty::Scale, clip, secs(3.0), 3.0, Easing::Linear).unwrap();
        let c = p.clip(clip).unwrap().clone();
        let keys = looks::clip_keys(&c, ClipProperty::Scale);
        assert_eq!(c.keyframes["scale"][0], json!({"time": secs(1.0).0, "value": 1.0, "easing": "linear"}));
        assert_eq!(looks::clip_value(&c, ClipProperty::Scale, secs(2.0)), 2.0);
        assert_eq!(looks::clip_value(&c, ClipProperty::Scale, secs(0.5)), 1.0);
        assert_eq!(looks::clip_value(&c, ClipProperty::Scale, secs(3.5)), 3.0);
        assert_eq!(looks::keyframe_times(&c), vec![rate.snap(secs(1.0)), rate.snap(secs(3.0))]);

        // Jumping: from between them, from one of them, and from before the first.
        let n = looks::neighbours(&p, &c, &keys, secs(2.0));
        assert_eq!((n.previous, n.current, n.next), (Some(secs(1.0)), None, Some(secs(3.0))));
        let n = looks::neighbours(&p, &c, &keys, secs(1.0));
        assert_eq!(n.previous, None);
        assert_eq!(n.current.map(|k| k.value), Some(1.0));
        assert_eq!(n.next, Some(secs(3.0)));
        let n = looks::neighbours(&p, &c, &keys, Time::ZERO);
        assert_eq!((n.previous, n.next), (None, Some(secs(1.0))));

        // With keyframes, a slider sets the keyframe at the playhead, keeping its easing.
        looks::set_keyframe_easing(&mut p, ClipProperty::Scale, clip, secs(1.0), Easing::EaseIn).unwrap();
        looks::set_clip_value(&mut p, ClipProperty::Scale, clip, 1.5, secs(1.0)).unwrap();
        let keys = looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Scale);
        assert_eq!((keys.len(), keys[0].value, keys[0].easing), (2, 1.5, Easing::EaseIn));
        assert_eq!(p.clip(clip).unwrap().keyframes["scale"][0]["easing"], "easeIn");
        // Hold keeps the value until the next keyframe; ease in starts slowly.
        looks::set_keyframe_easing(&mut p, ClipProperty::Scale, clip, secs(1.0), Easing::Hold).unwrap();
        assert_eq!(looks::clip_value(p.clip(clip).unwrap(), ClipProperty::Scale, secs(2.9)), 1.5);
        assert!(looks::progress(Easing::EaseIn, 0.5) < 0.5 && looks::progress(Easing::EaseOut, 0.5) > 0.5);

        // A keyframe within half a frame is the same one; outside the clip there is none to add.
        looks::set_keyframe(&mut p, ClipProperty::Scale, clip, secs(3.0) + Time(10), 2.5, Easing::Linear).unwrap();
        assert_eq!(looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Scale).len(), 2);
        assert_eq!(looks::set_keyframe(&mut p, ClipProperty::Scale, clip, secs(9.0), 1.0, Easing::Linear), Err(EditError::OutOfRange));
        // Values are kept in the setting's range.
        looks::set_keyframe(&mut p, ClipProperty::Opacity, clip, secs(2.0), 7.0, Easing::Linear).unwrap();
        assert_eq!(looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Opacity)[0].value, 1.0);

        looks::remove_keyframe(&mut p, ClipProperty::Scale, clip, secs(3.0)).unwrap();
        assert_eq!(looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Scale).len(), 1);
        looks::clear_keyframes(&mut p, ClipProperty::Scale, clip).unwrap();
        assert!(looks::clip_keys(p.clip(clip).unwrap(), ClipProperty::Scale).is_empty());
        assert_eq!(p.clip(clip).unwrap().keyframes["scale"], json!([]));
        assert!(p.problems().is_empty());
    }

    #[test]
    fn keyframes_follow_the_picture_when_the_clip_is_trimmed() {
        let (mut p, clip) = one_clip();
        looks::set_keyframe(&mut p, ClipProperty::X, clip, secs(2.0), 0.5, Easing::Linear).unwrap();
        p.trim_start(clip, secs(1.0)).unwrap();
        let c = p.clip(clip).unwrap().clone();
        // Still at 2 s on the timeline: keyframes are in the media's own time.
        assert_eq!(looks::keyframe_times(&c), vec![secs(2.0)]);
        p.trim_start(clip, secs(2.5)).unwrap();
        assert!(looks::keyframe_times(p.clip(clip).unwrap()).is_empty());
    }

    #[test]
    fn effect_keyframes_turn_on_and_off() {
        let (mut p, clip) = one_clip();
        let v = looks::add_effect(&mut p, &EFFECT_KINDS[4], clip).unwrap();
        let read = |p: &Project| looks::effects(p.clip(clip).unwrap())[0].clone().unwrap();
        // Without keyframes a time isn't needed; with them it is.
        looks::set_effect_parameter(&mut p, "intensity", v, clip, 1.2, None).unwrap();
        looks::set_effect_keyframing(&mut p, true, "intensity", v, clip, secs(1.0)).unwrap();
        assert_eq!(read(&p).keys("intensity").len(), 1);
        assert_eq!(read(&p).keys("intensity")[0].value, 1.2);
        assert_eq!(looks::set_effect_parameter(&mut p, "intensity", v, clip, 0.2, None), Err(EditError::OutOfRange));
        looks::set_effect_parameter(&mut p, "intensity", v, clip, 0.2, Some(secs(3.0))).unwrap();
        let c = p.clip(clip).unwrap().clone();
        assert!((read(&p).value("intensity", c.source_time(secs(2.0))) - 0.7).abs() < 1e-9);
        looks::set_effect_keyframe_easing(&mut p, Easing::EaseInOut, "intensity", v, clip, secs(1.0)).unwrap();
        assert_eq!(read(&p).keys("intensity")[0].easing, Easing::EaseInOut);
        assert_eq!(looks::keyframe_times(&c).len(), 2);
        // Removing the last keyframe keeps its value.
        looks::remove_effect_keyframe(&mut p, "intensity", v, clip, secs(1.0)).unwrap();
        looks::remove_effect_keyframe(&mut p, "intensity", v, clip, secs(3.0)).unwrap();
        assert!(!read(&p).parameters["intensity"].is_animated());
        assert_eq!(read(&p).parameters["intensity"].value, 0.2);
        // Turning animation off keeps the value at that time.
        looks::set_effect_keyframing(&mut p, true, "intensity", v, clip, secs(1.0)).unwrap();
        looks::set_effect_parameter(&mut p, "intensity", v, clip, 1.0, Some(secs(3.0))).unwrap();
        looks::set_effect_keyframing(&mut p, false, "intensity", v, clip, secs(2.0)).unwrap();
        assert!((read(&p).parameters["intensity"].value - 0.6).abs() < 1e-9);
        assert!(p.problems().is_empty());
    }

    #[test]
    fn titles_are_added_above_and_typing_is_one_step() {
        let (p, _) = one_clip();
        let mut e = temp_editor(p);
        e.seek(secs(1.0));
        e.add_title();
        let id = e.selection.expect("the new title is selected");
        let clip = e.project().clip(id).unwrap().clone();
        let (t, _) = e.project().locate(id).unwrap();
        // On a new video track above V1, five seconds long at the playhead.
        assert_eq!(e.project().tracks[t].name, "V2");
        assert_eq!((clip.start, clip.duration), (secs(1.0), Project::STILL_DURATION));
        assert_eq!(e.project().media_item(clip.media_id).unwrap().kind, MediaKind::Title);
        assert_eq!(e.undo_name(), Some("Add title"));

        // Typing: many changes, one undo step.
        let mut content = clip.title.clone().unwrap();
        e.begin_drag();
        for words in ["H", "He", "Hello\nworld"] {
            content["text"] = json!(words);
            e.drag_update(|p| looks::set_title(p, id, &content)).unwrap();
        }
        e.end_drag("Edit title");
        assert_eq!(e.project().clip(id).unwrap().title_text(), Some("Hello\nworld"));
        assert_eq!(e.project().media_item(clip.media_id).unwrap().name, "Hello");
        assert_eq!(e.undo_name(), Some("Edit title"));
        e.undo();
        assert_eq!(e.project().clip(id).unwrap().title_text(), Some("Title"));

        // Its look is kept in range.
        content["size"] = json!(4.0);
        content["color"] = json!({"red": 2, "green": -1, "blue": 0.5, "alpha": 1});
        content["animation"] = json!({"inStyle": "pop", "outStyle": "fade", "inDuration": -5, "outDuration": Time::seconds(30.0).0});
        e.edit("Edit title", |p| looks::set_title(p, id, &content));
        let t = e.project().clip(id).unwrap().title.clone().unwrap();
        assert_eq!(t["size"], json!(1.0));
        assert_eq!(looks::rgba(&t, "color"), [1.0, 0.0, 0.5, 1.0]);
        assert_eq!(t["animation"]["inDuration"], json!(0));
        assert_eq!(t["animation"]["outDuration"], json!(Time::seconds(10.0).0));
        assert!(e.project().problems().is_empty());

        // A second title goes on the same track; a picture clip isn't a title.
        e.seek(secs(1.0));
        e.add_title();
        assert_eq!(e.project().tracks[t_index(e.project(), e.selection.unwrap())].name, "V2");
        let first = e.project().tracks[0].clips[0].id;
        assert!(e.drag_update(|p| looks::set_title(p, first, &content)).is_err());
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    fn t_index(p: &Project, clip: Id) -> usize { p.locate(clip).unwrap().0 }

    /// What we write, read by the iPad's own code (the Swift helper the core's comparison test uses): it must open
    /// without problems and come back the same. Skipped without the helper, as there.
    #[test]
    fn swift_reads_effects_keyframes_and_titles() {
        use std::io::{BufRead, BufReader, Write};
        let path = std::env::var("SWIFT_EDITOR_SERVICE").map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/.build/debug/EditorService"));
        if !path.exists() {
            assert!(std::env::var("REQUIRE_SWIFT").is_err(), "no Swift helper at {}", path.display());
            eprintln!("Skipped: no Swift helper at {}", path.display());
            return;
        }
        let (mut p, clip) = one_clip();
        let blur = looks::add_effect(&mut p, &EFFECT_KINDS[1], clip).unwrap();
        let blur_m = looks::add_effect(&mut p, &EFFECT_KINDS[0], clip).unwrap();
        looks::set_effect_keyframing(&mut p, true, "radius", blur, clip, secs(1.0)).unwrap();
        looks::set_effect_parameter(&mut p, "radius", blur, clip, 42.5, Some(secs(2.0))).unwrap();
        looks::set_effect_keyframe_easing(&mut p, Easing::EaseOut, "radius", blur, clip, secs(1.0)).unwrap();
        looks::set_effect_enabled(&mut p, blur_m, clip, false).unwrap();
        looks::set_keyframe(&mut p, ClipProperty::Rotation, clip, secs(1.0), 45.0, Easing::Hold).unwrap();
        looks::set_keyframe(&mut p, ClipProperty::Opacity, clip, secs(2.0), 0.5, Easing::EaseInOut).unwrap();
        let title = looks::add_title(&mut p, secs(0.5)).unwrap();
        let mut content = p.clip(title).unwrap().title.clone().unwrap();
        content["text"] = json!("Two\nlines");
        content["fontName"] = json!("Georgia");
        content["alignment"] = json!("trailing");
        content["background"] = looks::rgba_value([0.1, 0.2, 0.3, 0.8]);
        content["animation"] = json!({"inStyle": "slideUp", "outStyle": "slideDown", "inDuration": Time::seconds(0.5).0, "outDuration": Time::seconds(0.25).0});
        looks::set_title(&mut p, title, &content).unwrap();

        let mut child = std::process::Command::new(&path).stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).spawn().unwrap();
        let mut input = child.stdin.take().unwrap();
        let mut output = BufReader::new(child.stdout.take().unwrap());
        let mut send = |request: serde_json::Value| -> serde_json::Value {
            writeln!(input, "{request}").unwrap();
            input.flush().unwrap();
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            serde_json::from_str(&line).unwrap()
        };
        let opened = send(json!({"op": "open", "file": p.encode()}));
        assert_eq!(opened["ok"], json!(true), "Swift couldn't open it: {opened}");
        let problems = send(json!({"op": "problems"}));
        assert_eq!(problems["ok"], json!(true), "Swift finds problems: {problems}");
        let saved = send(json!({"op": "save"}));
        let back: serde_json::Value = serde_json::from_str(saved["file"].as_str().unwrap()).unwrap();
        drop(input);
        let _ = child.wait();

        // Numbers compare as numbers (Swift writes 10 where Rust writes 10.0).
        fn same(a: &serde_json::Value, b: &serde_json::Value) -> bool {
            use serde_json::Value::*;
            match (a, b) {
                (Number(x), Number(y)) => x.as_f64() == y.as_f64(),
                (Array(x), Array(y)) => x.len() == y.len() && x.iter().zip(y).all(|(a, b)| same(a, b)),
                (Object(x), Object(y)) => x.len() == y.len() && x.iter().all(|(k, v)| y.get(k).is_some_and(|w| same(v, w))),
                _ => a == b,
            }
        }
        let find = |project: &serde_json::Value, id: Id| -> serde_json::Value {
            project["tracks"].as_array().unwrap().iter().flat_map(|t| t["clips"].as_array().unwrap().iter())
                .find(|c| c["id"] == json!(id.to_string())).cloned().unwrap()
        };
        let ours: serde_json::Value = serde_json::from_str(&p.encode()).unwrap();
        let (mine, theirs) = (find(&ours, clip), find(&back, clip));
        assert!(same(&mine["effects"], &theirs["effects"]), "effects:\n{}\n{}", mine["effects"], theirs["effects"]);
        assert!(same(&mine["keyframes"], &theirs["keyframes"]), "keyframes:\n{}\n{}", mine["keyframes"], theirs["keyframes"]);
        // Swift fills in the title's other settings with their defaults; every one we wrote comes back as it was.
        let (mine, theirs) = (find(&ours, title)["title"].clone(), find(&back, title)["title"].clone());
        for (key, value) in mine.as_object().unwrap() {
            assert!(same(value, &theirs[key]), "title {key}: {value} became {}", theirs[key]);
        }
    }

}
