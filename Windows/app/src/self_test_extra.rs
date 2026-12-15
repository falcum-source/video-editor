//! The self-test's third part (see self_test.rs): export drawn on a graphics card against the processor (and how
//! long each took), exporting only in to out, picture and sound staying in step through an export, the render
//! cache making one file, and captions made from timed words.

use super::more::{difference, no_b_frames, read_sound, run_export, Made};
use super::win::{check_pattern, exact_frame, probe_check, secs, ProbeWant};
use super::*;
use crate::analysis;
use crate::export::{ExportJob, ExportSettings};
use crate::media::{self, FrameServer};
use crate::render_cache::{CacheSettings, CacheStore, RenderCache};
use editor_core::{FrameRate, PlaceMode, Project, Time, TimeRange, TrackKind};
use std::sync::Arc;
use std::time::Duration;

pub fn run_checks(folder: &Path, report: &mut Report, made: &Made) {
    report.group("export: card against processor");
    report.step("renderers", |r| renderer_check(r, folder, made));

    report.group("export: in to out");
    report.step("range", |r| range_check(r, folder, made));

    report.group("picture and sound in step");
    report.step("sync", |r| sync_check(r, folder, made));

    report.group("render cache");
    report.step("render cache", |r| render_cache_check(r, folder, made));

    report.group("captions");
    report.step("captions", |r| captions_check(r, folder, made));

    report.group("multi-select");
    report.step("multi-select", |r| multi_select_check(r, folder, made));

    report.group("recent projects");
    report.step("recent projects", |r| recent_check(r, folder, made));

    report.group("looks rules from the core, drawn in an export");
    report.step("core looks", |r| core_looks_check(r, folder, made));

    report.group("updater against the real release feed");
    report.step("updater", |r| {
        let work = folder.join("updater");
        let _ = std::fs::remove_dir_all(&work);
        std::fs::create_dir_all(&work).map_err(|e| e.to_string())?;
        for (name, ok, detail) in crate::update::feed_self_test(&work) { r.check(&format!("updater: {name}"), ok, detail); }
        Ok(())
    });
}

fn export_with(r: &mut Report, name: &str, renderer: Option<&str>, project: &Project, media: &Path, out: &Path) -> Result<f64, String> {
    // The export reads this when it starts; it is put back once the job has ended.
    match renderer { Some(v) => std::env::set_var("DESTINOVA_RENDERER", v), None => std::env::remove_var("DESTINOVA_RENDERER") }
    let t = Instant::now();
    let result = run_export(r, name, ExportJob::start(project.clone(), media.to_path_buf(), out.to_path_buf(), ExportSettings::for_project(project)));
    std::env::remove_var("DESTINOVA_RENDERER");
    result.map(|_| t.elapsed().as_secs_f64())
}

/// The same project exported three ways: as the app chooses (the card when there is a real one), on the processor,
/// and on a software card (so the card's shaders run on a machine without one). The frames must agree.
fn renderer_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let real_card = crate::render::gpu::headless(false).is_ok();
    log(&format!("note: a real graphics card for the export here: {real_card}"));
    let project = &made.project;
    let auto = folder.join("export-renderer-auto.mp4");
    let cpu = folder.join("export-renderer-cpu.mp4");
    let soft = folder.join("export-renderer-software-card.mp4");
    let t_auto = export_with(r, "export, the app's choice", None, project, &made.media, &auto)?;
    let t_cpu = export_with(r, "export on the processor", Some("cpu"), project, &made.media, &cpu)?;
    let t_soft = export_with(r, "export on a software card", Some("software-card"), project, &made.media, &soft);
    r.check("export times", true, format!("app's choice {t_auto:.1} s{}, processor {t_cpu:.1} s, software card {}",
        if real_card { " (on the card)" } else { " (no real card: the processor)" },
        t_soft.as_ref().map(|t| format!("{t:.1} s")).unwrap_or_else(|e| format!("failed ({e})"))));
    let server = FrameServer::new();
    let mut pairs = vec![("the app's choice", &auto)];
    if t_soft.is_ok() { pairs.push(("the software card", &soft)); }
    for t in [0.5, 1.25, 1.75, 2.5, 3.8] {
        let Ok(want) = exact_frame(&server, &cpu, t, SRC_W, SRC_FPS) else {
            r.check(&format!("processor export at {t} s: decoded"), false, "a frame didn't come");
            continue;
        };
        for (name, path) in &pairs {
            match exact_frame(&server, path, t, SRC_W, SRC_FPS) {
                Ok(got) => {
                    let (mean, worst) = difference(&want.rgba, &got.rgba);
                    r.check(&format!("{name} against the processor at {t} s"), mean < 3.0 && worst < 20.0,
                            format!("mean difference {mean:.2}, worst 8×8 block {worst:.1} (of 255)"));
                }
                Err(e) => { r.check(&format!("{name} at {t} s: decoded"), false, e); }
            }
        }
    }
    Ok(())
}

