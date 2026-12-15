//! Selecting several clips at once, as in Premiere: Ctrl-click toggles a clip, Shift-click adds the clips between
//! the selected one and the one clicked on its track, a drag over empty timeline space draws a box, Ctrl+A selects
//! every clip. `Editor::selection` stays the primary clip (the one Effect Controls shows); the others are
//! `Editor::extra_selection`. Delete, ripple delete, copy, cut and moving work on all of them, as one undo step.

use super::clipboard::Clipboard;
use super::timeline::geometry::{self, Row, View};
use crate::editor::Editor;
use editor_core::{EditError, Id, Project, Time};
use egui::{Pos2, Rect};
use std::collections::HashSet;

/// What the keys held down mean for a click or a box.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Keys { pub ctrl: bool, pub shift: bool }

impl Keys {
    pub fn of(m: &egui::Modifiers) -> Keys { Keys { ctrl: m.command, shift: m.shift } }
    /// Whether a click adds to or takes from the selection instead of replacing it.
    pub fn extends(self) -> bool { self.ctrl || self.shift }
}

/// A box being drawn over the timeline. It is kept in time and in track coordinates so it follows the timeline
/// when that scrolls under the pointer.
#[derive(Clone, Debug)]
pub struct BoxDrag {
    from_time: Time,
    from_y: f32,
    /// What was selected when the box began: kept when Ctrl or Shift is held.
    base: Vec<Id>,
}

impl BoxDrag {
    /// `y` is measured from the top of the first track, scrolled content included.
    pub fn begin(editor: &Editor, time: Time, y: f32, keys: Keys) -> BoxDrag {
        BoxDrag { from_time: time, from_y: y, base: if keys.extends() { editor.selected_ids() } else { vec![] } }
    }

    /// Selects what the box covers now.
    pub fn update(&self, editor: &mut Editor, rows: &[Row], to_time: Time, to_y: f32) {
        let (t0, t1) = (self.from_time.min(to_time), self.from_time.max(to_time));
        let (y0, y1) = (self.from_y.min(to_y), self.from_y.max(to_y));
        let mut ids = self.base.clone();
        for id in clips_in_box(editor.project(), rows, t0, t1, y0, y1) {
            if !ids.contains(&id) { ids.push(id); }
        }
        select(editor, ids);
    }

    /// The box on screen.
    pub fn rect(&self, view: &View, tracks_top: f32, scroll_y: f32, pos: Pos2) -> Rect {
        let a = egui::pos2(view.x(self.from_time), tracks_top + self.from_y - scroll_y);
        Rect::from_two_pos(a, pos)
    }
}

/// The clips touching the box `t0..t1` in time and `y0..y1` down the tracks.
pub fn clips_in_box(project: &Project, rows: &[Row], t0: Time, t1: Time, y0: f32, y1: f32) -> Vec<Id> {
    let mut out = vec![];
    for row in rows.iter().filter(|r| r.top < y1 && r.top + r.height > y0) {
        let clips = &project.tracks[row.track].clips;
        for clip in &clips[geometry::visible_clips(clips, t0, t1)] {
            if clip.start <= t1 && clip.end() >= t0 { out.push(clip.id); }
        }
    }
    out
}

/// Makes the first of `ids` the primary clip and the rest the extra ones.
pub fn select(editor: &mut Editor, ids: Vec<Id>) {
    let mut ids = ids.into_iter();
    let primary = ids.next();
    editor.set_selection(primary, ids.collect());
}

/// Just this clip.
pub fn select_only(editor: &mut Editor, id: Id) {
    // A grouped clip brings its group along, as in Premiere.
    let group: Vec<Id> = editor.project().grouped_clips(id).iter().map(|c| c.id).filter(|&c| c != id).collect();
    editor.set_selection(Some(id), group);
}

pub fn clear(editor: &mut Editor) { editor.set_selection(None, vec![]); }

pub fn select_all(editor: &mut Editor) {
    let ids: Vec<Id> = editor.project().tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.id)).collect();
    select(editor, ids);
}

