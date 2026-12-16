//! Where projects live on disk: `Documents\Destinova Studio\Projects\<project id>\project.json`, with the project's
//! media copied into `<project id>\Media\`. The same layout as the iPad app, so a project folder can go back and
//! forth between them.

use editor_core::Project;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

pub const PROJECT_FILE: &str = "project.json";
pub const MEDIA_FOLDER: &str = "Media";

/// One project in the list on the projects screen.
#[derive(Clone, Debug)]
pub struct ProjectSummary {
    pub folder: PathBuf,
    pub name: String,
    pub modified: SystemTime,
    /// Why it can't be opened, if it can't (a damaged file, or one from a newer app).
    pub problem: Option<String>,
}

pub struct Store {
    pub root: PathBuf,
}

impl Store {
    /// The projects in the user's Documents folder (or the home folder if Windows names no Documents folder).
    pub fn in_documents() -> Store {
        let documents = dirs::document_dir().or_else(dirs::home_dir).unwrap_or_else(std::env::temp_dir);
        Store { root: documents.join("Destinova Studio").join("Projects") }
    }

    /// A store in any folder (the tests and the self-test).
    #[allow(dead_code)]
    pub fn at(root: PathBuf) -> Store { Store { root } }

    /// Every project, the most recently changed first. Folders without a project file are left out.
    pub fn list(&self) -> Vec<ProjectSummary> {
        let Ok(entries) = fs::read_dir(&self.root) else { return vec![] };
        let mut out: Vec<ProjectSummary> = entries
            .flatten()
            .filter(|e| e.path().is_dir())
            .filter_map(|e| {
                let folder = e.path();
                let file = folder.join(PROJECT_FILE);
                let modified = fs::metadata(&file).and_then(|m| m.modified()).ok()?;
                let fallback = folder.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                let (name, problem) = match read_project(&file) {
                    Ok(p) => (p.name, None),
                    Err(e) => (fallback, Some(e)),
                };
                Some(ProjectSummary { folder, name, modified, problem })
            })
            .collect();
        out.sort_by_key(|p| std::cmp::Reverse(p.modified));
        out
    }

    /// A new, empty project, saved at once so it shows in the list.
    pub fn create(&self, name: &str) -> Result<(PathBuf, Project), String> {
        let project = Project::new(name);
        let folder = self.root.join(project.id.to_string());
        fs::create_dir_all(folder.join(MEDIA_FOLDER)).map_err(|e| friendly("Couldn't make the project's folder", &e))?;
        save(&folder, &project)?;
        Ok((folder, project))
    }

    /// A new, empty project of a chosen size and frame rate (the size counts as chosen: the first video doesn't change it).
    pub fn create_with(&self, name: &str, width: i64, height: i64, rate: editor_core::FrameRate) -> Result<(PathBuf, Project), String> {
        let mut project = Project::new(name);
        project.change_settings(Some((width, height)), Some(rate)).map_err(|e| e.to_string())?;
        let folder = self.root.join(project.id.to_string());
        fs::create_dir_all(folder.join(MEDIA_FOLDER)).map_err(|e| friendly("Couldn't make the project's folder", &e))?;
        save(&folder, &project)?;
        Ok((folder, project))
    }

    pub fn rename(&self, folder: &Path, name: &str) -> Result<(), String> {
        let mut project = open(folder)?;
        project.name = name.to_string();
        save(folder, &project)
    }

    /// A copy of a project, with its media, under a new id and `name`. Gives the copy's folder.
    pub fn duplicate(&self, folder: &Path, name: &str) -> Result<PathBuf, String> {
        let mut project = open(folder)?;
        project.id = editor_core::Id::new();
        project.name = name.to_string();
        let copy = self.root.join(project.id.to_string());
        copy_folder(&media_folder(folder), &media_folder(&copy)).map_err(|e| friendly("Couldn't copy the project's media", &e))?;
        if let Err(e) = save(&copy, &project) {
            let _ = fs::remove_dir_all(&copy);
            return Err(e);
        }
        Ok(copy)
    }

    /// Deletes the project and its copied media.
    pub fn delete(&self, folder: &Path) -> Result<(), String> {
        // Only ever a folder inside the projects folder.
        if folder.parent() != Some(self.root.as_path()) { return Err("That isn't a project folder.".into()); }
        fs::remove_dir_all(folder).map_err(|e| friendly("Couldn't delete the project", &e))
    }
}

