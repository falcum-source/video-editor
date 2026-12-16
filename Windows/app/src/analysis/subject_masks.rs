//! Remove background on Windows, through the cutout engine (Windows/cutout): the subject's matte is made once (SAM
//! 2.1 chooses and follows the subject, BEN2 draws its edge), saved with the project as a matte asset
//! (`Analysis/Mattes/<id>/`, docs/matte-asset.md), and from then on only read by the preview and export. The iPad
//! asks Apple's Vision for each frame as it draws instead.
//!
//! A clip's Remove background effect names its cutout with `matteID` (kept by the core with the effect's other
//! fields). Without one, or while its cutout is missing or out of date, the picture is left as it is, as the iPad
//! does when Vision finds nothing.
//!
//! The models aren't part of the app (about 480 MB): they are looked for in `Models` next to the app or in
//! `%LOCALAPPDATA%\Destinova Studio\Models` (a `sam2` folder with the SAM 2.1 graphs, `BEN2_Base.onnx`, and ONNX
//! Runtime's `onnxruntime.dll`), or where `CUTOUT_MODELS`, `CUTOUT_BEN2` and `CUTOUT_ORT` say; models/README.md
//! says how they are made.

use cutout::asset::{CorrectionStroke, Generator, MatteAsset, PixelMapping, SourceIdentity, SubjectSeed};
use cutout::backend::{BackendError, Prompt, SegmentationBackend};
use cutout::image::RgbaImage;
use cutout::job::{FrameSource as CutoutFrames, JobKey, JobRequest, JobResult, Propagation, Stop};
use cutout::matte::{Matte, Precision};
use cutout::store::{MatteStore, Quality};
use cutout::timing::Direction;
use editor_core::{Clip, Id, Time, TimeRange};
use serde_json::Value;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

/// The effect field that names a clip's cutout.
pub const MATTE_KEY: &str = "matteID";

/// The longer side of the pictures sent to the models (BEN2 works at 1024; SAM resizes itself).
pub const WORKING_SIDE: u32 = 1024;

/// The cutout a Remove background effect uses, if it names one.
pub fn matte_of(effect: &Value) -> Option<Id> { effect.get(MATTE_KEY)?.as_str().and_then(Id::parse) }

/// The clip's first switched-on Remove background, as saved.
pub fn remove_background_effect(clip: &Clip) -> Option<&Value> {
    clip.effects.iter().find(|e| e.get("kind").and_then(Value::as_str) == Some("removeBackground")
        && e.get("enabled").and_then(Value::as_bool).unwrap_or(true))
}

// MARK: Reading saved cutouts

/// The saved cutouts of the project being edited, shared by the preview and the export. Safe from any thread.
pub struct Mattes {
    store: Mutex<MatteStore>,
    media_folder: PathBuf,
}

/// Mattes kept in memory at most (frames are reloaded from disk past this).
const MEMORY_BUDGET: usize = 256 << 20;

static CURRENT: OnceLock<Mutex<Option<Arc<Mattes>>>> = OnceLock::new();

impl Mattes {
    /// Sets the project the renderer reads cutouts from (when a project is opened).
    pub fn open_project(project_folder: &Path, media_folder: &Path) {
        let m = Arc::new(Mattes { store: Mutex::new(MatteStore::new(project_folder, MEMORY_BUDGET)), media_folder: media_folder.to_path_buf() });
        *CURRENT.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner()) = Some(m);
    }

    /// The open project's cutouts, if a project is open.
    pub fn current() -> Option<Arc<Mattes>> { CURRENT.get()?.lock().unwrap_or_else(|e| e.into_inner()).clone() }

    /// The matte shown at media time `t` of a cutout made from the file `file_name`; None where it has none, or
    /// when the cutout can't be used (its problem is in `problem`).
    pub fn matte(&self, id: Id, file_name: &str, t: Time, reversed: bool, quality: Quality) -> Option<Arc<Matte>> {
        let mut store = self.store.lock().unwrap_or_else(|e| e.into_inner());
        store.status(id, Some(&self.media_folder.join(file_name))).ok()?;
        store.matte(id, t, if reversed { Direction::Reversed } else { Direction::Forward }, quality)
    }

    /// Why a cutout can't be shown, in words for the screen; None when it can.
    pub fn problem(&self, id: Id, file_name: &str) -> Option<String> {
        let mut store = self.store.lock().unwrap_or_else(|e| e.into_inner());
        store.status(id, Some(&self.media_folder.join(file_name))).err().map(|p| p.message())
    }

    /// After a cutout is saved again.
    pub fn forget(&self, id: Id) { self.store.lock().unwrap_or_else(|e| e.into_inner()).forget(id) }
}

