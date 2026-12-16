//! Safe zones for the preview to draw, and a check that titles and captions stay clear of them, as in
//! Core/Sources/EditorCore/SafeZones.swift:
//! - each tall site's covered areas (TikTok, Shorts and Reels put buttons, the name, the caption and the sound over
//!   the bottom and right of the video), approximate: the apps move things now and then;
//! - title-safe (90%) and action-safe (93%) areas, as in broadcast.
//!
//! Everything is in fractions of the frame: 0…1 across and down from the top-left corner.

use crate::export_settings::ExportSettings;
use crate::model::*;
use crate::platform_presets::SocialPlatform;
use crate::subtitles::is_captions;
use crate::time::TimeRange;
use crate::title::{TextAlignment, TitleContent};
use serde::{Deserialize, Serialize};

/// A rectangle in fractions of the frame, from its top-left corner, y down.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct NormalizedRect { pub x: f64, pub y: f64, pub width: f64, pub height: f64 }

impl NormalizedRect {
    pub const FULL: NormalizedRect = NormalizedRect { x: 0.0, y: 0.0, width: 1.0, height: 1.0 };

    pub fn new(x: f64, y: f64, width: f64, height: f64) -> NormalizedRect { NormalizedRect { x, y, width, height } }
    pub fn max_x(&self) -> f64 { self.x + self.width }
    pub fn max_y(&self) -> f64 { self.y + self.height }
    pub fn area(&self) -> f64 { self.width.max(0.0) * self.height.max(0.0) }
    pub fn is_empty(&self) -> bool { self.width <= 0.0 || self.height <= 0.0 }

    /// The frame shrunk by `fraction` of its width and height on each side.
    pub fn inset(fraction: f64) -> NormalizedRect { NormalizedRect::new(fraction, fraction, 1.0 - 2.0 * fraction, 1.0 - 2.0 * fraction) }

    pub fn intersection(&self, other: &NormalizedRect) -> Option<NormalizedRect> {
        let (x0, y0) = (self.x.max(other.x), self.y.max(other.y));
        let (x1, y1) = (self.max_x().min(other.max_x()), self.max_y().min(other.max_y()));
        (x1 > x0 && y1 > y0).then(|| NormalizedRect::new(x0, y0, x1 - x0, y1 - y0))
    }

    /// Whether `other` lies wholly inside (with a hair of tolerance for rounding).
    pub fn contains(&self, other: &NormalizedRect) -> bool {
        let e = 1e-9;
        other.x >= self.x - e && other.y >= self.y - e && other.max_x() <= self.max_x() + e && other.max_y() <= self.max_y() + e
    }

    /// The part of this rectangle's area that `other` covers, 0…1.
    pub fn covered_fraction(&self, other: &NormalizedRect) -> f64 {
        if self.area() <= 0.0 { return 0.0; }
        self.intersection(other).map_or(0.0, |shared| shared.area() / self.area())
    }

    /// The smallest rectangle around both.
    pub fn union(&self, other: &NormalizedRect) -> NormalizedRect {
        if self.is_empty() { return *other; }
        if other.is_empty() { return *self; }
        let (x0, y0) = (self.x.min(other.x), self.y.min(other.y));
        NormalizedRect::new(x0, y0, self.max_x().max(other.max_x()) - x0, self.max_y().max(other.max_y()) - y0)
    }
}

/// One area a site's interface covers.
#[derive(Clone, Debug, PartialEq)]
pub struct CoveredArea {
    pub id: &'static str,
    /// What is there, in words ("Like, comment and share buttons").
    pub title: &'static str,
    pub rect: NormalizedRect,
}

/// What the preview draws over the picture for a site, and what titles are checked against.
#[derive(Clone, Debug, PartialEq)]
pub struct SafeZones {
    /// None: only the title-safe and action-safe areas.
    pub platform: Option<SocialPlatform>,
    /// The site's interface over the video (empty for sites that don't put anything over it).
    pub covered: Vec<CoveredArea>,
    /// Keep titles and text inside this.
    pub title_safe: NormalizedRect,
    /// Keep anything that matters inside this.
    pub action_safe: NormalizedRect,
}

impl SafeZones {
    /// 90% of the frame (5% in from each side).
    pub fn title_safe_area() -> NormalizedRect { NormalizedRect::inset(0.05) }
    /// 93% of the frame (3.5% in from each side).
    pub fn action_safe_area() -> NormalizedRect { NormalizedRect::inset(0.035) }

    pub fn new(platform: Option<SocialPlatform>, covered: Vec<CoveredArea>) -> SafeZones {
        SafeZones { platform, covered, title_safe: Self::title_safe_area(), action_safe: Self::action_safe_area() }
    }

    /// The broadcast areas alone.
    pub fn standard() -> SafeZones { Self::new(None, vec![]) }

