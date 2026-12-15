//! Copy, cut and paste of a clip (with the clips linked to it), and Alt+drag copies, as in Premiere: a pasted copy
//! goes in at the playhead on the tracks it came from and overwrites what is there.
// TODO(core): this is an edit rule and belongs in the core (and Core/ in Swift) as `Project::paste`; it is built here
// from public core edits (`lift` with marks) until it is.

use editor_core::{EditError, Id, Project, Time, TrackKind};
use serde_json::json;

/// What was copied: a clip and the clips linked to it, each with its track, the copied clip first.
#[derive(Clone, Debug, Default)]
pub struct Clipboard {
    clips: Vec<(editor_core::Clip, Id, TrackKind)>,
}

impl Clipboard {
    pub fn is_empty(&self) -> bool { self.clips.is_empty() }

    /// The clip `id` and its linked clips as they are now.
    pub fn of(project: &Project, id: Id) -> Clipboard {
        let clips = project.linked_clips(id).into_iter()
            .filter_map(|c| project.locate(c.id).map(|(t, _)| (c.clone(), project.tracks[t].id, project.tracks[t].kind)))
            .collect();
        Clipboard { clips }
    }

    /// Several clips (and everything linked to them), the earliest first, each keeping its place relative to it.
    pub fn of_many(project: &Project, ids: &[Id]) -> Clipboard {
        let mut clips: Vec<(editor_core::Clip, Id, TrackKind)> = vec![];
        for &id in ids {
            for (clip, home, kind) in Clipboard::of(project, id).clips {
                if !clips.iter().any(|(c, _, _)| c.id == clip.id) { clips.push((clip, home, kind)); }
            }
        }
        clips.sort_by_key(|(c, _, _)| c.start);
        Clipboard { clips }
    }

    /// Where the first (earliest) copied clip starts: what `paste`'s `start` refers to.
    pub fn first_start(&self) -> Option<Time> { self.clips.first().map(|(c, _, _)| c.start) }

    /// Puts a copy in at `start` (the copied clip's start; linked clips keep their place beside it), over whatever
    /// is there. With `track`, the copied clip goes on that track (of its kind) instead of its own. Gives the new
    /// clip's id.
    #[cfg(test)]
    pub fn paste(&self, p: &mut Project, start: Time, track: Option<Id>) -> Result<Id, EditError> {
        self.paste_many(p, start, track).map(|ids| ids[0])
    }

    /// As `paste`, giving the id of every clip put in (the copied clips first, in their order).
    pub fn paste_many(&self, p: &mut Project, start: Time, track: Option<Id>) -> Result<Vec<Id>, EditError> {
        let Some((first, _, _)) = self.clips.first() else { return Err(EditError::NoSuchClip) };
        let start = p.settings.frame_rate.snap(start).max(Time::ZERO);
        // Linked clips that would start before zero push the whole group later.
        let earliest = self.clips.iter().map(|(c, _, _)| start + (c.start - first.start)).min().unwrap_or(start);
        let shift = start - first.start + (Time::ZERO - earliest).max(Time::ZERO);
        // Each group of linked clips gets its own new link.
        let mut links: std::collections::HashMap<Id, Id> = std::collections::HashMap::new();
        let (marks_in, marks_out) = (p.in_point, p.out_point);
        let mut placed = vec![];
        for (i, (clip, home, kind)) in self.clips.iter().enumerate() {
            let track_id = if i == 0 { track.unwrap_or(*home) } else { *home };
            let t = p.tracks.iter().position(|t| t.id == track_id).ok_or(EditError::NoSuchTrack)?;
            if p.tracks[t].locked { return Err(EditError::TrackLocked); }
            if p.tracks[t].kind != *kind { return Err(EditError::WrongTrackKind); }
            if p.media_item(clip.media_id).is_none() { return Err(EditError::NoSuchMedia); }
            let mut copy = clip.clone();
            copy.id = Id::new();
            copy.start = clip.start + shift;
            copy.link_id = clip.link_id.map(|old| *links.entry(old).or_default());
            copy.transition_in = None;
            for list in [&mut copy.effects, &mut copy.masks, &mut copy.audio_effects] {
                for item in list.iter_mut() {
                    if let Some(obj) = item.as_object_mut() { obj.insert("id".into(), json!(Id::new())); }
                }
            }
            placed.push((copy, track_id));
        }
        // Clear where each copy goes (cutting clips across its ends), then put it there.
        for (copy, track_id) in &placed {
            p.in_point = Some(copy.start);
            p.out_point = Some(copy.end());
            let lifted = p.lift(Some(&[*track_id]));
            p.in_point = marks_in;
            p.out_point = marks_out;
            lifted?;
        }
        for (copy, track_id) in placed.iter().cloned() {
            let Some(t) = p.tracks.iter_mut().find(|t| t.id == track_id) else { return Err(EditError::NoSuchTrack) };
            t.clips.push(copy);
            t.clips.sort_by_key(|c| c.start);
        }
        Ok(placed.iter().map(|(c, _)| c.id).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo() -> Project {
        crate::store::demo_project().unwrap()
    }

    #[test]
    fn a_pasted_clip_overwrites_at_the_playhead_and_keeps_its_link() {
        let mut p = demo();
        let linked = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.link_id.is_some()).unwrap().clone();
        let board = Clipboard::of(&p, linked.id);
        assert_eq!(board.clips.len(), 2);
        let before: usize = p.tracks.iter().map(|t| t.clips.len()).sum();
        let at = Time::seconds(30.0);
        let id = board.paste(&mut p, at, None).unwrap();
        let copy = p.clip(id).unwrap().clone();
        assert_eq!((copy.start, copy.duration, copy.source_start), (at, linked.duration, linked.source_start));
        assert!(copy.link_id.is_some() && copy.link_id != linked.link_id);
        assert_eq!(p.linked_clips(id).len(), 2);
        assert_eq!(p.tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before + 2);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        // Over other clips: they are cut where the copy goes, nothing overlaps.
        let id = board.paste(&mut p, Time::seconds(1.0), None).unwrap();
        assert_eq!(p.clip(id).unwrap().start, Time::seconds(1.0));
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        assert_eq!((p.in_point, p.out_point), (None, None));
    }

    #[test]
    fn pasting_onto_a_locked_track_or_another_kind_fails() {
        let mut p = demo();
        let clip = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.link_id.is_none()).unwrap().clone();
        let board = Clipboard::of(&p, clip.id);
        let (t, _) = p.locate(clip.id).unwrap();
        let other = p.tracks.iter().find(|x| x.kind != p.tracks[t].kind).unwrap().id;
        let mut q = p.clone();
        assert_eq!(board.paste(&mut q, Time::seconds(40.0), Some(other)), Err(EditError::WrongTrackKind));
        p.tracks[t].locked = true;
        assert_eq!(board.paste(&mut p, Time::seconds(40.0), None), Err(EditError::TrackLocked));
    }
}