/// A clip's cutout as the renderer uses it: which one, and how to find its frames.
#[derive(Clone)]
pub struct ClipMatte {
    pub id: Id,
    pub file_name: String,
    pub reversed: bool,
    pub mattes: Arc<Mattes>,
}

impl ClipMatte {
    /// For a clip with a switched-on Remove background that names a cutout, in the open project.
    pub fn for_clip(project: &editor_core::Project, clip: &Clip) -> Option<ClipMatte> {
        let id = matte_of(remove_background_effect(clip)?)?;
        let item = project.media_item(clip.media_id)?;
        Some(ClipMatte { id, file_name: item.file_name.clone(), reversed: clip.reversed, mattes: Mattes::current()? })
    }

    /// The matte at a media time (full size: the renderer scales it to the picture).
    pub fn at(&self, t: Time) -> Option<Arc<Matte>> { self.mattes.matte(self.id, &self.file_name, t, self.reversed, Quality::Full) }
}

impl crate::render::effects::SubjectMatte for ClipMatte {
    fn at(&self, t: Time) -> Option<Arc<Matte>> { ClipMatte::at(self, t) }
}

impl PartialEq for ClipMatte {
    fn eq(&self, other: &Self) -> bool { self.id == other.id && self.reversed == other.reversed && Arc::ptr_eq(&self.mattes, &other.mattes) }
}

impl std::fmt::Debug for ClipMatte {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "ClipMatte({})", self.id) }
}

// MARK: Making a cutout

/// Where the models and ONNX Runtime are, when they are all there.
#[derive(Clone, Debug, PartialEq)]
pub struct ModelFiles {
    pub runtime: PathBuf,
    pub sam2: PathBuf,
    pub ben2: PathBuf,
}

/// The folders models are looked for in, first to last.
pub fn model_folders() -> Vec<PathBuf> {
    let mut out = vec![];
    if let Some(dir) = std::env::current_exe().ok().and_then(|e| e.parent().map(Path::to_path_buf)) { out.push(dir.join("Models")); }
    if let Some(dir) = dirs::data_local_dir() { out.push(dir.join("Destinova Studio").join("Models")); }
    out
}

fn runtime_name() -> &'static str { if cfg!(windows) { "onnxruntime.dll" } else { "libonnxruntime.so" } }

/// The model files, from the environment (`CUTOUT_ORT`, `CUTOUT_MODELS`, `CUTOUT_BEN2`) or the model folders.
pub fn find_models() -> Option<ModelFiles> {
    let env = |k: &str| std::env::var_os(k).map(PathBuf::from);
    if let (Some(runtime), Some(sam2), Some(ben2)) = (env("CUTOUT_ORT"), env("CUTOUT_MODELS"), env("CUTOUT_BEN2")) {
        return Some(ModelFiles { runtime, sam2, ben2 });
    }
    model_folders().into_iter().find_map(|dir| {
        let files = ModelFiles { runtime: dir.join(runtime_name()), sam2: dir.join("sam2"), ben2: dir.join("BEN2_Base.onnx") };
        (files.runtime.is_file() && files.sam2.join("sam2_encoder.onnx").is_file() && files.ben2.is_file()).then_some(files)
    })
}