/// Copies a folder's files and folders into another (made if needed). A missing source is an empty folder.
fn copy_folder(from: &Path, to: &Path) -> std::io::Result<()> {
    fs::create_dir_all(to)?;
    let Ok(entries) = fs::read_dir(from) else { return Ok(()) };
    for e in entries.flatten() {
        let path = e.path();
        if path.is_dir() { copy_folder(&path, &to.join(e.file_name()))?; } else { fs::copy(&path, to.join(e.file_name()))?; }
    }
    Ok(())
}

/// The bytes a folder and everything in it take on disk.
pub fn folder_size(folder: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(folder) else { return 0 };
    entries.flatten().map(|e| match e.metadata() {
        Ok(m) if m.is_dir() => folder_size(&e.path()),
        Ok(m) => m.len(),
        Err(_) => 0,
    }).sum()
}

pub fn media_folder(project_folder: &Path) -> PathBuf { project_folder.join(MEDIA_FOLDER) }

pub fn open(folder: &Path) -> Result<Project, String> { read_project(&folder.join(PROJECT_FILE)) }

fn read_project(file: &Path) -> Result<Project, String> {
    let text = fs::read_to_string(file).map_err(|e| friendly("Couldn't read the project", &e))?;
    Project::decode(&text)
}

/// Writes the project file so that a crash or power cut half-way never leaves a broken file: the text goes to a
/// file beside it first, which then takes the real one's place in one step.
pub fn save(folder: &Path, project: &Project) -> Result<(), String> { save_text(folder, &project.encode()) }

pub fn save_text(folder: &Path, text: &str) -> Result<(), String> {
    fs::create_dir_all(folder).map_err(|e| friendly("Couldn't save the project", &e))?;
    let temp = folder.join("project.json.saving");
    let write = || -> std::io::Result<()> {
        let mut f = fs::File::create(&temp)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        drop(f);
        fs::rename(&temp, folder.join(PROJECT_FILE))
    };
    write().map_err(|e| {
        let _ = fs::remove_file(&temp);
        friendly("Couldn't save the project", &e)
    })
}

/// The sample project `--demo` opens, in a temporary folder: a few media items with made-up lengths (their files
/// don't exist, so the preview says "Media missing"), placed on the timeline, with a cut, a transition at it, a
/// title above and a marker. The app's look can be checked on any machine with it, and the build's screenshots
/// show it.
pub fn create_demo() -> Result<(PathBuf, Project), String> { save_demo(demo_project()?) }

/// The demo project itself, without saving it anywhere (tests use this, so they don't share a folder on disk).
pub fn demo_project() -> Result<Project, String> {
    use editor_core::{FrameRate, Id, MarkerColor, MediaItem, MediaKind, PlaceMode, Time, TrackKind, Transition, TransitionKind};
    let secs = |s: f64| Time::seconds(s);
    let item = |name: &str, kind: MediaKind, file: &str, length: f64, w: i64, h: i64, audio: bool| MediaItem {
        id: Id::new(), name: name.into(), kind, file_name: file.into(), duration: secs(length), width: w, height: h,
        frame_rate: if kind == MediaKind::Video { Some(FrameRate::FPS30) } else { None }, has_audio: audio, extra: Default::default() };
    let mut p = Project::new("Demo project");
    let beach = item("Beach", MediaKind::Video, "Beach.mp4", 12.0, 1920, 1080, true);
    let city = item("City at night", MediaKind::Video, "City at night.mp4", 6.0, 1920, 1080, false);
    let music = item("Music", MediaKind::Audio, "Music.m4a", 8.0, 0, 0, false);
    let sunset = item("Sunset", MediaKind::Image, "Sunset.jpg", 0.0, 4000, 3000, false);
    let title = item("Title", MediaKind::Title, "", 0.0, 0, 0, false);
    let items = vec![beach.clone(), city, music, sunset];
    p.media.extend(items.iter().cloned());
    p.media.push(title.clone());
    p.place_all(&items, Time::ZERO);
    let fail = |e: editor_core::EditError| format!("The demo project couldn't be made: {e}");
    // A cut in the beach clip, with a cross dissolve where its halves meet.
    let first = p.tracks[0].clips[0].id;
    let (_, right) = p.split(first, secs(5.0)).map_err(fail)?;
    p.set_transition(right, Some(Transition::new(TransitionKind::CrossDissolve, secs(1.0)))).map_err(fail)?;
    // A title on a track above the pictures.
    let v2 = p.add_track(TrackKind::Video);
    let words = p.insert(title.id, v2, secs(1.0), PlaceMode::NearestFree, false).map_err(fail)?;
    p.tracks.iter_mut().flat_map(|t| t.clips.iter_mut()).filter(|c| c.id == words.id)
        .for_each(|c| if let Some(t) = c.title.as_mut() { t["text"] = "Summer by the sea".into() });
    p.add_marker(secs(8.0), "Music starts", MarkerColor::Yellow);
    p.add_marker(secs(14.0), "Ending", MarkerColor::Green);
    Ok(p)
}

