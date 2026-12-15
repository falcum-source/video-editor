//! Layout presets, as Core/Sources/EditorCore/Layouts.swift: picture in picture, split screens and facecams, made
//! from clips on stacked video tracks by setting their position and scale and a crop (a plain rectangle mask in the
//! clip's own picture, `is_layout_mask`).
//!
//! - Everything is worked out in the project's frame, so a vertical 9:16 project gets layouts that fit it.
//! - A cell is filled (`LayoutOptions::fill`, the picture cropped to the cell's shape) or holds the whole picture.
//!   Which part of the picture to keep: a `PictureBox` (`region`, e.g. the face of a webcam), the middle when None.
//! - Applying a layout sets the clip's position, scale and turn (their keyframes go), replaces its layout mask (and
//!   any plain crop mask: a rectangle or ellipse that cuts, isn't inverted, has no feather, turn or animation), and
//!   with `slide_in` keyframes the picture in from the nearest edge of the frame.
//!
//! Masks and keyframes are kept in the clip as the iPad writes them (JSON), so they are made here in that form.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::model::{Clip, ClipTransform, FitMode, Id, MediaKind, Project, ProjectSettings, TrackKind};
use crate::time::Time;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// A part of a clip's own picture: its centre from the picture's centre and its size, in picture widths and heights
/// (y down), as masks are (Tracking.swift's `PictureBox`).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PictureBox {
    pub center_x: f64,
    pub center_y: f64,
    pub width: f64,
    pub height: f64,
}

impl PictureBox {
    pub const WHOLE: PictureBox = PictureBox { center_x: 0.0, center_y: 0.0, width: 1.0, height: 1.0 };
    pub fn new(center_x: f64, center_y: f64, width: f64, height: f64) -> Self { PictureBox { center_x, center_y, width, height } }
}

/// A corner of the frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LayoutCorner { TopLeft, TopRight, BottomLeft, BottomRight }

impl LayoutCorner {
    pub const ALL: [LayoutCorner; 4] = [LayoutCorner::TopLeft, LayoutCorner::TopRight, LayoutCorner::BottomLeft, LayoutCorner::BottomRight];
    pub fn title(self) -> &'static str {
        match self {
            LayoutCorner::TopLeft => "Top left",
            LayoutCorner::TopRight => "Top right",
            LayoutCorner::BottomLeft => "Bottom left",
            LayoutCorner::BottomRight => "Bottom right",
        }
    }
    fn is_left(self) -> bool { matches!(self, LayoutCorner::TopLeft | LayoutCorner::BottomLeft) }
    fn is_top(self) -> bool { matches!(self, LayoutCorner::TopLeft | LayoutCorner::TopRight) }
}

/// The shape a picture is cut to in its cell.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LayoutShape { Rectangle, Rounded, Circle }

impl LayoutShape {
    pub const ALL: [LayoutShape; 3] = [LayoutShape::Rectangle, LayoutShape::Rounded, LayoutShape::Circle];
    pub fn title(self) -> &'static str {
        match self { LayoutShape::Rectangle => "Rectangle", LayoutShape::Rounded => "Rounded", LayoutShape::Circle => "Circle" }
    }
}

/// A place in the frame for one picture: shares of the frame's width and height from its top-left corner.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct LayoutCell {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl LayoutCell {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self { LayoutCell { x, y, width, height } }
    pub fn center_x(&self) -> f64 { self.x + self.width / 2.0 }
    pub fn center_y(&self) -> f64 { self.y + self.height / 2.0 }
    pub fn max_x(&self) -> f64 { self.x + self.width }
    pub fn max_y(&self) -> f64 { self.y + self.height }
}

/// How the pictures of a layout are put in their cells.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LayoutOptions {
    /// Space between cells, as a share of the frame's shorter side.
    pub gap: f64,
    /// Space between the cells and the frame's edges (and a picture in picture's distance from its corner), as a
    /// share of the frame's shorter side.
    pub margin: f64,
    /// Rounded corners: 0 square … 1 as round as the shorter side allows.
    pub roundness: f64,
    /// Fill each cell (the picture cropped to its shape) rather than show the whole picture inside it.
    pub fill: bool,
    /// Slides each picture in from the nearest edge of the frame over this long at the clip's start; None: no motion.
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub slide_in: Option<Time>,
}

