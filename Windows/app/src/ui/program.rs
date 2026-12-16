//! The Program monitor's full picture: every layer at the playhead (stacked video tracks, titles with their motion,
//! rotation, blend modes, transitions, adjustment layers, compound clips) drawn the same as the export draws it.
//!
//! The window builds the layer list (`build_layers`): what is shown at a time, lowest first, each with its decoded
//! picture from the frame server. A layer list that is one plain picture (`is_simple`) is drawn by the window
//! itself, as fast as it can be. Anything else goes to `Program`, which draws it on a thread of its own and keeps
//! the last few finished frames by (time, project change, size, pictures).
//!
//! Drawing is the export's, with the layers' pictures standing in for its decoders, so the two can't differ: on
//! the graphics card (`export::draw_frame_gpu`, on the window's own device, so the frame is shown straight from
//! the card), or on the processor (`export::draw_frame`) where there is no card. `render` picks.

use crate::export::plan::{self, LayerTransition, Timeline, TransitionLook};
use crate::export::{self, Media, Picture, TitleLook, VideoSource};
use crate::media::mix::SoundSource;
use crate::media::Frame;
use crate::render::{look::BlendMode, ClipLook, LutLibrary};
use crossbeam_channel::{Receiver, Sender};
use editor_core::{Clip, ContentIds, FitMode, MediaKind, Project, Time};
use parking_lot::Mutex;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// Finished frames kept: the frames drawn ahead of the playhead, and a few back for stepping to and fro.
const KEEP: usize = 16;
/// No frame asked for this long: the card renderer lets go of its working pictures.
const IDLE_TRIM: std::time::Duration = std::time::Duration::from_secs(3);
/// Frames drawn ahead waiting at most; older ones go first.
const MAX_WAITING: usize = 12;
/// Titles drawn and kept (each is the frame's size).
const KEEP_TITLES: usize = 16;

/// One layer of the frame, as both renderers take it.
#[derive(Clone, Debug)]
pub struct LayerInput {
    /// The project track; the list is lowest layer first.
    #[allow(dead_code)] // for the graphics-chip renderer (a transition's partner is on the same track)
    pub track: usize,
    /// Its look, settings and keyframes, opacity, fades and blend mode.
    pub clip: Clip,
    pub kind: MediaKind,
    /// The timeline time drawn (the picture is at `clip.source_time(time)`).
    pub time: Time,
    /// The file, for videos and pictures.
    pub path: Option<PathBuf>,
    /// Decoded, upright, straight alpha, Rec. 709's curve. None for titles, adjustment layers and compound clips,
    /// and while it isn't decoded yet.
    pub picture: Option<Arc<Frame>>,
    /// The file's width at one file pixel per project pixel, in frame widths ("Original" fit); 1 for titles.
    #[allow(dead_code)] // for the graphics-chip renderer; the export's drawer works it out itself
    pub original: f64,
    /// Its part in a transition. The partner is the neighbouring layer on the same track (outgoing first).
    pub transition: Option<LayerTransition>,
    /// A compound clip's content, lowest first.
    pub nested: Vec<LayerInput>,
    /// A slowed clip mixing its frames (blending or optical flow, `export::tween`): the media frames either side
    /// of the moment shown; a clip blurred along its picture's movement (`export::flow_blur`): the frame before and
    /// this one. By the middle of their time in the media (where the drawer asks for them).
    pub neighbours: Vec<(i64, Arc<Frame>)>,
}

/// The frame being drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Canvas {
    pub width: u32,
    pub height: u32,
    /// One frame of the project (a motion blur's shutter is a share of it).
    pub frame: Time,
}

/// Compound clips' content as a project and timeline of their own (as the export's `nested_for`).
pub fn nested(project: &Project, clip: &Clip) -> (Project, Timeline) {
    let mut inner = project.clone();
    inner.tracks = project.content_tracks(clip, true, false, ContentIds::Derived).into_iter()
        .map(|(mut track, plays)| { if !plays { track.hidden = true; } track })
        .collect();
    let timeline = Timeline::new(&inner);
    (inner, timeline)
}

/// Asks for a layer's picture: the file, the media time and whether it is a still picture.
pub type Fetch<'a> = dyn FnMut(&Path, Time, MediaKind) -> Option<Arc<Frame>> + 'a;

/// What is drawn at `t`, lowest first, with each picture asked of `fetch`. Layers the export leaves out (not shown
/// by their transition, fully faded) are left out. `titles`: false where titles can't be drawn into the picture
/// (the window draws them itself then).
pub fn build_layers(project: &Project, timeline: &Timeline, t: Time, folder: &Path, titles: bool, fetch: &mut Fetch) -> Vec<LayerInput> {
    let mut out = vec![];
    for layer in timeline.layers_at(project, t) {
        let clip = &project.tracks[layer.track].clips[layer.clip];
        let Some(item) = project.media_item(clip.media_id) else { continue };
        if item.kind == MediaKind::Audio || (item.kind == MediaKind::Title && !titles) { continue; }
        let tr = layer.transition.map(|tr| plan::transition_look(&tr, t)).unwrap_or(TransitionLook::NONE);
        if !tr.shown || plan::strength(clip, t) * tr.strength <= 0.001 { continue; }
        let path = matches!(item.kind, MediaKind::Video | MediaKind::Image).then(|| folder.join(&item.file_name));
        let picture = path.as_ref().and_then(|p| fetch(p, clip.source_time(t), item.kind));
        // A slowed clip mixing its frames needs the media frames either side, as the export reads them.
        let mut neighbours = vec![];
        if let (Some(p), MediaKind::Video, Some(_)) = (&path, item.kind, crate::export::tween::wanted(clip)) {
            let media_frame = item.frame_rate.map_or(project.frame(), |r| r.frame());
            if let Some((index, _)) = crate::export::tween::mix_at(clip, t, media_frame).filter(|(_, m)| *m > 0.01) {
                for k in [index, index + 1] {
                    let at = Time(k * media_frame.0 + media_frame.0 / 2);
                    if let Some(f) = fetch(p, at, item.kind) { neighbours.push((at.0, f)); }
                }
            }
        } else if let (Some(p), MediaKind::Video, true) = (&path, item.kind, crate::export::flow_blur::wanted(clip)) {
            // A motion blur along the picture's movement needs the media frame before (and this one, by the middle
            // of its time, where the drawer asks for them).
            let media_frame = item.frame_rate.map_or(project.frame(), |r| r.frame());
            let look = ClipLook::read(clip);
            if let Some((_, _, index)) = crate::export::flow_blur::smear_at(clip, &look, t, media_frame, project.frame()) {
                for k in [index - 1, index] {
                    let at = Time(k * media_frame.0 + media_frame.0 / 2);
                    if let Some(f) = fetch(p, at, item.kind) { neighbours.push((at.0, f)); }
                }
            }
        }
        let nested = if item.kind == MediaKind::Sequence {
            let (inner, inner_timeline) = nested(project, clip);
            build_layers(&inner, &inner_timeline, t, folder, titles, fetch)
        } else {
            vec![]
        };
        let original = match item.kind {
            MediaKind::Title => 1.0,
            MediaKind::Video | MediaKind::Image => item.width as f64 / project.settings.width.max(1) as f64,
            _ => 0.0,
        };
        out.push(LayerInput { track: layer.track, clip: clip.clone(), kind: item.kind, time: t, path, picture, original,
                              transition: layer.transition, nested, neighbours });
    }
    out
}

/// True when the frame is one plain picture the window can draw itself (scaled and moved, with its look and
/// opacity): nothing under or over it, no transition, rotation, blend mode, motion blur or "Original" size.
pub fn is_simple(layers: &[LayerInput]) -> bool {
    let [l] = layers else { return false };
    if !matches!(l.kind, MediaKind::Video | MediaKind::Image) || l.transition.is_some() { return false; }
    // A slowed clip's in-between frames are made by the full-frame drawer.
    if !l.neighbours.is_empty() { return false; }
    // A picture left on the graphics card has no bytes for the window to upload: the card renderer draws it.
    if cards_on() || l.picture.as_ref().is_some_and(|f| f.card.is_some()) { return false; }
    let look = ClipLook::read(&l.clip);
    let transform = crate::render::keyframes::transform_at(&l.clip, l.time);
    // A look (effects, colour, masks) is drawn by the full-frame renderer: on the graphics card when there is one,
    // at the playing size, instead of on the processor over the whole decoded picture.
    crate::render::changes_nothing(&look)
        && look.blend == BlendMode::Normal
        && transform.rotation.rem_euclid(360.0) == 0.0
        && transform.fit != FitMode::Original
        && !(look.keys.animates_placement() && look.shutter_angle(l.clip.source_time(l.time)) > 0.0)
        && !crate::export::flow_blur::wanted(&l.clip)
}

/// Every picture of the layer list (nested ones too), by file and media time.
type Pictures = HashMap<PathBuf, BTreeMap<i64, Arc<Pic>>>;

/// A layer's picture as the export's drawer takes it: bytes, or a picture left on the graphics card (then the
/// bytes are empty and only the card renderer can draw it).
struct Pic {
    /// The decoded frame (none for a picture on the card): the card renderer reads it as it is.
    frame: Option<Arc<Frame>>,
    /// The export's premultiplied BGRA of it, made only when the processor draws (`picture`).
    converted: std::sync::OnceLock<Picture>,
    card: Option<crate::media::CardFrame>,
}

fn collect_pictures(layers: &[LayerInput], out: &mut Pictures) { collect_pictures_with(layers, out, &mut |_| None) }

