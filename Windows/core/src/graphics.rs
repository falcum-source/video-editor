//! Shapes and graphics, as in Core/Sources/EditorCore/Graphics.swift: a graphic is a title clip (media kind `Title`,
//! no file) whose `Clip::graphic` holds shapes, drawn under the title's words. Everything a title has works on it:
//! moving, trimming, transform, opacity, keyframes, effects, masks, blend modes, and words on top.
//!
//! Shapes are placed like a clip's transform: `x`, `y` from the centre in frame widths and heights; `width` in frame
//! widths and `height` in frame heights. Each shape's numbers may have keyframes (in the media's own time, as
//! effects' settings), keyed by `GraphicParameter`. A `GraphicCounter` replaces the title's words with a clock.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult, PlaceMode};
use crate::model::*;
use crate::time::Time;
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::BTreeMap;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShapeKind { Rectangle, RoundedRectangle, Ellipse, Line, Arrow, Polygon, Star }

impl ShapeKind {
    pub const ALL: [ShapeKind; 7] = [ShapeKind::Rectangle, ShapeKind::RoundedRectangle, ShapeKind::Ellipse, ShapeKind::Line,
                                     ShapeKind::Arrow, ShapeKind::Polygon, ShapeKind::Star];
    pub fn title(self) -> &'static str {
        match self {
            ShapeKind::Rectangle => "Rectangle", ShapeKind::RoundedRectangle => "Rounded rectangle",
            ShapeKind::Ellipse => "Ellipse", ShapeKind::Line => "Line", ShapeKind::Arrow => "Arrow",
            ShapeKind::Polygon => "Polygon", ShapeKind::Star => "Star",
        }
    }
    /// Drawn as a stroke only (no fill).
    pub fn is_open(self) -> bool { matches!(self, ShapeKind::Line | ShapeKind::Arrow) }
}

/// A shape's numbers that can be animated.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GraphicParameter { X, Y, Width, Height, Rotation, CornerRadius, StrokeWidth, Reveal, Opacity }

impl GraphicParameter {
    pub const ALL: [GraphicParameter; 9] = [GraphicParameter::X, GraphicParameter::Y, GraphicParameter::Width,
        GraphicParameter::Height, GraphicParameter::Rotation, GraphicParameter::CornerRadius, GraphicParameter::StrokeWidth,
        GraphicParameter::Reveal, GraphicParameter::Opacity];
    pub fn key(self) -> &'static str {
        match self {
            GraphicParameter::X => "x", GraphicParameter::Y => "y", GraphicParameter::Width => "width",
            GraphicParameter::Height => "height", GraphicParameter::Rotation => "rotation",
            GraphicParameter::CornerRadius => "cornerRadius", GraphicParameter::StrokeWidth => "strokeWidth",
            GraphicParameter::Reveal => "reveal", GraphicParameter::Opacity => "opacity",
        }
    }
    pub fn from_key(key: &str) -> Option<GraphicParameter> { Self::ALL.into_iter().find(|p| p.key() == key) }
    pub fn title(self) -> &'static str {
        match self {
            GraphicParameter::X => "Position X", GraphicParameter::Y => "Position Y", GraphicParameter::Width => "Width",
            GraphicParameter::Height => "Height", GraphicParameter::Rotation => "Rotation",
            GraphicParameter::CornerRadius => "Corner radius", GraphicParameter::StrokeWidth => "Stroke width",
            GraphicParameter::Reveal => "Reveal", GraphicParameter::Opacity => "Opacity",
        }
    }
    pub fn range(self) -> (f64, f64) {
        match self {
            GraphicParameter::X | GraphicParameter::Y => (-2.0, 2.0),
            GraphicParameter::Width | GraphicParameter::Height => (0.0, 4.0),
            GraphicParameter::Rotation => (-36_000.0, 36_000.0),
            // A fraction of the shorter side.
            GraphicParameter::CornerRadius => (0.0, 0.5),
            // A fraction of the frame's height.
            GraphicParameter::StrokeWidth => (0.0, 0.2),
            GraphicParameter::Reveal | GraphicParameter::Opacity => (0.0, 1.0),
        }
    }
    pub fn default_value(self) -> f64 {
        match self {
            GraphicParameter::Width => 0.3,
            GraphicParameter::Height => 0.2,
            GraphicParameter::Reveal | GraphicParameter::Opacity => 1.0,
            _ => 0.0,
        }
    }
    pub fn clamp(self, v: f64) -> f64 {
        let (lo, hi) = self.range();
        if v.is_finite() { v.clamp(lo, hi) } else { self.default_value() }
    }
}