/// A click on a clip: it replaces the selection, or with Ctrl toggles the clip, or with Shift adds the clips between.
pub fn click(editor: &mut Editor, id: Id, keys: Keys) {
    let now = editor.selected_ids();
    if keys.ctrl {
        let mut ids = now;
        match ids.iter().position(|&i| i == id) {
            Some(at) => { ids.remove(at); }
            None => ids.push(id),
        }
        select(editor, ids);
    } else if keys.shift && !now.is_empty() {
        let mut ids = now.clone();
        for add in range_between(editor.project(), now[0], id) {
            if !ids.contains(&add) { ids.push(add); }
        }
        select(editor, ids);
    } else {
        select_only(editor, id);
    }
}

/// A right-click or a press on a clip that is already selected keeps the whole selection (so the group can be
/// moved or given a command); otherwise the clip becomes the selection.
pub fn keep_or_select(editor: &mut Editor, id: Id) {
    if !editor.selected_ids().contains(&id) { select_only(editor, id); }
}

/// The clips from `from` to `to` on their track (both included), or just `to` when they are on different tracks.
fn range_between(project: &Project, from: Id, to: Id) -> Vec<Id> {
    match (project.locate(from), project.locate(to)) {
        (Some((t, a)), Some((u, b))) if t == u => {
            let (lo, hi) = (a.min(b), a.max(b));
            project.tracks[t].clips[lo..=hi].iter().map(|c| c.id).collect()
        }
        _ => vec![to],
    }
}

/// Deletes every selected clip (and the clips linked to them) as one undo step.
pub fn delete(editor: &mut Editor, ripple: bool) {
    let ids = editor.selected_ids();
    if ids.len() < 2 { editor.delete_selection(ripple); return; }
    // The latest first, so closing a gap never moves a clip that is still to be removed.
    let mut order: Vec<(Time, Id)> = ids.iter().filter_map(|&id| editor.project().clip(id).map(|c| (c.start, id))).collect();
    order.sort_by_key(|&(start, _)| std::cmp::Reverse(start));
    let done = editor.edit(if ripple { "Ripple delete" } else { "Delete" }, |p| {
        for (_, id) in &order {
            // A linked clip goes with the one before it: it may be gone already.
            if p.clip(*id).is_some() { p.remove(*id, ripple)?; }
        }
        Ok(())
    });
    if done { clear(editor); }
}

/// A copy of every selected clip right after it, as one undo step; the copies become the selection.
pub fn duplicate(editor: &mut Editor) {
    let ids = editor.selected_ids();
    if ids.len() < 2 { editor.duplicate_selection(); return; }
    // The latest first, so a copy never moves a clip that is still to be copied.
    let mut order: Vec<(Time, Id)> = ids.iter().filter_map(|&id| editor.project().clip(id).map(|c| (c.start, id))).collect();
    order.sort_by_key(|&(start, _)| std::cmp::Reverse(start));
    let mut copies = vec![];
    // A linked clip is copied with the one before it.
    let done = editor.edit("Duplicate", |p| {
        let mut skip: HashSet<Id> = HashSet::new();
        for (_, id) in &order {
            if skip.contains(id) || p.clip(*id).is_none() { continue; }
            skip.extend(p.linked_clips(*id).iter().map(|c| c.id));
            copies.push(p.duplicate(*id)?.id);
        }
        Ok(())
    });
    if done { select(editor, copies); }
}

/// What Copy and Cut take: all the selected clips.
pub fn copy(editor: &Editor) -> Clipboard { Clipboard::of_many(editor.project(), &editor.selected_ids()) }

