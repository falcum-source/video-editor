//! Reads Final Cut Pro 7 XML (`xmeml`), which Premiere Pro and DaVinci Resolve write, as
//! Core/Sources/EditorCore/Import/XMEMLImporter.swift does. Times are whole frames at a `timebase`, with `ntsc`
//! meaning the rate is really timebase × 1000/1001. Picture and sound are separate clips on video and audio tracks.

use super::builder::*;
use super::fcpxml::transition_kind_named;
use super::xml_tree::XmlNode;
use super::ImportError;
use crate::model::*;
use crate::easing::Easing;
use crate::keyframes::Keyframe;
use crate::time::FrameRate;
use std::collections::HashMap;

pub fn read(root: &XmlNode, name: &str) -> Result<ImportBuilder, ImportError> {
    if root.name != "xmeml" { return Err(ImportError::Unreadable("not a Final Cut Pro 7 XML file".into())); }
    let mut sequences = vec![];
    top_sequences(root, &mut sequences);
    let sequence = *sequences.iter().find(|s| s.child("media").is_some()).ok_or(ImportError::NoSequence)?;
    let mut reader = Reader::new(root, sequence, name);
    if sequences.len() > 1 {
        let text = format!("The file holds {} sequences; only \u{201C}{}\u{201D} was brought in.", sequences.len(), reader.builder.name);
        reader.builder.warn(text);
    }
    reader.run();
    Ok(reader.builder)
}

/// Sequences that aren't nested inside a clip.
fn top_sequences<'a>(node: &'a XmlNode, out: &mut Vec<&'a XmlNode>) {
    for child in &node.children {
        if child.name == "sequence" { out.push(child) } else if child.name != "clipitem" { top_sequences(child, out) }
    }
}

pub fn rate(node: Option<&XmlNode>) -> Option<FrameRate> {
    let r = node?.child("rate")?;
    let tb = ImportTime::integer(r.value("timebase").as_deref())?;
    if !(1..=1000).contains(&tb) { return None; }
    Some(if r.value("ntsc").map(|v| v.to_uppercase()).as_deref() == Some("TRUE") { FrameRate::new(tb * 1000, 1001) } else { FrameRate::new(tb, 1) })
}

fn int(node: Option<&XmlNode>, name: &str) -> Option<i64> { ImportTime::integer(node?.value(name).as_deref()) }

fn upper(node: &XmlNode, name: &str) -> Option<String> { node.value(name).map(|v| v.to_uppercase()) }

#[derive(Clone, Debug)]
struct Cut { start: i64, end: i64, cut: i64, kind: TransitionKind, alignment: String }

struct Reader<'a> {
    sequence: &'a XmlNode,
    builder: ImportBuilder,
    rate: FrameRate,
    files: HashMap<&'a str, &'a XmlNode>,
    /// Every sequence described in full, by id (a nested one is described once, then referred to by its id).
    sequences_by_id: HashMap<&'a str, &'a XmlNode>,
    /// The nested sequences being read, so one that holds itself isn't read for ever.
    reading: std::collections::HashSet<String>,
    anonymous: usize,
}

