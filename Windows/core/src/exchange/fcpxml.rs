//! Writes FCPXML 1.10 (Final Cut Pro 10.6+, DaVinci Resolve), as Core/Sources/EditorCore/Exchange/FCPXMLExporter.swift
//! (the reverse of import/fcpxml.rs).
//!
//! The first video track is the primary storyline: its clips in order with gaps between, transitions across the
//! cuts. Every other track hangs off it: a clip on its own as a connected clip, clips that touch (or have fades) as
//! a connected storyline, on lanes above (video tracks) or below (audio tracks) the primary one. A video clip and
//! its linked sound clip, when they match, are one clip with picture and sound. Times are exact fractions of a
//! second: on the timeline whole frames of the project's rate ("1001/30000s" steps at 29.97).

use super::xml_writer::{Doc, El};
use super::{decibels, has_audio, number, used_ends, Context, Played};
use crate::keyframes::{ClipProperty, Keyframe};
use crate::model::*;
use crate::time::{FrameRate, Time};
use crate::title::{TextAlignment, TitleContent};
use std::collections::{HashMap, HashSet};

pub const CROSS_DISSOLVE_UID: &str = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265";
pub const BASIC_TITLE_UID: &str = ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti";
pub const AUDIO_CROSSFADE_UID: &str = "FFAudioTransition";

pub(crate) fn write(context: &mut Context) -> String { Writer::new(context).document() }

/// An element of a storyline that connected clips and markers can hang off.
struct Item {
    el: El,
    /// Its place on the timeline (whatever storyline it is in).
    offset: Time,
    /// The time in its own timeline at `offset` (its `start`).
    local_start: Time,
    anchors: Vec<El>,
    markers: Vec<El>,
    /// Written last (a title's text).
    tail: Vec<El>,
}

impl Item {
    fn new(el: El, offset: Time, local_start: Time) -> Item {
        Item { el, offset, local_start, anchors: vec![], markers: vec![], tail: vec![] }
    }
    fn local(&self, time: Time) -> Time { self.local_start + (time - self.offset) }
}

type Partner = (Clip, Track);

struct Writer<'c, 'a> {
    context: &'c mut Context<'a>,
    doc: Doc,
    rate: FrameRate,
    formats: Vec<El>,
    assets: Vec<El>,
    effects: Vec<El>,
    sequences: Vec<El>,
    next: usize,
    format_ids: HashMap<String, String>,
    asset_ids: HashMap<Id, String>,
    sequence_ids: HashMap<String, String>,
    effect_ids: HashMap<String, String>,
    styles: usize,
    sequence_format: String,
    used_end: HashMap<Id, Time>,
}

/// "HelveticaNeue" as Final Cut writes a font family: "Helvetica Neue".
pub fn spaced_family(name: &str) -> String {
    let mut out = String::new();
    let mut previous: Option<char> = None;
    for ch in name.chars() {
        if ch.is_uppercase() && previous.is_some_and(|p| p.is_lowercase()) { out.push(' '); }
        out.push(ch);
        previous = Some(ch);
    }
    out
}

impl<'c, 'a> Writer<'c, 'a> {
    fn new(context: &'c mut Context<'a>) -> Self {
        let rate = context.project.settings.frame_rate;
        let used_end = used_ends(context.project);
        Writer {
            context, doc: Doc::new(), rate, formats: vec![], assets: vec![], effects: vec![], sequences: vec![], next: 1,
            format_ids: HashMap::new(), asset_ids: HashMap::new(), sequence_ids: HashMap::new(), effect_ids: HashMap::new(),
            styles: 0, sequence_format: String::new(), used_end,
        }
    }

    fn drop_frame(&self) -> bool { self.rate.denominator == 1001 && (self.rate.per_second().round() as i64) % 30 == 0 }

    fn new_id(&mut self) -> String {
        let id = format!("r{}", self.next);
        self.next += 1;
        id
    }

    fn label(&self, clip: &Clip) -> String { self.context.label(clip) }

    // MARK: The document

