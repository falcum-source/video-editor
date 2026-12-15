//! The Project panel, as in Core/Sources/EditorCore/Bins.swift and BinSearch.swift: bins (folders, nested), colour
//! labels, ratings and favourites, notes, subclips and smart bins (saved searches). Everything here is organisation
//! only: no edit here changes what plays, and clips never point at a bin, an entry or a subclip.
//!
//! - Stored in `Project::panel_store`, saved under "panel" only once something is in it.
//! - An item of the panel is a media item or a subclip, named by its id. Bins and smart bins hold items.
//! - A subclip is a named part (in and out, in the file's own time) of a video, sound or sequence item; placing it
//!   makes an ordinary clip of its media with the subclip's range.
//! - Removing a bin puts what was in it in its parent.

use crate::edits::{EditError, PlaceMode};
use crate::marks::SourceEditMode;
use crate::model::*;
use crate::time::{FrameRate, Time, TimeRange};
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BinError {
    NoSuchBin,
    /// No media item or subclip with that id.
    NoSuchItem,
    /// A bin can't go inside itself or one of its own bins.
    WouldContainItself,
    /// Media that a timeline uses can't be taken out of the project here.
    InUse,
    /// A nested sequence that is being edited can't be taken out.
    SequenceOpen,
    Edit(EditError),
}

impl From<EditError> for BinError { fn from(e: EditError) -> Self { BinError::Edit(e) } }

impl fmt::Display for BinError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            BinError::NoSuchBin => "That bin is no longer there.",
            BinError::NoSuchItem => "That item is no longer in the project.",
            BinError::WouldContainItself => "A bin can't go inside itself.",
            BinError::InUse => "That media is used on a timeline.",
            BinError::SequenceOpen => "Close the sequence before taking it out.",
            BinError::Edit(e) => return e.fmt(f),
        })
    }
}

pub type BinResult<T> = Result<T, BinError>;

macro_rules! named_enum {
    ($(#[$m:meta])* $name:ident { $($v:ident = $s:literal),* $(,)? }) => {
        $(#[$m])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        pub enum $name { $(#[serde(rename = $s)] $v),* }
        impl $name {
            pub const ALL: &'static [$name] = &[$($name::$v),*];
            pub fn raw(self) -> &'static str { match self { $($name::$v => $s),* } }
        }
    };
}

named_enum!(
    /// A colour label, Premiere's sixteen.
    MediaLabel { Violet = "violet", Iris = "iris", Caribbean = "caribbean", Lavender = "lavender", Cerulean = "cerulean",
    Forest = "forest", Rose = "rose", Mango = "mango", Purple = "purple", Blue = "blue", Teal = "teal",
    Magenta = "magenta", Tan = "tan", Green = "green", Brown = "brown", Yellow = "yellow" });

impl MediaLabel {
    pub fn title(self) -> String { let r = self.raw(); r[..1].to_uppercase() + &r[1..] }
    /// The label's colour, sRGB 0…255.
    pub fn rgb(self) -> [u8; 3] {
        let hex: u32 = match self {
            MediaLabel::Violet => 0xA990DD, MediaLabel::Iris => 0x7F8FE6, MediaLabel::Caribbean => 0x1DCB9E,
            MediaLabel::Lavender => 0xE384E3, MediaLabel::Cerulean => 0x1E9FD8, MediaLabel::Forest => 0x4D9A3A,
            MediaLabel::Rose => 0xF25C84, MediaLabel::Mango => 0xF7A425, MediaLabel::Purple => 0x7E2FCF,
            MediaLabel::Blue => 0x3355E6, MediaLabel::Teal => 0x26A69A, MediaLabel::Magenta => 0xD3289C,
            MediaLabel::Tan => 0xCFB08A, MediaLabel::Green => 0x3FB548, MediaLabel::Brown => 0x8E5A2B,
            MediaLabel::Yellow => 0xE8D43A,
        };
        [(hex >> 16) as u8, (hex >> 8) as u8, hex as u8]
    }
}

named_enum!(
    /// A pick or a reject, beside the star rating.
    MediaFlag { None = "none", Favorite = "favorite", Reject = "reject" });

#[allow(clippy::derivable_impls)]
impl Default for MediaFlag { fn default() -> Self { MediaFlag::None } }
impl MediaFlag {
    pub fn title(self) -> &'static str {
        match self { MediaFlag::None => "None", MediaFlag::Favorite => "Favourite", MediaFlag::Reject => "Reject" }
    }
}

/// What was read from an item's file. Dates are seconds since 1 January 2001 (as Swift writes them).
#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaDetails {
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub added: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub created: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub video_codec: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub audio_codec: Option<String>,
}

/// A folder of the Project panel.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Bin {
    pub id: Id,
    pub name: String,
    /// The bin it is in; None: at the top.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub parent: Option<Id>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub label: Option<MediaLabel>,
}

/// A saved search, shown as a bin whose contents are whatever matches it now.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SmartBin {
    pub id: Id,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub parent: Option<Id>,
    pub filter: MediaFilter,
    pub sort: MediaSort,
}

/// A named part of a media item, in the item's own time, used as a source of its own.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Subclip {
    pub id: Id,
    #[serde(rename = "mediaID")]
    pub media_id: Id,
    pub name: String,
    /// In the media item's time: `start` is its in, `end` its out.
    pub range: TimeRange,
}

/// What the panel knows of one item (media item or subclip). Kept only when something is set.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PanelEntry {
    pub id: Id,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub bin: Option<Id>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub label: Option<MediaLabel>,
    /// Stars, 0…5.
    #[serde(default)]
    pub rating: i64,
    #[serde(default)]
    pub flag: MediaFlag,
    #[serde(default)]
    pub notes: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub details: Option<MediaDetails>,
}

impl PanelEntry {
    pub fn new(id: Id) -> PanelEntry {
        PanelEntry { id, bin: None, label: None, rating: 0, flag: MediaFlag::None, notes: String::new(), details: None }
    }
    fn is_empty(&self) -> bool {
        self.bin.is_none() && self.label.is_none() && self.rating == 0 && self.flag == MediaFlag::None && self.notes.is_empty()
            && self.details.is_none()
    }
}

/// The Project panel's organisation.
#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectPanel {
    #[serde(default)]
    pub bins: Vec<Bin>,
    #[serde(default)]
    pub smart_bins: Vec<SmartBin>,
    /// In the order they were made.
    #[serde(default)]
    pub subclips: Vec<Subclip>,
    #[serde(default)]
    pub entries: Vec<PanelEntry>,
}

impl ProjectPanel {
    pub fn is_empty(&self) -> bool { self.bins.is_empty() && self.smart_bins.is_empty() && self.subclips.is_empty() && self.entries.is_empty() }
    pub fn bin(&self, id: Id) -> Option<&Bin> { self.bins.iter().find(|b| b.id == id) }
    pub fn smart_bin(&self, id: Id) -> Option<&SmartBin> { self.smart_bins.iter().find(|b| b.id == id) }
    pub fn subclip(&self, id: Id) -> Option<&Subclip> { self.subclips.iter().find(|s| s.id == id) }
    pub fn entry(&self, id: Id) -> Option<&PanelEntry> { self.entries.iter().find(|e| e.id == id) }