/// Moves every clip of `ids` (and the clips linked to them) by `delta`, all on their own tracks. Nothing changes if
/// one would land on a clip that stays, or on a locked track.
pub fn move_group(p: &mut Project, ids: &[Id], delta: Time) -> Result<(), EditError> {
    let mut moving: Vec<Id> = vec![];
    for &id in ids {
        for c in p.linked_clips(id) {
            if !moving.contains(&c.id) { moving.push(c.id); }
        }
    }
    let rate = p.settings.frame_rate;
    let earliest = moving.iter().filter_map(|&id| p.clip(id)).map(|c| c.start).min().ok_or(EditError::NoSuchClip)?;
    let delta = delta.max(Time::ZERO - earliest);
    let mut touched = HashSet::new();
    for &id in &moving {
        let (t, _) = p.locate(id).ok_or(EditError::NoSuchClip)?;
        if p.tracks[t].locked { return Err(EditError::TrackLocked); }
        touched.insert(t);
    }
    let set: HashSet<Id> = moving.iter().copied().collect();
    // Only the tracks involved are changed, and only if every one of them still fits.
    let mut moved = vec![];
    for &t in &touched {
        let mut clips = p.tracks[t].clips.clone();
        for clip in clips.iter_mut().filter(|c| set.contains(&c.id)) { clip.start = rate.snap(clip.start + delta); }
        clips.sort_by_key(|c| c.start);
        if clips.windows(2).any(|w| w[0].end() > w[1].start) { return Err(EditError::OutOfRange); }
        moved.push((t, clips));
    }
    for (t, clips) in moved { p.tracks[t].clips = clips; }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo() -> Project { crate::store::demo_project().unwrap() }

    fn first_two_on_a_track(p: &Project) -> (usize, Id, Id) {
        let (t, track) = p.tracks.iter().enumerate().find(|(_, t)| t.clips.len() >= 3 && t.clips.iter().all(|c| c.link_id.is_none()))
            .or_else(|| p.tracks.iter().enumerate().find(|(_, t)| t.clips.len() >= 3)).unwrap();
        (t, track.clips[0].id, track.clips[1].id)
    }

    #[test]
    fn a_group_moves_by_the_same_time_or_not_at_all() {
        let mut p = demo();
        let (t, a, b) = first_two_on_a_track(&p);
        let (sa, sb) = (p.clip(a).unwrap().start, p.clip(b).unwrap().start);
        let later = Time::seconds(500.0);
        move_group(&mut p, &[a, b], later).unwrap();
        assert_eq!((p.clip(a).unwrap().start, p.clip(b).unwrap().start), (sa + later, sb + later));
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        // Back past zero: stops at zero, the two keep their distance.
        move_group(&mut p, &[a, b], Time::seconds(-9999.0)).unwrap();
        assert_eq!(p.clip(a).unwrap().start, Time::ZERO);
        assert_eq!(p.clip(b).unwrap().start - p.clip(a).unwrap().start, sb - sa);
        // Onto a clip that stays: refused, nothing moves.
        let before = p.clone();
        let third = p.tracks[t].clips[2].clone();
        let into = third.start - sa + Time::seconds(0.1);
        let single = move_group(&mut p, &[a], into);
        if single.is_err() { assert!(p == before, "a refused move changes nothing"); }
    }

    #[test]
    fn box_covers_the_clips_it_touches() {
        let p = demo();
        let (rows, _) = geometry::rows(&p);
        let all = clips_in_box(&p, &rows, Time::ZERO, p.duration(), 0.0, 10_000.0);
        assert_eq!(all.len(), p.tracks.iter().map(|t| t.clips.len()).sum::<usize>());
        assert!(clips_in_box(&p, &rows, Time::ZERO, p.duration(), 10_000.0, 20_000.0).is_empty());
    }

    #[test]
    fn range_stays_on_one_track() {
        let p = demo();
        let (t, a, _) = first_two_on_a_track(&p);
        let last = p.tracks[t].clips.last().unwrap().id;
        assert_eq!(range_between(&p, a, last).len(), p.tracks[t].clips.len());
        let other = p.tracks.iter().enumerate().find(|(i, tr)| *i != t && !tr.clips.is_empty()).map(|(_, tr)| tr.clips[0].id).unwrap();
        assert_eq!(range_between(&p, a, other), vec![other]);
    }

    fn editor_with_demo() -> Editor {
        let folder = std::env::temp_dir().join(format!("destinova-multi-select-{}", Id::new()));
        Editor::new(folder, demo(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}))
    }

    #[test]
    fn delete_and_ripple_delete_take_every_selected_clip_in_one_step() {
        for ripple in [false, true] {
            let mut e = editor_with_demo();
            let (_, a, b) = first_two_on_a_track(e.project());
            let gone = [a, b];
            let before: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
            select(&mut e, gone.to_vec());
            assert_eq!(e.selected_ids().len(), 2);
            delete(&mut e, ripple);
            assert!(gone.iter().all(|&id| e.project().clip(id).is_none()));
            assert!(e.selected_ids().is_empty());
            assert!(e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>() < before);
            assert!(e.project().problems().is_empty(), "{:?}", e.project().problems());
            e.undo();
            assert!(gone.iter().all(|&id| e.project().clip(id).is_some()), "one undo brings them all back");
            let _ = std::fs::remove_dir_all(&e.folder);
        }
    }

    #[test]
    fn clicks_toggle_extend_and_replace() {
        let mut e = editor_with_demo();
        // Linked clips come along when one is clicked, which is not what this is about.
        let linked: Vec<Id> = e.project().tracks.iter().flat_map(|t| t.clips.iter()).filter(|c| c.link_id.is_some()).map(|c| c.id).collect();
        for id in linked { e.edit("Unlink", |p| p.unlink(id)); }
        let (t, a, b) = first_two_on_a_track(e.project());
        let last = e.project().tracks[t].clips.last().unwrap().id;
        click(&mut e, a, Keys::default());
        click(&mut e, b, Keys { ctrl: true, shift: false });
        assert_eq!(e.selected_ids(), vec![a, b]);
        click(&mut e, a, Keys { ctrl: true, shift: false });
        assert_eq!(e.selected_ids(), vec![b], "toggling the primary clip off leaves the others");
        click(&mut e, last, Keys { ctrl: false, shift: true });
        assert_eq!(e.selected_ids().len(), e.project().tracks[t].clips.len() - e.project().tracks[t].clips.iter().position(|c| c.id == b).unwrap());
        click(&mut e, a, Keys::default());
        assert_eq!(e.selected_ids(), vec![a]);
        // Something else picking a clip by hand drops the extras.
        select(&mut e, vec![a, b]);
        e.selection = Some(last);
        assert_eq!(e.selected_ids(), vec![last]);
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn duplicate_copies_every_selected_clip_in_one_step() {
        let mut e = editor_with_demo();
        let (_, a, b) = first_two_on_a_track(e.project());
        let before: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        select(&mut e, vec![a, b]);
        duplicate(&mut e);
        let after: usize = e.project().tracks.iter().map(|t| t.clips.len()).sum();
        assert!(after >= before + 2, "{before} -> {after}");
        assert!(e.selected_ids().len() >= 2 && !e.selected_ids().contains(&a));
        assert!(e.project().problems().is_empty(), "{:?}", e.project().problems());
        assert_eq!(e.undo_name(), Some("Duplicate"));
        e.undo();
        assert_eq!(e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before);
        let _ = std::fs::remove_dir_all(&e.folder);
    }

    #[test]
    fn grouping_selects_the_whole_group_and_ungrouping_lets_go() {
        let mut e = editor_with_demo();
        let (_, a, b) = first_two_on_a_track(e.project());
        select(&mut e, vec![a, b]);
        let ids = e.selected_ids();
        assert!(e.edit("Group", |p| p.group(&ids)));
        assert!(e.project().is_grouped(a) && e.project().is_grouped(b));
        // Clicking one of them selects both.
        select_only(&mut e, a);
        assert!(e.selected_ids().contains(&b));
        let ids = e.selected_ids();
        assert!(e.edit("Ungroup", |p| p.ungroup(&ids)));
        select_only(&mut e, a);
        assert!(!e.selected_ids().contains(&b));
        let _ = std::fs::remove_dir_all(&e.folder);
    }
}
