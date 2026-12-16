//! Smart rendering: when every frame of the export is a stretch of a video file shown exactly as it is (no look,
//! no placing, no speed, no transition, nothing over or under it) at the export's size, frame rate and codec, the
//! file's compressed pictures are copied into the export instead of being decoded and encoded again: much faster,
//! and the pictures are the very same. The sound is mixed and encoded as always.
//!
//! This part decides from the project whether the export can be copied (`segments`). Whether each stretch begins
//! on a key frame, and whether the files' streams can be joined, needs the files: windows_smart.rs checks that,
//! and copies. Anything that doesn't qualify is exported the usual way.

#![cfg_attr(not(windows), allow(dead_code))]

use super::{ExportSettings, Codec, EncodeOptions};
use super::options::{ColourTags, VideoSound};
use crate::render::{look::BlendMode, ClipLook};
use editor_core::{Clip, ClipTransform, Id, MediaKind, Project, Time, TimeRange, TrackKind};
use std::path::{Path, PathBuf};

/// A stretch of a file copied as it is.
#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    pub path: PathBuf,
    pub media_id: Id,
    /// The stretch of the file.
    pub source: TimeRange,
    /// Where it starts in the export (0 is the export's first frame).
    pub at: Time,
}

/// Why an export can't be copied, in words for the log (it is then exported the usual way).
pub type NotCopied = String;

/// Whether a clip shows its file's pictures exactly as they are.
fn untouched(clip: &Clip) -> Result<(), NotCopied> {
    let fail = |why: &str| Err(why.to_string());
    if clip.speed != 1.0 || clip.is_remapped() { return fail("a clip's speed is changed"); }
    if clip.opacity != 1.0 || clip.fade_in > Time::ZERO || clip.fade_out > Time::ZERO { return fail("a clip fades or is see-through"); }
    if clip.transition_in.is_some() { return fail("there is a transition"); }
    if clip.title.is_some() || clip.graphic.is_some() { return fail("there is a title"); }
    if clip.transform != ClipTransform::default() { return fail("a clip is moved, scaled or turned"); }
    if clip.keyframes.as_object().is_some_and(|k| k.values().any(|v| v.as_array().is_some_and(|a| !a.is_empty()))) {
        return fail("a clip is animated");
    }
    if clip.stabilization.is_some() { return fail("a clip is stabilised"); }
    let look = ClipLook::read(clip);
    if !crate::render::changes_nothing(&look) || look.blend != BlendMode::Normal { return fail("a clip has a look or effect"); }
    Ok(())
}