impl Default for LayoutOptions {
    fn default() -> Self { Self::SPLIT_SCREEN }
}

impl LayoutOptions {
    pub const SPLIT_SCREEN: LayoutOptions = LayoutOptions { gap: 0.01, margin: 0.0, roundness: 0.0, fill: true, slide_in: None };
    pub const PICTURE_IN_PICTURE: LayoutOptions = LayoutOptions { gap: 0.0, margin: 0.04, roundness: 0.12, fill: true, slide_in: None };
    pub const GAP_RANGE: (f64, f64) = (0.0, 0.2);
    pub const MARGIN_RANGE: (f64, f64) = (0.0, 0.3);

    fn clamped(self) -> LayoutOptions {
        let c = |v: f64, (lo, hi): (f64, f64), d: f64| if v.is_finite() { v.max(lo).min(hi) } else { d };
        LayoutOptions {
            gap: c(self.gap, Self::GAP_RANGE, 0.01),
            margin: c(self.margin, Self::MARGIN_RANGE, 0.0),
            roundness: c(self.roundness, (0.0, 1.0), 0.0),
            fill: self.fill,
            slide_in: self.slide_in.filter(|s| *s > Time::ZERO),
        }
    }
}

/// Split screens: two, three or four pictures side by side in the frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SplitLayout {
    /// Two halves, left and right.
    SideBySide,
    /// Two halves, top and bottom (the usual one for vertical video).
    Stacked,
    ThreeColumns,
    ThreeRows,
    /// One big picture and two small ones: big on the left in a wide frame, on top in a tall one.
    OneAndTwo,
    /// Four pictures, two by two.
    Grid,
}

impl SplitLayout {
    pub const ALL: [SplitLayout; 6] = [SplitLayout::SideBySide, SplitLayout::Stacked, SplitLayout::ThreeColumns,
        SplitLayout::ThreeRows, SplitLayout::OneAndTwo, SplitLayout::Grid];

    pub fn title(self) -> &'static str {
        match self {
            SplitLayout::SideBySide => "Side by side",
            SplitLayout::Stacked => "Stacked",
            SplitLayout::ThreeColumns => "Three columns",
            SplitLayout::ThreeRows => "Three rows",
            SplitLayout::OneAndTwo => "One big, two small",
            SplitLayout::Grid => "Grid of four",
        }
    }

    pub fn cell_count(self) -> usize {
        match self {
            SplitLayout::SideBySide | SplitLayout::Stacked => 2,
            SplitLayout::ThreeColumns | SplitLayout::ThreeRows | SplitLayout::OneAndTwo => 3,
            SplitLayout::Grid => 4,
        }
    }

    /// The two-picture layout that suits a frame: side by side when it is wide, stacked when it is tall.
    pub fn two_up(settings: &ProjectSettings) -> SplitLayout {
        if settings.width >= settings.height { SplitLayout::SideBySide } else { SplitLayout::Stacked }
    }

    /// The cells, in the order clips fill them (top track first): left to right, top to bottom; the big one first.
    pub fn cells(self, frame_width: i64, frame_height: i64, options: LayoutOptions) -> Vec<LayoutCell> {
        let o = options.clamped();
        let (w, h) = (frame_width.max(1) as f64, frame_height.max(1) as f64);
        let short = w.min(h);
        let (gap, margin) = (o.gap * short, o.margin * short);
        // The space inside the margin, in pixels.
        let (ix, iy, iw, ih) = (margin, margin, (w - 2.0 * margin).max(1.0), (h - 2.0 * margin).max(1.0));
        let cell = |x: f64, y: f64, cw: f64, ch: f64| LayoutCell::new(x / w, y / h, cw.max(1.0) / w, ch.max(1.0) / h);
        // A grid of the space (or part of it), left to right then top to bottom.
        let grid = |cols: usize, rows: usize, x: f64, y: f64, width: f64, height: f64| -> Vec<LayoutCell> {
            let cw = (width - gap * (cols - 1) as f64) / cols as f64;
            let ch = (height - gap * (rows - 1) as f64) / rows as f64;
            let mut out = vec![];
            for r in 0..rows {
                for c in 0..cols {
                    out.push(cell(x + c as f64 * (cw + gap), y + r as f64 * (ch + gap), cw, ch));
                }
            }
            out
        };
        match self {
            SplitLayout::SideBySide => grid(2, 1, ix, iy, iw, ih),
            SplitLayout::Stacked => grid(1, 2, ix, iy, iw, ih),
            SplitLayout::ThreeColumns => grid(3, 1, ix, iy, iw, ih),
            SplitLayout::ThreeRows => grid(1, 3, ix, iy, iw, ih),
            SplitLayout::Grid => grid(2, 2, ix, iy, iw, ih),
            SplitLayout::OneAndTwo => {
                if w >= h {
                    let half = (iw - gap) / 2.0;
                    let mut out = vec![cell(ix, iy, half, ih)];
                    out.extend(grid(1, 2, ix + half + gap, iy, half, ih));
                    out
                } else {
                    let half = (ih - gap) / 2.0;
                    let mut out = vec![cell(ix, iy, iw, half)];
                    out.extend(grid(2, 1, ix, iy + half + gap, iw, half));
                    out
                }
            }
        }
    }
}