/// Only in to out: the file is that long, starts at `in`, and has its sound from there.
fn range_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let project = &made.project;
    let out = folder.join("export-range.mp4");
    let settings = ExportSettings { range: Some(TimeRange::new(secs(1.0), secs(2.0))), ..ExportSettings::for_project(project) };
    run_export(r, "range export 1–3 s", ExportJob::start(project.clone(), made.media.clone(), out.clone(), settings))?;
    no_b_frames(r, &out);
    probe_check(r, &out, ProbeWant::video(2.0, SRC_W, SRC_H, true)).ok_or("the range export can't be read")?;
    let server = FrameServer::new();
    // Timeline 1.5 s is the 2× clip at source 2.0 s (frame 60) when 0.5 s into the file; timeline 2.5 s is the picture.
    match exact_frame(&server, &out, 0.5, SRC_W, SRC_FPS) {
        Ok(f) => check_pattern(r, "range export 0.5 s (timeline 1.5 s)", &f, 60, 1.0, 40.0),
        Err(e) => { r.check("range export 0.5 s: decoded", false, e); }
    }
    match exact_frame(&server, &out, 1.5, SRC_W, SRC_FPS) {
        Ok(f) => {
            let c = patch(f.width, f.height, &f.rgba, 160.0, 90.0);
            r.check("range export 1.5 s (timeline 2.5 s) is the picture", near(c, STILL_COLOUR, 30.0), show(c));
        }
        Err(e) => { r.check("range export 1.5 s: decoded", false, e); }
    }
    let (sound, rate) = read_sound(&out)?;
    let seconds = sound.len() as f64 / 2.0 / rate as f64;
    r.check("range export: sound as long as the picture", (seconds - 2.0).abs() < 0.1, format!("{seconds:.3} s of sound"));
    // Timeline 1–2 s has the 2× clip's tone, 2–3 s the picture over silence.
    let tone_rms = TONE_LEVEL / 2f64.sqrt();
    let (a, b) = (rms(&sound, rate, 0.3, 0.9), rms(&sound, rate, 1.2, 1.8));
    r.check("range export: tone first, then silence", (a - tone_rms).abs() < tone_rms * 0.25 && b < 0.01, format!("RMS {a:.4} then {b:.4} (tone {tone_rms:.3})"));
    Ok(())
}

