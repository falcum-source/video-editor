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
    /// The nested sequences opened for editing (compound clips), outermost first; empty on the main timeline, and
    /// where the playhead was on each timeline left. As the iPad's `timelinePath`.
    sequence_path: Vec<Id>,
    sequence_times: Vec<Time>,
    /// Inside a nested sequence, the timeline being edited: a view of the project whose `tracks` are that
    /// sequence's (`Project::focused`), made again after every change.
    view: Option<Project>,
}

impl Editor {
    pub fn new(folder: PathBuf, project: Project, audio: AudioPlayer, waker: Waker) -> Editor {
        let (imports_tx, imports_rx) = crossbeam_channel::unbounded();
        let saver = Saver::start(folder.clone(), waker.clone());
        Editor {
            history: History::new(project), folder, selection: None, playhead: Time::ZERO, playing: false, audio,
            sound_given: vec![], message: None, unsaved_since: None, saver, imports_tx, imports_rx, importing: 0,
            waiting_media: vec![], drag_origin: None, waker, sequence_path: vec![], sequence_times: vec![], view: None,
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

    /// The timeline being edited: the whole project, or inside a nested sequence a view of it whose `tracks` are
    /// that sequence's. Every edit goes through it (`edit`).
    pub fn project(&self) -> &Project { self.view.as_ref().unwrap_or_else(|| self.history.project()) }
    /// The whole project, as it is saved and exported.
    pub fn root_project(&self) -> &Project { self.history.project() }
    pub fn playhead(&self) -> Time { self.playhead }
    pub fn is_playing(&self) -> bool { self.playing }
    pub fn is_dragging(&self) -> bool { self.history.is_dragging() }
    pub fn importing(&self) -> usize { self.importing }
    pub fn undo_name(&self) -> Option<&str> { self.history.undo_name() }
    pub fn redo_name(&self) -> Option<&str> { self.history.redo_name() }
    pub fn can_undo(&self) -> bool { self.history.can_undo() }
    pub fn can_redo(&self) -> bool { self.history.can_redo() }
    /// The sound meters (dBFS per channel, loudness, each track): silent while stopped.
    pub fn meters(&self) -> media::AudioLevels { if self.playing { self.audio.meters() } else { media::AudioLevels::silent() } }
    /// Where the project's media files are kept (a voice-over is recorded straight into it).
    pub fn media_folder(&self) -> PathBuf { store::media_folder(&self.folder) }
    pub fn selected_clip(&self) -> Option<&editor_core::Clip> { self.selection.and_then(|id| self.project().clip(id)) }
    pub fn media_path(&self, item: &MediaItem) -> PathBuf { store::media_folder(&self.folder).join(&item.file_name) }

    pub fn message(&self) -> Option<&Message> {
        self.message.as_ref().filter(|m| m.shown_at.elapsed() < MESSAGE_TIME)
    }
    pub fn show_message(&mut self, text: impl Into<String>) {
        self.message = Some(Message { text: text.into(), shown_at: Instant::now() });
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

    /// A title at the playhead, as the iPad's "Add title": placed, then selected.
    pub fn add_title(&mut self) {
        let at = self.playhead;
        let mut made = None;
        if self.edit("Add title", |p| looks::add_title(p, at).map(|id| made = Some(id))) {
            self.selection = made;
        } else {
            self.show_message("Couldn't add a title here.");
        }
    }

    /// A finished voice-over onto the timeline where recording began, as the iPad's: a new sound item named
    /// "Voice-over N", on the first unlocked audio track that is free there (a new one when none is), one undo
    /// step. If it can't be placed its file is deleted. Gives whether it was placed.
    pub fn place_voice_over(&mut self, recording: &media::recording::Recording, start: Time) -> bool {
        let open = self.open_sequence();
        let placed = perform(&mut self.history, open, "Record voice-over", |p| place_voice_over(p, recording, start));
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
        if !self.sequence_path.is_empty() { self.refresh_view(); }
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

// MARK: Effects, keyframes and titles

/// Effects, keyframes and titles as the iPad app keeps them (Effects.swift, Keyframes.swift, Looks.swift and
/// TitleAnimation.swift in Core/Sources/EditorCore). The core keeps these parts of a clip as the JSON it read, so the
/// rules here read and write that JSON in exactly the shape Swift writes: the same keys, the same names. Each one
/// changes the project in place, for `Editor::edit` or `Editor::drag_update`, so it is one undo step.
pub mod looks {
    use editor_core::{Clip, Easing, EditError, Id, MediaItem, MediaKind, PlaceMode, Project, Time, TrackKind};
    use serde::{Deserialize, Serialize};
    use serde_json::{json, Value};
    use std::collections::BTreeMap;

    type EditResult<T> = Result<T, EditError>;

    // MARK: Effect kinds

    /// One setting of an effect (EffectParameter).
    #[derive(Debug, PartialEq)]
    pub struct EffectParam {
        pub key: &'static str,
        pub title: &'static str,
        pub min: f64,
        pub max: f64,
        pub default: f64,
        /// "px" (pixels at a 1080-high frame), "°", or "" for a plain number.
        pub unit: &'static str,
    }

    impl EffectParam {
        pub fn clamp(&self, v: f64) -> f64 { v.max(self.min).min(self.max) }
    }

    /// A kind of effect (EffectKind): its name in the project file, its name to show, its settings.
    #[derive(Debug, PartialEq)]
    pub struct EffectKind {
        pub raw: &'static str,
        pub title: &'static str,
        pub params: &'static [EffectParam],
    }

    impl EffectKind {
        pub fn param(&self, key: &str) -> Option<&'static EffectParam> { self.params.iter().find(|p| p.key == key) }
    }

    const fn p(key: &'static str, title: &'static str, min: f64, max: f64, default: f64, unit: &'static str) -> EffectParam {
        EffectParam { key, title, min, max, default, unit }
    }

    /// Every effect, in Swift's order (`EffectKind.allCases`).
    pub static EFFECT_KINDS: [EffectKind; 9] = [
        // Quality: 1 the clip's own movement only, 2 also movement in the picture at 1/4 size, 3 at 1/2 size.
        EffectKind { raw: "motionBlur", title: "Motion blur", params: &[
            p("shutterAngle", "Shutter angle", 0.0, 720.0, 180.0, "°"), p("quality", "Quality", 1.0, 3.0, 2.0, "")] },
        EffectKind { raw: "gaussianBlur", title: "Blur", params: &[p("radius", "Radius", 0.0, 100.0, 10.0, "px")] },
        EffectKind { raw: "directionalBlur", title: "Directional blur", params: &[
            p("radius", "Radius", 0.0, 200.0, 20.0, "px"), p("angle", "Angle", 0.0, 360.0, 0.0, "°")] },
        EffectKind { raw: "sharpen", title: "Sharpen", params: &[p("amount", "Amount", 0.0, 2.0, 0.4, "")] },
        EffectKind { raw: "vignette", title: "Vignette", params: &[
            p("intensity", "Intensity", 0.0, 2.0, 0.8, ""), p("radius", "Radius", 0.0, 2.0, 1.0, "")] },
        EffectKind { raw: "glow", title: "Glow", params: &[
            p("intensity", "Intensity", 0.0, 2.0, 0.6, ""), p("radius", "Radius", 0.0, 100.0, 20.0, "px")] },
        // Hue 120 is green, 240 blue.
        EffectKind { raw: "chromaKey", title: "Chroma key", params: &[
            p("hue", "Key colour", 0.0, 360.0, 120.0, "°"), p("tolerance", "Tolerance", 0.0, 1.0, 0.25, ""),
            p("softness", "Softness", 0.0, 1.0, 0.1, ""), p("spill", "Spill", 0.0, 1.0, 0.5, "")] },
        EffectKind { raw: "filmGrain", title: "Film grain", params: &[
            p("amount", "Amount", 0.0, 1.0, 0.3, ""), p("size", "Size", 0.5, 4.0, 1.0, "")] },
        EffectKind { raw: "pixelate", title: "Pixelate", params: &[p("size", "Size", 1.0, 200.0, 20.0, "px")] },
    ];

    pub fn effect_kind(raw: &str) -> Option<&'static EffectKind> { EFFECT_KINDS.iter().find(|k| k.raw == raw) }

    // MARK: Keyframes and animated values

    /// A value at a moment of a clip, in the clip's SOURCE time (`Clip::source_time`), so cuts, trims and speed
    /// changes never move it off its picture.
    #[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
    pub struct Keyframe {
        pub time: Time,
        pub value: f64,
        /// How the value goes from here to the next keyframe.
        pub easing: Easing,
    }

    /// A number that may change over a clip; with no keyframes it is `value`.
    #[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
    pub struct Animatable {
        pub value: f64,
        #[serde(default)]
        pub keyframes: Vec<Keyframe>,
    }

    impl Animatable {
        pub fn constant(value: f64) -> Animatable { Animatable { value, keyframes: vec![] } }
        pub fn is_animated(&self) -> bool { !self.keyframes.is_empty() }
        pub fn value_at(&self, source: Time) -> f64 { keyframe_value(&self.keyframes, source, self.value) }
    }

    /// The share of the way from one keyframe's value to the next at a share `x` of the time between them
    /// (`Easing.progress`).
    pub fn progress(easing: Easing, x: f64) -> f64 {
        if x <= 0.0 { return 0.0; }
        if x >= 1.0 { return 1.0; }
        match easing {
            Easing::Linear => x,
            Easing::Hold => 0.0,
            Easing::EaseInOut => x * x * (3.0 - 2.0 * x),
            _ => match easing.normalized().control_points() {
                Some(c) => UnitBezier::new(c.x1, c.y1, c.x2, c.y2).y_at_x(x),
                None => x,
            },
        }
    }

    /// A cubic Bézier from (0, 0) to (1, 1), solved for y at an x as WebKit does for CSS (`UnitBezier` in Swift).
    struct UnitBezier { ax: f64, bx: f64, cx: f64, ay: f64, by: f64, cy: f64 }

    impl UnitBezier {
        fn new(x1: f64, y1: f64, x2: f64, y2: f64) -> UnitBezier {
            let cx = 3.0 * x1;
            let bx = 3.0 * (x2 - x1) - cx;
            let cy = 3.0 * y1;
            let by = 3.0 * (y2 - y1) - cy;
            UnitBezier { ax: 1.0 - cx - bx, bx, cx, ay: 1.0 - cy - by, by, cy }
        }
        fn x(&self, t: f64) -> f64 { ((self.ax * t + self.bx) * t + self.cx) * t }
        fn y(&self, t: f64) -> f64 { ((self.ay * t + self.by) * t + self.cy) * t }
        fn dx(&self, t: f64) -> f64 { (3.0 * self.ax * t + 2.0 * self.bx) * t + self.cx }
        fn t_at_x(&self, x: f64) -> f64 {
            let epsilon = 1e-12;
            let mut t = x;
            for _ in 0..8 {
                let error = self.x(t) - x;
                if error.abs() < epsilon { return t; }
                let slope = self.dx(t);
                if slope.abs() < 1e-9 { break; }
                t -= error / slope;
            }
            let (mut low, mut high) = (0.0, 1.0);
            t = t.max(low).min(high);
            for _ in 0..64 {
                let value = self.x(t);
                if (value - x).abs() < epsilon { return t; }
                if value < x { low = t } else { high = t }
                t = (low + high) / 2.0;
            }
            t
        }
        fn y_at_x(&self, x: f64) -> f64 { self.y(self.t_at_x(x)) }
    }

    /// The value at a source time: before the first keyframe its value, after the last its value, in between by
    /// the earlier one's easing; `fallback` when there are none.
    pub fn keyframe_value(keys: &[Keyframe], time: Time, fallback: f64) -> f64 {
        let (Some(first), Some(last)) = (keys.first(), keys.last()) else { return fallback };
        if time <= first.time { return first.value; }
        if time >= last.time { return last.value; }
        let i = keys.partition_point(|k| k.time <= time) - 1;
        let (a, b) = (keys[i], keys[i + 1]);
        let span = (b.time - a.time).0 as f64;
        let f = if span > 0.0 { (time - a.time).0 as f64 / span } else { 1.0 };
        if a.easing == Easing::Hold { return a.value; }
        a.value + (b.value - a.value) * progress(a.easing, f)
    }

    /// The fastest the clip plays its media, for how close two keyframes may be (`Clip.keyframeSpeed`).
    fn keyframe_speed(clip: &Clip) -> f64 { if clip.speed_ramp.is_none() { clip.speed } else { clip.speed_bounds().1 } }

    /// Keyframes closer than this in source time count as the same one: half a timeline frame.
    pub fn tolerance(project: &Project, clip: &Clip) -> Time {
        Time(project.frame().scaled(keyframe_speed(clip) / 2.0).0.max(1))
    }

    /// The clip's source time for a timeline time put on the frame grid; refused outside the clip.
    fn keyframe_time(project: &Project, clip: &Clip, time: Time) -> EditResult<Time> {
        let t = project.settings.frame_rate.snap(time);
        if t < clip.start || t > clip.end() { return Err(EditError::OutOfRange); }
        Ok(clip.source_time(t))
    }

    fn near(a: Time, b: Time, tolerance: Time) -> bool { (a - b).0.abs() < tolerance.0 }

    /// Sets the keyframe at a time: one closer than `tolerance` changes in place, else a new one is added. `easing`
    /// None keeps the old one's (linear for a new one).
    fn set_key(keys: &mut Vec<Keyframe>, time: Time, value: f64, easing: Option<Easing>, tolerance: Time) {
        let easing = easing.map(|e| e.normalized());
        if let Some(k) = keys.iter_mut().find(|k| near(k.time, time, tolerance)) {
            k.value = value;
            if let Some(e) = easing { k.easing = e; }
        } else {
            keys.push(Keyframe { time, value, easing: easing.unwrap_or(Easing::Linear) });
            keys.sort_by_key(|k| k.time);
        }
    }

    fn set_key_easing(keys: &mut [Keyframe], easing: Easing, time: Time, tolerance: Time) -> bool {
        match keys.iter_mut().find(|k| near(k.time, time, tolerance)) {
            Some(k) => { k.easing = easing.normalized(); true }
            None => false,
        }
    }

    fn remove_key(keys: &mut Vec<Keyframe>, time: Time, tolerance: Time) { keys.retain(|k| !near(k.time, time, tolerance)); }

    /// Whether a list of keyframes has one at a timeline time of a clip (within half a frame): a filled diamond.
    pub fn has_keyframe(project: &Project, keys: &[Keyframe], clip: &Clip, time: Time) -> bool {
        let t = clip.source_time(project.settings.frame_rate.snap(time));
        let tolerance = tolerance(project, clip);
        keys.iter().any(|k| near(k.time, t, tolerance))
    }

    /// Where a keyframe is on the timeline; None when a trim left it outside the clip (it still shapes the values).
    pub fn key_position(key: &Keyframe, clip: &Clip) -> Option<Time> {
        if clip.speed <= 0.0 || key.time < clip.source_start || key.time > clip.source_range().end() { return None; }
        Some(clip.start + (key.time - clip.source_start).scaled(1.0 / clip.speed))
    }

    /// The keyframes either side of the playhead (on frames, inside the clip) and the one at it.
    #[derive(Clone, Copy, Debug, Default, PartialEq)]
    pub struct Neighbours {
        pub previous: Option<Time>,
        pub current: Option<Keyframe>,
        pub next: Option<Time>,
    }

    pub fn neighbours(project: &Project, clip: &Clip, keys: &[Keyframe], time: Time) -> Neighbours {
        let rate = project.settings.frame_rate;
        let source = clip.source_time(time);
        let low = keys.partition_point(|k| k.time < source) as isize;
        let current = [low - 1, low].into_iter()
            .filter(|&i| i >= 0 && (i as usize) < keys.len())
            .find(|&i| has_keyframe(project, &keys[i as usize..=i as usize], clip, time))
            .map(|i| keys[i as usize]);
        let adjacent = |from: isize, step: isize| -> Option<Time> {
            let mut i = from;
            while i >= 0 && (i as usize) < keys.len() {
                if let Some(at) = key_position(&keys[i as usize], clip) {
                    let frame = rate.snap(at);
                    if frame != time { return Some(frame); }
                }
                i += step;
            }
            None
        };
        Neighbours { previous: adjacent(low - 1, -1), current, next: adjacent(low, 1) }
    }

    // MARK: A clip's own animated settings

    /// The clip settings that can be animated (ClipProperty).
    #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
    pub enum ClipProperty { Opacity, Volume, Scale, X, Y, Rotation }

    impl ClipProperty {
        pub const ALL: [ClipProperty; 6] =
            [ClipProperty::Opacity, ClipProperty::Volume, ClipProperty::Scale, ClipProperty::X, ClipProperty::Y, ClipProperty::Rotation];
        /// Its key in the clip's `keyframes`.
        pub fn key(self) -> &'static str {
            match self {
                ClipProperty::Opacity => "opacity", ClipProperty::Volume => "volume", ClipProperty::Scale => "scale",
                ClipProperty::X => "x", ClipProperty::Y => "y", ClipProperty::Rotation => "rotation",
            }
        }
        /// The values a keyframe can hold.
        pub fn range(self) -> (f64, f64) {
            match self {
                ClipProperty::Opacity => (0.0, 1.0),
                ClipProperty::Volume => (0.0, 4.0),
                ClipProperty::Scale => (0.01, 100.0),
                ClipProperty::X | ClipProperty::Y => (-100.0, 100.0),
                ClipProperty::Rotation => (-36_000.0, 36_000.0),
            }
        }
        fn clamp(self, v: f64) -> f64 { let (a, b) = self.range(); v.max(a).min(b) }
        /// Volume is the only one a sound clip has.
        pub fn is_picture(self) -> bool { self != ClipProperty::Volume }
    }

    /// A clip setting's keyframes (none: not animated).
    pub fn clip_keys(clip: &Clip, property: ClipProperty) -> Vec<Keyframe> {
        clip.keyframes.get(property.key()).and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default()
    }

    fn put_clip_keys(clip: &mut Clip, property: ClipProperty, keys: &[Keyframe]) {
        if !clip.keyframes.is_object() {
            clip.keyframes = json!({"opacity": [], "volume": [], "scale": [], "x": [], "y": [], "rotation": []});
        }
        clip.keyframes[property.key()] = serde_json::to_value(keys).unwrap_or(json!([]));
    }

    /// The setting without animation.
    pub fn static_value(clip: &Clip, property: ClipProperty) -> f64 {
        match property {
            ClipProperty::Opacity => clip.opacity,
            ClipProperty::Volume => clip.volume,
            ClipProperty::Scale => clip.transform.scale,
            ClipProperty::X => clip.transform.x,
            ClipProperty::Y => clip.transform.y,
            ClipProperty::Rotation => clip.transform.rotation,
        }
    }

    /// A setting at a TIMELINE time, animation applied, kept inside its range.
    pub fn clip_value(clip: &Clip, property: ClipProperty, time: Time) -> f64 {
        let keys = clip_keys(clip, property);
        let v = keyframe_value(&keys, clip.source_time(time), static_value(clip, property));
        if keys.is_empty() { v } else { property.clamp(v) }
    }

    fn unlocked(project: &Project, clip_id: Id) -> EditResult<(usize, usize)> {
        let (t, c) = project.locate(clip_id).ok_or(EditError::NoSuchClip)?;
        if project.tracks[t].locked { return Err(EditError::TrackLocked); }
        Ok((t, c))
    }

    /// Sets (adds or replaces) a keyframe of a clip setting at a timeline time, its value kept in range.
    pub fn set_keyframe(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time, value: f64, easing: Easing) -> EditResult<()> {
        let (t, c) = unlocked(project, clip_id)?;
        if property.is_picture() && project.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if !value.is_finite() { return Err(EditError::OutOfRange); }
        let clip = project.tracks[t].clips[c].clone();
        let at = keyframe_time(project, &clip, time)?;
        let mut keys = clip_keys(&clip, property);
        set_key(&mut keys, at, property.clamp(value), Some(easing), tolerance(project, &clip));
        put_clip_keys(&mut project.tracks[t].clips[c], property, &keys);
        Ok(())
    }

    /// Changes how a setting goes on from its keyframe at a timeline time, keeping its value; nothing when none.
    pub fn set_keyframe_easing(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time, easing: Easing) -> EditResult<()> {
        let (t, c) = unlocked(project, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let at = clip.source_time(project.settings.frame_rate.snap(time));
        let mut keys = clip_keys(&clip, property);
        if set_key_easing(&mut keys, easing, at, tolerance(project, &clip)) {
            put_clip_keys(&mut project.tracks[t].clips[c], property, &keys);
        }
        Ok(())
    }

    /// Removes a setting's keyframe at a timeline time, if there is one.
    pub fn remove_keyframe(project: &mut Project, property: ClipProperty, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c) = unlocked(project, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let at = clip.source_time(project.settings.frame_rate.snap(time));
        let mut keys = clip_keys(&clip, property);
        remove_key(&mut keys, at, tolerance(project, &clip));
        put_clip_keys(&mut project.tracks[t].clips[c], property, &keys);
        Ok(())
    }

    /// Stops animating a setting: it goes back to its plain value.
    pub fn clear_keyframes(project: &mut Project, property: ClipProperty, clip_id: Id) -> EditResult<()> {
        let (t, c) = unlocked(project, clip_id)?;
        put_clip_keys(&mut project.tracks[t].clips[c], property, &[]);
        Ok(())
    }

    /// A slider or typed value of a clip setting at the playhead (ClipValues.apply): without keyframes it sets the
    /// value; with keyframes it sets the keyframe at the playhead, keeping that keyframe's easing.
    pub fn set_clip_value(project: &mut Project, property: ClipProperty, clip_id: Id, value: f64, time: Time) -> EditResult<()> {
        if !value.is_finite() { return Err(EditError::OutOfRange); }
        let (t, c) = unlocked(project, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let v = property.clamp(value);
        let keys = clip_keys(&clip, property);
        if keys.is_empty() {
            return project.adjust(clip_id, |c| match property {
                ClipProperty::Scale => c.transform.scale = v,
                ClipProperty::Rotation => c.transform.rotation = v,
                ClipProperty::X => c.transform.x = v,
                ClipProperty::Y => c.transform.y = v,
                ClipProperty::Opacity => c.opacity = v,
                ClipProperty::Volume => c.volume = v,
            });
        }
        let frame = project.settings.frame_rate.snap(time);
        let easing = neighbours(project, &clip, &keys, frame).current.map_or(Easing::Linear, |k| k.easing);
        set_keyframe(project, property, clip_id, frame, v, easing)
    }

    // MARK: Effects

    /// An effect on a clip's picture (Effect). A clip's effects are applied in order, before its transform.
    #[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
    pub struct Effect {
        pub id: Id,
        pub kind: String,
        #[serde(default = "on")]
        pub enabled: bool,
        /// Every setting of its kind, nothing else.
        #[serde(default)]
        pub parameters: BTreeMap<String, Animatable>,
    }

    fn on() -> bool { true }

    impl Effect {
        /// Every setting at its default.
        pub fn new(kind: &EffectKind) -> Effect {
            Effect { id: Id::new(), kind: kind.raw.into(), enabled: true,
                parameters: kind.params.iter().map(|p| (p.key.to_string(), Animatable::constant(p.default))).collect() }
        }
        /// None for a kind from a newer iPad app.
        pub fn info(&self) -> Option<&'static EffectKind> { effect_kind(&self.kind) }
        /// As Swift reads it: a setting added later opens at its default, one no longer used is dropped.
        fn normalized(mut self) -> Effect {
            if let Some(kind) = self.info() {
                let mut old = std::mem::take(&mut self.parameters);
                self.parameters = kind.params.iter()
                    .map(|p| (p.key.to_string(), old.remove(p.key).unwrap_or(Animatable::constant(p.default))))
                    .collect();
            }
            self
        }
        /// A setting at a SOURCE time, inside its range; its default when missing.
        pub fn value(&self, key: &str, source: Time) -> f64 {
            let Some(p) = self.info().and_then(|k| k.param(key)) else { return 0.0 };
            match self.parameters.get(key).map(|a| a.value_at(source)) {
                Some(v) if v.is_finite() => p.clamp(v),
                _ => p.default,
            }
        }
        pub fn keys(&self, key: &str) -> &[Keyframe] { self.parameters.get(key).map_or(&[], |a| &a.keyframes) }
    }

    /// The clip's effects in order; None for one this app can't read (it is kept as it is).
    pub fn effects(clip: &Clip) -> Vec<Option<Effect>> {
        clip.effects.iter().map(|v| serde_json::from_value::<Effect>(v.clone()).ok()).collect()
    }

    /// Where an effect is: track, clip, index in the clip's effects, and the effect as read. Locked tracks refused.
    fn effect_at(project: &Project, effect_id: Id, clip_id: Id) -> EditResult<(usize, usize, usize, Effect)> {
        let (t, c) = unlocked(project, clip_id)?;
        project.tracks[t].clips[c].effects.iter().enumerate()
            .find_map(|(i, v)| serde_json::from_value::<Effect>(v.clone()).ok().filter(|e| e.id == effect_id).map(|e| (t, c, i, e)))
            .ok_or(EditError::OutOfRange)
    }

    fn put_effect(project: &mut Project, (t, c, i): (usize, usize, usize), effect: Effect) {
        project.tracks[t].clips[c].effects[i] = serde_json::to_value(effect.normalized()).expect("an effect always encodes");
    }

    /// Adds an effect at its defaults after the clip's other effects; only on clips that show a picture.
    pub fn add_effect(project: &mut Project, kind: &EffectKind, clip_id: Id) -> EditResult<Id> {
        let (t, c) = unlocked(project, clip_id)?;
        if project.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let effect = Effect::new(kind);
        let id = effect.id;
        project.tracks[t].clips[c].effects.push(serde_json::to_value(effect).expect("an effect always encodes"));
        Ok(id)
    }

    pub fn remove_effect(project: &mut Project, effect_id: Id, clip_id: Id) -> EditResult<()> {
        let (t, c, i, _) = effect_at(project, effect_id, clip_id)?;
        project.tracks[t].clips[c].effects.remove(i);
        Ok(())
    }

    /// Puts an effect at another place in the clip's order (kept inside the list).
    pub fn move_effect(project: &mut Project, effect_id: Id, clip_id: Id, to: usize) -> EditResult<()> {
        let (t, c, i, _) = effect_at(project, effect_id, clip_id)?;
        let list = &mut project.tracks[t].clips[c].effects;
        let effect = list.remove(i);
        let to = to.min(list.len());
        list.insert(to, effect);
        Ok(())
    }

    pub fn set_effect_enabled(project: &mut Project, effect_id: Id, clip_id: Id, enabled: bool) -> EditResult<()> {
        let (t, c, i, mut effect) = effect_at(project, effect_id, clip_id)?;
        effect.enabled = enabled;
        put_effect(project, (t, c, i), effect);
        Ok(())
    }

    /// Without keyframes: sets the value (`time` isn't needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    pub fn set_effect_parameter(project: &mut Project, key: &str, effect_id: Id, clip_id: Id, value: f64, time: Option<Time>) -> EditResult<()> {
        let (t, c, i, mut effect) = effect_at(project, effect_id, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let param = effect.info().and_then(|k| k.param(key)).filter(|_| value.is_finite()).ok_or(EditError::OutOfRange)?;
        let v = param.clamp(value);
        let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(param.default));
        if a.keyframes.is_empty() {
            a.value = v;
        } else {
            let time = time.ok_or(EditError::OutOfRange)?;
            set_key(&mut a.keyframes, keyframe_time(project, &clip, time)?, v, None, tolerance(project, &clip));
        }
        effect.parameters.insert(key.into(), a);
        put_effect(project, (t, c, i), effect);
        Ok(())
    }

    /// Turns animation of an effect setting on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    pub fn set_effect_keyframing(project: &mut Project, on: bool, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = effect_at(project, effect_id, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let param = effect.info().and_then(|k| k.param(key)).ok_or(EditError::OutOfRange)?;
        let mut a = effect.parameters.get(key).cloned().unwrap_or(Animatable::constant(param.default));
        if on == a.is_animated() { return Ok(()); }
        if on {
            a.keyframes = vec![Keyframe { time: keyframe_time(project, &clip, time)?, value: param.clamp(a.value), easing: Easing::Linear }];
        } else {
            // Turning it off works anywhere: a time outside the clip counts as its nearest end.
            let at = project.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
            a.value = effect.value(key, clip.source_time(at));
            a.keyframes.clear();
        }
        effect.parameters.insert(key.into(), a);
        put_effect(project, (t, c, i), effect);
        Ok(())
    }

    /// Changes how an effect setting goes on from its keyframe at a timeline time (if there is one there).
    pub fn set_effect_keyframe_easing(project: &mut Project, easing: Easing, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = effect_at(project, effect_id, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let Some(a) = effect.parameters.get_mut(key) else { return Err(EditError::OutOfRange) };
        let at = clip.source_time(project.settings.frame_rate.snap(time));
        if !set_key_easing(&mut a.keyframes, easing, at, tolerance(project, &clip)) { return Ok(()); }
        put_effect(project, (t, c, i), effect);
        Ok(())
    }

    /// Removes an effect setting's keyframe at a timeline time, if there is one. The last one going turns
    /// animation off at its value.
    pub fn remove_effect_keyframe(project: &mut Project, key: &str, effect_id: Id, clip_id: Id, time: Time) -> EditResult<()> {
        let (t, c, i, mut effect) = effect_at(project, effect_id, clip_id)?;
        let clip = project.tracks[t].clips[c].clone();
        let tolerance = tolerance(project, &clip);
        let at = clip.source_time(project.settings.frame_rate.snap(time));
        let Some(a) = effect.parameters.get_mut(key) else { return Err(EditError::OutOfRange) };
        let last = if a.keyframes.len() == 1 { Some(a.keyframes[0].value) } else { None };
        remove_key(&mut a.keyframes, at, tolerance);
        if let (true, Some(last)) = (a.keyframes.is_empty(), last) { a.value = last; }
        put_effect(project, (t, c, i), effect);
        Ok(())
    }

    /// Every timeline time a clip has a keyframe at (its settings, effects and masks), for the diamonds drawn on
    /// it, in order.
    pub fn keyframe_times(clip: &Clip) -> Vec<Time> {
        let mut keys: Vec<Keyframe> = ClipProperty::ALL.iter().flat_map(|&p| clip_keys(clip, p)).collect();
        for effect in effects(clip).into_iter().flatten() {
            keys.extend(effect.parameters.values().flat_map(|a| a.keyframes.iter().copied()));
        }
        // Masks keep each number as an animatable value of its own.
        for mask in &clip.masks {
            let Some(fields) = mask.as_object() else { continue };
            for v in fields.values() {
                if let Some(list) = v.get("keyframes").and_then(|k| serde_json::from_value::<Vec<Keyframe>>(k.clone()).ok()) {
                    keys.extend(list);
                }
            }
        }
        let mut times: Vec<Time> = keys.iter().filter_map(|k| key_position(k, clip)).collect();
        times.sort();
        times.dedup();
        times
    }

    // MARK: Titles

    /// Fonts offered for titles on Windows: the name to show and the PostScript name saved (`fontName`). A device
    /// without the font uses its own system font.
    pub const TITLE_FONTS: [(&str, &str); 6] = [
        ("Segoe UI", "SegoeUI"), ("Arial", "ArialMT"), ("Georgia", "Georgia"), ("Impact", "Impact"),
        ("Consolas", "Consolas"), ("Times New Roman", "TimesNewRomanPSMT"),
    ];

    /// How a title comes in (TextAnimationStyle): the saved name and the name to show.
    pub const IN_STYLES: [(&str, &str); 10] = [
        ("none", "None"), ("fade", "Fade"), ("pop", "Pop"), ("scaleUp", "Scale up"), ("slideUp", "Slide up"),
        ("bounce", "Bounce"), ("typewriter", "Typewriter"), ("wordPop", "Word pop"), ("karaoke", "Karaoke"), ("punch", "Punch"),
    ];
    /// How a title goes out (TextOutStyle).
    pub const OUT_STYLES: [(&str, &str); 4] = [("none", "None"), ("fade", "Fade"), ("pop", "Pop"), ("slideDown", "Slide down")];
    /// A new title animation's times (TitleAnimation's defaults).
    pub const IN_DURATION: f64 = 0.3;
    pub const OUT_DURATION: f64 = 0.2;

    /// A title's media name: its first line (40 characters at most), or "Title".
    pub fn title_name(text: &str) -> String {
        match text.lines().find(|l| !l.is_empty()) {
            Some(line) => line.chars().take(40).collect(),
            None => "Title".into(),
        }
    }

    /// Adds a title at a time, as the iPad's "Add title" does: on the topmost unlocked video track above the first
    /// (a new video track when there is none), five seconds long. Gives the new clip.
    pub fn add_title(project: &mut Project, at: Time) -> EditResult<Id> {
        let videos: Vec<&editor_core::Track> = project.tracks.iter().filter(|t| t.kind == TrackKind::Video).collect();
        let track = match videos.iter().skip(1).rev().find(|t| !t.locked) {
            Some(t) => t.id,
            None => project.add_track(TrackKind::Video),
        };
        let content = editor_core::title::default_title("Title");
        let item = MediaItem {
            id: Id::new(), name: title_name("Title"), kind: MediaKind::Title, file_name: String::new(), duration: Time::ZERO,
            width: 0, height: 0, frame_rate: None, has_audio: false, extra: Default::default(),
        };
        let media = item.id;
        project.media.push(item);
        let clip = project.insert(media, track, at.max(Time::ZERO), PlaceMode::NearestFree, false)?;
        let (t, c) = project.locate(clip.id).ok_or(EditError::NoSuchClip)?;
        project.tracks[t].clips[c].title = Some(content);
        Ok(clip.id)
    }

    /// Changes the words or look of a title clip; numbers and colours are kept in range.
    pub fn set_title(project: &mut Project, clip_id: Id, content: &Value) -> EditResult<()> {
        let (t, c) = unlocked(project, clip_id)?;
        let media = project.tracks[t].clips[c].media_id;
        if project.media_item(media).map(|m| m.kind) != Some(MediaKind::Title) { return Err(EditError::WrongTrackKind); }
        let content = clamped_title(content);
        let name = title_name(content.get("text").and_then(|v| v.as_str()).unwrap_or(""));
        project.tracks[t].clips[c].title = Some(content);
        if let Some(m) = project.media.iter_mut().find(|m| m.id == media) { m.name = name; }
        Ok(())
    }

    fn clamped_title(content: &Value) -> Value {
        let mut t = content.clone();
        let Some(obj) = t.as_object_mut() else { return editor_core::title::default_title("Title") };
        let num = |v: Option<&Value>, low: f64, high: f64, normal: f64| -> f64 {
            v.and_then(|v| v.as_f64()).filter(|v| v.is_finite()).map_or(normal, |v| v.max(low).min(high))
        };
        obj.insert("size".into(), json!(num(obj.get("size"), 0.01, 1.0, 0.08)));
        for key in ["color", "background", "outline", "shadow", "highlight", "highlightBackground", "emphasisColor"] {
            let Some(colour) = obj.get_mut(key).and_then(|v| v.as_object_mut()) else { continue };
            for part in ["red", "green", "blue", "alpha"] {
                let v = num(colour.get(part), 0.0, 1.0, 0.0);
                colour.insert(part.into(), json!(v));
            }
        }
        if let Some(a) = obj.get_mut("animation").and_then(|v| v.as_object_mut()) {
            let ten = (10 * Time::PER_SECOND) as f64;
            for key in ["inDuration", "outDuration"] {
                if let Some(v) = a.get(key).and_then(|v| v.as_i64()) { a.insert(key.into(), json!(v.clamp(0, ten as i64))); }
            }
        }
        t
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
        let a = content.get("animation");
        let get = |k: &str| a.and_then(|a| a.get(k)).cloned();
        json!({
            "inStyle": get("inStyle").unwrap_or(json!("none")),
            "outStyle": get("outStyle").unwrap_or(json!("none")),
            "inDuration": get("inDuration").unwrap_or(json!(Time::seconds(IN_DURATION))),
            "outDuration": get("outDuration").unwrap_or(json!(Time::seconds(OUT_DURATION))),
        })
    }
}

/// The voice-over's media item and clip, in one change of the project (see `Editor::place_voice_over`). Gives the clip.
fn place_voice_over(project: &mut Project, recording: &media::recording::Recording, start: Time) -> Result<Id, EditError> {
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
    let free = project.tracks.iter()
        .find(|t| t.kind == TrackKind::Audio && !t.locked && !t.clips.iter().any(|c| c.range().overlaps(&range)))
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
    Ok(MediaItem {
        id: Id::new(), name, kind: probe.kind, file_name, duration: probe.duration, width: probe.width,
        height: probe.height, frame_rate: probe.frame_rate, has_audio: probe.has_audio, extra: Default::default() })
}

/// What the sound player plays: every heard clip with its loudness, track mix and effects (see
/// `media::sound_clips`).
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

pub fn sound_clips(project: &Project, media_folder: &Path) -> Vec<SoundClip> { media::sound_clips(project, media_folder) }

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
        assert!(e.place_voice_over(&first, Time::seconds(1.0)));
        assert_eq!(tracks(&e), before + 1);
        let clip = e.project().tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == first.id).unwrap().clone();
        assert_eq!(clip.start, Time::seconds(1.0));
        assert_eq!(clip.duration, e.project().settings.frame_rate.floor(Time::seconds(2.51)));
        assert_eq!(e.project().media_item(first.id).unwrap().name, "Voice-over 1");
        assert_eq!(e.undo_name(), Some("Record voice-over"));

        // After the music ends A1 is free: the next one goes there, named one more than the highest.
        let second = recording(1.0);
        assert!(e.place_voice_over(&second, Time::seconds(12.0)));
        assert_eq!(tracks(&e), before + 1);
        let on_a1 = e.project().track(a1).unwrap().clips.iter().any(|c| c.media_id == second.id);
        assert!(on_a1);
        assert_eq!(e.project().media_item(second.id).unwrap().name, "Voice-over 2");
        assert!(e.project().problems().is_empty());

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
        looks::set_effect_enabled(&mut p, id, clip, true).unwrap();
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