    fn document(&mut self) -> String {
        let project = self.context.project;
        let settings = project.settings;
        self.sequence_format = self.format(settings.width, settings.height, Some(self.rate));
        let tracks = self.context.timeline(&project.tracks);
        let marker_end = project.markers.iter().map(|m| m.time + self.rate.frame()).max().unwrap_or(Time::ZERO);
        let (spine, length) = self.storyline(&tracks, &project.markers, marker_end);
        if project.master_volume != 1.0 { self.context.warnings.note("The master volume isn't in the file", None); }

        let d = &mut self.doc;
        let root = d.make("fcpxml", &[("version", "1.10".into())]);
        let resources = d.element(root, "resources", &[]);
        d.add_all(resources, &self.formats);
        d.add_all(resources, &self.effects);
        d.add_all(resources, &self.assets);
        d.add_all(resources, &self.sequences);
        let library = d.element(root, "library", &[]);
        let event = d.element(library, "event", &[("name", project.name.clone())]);
        let proj = d.element(event, "project", &[("name", project.name.clone())]);
        let attrs = self.sequence_attributes(length);
        let d = &mut self.doc;
        let seq = d.element(proj, "sequence", &attrs);
        d.add(seq, spine);
        d.document(root, Some("fcpxml"))
    }

    fn sequence_attributes(&self, length: Time) -> Vec<(&'static str, String)> {
        vec![("format", self.sequence_format.clone()), ("duration", self.t(length)), ("tcStart", "0s".into()),
             ("tcFormat", if self.drop_frame() { "DF" } else { "NDF" }.into()), ("audioLayout", "stereo".into()),
             ("audioRate", "48k".into())]
    }

    // MARK: Time

    /// A time as FCPXML writes it: whole frames as frames × the frame duration ("2002/30000s" at 29.97), else the
    /// exact fraction of a second.
    fn t(&self, time: Time) -> String { fcpxml_time(self.rate, time) }

    // MARK: Resources

    fn format(&mut self, width: i64, height: i64, rate: Option<FrameRate>) -> String {
        let key = format!("{width}x{height}@{}", rate.map_or("-".to_string(), |r| format!("{}/{}", r.numerator, r.denominator)));
        if let Some(id) = self.format_ids.get(&key) { return id.clone(); }
        let id = self.new_id();
        let d = &mut self.doc;
        let f = d.make("format", &[("id", id.clone())]);
        match rate {
            Some(r) => d.set(f, "frameDuration", format!("{}/{}s", r.denominator, r.numerator)),
            None => d.set(f, "name", "FFVideoFormatRateUndefined"),
        }
        if width > 0 && height > 0 { d.set(f, "width", width.to_string()); d.set(f, "height", height.to_string()); }
        d.set(f, "colorSpace", "1-1-1 (Rec. 709)");
        self.formats.push(f);
        self.format_ids.insert(key, id.clone());
        id
    }

    fn effect(&mut self, name: &str, uid: &str) -> String {
        if let Some(id) = self.effect_ids.get(uid) { return id.clone(); }
        let id = self.new_id();
        let e = self.doc.make("effect", &[("id", id.clone()), ("name", name.into()), ("uid", uid.into())]);
        self.effects.push(e);
        self.effect_ids.insert(uid.into(), id.clone());
        id
    }

    fn asset(&mut self, item: &MediaItem) -> String {
        if let Some(id) = self.asset_ids.get(&item.id) { return id.clone(); }
        self.context.use_item(item);
        let id = self.new_id();
        let image = item.kind == MediaKind::Image;
        let duration = if image { "0s".to_string() } else { self.t(item.duration.max(self.used_end.get(&item.id).copied().unwrap_or(Time::ZERO))) };
        let format = if item.kind == MediaKind::Video || image {
            Some(self.format(item.width, item.height, if image { None } else { Some(item.frame_rate.unwrap_or(self.rate)) }))
        } else {
            None
        };
        let url = self.context.media_url(item);
        let d = &mut self.doc;
        let a = d.make("asset", &[("id", id.clone()), ("name", item.name.clone()), ("start", "0s".into())]);
        d.set(a, "duration", duration);
        if let Some(format) = format {
            d.set(a, "hasVideo", "1");
            d.set(a, "format", format);
            d.set(a, "videoSources", "1");
        }
        if has_audio(item) {
            d.set(a, "hasAudio", "1");
            d.set(a, "audioSources", "1");
            d.set(a, "audioChannels", "2");
            d.set(a, "audioRate", "48000");
        }
        d.element(a, "media-rep", &[("kind", "original-media".into()), ("src", url)]);
        self.assets.push(a);
        self.asset_ids.insert(item.id, id.clone());
        id
    }

