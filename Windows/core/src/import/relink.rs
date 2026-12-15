//! Pointing an imported project's media at real files, as in Core/Sources/EditorCore/Import/Relink.swift.

use crate::edits::EditError;
use crate::model::*;
use crate::time::Time;

impl Project {
    /// Media items an import left without a file (`file_name` ""), which the user still has to point at a file.
    pub fn unlinked_media(&self) -> Vec<&MediaItem> {
        self.media.iter().filter(|m| m.file_name.is_empty() && m.has_file()).collect()
    }

    /// Points a media item at a real file, keeping its id so every clip that uses it stays. `file` describes the file
    /// as the app read it (its name in the project's media folder, length, size, rate, sound); its own id is ignored.
    /// `timecode_start` is the file's starting timecode, for media whose clip places are timecodes
    /// (`ImportedMedia::source_times_are_timecode`, from an EDL); None otherwise.
    ///
    /// Clips that now ask for more than the file has are shortened, and those left with nothing, or on a kind of
    /// track the file can't be on (a sound file on a video track), are taken out. Gives what changed, for the user.
    pub fn relink(&mut self, media_id: Id, file: &MediaItem, timecode_start: Option<Time>) -> Result<Vec<String>, EditError> {
        let m = self.media.iter().position(|m| m.id == media_id && m.has_file()).ok_or(EditError::NoSuchMedia)?;
        let mut item = file.clone();
        item.id = media_id;
        if item.name.is_empty() { item.name = self.media[m].name.clone(); }
        self.media[m] = item.clone();
        let (mut shortened, mut removed) = (0, 0);
        let slack = Time(64);
        let frame = self.frame();
        let rate = self.settings.frame_rate;
        for t in 0..self.tracks.len() {
            let kind = self.tracks[t].kind;
            let mut kept = vec![];
            for mut clip in std::mem::take(&mut self.tracks[t].clips) {
                if clip.media_id != media_id { kept.push(clip); continue; }
                if !Project::fits(&item, kind) { removed += 1; continue; }
                if item.kind == MediaKind::Image {
                    clip.source_start = Time::ZERO;
                    clip.speed = 1.0;
                    kept.push(clip);
                    continue;
                }
                if let Some(tc) = timecode_start { clip.source_start -= tc; }
                if clip.source_start < Time::ZERO {
                    // Starts before the file does: start later on the timeline instead.
                    let skip = rate.ceil(Time((-clip.source_start.0 as f64 / clip.speed).ceil() as i64));
                    if skip + frame > clip.duration { removed += 1; continue; }
                    clip.start += skip;
                    clip.duration -= skip;
                    clip.source_start = (clip.source_start + skip.scaled(clip.speed)).max(Time::ZERO);
                    clip.transition_in = None;
                    shortened += 1;
                }
                let left = item.duration - clip.source_start;
                if clip.source_duration() > left + slack {
                    let length = Time(self.frames_in(left.max(Time::ZERO), clip.speed) * frame.0);
                    if length < frame { removed += 1; continue; }
                    clip.duration = length;
                    shortened += 1;
                }
                self.clamp_fades(&mut clip);
                kept.push(clip);
            }
            self.tracks[t].clips = kept;
        }
        // Clips shortened or taken out one by one: a link that no longer matches comes apart.
        self.repair_links();
        let mut notes = vec![];
        if shortened > 0 {
            notes.push(format!("{shortened} clip{} shortened to fit {}.", if shortened == 1 { " was" } else { "s were" }, item.name));
        }
        if removed > 0 {
            notes.push(format!("{removed} clip{} taken out: {} doesn't have what {}.", if removed == 1 { " was" } else { "s were" },
                               item.name, if removed == 1 { "it needs" } else { "they need" }));
        }
        Ok(notes)
    }
}
