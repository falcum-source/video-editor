//! The project, as in Core/Sources/EditorCore/Model.swift. It reads and writes the same project file as the iPhone
//! and iPad app. A clip's look (effects, keyframes, masks, colour, a title's words) is kept as the JSON Swift writes
//! and read and changed through its types (effects.rs, keyframes.rs, masks.rs, color.rs, title.rs); fields a newer
//! iPad app adds are kept as they are read, so a project made there loses nothing when it is saved here.

use crate::easing::Easing;
use crate::time::{FrameRate, Time, TimeRange};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Value};
use std::fmt;

/// An id, written in capitals as Swift writes them.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Id(pub uuid::Uuid);

impl Id {
    pub fn new() -> Id { Id(uuid::Uuid::new_v4()) }
    pub fn parse(s: &str) -> Option<Id> { uuid::Uuid::parse_str(s).ok().map(Id) }
}
impl Default for Id { fn default() -> Self { Id::new() } }
impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut buf = [0u8; 36];
        f.write_str(self.0.hyphenated().encode_upper(&mut buf))
    }
}
impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { fmt::Display::fmt(self, f) }
}
impl Serialize for Id {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> { s.serialize_str(&self.to_string()) }
}
impl<'de> Deserialize<'de> for Id {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        Id::parse(&s).ok_or_else(|| serde::de::Error::custom(format!("not an id: {s}")))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaKind {
    Video, Audio, Image,
    /// Text drawn by the app: no file, and its words are on the clip (`Clip::title`).
    Title,
    /// An adjustment layer: no file and no picture of its own; its look applies to what is drawn under it.
    Adjustment,
    /// A nested sequence (compound clip): the media item's id is that of a `NestedSequence` in `Project::nested`.
    Sequence,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaItem {
    pub id: Id,
    pub name: String,
    pub kind: MediaKind,
    /// The file's name inside the project's media folder.
    pub file_name: String,
    /// Zero for a picture (it can be shown for any length).
    pub duration: Time,
    pub width: i64,
    pub height: i64,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub frame_rate: Option<FrameRate>,
    pub has_audio: bool,
    /// Fields this app doesn't know yet (newer iPad features): kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

impl MediaItem {
    /// A media item with nothing read from a file yet (no size, frame rate or sound).
    pub fn new(name: &str, kind: MediaKind, file_name: &str, duration: Time) -> MediaItem {
        MediaItem { id: Id::new(), name: name.into(), kind, file_name: file_name.into(), duration, width: 0, height: 0,
                    frame_rate: None, has_audio: false, extra: Default::default() }
    }
    /// For a moving picture (an animated GIF, APNG or WebP): its frames' timing (still.rs); None for everything
    /// else. Kept in `extra` as the iPad writes it (as are `beats` and HDR's `color`, which only the iPad reads).
    pub fn animation(&self) -> Option<crate::still::StillAnimation> {
        serde_json::from_value(self.extra.get("animation")?.clone()).ok()
    }
    /// No file behind it: a title, an adjustment layer or a nested sequence.
    pub fn has_file(&self) -> bool { !matches!(self.kind, MediaKind::Title | MediaKind::Adjustment | MediaKind::Sequence) }
    /// Can be stretched to any length (a new clip of it gets `Project::STILL_DURATION`).
    pub fn has_no_length(&self) -> bool { matches!(self.kind, MediaKind::Image | MediaKind::Title | MediaKind::Adjustment) }
    /// Plays a piece of something with a length of its own: a video, a sound or a nested sequence.
    pub fn has_length(&self) -> bool { matches!(self.kind, MediaKind::Video | MediaKind::Audio | MediaKind::Sequence) }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum FitMode { #[default] Fit, Fill, Stretch, Original }

impl FitMode {
    pub const ALL: [FitMode; 4] = [FitMode::Fit, FitMode::Fill, FitMode::Stretch, FitMode::Original];
    pub fn title(self) -> &'static str {
        match self { FitMode::Fit => "Fit", FitMode::Fill => "Fill", FitMode::Stretch => "Stretch", FitMode::Original => "Original size" }
    }
}

/// Where a clip's picture sits in the frame. Position is in frame widths/heights from the centre.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct ClipTransform {
    pub x: f64,
    pub y: f64,
    pub scale: f64,
    /// Degrees, clockwise.
    pub rotation: f64,
    #[serde(default)]
    pub fit: FitMode,
}
impl Default for ClipTransform {
    fn default() -> Self { ClipTransform { x: 0.0, y: 0.0, scale: 1.0, rotation: 0.0, fit: FitMode::Fit } }
}

pub use crate::transitions::{Transition, TransitionDirection, TransitionKind};

fn identity_color() -> Value { crate::color::ColorAdjustment::default().to_value() }
fn no_keyframes() -> Value { serde_json::to_value(crate::keyframes::ClipKeyframes::default()).expect("keyframes always encode") }
fn normal_blend() -> Value { json!("normal") }
fn one() -> f64 { 1.0 }

/// A piece of a media file placed on a track.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Clip {
    pub id: Id,
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    /// Where it starts on the timeline.
    pub start: Time,
    /// How long it lasts on the timeline.
    pub duration: Time,
    /// Where in the media it starts.
    pub source_start: Time,
    pub speed: f64,
    pub volume: f64,
    pub muted: bool,
    pub opacity: f64,
    pub transform: ClipTransform,
    #[serde(default)]
    pub fade_in: Time,
    #[serde(default)]
    pub fade_out: Time,
    #[serde(default = "identity_color")]
    pub color: Value,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub transition_in: Option<Transition>,
    /// A title's words and look (`TitleContent`, title.rs).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub title: Option<Value>,
    #[serde(default)]
    pub effects: Vec<Value>,
    #[serde(default = "no_keyframes")]
    pub keyframes: Value,
    #[serde(default = "normal_blend")]
    pub blend_mode: Value,
    #[serde(default)]
    pub masks: Vec<Value>,
    #[serde(default)]
    pub audio_effects: Vec<Value>,
    #[serde(rename = "linkID", skip_serializing_if = "Option::is_none", default)]
    pub link_id: Option<Id>,
    /// Speed that changes over the clip (see remap.rs); None: it plays at `speed` throughout.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub speed_ramp: Option<Vec<SpeedKey>>,
    /// Plays its piece of the media backwards (`source_start` is still the piece's earliest moment).
    #[serde(default)]
    pub reversed: bool,
    /// A still of one frame of its media (at `source_start`) for its whole length, with no sound.
    #[serde(default)]
    pub freeze: bool,
    /// How it is drawn where it plays slower than its media's frames.
    #[serde(default)]
    pub slow_motion_quality: SlowMotionQuality,
    /// For a clip of a multicam sequence: the angle it shows (an index into its angles); None for every other clip.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub multicam_angle: Option<i64>,
    /// Steadies the picture (Stabilize.swift); made and changed on the iPad only, so kept as it is read.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub stabilization: Option<Value>,
    /// For a graphic (a title clip drawn as shapes, graphics.rs): its shapes, under the title's words.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub graphic: Option<crate::graphics::GraphicContent>,
    /// Clips with the same group id are one group (groups.rs); None: not grouped.
    #[serde(rename = "groupID", skip_serializing_if = "Option::is_none", default)]
    pub group_id: Option<Id>,
    /// Which sound track of its media it plays, for media with several (audio_streams.rs): None the first,
    /// `Clip::ALL_AUDIO_STREAMS` all of them mixed.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub audio_stream: Option<i64>,
    /// Switched off (Premiere's Disable Clip): in place and the same length, but not drawn, heard or exported.
    #[serde(default = "yes")]
    pub enabled: bool,
    /// Its own name for the timeline; None: its media's.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub name: Option<String>,
    /// A label colour (`ClipLabel`'s raw name); None: none. One this version doesn't know reads as none.
    #[serde(skip_serializing_if = "Option::is_none", default, deserialize_with = "known_label")]
    pub label: Option<String>,
    /// Fields this app doesn't know yet (newer iPad features): kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

impl Clip {
    pub fn new(media_id: Id, start: Time, duration: Time) -> Clip {
        Clip {
            id: Id::new(), media_id, start, duration, source_start: Time::ZERO, speed: 1.0, volume: 1.0,
            muted: false, opacity: 1.0, transform: ClipTransform::default(), fade_in: Time::ZERO,
            fade_out: Time::ZERO, color: identity_color(), transition_in: None, title: None, effects: vec![],
            keyframes: no_keyframes(), blend_mode: normal_blend(), masks: vec![], audio_effects: vec![], link_id: None,
            speed_ramp: None, reversed: false, freeze: false, slow_motion_quality: SlowMotionQuality::FrameSampling,
            multicam_angle: None, stabilization: None, graphic: None, group_id: None, audio_stream: None,
            enabled: true, name: None, label: None,
            extra: Default::default(),
        }
    }
    pub fn end(&self) -> Time { self.start + self.duration }
    pub fn range(&self) -> TimeRange { TimeRange::new(self.start, self.duration) }
    /// How much of the media file it plays (with its speed ramp; none for a freeze frame).
    pub fn source_duration(&self) -> Time {
        if self.is_remapped() { self.source_offset(self.duration) } else { self.duration.scaled(self.speed) }
    }
    pub fn source_range(&self) -> TimeRange { TimeRange::new(self.source_start, self.source_duration()) }
    /// Where in the media a timeline time falls (ramps, reverse and freeze frames included, see remap.rs).
    pub fn source_time(&self, t: Time) -> Time {
        if self.is_remapped() { self.remapped_source_time(t) } else { self.source_start + (t - self.start).scaled(self.speed) }
    }

    /// New ids for its effects, masks and sound effects (a copy of a clip must not share them).
    pub(crate) fn renew_effect_ids(&mut self) {
        for list in [&mut self.effects, &mut self.masks, &mut self.audio_effects] {
            for item in list.iter_mut() {
                if let Some(obj) = item.as_object_mut() { obj.insert("id".into(), json!(Id::new())); }
            }
        }
    }
    pub(crate) fn reset_look(&mut self) {
        self.opacity = 1.0;
        self.transform = ClipTransform::default();
        self.color = identity_color();
        self.title = None;
        self.effects.clear();
        let volume = self.keys_of(crate::keyframes::ClipProperty::Volume);
        self.set_clip_keyframes(&crate::keyframes::ClipKeyframes { volume, ..Default::default() });
        self.blend_mode = normal_blend();
        self.masks.clear();
    }
}

/// One point of a speed ramp.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct SpeedKey {
    /// Clip time: since the clip's start on the timeline.
    pub time: Time,
    /// Times the media's own speed (`Project::SPEED_MIN`…`SPEED_MAX`).
    pub speed: f64,
    /// How the speed goes on to the next key.
    pub easing: Easing,
}

/// How a clip slowed down below its media's frame rate is drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum SlowMotionQuality { #[default] FrameSampling, FrameBlending, OpticalFlow }

impl SlowMotionQuality {
    pub const ALL: [SlowMotionQuality; 3] =
        [SlowMotionQuality::FrameSampling, SlowMotionQuality::FrameBlending, SlowMotionQuality::OpticalFlow];
    pub fn title(self) -> &'static str {
        match self {
            SlowMotionQuality::FrameSampling => "Frame sampling",
            SlowMotionQuality::FrameBlending => "Frame blending",
            SlowMotionQuality::OpticalFlow => "Optical flow",
        }
    }
}

/// Ready-made speed ramps (`Project::apply_speed_ramp_preset`). Speeds are times the clip's own steady speed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SpeedRampPreset { RampUp, RampDown, SpeedUpMiddle, SlowMoHit }

impl SpeedRampPreset {
    pub const ALL: [SpeedRampPreset; 4] =
        [SpeedRampPreset::RampUp, SpeedRampPreset::RampDown, SpeedRampPreset::SpeedUpMiddle, SpeedRampPreset::SlowMoHit];
    pub fn title(self) -> &'static str {
        match self {
            SpeedRampPreset::RampUp => "Ramp up",
            SpeedRampPreset::RampDown => "Ramp down",
            SpeedRampPreset::SpeedUpMiddle => "Speed up middle",
            SpeedRampPreset::SlowMoHit => "Slow-mo hit",
        }
    }
}

