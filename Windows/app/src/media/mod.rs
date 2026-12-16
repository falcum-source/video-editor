//! Reading media files, decoding their pictures and playing their sound. On Windows this is Windows' own media
//! engine (Media Foundation, with the graphics chip's video decoder); elsewhere these are stand-ins so the app can
//! be compiled and checked on any machine.
//!
//! THE INTERFACE BETWEEN THE APP AND ITS MEDIA. The app (ui/, editor.rs) uses only what is public here. Nothing in
//! here blocks the screen: slow work happens on background threads and results are picked up when ready.

use editor_core::{Clip, FrameRate, MediaKind, Project, Time, TimeRange};
use std::path::{Path, PathBuf};
use std::sync::Arc;

// The sound side's interface for the screens (meters, mixer, loudness, voice-over, waveforms): the parts the
// screens don't call yet would otherwise be reported as unused.
#[allow(dead_code)]
pub mod audio_fx;
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) mod excerpt;
pub(crate) mod maths;
#[allow(dead_code)]
pub mod lanes;
pub mod mix;
/// Sound while scrubbing and shuttling.
pub mod scrub_sound;
// The preview's decode scheduling and pixel copying: used by the Windows engine, tested on every machine.
#[cfg_attr(not(windows), allow(dead_code))]
#[path = "windows/pixels.rs"]
mod pixels;
#[cfg_attr(not(windows), allow(dead_code))]
#[path = "windows/scheduler.rs"]
mod scheduler;
#[allow(dead_code)]
pub mod recording;
#[allow(dead_code)]
pub mod waveform;
#[cfg(windows)]
mod windows_impl;
#[cfg(windows)]
use windows_impl as imp;
/// The bridge that hands decoded pictures to a wgpu device (media/windows/card.rs), for the export's decoders.
#[cfg(windows)]
pub(crate) use windows_impl::{yuv_of, CardShare};
/// This app's use of the graphics card's own memory and the share Windows lets it have, in bytes.
#[cfg(windows)]
pub(crate) use windows_impl::video_memory;
/// The part of a decoded picture to show (for `CardShare::share`).
#[cfg(windows)]
pub(crate) use maths::Crop;
#[cfg(not(windows))]
#[allow(dead_code)]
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
    /// A video's colour, as its file says (HDR: PQ or HLG); None when it says nothing or isn't a video.
    pub color: Option<editor_core::hdr::MediaColorInfo>,
    /// The file's sound tracks when it has more than one (kept on the media item, so each can be played alone).
    pub audio_streams: Vec<editor_core::audio_streams::MediaAudioStream>,
    /// The picture's and the sound's codec in words ("H.264", "AAC"); None when the file's type didn't say.
    pub video_codec: Option<String>,
    pub audio_codec: Option<String>,
}

/// Where `Probe::media_item` leaves the codecs until `take_codecs` moves them into the Project panel's details.
const CODEC_KEYS: [&str; 2] = ["probedVideoCodec", "probedAudioCodec"];

/// Takes the probed codecs off a new media item, as the details the Project panel shows.
pub fn take_codecs(item: &mut editor_core::MediaItem) -> Option<editor_core::bins::MediaDetails> {
    let video_codec = item.extra.remove(CODEC_KEYS[0]).and_then(|v| v.as_str().map(str::to_string));
    let audio_codec = item.extra.remove(CODEC_KEYS[1]).and_then(|v| v.as_str().map(str::to_string));
    (video_codec.is_some() || audio_codec.is_some()).then(|| editor_core::bins::MediaDetails { video_codec, audio_codec, ..Default::default() })
}