/// `collect_pictures`, with a slowed clip's neighbouring frames too; `bytes` turns a frame left on the card into
/// one in memory (the in-between frames are made from bytes), None where it can't.
fn collect_pictures_with(layers: &[LayerInput], out: &mut Pictures, bytes: &mut dyn FnMut(&Frame) -> Option<Arc<Frame>>) {
    let pic = |f: &Arc<Frame>| Arc::new(match &f.card {
        Some(card) => Pic { frame: None, converted: Default::default(), card: Some(card.clone()) },
        None => Pic { frame: Some(f.clone()), converted: Default::default(), card: None },
    });
    for l in layers {
        if let (Some(path), Some(f)) = (&l.path, &l.picture) {
            let at = if l.kind == MediaKind::Image { 0 } else { l.clip.source_time(l.time).0 };
            out.entry(path.clone()).or_default().entry(at).or_insert_with(|| pic(f));
        }
        if let Some(path) = &l.path {
            for (at, f) in &l.neighbours {
                let f = if f.card.is_some() { bytes(f) } else { Some(f.clone()) };
                if let Some(f) = f { out.entry(path.clone()).or_default().entry(*at).or_insert_with(|| pic(&f)); }
            }
        }
        collect_pictures_with(&l.nested, out, bytes);
    }
}

impl Pic {
    /// The export's picture of the frame, converted the first time it is asked for. None on the card.
    fn picture(&self) -> Option<&Picture> {
        let f = self.frame.as_ref()?;
        Some(self.converted.get_or_init(|| to_picture(f)))
    }
}

/// Straight RGBA into the export's premultiplied BGRA.
pub fn to_picture(f: &Frame) -> Picture {
    let mut bgra = vec![0u8; f.rgba.len()];
    for (d, s) in bgra.as_chunks_mut::<4>().0.iter_mut().zip(f.rgba.as_chunks::<4>().0) {
        let a = s[3] as u32;
        let m = |c: u8| if a == 255 { c } else { ((c as u32 * a + 127) / 255) as u8 };
        *d = [m(s[2]), m(s[1]), m(s[0]), s[3]];
    }
    Picture { width: f.width, height: f.height, bgra, deep: f.deep.as_ref().map(|d| d.to_vec()) }
}

/// Program frame times, for the self-test and `program_frame_times`: what one frame of `size` costs with one
/// full-frame video clip carrying `effects` effects (a blur, a vignette, film grain, in that order) and, with
/// `grade`, a Lumetri grade (tone, creative, curves, wheels, vignette). Each frame is a newly decoded picture, as
/// when playing. On the card when `gpu` is given (waited for, not read back, as the window's own card shows it),
/// else on the processor. Milliseconds: the mean, the 95th percentile, the share of frames over 1/30 s, and the
/// mean of the processor's part before the card draws (collecting and converting the pictures).
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn measure_frame_times(gpu: Option<&mut crate::render::gpu::GpuRenderer>, size: (u32, u32), effects: usize, grade: bool,
                                  frames: usize) -> (f64, f64, f64, f64) {
    use editor_core::{Clip, MediaItem};
    let mut p = Project::new("Frame times");
    (p.settings.width, p.settings.height) = (size.0 as i64, size.1 as i64);
    let mut item = MediaItem::new("clip", MediaKind::Video, "clip.mp4", Time::seconds(60.0));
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
        // Every part of the Lumetri grade: tone, look, creative with sharpen, all the curves, wheels, an HSL
        // secondary with its key blurred, and the vignette.
        let pts = |p: &[(f64, f64)]| serde_json::json!({"points": p.iter().map(|(x, y)| serde_json::json!({"x": x, "y": y})).collect::<Vec<_>>()});
        clip.color = serde_json::json!({"exposure": 0.2, "lut": {"id": "builtin.tealOrange", "name": "Teal", "intensity": 0.6},
            "grade": {"tone": {"shadows": 0.3, "highlights": -0.2}, "creative": {"vibrance": 0.4, "sharpen": 0.3},
                      "curves": {"luma": pts(&[(0.0, 0.0), (0.4, 0.35), (1.0, 1.0)]), "red": pts(&[(0.0, 0.02), (1.0, 0.97)]),
                                 "hueVsSaturation": pts(&[(0.0, 1.2), (0.5, 0.8)]), "hueVsHue": pts(&[(0.1, 1.1), (0.6, 0.95)]),
                                 "hueVsLuma": pts(&[(0.3, 1.1)]), "lumaVsSaturation": pts(&[(0.0, 0.8), (1.0, 1.1)]),
                                 "saturationVsSaturation": pts(&[(0.0, 1.2), (1.0, 0.9)])},
                      "gain": {"red": 0.05, "green": 0, "blue": -0.03, "luma": 0},
                      "secondary": {"hue": 25, "hueRange": 30, "hueSoftness": 15, "saturation": 0.8, "temperature": 0.2, "blur": 0.5},
                      "vignette": {"amount": -0.4}}});
    }
    p.tracks[0].clips.push(clip);
    p.media.push(item);
    let (project, timeline) = (Arc::new(p.clone()), Arc::new(Timeline::new(&p)));
    let luts = Arc::new(LutLibrary::new(None));
    // Two pictures with detail, a new copy of one for each frame (made before the clock starts).
    let n = size.0 as usize * size.1 as usize;
    let base: [Vec<u8>; 2] = std::array::from_fn(|k| (0..n).flat_map(|i| {
        let v = ((i + k * 37) % 251) as u8;
        [v, 255 - v, (i / size.0 as usize % 255) as u8, 255]
    }).collect());
    let mut gpu = gpu;
    let mut titles = Titles::default();
    let (mut times, mut prep) = (vec![], vec![]);
    for i in 0..frames + 1 {
        let t = Time::seconds(i as f64 / 30.0);
        let frame = Arc::new(Frame { width: size.0, height: size.1, rgba: base[i % 2].clone(), card: None, deep: None, time: t });
        let mut fetch = |_: &Path, _: Time, _: MediaKind| Some(frame.clone());
        let layers = build_layers(&project, &timeline, t, Path::new("media"), true, &mut fetch);
        let scene = Scene { project: project.clone(), timeline: timeline.clone(), folder: "media".into(), layers,
                            canvas: Canvas { width: size.0, height: size.1, frame: project.frame() }, time: t, read_back: false };
        let started = std::time::Instant::now();
        let prepared;
        match gpu.as_deref_mut() {
            Some(g) => {
                let mut pictures = Pictures::new();
                collect_pictures(&scene.layers, &mut pictures);
                prepared = started.elapsed();
                let mut kept = std::mem::take(&mut titles.kept);
                let mut media = LayerMedia { pictures: Arc::new(pictures), titles: &mut titles };
                let _ = export::draw_frame_gpu(g, &scene.project, &scene.timeline, &scene.folder, luts.clone(), size.0, size.1,
                                               scene.canvas.frame, t, &mut media, &mut kept);
                titles.kept = kept;
                g.wait();
            }
            None => {
                prepared = std::time::Duration::ZERO;
                let _ = draw_cpu(&scene, &luts, &mut titles);
            }
        }
        // The first frame makes the pipelines and pictures: not counted.
        if i > 0 {
            times.push(started.elapsed().as_secs_f64() * 1000.0);
            prep.push(prepared.as_secs_f64() * 1000.0);
        }
    }
    let mean = |v: &[f64]| v.iter().sum::<f64>() / v.len().max(1) as f64;
    let mut sorted = times.clone();
    sorted.sort_by(f64::total_cmp);
    let p95 = sorted.get(((sorted.len() as f64 * 0.95).ceil() as usize).saturating_sub(1)).copied().unwrap_or(0.0);
    let late = times.iter().filter(|&&t| t > 1000.0 / 30.0).count() as f64 / times.len().max(1) as f64;
    (mean(&times), p95, late, mean(&prep))
}

/// The nearest picture there is of a file to a media time.
fn nearest<T>(pictures: &BTreeMap<i64, Arc<T>>, t: i64) -> Option<Arc<T>> {
    let before = pictures.range(..=t).next_back();
    let after = pictures.range(t..).next();
    match (before, after) {
        (Some(b), Some(a)) => Some(if t - b.0 <= a.0 - t { b.1.clone() } else { a.1.clone() }),
        (Some(x), None) | (None, Some(x)) => Some(x.1.clone()),
        (None, None) => None,
    }
}

struct LayerVideo {
    pictures: Arc<Pictures>,
    path: PathBuf,
    current: Option<Arc<Pic>>,
}

impl VideoSource for LayerVideo {
    fn advance(&mut self, source_time: Time) {
        self.current = self.pictures.get(&self.path).and_then(|p| nearest(p, source_time.0));
    }
    /// None for a picture on the card: the card renderer takes `card` instead.
    fn picture(&self) -> Option<&Picture> { self.current.as_deref().and_then(Pic::picture) }
    fn frame(&self) -> Option<&Frame> { self.current.as_deref().and_then(|p| p.frame.as_deref()) }
    fn card(&self) -> Option<&crate::media::CardFrame> { self.current.as_deref().and_then(|p| p.card.as_ref()) }
}

/// Titles drawn by Windows' text engine, kept by their look and size; and what the drawer keeps between frames
/// (pictures and titles converted and on the card).
#[derive(Default)]
struct Titles {
    kept: export::Kept,
    drawn: HashMap<(u64, u32, u32), Picture>,
    order: VecDeque<(u64, u32, u32)>,
    /// Windows' text engine, made on the drawing thread when first needed; Err where there is none.
    system: Option<Result<Box<dyn Media>, String>>,
}

/// The export's `Media`, answered from the layer list's pictures.
struct LayerMedia<'a> {
    pictures: Arc<Pictures>,
    titles: &'a mut Titles,
}

