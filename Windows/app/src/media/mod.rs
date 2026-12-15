//! Reading media files, decoding their pictures and playing their sound. On Windows this is Windows' own media
//! engine (Media Foundation, with the graphics chip's video decoder); elsewhere these are stand-ins so the app can
//! be compiled and checked on any machine.
//!
//! THE INTERFACE BETWEEN THE APP AND ITS MEDIA. The app (ui/, editor.rs) uses only what is public here. Nothing in
//! here blocks the screen: slow work happens on background threads and results are picked up when ready.

use editor_core::{FrameRate, MediaKind, Time};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub mod audio_fx;
#[cfg_attr(not(windows), allow(dead_code))]
mod maths;
#[cfg(windows)]
mod windows_impl;
#[cfg(windows)]
use windows_impl as imp;
#[cfg(not(windows))]
mod stand_in;
#[cfg(not(windows))]
use stand_in as imp;

/// What a media file is, as the project's MediaItem needs it.
#[derive(Clone, Debug, PartialEq)]
pub struct Probe {
    pub kind: MediaKind,
    /// Zero for a picture.
    pub duration: Time,
    /// Upright size (a phone video filmed upright is taller than wide).
    pub width: i64,
    pub height: i64,
    pub frame_rate: Option<FrameRate>,
    pub has_audio: bool,
}

/// Reads what a file is. Slow (it opens the file): call it on a background thread.
pub fn probe(path: &Path) -> Result<Probe, String> { imp::probe(path) }

/// A decoded picture: RGBA, 8 bits each, rows top to bottom, no padding.
#[derive(Clone, Debug)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
    /// The media time this picture shows.
    pub time: Time,
}

/// Decodes pictures from video and picture files on background threads and keeps recent ones.
/// `frame` never waits: it gives the nearest picture it has for that file and asks for the right one, so the next
/// call (the next screen refresh) usually has it. While playing it reads ahead.
pub struct FrameServer { inner: imp::FrameServer }

impl FrameServer {
    pub fn new() -> FrameServer { FrameServer { inner: imp::FrameServer::new() } }

    /// The picture of `path` at media time `t` (for a picture file, `t` is ignored). `playing` lets it read ahead.
    /// `max_width` caps the decoded size (the preview's size on screen) to save time and memory.
    pub fn frame(&self, path: &Path, t: Time, playing: bool, max_width: u32) -> Option<Arc<Frame>> {
        self.inner.frame(path, t, playing, max_width)
    }

    /// A small picture for the timeline (about `width` pixels wide). Lower priority than `frame`.
    pub fn thumbnail(&self, path: &Path, t: Time, width: u32) -> Option<Arc<Frame>> { self.inner.thumbnail(path, t, width) }

    /// True when something was decoded since the last call: the screen should be drawn again.
    pub fn take_news(&self) -> bool { self.inner.take_news() }

    /// Called from the decoding threads whenever an asked-for picture or thumbnail arrives, so the app can sleep
    /// until then instead of checking `take_news` on a timer. `take_news` keeps working either way.
    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { self.inner.set_waker(waker) }
}

/// One clip's sound in the mix.
#[derive(Clone, Debug, PartialEq)]
pub struct SoundClip {
    pub path: PathBuf,
    /// Timeline place.
    pub start: Time,
    pub duration: Time,
    /// Where in the file it starts, and how fast it plays (pitch may change with speed for now).
    pub source_start: Time,
    pub speed: f64,
    /// 0…4.
    pub volume: f64,
    pub fade_in: Time,
    pub fade_out: Time,
}

/// Plays the project's sound and is the clock playback follows: the picture shows what is being heard.
pub struct AudioPlayer { inner: imp::AudioPlayer }

impl AudioPlayer {
    pub fn new() -> AudioPlayer { AudioPlayer { inner: imp::AudioPlayer::new() } }

    /// Starts playing the mix from timeline time `from`. Replaces whatever was playing.
    pub fn play(&mut self, clips: Vec<SoundClip>, from: Time) { self.inner.play(clips, from) }

    /// Changes the mix while playing (an edit was made), keeping the place.
    pub fn update(&mut self, clips: Vec<SoundClip>) { self.inner.update(clips) }

    pub fn stop(&mut self) { self.inner.stop() }

    /// The timeline time being heard now, while playing; None when stopped. Without a sound device it still runs,
    /// on the system clock.
    pub fn position(&self) -> Option<Time> { self.inner.position() }

    /// Recent loudness, 0…1, left and right (for the level meter).
    pub fn levels(&self) -> (f32, f32) { self.inner.levels() }
}