/// What the user is told when the models aren't installed.
pub fn missing_models_message() -> String {
    let folder = model_folders().last().map(|p| p.display().to_string()).unwrap_or_else(|| "Models".into());
    format!("Remove background needs its models (SAM 2.1 and BEN2, about 480 MB) and ONNX Runtime in {folder}. \
             Put the sam2 folder, BEN2_Base.onnx and {} there{}, then try again.", runtime_name(),
            if super::model_download::OFFERED { " (Clip > Get the cutout models… downloads them)" } else { "" })
}

/// The stacked SAM 2.1 + BEN2 backend, loaded once.
pub fn backend() -> Result<Arc<dyn SegmentationBackend>, BackendError> {
    #[cfg(windows)]
    {
        static LOADED: OnceLock<Mutex<Option<Arc<dyn SegmentationBackend>>>> = OnceLock::new();
        let slot = LOADED.get_or_init(Default::default);
        let mut slot = slot.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(b) = slot.as_ref() { return Ok(b.clone()); }
        let files = find_models().ok_or_else(|| BackendError::Unavailable(missing_models_message()))?;
        let runtime = cutout::runtime::Runtime::load(&files.runtime)?;
        let sam = cutout::sam2::Sam2::load(&runtime, &files.sam2)?;
        // The same graphs answer the interactive selection (hover, click, box, lasso) as track the subject.
        *SELECTOR.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner()) = Some(sam.clone());
        let b: Arc<dyn SegmentationBackend> = Arc::new(cutout::stacked::Stacked {
            sam,
            edges: cutout::ben2::Ben2::load(&runtime, &files.ben2)?,
        });
        *slot = Some(b.clone());
        Ok(b)
    }
    #[cfg(not(windows))]
    {
        Err(BackendError::Unavailable("Remove background's models run on Windows.".into()))
    }
}

#[cfg(windows)]
static SELECTOR: OnceLock<Mutex<Option<cutout::sam2::Sam2>>> = OnceLock::new();

/// SAM 2.1 alone, for choosing the subject on one frame (encode the frame once, then quick predictions from
/// points, a box or a lasso): loaded with [`backend`].
#[cfg(windows)]
pub fn selector() -> Result<cutout::sam2::Sam2, BackendError> {
    backend()?;
    SELECTOR.get().and_then(|s| s.lock().unwrap_or_else(|e| e.into_inner()).clone())
        .ok_or_else(|| BackendError::Unavailable(missing_models_message()))
}

/// The clip's frames for the cutout job: decoded one after the other (the job goes forwards from the first), upright,
/// at most `WORKING_SIDE` long, at the times of the file's frames inside the part the clip plays.
pub struct ClipFrames {
    path: PathBuf,
    source: Option<Box<dyn super::frames::FrameSource>>,
    times: Vec<(Time, Time)>,
    /// The picture last decoded, and the index it was handed out for.
    last: Option<(usize, super::frames::Picture)>,
}

impl ClipFrames {
    pub fn open(path: &Path, range: TimeRange) -> Result<ClipFrames, String> {
        let source = super::frames::open_video(path, super::frames::FrameRequest::analysis(WORKING_SIDE)).map_err(|e| e.to_string())?;
        let frame = source.info().frame_len.max(Time::seconds(1.0 / 240.0));
        let mut times = vec![];
        let mut t = range.start;
        while t < range.end() && times.len() < 100_000 { times.push((t, frame)); t += frame; }
        Ok(ClipFrames { path: path.to_path_buf(), source: Some(source), times, last: None })
    }

    #[cfg(test)]
    pub fn from_source(source: Box<dyn super::frames::FrameSource>, range: TimeRange) -> ClipFrames {
        let frame = source.info().frame_len.max(Time::seconds(1.0 / 240.0));
        let mut times = vec![];
        let mut t = range.start;
        while t < range.end() { times.push((t, frame)); t += frame; }
        ClipFrames { path: PathBuf::new(), source: Some(source), times, last: None }
    }
}

impl CutoutFrames for ClipFrames {
    fn frames(&self) -> Vec<(Time, Time)> { self.times.clone() }

