//! What each reader finds, before it is made to follow the model's rules, as in
//! Core/Sources/EditorCore/Import/ImportBuilder.swift. The readers only translate; the builder puts everything on
//! frames, settles overlaps and turns the result into a `Project` with no problems.

use super::{ImportFormat, ImportedMedia, ImportedProject};
use crate::model::*;
use crate::keyframes::Keyframe;
use crate::time::{FrameRate, Time};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};

/// A colour with its parts 0…1 (RGBA in Looks.swift).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rgba { pub red: f64, pub green: f64, pub blue: f64, pub alpha: f64 }

impl Rgba {
    pub const WHITE: Rgba = Rgba { red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0 };
    pub const CLEAR: Rgba = Rgba { red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0 };
    fn clamped(self) -> Rgba {
        let c = |v: f64| if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 };
        Rgba { red: c(self.red), green: c(self.green), blue: c(self.blue), alpha: c(self.alpha) }
    }
    fn to_value(self) -> Value { json!({"red": self.red, "green": self.green, "blue": self.blue, "alpha": self.alpha}) }
}

/// The parts of a title (TitleContent in Looks.swift) an interchange file can give; the rest is a new title's.
#[derive(Clone, Debug, PartialEq)]
pub struct TitleDraft {
    pub text: String,
    pub font_name: String,
    /// A fraction of the frame's height.
    pub size: f64,
    pub color: Rgba,
    /// "leading", "center" or "trailing".
    pub alignment: &'static str,
}

impl TitleDraft {
    pub fn new(text: String) -> TitleDraft {
        TitleDraft { text, font_name: "HelveticaNeue-Bold".into(), size: 0.08, color: Rgba::WHITE, alignment: "center" }
    }

    /// The clip's `title`, kept in range, as the Swift core writes a `TitleContent` to the project file.
    pub fn to_value(&self) -> Value {
        let size = if self.size.is_finite() { self.size.clamp(0.01, 1.0) } else { 0.08 };
        json!({
            "text": self.text,
            "fontName": self.font_name,
            "size": size,
            "color": self.color.clamped().to_value(),
            "alignment": self.alignment,
            "background": Rgba::CLEAR.to_value(),
            "backgroundStyle": "box",
            "outlineWidth": 0.08,
            "shadowRadius": 0.15,
            "shadowOffsetX": 0,
            "shadowOffsetY": 0.06,
            "uppercase": false,
            "animation": {"inStyle": "none", "outStyle": "none",
                          "inDuration": Time::seconds(0.3), "outDuration": Time::seconds(0.2)},
            "words": [],
            "extrudeOffsetX": 0.05,
            "extrudeOffsetY": 0.05,
            "glowRadius": 0.25,
        })
    }
}

#[derive(Clone, Debug)]
pub struct MediaDraft {
    pub key: String,
    pub id: Id,
    pub name: String,
    pub path: String,
    /// Known from the file; otherwise worked out from where its clips are.
    pub kind: Option<MediaKind>,
    pub duration: Option<Time>,
    pub width: i64,
    pub height: i64,
    pub frame_rate: Option<FrameRate>,
    pub has_audio: Option<bool>,
    /// A nested sequence's: whether anything in it has a picture.
    pub has_video: Option<bool>,
    pub reel: Option<String>,
    pub source_times_are_timecode: bool,
}

impl MediaDraft {
    pub fn new(key: String, name: String, path: String) -> MediaDraft {
        MediaDraft { key, id: Id::new(), name, path, kind: None, duration: None, width: 0, height: 0, frame_rate: None,
                     has_audio: None, has_video: None, reel: None, source_times_are_timecode: false }
    }
}