/// A long demo for measuring the timeline (`--demo-large`): 500 clips on 8 video and 4 sound tracks, about three
/// minutes, with gaps, cross dissolves, fades and markers. Always the same project. The files aren't there.
/// `times`: how many times as many clips (4: 2,000, for `--demo-huge`).
pub fn create_large_demo(times: usize) -> Result<(PathBuf, Project), String> { save_demo(sized_demo_project(times)) }

#[cfg(test)]
fn large_demo_project() -> Project { sized_demo_project(1) }

/// The large demo with `times` as many clips on each track (1: 500 clips; 2: a thousand).
pub(crate) fn sized_demo_project(times: usize) -> Project {
    use editor_core::{Clip, FrameRate, Id, MarkerColor, MediaItem, MediaKind, Time, TrackKind, Transition, TransitionKind};
    let secs = |s: f64| Time::seconds(s);
    let item = |name: String, kind: MediaKind, w: i64, h: i64| MediaItem {
        id: Id::new(), file_name: format!("{name}.{}", if kind == MediaKind::Audio { "m4a" } else { "mp4" }), name, kind,
        duration: secs(60.0), width: w, height: h,
        frame_rate: if kind == MediaKind::Video { Some(FrameRate::FPS30) } else { None }, has_audio: kind != MediaKind::Image,
        extra: Default::default() };
    let mut p = Project::new("Large demo project");
    let videos: Vec<MediaItem> = (1..=6).map(|i| item(format!("Shot {i}"), MediaKind::Video, 1920, 1080)).collect();
    let sounds: Vec<MediaItem> = (1..=2).map(|i| item(format!("Sound {i}"), MediaKind::Audio, 0, 0)).collect();
    p.media.extend(videos.iter().cloned());
    p.media.extend(sounds.iter().cloned());
    while p.tracks.iter().filter(|t| t.kind == TrackKind::Video).count() < 8 { p.add_track(TrackKind::Video); }
    while p.tracks.iter().filter(|t| t.kind == TrackKind::Audio).count() < 4 { p.add_track(TrackKind::Audio); }
    // A small fixed random sequence, so every run has the same project.
    let mut seed = 0x2545_f491_u64;
    let mut next = move |n: u64| { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; seed % n };
    let per_track = [42usize, 42, 42, 42, 42, 42, 42, 42, 41, 41, 41, 41];
    let tracks: Vec<usize> = (0..p.tracks.len()).collect();
    let mut cuts = vec![];
    for (&ti, count) in tracks.iter().zip(per_track.iter().map(|c| c * times)) {
        let audio = p.tracks[ti].kind == TrackKind::Audio;
        let mut at = secs(next(3) as f64 * 0.5);
        for k in 0..count {
            let len = secs(2.0 + next(9) as f64 * 0.5);
            let media = if audio { &sounds[k % 2] } else { &videos[(k + ti) % 6] };
            let mut clip = Clip::new(media.id, at, len);
            clip.source_start = secs(next(20) as f64);
            if next(5) == 0 { clip.fade_in = secs(0.5); }
            if next(5) == 0 { clip.fade_out = secs(0.5); }
            let id = clip.id;
            p.tracks[ti].clips.push(clip);
            at += len;
            // Some gaps; otherwise the next clip touches this one and may get a dissolve.
            if next(4) == 0 { at += secs(1.0); } else if !audio && next(3) == 0 { cuts.push(id); }
        }
    }
    // A dissolve into the clip after each chosen cut (the core checks that it fits).
    for id in cuts {
        let Some((ti, ci)) = p.locate(id) else { continue };
        let Some(next_clip) = p.tracks[ti].clips.get(ci + 1).map(|c| c.id) else { continue };
        let _ = p.set_transition(next_clip, Some(Transition::new(TransitionKind::CrossDissolve, secs(0.5))));
    }
    for i in 0..12 { p.add_marker(secs(15.0 * i as f64 + 3.0), &format!("Marker {}", i + 1), MarkerColor::Blue); }
    p
}