impl Probe {
    /// The project's media item for the file, kept as `file_name`, shown as `name`.
    pub fn media_item(&self, name: String, file_name: String) -> editor_core::MediaItem {
        let mut item = editor_core::MediaItem {
            id: editor_core::Id::new(), name, kind: self.kind, file_name, duration: self.duration, width: self.width,
            height: self.height, frame_rate: self.frame_rate, has_audio: self.has_audio, extra: Default::default(),
        };
        if self.audio_streams.len() > 1 { item.set_audio_streams(Some(self.audio_streams.clone())); }
        if self.color.is_some_and(|c| c.is_hdr()) { editor_core::hdr::set_media_color(&mut item, self.color); }
        // Kept with the item until it is added to the project, where the Project panel's details take them.
        for (key, codec) in [(CODEC_KEYS[0], &self.video_codec), (CODEC_KEYS[1], &self.audio_codec)] {
            if let Some(c) = codec { item.extra.insert(key.into(), c.clone().into()); }
        }
        item
    }
}

/// Reads what a file is. Slow (it opens the file): call it on a background thread.
pub fn probe(path: &Path) -> Result<Probe, String> { imp::probe(path) }

/// A decoded picture: RGBA, 8 bits each, rows top to bottom, no padding; or, when the frame server was asked to
/// keep pictures on the graphics card (`FrameServer::send_to_card`), the card's own NV12 picture in `card` and no
/// bytes in `rgba`.
#[derive(Clone, Debug)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
    /// The picture on the graphics card, nothing copied to the processor (zero-copy decoding).
    pub card: Option<CardFrame>,
    /// An HDR video's picture in 10 bits, so its PQ or HLG steps don't band: RGBA, 16 bits a channel, opaque, in
    /// the file's own coding, `width` × `height` (as `export::Picture::deep`). `rgba` holds its 8-bit copy.
    pub deep: Option<Arc<Vec<u16>>>,
    /// The media time this picture shows.
    pub time: Time,
}

/// A decoded picture left on the graphics card: an NV12 texture (colours as `yuv` says) of `Frame`'s size, on the
/// device given to `FrameServer::send_to_card`. Draw it with render::gpu's `LayerSource::Nv12Texture`. The
/// decoder reuses the texture once every copy of this is dropped.
#[derive(Clone, Debug)]
pub struct CardFrame {
    pub texture: wgpu::Texture,
    /// How the file's colours were stored: a full-range file (screen and game recordings often are) read as video
    /// range looks far too contrasty.
    pub yuv: crate::render::gpu::Yuv,
    /// Held while the picture is in use; the decoder's pool watches it.
    #[allow(dead_code)] // held, never read
    pub keep: Arc<()>,
    /// The copy that put the picture here, when it may still be under way (it is made on the decoders' own
    /// device): `ready` waits for it. None: there already.
    pub copying: Option<Arc<dyn CardCopy>>,
}

/// A copy onto the graphics card still finishing (card.rs).
pub trait CardCopy: Send + Sync + std::fmt::Debug {
    /// Waits (at most half a second) until the copy is done.
    fn wait(&self);
}

impl CardFrame {
    /// The picture's texture, once the copy that put it there is done: call before drawing with it. The decoder
    /// doesn't wait for its copy itself, so it goes on decoding; by the time a picture is drawn its copy is
    /// usually long done.
    pub fn ready(&self) -> &wgpu::Texture {
        if let Some(c) = &self.copying { c.wait(); }
        &self.texture
    }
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

    /// From now on, video decoded on the graphics chip stays there: pictures come as `Frame::card` textures on
    /// `device`, which must be a Direct3D 12 device on the same graphics chip with `Features::TEXTURE_FORMAT_NV12`
    /// (otherwise, and elsewhere than Windows, nothing changes and this is false). Only for a caller that draws
    /// every picture with the GPU renderer: such frames have no bytes. Files opened before keep their decoders
    /// until they are next opened. `None` goes back to pictures in memory.
    #[allow(dead_code)] // for the Program monitor's GPU path
    pub fn send_to_card(&self, device: Option<&wgpu::Device>) -> bool { self.inner.send_to_card(device) }

    /// The memory preview pictures may take now (set from the computer's free memory, and the card's when pictures
    /// stay there), in bytes.
    #[allow(dead_code)]
    pub fn budget(&self) -> usize { self.inner.budget() }