    /// A nested sequence (for a multicam clip: its angle in use) as a `media` resource holding a sequence.
    fn sequence_media(&mut self, clip: &Clip, tracks: &[Track], name: &str) -> String {
        let key = format!("{}{}", clip.media_id.to_string().to_uppercase(), clip.multicam_angle.map_or(String::new(), |a| format!("#{a}")));
        if let Some(id) = self.sequence_ids.get(&key) { return id.clone(); }
        let id = self.new_id();
        self.sequence_ids.insert(key, id.clone());
        let timeline = self.context.timeline(tracks);
        let (spine, length) = self.storyline(&timeline, &[], Time::ZERO);
        let attrs = self.sequence_attributes(length);
        let d = &mut self.doc;
        let m = d.make("media", &[("id", id.clone()), ("name", name.into())]);
        let seq = d.element(m, "sequence", &attrs);
        d.add(seq, spine);
        // After the sequences it holds, so every resource is described before it is used.
        self.sequences.push(m);
        id
    }

    // MARK: Storylines

    /// A whole timeline as a spine: the first video track as the primary storyline (gaps filling it out to
    /// `minimum_end` and the timeline's end), every other track connected to it.
    fn storyline(&mut self, tracks: &[Track], markers: &[Marker], minimum_end: Time) -> (El, Time) {
        let videos: Vec<usize> = (0..tracks.len()).filter(|&i| tracks[i].kind == TrackKind::Video).collect();
        let audios: Vec<usize> = (0..tracks.len()).filter(|&i| tracks[i].kind == TrackKind::Audio).collect();
        // A picture and its sound, alike in every way, become one clip.
        let mut partners: HashMap<Id, Partner> = HashMap::new();
        let mut taken: HashSet<Id> = HashSet::new();
        for &v in &videos {
            for clip in &tracks[v].clips {
                let Some(link) = clip.link_id else { continue };
                for &a in &audios {
                    if tracks[a].muted { continue; }
                    let found = tracks[a].clips.iter().find(|s| {
                        s.link_id == Some(link) && s.media_id == clip.media_id && !s.muted && !taken.contains(&s.id)
                            && s.start == clip.start && s.duration == clip.duration && s.source_start == clip.source_start
                            && s.speed == clip.speed && s.reversed == clip.reversed && s.freeze == clip.freeze
                            && s.speed_ramp == clip.speed_ramp
                    });
                    if let Some(sound) = found {
                        partners.insert(clip.id, (sound.clone(), tracks[a].clone()));
                        taken.insert(sound.id);
                        break;
                    }
                }
            }
        }
        let end = tracks.iter().map(|t| t.end()).max().unwrap_or(Time::ZERO).max(minimum_end);
        let spine = self.doc.make("spine", &[]);
        let mut items: Vec<Item> = vec![];
        if let Some(&v) = videos.first() {
            let played = self.context.transitions(tracks, v);
            self.build_story(&tracks[v].clips, &tracks[v], TrackKind::Video, &played, &partners, Time::ZERO, Time::ZERO, Some(end), spine, &mut items);
        } else if end > Time::ZERO {
            let g = self.gap(Time::ZERO, end, Time::ZERO, spine);
            items.push(g);
        }
        let primary = items.len();
        let cover = |items: &[Item], time: Time| -> Option<usize> {
            (0..primary).rev().find(|&i| items[i].offset <= time).or(if primary > 0 { Some(0) } else { None })
        };
        let connect = |w: &mut Self, items: &mut Vec<Item>, index: usize, lane: i64| {
            let track = &tracks[index];
            let clips: Vec<Clip> = track.clips.iter().filter(|c| !taken.contains(&c.id)).cloned().collect();
            if clips.is_empty() { return; }
            let played = w.context.transitions(tracks, index);
            let mut runs: Vec<Vec<Clip>> = vec![];
            for clip in clips {
                match runs.last_mut() {
                    Some(run) if run.last().is_some_and(|l| l.end() == clip.start) => run.push(clip),
                    _ => runs.push(vec![clip]),
                }
            }
            for run in runs {
                let Some(parent) = cover(items, run[0].start) else { continue };
                let shift = items[parent].local(run[0].start) - run[0].start;
                if run.len() == 1 && run[0].fade_in == Time::ZERO && run[0].fade_out == Time::ZERO {
                    if let Some(item) = w.element(&run[0], track, track.kind, partners.get(&run[0].id), shift, Some(lane), false, false) {
                        items[parent].anchors.push(item.el);
                        items.push(item);
                    }
                    continue;
                }
                let offset = w.t(run[0].start + shift);
                let story = w.doc.make("spine", &[("lane", lane.to_string()), ("offset", offset)]);
                w.build_story(&run, track, track.kind, &played, &partners, shift, run[0].start, None, story, items);
                items[parent].anchors.push(story);
            }
        };
        for (i, &v) in videos.iter().enumerate().skip(1) { connect(self, &mut items, v, i as i64); }
        for (i, &a) in audios.iter().enumerate() { connect(self, &mut items, a, -(i as i64 + 1)); }

        for marker in markers {
            let Some(parent) = cover(&items, marker.time) else { continue };
            let start = self.t(items[parent].local(marker.time));
            let frame = self.t(self.rate.frame());
            let d = &mut self.doc;
            let m = if marker.color == MarkerColor::Orange {
                d.make("chapter-marker", &[("start", start), ("duration", frame), ("value", marker.name.clone()), ("posterOffset", "0s".into())])
            } else {
                let m = d.make("marker", &[("start", start), ("duration", frame), ("value", marker.name.clone())]);
                if marker.color == MarkerColor::Red { d.set(m, "completed", "0"); }
                if marker.color == MarkerColor::Green { d.set(m, "completed", "1"); }
                m
            };
            items[parent].markers.push(m);
        }
        // Connected items, then markers, then the rest, in the order the FCPXML DTD wants.
        for item in &items {
            self.doc.add_all(item.el, &item.anchors);
            self.doc.add_all(item.el, &item.markers);
            self.doc.add_all(item.el, &item.tail);
        }
        (spine, end)
    }