#[derive(Clone, Debug)]
pub struct RawClip {
    /// The media's key; None for a title.
    pub media: Option<String>,
    pub title: Option<TitleDraft>,
    /// For warnings.
    pub name: String,
    pub start: Time,
    pub duration: Time,
    pub source_start: Time,
    pub speed: f64,
    /// Plays its part of the file backwards (the part itself as for a clip playing forwards).
    pub reversed: bool,
    pub volume: f64,
    pub opacity: f64,
    pub muted: bool,
    pub transform: ClipTransform,
    /// Opacity and volume over time, at source times (the others aren't read).
    pub opacity_keyframes: Vec<Keyframe>,
    pub volume_keyframes: Vec<Keyframe>,
    pub transition_in: Option<Transition>,
    pub fade_in: Time,
    pub fade_out: Time,
}

impl RawClip {
    pub fn new(media: Option<String>, title: Option<TitleDraft>, name: String, start: Time, duration: Time) -> RawClip {
        RawClip { media, title, name, start, duration, source_start: Time::ZERO, speed: 1.0, reversed: false, volume: 1.0, opacity: 1.0,
                  muted: false, transform: ClipTransform::default(), opacity_keyframes: vec![], volume_keyframes: vec![], transition_in: None, fade_in: Time::ZERO,
                  fade_out: Time::ZERO }
    }
}

#[derive(Clone, Debug, Default)]
pub struct TrackDraft {
    pub clips: Vec<RawClip>,
    pub hidden: bool,
    pub muted: bool,
    pub locked: bool,
}

/// A marker as a reader finds it.
#[derive(Clone, Debug)]
pub struct MarkerDraft { pub time: Time, pub name: String, pub color: MarkerColor }

/// A transition of a kind and length (Swift's `Transition(kind:duration:)`, with the kind's own easing).
pub fn transition(kind: TransitionKind, duration: Time) -> Transition { Transition::new(kind, duration) }

/// A nested sequence (a Premiere nested sequence, a Final Cut compound clip): its own tracks, used by compound clips
/// through a media draft of kind `Sequence` under the same key.
#[derive(Clone, Debug)]
pub struct SequenceDraft {
    pub key: String,
    pub name: String,
    pub video: BTreeMap<i64, TrackDraft>,
    pub audio: BTreeMap<i64, TrackDraft>,
}

#[derive(Clone, Debug)]
pub struct ImportBuilder {
    pub name: String,
    pub settings: ProjectSettings,
    /// In the order they were read (a sequence before the ones that use it).
    pub sequences: Vec<SequenceDraft>,
    media: HashMap<String, MediaDraft>,
    media_order: Vec<String>,
    /// Keyed by layer: video lower keys are lower layers; audio lower keys come first (A1).
    pub video: BTreeMap<i64, TrackDraft>,
    pub audio: BTreeMap<i64, TrackDraft>,
    pub markers: Vec<MarkerDraft>,
    warnings: Vec<String>,
    /// Stereo files often come as the same clip on two audio tracks (one per channel): keep one, or it plays twice
    /// as loud.
    pub merge_channel_copies: bool,
    /// In Final Cut Pro 7 XML and EDLs a video clip's sound is its own clip on an audio track, so the video clip
    /// itself is silent.
    pub video_clips_silent: bool,
}

pub const IMAGE_EXTENSIONS: [&str; 14] =
    ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp", "psd", "tga", "exr", "dpx"];

pub fn looks_like_image(path: &str) -> bool {
    IMAGE_EXTENSIONS.contains(&path_extension(path).to_lowercase().as_str())
}

/// The last part of a path, as NSString's `lastPathComponent` gives it.
pub fn last_path_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() { return if path.is_empty() { "" } else { "/" }; }
    trimmed.rsplit('/').next().unwrap_or(trimmed)
}

/// The extension of a path's last part, without its dot ("" when it has none), as NSString's `pathExtension`.
pub fn path_extension(path: &str) -> &str {
    let last = last_path_component(path);
    match last.rfind('.') {
        Some(i) if i > 0 => &last[i + 1..],
        _ => "",
    }
}

/// A path's last part without its extension, as NSString's `deletingPathExtension` of it.
pub fn file_stem(path: &str) -> &str {
    let last = last_path_component(path);
    match last.rfind('.') {
        Some(i) if i > 0 => &last[..i],
        _ => last,
    }
}

