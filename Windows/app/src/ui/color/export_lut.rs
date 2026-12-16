//! "Export .cube…" (Lumetri's): the selected clip's colour baked into a 33-point 3D table to use in another app. The
//! table is the core's (`ColorAdjustment::exported_lut`), so the iPad writes the same file; at the playhead when it
//! is on the clip (animated numbers taken there). Sharpen, the vignette and a secondary's blurred key work on the
//! whole picture and can't be in a table.

use super::model::ColorAdjustment;
use crate::editor::{Editor, Waker};
use crate::render::lut::LutLibrary;
use crate::render::look::LutRef;
use crossbeam_channel::Receiver;
use editor_core::color_export::CubeTable;
use editor_core::Clip;
use std::path::PathBuf;
use std::sync::Arc;

/// The size most apps expect.
pub const SIZE: usize = 33;

#[derive(Default)]
pub struct LutExport {
    /// The save dialog and the writing, on a thread of their own: where it went, or what went wrong (None: cancelled).
    saving: Option<Receiver<Option<Result<PathBuf, String>>>>,
}

/// The clip's name on the timeline (its own, else its media's).
fn name_of(editor: &Editor, clip: &Clip) -> Option<String> {
    clip.name.clone().filter(|n| !n.is_empty())
        .or_else(|| editor.project().media_item(clip.media_id).map(|m| m.name.clone()).filter(|n| !n.is_empty()))
}

/// The clip's colour as a table: its look read from the project (a built-in one made as the core makes it).
pub fn table_of(editor: &Editor, clip: &Clip) -> CubeTable {
    let color = ColorAdjustment::of(clip);
    let look = color.lut.as_ref().and_then(|l| match l.built_in_look() {
        Some(built_in) => Some(built_in.cube(CubeTable::BUILT_IN_SIZE)),
        None => {
            let luts = LutLibrary::for_media_folder(&editor.media_folder());
            let file = luts.table(&LutRef { id: l.id.clone(), intensity: l.intensity, intensity_keys: vec![] })?;
            Some(CubeTable::generate(SIZE, None, |c| file.apply(c.map(|v| v as f32)).map(|v| v as f64)))
        }
    });
    let now = editor.playhead();
    let source = (now >= clip.start && now <= clip.end()).then(|| clip.source_time(now));
    let title = Some(name_of(editor, clip).map_or_else(|| "Destinova grade".to_string(), |n| format!("{n} grade")));
    color.exported_lut(SIZE, look.as_ref(), source, title)
}

impl LutExport {
    pub fn busy(&self) -> bool { self.saving.is_some() }

    /// Asks where to save the selected clip's table and writes it there.
    pub fn start(&mut self, ctx: &egui::Context, editor: &Editor, clip: &Clip) {
        if self.saving.is_some() { return; }
        let text = table_of(editor, clip).cube_text();
        let name = format!("{} grade.cube", name_of(editor, clip).unwrap_or_else(|| "Clip".to_string())
            .replace(['/', '\\', ':', '*', '?', '"', '<', '>', '|'], "-"));
        let (tx, rx) = crossbeam_channel::bounded(1);
        let ctx = ctx.clone();
        let waker: Waker = Arc::new(move || ctx.request_repaint());
        std::thread::spawn(move || {
            let picked = rfd::FileDialog::new().set_title("Export the grade as a .cube look").add_filter("Cube LUT", &["cube"])
                .set_file_name(name).save_file();
            let result = picked.map(|to| std::fs::write(&to, text).map(|_| to).map_err(|e| format!("Couldn't save the look: {e}")));
            let _ = tx.send(result);
            waker();
        });
        self.saving = Some(rx);
    }

    /// Picks up the answer: says where the file went, or what went wrong.
    pub fn poll(&mut self, editor: &mut Editor) {
        let Some(rx) = &self.saving else { return };
        let Ok(result) = rx.try_recv() else { return };
        self.saving = None;
        match result {
            Some(Ok(to)) => editor.show_message(format!("Saved the grade as {}", to.file_name().map_or_else(String::new, |n| n.to_string_lossy().into_owned()))),
            Some(Err(e)) => editor.show_message(e),
            None => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaKind, TrackKind};

    #[test]
    fn the_table_is_the_clips_colour_at_the_playhead() {
        let folder = std::env::temp_dir().join(format!("destinova-cube-{}", editor_core::Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let p = e.project();
        let id = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).flat_map(|t| &t.clips)
            .find(|c| p.media_item(c.media_id).is_some_and(|m| m.kind == MediaKind::Video)).map(|c| c.id).unwrap();
        assert!(e.edit("Exposure", |p| p.set_color_value(editor_core::color_keyframes::ColorParameter::Exposure, 1.0, id, None)));
        let clip = e.project().clip(id).cloned().unwrap();
        let table = table_of(&e, &clip);
        assert_eq!((table.size, table.values.len()), (SIZE, SIZE * SIZE * SIZE * 3));
        // Mid grey comes out brighter; the file starts with its title and size.
        assert!(table.apply([0.5; 3])[0] > 0.6);
        let text = table.cube_text();
        assert!(text.lines().nth(1) == Some("LUT_3D_SIZE 33") && text.lines().count() == 2 + SIZE * SIZE * SIZE);
    }
}
