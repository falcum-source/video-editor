//! The export from start to end, frame by frame: what is on screen is drawn, what is heard is mixed, and both go
//! to the encoder, which runs on its own thread so drawing the next frame overlaps encoding this one. The files
//! are read by a `Media` and written by an `Encoder` (Media Foundation on Windows; stand-ins in the tests).

use super::picture::{self, Look, Picture};
use super::plan::{self, Timeline, TransitionLook, FLICKS_PER_SAMPLE};
use super::sound::{self, ClipSound, SoundSource};
use super::title::TitleLook;
use super::{ExportSettings, Shared};
use crossbeam_channel::bounded;
use editor_core::{MediaKind, Project, Time};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub const CANCELLED: &str = "The export was cancelled.";

/// A video file's pictures, decoded in order from where it was opened.
pub trait VideoSource {
    /// Moves on to the frame showing at this time of the file. Times only grow; past the end the last frame stays.
    fn advance(&mut self, source_time: Time);
    /// The current frame, upright. None before anything could be decoded.
    fn picture(&self) -> Option<&Picture>;
}

/// Opens what the export reads.
pub trait Media {
    /// A video file's pictures from `from` on (one seek, then decoded in order).
    fn video(&mut self, path: &Path, from: Time) -> Result<Box<dyn VideoSource>, String>;
    /// A picture file, upright, no larger than needed for `max_side` pixels.
    fn still(&mut self, path: &Path, max_side: u32) -> Result<Picture, String>;
    /// A title the size of the frame, transparent around its words.
    fn title(&mut self, look: &TitleLook, width: u32, height: u32) -> Result<Picture, String>;
    /// A file's sound from `from` on.
    fn sound(&mut self, path: &Path, from: Time) -> Result<Box<dyn SoundSource>, String>;
}

/// Writes the file. Times and lengths are in 100 ns steps.
pub trait Encoder {
    fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String>;
    /// 48 kHz stereo, 16-bit.
    fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String>;
    /// Finishes the file.
    fn finish(self: Box<Self>) -> Result<(), String>;
}

/// Makes the encoder on the encoder's own thread (Windows' media objects belong to the thread that made them).
pub type MakeEncoder = Box<dyn FnOnce() -> Result<Box<dyn Encoder>, String> + Send>;

enum Visual {
    Video(Box<dyn VideoSource>),
    Still(Arc<Picture>),
    Nothing,
}

/// One frame for the encoder; sent back afterwards so its buffers are used again.
struct Packet {
    frame: i64,
    nv12: Vec<u8>,
    pcm: Vec<i16>,
    first_sample: i64,
}