impl ImportBuilder {
    pub fn new(name: String, settings: ProjectSettings) -> ImportBuilder {
        ImportBuilder { name, settings, sequences: vec![], media: HashMap::new(), media_order: vec![], video: BTreeMap::new(),
                        audio: BTreeMap::new(), markers: vec![], warnings: vec![], merge_channel_copies: false,
                        video_clips_silent: false }
    }

    pub fn warn(&mut self, text: impl Into<String>) {
        let text = text.into();
        if !self.warnings.contains(&text) { self.warnings.push(text); }
    }

    /// Adds a media file, unless one is already under that key.
    pub fn add_media(&mut self, draft: MediaDraft) {
        if self.media.contains_key(&draft.key) { return; }
        self.media_order.push(draft.key.clone());
        self.media.insert(draft.key.clone(), draft);
    }
    pub fn has_media(&self, key: &str) -> bool { self.media.contains_key(key) }
    pub fn media_for(&self, key: &str) -> Option<&MediaDraft> { self.media.get(key) }

    pub fn add_video(&mut self, clip: RawClip, key: i64) { self.video.entry(key).or_default().clips.push(clip); }
    pub fn add_audio(&mut self, clip: RawClip, key: i64) { self.audio.entry(key).or_default().clips.push(clip); }

    pub fn build(&self) -> ImportedProject { self.clone().make() }

