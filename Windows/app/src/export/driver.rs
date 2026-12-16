//! The export from start to end, frame by frame: what is on screen is drawn, what is heard is mixed, and both go
//! to the encoder, which runs on its own thread so drawing the next frame overlaps encoding this one. The files
//! are read by a `Media` and written by an `Encoder` (Media Foundation on Windows; stand-ins in the tests).

use super::picture::{self, Picture};
use super::plan::{self, Role, Timeline, TransitionLook, FLICKS_PER_SAMPLE};
use super::sound::{self, ClipSound, SoundSource};
use super::title::TitleLook;
use super::{ExportSettings, Shared};
use crossbeam_channel::bounded;
use parking_lot::Mutex;
use std::any::Any;
use crate::render::{self, blend, place, place::Placed, title_motion, transitions, ClipLook, Image, LutLibrary};
use crate::render::gpu::{Encoding, GpuRenderer, LayerInput, LayerSource};
use editor_core::{Clip, ContentIds, Id, MediaItem, MediaKind, Project, Time, TimeRange};
use editor_core::hdr::ProjectDynamicRange;
use crate::media::audio_fx::LoudnessTarget;
use crate::media::mix::{self, FinishedMix, OfflineMix, OpenSound, TrackMix};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub const CANCELLED: &str = "The export was cancelled.";

/// A video file's pictures, decoded in order from where it was opened.
pub trait VideoSource {
    /// Moves on to the frame showing at this time of the file. Times only grow; past the end the last frame stays.
    fn advance(&mut self, source_time: Time);
    /// Moves on to what `clip` shows at timeline time `t` (a slowed clip's in-between frame, `tween`).
    fn advance_for(&mut self, clip: &Clip, t: Time) { self.advance(clip.source_time(t)); }
    /// The current frame, upright. None before anything could be decoded.
    fn picture(&self) -> Option<&Picture>;
    /// The current frame when it stays on the graphics card (zero-copy decoding): drawn by the GPU renderer in
    /// preference to `picture`, which may then be None.
    fn card(&self) -> Option<&crate::media::CardFrame> { None }
    /// The current frame as decoded (straight RGBA, and its 10 bits for an HDR file), when the source has it: the
    /// card renderer takes it as it is, so `picture` (converted on the processor) isn't needed for the card.
    fn frame(&self) -> Option<&crate::media::Frame> { None }
}

/// Opens what the export reads.
pub trait Media {
    /// A video file's pictures from `from` on (one seek, then decoded in order).
    fn video(&mut self, path: &Path, from: Time) -> Result<Box<dyn VideoSource>, String>;
    /// The same, decoded into memory (for a slowed clip's in-between frames, `tween`). None where this media
    /// can't (the clip's frames are then shown as they are).
    fn video_in_memory(&mut self, _path: &Path, _from: Time) -> Option<Result<Box<dyn VideoSource>, String>> { None }
    /// A picture file, upright, no larger than needed for `max_side` pixels.
    fn still(&mut self, path: &Path, max_side: u32) -> Result<Picture, String>;
    /// A title the size of the frame, transparent around its words.
    fn title(&mut self, look: &TitleLook, width: u32, height: u32) -> Result<Picture, String>;
    /// A file's sound from `from` on.
    fn sound(&mut self, path: &Path, from: Time) -> Result<Box<dyn SoundSource>, String>;
    /// From now on, decode video so that it stays on the graphics card, as `VideoSource::card` pictures on
    /// `device`, where it can. False (and nothing changes) where it can't.
    fn use_card(&mut self, _device: &wgpu::Device) -> bool { false }
}

/// Writes the file. Times and lengths are in 100 ns steps.
pub trait Encoder {
    fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String>;
    /// A 10-bit frame (P010: NV12's layout, each value in the top 10 bits of 16). An encoder that only takes 8 bits
    /// gets it rounded to NV12.
    fn video_p010(&mut self, p010: &[u16], time: i64, duration: i64) -> Result<(), String> {
        let mut nv12 = vec![];
        picture::p010_to_nv12(p010, &mut nv12);
        self.video(&nv12, time, duration)
    }
    /// A frame left on the graphics card (`CardOutput::frame`): only an encoder whose writer took the card output
    /// is given these.
    fn video_card(&mut self, _frame: &(dyn Any + Send), _time: i64, _duration: i64) -> Result<(), String> {
        Err("This encoder takes no frames on the graphics card.".into())
    }
    /// 48 kHz stereo, 16-bit.
    fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String>;
    /// Finishes the file.
    fn finish(self: Box<Self>) -> Result<(), String>;
}

/// Frames handed from the card renderer to the encoder without leaving the card (export/windows_card_out.rs).
pub(crate) trait CardOutput: Send + Sync {
    /// Whether the encoder takes them; None until its writer has started.
    fn taken(&self) -> Option<bool>;
    /// Has the renderer write `frame` (its 8-bit output) where `frame` below copies it from.
    fn draw_into(&self, gpu: &mut GpuRenderer, frame: &wgpu::Texture);
    /// The frame `draw_into` wrote, copied into a texture of the encoder's, for the frame at `time` (100 ns).
    /// None when it can't be (then the frame is read back as before).
    fn frame(&self, time: i64) -> Option<Box<dyn Any + Send>>;
    /// A frame's NV12, read back (for checking the first one).
    fn read_back(&self, frame: &(dyn Any + Send)) -> Option<Vec<u8>>;
    fn as_any(&self) -> &dyn Any;
}

/// Where an export's card output waits for the encoder's writer (Shared::card_out_slot).
pub(crate) type CardOutSlot = Arc<Mutex<Option<Arc<dyn CardOutput>>>>;

/// Makes the encoder on the encoder's own thread (Windows' media objects belong to the thread that made them).
pub type MakeEncoder = Box<dyn FnOnce() -> Result<Box<dyn Encoder>, String> + Send>;

enum Visual {
    Video(Box<dyn VideoSource>),
    /// A picture file or a title, in linear light, made once.
    Still(Arc<Image>),
    Nothing,
}

/// A picture file or title kept on the card: the picture (so its address stays its own), its texture, and a
/// title's words' middle (for its animation).
type KeptStill = (Arc<Image>, wgpu::Texture, Option<(f32, f32)>);

/// Draws the frames: every clip's picture with its look (src/render), placed, through its transition, mixed over
/// what is under it by its blend mode, in linear light as the iPad's compositor does (`Compositor.draw`). Keeps the
/// files it has open from one frame to the next.
struct Drawer<'a> {
    project: &'a Project,
    folder: &'a Path,
    size: (usize, usize),
    /// What the frames are drawn for: HDR files' pictures are tone-mapped for SDR, kept bright for HDR.
    output: ProjectDynamicRange,
    /// One frame of the export: a motion blur's shutter is a share of it.
    frame: Time,
    luts: Arc<LutLibrary>,
    /// By clip id (a compound clip's content has ids of its own, made from the compound clip's).
    visuals: HashMap<Id, Visual>,
    stills: HashMap<PathBuf, Arc<Image>>,
    /// Compound clips' content, as a project and timeline of their own, made once.
    nested: HashMap<Id, Arc<(Project, Timeline)>>,
    /// The clips drawn in this frame, so the files of the others are closed.
    used: HashSet<Id>,
    missing: HashSet<String>,
    /// Pictures and still titles on the card, by the picture's address (the picture is kept so the address stays
    /// its own), and the ones used in this frame.
    gpu_stills: HashMap<usize, KeptStill>,
    used_stills: HashSet<usize>,
    /// Still titles by their look and the frame's size, so one is drawn (and sent to the card) once.
    titles: HashMap<u64, Arc<Image>>,
    /// Slow motion's optical flow on the export's card, once it draws there.
    flow_gpu: Option<Arc<crate::render::gpu::flow::FlowGpu>>,
    /// Slowed clips asking for optical flow are blended instead (the preview, when flow can't keep up).
    quick: bool,
}

/// What the preview keeps from one frame to the next (`draw_frame`, `draw_frame_gpu`): picture files and still
/// titles in linear light and on the card, so they aren't read, converted and uploaded again for every frame.
#[derive(Default)]
pub(crate) struct Kept {
    stills: HashMap<PathBuf, Arc<Image>>,
    titles: HashMap<u64, Arc<Image>>,
    gpu_stills: HashMap<usize, KeptStill>,
    /// Slow motion's optical flow on the card, made once.
    flow_gpu: Option<Arc<crate::render::gpu::flow::FlowGpu>>,
    /// Optical flow blended instead (`set_quick`).
    quick: bool,
}

impl Kept {
    /// While on, slowed clips asking for optical flow are blended instead: the preview's fall-back while playing
    /// when flow can't keep up.
    pub(crate) fn set_quick(&mut self, on: bool) { self.quick = on; }
}