/// A colour, sRGB 0…1 (RGBA in Looks.swift).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Rgba { pub red: f64, pub green: f64, pub blue: f64, pub alpha: f64 }

impl Rgba {
    pub const WHITE: Rgba = Rgba { red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0 };
    pub const BLACK: Rgba = Rgba { red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0 };
    pub fn new(red: f64, green: f64, blue: f64, alpha: f64) -> Rgba { Rgba { red, green, blue, alpha } }
    pub fn clamped(self) -> Rgba {
        let c = |v: f64| if v.is_finite() { v.clamp(0.0, 1.0) } else { 0.0 };
        Rgba::new(c(self.red), c(self.green), c(self.blue), c(self.alpha))
    }
    /// Blended `amount` (0…1) of the way towards `other`.
    pub fn mixed(self, other: Rgba, amount: f64) -> Rgba {
        let t = if amount.is_finite() { amount.clamp(0.0, 1.0) } else { 0.0 };
        if t == 0.0 { return self; }
        if t == 1.0 { return other; }
        let m = |a: f64, b: f64| a + (b - a) * t;
        Rgba::new(m(self.red, other.red), m(self.green, other.green), m(self.blue, other.blue), m(self.alpha, other.alpha))
    }
}

/// One keyframe of a shape's number, in the media's own time.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct ShapeKeyframe { pub time: Time, pub value: f64, pub easing: Easing }

/// A shape's number that may change over the clip (Animatable in Keyframes.swift). With no keyframes it is `value`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ShapeValue { pub value: f64, pub keyframes: Vec<ShapeKeyframe> }

impl ShapeValue {
    pub fn new(value: f64) -> ShapeValue { ShapeValue { value, keyframes: vec![] } }
    pub fn is_animated(&self) -> bool { !self.keyframes.is_empty() }
    /// The value at a media time: before the first keyframe its value, after the last its value, in between by the
    /// earlier one's easing.
    pub fn value_at(&self, time: Time) -> f64 {
        let (Some(first), Some(last)) = (self.keyframes.first(), self.keyframes.last()) else { return self.value };
        if time <= first.time { return first.value; }
        if time >= last.time { return last.value; }
        let (mut low, mut high) = (0, self.keyframes.len() - 1);
        while low < high {
            let mid = (low + high).div_ceil(2);
            if self.keyframes[mid].time <= time { low = mid } else { high = mid - 1 }
        }
        let (a, b) = (self.keyframes[low], self.keyframes[low + 1]);
        let span = (b.time - a.time).0 as f64;
        let f = if span > 0.0 { (time - a.time).0 as f64 / span } else { 1.0 };
        if a.easing == Easing::Hold { return a.value; }
        a.value + (b.value - a.value) * a.easing.progress(f)
    }
    /// Sets the keyframe at a time: one closer than `tolerance` is changed in place, else a new one is added.
    fn set(&mut self, time: Time, value: f64, tolerance: Time) {
        if let Some(k) = self.keyframes.iter_mut().find(|k| (k.time - time).0.abs() < tolerance.0) {
            k.value = value;
        } else {
            self.keyframes.push(ShapeKeyframe { time, value, easing: Easing::Linear });
            self.keyframes.sort_by_key(|k| k.time);
        }
    }
}

/// A fill that runs from one colour to the next.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct GraphicGradient {
    /// At least two, spread evenly.
    pub colors: Vec<Rgba>,
    /// The direction of a linear gradient, degrees clockwise from left-to-right.
    pub angle: f64,
    /// From the centre outwards instead.
    pub radial: bool,
}

