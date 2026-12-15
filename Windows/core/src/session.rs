//! The same JSON requests as the Swift `EditorSession` (Core/Sources/EditorSession), answered by the Rust rules.
//! Used by tests/agrees_with_swift.rs to send the same edits to both and compare what comes out.

use crate::model::*;
use crate::time::Time;
use crate::{EditError, EffectPreset, History, MulticamSync, PlaceMode, SourceEditMode};
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Request {
    id: Option<i64>,
    op: String,
    name: Option<String>,
    file: Option<String>,
    media: Option<Vec<MediaItem>>,
    #[serde(rename = "mediaID")]
    media_id: Option<Id>,
    #[serde(rename = "clipID")]
    clip_id: Option<Id>,
    #[serde(rename = "trackID")]
    track_id: Option<Id>,
    #[serde(rename = "markerID")]
    marker_id: Option<Id>,
    time: Option<Time>,
    start: Option<Time>,
    tolerance: Option<Time>,
    extra: Option<Vec<Time>>,
    ripple: Option<bool>,
    mode: Option<String>,
    speed: Option<f64>,
    clip: Option<Clip>,
    kind: Option<TrackKind>,
    muted: Option<bool>,
    hidden: Option<bool>,
    locked: Option<bool>,
    by: Option<i64>,
    color: Option<MarkerColor>,
    transition: Option<Transition>,
    keys: Option<Vec<SpeedKey>>,
    preset: Option<SpeedRampPreset>,
    reversed: Option<bool>,
    quality: Option<SlowMotionQuality>,
    duration: Option<Time>,
    offset: Option<Time>,
    source_start: Option<Time>,
    #[serde(rename = "trackIDs")]
    track_ids: Option<Vec<Id>>,
    #[serde(rename = "videoTrackID")]
    video_track_id: Option<Id>,
    #[serde(rename = "audioTrackID")]
    audio_track_id: Option<Id>,
    fit_to_fill: Option<bool>,
    #[serde(rename = "clipIDs")]
    clip_ids: Option<Vec<Id>>,
    #[serde(rename = "sequenceID")]
    sequence_id: Option<Id>,
    #[serde(rename = "mediaIDs")]
    media_ids: Option<Vec<Id>>,
    sync: Option<String>,
    times: Option<Vec<Time>>,
    angle: Option<i64>,
    follows_video: Option<bool>,
    volume: Option<f64>,
    pan: Option<f64>,
    solo: Option<bool>,
    exclusive: Option<bool>,
    decibels: Option<f64>,
    effect_preset: Option<String>,
}

pub struct Session {
    history: History,
    /// The nested sequence being edited (`openSequence`): edits work on its tracks, as in the iPad app.
    open: Option<Id>,
}

impl Default for Session { fn default() -> Self { Session { history: History::new(Project::new("Untitled")), open: None } } }

const MISSING: &str = "A value the request needs is missing.";

fn need<T>(v: Option<T>) -> Result<T, String> { v.ok_or_else(|| MISSING.to_string()) }
fn edit<T>(r: Result<T, EditError>) -> Result<T, String> { r.map_err(|e| e.to_string()) }

/// What edits work on: the open nested sequence's tracks in place of the timeline's, or the project.
fn view(h: &History, open: Option<Id>) -> Project {
    open.and_then(|id| h.project().focused(id)).unwrap_or_else(|| h.project().clone())
}

/// One undo step, made inside the open nested sequence when there is one.
fn perform<T>(h: &mut History, open: Option<Id>, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>)
    -> Result<T, EditError> {
    let Some(open) = open else { return h.perform(name, change) };
    h.perform(name, |root| {
        let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
        let result = change(&mut inside)?;
        root.absorb(inside);
        Ok(result)
    })
}

fn place_mode(name: Option<&str>) -> Result<PlaceMode, String> {
    match name {
        None | Some("nearestFree") => Ok(PlaceMode::NearestFree),
        Some("ripple") => Ok(PlaceMode::Ripple),
        Some("overwrite") => Ok(PlaceMode::Overwrite),
        Some(m) => Err(format!("Unknown request: mode {m}")),
    }
}