    fn gap(&mut self, start: Time, length: Time, shift: Time, container: El) -> Item {
        let attrs = [("name", "Gap".to_string()), ("offset", self.t(start + shift)), ("start", self.t(start)), ("duration", self.t(length))];
        let el = self.doc.make("gap", &attrs);
        self.doc.add(container, el);
        Item::new(el, start, start)
    }

    fn transition(&mut self, name: &str, start: Time, length: Time) -> El {
        let video = self.effect("Cross Dissolve", CROSS_DISSOLVE_UID);
        let audio = self.effect("Audio Crossfade", AUDIO_CROSSFADE_UID);
        let attrs = [("name", name.to_string()), ("offset", self.t(start)), ("duration", self.t(length))];
        let d = &mut self.doc;
        let tr = d.make("transition", &attrs);
        d.element(tr, "filter-video", &[("ref", video), ("name", "Cross Dissolve".into())]);
        d.element(tr, "filter-audio", &[("ref", audio), ("name", "Audio Crossfade".into())]);
        tr
    }

    /// Clips of one track in order, as the children of a storyline: gaps between them (from `from` to `to`),
    /// transitions across cuts, and fades as transitions from or to an empty spot where there is one.
    #[allow(clippy::too_many_arguments)]
    fn build_story(&mut self, clips: &[Clip], track: &Track, kind: TrackKind, played: &HashMap<Id, Played>,
                   partners: &HashMap<Id, Partner>, shift: Time, from: Time, to: Option<Time>, container: El, items: &mut Vec<Item>) {
        let mut cursor = from;
        let mut previous: Option<&Clip> = None;
        for (i, clip) in clips.iter().enumerate() {
            if clip.start > cursor {
                let g = self.gap(cursor, clip.start - cursor, shift, container);
                items.push(g);
                previous = None;
            }
            let next_touches = i + 1 < clips.len() && clips[i + 1].start == clip.end();
            let into = played.get(&clip.id).filter(|_| previous.is_some_and(|p| p.end() == clip.start));
            let fade_in = into.is_none() && previous.is_none() && clip.fade_in > Time::ZERO;
            let fade_out = !next_touches && clip.fade_out > Time::ZERO;
            let Some(item) = self.element(clip, track, kind, partners.get(&clip.id), shift, None, fade_in, fade_out) else {
                // Left out: an empty spot instead.
                let g = self.gap(clip.start, clip.duration, shift, container);
                items.push(g);
                previous = None;
                cursor = clip.end();
                continue;
            };
            if let Some(into) = into {
                let mut name = "Cross Dissolve".to_string();
                if into.kind != TransitionKind::CrossDissolve {
                    name = into.kind.title().to_string();
                    let label = self.label(clip);
                    self.context.warnings.note("Transitions other than cross dissolves are written as cross dissolves (named as before)", Some(&label));
                }
                let tr = self.transition(&name, into.window.start + shift, into.window.duration);
                self.doc.add(container, tr);
            } else if fade_in {
                let tr = self.transition("Cross Dissolve", clip.start + shift, clip.fade_in);
                self.doc.add(container, tr);
            }
            self.doc.add(container, item.el);
            items.push(item);
            if fade_out {
                let tr = self.transition("Cross Dissolve", clip.end() - clip.fade_out + shift, clip.fade_out);
                self.doc.add(container, tr);
            }
            previous = Some(clip);
            cursor = clip.end();
        }
        if let Some(to) = to {
            if cursor < to {
                let g = self.gap(cursor, to - cursor, shift, container);
                items.push(g);
            }
        }
    }