impl GraphicGradient {
    fn clamped(&self) -> Option<GraphicGradient> {
        if self.colors.len() < 2 { return None; }
        Some(GraphicGradient { colors: self.colors.iter().take(8).map(|c| c.clamped()).collect(),
                               angle: if self.angle.is_finite() { self.angle } else { 0.0 }, radial: self.radial })
    }
}

/// A soft shadow under a shape.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GraphicShadow {
    pub color: Rgba,
    /// Blur, in frame heights (0…0.2).
    pub radius: f64,
    /// In frame heights (−0.2…0.2), right and down.
    pub offset_x: f64,
    pub offset_y: f64,
}

impl Default for GraphicShadow {
    fn default() -> Self { GraphicShadow { color: Rgba::new(0.0, 0.0, 0.0, 0.5), radius: 0.01, offset_x: 0.0, offset_y: 0.006 } }
}

impl GraphicShadow {
    fn clamped(&self) -> GraphicShadow {
        let c = |v: f64, lo: f64, hi: f64| if v.is_finite() { v.clamp(lo, hi) } else { 0.0 };
        GraphicShadow { color: self.color.clamped(), radius: c(self.radius, 0.0, 0.2), offset_x: c(self.offset_x, -0.2, 0.2),
                        offset_y: c(self.offset_y, -0.2, 0.2) }
    }
}

/// One shape of a graphic.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GraphicShape {
    pub id: Id,
    pub kind: ShapeKind,
    /// The animatable numbers, keyed by `GraphicParameter::key`; a missing one is its default.
    pub parameters: BTreeMap<String, ShapeValue>,
    /// Corners of a polygon, points of a star (3…24).
    pub sides: i64,
    /// A star's inner points, as a share of its outer radius (0.1…0.95).
    pub inner_ratio: f64,
    /// None: not filled (a line or an arrow never is).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fill: Option<Rgba>,
    /// Drawn instead of `fill` when set.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gradient: Option<GraphicGradient>,
    /// The outline's colour; None: none. Its width is `strokeWidth`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stroke: Option<Rgba>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shadow: Option<GraphicShadow>,
    /// An arrow's head length, as a share of the arrow's length (0.05…0.5).
    pub arrow_head: f64,
    /// `reveal` runs from 0 to 1 over the clip (a progress bar), whatever it is set to.
    pub reveal_follows_clip: bool,
}

impl<'de> Deserialize<'de> for GraphicShape {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            id: Option<Id>, kind: Option<serde_json::Value>, parameters: Option<BTreeMap<String, ShapeValue>>,
            sides: Option<i64>, inner_ratio: Option<f64>, fill: Option<Rgba>, gradient: Option<GraphicGradient>,
            stroke: Option<Rgba>, shadow: Option<GraphicShadow>, arrow_head: Option<f64>, reveal_follows_clip: Option<bool>,
        }
        let r = Raw::deserialize(d)?;
        Ok(GraphicShape {
            id: r.id.unwrap_or_default(),
            // A shape kind from a newer app is drawn as a rectangle rather than refusing the project.
            kind: r.kind.and_then(|k| serde_json::from_value(k).ok()).unwrap_or(ShapeKind::Rectangle),
            parameters: r.parameters.unwrap_or_default(), sides: r.sides.unwrap_or(5), inner_ratio: r.inner_ratio.unwrap_or(0.45),
            fill: r.fill, gradient: r.gradient, stroke: r.stroke, shadow: r.shadow, arrow_head: r.arrow_head.unwrap_or(0.2),
            reveal_follows_clip: r.reveal_follows_clip.unwrap_or(false),
        })
    }
}

/// A shape as drawn at one moment, in frame pixels (y down).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ShapeState {
    pub center_x: f64, pub center_y: f64,
    pub width: f64, pub height: f64,
    /// Degrees, clockwise.
    pub rotation: f64,
    pub corner_radius: f64,
    pub stroke_width: f64,
    /// 0…1: how much of it shows, from its left edge.
    pub reveal: f64,
    pub opacity: f64,
}