    fn frame(&mut self, index: usize) -> Result<RgbaImage, String> {
        let &(t, _) = self.times.get(index).ok_or("no such frame")?;
        // Going back (or a fresh start): seek again.
        if self.last.as_ref().is_none_or(|(i, _)| *i > index) {
            if self.source.is_none() {
                self.source = Some(super::frames::open_video(&self.path, super::frames::FrameRequest::analysis(WORKING_SIDE)).map_err(|e| e.to_string())?);
            }
            self.source.as_mut().expect("opened").seek(t).map_err(|e| e.to_string())?;
            self.last = None;
        }
        // The picture shown at `t`: the last one starting at or before it.
        let source = self.source.as_mut().expect("opened");
        let mut shown = self.last.take().map(|(_, p)| p);
        loop {
            if shown.as_ref().is_some_and(|p| p.time + p.duration > t) { break; }
            match source.next_frame().map_err(|e| e.to_string())? {
                Some(p) if p.time <= t + Time(1000) => shown = Some(p),
                Some(p) => { if shown.is_none() { shown = Some(p); } break; }
                None => break,
            }
        }
        let p = shown.ok_or("the file ended early")?;
        let image = RgbaImage { width: p.width, height: p.height, data: p.rgba.clone() };
        self.last = Some((index, p));
        Ok(image)
    }
}

/// The job's request for a clip: the subject chosen by `include` points (and not `exclude` ones, fractions of the
/// picture) on frame `start`, followed from there to both ends of the clip.
pub fn request(media_id: Id, source: &SourceIdentity, frame_count: usize, start: usize, include: &[(f32, f32)], exclude: &[(f32, f32)]) -> JobRequest {
    JobRequest {
        key: JobKey { media_id, source_revision: source.revision.clone(), correction_revision: 1 },
        start: start.min(frame_count.saturating_sub(1)),
        prompt: Prompt { include: include.to_vec(), exclude: exclude.to_vec(), corrected: None, bbox: None },
        corrections: vec![],
        propagation: if start == 0 { Propagation::Forward } else { Propagation::Both },
        first: 0,
        last: frame_count.saturating_sub(1),
        precision: Precision::Bits8,
        unsure_confidence: 0.5,
        stop_confidence: 0.05,
        stop_at_scene_cut: false,
        memory_cap: 1 << 30,
    }
}

/// A correction's request: the subject chosen again on frame `at` and followed from there both ways: back to
/// halfway to the cutout's previous pick or correction (`others`, frame indexes and prompts; the frames nearer it
/// stay as they were), and on to the clip's end, found afresh at every later one on the way.
pub fn correction_request(media_id: Id, source: &SourceIdentity, frame_count: usize, at: usize, prompt: Prompt,
                          others: Vec<(usize, Prompt)>, revision: u32) -> JobRequest {
    let mut r = request(media_id, source, frame_count, at, &prompt.include, &prompt.exclude);
    r.key.correction_revision = revision;
    r.prompt = prompt.clone();
    let at = r.start;
    let earlier = others.iter().map(|(i, _)| *i).filter(|&i| i < at).max();
    r.first = earlier.map_or(0, |p| (p + at) / 2 + 1);
    r.propagation = if r.first < at { Propagation::Both } else { Propagation::Forward };
    r.corrections = std::iter::once((at, prompt)).chain(others.into_iter().filter(|(i, _)| *i > at)).collect();
    r
}

/// The clicks and brush strokes saved with a cutout as prompts, one per frame time, in time order. A frame with
/// strokes is given its saved matte (`saved`, which has them painted in) to keep to.
pub fn prompts(seeds: &[SubjectSeed], strokes: &[CorrectionStroke], saved: impl Fn(Time) -> Option<Matte>) -> Vec<(Time, Prompt)> {
    let mut times: Vec<Time> = seeds.iter().map(|s| s.time).chain(strokes.iter().map(|s| s.time)).collect();
    times.sort();
    times.dedup();
    times.into_iter().map(|t| {
        let mut prompt = Prompt::default();
        for s in seeds.iter().filter(|s| s.time == t) {
            let point = (s.x as f32, s.y as f32);
            if s.exclude { prompt.exclude.push(point) } else { prompt.include.push(point) }
        }
        if strokes.iter().any(|s| s.time == t) { prompt.corrected = saved(t); }
        (t, prompt)
    }).collect()
}

