//! Small preview pictures for the Effects tab: every effect on a built-in test picture, and every transition as a
//! few frames going from one test picture to another. They are drawn once, in the background, by the export's own
//! renderer (`export::driver::draw_frames`), so a preview is exactly what the effect or transition does, and kept
//! as PNG files in the cache folder for the next start. The test pictures are made in code (a sunset over the sea,
//! and green hills under a blue sky): no picture files, no words in them.

use crate::export::{self, Media, Picture, SoundSource, TitleLook, VideoSource};
use crate::editor::looks::{self, EffectKind};
use editor_core::{Id, MediaItem, MediaKind, Project, Time, Transition, TransitionKind};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// A preview's size in pixels (16:9).
pub const WIDTH: u32 = 192;
pub const HEIGHT: u32 = 108;
/// Frames shown of a transition while its tile is hovered.
pub const TRANSITION_FRAMES: usize = 10;
/// Raised when the previews should be drawn again (a changed test picture or way of drawing them).
const DRAWING: u32 = 4;
/// The previews are drawn this many times larger, then made small: effects are sized for a 1080-high frame, and
/// at a preview's own size a blur or a grain would hardly show.
const OVERSIZE: u32 = 4;
/// How far each of an effect's settings is turned up for its preview, from its usual value towards its largest:
/// enough to see, less for those that soon take the whole picture away.
fn showcase(raw: &str) -> f64 {
    match raw {
        // A key needs a green screen; the test picture has none, so its usual settings show it best.
        "chromaKey" | "kaleidoscope" => 0.0,
        "crop" | "pixelate" => 0.12,
        // Its threshold rises with the rest: a little, so the sunset still glows.
        "radiantGlow" => 0.15,
        _ => 0.4,
    }
}

/// Which preview: an effect (by its core name) or a transition.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Key { Effect(&'static str), Transition(TransitionKind) }

impl Key {
    fn file_name(&self) -> String {
        match self {
            Key::Effect(raw) => format!("effect-{raw}.png"),
            Key::Transition(k) => format!("transition-{}.png", k.title().to_lowercase().replace(' ', "-")),
        }
    }
}

/// The previews made so far, as textures, and the worker making the rest.
#[derive(Default)]
pub struct Previews {
    textures: HashMap<Key, Vec<egui::TextureHandle>>,
    made: Option<crossbeam_channel::Receiver<(Key, Vec<egui::ColorImage>)>>,
}

static PREVIEWS: Mutex<Option<Previews>> = Mutex::new(None);

/// The frames of a preview, once made (one for an effect, `TRANSITION_FRAMES` for a transition). Starts the worker
/// the first time it is asked, and takes in what it has made since.
pub fn frames(ctx: &egui::Context, key: &Key) -> Option<Vec<egui::TextureHandle>> {
    let mut guard = PREVIEWS.lock().ok()?;
    let p = guard.get_or_insert_with(Previews::default);
    if p.made.is_none() { p.made = Some(start(ctx.clone())); }
    if let Some(rx) = &p.made {
        // A few new textures each frame drawn, so the panel never stutters while they arrive.
        for _ in 0..6 {
            let Ok((k, images)) = rx.try_recv() else { break };
            let name = k.file_name();
            let textures = images.into_iter().enumerate()
                .map(|(i, img)| ctx.load_texture(format!("preview-{name}-{i}"), img, egui::TextureOptions::LINEAR)).collect();
            p.textures.insert(k, textures);
        }
    }
    p.textures.get(key).cloned()
}

/// The folder the previews are kept in; a new version of the drawing gets a folder of its own.
fn folder() -> PathBuf {
    dirs::cache_dir().unwrap_or_else(std::env::temp_dir).join("Destinova Studio").join("Effect previews")
        .join(format!("{}-{DRAWING}", env!("CARGO_PKG_VERSION")))
}

