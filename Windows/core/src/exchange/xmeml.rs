//! Writes Final Cut Pro 7 XML (`xmeml` version 4) as Premiere Pro imports it, as
//! Core/Sources/EditorCore/Exchange/XMEMLExporter.swift (the reverse of import/xmeml.rs).
//!
//! Times are whole frames at a `timebase` (with `ntsc` for the 1000/1001 rates). Each track keeps its clips:
//! `clipitem`s with `start`/`end` on the timeline and `in`/`out` in the file, a `generatoritem` for a title, and
//! `transitionitem`s centred on cuts (the clips beside one have -1 for that edge) or from and to black for fades.
//! Each file is described in full once and referred to by id after that; a picture and its sound are linked with
//! `link` elements.

use super::xml_writer::{Doc, El};
use super::{has_audio, number, used_ends, Context};
use crate::keyframes::{ClipProperty, Keyframe};
use crate::model::*;
use crate::time::Time;
use crate::title::{TextAlignment, TitleContent};
use std::collections::{HashMap, HashSet};

pub(crate) fn write(context: &mut Context) -> String { Writer::new(context).document() }

#[derive(Clone, Debug)]
struct Place { id: String, video: bool, track: usize, index: usize }

struct Writer<'c, 'a> {
    context: &'c mut Context<'a>,
    doc: Doc,
    timebase: i64,
    ntsc: bool,
    file_ids: HashMap<Id, String>,
    sequence_ids: HashMap<String, String>,
    next_clip: usize,
    next_file: usize,
    next_sequence: usize,
    used_end: HashMap<Id, Time>,
    written: HashSet<Id>,
}

impl<'c, 'a> Writer<'c, 'a> {
    fn new(context: &'c mut Context<'a>) -> Self {
        let rate = context.project.settings.frame_rate;
        let (timebase, ntsc) = if rate.denominator == 1001 && rate.numerator % 1000 == 0 {
            (rate.numerator / 1000, true)
        } else if rate.denominator == 1 {
            (rate.numerator, false)
        } else {
            let tb = (rate.per_second().round() as i64).max(1);
            context.warnings.note(&format!("Final Cut Pro 7 XML has no {} fps; {tb} fps is written", number(rate.per_second())), None);
            (tb, false)
        };
        let used_end = used_ends(context.project);
        Writer { context, doc: Doc::new(), timebase, ntsc, file_ids: HashMap::new(), sequence_ids: HashMap::new(),
                 next_clip: 1, next_file: 1, next_sequence: 1, used_end, written: HashSet::new() }
    }

    /// A time in whole frames of the timebase.
    fn frames(&self, t: Time) -> i64 {
        let n = if self.ntsc { self.timebase * 1000 } else { self.timebase } as f64;
        let d = if self.ntsc { 1001.0 } else { 1.0 };
        (t.0 as f64 * n / (Time::PER_SECOND as f64 * d)).round() as i64
    }

    fn rate_node(&mut self) -> El {
        let r = self.doc.make("rate", &[]);
        self.doc.add_text(r, "timebase", &self.timebase.to_string());
        self.doc.add_text(r, "ntsc", if self.ntsc { "TRUE" } else { "FALSE" });
        r
    }

    fn drop_frame(&self) -> bool { self.ntsc && self.timebase % 30 == 0 }

    fn document(&mut self) -> String {
        let project = self.context.project;
        let root = self.doc.make("xmeml", &[("version", "4".into())]);
        let tracks = self.context.timeline(&project.tracks);
        let seq = self.sequence(&tracks, &project.name, "main", &project.markers);
        self.doc.add(root, seq);
        if project.master_volume != 1.0 { self.context.warnings.note("The master volume isn't in the file", None); }
        self.doc.document(root, Some("xmeml"))
    }

    // MARK: Sequences