    /// As `send_to_card(Some(device))`, saying why not when the pictures can't stay on it (for the self-test).
    #[allow(dead_code)]
    pub fn send_to_card_or_why(&self, device: &wgpu::Device) -> Result<(), String> { self.inner.send_to_card_or_why(device) }

    /// A small picture for the timeline (about `width` pixels wide). Lower priority than `frame`.
    pub fn thumbnail(&self, path: &Path, t: Time, width: u32) -> Option<Arc<Frame>> { self.inner.thumbnail(path, t, width) }

    /// True when something was decoded since the last call: the screen should be drawn again.
    pub fn take_news(&self) -> bool { self.inner.take_news() }

    /// Called from the decoding threads whenever an asked-for picture or thumbnail arrives, so the app can sleep
    /// until then instead of checking `take_news` on a timer. `take_news` keeps working either way.
    pub fn set_waker(&self, waker: Box<dyn Fn() + Send + Sync>) { self.inner.set_waker(waker) }

    /// Makes small pictures through a video file in the background, behind everything else (`length`: the file's
    /// length), so that scrubbing anywhere in it shows one at once while the exact picture is decoded. Call it when a
    /// file first shows in the preview. Elsewhere than Windows: nothing.
    #[allow(dead_code)]
    pub fn warm(&self, path: &Path, length: Time) {
        #[cfg(windows)]
        self.inner.warm(path, length);
        #[cfg(not(windows))]
        let _ = (path, length);
    }

    /// The picture of `path` at media time `t` if it is decoded at this size already. Asks the decoders for nothing
    /// (for drawing frames ahead of the playhead from what reading ahead has decoded). Elsewhere than Windows: None.
    #[allow(dead_code)]
    pub fn cached(&self, path: &Path, t: Time, max_width: u32) -> Option<Arc<Frame>> {
        #[cfg(windows)]
        return self.inner.cached(path, t, max_width);
        #[cfg(not(windows))]
        { let _ = (path, t, max_width); None }
    }

    /// Gets the picture of `path` at media time `t` decoded before it is needed: call it while playing for the
    /// next clip (from about a second before the cut), so the cut doesn't stutter. Runs on a thread of its own, so
    /// it never slows the clip playing now, even when both are parts of the same file. Does nothing when playback
    /// will reach that picture anyway, or elsewhere than Windows.
    #[allow(dead_code)]
    pub fn prefetch(&self, path: &Path, t: Time, max_width: u32) {
        #[cfg(windows)]
        self.inner.prefetch(path, t, max_width);
        #[cfg(not(windows))]
        let _ = (path, t, max_width);
    }
}

/// How the picture decoding is keeping up, for the preview-quality readout. Counters run from the app's start;
/// the rates cover about the last half second.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct MediaStats {
    /// Pictures the decoders turned out per second (including ones passed over on the way to an asked time).
    pub decode_fps: f64,
    /// Pictures made ready for the screen per second.
    pub ready_fps: f64,
    pub frames_decoded: u64,
    /// Pictures asked for while playing that weren't decoded in time (each counted once).
    pub frames_dropped: u64,
    /// Jumps to a key frame (scrubbing, or the playhead moving).
    pub seeks: u64,
    /// Pictures decoded ahead of the playhead, ready to show (the file playing last).
    pub buffered: usize,
    /// Decoders open now on the graphics chip, and on the processor (no hardware decoder for that file's format).
    pub gpu_decoders: usize,
    pub cpu_decoders: usize,
    /// Where the time of the last scrub went (None before the first).
    pub last_scrub: Option<scheduler::ScrubTiming>,
    /// Milliseconds a picture took lately to decode, and to copy out (or hand to the graphics card's renderer).
    pub read_ms: f64,
    pub picture_ms: f64,
}