/// The stretches to copy, in order, when the whole export can be copied; why not otherwise. `options` are the
/// export's own: anything drawn into the picture (a burned-in timecode, captions) or a different form of picture
/// (10 bits, HDR) needs encoding.
pub fn segments(project: &Project, folder: &Path, settings: &ExportSettings, options: &EncodeOptions) -> Result<Vec<Segment>, NotCopied> {
    if options.burn_timecode { return Err("the timecode is burned in".into()); }
    if options.ten_bit || options.colour != ColourTags::REC709 { return Err("the export is 10-bit or HDR".into()); }
    if settings.codec == Codec::Av1 { return Err("AV1 is always encoded".into()); }
    if matches!(options.sound, VideoSound::Off) { return Err("an export without sound is encoded the usual way".into()); }
    let range = settings.resolved_range(project).ok_or("the export is empty")?;
    if settings.frame_rate != project.settings.frame_rate { return Err("the export's frame rate isn't the project's".into()); }
    let shown = |t: &editor_core::Track| t.kind == TrackKind::Video && !t.hidden
        && !(editor_core::subtitles::is_captions(t) && !options.captions);
    let mut clips: Vec<(&Clip, usize)> = vec![];
    for (ti, track) in project.tracks.iter().enumerate().filter(|(_, t)| shown(t)) {
        for clip in &track.clips {
            if clip.end() > range.start && clip.start < range.end() { clips.push((clip, ti)); }
        }
    }
    if clips.is_empty() { return Err("there are no pictures".into()); }
    // One track: anything on another shown track would be drawn over or under.
    if clips.iter().any(|(_, t)| *t != clips[0].1) { return Err("more than one track shows pictures".into()); }
    clips.sort_by_key(|(c, _)| c.start);
    let mut out = vec![];
    let mut at = range.start;
    for (clip, _) in clips {
        // No gaps (black needs encoding), and the export starts on a clip.
        if clip.start > at { return Err("there is a gap".into()); }
        untouched(clip)?;
        let item = project.media_item(clip.media_id).ok_or("a clip's media is missing")?;
        if item.kind != MediaKind::Video { return Err("a picture or title is shown".into()); }
        if (item.width, item.height) != (settings.width as i64, settings.height as i64) {
            return Err(format!("{} isn't the export's size", item.name));
        }
        if item.frame_rate != Some(settings.frame_rate) { return Err(format!("{} isn't the export's frame rate", item.name)); }
        let end = clip.end().min(range.end());
        let source_start = clip.source_time(at);
        out.push(Segment { path: folder.join(&item.file_name), media_id: item.id, source: TimeRange::new(source_start, end - at),
                           at: at - range.start });
        at = end;
    }
    if at < range.end() { return Err("there is a gap".into()); }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{FrameRate, MediaItem, Transition, TransitionKind};

    fn s(x: f64) -> Time { Time::seconds(x) }

    fn project() -> Project {
        let mut p = Project::new("T");
        p.settings.width = 640;
        p.settings.height = 360;
        p.settings.frame_rate = FrameRate::FPS30;
        let item = MediaItem { id: Default::default(), name: "a".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
            duration: s(10.0), width: 640, height: 360, frame_rate: Some(FrameRate::FPS30), has_audio: true, extra: Default::default() };
        let mut a = Clip::new(item.id, s(0.0), s(2.0));
        a.source_start = s(4.0);
        let mut b = Clip::new(item.id, s(2.0), s(3.0));
        b.source_start = s(0.0);
        p.tracks[0].clips = vec![a, b];
        p.media.push(item);
        p
    }

    fn plan(p: &Project) -> Result<Vec<Segment>, NotCopied> {
        segments(p, Path::new("m"), &ExportSettings::for_project(p), &EncodeOptions::default())
    }

    #[test]
    fn untouched_cuts_are_copied_in_order() {
        let p = project();
        let segs = plan(&p).unwrap();
        assert_eq!(segs.len(), 2);
        assert_eq!((segs[0].source, segs[0].at), (TimeRange::new(s(4.0), s(2.0)), Time::ZERO));
        assert_eq!((segs[1].source, segs[1].at), (TimeRange::new(s(0.0), s(3.0)), s(2.0)));
        assert_eq!(segs[0].path, Path::new("m/a.mp4"));
        // A part of the timeline: the stretches cut to it.
        let mut settings = ExportSettings::for_project(&p);
        settings.range = Some(TimeRange::new(s(1.0), s(2.0)));
        let segs = segments(&p, Path::new("m"), &settings, &EncodeOptions::default()).unwrap();
        assert_eq!((segs[0].source, segs[0].at), (TimeRange::new(s(5.0), s(1.0)), Time::ZERO));
        assert_eq!((segs[1].source, segs[1].at), (TimeRange::new(s(0.0), s(1.0)), s(1.0)));
    }

    #[test]
    fn anything_changed_is_encoded() {
        type Change = Box<dyn Fn(&mut Project)>;
        let changed: Vec<Change> = vec![
            Box::new(|p| p.tracks[0].clips[0].speed = 2.0),
            Box::new(|p| p.tracks[0].clips[1].reversed = true),
            Box::new(|p| p.tracks[0].clips[0].opacity = 0.5),
            Box::new(|p| p.tracks[0].clips[0].fade_in = s(0.5)),
            Box::new(|p| p.tracks[0].clips[0].transform.scale = 1.2),
            Box::new(|p| p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(0.5)))),
            Box::new(|p| p.tracks[0].clips[0].effects.push(serde_json::json!({"kind": "invert"}))),
            Box::new(|p| p.tracks[0].clips[0].color = serde_json::json!({"exposure": 1})),
            Box::new(|p| p.tracks[0].clips[0].blend_mode = serde_json::json!("screen")),
            Box::new(|p| p.tracks[0].clips[1].start = s(2.5)),
            Box::new(|p| p.media[0].width = 1280),
            Box::new(|p| p.media[0].frame_rate = Some(FrameRate::FPS25)),
            Box::new(|p| { let v2 = p.add_track(TrackKind::Video); let t = p.tracks.iter().position(|t| t.id == v2).unwrap();
                           let id = p.media[0].id; p.tracks[t].clips.push(Clip::new(id, s(0.0), s(1.0))); }),
        ];
        for (i, change) in changed.iter().enumerate() {
            let mut p = project();
            change(&mut p);
            assert!(plan(&p).is_err(), "change {i} still copied");
        }
        // Export options that change the picture.
        let p = project();
        let settings = ExportSettings::for_project(&p);
        for options in [EncodeOptions { burn_timecode: true, ..Default::default() }, EncodeOptions { ten_bit: true, ..Default::default() },
                        EncodeOptions { sound: VideoSound::Off, ..Default::default() }] {
            assert!(segments(&p, Path::new("m"), &settings, &options).is_err());
        }
        assert!(segments(&p, Path::new("m"), &ExportSettings { codec: Codec::Av1, ..settings }, &EncodeOptions::default()).is_err());
        // A hidden track with clips doesn't count.
        let mut p = project();
        let v2 = p.add_track(TrackKind::Video);
        let t = p.tracks.iter().position(|t| t.id == v2).unwrap();
        let id = p.media[0].id;
        p.tracks[t].clips.push(Clip::new(id, s(0.0), s(1.0)));
        p.tracks[t].hidden = true;
        assert!(plan(&p).is_ok());
    }
}