impl<'a> Drawer<'a> {
    fn new(project: &'a Project, folder: &'a Path, width: u32, height: u32, frame: Time) -> Drawer<'a> {
        Drawer::with_luts(project, folder, width, height, frame, Arc::new(LutLibrary::for_media_folder(folder)))
    }

    fn with_luts(project: &'a Project, folder: &'a Path, width: u32, height: u32, frame: Time, luts: Arc<LutLibrary>) -> Drawer<'a> {
        Drawer { project, folder, size: (width as usize, height as usize), output: crate::render::hdr::screen_range(project), frame, luts,
                 visuals: HashMap::new(), stills: HashMap::new(), nested: HashMap::new(), used: HashSet::new(),
                 missing: HashSet::new(), gpu_stills: HashMap::new(), used_stills: HashSet::new(), titles: HashMap::new(), flow_gpu: None,
                 quick: false }
    }

    /// Takes over what an earlier frame kept; `give_back` returns it (with what this frame added).
    fn take_kept(&mut self, kept: &mut Kept) {
        self.stills = std::mem::take(&mut kept.stills);
        self.titles = std::mem::take(&mut kept.titles);
        self.gpu_stills = std::mem::take(&mut kept.gpu_stills);
        if self.flow_gpu.is_none() { self.flow_gpu = kept.flow_gpu.clone(); }
        self.quick = kept.quick;
    }

    fn give_back(&mut self, kept: &mut Kept) {
        kept.stills = std::mem::take(&mut self.stills);
        kept.titles = std::mem::take(&mut self.titles);
        kept.gpu_stills = std::mem::take(&mut self.gpu_stills);
        if kept.flow_gpu.is_none() { kept.flow_gpu = self.flow_gpu.clone(); }
    }

    /// The whole frame at `t` into `canvas` (opaque).
    fn frame(&mut self, timeline: &Timeline, t: Time, canvas: &mut Image, media: &mut dyn Media) {
        canvas.px.iter_mut().for_each(|p| *p = [0.0, 0.0, 0.0, 1.0]);
        self.used.clear();
        let project = self.project;
        self.draw(project, timeline, t, canvas, media);
        let used = std::mem::take(&mut self.used);
        self.visuals.retain(|id, _| used.contains(id));
        self.stills.retain(|_, p| Arc::strong_count(p) > 1);
        self.titles.retain(|_, p| Arc::strong_count(p) > 1);
        self.used = used;
    }

    /// A timeline's layers at `t` drawn over `canvas`, lowest first.
    fn draw(&mut self, project: &Project, timeline: &Timeline, t: Time, canvas: &mut Image, media: &mut dyn Media) {
        let (w, h) = self.size;
        for layer in timeline.layers_at(project, t) {
            let clip = &project.tracks[layer.track].clips[layer.clip];
            let Some(item) = project.media_item(clip.media_id) else { continue };
            let tr = layer.transition.map(|tr| plan::transition_look(&tr, t)).unwrap_or(TransitionLook::NONE);
            let strength = plan::strength(clip, t) * tr.strength;
            if !tr.shown || strength <= 0.001 { continue; }
            let look = ClipLook::read_for(project, clip, self.output);

            // The clip's own picture, and its width at one file pixel per project pixel (for "Original").
            let (mut img, original) = match item.kind {
                // What is drawn so far is its picture.
                MediaKind::Adjustment => (canvas.clone(), 0.0),
                // The content drawn on its own, over nothing; the compound clip's settings then apply to it.
                MediaKind::Sequence => {
                    let inner = self.nested_for(project, clip);
                    let mut content = Image::new(w, h);
                    self.draw(&inner.0, &inner.1, t, &mut content, media);
                    (content, 0.0)
                }
                MediaKind::Audio => continue,
                MediaKind::Video | MediaKind::Image | MediaKind::Title => {
                    let Some(img) = self.picture(clip, item, t, media) else { continue };
                    // A title is drawn the frame's size; a file's own size against the project's.
                    let original = if item.kind == MediaKind::Title { 1.0 }
                        else { item.width as f64 / self.project.settings.width.max(1) as f64 };
                    (img, original)
                }
            };
            if img.is_empty() { continue; }
            if item.kind == MediaKind::Title {
                // Its in and out animation moves its picture before anything is drawn on it.
                let anim = crate::render::caption_look::animation_for(project, clip, look.title_animation, self.frame);
                let state = title_motion::state(&anim, t - clip.start, clip.duration, look.title_word_count);
                if !state.is_at_rest() {
                    let font = TitleLook::read(clip.title.as_ref()).font_size(h as u32);
                    img = title_motion::animate(&img, &state, font);
                }
            }

            // Effects, colour and masks, in the media's own time.
            let source_time = clip.source_time(t);
            let scale = render::pixel_scale((img.width as f64, img.height as f64), (w as f64, h as f64), clip.transform.fit, original);
            render::process(&mut img, &look, source_time, scale, &self.luts);

            // Placed by its (animated) settings, blurred along its own movement when it has a motion blur.
            let shutter = look.keys.animates_placement().then(|| (self.frame, look.shutter_angle(source_time)));
            let mut placed = place::motion_blurred(&img, (w, h), t, shutter, |at| look.keys.transform(clip, at), original);
            drop(img);
            if let (Some(p), Some(ltr)) = (tr.moving, layer.transition) {
                match transitions::apply(&placed, ltr.kind, ltr.role == Role::Incoming, p, t) {
                    Some(moved) => placed = moved,
                    None => continue,
                }
            }
            if let Some((white, k)) = tr.dip.filter(|d| d.1 > 0.0) {
                // A masked clip dips only where it shows, so what its masks cut away stays cut away.
                dip(&mut placed, white, k, !look.masks.is_empty());
            }
            if let Some((a, b)) = tr.wipe { wipe(&mut placed, a, b); }
            if strength < 1.0 {
                let k = strength as f32;
                placed.img.px.iter_mut().for_each(|p| *p = p.map(|v| v * k));
            }
            // Opacity, fades and dissolves are in the picture's alpha, so they weaken the blend too.
            blend::blend_onto(canvas, &placed.img, look.blend, placed.area());
        }
    }

    /// A file's or title's picture at `t`, in linear light; None when there is none (missing, not decoded yet).
    fn picture(&mut self, clip: &Clip, item: &MediaItem, t: Time, media: &mut dyn Media) -> Option<Image> {
        self.open_visual(clip, item, t, media);
        match self.visuals.get_mut(&clip.id)? {
            Visual::Video(v) => {
                v.advance_for(clip, t);
                let p = v.picture()?;
                Some(match &p.deep {
                    Some(deep) => Image::from_rgba16(p.width as usize, p.height as usize, deep),
                    None => Image::from_bgra_premultiplied(p.width as usize, p.height as usize, &p.bgra),
                })
            }
            Visual::Still(img) => Some((**img).clone()),
            Visual::Nothing => None,
        }
    }

    /// Opens a clip's file or title the first time it is drawn.
    /// A title's words drawn the frame's size (with their outline, extrusion, glow and shadow), kept while used.
    fn title_raster(&mut self, look: &TitleLook, decor: Option<&crate::render::caption_look::Decor>, media: &mut dyn Media) -> Option<Arc<Image>> {
        let (w, h) = (self.size.0 as u32, self.size.1 as u32);
        let key = {
            use std::hash::{Hash, Hasher};
            let mut hasher = std::collections::hash_map::DefaultHasher::new();
            (format!("{look:?}{decor:?}"), w, h).hash(&mut hasher);
            hasher.finish()
        };
        if let Some(img) = self.titles.get(&key) { return Some(img.clone()); }
        let p = media.title(look, w, h).ok()?;
        let mut img = Image::from_bgra_premultiplied(p.width as usize, p.height as usize, &p.bgra);
        if let Some(d) = decor { img = crate::render::caption_look::decorate(&img, d, look.font_size(h)); }
        let img = Arc::new(img);
        self.titles.insert(key, img.clone());
        Some(img)
    }

    /// A snapping title at `t`. A whole snap moves the whole picture; a
    /// word snap (one line) shows the words said so far where the whole line puts them, the newest snapping in, as
    /// TitleAnimation.swift lays out `.wordSnap`.
    fn snap_words(&mut self, look: &TitleLook, decor: Option<&crate::render::caption_look::Decor>, s: crate::render::caption_look::Snap,
                  clip: &Clip, t: Time, media: &mut dyn Media) -> Option<Arc<Image>> {
        use crate::render::caption_look as cl;
        let title = clip.title.as_ref()?;
        let at = clip.source_time(t);
        let elapsed = at - clip.source_time(clip.start);
        let font = look.font_size(self.size.1 as u32);
        let words = s.words(title);
        if words.len() <= 1 || look.text.contains('\n') {
            let rest = self.title_raster(look, decor, media)?;
            let since = words.first().map_or(elapsed, |w| at - w.1);
            if words.first().is_some_and(|w| at < w.1) { return None; }
            return Some(match s.progress(since) { Some(p) => Arc::new(cl::snapped(&rest, p, font)), None => rest });
        }
        let k = cl::said(&words, at);
        if k == 0 { return None; }
        let settling = s.progress(at - words[k - 1].1);
        if k == words.len() && settling.is_none() { return self.title_raster(look, decor, media); }
        // The first `n` words, leading-aligned, moved to where the whole line has them.
        let full = self.title_raster(look, None, media)?;
        let left = cl::ink_columns(&full)?.0 as isize;
        let mut prefix = |this: &mut Self, n: usize| -> Option<Image> {
            if n == 0 { return Some(Image::new(full.width, full.height)); }
            let mut part = look.clone();
            part.text = words[..n].iter().map(|w| w.0.as_str()).collect::<Vec<_>>().join(" ");
            part.align = crate::export::title::Align::Leading;
            let img = this.title_raster(&part, None, media)?;
            let dx = cl::ink_columns(&img).map_or(0, |c| left - c.0 as isize);
            Some(cl::shifted_across(&img, dx))
        };
        let now = prefix(self, k)?;
        let letters = match settling {
            None => now,
            Some(p) => {
                let before = prefix(self, k - 1)?;
                let from = cl::ink_columns(&before).map_or(0, |c| c.1 + 1);
                cl::over(&before, &cl::snapped(&cl::from_column(&now, from), p, font))
            }
        };
        Some(Arc::new(match decor { Some(d) => cl::decorate(&letters, d, font), None => letters }))
    }

    fn open_visual(&mut self, clip: &Clip, item: &MediaItem, t: Time, media: &mut dyn Media) {
        self.used.insert(clip.id);
        let (w, h) = (self.size.0 as u32, self.size.1 as u32);
        let path = self.folder.join(&item.file_name);
        // A graphic's shapes (and a counter's words) change as it plays: its picture is made again for each frame.
        let snap = (item.kind == MediaKind::Title).then(|| clip.title.as_ref().and_then(crate::render::caption_look::Snap::read)).flatten();
        let moving = item.kind == MediaKind::Title && (snap.is_some() || clip.graphic.as_ref().is_some_and(|g| !g.shapes.is_empty() || g.counter.is_some()));
        if !self.visuals.contains_key(&clip.id) || moving {
            let opened = match item.kind {
                MediaKind::Video => {
                    let from = clip.source_time(t).max(Time::ZERO);
                    let media_frame = item.frame_rate.map_or(self.project.frame(), |r| r.frame());
                    // A slowed clip mixing its frames reads them into memory, from the frame before.
                    let quick = self.quick;
                    let tweened = super::tween::wanted(clip).map(|flow| flow && !quick).and_then(|flow| {
                        let opened = media.video_in_memory(&path, Time(from.0 - from.0.rem_euclid(media_frame.0.max(1))))?;
                        let gpu = self.flow_gpu.clone();
                        Some(opened.map(|v| Box::new(super::tween::Tweened::new(v, media_frame, flow, gpu)) as Box<dyn VideoSource>))
                    });
                    // A motion blur along the picture's movement reads the frame before each one, into memory.
                    let output_frame = self.frame;
                    let blurred = || super::flow_blur::wanted(clip).then(|| {
                        let start = Time((from.0 - from.0.rem_euclid(media_frame.0.max(1)) - media_frame.0).max(0));
                        let opened = media.video_in_memory(&path, start)?;
                        let gpu = self.flow_gpu.clone();
                        Some(opened.map(|v| Box::new(super::flow_blur::FlowBlurred::new(v, clip, media_frame, output_frame, gpu)) as Box<dyn VideoSource>))
                    }).flatten();
                    tweened.or_else(blurred).unwrap_or_else(|| media.video(&path, from)).map(Visual::Video)
                }
                MediaKind::Image => match self.stills.get(&path) {
                    Some(p) => Ok(Visual::Still(p.clone())),
                    None => media.still(&path, w.max(h) * 2).map(|p| {
                        let img = Arc::new(Image::from_bgra_premultiplied(p.width as usize, p.height as usize, &p.bgra));
                        self.stills.insert(path.clone(), img.clone());
                        Visual::Still(img)
                    }),
                },
                MediaKind::Title => {
                    let mut look = TitleLook::read(clip.title.as_ref());
                    if let Some(g) = &clip.graphic { look.text = g.words(&look.text, t - clip.start, clip.duration); }
                    let decor = clip.title.as_ref().and_then(crate::render::caption_look::Decor::read);
                    let words = match snap {
                        Some(s) => self.snap_words(&look, decor.as_ref(), s, clip, t, media),
                        None => self.title_raster(&look, decor.as_ref(), media),
                    };
                    Ok(match (words, clip.graphic.as_ref().filter(|g| !g.shapes.is_empty())) {
                        // The shapes under the words, as the iPad draws a graphic.
                        (words, Some(g)) => {
                            let progress = if clip.duration > Time::ZERO { (t - clip.start).as_seconds() / clip.duration.as_seconds() } else { 0.0 };
                            let mut img = crate::render::shapes::draw(g, clip.source_time(t), progress, w as usize, h as usize);
                            if let Some(words) = words.filter(|wd| wd.width == img.width && wd.height == img.height) {
                                for (d, s) in img.px.iter_mut().zip(words.px.iter()) {
                                    let k = 1.0 - s[3];
                                    for i in 0..4 { d[i] = s[i] + d[i] * k; }
                                }
                            }
                            Visual::Still(Arc::new(img))
                        }
                        (Some(words), None) => Visual::Still(words),
                        (None, None) => Visual::Nothing,
                    })
                }
                _ => Ok(Visual::Nothing),
            };
            let visual = opened.unwrap_or_else(|_| {
                self.missing.insert(item.file_name.clone());
                Visual::Nothing
            });
            self.visuals.insert(clip.id, visual);
        }
    }

    /// A compound clip's content as a timeline of its own: the nested sequence's tracks moved into this timeline's
    /// time, a multicam's angles that aren't shown hidden (`Project::content_tracks`).
    fn nested_for(&mut self, project: &Project, clip: &Clip) -> Arc<(Project, Timeline)> {
        self.nested.entry(clip.id).or_insert_with(|| {
            let mut inner = project.clone();
            inner.tracks = project.content_tracks(clip, true, false, ContentIds::Derived).into_iter()
                .map(|(mut track, plays)| { if !plays { track.hidden = true; } track })
                .collect();
            let timeline = Timeline::new(&inner);
            Arc::new((inner, timeline))
        }).clone()
    }
}

