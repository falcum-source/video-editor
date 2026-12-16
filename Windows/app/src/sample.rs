//! The sample project of the first-run welcome: a small project made on the spot with media the app generates
//! itself (three coloured pictures and a few seconds of music), so there is something to play with before any of
//! your own files are imported. It needs no downloads and no codecs: pictures are PNG, the music a WAV file.

use crate::store::{self, Store};
use editor_core::{Id, MarkerColor, MediaItem, MediaKind, PlaceMode, Project, Time, TrackKind};
use std::path::{Path, PathBuf};

const PICTURE_SIZE: (u32, u32) = (1280, 720);
const MUSIC_SECONDS: f64 = 12.0;
const MUSIC_RATE: u32 = 22_050;

/// A soft diagonal gradient between two colours with a few lighter circles, so the pictures are not flat.
pub fn picture(top: [u8; 3], bottom: [u8; 3], seed: u32) -> image::RgbaImage {
    let (w, h) = PICTURE_SIZE;
    let mut img = image::RgbaImage::new(w, h);
    let circles: Vec<(f32, f32, f32)> = (0..5).map(|i| {
        let f = |k: u32| ((seed.wrapping_mul(2654435761).wrapping_add((i + 1) * 40503 * k)) >> 8 & 0xFFFF) as f32 / 65535.0;
        (f(1) * w as f32, f(2) * h as f32, 60.0 + f(3) * 180.0)
    }).collect();
    for (x, y, p) in img.enumerate_pixels_mut() {
        let t = (x as f32 / w as f32 * 0.4 + y as f32 / h as f32 * 0.6).clamp(0.0, 1.0);
        let mut c = [0.0f32; 3];
        for k in 0..3 { c[k] = top[k] as f32 * (1.0 - t) + bottom[k] as f32 * t; }
        for &(cx, cy, r) in &circles {
            let d = ((x as f32 - cx).powi(2) + (y as f32 - cy).powi(2)).sqrt();
            if d < r { let a = (1.0 - d / r).powi(2) * 0.25; for v in c.iter_mut() { *v += (255.0 - *v) * a; } }
        }
        *p = image::Rgba([c[0] as u8, c[1] as u8, c[2] as u8, 255]);
    }
    img
}

/// A calm chord progression: a few sine tones per chord with a slow swell, mono 16-bit.
pub fn music() -> Vec<i16> {
    let chords: [[f64; 3]; 4] = [[220.0, 277.18, 329.63], [196.0, 246.94, 293.66], [174.61, 220.0, 261.63], [196.0, 246.94, 293.66]];
    let per = MUSIC_SECONDS / chords.len() as f64;
    (0..(MUSIC_SECONDS * MUSIC_RATE as f64) as usize).map(|i| {
        let t = i as f64 / MUSIC_RATE as f64;
        let chord = &chords[((t / per) as usize).min(chords.len() - 1)];
        let within = (t % per) / per;
        let swell = (within * std::f64::consts::PI).sin().powf(0.6);
        // Fade in at the very start and out at the very end.
        let edge = (t / 0.5).min(1.0).min(((MUSIC_SECONDS - t) / 1.0).clamp(0.0, 1.0));
        let v: f64 = chord.iter().map(|f| (2.0 * std::f64::consts::PI * f * t).sin() + 0.3 * (4.0 * std::f64::consts::PI * f * t).sin()).sum::<f64>() / 4.5;
        (v * swell * edge * 0.45 * 32767.0) as i16
    }).collect()
}

fn write_media(media: &Path) -> Result<(), String> {
    let looks = [("Sunrise", [255, 170, 80], [120, 60, 150]), ("Ocean", [60, 190, 220], [20, 50, 130]), ("Forest", [140, 210, 120], [20, 90, 70])];
    for (n, (name, top, bottom)) in looks.iter().enumerate() {
        picture(*top, *bottom, n as u32 + 7).save_with_format(media.join(format!("{name}.png")), image::ImageFormat::Png)
            .map_err(|e| format!("Couldn't write the sample pictures: {e}"))?;
    }
    crate::analysis::speech::write_wav_i16(&media.join("Sample music.wav"), &music(), MUSIC_RATE)
        .map_err(|e| format!("Couldn't write the sample music: {e}"))
}