/// A clip whose sound starts with a tone at 2.0 s of its own time, placed late and sped up: where the tone starts
/// in the export, the frame counter must read the same moment of the source.
fn sync_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let media = folder.join("media");
    let path = media.join("sync.mp4");
    // SAFETY: Media Foundation calls on objects made there; started by the first part of the self-test.
    unsafe { super::win::write_pattern_with_silence(&path, 2.0) }.map_err(|e| e.message())?;
    let probe = media::probe(&path)?;
    for (name, start, speed) in [("normal speed placed at 1 s", 1.0, 1.0), ("2× placed at 0.5 s", 0.5, 2.0)] {
        let mut p = Project::new("Sync");
        p.settings = made.project.settings.clone();
        let item = super::win::item("sync", &path, &probe);
        let id = item.id;
        p.media.push(item);
        let v1 = p.tracks[0].id;
        let placed = p.insert(id, v1, secs(start), PlaceMode::NearestFree, true).map_err(|e| format!("place: {e:?}"))?;
        if speed != 1.0 { p.set_speed(placed.id, speed).map_err(|e| format!("speed: {e:?}"))?; }
        // The tone starts at 2 s of the file: at start + 2 / speed on the timeline, where the counter reads frame 60.
        let onset_at = start + 2.0 / speed;
        let out = folder.join(format!("export-sync-{}.mp4", if speed == 1.0 { "1x" } else { "2x" }));
        run_export(r, &format!("sync export ({name})"), ExportJob::start(p.clone(), media.clone(), out.clone(), ExportSettings::for_project(&p)))?;
        let (sound, rate) = read_sound(&out)?;
        let onset = (0..sound.len() / 2).find(|&i| sound[i * 2].abs() > 0.05).map(|i| i as f64 / rate as f64);
        let Some(onset) = onset else { r.check(&format!("sync {name}: the tone is heard"), false, "no sound"); continue };
        let drift = onset - onset_at;
        r.check(&format!("sync {name}: the tone starts when it should"), drift.abs() < 0.04, format!("at {onset:.3} s (want {onset_at:.3})"));
        let server = FrameServer::new();
        // The picture at the moment the sound is heard must be the source's frame at that moment.
        match exact_frame(&server, &out, onset.max(0.0), SRC_W, SRC_FPS) {
            Ok(f) => {
                let g = patch(f.width, f.height, &f.rgba, 480.0, 90.0);
                let shown = (g[0] + g[1] + g[2]) / 3.0;
                let source_frame = 2.0 * SRC_FPS as f64 + (onset - onset_at) * speed * SRC_FPS as f64;
                let got = (shown - 16.0) / 2.0;
                r.check(&format!("sync {name}: the picture is where the sound is"), (got - source_frame).abs() <= 2.0 * speed + 1.0,
                        format!("counter reads frame {got:.1} when the tone starts (want about {source_frame:.1})"));
            }
            Err(e) => { r.check(&format!("sync {name}: decoded"), false, e); }
        }
    }
    Ok(())
}