/// A saved cutout's matte on the frame at `time` exactly (as kept, strokes painted in).
pub fn saved_matte(file: &cutout::dmat::DmatFile, time: Time) -> Option<Matte> {
    let i = file.entries.iter().position(|e| e.time == time)?;
    file.frame(i).ok()
}

/// The matte a brush correction starts from on the frame at `time`: the cutout's, or nothing chosen (where the
/// subject was lost), with the strokes painted on.
pub fn brushed(asset: &MatteAsset, file: &cutout::dmat::DmatFile, time: Time, strokes: &[CorrectionStroke]) -> Matte {
    let base = file.entries.iter().position(|e| time >= e.time && time < e.time + e.duration).and_then(|i| file.frame(i).ok())
        .unwrap_or_else(|| Matte::empty(asset.width, asset.height, asset.precision().unwrap_or(Precision::Bits8)));
    cutout::brush::apply(&base, strokes)
}

/// The clicks of a prompt as saved seeds, on the frame at `time`.
pub fn seeds(time: Time, include: &[(f32, f32)], exclude: &[(f32, f32)]) -> Vec<SubjectSeed> {
    let seed = |&(x, y): &(f32, f32), exclude: bool| SubjectSeed { time, x: x as f64, y: y as f64, exclude };
    include.iter().map(|p| seed(p, false)).chain(exclude.iter().map(|p| seed(p, true))).collect()
}

/// Saves a correction's frames over an older cutout's as a new cutout (the old one stays, so undo goes back to
/// it): the frames the correction made replace the old ones from its frame on, the earlier ones are kept, and its
/// clicks and strokes replace any made on the same frame. Gives the new cutout's id.
pub fn save_corrected(project_folder: &Path, old: Id, at: Time, clicks: Vec<SubjectSeed>, brush: Vec<CorrectionStroke>,
                      result: &JobResult) -> Result<Id, String> {
    match &result.stop {
        Stop::Cancelled => return Err("Cancelled.".into()),
        Stop::Failed(why) => return Err(why.clone()),
        _ => {}
    }
    if result.frames.is_empty() { return Err("The subject wasn't found on that frame.".into()); }
    let (asset, file) = MatteAsset::load(project_folder, old).map_err(|e| format!("The cutout can't be read: {e}"))?;
    let kept = (0..file.entries.len()).map(|i| file.encoded(i)).collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("The cutout is damaged: {e}"))?;
    let frames = cutout::job::merge(kept, result.frames.clone());
    let revision = asset.correction_revision + 1;
    let (first, last) = (frames.first().expect("frames"), frames.last().expect("frames"));
    let mut seeds: Vec<SubjectSeed> = asset.seeds.iter().filter(|s| s.time != at).cloned().collect();
    seeds.extend(clicks);
    let mut strokes: Vec<CorrectionStroke> = asset.strokes.iter().filter(|s| s.time != at).cloned().collect();
    strokes.extend(brush);
    let corrected = MatteAsset {
        id: Id::new(), correction_revision: revision, frames: cutout::asset::frames_name(revision),
        covered_start: first.entry.time, covered_end: last.entry.time + last.entry.duration, seeds, strokes, ..asset
    };
    corrected.save(project_folder, &frames).map_err(|e| format!("The cutout couldn't be saved: {e}"))?;
    Ok(corrected.id)
}

/// The frame of a clip's frame list shown at a media time.
pub fn frame_index(frames: &[(Time, Time)], t: Time) -> usize {
    frames.partition_point(|f| f.0 <= t).saturating_sub(1)
}