/// Where a clip's picture goes to show in a cell: its transform, and the mask that crops it (None: none needed), as
/// the clip keeps masks.
#[derive(Clone, Debug, PartialEq)]
pub struct LayoutPlacement {
    pub transform: ClipTransform,
    pub mask: Option<Value>,
    /// The part of the picture that shows (picture widths and heights from its centre, as masks).
    pub shown: PictureBox,
}

const SCALE_RANGE: (f64, f64) = (0.01, 100.0);
const POSITION_RANGE: (f64, f64) = (-100.0, 100.0);

/// A mask as the iPad writes one (Masks.swift): every number at its default but those given.
fn mask_json(id: Id, ellipse: bool, center_x: f64, center_y: f64, width: f64, height: f64, roundness: f64) -> Value {
    let a = |v: f64| json!({"value": v, "keyframes": []});
    json!({
        "id": id, "shape": if ellipse { "ellipse" } else { "rectangle" }, "inverted": false,
        "centerX": a(center_x), "centerY": a(center_y), "width": a(width), "height": a(height),
        "rotation": a(0.0), "feather": a(0.0), "roundness": a(roundness), "opacity": a(1.0),
        "mode": "cut", "amount": 40.0,
    })
}

/// A mask's number (its default when not written).
fn mask_value(mask: &Value, key: &str, default: f64) -> f64 {
    mask.get(key).and_then(|a| a.get("value")).and_then(|v| v.as_f64()).unwrap_or(default)
}

fn mask_id(mask: &Value) -> Option<Id> { mask.get("id").and_then(|v| v.as_str()).and_then(Id::parse) }

impl Project {
    /// The id of a clip's layout mask: the same each time, so applying another layout replaces it.
    pub fn layout_mask_id(clip_id: Id) -> Id {
        let tag = uuid::Uuid::from_bytes([0x6c, 0x61, 0x79, 0x6f, 0x75, 0x74, 0x4d, 0x61, 0x73, 0x6b, 0, 0, 0, 0, 0, 1]);
        Id::derived(clip_id, Id(tag))
    }

    /// Whether a mask is a layout's crop (or a plain crop like it, which a layout replaces).
    pub fn is_layout_mask(mask: &Value, clip_id: Id) -> bool {
        if mask_id(mask) == Some(Self::layout_mask_id(clip_id)) { return true; }
        let animated = ["centerX", "centerY", "width", "height", "rotation", "feather", "roundness", "opacity"].iter()
            .any(|k| mask.get(*k).and_then(|a| a.get("keyframes")).and_then(|k| k.as_array()).is_some_and(|k| !k.is_empty()));
        mask.get("mode").and_then(|m| m.as_str()).unwrap_or("cut") == "cut"
            && !mask.get("inverted").and_then(|v| v.as_bool()).unwrap_or(false)
            && mask_value(mask, "feather", 20.0) == 0.0 && !animated
            && mask_value(mask, "rotation", 0.0) == 0.0 && mask_value(mask, "opacity", 1.0) == 1.0
    }