/// For the preview: the whole frame at `t`, drawn exactly as the export draws it, `width` × `height`, with the
/// pictures `media` gives (opaque, linear light). `timeline` is `Timeline::new(project)`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn draw_frame(project: &Project, timeline: &Timeline, folder: &Path, luts: Arc<LutLibrary>, width: u32, height: u32,
                         frame: Time, t: Time, media: &mut dyn Media, kept: &mut Kept) -> Image {
    let mut canvas = Image::new(width as usize, height as usize);
    let mut drawer = Drawer::with_luts(project, folder, width, height, frame, luts);
    drawer.take_kept(kept);
    drawer.frame(timeline, t, &mut canvas, media);
    drawer.give_back(kept);
    canvas
}

/// Frames at `times` (in order, never going back) drawn one after another with one drawer, so videos are read on
/// rather than opened again for each (stills and animated pictures). `each(i, frame)` returns false to stop.
#[allow(clippy::too_many_arguments)]
pub(crate) fn draw_frames(project: &Project, folder: &Path, width: u32, height: u32, frame: Time, times: &[Time],
                          media: &mut dyn Media, each: &mut dyn FnMut(usize, &Image) -> Result<bool, String>) -> Result<(), String> {
    let timeline = Timeline::new(project);
    let mut drawer = Drawer::new(project, folder, width, height, frame);
    let mut canvas = Image::new(width as usize, height as usize);
    for (i, &t) in times.iter().enumerate() {
        drawer.frame(&timeline, t, &mut canvas, media);
        if !each(i, &canvas)? { break; }
    }
    Ok(())
}

// MARK: On the graphics card

/// A layer made ready for the card: everything that needs `&mut` (decoding, opening, uploading) done, so the
/// layers can then all borrow their pictures at once.
struct Prepared {
    picture: GpuPicture,
    size: (u32, u32),
    clip: Clip,
    look: ClipLook,
    original: f64,
    transition: Option<plan::LayerTransition>,
}

enum GpuPicture {
    /// The current frame of the clip's video (in `visuals`).
    Video(Id),
    /// A picture file or a still title, kept on the card.
    Kept(wgpu::Texture),
    /// A title in its own animation: its kept picture, moved on the card.
    Animated(wgpu::Texture, crate::render::gpu::TitleMotion),
    Canvas,
    Nested(Vec<Prepared>),
}

impl<'a> Drawer<'a> {
    /// The whole frame at `t` on the card (`frame`'s twin); the 8-bit frame it gives is drawn into by the next call.
    fn gpu_frame(&mut self, gpu: &mut GpuRenderer, timeline: &Timeline, t: Time, media: &mut dyn Media) -> wgpu::Texture {
        self.used.clear();
        self.used_stills.clear();
        if self.flow_gpu.is_none() && self.project.tracks.iter().flat_map(|t| &t.clips).any(|c| super::tween::wanted(c) == Some(true) || super::flow_blur::wanted(c)) {
            self.flow_gpu = crate::render::gpu::flow::FlowGpu::new(gpu.device().clone(), gpu.queue().clone()).map(Arc::new);
        }
        let project = self.project;
        let prepared = self.prepare(gpu, project, timeline, t, media);
        let layers = self.inputs(&prepared, t);
        let frame = gpu.render_frame(&layers, (self.size.0 as u32, self.size.1 as u32));
        drop(layers);
        let kept = std::mem::take(&mut self.used_stills);
        self.gpu_stills.retain(|k, _| kept.contains(k));
        let used = std::mem::take(&mut self.used);
        self.visuals.retain(|id, _| used.contains(id));
        self.stills.retain(|_, p| Arc::strong_count(p) > 1);
        self.titles.retain(|_, p| Arc::strong_count(p) > 1);
        self.used = used;
        self.used_stills = kept;
        frame
    }

    /// `draw`'s first half: which layers show and their pictures, decoded and on the card.
    fn prepare(&mut self, gpu: &mut GpuRenderer, project: &Project, timeline: &Timeline, t: Time, media: &mut dyn Media) -> Vec<Prepared> {
        let (w, h) = (self.size.0 as u32, self.size.1 as u32);
        let mut out = vec![];
        for layer in timeline.layers_at(project, t) {
            let clip = &project.tracks[layer.track].clips[layer.clip];
            let Some(item) = project.media_item(clip.media_id) else { continue };
            let tr = layer.transition.map(|tr| plan::transition_look(&tr, t)).unwrap_or(TransitionLook::NONE);
            if !tr.shown || plan::strength(clip, t) * tr.strength <= 0.001 { continue; }
            let look = ClipLook::read_for(project, clip, self.output);
            let (picture, size, original) = match item.kind {
                MediaKind::Adjustment => (GpuPicture::Canvas, (w, h), 0.0),
                MediaKind::Sequence => {
                    let inner = self.nested_for(project, clip);
                    (GpuPicture::Nested(self.prepare(gpu, &inner.0, &inner.1, t, media)), (w, h), 0.0)
                }
                MediaKind::Audio => continue,
                MediaKind::Video | MediaKind::Image | MediaKind::Title => {
                    self.open_visual(clip, item, t, media);
                    let original = if item.kind == MediaKind::Title { 1.0 }
                        else { item.width as f64 / self.project.settings.width.max(1) as f64 };
                    let Some((picture, size)) = self.gpu_picture(gpu, clip, item, &look, t) else { continue };
                    (picture, size, original)
                }
            };
            if size.0 == 0 || size.1 == 0 { continue; }
            out.push(Prepared { picture, size, clip: clip.clone(), look, original, transition: layer.transition });
        }
        out
    }