    /// A site's zones. The covered areas are for a tall 9:16 frame; for any other shape the site shows the video
    /// differently, and only the broadcast areas apply.
    pub fn zones(platform: SocialPlatform, width: i64, height: i64) -> SafeZones {
        if !platform.is_vertical() || height <= width { return Self::new(Some(platform), vec![]); }
        Self::new(Some(platform), Self::covered_by(platform))
    }

    fn covered_by(platform: SocialPlatform) -> Vec<CoveredArea> {
        let area = |id, title, x, y, w, h| CoveredArea { id, title, rect: NormalizedRect::new(x, y, w, h) };
        match platform {
            SocialPlatform::TikTok => vec![
                area("top", "Following / For You tabs", 0.0, 0.0, 1.0, 0.08),
                area("buttons", "Profile, like, comment, share buttons", 0.86, 0.33, 0.14, 0.47),
                area("bottom", "Name, caption and sound", 0.0, 0.78, 1.0, 0.22)],
            SocialPlatform::YouTubeShorts => vec![
                area("top", "Search and menu", 0.0, 0.0, 1.0, 0.07),
                area("buttons", "Like, dislike, comment, share, remix buttons", 0.84, 0.40, 0.16, 0.45),
                area("bottom", "Title, channel, subscribe and sound", 0.0, 0.74, 1.0, 0.26)],
            // Meta's guide: keep 14% at the top and 35% at the bottom free of text.
            SocialPlatform::InstagramReels => vec![
                area("top", "Reels header and camera", 0.0, 0.0, 1.0, 0.14),
                area("buttons", "Like, comment, share buttons", 0.86, 0.45, 0.14, 0.20),
                area("bottom", "Name, caption and audio", 0.0, 0.65, 1.0, 0.35)],
            _ => vec![],
        }
    }

    /// The frame minus the covered areas' bands: the largest rectangle that avoids every top and bottom band and
    /// the side buttons. A guide for where to put text; None when nothing is covered.
    pub fn clear_area(&self) -> Option<NormalizedRect> {
        if self.covered.is_empty() { return None; }
        let (mut top, mut bottom, mut left, mut right) = (0.0f64, 1.0f64, 0.0f64, 1.0f64);
        for a in self.covered.iter().map(|c| c.rect) {
            if a.width >= 0.99 {
                if a.y <= 0.001 { top = top.max(a.max_y()); } else if a.max_y() >= 0.999 { bottom = bottom.min(a.y); }
            } else if a.x <= 0.001 {
                left = left.max(a.max_x());
            } else if a.max_x() >= 0.999 {
                right = right.min(a.x);
            }
        }
        (right > left && bottom > top).then(|| NormalizedRect::new(left, top, right - left, bottom - top))
    }

    /// Checks pieces of text against these zones. A piece warns when more than `tolerance` of it is under a covered
    /// area, or when it pokes out of the title-safe area.
    pub fn check(&self, items: &[SafeZoneItem], tolerance: f64) -> Vec<SafeZoneWarning> {
        let mut found = vec![];
        for item in items.iter().filter(|i| !i.rect.is_empty()) {
            let covering: Vec<CoveredArea> = self.covered.iter().filter(|a| item.rect.covered_fraction(&a.rect) > tolerance).cloned().collect();
            if !covering.is_empty() {
                found.push(SafeZoneWarning { item: item.clone(), kind: SafeZoneWarningKind::Covered { platform: self.platform, areas: covering } });
            } else if !self.title_safe.contains(&item.rect) {
                found.push(SafeZoneWarning { item: item.clone(), kind: SafeZoneWarningKind::OutsideTitleSafe });
            }
        }
        found
    }
}