/// Every preview, read from the cache or drawn and kept, on a thread of its own; each is sent when ready.
fn start(ctx: egui::Context) -> crossbeam_channel::Receiver<(Key, Vec<egui::ColorImage>)> {
    let (tx, rx) = crossbeam_channel::unbounded();
    std::thread::Builder::new().name("effect previews".into()).spawn(move || {
        let dir = folder();
        let _ = std::fs::create_dir_all(&dir);
        let keys: Vec<Key> = looks::EFFECT_KINDS.iter().map(|k| Key::Effect(k.raw))
            .chain(TransitionKind::ALL.iter().map(|&k| Key::Transition(k))).collect();
        for key in keys {
            let file = dir.join(key.file_name());
            let frames = read_strip(&file).or_else(|| {
                let frames = match &key {
                    Key::Effect(raw) => looks::EFFECT_KINDS.iter().find(|k| k.raw == *raw).and_then(effect_frame).map(|f| vec![f]),
                    Key::Transition(kind) => transition_frames(*kind),
                }?;
                write_strip(&file, &frames);
                Some(frames)
            });
            let Some(frames) = frames else { continue };
            let images = frames.iter().map(|rgba| egui::ColorImage::from_rgba_unmultiplied([WIDTH as usize, HEIGHT as usize], rgba)).collect();
            if tx.send((key, images)).is_err() { return; }
            ctx.request_repaint();
        }
    }).ok();
    rx
}

// MARK: Drawing them

/// The two test pictures, as media items of a little project of their own.
fn picture_item(name: &str) -> MediaItem {
    MediaItem { id: Id::new(), name: name.into(), kind: MediaKind::Image, file_name: format!("{name}.png"), duration: Time::ZERO,
                width: (WIDTH * OVERSIZE) as i64, height: (HEIGHT * OVERSIZE) as i64, frame_rate: None, has_audio: false, extra: Default::default() }
}

fn little_project(items: &[MediaItem]) -> Project {
    let mut p = Project::new("Preview");
    p.settings.width = (WIDTH * OVERSIZE) as i64;
    p.settings.height = (HEIGHT * OVERSIZE) as i64;
    p.media.extend(items.iter().cloned());
    p.place_all(items, Time::ZERO);
    p
}

/// The effect with its usual settings on the warm test picture.
fn effect_frame(kind: &EffectKind) -> Option<Vec<u8>> {
    let mut p = little_project(&[picture_item("warm")]);
    let clip = p.tracks.iter().flat_map(|t| &t.clips).next()?.clone();
    let effect = looks::add_effect(&mut p, kind, clip.id).ok()?;
    // Turned up from its usual settings, so the change shows in a small picture.
    for param in kind.params.iter().filter(|q| kind.options(q.key).is_none() && q.max > q.default) {
        let v = param.default + (param.max - param.default) * showcase(kind.raw);
        let _ = looks::set_effect_parameter(&mut p, param.key, effect, clip.id, v, None);
    }
    let at = clip.start + Time(clip.duration.0 / 2);
    draw(&p, &[at]).into_iter().next()
}

/// The transition going from the warm picture to the cool one, `TRANSITION_FRAMES` frames from just before it
/// starts to just after it ends.
fn transition_frames(kind: TransitionKind) -> Option<Vec<Vec<u8>>> {
    let mut p = little_project(&[picture_item("warm"), picture_item("cool")]);
    let second = p.tracks.iter().find(|t| t.clips.len() >= 2)?.clips[1].clone();
    let length = Time::seconds(1.0);
    p.set_transition(second.id, Some(Transition::new(kind, length))).ok()?;
    let start = second.start - Time(length.0 / 2);
    let times: Vec<Time> = (0..TRANSITION_FRAMES)
        .map(|i| start + Time((length.0 as f64 * (i as f64 + 0.5) / TRANSITION_FRAMES as f64) as i64)).collect();
    let frames = draw(&p, &times);
    (frames.len() == TRANSITION_FRAMES).then_some(frames)
}

