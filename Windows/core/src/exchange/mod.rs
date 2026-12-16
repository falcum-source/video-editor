//! Writing a project for another editor on a computer, as Core/Sources/EditorCore/Exchange/ExchangeExport.swift:
//! FCPXML (Final Cut Pro, DaVinci Resolve), Final Cut Pro 7 XML (Premiere Pro) and CMX 3600 EDL, the reverse of the
//! importers in import/. Only the edit travels (clips, their places and timing, links, transitions, simple
//! settings); what the other editor has no equivalent for is listed in `ExchangeExport::warnings`.
//!
//! The entry point is `export(project, format, options)`; `package` writes the file with its media as a zip or a
//! folder.

pub mod edl;
pub mod fcpxml;
pub mod package;
pub mod xml_writer;
pub mod xmeml;

use crate::keyframes::{ClipProperty, Keyframe};
use crate::masks::BlendMode;
use crate::model::*;
use crate::time::{Time, TimeRange};
use crate::title::TitleAnimation;
use crate::easing::Easing;
use std::collections::{BTreeMap, HashMap, HashSet};

/// The interchange files a project can be written as.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ExchangeFormat {
    /// FCPXML 1.10: Final Cut Pro 10.6 and later, DaVinci Resolve, LumaFusion.
    Fcpxml,
    /// Final Cut Pro 7 XML (`xmeml` version 4): Premiere Pro, DaVinci Resolve, Avid (through a converter).
    Xmeml,
    /// CMX 3600 EDL: any editor; only the first video track and up to four audio tracks, cuts and dissolves.
    Edl,
}

impl ExchangeFormat {
    pub const ALL: [ExchangeFormat; 3] = [ExchangeFormat::Fcpxml, ExchangeFormat::Xmeml, ExchangeFormat::Edl];

    pub fn raw(self) -> &'static str {
        match self { ExchangeFormat::Fcpxml => "fcpxml", ExchangeFormat::Xmeml => "xmeml", ExchangeFormat::Edl => "edl" }
    }

    pub fn title(self) -> &'static str {
        match self {
            ExchangeFormat::Fcpxml => "Final Cut Pro / DaVinci Resolve (FCPXML)",
            ExchangeFormat::Xmeml => "Premiere Pro (XML)",
            ExchangeFormat::Edl => "EDL (CMX 3600)",
        }
    }

    /// The action that opens the export with this format chosen (the iPad's ActionList).
    pub fn action_id(self) -> &'static str {
        match self {
            ExchangeFormat::Fcpxml => "file.exportFCPXML",
            ExchangeFormat::Xmeml => "file.exportPremiereXML",
            ExchangeFormat::Edl => "file.exportEDL",
        }
    }

    pub fn from_action_id(id: &str) -> Option<ExchangeFormat> { Self::ALL.into_iter().find(|f| f.action_id() == id) }

    pub fn file_extension(self) -> &'static str {
        match self { ExchangeFormat::Fcpxml => "fcpxml", ExchangeFormat::Xmeml => "xml", ExchangeFormat::Edl => "edl" }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExchangeOptions {
    /// The folder beside the file that holds the media; paths in the file are relative to it ("Media/Beach.mov").
    pub media_folder: String,
    /// When set, media paths are absolute `file://` URLs in this folder (a URL such as "file:///D:/Footage/")
    /// instead, where the files will be on the computer that opens the file.
    pub media_base_url: Option<String>,
    /// The timecode hour the timeline starts at in an EDL and Final Cut Pro 7 XML (1: 01:00:00:00, the usual).
    pub start_hour: i64,
}

impl Default for ExchangeOptions {
    fn default() -> Self { ExchangeOptions { media_folder: "Media".into(), media_base_url: None, start_hour: 1 } }
}

impl ExchangeOptions {
    pub fn new(media_folder: &str, media_base_url: Option<String>, start_hour: i64) -> ExchangeOptions {
        ExchangeOptions { media_folder: media_folder.into(), media_base_url, start_hour: start_hour.clamp(0, 23) }
    }
}

/// A media file the exported file refers to.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ExchangeMediaFile {
    pub media_id: Id,
    /// The file's name in the project's media folder ("" for media that isn't linked).
    pub project_file_name: String,
    /// Its name in the exported media folder: the media's own name, made unique.
    pub exported_name: String,
}