    /// Changes an item's entry (made when missing, dropped when left empty).
    fn change_entry(&mut self, id: Id, change: impl FnOnce(&mut PanelEntry)) {
        if let Some(i) = self.entries.iter().position(|e| e.id == id) {
            change(&mut self.entries[i]);
            if self.entries[i].is_empty() { self.entries.remove(i); }
        } else {
            let mut e = PanelEntry::new(id);
            change(&mut e);
            if !e.is_empty() { self.entries.push(e); }
        }
    }

    /// Whether `bin` is `ancestor` or inside it, however deep.
    pub fn bin_is_inside(&self, bin: Option<Id>, ancestor: Id) -> bool {
        let (mut seen, mut at) = (HashSet::new(), bin);
        while let Some(b) = at {
            if !seen.insert(b) { break; }
            if b == ancestor { return true; }
            at = self.bin(b).and_then(|x| x.parent);
        }
        false
    }
}

// MARK: Searching (BinSearch.swift)

named_enum!(
    /// What kind of thing an item is, for the panel's kind filter and icons.
    MediaCategory { Video = "video", Audio = "audio", Picture = "picture", Gif = "gif", Graphic = "graphic",
                    Adjustment = "adjustment", Sequence = "sequence" });

impl MediaCategory {
    pub fn title(self) -> &'static str {
        match self {
            MediaCategory::Video => "Video", MediaCategory::Audio => "Audio", MediaCategory::Picture => "Picture",
            MediaCategory::Gif => "GIF", MediaCategory::Graphic => "Graphic", MediaCategory::Adjustment => "Adjustment layer",
            MediaCategory::Sequence => "Sequence",
        }
    }
    pub fn of(item: &MediaItem) -> MediaCategory {
        match item.kind {
            MediaKind::Video => MediaCategory::Video,
            MediaKind::Audio => MediaCategory::Audio,
            MediaKind::Image => if item.extra.contains_key("animation") { MediaCategory::Gif } else { MediaCategory::Picture },
            MediaKind::Title => MediaCategory::Graphic,
            MediaKind::Adjustment => MediaCategory::Adjustment,
            MediaKind::Sequence => MediaCategory::Sequence,
        }
    }
}

/// Where a search looks.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub enum BinScope {
    /// The whole project.
    #[default]
    Everywhere,
    /// Only what is directly in this bin (None: at the top).
    Inside(Option<Id>),
    /// This bin and every bin inside it.
    Under(Id),
}

// Written as Swift writes an enum with values: {"inside": {"_0": id}}.
impl Serialize for BinScope {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            BinScope::Everywhere => json!({"everywhere": {}}),
            BinScope::Inside(None) => json!({"inside": {}}),
            BinScope::Inside(Some(id)) => json!({"inside": {"_0": id}}),
            BinScope::Under(id) => json!({"under": {"_0": id}}),
        }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for BinScope {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let id = |inner: &Value| inner.get("_0").and_then(|x| x.as_str()).and_then(Id::parse);
        if v.get("everywhere").is_some() { return Ok(BinScope::Everywhere); }
        if let Some(inner) = v.get("inside") { return Ok(BinScope::Inside(id(inner))); }
        if let Some(inner) = v.get("under") { return id(inner).map(BinScope::Under).ok_or_else(|| D::Error::custom("bin scope without a bin")); }
        Err(D::Error::custom("not a bin scope"))
    }
}

named_enum!(UsageFilter { Any = "any", Used = "used", Unused = "unused" });
#[allow(clippy::derivable_impls)]
impl Default for UsageFilter { fn default() -> Self { UsageFilter::Any } }
named_enum!(PictureShape { Landscape = "landscape", Portrait = "portrait", Square = "square" });

fn yes() -> bool { true }

/// A search of the Project panel. Every part left at its default lets everything through; the parts set must all
/// match. Saved in smart bins.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaFilter {
    /// Words that must all be found (any case and accents) in the name, the notes, the codecs or the kind.
    #[serde(default)]
    pub text: String,
    /// Empty: every kind.
    #[serde(default)]
    pub categories: BTreeSet<MediaCategory>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub min_duration: Option<Time>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub max_duration: Option<Time>,
    /// The picture's short side in pixels: resolution without caring which way up.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub min_short_side: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub max_short_side: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub shape: Option<PictureShape>,
    /// Frames per second; items with no frame rate don't match when either is set.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub min_frame_rate: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub max_frame_rate: Option<f64>,
    #[serde(default)]
    pub usage: UsageFilter,
    #[serde(default)]
    pub labels: BTreeSet<MediaLabel>,
    /// At least this many stars.
    #[serde(default)]
    pub min_rating: i64,
    #[serde(default)]
    pub flags: BTreeSet<MediaFlag>,
    #[serde(default)]
    pub scope: BinScope,
    /// Whether subclips are listed.
    #[serde(default = "yes")]
    pub include_subclips: bool,
}

impl Default for MediaFilter {
    fn default() -> Self {
        MediaFilter { text: String::new(), categories: BTreeSet::new(), min_duration: None, max_duration: None,
            min_short_side: None, max_short_side: None, shape: None, min_frame_rate: None, max_frame_rate: None,
            usage: UsageFilter::Any, labels: BTreeSet::new(), min_rating: 0, flags: BTreeSet::new(),
            scope: BinScope::Everywhere, include_subclips: true }
    }
}

/// Lower case without accents, for searching ("Éclair" finds "eclair").
pub fn fold_text(text: &str) -> String {
    text.chars().flat_map(|c| c.to_lowercase()).map(|c| match c {
        'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'ā' | 'ă' | 'ą' => 'a',
        'ç' | 'ć' | 'ĉ' | 'ċ' | 'č' => 'c',
        'ď' | 'đ' => 'd',
        'è' | 'é' | 'ê' | 'ë' | 'ē' | 'ĕ' | 'ė' | 'ę' | 'ě' => 'e',
        'ĝ' | 'ğ' | 'ġ' | 'ģ' => 'g',
        'ĥ' | 'ħ' => 'h',
        'ì' | 'í' | 'î' | 'ï' | 'ĩ' | 'ī' | 'ĭ' | 'į' | 'ı' => 'i',
        'ĵ' => 'j', 'ķ' => 'k',
        'ĺ' | 'ļ' | 'ľ' | 'ŀ' | 'ł' => 'l',
        'ñ' | 'ń' | 'ņ' | 'ň' => 'n',
        'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'ō' | 'ŏ' | 'ő' => 'o',
        'ŕ' | 'ŗ' | 'ř' => 'r',
        'ś' | 'ŝ' | 'ş' | 'š' => 's',
        'ţ' | 'ť' | 'ŧ' => 't',
        'ù' | 'ú' | 'û' | 'ü' | 'ũ' | 'ū' | 'ŭ' | 'ů' | 'ű' | 'ų' => 'u',
        'ŵ' => 'w', 'ý' | 'ÿ' | 'ŷ' => 'y', 'ź' | 'ż' | 'ž' => 'z',
        other => other,
    }).collect()
}