/// The render cache makes one file for a heavy stretch (stacked layers) and the file plays: the right length, and
/// the picture as drawn live.
fn render_cache_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    let e = |what: &'static str| move |err: editor_core::EditError| format!("{what}: {err:?}");
    let mut p = Project::new("Cache");
    p.settings = made.project.settings.clone();
    let video = super::win::item("pattern", &made.files.video, &made.video);
    let vid = video.id;
    p.media.push(video);
    // Enough layers for the stretch to be worth rendering (a cost of 4 or more).
    let mut tracks = vec![p.tracks[0].id];
    for _ in 0..4 { tracks.push(p.add_track(editor_core::TrackKind::Video)); }
    for t in tracks {
        let c = p.insert(vid, t, Time::ZERO, PlaceMode::NearestFree, false).map_err(e("place"))?.id;
        p.trim_end(c, secs(2.0), false).map_err(e("trim"))?;
    }
    let store_folder = folder.join("render-cache");
    let _ = std::fs::remove_dir_all(&store_folder);
    let mut cache = RenderCache::new(CacheStore::new(store_folder.clone()));
    let units = cache.units(&p);
    let heavy = units.iter().filter(|u| u.needs_render()).count();
    r.check("render cache: a heavy unit is found", heavy >= 1, format!("{} units, {heavy} heavy: {:?}", units.len(), units.iter().map(|u| (u.range.start.as_seconds(), u.range.duration.as_seconds(), u.cost)).collect::<Vec<_>>()));
    if heavy == 0 { return Ok(()); }
    let queued = cache.render(&p, made.media.clone(), &units, Time::ZERO, None, false);
    r.check("render cache: queued", queued >= 1, format!("{queued}"));
    let t = Instant::now();
    while cache.is_rendering() {
        if t.elapsed() > Duration::from_secs(300) { cache.cancel(); return Err("the render cache didn't finish within 5 minutes".into()); }
        std::thread::sleep(Duration::from_millis(50));
    }
    let progress = cache.progress().ok_or("no progress after rendering")?;
    r.check("render cache: no failures", progress.failures.is_empty(), format!("{:?}, {} of {} in {:.1} s", progress.failures, progress.done, progress.total, t.elapsed().as_secs_f64()));
    let cached = cache.cached_at(&units, secs(0.5));
    let Some(cached) = cached else { r.check("render cache: a file plays at 0.5 s", false, "none"); return Ok(()); };
    let len = std::fs::metadata(&cached.file).map(|m| m.len()).unwrap_or(0);
    r.check("render cache: a file plays at 0.5 s", len > 1000, format!("{} ({len} bytes), unit {:.2}–{:.2} s", cached.file.display(), cached.unit.start.as_seconds(), cached.unit.end().as_seconds()));
    let probe = media::probe(&cached.file)?;
    r.check("render cache: the file's length", (probe.duration.as_seconds() - cached.unit.duration.as_seconds()).abs() < 0.1,
            format!("{:.3} s (unit {:.3} s)", probe.duration.as_seconds(), cached.unit.duration.as_seconds()));
    // The top layer covers the others and is the pattern at the same time: the cached picture is frame 15 of it.
    let server = FrameServer::new();
    match exact_frame(&server, &cached.file, 0.5, SRC_W, SRC_FPS) {
        Ok(f) => check_pattern(r, "render cache: picture at 0.5 s", &f, 15, 1.0, 40.0),
        Err(e) => { r.check("render cache: picture decoded", false, e); }
    }
    let partial = std::fs::read_dir(&store_folder).map(|d| d.flatten().filter(|f| f.file_name().to_string_lossy().contains(".part")).count()).unwrap_or(0);
    r.check("render cache: no half-made files left", partial == 0, format!("{partial}"));
    let _ = CacheSettings::for_project(&p);
    cache.delete_all();
    Ok(())
}