/// Where a point of the frame (fractions of its width and height) falls in a clip's picture (fractions of the
/// picture as shown), with the clip placed by `transform`; None outside the picture.
pub fn picture_point(frame: (f64, f64), picture: (f64, f64), transform: &editor_core::ClipTransform, original: f64, at: (f32, f32)) -> Option<(f32, f32)> {
    let place = crate::export::plan::placement(picture, frame, transform, original).inverse()?;
    let (x, y) = place.apply(at.0 as f64 * frame.0, at.1 as f64 * frame.1);
    let (u, v) = (x / picture.0, y / picture.1);
    ((0.0..=1.0).contains(&u) && (0.0..=1.0).contains(&v)).then_some((u as f32, v as f32))
}

/// Saves a finished job as a new cutout in the project folder; gives its id. Nothing is saved for a job that found
/// nothing.
#[allow(clippy::too_many_arguments)]
pub fn save(project_folder: &Path, media_id: Id, source: SourceIdentity, size: (u32, u32), seeds: Vec<SubjectSeed>,
            backend_name: &str, backend_version: &str, result: &JobResult) -> Result<Id, String> {
    match &result.stop {
        Stop::Cancelled => return Err("Cancelled.".into()),
        Stop::Failed(why) => return Err(why.clone()),
        _ => {}
    }
    let (first, last) = match (result.frames.first(), result.frames.last()) {
        (Some(a), Some(b)) => (a.entry.time, b.entry.time + b.entry.duration),
        _ => return Err("No subject was found in the clip.".into()),
    };
    let id = Id::new();
    let asset = MatteAsset {
        format: 1, id, media_id, source,
        mapping: PixelMapping { source_width: size.0, source_height: size.1, orientation: 0, space: "displayedSource".into() },
        width: size.0, height: size.1, bits_per_sample: 8, correction_revision: 1, frames: cutout::asset::frames_name(1),
        covered_start: first, covered_end: last,
        seeds,
        strokes: vec![],
        generator: Generator { name: backend_name.into(), version: backend_version.into(), platform: "windows".into() },
        extra: Default::default(),
    };
    asset.save(project_folder, &result.frames).map_err(|e| format!("The cutout couldn't be saved: {e}"))?;
    Ok(id)
}

/// Points the clip's Remove background at a cutout.
pub fn set_matte(project: &mut editor_core::Project, clip_id: Id, matte: Id) -> Result<(), String> {
    let (t, c) = project.locate(clip_id).ok_or("The clip is no longer there.")?;
    if project.tracks[t].locked { return Err("The track is locked.".into()); }
    let clip = &mut project.tracks[t].clips[c];
    let effect = clip.effects.iter_mut().find(|e| e.get("kind").and_then(Value::as_str) == Some("removeBackground"))
        .ok_or("The clip has no Remove background.")?;
    effect[MATTE_KEY] = Value::String(matte.to_string());
    Ok(())
}

/// The size of the pictures a job got (the first frame's).
pub fn first_size(frames: &mut dyn CutoutFrames) -> Result<(u32, u32), String> {
    let image = frames.frame(0)?;
    Ok((image.width, image.height))
}