impl MediaFilter {
    /// Whether an item matches (`in_scope` says whether it is where `scope` looks).
    pub fn matches(&self, item: &PanelItem, in_scope: bool) -> bool {
        if !in_scope || (!self.include_subclips && item.is_subclip) { return false; }
        if !self.categories.is_empty() && !self.categories.contains(&item.category) { return false; }
        if self.min_duration.is_some_and(|m| item.duration < m) || self.max_duration.is_some_and(|m| item.duration > m) { return false; }
        let short = item.width.min(item.height);
        if self.min_short_side.is_some() || self.max_short_side.is_some() || self.shape.is_some() {
            if short <= 0 { return false; }
            if self.min_short_side.is_some_and(|m| short < m) || self.max_short_side.is_some_and(|m| short > m) { return false; }
            if let Some(shape) = self.shape {
                let actual = if item.width == item.height { PictureShape::Square }
                             else if item.width > item.height { PictureShape::Landscape } else { PictureShape::Portrait };
                if actual != shape { return false; }
            }
        }
        if self.min_frame_rate.is_some() || self.max_frame_rate.is_some() {
            let Some(fps) = item.frame_rate.map(|r| r.per_second()) else { return false };
            // A hair of slack: 29.97 asked as "at least 29.97" may be typed as 29.97.
            if self.min_frame_rate.is_some_and(|m| fps < m - 0.005) || self.max_frame_rate.is_some_and(|m| fps > m + 0.005) { return false; }
        }
        match self.usage {
            UsageFilter::Any => {}
            UsageFilter::Used => if item.usage_count == 0 { return false },
            UsageFilter::Unused => if item.usage_count > 0 { return false },
        }
        if !self.labels.is_empty() && !item.label.is_some_and(|l| self.labels.contains(&l)) { return false; }
        if item.rating < self.min_rating { return false; }
        if !self.flags.is_empty() && !self.flags.contains(&item.flag) { return false; }
        let words: Vec<String> = self.text.split_whitespace().map(fold_text).collect();
        if !words.is_empty() {
            let d = item.details.clone().unwrap_or_default();
            let haystack = fold_text(&[item.name.as_str(), &item.notes, d.video_codec.as_deref().unwrap_or(""),
                d.audio_codec.as_deref().unwrap_or(""), item.category.title(), if item.is_subclip { "subclip" } else { "" }].join("\n"));
            if words.iter().any(|w| !haystack.contains(w.as_str())) { return false; }
        }
        true
    }
}

named_enum!(MediaSortKey { Name = "name", DateAdded = "dateAdded", Created = "created", Duration = "duration", Kind = "kind",
                           Usage = "usage", Rating = "rating", Label = "label", Resolution = "resolution", FrameRate = "frameRate" });