impl GraphicShape {
    /// A shape with its numbers given; only those not at their defaults are kept.
    #[allow(clippy::too_many_arguments)]
    pub fn new(kind: ShapeKind, x: f64, y: f64, width: f64, height: f64, corner_radius: f64, fill: Option<Rgba>) -> GraphicShape {
        let mut shape = GraphicShape { id: Id::new(), kind, parameters: BTreeMap::new(), sides: 5, inner_ratio: 0.45, fill,
            gradient: None, stroke: None, shadow: None, arrow_head: 0.2, reveal_follows_clip: false };
        for (p, v) in [(GraphicParameter::X, x), (GraphicParameter::Y, y), (GraphicParameter::Width, width),
                       (GraphicParameter::Height, height), (GraphicParameter::CornerRadius, corner_radius)] {
            if v != p.default_value() { shape.parameters.insert(p.key().into(), ShapeValue::new(p.clamp(v))); }
        }
        shape
    }

    /// A number at a media time, with its keyframes; its default when not set.
    pub fn value(&self, parameter: GraphicParameter, source_time: Time) -> f64 {
        match self.parameters.get(parameter.key()) {
            Some(a) => parameter.clamp(a.value_at(source_time)),
            None => parameter.default_value(),
        }
    }

    /// Sets a number without keyframes (they are dropped).
    pub fn set(&mut self, parameter: GraphicParameter, value: f64) {
        self.parameters.insert(parameter.key().into(), ShapeValue::new(parameter.clamp(value)));
    }

    /// Every value in range (unknown keys dropped), sides and ratios kept sensible.
    pub fn clamped(&self) -> GraphicShape {
        let mut out = self.clone();
        let mut p = BTreeMap::new();
        for key in GraphicParameter::ALL {
            let Some(a) = self.parameters.get(key.key()) else { continue };
            let mut a = a.clone();
            a.value = key.clamp(a.value);
            let mut keys: Vec<ShapeKeyframe> = a.keyframes.iter()
                .map(|k| ShapeKeyframe { time: k.time, value: key.clamp(k.value), easing: k.easing.normalized() }).collect();
            keys.sort_by_key(|k| k.time);
            let mut unique: Vec<ShapeKeyframe> = vec![];
            for k in keys { if unique.last().map(|u| u.time) != Some(k.time) { unique.push(k); } }
            a.keyframes = unique;
            p.insert(key.key().to_string(), a);
        }
        out.parameters = p;
        out.sides = self.sides.clamp(3, 24);
        out.inner_ratio = if self.inner_ratio.is_finite() { self.inner_ratio.clamp(0.1, 0.95) } else { 0.45 };
        out.arrow_head = if self.arrow_head.is_finite() { self.arrow_head.clamp(0.05, 0.5) } else { 0.2 };
        out.fill = if self.kind.is_open() { None } else { self.fill.map(|c| c.clamped()) };
        out.gradient = if self.kind.is_open() { None } else { self.gradient.as_ref().and_then(|g| g.clamped()) };
        out.stroke = self.stroke.map(|c| c.clamped());
        out.shadow = self.shadow.map(|s| s.clamped());
        out
    }

    /// Where and how it is drawn at a moment, in pixels of a frame `frame_width` × `frame_height` (y down).
    /// `clip_progress`: how far through its clip (0…1), for `reveal_follows_clip`.
    pub fn state(&self, source_time: Time, clip_progress: f64, frame_width: f64, frame_height: f64) -> ShapeState {
        let v = |p| self.value(p, source_time);
        let (w, h) = (v(GraphicParameter::Width) * frame_width, v(GraphicParameter::Height) * frame_height);
        let reveal = if self.reveal_follows_clip { if clip_progress.is_finite() { clip_progress.clamp(0.0, 1.0) } else { 0.0 } }
                     else { v(GraphicParameter::Reveal) };
        let corner = if self.kind == ShapeKind::RoundedRectangle { v(GraphicParameter::CornerRadius).max(0.0) } else { 0.0 };
        ShapeState {
            center_x: frame_width / 2.0 + v(GraphicParameter::X) * frame_width,
            center_y: frame_height / 2.0 + v(GraphicParameter::Y) * frame_height,
            width: w, height: if self.kind.is_open() { 0.0 } else { h }, rotation: v(GraphicParameter::Rotation),
            corner_radius: corner * w.min(h), stroke_width: v(GraphicParameter::StrokeWidth) * frame_height, reveal,
            opacity: v(GraphicParameter::Opacity),
        }
    }