    // MARK: Clips

    /// One clip as an `asset-clip`, `title` or `ref-clip` (not yet added anywhere); None for what can't be written
    /// (an adjustment layer, media that is gone).
    #[allow(clippy::too_many_arguments)]
    fn element(&mut self, clip: &Clip, track: &Track, kind: TrackKind, partner: Option<&Partner>, shift: Time,
               lane: Option<i64>, fade_in_by_transition: bool, fade_out_by_transition: bool) -> Option<Item> {
        let name = self.label(clip);
        let project = self.context.project;
        let item = project.media_item(clip.media_id)?;
        let el = match item.kind {
            MediaKind::Video | MediaKind::Image | MediaKind::Audio => {
                let r = self.asset(item);
                self.doc.make("asset-clip", &[("ref", r)])
            }
            MediaKind::Title => {
                let r = self.effect("Basic Title", BASIC_TITLE_UID);
                self.doc.make("title", &[("ref", r)])
            }
            MediaKind::Sequence => {
                let inner = self.context.sequence_tracks(clip)?;
                let r = self.sequence_media(clip, &inner, &item.name);
                self.doc.make("ref-clip", &[("ref", r)])
            }
            MediaKind::Adjustment => {
                self.context.warnings.note("Adjustment layers aren't in the file", Some(&name));
                return None;
            }
        };
        if let Some(lane) = lane { self.doc.set(el, "lane", lane.to_string()); }
        let offset = self.t(clip.start + shift);
        let duration = self.t(clip.duration);
        self.doc.set(el, "offset", offset);
        self.doc.set(el, "name", name.clone());
        self.doc.set(el, "duration", duration);
        if item.kind == MediaKind::Video || item.kind == MediaKind::Sequence {
            if kind == TrackKind::Audio {
                self.doc.set(el, "srcEnable", "audio");
            } else if partner.is_none() && has_audio(item) {
                self.doc.set(el, "srcEnable", "video");
            }
        }
        let hidden = kind == TrackKind::Video && track.hidden;
        let silent = kind == TrackKind::Audio && (track.muted || clip.muted);
        if hidden || silent {
            self.doc.set(el, "enabled", "0");
            self.context.warnings.note("Clips on hidden or muted tracks, and muted clips, are written as disabled clips", Some(&name));
        }

        let retimable = matches!(item.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence);
        let local_start = self.timing(clip, el, retimable);

        if kind == TrackKind::Video { self.picture(clip, el, local_start, !fade_in_by_transition, !fade_out_by_transition); }
        if kind == TrackKind::Audio || partner.is_some() {
            let (sound, sound_track) = match partner { Some((c, t)) => (c, t), None => (clip, track) };
            self.volume(sound, sound.volume * sound_track.volume, el, local_start, !fade_in_by_transition, !fade_out_by_transition);
            if sound_track.pan != 0.0 { self.context.warnings.note("Track pan isn't in the file", Some(&sound_track.name)); }
            self.context.note_unsupported(sound, TrackKind::Audio, true, &[ClipProperty::Volume], false);
        }
        if kind == TrackKind::Video {
            self.context.note_unsupported(clip, TrackKind::Video, true, &[ClipProperty::Opacity], false);
        }
        let mut result = Item::new(el, clip.start, local_start);
        if let Some(title) = clip.title_content() { result.tail = self.title_text(&title); }
        Some(result)
    }

