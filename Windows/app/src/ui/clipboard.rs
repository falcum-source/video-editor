//! Copy, cut and paste of clips (with the clips linked and grouped with them), and Alt+drag copies, as in Premiere:
//! the core's clipboard (`editor_core::ClipClipboard`), pasted at the playhead over what is there.

use editor_core::{ClipClipboard, EditError, Id, PlaceMode, Project, Time, TrackKind};

/// What was copied, if anything.
#[derive(Clone, Debug, Default)]
pub struct Clipboard {
    board: Option<ClipClipboard>,
}

impl Clipboard {
    pub fn is_empty(&self) -> bool { self.board.as_ref().is_none_or(|b| b.is_empty()) }

    /// The clips `ids` and the clips that go with them, as they are now.
    pub fn of(project: &Project, ids: &[Id]) -> Clipboard { Clipboard { board: project.copy_clips(ids).ok() } }

    /// Puts a copy in at `start` (the earliest copied clip's start), over whatever is there. With `track`, the copied
    /// tracks of its kind start from that track instead of their own. Gives the new clips' ids, in timeline order.
    pub fn paste(&self, p: &mut Project, start: Time, track: Option<Id>) -> Result<Vec<Id>, EditError> {
        let board = self.board.as_ref().ok_or(EditError::NothingToPaste)?;
        let kind = track.and_then(|id| p.track(id)).map(|t| t.kind);
        let (video, audio) = match kind {
            Some(TrackKind::Video) => (track, None),
            Some(TrackKind::Audio) => (None, track),
            None => (None, None),
        };
        p.paste(board, start, video, audio, PlaceMode::Overwrite)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo() -> Project {
        crate::store::create_demo().unwrap().1
    }

    #[test]
    fn a_pasted_clip_overwrites_at_the_playhead_and_keeps_its_link() {
        let mut p = demo();
        let linked = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.link_id.is_some()).unwrap().clone();
        let board = Clipboard::of(&p, &[linked.id]);
        let before: usize = p.tracks.iter().map(|t| t.clips.len()).sum();
        let at = Time::seconds(30.0);
        let ids = board.paste(&mut p, at, None).unwrap();
        assert_eq!(ids.len(), 2);
        let copy = p.clip(ids[0]).unwrap().clone();
        assert_eq!((copy.start, copy.duration, copy.source_start), (at, linked.duration, linked.source_start));
        assert!(copy.link_id.is_some() && copy.link_id != linked.link_id);
        assert_eq!(p.linked_clips(ids[0]).len(), 2);
        assert_eq!(p.tracks.iter().map(|t| t.clips.len()).sum::<usize>(), before + 2);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        // Over other clips: they are cut where the copy goes, nothing overlaps.
        let ids = board.paste(&mut p, Time::seconds(1.0), None).unwrap();
        assert_eq!(p.clip(ids[0]).unwrap().start, Time::seconds(1.0));
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        assert_eq!((p.in_point, p.out_point), (None, None));
    }

    #[test]
    fn pasting_onto_a_locked_track_fails_and_a_track_of_another_kind_leaves_the_clip_on_its_own() {
        let mut p = demo();
        let clip = p.tracks.iter().flat_map(|t| &t.clips).find(|c| c.link_id.is_none()).unwrap().clone();
        let board = Clipboard::of(&p, &[clip.id]);
        let (t, _) = p.locate(clip.id).unwrap();
        let other = p.tracks.iter().find(|x| x.kind != p.tracks[t].kind).unwrap().id;
        let mut q = p.clone();
        let ids = board.paste(&mut q, Time::seconds(40.0), Some(other)).unwrap();
        assert_eq!(q.locate(ids[0]).map(|(x, _)| q.tracks[x].id), Some(p.tracks[t].id));
        p.tracks[t].locked = true;
        assert_eq!(board.paste(&mut p, Time::seconds(40.0), None), Err(EditError::TrackLocked));
    }
}