/// Makes the project (a new "Sample project" in the store) with its media, a short slideshow, a title, music under
/// it and two markers. Gives its folder and the project.
pub fn create(store: &Store) -> Result<(PathBuf, Project), String> {
    let names: Vec<String> = store.list().into_iter().map(|p| p.name).collect();
    let name = (1..).map(|n| if n == 1 { "Sample project".to_string() } else { format!("Sample project {n}") }).find(|n| !names.contains(n)).expect("a free name");
    let (folder, mut p) = store.create(&name)?;
    write_media(&store::media_folder(&folder))?;
    let item = |name: &str, kind: MediaKind, file: &str, secs: f64, w: i64, h: i64| MediaItem {
        id: Id::new(), name: name.into(), kind, file_name: file.into(), duration: Time::seconds(secs), width: w, height: h,
        frame_rate: None, has_audio: false, extra: Default::default() };
    let pictures: Vec<MediaItem> = ["Sunrise", "Ocean", "Forest"].iter()
        .map(|n| item(n, MediaKind::Image, &format!("{n}.png"), 0.0, PICTURE_SIZE.0 as i64, PICTURE_SIZE.1 as i64)).collect();
    let music = item("Sample music", MediaKind::Audio, "Sample music.wav", MUSIC_SECONDS, 0, 0);
    p.media.extend(pictures.iter().cloned());
    p.media.push(music.clone());
    let fail = |e: editor_core::EditError| format!("The sample project couldn't be made: {e}");
    let v1 = p.tracks.iter().find(|t| t.kind == TrackKind::Video).map(|t| t.id).ok_or("No video track")?;
    let a1 = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).map(|t| t.id).ok_or("No sound track")?;
    // Four seconds each, one after the other, with a dissolve between them.
    let mut at = Time::ZERO;
    let mut previous: Option<Id> = None;
    for pic in &pictures {
        let clip = p.insert(pic.id, v1, at, PlaceMode::NearestFree, false).map_err(fail)?;
        let id = clip.id;
        p.trim_end(id, at + Time::seconds(4.0), false).map_err(fail)?;
        if previous.is_some() {
            let length = p.settings.frame_rate.snap(Time::seconds(1.0));
            p.set_transition(id, Some(editor_core::Transition::new(editor_core::TransitionKind::CrossDissolve, length))).map_err(fail)?;
        }
        previous = Some(id);
        at += Time::seconds(4.0);
    }
    p.insert(music.id, a1, Time::ZERO, PlaceMode::NearestFree, false).map_err(fail)?;
    let words = crate::editor::looks::add_title(&mut p, Time::seconds(0.5)).map_err(fail)?;
    crate::editor::looks::set_title(&mut p, words, &serde_json::json!({"text": "Welcome to Destinova Studio"})).map_err(fail)?;
    p.add_marker(Time::seconds(4.0), "Second picture", MarkerColor::Yellow);
    p.add_marker(Time::seconds(8.0), "Third picture", MarkerColor::Green);
    store::save(&folder, &p)?;
    Ok((folder, p))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_sample_project_is_a_valid_project_with_its_media_on_disk() {
        let root = std::env::temp_dir().join(format!("destinova-sample-{}", Id::new()));
        let store = Store { root: root.clone() };
        let (folder, p) = create(&store).unwrap();
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        assert_eq!(p.name, "Sample project");
        for item in p.media.iter().filter(|m| m.kind != MediaKind::Title) { assert!(store::media_folder(&folder).join(&item.file_name).is_file(), "{}", item.file_name); }
        assert!(p.duration() >= Time::seconds(11.0));
        assert_eq!(p.markers.len(), 2);
        assert_eq!(p.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.title.is_some()).count(), 1);
        // A second one gets another name, and what is saved opens again.
        let (_, q) = create(&store).unwrap();
        assert_eq!(q.name, "Sample project 2");
        assert_eq!(store::open(&folder).unwrap().media.len(), p.media.len());
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn the_music_is_audible_and_not_clipped() {
        let m = music();
        assert_eq!(m.len(), (MUSIC_SECONDS * MUSIC_RATE as f64) as usize);
        let peak = m.iter().map(|v| v.unsigned_abs()).max().unwrap();
        assert!(peak > 3000 && peak < 32000, "{peak}");
        assert!(m[..100].iter().all(|v| v.unsigned_abs() < 2000), "it fades in");
    }
}