    fn sequence(&mut self, tracks: &[Track], name: &str, key: &str, markers: &[Marker]) -> El {
        let project = self.context.project;
        let id = format!("sequence-{}", self.next_sequence);
        self.next_sequence += 1;
        self.sequence_ids.insert(key.into(), id.clone());
        let length = tracks.iter().map(|t| t.end()).max().unwrap_or(Time::ZERO);
        let seq = self.doc.make("sequence", &[("id", id)]);
        self.doc.add_text(seq, "name", name);
        let frames = self.frames(length).to_string();
        self.doc.add_text(seq, "duration", &frames);
        let r = self.rate_node();
        self.doc.add(seq, r);
        let tc = self.doc.element(seq, "timecode", &[]);
        let r = self.rate_node();
        self.doc.add(tc, r);
        let drop = self.drop_frame();
        let hour_frames = self.timebase * 3600 - if drop { self.timebase / 15 * 54 } else { 0 };
        let start_frame = self.context.options.start_hour * hour_frames;
        self.doc.add_text(tc, "string", &super::edl::timecode(start_frame, self.timebase, drop));
        self.doc.add_text(tc, "frame", &start_frame.to_string());
        self.doc.add_text(tc, "displayformat", if drop { "DF" } else { "NDF" });

        // Every clip's id and place first, for the links.
        let mut places: HashMap<Id, Place> = HashMap::new();
        let (mut videos, mut audios) = (0usize, 0usize);
        for track in tracks {
            let count = if track.kind == TrackKind::Video { videos += 1; videos } else { audios += 1; audios };
            let writable: Vec<Id> = track.clips.iter().filter(|c| self.writable(c)).map(|c| c.id).collect();
            for (n, id) in writable.into_iter().enumerate() {
                let index = n + 1;
                places.insert(id, Place { id: format!("clipitem-{}", self.next_clip), video: track.kind == TrackKind::Video, track: count, index });
                self.next_clip += 1;
            }
        }
        let mut groups: HashMap<Id, Vec<Id>> = HashMap::new();
        for track in tracks {
            for clip in track.clips.iter().filter(|c| places.contains_key(&c.id)) {
                if let Some(l) = clip.link_id { groups.entry(l).or_default().push(clip.id); }
            }
        }

        let media = self.doc.element(seq, "media", &[]);
        let video = self.doc.element(media, "video", &[]);
        let format = self.doc.element(video, "format", &[]);
        let chars = self.doc.element(format, "samplecharacteristics", &[]);
        let r = self.rate_node();
        self.doc.add(chars, r);
        let settings = project.settings;
        self.doc.add_text(chars, "width", &settings.width.to_string());
        self.doc.add_text(chars, "height", &settings.height.to_string());
        self.doc.add_text(chars, "anamorphic", "FALSE");
        self.doc.add_text(chars, "pixelaspectratio", "square");
        self.doc.add_text(chars, "fielddominance", "none");
        let audio = self.doc.element(media, "audio", &[]);
        self.doc.add_text(audio, "numOutputChannels", "2");
        let format = self.doc.element(audio, "format", &[]);
        let audio_chars = self.doc.element(format, "samplecharacteristics", &[]);
        self.doc.add_text(audio_chars, "depth", "16");
        self.doc.add_text(audio_chars, "samplerate", "48000");
        for (t, track) in tracks.iter().enumerate() {
            let node = self.track(t, tracks, &places, &groups);
            self.doc.add(if track.kind == TrackKind::Video { video } else { audio }, node);
        }
        for marker in markers {
            let m = self.doc.element(seq, "marker", &[]);
            self.doc.add_text(m, "comment", "");
            self.doc.add_text(m, "name", &marker.name);
            let at = self.frames(marker.time).to_string();
            self.doc.add_text(m, "in", &at);
            self.doc.add_text(m, "out", "-1");
        }
        seq
    }

    fn writable(&self, clip: &Clip) -> bool {
        self.context.project.media_item(clip.media_id).is_some_and(|m| m.kind != MediaKind::Adjustment)
    }