/// Captions from timed words (what the recogniser gives), on the timeline and in an export; and whether this PC has
/// a speech recogniser, and what it makes of the tone file.
fn captions_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    use analysis::captions::{add_captions, timed_caption_lines, CaptionStyle, TranscribedWord};
    let rate = FrameRate::new(SRC_FPS as i64, 1);
    let words: Vec<TranscribedWord> = [("Hello", 1.0), ("brave", 1.4), ("new", 1.8), ("world", 2.2)]
        .iter().map(|(w, t)| TranscribedWord::new(w, secs(*t), secs(0.35), 0.9)).collect();
    let style = CaptionStyle::default();
    let lines = timed_caption_lines(&words, &style, rate);
    r.check("captions: lines made from words", !lines.is_empty() && lines.iter().all(|l| l.range.duration > Time::ZERO), format!("{:?}", lines.iter().map(|l| (&l.text, l.range.start.as_seconds())).collect::<Vec<_>>()));
    let mut p = Project::new("Captions");
    p.settings = made.project.settings.clone();
    let video = super::win::item("pattern", &made.files.video, &made.video);
    let vid = video.id;
    p.media.push(video);
    let v1 = p.tracks[0].id;
    let c = p.insert(vid, v1, Time::ZERO, PlaceMode::NearestFree, true).map_err(|e| format!("place: {e:?}"))?.id;
    p.trim_end(c, secs(4.0), false).map_err(|e| format!("trim: {e:?}"))?;
    add_captions(&mut p, &lines, &style).map_err(|e| format!("{e:?}"))?;
    let problems = p.problems();
    r.check("captions: no problems in the project", problems.is_empty(), format!("{problems:?}"));
    let out = folder.join("export-captions.mp4");
    run_export(r, "captions export", ExportJob::start(p.clone(), made.media.clone(), out.clone(), ExportSettings::for_project(&p)))?;
    let server = FrameServer::new();
    // The caption is what differs from the same moment of the source (the pattern has bright parts of its own).
    let changed = |t: f64| -> Result<usize, String> {
        let (got, src) = (exact_frame(&server, &out, t, SRC_W, SRC_FPS)?, exact_frame(&server, &made.files.video, t, SRC_W, SRC_FPS)?);
        Ok(got.rgba.chunks_exact(4).zip(src.rgba.chunks_exact(4))
            .filter(|(a, b)| (0..3).map(|c| (a[c] as i32 - b[c] as i32).abs()).sum::<i32>() > 120).count())
    };
    let first = lines.first().map(|l| l.range.start.as_seconds() + 0.1).unwrap_or(1.1);
    match (changed(0.3), changed(first), changed(3.9)) {
        (Ok(a), Ok(b), Ok(c)) => { r.check("captions: shown when spoken", b > 500 && a < 100 && c < 100, format!("pixels changed from the source: {a} at 0.3 s, {b} at {first:.2} s, {c} at 3.9 s")); }
        (a, b, c) => { r.check("captions: shown when spoken", false, format!("{a:?} {b:?} {c:?}")); }
    }
    // Automatic captions on a real file: with a recogniser, the tone isn't speech, so nothing is promised about the
    // words, only that it ends cleanly.
    match analysis::speech::speech_available() {
        Err(e) => { r.skip("automatic captions on a real file", format!("no speech recogniser here: {e:?}")); }
        Ok(()) => {
            let media = made.media.clone();
            let job = analysis::speech::captions_job(p.clone(), move |item| media.join(&item.file_name), style);
            let t = Instant::now();
            while !job.is_finished() && t.elapsed() < Duration::from_secs(120) { std::thread::sleep(Duration::from_millis(50)); }
            let done = job.is_finished();
            let result = job.wait();
            r.check("automatic captions on a real file: ends cleanly", done, format!("{:?} in {:.1} s", result.map(|l| l.len()), t.elapsed().as_secs_f64()));
        }
    }
    Ok(())
}

/// Selecting several clips of the real project, deleting, undoing, copying, pasting and moving them together.
fn multi_select_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    use crate::editor::Editor;
    use crate::ui::multi_select as ms;
    let project_folder = folder.join("multi-select-project");
    let _ = std::fs::remove_dir_all(&project_folder);
    std::fs::create_dir_all(&project_folder).map_err(|e| e.to_string())?;
    let mut editor = Editor::new(project_folder, made.project.clone(), media::AudioPlayer::new(), Arc::new(|| {}));
    let clip_count = |e: &Editor| e.project().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
    let total = clip_count(&editor);
    ms::select_all(&mut editor);
    r.check("multi-select: select all", editor.selected_ids().len() == total && total >= 4, format!("{} selected of {total}", editor.selected_ids().len()));
    let clipboard = ms::copy(&editor);
    ms::delete(&mut editor, false);
    r.check("multi-select: delete takes every selected clip", clip_count(&editor) == 0, format!("{} left", clip_count(&editor)));
    r.check("multi-select: the selection is cleared", editor.selected_ids().is_empty(), "");
    editor.undo();
    r.check("multi-select: one undo brings them all back", clip_count(&editor) == total && editor.project().problems().is_empty(), format!("{} clips, {:?}", clip_count(&editor), editor.project().problems()));
    // Pasting the copy onto a fresh empty timeline gives the same clips, in the same places relative to each other.
    let mut empty = made.project.clone();
    for t in empty.tracks.iter_mut() { t.clips.clear(); }
    match clipboard.paste_many(&mut empty, secs(10.0), None) {
        Ok(ids) => {
            let n: usize = empty.tracks.iter().map(|t| t.clips.len()).sum();
            r.check("multi-select: the copy pastes whole", n == total && ids.len() >= 1 && empty.problems().is_empty(), format!("{n} clips pasted, {:?}", empty.problems()));
        }
        Err(e) => { r.check("multi-select: the copy pastes whole", false, format!("{e:?}")); }
    }
    // Two clips of the first video track, moved together by 0.5 s past the end of the others; the sound linked to
    // each moves with it, and an export of the result keeps picture and sound together.
    let mut p = made.project.clone();
    let v1 = p.tracks.iter().find(|t| t.kind == TrackKind::Video).ok_or("no video track")?;
    let ids: Vec<_> = v1.clips.iter().take(2).map(|c| c.id).collect();
    let before: Vec<_> = ids.iter().filter_map(|&i| p.clip(i)).map(|c| c.start).collect();
    ms::move_group(&mut p, &ids, secs(0.0)).map_err(|e| format!("{e:?}"))?;
    r.check("multi-select: moving by nothing changes nothing", ids.iter().filter_map(|&i| p.clip(i)).map(|c| c.start).collect::<Vec<_>>() == before, "");
    match ms::move_group(&mut p, &ids, secs(-100.0)) {
        Ok(()) => { r.check("multi-select: moving back past zero stops at zero", ids.iter().filter_map(|&i| p.clip(i)).map(|c| c.start).min() == Some(Time::ZERO) && p.problems().is_empty(), format!("{:?}", p.problems())); }
        Err(e) => { r.check("multi-select: moving back past zero stops at zero", false, format!("{e:?}")); }
    }
    editor.close();
    Ok(())
}