/// Ids of cutouts named by clips, for keeping (archives) or tidying.
pub fn used_mattes(project: &editor_core::Project) -> HashMap<Id, Id> {
    project.tracks.iter().flat_map(|t| &t.clips)
        .filter_map(|c| remove_background_effect(c).and_then(matte_of).map(|m| (m, c.media_id))).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analysis::frames::{Picture, VecSource};
    use cutout::backend::SuppliedMattes;
    use editor_core::{Project, Time};

    fn pictures(n: usize) -> Vec<Picture> {
        (0..n).map(|i| Picture { width: 8, height: 4, rgba: vec![i as u8; 8 * 4 * 4], time: Time::seconds(i as f64 / 30.0),
                                  duration: Time::seconds(1.0 / 30.0) }).collect()
    }

    #[test]
    fn a_click_on_the_frame_is_found_on_the_picture() {
        let fit = editor_core::ClipTransform::default();
        // A 4:3 picture fitted in a 16:9 frame: bars left and right.
        assert_eq!(picture_point((1920.0, 1080.0), (640.0, 480.0), &fit, 0.0, (0.5, 0.5)), Some((0.5, 0.5)));
        assert!(picture_point((1920.0, 1080.0), (640.0, 480.0), &fit, 0.0, (0.05, 0.5)).is_none());
        let p = picture_point((1920.0, 1080.0), (640.0, 480.0), &fit, 0.0, (0.25, 0.25)).unwrap();
        // The picture is 1440 wide from x = 240: a quarter of the frame (480) is a sixth into it.
        assert!((p.0 - 1.0 / 6.0).abs() < 1e-6 && (p.1 - 0.25).abs() < 1e-6, "{p:?}");
        // Moved right by a quarter of the frame.
        let moved = editor_core::ClipTransform { x: 0.25, ..fit };
        let q = picture_point((1920.0, 1080.0), (640.0, 480.0), &moved, 0.0, (0.75, 0.5)).unwrap();
        assert!((q.0 - 0.5).abs() < 1e-6);
    }

    #[test]
    fn frames_are_found_by_time_forwards_and_back() {
        let mut frames = ClipFrames::from_source(Box::new(VecSource::new(pictures(10))), TimeRange::new(Time::seconds(2.0 / 30.0), Time::seconds(5.0 / 30.0)));
        assert_eq!(frames.frames().len(), 5);
        assert_eq!(frames.frame(0).unwrap().data[0], 2);
        assert_eq!(frames.frame(3).unwrap().data[0], 5);
        assert_eq!(frames.frame(1).unwrap().data[0], 3);
    }

    #[test]
    fn a_job_is_saved_named_on_the_clip_and_read_back() {
        let folder = std::env::temp_dir().join(format!("destinova-cutout-{}", Id::new()));
        let media_folder = folder.join("Media");
        std::fs::create_dir_all(&media_folder).unwrap();
        std::fs::write(media_folder.join("a.mp4"), b"not really a video").unwrap();
        let source = SourceIdentity::of_file(&media_folder.join("a.mp4")).unwrap();
        // A known answer stands in for the models: the left half is the subject.
        let half = |t: Time| (t, Matte::from_coverage(8, 4, Precision::Bits8, &(0..32).map(|i| if i % 8 < 4 { 1.0 } else { 0.0 }).collect::<Vec<_>>()));
        let mut frames = ClipFrames::from_source(Box::new(VecSource::new(pictures(6))), TimeRange::new(Time::ZERO, Time::seconds(0.2)));
        let list = frames.frames();
        let backend = SuppliedMattes::new(8, 4, list.iter().map(|f| half(f.0)));
        let media = Id::new();
        let req = request(media, &source, list.len(), 2, &[(0.25, 0.5)], &[]);
        assert_eq!(req.propagation, Propagation::Both);
        assert_eq!(frame_index(&list, Time::seconds(2.5 / 30.0)), 2);
        let result = cutout::job::run(&backend, &mut frames, &list, &req, &Default::default(), &Default::default());
        assert_eq!(result.frames.len(), list.len(), "{:?}", result.stop);
        let seeds = vec![SubjectSeed { time: list[2].0, x: 0.25, y: 0.5, exclude: false }];
        let id = save(&folder, media, source, (8, 4), seeds, backend.name(), backend.version(), &result).unwrap();

        // The effect names it, and the renderer finds its frames.
        let mut p = Project::new("Cutout");
        let item = editor_core::MediaItem::new("a", editor_core::MediaKind::Video, "a.mp4", Time::seconds(1.0));
        p.media.push(item.clone());
        let track = p.tracks[0].id;
        let clip = p.insert(item.id, track, Time::ZERO, editor_core::PlaceMode::NearestFree, false).unwrap();
        p.add_effect("removeBackground", clip.id).unwrap();
        set_matte(&mut p, clip.id, id).unwrap();
        let clip = p.clip(clip.id).unwrap().clone();
        assert_eq!(remove_background_effect(&clip).and_then(matte_of), Some(id));
        Mattes::open_project(&folder, &media_folder);
        let m = ClipMatte::for_clip(&p, &clip).unwrap();
        let _ = crate::render::look::SubjectRef::for_clip(&p, &clip).unwrap();
        let matte = m.at(Time::seconds(0.05)).unwrap();
        assert!(matte.sample(0.1, 0.5) > 0.9 && matte.sample(0.9, 0.5) < 0.1);
        assert!(m.at(Time::seconds(0.9)).is_none());
        // The file replaced: out of date, not used.
        std::fs::write(media_folder.join("a.mp4"), b"another video entirely").unwrap();
        m.mattes.forget(id);
        assert!(m.at(Time::seconds(0.05)).is_none());
        assert!(m.mattes.problem(id, "a.mp4").is_some());
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_correction_is_saved_as_a_new_cutout_keeping_the_earlier_frames() {
        let folder = std::env::temp_dir().join(format!("destinova-cutout-fix-{}", Id::new()));
        std::fs::create_dir_all(folder.join("Media")).unwrap();
        std::fs::write(folder.join("Media").join("a.mp4"), b"a video").unwrap();
        let source = SourceIdentity::of_file(&folder.join("Media").join("a.mp4")).unwrap();
        let flat = |v: f32| Matte::from_coverage(8, 4, Precision::Bits8, &[v; 32]);
        let mut frames = ClipFrames::from_source(Box::new(VecSource::new(pictures(6))), TimeRange::new(Time::ZERO, Time::seconds(0.2)));
        let list = frames.frames();
        let media = Id::new();
        // First: the subject everywhere half covered.
        let backend = SuppliedMattes::new(8, 4, list.iter().map(|f| (f.0, flat(0.5))));
        let first = cutout::job::run(&backend, &mut frames, &list, &request(media, &source, list.len(), 0, &[(0.5, 0.5)], &[]),
                                     &Default::default(), &Default::default());
        let old = save(&folder, media, source.clone(), (8, 4), seeds(list[0].0, &[(0.5, 0.5)], &[]), "t", "1", &first).unwrap();
        // Corrected on frame 3: from there the subject is fully covered.
        let backend = SuppliedMattes::new(8, 4, list.iter().map(|f| (f.0, flat(1.0))));
        let fix = Prompt { include: vec![(0.4, 0.4)], exclude: vec![(0.9, 0.9)], corrected: None, bbox: None };
        // The first pick was on frame 0: going back, only frames past halfway (2 and on) are followed again.
        let req = correction_request(media, &source, list.len(), 3, fix.clone(), vec![(0, Prompt::default())], 2);
        assert_eq!((req.first, req.propagation), (2, Propagation::Both));
        let again = cutout::job::run(&backend, &mut frames, &list, &req, &Default::default(), &Default::default());
        let stroke = CorrectionStroke { time: list[3].0, mode: cutout::asset::StrokeMode::Add, radius: 0.1, points: vec![[0.5, 0.5]] };
        let new = save_corrected(&folder, old, list[3].0, seeds(list[3].0, &fix.include, &fix.exclude), vec![stroke], &again).unwrap();
        assert_ne!(new, old);
        let (asset, file) = MatteAsset::load(&folder, new).unwrap();
        let values: Vec<u16> = (0..file.entries.len()).map(|i| file.frame(i).unwrap().values[0]).collect();
        assert_eq!(values.len(), list.len());
        assert!(values[..2].iter().all(|&v| v < 40000) && values[2..].iter().all(|&v| v == 65535), "{values:?}");
        assert_eq!(asset.correction_revision, 2);
        // Both clicks of both frames kept, Alt-clicks marked, and read back as prompts; the stroke's frame keeps to
        // its saved matte.
        let p = prompts(&asset.seeds, &asset.strokes, |t| saved_matte(&file, t));
        assert_eq!(p.len(), 2);
        assert_eq!((p[1].0, p[1].1.include.clone(), p[1].1.exclude.clone()), (list[3].0, vec![(0.4, 0.4)], vec![(0.9, 0.9)]));
        assert!(p[0].1.corrected.is_none() && p[1].1.corrected.as_ref().is_some_and(|m| m.values[0] == 65535));
        // The old cutout is still there for undo.
        assert!(MatteAsset::load(&folder, old).is_ok());
        let _ = std::fs::remove_dir_all(folder);
    }
}
