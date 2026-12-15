//! Small pictures along video clips. The media engine decodes them in the background; here they become textures,
//! a bounded number of them, the least recently used going first.

use crate::media::FrameServer;
use editor_core::Time;
use egui::{TextureHandle, TextureOptions};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const KEEP: usize = 400;
/// New textures made per frame drawn, so scrolling into a long stretch of clips never stutters.
const NEW_PER_FRAME: usize = 16;
pub const THUMB_WIDTH: u32 = 160;
const WAIT_LIMIT: Duration = Duration::from_secs(3);

#[derive(Default)]
pub struct Thumbs {
    textures: HashMap<(PathBuf, i64), (TextureHandle, u64)>,
    frame: u64,
    made_this_frame: usize,
    /// Whether a thumbnail was asked for and not there yet, and since when the screen has been waiting.
    missing: bool,
    waiting_since: Option<Instant>,
}

impl Thumbs {
    pub fn begin_frame(&mut self) {
        self.frame += 1;
        self.made_this_frame = 0;
        self.missing = false;
    }

    /// Asks to be drawn again soon while thumbnails are on their way, for a few seconds at most.
    pub fn end_frame(&mut self, ctx: &egui::Context, view_changed: bool) {
        if self.textures.len() > KEEP { self.trim(); }
        if view_changed || !self.missing { self.waiting_since = None; }
        if !self.missing { return; }
        let since = *self.waiting_since.get_or_insert_with(Instant::now);
        if since.elapsed() < WAIT_LIMIT { ctx.request_repaint_after(Duration::from_millis(250)); }
    }

    pub fn get(&mut self, ctx: &egui::Context, frames: &FrameServer, path: &Path, t: Time) -> Option<egui::TextureId> {
        let Some(frame) = frames.thumbnail(path, t, THUMB_WIDTH) else { self.missing = true; return None };
        let key = (path.to_path_buf(), frame.time.0);
        if let Some((tex, used)) = self.textures.get_mut(&key) {
            *used = self.frame;
            return Some(tex.id());
        }
        if self.made_this_frame >= NEW_PER_FRAME { self.missing = true; return None; }
        self.made_this_frame += 1;
        let image = egui::ColorImage::from_rgba_unmultiplied([frame.width as usize, frame.height as usize], &frame.rgba);
        let tex = ctx.load_texture("thumbnail", image, TextureOptions::LINEAR);
        let id = tex.id();
        self.textures.insert(key, (tex, self.frame));
        Some(id)
    }

    fn trim(&mut self) {
        let mut ages: Vec<u64> = self.textures.values().map(|(_, used)| *used).collect();
        ages.sort_unstable();
        let cut = ages[ages.len() - KEEP * 3 / 4];
        self.textures.retain(|_, (_, used)| *used >= cut);
    }
}