impl MediaSortKey {
    pub fn title(self) -> &'static str {
        match self {
            MediaSortKey::Name => "Name", MediaSortKey::DateAdded => "Date added", MediaSortKey::Created => "Date created",
            MediaSortKey::Duration => "Duration", MediaSortKey::Kind => "Kind", MediaSortKey::Usage => "Usage",
            MediaSortKey::Rating => "Rating", MediaSortKey::Label => "Label", MediaSortKey::Resolution => "Resolution",
            MediaSortKey::FrameRate => "Frame rate",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct MediaSort { pub key: MediaSortKey, pub ascending: bool }
impl Default for MediaSort { fn default() -> Self { MediaSort { key: MediaSortKey::Name, ascending: true } } }

/// One clip that uses an item, on any timeline.
#[derive(Clone, Debug, PartialEq)]
pub struct MediaPlacement {
    /// The nested or multicam sequence it is in; None: the main timeline.
    pub sequence_id: Option<Id>,
    pub track_id: Id,
    pub track_name: String,
    pub track_kind: TrackKind,
    pub clip_id: Id,
    pub range: TimeRange,
    pub source_range: TimeRange,
    pub link_id: Option<Id>,
}

/// One line of the Project panel: a media item or a subclip with what a list shows of it.
#[derive(Clone, Debug, PartialEq)]
pub struct PanelItem {
    pub id: Id,
    /// The media item (a subclip's: the one it is part of).
    pub media_id: Id,
    pub is_subclip: bool,
    pub name: String,
    pub kind: MediaKind,
    pub category: MediaCategory,
    /// Its length (a subclip's: its range's); zero for pictures, titles and adjustment layers.
    pub duration: Time,
    pub source_range: Option<TimeRange>,
    pub width: i64,
    pub height: i64,
    pub frame_rate: Option<FrameRate>,
    pub has_audio: bool,
    pub bin: Option<Id>,
    pub label: Option<MediaLabel>,
    pub rating: i64,
    pub flag: MediaFlag,
    pub notes: String,
    pub details: Option<MediaDetails>,
    /// Uses on every timeline, a link group counting once.
    pub usage_count: usize,
    /// Media items in their order, then subclips in theirs.
    pub order: usize,
}

/// What one bin shows.
#[derive(Clone, Debug, PartialEq)]
pub struct BinContents { pub bins: Vec<Bin>, pub smart_bins: Vec<SmartBin>, pub items: Vec<PanelItem> }

fn clean_name(name: &str, fallback: &str) -> String {
    let trimmed = name.trim();
    if trimmed.is_empty() { fallback.to_string() } else { trimmed.to_string() }
}

/// Names compared as people read them: any case, numbers by value ("Bin 2" before "Bin 10").
fn compare_names(a: &str, b: &str) -> std::cmp::Ordering {
    fn parts(s: &str) -> Vec<(bool, String)> {
        let mut out: Vec<(bool, String)> = vec![];
        for c in fold_text(s).chars() {
            let digit = c.is_ascii_digit();
            match out.last_mut() { Some(last) if last.0 == digit => last.1.push(c), _ => out.push((digit, c.to_string())) }
        }
        out
    }
    let (pa, pb) = (parts(a), parts(b));
    for (x, y) in pa.iter().zip(pb.iter()) {
        let o = if x.0 && y.0 {
            let (tx, ty) = (x.1.trim_start_matches('0'), y.1.trim_start_matches('0'));
            tx.len().cmp(&ty.len()).then_with(|| tx.cmp(ty))
        } else { x.1.cmp(&y.1) };
        if o != std::cmp::Ordering::Equal { return o; }
    }
    pa.len().cmp(&pb.len())
}

impl Project {
    /// The Project panel's organisation.
    pub fn panel(&self) -> ProjectPanel { self.panel_store.clone().unwrap_or_default() }
    /// Setting an empty one takes it out of the file.
    pub fn set_panel(&mut self, panel: ProjectPanel) { self.panel_store = if panel.is_empty() { None } else { Some(panel) }; }

    // MARK: Looking up

    /// Whether an id is a media item or a subclip of this project.
    pub fn is_panel_item(&self, id: Id) -> bool {
        self.media_item(id).is_some() || self.panel_store.as_ref().is_some_and(|p| p.subclip(id).is_some())
    }

    /// The bin an item, bin or smart bin is in (None: the top).
    pub fn bin_of(&self, id: Id) -> Option<Id> {
        let panel = self.panel_store.as_ref()?;
        if let Some(b) = panel.bin(id) { return b.parent; }
        if let Some(s) = panel.smart_bin(id) { return s.parent; }
        let bin = panel.entry(id)?.bin?;
        panel.bin(bin).map(|_| bin)
    }

    /// The bins from the top down to `bin` (itself included), for a path bar. Empty for the top.
    pub fn bin_path(&self, bin: Option<Id>) -> Vec<Bin> {
        let panel = self.panel();
        let (mut out, mut seen, mut at) = (vec![], HashSet::new(), bin);
        while let Some(id) = at {
            if !seen.insert(id) { break; }
            let Some(b) = panel.bin(id) else { break };
            out.insert(0, b.clone());
            at = b.parent;
        }
        out
    }

    /// The part of the media a panel item stands for, in the media item's time: a subclip's range (inside its
    /// media), all of a video, sound or sequence item. None for pictures, titles and adjustment layers.
    pub fn source_range_of_item(&self, id: Id) -> Option<TimeRange> {
        if let Some(sub) = self.panel_store.as_ref().and_then(|p| p.subclip(id)) {
            let item = self.media_item(sub.media_id)?;
            let start = sub.range.start.max(Time::ZERO).min(item.duration);
            let end = sub.range.end().min(item.duration);
            return if end > start { Some(TimeRange::new(start, end - start)) } else { None };
        }
        let item = self.media_item(id)?;
        if !item.has_length() || item.duration <= Time::ZERO { return None; }
        Some(TimeRange::new(Time::ZERO, item.duration))
    }

    // MARK: Bins

    fn check_bin(&self, id: Option<Id>) -> BinResult<()> {
        match id { Some(id) if self.panel().bin(id).is_none() => Err(BinError::NoSuchBin), _ => Ok(()) }
    }

    /// A name not used by another bin in the same place: "Bin", "Bin 2", "Bin 3"…
    fn free_bin_name(&self, base: &str, parent: Option<Id>) -> String {
        let taken: HashSet<String> = self.panel().bins.iter().filter(|b| b.parent == parent).map(|b| b.name.to_lowercase()).collect();
        if !taken.contains(&base.to_lowercase()) { return base.to_string(); }
        let mut n = 2;
        while taken.contains(&format!("{base} {n}").to_lowercase()) { n += 1; }
        format!("{base} {n}")
    }

    /// Makes a bin in `parent` (None: at the top). An empty name gives "Bin" (or "Bin 2"… beside one). Gives its id.
    pub fn add_bin(&mut self, name: &str, parent: Option<Id>) -> BinResult<Id> {
        self.check_bin(parent)?;
        let bin = Bin { id: Id::new(), name: self.free_bin_name(&clean_name(name, "Bin"), parent), parent, label: None };
        let id = bin.id;
        let mut p = self.panel();
        p.bins.push(bin);
        self.set_panel(p);
        Ok(id)
    }

    /// Moves a bin (with all it holds) into another, or to the top (None).
    pub fn move_bin(&mut self, id: Id, parent: Option<Id>) -> BinResult<()> {
        let mut p = self.panel();
        let i = p.bins.iter().position(|b| b.id == id).ok_or(BinError::NoSuchBin)?;
        self.check_bin(parent)?;
        if let Some(parent) = parent { if p.bin_is_inside(Some(parent), id) { return Err(BinError::WouldContainItself); } }
        p.bins[i].parent = parent;
        self.set_panel(p);
        Ok(())
    }

    /// Takes a bin away; what it held (items, bins, smart bins) goes to the bin it was in.
    pub fn remove_bin(&mut self, id: Id) -> BinResult<()> {
        let mut p = self.panel();
        let bin = p.bin(id).cloned().ok_or(BinError::NoSuchBin)?;
        p.bins.retain(|b| b.id != id);
        for b in p.bins.iter_mut() { if b.parent == Some(id) { b.parent = bin.parent; } }
        for s in p.smart_bins.iter_mut() { if s.parent == Some(id) { s.parent = bin.parent; } }
        let moved: Vec<Id> = p.entries.iter().filter(|e| e.bin == Some(id)).map(|e| e.id).collect();
        for e in moved { p.change_entry(e, |x| x.bin = bin.parent); }
        // A smart bin looking in it looks where its things went.
        for s in p.smart_bins.iter_mut() {
            match s.filter.scope {
                BinScope::Inside(Some(b)) if b == id => s.filter.scope = BinScope::Inside(bin.parent),
                BinScope::Under(b) if b == id => s.filter.scope = bin.parent.map(BinScope::Under).unwrap_or(BinScope::Everywhere),
                _ => {}
            }
        }
        self.set_panel(p);
        Ok(())
    }

    // MARK: Items

    /// Puts items (media items and subclips), bins and smart bins in a bin (None: at the top). Bins that would end
    /// up inside themselves refuse the whole move; unknown ids refuse it too.
    pub fn move_to_bin(&mut self, ids: &[Id], bin: Option<Id>) -> BinResult<()> {
        self.check_bin(bin)?;
        let mut p = self.panel();
        for &id in ids {
            if let Some(i) = p.bins.iter().position(|b| b.id == id) {
                if let Some(bin) = bin { if p.bin_is_inside(Some(bin), id) { return Err(BinError::WouldContainItself); } }
                p.bins[i].parent = bin;
            } else if let Some(i) = p.smart_bins.iter().position(|b| b.id == id) {
                p.smart_bins[i].parent = bin;
            } else if self.is_panel_item(id) {
                p.change_entry(id, |e| e.bin = bin);
            } else {
                return Err(BinError::NoSuchItem);
            }
        }
        self.set_panel(p);
        Ok(())
    }

    /// Renames an item (media item, subclip; a nested sequence's own name too), a bin or a smart bin. An empty name
    /// changes nothing.
    pub fn rename_panel_item(&mut self, id: Id, name: &str) -> BinResult<()> {
        let name = name.trim().to_string();
        let mut p = self.panel();
        if let Some(b) = p.bins.iter_mut().find(|b| b.id == id) {
            if !name.is_empty() { b.name = name; }
        } else if let Some(b) = p.smart_bins.iter_mut().find(|b| b.id == id) {
            if !name.is_empty() { b.name = name; }
        } else if let Some(s) = p.subclips.iter_mut().find(|s| s.id == id) {
            if !name.is_empty() { s.name = name; }
        } else if let Some(m) = self.media.iter().position(|m| m.id == id) {
            if name.is_empty() { return Ok(()); }
            self.media[m].name = name.clone();
            if let Some(n) = self.nested.iter_mut().find(|s| s.id == id) { n.name = name; }
            return Ok(());
        } else {
            return Err(BinError::NoSuchItem);
        }
        self.set_panel(p);
        Ok(())
    }

    fn change_entries(&mut self, ids: &[Id], change: impl Fn(&mut PanelEntry)) -> BinResult<()> {
        let mut p = self.panel();
        for &id in ids {
            if !self.is_panel_item(id) { return Err(BinError::NoSuchItem); }
            p.change_entry(id, &change);
        }
        self.set_panel(p);
        Ok(())
    }

    /// Sets (None: clears) the colour label of items and bins.
    pub fn set_label(&mut self, label: Option<MediaLabel>, ids: &[Id]) -> BinResult<()> {
        let before = self.panel_store.clone();
        let mut p = self.panel();
        let mut items = vec![];
        for &id in ids {
            if let Some(b) = p.bins.iter_mut().find(|b| b.id == id) { b.label = label; } else { items.push(id); }
        }
        self.set_panel(p);
        self.change_entries(&items, |e| e.label = label).inspect_err(|_| self.panel_store = before)
    }

    /// Sets the star rating of items, kept within 0…5.
    pub fn set_rating(&mut self, stars: i64, ids: &[Id]) -> BinResult<()> {
        let stars = stars.clamp(0, 5);
        self.change_entries(ids, |e| e.rating = stars)
    }

    /// Marks items as favourites, rejects, or neither.
    pub fn set_flag(&mut self, flag: MediaFlag, ids: &[Id]) -> BinResult<()> { self.change_entries(ids, |e| e.flag = flag) }

    /// An item's notes (free text; empty: none).
    pub fn set_notes(&mut self, notes: &str, id: Id) -> BinResult<()> { self.change_entries(&[id], |e| e.notes = notes.to_string()) }

    /// What was read from an item's file. Not an edit of its own: the engine sets it without an undo step.
    pub fn set_details(&mut self, details: Option<MediaDetails>, id: Id) {
        if !self.is_panel_item(id) { return; }
        let mut p = self.panel();
        p.change_entry(id, |e| e.details = details);
        self.set_panel(p);
    }

    // MARK: Subclips

    /// A part of a media item as `make_subclip` keeps it: on the project's frames, inside the media, at least a frame.
    fn subclip_range(&self, media_id: Id, range: Option<TimeRange>) -> BinResult<TimeRange> {
        let item = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?;
        if !item.has_length() { return Err(EditError::WrongTrackKind.into()); }
        let rate = self.settings.frame_rate;
        let wanted = range.or_else(|| self.source_range_of(media_id)).unwrap_or(TimeRange::new(Time::ZERO, item.duration));
        let start = rate.snap(wanted.start).max(Time::ZERO);
        let end = rate.snap(wanted.end()).min(item.duration);
        if end - start < self.frame() { return Err(EditError::OutOfRange.into()); }
        Ok(TimeRange::new(start, end - start))
    }

    /// Makes a subclip of a video, sound or sequence item (or of a subclip: a part of its media inside it). `range`
    /// is in the media's time (None: the media's source marks, else all of it), on the project's frames and inside
    /// the media. An empty name gives "<media> subclip" ("… 2"…). It goes in `bin` (None: the bin `id` is in).
    /// `added_at`: its date added (seconds since 2001). Gives its id.
    pub fn make_subclip(&mut self, id: Id, range: Option<TimeRange>, name: &str, bin: Option<Id>, added_at: Option<f64>) -> BinResult<Id> {
        let mut copy = self.clone();
        let out = copy.make_subclip_now(id, range, name, bin.map(Some), added_at)?;
        *self = copy;
        Ok(out)
    }

    fn make_subclip_now(&mut self, id: Id, range: Option<TimeRange>, name: &str, bin: Option<Option<Id>>, added_at: Option<f64>)
        -> BinResult<Id> {
        let mut media_id = id;
        let mut wanted = range;
        if let Some(parent) = self.panel().subclip(id).cloned() {
            media_id = parent.media_id;
            let r = range.unwrap_or(parent.range);
            let (start, end) = (r.start.max(parent.range.start), r.end().min(parent.range.end()));
            if end <= start { return Err(EditError::OutOfRange.into()); }
            wanted = Some(TimeRange::new(start, end - start));
        } else if self.media_item(id).is_none() {
            return Err(BinError::NoSuchItem);
        }
        let r = self.subclip_range(media_id, wanted)?;
        let item_name = self.media_item(media_id).unwrap().name.clone();
        let target = bin.unwrap_or_else(|| self.bin_of(id));
        self.check_bin(target)?;
        let mut base = clean_name(name, &format!("{item_name} subclip"));
        let mut p = self.panel();
        if name.trim().is_empty() {
            let taken: HashSet<&str> = p.subclips.iter().map(|s| s.name.as_str()).collect();
            if taken.contains(base.as_str()) {
                let mut n = 2;
                while taken.contains(format!("{base} {n}").as_str()) { n += 1; }
                base = format!("{base} {n}");
            }
        }
        let sub = Subclip { id: Id::new(), media_id, name: base, range: r };
        let sub_id = sub.id;
        p.subclips.push(sub);
        p.change_entry(sub_id, |e| {
            e.bin = target;
            if let Some(added) = added_at { e.details = Some(MediaDetails { added: Some(added), ..Default::default() }); }
        });
        self.set_panel(p);
        Ok(sub_id)
    }

    /// Makes many subclips of one media item in one go (scene detection, a shot list): one per range (ranges shorter
    /// than a frame once on the frames are skipped), named by `names` where given, else "<media> shot 1"…. With
    /// `new_bin` they go in a new bin of that name, made in the bin the media is in; else in the media's bin. Gives
    /// the bin made (if any) and the subclips' ids, in order.
    pub fn make_subclips(&mut self, media_id: Id, ranges: &[TimeRange], names: &[String], new_bin: Option<&str>,
                         added_at: Option<f64>) -> BinResult<(Option<Id>, Vec<Id>)> {
        let item_name = self.media_item(media_id).ok_or(EditError::NoSuchMedia)?.name.clone();
        let mut p = self.clone();
        let mut bin = p.bin_of(media_id);
        let mut made = None;
        if let Some(name) = new_bin {
            made = Some(p.add_bin(name, bin)?);
            bin = made;
        }
        let mut ids = vec![];
        for (i, &r) in ranges.iter().enumerate() {
            let name = names.get(i).filter(|n| !n.is_empty()).cloned().unwrap_or_else(|| format!("{item_name} shot {}", i + 1));
            match p.make_subclip_now(media_id, Some(r), &name, Some(bin), added_at) {
                Ok(id) => ids.push(id),
                Err(BinError::Edit(EditError::OutOfRange)) => continue,
                Err(e) => return Err(e),
            }
        }
        *self = p;
        Ok((made, ids))
    }

    /// Changes a subclip's in and out (in its media's time, on frames, inside the media). Clips already placed from
    /// it stay as they are.
    pub fn set_subclip_range(&mut self, id: Id, range: TimeRange) -> BinResult<()> {
        let mut p = self.panel();
        let i = p.subclips.iter().position(|s| s.id == id).ok_or(BinError::NoSuchItem)?;
        p.subclips[i].range = self.subclip_range(p.subclips[i].media_id, Some(range))?;
        self.set_panel(p);
        Ok(())
    }

    // MARK: Removing

    /// The ids of media items some clip uses, on any timeline.
    fn media_used_on_any_timeline(&self) -> HashSet<Id> {
        self.tracks.iter().chain(self.nested.iter().flat_map(|s| s.tracks.iter())).flat_map(|t| t.clips.iter().map(|c| c.media_id)).collect()
    }

    /// Takes items, bins and smart bins out of the panel: subclips go (their clips stay), bins go with their contents
    /// moving up, and media items go only when no timeline uses them (`InUse` otherwise; a nested sequence also only
    /// when it isn't open), with their subclips and source marks. Gives the media items taken out: their files are
    /// the app's to remove.
    pub fn remove_panel_items(&mut self, ids: &[Id]) -> BinResult<Vec<MediaItem>> {
        let mut p = self.clone();
        let used = p.media_used_on_any_timeline();
        let mut gone = vec![];
        for &id in ids {
            let panel = p.panel();
            if panel.bin(id).is_some() {
                p.remove_bin(id)?;
            } else if panel.smart_bin(id).is_some() {
                let mut x = panel; x.smart_bins.retain(|s| s.id != id); p.set_panel(x);
            } else if panel.subclip(id).is_some() {
                let mut x = panel; x.subclips.retain(|s| s.id != id); x.entries.retain(|e| e.id != id); p.set_panel(x);
            } else if let Some(item) = p.media_item(id).cloned() {
                if used.contains(&id) { return Err(BinError::InUse); }
                if item.kind == MediaKind::Sequence {
                    if p.focused_sequence == Some(id) { return Err(BinError::SequenceOpen); }
                    p.nested.retain(|s| s.id != id);
                }
                p.media.retain(|m| m.id != id);
                p.source_marks.retain(|m| m.media_id != id);
                gone.push(item);
            } else {
                return Err(BinError::NoSuchItem);
            }
        }
        p.prune_panel();
        *self = p;
        Ok(gone)
    }

    /// The media items no clip uses on any timeline (nested sequences and multicam included), in the project's
    /// order (Proxies.swift). Call it on the whole project: a view of a nested sequence lacks the main timeline.
    pub fn unused_media(&self) -> Vec<MediaItem> {
        let used = self.media_used_on_any_timeline();
        self.media.iter().filter(|m| !used.contains(&m.id) && Some(m.id) != self.focused_sequence).cloned().collect()
    }

    /// Takes every media item no clip uses out of the project (with its source marks, a nested sequence with its
    /// item, and what the panel kept of them) and gives them back: their files are the app's to remove.
    pub fn remove_unused_media(&mut self) -> Vec<MediaItem> {
        let unused = self.unused_media();
        if unused.is_empty() { return unused; }
        let gone: HashSet<Id> = unused.iter().map(|m| m.id).collect();
        self.media.retain(|m| !gone.contains(&m.id));
        self.source_marks.retain(|m| !gone.contains(&m.media_id));
        self.nested.retain(|s| !gone.contains(&s.id));
        self.prune_panel();
        unused
    }

    /// Drops what the panel keeps for media that is gone: their subclips, and entries of items that are no more.
    /// Entries in bins that are gone go to the top; bins and smart bins in such a bin too.
    pub fn prune_panel(&mut self) {
        if self.panel_store.is_none() { return; }
        let mut p = self.panel();
        let media: HashSet<Id> = self.media.iter().map(|m| m.id).collect();
        p.subclips.retain(|s| media.contains(&s.media_id));
        let items: HashSet<Id> = media.iter().copied().chain(p.subclips.iter().map(|s| s.id)).collect();
        let bins: HashSet<Id> = p.bins.iter().map(|b| b.id).collect();
        p.entries.retain(|e| items.contains(&e.id));
        let homeless: Vec<Id> = p.entries.iter().filter(|e| e.bin.is_some_and(|b| !bins.contains(&b))).map(|e| e.id).collect();
        for id in homeless { p.change_entry(id, |e| e.bin = None); }
        for b in p.bins.iter_mut() { if b.parent.is_some_and(|x| !bins.contains(&x)) { b.parent = None; } }
        for s in p.smart_bins.iter_mut() { if s.parent.is_some_and(|x| !bins.contains(&x)) { s.parent = None; } }
        self.set_panel(p);
    }

    // MARK: Smart bins

    /// Saves a search as a smart bin in `parent` (None: at the top). Gives its id.
    pub fn add_smart_bin(&mut self, name: &str, filter: MediaFilter, sort: MediaSort, parent: Option<Id>) -> BinResult<Id> {
        self.check_bin(parent)?;
        let bin = SmartBin { id: Id::new(), name: clean_name(name, "Smart bin"), parent, filter, sort };
        let id = bin.id;
        let mut p = self.panel();
        p.smart_bins.push(bin);
        self.set_panel(p);
        Ok(id)
    }

    /// Changes a smart bin's search and order.
    pub fn update_smart_bin(&mut self, id: Id, filter: MediaFilter, sort: Option<MediaSort>) -> BinResult<()> {
        let mut p = self.panel();
        let s = p.smart_bins.iter_mut().find(|s| s.id == id).ok_or(BinError::NoSuchBin)?;
        s.filter = filter;
        if let Some(sort) = sort { s.sort = sort; }
        self.set_panel(p);
        Ok(())
    }

    // MARK: Placing

    /// Puts a panel item on a track: a media item as `insert` does, a subclip as a clip of its media with the
    /// subclip's range (with its sound linked, as for the whole file). Gives the clip put on `track_id`.
    pub fn insert_item(&mut self, id: Id, track_id: Id, start: Time, mode: PlaceMode, link_sound: bool) -> BinResult<Clip> {
        let Some(sub) = self.panel().subclip(id).cloned() else {
            if self.media_item(id).is_none() { return Err(BinError::NoSuchItem); }
            return Ok(self.insert(id, track_id, start, mode, link_sound)?);
        };
        let range = self.source_range_of_item(id).ok_or(EditError::OutOfRange)?;
        let duration = Time(self.frames_in(range.duration, 1.0) * self.frame().0);
        if duration < self.frame() { return Err(EditError::OutOfRange.into()); }
        Ok(self.transact(|p| {
            // Placed as the whole file is, then cut to the subclip's part before anything else moves: the same track
            // choice, sound link and checks, on a copy of the media item as long as the subclip.
            let m = p.media.iter().position(|m| m.id == sub.media_id).ok_or(EditError::NoSuchMedia)?;
            let real = p.media[m].clone();
            p.media[m].duration = duration;
            let placed = p.insert(sub.media_id, track_id, start, mode, link_sound)?;
            p.media[m] = real;
            let group: HashSet<Id> = p.linked_clips(placed.id).iter().map(|c| c.id).chain([placed.id]).collect();
            for track in p.tracks.iter_mut() {
                for c in track.clips.iter_mut() { if group.contains(&c.id) { c.source_start = range.start; } }
            }
            Ok(p.clip(placed.id).cloned().unwrap_or(placed))
        })?)
    }

    /// A three-point edit (`source_edit`) of a panel item: a subclip gives the part of its media it covers (narrowed
    /// by `marks`, in the media's time, when given); a media item the marks given, or else its saved source marks.
    #[allow(clippy::too_many_arguments)]
    pub fn source_edit_item(&mut self, id: Id, marks: Option<TimeRange>, mode: SourceEditMode, playhead: Time,
                            video_track: Option<Id>, audio_track: Option<Id>, fit_to_fill: bool) -> BinResult<Vec<Clip>> {
        let sub = self.panel().subclip(id).cloned();
        let media_id = sub.as_ref().map_or(id, |s| s.media_id);
        if self.media_item(media_id).is_none() { return Err(BinError::NoSuchItem); }
        if sub.is_none() && marks.is_none() {
            return Ok(self.source_edit(id, mode, playhead, video_track, audio_track, fit_to_fill)?);
        }
        let mut range = self.source_range_of_item(id).ok_or(EditError::OutOfRange)?;
        if let Some(marks) = marks {
            let (start, end) = (range.start.max(marks.start), range.end().min(marks.end()));
            if end <= start { return Err(EditError::OutOfRange.into()); }
            range = TimeRange::new(start, end - start);
        }
        Ok(self.transact(|p| {
            // The range asked for stands in for the media's own source marks while the edit is made; they are kept.
            let kept = p.source_marks.clone();
            p.source_marks.retain(|m| m.media_id != media_id);
            p.source_marks.push(SourceMarks { media_id, in_point: Some(range.start), out_point: Some(range.end()) });
            let placed = p.source_edit(media_id, mode, playhead, video_track, audio_track, fit_to_fill)?;
            p.source_marks = kept;
            Ok(placed)
        })?)
    }

    // MARK: Checking

    pub(crate) fn panel_problems(&self) -> Vec<String> {
        let Some(p) = &self.panel_store else { return vec![] };
        let mut out = vec![];
        if p.is_empty() { out.push("empty panel saved".into()); }
        if p.bins.iter().map(|b| b.id).collect::<HashSet<_>>().len() != p.bins.len() { out.push("bin id used twice".into()); }
        for bin in &p.bins {
            if let Some(parent) = bin.parent {
                if p.bin(parent).is_none() { out.push(format!("bin {} in a bin that is gone", bin.name)); }
                if p.bin_is_inside(Some(parent), bin.id) { out.push(format!("bin {} inside itself", bin.name)); }
            }
        }
        for s in &p.smart_bins { if s.parent.is_some_and(|x| p.bin(x).is_none()) { out.push("smart bin in a bin that is gone".into()); } }
        if p.subclips.iter().map(|s| s.id).collect::<HashSet<_>>().len() != p.subclips.len() { out.push("subclip id used twice".into()); }
        for sub in &p.subclips {
            if self.media_item(sub.media_id).is_none() { out.push(format!("subclip {} without its media", sub.name)); }
            if sub.range.start < Time::ZERO || sub.range.duration <= Time::ZERO { out.push(format!("subclip {} with no length", sub.name)); }
            if self.media_item(sub.id).is_some() { out.push("subclip id is a media item's".into()); }
        }
        if p.entries.iter().map(|e| e.id).collect::<HashSet<_>>().len() != p.entries.len() { out.push("panel entry used twice".into()); }
        for e in &p.entries {
            if e.is_empty() { out.push("empty panel entry kept".into()); }
            if !self.is_panel_item(e.id) { out.push("panel entry of an item that is gone".into()); }
            if e.bin.is_some_and(|b| p.bin(b).is_none()) { out.push("item in a bin that is gone".into()); }
            if !(0..=5).contains(&e.rating) { out.push("rating outside 0…5".into()); }
        }
        out
    }

    // MARK: Where used (BinSearch.swift). Call these on the whole project, not on a view of a nested sequence.

    /// Every clip on every timeline, by the media item it plays, in timeline order (main timeline first).
    pub fn media_placements(&self) -> HashMap<Id, Vec<MediaPlacement>> {
        let mut out: HashMap<Id, Vec<MediaPlacement>> = HashMap::new();
        let timelines = std::iter::once((self.focused_sequence, &self.tracks))
            .chain(self.nested.iter().filter(|s| Some(s.id) != self.focused_sequence).map(|s| (Some(s.id), &s.tracks)));
        for (seq, tracks) in timelines {
            for track in tracks {
                for clip in &track.clips {
                    out.entry(clip.media_id).or_default().push(MediaPlacement {
                        sequence_id: seq, track_id: track.id, track_name: track.name.clone(), track_kind: track.kind,
                        clip_id: clip.id, range: clip.range(), source_range: clip.source_range(), link_id: clip.link_id,
                    });
                }
            }
        }
        out
    }

    /// The clips that use an item on any timeline: a media item's clips, or a subclip's (its media's clips that show
    /// part of its range).
    pub fn where_used(&self, id: Id) -> Vec<MediaPlacement> { self.where_used_in(id, &self.media_placements()) }

    fn where_used_in(&self, id: Id, placements: &HashMap<Id, Vec<MediaPlacement>>) -> Vec<MediaPlacement> {
        let Some(sub) = self.panel_store.as_ref().and_then(|p| p.subclip(id)) else { return placements.get(&id).cloned().unwrap_or_default() };
        placements.get(&sub.media_id).into_iter().flatten().filter(|p| {
            p.source_range.overlaps(&sub.range) || (p.source_range.duration == Time::ZERO && sub.range.contains(p.source_range.start))
        }).cloned().collect()
    }

    /// How many times the timelines use an item, a link group (a picture and its sound) counting once.
    pub fn usage_count(&self, id: Id) -> usize { Self::count_uses(&self.where_used(id)) }

    fn count_uses(uses: &[MediaPlacement]) -> usize {
        let mut groups = HashSet::new();
        uses.iter().filter(|u| match u.link_id { Some(l) => groups.insert((u.sequence_id, l)), None => true }).count()
    }

    /// Every item of the panel: media items in their order, then subclips in theirs.
    pub fn panel_items(&self) -> Vec<PanelItem> {
        let placements = self.media_placements();
        let panel = self.panel();
        let mut entries: HashMap<Id, &PanelEntry> = HashMap::new();
        for e in &panel.entries { entries.entry(e.id).or_insert(e); }
        let bins: HashSet<Id> = panel.bins.iter().map(|b| b.id).collect();
        let place = |id: Id| entries.get(&id).and_then(|e| e.bin).filter(|b| bins.contains(b));
        let mut out = vec![];
        for (i, item) in self.media.iter().enumerate() {
            let e = entries.get(&item.id);
            out.push(PanelItem {
                id: item.id, media_id: item.id, is_subclip: false, name: item.name.clone(), kind: item.kind,
                category: MediaCategory::of(item), duration: if item.has_no_length() { Time::ZERO } else { item.duration },
                source_range: self.source_range_of_item(item.id), width: item.width, height: item.height,
                frame_rate: item.frame_rate, has_audio: item.has_audio, bin: place(item.id), label: e.and_then(|e| e.label),
                rating: e.map(|e| e.rating).unwrap_or(0), flag: e.map(|e| e.flag).unwrap_or_default(),
                notes: e.map(|e| e.notes.clone()).unwrap_or_default(), details: e.and_then(|e| e.details.clone()),
                usage_count: Self::count_uses(placements.get(&item.id).map(|v| v.as_slice()).unwrap_or(&[])), order: i,
            });
        }
        for (i, sub) in panel.subclips.iter().enumerate() {
            let Some(item) = self.media_item(sub.media_id) else { continue };
            let e = entries.get(&sub.id);
            let range = self.source_range_of_item(sub.id);
            // A subclip shows its media's file details, with its own date added.
            let media_details = entries.get(&item.id).and_then(|e| e.details.clone());
            let details = match e.and_then(|e| e.details.as_ref()).and_then(|d| d.added) {
                Some(added) => Some(MediaDetails { added: Some(added), ..media_details.unwrap_or_default() }),
                None => media_details.map(|d| MediaDetails { added: None, ..d }),
            };
            out.push(PanelItem {
                id: sub.id, media_id: item.id, is_subclip: true, name: sub.name.clone(), kind: item.kind,
                category: MediaCategory::of(item), duration: range.map(|r| r.duration).unwrap_or(Time::ZERO), source_range: range,
                width: item.width, height: item.height, frame_rate: item.frame_rate, has_audio: item.has_audio, bin: place(sub.id),
                label: e.and_then(|e| e.label), rating: e.map(|e| e.rating).unwrap_or(0), flag: e.map(|e| e.flag).unwrap_or_default(),
                notes: e.map(|e| e.notes.clone()).unwrap_or_default(), details,
                usage_count: Self::count_uses(&self.where_used_in(sub.id, &placements)), order: self.media.len() + i,
            });
        }
        out
    }

    pub fn panel_item(&self, id: Id) -> Option<PanelItem> { self.panel_items().into_iter().find(|i| i.id == id) }

    /// Whether an item in `bin` is where `scope` looks.
    pub fn bin_scope_holds(&self, scope: BinScope, bin: Option<Id>) -> bool {
        match scope {
            BinScope::Everywhere => true,
            BinScope::Inside(b) => bin == b,
            BinScope::Under(b) => self.panel().bin_is_inside(bin, b),
        }
    }

    /// The items that match a search, in order.
    pub fn panel_items_matching(&self, filter: &MediaFilter, sort: MediaSort) -> Vec<PanelItem> {
        let items = self.panel_items().into_iter().filter(|i| filter.matches(i, self.bin_scope_holds(filter.scope, i.bin))).collect();
        Self::sorted_items(items, sort)
    }

    /// What a smart bin shows now (empty for an unknown one).
    pub fn smart_bin_items(&self, id: Id) -> Vec<PanelItem> {
        match self.panel().smart_bin(id) { Some(s) => self.panel_items_matching(&s.filter, s.sort), None => vec![] }
    }

    /// One bin's list (None: the top): its bins and smart bins by name, and the items directly in it, sorted.
    pub fn bin_contents(&self, bin: Option<Id>, sort: MediaSort) -> BinContents {
        let p = self.panel();
        if bin.is_some_and(|b| p.bin(b).is_none()) { return BinContents { bins: vec![], smart_bins: vec![], items: vec![] }; }
        let home = |parent: Option<Id>| parent.filter(|x| p.bin(*x).is_some());
        let mut bins: Vec<Bin> = p.bins.iter().filter(|b| home(b.parent) == bin).cloned().collect();
        bins.sort_by(|a, b| compare_names(&a.name, &b.name));
        let mut smart: Vec<SmartBin> = p.smart_bins.iter().filter(|b| home(b.parent) == bin).cloned().collect();
        smart.sort_by(|a, b| compare_names(&a.name, &b.name));
        BinContents { bins, smart_bins: smart, items: Self::sorted_items(self.panel_items().into_iter().filter(|i| i.bin == bin).collect(), sort) }
    }

    /// Items in an order; ties go by name, then by the order they came in.
    pub fn sorted_items(mut items: Vec<PanelItem>, sort: MediaSort) -> Vec<PanelItem> {
        use std::cmp::Ordering;
        let f = |o: Option<f64>| o.unwrap_or(f64::MIN);
        let key = |a: &PanelItem, b: &PanelItem| -> Ordering {
            match sort.key {
                MediaSortKey::Name => compare_names(&a.name, &b.name),
                // Items from before dates were kept come first.
                MediaSortKey::DateAdded => f(a.details.as_ref().and_then(|d| d.added)).total_cmp(&f(b.details.as_ref().and_then(|d| d.added))),
                MediaSortKey::Created => f(a.details.as_ref().and_then(|d| d.created)).total_cmp(&f(b.details.as_ref().and_then(|d| d.created))),
                MediaSortKey::Duration => a.duration.cmp(&b.duration),
                MediaSortKey::Kind => a.category.cmp(&b.category),
                MediaSortKey::Usage => a.usage_count.cmp(&b.usage_count),
                MediaSortKey::Rating => a.rating.cmp(&b.rating),
                // Unlabelled last.
                MediaSortKey::Label => a.label.map(|l| l as usize).unwrap_or(99).cmp(&b.label.map(|l| l as usize).unwrap_or(99)),
                MediaSortKey::Resolution => (a.width * a.height).cmp(&(b.width * b.height)),
                MediaSortKey::FrameRate => a.frame_rate.map(|r| r.per_second()).unwrap_or(0.0)
                    .total_cmp(&b.frame_rate.map(|r| r.per_second()).unwrap_or(0.0)),
            }
        };
        items.sort_by(|a, b| {
            let mut r = key(a, b);
            if !sort.ascending { r = r.reverse(); }
            if r == Ordering::Equal && sort.key != MediaSortKey::Name { r = compare_names(&a.name, &b.name); }
            r.then(a.order.cmp(&b.order))
        });
        items
    }
}

/// Readable names of the codecs in media files, from their four-character codes.
pub fn codec_name(four_cc: &str) -> String {
    match four_cc {
        "avc1" | "avc3" => "H.264", "hvc1" | "hev1" => "HEVC", "dvh1" | "dvhe" => "HEVC (Dolby Vision)",
        "apco" => "ProRes 422 Proxy", "apcs" => "ProRes 422 LT", "apcn" => "ProRes 422", "apch" => "ProRes 422 HQ",
        "ap4h" => "ProRes 4444", "ap4x" => "ProRes 4444 XQ", "aprn" => "ProRes RAW", "aprh" => "ProRes RAW HQ",
        "jpeg" | "mjpa" | "mjpb" => "Motion JPEG", "mp4v" => "MPEG-4", "vp08" => "VP8", "vp09" => "VP9", "av01" => "AV1",
        "aac " | "mp4a" => "AAC", "lpcm" | "sowt" | "twos" | "in24" | "in32" | "fl32" | "fl64" | "raw " => "PCM",
        ".mp3" | "mp3 " => "MP3", "alac" => "Apple Lossless", "ac-3" => "AC-3", "ec-3" => "E-AC-3",
        "opus" | "Opus" => "Opus", "fLaC" | "flac" => "FLAC",
        other => return other.trim().to_string(),
    }.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_sort_as_read() {
        assert_eq!(compare_names("Bin 2", "bin 10"), std::cmp::Ordering::Less);
        assert_eq!(fold_text("Éclair Ça"), "eclair ca");
    }

    #[test]
    fn a_scope_is_written_as_swift_writes_it() {
        let id = Id::new();
        for scope in [BinScope::Everywhere, BinScope::Inside(None), BinScope::Inside(Some(id)), BinScope::Under(id)] {
            let text = serde_json::to_string(&scope).unwrap();
            assert_eq!(serde_json::from_str::<BinScope>(&text).unwrap(), scope);
        }
        assert_eq!(serde_json::to_value(BinScope::Under(id)).unwrap(), json!({"under": {"_0": id}}));
    }
}