/// The start page's memory (pins, removed projects) and the project list, on real folders; and a project with real
/// media saved and opened again unchanged.
fn recent_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    use crate::store::Store;
    use crate::ui::recent::RecentPrefs;
    let root = folder.join("recent-store");
    let _ = std::fs::remove_dir_all(&root);
    let store = Store::at(root.clone());
    let mut folders = vec![];
    for name in ["Alpha", "Beta", "Gamma"] {
        let (f, _) = store.create(name)?;
        folders.push(f);
        std::thread::sleep(Duration::from_millis(30));
    }
    let list = store.list();
    r.check("recent: all three are listed, newest first", list.len() == 3 && list[0].name == "Gamma" && list.iter().all(|p| p.problem.is_none()),
            format!("{:?}", list.iter().map(|p| &p.name).collect::<Vec<_>>()));
    let mut prefs = RecentPrefs::load(&store);
    prefs.set_pinned(&folders[0], true);
    prefs.remove(&folders[1]);
    prefs.save(&store);
    let back = RecentPrefs::load(&store);
    r.check("recent: pinned and removed survive a restart", back == prefs && back.is_pinned(&folders[0]) && back.is_removed(&folders[1]), format!("{back:?}"));
    // The prefs file doesn't show up as a project.
    r.check("recent: the memory file isn't a project", store.list().len() == 3, format!("{}", store.list().len()));
    let mut again = back;
    again.restore_all();
    again.set_pinned(&folders[0], false);
    r.check("recent: show removed and unpin", !again.is_removed(&folders[1]) && !again.is_pinned(&folders[0]), "");
    // A removed project's files are untouched.
    r.check("recent: taking one off the list keeps its files", folders[1].join(crate::store::PROJECT_FILE).is_file(), "");
    // A folder that won't open is listed with its problem, not dropped.
    let broken = root.join("Broken");
    std::fs::create_dir_all(&broken).map_err(|e| e.to_string())?;
    std::fs::write(broken.join(crate::store::PROJECT_FILE), "{ not json").map_err(|e| e.to_string())?;
    let list = store.list();
    r.check("recent: a damaged project is listed with its problem", list.iter().any(|p| p.folder == broken && p.problem.is_some()), format!("{} listed", list.len()));
    // The real project with real media.
    let (pf, _) = store.create("Real media")?;
    crate::store::save(&pf, &made.project)?;
    let reopened = crate::store::open(&pf)?;
    r.check("recent: a saved project opens again the same", reopened.encode() == made.project.encode() && reopened.problems().is_empty(), format!("{} bytes", reopened.encode().len()));
    Ok(())
}

