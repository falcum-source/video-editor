//! Copy, cut and paste of clips (with the clips linked and grouped with them), and Alt+drag copies, as in Premiere:
//! the core's clipboard (`editor_core::ClipClipboard`), pasted over what is there.

use editor_core::{ClipClipboard, EditError, Id, PlaceMode, Project, Time, TrackKind};

/// What was copied, if anything, and where its earliest clip started.
#[derive(Clone, Debug, Default)]
pub struct Clipboard {
    board: Option<ClipClipboard>,
    origin: Time,
}

impl Clipboard {
    pub fn is_empty(&self) -> bool { self.board.as_ref().is_none_or(|b| b.is_empty()) }

    /// The clip `id` and the clips that go with it (linked and grouped) as they are now.
    pub fn of(project: &Project, id: Id) -> Clipboard { Clipboard::of_many(project, &[id]) }

    /// Several clips and the clips that go with them, keeping their places relative to each other.
    pub fn of_many(project: &Project, ids: &[Id]) -> Clipboard {
        let origin = project.selection_closure(ids).iter().filter_map(|&id| project.clip(id)).map(|c| c.start).min()
            .unwrap_or(Time::ZERO);
        Clipboard { board: project.copy_clips(ids).ok(), origin }
    }

    /// The core's clipboard, for Paste Attributes.
    pub fn board(&self) -> Option<&ClipClipboard> { self.board.as_ref() }

    /// Where the first (earliest) copied clip started: what `paste`'s `start` refers to.
    pub fn first_start(&self) -> Option<Time> { self.board.as_ref().map(|_| self.origin) }

    /// Puts a copy in at `start` (the earliest copied clip's start) over whatever is there. Gives the new clip's id.
    #[cfg(test)]
    pub fn paste(&self, p: &mut Project, start: Time, track: Option<Id>) -> Result<Id, EditError> {
        self.paste_many(p, start, track).map(|ids| ids[0])
    }

    /// As `paste`, giving the id of every clip put in, in timeline order. With `track`, the copied clips of the first
    /// clip's kind start from that track instead of their own.
    pub fn paste_many(&self, p: &mut Project, start: Time, track: Option<Id>) -> Result<Vec<Id>, EditError> {
        self.paste_with(p, start, track, PlaceMode::Overwrite)
    }

    /// Puts the copy in on the given tracks (the targeted ones): copied video from `video` up, copied sound from
    /// `audio` down; None for a kind: the tracks they were copied from.
    pub fn paste_on(&self, p: &mut Project, start: Time, video: Option<Id>, audio: Option<Id>, mode: PlaceMode) -> Result<Vec<Id>, EditError> {
        let board = self.board.as_ref().ok_or(EditError::NothingToPaste)?;
        p.paste(board, start, video, audio, mode)
    }

    /// As `paste_many`, in the way asked: over what is there, or pushing everything after it later (Paste insert).
    pub fn paste_with(&self, p: &mut Project, start: Time, track: Option<Id>, mode: PlaceMode) -> Result<Vec<Id>, EditError> {
        let board = self.board.as_ref().ok_or(EditError::NothingToPaste)?;
        let kind = board.attribute_source().map(|(c, _)| if board.is_sound(c.id) { TrackKind::Audio } else { TrackKind::Video });
        let (mut video, mut audio) = (None, None);
        if let Some(id) = track {
            let t = p.track(id).ok_or(EditError::NoSuchTrack)?;
            if Some(t.kind) != kind { return Err(EditError::WrongTrackKind); }
            if t.kind == TrackKind::Video { video = Some(id) } else { audio = Some(id) }
        }
        p.paste(board, start, video, audio, mode)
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