impl Media for LayerMedia<'_> {
    fn video(&mut self, path: &Path, _: Time) -> Result<Box<dyn VideoSource>, String> {
        if !self.pictures.contains_key(path) { return Err("not decoded yet".into()); }
        Ok(Box::new(LayerVideo { pictures: self.pictures.clone(), path: path.to_path_buf(), current: None }))
    }

    fn still(&mut self, path: &Path, _: u32) -> Result<Picture, String> {
        self.pictures.get(path).and_then(|p| nearest(p, 0)).and_then(|p| p.picture().cloned())
            .ok_or_else(|| "not decoded yet".into())
    }

    fn title(&mut self, look: &TitleLook, width: u32, height: u32) -> Result<Picture, String> {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        format!("{look:?}").hash(&mut h);
        let key = (h.finish(), width, height);
        if let Some(p) = self.titles.drawn.get(&key) { return Ok(p.clone()); }
        let system = self.titles.system.get_or_insert_with(export::system_media);
        let made = system.as_mut().map_err(|e| e.clone())?.title(look, width, height)?;
        self.titles.drawn.insert(key, made.clone());
        self.titles.order.push_back(key);
        while self.titles.order.len() > KEEP_TITLES {
            if let Some(old) = self.titles.order.pop_front() { self.titles.drawn.remove(&old); }
        }
        Ok(made)
    }

    fn sound(&mut self, _: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> { Err("no sound in the preview".into()) }

    /// A slowed clip mixing its frames: the same pictures (its neighbouring frames are among them, in memory).
    fn video_in_memory(&mut self, path: &Path, from: Time) -> Option<Result<Box<dyn VideoSource>, String>> {
        let in_memory = self.pictures.get(path)?.values().any(|p| p.frame.is_some());
        in_memory.then(|| self.video(path, from))
    }
}

/// Everything a frame is drawn from, for the drawing thread.
pub struct Scene {
    pub project: Arc<Project>,
    pub timeline: Arc<Timeline>,
    pub folder: PathBuf,
    pub layers: Vec<LayerInput>,
    pub canvas: Canvas,
    pub time: Time,
    /// A card-drawn frame is also read back as RGBA (for the scopes).
    pub read_back: bool,
}

/// The frame on the processor, through the export's drawer: RGBA, `canvas` sized, opaque.
fn draw_cpu(scene: &Scene, luts: &Arc<LutLibrary>, titles: &mut Titles) -> Frame {
    let mut pictures = Pictures::new();
    collect_pictures(&scene.layers, &mut pictures);
    let mut kept = std::mem::take(&mut titles.kept);
    let mut media = LayerMedia { pictures: Arc::new(pictures), titles };
    let c = scene.canvas;
    let img = export::draw_frame(&scene.project, &scene.timeline, &scene.folder, luts.clone(), c.width, c.height, c.frame,
                                 scene.time, &mut media, &mut kept);
    titles.kept = kept;
    let mut rgba = vec![0u8; c.width as usize * c.height as usize * 4];
    img.write_rgba(&mut rgba);
    Frame { width: c.width, height: c.height, rgba, card: None, deep: None, time: scene.time }
}

/// eframe's graphics device, for drawing frames on the card the window shows them from (set when the window starts).
static RENDER_STATE: std::sync::OnceLock<eframe::egui_wgpu::RenderState> = std::sync::OnceLock::new();

/// Lets full frames be drawn on the window's own graphics device and shown without copying them back.
pub fn set_render_state(state: Option<eframe::egui_wgpu::RenderState>) {
    if let Some(s) = state { let _ = RENDER_STATE.set(s); }
}

/// Whether decoded video stays on the graphics card (`enable_cards`).
static CARDS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub fn cards_on() -> bool { CARDS.load(std::sync::atomic::Ordering::Relaxed) }

/// Lets the decoders leave their pictures on the window's graphics card, where the card renderer draws them with
/// no copy, when that can work: the window's device is Direct3D 12 with NV12 textures, the card renderer starts on
/// it, and the processor isn't asked for (Preferences, or DESTINOVA_RENDERER=cpu). Call once, after `set_render_state`. True if on.
pub fn enable_cards(frames: &crate::media::FrameServer) -> bool {
    if crate::prefs::renderer_is_processor() { return false; }
    let Some(state) = RENDER_STATE.get() else { return false };
    if state.adapter.get_info().backend != wgpu::Backend::Dx12
        || !state.device.features().contains(wgpu::Features::TEXTURE_FORMAT_NV12) { return false; }
    // The drawing thread makes its renderer the same way: if this one can't start, neither will that one.
    if crate::render::gpu::GpuRenderer::new(state.device.clone(), state.queue.clone()).is_err() { return false; }
    let on = frames.send_to_card(Some(&state.device));
    CARDS.store(on, std::sync::atomic::Ordering::Relaxed);
    on
}

/// The graphics-card renderer the drawing thread uses, if any.
enum Gpu {
    /// On the window's device: frames are shown straight from the card.
    Shared(crate::render::gpu::GpuRenderer, eframe::egui_wgpu::RenderState),
    /// On a device of its own: frames are read back and uploaded like the processor's.
    Headless(crate::render::gpu::GpuRenderer),
    None,
}

impl Gpu {
    /// The window's device, else one of its own, else none (also when the processor is asked for:
    /// `prefs::renderer_is_processor`); and, when it isn't the window's device, why not, in words for the readout.
    fn new() -> (Gpu, Option<String>) {
        if crate::prefs::renderer_is_processor() {
            return (Gpu::None, Some("the processor is chosen (Preferences or DESTINOVA_RENDERER=cpu)".into()));
        }
        // A card whose driver crashed or drew wrongly when tried in a copy of the app isn't used (gpu/probe.rs).
        if !crate::render::gpu::probe::usable() {
            return (Gpu::None, Some("the graphics card failed its safety check (a test drawing in a copy of the app)".into()));
        }
        let shared = match RENDER_STATE.get() {
            Some(state) => match crate::render::gpu::GpuRenderer::new(state.device.clone(), state.queue.clone()) {
                Ok(mut r) => {
                    r.shrink_before_effects = true;
                    return (Gpu::Shared(r, state.clone()), None);
                }
                Err(e) => format!("the window's graphics device: {e}"),
            },
            None => "no window graphics device".into(),
        };
        match crate::render::gpu::headless(false) {
            Ok(mut r) => {
                r.shrink_before_effects = true;
                (Gpu::Headless(r), Some(shared))
            }
            Err(e) => (Gpu::None, Some(format!("{shared}; no other graphics card: {e}"))),
        }
    }

    /// The card renderer's working pictures held, bytes and count.
    fn pool(&self) -> (u64, usize) {
        match self {
            Gpu::Shared(g, _) | Gpu::Headless(g) => g.pool_bytes(),
            Gpu::None => (0, 0),
        }
    }

    /// Lets go of the card renderer's working pictures (frames have stopped for a while).
    fn trim(&mut self) {
        match self {
            Gpu::Shared(g, _) | Gpu::Headless(g) => g.trim(),
            Gpu::None => {}
        }
    }

    fn name(&self) -> &'static str {
        match self {
            Gpu::Shared(..) => "graphics card",
            Gpu::Headless(_) => "graphics card (own device, copied back)",
            Gpu::None => "processor",
        }
    }
}

/// Which renderer drew the last full frame, how long it took, and why it isn't the window's graphics card if it
/// isn't (for the playback readout).
#[derive(Clone, Debug, Default)]
pub struct RendererInfo {
    pub name: &'static str,
    pub why: Option<String>,
    pub last: std::time::Duration,
    /// The card renderer's working pictures kept for reuse: bytes and how many (none on the processor).
    pub pool: (u64, usize),
}

/// A frame on the window's graphics card, registered with egui; freed when the last user lets go.
pub struct CardFrame {
    pub id: egui::TextureId,
    _texture: wgpu::Texture,
    state: eframe::egui_wgpu::RenderState,
}

impl Drop for CardFrame {
    fn drop(&mut self) { self.state.renderer.write().free_texture(&self.id); }
}

/// A finished frame: on the card (shown as it is) and/or as RGBA (uploaded; also what the scopes read).
pub struct Drawn {
    pub card: Option<CardFrame>,
    pub frame: Option<Arc<Frame>>,
    /// The scope the Scopes panel asked for, measured on this frame (on the card when it was drawn there).
    pub scopes: Option<Measured>,
    /// The media time of each layer's picture it was drawn from (`made_from`): a frame shown for a moment can be
    /// checked to be that moment's.
    pub made_from: Vec<Option<i64>>,
}

/// The media time of each layer's picture, in order (None for a layer without one): what a frame drawn from these
/// layers is made of.
pub fn made_from(layers: &[LayerInput]) -> Vec<Option<i64>> { layers.iter().map(|l| l.picture.as_ref().map(|f| f.time.0)).collect() }

/// Copies the renderer's frame (reused for the next one) into a texture of its own that egui shows.
fn keep_on_card(state: &eframe::egui_wgpu::RenderState, frame: &wgpu::Texture) -> CardFrame {
    let (id, texture) = shown_on_card(&state.device, &state.queue, &mut state.renderer.write(), frame);
    CardFrame { id, _texture: texture, state: state.clone() }
}

/// The renderer's frame copied into a texture registered with egui. egui's renderer reads a texture's values as
/// they are to be shown (its shader samples them as display values) and wants `Rgba8Unorm`: the Rec. 709 bytes
/// go in as they are. An sRGB texture would have them turned into light when sampled, which egui then shows as
/// if they were display values: everything far too dark.
fn shown_on_card(device: &wgpu::Device, queue: &wgpu::Queue, renderer: &mut eframe::egui_wgpu::Renderer,
                 frame: &wgpu::Texture) -> (egui::TextureId, wgpu::Texture) {
    let size = frame.size();
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("program monitor frame"),
        size, mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("program monitor copy") });
    encoder.copy_texture_to_texture(frame.as_image_copy(), texture.as_image_copy(), size);
    queue.submit([encoder.finish()]);
    let view = texture.create_view(&Default::default());
    let id = renderer.register_native_texture(device, &view, wgpu::FilterMode::Linear);
    (id, texture)
}