    /// The picture's size in pixels as the clip shows it (upright); a title's is the frame's.
    pub fn picture_size(&self, clip: &Clip) -> (f64, f64) {
        let frame = (self.settings.width as f64, self.settings.height as f64);
        match self.media_item(clip.media_id) {
            Some(item) if item.kind != MediaKind::Title && item.width > 0 && item.height > 0 => (item.width as f64, item.height as f64),
            _ => frame,
        }
    }

    /// How much the clip's picture is scaled across and up by its fit mode (its own scale aside), as the compositor
    /// does it.
    pub fn fit_scale(&self, clip: &Clip) -> (f64, f64) {
        let (pw, ph) = self.picture_size(clip);
        let (across, up) = (self.settings.width as f64 / pw, self.settings.height as f64 / ph);
        match clip.transform.fit {
            FitMode::Fit => (across.min(up), across.min(up)),
            FitMode::Fill => (across.max(up), across.max(up)),
            FitMode::Stretch => (across, up),
            // One file pixel is one frame pixel.
            FitMode::Original => (1.0, 1.0),
        }
    }

    /// Where a point of a clip's own picture (from its centre in picture widths and heights, y down) is in the
    /// frame, in frame widths and heights from the frame's centre, with the clip's position, scale and turn as they
    /// are set (not animated).
    pub fn frame_point(&self, clip: &Clip, picture_x: f64, picture_y: f64) -> (f64, f64) {
        let t = clip.transform;
        let (pw, ph) = self.picture_size(clip);
        let (bx, by) = self.fit_scale(clip);
        let (x, y) = (picture_x * pw * bx * t.scale, picture_y * ph * by * t.scale);
        let a = t.rotation.to_radians();
        let (rx, ry) = (x * a.cos() - y * a.sin(), x * a.sin() + y * a.cos());
        (rx / self.settings.width as f64 + t.x, ry / self.settings.height as f64 + t.y)
    }

    /// The visible clips under a time that a layout can arrange, top track first: on video tracks that aren't
    /// hidden, not titles or adjustment layers (they lie over the pictures).
    pub fn layout_candidates(&self, time: Time) -> Vec<Id> {
        self.tracks.iter().rev()
            .filter(|t| t.kind == TrackKind::Video && !t.hidden)
            .filter_map(|t| t.clip_at(time))
            .filter(|c| self.media_item(c.media_id)
                .is_some_and(|m| matches!(m.kind, MediaKind::Video | MediaKind::Image | MediaKind::Sequence)))
            .map(|c| c.id)
            .collect()
    }

    /// Where a clip's picture goes to show in a cell (`region`: the part of the picture to keep, the whole picture
    /// when None). Nothing changes; for previews and the layout edits.
    pub fn layout_placement(&self, clip: &Clip, cell: LayoutCell, region: Option<PictureBox>, fill: bool,
                            shape: LayoutShape, roundness: f64) -> LayoutPlacement {
        let (fw, fh) = (self.settings.width as f64, self.settings.height as f64);
        let (picture_w, picture_h) = self.picture_size(clip);
        let (bx, by) = self.fit_scale(clip);
        // Frame pixels at scale 1.
        let (pw, ph) = ((picture_w * bx).max(1.0), (picture_h * by).max(1.0));
        let finite = |v: f64, d: f64| if v.is_finite() { v } else { d };
        let mut r = region.unwrap_or(PictureBox::WHOLE);
        r.width = finite(r.width, 1.0).clamp(0.01, 1.0);
        r.height = finite(r.height, 1.0).clamp(0.01, 1.0);
        r.center_x = finite(r.center_x, 0.0).max(-0.5 + r.width / 2.0).min(0.5 - r.width / 2.0);
        r.center_y = finite(r.center_y, 0.0).max(-0.5 + r.height / 2.0).min(0.5 - r.height / 2.0);
        let (cw, ch) = ((cell.width * fw).max(1.0), (cell.height * fh).max(1.0));
        let (across, up) = (cw / (r.width * pw), ch / (r.height * ph));
        let s = (if fill { across.max(up) } else { across.min(up) }).max(SCALE_RANGE.0).min(SCALE_RANGE.1);
        // The part that shows: the cell's size in picture units when filling (inside the region), else the region.
        let vw = if fill { (cw / (s * pw)).min(1.0) } else { r.width };
        let vh = if fill { (ch / (s * ph)).min(1.0) } else { r.height };
        let cx = r.center_x.max(-0.5 + vw / 2.0).min(0.5 - vw / 2.0);
        let cy = r.center_y.max(-0.5 + vh / 2.0).min(0.5 - vh / 2.0);
        let transform = ClipTransform { x: cell.center_x() - 0.5 - cx * pw * s / fw, y: cell.center_y() - 0.5 - cy * ph * s / fh,
            scale: s, rotation: 0.0, fit: clip.transform.fit };
        let shown = PictureBox::new(cx, cy, vw, vh);
        let round = match shape { LayoutShape::Rounded => roundness.max(0.12), LayoutShape::Rectangle => roundness, LayoutShape::Circle => 0.0 };
        let cropped = vw < 0.999 || vh < 0.999;
        if !cropped && round <= 0.0 && shape != LayoutShape::Circle {
            return LayoutPlacement { transform, mask: None, shown };
        }
        let mask = mask_json(Self::layout_mask_id(clip.id), shape == LayoutShape::Circle, cx, cy, vw, vh, round.clamp(0.0, 1.0));
        LayoutPlacement { transform, mask: Some(mask), shown }
    }