    /// `start` and, for a clip that isn't at normal speed, a `timeMap` from the clip's own time (0 at its start) to
    /// its media's. Gives the clip's own time at its start.
    fn timing(&mut self, clip: &Clip, el: El, retimable: bool) -> Time {
        let plain = clip.speed == 1.0 && !clip.reversed && !clip.freeze && clip.speed_ramp.is_none();
        if !retimable || plain {
            let s = self.t(clip.source_start);
            self.doc.set(el, "start", s);
            return clip.source_start;
        }
        self.doc.set(el, "start", "0s");
        let map = self.doc.element(el, "timeMap", &[]);
        let mut times = vec![Time::ZERO, clip.duration];
        if clip.speed_ramp.is_some() {
            // A ramp as many straight pieces: about four a second, on frames.
            let count = (clip.duration.as_seconds() * 4.0).ceil().clamp(2.0, 240.0) as i64;
            times = (0..=count).map(|k| if k == count { clip.duration } else { self.rate.snap(Time(clip.duration.0 / count * k)) }).collect();
            times.dedup();
        }
        for x in times {
            let attrs = [("time", self.t(x)), ("value", self.t(clip.source_time(clip.start + x).max(Time::ZERO))), ("interp", "linear".to_string())];
            self.doc.element(map, "timept", &attrs);
        }
        Time::ZERO
    }

    /// Keyframes of one setting as a `keyframeAnimation`, at the clip's own times; None when they can't be placed (a
    /// clip whose timing isn't a straight line).
    fn keyframes(&mut self, list: &[Keyframe], clip: &Clip, local_start: Time, value: impl Fn(f64) -> String) -> Option<El> {
        if list.is_empty() { return None; }
        let mut points = vec![];
        for k in list {
            let Some(at) = self.context.timeline_time(k, clip) else {
                let label = self.label(clip);
                self.context.warnings.note("Keyframes on clips with speed ramps, reversed or frozen aren't in the file", Some(&label));
                return None;
            };
            points.push((self.t(local_start + (at - clip.start)), value(k.value)));
        }
        let animation = self.doc.make("keyframeAnimation", &[]);
        for (time, v) in points {
            self.doc.element(animation, "keyframe", &[("time", time), ("value", v), ("interp", "linear".into())]);
        }
        Some(animation)
    }

    fn picture(&mut self, clip: &Clip, el: El, local_start: Time, fade_in: bool, fade_out: bool) {
        let tr = clip.transform;
        match tr.fit {
            FitMode::Fill => { self.doc.element(el, "adjust-conform", &[("type", "fill".into())]); }
            FitMode::Original => { self.doc.element(el, "adjust-conform", &[("type", "none".into())]); }
            FitMode::Fit | FitMode::Stretch => {}
        }
        if tr.x != 0.0 || tr.y != 0.0 || tr.scale != 1.0 || tr.rotation != 0.0 {
            // Positions are in hundredths of the frame's height, y up; turns are anticlockwise.
            let settings = self.context.project.settings;
            let w = settings.width.max(1) as f64;
            let h = settings.height.max(1) as f64;
            self.doc.element(el, "adjust-transform", &[
                ("position", format!("{} {}", number(tr.x * w / h * 100.0), number(-tr.y * 100.0))),
                ("scale", format!("{} {}", number(tr.scale), number(tr.scale))),
                ("rotation", number(-tr.rotation)),
            ]);
        }
        let animation = self.keyframes(&clip.keys_of(ClipProperty::Opacity), clip, local_start, number);
        let fades = (fade_in && clip.fade_in > Time::ZERO) || (fade_out && clip.fade_out > Time::ZERO);
        if clip.opacity == 1.0 && animation.is_none() && !fades { return; }
        let blend = self.doc.element(el, "adjust-blend", &[("amount", number(clip.opacity))]);
        if animation.is_some() || fades {
            let param = self.doc.element(blend, "param", &[("name", "amount".into())]);
            if fade_in && clip.fade_in > Time::ZERO {
                let d = self.t(clip.fade_in);
                self.doc.element(param, "fadeIn", &[("type", "linear".into()), ("duration", d)]);
            }
            if fade_out && clip.fade_out > Time::ZERO {
                let d = self.t(clip.fade_out);
                self.doc.element(param, "fadeOut", &[("type", "linear".into()), ("duration", d)]);
            }
            if let Some(a) = animation { self.doc.add(param, a); }
        }
    }