fn has_neighbours(layers: &[LayerInput]) -> bool {
    layers.iter().any(|l| !l.neighbours.is_empty() || has_neighbours(&l.nested))
}

/// A frame's scopes as the Scopes panel shows them (`crate::scopes`): which scope, and its counts.
pub type Measured = Arc<(crate::scopes::ScopeKind, crate::scopes::ScopeAnalysis)>;

/// The scope the Scopes panel asks for, and when it last did (it asks while it is drawn).
static WANTED: parking_lot::Mutex<Option<(crate::scopes::ScopeKind, std::time::Instant)>> = parking_lot::Mutex::new(None);
/// The scopes of the full frame the program monitor shows (None while it shows a picture it draws itself).
static SHOWN: parking_lot::Mutex<Option<Measured>> = parking_lot::Mutex::new(None);

/// The Scopes panel wants this scope of the frames drawn: they are measured with each one for the next second.
pub fn want_scopes(kind: crate::scopes::ScopeKind) { *WANTED.lock() = Some((kind, std::time::Instant::now())); }

fn wanted_scopes() -> Option<crate::scopes::ScopeKind> {
    WANTED.lock().filter(|(_, at)| at.elapsed() < std::time::Duration::from_secs(1)).map(|(k, _)| k)
}

/// The scopes of the frame on screen, set by the preview as it shows a full frame.
pub fn set_shown_scopes(m: Option<Measured>) { *SHOWN.lock() = m; }
pub fn shown_scopes() -> Option<Measured> { SHOWN.lock().clone() }

/// The scopes of a frame in memory (no card), as the Scopes panel measures them.
fn scopes_of(frame: &Frame, kind: crate::scopes::ScopeKind) -> Measured {
    use crate::scopes::{FramePixels, ScopeAnalysis, SCOPE_LEVELS, SCOPE_VECTOR, SCOPE_WIDTH};
    let small = FramePixels::shrink(frame.width as usize, frame.height as usize, &frame.rgba, SCOPE_WIDTH);
    Arc::new((kind, ScopeAnalysis::analyse(&small, &[kind], SCOPE_LEVELS, SCOPE_VECTOR)))
}

/// Draws a frame. The one place that picks the renderer: the graphics card when there is one, the processor
/// otherwise (the reference, and what the export does without a card).
fn render(scene: &Scene, luts: &Arc<LutLibrary>, titles: &mut Titles, gpu: &mut Gpu) -> Drawn {
    let c = scene.canvas;
    let card_frame = |g: &mut crate::render::gpu::GpuRenderer, titles: &mut Titles| {
        let mut pictures = Pictures::new();
        // A slowed clip's neighbouring frames left on the card come back as bytes: its in-between frame is made
        // from bytes (export::tween).
        collect_pictures_with(&scene.layers, &mut pictures, &mut |f| {
            let card = f.card.as_ref()?;
            let mut rgba = vec![];
            g.nv12_to_rgba(card.ready(), &mut rgba);
            let (w, h) = (card.texture.width(), card.texture.height());
            (rgba.len() == w as usize * h as usize * 4).then(|| Arc::new(Frame { width: w, height: h, rgba, card: None, deep: None, time: f.time }))
        });
        let started = std::time::Instant::now();
        let mut kept = std::mem::take(&mut titles.kept);
        let mut media = LayerMedia { pictures: Arc::new(pictures), titles };
        let texture = export::draw_frame_gpu(g, &scene.project, &scene.timeline, &scene.folder, luts.clone(), c.width, c.height,
                                             c.frame, scene.time, &mut media, &mut kept);
        // Slowed clips' optical flow that can't keep up while playing gives way to blending until play stops.
        if scene.read_back {
            kept.set_quick(false);
        } else if has_neighbours(&scene.layers) && started.elapsed().as_secs_f64() > c.frame.as_seconds() * 0.75 {
            kept.set_quick(true);
        }
        titles.kept = kept;
        texture
    };
    let read = |g: &mut crate::render::gpu::GpuRenderer, tex: &wgpu::Texture| {
        let mut rgba = vec![];
        g.read_rgba(tex, &mut rgba);
        (rgba.len() == c.width as usize * c.height as usize * 4)
            .then(|| Arc::new(Frame { width: c.width, height: c.height, rgba, time: scene.time, card: None, deep: None }))
    };
    // The scope the Scopes panel shows, measured on the card from the frame drawn there: only its counts come back.
    let on_card = |g: &mut crate::render::gpu::GpuRenderer, tex: &wgpu::Texture| wanted_scopes().map(|kind| {
        use crate::scopes::{SCOPE_LEVELS, SCOPE_VECTOR, SCOPE_WIDTH};
        Arc::new((kind, g.scopes(tex, &[kind], SCOPE_WIDTH, SCOPE_LEVELS, SCOPE_VECTOR)))
    });
    match gpu {
        Gpu::Shared(g, state) => {
            let tex = card_frame(g, titles);
            let card = keep_on_card(state, &tex);
            let scopes = on_card(g, &tex);
            // Read back only when paused: Auto and Match measure it, and nothing else needs it.
            let frame = if scene.read_back { read(g, &tex) } else { None };
            Drawn { card: Some(card), frame, scopes, made_from: vec![] }
        }
        Gpu::Headless(g) => {
            let tex = card_frame(g, titles);
            let scopes = on_card(g, &tex);
            match read(g, &tex) {
                Some(f) => Drawn { card: None, frame: Some(f), scopes, made_from: vec![] },
                None => {
                    let f = draw_cpu(scene, luts, titles);
                    Drawn { scopes: wanted_scopes().map(|k| scopes_of(&f, k)), card: None, frame: Some(Arc::new(f)), made_from: vec![] }
                }
            }
        }
        Gpu::None => {
            let f = draw_cpu(scene, luts, titles);
            Drawn { scopes: wanted_scopes().map(|k| scopes_of(&f, k)), card: None, frame: Some(Arc::new(f)), made_from: vec![] }
        }
    }
}

/// What a finished frame was drawn from.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct Key {
    pub time: Time,
    /// Changes whenever the project does.
    pub project: u64,
    pub canvas: Canvas,
    /// The pictures used (a better one arriving draws the frame again).
    pub pictures: u64,
}

impl Key {
    pub fn new(time: Time, project: u64, canvas: Canvas, layers: &[LayerInput]) -> Key {
        // A picture is known by where it is in memory and by what it is (its media time and size): memory freed
        // can be given to a new picture, and by its address alone a new picture could take the key of a frame drawn
        // earlier from another, so that frame (a different moment) would be shown again.
        fn picture(f: &Arc<crate::media::Frame>, h: &mut std::collections::hash_map::DefaultHasher) {
            (Arc::as_ptr(f) as usize, f.time.0, f.width, f.height).hash(h);
        }
        fn add(layers: &[LayerInput], h: &mut std::collections::hash_map::DefaultHasher) {
            for l in layers {
                match &l.picture { Some(p) => picture(p, h), None => 0usize.hash(h) }
                for (_, f) in &l.neighbours { picture(f, h); }
                add(&l.nested, h);
            }
        }
        let mut h = std::collections::hash_map::DefaultHasher::new();
        add(layers, &mut h);
        Key { time, project, canvas, pictures: h.finish() }
    }
}

struct Job {
    key: Key,
    scene: Scene,
    /// Drawn ahead of the playhead: only when nothing is asked for now.
    ahead: bool,
}

/// Which waiting job to draw next, taken out of `waiting`: the newest asked for now (the ones before it have been
/// played or scrubbed past, and so have frames ahead of an earlier time); otherwise the earliest frame drawn ahead.
/// Jobs already drawn (`drawn`) are dropped.
fn next_job(waiting: &mut Vec<Job>, drawn: impl Fn(&Key) -> bool) -> Option<Job> {
    waiting.retain(|j| !drawn(&j.key));
    if let Some(i) = waiting.iter().rposition(|j| !j.ahead) {
        let now = waiting.remove(i);
        waiting.retain(|j| j.ahead && j.key.time > now.key.time);
        return Some(now);
    }
    while waiting.len() > MAX_WAITING { waiting.remove(0); }
    let i = waiting.iter().enumerate().min_by_key(|(_, j)| j.key.time).map(|(i, _)| i)?;
    Some(waiting.remove(i))
}

#[derive(Default)]
struct Done {
    renderer: Option<RendererInfo>,
    frames: HashMap<Key, Arc<Drawn>>,
    order: VecDeque<Key>,
    /// How long the frames drawn since `take_render_times` last asked took: in all, the slowest, how many.
    timing: (std::time::Duration, std::time::Duration, u32),
}

/// What `Program::show` has for a frame.
pub enum Shown {
    Ready(Arc<Drawn>),
    /// Being drawn; the window is woken when it is ready.
    Drawing,
}

/// Draws full frames on a thread of its own: the newest asked for first, then frames ahead of the playhead.
pub struct Program {
    tx: Sender<Job>,
    done: Arc<Mutex<Done>>,
    asked: Option<Key>,
    /// Frames ahead already sent, so they aren't sent again every refresh.
    sent_ahead: VecDeque<Key>,
}

impl Program {
    pub fn new(wake: Arc<dyn Fn() + Send + Sync>) -> Program { Program::with_card(wake, true) }