/// How the picture decoding is keeping up (see `MediaStats`). Cheap: call it every frame if needed.
#[allow(dead_code)]
pub fn stats() -> MediaStats { scheduler::Stats::global().snapshot() }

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
    /// How loud it is over the timeline (volume keyframes, fades or transitions); None: `volume` with the fades.
    pub loudness: Option<Arc<audio_fx::Loudness>>,
    /// Its track's fader × the master, and pan.
    pub mix: mix::TrackMix,
    /// Its switched-on audio effects with the clip (for their keyframes' source times); None: no effects.
    pub effects: Option<Arc<ClipEffects>>,
    /// Its track's place in the played project (`mix::Played`), for its lane.
    pub track: usize,
    /// The timeline track whose meter shows it (for a compound clip's content, the compound clip's track).
    pub meter: usize,
    /// The censored words on this sound track of the clip.
    pub censors: Arc<Vec<maths::CensorSpan>>,
}

/// A clip's audio effects, as playback runs them.
#[derive(Clone, Debug, PartialEq)]
pub struct ClipEffects {
    pub clip: Clip,
    pub effects: Vec<audio_fx::AudioEffect>,
}

impl SoundClip {
    /// Just a file's sound with a volume and fades, on track 0 (no keyframes, effects or mixer).
    #[allow(dead_code)]
    pub fn plain(path: PathBuf, start: Time, duration: Time, source_start: Time, speed: f64, volume: f64) -> SoundClip {
        SoundClip {
            path, start, duration, source_start, speed, volume, fade_in: Time::ZERO, fade_out: Time::ZERO,
            loudness: None, mix: mix::TrackMix::UNITY, effects: None, track: 0, meter: 0, censors: Default::default(),
        }
    }

    /// The timeline stretch it is heard in (past its edges under transitions).
    pub fn heard(&self) -> (Time, Time) {
        match &self.loudness {
            Some(l) => (l.first, l.last),
            None => (self.start, self.start + self.duration),
        }
    }
}

/// What the sound player plays: every clip that is heard (audio clips, and video clips that play their own sound;
/// not muted; on tracks heard by the mixer's mute and solo), with its loudness (volume keyframes, fades,
/// transitions), its track's fader, master and pan, and its audio effects, in timeline order. Give it to
/// `AudioPlayer::play` / `update`.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn sound_clips(project: &Project, media_folder: &Path) -> Vec<SoundClip> { played_clips(&mix::Played::of(project), media_folder) }

fn played_clips(played: &mix::Played, media_folder: &Path) -> Vec<SoundClip> {
    let project = &played.project;
    let mut out: Vec<SoundClip> = mix::heard_clips(played)
        .into_iter()
        .flat_map(|h| {
            let clip = &project.tracks[h.track].clips[h.clip];
            let Some(item) = project.media_item(clip.media_id) else { return vec![] };
            let effects = audio_fx::AudioEffect::of_clip(clip);
            let effects = (!effects.is_empty()).then(|| Arc::new(ClipEffects { clip: clip.clone(), effects }));
            let loudness = Arc::new(h.loudness);
            // A clip plays one sound track of its file, or all of them mixed: one voice for each.
            let mut streams = project.audio_streams_of(clip);
            if streams.is_empty() { streams.push(0); }
            streams.into_iter().map(|s| SoundClip {
                path: maths::stream_path(&media_folder.join(&item.file_name), s.max(0) as usize),
                start: clip.start,
                duration: clip.duration,
                source_start: clip.source_start,
                speed: clip.speed,
                volume: clip.volume,
                fade_in: clip.fade_in,
                fade_out: clip.fade_out,
                loudness: Some(loudness.clone()),
                mix: h.mix,
                effects: effects.clone(),
                track: h.track,
                meter: h.meter,
                censors: Arc::new(maths::CensorSpan::of_clip(clip, s)),
            }).collect()
        })
        .collect();
    out.sort_by_key(|c| c.heard().0);
    out
}

/// What playback plays: the heard clips and, when the project has routing (track or master effects, submixes,
/// sends), the lanes they go through (`lanes`). Without routing the clips carry their fader and pan themselves.
#[derive(Clone, Debug, PartialEq, Default)]
pub struct SoundMix {
    pub clips: Vec<SoundClip>,
    pub routing: Option<Arc<lanes::RoutingPlan>>,
}