    /// The corners of a polygon, star or arrow (and a line's two ends), around the box's centre in its own pixels
    /// (y down, before rotation). Empty for the shapes drawn as rectangles and ellipses.
    pub fn outline(&self, width: f64, height: f64) -> Vec<(f64, f64)> {
        let (rx, ry) = (width / 2.0, height / 2.0);
        match self.kind {
            ShapeKind::Rectangle | ShapeKind::RoundedRectangle | ShapeKind::Ellipse => vec![],
            ShapeKind::Line => vec![(-rx, 0.0), (rx, 0.0)],
            ShapeKind::Arrow => {
                // The shaft, then the head's two barbs from the tip.
                let share = if self.arrow_head.is_finite() { self.arrow_head.clamp(0.05, 0.5) } else { 0.2 };
                let head = (width * share).min(width);
                let spread = head * 0.6;
                vec![(-rx, 0.0), (rx, 0.0), (rx - head, -spread), (rx, 0.0), (rx - head, spread)]
            }
            ShapeKind::Polygon | ShapeKind::Star => {
                let n = self.sides.clamp(3, 24) as usize;
                let count = if self.kind == ShapeKind::Star { n * 2 } else { n };
                let inner = if self.inner_ratio.is_finite() { self.inner_ratio.clamp(0.1, 0.95) } else { 0.45 };
                (0..count).map(|i| {
                    // The first point straight up.
                    let angle = -std::f64::consts::PI / 2.0 + i as f64 * 2.0 * std::f64::consts::PI / count as f64;
                    let r = if self.kind == ShapeKind::Star && i % 2 == 1 { inner } else { 1.0 };
                    (angle.cos() * rx * r, angle.sin() * ry * r)
                }).collect()
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum CounterMode { #[default] Countdown, CountUp }

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum CounterFormat {
    /// "9"
    Seconds,
    /// "1:05"
    #[default]
    MinutesSeconds,
    /// "1:02:05"
    HoursMinutesSeconds,
}

/// A running clock drawn as a graphic's words.
#[derive(Clone, Debug, PartialEq, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct GraphicCounter {
    pub mode: CounterMode,
    pub format: CounterFormat,
    /// Where a countdown starts (None: the clip's length, so it ends on 0 as the clip ends) or a count up starts.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<Time>,
    /// Words before and after the number.
    pub prefix: String,
    pub suffix: String,
}

impl<'de> Deserialize<'de> for GraphicCounter {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { mode: Option<serde_json::Value>, format: Option<serde_json::Value>, from: Option<Time>,
                     prefix: Option<String>, suffix: Option<String> }
        let r = Raw::deserialize(d)?;
        Ok(GraphicCounter {
            mode: r.mode.and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default(),
            format: r.format.and_then(|v| serde_json::from_value(v).ok()).unwrap_or_default(),
            from: r.from, prefix: r.prefix.unwrap_or_default(), suffix: r.suffix.unwrap_or_default(),
        })
    }
}

impl GraphicCounter {
    /// The words at a clip time. A countdown shows whole seconds left rounded up, and 0 at the end; a count up
    /// whole seconds gone.
    pub fn text(&self, clip_time: Time, clip_duration: Time) -> String {
        let elapsed = clip_time.as_seconds().max(0.0);
        let seconds = match self.mode {
            CounterMode::Countdown => ((self.from.unwrap_or(clip_duration).as_seconds() - elapsed - 1e-9).ceil() as i64).max(0),
            CounterMode::CountUp => ((self.from.unwrap_or(Time::ZERO).as_seconds() + elapsed + 1e-9).floor() as i64).max(0),
        };
        format!("{}{}{}", self.prefix, Self::format(seconds, self.format), self.suffix)
    }

    pub fn format(seconds: i64, format: CounterFormat) -> String {
        match format {
            CounterFormat::Seconds => format!("{seconds}"),
            CounterFormat::MinutesSeconds => format!("{}:{:02}", seconds / 60, seconds % 60),
            CounterFormat::HoursMinutesSeconds => format!("{}:{:02}:{:02}", seconds / 3600, seconds / 60 % 60, seconds % 60),
        }
    }
}

/// What a graphic clip draws: its shapes, lowest first, and optionally a clock as its words.
#[derive(Clone, Debug, PartialEq, Serialize, Default)]
pub struct GraphicContent {
    pub shapes: Vec<GraphicShape>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub counter: Option<GraphicCounter>,
}

impl<'de> Deserialize<'de> for GraphicContent {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { shapes: Option<Vec<GraphicShape>>, counter: Option<GraphicCounter> }
        let r = Raw::deserialize(d)?;
        Ok(GraphicContent { shapes: r.shapes.unwrap_or_default(), counter: r.counter })
    }
}

impl GraphicContent {
    /// One shape, for `insert_graphic(GraphicContent::shape(ShapeKind::Star, …))`.
    pub fn shape(kind: ShapeKind, fill: Option<Rgba>) -> GraphicContent {
        let open = kind.is_open();
        let mut shape = GraphicShape::new(kind, 0.0, 0.0, if open { 0.3 } else { 0.2 }, if open { 0.0 } else { 0.3 },
                                          if kind == ShapeKind::RoundedRectangle { 0.2 } else { 0.0 }, if open { None } else { fill });
        if open {
            shape.stroke = Some(fill.unwrap_or(Rgba::WHITE));
            shape.set(GraphicParameter::StrokeWidth, 0.01);
        }
        GraphicContent { shapes: vec![shape], counter: None }
    }

    pub fn clamped(&self) -> GraphicContent {
        GraphicContent { shapes: self.shapes.iter().take(64).map(|s| s.clamped()).collect(), counter: self.counter.clone() }
    }

    /// The words to draw over the shapes at a clip time: the counter's clock, else the title's own words.
    pub fn words(&self, title_text: &str, clip_time: Time, clip_duration: Time) -> String {
        match &self.counter {
            Some(c) => c.text(clip_time, clip_duration),
            None => title_text.to_string(),
        }
    }

    /// A short name for the media list ("Star", "Graphic").
    pub fn name(&self) -> &'static str {
        if let Some(c) = &self.counter { return if c.mode == CounterMode::CountUp { "Timer" } else { "Countdown" }; }
        if self.shapes.len() == 1 { return self.shapes[0].kind.title(); }
        "Graphic"
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GraphicError {
    /// The clip isn't a graphic (or isn't a title clip that could become one).
    NotAGraphic,
    NoSuchShape,
    Edit(EditError),
}

impl From<EditError> for GraphicError { fn from(e: EditError) -> Self { GraphicError::Edit(e) } }

impl fmt::Display for GraphicError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            GraphicError::NotAGraphic => f.write_str("That clip isn't a graphic."),
            GraphicError::NoSuchShape => f.write_str("That shape is no longer there."),
            GraphicError::Edit(e) => e.fmt(f),
        }
    }
}

