//! Smart rendering: where the export shows a stretch of a video file exactly as it is (no look, no placing, no
//! speed, no transition, nothing over or under it) at the export's size, frame rate and codec, the file's compressed
//! pictures are copied into the export instead of being decoded and encoded again: much faster, and those pictures
//! are the very same. Only the rest (titles, changed clips, gaps, the pictures between a cut and the next key frame)
//! is encoded, and the two are joined in one stream. The sound is mixed and encoded as always.
//!
//! This part decides from the project which stretches could be copied (`parts`), and given the files' key frames,
//! which are (`fit`): a copy starts and ends on a key frame. Reading the files, and the joining, is
//! windows_smart.rs's. Anything that doesn't qualify is exported the usual way.

#![cfg_attr(not(windows), allow(dead_code))]

use super::{ExportSettings, Codec, EncodeOptions};
use super::options::{ColourTags, VideoSound};
use crate::render::{look::BlendMode, ClipLook};
use editor_core::{Clip, ClipTransform, FrameRate, Id, MediaKind, Project, Time, TimeRange, TrackKind};
use std::collections::BTreeSet;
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

/// A piece of the export, in order.
#[derive(Clone, Debug, PartialEq)]
pub enum Part {
    Copy(Segment),
    /// Drawn and encoded: `range` on the timeline, starting at `at` in the export.
    Encode { range: TimeRange, at: Time },
}

impl Part {
    pub fn duration(&self) -> Time { match self { Part::Copy(s) => s.source.duration, Part::Encode { range, .. } => range.duration } }
}

/// Why an export can't be copied, in words for the log (it is then exported the usual way).
pub type NotCopied = String;

/// The shortest stretch worth copying: a shorter one is encoded with what is around it.
pub const MIN_COPY: Time = Time(Time::PER_SECOND);