impl From<Vec<SoundClip>> for SoundMix {
    fn from(clips: Vec<SoundClip>) -> SoundMix { SoundMix { clips, routing: None } }
}

/// The project's sound for playback: `sound_clips` with the routing.
pub fn sound_mix(project: &Project, media_folder: &Path) -> SoundMix {
    let played = mix::Played::of(project);
    SoundMix { clips: played_clips(&played, media_folder), routing: mix::routing_plan(&played).map(Arc::new) }
}

/// One channel of the meters, dBFS (never under `AudioLevels::FLOOR`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ChannelLevel {
    pub peak: f64,
    pub rms: f64,
}

impl ChannelLevel {
    /// At or over full scale since the last reading.
    #[allow(dead_code)]
    pub fn clipped(&self) -> bool { self.peak >= 0.0 }
}

/// The mix's level now (`AudioPlayer::meters`): left and right, the momentary loudness (LUFS, None while silent),
/// and each track's peak (dBFS, by the track's place in the project; tracks not playing read `FLOOR`).
#[derive(Clone, Debug, PartialEq)]
pub struct AudioLevels {
    pub channels: [ChannelLevel; 2],
    pub momentary: Option<f64>,
    pub tracks: Vec<[f64; 2]>,
    /// Each submix's, by its place in the mixer (dBFS, left and right).
    pub submixes: Vec<[f64; 2]>,
    /// Each send's, what it takes to its submix, by `mix::send_order`.
    pub sends: Vec<[f64; 2]>,
}

impl AudioLevels {
    pub const FLOOR: f64 = -90.0;
    pub fn silent() -> AudioLevels {
        let c = ChannelLevel { peak: Self::FLOOR, rms: Self::FLOOR };
        AudioLevels { channels: [c, c], momentary: None, tracks: vec![], submixes: vec![], sends: vec![] }
    }
}

/// Measures the loudness (EBU R128: integrated, range, true peak, loudest momentary and short-term) of the
/// project's mix over `range` (None: the whole timeline), as export mixes it. Reads every file of the stretch:
/// call it on a background thread. `progress` gets 0…1; `cancelled` is asked as it goes (then it gives Err).
/// Elsewhere than Windows nothing can be read: Err.
#[allow(dead_code)]
pub fn measure_loudness(project: &Project, media_folder: &Path, range: Option<TimeRange>, progress: &mut dyn FnMut(f64),
                        cancelled: &dyn Fn() -> bool) -> Result<audio_fx::LoudnessReport, String> {
    let range = range.unwrap_or(TimeRange::new(Time::ZERO, project.duration()));
    imp::check_sound_reading()?;
    mix::measure(project, media_folder, Box::new(imp::open_sound_source), range, progress, cancelled)
}

/// The gain in dB that brings a measured mix to a loudness target (None for silence): for the export's finish
/// (`mix::FinishedMix`) or for turning clips up and down.
#[allow(dead_code)]
pub fn normalising_gain(report: &audio_fx::LoudnessReport, target: audio_fx::LoudnessTarget) -> Option<f64> {
    report.gain_to(target)
}

/// The width pictures are decoded and drawn at for something shown `w` pixels wide: one of a few steps at or above
/// it, so that resizing the window or moving it to a monitor of another scale doesn't decode and draw everything
/// again at each new width.
pub fn width_step(w: u32) -> u32 { maths::width_step(w) }

/// Opens a file's sound for the 48 kHz mix (`mix::OfflineMix`), from a time of the file. Windows only.
#[allow(dead_code)]
pub fn open_sound_source(path: &Path, from: Time) -> Result<Box<dyn mix::SoundSource>, String> {
    imp::open_sound_source(path, from)
}

/// Plays the project's sound and is the clock playback follows: the picture shows what is being heard.
pub struct AudioPlayer { inner: imp::AudioPlayer }

impl AudioPlayer {
    pub fn new() -> AudioPlayer { AudioPlayer { inner: imp::AudioPlayer::new() } }