/// Exports the whole project. A file that can't be read is drawn black and silent and is listed in
/// `shared.missing`; the export goes on.
pub fn run(project: &Project, folder: &Path, settings: &ExportSettings, media: &mut dyn Media, make_encoder: MakeEncoder,
           shared: &Shared) -> Result<(), String> {
    let rate = settings.frame_rate;
    let (width, height) = (settings.width, settings.height);
    let timeline = Timeline::new(project);
    let sounds = plan::sounds(project, &timeline);
    let total = plan::frame_count(project.duration(), rate);
    if total == 0 { return Err("There is nothing to export: the timeline is empty.".into()); }
    let threads = picture::threads();

    let (to_encoder, packets) = bounded::<Packet>(3);
    let (recycle, recycled) = bounded::<Packet>(4);
    std::thread::scope(|scope| {
        let encoder = std::thread::Builder::new().name("export encoder".into()).spawn_scoped(scope, move || {
            let mut encoder = make_encoder()?;
            for p in packets.iter() {
                if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
                let (t0, t1) = (plan::to_100ns(plan::frame_time(p.frame, rate)), plan::to_100ns(plan::frame_time(p.frame + 1, rate)));
                encoder.video(&p.nv12, t0, t1 - t0)?;
                if !p.pcm.is_empty() {
                    let a0 = plan::sample_to_100ns(p.first_sample);
                    let a1 = plan::sample_to_100ns(p.first_sample + (p.pcm.len() / 2) as i64);
                    encoder.audio(&p.pcm, a0, a1 - a0)?;
                }
                let _ = recycle.try_send(p);
            }
            if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
            encoder.finish()
        }).map_err(|e| format!("Couldn't start the encoder: {e}"))?;

        let mut canvas = Picture::new(width, height);
        let mut visuals: HashMap<(usize, usize), Visual> = HashMap::new();
        let mut stills: HashMap<PathBuf, Arc<Picture>> = HashMap::new();
        let mut missing: HashSet<String> = HashSet::new();
        let mut next_sound = 0;
        let mut playing: Vec<ClipSound> = vec![];
        let mut mix: Vec<f32> = vec![];
        let still_side = width.max(height) * 2;

        for n in 0..total {
            if shared.is_cancelled() { break; }
            let t = plan::frame_time(n, rate);
            let layers = timeline.layers_at(project, t);
            visuals.retain(|k, _| layers.iter().any(|l| (l.track, l.clip) == *k));
            stills.retain(|_, p| Arc::strong_count(p) > 1);

            // The picture.
            canvas.fill([0, 0, 0, 255]);
            for layer in &layers {
                let clip = &project.tracks[layer.track].clips[layer.clip];
                let Some(item) = project.media_item(clip.media_id) else { continue };
                let tr = layer.transition.map(|tr| plan::transition_look(&tr, t)).unwrap_or(TransitionLook::NONE);
                let strength = plan::strength(clip, t) * tr.strength;
                if !tr.shown || strength <= 0.001 { continue; }
                let visual = visuals.entry((layer.track, layer.clip)).or_insert_with(|| {
                    let path = folder.join(&item.file_name);
                    let opened = match item.kind {
                        MediaKind::Video => media.video(&path, clip.source_time(t).max(Time::ZERO)).map(Visual::Video),
                        MediaKind::Image => match stills.get(&path) {
                            Some(p) => Ok(Visual::Still(p.clone())),
                            None => media.still(&path, still_side).map(|p| {
                                let p = Arc::new(p);
                                stills.insert(path.clone(), p.clone());
                                Visual::Still(p)
                            }),
                        },
                        MediaKind::Title => {
                            return media.title(&TitleLook::read(clip.title.as_ref()), width, height)
                                .map(|p| Visual::Still(Arc::new(p))).unwrap_or(Visual::Nothing);
                        }
                        MediaKind::Audio => Ok(Visual::Nothing),
                    };
                    opened.unwrap_or_else(|_| {
                        missing.insert(item.file_name.clone());
                        Visual::Nothing
                    })
                });
                let picture: &Picture = match visual {
                    Visual::Video(v) => {
                        v.advance(clip.source_time(t));
                        match v.picture() { Some(p) => p, None => continue }
                    }
                    Visual::Still(p) => p,
                    Visual::Nothing => continue,
                };
                // A title is drawn the frame's size; a file's own size against the project's, for "Original".
                let original = if item.kind == MediaKind::Title { 1.0 }
                    else { item.width as f64 / project.settings.width.max(1) as f64 };
                let m = plan::placement((picture.width as f64, picture.height as f64), (width as f64, height as f64),
                                        &clip.transform, original);
                picture::draw(&mut canvas, picture, &m, &Look { strength: strength as f32, dip: tr.dip, wipe: tr.wipe },
                              threads);
            }

            // The sound of this frame.
            let s0 = plan::sample_index(t);
            let s1 = plan::sample_index(plan::frame_time(n + 1, rate));
            let until = Time(s1 * FLICKS_PER_SAMPLE);
            while next_sound < sounds.len() && sounds[next_sound].envelope.first < until {
                let s = sounds[next_sound];
                next_sound += 1;
                let clip = &project.tracks[s.track].clips[s.clip];
                let Some(item) = project.media_item(clip.media_id) else { continue };
                let from = clip.source_time(s.envelope.first).max(Time::ZERO);
                let path = folder.join(&item.file_name);
                match media.sound(&path, from) {
                    Ok(source) => playing.push(ClipSound::new(source, clip, s.envelope)),
                    // A video file that is there but has no sound isn't missing.
                    Err(_) if path.exists() => {}
                    Err(_) => { missing.insert(item.file_name.clone()); }
                }
            }
            mix.clear();
            mix.resize((s1 - s0).max(0) as usize * 2, 0.0);
            for p in &mut playing { p.mix_into(&mut mix, s0); }
            playing.retain(|p| !p.finished_by(s1));

            let mut packet = recycled.try_recv().unwrap_or(Packet { frame: 0, nv12: vec![], pcm: vec![], first_sample: 0 });
            packet.frame = n;
            packet.first_sample = s0;
            picture::to_nv12(&canvas, &mut packet.nv12, threads);
            sound::to_pcm16(&mix, &mut packet.pcm);
            // The encoder stopped (it failed): its error is the export's.
            if to_encoder.send(packet).is_err() { break; }
            shared.set_progress(0.99 * (n + 1) as f32 / total as f32);
        }
        drop(to_encoder);
        let mut names: Vec<String> = missing.into_iter().collect();
        names.sort();
        *shared.missing.lock() = names;
        let result = encoder.join().unwrap_or_else(|_| Err("The encoder stopped unexpectedly.".into()));
        if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
        result
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::{Codec, Quality};
    use editor_core::{Clip, FrameRate, MediaItem, TrackKind, Transition, TransitionKind};
    use parking_lot::Mutex;

    /// Every frame of a file is one flat colour: its blue is the frame's number (at 10 frames a second).
    struct Counting { frame: Option<i64>, picture: Picture }
    impl VideoSource for Counting {
        fn advance(&mut self, source_time: Time) {
            let n = (source_time.as_seconds() * 10.0).floor().max(0.0) as i64;
            if self.frame != Some(n) {
                self.frame = Some(n);
                self.picture.fill([(n * 20).min(255) as u8, 0, 0, 255]);
            }
        }
        fn picture(&self) -> Option<&Picture> { self.frame.map(|_| &self.picture) }
    }

    struct Tone;
    impl SoundSource for Tone {
        fn rate(&self) -> u32 { 48_000 }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> { Some((0, vec![0.5; 2 * 48_000 * 60])) }
    }

    #[derive(Default)]
    struct FakeMedia { opened: Vec<(String, Time)> }
    impl Media for FakeMedia {
        fn video(&mut self, path: &Path, from: Time) -> Result<Box<dyn VideoSource>, String> {
            if path.ends_with("missing.mp4") { return Err("no file".into()); }
            self.opened.push((path.file_name().unwrap().to_string_lossy().into(), from));
            Ok(Box::new(Counting { frame: None, picture: Picture::new(16, 8) }))
        }
        fn still(&mut self, _: &Path, _: u32) -> Result<Picture, String> { Err("none".into()) }
        fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> { Ok(Picture::new(w, h)) }
        fn sound(&mut self, path: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> {
            if path.ends_with("missing.mp4") { return Err("no file".into()); }
            Ok(Box::new(Tone))
        }
    }

    #[derive(Default, Clone)]
    struct Written { frames: Vec<(i64, i64, u8)>, audio: Vec<(i64, i64, usize, i16)>, finished: bool }
    struct FakeEncoder(Arc<Mutex<Written>>);
    impl Encoder for FakeEncoder {
        fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String> {
            self.0.lock().frames.push((time, duration, nv12[0]));
            Ok(())
        }
        fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String> {
            self.0.lock().audio.push((time, duration, pcm.len(), pcm[0]));
            Ok(())
        }
        fn finish(self: Box<Self>) -> Result<(), String> { self.0.lock().finished = true; Ok(()) }
    }

    fn project(files: &[&str]) -> Project {
        let mut p = Project::new("T");
        p.settings.frame_rate = FrameRate::FPS25;
        p.settings.width = 16;
        p.settings.height = 8;
        let mut at = Time::ZERO;
        for f in files {
            let item = MediaItem { id: Default::default(), name: f.to_string(), kind: MediaKind::Video,
                file_name: f.to_string(), duration: Time::seconds(10.0), width: 16, height: 8, frame_rate: None,
                has_audio: true, extra: Default::default() };
            p.tracks[0].clips.push(Clip::new(item.id, at, Time::seconds(1.0)));
            at += Time::seconds(1.0);
            p.media.push(item);
        }
        p
    }

    fn export(p: &Project, media: &mut FakeMedia, shared: &Shared) -> (Result<(), String>, Written) {
        let written = Arc::new(Mutex::new(Written::default()));
        let w = written.clone();
        let settings = ExportSettings { width: 16, height: 8, frame_rate: p.settings.frame_rate, quality: Quality::High, codec: Codec::H264 };
        let result = run(p, Path::new("media"), &settings, media, Box::new(move || Ok(Box::new(FakeEncoder(w)) as Box<dyn Encoder>)), shared);
        let out = written.lock().clone();
        (result, out)
    }

    #[test]
    fn every_frame_and_its_sound_reach_the_encoder() {
        let p = project(&["a.mp4", "b.mp4"]);
        let shared = Shared::default();
        let mut media = FakeMedia::default();
        let (result, w) = export(&p, &mut media, &shared);
        assert_eq!(result, Ok(()));
        assert!(w.finished);
        assert_eq!(w.frames.len(), 50);
        assert_eq!((w.frames[1].0, w.frames[1].1), (400_000, 400_000));
        // Sound pieces follow each other with no gap: 1920 samples a frame at 25 fps.
        assert!(w.audio.iter().all(|a| a.2 == 1920 * 2));
        assert!(w.audio.windows(2).all(|p| p[0].0 + p[0].1 == p[1].0));
        assert_eq!(w.audio[0].3, 16384);
        // Each file opened once, at the start of its clip.
        assert_eq!(media.opened, vec![("a.mp4".to_string(), Time::ZERO), ("b.mp4".to_string(), Time::ZERO)]);
        assert!(shared.missing.lock().is_empty());
        // Frames get brighter as the clip's frame number (its blue) grows.
        assert!(w.frames[9].2 > w.frames[0].2);
    }

    #[test]
    fn a_missing_file_is_black_and_silent_and_listed() {
        let p = project(&["missing.mp4"]);
        let shared = Shared::default();
        let (result, w) = export(&p, &mut FakeMedia::default(), &shared);
        assert_eq!(result, Ok(()));
        assert!(w.frames.iter().all(|f| f.2 == 16));
        assert!(w.audio.iter().all(|a| a.3 == 0));
        assert_eq!(*shared.missing.lock(), vec!["missing.mp4".to_string()]);
    }

    #[test]
    fn transitions_open_the_incoming_clip_before_its_start() {
        let mut p = project(&["a.mp4", "b.mp4"]);
        p.tracks[0].clips[1].source_start = Time::seconds(2.0);
        p.tracks[0].clips[1].transition_in = Some(Transition { kind: TransitionKind::CrossDissolve, duration: Time::seconds(0.4) });
        let mut media = FakeMedia::default();
        let (result, _) = export(&p, &mut media, &Shared::default());
        assert_eq!(result, Ok(()));
        // Opened during the transition (from its first frame that shows), before the clip's own start at 2 s.
        let (name, from) = &media.opened[1];
        assert_eq!(name, "b.mp4");
        assert!(*from >= Time::seconds(1.8) && *from < Time::seconds(1.9), "{from:?}");
    }

    #[test]
    fn cancelling_stops_and_says_so() {
        let p = project(&["a.mp4"]);
        let shared = Shared::default();
        shared.cancel.store(true, std::sync::atomic::Ordering::SeqCst);
        let (result, w) = export(&p, &mut FakeMedia::default(), &shared);
        assert_eq!(result, Err(CANCELLED.to_string()));
        assert!(!w.finished);
    }

    #[test]
    fn an_empty_project_is_refused() {
        let mut p = Project::new("Empty");
        p.add_track(TrackKind::Video);
        assert!(export(&p, &mut FakeMedia::default(), &Shared::default()).0.is_err());
    }

    #[test]
    fn an_encoder_that_fails_fails_the_export() {
        let p = project(&["a.mp4"]);
        let settings = ExportSettings::for_project(&p);
        let result = run(&p, Path::new("m"), &settings, &mut FakeMedia::default(), Box::new(|| Err("No encoder".into())),
                         &Shared::default());
        assert_eq!(result, Err("No encoder".into()));
    }
}
