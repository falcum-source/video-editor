//! Remove background's masks: which parts of each frame are the subject (a person, or any main subject), worked
//! out once in the background and kept, so drawing the effect costs only a lookup. The iPad asks Vision for each
//! frame as it draws (BackgroundRemoval.swift) and keeps about five seconds of masks in memory; Windows has no
//! segmentation built in, so a model is run over the clip's part of the file ahead of time instead (`Segmenter`),
//! and its masks are kept on disk next to the proxies.
//!
//! A mask is 8 bits a pixel (255: the subject), upright, at most `LONG_SIDE` long, one per decoded frame. A file
//! of them is made for one media item, one subject choice and the part of the file the clip plays; the renderer
//! takes the frame shown at a time (`SubjectMasks::at`) and stretches it over the picture
//! (`render::effects` "RemoveBackground").
//!
//! The mask is worked out from the file's frame, not from the picture as the clip's earlier effects left it (the
//! iPad's): for the usual order (Remove background first) the two are the same.

use super::frames::{fitted_size, for_each_frame, open_video, FrameRequest, FrameSource, Picture};
use super::job::{AnalysisError, AnalysisResult, Cancel, Job};
use editor_core::{Id, Time, TimeRange};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

/// The longer side of a mask: the iPad's export asks Vision for 1024, its preview 512; a feathered edge hides the
/// difference, and 512 keeps a minute of 30 fps masks to a few tens of megabytes on disk.
pub const LONG_SIDE: u32 = 512;

/// Works out a frame's subject.
pub trait Segmenter: Send {
    /// The mask for an upright RGBA picture (`width` × `height`, 8 bits each): `width * height` bytes, 255 where
    /// the subject is.
    fn segment(&mut self, picture: &Picture) -> AnalysisResult<Vec<u8>>;
}

/// The segmenter for people (`any_subject` false) or any main subject. None is bundled yet: until a model is
/// chosen this says so, and the effect leaves the picture as it is.
pub fn segmenter(any_subject: bool) -> AnalysisResult<Box<dyn Segmenter>> {
    let _ = any_subject;
    Err(AnalysisError::NotAvailable("Remove background needs a segmentation model, which isn't part of this version yet.".into()))
}

/// A clip's masks, in time order.
#[derive(Clone, Debug, PartialEq)]
pub struct SubjectMasks {
    pub media_id: Id,
    pub any_subject: bool,
    pub width: u32,
    pub height: u32,
    /// The file's usual frame length: a mask is used from its time until the next one, at most this long after.
    pub frame_len: Time,
    pub frames: Vec<(Time, Vec<u8>)>,
}

impl SubjectMasks {
    /// The mask shown at a media time: the last one starting at or before it, if it is still showing then.
    pub fn at(&self, time: Time) -> Option<&[u8]> {
        let after = self.frames.partition_point(|(t, _)| *t <= time + Time::seconds(0.001));
        let (start, mask) = self.frames.get(after.checked_sub(1)?)?;
        let next = self.frames.get(after).map_or(*start + self.frame_len.max(Time::seconds(1.0 / 120.0)), |(t, _)| *t);
        (time < next.max(*start + self.frame_len)).then_some(mask.as_slice())
    }

    /// Whether the masks cover a stretch of the file (within a frame at each end).
    pub fn covers(&self, range: TimeRange) -> bool {
        let (Some(first), Some(last)) = (self.frames.first(), self.frames.last()) else { return false };
        first.0 <= range.start + self.frame_len && last.0 + self.frame_len + self.frame_len >= range.end()
    }

