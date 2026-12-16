//! Still frames and animated GIFs from the timeline, as the iPad's Export/StillRenderer.swift: the frame at the
//! playhead as a picture (PNG, or JPEG through Windows' own encoder), and a stretch of the timeline as an animated
//! GIF (export/gif.rs) at the size, rate, colours and loop the core's `AnimatedExportSettings` give. The frames are
//! drawn by the export's drawer, so they look exactly as the video export does.

use super::driver::{draw_frames, Media};
use super::gif::{GifWriter, Palette};
use editor_core::still_export::{AnimatedExportSettings, StillExportSettings, StillImageFormat};
use editor_core::{Project, Time};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

/// The project's frame at `t` saved as a picture at `dest`, in the settings' size and format.
pub fn export_still(project: &Project, folder: &Path, t: Time, settings: &StillExportSettings, dest: &Path,
                    media: &mut dyn Media) -> Result<(), String> {
    let (w, h) = settings.size(&project.settings);
    let (w, h) = (w.clamp(1, 16_384) as u32, h.clamp(1, 16_384) as u32);
    let mut rgba = vec![0u8; (w * h * 4) as usize];
    let frame = project.settings.frame_rate.frame();
    let t = project.settings.frame_rate.floor(t.max(Time::ZERO));
    draw_frames(project, folder, w, h, frame, &[t], media, &mut |_, img| { img.write_rgba(&mut rgba); Ok(false) })?;
    match settings.format {
        StillImageFormat::Png => write_png(dest, w, h, &rgba),
        StillImageFormat::Jpeg => write_jpeg(dest, w, h, &rgba, settings.clamped_quality()),
        StillImageFormat::Heic => Err("HEIC pictures can't be saved on Windows yet: choose PNG or JPEG.".into()),
    }
}

/// The project's frame at `t`, `w`×`h`, as RGBA bytes (the Source monitor's picture of a sequence).
pub fn frame_rgba(project: &Project, folder: &Path, t: Time, w: u32, h: u32, media: &mut dyn Media) -> Result<Vec<u8>, String> {
    let (w, h) = (w.clamp(1, 8192), h.clamp(1, 8192));
    let mut rgba = vec![0u8; (w * h * 4) as usize];
    let t = project.settings.frame_rate.floor(t.max(Time::ZERO));
    draw_frames(project, folder, w, h, project.settings.frame_rate.frame(), &[t], media, &mut |_, img| { img.write_rgba(&mut rgba); Ok(false) })?;
    Ok(rgba)
}

/// A stretch of the timeline as an animated GIF at `dest`. `progress` gets 0…1; `cancel` stops it (the part
/// written is removed). Gives how many frames it holds.
pub fn export_gif(project: &Project, folder: &Path, settings: &AnimatedExportSettings, dest: &Path, media: &mut dyn Media,
                  cancel: &AtomicBool, progress: &mut dyn FnMut(f64)) -> Result<usize, String> {
    let frames = settings.frames(project);
    if frames.is_empty() { return Err("There is nothing to export: the timeline (or the part chosen) is empty.".into()); }
    let (w, h) = settings.size(&project.settings);
    let (w, h) = (w.clamp(1, 65_535) as u32, h.clamp(1, 65_535) as u32);
    let partial = dest.with_extension("gif.part");
    let result = (|| -> Result<usize, String> {
        let file = std::fs::File::create(&partial).map_err(|e| crate::store::friendly("Couldn't save the GIF", &e))?;
        let palette = Palette::for_levels(settings.color_quality.levels_per_channel());
        let loops = settings.loop_count.clamp(0, 65_535) as u16;
        let mut gif = GifWriter::new(std::io::BufWriter::new(file), w as u16, h as u16, palette, settings.dithering, loops)
            .map_err(|e| e.to_string())?;
        let times: Vec<Time> = frames.iter().map(|f| f.0).collect();
        let mut rgba = vec![0u8; (w * h * 4) as usize];
        let mut written = 0;
        let frame_len = Time::seconds(1.0 / settings.clamped_fps());
        draw_frames(project, folder, w, h, frame_len, &times, media, &mut |i, img| {
            if cancel.load(Ordering::Relaxed) { return Err("Cancelled.".into()); }
            img.write_rgba(&mut rgba);
            gif.frame(&rgba, frames[i].1).map_err(|e| e.to_string())?;
            written += 1;
            progress(written as f64 / frames.len() as f64);
            Ok(true)
        })?;
        gif.finish().map_err(|e| e.to_string())?;
        let _ = std::fs::remove_file(dest);
        std::fs::rename(&partial, dest).map_err(|e| crate::store::friendly("Couldn't save the GIF", &e))?;
        Ok(written)
    })();
    if result.is_err() { let _ = std::fs::remove_file(&partial); }
    result
}