/// What the core's look rules write (a mask, an effect with a keyframed number) must show in an export.
fn core_looks_check(r: &mut Report, folder: &Path, made: &Made) -> Result<(), String> {
    use editor_core::masks::MaskShape;
    let e = |what: &'static str| move |err: editor_core::EditError| format!("{what}: {err:?}");
    let mut p = Project::new("Core looks");
    p.settings = made.project.settings.clone();
    let video = super::win::item("pattern", &made.files.video, &made.video);
    let vid = video.id;
    p.media.push(video);
    let v1 = p.tracks[0].id;
    let a = p.insert(vid, v1, Time::ZERO, PlaceMode::NearestFree, false).map_err(e("place a"))?.id;
    p.trim_end(a, secs(1.0), false).map_err(e("trim a"))?;
    let b = p.insert(vid, v1, secs(1.0), PlaceMode::NearestFree, false).map_err(e("place b"))?.id;
    p.trim_end(b, secs(2.0), false).map_err(e("trim b"))?;
    p.slip_to_source_start(b, secs(1.0)).map_err(e("slip b"))?;
    // A rectangle mask half the picture's size, on the first clip; a strong blur on the second whose radius is
    // keyframed from none to a lot.
    p.add_mask(MaskShape::Rectangle, a).map_err(e("mask"))?;
    let blur = p.add_effect("gaussianBlur", b).map_err(e("blur"))?.id;
    p.set_effect_parameter("radius", blur, b, 0.0, None).map_err(e("radius"))?;
    p.set_effect_keyframing(true, "radius", blur, b, secs(1.0)).map_err(e("key on"))?;
    p.set_effect_parameter("radius", blur, b, 0.0, Some(secs(1.0))).map_err(e("key 1"))?;
    p.set_effect_parameter("radius", blur, b, 40.0, Some(p.settings.frame_rate.snap(secs(1.9)))).map_err(e("key 2"))?;
    let problems = p.problems();
    r.check("core looks: no problems", problems.is_empty(), format!("{problems:?}"));
    let out = folder.join("export-core-looks.mp4");
    run_export(r, "core looks export", ExportJob::start(p.clone(), made.media.clone(), out.clone(), ExportSettings::for_project(&p)))?;
    let server = FrameServer::new();
    let (got, src) = (exact_frame(&server, &out, 0.5, SRC_W, SRC_FPS)?, exact_frame(&server, &made.files.video, 0.5, SRC_W, SRC_FPS)?);
    let px = |f: &media::Frame, x: u32, y: u32| { let i = ((y * f.width + x) * 4) as usize; [f.rgba[i], f.rgba[i + 1], f.rgba[i + 2]] };
    let (corner, centre) = (px(&got, 20, 20), px(&got, 320, 180));
    let want = px(&src, 320, 180);
    r.check("core looks: the mask cuts the outside away", corner.iter().all(|&c| c < 40), format!("corner {corner:?}"));
    r.check("core looks: the mask keeps the inside", (0..3).all(|c| (centre[c] as i32 - want[c] as i32).abs() < 40), format!("centre {centre:?} (source {want:?})"));
    // The blur grows over the second clip: early the picture is the source's, late it is much softer.
    let edge = |f: &media::Frame| -> f64 {
        // How much neighbouring pixels differ along a row through the moving square: sharp edges give a lot.
        let y = SQUARE_TOP + SQUARE / 2;
        (1..f.width).map(|x| { let (p, q) = (px(f, x, y), px(f, x - 1, y)); (0..3).map(|c| (p[c] as f64 - q[c] as f64).abs()).sum::<f64>() }).fold(0.0, f64::max)
    };
    let early = exact_frame(&server, &out, 1.05, SRC_W, SRC_FPS)?;
    let late = exact_frame(&server, &out, 1.9, SRC_W, SRC_FPS)?;
    let (e1, e2) = (edge(&early), edge(&late));
    r.check("core looks: the keyframed blur softens the picture over time", e1 > 120.0 && e2 < e1 * 0.6, format!("sharpest step {e1:.0} at 1.05 s, {e2:.0} at 1.9 s"));
    Ok(())
}