    /// The mask's value (0…1) at a point of a picture `w` × `h` (pixel centres at +0.5), stretched to it.
    pub fn sample(mask: &[u8], mw: u32, mh: u32, x: f32, y: f32, w: f32, h: f32) -> f32 {
        let (mw, mh) = (mw as usize, mh as usize);
        if mw == 0 || mh == 0 || mask.len() < mw * mh { return 1.0; }
        let fx = ((x / w) * mw as f32 - 0.5).clamp(0.0, (mw - 1) as f32);
        let fy = ((y / h) * mh as f32 - 0.5).clamp(0.0, (mh - 1) as f32);
        let (x0, y0) = (fx as usize, fy as usize);
        let (x1, y1) = ((x0 + 1).min(mw - 1), (y0 + 1).min(mh - 1));
        let (ax, ay) = (fx - x0 as f32, fy - y0 as f32);
        let g = |x: usize, y: usize| mask[y * mw + x] as f32 / 255.0;
        let top = g(x0, y0) * (1.0 - ax) + g(x1, y0) * ax;
        let bottom = g(x0, y1) * (1.0 - ax) + g(x1, y1) * ax;
        top * (1.0 - ay) + bottom * ay
    }

    const MAGIC: &'static [u8; 8] = b"DSMASKS1";

    /// The file's bytes: a header, then each frame's time and its mask, deflated.
    pub fn encoded(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(Self::MAGIC);
        out.extend_from_slice(self.media_id.to_string().as_bytes());
        out.push(self.any_subject as u8);
        out.extend_from_slice(&self.width.to_le_bytes());
        out.extend_from_slice(&self.height.to_le_bytes());
        out.extend_from_slice(&self.frame_len.0.to_le_bytes());
        out.extend_from_slice(&(self.frames.len() as u32).to_le_bytes());
        for (t, mask) in &self.frames {
            let mut z = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::fast());
            let _ = z.write_all(mask);
            let packed = z.finish().unwrap_or_default();
            out.extend_from_slice(&t.0.to_le_bytes());
            out.extend_from_slice(&(packed.len() as u32).to_le_bytes());
            out.extend_from_slice(&packed);
        }
        out
    }

    /// Reads `encoded`; None for anything else or a file cut short.
    pub fn decode(bytes: &[u8]) -> Option<SubjectMasks> {
        let mut at = 0usize;
        let mut take = |n: usize| -> Option<&[u8]> { let s = bytes.get(at..at + n)?; at += n; Some(s) };
        if take(8)? != Self::MAGIC { return None; }
        let media_id = Id::parse(std::str::from_utf8(take(36)?).ok()?)?;
        let any_subject = take(1)?[0] != 0;
        let width = u32::from_le_bytes(take(4)?.try_into().ok()?);
        let height = u32::from_le_bytes(take(4)?.try_into().ok()?);
        let frame_len = Time(i64::from_le_bytes(take(8)?.try_into().ok()?));
        let count = u32::from_le_bytes(take(4)?.try_into().ok()?) as usize;
        let size = width as usize * height as usize;
        if size == 0 || size > 4096 * 4096 { return None; }
        let mut frames = Vec::with_capacity(count.min(100_000));
        for _ in 0..count {
            let t = Time(i64::from_le_bytes(take(8)?.try_into().ok()?));
            let len = u32::from_le_bytes(take(4)?.try_into().ok()?) as usize;
            let mut mask = Vec::with_capacity(size);
            flate2::read::DeflateDecoder::new(take(len)?).take(size as u64 + 1).read_to_end(&mut mask).ok()?;
            if mask.len() != size { return None; }
            frames.push((t, mask));
        }
        Some(SubjectMasks { media_id, any_subject, width, height, frame_len, frames })
    }
}