    fn gpu_picture(&mut self, gpu: &mut GpuRenderer, clip: &Clip, item: &MediaItem, look: &ClipLook, t: Time)
                   -> Option<(GpuPicture, (u32, u32))> {
        match self.visuals.get_mut(&clip.id)? {
            Visual::Video(v) => {
                v.advance_for(clip, t);
                if let Some(c) = v.card() { return Some((GpuPicture::Video(clip.id), (c.texture.width(), c.texture.height()))); }
                if let Some(f) = v.frame() { return Some((GpuPicture::Video(clip.id), (f.width, f.height))); }
                let p = v.picture()?;
                Some((GpuPicture::Video(clip.id), (p.width, p.height)))
            }
            Visual::Still(img) => {
                let img = img.clone();
                let size = (img.width as u32, img.height as u32);
                // By the picture itself: a file shared by several clips is sent to the card once.
                let key = Arc::as_ptr(&img) as usize;
                self.used_stills.insert(key);
                let is_title = item.kind == MediaKind::Title;
                let (_, texture, centre) = self.gpu_stills.entry(key).or_insert_with(|| {
                    // A title's words' middle, for its animation, found once.
                    let centre = if is_title { title_motion::words_centre(&img) } else { None };
                    (img.clone(), gpu.upload_still(&img), centre)
                });
                let (texture, centre) = (texture.clone(), *centre);
                if is_title {
                    let anim = crate::render::caption_look::animation_for(self.project, clip, look.title_animation, self.frame);
                    let state = title_motion::state(&anim, t - clip.start, clip.duration, look.title_word_count);
                    let font = TitleLook::read(clip.title.as_ref()).font_size(self.size.1 as u32);
                    if let Some(m) = crate::render::gpu::TitleMotion::new(&state, font, centre) {
                        return Some((GpuPicture::Animated(texture, m), size));
                    }
                }
                Some((GpuPicture::Kept(texture), size))
            }
            Visual::Nothing => None,
        }
    }

    /// `draw`'s second half: the layers as the card renderer takes them.
    fn inputs<'b>(&'b self, prepared: &'b [Prepared], t: Time) -> Vec<LayerInput<'b>> {
        let frame = (self.size.0 as u32, self.size.1 as u32);
        prepared.iter().filter_map(|p| {
            let source = match &p.picture {
                GpuPicture::Video(id) => match self.visuals.get(id) {
                    Some(Visual::Video(v)) => {
                        if let Some(c) = v.card() {
                            LayerSource::Nv12Texture { texture: c.ready(), yuv: c.yuv }
                        } else if let Some(f) = v.frame() {
                            match &f.deep {
                                Some(deep) => LayerSource::Rgba16 { size: (f.width, f.height), pixels: deep },
                                None => LayerSource::Rgba8 { size: (f.width, f.height), pixels: &f.rgba, bgra: false, premultiplied: false },
                            }
                        } else {
                            let pic = v.picture()?;
                            match &pic.deep {
                                // An HDR file read in 10 bits: its 16 bits, not the 8-bit copy.
                                Some(deep) => LayerSource::Rgba16 { size: (pic.width, pic.height), pixels: deep },
                                None => LayerSource::Rgba8 { size: (pic.width, pic.height), pixels: &pic.bgra, bgra: true, premultiplied: true },
                            }
                        }
                    }
                    _ => return None,
                },
                GpuPicture::Kept(texture) => LayerSource::Texture { texture, encoding: Encoding::Linear },
                GpuPicture::Animated(texture, _) => LayerSource::Texture { texture, encoding: Encoding::Linear },
                GpuPicture::Canvas => LayerSource::Canvas,
                GpuPicture::Nested(inner) => LayerSource::Nested(self.inputs(inner, t)),
            };
            let mut layer = LayerInput::for_clip(source, p.size, &p.clip, &p.look, &self.luts, t, frame, p.original, self.frame,
                                                 p.transition.as_ref())?;
            if let GpuPicture::Animated(_, m) = &p.picture { layer.title_motion = Some(*m); }
            Some(layer)
        }).collect()
    }
}

/// For the preview: the whole frame at `t` drawn on the card exactly as the export draws it, `width` × `height`,
/// with the pictures `media` gives. Returns the renderer's 8-bit frame (Rec. 709, `Rgba8Unorm`), which it draws
/// into again next time: show it directly, or read it back with `GpuRenderer::read_rgba`.
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)] // for the preview's Program monitor (ui/program.rs, on claude/win-gpu-decode)
pub(crate) fn draw_frame_gpu(gpu: &mut GpuRenderer, project: &Project, timeline: &Timeline, folder: &Path, luts: Arc<LutLibrary>,
                             width: u32, height: u32, frame: Time, t: Time, media: &mut dyn Media, kept: &mut Kept) -> wgpu::Texture {
    let mut drawer = Drawer::with_luts(project, folder, width, height, frame, luts);
    drawer.take_kept(kept);
    let texture = drawer.gpu_frame(gpu, timeline, t, media);
    drawer.give_back(kept);
    texture
}

/// For `--benchmark`: exports `range` of the project as the export does, decoding and drawing every frame, into
/// an encoder that keeps nothing. On the card when `gpu` is given. Frames drawn and the seconds it took.
pub(crate) fn time_export(project: &Project, folder: &Path, range: TimeRange, media: &mut dyn Media, mut gpu: Option<GpuRenderer>)
                          -> Result<(usize, f64), String> {
    struct Count(Arc<std::sync::atomic::AtomicUsize>);
    impl Encoder for Count {
        fn video(&mut self, _: &[u8], _: i64, _: i64) -> Result<(), String> {
            self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            Ok(())
        }
        fn audio(&mut self, _: &[i16], _: i64, _: i64) -> Result<(), String> { Ok(()) }
        fn finish(self: Box<Self>) -> Result<(), String> { Ok(()) }
    }
    let frames = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let f = frames.clone();
    let settings = ExportSettings { range: Some(range), ..ExportSettings::for_project(project) };
    let start = std::time::Instant::now();
    run_with(project, folder, &settings, media, Box::new(move || Ok(Box::new(Count(f)) as Box<dyn Encoder>)),
             &Shared::default(), false, PictureOut::default(), gpu.as_mut())?;
    Ok((frames.load(std::sync::atomic::Ordering::Relaxed), start.elapsed().as_secs_f64()))
}

/// For `--benchmark`: every video is a moving 1080p pattern made in memory (no files, no decoding), so the timing
/// is the drawing alone and comparable between machines.
pub(crate) struct PatternMedia;

struct Pattern { picture: Picture, frame: Option<i64> }

impl VideoSource for Pattern {
    fn advance(&mut self, source_time: Time) {
        let n = (source_time.as_seconds() * 30.0).floor() as i64;
        if self.frame == Some(n) { return; }
        self.frame = Some(n);
        let (w, h) = (self.picture.width as usize, self.picture.height as usize);
        for (i, px) in self.picture.bgra.chunks_exact_mut(4).enumerate() {
            let (x, y) = ((i % w) as i64, (i / w) as i64);
            let v = (((x + n * 8) / 64 + y / 64) % 2) as u8;
            px.copy_from_slice(&[(x * 255 / w as i64) as u8, (y * 255 / h as i64) as u8, 90 + 120 * v, 255]);
        }
    }
    fn picture(&self) -> Option<&Picture> { self.frame.map(|_| &self.picture) }
}