    fn make(mut self) -> ImportedProject {
        let mut project = Project::new(&self.name);
        project.settings = self.settings;
        project.tracks = vec![];

        if self.merge_channel_copies { self.merge_audio_copies(); }

        // What each file is.
        let on_video: HashSet<&String> = std::iter::once(&self.video).chain(self.sequences.iter().map(|s| &s.video))
            .flat_map(|v| v.values()).flat_map(|t| &t.clips).filter_map(|c| c.media.as_ref()).collect();
        let on_audio: HashSet<&String> = std::iter::once(&self.audio).chain(self.sequences.iter().map(|s| &s.audio))
            .flat_map(|v| v.values()).flat_map(|t| &t.clips).filter_map(|c| c.media.as_ref()).collect();
        let mut items: HashMap<String, MediaItem> = HashMap::new();
        for key in &self.media_order {
            if !on_video.contains(key) && !on_audio.contains(key) { continue; }
            let d = &self.media[key];
            let kind = d.kind.unwrap_or_else(|| {
                if looks_like_image(if d.path.is_empty() { &d.name } else { &d.path }) { MediaKind::Image }
                else if on_video.contains(key) { MediaKind::Video } else { MediaKind::Audio }
            });
            let mut has_audio = d.has_audio.unwrap_or(false) || on_audio.contains(key);
            if kind == MediaKind::Image { has_audio = false; }
            if kind == MediaKind::Audio { has_audio = true; }
            items.insert(key.clone(), media_item(d.id, d.name.clone(), kind, d.duration.unwrap_or(Time::ZERO), d.width,
                                                 d.height, d.frame_rate, has_audio));
        }

        let mut counts = Counts::default();
        let silent = self.video_clips_silent;
        // A timeline's tracks, made: tracks with nothing left on them are of no use, but a timeline always has one of
        // each kind; named V1…, A1….
        let make_tracks = |project: &Project, video: &BTreeMap<i64, TrackDraft>, audio: &BTreeMap<i64, TrackDraft>, counts: &mut Counts| {
            let mut made = vec![];
            for draft in video.values() { made.push(make_track(project, draft, TrackKind::Video, &items, silent, counts)); }
            for draft in audio.values() { made.push(make_track(project, draft, TrackKind::Audio, &items, silent, counts)); }
            made.retain(|t: &Track| !t.clips.is_empty());
            if !made.iter().any(|t| t.kind == TrackKind::Video) { made.insert(0, Track::new(TrackKind::Video, String::new())); }
            if !made.iter().any(|t| t.kind == TrackKind::Audio) { made.push(Track::new(TrackKind::Audio, String::new())); }
            let (mut v, mut a) = (0, 0);
            for track in made.iter_mut() {
                track.name = if track.kind == TrackKind::Video { v += 1; format!("V{v}") } else { a += 1; format!("A{a}") };
            }
            made
        };
        // Nested sequences first, each with the transitions inside it.
        let mut nested_tracks: Vec<(&SequenceDraft, Vec<Track>, Vec<PendingTransition>)> = vec![];
        for draft in self.sequences.iter().filter(|d| items.contains_key(&d.key)) {
            let before = counts.pending_transitions.len();
            let tracks = make_tracks(&project, &draft.video, &draft.audio, &mut counts);
            let transitions = counts.pending_transitions.split_off(before);
            nested_tracks.push((draft, tracks, transitions));
        }
        project.tracks = make_tracks(&project, &self.video, &self.audio, &mut counts);

        // Files must be at least as long as what the clips play of them, until the real file says otherwise.
        let mut need: HashMap<Id, Time> = HashMap::new();
        for clip in project.tracks.iter().chain(nested_tracks.iter().flat_map(|n| &n.1)).flat_map(|t| &t.clips) {
            let used = clip.source_start + clip.source_duration();
            let entry = need.entry(clip.media_id).or_insert(Time::ZERO);
            *entry = (*entry).max(used);
        }
        let mut imported = vec![];
        for key in &self.media_order {
            let Some(item) = items.get(key) else { continue };
            let Some(&used) = need.get(&item.id) else { continue };
            let mut item = item.clone();
            if item.kind == MediaKind::Video || item.kind == MediaKind::Audio { item.duration = item.duration.max(used); }
            // A nested sequence's media is made from it (below), with no file to relink.
            if item.kind == MediaKind::Sequence { project.media.push(item); continue; }
            let d = &self.media[key];
            imported.push(ImportedMedia {
                id: item.id, name: item.name.clone(), original_path: d.path.clone(), kind: item.kind, duration: d.duration,
                width: d.width, height: d.height, frame_rate: d.frame_rate, has_audio: item.has_audio, reel: d.reel.clone(),
                source_times_are_timecode: d.source_times_are_timecode,
            });
            project.media.push(item);
        }
        project.media.append(&mut counts.title_items);
        // Every sequence a compound clip uses (directly or inside another), as the compound clips need it.
        for (draft, tracks, _) in &nested_tracks {
            let Some(item) = items.get(&draft.key) else { continue };
            if !need.contains_key(&item.id) { continue; }
            project.nested.push(NestedSequence { id: item.id, name: draft.name.clone(), tracks: tracks.clone(), multicam: None });
        }
        // Sequences that only an unused one held: their media goes too.
        let kept: HashSet<Id> = project.nested.iter().map(|n| n.id).collect();
        project.media.retain(|m| m.kind != MediaKind::Sequence || kept.contains(&m.id));
        if !project.nested.is_empty() { project.refresh_nested_media(); }

        let mut left_out = vec![];
        for (id, t, name) in std::mem::take(&mut counts.pending_transitions) {
            if project.set_transition(id, Some(t)).is_err() { left_out.push(name); }
        }
        for (draft, _, transitions) in &nested_tracks {
            if transitions.is_empty() { continue; }
            let Some(id) = items.get(&draft.key).map(|i| i.id) else { continue };
            let Some(mut view) = project.focused(id) else { continue };
            for (clip, t, name) in transitions {
                if view.set_transition(*clip, Some(*t)).is_err() { left_out.push(name.clone()); }
            }
            project.absorb(view);
        }
        for name in left_out {
            self.warn(format!("A transition into {name} was left out: it isn't between two clips that touch."));
        }

        for marker in &self.markers {
            project.add_marker(marker.time.max(Time::ZERO), &marker.name, marker.color);
        }

        let plural = |n: usize, one: &str, many: &str| if n == 1 { one.to_string() } else { many.to_string() };
        let c = &counts;
        if c.overlaps > 0 {
            self.warn(format!("{} overlapping clip{} shortened so clips on a track don't overlap.", c.overlaps, plural(c.overlaps, " was", "s were")));
        }
        if c.too_short > 0 {
            self.warn(format!("{} clip{} shorter than a frame and left out.", c.too_short, plural(c.too_short, " was", "s were")));
        }
        if c.wrong_track > 0 {
            self.warn(format!("{} clip{} on a kind of track it can't be on and left out.", c.wrong_track, plural(c.wrong_track, " was", "s were")));
        }
        if c.before_media > 0 {
            self.warn(format!("{} clip{} before the start of its file and now starts later.", c.before_media,
                              plural(c.before_media, " started", "s started")));
        }
        ImportedProject { format: ImportFormat::Fcpxml, project, media: imported, warnings: self.warnings }
    }