/// Saves a demo project in a temporary folder (only the newest demo is kept).
fn save_demo(p: Project) -> Result<(PathBuf, Project), String> {
    let root = std::env::temp_dir().join("Destinova Studio Demo");
    // Only the newest demo is kept: earlier runs' are thrown away.
    let _ = std::fs::remove_dir_all(&root);
    let folder = root.join(p.id.to_string());
    std::fs::create_dir_all(media_folder(&folder)).map_err(|e| friendly("Couldn't make the demo's folder", &e))?;
    save(&folder, &p)?;
    Ok((folder, p))
}

/// A name for a copied file that no file in `folder` has yet: "clip.mp4", then "clip 2.mp4", "clip 3.mp4"…
pub fn unique_name(folder: &Path, wanted: &str) -> String {
    let path = Path::new(wanted);
    let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "media".into());
    let ext = path.extension().map(|s| format!(".{}", s.to_string_lossy())).unwrap_or_default();
    let mut name = format!("{stem}{ext}");
    let mut n = 2;
    while folder.join(&name).exists() {
        name = format!("{stem} {n}{ext}");
        n += 1;
    }
    name
}

/// An error in words for the owner, not for a programmer.
pub fn friendly(what: &str, e: &std::io::Error) -> String {
    use std::io::ErrorKind::*;
    let why = match e.kind() {
        NotFound => "it isn't there any more",
        PermissionDenied => "Windows didn't allow it",
        StorageFull => "the disk is full",
        _ => return format!("{what}: {e}."),
    };
    format!("{what}: {why}.")
}

/// "Just now", "5 minutes ago", "3 hours ago", "2 days ago", or the date for anything older. Told as time
/// passed, which needs no knowledge of the computer's time zone.
pub fn describe_time(t: SystemTime, now: SystemTime) -> String {
    let ago = now.duration_since(t).map(|d| d.as_secs() as i64).unwrap_or(0);
    let plural = |n: i64, word: &str| format!("{n} {word}{} ago", if n == 1 { "" } else { "s" });
    match ago {
        ..60 => "Just now".into(),
        60..3600 => plural(ago / 60, "minute"),
        3600..86_400 => plural(ago / 3600, "hour"),
        86_400..604_800 => plural(ago / 86_400, "day"),
        _ => {
            let days = t.duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0).div_euclid(86_400);
            let (y, m, d) = civil_from_days(days);
            const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
            format!("{d} {} {y}", MONTHS[(m - 1) as usize])
        }
    }
}