    /// Starts playing the mix from timeline time `from`. Replaces whatever was playing.
    pub fn play(&mut self, mix: impl Into<SoundMix>, from: Time) { self.inner.play(mix.into(), from) }

    /// Plays the sound of scrubbing or shuttling (`scrub_sound`) until `play` or `stop`; `position` stays None.
    pub fn scrub(&mut self, feed: std::sync::Arc<scrub_sound::ScrubFeed>) { self.inner.scrub(feed) }

    /// Changes the mix while playing (an edit was made), keeping the place.
    pub fn update(&mut self, mix: impl Into<SoundMix>) { self.inner.update(mix.into()) }

    pub fn stop(&mut self) { self.inner.stop() }

    /// The timeline time being heard now, while playing; None when stopped. Without a sound device it still runs,
    /// on the system clock.
    pub fn position(&self) -> Option<Time> { self.inner.position() }

    /// Recent loudness, 0…1, left and right (for the level meter).
    pub fn levels(&self) -> (f32, f32) { self.inner.levels() }

    /// The meters since the last call (about 20 times a second): left and right peak and RMS, the momentary
    /// loudness and each track's peak. Silent while stopped.
    #[allow(dead_code)]
    pub fn meters(&self) -> AudioLevels { self.inner.meters() }

    /// The highest peak (dBFS) since `reset_peak_hold`, for a "peak hold" number.
    #[allow(dead_code)]
    pub fn peak_hold(&self) -> f64 { self.inner.peak_hold() }
    #[allow(dead_code)]
    pub fn reset_peak_hold(&self) { self.inner.reset_peak_hold() }
}

/// Speakers were chosen in Preferences: the player opens them when playback next starts.
pub fn output_device_changed() { imp::output_changed() }

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::audio_streams::MediaAudioStream;
    use editor_core::{Id, MediaItem, MediaKind, PlaceMode};

    fn project_with_three_tracks(play: Option<i64>) -> Project {
        let mut p = Project::new("Streams");
        let mut item = MediaItem { id: Id::new(), name: "game".into(), kind: MediaKind::Video, file_name: "game.mkv".into(), duration: Time::seconds(10.0),
            width: 1920, height: 1080, frame_rate: None, has_audio: true, extra: Default::default() };
        item.set_audio_streams(Some((0..3).map(|i| MediaAudioStream { index: i, track_id: i + 1, channels: 2, name: None, language: None,
            duration: Time::seconds(10.0), enabled: true }).collect()));
        p.media.push(item.clone());
        let track = p.track_for(MediaKind::Video).unwrap();
        let clip = p.insert(item.id, track, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        p.adjust(clip.id, |c| c.audio_stream = play).unwrap();
        p
    }

    #[test]
    fn a_clip_playing_every_sound_track_gives_one_voice_for_each() {
        let p = project_with_three_tracks(Some(Clip::ALL_AUDIO_STREAMS));
        let clips = sound_clips(&p, Path::new("media"));
        let paths: Vec<_> = clips.iter().filter(|c| c.path.to_string_lossy().contains("game.mkv")).map(|c| maths::split_stream_path(&c.path)).collect();
        assert_eq!(paths.len(), 3, "{paths:?}");
        let mut tracks: Vec<usize> = paths.iter().map(|p| p.1).collect();
        tracks.sort();
        assert_eq!(tracks, vec![0, 1, 2]);
    }

    #[test]
    fn a_clip_playing_one_sound_track_gives_one_voice_for_it() {
        let p = project_with_three_tracks(Some(2));
        let clips = sound_clips(&p, Path::new("media"));
        let paths: Vec<_> = clips.iter().map(|c| maths::split_stream_path(&c.path).1).collect();
        assert_eq!(paths, vec![2]);
        let first = project_with_three_tracks(None);
        assert_eq!(sound_clips(&first, Path::new("media")).iter().map(|c| maths::split_stream_path(&c.path).1).collect::<Vec<_>>(), vec![0]);
    }
}