impl Media for PatternMedia {
    fn video(&mut self, _: &Path, _: Time) -> Result<Box<dyn VideoSource>, String> {
        Ok(Box::new(Pattern { picture: Picture::new(1920, 1080), frame: None }))
    }
    fn still(&mut self, _: &Path, _: u32) -> Result<Picture, String> { Err("no pictures".into()) }
    fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> { Ok(Picture::new(w, h)) }
    fn sound(&mut self, _: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> { Err("no sound".into()) }
}

/// Export speed on the card, for the self-test and `export_frame_times`: `frames` frames of a `size` project with
/// one full-frame moving pattern carrying `effects` effects (blur, vignette, film grain) and, with `grade`, a
/// Lumetri grade. Milliseconds a frame: drawing (waited for), reading the frame back as NV12 for the encoder, and
/// both; the encoder itself isn't timed.
pub(crate) fn measure_export(gpu: &mut GpuRenderer, size: (u32, u32), effects: usize, grade: bool, frames: usize) -> (f64, f64, f64) {
    struct Sized((u32, u32));
    impl Media for Sized {
        fn video(&mut self, _: &Path, _: Time) -> Result<Box<dyn VideoSource>, String> {
            Ok(Box::new(Pattern { picture: Picture::new(self.0 .0, self.0 .1), frame: None }))
        }
        fn still(&mut self, _: &Path, _: u32) -> Result<Picture, String> { Err("no pictures".into()) }
        fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> { Ok(Picture::new(w, h)) }
        fn sound(&mut self, _: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> { Err("no sound".into()) }
    }
    let mut p = Project::new("Export speed");
    (p.settings.width, p.settings.height) = (size.0 as i64, size.1 as i64);
    let mut item = MediaItem::new("pattern", MediaKind::Video, "pattern.mp4", Time::seconds(60.0));
    (item.width, item.height) = (size.0 as i64, size.1 as i64);
    let mut clip = Clip::new(item.id, Time::ZERO, Time::seconds(60.0));
    let key = |v: f64| serde_json::json!({"value": v, "keyframes": []});
    let all = [
        serde_json::json!({"kind": "gaussianBlur", "enabled": true, "parameters": {"radius": key(8.0)}}),
        serde_json::json!({"kind": "vignette", "enabled": true, "parameters": {"intensity": key(0.8), "radius": key(1.0)}}),
        serde_json::json!({"kind": "filmGrain", "enabled": true, "parameters": {"amount": key(0.4), "size": key(1.5)}}),
    ];
    clip.effects = all.iter().take(effects).cloned().collect();
    if grade {
        clip.color = serde_json::json!({"exposure": 0.2, "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.6},
            "grade": {"tone": {"shadows": 0.3}, "creative": {"vibrance": 0.4, "sharpen": 0.3},
                      "gain": {"red": 0.05, "green": 0, "blue": -0.03, "luma": 0}, "vignette": {"amount": -0.4}}});
    }
    p.tracks[0].clips.push(clip);
    p.media.push(item);
    let timeline = Timeline::new(&p);
    let mut media = Sized(size);
    let mut drawer = Drawer::new(&p, Path::new("media"), size.0, size.1, p.frame());
    let (mut draw, mut read) = (0.0, 0.0);
    let mut nv12 = vec![];
    for n in 0..=frames {
        let t = plan::frame_time(n as i64, p.settings.frame_rate);
        let start = std::time::Instant::now();
        let frame = drawer.gpu_frame(gpu, &timeline, t, &mut media);
        gpu.wait();
        let drawn = start.elapsed().as_secs_f64();
        gpu.read_nv12(&frame, &mut nv12);
        // The first frame makes the pipelines: not counted.
        if n > 0 {
            draw += drawn * 1000.0;
            read += (start.elapsed().as_secs_f64() - drawn) * 1000.0;
        }
    }
    let f = frames.max(1) as f64;
    (draw / f, read / f, (draw + read) / f)
}

/// The export's card renderer, as an export would get it (None without a hardware graphics card).
pub(crate) fn card_renderer() -> Option<GpuRenderer> { export_gpu() }

/// The card renderer for the export, unless there is no graphics card (a software one is slower than drawing on
/// the processor) or `DESTINOVA_RENDERER=cpu` asks for the processor. `DESTINOVA_RENDERER=software-card` accepts a
/// software card too: slow, but it lets the self-test run the card's shaders on a machine without a card.
fn export_gpu() -> Option<GpuRenderer> {
    // The tests draw on the processor unless they hand the export the test run's one card renderer
    // (`gpu::test_renderer`): many threads asking for graphics devices at once crashed GitHub's software card.
    if cfg!(test) { return None; }
    let choice = std::env::var("DESTINOVA_RENDERER").unwrap_or_default();
    if choice.eq_ignore_ascii_case("cpu") { return None; }
    let software = choice.eq_ignore_ascii_case("software-card");
    // A card whose driver crashed or drew wrongly in the probe (gpu/probe.rs) isn't used.
    if !software && !crate::render::gpu::probe::usable() { return None; }
    crate::render::gpu::headless(software).ok()
}

/// A dip's colour washed over the placed picture, `k` of it: over the picture's whole box, or only where it shows.
fn dip(placed: &mut Placed, white: f32, k: f32, only_where_shown: bool) {
    let (x0, y0, x1, y1) = placed.area();
    let k = k.clamp(0.0, 1.0);
    placed.img.map(|x, y, p| {
        if x < x0 || x >= x1 || y < y0 || y >= y1 { return p; }
        if only_where_shown {
            let a = p[3];
            [white * k * a + p[0] * (1.0 - k), white * k * a + p[1] * (1.0 - k), white * k * a + p[2] * (1.0 - k), a]
        } else {
            [white * k + p[0] * (1.0 - k), white * k + p[1] * (1.0 - k), white * k + p[2] * (1.0 - k), k + p[3] * (1.0 - k)]
        }
    });
}

/// A line of text (the timecode) drawn near the bottom of a frame, white on a dark box, over what is there. Left
/// out where titles can't be drawn (not Windows).
fn burn_in(canvas: &mut Image, text: &str, media: &mut dyn Media) {
    let (w, h) = (canvas.width as u32, canvas.height as u32);
    let look = TitleLook {
        text: text.to_string(), families: vec!["Consolas", "Segoe UI"], weight: 600, italic: false, size: 0.045,
        color: [1.0; 4], align: super::title::Align::Center, background: [0.0, 0.0, 0.0, 0.6],
        backdrop: super::title::Backdrop::Box,
    };
    let Ok(p) = media.title(&look, w, h) else { return };
    if p.width != w || p.height != h { return; }
    // The title is drawn in the frame's middle: moved down to its bottom tenth.
    let shift = (h as f32 * 0.42) as usize;
    let text = Image::from_bgra_premultiplied(w as usize, h as usize, &p.bgra);
    let width = w as usize;
    for y in shift..h as usize {
        for x in 0..width {
            let s = text.px[(y - shift) * width + x];
            if s[3] <= 0.0 { continue; }
            let d = &mut canvas.px[y * width + x];
            for k in 0..4 { d[k] = s[k] + d[k] * (1.0 - s[3]); }
        }
    }
}

/// Only the part between two fractions of the frame's width kept (a wipe).
fn wipe(placed: &mut Placed, from: f64, to: f64) {
    let w = placed.img.width as f64;
    let (a, b) = (from * w, to * w);
    placed.img.map(|x, _, p| {
        let c = x as f64 + 0.5;
        if c >= a && c < b { p } else { [0.0; 4] }
    });
    placed.bounds.x0 = placed.bounds.x0.max(a as f32);
    placed.bounds.x1 = placed.bounds.x1.min(b as f32);
}

/// One frame for the encoder; sent back afterwards so its buffers are used again.
struct Packet {
    frame: i64,
    nv12: Vec<u8>,
    /// Instead of `nv12`: the frame on the card, for the encoder (`CardOutput`).
    card: Option<Box<dyn Any + Send>>,
    /// Instead of `nv12` in a 10-bit export.
    p010: Vec<u16>,
    pcm: Vec<i16>,
    first_sample: i64,
}

/// Exports `settings.range` of the project (all of it when None); the file starts at the range's start. A file
/// that can't be read is drawn black and silent and is listed in `shared.missing`; the export goes on. `deep`:
/// frames go to the encoder as 10-bit P010 (`Encoder::video_p010`), drawn from the float picture.
#[cfg(test)]
pub fn run(project: &Project, folder: &Path, settings: &ExportSettings, media: &mut dyn Media, make_encoder: MakeEncoder,
           shared: &Shared, deep: bool) -> Result<(), String> {
    run_hdr(project, folder, settings, media, make_encoder, shared, deep, PictureOut::default())
}

/// What is drawn into the export's frames beyond the timeline.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct PictureOut {
    /// SDR, or HDR (PQ, HLG) for a 10-bit export.
    pub range: ProjectDynamicRange,
    /// The timeline's timecode burned in at the bottom of every frame (for review copies).
    pub timecode: bool,
}

/// `run` for a picture in `range`: an HDR one (PQ or HLG) keeps HDR files' highlights and goes to the encoder as
/// BT.2020 in 10 bits (`deep` must be set; without it the frames are SDR).
#[allow(clippy::too_many_arguments)]
pub fn run_hdr(project: &Project, folder: &Path, settings: &ExportSettings, media: &mut dyn Media, make_encoder: MakeEncoder,
               shared: &Shared, deep: bool, out: PictureOut) -> Result<(), String> {
    // 10-bit and HDR exports too: the card keeps the frame's light for them (`GpuRenderer::read_p010`). The
    // burned-in timecode is drawn on the processor.
    let mut gpu = if out.timecode { None } else { export_gpu() };
    let range = if deep { out.range } else { ProjectDynamicRange::Sdr };
    run_with(project, folder, settings, media, make_encoder, shared, deep, PictureOut { range, ..out }, gpu.as_mut())
}

/// `run`, drawing on the card when `gpu` is given (the frames are the same), else on the processor.
#[allow(clippy::too_many_arguments)]
fn run_with(project: &Project, folder: &Path, settings: &ExportSettings, media: &mut dyn Media, make_encoder: MakeEncoder,
            shared: &Shared, deep: bool, out: PictureOut, mut gpu: Option<&mut GpuRenderer>) -> Result<(), String> {
    let output = out.range;
    if out.timecode { gpu = None; }
    let rate = settings.frame_rate;
    let (width, height) = (settings.width, settings.height);
    let timeline = Timeline::new(project);
    let sounds = plan::sounds(project, &timeline);
    let Some(range) = settings.resolved_range(project) else {
        return Err("There is nothing to export: the timeline (or the part chosen) is empty.".into());
    };
    let total = plan::frame_count(range.duration, rate);
    if total == 0 { return Err("There is nothing to export: the timeline (or the part chosen) is empty.".into()); }
    // Sound sample of the range's start: the file's sample 0.
    let first_sample = plan::sample_index(range.start);
    let threads = picture::threads();
    // The pictures and the sound both read files through `media`, the sound sometimes from inside the mix.
    let media = RefCell::new(media);

    // With a loudness target the whole mix is measured first (the same mix, read the same way), then exported
    // through the gain that brings it to the target and the true-peak limiter. The measuring is the first part
    // of the progress bar.
    let measuring_share = if settings.loudness_target.is_some() { 0.3 } else { 0.0 };
    let mut finished_mix = match settings.loudness_target {
        None => None,
        Some(target) => {
            let open: Box<OpenSound> = Box::new(|p: &Path, f: Time| media.borrow_mut().sound(p, f));
            let report = mix::measure(project, folder, open, range, &mut |x| shared.set_progress((x * measuring_share) as f32),
                                      &|| shared.is_cancelled())
                .map_err(|e| if shared.is_cancelled() { CANCELLED.to_string() } else { e })?;
            // Silence has no loudness to bring anywhere: left as it is.
            let gain = crate::media::normalising_gain(&report, target).unwrap_or(0.0);
            let open: Box<OpenSound> = Box::new(|p: &Path, f: Time| media.borrow_mut().sound(p, f));
            Some(FinishedMix::new(OfflineMix::new(project, folder, open), gain, LoudnessTarget::TRUE_PEAK_CEILING))
        }
    };
    // Routing (track, submix and master effects, sends) and compound clips' content are heard only through the
    // whole mix, as in playback; plain projects keep the export plan's own sound.
    let mut whole_mix = (finished_mix.is_none() && mix::Played::needs_mix(project)).then(|| {
        let open: Box<OpenSound> = Box::new(|p: &Path, f: Time| media.borrow_mut().sound(p, f));
        OfflineMix::new(project, folder, open)
    });

    // On the card all the way to the encoder where it can be: 8-bit frames, no timecode drawn on the processor.
    // The writer (on the encoder's thread) says whether it takes them; until then, and if anything fails, frames
    // are read back as before.
    let card_out: Option<Arc<dyn CardOutput>> = match (&gpu, deep) {
        #[cfg(windows)]
        (Some(g), false) if std::env::var("DESTINOVA_EXPORT_CARD_OUT").map_or(true, |v| v != "off") =>
            super::windows_card_out::CardOut::new(g, (width, height)).map(|c| c as Arc<dyn CardOutput>),
        _ => None,
    };
    *shared.card_out.lock() = card_out.clone();
    let (to_encoder, packets) = bounded::<Packet>(3);
    let (recycle, recycled) = bounded::<Packet>(4);
    std::thread::scope(|scope| {
        let encoder = std::thread::Builder::new().name("export encoder".into()).spawn_scoped(scope, move || {
            let mut encoder = make_encoder()?;
            for mut p in packets.iter() {
                if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
                let (t0, t1) = (plan::to_100ns(plan::frame_time(p.frame, rate)), plan::to_100ns(plan::frame_time(p.frame + 1, rate)));
                match p.card.take() {
                    Some(card) => encoder.video_card(card.as_ref(), t0, t1 - t0)?,
                    None if deep => encoder.video_p010(&p.p010, t0, t1 - t0)?,
                    None => encoder.video(&p.nv12, t0, t1 - t0)?,
                }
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

        // Video decoded on the graphics chip goes to the renderer without a copy through memory, where it can.
        if let Some(g) = &gpu { media.borrow_mut().use_card(g.device()); }
        let mut drawer = Drawer::new(project, folder, width, height, rate.frame());
        drawer.output = output;
        // The processor's pictures, only needed without the card.
        let (cw, ch) = if gpu.is_some() { (0, 0) } else { (width, height) };
        let mut canvas = Image::new(cw as usize, ch as usize);
        let mut finished = Picture::new(cw, ch);
        let mut next_sound = 0;
        let mut playing: Vec<ClipSound> = vec![];
        let mut mix: Vec<f32> = vec![];
        // A card frame on its way back, with the rest of its packet: sent once the next frame is drawn, so the
        // card draws one frame while the last one is read back.
        let mut waiting: Option<(crate::render::gpu::PendingRead, Packet)> = None;
        // The card output, once its first frame matched the frame read back.
        let mut card_checked: Option<bool> = None;

        for n in 0..total {
            if shared.is_cancelled() { break; }
            let t = range.start + plan::frame_time(n, rate);

            // The picture: on the card, read back as NV12 below; or on the processor (always for 10 bits).
            let on_card = match gpu.as_deref_mut() {
                Some(g) => Some(drawer.gpu_frame(g, &timeline, t, &mut **media.borrow_mut())),
                None => {
                    drawer.frame(&timeline, t, &mut canvas, &mut **media.borrow_mut());
                    if out.timecode {
                        burn_in(&mut canvas, &project.settings.frame_rate.timecode(t), &mut **media.borrow_mut());
                    }
                    if !deep { canvas.write_bgra_premultiplied(&mut finished.bgra); }
                    None
                }
            };

            // The sound of this frame.
            let s0 = plan::sample_index(t);
            let s1 = plan::sample_index(range.start + plan::frame_time(n + 1, rate));
            let until = Time(s1 * FLICKS_PER_SAMPLE);
            while finished_mix.is_none() && whole_mix.is_none() && next_sound < sounds.len() && sounds[next_sound].envelope.first < until {
                let s = sounds[next_sound];
                next_sound += 1;
                let clip = &project.tracks[s.track].clips[s.clip];
                let Some(item) = project.media_item(clip.media_id) else { continue };
                // A sound that began before the range is read from the range's start.
                let from = clip.source_time(s.envelope.first.max(range.start)).max(Time::ZERO);
                let path = folder.join(&item.file_name);
                let opened = media.borrow_mut().sound(&path, from);
                match opened {
                    Ok(source) => {
                        let track_mix = TrackMix::of(project, &project.tracks[s.track]);
                        playing.push(ClipSound::with_mix(source, clip, s.envelope, track_mix));
                    }
                    // A video file that is there but has no sound isn't missing.
                    Err(_) if path.exists() => {}
                    Err(_) => { drawer.missing.insert(item.file_name.clone()); }
                }
            }
            if let Some(finish) = finished_mix.as_mut() {
                finish.render(s0, s1, &mut mix);
            } else if let Some(whole) = whole_mix.as_mut() {
                whole.render(s0, s1, &mut mix);
            } else {
                mix.clear();
                mix.resize((s1 - s0).max(0) as usize * 2, 0.0);
                for p in &mut playing { p.mix_into(&mut mix, s0); }
                playing.retain(|p| !p.finished_by(s1));
            }

            let mut packet = recycled.try_recv().unwrap_or(Packet { frame: 0, nv12: vec![], card: None, p010: vec![], pcm: vec![], first_sample: 0 });
            packet.frame = n;
            packet.first_sample = s0 - first_sample;
            let mut started = None;
            match (&on_card, gpu.as_deref_mut()) {
                (Some(_), Some(g)) if deep => g.read_p010(output, &mut packet.p010),
                (Some(frame), Some(g)) if card_checked != Some(false) && card_out.is_some() => {
                    let out = card_out.as_deref().expect("checked above");
                    // The writer says whether it takes these before the first frame goes (it starts at once).
                    let mut taken = out.taken();
                    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
                    while taken.is_none() && std::time::Instant::now() < until && !shared.is_cancelled() {
                        std::thread::sleep(std::time::Duration::from_millis(2));
                        taken = out.taken();
                    }
                    let time = plan::to_100ns(plan::frame_time(n, rate));
                    let card = if taken == Some(true) {
                        out.draw_into(g, frame);
                        out.frame(time)
                    } else { None };
                    match (card, card_checked) {
                        (Some(card), Some(true)) => packet.card = Some(card),
                        (Some(card), _) => {
                            // The first: only used if it is the very frame read back as before.
                            g.read_nv12(frame, &mut packet.nv12);
                            let same = out.read_back(card.as_ref()).is_some_and(|b| b == packet.nv12);
                            card_checked = Some(same);
                            if same { packet.card = Some(card); }
                        }
                        (None, _) => {
                            card_checked = Some(false);
                            g.read_nv12(frame, &mut packet.nv12);
                        }
                    }
                }
                (Some(frame), Some(g)) => started = Some(g.start_nv12(frame)),
                _ if deep && output.is_hdr() => picture::to_p010_hdr(&canvas, &mut packet.p010, output),
                _ if deep => picture::to_p010(&canvas, &mut packet.p010),
                _ => picture::to_nv12(&finished, &mut packet.nv12, threads),
            }
            sound::to_pcm16(&mix, &mut packet.pcm);
            let ready = match (started, gpu.as_deref_mut()) {
                (Some(pending), Some(g)) => waiting.replace((pending, packet)).map(|(p, mut earlier)| {
                    g.finish_read(p, &mut earlier.nv12);
                    earlier
                }),
                _ => Some(packet),
            };
            // The encoder stopped (it failed): its error is the export's.
            if let Some(packet) = ready { if to_encoder.send(packet).is_err() { break; } }
            shared.set_progress(measuring_share as f32 + (0.99 - measuring_share as f32) * (n + 1) as f32 / total as f32);
        }
        // The last card frame.
        if let (Some((p, mut packet)), Some(g)) = (waiting.take(), gpu.as_mut()) {
            g.finish_read(p, &mut packet.nv12);
            if !shared.is_cancelled() { let _ = to_encoder.send(packet); }
        }
        drop(to_encoder);
        if let Some(finish) = &finished_mix {
            drawer.missing.extend(finish.missing().iter().cloned());
        }
        if let Some(whole) = &whole_mix {
            drawer.missing.extend(whole.missing.iter().cloned());
        }
        let mut names: Vec<String> = drawer.missing.into_iter().collect();
        names.sort();
        *shared.missing.lock() = names;
        let result = encoder.join().unwrap_or_else(|_| Err("The encoder stopped unexpectedly.".into()));
        if shared.is_cancelled() { return Err(CANCELLED.to_string()); }
        result
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::export::{Codec, Quality};
    use editor_core::{FrameRate, TimeRange, TrackKind, Transition, TransitionKind};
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

    /// A 1 kHz sine at half of full scale, on both sides.
    struct Sine { done: bool }
    impl SoundSource for Sine {
        fn rate(&self) -> u32 { 48_000 }
        fn read(&mut self) -> Option<(i64, Vec<f32>)> {
            if std::mem::replace(&mut self.done, true) { return None; }
            let n = 48_000 * 20;
            Some((0, (0..n * 2).map(|i| 0.5 * ((i / 2) as f32 * std::f32::consts::TAU * 1000.0 / 48_000.0).sin()).collect()))
        }
    }

    #[derive(Default)]
    pub(crate) struct FakeMedia { opened: Vec<(String, Time)>, sine: bool, sounds_opened: usize, in_memory: bool }
    impl Media for FakeMedia {
        fn video(&mut self, path: &Path, from: Time) -> Result<Box<dyn VideoSource>, String> {
            if path.ends_with("missing.mp4") { return Err("no file".into()); }
            self.opened.push((path.file_name().unwrap().to_string_lossy().into(), from));
            Ok(Box::new(Counting { frame: None, picture: Picture::new(16, 8) }))
        }
        fn video_in_memory(&mut self, path: &Path, from: Time) -> Option<Result<Box<dyn VideoSource>, String>> {
            self.in_memory.then(|| self.video(path, from))
        }
        fn still(&mut self, _: &Path, _: u32) -> Result<Picture, String> { Err("none".into()) }
        fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> { Ok(Picture::new(w, h)) }
        fn sound(&mut self, path: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> {
            if path.ends_with("missing.mp4") { return Err("no file".into()); }
            self.sounds_opened += 1;
            if self.sine { Ok(Box::new(Sine { done: false })) } else { Ok(Box::new(Tone)) }
        }
    }

    #[derive(Default, Clone)]
    struct Written { frames: Vec<(i64, i64, u8)>, audio: Vec<(i64, i64, usize, i16)>, pcm: Vec<i16>, finished: bool }
    struct FakeEncoder(Arc<Mutex<Written>>);
    impl Encoder for FakeEncoder {
        fn video(&mut self, nv12: &[u8], time: i64, duration: i64) -> Result<(), String> {
            self.0.lock().frames.push((time, duration, nv12[0]));
            Ok(())
        }
        fn audio(&mut self, pcm: &[i16], time: i64, duration: i64) -> Result<(), String> {
            let mut w = self.0.lock();
            w.audio.push((time, duration, pcm.len(), pcm[0]));
            w.pcm.extend_from_slice(pcm);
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
        export_to(p, media, shared, None)
    }

    fn export_to(p: &Project, media: &mut FakeMedia, shared: &Shared, loudness_target: Option<LoudnessTarget>)
                 -> (Result<(), String>, Written) {
        export_part(p, media, shared, loudness_target, None, false)
    }

    fn export_part(p: &Project, media: &mut FakeMedia, shared: &Shared, loudness_target: Option<LoudnessTarget>,
                   range: Option<TimeRange>, deep: bool) -> (Result<(), String>, Written) {
        let written = Arc::new(Mutex::new(Written::default()));
        let w = written.clone();
        let settings = ExportSettings { width: 16, height: 8, frame_rate: p.settings.frame_rate, quality: Quality::High,
                                        codec: Codec::H264, loudness_target, range };
        let result = run(p, Path::new("media"), &settings, media, Box::new(move || Ok(Box::new(FakeEncoder(w)) as Box<dyn Encoder>)), shared, deep);
        let out = written.lock().clone();
        (result, out)
    }

    /// The frame at `t` as drawn, in linear light.
    fn drawn(p: &Project, t: Time) -> Image {
        let mut media = FakeMedia::default();
        let timeline = Timeline::new(p);
        let mut drawer = Drawer::new(p, Path::new("media"), 16, 8, p.settings.frame_rate.frame());
        let mut canvas = Image::new(16, 8);
        drawer.frame(&timeline, t, &mut canvas, &mut media);
        canvas
    }

    /// Counting's blue at 0.55 s of its media (its fifth frame), in linear light.
    fn blue() -> f32 { crate::render::color::to_linear(100.0 / 255.0) }

    fn close(a: [f32; 4], b: [f32; 4]) -> bool { a.iter().zip(&b).all(|(x, y)| (x - y).abs() < 2e-3) }

    fn add_layer(p: &mut Project, kind: MediaKind) -> Id {
        p.add_track(TrackKind::Video);
        let item = MediaItem { id: Default::default(), name: "layer".into(), kind, file_name: String::new(),
            duration: Time::seconds(10.0), width: 16, height: 8, frame_rate: None, has_audio: false, extra: Default::default() };
        let clip = Clip::new(item.id, Time::ZERO, Time::seconds(1.0));
        let id = clip.id;
        let top = p.tracks.iter().rposition(|t| t.kind == TrackKind::Video).unwrap();
        p.tracks[top].clips.push(clip);
        p.media.push(item);
        id
    }

    /// Keeps every frame whole.
    struct Frames(Arc<Mutex<Vec<Vec<u8>>>>);
    impl Encoder for Frames {
        fn video(&mut self, nv12: &[u8], _: i64, _: i64) -> Result<(), String> { self.0.lock().push(nv12.to_vec()); Ok(()) }
        fn audio(&mut self, _: &[i16], _: i64, _: i64) -> Result<(), String> { Ok(()) }
        fn finish(self: Box<Self>) -> Result<(), String> { Ok(()) }
    }

    #[test]
    fn the_card_exports_the_same_frames() {
        let Some((_turn, mut gpu)) = crate::render::gpu::test_renderer() else { return };
        // Looks, an adjustment layer, a compound clip and a transition.
        let mut p = project(&["a.mp4", "b.mp4", "c.mp4"]);
        p.tracks[0].clips[0].color = serde_json::json!({"exposure": 0.5, "saturation": 1.4});
        p.tracks[0].clips[0].effects.push(serde_json::json!({"kind": "gaussianBlur", "parameters": {"radius": {"value": 2, "keyframes": []}}}));
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::PushLeft, Time::seconds(0.4)));
        p.tracks[0].clips[1].transform.scale = 0.7;
        let inner = p.tracks[0].clips[2].id;
        let compound = p.nest(&[inner], None).unwrap();
        let (ti, ci) = p.locate(compound).unwrap();
        p.tracks[ti].clips[ci].transform.rotation = 10.0;
        let id = add_layer(&mut p, MediaKind::Adjustment);
        let (ti, ci) = p.locate(id).unwrap();
        p.tracks[ti].clips[ci].effects.push(serde_json::json!({"kind": "invert"}));
        p.tracks[ti].clips[ci].opacity = 0.3;
        p.tracks[ti].clips[ci].duration = Time::seconds(3.0);
        let settings = ExportSettings { range: None, width: 16, height: 8, frame_rate: p.settings.frame_rate, quality: Quality::High,
                                        codec: Codec::H264, loudness_target: None };
        // 8 bits (NV12) and 10 bits (P010, which the stand-in encoder gets rounded to 8): the same frames either way.
        for deep in [false, true] {
            let mut frames = vec![];
            for card in [false, true] {
                let out = Arc::new(Mutex::new(vec![]));
                let o = out.clone();
                run_with(&p, Path::new("media"), &settings, &mut FakeMedia::default(),
                         Box::new(move || Ok(Box::new(Frames(o)) as Box<dyn Encoder>)), &Shared::default(), deep,
                         PictureOut::default(), card.then_some(&mut gpu)).unwrap();
                frames.push(out.lock().clone());
            }
            assert_eq!(frames[0].len(), 75);
            assert_eq!(frames[0].len(), frames[1].len());
            for (n, (a, b)) in frames[0].iter().zip(&frames[1]).enumerate() {
                let worst = a.iter().zip(b).map(|(x, y)| x.abs_diff(*y)).max().unwrap();
                assert!(worst <= 2, "{} bits, frame {n}: {worst}", if deep { 10 } else { 8 });
            }
        }
    }

    #[test]
    fn clips_are_drawn_with_their_look_in_linear_light() {
        let t = Time::seconds(0.55);
        let mut p = project(&["a.mp4"]);
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue(), 1.0]));
        // Half opacity lets half of the black through, in linear light (as Core Image mixes).
        p.tracks[0].clips[0].opacity = 0.5;
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue() / 2.0, 1.0]));
        // Its colour: +1 stop doubles the light.
        p.tracks[0].clips[0].opacity = 1.0;
        p.tracks[0].clips[0].color = serde_json::json!({"exposure": 1});
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, 2.0 * blue(), 1.0]));
        // A mask that shows only the left half: the right half is black.
        p.tracks[0].clips[0].color = serde_json::json!({});
        p.tracks[0].clips[0].masks.push(serde_json::json!({"shape": "rectangle", "centerX": {"value": -0.25, "keyframes": []},
            "width": {"value": 0.5, "keyframes": []}, "height": {"value": 1, "keyframes": []}, "feather": {"value": 0, "keyframes": []}}));
        let f = drawn(&p, t);
        assert!(close(f.at(1, 3), [0.0, 0.0, blue(), 1.0]) && close(f.at(14, 3), [0.0, 0.0, 0.0, 1.0]));
        // Keyframed position: moved right by half the frame, its left half shows black.
        p.tracks[0].clips[0].masks.clear();
        p.tracks[0].clips[0].keyframes = serde_json::json!({"x": [{"time": 0, "value": 0.5}]});
        let f = drawn(&p, t);
        assert!(close(f.at(3, 3), [0.0, 0.0, 0.0, 1.0]) && close(f.at(12, 3), [0.0, 0.0, blue(), 1.0]));
    }

    #[test]
    fn adjustment_layers_change_what_is_under_them() {
        let t = Time::seconds(0.55);
        let mut p = project(&["a.mp4"]);
        let id = add_layer(&mut p, MediaKind::Adjustment);
        // With no look it changes nothing.
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue(), 1.0]));
        let (ti, ci) = p.locate(id).unwrap();
        p.tracks[ti].clips[ci].effects.push(serde_json::json!({"kind": "invert"}));
        assert!(close(drawn(&p, t).at(3, 3), [1.0, 1.0, 1.0 - blue(), 1.0]));
        // At half opacity, halfway.
        p.tracks[ti].clips[ci].opacity = 0.5;
        assert!(close(drawn(&p, t).at(3, 3), [0.5, 0.5, 0.5, 1.0]));
    }

    #[test]
    fn blend_modes_mix_with_what_is_under() {
        let t = Time::seconds(0.55);
        let mut p = project(&["a.mp4"]);
        // An adjustment layer that turns the picture white, screened: white; multiplied: the picture.
        let id = add_layer(&mut p, MediaKind::Adjustment);
        let (ti, ci) = p.locate(id).unwrap();
        p.tracks[ti].clips[ci].effects.push(serde_json::json!({"kind": "flash", "parameters": {"rate": {"value": 0, "keyframes": []},
            "amount": {"value": 2, "keyframes": []}, "bloom": {"value": 0, "keyframes": []}}}));
        p.tracks[ti].clips[ci].blend_mode = serde_json::json!("multiply");
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue(), 1.0]));
        p.tracks[ti].clips[ci].blend_mode = serde_json::json!("darken");
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue(), 1.0]));
        p.tracks[ti].clips[ci].blend_mode = serde_json::json!("difference");
        assert!(close(drawn(&p, t).at(3, 3), [1.0, 1.0, 1.0 - blue(), 1.0]));
    }

    #[test]
    fn compound_clips_draw_their_content_then_their_own_look() {
        let t = Time::seconds(0.55);
        let mut p = project(&["a.mp4"]);
        let inner = p.tracks[0].clips[0].id;
        let compound = p.nest(&[inner], None).unwrap();
        assert!(close(drawn(&p, t).at(3, 3), [0.0, 0.0, blue(), 1.0]));
        let (ti, ci) = p.locate(compound).unwrap();
        p.tracks[ti].clips[ci].effects.push(serde_json::json!({"kind": "invert"}));
        assert!(close(drawn(&p, t).at(3, 3), [1.0, 1.0, 1.0 - blue(), 1.0]));
        // Half its size: the content is drawn small in the middle, black round it.
        p.tracks[ti].clips[ci].effects.clear();
        p.tracks[ti].clips[ci].transform.scale = 0.5;
        let f = drawn(&p, t);
        assert!(close(f.at(7, 3), [0.0, 0.0, blue(), 1.0]) && close(f.at(1, 1), [0.0, 0.0, 0.0, 1.0]));
    }

    /// `cargo test -p destinova-studio --release export_frame_times -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn export_frame_times() {
        let Ok(mut g) = crate::render::gpu::headless(true) else { return };
        for size in [(1920u32, 1080u32), (3840, 2160)] {
            for (effects, grade) in [(0, false), (3, false), (3, true)] {
                let (draw, read, all) = measure_export(&mut g, size, effects, grade, if size.0 > 2000 { 3 } else { 6 });
                eprintln!("export {}×{}, {effects} effects{}: draw {draw:.1} ms, read back {read:.1} ms, {:.1} frames a second",
                          size.0, size.1, if grade { " + grade" } else { "" }, 1000.0 / all);
            }
        }
    }

    #[test]
    fn newer_transitions_and_wipes() {
        let mut p = project(&["a.mp4", "b.mp4"]);
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::SlideLeft, Time::seconds(0.4)));
        // Halfway through the slide (eased), the incoming clip covers part of the frame from the right.
        let f = drawn(&p, Time::seconds(1.0));
        // (The incoming clip starts its media there: blue 0; the outgoing one is at its tenth frame: blue 200.)
        assert!(f.at(15, 3)[2] < 0.01 && f.at(0, 3)[2] > 0.5, "{:?} {:?}", f.at(15, 3), f.at(0, 3));
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::WipeRight, Time::seconds(0.4)));
        let f = drawn(&p, Time::seconds(1.0));
        // The wipe shows the incoming clip from the left, half way.
        assert!(f.at(1, 3)[2] < 0.01 && f.at(14, 3)[2] > 0.5);
    }

    #[test]
    fn a_slowed_clip_mixes_its_frames_when_asked() {
        let mut p = project(&["a.mp4"]);
        p.media[0].frame_rate = Some(FrameRate::new(10, 1));
        p.tracks[0].clips[0].speed = 0.5;
        let blue_at = |p: &Project, t: f64| {
            let mut media = FakeMedia { in_memory: true, ..Default::default() };
            let timeline = Timeline::new(p);
            let mut drawer = Drawer::new(p, Path::new("media"), 16, 8, p.settings.frame_rate.frame());
            let mut canvas = Image::new(16, 8);
            drawer.frame(&timeline, Time::seconds(t), &mut canvas, &mut media);
            canvas.px[0][2]
        };
        // 0.08 s at half speed is 0.04 s of the media: frame 0 (blue 0), 40 % of the way to frame 1 (blue 20).
        assert_eq!(blue_at(&p, 0.08), 0.0);
        p.tracks[0].clips[0].slow_motion_quality = editor_core::SlowMotionQuality::FrameBlending;
        let mixed = blue_at(&p, 0.08);
        assert!((mixed - crate::render::color::to_linear(8.0 / 255.0)).abs() < 1e-3, "{mixed}");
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
    fn a_part_of_the_timeline_starts_the_file() {
        let p = project(&["a.mp4", "b.mp4"]);
        let (_, whole) = export(&p, &mut FakeMedia::default(), &Shared::default());
        let mut media = FakeMedia::default();
        // 0.48 s (frame 12) for a second: the end of a, the start of b.
        let part = TimeRange::new(Time::seconds(0.48), Time::seconds(1.0));
        let (result, w) = export_part(&p, &mut media, &Shared::default(), None, Some(part), false);
        assert_eq!(result, Ok(()));
        assert_eq!(w.frames.len(), 25);
        assert_eq!(w.frames[0].0, 0);
        assert_eq!(w.frames[0].2, whole.frames[12].2);
        assert_eq!(w.frames[24].2, whole.frames[36].2);
        assert_eq!(w.audio[0].0, 0);
        assert_eq!(w.pcm.len(), 48_000 * 2);
        // a is opened where the part starts, not at its own start.
        assert_eq!(media.opened[0], ("a.mp4".to_string(), Time::seconds(0.48)));
        // Past the end, or empty: refused.
        let after = TimeRange::new(Time::seconds(5.0), Time::seconds(1.0));
        assert!(export_part(&p, &mut FakeMedia::default(), &Shared::default(), None, Some(after), false).0.unwrap_err().contains("nothing to export"));
    }

    #[test]
    fn ten_bit_frames_reach_an_eight_bit_encoder_rounded() {
        let p = project(&["a.mp4"]);
        let (_, eight) = export(&p, &mut FakeMedia::default(), &Shared::default());
        let (result, deep) = export_part(&p, &mut FakeMedia::default(), &Shared::default(), None, None, true);
        assert_eq!(result, Ok(()));
        assert_eq!(deep.frames.len(), eight.frames.len());
        // The same picture, at most a step apart where 8-bit rounding differs.
        for (a, b) in deep.frames.iter().zip(&eight.frames) {
            assert_eq!((a.0, a.1), (b.0, b.1));
            assert!((a.2 as i32 - b.2 as i32).abs() <= 1, "{} {}", a.2, b.2);
        }
    }

    /// The integrated loudness of exported sound, LUFS.
    fn loudness_of(pcm: &[i16]) -> f64 {
        let mut meter = crate::media::audio_fx::LoudnessMeter::new(48_000.0, 2, true, false);
        let samples: Vec<f32> = pcm.iter().map(|&s| s as f32 / 32767.0).collect();
        meter.process(&samples);
        meter.report().integrated.unwrap()
    }

    #[test]
    fn a_loudness_target_measures_first_then_brings_the_mix_to_it() {
        let p = project(&["a.mp4", "b.mp4"]);
        let mut media = FakeMedia { sine: true, ..Default::default() };
        let (result, plain) = export_to(&p, &mut media, &Shared::default(), None);
        assert_eq!(result, Ok(()));
        assert!((loudness_of(&plain.pcm) - -16.0).abs() > 3.0, "{}", loudness_of(&plain.pcm));
        assert_eq!(media.sounds_opened, 2);

        let mut media = FakeMedia { sine: true, ..Default::default() };
        let shared = Shared::default();
        let (result, w) = export_to(&p, &mut media, &shared, Some(LoudnessTarget::Podcast));
        assert_eq!(result, Ok(()));
        // Each file read twice: once to measure, once to export.
        assert_eq!(media.sounds_opened, 4);
        assert_eq!(w.pcm.len(), plain.pcm.len());
        assert!(w.audio.windows(2).all(|p| p[0].0 + p[0].1 == p[1].0));
        let lufs = loudness_of(&w.pcm);
        assert!((lufs - -16.0).abs() < 0.5, "{lufs}");
        assert!(w.pcm.iter().all(|&s| (s as f64 / 32767.0).abs() <= 10f64.powf(-1.0 / 20.0) + 1e-3));
        assert!(f32::from_bits(shared.progress.load(std::sync::atomic::Ordering::Relaxed)) > 0.9);
    }

    #[test]
    fn faders_and_solo_reach_the_export() {
        let mut p = project(&["a.mp4", "b.mp4"]);
        p.tracks[0].volume = 0.5;
        let (_, w) = export(&p, &mut FakeMedia::default(), &Shared::default());
        // Tone 0.5 times the fader's 0.5, centred.
        assert!((w.audio[0].3 as i32 - 8192).abs() <= 1, "{}", w.audio[0].3);
        // Another track soloed: nothing of this one is heard.
        let mut other = p.tracks[0].clone();
        other.id = Default::default();
        other.clips.clear();
        other.solo = true;
        p.tracks.push(other);
        let (_, w) = export(&p, &mut FakeMedia::default(), &Shared::default());
        assert!(w.audio.iter().all(|a| a.3 == 0));
    }

    #[test]
    fn cancelling_while_measuring_stops_the_export() {
        let p = project(&["a.mp4"]);
        let shared = Shared::default();
        shared.cancel.store(true, std::sync::atomic::Ordering::Relaxed);
        let (result, w) = export_to(&p, &mut FakeMedia { sine: true, ..Default::default() }, &shared, Some(LoudnessTarget::Streaming));
        assert_eq!(result, Err(CANCELLED.to_string()));
        assert!(w.frames.is_empty());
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
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, Time::seconds(0.4)));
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
                         &Shared::default(), false);
        assert_eq!(result, Err("No encoder".into()));
    }

    #[test]
    fn burned_in_timecode_lands_at_the_bottom() {
        /// Titles drawn as one white row across the middle of the frame.
        struct MiddleRow(FakeMedia);
        impl Media for MiddleRow {
            fn video(&mut self, p: &Path, t: Time) -> Result<Box<dyn VideoSource>, String> { self.0.video(p, t) }
            fn still(&mut self, p: &Path, s: u32) -> Result<Picture, String> { self.0.still(p, s) }
            fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> {
                let mut p = Picture::new(w, h);
                let row = (h / 2) as usize * w as usize * 4;
                p.bgra[row..row + w as usize * 4].fill(255);
                Ok(p)
            }
            fn sound(&mut self, p: &Path, t: Time) -> Result<Box<dyn SoundSource>, String> { self.0.sound(p, t) }
        }
        let mut canvas = Image::new(20, 100);
        canvas.px.iter_mut().for_each(|p| *p = [0.0, 0.0, 0.0, 1.0]);
        burn_in(&mut canvas, "00:00:01:00", &mut MiddleRow(FakeMedia::default()));
        let lit: Vec<usize> = (0..100).filter(|&y| canvas.px[y * 20][0] > 0.5).collect();
        assert_eq!(lit, vec![50 + 42]);
    }
}