/// Year, month, day of a count of days since 1 January 1970 (Howard Hinnant's method).
fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + if m <= 2 { 1 } else { 0 }, m, d)
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_project_made_with_a_size_and_rate_keeps_them_and_the_first_video_does_not_change_them() {
        let dir = std::env::temp_dir().join(format!("destinova-create-with-{}", editor_core::Id::new()));
        let store = Store::at(dir.clone());
        let (folder, p) = store.create_with("Vertical", 1080, 1920, editor_core::FrameRate::FPS24).unwrap();
        assert_eq!((p.settings.width, p.settings.height, p.settings.frame_rate), (1080, 1920, editor_core::FrameRate::FPS24));
        assert!(p.settings.size_chosen);
        let back = open(&folder).unwrap();
        assert_eq!((back.settings.width, back.settings.height, back.settings.frame_rate), (1080, 1920, editor_core::FrameRate::FPS24));
        assert!(back.problems().is_empty());
        assert!(store.create_with("Bad", 0, 100, editor_core::FrameRate::FPS30).is_err());
        let _ = std::fs::remove_dir_all(dir);
    }

    use super::*;
    use std::time::Duration;

    fn temp_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("destinova-store-test-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        root
    }

    #[test]
    fn create_list_rename_delete() {
        let store = Store::at(temp_root("crud"));
        let (folder, project) = store.create("Holiday").unwrap();
        assert!(media_folder(&folder).is_dir());
        assert_eq!(folder.file_name().unwrap().to_string_lossy(), project.id.to_string());
        let list = store.list();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].name, "Holiday");
        store.rename(&folder, "Summer").unwrap();
        assert_eq!(open(&folder).unwrap().name, "Summer");
        assert!(!folder.join("project.json.saving").exists());
        store.delete(&folder).unwrap();
        assert!(store.list().is_empty());
        let _ = fs::remove_dir_all(&store.root);
    }

    #[test]
    fn duplicate_copies_media_under_a_new_id() {
        let store = Store::at(temp_root("dup"));
        let (folder, project) = store.create("Trip").unwrap();
        fs::write(media_folder(&folder).join("a.mp4"), b"12345").unwrap();
        let copy = store.duplicate(&folder, "Trip copy").unwrap();
        let copied = open(&copy).unwrap();
        assert_eq!(copied.name, "Trip copy");
        assert_ne!(copied.id, project.id);
        assert_eq!(fs::read(media_folder(&copy).join("a.mp4")).unwrap(), b"12345");
        assert_eq!(store.list().len(), 2);
        assert!(folder_size(&copy) >= 5);
        let _ = fs::remove_dir_all(&store.root);
    }

    #[test]
    fn delete_refuses_other_folders() {
        let store = Store::at(temp_root("refuse"));
        assert!(store.delete(&std::env::temp_dir()).is_err());
    }

    #[test]
    fn damaged_project_is_listed_with_its_problem() {
        let store = Store::at(temp_root("damaged"));
        let folder = store.root.join("X");
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join(PROJECT_FILE), "{nonsense").unwrap();
        let list = store.list();
        assert_eq!(list.len(), 1);
        assert!(list[0].problem.is_some());
        let _ = fs::remove_dir_all(&store.root);
    }

    #[test]
    fn demo_project_is_sound() {
        let (folder, p) = create_demo().unwrap();
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        assert_eq!(p.markers.len(), 2);
        assert!(p.tracks.iter().flat_map(|t| &t.clips).any(|c| c.transition_in.is_some()));
        assert!(p.tracks.iter().flat_map(|t| &t.clips).any(|c| c.title_text() == Some("Summer by the sea")));
        assert_eq!(open(&folder).unwrap(), p);
        let _ = fs::remove_dir_all(&folder);
    }

    #[test]
    fn large_demo_project_is_sound_and_the_same_every_time() {
        let p = large_demo_project();
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        assert_eq!(p.tracks.len(), 12);
        assert_eq!(p.tracks.iter().map(|t| t.clips.len()).sum::<usize>(), 500);
        assert!(p.tracks.iter().flat_map(|t| &t.clips).filter(|c| c.transition_in.is_some()).count() > 20);
        let q = large_demo_project();
        let starts = |p: &Project| p.tracks.iter().flat_map(|t| t.clips.iter().map(|c| c.start)).collect::<Vec<_>>();
        assert_eq!(starts(&p), starts(&q));
    }

    #[test]
    fn unique_names() {
        let root = temp_root("unique");
        fs::create_dir_all(&root).unwrap();
        assert_eq!(unique_name(&root, "clip.mp4"), "clip.mp4");
        fs::write(root.join("clip.mp4"), b"").unwrap();
        assert_eq!(unique_name(&root, "clip.mp4"), "clip 2.mp4");
        fs::write(root.join("clip 2.mp4"), b"").unwrap();
        assert_eq!(unique_name(&root, "clip.mp4"), "clip 3.mp4");
        assert_eq!(unique_name(&root, "noext"), "noext");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn times_in_words() {
        let at = |secs: u64| SystemTime::UNIX_EPOCH + Duration::from_secs(secs);
        let now = at(2_000_000_000);
        assert_eq!(describe_time(at(2_000_000_000 - 10), now), "Just now");
        assert_eq!(describe_time(at(2_000_000_000 - 60), now), "1 minute ago");
        assert_eq!(describe_time(at(2_000_000_000 - 7200), now), "2 hours ago");
        assert_eq!(describe_time(at(2_000_000_000 - 3 * 86_400), now), "3 days ago");
        assert_eq!(describe_time(SystemTime::UNIX_EPOCH, now), "1 Jan 1970");
        assert_eq!(civil_from_days(20_437), (2025, 12, 15));
    }
}