    /// Drops audio clips that repeat one on an earlier audio track exactly (same file, place and part of the file).
    /// In the main timeline and in each nested sequence.
    fn merge_audio_copies(&mut self) {
        let mut merged = merge_audio_copies(&mut self.audio);
        for s in self.sequences.iter_mut() { merged += merge_audio_copies(&mut s.audio); }
        if merged > 0 {
            self.warn(format!("{merged} audio clip{} repeating another channel of the same file {} merged into one (a video's sound is stereo in one clip here).",
                              if merged == 1 { "" } else { "s" }, if merged == 1 { "was" } else { "were" }));
        }
    }
}

fn merge_audio_copies(audio: &mut BTreeMap<i64, TrackDraft>) -> usize {
    let mut seen: HashSet<(String, Time, Time, Time)> = HashSet::new();
    let mut merged = 0;
    for track in audio.values_mut() {
        track.clips.retain(|clip| {
            let Some(m) = &clip.media else { return true };
            if seen.insert((m.clone(), clip.start, clip.duration, clip.source_start)) { return true; }
            merged += 1;
            false
        });
    }
    merged
}

/// A media item with no file yet (`file_name` "").
#[allow(clippy::too_many_arguments)]
fn media_item(id: Id, name: String, kind: MediaKind, duration: Time, width: i64, height: i64,
              frame_rate: Option<FrameRate>, has_audio: bool) -> MediaItem {
    let mut item: MediaItem = serde_json::from_value(json!({
        "id": id, "name": name, "kind": kind, "fileName": "", "duration": duration, "width": width, "height": height,
        "hasAudio": has_audio,
    })).expect("a media item");
    item.frame_rate = frame_rate;
    item
}

/// A transition to give a clip once every track is made: the clip, the transition, the clip's name for a warning.
type PendingTransition = (Id, Transition, String);

#[derive(Default)]
struct Counts {
    too_short: usize,
    overlaps: usize,
    wrong_track: usize,
    before_media: usize,
    pending_transitions: Vec<PendingTransition>,
    title_items: Vec<MediaItem>,
}

/// The first line of a title's words that isn't empty (Swift's `split(whereSeparator: \.isNewline).first`).
fn first_line(text: &str) -> &str {
    text.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
        .find(|l| !l.is_empty()).unwrap_or("")
}

