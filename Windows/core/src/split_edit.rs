//! Split edits (Premiere's J cut and L cut), as SplitEdit.swift: one edge of a linked clip moved on its own, so a
//! sound starts before its picture or goes on after it. The two clips must then differ in place and length, which a
//! link group never does, so the link is let go of: the picture is silenced and the sound clip plays on its own, still
//! in step with the picture's moment of the media.

use crate::edits::{EditError, EditResult};
use crate::model::*;
use crate::time::Time;

impl Project {
    /// Drags one edge of a clip without its linked clips. A linked clip is unlinked first (a picture whose sound is
    /// a clip of its own stays silent); the edge then moves as `trim_start` / `trim_end` move it. One edit.
    pub fn trim_edge_alone(&mut self, clip_id: Id, at_start: bool, time: Time) -> EditResult<Clip> {
        self.transact(|p| {
            let (t, c) = p.located(clip_id)?;
            if p.tracks[t].locked { return Err(EditError::TrackLocked); }
            if let Some(link) = p.tracks[t].clips[c].link_id { p.dissolve_link(link); }
            if at_start { p.trim_start(clip_id, time) } else { p.trim_end(clip_id, time, false) }
        })
    }
}