    fn track(&mut self, t: usize, tracks: &[Track], places: &HashMap<Id, Place>, groups: &HashMap<Id, Vec<Id>>) -> El {
        let track = &tracks[t];
        let node = self.doc.make("track", &[]);
        if track.kind == TrackKind::Audio { self.doc.set(node, "premiereTrackType", "Stereo"); }
        let played = self.context.transitions(tracks, t);
        let left_out: Vec<String> = track.clips.iter().filter(|c| !self.writable(c)).map(|c| self.context.label(c)).collect();
        for n in left_out {
            self.context.warnings.note("Adjustment layers aren't in the file", Some(&n));
        }
        let clips: Vec<&Clip> = track.clips.iter().filter(|c| places.contains_key(&c.id)).collect();
        let audio_track = track.kind == TrackKind::Audio;
        for (i, &clip) in clips.iter().enumerate() {
            let previous = if i > 0 { Some(clips[i - 1]) } else { None };
            let next = clips.get(i + 1).copied();
            let into = played.get(&clip.id).filter(|p| previous.is_some_and(|pr| p.outgoing.id == pr.id && pr.end() == clip.start));
            let out_of = next.and_then(|n| played.get(&n.id).filter(|p| p.outgoing.id == clip.id && clip.end() == n.start));
            if let Some(into) = into {
                let tr = self.transition_item(into.window.start, into.window.end(), "center", into.kind, audio_track, clip);
                self.doc.add(node, tr);
            } else if clip.fade_in > Time::ZERO {
                let tr = self.transition_item(clip.start, clip.start + clip.fade_in, "start-black", TransitionKind::CrossDissolve, audio_track, clip);
                self.doc.add(node, tr);
            }
            let links: Vec<Place> = clip.link_id.and_then(|l| groups.get(&l))
                .map(|ids| ids.iter().filter_map(|id| places.get(id).cloned()).collect()).unwrap_or_default();
            let start = if into.is_none() { self.frames(clip.start) } else { -1 };
            let end = if out_of.is_none() { self.frames(clip.end()) } else { -1 };
            let item = self.clip_item(clip, track, &places[&clip.id], start, end, &links);
            self.doc.add(node, item);
            if out_of.is_none() && clip.fade_out > Time::ZERO {
                let tr = self.transition_item(clip.end() - clip.fade_out, clip.end(), "end-black", TransitionKind::CrossDissolve, audio_track, clip);
                self.doc.add(node, tr);
            }
        }
        let enabled = if track.kind == TrackKind::Video { track.hidden } else { track.muted };
        self.doc.add_text(node, "enabled", if enabled { "FALSE" } else { "TRUE" });
        self.doc.add_text(node, "locked", if track.locked { "TRUE" } else { "FALSE" });
        if track.kind == TrackKind::Audio && track.pan != 0.0 { self.context.warnings.note("Track pan isn't in the file", Some(&track.name)); }
        node
    }

    fn transition_item(&mut self, start: Time, end: Time, alignment: &str, kind: TransitionKind, audio: bool, clip: &Clip) -> El {
        let t = self.doc.make("transitionitem", &[]);
        let (s, e) = (self.frames(start).to_string(), self.frames(end).to_string());
        self.doc.add_text(t, "start", &s);
        self.doc.add_text(t, "end", &e);
        self.doc.add_text(t, "alignment", alignment);
        let r = self.rate_node();
        self.doc.add(t, r);
        let fx = self.doc.element(t, "effect", &[]);
        if audio {
            for (k, v) in [("name", "Cross Fade (+3dB)"), ("effectid", "KGAudioTransCrossFade3dB"), ("effectcategory", "Audio Transitions"),
                           ("effecttype", "transition"), ("mediatype", "audio")] {
                self.doc.add_text(fx, k, v);
            }
        } else {
            let name = match kind {
                TransitionKind::CrossDissolve => "Cross Dissolve",
                TransitionKind::DipToBlack => "Dip to Black",
                TransitionKind::DipToWhite => "Dip to White",
                _ => {
                    let n = self.context.label(clip);
                    self.context.warnings.note("Transitions other than dissolves and dips are written as cross dissolves", Some(&n));
                    "Cross Dissolve"
                }
            };
            for (k, v) in [("name", name), ("effectid", name), ("effectcategory", "Dissolve"), ("effecttype", "transition"),
                           ("mediatype", "video"), ("wipecode", "0"), ("wipeaccuracy", "100"), ("startratio", "0"), ("endratio", "1"),
                           ("reverse", "FALSE")] {
                self.doc.add_text(fx, k, v);
            }
        }
        t
    }