fn make_track(project: &Project, draft: &TrackDraft, kind: TrackKind, items: &HashMap<String, MediaItem>,
              video_clips_silent: bool, counts: &mut Counts) -> Track {
    let rate = project.settings.frame_rate;
    let frame = rate.frame();
    let mut clips: Vec<Clip> = vec![];
    for raw in &draft.clips {
        let item = if let Some(key) = &raw.media {
            let Some(found) = items.get(key) else { continue };
            found.clone()
        } else {
            let Some(words) = &raw.title else { continue };
            let first = first_line(&words.text);
            let name = if first.is_empty() { "Title".to_string() } else { first.chars().take(40).collect() };
            media_item(Id::new(), name, MediaKind::Title, Time::ZERO, 0, 0, None, false)
        };
        if !Project::fits(&item, kind) { counts.wrong_track += 1; continue; }
        let mut start = rate.snap(raw.start);
        let end = rate.snap(raw.start + raw.duration);
        let mut speed = if raw.speed.is_finite() && raw.speed != 0.0 { raw.speed.abs() } else { 1.0 };
        speed = speed.clamp(Project::SPEED_MIN, Project::SPEED_MAX);
        let mut source = raw.source_start;
        if item.kind == MediaKind::Image || item.kind == MediaKind::Title { speed = 1.0; source = Time::ZERO; }
        if start < Time::ZERO {
            source += (Time::ZERO - start).scaled(speed);
            start = Time::ZERO;
        }
        if source < Time::ZERO {
            // Starts before its file: the clip starts later instead.
            let skip = rate.ceil(Time((-source.0 as f64 / speed).ceil() as i64));
            start += skip;
            source = (source + skip.scaled(speed)).max(Time::ZERO);
            counts.before_media += 1;
        }
        let duration = end - start;
        if duration < frame { counts.too_short += 1; continue; }
        let mut clip = Clip::new(item.id, start, duration);
        clip.source_start = source;
        clip.speed = speed;
        clip.volume = if raw.volume.is_finite() { raw.volume.clamp(0.0, 4.0) } else { 1.0 };
        clip.muted = raw.muted || (video_clips_silent && kind == TrackKind::Video && matches!(item.kind, MediaKind::Video | MediaKind::Sequence));
        clip.opacity = if raw.opacity.is_finite() { raw.opacity.clamp(0.0, 1.0) } else { 1.0 };
        // A broken file can give a place, size or turn that is no number, which can't be saved: left out.
        let t = raw.transform;
        clip.transform = if [t.x, t.y, t.scale, t.rotation].iter().all(|v| v.is_finite()) { t } else { ClipTransform::default() };
        clip.fade_in = raw.fade_in;
        clip.fade_out = raw.fade_out;
        clip.title = if item.kind == MediaKind::Title { raw.title.as_ref().map(|t| t.to_value()) } else { None };
        // Inside what each can be: opacity 0…1, volume 0…4.
        let opacity: Vec<Keyframe> = if kind == TrackKind::Video {
            raw.opacity_keyframes.iter().map(|k| Keyframe { value: k.value.clamp(0.0, 1.0), ..*k }).collect()
        } else { vec![] };
        let volume: Vec<Keyframe> = if matches!(item.kind, MediaKind::Video | MediaKind::Audio) {
            raw.volume_keyframes.iter().map(|k| Keyframe { value: k.value.clamp(0.0, 4.0), ..*k }).collect()
        } else { vec![] };
        if !opacity.is_empty() || !volume.is_empty() {
            let mut k = clip.clip_keyframes();
            k.opacity = opacity;
            k.volume = volume;
            clip.set_clip_keyframes(&k);
        }
        clip.reversed = raw.reversed && matches!(item.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence);
        if kind == TrackKind::Audio { clip.opacity = 1.0; clip.transform = ClipTransform::default(); }
        if item.kind == MediaKind::Title { counts.title_items.push(item.clone()); }
        if let Some(t) = raw.transition_in { counts.pending_transitions.push((clip.id, t, raw.name.clone())); }
        clips.push(clip);
    }
    clips.sort_by_key(|c| c.start);
    // Clips never overlap on a track: a later one is cut back to where the one before ends.
    let mut kept: Vec<Clip> = vec![];
    for mut clip in clips {
        if let Some(last) = kept.last() {
            if clip.start < last.end() {
                counts.overlaps += 1;
                let cut = last.end() - clip.start;
                if clip.duration - cut < frame { continue; }
                clip.source_start += cut.scaled(clip.speed);
                clip.start = last.end();
                clip.duration -= cut;
                clip.fade_in = Time::ZERO;
                counts.pending_transitions.retain(|p| p.0 != clip.id);
            }
        }
        kept.push(clip);
    }
    for clip in kept.iter_mut() { project.clamp_fades(clip); }
    let mut track = Track::new(kind, String::new());
    track.clips = kept;
    track.muted = draft.muted;
    track.hidden = kind == TrackKind::Video && draft.hidden;
    track.locked = draft.locked;
    track
}