/// In and out marks in one media file, in the file's own time.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SourceMarks {
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    #[serde(rename = "inPoint", skip_serializing_if = "Option::is_none", default)]
    pub in_point: Option<Time>,
    #[serde(rename = "outPoint", skip_serializing_if = "Option::is_none", default)]
    pub out_point: Option<Time>,
}

/// A timeline of its own, placed on another timeline as a compound clip (nesting.rs).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct NestedSequence {
    pub id: Id,
    pub name: String,
    /// Video tracks first, the lowest layer first, then audio tracks (as `Project::tracks`).
    pub tracks: Vec<Track>,
    /// Set for a multicam source: which tracks are its angles (multicam.rs).
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub multicam: Option<MulticamInfo>,
}

impl NestedSequence {
    pub fn duration(&self) -> Time { self.tracks.iter().map(|t| t.end()).max().unwrap_or(Time::ZERO) }
}

/// Which tracks of a nested sequence are its angles.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MulticamInfo {
    pub angles: Vec<MulticamAngle>,
    /// The angle whose sound is heard, unless `audio_follows_video`.
    pub audio_angle: i64,
    /// The sound of the angle shown.
    pub audio_follows_video: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MulticamAngle {
    pub name: String,
    /// None for an angle with only sound.
    #[serde(rename = "videoTrackID", skip_serializing_if = "Option::is_none", default)]
    pub video_track_id: Option<Id>,
    #[serde(rename = "audioTrackID", skip_serializing_if = "Option::is_none", default)]
    pub audio_track_id: Option<Id>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TrackKind { Video, Audio }

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Track {
    pub id: Id,
    pub kind: TrackKind,
    pub name: String,
    /// Sorted by start, never overlapping.
    pub clips: Vec<Clip>,
    pub muted: bool,
    pub hidden: bool,
    pub locked: bool,
    /// The track's fader (0…4), its pan (−1 left … 1 right) and solo (mixer.rs). Older files: 1, 0, off.
    #[serde(default = "one")]
    pub volume: f64,
    #[serde(default)]
    pub pan: f64,
    #[serde(default)]
    pub solo: bool,
    /// Sync lock (as Premiere's): a ripple edit on other tracks moves this track's later clips too (edits.rs
    /// `ripple_shift`). Older files: off; only written when on, so a project that never uses it saves as before.
    #[serde(rename = "syncLocked", default, skip_serializing_if = "std::ops::Not::not")]
    pub sync_locked: bool,
    /// Fields this app doesn't know yet (newer iPad features): kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

impl Track {
    pub fn new(kind: TrackKind, name: String) -> Track {
        Track { id: Id::new(), kind, name, clips: vec![], muted: false, hidden: false, locked: false, volume: 1.0, pan: 0.0,
                solo: false, sync_locked: false, extra: Default::default() }
    }
    pub fn end(&self) -> Time { self.clips.last().map(|c| c.end()).unwrap_or(Time::ZERO) }
    pub fn clip_at(&self, t: Time) -> Option<&Clip> { self.clips.iter().find(|c| c.range().contains(t)) }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MarkerColor { Red, Orange, Yellow, Green, Blue, Purple }

impl MarkerColor {
    pub const ALL: [MarkerColor; 6] =
        [MarkerColor::Red, MarkerColor::Orange, MarkerColor::Yellow, MarkerColor::Green, MarkerColor::Blue, MarkerColor::Purple];
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Marker {
    pub id: Id,
    pub time: Time,
    pub name: String,
    pub color: MarkerColor,
    /// Fields this app doesn't know yet (newer iPad features): kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectSettings {
    pub width: i64,
    pub height: i64,
    pub frame_rate: FrameRate,
    /// False while the size is only the default nobody picked: the first video then gives it its own.
    pub size_chosen: bool,
    pub default_fit: FitMode,
    /// What the picture is drawn and exported in (HDR.swift); written only when not SDR.
    #[serde(skip_serializing_if = "DynamicRange::is_sdr")]
    pub dynamic_range: DynamicRange,
    /// False until the user picks the dynamic range; written only when set.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub dynamic_range_chosen: bool,
    /// How a file with several sound tracks is placed (audio_streams.rs); written only when not the default.
    #[serde(skip_serializing_if = "crate::audio_streams::AudioStreamLayout::is_separate")]
    pub audio_stream_layout: crate::audio_streams::AudioStreamLayout,
}

/// What a project's picture is drawn and exported in: HDR.swift's `ProjectDynamicRange` (hdr.rs), under the name the
/// model has used.
pub use crate::hdr::ProjectDynamicRange as DynamicRange;

impl ProjectSettings {
    pub const DEFAULT_WIDTH: i64 = 1920;
    pub const DEFAULT_HEIGHT: i64 = 1080;
}
impl Default for ProjectSettings {
    fn default() -> Self {
        ProjectSettings { width: 1920, height: 1080, frame_rate: FrameRate::FPS30, size_chosen: false, default_fit: FitMode::Fit,
                          dynamic_range: DynamicRange::Sdr, dynamic_range_chosen: false, audio_stream_layout: Default::default() }
    }
}
impl<'de> Deserialize<'de> for ProjectSettings {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw { width: i64, height: i64, frame_rate: FrameRate, size_chosen: Option<bool>, default_fit: Option<FitMode>,
                     dynamic_range: Option<DynamicRange>, dynamic_range_chosen: Option<bool>,
                     audio_stream_layout: Option<crate::audio_streams::AudioStreamLayout> }
        let r = Raw::deserialize(d)?;
        // Older project files count as chosen.
        Ok(ProjectSettings { width: r.width, height: r.height, frame_rate: r.frame_rate,
            size_chosen: r.size_chosen.unwrap_or(true), default_fit: r.default_fit.unwrap_or_default(),
            dynamic_range: r.dynamic_range.unwrap_or_default(), dynamic_range_chosen: r.dynamic_range_chosen.unwrap_or(false),
            audio_stream_layout: r.audio_stream_layout.unwrap_or_default() })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Project {
    pub format: i64,
    pub id: Id,
    pub name: String,
    pub settings: ProjectSettings,
    pub media: Vec<MediaItem>,
    /// Video tracks first, the lowest layer first, then audio tracks.
    pub tracks: Vec<Track>,
    #[serde(default)]
    pub markers: Vec<Marker>,
    /// The timeline's in and out marks, on frames; None when not set (marks.rs).
    #[serde(rename = "inPoint", skip_serializing_if = "Option::is_none", default)]
    pub in_point: Option<Time>,
    #[serde(rename = "outPoint", skip_serializing_if = "Option::is_none", default)]
    pub out_point: Option<Time>,
    /// In and out marks in media files, one entry per marked file (marks.rs).
    #[serde(rename = "sourceMarks", default)]
    pub source_marks: Vec<SourceMarks>,
    /// Timelines of their own, placed on a timeline as compound clips (nesting.rs).
    #[serde(default)]
    pub nested: Vec<NestedSequence>,
    /// The mix's master fader, after every track (mixer.rs).
    #[serde(rename = "masterVolume", default = "one")]
    pub master_volume: f64,
    /// The Project panel's bins, labels, ratings, notes, subclips and smart bins (bins.rs); None, and not saved,
    /// while there is none. Read and change it through `panel()` and `set_panel`.
    #[serde(rename = "panel", skip_serializing_if = "Option::is_none", default)]
    pub panel_store: Option<crate::bins::ProjectPanel>,
    /// Submixes, sends and the strips' effects (mix.rs); None, and not saved, while nothing is set. Read and
    /// change it through `mix()` and `set_mix`.
    #[serde(rename = "mix", skip_serializing_if = "Option::is_none", default)]
    pub mix_store: Option<crate::mix::MixRouting>,
    /// Set (and never saved) on a project made by `focused`: `tracks` are then this nested sequence's tracks.
    #[serde(skip)]
    pub focused_sequence: Option<Id>,
    /// Fields this app doesn't know yet (newer iPad features): kept as read and written back unchanged.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
}

impl Project {
    pub const CURRENT_FORMAT: i64 = 1;

    pub fn new(name: &str) -> Project {
        Project {
            format: Self::CURRENT_FORMAT, id: Id::new(), name: name.into(), settings: ProjectSettings::default(),
            media: vec![], markers: vec![], in_point: None, out_point: None, source_marks: vec![], nested: vec![],
            master_volume: 1.0, focused_sequence: None, panel_store: None, mix_store: None, extra: Default::default(),
            tracks: vec![Track::new(TrackKind::Video, "V1".into()), Track::new(TrackKind::Audio, "A1".into())],
        }
    }

    pub fn duration(&self) -> Time { self.tracks.iter().map(|t| t.end()).max().unwrap_or(Time::ZERO) }
    pub fn is_empty(&self) -> bool { self.tracks.iter().all(|t| t.clips.is_empty()) }
    pub fn media_item(&self, id: Id) -> Option<&MediaItem> { self.media.iter().find(|m| m.id == id) }
    pub fn track(&self, id: Id) -> Option<&Track> { self.tracks.iter().find(|t| t.id == id) }
    pub fn locate(&self, clip_id: Id) -> Option<(usize, usize)> {
        for (t, track) in self.tracks.iter().enumerate() {
            if let Some(c) = track.clips.iter().position(|c| c.id == clip_id) { return Some((t, c)); }
        }
        None
    }
    pub fn clip(&self, clip_id: Id) -> Option<&Clip> { self.locate(clip_id).map(|(t, c)| &self.tracks[t].clips[c]) }
    pub fn frame(&self) -> Time { self.settings.frame_rate.frame() }

    /// The project file's text.
    pub fn encode(&self) -> String { serde_json::to_string(self).expect("a project always encodes") }

    /// Reads a project file. One saved by a newer app is refused, as it may hold things this one would drop.
    pub fn decode(text: &str) -> Result<Project, String> {
        #[derive(Deserialize)]
        struct Head { format: i64 }
        let head: Head = serde_json::from_str(text).map_err(|e| format!("Not a project file: {e}"))?;
        if head.format > Self::CURRENT_FORMAT {
            return Err("This project was saved by a newer version of the app.".into());
        }
        serde_json::from_str(text).map_err(|e| format!("The project file is damaged: {e}"))
    }
}

fn yes() -> bool { true }

fn known_label<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let raw = Option::<serde_json::Value>::deserialize(d)?;
    Ok(raw.and_then(|v| v.as_str().map(str::to_string)).filter(|s| crate::clip_appearance::CLIP_LABELS.contains(&s.as_str())))
}