/// A written interchange file.
#[derive(Clone, Debug, PartialEq)]
pub struct ExchangeExport {
    pub format: ExchangeFormat,
    /// "Holiday.fcpxml": the project's name made safe for a file name.
    pub file_name: String,
    pub data: Vec<u8>,
    /// Every file with media the file refers to, in the order first used.
    pub media: Vec<ExchangeMediaFile>,
    /// What couldn't be written, or was changed to fit, in plain words for the user.
    pub warnings: Vec<String>,
}

impl ExchangeExport {
    pub fn text(&self) -> String { String::from_utf8_lossy(&self.data).into_owned() }
}

/// Writes the project's main timeline (nested sequences go in as compound clips).
pub fn export(project: &Project, format: ExchangeFormat, options: &ExchangeOptions) -> ExchangeExport {
    let mut context = Context::new(project, options);
    let text = match format {
        ExchangeFormat::Fcpxml => fcpxml::write(&mut context),
        ExchangeFormat::Xmeml => xmeml::write(&mut context),
        ExchangeFormat::Edl => edl::write(&mut context),
    };
    let used = context.used_media.iter().filter_map(|&id| {
        let item = project.media_item(id)?;
        let name = context.names.get(&id)?;
        Some(ExchangeMediaFile { media_id: id, project_file_name: item.file_name.clone(), exported_name: name.clone() })
    }).collect();
    if context.unlinked > 0 {
        let what = if context.unlinked == 1 {
            "1 media file isn't linked; the file names it, but it can't be included".to_string()
        } else {
            format!("{} media files aren't linked; the file names them, but they can't be included", context.unlinked)
        };
        context.warnings.note(&what, None);
    }
    ExchangeExport {
        format, file_name: format!("{}.{}", safe_file_name(&project.name), format.file_extension()),
        data: text.into_bytes(), media: used, warnings: context.warnings.list(),
    }
}

/// Things the other editor can't have, gathered by kind with the clips they are on.
#[derive(Clone, Debug, Default)]
pub(crate) struct Warnings {
    order: Vec<String>,
    clips: HashMap<String, Vec<String>>,
}

impl Warnings {
    pub(crate) fn note(&mut self, what: &str, clip: Option<&str>) {
        if !self.clips.contains_key(what) {
            self.order.push(what.into());
            self.clips.insert(what.into(), vec![]);
        }
        if let Some(clip) = clip {
            let list = self.clips.get_mut(what).expect("just made");
            if !list.iter().any(|c| c == clip) { list.push(clip.into()); }
        }
    }

    pub(crate) fn list(&self) -> Vec<String> {
        self.order.iter().map(|what| {
            let names = &self.clips[what];
            if names.is_empty() { return format!("{what}."); }
            let mut text = names.iter().take(3).map(|n| format!("\u{201C}{n}\u{201D}")).collect::<Vec<_>>().join(", ");
            if names.len() > 3 { text += &format!(" and {} more", names.len() - 3); }
            format!("{what} ({text}).")
        }).collect()
    }
}

/// A transition as it plays (`Project.playedTransitions`).
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Played {
    pub kind: TransitionKind,
    pub outgoing: Clip,
    pub window: TimeRange,
}

/// "a.MOV" → ("a", "MOV"), as NSString's path extension (none for ".hidden" or "name.").
pub(crate) fn split_extension(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(i) if i > 0 && i + 1 < name.len() && !name[i + 1..].contains('/') => (&name[..i], &name[i + 1..]),
        _ => (name, ""),
    }
}

/// A name a file can have on any computer: no slashes, colons or control characters, not starting with a dot.
pub fn safe_file_name(name: &str) -> String {
    const BAD: &str = "/\\:*?\"<>|";
    let replaced: String = name.chars().map(|c| if BAD.contains(c) || c.is_control() || is_format_char(c) { '-' } else { c }).collect();
    let mut out = replaced.trim().to_string();
    while out.starts_with('.') { out.remove(0); }
    if out.chars().count() > 120 { out = out.chars().take(120).collect(); }
    if out.is_empty() { "Project".into() } else { out }
}

/// Unicode's format characters (Cf), which Foundation counts as control characters.
fn is_format_char(c: char) -> bool {
    matches!(c as u32, 0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x180E | 0x200B..=0x200F | 0x202A..=0x202E
        | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF | 0xFFF9..=0xFFFB)
}

