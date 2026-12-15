//! The same JSON requests as the Swift `EditorSession` (Core/Sources/EditorSession), answered by the Rust rules.
//! Used by tests/agrees_with_swift.rs to send the same edits to both and compare what comes out.

use crate::model::*;
use crate::time::Time;
use crate::{EditError, History, PlaceMode};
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
}

pub struct Session { history: History }

impl Default for Session { fn default() -> Self { Session { history: History::new(Project::new("Untitled")) } } }

const MISSING: &str = "A value the request needs is missing.";

fn need<T>(v: Option<T>) -> Result<T, String> { v.ok_or_else(|| MISSING.to_string()) }
fn edit<T>(r: Result<T, EditError>) -> Result<T, String> { r.map_err(|e| e.to_string()) }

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
        let h = &mut self.history;
        match r.op.as_str() {
            "state" => {}
            "new" => self.history = History::new(Project::new(r.name.as_deref().unwrap_or("Untitled"))),
            "open" => self.history = History::new(Project::decode(&need(r.file)?)?),
            "save" => { out["file"] = json!(h.project().encode()); changes = false; }
            "addMedia" => {
                let items = need(r.media)?;
                let place = r.time;
                h.perform::<_, String>("Add media", |p| {
                    p.media.extend(items.iter().cloned());
                    if let Some(t) = place { p.place_all(&items, t); }
                    Ok(())
                })?;
            }
            "place" => {
                let (id, time) = (need(r.media_id)?, need(r.time)?);
                let clip = h.perform("Add clip", |p| {
                    let item = p.media_item(id).cloned().ok_or(EditError::NoSuchMedia)?;
                    let track = p.track_for(item.kind).ok_or(EditError::TrackLocked)?;
                    p.match_first_video(&item);
                    p.insert(id, track, time, PlaceMode::NearestFree, true)
                });
                out["clipID"] = json!(edit(clip)?.id);
            }
            "move" => {
                let mode = match r.mode.as_deref() {
                    None | Some("nearestFree") => PlaceMode::NearestFree,
                    Some("ripple") => PlaceMode::Ripple,
                    Some("overwrite") => PlaceMode::Overwrite,
                    Some(m) => return Err(format!("Unknown request: mode {m}")),
                };
                let (c, t, s) = (need(r.clip_id)?, need(r.track_id)?, need(r.start)?);
                out["clipID"] = json!(edit(h.perform("Move", |p| p.move_clip(c, t, s, mode)))?.id);
            }
            "trimStart" => { let (c, t) = (need(r.clip_id)?, need(r.time)?); edit(h.perform("Trim", |p| p.trim_start(c, t)))?; }
            "trimEnd" => {
                let (c, t) = (need(r.clip_id)?, need(r.time)?);
                let ripple = r.ripple.unwrap_or(false);
                edit(h.perform("Trim", |p| p.trim_end(c, t, ripple)))?;
            }
            "split" => {
                let cut = h.project().settings.frame_rate.snap(need(r.time)?);
                let inside = r.clip_id.and_then(|id| h.project().clip(id)).filter(|c| cut > c.start && cut < c.end()).map(|c| c.id);
                if let Some(id) = inside {
                    out["clipID"] = json!(edit(h.perform("Split", |p| p.split(id, cut)))?.1);
                } else {
                    h.perform::<_, EditError>("Split", |p| { p.split_all(cut); Ok(()) }).ok();
                }
            }
            "remove" => {
                let ripple = r.ripple.unwrap_or(false);
                let c = need(r.clip_id)?;
                edit(h.perform(if ripple { "Ripple delete" } else { "Delete" }, |p| p.remove(c, ripple)))?;
            }
            "duplicate" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(h.perform("Duplicate", |p| p.duplicate(c)))?.id); }
            "detachAudio" => { let c = need(r.clip_id)?; out["clipID"] = json!(edit(h.perform("Detach audio", |p| p.detach_audio(c)))?.id); }
            "unlink" => { let c = need(r.clip_id)?; edit(h.perform("Unlink", |p| p.unlink(c)))?; }
            "setSpeed" => {
                let (c, s) = (need(r.clip_id)?, need(r.speed)?);
                if !s.is_finite() { return Err(EditError::OutOfRange.to_string()); }
                edit(h.perform("Change speed", |p| p.set_speed(c, s)))?;
            }
            "setClip" => {
                let new = need(r.clip)?;
                let name = r.name.unwrap_or_else(|| "Adjust".into());
                edit(h.perform(&name, |p| p.adjust(new.id, |c| *c = new.clone())))?;
            }
            "setTransition" => {
                let c = need(r.clip_id)?;
                let name = if r.transition.is_none() { "Remove transition" } else { "Transition" };
                edit(h.perform(name, |p| p.set_transition(c, r.transition)))?;
            }
            "addTrack" => {
                let kind = need(r.kind)?;
                h.perform::<_, EditError>(if kind == TrackKind::Video { "Add video track" } else { "Add audio track" }, |p| { p.add_track(kind); Ok(()) }).ok();
            }
            "removeTrack" => { let t = need(r.track_id)?; edit(h.perform("Remove track", |p| p.remove_track(t)))?; }
            "moveTrack" => { let (t, by) = (need(r.track_id)?, need(r.by)?); edit(h.perform("Move track", |p| p.move_track(t, by)))?; }
            "setTrack" => {
                let id = need(r.track_id)?;
                let i = h.project().tracks.iter().position(|t| t.id == id).ok_or(EditError::NoSuchTrack.to_string())?;
                h.perform::<_, EditError>("Track", |p| {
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
                h.perform::<_, EditError>("Add marker", |p| { p.add_marker(time, &name, color); Ok(()) }).ok();
            }
            "updateMarker" => {
                let id = need(r.marker_id)?;
                h.perform::<_, EditError>("Marker", |p| {
                    p.update_marker(id, |m| {
                        if let Some(n) = r.name { m.name = n }
                        if let Some(c) = r.color { m.color = c }
                        if let Some(t) = r.time { m.time = t }
                    });
                    Ok(())
                }).ok();
            }
            "removeMarker" => { let id = need(r.marker_id)?; h.perform::<_, EditError>("Delete marker", |p| { p.remove_marker(id); Ok(()) }).ok(); }
            "beginDrag" => h.begin_drag(),
            "endDrag" => h.end_drag(r.name.as_deref().unwrap_or("Edit")),
            "cancelDrag" => h.cancel_drag(),
            "undo" => { h.undo(); }
            "redo" => { h.redo(); }
            "snap" => {
                let points = h.project().snap_points(r.clip_id, &r.extra.unwrap_or_default());
                if let Some(t) = Project::snap(need(r.time)?, &points, need(r.tolerance)?) { out["time"] = json!(t); }
                changes = false;
            }
            other => return Err(format!("Unknown request: {other}")),
        }
        if changes {
            let h = &self.history;
            out["state"] = json!({
                "project": h.project(), "canUndo": h.can_undo(), "canRedo": h.can_redo(),
                "undoName": h.undo_name(), "redoName": h.redo_name(), "dragging": h.is_dragging(),
            });
        }
        Ok(out)
    }
}