    // MARK: Clips

    fn clip_item(&mut self, clip: &Clip, track: &Track, place: &Place, start: i64, end: i64, links: &[Place]) -> El {
        let project = self.context.project;
        let item = project.media_item(clip.media_id).expect("writable clips have media");
        let name = self.context.label(clip);
        let video = track.kind == TrackKind::Video;
        let node = self.doc.make(if item.kind == MediaKind::Title { "generatoritem" } else { "clipitem" }, &[("id", place.id.clone())]);
        if item.has_file() {
            let file = self.file_id(item);
            self.doc.add_text(node, "masterclipid", &format!("masterclip-{}", &file["file-".len()..]));
        }
        self.doc.add_text(node, "name", &name);
        self.doc.add_text(node, "enabled", if !video && clip.muted { "FALSE" } else { "TRUE" });
        if !video && clip.muted { self.context.warnings.note("Muted clips are written as disabled clips", Some(&name)); }

        let clip_frames = self.frames(clip.duration);
        let (mut in_frame, mut out_frame, mut media_frames) = (0, clip_frames, clip_frames);
        if matches!(item.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence) {
            in_frame = self.frames(clip.source_start);
            out_frame = if clip.freeze { in_frame + clip_frames } else { in_frame + self.frames(clip.source_duration()).max(1) };
            let length = if item.kind == MediaKind::Sequence {
                project.nested_sequence(item.id).map_or(item.duration, |s| s.duration())
            } else {
                item.duration
            };
            media_frames = self.frames(length.max(self.used_end.get(&item.id).copied().unwrap_or(Time::ZERO))).max(out_frame);
        }
        self.doc.add_text(node, "duration", &media_frames.to_string());
        let r = self.rate_node();
        self.doc.add(node, r);
        self.doc.add_text(node, "start", &start.to_string());
        self.doc.add_text(node, "end", &end.to_string());
        self.doc.add_text(node, "in", &in_frame.to_string());
        self.doc.add_text(node, "out", &out_frame.to_string());

        match item.kind {
            MediaKind::Video | MediaKind::Audio | MediaKind::Image => {
                let f = self.file(item);
                self.doc.add(node, f);
                if !video {
                    let source = self.doc.element(node, "sourcetrack", &[]);
                    self.doc.add_text(source, "mediatype", "audio");
                    self.doc.add_text(source, "trackindex", "1");
                }
            }
            MediaKind::Sequence => {
                let key = format!("{}{}", clip.media_id.to_string().to_uppercase(), clip.multicam_angle.map_or(String::new(), |a| format!("#{a}")));
                if let Some(id) = self.sequence_ids.get(&key).cloned() {
                    self.doc.element(node, "sequence", &[("id", id)]);
                } else if let Some(inner) = self.context.sequence_tracks(clip) {
                    let timeline = self.context.timeline(&inner);
                    let seq = self.sequence(&timeline, &item.name, &key, &[]);
                    self.doc.add(node, seq);
                }
            }
            MediaKind::Title => {
                if let Some(title) = clip.title_content() {
                    let g = self.generator(&title);
                    self.doc.add(node, g);
                }
            }
            MediaKind::Adjustment => {}
        }

        // Speed.
        let speed = self.context.average_speed(clip);
        let retimed = matches!(item.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence);
        if retimed && speed != 1.0 {
            let params = vec![
                self.parameter("variablespeed", "variablespeed", "0", Some("0"), Some("1")),
                self.parameter("speed", "speed", &number(speed.abs() * 100.0), Some("-100000"), Some("100000")),
                self.parameter("reverse", "reverse", if clip.reversed { "TRUE" } else { "FALSE" }, None, None),
                self.parameter("frameblending", "frameblending", "FALSE", None, None),
            ];
            let f = self.filter("Time Remap", "timeremap", "motion", "motion", "video", &params);
            self.doc.add(node, f);
        }
        if video {
            let tr = clip.transform;
            if tr.x != 0.0 || tr.y != 0.0 || tr.scale != 1.0 || tr.rotation != 0.0 {
                let center = self.doc.make("parameter", &[]);
                self.doc.add_text(center, "parameterid", "center");
                self.doc.add_text(center, "name", "Center");
                let value = self.doc.element(center, "value", &[]);
                self.doc.add_text(value, "horiz", &number(tr.x));
                self.doc.add_text(value, "vert", &number(tr.y));
                let params = vec![
                    self.parameter("scale", "Scale", &number(tr.scale * 100.0), Some("0"), Some("1000")),
                    self.parameter("rotation", "Rotation", &number(tr.rotation), Some("-8640"), Some("8640")),
                    center,
                ];
                let f = self.filter("Basic Motion", "basic", "motion", "motion", "video", &params);
                self.doc.add(node, f);
            }
            if clip.transform.fit == FitMode::Fill { self.context.warnings.note("Clips filling the frame are written fitted", Some(&name)); }
            let opacity_keys = clip.keys_of(ClipProperty::Opacity);
            if clip.opacity != 1.0 || !opacity_keys.is_empty() {
                let p = self.parameter("opacity", "opacity", &number(clip.opacity * 100.0), Some("0"), Some("100"));
                self.add_keyframes(&opacity_keys, p, |v| number(v * 100.0));
                let f = self.filter("Opacity", "opacity", "motion", "motion", "video", &[p]);
                self.doc.add(node, f);
            }
            self.context.note_unsupported(clip, TrackKind::Video, false, &[ClipProperty::Opacity], false);
        } else {
            let gain = clip.volume * track.volume;
            let volume_keys = clip.keys_of(ClipProperty::Volume);
            if gain != 1.0 || !volume_keys.is_empty() {
                let p = self.parameter("level", "Level", &number(gain), Some("0"), Some("3.98109"));
                let track_volume = track.volume;
                self.add_keyframes(&volume_keys, p, |v| number(v * track_volume));
                let f = self.filter("Audio Levels", "audiolevels", "audiolevels", "audiolevels", "audio", &[p]);
                self.doc.add(node, f);
            }
            self.context.note_unsupported(clip, TrackKind::Audio, false, &[ClipProperty::Volume], false);
        }
        if links.len() > 1 {
            for link in links {
                let l = self.doc.element(node, "link", &[]);
                self.doc.add_text(l, "linkclipref", &link.id);
                self.doc.add_text(l, "mediatype", if link.video { "video" } else { "audio" });
                self.doc.add_text(l, "trackindex", &link.track.to_string());
                self.doc.add_text(l, "clipindex", &link.index.to_string());
            }
        }
        node
    }