/// A path made safe for a URL as Foundation's `urlPathAllowed` (less ";?#") leaves it.
pub(crate) fn percent_encode(s: &str) -> String {
    const ALLOWED: &str = "!$&'()*+,-./:=@_~";
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || ALLOWED.as_bytes().contains(&b) { out.push(b as char); } else { out += &format!("%{b:02X}"); }
    }
    out
}

/// What every exporter shares: the project, readable names for its media files, the warnings, and the timelines
/// made ready to write (`timeline`).
pub(crate) struct Context<'a> {
    pub project: &'a Project,
    pub options: ExchangeOptions,
    /// The exported file name for every media item with a file.
    pub names: HashMap<Id, String>,
    pub warnings: Warnings,
    pub used_media: Vec<Id>,
    used_set: HashSet<Id>,
    pub unlinked: usize,
}

impl<'a> Context<'a> {
    pub(crate) fn new(project: &'a Project, options: &ExchangeOptions) -> Context<'a> {
        let mut names = HashMap::new();
        let mut taken: HashSet<String> = HashSet::new();
        for item in project.media.iter().filter(|m| m.has_file()) {
            let ext = split_extension(&item.file_name).1.to_string();
            let mut base = safe_file_name(&item.name);
            let (stem, own) = split_extension(&base);
            if !ext.is_empty() && own.to_lowercase() == ext.to_lowercase() { base = stem.to_string(); }
            if base.is_empty() { base = "Media".into(); }
            let mut name = if ext.is_empty() { base.clone() } else { format!("{base}.{ext}") };
            let mut n = 2;
            while taken.contains(&name.to_lowercase()) {
                name = if ext.is_empty() { format!("{base} {n}") } else { format!("{base} {n}.{ext}") };
                n += 1;
            }
            taken.insert(name.to_lowercase());
            names.insert(item.id, name);
        }
        Context { project, options: options.clone(), names, warnings: Warnings::default(), used_media: vec![], used_set: HashSet::new(), unlinked: 0 }
    }

    pub(crate) fn use_item(&mut self, item: &MediaItem) {
        if !item.has_file() || !self.used_set.insert(item.id) { return; }
        self.used_media.push(item.id);
        if item.file_name.is_empty() { self.unlinked += 1; }
    }

    /// Where a media file is, as the exported file should say it: relative to the file ("Media/Beach.mov") or, with
    /// `media_base_url`, an absolute file URL.
    pub(crate) fn media_url(&self, item: &MediaItem) -> String {
        let name = self.names.get(&item.id).cloned().unwrap_or_else(|| item.name.clone());
        if let Some(base) = &self.options.media_base_url {
            let base = if base.ends_with('/') { base.clone() } else { format!("{base}/") };
            return base + &percent_encode(&name);
        }
        let relative = if self.options.media_folder.is_empty() { name } else { format!("{}/{}", self.options.media_folder, name) };
        percent_encode(&relative)
    }

    /// A clip's name for warnings and the file: its media's name, or a title's first words.
    pub(crate) fn label(&self, clip: &Clip) -> String {
        if let Some(text) = clip.title_text() {
            let first = text.split(is_newline).find(|l| !l.is_empty()).unwrap_or("");
            return if first.is_empty() { "Title".into() } else { first.chars().take(40).collect() };
        }
        self.project.media_item(clip.media_id).map(|m| m.name.clone()).unwrap_or_else(|| "Clip".into())
    }

    // MARK: Timelines made ready to write

    /// A timeline as the exporters write it: a video clip that plays its own sound gets that sound as a linked clip
    /// of its own on an extra audio track, and is silenced.
    pub(crate) fn timeline(&self, tracks: &[Track]) -> Vec<Track> {
        let mut out = tracks.to_vec();
        let mut extra: BTreeMap<usize, Track> = BTreeMap::new();
        for (t, track) in out.iter_mut().enumerate() {
            if track.kind != TrackKind::Video { continue; }
            for c in 0..track.clips.len() {
                let clip = track.clips[c].clone();
                if clip.muted || !self.plays_own_sound(&clip, tracks) { continue; }
                let mut sound = clip.clone();
                sound.id = Id::new();
                let link = clip.link_id.unwrap_or_default();
                sound.link_id = Some(link);
                sound.opacity = 1.0;
                sound.transform = ClipTransform::default();
                sound.effects = vec![];
                sound.masks = vec![];
                let volume = crate::keyframes::ClipKeyframes { volume: clip.keys_of(ClipProperty::Volume), ..Default::default() };
                sound.set_clip_keyframes(&volume);
                sound.title = None;
                sound.graphic = None;
                track.clips[c].link_id = Some(link);
                track.clips[c].muted = true;
                track.clips[c].audio_effects = vec![];
                let name = format!("{} sound", track.name);
                extra.entry(t).or_insert_with(|| Track::new(TrackKind::Audio, name)).clips.push(sound);
            }
        }
        out.extend(extra.into_values());
        out
    }

    /// `Project::plays_own_sound`, for any timeline (a nested sequence's too).
    pub(crate) fn plays_own_sound(&self, clip: &Clip, tracks: &[Track]) -> bool {
        if !self.project.has_sound(clip) { return false; }
        let Some(link) = clip.link_id else { return true };
        !tracks.iter().any(|t| t.kind == TrackKind::Audio && t.clips.iter().any(|c| c.link_id == Some(link) && c.media_id == clip.media_id))
    }

    /// The transitions that play on a track, by the id of the clip they lead into.
    pub(crate) fn transitions(&self, tracks: &[Track], t: usize) -> HashMap<Id, Played> {
        let mut out = HashMap::new();
        let Some(track) = tracks.get(t) else { return out };
        let clips = &track.clips;
        let rate = self.project.settings.frame_rate;
        let frame = rate.frame();
        let mut last_end: Option<Time> = None;
        for i in 1..clips.len() {
            let Some(transition) = clips[i].transition_in else { continue };
            if clips[i - 1].end() != clips[i].start { continue; }
            // A switched-off clip on either side plays no transition (Project::played_transitions).
            if !clips[i - 1].enabled || !clips[i].enabled { continue; }
            let free = clips[i].start - clips[i - 1].start.max(last_end.unwrap_or(Time::ZERO));
            let mut d = rate.floor(transition.duration.min(clips[i - 1].duration).min(clips[i].duration).min(Time(free.0 * 2 + 1)));
            while d > Time::ZERO && rate.floor(Time(d.0 / 2)) > free { d -= frame; }
            if d < frame { continue; }
            let start = clips[i].start - rate.floor(Time(d.0 / 2));
            let window = TimeRange::new(start, d);
            last_end = Some(window.end());
            out.insert(clips[i].id, Played { kind: transition.kind, outgoing: clips[i - 1].clone(), window });
        }
        out
    }

    /// The tracks a compound clip shows: its sequence's, or for a multicam clip only its angle's picture and the
    /// sound it plays.
    pub(crate) fn sequence_tracks(&self, clip: &Clip) -> Option<Vec<Track>> {
        let seq = self.project.nested_sequence(clip.media_id)?;
        let (Some(multicam), Some(a)) = (&seq.multicam, clip.multicam_angle) else { return Some(seq.tracks.clone()) };
        if a < 0 || a as usize >= multicam.angles.len() { return Some(seq.tracks.clone()); }
        let angle = &multicam.angles[a as usize];
        let audio = multicam.audio_angle;
        let sound = if multicam.audio_follows_video || audio < 0 || audio as usize >= multicam.angles.len() {
            angle
        } else {
            &multicam.angles[audio as usize]
        };
        let keep: HashSet<Id> = [angle.video_track_id, sound.audio_track_id].into_iter().flatten().collect();
        Some(seq.tracks.iter().filter(|t| keep.contains(&t.id)).cloned().collect())
    }

    /// Notes what a clip has that these files can't hold. `ramps_written`: whether a speed ramp can be written
    /// (FCPXML) or becomes the average speed.
    pub(crate) fn note_unsupported(&mut self, clip: &Clip, kind: TrackKind, ramps_written: bool, keyframes_written: &[ClipProperty],
                                   eased_keyframes_written: bool) {
        let name = self.label(clip);
        let name = Some(name.as_str());
        let item_kind = self.project.media_item(clip.media_id).map(|m| m.kind);
        let w = &mut self.warnings;
        if kind == TrackKind::Video {
            if !clip.effects.is_empty() { w.note("Effects aren't in the file", name); }
            if !clip.color_adjustment().is_identity() { w.note("Colour adjustments aren't in the file", name); }
            if !clip.masks.is_empty() { w.note("Masks aren't in the file", name); }
            if clip.blend() != BlendMode::Normal { w.note("Blend modes aren't in the file", name); }
            if clip.stabilization.is_some() { w.note("Stabilisation isn't in the file", name); }
            if clip.graphic.is_some() { w.note("Graphics' shapes aren't in the file; their words are", name); }
            if clip.transform.fit == FitMode::Stretch { w.note("Stretched clips are fitted instead", name); }
            if item_kind == Some(MediaKind::Sequence) && clip.multicam_angle.is_some() {
                w.note("Multicam clips are written as compound clips of the angle in use", name);
            }
        }
        if !clip.audio_effects.is_empty() && kind == TrackKind::Audio { w.note("Sound effects aren't in the file", name); }
        if clip.speed_ramp.is_some() && !ramps_written { w.note("Speed ramps are written as the clip's average speed", name); }
        if clip.freeze && !ramps_written { w.note("Freeze frames are written as a still of normal speed", name); }
        let keys = clip.clip_keyframes();
        for property in ClipProperty::ALL {
            let list = keys.get(property);
            if list.is_empty() || (property == ClipProperty::Volume) != (kind == TrackKind::Audio) { continue; }
            if !keyframes_written.contains(&property) {
                w.note(&format!("Changes over time to {} aren't in the file", exchange_name(property)), name);
            } else if !eased_keyframes_written && list[..list.len() - 1].iter().any(|k| k.easing != Easing::Linear) {
                w.note("Keyframe curves are written as straight lines", name);
            }
        }
        if let Some(title) = clip.title_content() {
            if title.animation != TitleAnimation::default() { w.note("Title animations aren't in the file", name); }
            if title.background.alpha > 0.0 { w.note("Boxes behind titles aren't in the file", name); }
            if title.highlight.is_some() || title.highlight_background.is_some() || title.emphasis_color.is_some() {
                w.note("Word highlights aren't in the file", name);
            }
        }
    }

    /// Where a keyframe (at a source time) is on the timeline; None when the clip's timing isn't a straight line
    /// (ramp, reverse, freeze), where keyframes can't be placed exactly.
    pub(crate) fn timeline_time(&self, keyframe: &Keyframe, clip: &Clip) -> Option<Time> {
        if clip.speed_ramp.is_some() || clip.reversed || clip.freeze || clip.speed <= 0.0 { return None; }
        Some(clip.start + (keyframe.time - clip.source_start).scaled(1.0 / clip.speed))
    }

    /// The clip's average speed (ramps included); negative when reversed. 0 for a freeze frame.
    pub(crate) fn average_speed(&self, clip: &Clip) -> f64 {
        if clip.freeze { return 0.0; }
        let source = clip.source_duration();
        if clip.duration <= Time::ZERO { return 1.0; }
        let speed = source.0 as f64 / clip.duration.0 as f64;
        if clip.reversed { -speed } else { speed }
    }
}

/// Swift's `Character.isNewline`.
pub(crate) fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

fn exchange_name(p: ClipProperty) -> &'static str {
    match p {
        ClipProperty::Opacity => "opacity",
        ClipProperty::Volume => "volume",
        ClipProperty::Scale => "size",
        ClipProperty::X | ClipProperty::Y => "position",
        ClipProperty::Rotation => "rotation",
    }
}

/// Swift's `Double` description for the numbers these files hold (rounded to 4 decimals): "1", "0.75", "-6.0206".
pub(crate) fn number(v: f64) -> String {
    let r = (v * 10_000.0).round() / 10_000.0;
    if r == r.round() && r.abs() < 1e15 { return format!("{}", r as i64); }
    format!("{r}")
}

/// A gain as decibels, as FCPXML writes it.
pub(crate) fn decibels(gain: f64) -> String {
    if gain <= 0.000_016 { return "-96dB".into(); }
    number((20.0 * gain.log10()).min(12.0)) + "dB"
}

pub(crate) fn has_audio(item: &MediaItem) -> bool {
    item.kind == MediaKind::Audio || ((item.kind == MediaKind::Video || item.kind == MediaKind::Sequence) && item.has_audio)
}

/// How far into each file the project's clips play (an asset is at least that long).
pub(crate) fn used_ends(project: &Project) -> HashMap<Id, Time> {
    let mut out: HashMap<Id, Time> = HashMap::new();
    for clip in project.every_clip() {
        let end = clip.source_start + clip.source_duration();
        let e = out.entry(clip.media_id).or_insert(Time::ZERO);
        *e = (*e).max(end);
    }
    out
}