/// Whether a clip shows its file's pictures exactly as they are (a transition is dealt with apart: only its
/// window is drawn).
fn untouched(clip: &Clip) -> Result<(), NotCopied> {
    let fail = |why: &str| Err(why.to_string());
    if clip.speed != 1.0 || clip.is_remapped() { return fail("a clip's speed is changed"); }
    if clip.opacity != 1.0 || clip.fade_in > Time::ZERO || clip.fade_out > Time::ZERO { return fail("a clip fades or is see-through"); }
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

/// What stops the whole export being copied, whatever is on the timeline: anything drawn over every picture (a
/// burned-in timecode) or a different form of picture (10 bits, HDR, AV1, another frame rate).
fn whole_export(project: &Project, settings: &ExportSettings, options: &EncodeOptions) -> Result<TimeRange, NotCopied> {
    if options.burn_timecode { return Err("the timecode is burned in".into()); }
    // A bitrate asked for (a size target, a platform's limit) is for the new file: copying keeps the source's own.
    if matches!(options.bitrate, super::options::VideoBitrate::Mbps(_)) { return Err("a bitrate was asked for".into()); }
    if options.ten_bit || options.colour != ColourTags::REC709 { return Err("the export is 10-bit or HDR".into()); }
    if settings.codec == Codec::Av1 { return Err("AV1 is always encoded".into()); }
    if matches!(options.sound, VideoSound::Off) { return Err("an export without sound is encoded the usual way".into()); }
    if settings.frame_rate != project.settings.frame_rate { return Err("the export's frame rate isn't the project's".into()); }
    settings.resolved_range(project).ok_or_else(|| "the export is empty".into())
}

/// The export cut into stretches that could be copied (one untouched clip of a video file at the export's size and
/// rate on screen, and nothing else) and stretches to encode, in order, without holes. Err when nothing could be.
pub fn parts(project: &Project, folder: &Path, settings: &ExportSettings, options: &EncodeOptions) -> Result<Vec<Part>, NotCopied> {
    let range = whole_export(project, settings, options)?;
    let shown = |t: &editor_core::Track| t.kind == TrackKind::Video && !t.hidden
        && !(editor_core::subtitles::is_captions(t) && !options.captions);
    let mut clips: Vec<&Clip> = vec![];
    // Transitions are drawn around their cut: never copied there.
    let mut drawn: Vec<TimeRange> = vec![];
    for track in project.tracks.iter().filter(|t| shown(t)) {
        for clip in &track.clips {
            // A switched-off clip shows nothing: its stretch is encoded (black), never copied from its file.
            if clip.end() > range.start && clip.start < range.end() {
                if clip.enabled { clips.push(clip); } else { drawn.push(clip.range()); }
            }
            if let Some(tr) = clip.transition_in {
                drawn.push(TimeRange::new(clip.start - tr.duration, Time(tr.duration.0 * 2)));
            }
        }
    }
    let mut cuts: BTreeSet<Time> = [range.start, range.end()].into_iter().collect();
    let inside = |t: Time| t.max(range.start).min(range.end());
    for c in &clips { cuts.insert(inside(c.start)); cuts.insert(inside(c.end())); }
    for d in &drawn { cuts.insert(inside(d.start)); cuts.insert(inside(d.end())); }
    let cuts: Vec<Time> = cuts.into_iter().collect();
    let mut out: Vec<Part> = vec![];
    let mut why_not = None;
    for w in cuts.windows(2) {
        let (a, b) = (w[0], w[1]);
        if b <= a { continue; }
        let on: Vec<&&Clip> = clips.iter().filter(|c| c.start <= a && c.end() > a).collect();
        let copy = (|| -> Result<Segment, NotCopied> {
            let [clip] = on.as_slice() else {
                return Err(if on.is_empty() { "there is a gap" } else { "more than one track shows pictures" }.into());
            };
            if drawn.iter().any(|d| d.start < b && d.end() > a) { return Err("there is a transition".into()); }
            untouched(clip)?;
            let item = project.media_item(clip.media_id).ok_or("a clip's media is missing")?;
            if item.kind != MediaKind::Video { return Err("a picture or title is shown".into()); }
            if (item.width, item.height) != (settings.width as i64, settings.height as i64) {
                return Err(format!("{} isn't the export's size", item.name));
            }
            if item.frame_rate != Some(settings.frame_rate) { return Err(format!("{} isn't the export's frame rate", item.name)); }
            Ok(Segment { path: folder.join(&item.file_name), media_id: item.id, source: TimeRange::new(clip.source_time(a), b - a),
                         at: a - range.start })
        })();
        let part = match copy {
            Ok(seg) => Part::Copy(seg),
            Err(why) => {
                why_not.get_or_insert(why);
                Part::Encode { range: TimeRange::new(a, b - a), at: a - range.start }
            }
        };
        push(&mut out, part);
    }
    if !out.iter().any(|p| matches!(p, Part::Copy(_))) { return Err(why_not.unwrap_or_else(|| "nothing to copy".into())); }
    Ok(out)
}

/// Adds a part, joining it to the one before when they run on (encoded after encoded, or the same file going on).
fn push(out: &mut Vec<Part>, part: Part) {
    match (out.last_mut(), &part) {
        (Some(Part::Encode { range, .. }), Part::Encode { range: r, .. }) if range.end() == r.start => {
            range.duration += r.duration;
        }
        (Some(Part::Copy(s)), Part::Copy(n)) if s.path == n.path && s.source.end() == n.source.start && s.at + s.source.duration == n.at => {
            s.source.duration += n.source.duration;
        }
        _ => out.push(part),
    }
}

/// A file's key frames (in its own time) and its length.
pub struct KeyFrames { pub times: Vec<Time>, pub length: Time }

/// The parts with each copy cut down to start and end on its file's key frames (or the file's end); the pictures
/// before the first and after the last are encoded, as is a copy that would be shorter than `MIN_COPY`.
/// `range_start` is where the export starts on the timeline.
pub fn fit(parts: Vec<Part>, range_start: Time, rate: FrameRate, keys: &mut dyn FnMut(&Path) -> Result<KeyFrames, NotCopied>)
           -> Result<Vec<Part>, NotCopied> {
    let half = Time(rate.frame().0 / 2);
    let mut out = vec![];
    for part in parts {
        let Part::Copy(seg) = part else { push(&mut out, part); continue };
        let k = keys(&seg.path)?;
        let (s, e) = (seg.source.start, seg.source.end());
        let first = k.times.iter().copied().find(|&t| t >= s - half);
        let last = if e >= k.length - half { Some(e) } else { k.times.iter().copied().rev().find(|&t| t <= e + half) };
        let encode = |from: Time, to: Time| Part::Encode { range: TimeRange::new(range_start + seg.at + from, to - from), at: seg.at + from };
        let length = seg.source.duration;
        match (first, last) {
            (Some(k1), Some(k2)) => {
                // Where they fall in the stretch, on its frames (a key frame is on one of the file's frames).
                let off1 = rate.snap(k1 - s).max(Time::ZERO).min(length);
                let off2 = rate.snap(k2 - s).max(Time::ZERO).min(length);
                if off2 - off1 < MIN_COPY {
                    push(&mut out, encode(Time::ZERO, length));
                    continue;
                }
                if off1 > Time::ZERO { push(&mut out, encode(Time::ZERO, off1)); }
                push(&mut out, Part::Copy(Segment { source: TimeRange::new(s + off1, off2 - off1), at: seg.at + off1, ..seg.clone() }));
                if off2 < length { push(&mut out, encode(off2, length)); }
            }
            _ => push(&mut out, encode(Time::ZERO, length)),
        }
    }
    if !out.iter().any(|p| matches!(p, Part::Copy(_))) { return Err("no stretch runs from key frame to key frame".into()); }
    Ok(out)
}

/// The parameter sets in a stream's description (`MF_MT_MPEG_SEQUENCE_HEADER`): start-code separated (Annex B,
/// what Media Foundation gives), or an MP4 record (avcC for H.264, hvcC for HEVC; both begin with version 1).
pub fn parameter_sets(header: &[u8], hevc: bool) -> Vec<&[u8]> {
    if header.first() != Some(&1) { return annex_b_units(header); }
    let mut out = vec![];
    let unit = |at: usize| -> Option<(&[u8], usize)> {
        let len = header.get(at..at + 2).map(|b| u16::from_be_bytes([b[0], b[1]]) as usize)?;
        Some((header.get(at + 2..at + 2 + len)?, at + 2 + len))
    };
    if hevc {
        // hvcC: 22 bytes of profile and such, the number of arrays, then each array: its unit type, how many
        // units, and each unit with its length.
        let Some(&arrays) = header.get(22) else { return out };
        let mut at = 23;
        for _ in 0..arrays {
            let Some(n) = header.get(at + 1..at + 3).map(|b| u16::from_be_bytes([b[0], b[1]])) else { return out };
            at += 3;
            for _ in 0..n {
                let Some((u, next)) = unit(at) else { return out };
                out.push(u);
                at = next;
            }
        }
    } else {
        // avcC: version, profile, compatibility, level, length size, then the SPSs and the PPSs, each with its length.
        let mut at = 5;
        for count_mask in [0x1f, 0xff] {
            let Some(&n) = header.get(at) else { return out };
            at += 1;
            for _ in 0..(n & count_mask) {
                let Some((u, next)) = unit(at) else { return out };
                out.push(u);
                at = next;
            }
        }
    }
    out
}

/// The units of a start-code separated stream.
fn annex_b_units(data: &[u8]) -> Vec<&[u8]> {
    let mut starts = vec![];
    let mut i = 0;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            starts.push(i + 3);
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut out = vec![];
    for (k, &s) in starts.iter().enumerate() {
        let mut e = starts.get(k + 1).map_or(data.len(), |&n| n - 3);
        // A four-byte start code's leading zero belongs to it, not to the unit before.
        while e > s && data[e - 1] == 0 && k + 1 < starts.len() { e -= 1; }
        if e > s { out.push(&data[s..e]); }
    }
    out
}

/// `units` written the way `sample` is: after start codes when it has them, else each after its length in four
/// bytes (as stored in MP4). Put before a key frame joined from another stream, so players get its parameter sets.
pub fn framed_like(sample: &[u8], units: &[&[u8]]) -> Vec<u8> {
    let annex_b = sample.starts_with(&[0, 0, 0, 1]) || sample.starts_with(&[0, 0, 1]);
    let mut out = vec![];
    for u in units {
        if annex_b { out.extend_from_slice(&[0, 0, 0, 1]); } else { out.extend_from_slice(&(u.len() as u32).to_be_bytes()); }
        out.extend_from_slice(u);
    }
    out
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

    fn plan(p: &Project) -> Result<Vec<Part>, NotCopied> {
        parts(p, Path::new("m"), &ExportSettings::for_project(p), &EncodeOptions::default())
    }

    fn copies(parts: &[Part]) -> Vec<(TimeRange, Time)> {
        parts.iter().filter_map(|p| match p { Part::Copy(s) => Some((s.source, s.at)), _ => None }).collect()
    }

    fn encoded(parts: &[Part]) -> Vec<(TimeRange, Time)> {
        parts.iter().filter_map(|p| match p { Part::Encode { range, at } => Some((*range, *at)), _ => None }).collect()
    }

    #[test]
    fn untouched_cuts_are_copied_in_order() {
        let p = project();
        let parts = plan(&p).unwrap();
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(4.0), s(2.0)), Time::ZERO), (TimeRange::new(s(0.0), s(3.0)), s(2.0))]);
        assert!(encoded(&parts).is_empty());
        let Part::Copy(first) = &parts[0] else { panic!() };
        assert_eq!(first.path, Path::new("m/a.mp4"));
        // A part of the timeline: the stretches cut to it.
        let mut settings = ExportSettings::for_project(&p);
        settings.range = Some(TimeRange::new(s(1.0), s(2.0)));
        let parts = super::parts(&p, Path::new("m"), &settings, &EncodeOptions::default()).unwrap();
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(5.0), s(1.0)), Time::ZERO), (TimeRange::new(s(0.0), s(1.0)), s(1.0))]);
    }

    #[test]
    fn only_what_is_changed_is_encoded() {
        // Clip 0 is 0–2 s on the timeline, clip 1 is 2–5 s.
        type Change = Box<dyn Fn(&mut Project)>;
        let first: Vec<Change> = vec![
            Box::new(|p| p.tracks[0].clips[0].speed = 2.0),
            Box::new(|p| p.tracks[0].clips[0].reversed = true),
            Box::new(|p| p.tracks[0].clips[0].opacity = 0.5),
            Box::new(|p| p.tracks[0].clips[0].fade_in = s(0.5)),
            Box::new(|p| p.tracks[0].clips[0].transform.scale = 1.2),
            Box::new(|p| p.tracks[0].clips[0].effects.push(serde_json::json!({"kind": "invert"}))),
            Box::new(|p| p.tracks[0].clips[0].color = serde_json::json!({"exposure": 1})),
            Box::new(|p| p.tracks[0].clips[0].blend_mode = serde_json::json!("screen")),
        ];
        for (i, change) in first.iter().enumerate() {
            let mut p = project();
            change(&mut p);
            let parts = plan(&p).unwrap();
            assert_eq!(encoded(&parts), vec![(TimeRange::new(s(0.0), s(2.0)), Time::ZERO)], "change {i}");
            assert_eq!(copies(&parts), vec![(TimeRange::new(s(0.0), s(3.0)), s(2.0))], "change {i}");
        }
        // A transition: drawn around its cut, both sides copied.
        let mut p = project();
        p.tracks[0].clips[1].transition_in = Some(Transition::new(TransitionKind::CrossDissolve, s(0.5)));
        let parts = plan(&p).unwrap();
        assert_eq!(encoded(&parts), vec![(TimeRange::new(s(1.5), s(1.0)), s(1.5))]);
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(4.0), s(1.5)), Time::ZERO), (TimeRange::new(s(0.5), s(2.5)), s(2.5))]);
        // A gap (black), and a picture on another track over part of a clip.
        let mut p = project();
        p.tracks[0].clips[1].start = s(2.5);
        assert_eq!(encoded(&plan(&p).unwrap()), vec![(TimeRange::new(s(2.0), s(0.5)), s(2.0))]);
        let mut p = project();
        let v2 = p.add_track(TrackKind::Video);
        let t = p.tracks.iter().position(|t| t.id == v2).unwrap();
        let id = p.media[0].id;
        p.tracks[t].clips.push(Clip::new(id, s(3.0), s(1.0)));
        let parts = plan(&p).unwrap();
        assert_eq!(encoded(&parts), vec![(TimeRange::new(s(3.0), s(1.0)), s(3.0))]);
        assert_eq!(copies(&parts).len(), 3);
        // Not the export's size or rate: nothing copied.
        for change in [Box::new(|p: &mut Project| p.media[0].width = 1280) as Change, Box::new(|p| p.media[0].frame_rate = Some(FrameRate::FPS25))] {
            let mut p = project();
            change(&mut p);
            assert!(plan(&p).is_err());
        }
        // Export options that change every picture.
        let p = project();
        let settings = ExportSettings::for_project(&p);
        for options in [EncodeOptions { burn_timecode: true, ..Default::default() }, EncodeOptions { ten_bit: true, ..Default::default() },
                        EncodeOptions { sound: VideoSound::Off, ..Default::default() }] {
            assert!(super::parts(&p, Path::new("m"), &settings, &options).is_err());
        }
        assert!(super::parts(&p, Path::new("m"), &ExportSettings { codec: Codec::Av1, ..settings }, &EncodeOptions::default()).is_err());
        // A hidden track with clips doesn't count.
        let mut p = project();
        let v2 = p.add_track(TrackKind::Video);
        let t = p.tracks.iter().position(|t| t.id == v2).unwrap();
        let id = p.media[0].id;
        p.tracks[t].clips.push(Clip::new(id, s(0.0), s(1.0)));
        p.tracks[t].hidden = true;
        assert!(encoded(&plan(&p).unwrap()).is_empty());
    }

    #[test]
    fn copies_start_and_end_on_key_frames() {
        let rate = FrameRate::FPS30;
        let seg = |source: TimeRange, at: Time| Part::Copy(Segment { path: "a.mp4".into(), media_id: Default::default(), source, at });
        let mut keys = |_: &Path| Ok(KeyFrames { times: vec![s(0.0), s(2.0), s(4.0), s(6.0)], length: s(7.0) });
        // 1–5 s of the file at 10 s on the timeline: 1–2 and 4–5 encoded, 2–4 copied.
        let parts = fit(vec![seg(TimeRange::new(s(1.0), s(4.0)), Time::ZERO)], s(10.0), rate, &mut keys).unwrap();
        assert_eq!(encoded(&parts), vec![(TimeRange::new(s(10.0), s(1.0)), Time::ZERO), (TimeRange::new(s(13.0), s(1.0)), s(3.0))]);
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(2.0), s(2.0)), s(1.0))]);
        // Running to the file's end: copied to it.
        let parts = fit(vec![seg(TimeRange::new(s(4.0), s(3.0)), Time::ZERO)], Time::ZERO, rate, &mut keys).unwrap();
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(4.0), s(3.0)), Time::ZERO)]);
        // Less than MIN_COPY between key frames: encoded, joined to the encoded part after it.
        let parts = fit(vec![seg(TimeRange::new(s(1.5), s(1.0)), Time::ZERO),
                             Part::Encode { range: TimeRange::new(s(1.0), s(1.0)), at: s(1.0) },
                             seg(TimeRange::new(s(4.0), s(2.0)), s(2.0))], Time::ZERO, rate, &mut keys).unwrap();
        assert_eq!(encoded(&parts), vec![(TimeRange::new(s(0.0), s(2.0)), Time::ZERO)]);
        assert_eq!(copies(&parts), vec![(TimeRange::new(s(4.0), s(2.0)), s(2.0))]);
        // Nothing lines up: no smart rendering at all.
        assert!(fit(vec![seg(TimeRange::new(s(2.5), s(1.0)), Time::ZERO)], Time::ZERO, rate, &mut keys).is_err());
    }

    #[test]
    fn parameter_sets_are_put_before_a_joined_key_frame_the_way_its_samples_are_written() {
        let sps: &[u8] = &[0x67, 0x64, 0x00, 0x1f, 0x8c];
        let pps: &[u8] = &[0x68, 0xeb, 0xe3];
        let annex_b = [&[0u8, 0, 0, 1][..], sps, &[0, 0, 1], pps].concat();
        assert_eq!(parameter_sets(&annex_b, false), vec![sps, pps]);
        let avcc = [&[1u8, 0x64, 0x00, 0x1f, 0xff, 0xe1, 0, 5][..], sps, &[1, 0, 3], pps].concat();
        assert_eq!(parameter_sets(&avcc, false), vec![sps, pps]);
        // Start codes before a start-coded sample; lengths before a length-prefixed one.
        assert_eq!(framed_like(&[0, 0, 0, 1, 0x65], &[sps, pps]), [&[0u8, 0, 0, 1][..], sps, &[0, 0, 0, 1], pps].concat());
        assert_eq!(framed_like(&[0, 0, 0, 9, 0x65], &[sps]), [&[0u8, 0, 0, 5][..], sps].concat());
        assert!(parameter_sets(&[], false).is_empty());
        // HEVC: an hvcC record with its VPS, SPS and PPS arrays.
        let (vps, hsps, hpps): (&[u8], &[u8], &[u8]) = (&[0x40, 0x01, 0x0c], &[0x42, 0x01, 0x01, 0x60], &[0x44, 0x01, 0xc1]);
        let mut hvcc = vec![1u8];
        hvcc.extend_from_slice(&[0; 21]);
        hvcc.push(3);
        for (kind, u) in [(32u8, vps), (33, hsps), (34, hpps)] {
            hvcc.extend_from_slice(&[0x80 | kind, 0, 1]);
            hvcc.extend_from_slice(&(u.len() as u16).to_be_bytes());
            hvcc.extend_from_slice(u);
        }
        assert_eq!(parameter_sets(&hvcc, true), vec![vps, hsps, hpps]);
        let annex_b = [&[0u8, 0, 0, 1][..], vps, &[0, 0, 0, 1], hsps, &[0, 0, 0, 1], hpps].concat();
        assert_eq!(parameter_sets(&annex_b, true), vec![vps, hsps, hpps]);
    }
}