    /// Keyframes at the file's frames (`when`), as Final Cut Pro 7 counts them.
    fn add_keyframes(&mut self, list: &[Keyframe], parameter: El, value: impl Fn(f64) -> String) {
        for k in list {
            let kf = self.doc.element(parameter, "keyframe", &[]);
            let when = self.frames(k.time).to_string();
            self.doc.add_text(kf, "when", &when);
            self.doc.add_text(kf, "value", &value(k.value));
        }
    }

    fn file_id(&mut self, item: &MediaItem) -> String {
        if let Some(id) = self.file_ids.get(&item.id) { return id.clone(); }
        let id = format!("file-{}", self.next_file);
        self.next_file += 1;
        self.file_ids.insert(item.id, id.clone());
        id
    }

    /// The file in full the first time, by id after that.
    fn file(&mut self, item: &MediaItem) -> El {
        let id = self.file_id(item);
        let node = self.doc.make("file", &[("id", id)]);
        if !self.written.insert(item.id) { return node; }
        self.context.use_item(item);
        let name = self.context.names.get(&item.id).cloned().unwrap_or_else(|| item.name.clone());
        self.doc.add_text(node, "name", &name);
        let url = self.context.media_url(item);
        self.doc.add_text(node, "pathurl", &url);
        let r = self.rate_node();
        self.doc.add(node, r);
        if item.kind != MediaKind::Image {
            let d = self.frames(item.duration.max(self.used_end.get(&item.id).copied().unwrap_or(Time::ZERO))).to_string();
            self.doc.add_text(node, "duration", &d);
        }
        let media = self.doc.element(node, "media", &[]);
        if item.kind == MediaKind::Video || item.kind == MediaKind::Image {
            let video = self.doc.element(media, "video", &[]);
            let chars = self.doc.element(video, "samplecharacteristics", &[]);
            if let (Some(r), true) = (item.frame_rate, item.kind == MediaKind::Video) {
                let rate = self.doc.element(chars, "rate", &[]);
                let ntsc_file = r.denominator == 1001;
                let tb = if ntsc_file { r.numerator / 1000 } else { r.per_second().round() as i64 };
                self.doc.add_text(rate, "timebase", &tb.to_string());
                self.doc.add_text(rate, "ntsc", if ntsc_file { "TRUE" } else { "FALSE" });
            }
            if item.width > 0 { self.doc.add_text(chars, "width", &item.width.to_string()); }
            if item.height > 0 { self.doc.add_text(chars, "height", &item.height.to_string()); }
            self.doc.add_text(chars, "anamorphic", "FALSE");
            self.doc.add_text(chars, "pixelaspectratio", "square");
            self.doc.add_text(chars, "fielddominance", "none");
        }
        if has_audio(item) {
            let audio = self.doc.element(media, "audio", &[]);
            let chars = self.doc.element(audio, "samplecharacteristics", &[]);
            self.doc.add_text(chars, "depth", "16");
            self.doc.add_text(chars, "samplerate", "48000");
            self.doc.add_text(audio, "channelcount", "2");
        }
        node
    }