pub type GraphicResult<T> = Result<T, GraphicError>;


impl Project {
    /// Whether a clip is a graphic (a title clip with shapes).
    pub fn is_graphic(&self, clip: &Clip) -> bool {
        clip.graphic.is_some() && self.media_item(clip.media_id).is_some_and(|m| m.kind == MediaKind::Title)
    }

    #[allow(clippy::too_many_arguments)]
    /// Puts a graphic on a video track (as a title is put): a title clip with no words unless `title` gives some
    /// (a button's label), drawn over the shapes.
    pub fn insert_graphic(&mut self, content: &GraphicContent, title: Option<serde_json::Value>, name: Option<&str>,
                          track_id: Id, start: Time, duration: Time, mode: PlaceMode) -> EditResult<Clip> {
        let t = self.track_index(track_id)?;
        if self.tracks[t].kind != TrackKind::Video { return Err(EditError::WrongTrackKind); }
        if self.tracks[t].locked { return Err(EditError::TrackLocked); }
        let content = content.clamped();
        let item = MediaItem::new(name.unwrap_or(content.name()), MediaKind::Title, "", Time::ZERO);
        let media_id = item.id;
        self.media.push(item);
        let length = self.frame().max(self.settings.frame_rate.floor(duration));
        let mut clip = Clip::new(media_id, start, length);
        clip.title = Some(title.unwrap_or_else(|| crate::title::default_title("")));
        clip.graphic = Some(content);
        Ok(self.place(clip, t, mode))
    }