impl Session {
    pub fn project(&self) -> &Project { self.history.project() }

    /// One request line in, one answer line out.
    pub fn handle(&mut self, line: &str) -> String {
        let request: Request = match serde_json::from_str(line) {
            Ok(r) => r,
            Err(e) => return json!({"ok": false, "error": format!("Unreadable request: {e}")}).to_string(),
        };
        let id = request.id;
        let mut answer = match self.run(request) {
            Ok(v) => v,
            Err(e) => json!({"ok": false, "error": e}),
        };
        if let Some(id) = id { answer["id"] = json!(id); }
        answer.to_string()
    }

    fn run(&mut self, r: Request) -> Result<Value, String> {
        let mut out = json!({"ok": true});
        let mut changes = true;
        let open = self.open;
        let h = &mut self.history;
        match r.op.as_str() {
            "state" => {}
            "new" => { self.history = History::new(Project::new(r.name.as_deref().unwrap_or("Untitled"))); self.open = None; }
            "open" => { self.history = History::new(Project::decode(&need(r.file)?)?); self.open = None; }
            "save" => { out["file"] = json!(h.project().encode()); changes = false; }
            "addMedia" => {
                let items = need(r.media)?;
                let place = r.time;
                perform(h, open, "Add media", |p| {
                    p.media.extend(items.iter().cloned());
                    if let Some(t) = place { p.place_all(&items, t); }
                    Ok(())
                }).ok();
            }
            "place" => {
                let (id, time) = (need(r.media_id)?, need(r.time)?);
                let clip = perform(h, open, "Add clip", |p| {
                    let item = p.media_item(id).cloned().ok_or(EditError::NoSuchMedia)?;
                    let track = p.track_for(item.kind).ok_or(EditError::TrackLocked)?;
                    p.match_first_video(&item);
                    p.insert(id, track, time, PlaceMode::NearestFree, true)
                });
                out["clipID"] = json!(edit(clip)?.id);
            }
            "move" => {
                let mode = place_mode(r.mode.as_deref())?;
                let (c, t, s) = (need(r.clip_id)?, need(r.track_id)?, need(r.start)?);
                out["clipID"] = json!(edit(perform(h, open, "Move", |p| p.move_clip(c, t, s, mode)))?.id);
            }
            "trimStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Trim", |p| p.trim_start(c, t)))?; }
            "trimEnd" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                let ripple = r.ripple.unwrap_or(false);
                edit(perform(h, open, "Trim", |p| p.trim_end(c, t, ripple)))?;
            }
            "split" => {
                let cut = h.project().settings.frame_rate.snap(need(r.time)?);
                let inside = r.clip_id.and_then(|id| view(h, open).clip(id).cloned()).filter(|c| cut > c.start && cut < c.end()).map(|c| c.id);
                if let Some(id) = inside {
                    out["clipID"] = json!(edit(perform(h, open, "Split", |p| p.split(id, cut)))?.1);
                } else {
                    perform(h, open, "Split", |p| { p.split_all(cut); Ok(()) }).ok();
                }
            }
            "remove" => {
                let ripple = r.ripple.unwrap_or(false);
                let c = need(r.clip_id)?;
                edit(perform(h, open, if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove(c, ripple)))?;
            }
            "duplicate" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(perform(h, open, "Duplicate", |p| p.duplicate(c)))?.id); }
            "detachAudio" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(perform(h, open, "Detach audio", |p| p.detach_audio(c)))?.id); }
            "unlink" => { let c = need(r.clip_id)?; edit(perform(h, open, "Unlink", |p| p.unlink(c)))?; }
            "setSpeed" => {
                let (c, s) = (need(r.clip_id)?, need(r.speed)?);
                if !s.is_finite() { return Err(EditError::OutOfRange.to_string()); }
                edit(perform(h, open, "Change speed", |p| p.set_speed(c, s)))?;
            }
            "setClip" => {
                let new = need(r.clip)?;
                let name = r.name.unwrap_or_else(|| "Adjust".into());
                edit(perform(h, open, &name, |p| p.adjust(new.id, |c| *c = new.clone())))?;
            }
            "setTransition" => {
                let c = need(r.clip_id)?;
                let name = if r.transition.is_none() { "Remove transition" } else { "Transition" };
                edit(perform(h, open, name, |p| p.set_transition(c, r.transition)))?;
            }
            "addTrack" => {
                let kind = need(r.kind)?;
                perform(h, open, if kind == TrackKind::Video { "Add video track" } else { "Add audio track" }, |p| { p.add_track(kind); Ok(()) }).ok();
            }
            "removeTrack" => { let t = need(r.track_id)?; edit(perform(h, open, "Remove track", |p| p.remove_track(t)))?; }
            "moveTrack" => { let (t, by) = (need(r.track_id)?, need(r.by)?); edit(perform(h, open, "Move track", |p| p.move_track(t, by)))?; }
            "setTrack" => {
                let id = need(r.track_id)?;
                let i = view(h, open).tracks.iter().position(|t| t.id == id).ok_or(EditError::NoSuchTrack.to_string())?;
                perform(h, open, "Track", |p| {
                    let t = &mut p.tracks[i];
                    if let Some(v) = r.muted { t.muted = v }
                    if let Some(v) = r.hidden { t.hidden = v }
                    if let Some(v) = r.locked { t.locked = v }
                    if let Some(n) = r.name.filter(|n| !n.is_empty()) { t.name = n }
                    Ok(())
                }).ok();
            }
            "addMarker" => {
                let time = need(r.time)?;
                let name = r.name.unwrap_or_default();
                let color = r.color.unwrap_or(MarkerColor::Blue);
                perform(h, open, "Add marker", |p| { p.add_marker(time, &name, color); Ok(()) }).ok();
            }
            "updateMarker" => {
                let id = need(r.marker_id)?;
                perform(h, open, "Marker", |p| {
                    p.update_marker(id, |m| {
                        if let Some(n) = r.name { m.name = n }
                        if let Some(c) = r.color { m.color = c }
                        if let Some(t) = r.time { m.time = t }
                    });
                    Ok(())
                }).ok();
            }
            "removeMarker" => { let id = need(r.marker_id)?; perform(h, open, "Delete marker", |p| { p.remove_marker(id); Ok(()) }).ok(); }

            // Time remapping.
            "setSpeedRamp" => {
                let (c, keys) = (need(r.clip_id)?, need(r.keys)?);
                edit(perform(h, open, if keys.is_empty() { "Remove speed ramp" } else { "Speed ramp" }, |p| p.set_speed_ramp(c, &keys)))?;
            }
            "clearSpeedRamp" => { let c = need(r.clip_id)?; edit(perform(h, open, "Remove speed ramp", |p| p.clear_speed_ramp(c)))?; }
            "speedRampPreset" => {
                let (c, preset) = (need(r.clip_id)?, need(r.preset)?);
                edit(perform(h, open, preset.title(), |p| p.apply_speed_ramp_preset(preset, c, r.time)))?;
            }
            "setReversed" => {
                let (c, on) = (need(r.clip_id)?, need(r.reversed)?);
                edit(perform(h, open, if on { "Reverse" } else { "Play forwards" }, |p| p.set_reversed(c, on)))?;
            }
            "setSlowMotionQuality" => {
                let (c, q) = (need(r.clip_id)?, need(r.quality)?);
                edit(perform(h, open, "Slow motion", |p| p.set_slow_motion_quality(c, q)))?;
            }
            "freezeFrame" => {
                let (time, duration) = (need(r.time)?, need(r.duration)?);
                out["clipID"] = json!(edit(perform(h, open, "Freeze frame", |p| p.freeze_frame(time, duration, r.clip_id)))?.id);
            }

            // Trim tools.
            "roll" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Roll edit", |p| p.roll(c, t)))?; }
            "slip" => {
                let c = need(r.clip_id)?;
                match (r.offset, r.source_start) {
                    (Some(o), _) => edit(perform(h, open, "Slip", |p| p.slip(c, o)))?,
                    (None, s) => { let s = need(s)?; edit(perform(h, open, "Slip", |p| p.slip_to_source_start(c, s)))? }
                };
            }
            "slide" => {
                let c = need(r.clip_id)?;
                match (r.offset, r.start) {
                    (Some(o), _) => edit(perform(h, open, "Slide", |p| p.slide(c, o)))?,
                    (None, s) => { let s = need(s)?; edit(perform(h, open, "Slide", |p| p.slide_to_start(c, s)))? }
                };
            }
            "rippleTrimStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Ripple trim", |p| p.ripple_trim_start(c, t)))?; }
            "rippleTrimEnd" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(perform(h, open, "Ripple trim", |p| p.ripple_trim_end(c, t)))?; }

            // In and out marks.
            "setInPoint" => { perform(h, open, "Mark in", |p| { p.set_in_point(r.time); Ok(()) }).ok(); }
            "setOutPoint" => { perform(h, open, "Mark out", |p| { p.set_out_point(r.time); Ok(()) }).ok(); }
            "clearInOut" => { perform(h, open, "Clear in and out", |p| { p.clear_in_out(); Ok(()) }).ok(); }
            "markClip" => { let c = need(r.clip_id)?; edit(perform(h, open, "Mark clip", |p| p.mark_clip(c)))?; }
            "lift" => { let ts = r.track_ids; edit(perform(h, open, "Lift", |p| p.lift(ts.as_deref())))?; }
            "extract" => { let ts = r.track_ids; edit(perform(h, open, "Extract", |p| p.extract(ts.as_deref())))?; }
            "setSourceIn" => { let m = need(r.media_id)?; edit(perform(h, open, "Mark source in", |p| p.set_source_in(m, r.time)))?; }
            "setSourceOut" => { let m = need(r.media_id)?; edit(perform(h, open, "Mark source out", |p| p.set_source_out(m, r.time)))?; }
            "clearSourceMarks" => {
                let m = need(r.media_id)?;
                perform(h, open, "Clear source marks", |p| { p.clear_source_marks(m); Ok(()) }).ok();
            }
            "sourceEdit" => {
                // A three-point edit: insert, overwrite or fit to fill. An empty project takes the video's rate and
                // size first, as when media is placed.
                let m = need(r.media_id)?;
                let mode = match r.mode.as_deref() {
                    None | Some("insert") => SourceEditMode::Insert,
                    Some("overwrite") => SourceEditMode::Overwrite,
                    Some(other) => return Err(format!("Unknown request: mode {other}")),
                };
                let fit = r.fit_to_fill.unwrap_or(false);
                let playhead = r.time.unwrap_or(Time::ZERO);
                let name = if fit { "Fit to fill" } else { mode.title() };
                let placed = edit(perform(h, open, name, |p| {
                    if let Some(item) = p.media_item(m).cloned() { p.match_first_video(&item); }
                    p.source_edit(m, mode, playhead, r.video_track_id, r.audio_track_id, fit)
                }))?;
                if let Some(first) = placed.first() { out["clipID"] = json!(first.id); }
            }

            // Nested sequences, adjustment layers and multicam (nesting.rs, multicam.rs).
            "openSequence" => {
                let id = need(r.sequence_id)?;
                if h.project().nested_sequence(id).is_none() { return Err(EditError::NoSuchSequence.to_string()); }
                self.open = Some(id);
            }
            "closeSequence" => self.open = None,
            "insertAdjustmentLayer" => {
                let mode = place_mode(r.mode.as_deref())?;
                let (time, track) = (need(r.time)?, need(r.track_id)?);
                let duration = r.duration.unwrap_or(Project::STILL_DURATION);
                out["clipID"] = json!(edit(perform(h, open, "Add adjustment layer", |p| p.insert_adjustment_layer(time, duration, track, mode)))?.id);
            }
            "nest" => {
                let ids = need(r.clip_ids)?;
                out["clipID"] = json!(edit(perform(h, open, "Nest", |p| p.nest(&ids, r.name.as_deref())))?);
            }
            "unnest" => {
                let c = need(r.clip_id)?;
                if let Some(first) = edit(perform(h, open, "Unnest", |p| p.unnest(c)))?.first() { out["clipID"] = json!(first); }
            }
            "createMulticam" => {
                let ids = need(r.media_ids)?;
                let sync = match r.sync.as_deref() {
                    None | Some("start") => MulticamSync::Start,
                    Some("timecode") => MulticamSync::Timecode(need(r.times)?),
                    Some("syncPoints") => MulticamSync::SyncPoints(need(r.times)?),
                    Some(other) => return Err(format!("Unknown request: sync {other}")),
                };
                out["sequenceID"] = json!(edit(perform(h, open, "Create multicam", |p| p.create_multicam(&ids, &sync, r.name.as_deref())))?);
            }
            "switchAngle" => {
                let (c, angle, time) = (need(r.clip_id)?, need(r.angle)?, need(r.time)?);
                out["clipID"] = json!(edit(perform(h, open, "Switch angle", |p| p.switch_angle(c, angle, time)))?);
            }
            "setMulticamAudio" => {
                let (id, angle) = (need(r.sequence_id)?, need(r.angle)?);
                let follows = r.follows_video.unwrap_or(false);
                edit(perform(h, open, "Multicam sound", |p| p.set_multicam_audio(id, angle, follows)))?;
            }

            // Effect presets (effects.rs).
            "applyEffectPreset" => {
                let preset = EffectPreset::built_in_named(&need(r.effect_preset)?).ok_or(EditError::OutOfRange.to_string())?;
                let c = need(r.clip_id)?;
                let time = r.time.unwrap_or(Time::ZERO);
                edit(perform(h, open, preset.name, |p| p.apply_effect_preset(&preset, c, time)))?;
            }

            // The mixer (mixer.rs).
            "setTrackVolume" => {
                let (t, v) = (need(r.track_id)?, need(r.volume)?);
                edit(perform(h, open, "Track volume", |p| p.set_track_volume(t, v)))?;
            }
            "setTrackPan" => { let (t, v) = (need(r.track_id)?, need(r.pan)?); edit(perform(h, open, "Pan", |p| p.set_track_pan(t, v)))?; }
            "setTrackMuted" => {
                let (t, m) = (need(r.track_id)?, need(r.muted)?);
                edit(perform(h, open, if m { "Mute track" } else { "Unmute track" }, |p| p.set_track_muted(t, m)))?;
            }
            "setTrackSolo" => {
                let (t, solo) = (need(r.track_id)?, need(r.solo)?);
                let exclusive = r.exclusive.unwrap_or(false);
                edit(perform(h, open, if solo { "Solo track" } else { "Unsolo track" }, |p| p.set_track_solo(t, solo, exclusive)))?;
            }
            "setMasterVolume" => { let v = need(r.volume)?; edit(perform(h, open, "Master volume", |p| p.set_master_volume(v)))?; }
            "changeClipGain" => {
                let (c, db) = (need(r.clip_id)?, need(r.decibels)?);
                edit(perform(h, open, "Clip gain", |p| p.change_clip_gain(c, db)))?;
            }

            "beginDrag" => h.begin_drag(),
            "endDrag" => h.end_drag(r.name.as_deref().unwrap_or("Edit")),
            "cancelDrag" => h.cancel_drag(),
            "undo" => { h.undo(); }
            "redo" => { h.redo(); }
            "snap" => {
                let points = view(h, open).snap_points(r.clip_id, &r.extra.unwrap_or_default());
                if let Some(t) = Project::snap(need(r.time)?, &points, need(r.tolerance)?) { out["time"] = json!(t); }
                changes = false;
            }
            other => return Err(format!("Unknown request: {other}")),
        }
        // Undo can take away the sequence being edited.
        if self.open.is_some_and(|id| self.history.project().nested_sequence(id).is_none()) { self.open = None; }
        if changes {
            let h = &self.history;
            out["state"] = json!({
                "project": h.project(), "canUndo": h.can_undo(), "canRedo": h.can_redo(),
                "undoName": h.undo_name(), "redoName": h.redo_name(), "dragging": h.is_dragging(), "open": self.open,
            });
        }
        Ok(out)
    }
}