/// Runs a segmenter over a stretch of a file's frames, which come upright and at most `LONG_SIDE` long. Progress
/// 0…1.
pub fn make_masks(source: &mut dyn FrameSource, segmenter: &mut dyn Segmenter, media_id: Id, any_subject: bool,
                  range: TimeRange, cancel: &Cancel, progress: &mut dyn FnMut(f64)) -> AnalysisResult<SubjectMasks> {
    let info = source.info();
    let mut masks = SubjectMasks { media_id, any_subject, width: 0, height: 0, frame_len: info.frame_len, frames: vec![] };
    for_each_frame(source, range, cancel, |frame| {
        // Every mask the same size, the first frame's (a decoder never changes size inside a file, but be sure).
        let (w, h) = if masks.frames.is_empty() { fitted_size(frame.width, frame.height, LONG_SIDE) } else { (masks.width, masks.height) };
        let frame = if (frame.width, frame.height) == (w, h) { frame } else {
            Picture { rgba: super::frames::scale_rgba(&frame.rgba, frame.width, frame.height, w, h), width: w, height: h, ..frame }
        };
        let mask = segmenter.segment(&frame)?;
        if mask.len() != (w * h) as usize { return Err(AnalysisError::Failed("The segmentation model gave a mask of the wrong size.".into())); }
        masks.width = w;
        masks.height = h;
        progress(super::frames::fraction(frame.time, range));
        masks.frames.push((frame.time, mask));
        Ok(true)
    })?;
    if masks.frames.is_empty() { return Err(AnalysisError::NoVideo); }
    Ok(masks)
}

// MARK: The cache

/// The folder the masks are kept in, next to the proxies.
pub fn default_cache_folder() -> PathBuf {
    dirs::cache_dir().unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Masks")
}

/// A media item's masks file: one per item and subject choice (the latest made replaces the one before).
pub fn file_name(media_id: Id, any_subject: bool) -> String {
    format!("{}-{}.masks", media_id, if any_subject { "subject" } else { "people" })
}

/// Masks by media item and subject choice.
type Loaded = HashMap<(Id, bool), Option<Arc<SubjectMasks>>>;

/// Masks loaded from the cache, shared by the preview and the export. Safe from any thread.
pub struct MaskLibrary {
    folder: PathBuf,
    /// None: looked for and not found (looked for again after `insert` or `forget`).
    loaded: Mutex<Loaded>,
}

impl MaskLibrary {
    pub fn new(folder: PathBuf) -> MaskLibrary { MaskLibrary { folder, loaded: Mutex::new(HashMap::new()) } }

    /// The app's library, on the shared cache folder.
    pub fn shared() -> &'static MaskLibrary {
        static SHARED: OnceLock<MaskLibrary> = OnceLock::new();
        SHARED.get_or_init(|| MaskLibrary::new(default_cache_folder()))
    }

    pub fn folder(&self) -> &Path { &self.folder }

    /// A media item's masks, read from the cache the first time.
    pub fn get(&self, media_id: Id, any_subject: bool) -> Option<Arc<SubjectMasks>> {
        let mut loaded = self.loaded.lock().unwrap();
        loaded.entry((media_id, any_subject)).or_insert_with(|| {
            let bytes = std::fs::read(self.folder.join(file_name(media_id, any_subject))).ok()?;
            SubjectMasks::decode(&bytes).filter(|m| m.media_id == media_id && m.any_subject == any_subject).map(Arc::new)
        }).clone()
    }

    /// Keeps new masks, on disk (written beside and renamed, so a crash never leaves half a file) and loaded.
    pub fn insert(&self, masks: SubjectMasks) -> std::io::Result<Arc<SubjectMasks>> {
        std::fs::create_dir_all(&self.folder)?;
        let name = file_name(masks.media_id, masks.any_subject);
        let partial = self.folder.join(format!("{name}.partial"));
        std::fs::write(&partial, masks.encoded())?;
        std::fs::rename(&partial, self.folder.join(&name))?;
        let masks = Arc::new(masks);
        self.loaded.lock().unwrap().insert((masks.media_id, masks.any_subject), Some(masks.clone()));
        Ok(masks)
    }

    /// Drops a media item's masks, loaded and on disk.
    pub fn forget(&self, media_id: Id) {
        let mut loaded = self.loaded.lock().unwrap();
        for any in [false, true] {
            loaded.remove(&(media_id, any));
            let _ = std::fs::remove_file(self.folder.join(file_name(media_id, any)));
        }
    }
}