    /// Changes a graphic's shapes (or turns a title clip into a graphic; None turns it back into a plain title).
    pub fn set_graphic(&mut self, clip_id: Id, content: Option<&GraphicContent>) -> GraphicResult<()> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked.into()); }
        if self.media_item(self.tracks[t].clips[c].media_id).map(|m| m.kind) != Some(MediaKind::Title) {
            return Err(GraphicError::NotAGraphic);
        }
        self.tracks[t].clips[c].graphic = content.map(|g| g.clamped());
        Ok(())
    }

    fn located_shape(&self, shape_id: Id, clip_id: Id) -> GraphicResult<(usize, usize, usize)> {
        let (t, c) = self.located(clip_id)?;
        if self.tracks[t].locked { return Err(EditError::TrackLocked.into()); }
        let graphic = self.tracks[t].clips[c].graphic.as_ref().ok_or(GraphicError::NotAGraphic)?;
        let s = graphic.shapes.iter().position(|s| s.id == shape_id).ok_or(GraphicError::NoSuchShape)?;
        Ok((t, c, s))
    }

    /// A timeline time inside a clip as its media time, for a keyframe.
    fn shape_keyframe_time(&self, clip: &Clip, time: Time) -> GraphicResult<Time> {
        let t = self.settings.frame_rate.snap(time);
        if t < clip.start || t > clip.end() { return Err(EditError::OutOfRange.into()); }
        Ok(clip.source_time(t))
    }

    fn shape_value(&mut self, at: (usize, usize, usize), parameter: GraphicParameter) -> &mut ShapeValue {
        let shape = &mut self.tracks[at.0].clips[at.1].graphic.as_mut().unwrap().shapes[at.2];
        shape.parameters.entry(parameter.key().into()).or_insert_with(|| ShapeValue::new(parameter.default_value()))
    }

    /// Without keyframes: sets the number. With keyframes: sets (adds or replaces) the keyframe at `time` (timeline
    /// time, inside the clip). Kept inside the parameter's range.
    pub fn set_shape_parameter(&mut self, parameter: GraphicParameter, shape_id: Id, clip_id: Id, value: f64,
                               time: Option<Time>) -> GraphicResult<()> {
        let at = self.located_shape(shape_id, clip_id)?;
        let clip = self.tracks[at.0].clips[at.1].clone();
        if !value.is_finite() { return Err(EditError::OutOfRange.into()); }
        let v = parameter.clamp(value);
        let animated = clip.graphic.as_ref().unwrap().shapes[at.2].parameters.get(parameter.key()).is_some_and(|a| a.is_animated());
        if !animated {
            self.shape_value(at, parameter).value = v;
        } else {
            let time = time.ok_or(EditError::OutOfRange)?;
            let t = self.shape_keyframe_time(&clip, time)?;
            let tolerance = Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed());
            self.shape_value(at, parameter).set(t, v, tolerance);
        }
        Ok(())
    }

    /// Turns animation of a shape's number on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    pub fn set_shape_keyframing(&mut self, on: bool, parameter: GraphicParameter, shape_id: Id, clip_id: Id, time: Time)
        -> GraphicResult<()> {
        let at = self.located_shape(shape_id, clip_id)?;
        let clip = self.tracks[at.0].clips[at.1].clone();
        let shape = clip.graphic.as_ref().unwrap().shapes[at.2].clone();
        let mut a = shape.parameters.get(parameter.key()).cloned().unwrap_or_else(|| ShapeValue::new(parameter.default_value()));
        if on == a.is_animated() { return Ok(()); }
        if on {
            a.keyframes = vec![ShapeKeyframe { time: self.shape_keyframe_time(&clip, time)?, value: parameter.clamp(a.value), easing: Easing::Linear }];
        } else {
            let t = self.settings.frame_rate.snap(time).clamped(clip.start, clip.end());
            a.value = shape.value(parameter, clip.source_time(t));
            a.keyframes.clear();
        }
        *self.shape_value(at, parameter) = a;
        Ok(())
    }

    /// Changes how a shape's number goes on from its keyframe at a timeline time (if there is one there).
    pub fn set_shape_keyframe_easing(&mut self, easing: Easing, parameter: GraphicParameter, shape_id: Id, clip_id: Id,
                                     time: Time) -> GraphicResult<()> {
        let at = self.located_shape(shape_id, clip_id)?;
        let clip = self.tracks[at.0].clips[at.1].clone();
        if !clip.graphic.as_ref().unwrap().shapes[at.2].parameters.contains_key(parameter.key()) { return Ok(()); }
        let t = clip.source_time(self.settings.frame_rate.snap(time));
        let tolerance = Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed());
        if let Some(k) = self.shape_value(at, parameter).keyframes.iter_mut().find(|k| (k.time - t).0.abs() < tolerance.0) {
            k.easing = easing.normalized();
        }
        Ok(())
    }

    /// Removes a shape's keyframe at a timeline time, if there is one. The last one going turns animation off at its
    /// value.
    pub fn remove_shape_keyframe(&mut self, parameter: GraphicParameter, shape_id: Id, clip_id: Id, time: Time) -> GraphicResult<()> {
        let at = self.located_shape(shape_id, clip_id)?;
        let clip = self.tracks[at.0].clips[at.1].clone();
        if !clip.graphic.as_ref().unwrap().shapes[at.2].parameters.contains_key(parameter.key()) { return Ok(()); }
        let t = clip.source_time(self.settings.frame_rate.snap(time));
        let tolerance = Clip::keyframe_tolerance(self.frame(), clip.keyframe_speed());
        let a = self.shape_value(at, parameter);
        let last = if a.keyframes.len() == 1 { Some(a.keyframes[0].value) } else { None };
        a.keyframes.retain(|k| (k.time - t).0.abs() >= tolerance.0);
        if a.keyframes.is_empty() { if let Some(v) = last { a.value = v; } }
        Ok(())
    }

    /// What is wrong with clips' graphics, for tests.
    pub fn graphic_problems(&self) -> Vec<String> {
        let mut out = vec![];
        for track in &self.tracks {
            for clip in &track.clips {
                let Some(g) = &clip.graphic else { continue };
                if self.media_item(clip.media_id).map(|m| m.kind) != Some(MediaKind::Title) {
                    out.push(format!("shapes on a clip that isn't a title on {}", track.name));
                }
                if track.kind != TrackKind::Video { out.push("a graphic on a sound track".into()); }
                if *g != g.clamped() { out.push(format!("graphic values out of range on {}", track.name)); }
            }
        }
        out
    }

    /// The shapes of a graphic already on the timeline, for placing its media again (as a title's words are).
    pub(crate) fn placed_graphic(&self, media_id: Id) -> Option<GraphicContent> {
        self.tracks.iter().flat_map(|t| &t.clips).find(|c| c.media_id == media_id).and_then(|c| c.graphic.clone())
    }
}