    /// With `card` false, frames are always drawn on the processor.
    fn with_card(wake: Arc<dyn Fn() + Send + Sync>, card: bool) -> Program {
        let (tx, rx) = crossbeam_channel::unbounded::<Job>();
        let done: Arc<Mutex<Done>> = Default::default();
        let out = done.clone();
        std::thread::Builder::new().name("program-monitor".into()).spawn(move || work(rx, out, wake, card)).ok();
        Program { tx, done, asked: None, sent_ahead: VecDeque::new() }
    }

    /// The frame for `key`, drawn from `scene` (made only when needed: it isn't when the frame is kept).
    pub fn show(&mut self, key: Key, scene: impl FnOnce() -> Scene) -> Shown {
        if let Some(found) = self.done.lock().frames.get(&key) { return Shown::Ready(found.clone()); }
        if self.asked != Some(key) {
            self.asked = Some(key);
            let _ = self.tx.send(Job { key, scene: scene(), ahead: false });
        }
        Shown::Drawing
    }
}

impl Program {
    /// While the frame for `key` is being drawn: the newest finished frame before it of the same project and size,
    /// to show meanwhile (a frame repeated rather than the picture standing still).
    pub fn latest_before(&self, key: &Key) -> Option<Arc<Drawn>> {
        let d = self.done.lock();
        d.frames.iter()
            .filter(|(k, _)| k.project == key.project && k.canvas == key.canvas && k.time <= key.time)
            .max_by_key(|(k, _)| k.time)
            .map(|(_, f)| f.clone())
    }

    /// How long the frames drawn since the last call took to draw, in milliseconds: on average and the slowest
    /// (None when none was drawn). Starts counting again.
    pub fn take_render_times(&self) -> Option<(f64, f64)> {
        let (all, slowest, count) = std::mem::take(&mut self.done.lock().timing);
        (count > 0).then(|| (all.as_secs_f64() * 1000.0 / count as f64, slowest.as_secs_f64() * 1000.0))
    }

    /// Which renderer drew the last frame, and how long it took (None before the first).
    pub fn renderer(&self) -> Option<RendererInfo> { self.done.lock().renderer.clone() }

    /// Draws the frame for `key` when there is nothing more pressing (while playing, the frames just ahead of the
    /// playhead, so they are ready when it gets there).
    pub fn prepare(&mut self, key: Key, scene: impl FnOnce() -> Scene) {
        if self.sent_ahead.contains(&key) || self.done.lock().frames.contains_key(&key) { return; }
        self.sent_ahead.push_back(key);
        while self.sent_ahead.len() > 4 * MAX_WAITING { self.sent_ahead.pop_front(); }
        let _ = self.tx.send(Job { key, scene: scene(), ahead: true });
    }

}

fn work(rx: Receiver<Job>, done: Arc<Mutex<Done>>, wake: Arc<dyn Fn() + Send + Sync>, card: bool) {
    let mut luts: Option<(PathBuf, Arc<LutLibrary>)> = None;
    let mut titles = Titles::default();
    // Made on the first frame, on this thread.
    let mut gpu: Option<(Gpu, Option<String>)> = None;
    let mut waiting: Vec<Job> = vec![];
    // Whether the card's working pictures were let go since the last frame.
    let mut trimmed = true;
    loop {
        if waiting.is_empty() {
            // No frame asked for this long (paused, or a plain picture playing): the card's working pictures go,
            // and come back in a few milliseconds with the next frame.
            match rx.recv_timeout(IDLE_TRIM) {
                Ok(j) => waiting.push(j),
                Err(crossbeam_channel::RecvTimeoutError::Timeout) => {
                    if !trimmed {
                        if let Some((g, _)) = gpu.as_mut() {
                            g.trim();
                            if let Some(r) = done.lock().renderer.as_mut() { r.pool = g.pool(); }
                        }
                        trimmed = true;
                    }
                    continue;
                }
                // The project closed: the renderer and all it holds go with this thread.
                Err(crossbeam_channel::RecvTimeoutError::Disconnected) => return,
            }
        }
        trimmed = false;
        while let Ok(j) = rx.try_recv() { waiting.push(j); }
        let Some(job) = next_job(&mut waiting, |k| done.lock().frames.contains_key(k)) else { continue };
        if luts.as_ref().is_none_or(|(f, _)| *f != job.scene.folder) {
            luts = Some((job.scene.folder.clone(), Arc::new(LutLibrary::for_media_folder(&job.scene.folder))));
        }
        let Some((_, library)) = &luts else { continue };
        let (gpu, why) = gpu.get_or_insert_with(|| if card { Gpu::new() } else { (Gpu::None, Some("off".into())) });
        let began = std::time::Instant::now();
        let mut drawn = render(&job.scene, library, &mut titles, gpu);
        drawn.made_from = made_from(&job.scene.layers);
        let frame = Arc::new(drawn);
        let took = began.elapsed();
        done.lock().renderer = Some(RendererInfo { name: gpu.name(), why: why.clone(), last: took, pool: gpu.pool() });
        {
            let mut d = done.lock();
            d.timing = (d.timing.0 + took, d.timing.1.max(took), d.timing.2 + 1);
            d.frames.insert(job.key, frame);
            d.order.push_back(job.key);
            while d.order.len() > KEEP {
                if let Some(old) = d.order.pop_front() { d.frames.remove(&old); }
            }
        }
        wake();
    }
}

/// Keeps the project the frames are drawn from, and a number that changes whenever it does.
#[derive(Default)]
pub struct ProjectCopy {
    copy: Option<(Arc<Project>, Arc<Timeline>, u64)>,
    next: u64,
}

