//! How a clip is shown and whether it plays, apart from what it holds (ClipAppearance.swift): switched off (kept in
//! place, but not drawn, heard or exported), its own name, and a label colour.

use crate::edits::{EditError, EditResult};
use crate::model::*;

/// The label colours, in the order to offer them (`ClipLabel` in Swift).
pub const CLIP_LABELS: [&str; 8] = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"];

/// The longest name a clip takes (longer is cut).
pub const LONGEST_NAME: usize = 120;

impl Project {
    /// Switches a clip and its link group on or off. One edit.
    pub fn set_clip_enabled(&mut self, clip_id: Id, enabled: bool) -> EditResult<()> {
        for (t, c) in self.unlocked_group(clip_id)? { self.tracks[t].clips[c].enabled = enabled; }
        Ok(())
    }

    /// Names a clip; text that is empty once trimmed clears the name. The clip alone, not its link group.
    pub fn rename_clip(&mut self, clip_id: Id, name: Option<&str>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let text = name.unwrap_or("").trim();
        self.tracks[t].clips[c].name = if text.is_empty() { None } else { Some(text.chars().take(LONGEST_NAME).collect()) };
        Ok(())
    }

    /// Labels a clip (None: no label). The clip alone. `OutOfRange` for a colour that isn't one of `CLIP_LABELS`.
    pub fn set_clip_label(&mut self, clip_id: Id, label: Option<&str>) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if let Some(l) = label { if !CLIP_LABELS.contains(&l) { return Err(EditError::OutOfRange); } }
        self.tracks[t].clips[c].label = label.map(str::to_string);
        Ok(())
    }

    /// The project as it plays: switched-off clips stay in place but are silent (the picture leaves them out in
    /// `Timeline::layers_at`).
    pub(crate) fn silencing_disabled_clips(mut self) -> Project {
        for t in &mut self.tracks { for c in &mut t.clips { if !c.enabled { c.muted = true; } } }
        self
    }
}