    /// Puts a clip's picture in a cell: transform (position, scale and turn keyframes go), layout mask, and the slide
    /// in. Only for clips with a picture of their own (not adjustment layers).
    fn put_in_cell(&mut self, clip_id: Id, cell: LayoutCell, region: Option<PictureBox>, shape: LayoutShape,
                   options: LayoutOptions) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let mut clip = self.tracks[t].clips[c].clone();
        match self.media_item(clip.media_id) {
            Some(item) if !matches!(item.kind, MediaKind::Adjustment | MediaKind::Audio) => {}
            _ => return Err(EditError::WrongTrackKind),
        }
        let placed = self.layout_placement(&clip, cell, region, options.fill, shape, options.roundness);
        clip.transform = placed.transform;
        for p in ["x", "y", "scale", "rotation"] { clip.keyframes[p] = json!([]); }
        let index = clip.masks.iter().position(|m| Self::is_layout_mask(m, clip_id));
        clip.masks.retain(|m| !Self::is_layout_mask(m, clip_id));
        if let Some(mut mask) = placed.mask {
            // A mask id is used once in the project: a copy of the clip may hold the same derived one.
            let id = mask_id(&mask);
            let taken = self.tracks.iter().any(|tr| tr.clips.iter().any(|o| o.id != clip_id && o.masks.iter().any(|m| mask_id(m) == id)));
            if taken { mask["id"] = json!(Id::new()); }
            let at = index.unwrap_or(clip.masks.len()).min(clip.masks.len());
            clip.masks.insert(at, mask);
        }
        self.tracks[t].clips[c] = clip;
        if let Some(slide) = options.slide_in { self.slide_in(clip_id, cell, slide)?; }
        Ok(())
    }

    /// Keyframes that slide a placed picture in from the frame's edge nearest its cell, easing out, over `length` (at
    /// most the clip's length less a frame). Nothing for a clip shorter than two frames.
    fn slide_in(&mut self, clip_id: Id, cell: LayoutCell, length: Time) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        let frame = self.frame();
        let rate = self.settings.frame_rate;
        let clip = &self.tracks[t].clips[c];
        let d = rate.snap(length.min(clip.duration - frame));
        if d < frame { return Ok(()); }
        let edges = [
            ("x", cell.center_x(), -(cell.max_x() + 0.02)), ("x", 1.0 - cell.center_x(), 1.0 - cell.x + 0.02),
            ("y", cell.center_y(), -(cell.max_y() + 0.02)), ("y", 1.0 - cell.center_y(), 1.0 - cell.y + 0.02),
        ];
        // The first of the nearest, as Swift's `min(by:)` picks.
        let edge = edges.iter().fold(edges[0], |best, e| if e.1 < best.1 { *e } else { best });
        let (property, _, offset) = edge;
        let fin = if property == "x" { clip.transform.x } else { clip.transform.y };
        let key = |time: Time, value: f64, easing: Easing| {
            json!({"time": clip.source_time(rate.snap(time)), "value": value.max(POSITION_RANGE.0).min(POSITION_RANGE.1), "easing": easing})
        };
        let keys = json!([key(clip.start, fin + offset, Easing::EaseOut), key(clip.start + d, fin, Easing::Linear)]);
        self.tracks[t].clips[c].keyframes[property] = keys;
        Ok(())
    }

    // MARK: Layouts

    /// Arranges clips in a split screen: the first clip in the first cell and so on (pass them top track first, e.g.
    /// `layout_candidates`). Clips past the layout's cells are left as they are. One edit.
    pub fn apply_split_layout(&mut self, layout: SplitLayout, clip_ids: &[Id], options: LayoutOptions) -> EditResult<()> {
        let mut ids: Vec<Id> = vec![];
        for id in clip_ids { if !ids.contains(id) { ids.push(*id); } }
        if ids.is_empty() { return Err(EditError::NoSuchClip); }
        let o = options.clamped();
        let cells = layout.cells(self.settings.width, self.settings.height, o);
        let shape = if o.roundness > 0.0 { LayoutShape::Rounded } else { LayoutShape::Rectangle };
        self.transact(|p| {
            for (id, cell) in ids.iter().zip(cells) { p.put_in_cell(*id, cell, None, shape, o)?; }
            Ok(())
        })
    }

    /// The cell of a picture in picture: `size` of the frame's width (0.05…1), in a corner, `margin` from its edges,
    /// with the shape of the picture's part shown (`region`, the whole picture when None); square for a circle.
    pub fn picture_in_picture_cell(&self, clip: &Clip, corner: LayoutCorner, size: f64, region: Option<PictureBox>,
                                   shape: LayoutShape, margin: f64) -> LayoutCell {
        let (fw, fh) = (self.settings.width as f64, self.settings.height as f64);
        let (pw, ph) = self.picture_size(clip);
        let r = region.unwrap_or(PictureBox::WHOLE);
        let rw = (if r.width.is_finite() { r.width } else { 1.0 }).clamp(0.01, 1.0);
        let rh = (if r.height.is_finite() { r.height } else { 1.0 }).clamp(0.01, 1.0);
        let aspect = if shape == LayoutShape::Circle { 1.0 } else { (rw * pw) / (rh * ph).max(1.0) };
        let m = (if margin.is_finite() { margin } else { 0.0 }).clamp(0.0, 0.3) * fw.min(fh);
        let mut w = (if size.is_finite() { size } else { 0.33 }).clamp(0.05, 1.0) * fw;
        let mut h = w / aspect;
        // Kept inside the frame.
        let (room_w, room_h) = ((fw - 2.0 * m).max(1.0), (fh - 2.0 * m).max(1.0));
        if w > room_w { h *= room_w / w; w = room_w; }
        if h > room_h { w *= room_h / h; h = room_h; }
        let x = if corner.is_left() { m } else { fw - m - w };
        let y = if corner.is_top() { m } else { fh - m - h };
        LayoutCell::new(x / fw, y / fh, w / fw, h / fh)
    }

    /// Shrinks a clip into a corner over what is under it, whole (`options.fill` is ignored). One edit.
    pub fn apply_picture_in_picture(&mut self, clip_id: Id, corner: LayoutCorner, size: f64, options: LayoutOptions) -> EditResult<()> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let mut o = options.clamped();
        o.fill = true;
        let cell = self.picture_in_picture_cell(&clip, corner, size, None, LayoutShape::Rectangle, o.margin);
        let shape = if o.roundness > 0.0 { LayoutShape::Rounded } else { LayoutShape::Rectangle };
        self.transact(|p| p.put_in_cell(clip_id, cell, None, shape, o))
    }

    /// A webcam clip as a facecam over a game: cropped to the face (`face`, the whole picture when None), `size` of
    /// the frame's width, in a corner, cut to a shape. One edit.
    pub fn apply_facecam(&mut self, clip_id: Id, face: Option<PictureBox>, corner: LayoutCorner, size: f64,
                         shape: LayoutShape, options: LayoutOptions) -> EditResult<()> {
        let clip = self.clip(clip_id).ok_or(EditError::NoSuchClip)?.clone();
        let mut o = options.clamped();
        o.fill = true;
        let cell = self.picture_in_picture_cell(&clip, corner, size, face, shape, o.margin);
        self.transact(|p| p.put_in_cell(clip_id, cell, face, shape, o))
    }

    /// One recording with the facecam in it (a game capture), made into a vertical-video layout: a copy of the clip on
    /// a video track above shows the face across the top `face_share` of the frame, the clip itself the game (`game`,
    /// the middle when None) below. The copy is silent and not linked, so the sound plays once. Gives the copy's id.
    /// One edit.
    pub fn apply_facecam_split(&mut self, clip_id: Id, face: PictureBox, game: Option<PictureBox>, face_share: f64,
                               options: LayoutOptions) -> EditResult<Id> {
        let (at_track, at_clip) = self.located(clip_id)?;
        if self.tracks[at_track].locked { return Err(EditError::TrackLocked); }
        if self.tracks[at_track].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let original = self.tracks[at_track].clips[at_clip].clone();
        match self.media_item(original.media_id) {
            Some(item) if matches!(item.kind, MediaKind::Video | MediaKind::Image | MediaKind::Sequence) => {}
            _ => return Err(EditError::WrongTrackKind),
        }
        let o = options.clamped();
        let share = (if face_share.is_finite() { face_share } else { 0.4 }).clamp(0.15, 0.85);
        let fh = self.settings.height as f64;
        let short = self.settings.width.min(self.settings.height) as f64;
        let gap = o.gap * short / fh;
        let margin = o.margin * short;
        let (mx, my) = (margin / self.settings.width as f64, margin / fh);
        let inner = 1.0 - 2.0 * my - gap;
        let top = LayoutCell::new(mx, my, 1.0 - 2.0 * mx, inner * share);
        let bottom = LayoutCell::new(mx, top.max_y() + gap, 1.0 - 2.0 * mx, inner * (1.0 - share));
        let shape = if o.roundness > 0.0 { LayoutShape::Rounded } else { LayoutShape::Rectangle };
        self.transact(|p| {
            let track_id = p.tracks[at_track].id;
            // A video track above it with room, else a new one on top.
            let mut target = (at_track + 1..p.tracks.len()).find(|&t| {
                p.tracks[t].kind == TrackKind::Video && !p.tracks[t].locked
                    && !p.tracks[t].clips.iter().any(|c| c.range().overlaps(&original.range()))
            });
            if target.is_none() {
                let id = p.add_track(TrackKind::Video);
                target = p.tracks.iter().position(|t| t.id == id);
            }
            let t = target.ok_or(EditError::NoSuchTrack)?;
            if p.tracks.iter().position(|tr| tr.id == track_id) == Some(t) { return Err(EditError::NoSuchTrack); }
            let mut copy = original.clone();
            copy.id = Id::new();
            copy.renew_effect_ids();
            copy.link_id = None;
            copy.muted = true;
            copy.transition_in = None;
            copy.audio_effects = vec![];
            let copy_id = copy.id;
            p.tracks[t].clips.push(copy);
            p.tracks[t].clips.sort_by_key(|c| c.start);
            p.put_in_cell(copy_id, top, Some(face), shape, o)?;
            p.put_in_cell(clip_id, bottom, game, shape, o)?;
            Ok(copy_id)
        })
    }

    /// Back to the whole frame: position and turn to none, scale 1 (their keyframes go) and the layout mask off. The
    /// fit mode stays. One edit.
    pub fn reset_layout(&mut self, clip_id: Id) -> EditResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        let clip = &mut self.tracks[t].clips[c];
        clip.transform = ClipTransform { fit: clip.transform.fit, ..ClipTransform::default() };
        for p in ["x", "y", "scale", "rotation"] { clip.keyframes[p] = json!([]); }
        clip.masks.retain(|m| !Self::is_layout_mask(m, clip_id));
        Ok(())
    }
}