impl ProjectCopy {
    /// The kept copy of `project` (made again when it changed), its timeline and its change number.
    pub fn of(&mut self, project: &Project) -> (Arc<Project>, Arc<Timeline>, u64) {
        if let Some((p, t, n)) = &self.copy {
            if **p == *project { return (p.clone(), t.clone(), *n); }
        }
        self.next += 1;
        let p = Arc::new(project.clone());
        let t = Arc::new(Timeline::new(&p));
        self.copy = Some((p.clone(), t.clone(), self.next));
        (p, t, self.next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{MediaItem, TrackKind, Transition, TransitionKind};
    use std::time::Duration;

    /// The card's frame shows on screen with the values it has: a grey ramp copied as the Program monitor copies
    /// it, drawn by egui's own renderer into a display-valued target like the window's, comes back unchanged (an
    /// sRGB texture made it far too dark: 50% grey showed at about 21%).
    #[test]
    fn the_card_frame_shows_with_its_own_values() {
        use eframe::egui_wgpu::{Renderer, RendererOptions, ScreenDescriptor};
        let Some((_turn, gpu)) = crate::render::gpu::test_renderer() else { return };
        let (device, queue) = (gpu.device(), gpu.queue());
        let (w, h) = (256u32, 4u32);
        let ramp: Vec<u8> = (0..w * h).flat_map(|i| { let v = (i % w) as u8; [v, v, v, 255] }).collect();
        let size = wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 };
        let texture = |usage| device.create_texture(&wgpu::TextureDescriptor {
            label: None, size, mip_level_count: 1, sample_count: 1, dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm, usage, view_formats: &[],
        });
        // The renderer's frame (Rec. 709 values, `Rgba8Unorm`).
        let frame = texture(wgpu::TextureUsages::COPY_SRC | wgpu::TextureUsages::COPY_DST);
        queue.write_texture(frame.as_image_copy(), &ramp,
                            wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(w * 4), rows_per_image: Some(h) }, size);
        let mut egui = Renderer::new(device, wgpu::TextureFormat::Rgba8Unorm, RendererOptions { dithering: false, ..Default::default() });
        let (id, _kept) = shown_on_card(device, queue, &mut egui, &frame);
        // Drawn over the whole of a window-like target, a pixel of the frame to a pixel of the screen.
        let target = texture(wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC);
        let mut mesh = egui::Mesh::with_texture(id);
        let rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(w as f32, h as f32));
        mesh.add_rect_with_uv(rect, egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)), egui::Color32::WHITE);
        let jobs = [egui::ClippedPrimitive { clip_rect: rect, primitive: egui::epaint::Primitive::Mesh(mesh) }];
        let screen = ScreenDescriptor { size_in_pixels: [w, h], pixels_per_point: 1.0 };
        let mut encoder = device.create_command_encoder(&Default::default());
        let extra = egui.update_buffers(device, queue, &mut encoder, &jobs, &screen);
        {
            let view = target.create_view(&Default::default());
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: None,
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &view, resolve_target: None, depth_slice: None,
                    ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::BLACK), store: wgpu::StoreOp::Store },
                })],
                ..Default::default()
            }).forget_lifetime();
            egui.render(&mut pass, &jobs, &screen);
        }
        let read = device.create_buffer(&wgpu::BufferDescriptor {
            label: None, size: (w * h * 4) as u64, usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ, mapped_at_creation: false,
        });
        encoder.copy_texture_to_buffer(target.as_image_copy(),
            wgpu::TexelCopyBufferInfo { buffer: &read, layout: wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(w * 4), rows_per_image: Some(h) } },
            size);
        queue.submit(extra.into_iter().chain([encoder.finish()]));
        read.slice(..).map_async(wgpu::MapMode::Read, |_| {});
        let _ = device.poll(wgpu::PollType::wait_indefinitely());
        let shown = read.slice(..).get_mapped_range().to_vec();
        let worst = shown.iter().zip(&ramp).map(|(a, b)| (*a as i32 - *b as i32).abs()).max().unwrap();
        assert!(worst <= 1, "the frame shows changed by up to {worst}: 128 shows as {}", shown[(128 + w) as usize * 4]);
    }

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn item(kind: MediaKind, file: &str) -> MediaItem {
        MediaItem { id: Default::default(), name: file.into(), kind, file_name: file.into(), duration: s(100.0),
            width: 16, height: 8, frame_rate: None, has_audio: false, extra: Default::default() }
    }

    /// Two video tracks: a.mp4 for 0–4 s then b.mp4 for 4–8 s with a dissolve, and c.mp4 above for 1–2 s.
    fn project() -> Project {
        let mut p = Project::new("Test");
        p.settings.width = 16;
        p.settings.height = 8;
        let (a, b, c) = (item(MediaKind::Video, "a.mp4"), item(MediaKind::Video, "b.mp4"), item(MediaKind::Video, "c.mp4"));
        p.tracks[0].clips.push(Clip::new(a.id, s(0.0), s(4.0)));
        let mut second = Clip::new(b.id, s(4.0), s(4.0));
        second.transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(1.0)));
        p.tracks[0].clips.push(second);
        let v2 = p.add_track(TrackKind::Video);
        let v2 = p.tracks.iter().position(|t| t.id == v2).unwrap();
        p.tracks[v2].clips.push(Clip::new(c.id, s(1.0), s(1.0)));
        p.media.extend([a, b, c]);
        p
    }

    fn solid(rgba: [u8; 4]) -> Arc<Frame> {
        Arc::new(Frame { width: 16, height: 8, rgba: rgba.repeat(16 * 8), card: None, deep: None, time: Time::ZERO })
    }

    /// Red for a.mp4, blue for b.mp4, green for c.mp4.
    fn fetch(path: &Path, _: Time, _: MediaKind) -> Option<Arc<Frame>> {
        let name = path.file_name()?.to_str()?;
        Some(solid(match name { "a.mp4" => [255, 0, 0, 255], "b.mp4" => [0, 0, 255, 255], _ => [0, 255, 0, 255] }))
    }

    fn layers(p: &Project, t: f64) -> Vec<LayerInput> {
        build_layers(p, &Timeline::new(p), s(t), Path::new("media"), true, &mut fetch)
    }

    fn drawn(p: &Project, t: f64) -> Frame {
        let scene = Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(p)), folder: "media".into(),
            layers: layers(p, t), canvas: Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() }, time: s(t), read_back: true };
        draw_cpu(&scene, &Arc::new(LutLibrary::new(None)), &mut Titles::default())
    }

    fn px(f: &Frame, x: usize, y: usize) -> [u8; 4] {
        let i = (y * f.width as usize + x) * 4;
        [f.rgba[i], f.rgba[i + 1], f.rgba[i + 2], f.rgba[i + 3]]
    }

    #[test]
    fn layers_are_listed_lowest_first_with_their_pictures() {
        let p = project();
        let one = layers(&p, 0.5);
        assert_eq!(one.len(), 1);
        assert_eq!(one[0].path.as_deref(), Some(Path::new("media/a.mp4")));
        assert!(one[0].picture.is_some());
        assert!(is_simple(&one));
        let two = layers(&p, 1.5);
        assert_eq!(two.iter().map(|l| l.track).collect::<Vec<_>>(), vec![0, 1]);
        assert!(!is_simple(&two));
        // In the dissolve both clips are drawn, the outgoing first.
        let mixing = layers(&p, 3.9);
        assert_eq!(mixing.len(), 2);
        assert!(mixing[0].transition.is_some() && mixing[1].transition.is_some());
        assert!(!is_simple(&mixing));
        assert!(layers(&p, 9.0).is_empty());
    }

    #[test]
    fn a_turned_or_blended_picture_is_not_simple() {
        let mut p = project();
        p.tracks[0].clips[0].transform.rotation = 90.0;
        assert!(!is_simple(&layers(&p, 0.5)));
        p.tracks[0].clips[0].transform.rotation = 360.0;
        assert!(is_simple(&layers(&p, 0.5)));
        p.tracks[0].clips[0].blend_mode = serde_json::json!("multiply");
        assert!(!is_simple(&layers(&p, 0.5)));
    }

    #[test]
    fn the_frame_is_drawn_as_the_export_draws_it() {
        let p = project();
        assert_eq!(px(&drawn(&p, 0.5), 8, 4), [255, 0, 0, 255]);
        // The upper track covers the lower.
        assert_eq!(px(&drawn(&p, 1.5), 8, 4), [0, 255, 0, 255]);
        // Halfway through the dissolve: some of each.
        let mid = px(&drawn(&p, 4.0), 8, 4);
        assert!(mid[0] > 60 && mid[2] > 60 && mid[1] == 0, "{mid:?}");
        // At half opacity over nothing: darker, not see-through (the frame is opaque).
        let mut q = project();
        q.tracks[0].clips[0].opacity = 0.5;
        let half = px(&drawn(&q, 0.5), 8, 4);
        assert!(half[0] > 100 && half[0] < 255 && half[3] == 255, "{half:?}");
        // Multiplied green over red: black.
        let mut q = project();
        q.tracks[1].clips[0].blend_mode = serde_json::json!("multiply");
        assert_eq!(px(&drawn(&q, 1.5), 8, 4), [0, 0, 0, 255]);
        // Screened: yellow.
        q.tracks[1].clips[0].blend_mode = serde_json::json!("screen");
        assert_eq!(px(&drawn(&q, 1.5), 8, 4), [255, 255, 0, 255]);
    }

    #[test]
    fn adjustment_layers_and_turned_pictures() {
        let mut p = project();
        // An adjustment layer above that inverts what is under it.
        let adj = item(MediaKind::Adjustment, "");
        let v3 = p.add_track(TrackKind::Video);
        let v3 = p.tracks.iter().position(|t| t.id == v3).unwrap();
        let mut clip = Clip::new(adj.id, s(0.0), s(1.0));
        clip.effects.push(serde_json::json!({"kind": "invert", "parameters": {"amount": {"value": 1, "keyframes": []}}}));
        p.tracks[v3].clips.push(clip);
        p.media.push(adj);
        let l = layers(&p, 0.5);
        assert_eq!(l.len(), 2);
        assert!(l[1].picture.is_none());
        assert_eq!(px(&drawn(&p, 0.5), 8, 4), [0, 255, 255, 255]);
        // A quarter turn of a 2:1 picture in a 2:1 frame leaves black at the sides.
        let mut q = project();
        q.tracks[0].clips[0].transform.rotation = 90.0;
        let f = drawn(&q, 0.5);
        assert_eq!(px(&f, 0, 4), [0, 0, 0, 255]);
        assert_eq!(px(&f, 8, 4), [255, 0, 0, 255]);
    }

    #[test]
    fn a_layer_not_decoded_yet_is_left_out_and_a_nearby_picture_stands_in() {
        let p = project();
        let mut none = |_: &Path, _: Time, _: MediaKind| None;
        let l = build_layers(&p, &Timeline::new(&p), s(1.5), Path::new("media"), true, &mut none);
        assert!(l.iter().all(|l| l.picture.is_none()));
        let scene = Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers: l, canvas: Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() }, time: s(1.5), read_back: true };
        let f = draw_cpu(&scene, &Arc::new(LutLibrary::new(None)), &mut Titles::default());
        assert_eq!(px(&f, 8, 4), [0, 0, 0, 255]);
        let mut map = BTreeMap::new();
        map.insert(10, Arc::new(Picture::new(1, 1)));
        map.insert(20, Arc::new(Picture::new(2, 2)));
        assert_eq!(nearest(&map, 14).unwrap().width, 1);
        assert_eq!(nearest(&map, 16).unwrap().width, 2);
        assert_eq!(nearest(&map, 99).unwrap().width, 2);
    }

    /// How long a frame with an effect takes on each path, for finding where playback lags:
    /// `cargo test --release -p destinova-studio effect_timings -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn effect_timings() {
        use std::time::Instant;
        let mut p = project();
        p.settings.width = 1920;
        p.settings.height = 1080;
        let clip = &mut p.tracks[0].clips[0];
        clip.effects.push(serde_json::json!({"kind": "gaussianBlur", "parameters": {"radius": {"value": 20, "keyframes": []}}}));
        clip.color = serde_json::json!({"exposure": 0.5, "saturation": 1.3, "contrast": 1.1});
        // A decoded 1920×1080 picture with some detail.
        let rgba: Vec<u8> = (0..1920 * 1080).flat_map(|i| { let v = (i % 251) as u8; [v, 255 - v, (i / 1920 % 255) as u8, 255] }).collect();
        let frame = Arc::new(Frame { width: 1920, height: 1080, rgba, card: None, deep: None, time: Time::ZERO });
        let f = frame.clone();
        let mut fetch = move |_: &Path, _: Time, _: MediaKind| Some(f.clone());
        let l = build_layers(&p, &Timeline::new(&p), s(0.5), Path::new("media"), true, &mut fetch);
        let luts = Arc::new(LutLibrary::new(None));
        let time = |what: &str, n: u32, mut run: Box<dyn FnMut() + '_>| {
            run();
            let at = Instant::now();
            for _ in 0..n { run(); }
            eprintln!("{what}: {:.1} ms", at.elapsed().as_secs_f64() * 1000.0 / n as f64);
        };
        if let Ok(mut g) = crate::render::gpu::headless(true) {
            // As the preview's renderer (`Gpu::new`).
            g.shrink_before_effects = true;
            let mut gpu = Gpu::Headless(g);
            let mut titles = Titles::default();
            let mut plain = p.clone();
            plain.tracks[0].clips[0].effects.clear();
            plain.tracks[0].clips[0].color = serde_json::Value::Null;
            let f = frame.clone();
            let mut fetch = move |_: &Path, _: Time, _: MediaKind| Some(f.clone());
            let lp = build_layers(&plain, &Timeline::new(&plain), s(0.5), Path::new("media"), true, &mut fetch);
            for (w, h, pr, layers, what) in [(64, 36, &plain, lp.clone(), "no effect"), (960, 540, &plain, lp, "no effect"), (64, 36, &p, l.clone(), "blur + colour")] {
                let scene = Scene { project: Arc::new(pr.clone()), timeline: Arc::new(Timeline::new(pr)), folder: "media".into(),
                    layers, canvas: Canvas { width: w, height: h, frame: p.settings.frame_rate.frame() }, time: s(0.5), read_back: false };
                time(&format!("card, {what} ({w}×{h})"), 5, Box::new(|| { render(&scene, &luts, &mut titles, &mut gpu); }));
            }
        }
        // A picture file (a still) on a frame of its own: converted (and sent to the card) once, then kept.
        {
            let mut q = project();
            q.settings.width = 1920;
            q.settings.height = 1080;
            let still = item(MediaKind::Image, "still.png");
            q.tracks[0].clips[0].media_id = still.id;
            q.media.push(still);
            let f = frame.clone();
            let mut fetch = move |_: &Path, _: Time, _: MediaKind| Some(f.clone());
            let ls = build_layers(&q, &Timeline::new(&q), s(0.5), Path::new("media"), true, &mut fetch);
            let scene = Scene { project: Arc::new(q.clone()), timeline: Arc::new(Timeline::new(&q)), folder: "media".into(),
                layers: ls, canvas: Canvas { width: 960, height: 540, frame: q.settings.frame_rate.frame() }, time: s(0.5), read_back: false };
            let mut kept = Titles::default();
            let at = Instant::now();
            draw_cpu(&scene, &luts, &mut kept);
            eprintln!("still, first frame on the processor: {:.1} ms", at.elapsed().as_secs_f64() * 1000.0);
            time("still, later frames on the processor (kept)", 5, Box::new(|| { draw_cpu(&scene, &luts, &mut kept); }));
            time("still, every frame afresh on the processor (as before)", 3, Box::new(|| { draw_cpu(&scene, &luts, &mut Titles::default()); }));
        }
        // While playing now: pictures decoded at the half size the frame is drawn at.
        let half: Vec<u8> = (0..960 * 540).flat_map(|i| { let v = (i % 251) as u8; [v, 255 - v, (i / 960 % 255) as u8, 255] }).collect();
        let half = Arc::new(Frame { width: 960, height: 540, rgba: half, card: None, deep: None, time: Time::ZERO });
        let mut fetch_half = move |_: &Path, _: Time, _: MediaKind| Some(half.clone());
        let lh = build_layers(&p, &Timeline::new(&p), s(0.5), Path::new("media"), true, &mut fetch_half);
        let scene = Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers: lh, canvas: Canvas { width: 960, height: 540, frame: p.settings.frame_rate.frame() }, time: s(0.5), read_back: false };
        time("playing: half-size picture, full frame on the processor (960×540)", 5, Box::new(|| { draw_cpu(&scene, &luts, &mut Titles::default()); }));
        // The window's one-picture path: the look worker draws the look on the whole decoded picture.
        time("look worker (1920×1080, processor)", 3, Box::new(|| {
            let mut px = frame.rgba.clone();
            crate::render::process_rgba(&mut px, 1920, 1080, &l[0].clip, s(0.5), (1920, 1080), 1.0, &luts);
        }));
        for (w, h) in [(960, 540), (1920, 1080)] {
            let scene = Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
                layers: l.clone(), canvas: Canvas { width: w, height: h, frame: p.settings.frame_rate.frame() }, time: s(0.5),
                read_back: false };
            time(&format!("full frame on the processor ({w}×{h})"), 3, Box::new(|| { draw_cpu(&scene, &luts, &mut Titles::default()); }));
            if let Ok(g) = crate::render::gpu::headless(true) {
                let mut gpu = Gpu::Headless(g);
                let mut titles = Titles::default();
                time(&format!("full frame on the card, read back ({w}×{h})"), 10, Box::new(|| { render(&scene, &luts, &mut titles, &mut gpu); }));
            }
        }
    }

    /// `cargo test -p destinova-studio --release program_frame_times -- --ignored --nocapture`: the Program
    /// monitor's frame times (here on whatever card wgpu finds, a software one on a machine without).
    #[test]
    #[ignore]
    fn program_frame_times() {
        let Ok(mut g) = crate::render::gpu::headless(true) else { return };
        g.shrink_before_effects = true;
        for size in [(1920u32, 1080u32), (3840, 2160)] {
            for (effects, grade) in [(0, false), (1, false), (3, false), (3, true)] {
                let frames = if size.0 > 2000 { 4 } else { 8 };
                let (mean, p95, late, prep) = measure_frame_times(Some(&mut g), size, effects, grade, frames);
                eprintln!("card {}×{}, {effects} effects{}: mean {mean:.1} ms, 95th {p95:.1} ms, {:.0}% over 33 ms, processor part {prep:.1} ms",
                          size.0, size.1, if grade { " + grade" } else { "" }, late * 100.0);
            }
        }
    }

    /// A slowed clip with frame blending shows its in-between frames in the preview too: the media frames either
    /// side are fetched, and the frame drawn between them is their mix, on the processor and on the card.
    #[test]
    fn slowed_clips_blend_their_frames_in_the_preview() {
        let mut p = Project::new("Slow");
        (p.settings.width, p.settings.height) = (16, 8);
        let mut v = item(MediaKind::Video, "a.mp4");
        v.frame_rate = Some(editor_core::FrameRate::new(10, 1));
        let mut clip = Clip::new(v.id, s(0.0), s(4.0));
        clip.speed = 0.5;
        clip.slow_motion_quality = editor_core::SlowMotionQuality::FrameBlending;
        p.tracks[0].clips.push(clip);
        p.media.push(v);
        let timeline = Timeline::new(&p);
        // Media frame k (0.1 s each) is all k × 20 grey.
        let mut fetch = |_: &Path, at: Time, _: MediaKind| {
            let k = (at.as_seconds() * 10.0).floor() as u8;
            Some(Arc::new(Frame { width: 16, height: 8, rgba: [k * 20, k * 20, k * 20, 255].repeat(16 * 8), card: None, deep: None, time: at }))
        };
        // At 0.5 s on the timeline: 0.25 s of media, halfway between frames 2 and 3.
        let t = s(0.5);
        let layers = build_layers(&p, &timeline, t, Path::new("media"), true, &mut fetch);
        assert_eq!(layers[0].neighbours.len(), 2, "the frames either side are fetched");
        assert!(!is_simple(&layers), "drawn by the full-frame drawer");
        let scene = || Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers: layers.clone(), canvas: Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() }, time: t, read_back: true };
        let luts = Arc::new(LutLibrary::new(None));
        let cpu = draw_cpu(&scene(), &luts, &mut Titles::default());
        // Between 40 and 60 (mixed in light, so not exactly 50).
        let v = cpu.rgba[(4 * 16 + 8) * 4];
        assert!(v > 42 && v < 58, "processor: {v}");
        let Some((_turn, g)) = crate::render::gpu::test_renderer() else { return };
        let mut gpu = Gpu::Headless(g);
        let drawn = render(&scene(), &luts, &mut Titles::default(), &mut gpu);
        let card = drawn.frame.expect("read back");
        let w = card.rgba[(4 * 16 + 8) * 4];
        assert!(w.abs_diff(v) <= 1, "card {w}, processor {v}");
    }

    /// A clip with a motion blur (as made on the iPad: only a shutter angle) shows its picture smeared along the
    /// movement inside it, paused: the frame before is fetched with it and both drawers smear alike.
    #[test]
    fn motion_blur_smears_the_pictures_movement_while_paused() {
        let (w, h) = (320u32, 180u32);
        let mut p = Project::new("Blur");
        (p.settings.width, p.settings.height) = (w as i64, h as i64);
        p.settings.frame_rate = editor_core::FrameRate::new(30, 1);
        let mut v = item(MediaKind::Video, "game.mp4");
        v.frame_rate = Some(editor_core::FrameRate::new(30, 1));
        (v.width, v.height) = (w as i64, h as i64);
        let mut clip = Clip::new(v.id, s(0.0), s(4.0));
        clip.effects.push(serde_json::json!({"kind": "motionBlur", "parameters": {"shutterAngle": {"value": 180, "keyframes": []}}}));
        p.tracks[0].clips.push(clip);
        p.media.push(v);
        let timeline = Timeline::new(&p);
        // Media frame k: a bright square 16 px further right each frame.
        let mut fetch = |_: &Path, at: Time, _: MediaKind| {
            let k = (at.as_seconds() * 30.0).floor() as usize;
            let rgba = crate::render::flow::pattern(w as usize, h as usize, 60 + 16 * k, 70, 32);
            Some(Arc::new(Frame { width: w, height: h, rgba, card: None, deep: None, time: at }))
        };
        let t = s(5.0 / 30.0 + 0.01);
        let layers = build_layers(&p, &timeline, t, Path::new("media"), true, &mut fetch);
        assert_eq!(layers[0].neighbours.len(), 2, "the frame before is fetched");
        assert!(!is_simple(&layers), "drawn by the full-frame drawer");
        let scene = || Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers: layers.clone(), canvas: Canvas { width: w, height: h, frame: p.settings.frame_rate.frame() }, time: t, read_back: true };
        // Pixels between the background (at most 100) and the square (at least 205) along the middle row: its two
        // edges' ramps.
        let soft = |f: &Frame| (0..w as usize).filter(|&x| { let v = f.rgba[((h as usize / 2) * w as usize + x) * 4]; v > 115 && v < 190 }).count();
        let luts = Arc::new(LutLibrary::new(None));
        let cpu = draw_cpu(&scene(), &luts, &mut Titles::default());
        assert!(soft(&cpu) >= 4, "processor: {} soft pixels", soft(&cpu));
        let Some((_turn, g)) = crate::render::gpu::test_renderer() else { return };
        let mut gpu = Gpu::Headless(g);
        let card = render(&scene(), &luts, &mut Titles::default(), &mut gpu).frame.expect("read back");
        assert!(soft(&card) >= 4, "card: {} soft pixels", soft(&card));
        let worst = card.rgba.iter().zip(&cpu.rgba).map(|(a, b)| a.abs_diff(*b)).max().unwrap_or(0);
        assert!(worst <= 3, "card and processor differ by {worst}");
    }

    #[test]
    fn the_graphics_card_draws_what_the_processor_draws() {
        // Any card will do here, a software one included; without one there is nothing to compare.
        let Some((_turn, g)) = crate::render::gpu::test_renderer() else { return };
        let mut gpu = Gpu::Headless(g);
        let mut q = project();
        q.tracks[1].clips[0].blend_mode = serde_json::json!("screen");
        q.tracks[0].clips[0].transform.rotation = 90.0;
        for t in [0.5, 1.5, 4.0] {
            let scene = Scene { project: Arc::new(q.clone()), timeline: Arc::new(Timeline::new(&q)), folder: "media".into(),
                layers: layers(&q, t), canvas: Canvas { width: 16, height: 8, frame: q.settings.frame_rate.frame() },
                time: s(t), read_back: true };
            let luts = Arc::new(LutLibrary::new(None));
            let card = render(&scene, &luts, &mut Titles::default(), &mut gpu);
            let cpu = draw_cpu(&scene, &luts, &mut Titles::default());
            let card = card.frame.expect("read back");
            for (x, y) in [(8, 4), (1, 4), (8, 1)] {
                let (a, b) = (px(&card, x, y), px(&cpu, x, y));
                assert!(a.iter().zip(&b).all(|(a, b)| a.abs_diff(*b) <= 3), "at {t} s ({x}, {y}): {a:?} vs {b:?}");
            }
        }
    }

    #[test]
    fn pictures_on_the_card_go_to_the_card_renderer_only() {
        // Any card will do, a software one included; NV12 textures only where the adapter has them.
        let Some((_turn, g)) = crate::render::gpu::test_renderer() else { return };
        let nv12 = g.device().features().contains(wgpu::Features::TEXTURE_FORMAT_NV12);
        let texture = g.device().create_texture(&wgpu::TextureDescriptor {
            label: None, size: wgpu::Extent3d { width: 16, height: 8, depth_or_array_layers: 1 }, mip_level_count: 1,
            sample_count: 1, dimension: wgpu::TextureDimension::D2,
            format: if nv12 { wgpu::TextureFormat::NV12 } else { wgpu::TextureFormat::Rgba8Unorm },
            usage: wgpu::TextureUsages::TEXTURE_BINDING, view_formats: &[],
        });
        let card = crate::media::CardFrame { texture, keep: Arc::new(()), yuv: Default::default(), copying: None };
        let on_card = Arc::new(Frame { width: 16, height: 8, rgba: vec![], card: Some(card), deep: None, time: Time::ZERO });
        let p = project();
        let f = on_card.clone();
        let mut fetch_card = move |_: &Path, _: Time, _: MediaKind| Some(f.clone());
        let l = build_layers(&p, &Timeline::new(&p), s(0.5), Path::new("media"), true, &mut fetch_card);
        // Never the window's own upload; the drawer gets the card picture and no bytes.
        assert!(!is_simple(&l));
        let mut pictures = Pictures::new();
        collect_pictures(&l, &mut pictures);
        let mut video = LayerVideo { pictures: Arc::new(pictures), path: "media/a.mp4".into(), current: None };
        video.advance(Time::ZERO);
        assert!(video.picture().is_none() && video.card().is_some());
        if !nv12 { eprintln!("skipped drawing: this adapter has no NV12 textures"); return; }
        // Drawn on the card, the card picture is used: not the black of a picture that isn't there.
        let mut gpu = Gpu::Headless(g);
        let scene = |layers| Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers, canvas: Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() }, time: s(0.5), read_back: true };
        let luts = Arc::new(LutLibrary::new(None));
        let drawn = render(&scene(l), &luts, &mut Titles::default(), &mut gpu).frame.unwrap();
        let mut none = |_: &Path, _: Time, _: MediaKind| None;
        let missing = build_layers(&p, &Timeline::new(&p), s(0.5), Path::new("media"), true, &mut none);
        let blank = render(&scene(missing), &luts, &mut Titles::default(), &mut gpu).frame.unwrap();
        assert_ne!(px(&drawn, 8, 4), px(&blank, 8, 4));
    }

    #[test]
    fn the_frame_asked_for_now_goes_first_then_the_earliest_ahead() {
        let p = project();
        let canvas = Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() };
        let job = |t: f64, ahead: bool| Job {
            key: Key { time: s(t), project: 1, canvas, pictures: 0 },
            scene: Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
                layers: vec![], canvas, time: s(t), read_back: false },
            ahead,
        };
        let times = |w: &Vec<Job>| w.iter().map(|j| j.key.time).collect::<Vec<_>>();
        // Ahead frames wait while frames are asked for now; of those only the newest is drawn, and ahead frames
        // before it are dropped.
        let mut w = vec![job(1.0, true), job(1.1, true), job(0.9, false), job(1.2, true), job(1.05, false)];
        assert_eq!(next_job(&mut w, |_| false).map(|j| j.key.time), Some(s(1.05)));
        assert_eq!(times(&w), vec![s(1.1), s(1.2)]);
        // Then the earliest ahead.
        assert_eq!(next_job(&mut w, |_| false).map(|j| j.key.time), Some(s(1.1)));
        // Ones already drawn are skipped.
        assert!(next_job(&mut w, |k| k.time == s(1.2)).is_none());
        // Too many waiting: the oldest go.
        let mut w: Vec<Job> = (0..20).map(|i| job(2.0 + i as f64 * 0.1, true)).collect();
        assert_eq!(next_job(&mut w, |_| false).map(|j| j.key.time), Some(s(2.8)));
        assert_eq!(w.len(), MAX_WAITING - 1);
    }

    #[test]
    fn premultiplied_bgra() {
        let f = Frame { width: 2, height: 1, rgba: vec![255, 128, 0, 255, 200, 100, 50, 128], card: None, deep: None, time: Time::ZERO };
        assert_eq!(to_picture(&f).bgra, vec![0, 128, 255, 255, 25, 50, 100, 128]);
    }

    #[test]
    fn the_project_copy_changes_number_only_when_the_project_does() {
        let mut copy = ProjectCopy::default();
        let mut p = project();
        let (_, _, a) = copy.of(&p);
        let (_, _, b) = copy.of(&p);
        assert_eq!(a, b);
        p.tracks[0].clips[0].opacity = 0.5;
        let (kept, _, c) = copy.of(&p);
        assert_ne!(a, c);
        assert_eq!(kept.tracks[0].clips[0].opacity, 0.5);
    }

    #[test]
    fn frames_are_drawn_on_the_thread_and_kept() {
        let (tx, rx) = crossbeam_channel::unbounded();
        let mut program = Program::with_card(Arc::new(move || { let _ = tx.send(()); }), false);
        let p = project();
        let canvas = Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() };
        let l = layers(&p, 1.5);
        let key = Key::new(s(1.5), 1, canvas, &l);
        let scene = || Scene { project: Arc::new(p.clone()), timeline: Arc::new(Timeline::new(&p)), folder: "media".into(),
            layers: l.clone(), canvas, time: s(1.5), read_back: true };
        assert!(matches!(program.show(key, scene), Shown::Drawing));
        rx.recv_timeout(Duration::from_secs(10)).unwrap();
        let Shown::Ready(f) = program.show(key, || panic!("kept: no scene needed")) else { panic!("not kept") };
        assert!(f.card.is_none());
        assert_eq!(px(f.frame.as_ref().unwrap(), 8, 4), [0, 255, 0, 255]);
        // While a later frame is drawn, the newest earlier one of the same project and size stands in.
        let later = Key { time: s(1.6), ..key };
        assert!(program.latest_before(&later).is_some_and(|d| Arc::ptr_eq(&d, &f)));
        assert!(program.latest_before(&Key { time: s(1.4), ..key }).is_none());
        assert!(program.latest_before(&Key { project: 2, ..later }).is_none());
        // Another picture for a layer is another frame.
        let mut other = l.clone();
        other[0].picture = Some(solid([1, 2, 3, 255]));
        assert_ne!(Key::new(s(1.5), 1, canvas, &other), key);
    }

    #[test]
    fn a_picture_at_the_address_of_another_is_another_frame() {
        // Memory freed is given to new pictures: a picture of another moment at the same address as the one a frame
        // was drawn from must not find that frame (it would show a different moment for a refresh).
        let p = project();
        let canvas = Canvas { width: 16, height: 8, frame: p.settings.frame_rate.frame() };
        let mut l = layers(&p, 1.5);
        let mut picture = solid([10, 20, 30, 255]);
        Arc::get_mut(&mut picture).unwrap().time = s(1.0);
        l[0].picture = Some(picture.clone());
        let before = Key::new(s(1.5), 1, canvas, &l);
        l[0].picture = None;
        let address = Arc::as_ptr(&picture);
        Arc::get_mut(&mut picture).expect("only this one holds it").time = s(1.5);
        assert_eq!(Arc::as_ptr(&picture), address);
        l[0].picture = Some(picture);
        assert_ne!(Key::new(s(1.5), 1, canvas, &l), before);
    }
}