/// The project's frames at `times`, as sRGB RGBA bytes.
fn draw(p: &Project, times: &[Time]) -> Vec<Vec<u8>> {
    let mut out = vec![];
    let frame = p.settings.frame_rate.frame();
    let (bw, bh) = (WIDTH * OVERSIZE, HEIGHT * OVERSIZE);
    let _ = export::draw_frames(p, Path::new(""), bw, bh, frame, times, &mut TestPictures, &mut |_, img| {
        let mut big = vec![0; (bw * bh * 4) as usize];
        img.write_rgba(&mut big);
        out.push(shrink(&big, bw as usize, OVERSIZE as usize));
        Ok(true)
    });
    out
}

/// Each `k` × `k` block of an RGBA picture `w` wide averaged into one pixel.
fn shrink(big: &[u8], w: usize, k: usize) -> Vec<u8> {
    let (sw, sh) = (w / k, big.len() / 4 / w / k);
    let mut out = Vec::with_capacity(sw * sh * 4);
    for y in 0..sh {
        for x in 0..sw {
            let mut sum = [0u32; 4];
            for yy in y * k..(y + 1) * k {
                for xx in x * k..(x + 1) * k {
                    let i = (yy * w + xx) * 4;
                    for c in 0..4 { sum[c] += big[i + c] as u32; }
                }
            }
            out.extend(sum.iter().map(|v| (v / (k * k) as u32) as u8));
        }
    }
    out
}

/// Gives the test pictures for the little projects' items; nothing else.
struct TestPictures;

impl Media for TestPictures {
    fn video(&mut self, _: &Path, _: Time) -> Result<Box<dyn VideoSource>, String> { Err("no video".into()) }
    fn still(&mut self, path: &Path, _: u32) -> Result<Picture, String> {
        let warm = path.file_stem().is_some_and(|s| s == "warm");
        Ok(test_picture(WIDTH * OVERSIZE, HEIGHT * OVERSIZE, warm))
    }
    fn title(&mut self, _: &TitleLook, w: u32, h: u32) -> Result<Picture, String> { Ok(Picture::new(w, h)) }
    fn sound(&mut self, _: &Path, _: Time) -> Result<Box<dyn SoundSource>, String> { Err("no sound".into()) }
}

/// A test picture: `warm`, a sunset over the sea behind a ridge; otherwise green hills under a blue sky with a
/// white cloud. Opaque BGRA.
pub fn test_picture(w: u32, h: u32, warm: bool) -> Picture {
    let mut p = Picture::new(w, h);
    let (wf, hf) = (w as f32, h as f32);
    let mix = |a: [f32; 3], b: [f32; 3], t: f32| -> [f32; 3] { let t = t.clamp(0.0, 1.0); [0, 1, 2].map(|i| a[i] + (b[i] - a[i]) * t) };
    for y in 0..h {
        for x in 0..w {
            let (u, v) = (x as f32 / wf, y as f32 / hf);
            let c = if warm {
                let horizon = 0.64;
                let ridge = 0.52 + 0.07 * (u * 9.0).sin() + 0.035 * (u * 23.0 + 1.0).sin();
                let sun = ((u - 0.66).powi(2) * (wf / hf).powi(2) + (v - 0.42).powi(2)).sqrt();
                if v > horizon {
                    // The sea, with the sun's light broken into lines under it.
                    let base = mix([46.0, 52.0, 104.0], [16.0, 20.0, 46.0], (v - horizon) / (1.0 - horizon));
                    let glint = ((v * 90.0).sin() * 0.5 + 0.5) * (1.0 - ((u - 0.66).abs() * 9.0).min(1.0));
                    mix(base, [255.0, 196.0, 120.0], glint * 0.8)
                } else if v > ridge {
                    mix([74.0, 46.0, 92.0], [40.0, 28.0, 60.0], (v - ridge) / 0.2)
                } else if sun < 0.09 {
                    [255.0, 226.0, 160.0]
                } else {
                    let sky = mix([46.0, 64.0, 146.0], [252.0, 146.0, 92.0], v / horizon);
                    mix(sky, [255.0, 200.0, 140.0], (0.22 - sun).max(0.0) * 3.0)
                }
            } else {
                let hill = 0.6 + 0.08 * (u * 5.0 + 0.5).sin();
                let near = 0.78 + 0.05 * (u * 7.0 + 2.0).cos();
                let cloud = ((u - 0.3) * 1.6).powi(2) + ((v - 0.24) * 5.0).powi(2);
                if v > near {
                    mix([74.0, 150.0, 70.0], [40.0, 104.0, 46.0], (v - near) / 0.2)
                } else if v > hill {
                    mix([120.0, 184.0, 104.0], [86.0, 150.0, 84.0], (v - hill) / 0.2)
                } else if cloud < 0.03 {
                    [245.0, 248.0, 252.0]
                } else {
                    mix([84.0, 150.0, 224.0], [196.0, 228.0, 250.0], v / hill)
                }
            };
            let i = ((y * w + x) * 4) as usize;
            p.bgra[i..i + 4].copy_from_slice(&[c[2] as u8, c[1] as u8, c[0] as u8, 255]);
        }
    }
    p
}