/// A piece of text on screen to check: a title or caption clip, where it is drawn.
#[derive(Clone, Debug, PartialEq)]
pub struct SafeZoneItem {
    pub clip_id: Id,
    /// The title's words (shortened), to name it in the warning.
    pub name: String,
    pub rect: NormalizedRect,
    pub is_caption: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SafeZoneWarningKind {
    Covered { platform: Option<SocialPlatform>, areas: Vec<CoveredArea> },
    OutsideTitleSafe,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SafeZoneWarning {
    pub item: SafeZoneItem,
    pub kind: SafeZoneWarningKind,
}

impl SafeZoneWarning {
    pub fn message(&self) -> String {
        let what = if self.item.is_caption { "Captions".to_string() } else { format!("The title “{}”", self.item.name) };
        match &self.kind {
            SafeZoneWarningKind::Covered { platform, areas } => {
                let names = areas.iter().map(|a| a.title.to_lowercase()).collect::<Vec<_>>().join(" and ");
                let site = platform.map_or("the app's ".to_string(), |p| format!("{}'s ", p.title()));
                format!("{what} sit under {site}{names}. Move them up or toward the middle.")
            }
            SafeZoneWarningKind::OutsideTitleSafe =>
                format!("{what} reach close to the edge of the frame (outside the title-safe area) and may be cut off."),
        }
    }
}

impl Project {
    /// Where each title and caption is drawn in a frame of `width` × `height` (None: the project's), worked out
    /// from its words, size and transform the way the title renderer lays them out: centred, wrapped inside 88% of
    /// the width. The letters' widths are estimated (about 0.55 of their height), so treat it as a close guide. Only
    /// clips in `range` (None: the whole timeline) on video tracks that are drawn; resting position and scale.
    pub fn text_items(&self, range: Option<TimeRange>, width: Option<i64>, height: Option<i64>, include_captions: bool) -> Vec<SafeZoneItem> {
        let w = width.unwrap_or(self.settings.width).max(1) as f64;
        let h = height.unwrap_or(self.settings.height).max(1) as f64;
        let mut items = vec![];
        for track in self.tracks.iter().filter(|t| t.kind == TrackKind::Video && !t.hidden) {
            let captions = is_captions(track);
            if captions && !include_captions { continue; }
            for clip in &track.clips {
                let Some(title) = clip.title_content() else { continue };
                if title.text.trim().is_empty() { continue; }
                if let Some(r) = range { if clip.end() <= r.start || clip.start >= r.end() { continue; } }
                let Some(rect) = text_rect(&title, &clip.transform, w, h) else { continue };
                let words = title.text.replace('\n', " ");
                let name = if words.chars().count() > 24 { format!("{}…", words.chars().take(23).collect::<String>()) } else { words };
                items.push(SafeZoneItem { clip_id: clip.id, name, rect, is_caption: captions });
            }
        }
        items
    }

    /// Titles and captions that sit under a site's interface or near the frame's edge, for an export in `settings`.
    pub fn safe_zone_warnings(&self, platform: Option<SocialPlatform>, settings: &ExportSettings) -> Vec<SafeZoneWarning> {
        let (w, h) = settings.resolution.size(self.settings.width, self.settings.height);
        let zones = platform.map_or_else(SafeZones::standard, |p| SafeZones::zones(p, w, h));
        let range = settings.range.resolve(self);
        zones.check(&self.text_items(range, Some(w), Some(h), settings.include_captions), 0.02)
    }
}

/// The estimated box of a title's letters in a frame (fractions of it).
pub fn text_rect(title: &TitleContent, t: &ClipTransform, w: f64, h: f64) -> Option<NormalizedRect> {
    let font_size = (h * title.size).max(4.0);
    let line_height = font_size * 1.2;
    let char_width = font_size * 0.55;
    let available = (w * 0.88).max(1.0);
    let (mut lines, mut widest) = (0usize, 0.0f64);
    for paragraph in title.display_text().split('\n') {
        // Greedy wrapping by words.
        let (mut line, mut count) = (0.0f64, 1usize);
        for word in paragraph.split(' ').filter(|w| !w.is_empty()) {
            let word_width = word.chars().count() as f64 * char_width;
            let with_word = if line == 0.0 { word_width } else { line + char_width + word_width };
            if with_word > available && line > 0.0 {
                widest = widest.max(line);
                count += 1;
                line = word_width.min(available);
            } else {
                line = with_word.min(available);
            }
        }
        widest = widest.max(line);
        lines += count;
    }
    if lines == 0 || widest <= 0.0 { return None; }
    let (box_w, box_h) = (widest, lines as f64 * line_height);
    let cx = match title.alignment {
        TextAlignment::Leading => w * 0.06 + box_w / 2.0,
        TextAlignment::Trailing => w * 0.94 - box_w / 2.0,
        TextAlignment::Center => w / 2.0,
    };
    let cy = h / 2.0;
    // The picture is scaled about its centre, turned, then moved by (x, y) frame widths / heights.
    let s = if t.scale.is_finite() { t.scale } else { 1.0 };
    let angle = (if t.rotation.is_finite() { t.rotation } else { 0.0 }).to_radians();
    let (mut min_x, mut min_y, mut max_x, mut max_y) = (f64::INFINITY, f64::INFINITY, f64::NEG_INFINITY, f64::NEG_INFINITY);
    for (dx, dy) in [(-box_w / 2.0, -box_h / 2.0), (box_w / 2.0, -box_h / 2.0), (box_w / 2.0, box_h / 2.0), (-box_w / 2.0, box_h / 2.0)] {
        let (px, py) = ((cx - w / 2.0 + dx) * s, (cy - h / 2.0 + dy) * s);
        let (rx, ry) = (px * angle.cos() - py * angle.sin(), px * angle.sin() + py * angle.cos());
        let (fx, fy) = (w * (0.5 + t.x) + rx, h * (0.5 + t.y) + ry);
        min_x = min_x.min(fx); min_y = min_y.min(fy); max_x = max_x.max(fx); max_y = max_y.max(fy);
    }
    if !(min_x.is_finite() && min_y.is_finite() && max_x.is_finite() && max_y.is_finite()) { return None; }
    Some(NormalizedRect::new(min_x / w, min_y / h, (max_x - min_x) / w, (max_y - min_y) / h))
}