    /// A title as Final Cut Pro 7's Text generator.
    fn generator(&mut self, title: &TitleContent) -> El {
        let fx = self.doc.make("effect", &[]);
        for (k, v) in [("name", "Text"), ("effectid", "Text"), ("effectcategory", "Text"), ("effecttype", "generator"), ("mediatype", "video")] {
            self.doc.add_text(fx, k, v);
        }
        let words = if title.uppercase { title.text.to_uppercase() } else { title.text.clone() };
        let p = self.parameter("str", "Text", &words, None, None);
        self.doc.add(fx, p);
        let p = self.parameter("fontname", "Font", &title.font_name, None, None);
        self.doc.add(fx, p);
        let p = self.parameter("fontsize", "Size", &number(title.size * 480.0), Some("0"), Some("1000"));
        self.doc.add(fx, p);
        let color = self.doc.element(fx, "parameter", &[]);
        self.doc.add_text(color, "parameterid", "fontcolor");
        self.doc.add_text(color, "name", "Font Color");
        let value = self.doc.element(color, "value", &[]);
        let part = |v: f64| ((v.clamp(0.0, 1.0) * 255.0).round() as i64).to_string();
        self.doc.add_text(value, "alpha", &part(title.color.alpha));
        self.doc.add_text(value, "red", &part(title.color.red));
        self.doc.add_text(value, "green", &part(title.color.green));
        self.doc.add_text(value, "blue", &part(title.color.blue));
        let align = match title.alignment { TextAlignment::Leading => "1", TextAlignment::Trailing => "3", TextAlignment::Center => "2" };
        let p = self.parameter("alignment", "Alignment", align, Some("1"), Some("3"));
        self.doc.add(fx, p);
        fx
    }

    #[allow(clippy::too_many_arguments)]
    fn filter(&mut self, name: &str, id: &str, category: &str, kind: &str, media: &str, parameters: &[El]) -> El {
        let f = self.doc.make("filter", &[]);
        let fx = self.doc.element(f, "effect", &[]);
        for (k, v) in [("name", name), ("effectid", id), ("effectcategory", category), ("effecttype", kind), ("mediatype", media)] {
            self.doc.add_text(fx, k, v);
        }
        self.doc.add_all(fx, parameters);
        f
    }

    fn parameter(&mut self, id: &str, name: &str, value: &str, min: Option<&str>, max: Option<&str>) -> El {
        let p = self.doc.make("parameter", &[]);
        self.doc.add_text(p, "parameterid", id);
        self.doc.add_text(p, "name", name);
        if let Some(min) = min { self.doc.add_text(p, "valuemin", min); }
        if let Some(max) = max { self.doc.add_text(p, "valuemax", max); }
        self.doc.add_text(p, "value", value);
        p
    }
}