    fn volume(&mut self, clip: &Clip, gain: f64, el: El, local_start: Time, fade_in: bool, fade_out: bool) {
        let animation = self.keyframes(&clip.keys_of(ClipProperty::Volume), clip, local_start, decibels);
        let fades = (fade_in && clip.fade_in > Time::ZERO) || (fade_out && clip.fade_out > Time::ZERO);
        if gain == 1.0 && animation.is_none() && !fades { return; }
        let adjust = self.doc.element(el, "adjust-volume", &[("amount", decibels(gain))]);
        if animation.is_some() || fades {
            let param = self.doc.element(adjust, "param", &[("name", "amount".into())]);
            if fade_in && clip.fade_in > Time::ZERO {
                let d = self.t(clip.fade_in);
                self.doc.element(param, "fadeIn", &[("type", "easeIn".into()), ("duration", d)]);
            }
            if fade_out && clip.fade_out > Time::ZERO {
                let d = self.t(clip.fade_out);
                self.doc.element(param, "fadeOut", &[("type", "easeIn".into()), ("duration", d)]);
            }
            if let Some(a) = animation { self.doc.add(param, a); }
        }
    }

    /// A title's words and their look (`text` and `text-style-def`).
    fn title_text(&mut self, title: &TitleContent) -> Vec<El> {
        self.styles += 1;
        let id = format!("ts{}", self.styles);
        let words = if title.uppercase { title.text.to_uppercase() } else { title.text.clone() };
        let d = &mut self.doc;
        let text = d.make("text", &[]);
        let run = d.make_text("text-style", &[("ref", id.clone())], &words);
        d.add(text, run);
        let parts: Vec<&str> = title.font_name.splitn(2, '-').collect();
        let family = spaced_family(parts.first().copied().filter(|p| !p.is_empty()).unwrap_or("Helvetica"));
        let face = if parts.len() > 1 { spaced_family(parts[1]) } else { "Regular".into() };
        let c = title.color;
        let rgba = |c: crate::title::Rgba| format!("{} {} {} {}", number(c.red), number(c.green), number(c.blue), number(c.alpha));
        let alignment = match title.alignment { TextAlignment::Leading => "left", TextAlignment::Trailing => "right", TextAlignment::Center => "center" };
        let style = d.make("text-style", &[("font", family), ("fontSize", number(title.size * 1080.0)), ("fontFace", face),
                                           ("fontColor", rgba(c)), ("alignment", alignment.into())]);
        if let Some(o) = title.outline {
            d.set(style, "strokeColor", rgba(o));
            d.set(style, "strokeWidth", number(title.outline_width * title.size * 1080.0));
        }
        if let Some(s) = title.shadow {
            d.set(style, "shadowColor", rgba(s));
            d.set(style, "shadowBlurRadius", number(title.shadow_radius * title.size * 1080.0));
        }
        let def = d.make("text-style-def", &[("id", id)]);
        d.add(def, style);
        vec![text, def]
    }
}

/// A time as FCPXML writes it at a timeline's rate.
pub fn fcpxml_time(rate: FrameRate, time: Time) -> String {
    let f = rate.frame().0;
    if time.0 == 0 { return "0s".into(); }
    let exact_rate = f * rate.numerator == Time::PER_SECOND * rate.denominator;
    if exact_rate && time.0 % f == 0 {
        let frames = time.0 / f;
        if let Some(num) = frames.checked_mul(rate.denominator) {
            if num % rate.numerator == 0 { return format!("{}s", num / rate.numerator); }
            return format!("{num}/{}s", rate.numerator);
        }
    }
    fn gcd(a: i64, b: i64) -> i64 { if b == 0 { a.abs() } else { gcd(b, a % b) } }
    let g = gcd(time.0, Time::PER_SECOND);
    let (num, den) = (time.0 / g, Time::PER_SECOND / g);
    if den == 1 { format!("{num}s") } else { format!("{num}/{den}s") }
}