/// Makes the masks for the part of a file a clip plays, in the background, and keeps them in `library`.
pub fn mask_job(path: PathBuf, media_id: Id, any_subject: bool, range: TimeRange, library: &'static MaskLibrary) -> Job<Arc<SubjectMasks>> {
    Job::spawn("remove background", move |cancel, progress| {
        let mut segmenter = segmenter(any_subject)?;
        let mut source = open_video(&path, FrameRequest::analysis(LONG_SIDE))?;
        let masks = make_masks(source.as_mut(), segmenter.as_mut(), media_id, any_subject, range, cancel, &mut |f| progress(0.98 * f))?;
        library.insert(masks).map_err(|e| AnalysisError::Failed(format!("The masks couldn't be saved: {e}")))
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::analysis::frames::VecSource;

    /// A stand-in model: bright pixels are the subject.
    pub struct Bright;
    impl Segmenter for Bright {
        fn segment(&mut self, p: &Picture) -> AnalysisResult<Vec<u8>> {
            Ok(p.rgba.chunks_exact(4).map(|c| if c[0] > 128 { 255 } else { 0 }).collect())
        }
    }

    fn frames(n: usize, fps: f64) -> Vec<Picture> {
        (0..n).map(|i| {
            let (w, h) = (8u32, 4u32);
            // The left half bright on even frames, the right half on odd ones.
            let rgba = (0..w * h).flat_map(|k| {
                let left = k % w < w / 2;
                let v = if left == (i % 2 == 0) { 255 } else { 0 };
                [v, v, v, 255]
            }).collect();
            Picture { width: w, height: h, rgba, time: Time::seconds(i as f64 / fps), duration: Time::seconds(1.0 / fps) }
        }).collect()
    }

    #[test]
    fn masks_are_made_kept_and_found_by_time() {
        let mut source = VecSource::new(frames(6, 30.0));
        let id = Id::new();
        let range = TimeRange::new(Time::ZERO, Time::seconds(0.2));
        let masks = make_masks(&mut source, &mut Bright, id, false, range, &Cancel::new(), &mut |_| {}).unwrap();
        assert_eq!(masks.frames.len(), 6);
        assert_eq!((masks.width, masks.height), (8, 4));
        assert!(masks.covers(range));
        // Frame 1 (odd: the right half) is shown from 1/30 s until 2/30 s.
        let m = masks.at(Time::seconds(1.5 / 30.0)).unwrap();
        assert_eq!((m[0], m[7]), (0, 255));
        let m = masks.at(Time::seconds(0.5 / 30.0)).unwrap();
        assert_eq!((m[0], m[7]), (255, 0));
        // Before the first and well after the last: nothing.
        assert!(masks.at(Time::seconds(-0.1)).is_none());
        assert!(masks.at(Time::seconds(1.0)).is_none());
        // Stretched over a picture twice the size: the middle is half way.
        assert_eq!(SubjectMasks::sample(m, 8, 4, 8.0, 4.0, 16.0, 8.0), 0.5);
        assert_eq!(SubjectMasks::sample(m, 8, 4, 0.5, 0.5, 16.0, 8.0), 1.0);

        // Written and read back the same; anything else refused.
        let bytes = masks.encoded();
        assert_eq!(SubjectMasks::decode(&bytes).as_ref(), Some(&masks));
        assert!(SubjectMasks::decode(&bytes[..bytes.len() - 3]).is_none());
        assert!(SubjectMasks::decode(b"nothing").is_none());

        let folder = std::env::temp_dir().join(format!("destinova-masks-{}", Id::new()));
        let library = MaskLibrary::new(folder.clone());
        assert!(library.get(id, false).is_none());
        library.insert(masks.clone()).unwrap();
        assert_eq!(MaskLibrary::new(folder.clone()).get(id, false).as_deref(), Some(&masks));
        assert!(library.get(id, true).is_none());
        library.forget(id);
        assert!(MaskLibrary::new(folder.clone()).get(id, false).is_none());
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn no_model_is_said_plainly() {
        assert!(matches!(segmenter(false).err(), Some(AnalysisError::NotAvailable(_))));
    }
}