// MARK: Kept on disk

/// The frames side by side in one PNG.
fn write_strip(file: &Path, frames: &[Vec<u8>]) {
    let (w, h, n) = (WIDTH as usize, HEIGHT as usize, frames.len());
    let mut strip = vec![0u8; w * n * h * 4];
    for (k, f) in frames.iter().enumerate() {
        for y in 0..h {
            let from = &f[y * w * 4..(y + 1) * w * 4];
            let at = (y * w * n + k * w) * 4;
            strip[at..at + w * 4].copy_from_slice(from);
        }
    }
    if let Some(img) = image::RgbaImage::from_raw((w * n) as u32, h as u32, strip) {
        let temp = file.with_extension("tmp");
        if img.save_with_format(&temp, image::ImageFormat::Png).is_ok() { let _ = std::fs::rename(&temp, file); }
    }
}

/// A kept strip cut back into its frames; None when it isn't there or isn't the right size.
fn read_strip(file: &Path) -> Option<Vec<Vec<u8>>> {
    let img = image::open(file).ok()?.to_rgba8();
    let (w, h) = (WIDTH as usize, HEIGHT as usize);
    if img.height() as usize != h || !(img.width() as usize).is_multiple_of(w) || img.width() == 0 { return None; }
    let n = img.width() as usize / w;
    let raw = img.as_raw();
    Some((0..n).map(|k| (0..h).flat_map(|y| raw[(y * w * n + k * w) * 4..(y * w * n + (k + 1) * w) * 4].iter().copied()).collect()).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_test_pictures_differ_and_have_no_holes() {
        let (a, b) = (test_picture(64, 36, true), test_picture(64, 36, false));
        assert_ne!(a.bgra, b.bgra);
        assert!(a.bgra.chunks(4).all(|p| p[3] == 255));
    }

    #[test]
    fn every_effect_and_transition_gets_a_preview() {
        for kind in looks::EFFECT_KINDS.iter() {
            let f = effect_frame(kind).unwrap_or_else(|| panic!("{} has no preview", kind.raw));
            assert_eq!(f.len(), (WIDTH * HEIGHT * 4) as usize);
        }
        // A transition's frames change from the first to the last.
        for kind in [TransitionKind::CrossDissolve, TransitionKind::ALL[TransitionKind::ALL.len() - 1]] {
            let frames = transition_frames(kind).expect("frames");
            assert_eq!(frames.len(), TRANSITION_FRAMES);
            assert_ne!(frames[0], frames[TRANSITION_FRAMES - 1], "{kind:?}");
        }
    }

    #[test]
    fn a_kept_strip_reads_back() {
        let dir = std::env::temp_dir().join(format!("previews-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("t.png");
        let frames: Vec<Vec<u8>> = (0..3u8).map(|k| vec![k * 40; (WIDTH * HEIGHT * 4) as usize]).collect();
        write_strip(&file, &frames);
        assert_eq!(read_strip(&file).unwrap(), frames);
        let _ = std::fs::remove_dir_all(dir);
    }
}