fn write_png(dest: &Path, w: u32, h: u32, rgba: &[u8]) -> Result<(), String> {
    let img = image::RgbaImage::from_raw(w, h, rgba.to_vec()).ok_or("The picture couldn't be made.")?;
    img.save_with_format(dest, image::ImageFormat::Png).map_err(|e| format!("Couldn't save the picture: {e}"))
}

#[cfg(windows)]
fn write_jpeg(dest: &Path, w: u32, h: u32, rgba: &[u8], quality: f64) -> Result<(), String> {
    super::windows_media::write_jpeg(dest, w, h, rgba, quality)
}

#[cfg(not(windows))]
fn write_jpeg(_: &Path, _: u32, _: u32, _: &[u8], _: f64) -> Result<(), String> {
    Err("JPEG pictures are saved with Windows' own encoder: choose PNG here.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::driver::tests::FakeMedia;
    use editor_core::edits::PlaceMode;
    use editor_core::export_settings::{ExportRange, ExportResolution};
    use editor_core::{Id, MediaItem, MediaKind, TimeRange};

    fn project() -> Project {
        let mut p = Project::new("Stills");
        let item = MediaItem { id: Id::new(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
            duration: Time::seconds(2.0), width: 320, height: 180, frame_rate: None, has_audio: false, extra: Default::default() };
        let id = item.id;
        p.media.push(item);
        let v1 = p.tracks[0].id;
        p.insert(id, v1, Time::ZERO, PlaceMode::NearestFree, false).unwrap();
        p
    }

    #[test]
    fn a_still_and_a_gif_from_the_timeline() {
        let dir = std::env::temp_dir().join(format!("stills-{}", Id::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = project();
        let still = StillExportSettings { resolution: ExportResolution::Custom { width: 64, height: 0 }, ..Default::default() };
        export_still(&p, &dir, Time::seconds(0.5), &still, &dir.join("a.png"), &mut FakeMedia::default()).unwrap();
        let png = image::open(dir.join("a.png")).unwrap();
        assert_eq!((png.width(), png.height()), (64, 36));

        let gif = AnimatedExportSettings { width: 40, fps: 10.0, range: ExportRange::Range(TimeRange::new(Time::ZERO, Time::seconds(1.0))),
                                           ..Default::default() };
        let mut last = 0.0;
        let n = export_gif(&p, &dir, &gif, &dir.join("a.gif"), &mut FakeMedia::default(), &AtomicBool::new(false), &mut |f| last = f).unwrap();
        assert_eq!(n, 10);
        assert_eq!(last, 1.0);
        let bytes = std::fs::read(dir.join("a.gif")).unwrap();
        assert_eq!(&bytes[..6], b"GIF89a");
        assert_eq!(u16::from_le_bytes([bytes[6], bytes[7]]), 40);
        // Stopped: nothing left behind.
        let stopped = export_gif(&p, &dir, &gif, &dir.join("b.gif"), &mut FakeMedia::default(), &AtomicBool::new(true), &mut |_| {});
        assert!(stopped.is_err());
        assert!(!dir.join("b.gif").exists() && !dir.join("b.gif.part").exists());
        let _ = std::fs::remove_dir_all(dir);
    }
}