/// Time read from interchange files, exactly (ImportTime in ImportBuilder.swift). Absurd values (a broken or hostile
/// file) are refused rather than allowed to overflow.
pub struct ImportTime;

impl ImportTime {
    /// About three years: far longer than any edit, far below where sums of flicks could overflow.
    pub const LIMIT: f64 = 1e8;
    pub const LIMIT_FRAMES: i64 = 1_000_000_000;

    /// "1001/30000s", "5s", "3600s", "0s", "1.5s" (FCPXML).
    pub fn rational(text: Option<&str>) -> Option<Time> {
        let s = text?.trim_matches([' ', '\t']);
        if s.is_empty() { return None; }
        let s = s.strip_suffix('s').unwrap_or(s);
        let parts: Vec<&str> = s.split('/').collect();
        if parts.len() == 1 {
            if let Ok(n) = parts[0].parse::<i64>() { return Self::seconds(n, 1); }
            let v: f64 = parse_double(parts[0])?;
            if !v.is_finite() || v.abs() >= Self::LIMIT { return None; }
            return Some(Time::seconds(v));
        }
        if parts.len() != 2 { return None; }
        let (n, d) = (parts[0].parse::<i64>().ok()?, parts[1].parse::<i64>().ok()?);
        if d == 0 { return None; }
        Self::seconds(n, d)
    }

    /// n/d seconds, exact whenever the result is a whole number of flicks; None when absurdly long.
    pub fn seconds(n: i64, d: i64) -> Option<Time> {
        if d == 0 || (n as f64 / d as f64).abs() >= Self::LIMIT { return None; }
        if let Some(product) = n.checked_mul(Time::PER_SECOND) {
            if product % d == 0 { return Some(Time(product / d)); }
        }
        Some(Time((n as f64 * Time::PER_SECOND as f64 / d as f64).round() as i64))
    }

    /// Frames at a rate; frame counts are kept within `LIMIT` seconds.
    pub fn frames(count: i64, rate: FrameRate) -> Time {
        let n = count.clamp(-Self::LIMIT_FRAMES, Self::LIMIT_FRAMES);
        Self::seconds(n.saturating_mul(rate.denominator), rate.numerator).unwrap_or(Time::ZERO)
    }

    /// A whole number from text, refusing absurd values.
    pub fn integer(text: Option<&str>) -> Option<i64> {
        let v = parse_double(text?.trim())?;
        if !v.is_finite() || v.abs() > Self::LIMIT_FRAMES as f64 { return None; }
        Some(v.round() as i64)
    }

    /// A speed this editor can play, from any number: backwards plays forwards.
    pub fn speed(value: f64) -> f64 {
        if !value.is_finite() || value == 0.0 { return 1.0; }
        value.abs().clamp(Project::SPEED_MIN, Project::SPEED_MAX)
    }

    /// A frame rate a video could really have; None otherwise.
    pub fn sensible(rate: Option<FrameRate>) -> Option<FrameRate> {
        rate.filter(|r| (1.0..=1000.0).contains(&r.per_second()))
    }
}

/// A number as Swift's `Double(String)` reads it (no spaces around it).
pub fn parse_double(s: &str) -> Option<f64> {
    if s.is_empty() || s.starts_with(char::is_whitespace) || s.ends_with(char::is_whitespace) { return None; }
    s.parse::<f64>().ok()
}

/// A whole number as Swift's `Int(String)` reads it.
pub fn parse_int(s: &str) -> Option<i64> { s.parse::<i64>().ok() }

/// A frame's time at a rate (Swift's `FrameRate.time(ofFrame:)`).
pub fn frame_time(rate: FrameRate, index: i64) -> Time { Time(index * rate.frame().0) }