impl<'a> Reader<'a> {
    fn new(root: &'a XmlNode, sequence: &'a XmlNode, fallback_name: &str) -> Reader<'a> {
        // The file's own size, not a default.
        let mut settings = ProjectSettings { size_chosen: true, ..ProjectSettings::default() };
        let rate_here = rate(Some(sequence)).unwrap_or(FrameRate::FPS30);
        settings.frame_rate = rate_here;
        let chars = sequence.path(&["media", "video", "format", "samplecharacteristics"]);
        if let (Some(w), Some(h)) = (int(chars, "width"), int(chars, "height")) {
            if w > 0 && h > 0 { settings.width = w; settings.height = h; }
        }
        let title = sequence.value("name").unwrap_or_default();
        let mut builder = ImportBuilder::new(if title.is_empty() { fallback_name.to_string() } else { title }, settings);
        builder.merge_channel_copies = true;
        builder.video_clips_silent = true;
        if rate(Some(sequence)).is_none() { builder.warn("The sequence's frame rate isn't given; 30 frames per second was used."); }
        // A file is described in full once and then referred to by its id.
        let mut all = vec![];
        root.all("file", &mut all);
        let mut files = HashMap::new();
        for file in all {
            if let Some(id) = file.attr("id") {
                if !file.children.is_empty() { files.entry(id).or_insert(file); }
            }
        }
        let mut sequences = vec![];
        root.all("sequence", &mut sequences);
        let mut sequences_by_id = HashMap::new();
        for s in sequences {
            if let Some(id) = s.attr("id") {
                if s.child("media").is_some() { sequences_by_id.entry(id).or_insert(s); }
            }
        }
        Reader { sequence, builder, rate: rate_here, files, sequences_by_id, reading: Default::default(), anonymous: 0 }
    }

    fn run(&mut self) {
        let media = self.sequence.child("media");
        let video: Vec<&XmlNode> = media.and_then(|m| m.child("video")).map(|v| v.children_named("track").collect()).unwrap_or_default();
        for (i, track) in video.into_iter().enumerate() { self.read_track(track, true, i as i64); }
        let audio: Vec<&XmlNode> = media.and_then(|m| m.child("audio")).map(|v| v.children_named("track").collect()).unwrap_or_default();
        for (i, track) in audio.into_iter().enumerate() { self.read_track(track, false, i as i64); }
        for marker in self.sequence.children_named("marker") {
            let Some(at) = int(Some(marker), "in").filter(|a| *a >= 0) else { continue };
            let name = [marker.value("name"), marker.value("comment")].into_iter().flatten().filter(|s| !s.is_empty())
                .collect::<Vec<_>>().join(": ");
            self.builder.markers.push(MarkerDraft { time: ImportTime::frames(at, self.rate), name, color: MarkerColor::Blue });
        }
    }

    fn cut(&mut self, items: &[&XmlNode], i: Option<usize>) -> Option<Cut> {
        let t = *items.get(i?)?;
        if t.name != "transitionitem" { return None; }
        let r = rate(Some(t)).unwrap_or(self.rate);
        let (s, e) = (int(Some(t), "start")?, int(Some(t), "end")?);
        let (s2, e2) = (self.frames_from(s, r), self.frames_from(e, r));
        let alignment = t.value("alignment").map(|a| a.to_lowercase()).unwrap_or_else(|| "center".into());
        let at = if alignment.starts_with("start") { s2 } else if alignment.starts_with("end") { e2 } else { (s2 + e2) / 2 };
        let name = t.path(&["effect", "name"]).or_else(|| t.path(&["effect", "effectid"])).map(|n| n.text.as_str()).unwrap_or("");
        let kind = transition_kind_named(name.trim(), &mut self.builder);
        Some(Cut { start: s2, end: e2, cut: at, kind, alignment })
    }

    fn read_track(&mut self, track: &'a XmlNode, video: bool, key: i64) {
        let mut draft = TrackDraft::default();
        if upper(track, "enabled").as_deref() == Some("FALSE") { if video { draft.hidden = true } else { draft.muted = true } }
        if upper(track, "locked").as_deref() == Some("TRUE") { draft.locked = true; }
        if video { self.builder.video.insert(key, draft); } else { self.builder.audio.insert(key, draft); }

        let items: Vec<&XmlNode> = track.children.iter()
            .filter(|c| matches!(c.name.as_str(), "clipitem" | "transitionitem" | "generatoritem")).collect();
        let is_clip_at = |j: Option<usize>| j.and_then(|j| items.get(j)).is_some_and(|n| n.name != "transitionitem");
        for (i, item) in items.iter().enumerate() {
            if item.name == "transitionitem" { continue; }
            let label = format!("\u{201C}{}\u{201D}", item.value("name").unwrap_or_else(|| "clip".into()));
            if upper(item, "enabled").as_deref() == Some("FALSE") {
                self.builder.warn(format!("The disabled clip {label} was left out."));
                continue;
            }
            let r = rate(Some(item)).unwrap_or(self.rate);
            let before = self.cut(&items, i.checked_sub(1));
            let after = self.cut(&items, Some(i + 1));
            let (Some(mut s), Some(mut e)) = (int(Some(item), "start"), int(Some(item), "end")) else { continue };
            let explicit = s >= 0 && e >= 0;
            s = if s < 0 { before.as_ref().map_or(-1, |b| b.cut) } else { self.frames_from(s, r) };
            e = if e < 0 { after.as_ref().map_or(-1, |a| a.cut) } else { self.frames_from(e, r) };
            if s < 0 && e >= 0 {
                if let (Some(i0), Some(o0)) = (int(Some(item), "in"), int(Some(item), "out")) { s = e - (o0 - i0); }
            }
            if e < 0 && s >= 0 {
                if let (Some(i0), Some(o0)) = (int(Some(item), "in"), int(Some(item), "out")) { e = s + (o0 - i0); }
            }
            if s < 0 || e <= s { continue; }
            let mut raw;
            if item.name == "generatoritem" {
                let Some(title) = self.generator_title(item, &label) else { continue };
                raw = RawClip::new(None, Some(title), label.clone(), ImportTime::frames(s, self.rate), ImportTime::frames(e - s, self.rate));
            } else {
                let Some(media) = self.media_key(item, &label) else { continue };
                raw = RawClip::new(Some(media), None, label.clone(), ImportTime::frames(s, self.rate), ImportTime::frames(e - s, self.rate));
                let in_frame = int(Some(item), "in").unwrap_or(0);
                let out_frame = int(Some(item), "out").unwrap_or(in_frame + e - s);
                let mut speed = 1.0;
                let mut source = ImportTime::frames(in_frame.max(0), r);
                let percent = self.filter_value(item, "timeremap", "speed", &label).filter(|p| *p != 0.0);
                if let Some(percent) = percent {
                    speed = ImportTime::speed(percent / 100.0);
                    if percent < 0.0 || self.filter_value(item, "timeremap", "reverse", &label) == Some(1.0) {
                        raw.reversed = true;
                    }
                    // Some programs give in and out in the file's frames, others in the clip's slowed or sped-up
                    // frames: the length tells which.
                    let timeline = self.frames_to(e - s, r) as f64;
                    let given = (out_frame - in_frame) as f64;
                    if (given - timeline * speed).abs() > (given - timeline).abs() { source = source.scaled(speed); }
                } else if explicit && out_frame > in_frame && self.frames_from(out_frame - in_frame, r) != e - s {
                    speed = ImportTime::speed(self.frames_from(out_frame - in_frame, r) as f64 / (e - s) as f64);
                }
                raw.source_start = source;
                raw.speed = speed;
                if let Some(level) = self.filter_value_animated(item, "audiolevels", "level", &label, true) { raw.volume = level; }
                if let Some(opacity) = self.filter_value_animated(item, "opacity", "opacity", &label, true) { raw.opacity = opacity / 100.0; }
                raw.volume_keyframes = self.filter_keyframes(item, "audiolevels", "level", |v| v);
                raw.opacity_keyframes = self.filter_keyframes(item, "opacity", "opacity", |v| v / 100.0);
                if let Some(motion) = self.basic_motion(item, &label) { raw.transform = motion; }
                self.other_filters(item, &label);
            }
            // Transitions on each side: between two clips, or from or to nothing (a fade).
            if let Some(b) = &before {
                let length = ImportTime::frames(b.end - b.start, self.rate);
                let from_clip = is_clip_at(i.checked_sub(2));
                if b.alignment == "end-black" {
                    // The clip before fades out to black, right before this one: not a way in to this one.
                } else if from_clip && !b.alignment.starts_with("start") { raw.transition_in = Some(transition(b.kind, length)); }
                else { raw.fade_in = length; }
            }
            if let Some(a) = &after {
                let to_clip = is_clip_at(Some(i + 2));
                if !to_clip || a.alignment.starts_with("end") { raw.fade_out = ImportTime::frames(a.end - a.start, self.rate); }
            }
            if video { self.builder.add_video(raw, key) } else { self.builder.add_audio(raw, key) }
        }
    }

    /// Frames at another rate counted in the sequence's frames.
    fn frames_from(&self, n: i64, r: FrameRate) -> i64 {
        if r == self.rate { n } else { (n as f64 * self.rate.per_second() / r.per_second()).round() as i64 }
    }
    fn frames_to(&self, n: i64, r: FrameRate) -> i64 {
        if r == self.rate { n } else { (n as f64 * r.per_second() / self.rate.per_second()).round() as i64 }
    }

    /// A nested sequence, read once into a sequence of its own (a compound clip here); its media's key.
    fn nested_sequence(&mut self, reference: &'a XmlNode, label: &str) -> Option<String> {
        let id = reference.attr("id");
        let content = if reference.child("media").is_some() { Some(reference) } else { id.and_then(|i| self.sequences_by_id.get(i).copied()) };
        let Some(content) = content else {
            self.builder.warn(format!("The nested sequence {label} wasn't brought in."));
            return None;
        };
        // One without an id can't be referred to again: a key of its own.
        if id.is_none() { self.anonymous += 1; }
        let key = format!("sequence:{}", id.map(str::to_string).unwrap_or_else(|| format!("#{}", self.anonymous)));
        if self.builder.has_media(&key) { return Some(key); }
        if self.reading.contains(&key) {
            self.builder.warn(format!("The nested sequence {label} holds itself; it was left out."));
            return None;
        }
        self.reading.insert(key.clone());
        let outer_video = std::mem::take(&mut self.builder.video);
        let outer_audio = std::mem::take(&mut self.builder.audio);
        let media = content.child("media");
        let video: Vec<&XmlNode> = media.and_then(|m| m.child("video")).map(|v| v.children_named("track").collect()).unwrap_or_default();
        for (i, track) in video.into_iter().enumerate() { self.read_track(track, true, i as i64); }
        let audio: Vec<&XmlNode> = media.and_then(|m| m.child("audio")).map(|v| v.children_named("track").collect()).unwrap_or_default();
        for (i, track) in audio.into_iter().enumerate() { self.read_track(track, false, i as i64); }
        let name = content.value("name").filter(|n| !n.is_empty()).unwrap_or_else(|| "Nested sequence".into());
        let has_audio = self.builder.audio.values().any(|t| !t.clips.is_empty());
        let video = std::mem::replace(&mut self.builder.video, outer_video);
        let audio = std::mem::replace(&mut self.builder.audio, outer_audio);
        self.builder.sequences.push(SequenceDraft { key: key.clone(), name: name.clone(), video, audio });
        self.reading.remove(&key);
        let mut d = MediaDraft::new(key.clone(), name, String::new());
        d.kind = Some(MediaKind::Sequence);
        d.duration = int(Some(content), "duration").map(|n| ImportTime::frames(n.max(0), self.rate));
        d.width = self.builder.settings.width;
        d.height = self.builder.settings.height;
        d.frame_rate = Some(self.rate);
        d.has_audio = Some(has_audio);
        self.builder.add_media(d);
        Some(key)
    }

    fn media_key(&mut self, item: &'a XmlNode, label: &str) -> Option<String> {
        if let Some(seq) = item.child("sequence") { return self.nested_sequence(seq, label); }
        let found = item.child("file").and_then(|f| f.attr("id").map(|id| (f, id)))
            .and_then(|(f, id)| self.files.get(id).copied().or(if f.children.is_empty() { None } else { Some(f) }).map(|file| (id, file)));
        let Some((id, file)) = found else {
            self.builder.warn(format!("The clip {label} has no file and was left out."));
            return None;
        };
        let key = format!("file:{id}");
        if self.builder.has_media(&key) { return Some(key); }
        let path = file.value("pathurl").unwrap_or_default();
        let file_name = file.value("name").unwrap_or_else(|| last_path_component(&path).to_string());
        let ext = path_extension(if path.is_empty() { &file_name } else { &path }).to_lowercase();
        if ["prtl", "aegraphic", "mogrt", "prgraphic"].contains(&ext.as_str()) {
            self.builder.warn(format!("The Premiere title or graphic {label} can't be read; it was left out."));
            return None;
        }
        let name = if file_name.is_empty() { item.value("name").unwrap_or_else(|| "Media".into()) } else { file_name.clone() };
        let mut d = MediaDraft::new(key.clone(), name, path.clone());
        let file_rate = rate(Some(file));
        let has_video = file.path(&["media", "video"]).is_some();
        let has_audio = file.path(&["media", "audio"]).is_some();
        d.kind = if looks_like_image(if path.is_empty() { &file_name } else { &path }) { Some(MediaKind::Image) }
            else if has_video { Some(MediaKind::Video) } else if has_audio { Some(MediaKind::Audio) } else { None };
        if d.kind != Some(MediaKind::Image) {
            if let Some(n) = int(Some(file), "duration").filter(|n| *n > 0) { d.duration = Some(ImportTime::frames(n, file_rate.unwrap_or(self.rate))); }
        }
        if has_video || has_audio { d.has_audio = Some(has_audio); }
        let chars = file.path(&["media", "video", "samplecharacteristics"]);
        d.width = int(chars, "width").unwrap_or(0);
        d.height = int(chars, "height").unwrap_or(0);
        if has_video { d.frame_rate = rate(chars).or(file_rate); }
        d.reel = file.path(&["timecode", "reel"]).and_then(|r| r.value("name"));
        self.builder.add_media(d);
        Some(key)
    }

    /// A setting's value from a filter, e.g. the speed of `timeremap` (keyframed values: the first one).
    fn filter_value(&mut self, item: &XmlNode, effect: &str, parameter: &str, label: &str) -> Option<f64> {
        self.filter_value_animated(item, effect, parameter, label, false)
    }

    /// The same, with no warning for keyframes when `animated` (`filter_keyframes` reads them).
    fn filter_value_animated(&mut self, item: &XmlNode, effect: &str, parameter: &str, label: &str, animated: bool) -> Option<f64> {
        for filter in item.children_named("filter") {
            if upper(filter, "enabled").as_deref() == Some("FALSE") { continue; }
            let Some(fx) = filter.child("effect") else { continue };
            if fx.value("effectid").map(|v| v.to_lowercase()).as_deref() != Some(effect) { continue; }
            if let Some(p) = fx.children_named("parameter").find(|p| p.value("parameterid").map(|v| v.to_lowercase()).as_deref() == Some(parameter)) {
                let keyframes: Vec<&XmlNode> = p.children_named("keyframe").collect();
                if keyframes.len() > 1 && !animated {
                    let what = fx.value("name").unwrap_or_else(|| effect.to_string());
                    self.builder.warn(format!("Changes over time to {what} on {label} weren't brought in."));
                }
                let text = p.value("value").or_else(|| keyframes.first().and_then(|k| k.value("value")))?;
                if text.to_uppercase() == "TRUE" { return Some(1.0); }
                if text.to_uppercase() == "FALSE" { return Some(0.0); }
                return parse_double(&text);
            }
        }
        None
    }

    /// A filter setting's keyframes, at the clip's source times (`when` counts the sequence's frames from the start
    /// of the file, as the exporter writes them), straight lines between them. None for one keyframe or none.
    fn filter_keyframes(&self, item: &XmlNode, effect: &str, parameter: &str, value: impl Fn(f64) -> f64) -> Vec<Keyframe> {
        for filter in item.children_named("filter") {
            if upper(filter, "enabled").as_deref() == Some("FALSE") { continue; }
            let Some(fx) = filter.child("effect") else { continue };
            if fx.value("effectid").map(|v| v.to_lowercase()).as_deref() != Some(effect) { continue; }
            if let Some(p) = fx.children_named("parameter").find(|p| p.value("parameterid").map(|v| v.to_lowercase()).as_deref() == Some(parameter)) {
                let mut list: Vec<Keyframe> = vec![];
                for k in p.children_named("keyframe") {
                    let Some(when) = k.value("when").and_then(|w| w.parse::<i64>().ok()) else { continue };
                    let Some(v) = k.value("value").and_then(|v| parse_double(&v)).filter(|v| v.is_finite()) else { continue };
                    list.push(Keyframe::new(ImportTime::frames(when.max(0), self.rate), value(v), Easing::Linear));
                }
                list.sort_by_key(|k| k.time);
                // Two at the same time: the later in the file.
                let mut out: Vec<Keyframe> = vec![];
                for k in list {
                    match out.last_mut() { Some(last) if last.time == k.time => *last = k, _ => out.push(k) }
                }
                return if out.len() > 1 { out } else { vec![] };
            }
        }
        vec![]
    }

    /// Basic Motion's place, size and turn, as the exporter writes them (centre in frame shares, scale in percent).
    /// None when there is none; keyframed ones keep their first value, with a warning.
    fn basic_motion(&mut self, item: &XmlNode, label: &str) -> Option<ClipTransform> {
        for filter in item.children_named("filter") {
            if upper(filter, "enabled").as_deref() == Some("FALSE") { continue; }
            let Some(fx) = filter.child("effect") else { continue };
            if fx.value("effectid").map(|v| v.to_lowercase()).as_deref() != Some("basic") { continue; }
            let mut t = ClipTransform::default();
            let mut animated = false;
            let number = |n: Option<&XmlNode>| n.and_then(|n| n.value("value")).and_then(|v| parse_double(&v)).filter(|v| v.is_finite());
            for p in fx.children_named("parameter") {
                if p.children_named("keyframe").count() > 1 { animated = true; }
                let first = p.children_named("keyframe").next();
                match p.value("parameterid").map(|v| v.to_lowercase()).as_deref() {
                    Some("scale") => if let Some(v) = number(Some(p)).or_else(|| number(first)) { t.scale = v / 100.0 },
                    Some("rotation") => if let Some(v) = number(Some(p)).or_else(|| number(first)) { t.rotation = v },
                    Some("center") => {
                        let value = p.child("value").or_else(|| first.and_then(|f| f.child("value")));
                        if let Some(h) = value.and_then(|v| v.value("horiz")).and_then(|h| parse_double(&h)).filter(|h| h.is_finite()) { t.x = h; }
                        if let Some(v) = value.and_then(|v| v.value("vert")).and_then(|h| parse_double(&h)).filter(|h| h.is_finite()) { t.y = v; }
                    }
                    _ => {}
                }
            }
            if animated { self.builder.warn(format!("Changes over time to the position, size and turn of {label} weren't brought in.")); }
            return Some(t);
        }
        None
    }

    fn other_filters(&mut self, item: &XmlNode, label: &str) {
        for filter in item.children_named("filter") {
            if upper(filter, "enabled").as_deref() == Some("FALSE") { continue; }
            let Some(fx) = filter.child("effect") else { continue };
            let id = fx.value("effectid").map(|v| v.to_lowercase()).unwrap_or_default();
            if ["timeremap", "audiolevels", "opacity", "audiopan"].contains(&id.as_str()) { continue; }
            // Basic Motion is read by `basic_motion`.
            if id == "basic" { continue; }
            self.builder.warn(format!("The effect \u{201C}{}\u{201D} on {label} wasn't brought in.", fx.value("name").unwrap_or(id)));
        }
    }

    /// Final Cut Pro 7's text generators become titles; other generators (colour mattes, slugs) aren't supported.
    fn generator_title(&mut self, item: &XmlNode, label: &str) -> Option<TitleDraft> {
        let fx = item.child("effect")?;
        let param = |id: &str| fx.children_named("parameter").find(|p| p.value("parameterid").map(|v| v.to_lowercase()).as_deref() == Some(id));
        let Some(words) = param("str").and_then(|p| p.value("value")) else {
            self.builder.warn(format!("The generator {label} isn't supported and was left out."));
            return None;
        };
        let mut title = TitleDraft::new(words.replace('\r', "\n"));
        if let Some(font) = param("fontname").and_then(|p| p.value("value")).filter(|f| !f.is_empty()) { title.font_name = font.replace(' ', ""); }
        // Final Cut Pro 7's text sizes are points on a 480-high frame.
        if let Some(size) = param("fontsize").and_then(|p| p.value("value")).and_then(|v| parse_double(&v)) { title.size = size / 480.0; }
        if let Some(c) = param("fontcolor").and_then(|p| p.child("value")) {
            let part = |n: &str| c.value(n).and_then(|v| parse_double(&v)).unwrap_or(255.0) / 255.0;
            title.color = Rgba { red: part("red"), green: part("green"), blue: part("blue"), alpha: part("alpha") };
        }
        title.alignment = match param("alignment").and_then(|p| p.value("value")).as_deref() {
            Some("1") => "leading",
            Some("3") => "trailing",
            _ => "center",
        };
        Some(title)
    }
}
