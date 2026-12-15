//! Ready-made graphics built from shapes and titles, as in Core/Sources/EditorCore/GraphicTemplates.swift: a lower
//! third, a subscribe button, a progress bar, a countdown, a kill-feed banner and a facecam frame. A template is only a
//! few ordinary clips: each part goes on a video track of its own above the lowest one (new tracks are added where none
//! is free), all at the same place and length and linked, so they move and trim together and each can still be edited
//! on its own. With `nest`, they become one compound clip instead.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::graphics::*;
use crate::model::*;
use crate::time::{Time, TimeRange};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GraphicTemplate { LowerThird, SubscribeButton, ProgressBar, Countdown, KillFeed, FacecamFrame }

impl GraphicTemplate {
    pub const ALL: [GraphicTemplate; 6] = [GraphicTemplate::LowerThird, GraphicTemplate::SubscribeButton, GraphicTemplate::ProgressBar,
                                           GraphicTemplate::Countdown, GraphicTemplate::KillFeed, GraphicTemplate::FacecamFrame];
    pub fn title(self) -> &'static str {
        match self {
            GraphicTemplate::LowerThird => "Lower third", GraphicTemplate::SubscribeButton => "Subscribe button",
            GraphicTemplate::ProgressBar => "Progress bar", GraphicTemplate::Countdown => "Countdown",
            GraphicTemplate::KillFeed => "Kill feed", GraphicTemplate::FacecamFrame => "Facecam frame",
        }
    }
    /// How long it lasts when no length is asked for. None: to the end of the timeline (at least 5 seconds).
    pub fn default_duration(self) -> Option<Time> {
        match self {
            GraphicTemplate::LowerThird => Some(Time::seconds(5.0)),
            GraphicTemplate::SubscribeButton | GraphicTemplate::KillFeed => Some(Time::seconds(4.0)),
            GraphicTemplate::Countdown => Some(Time::seconds(10.0)),
            GraphicTemplate::ProgressBar | GraphicTemplate::FacecamFrame => None,
        }
    }
}

/// The words and colour a template is made with.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TemplateOptions {
    /// The main words (a name; the killer's name in a kill feed; the facecam's label).
    pub text: String,
    /// The second line (a role; the other player in a kill feed).
    pub detail: String,
    pub accent: Rgba,
    pub font_name: String,
}

impl TemplateOptions {
    pub fn new(text: &str, detail: &str) -> TemplateOptions {
        TemplateOptions { text: text.into(), detail: detail.into(), accent: Rgba::new(0.95, 0.2, 0.25, 1.0), font_name: "AvenirNext-Heavy".into() }
    }
    /// The words each template shows when none are given.
    pub fn defaults(template: GraphicTemplate) -> TemplateOptions {
        match template {
            GraphicTemplate::LowerThird => Self::new("Your Name", "What you do"),
            GraphicTemplate::SubscribeButton => Self::new("SUBSCRIBE", ""),
            GraphicTemplate::ProgressBar | GraphicTemplate::Countdown => Self::new("", ""),
            GraphicTemplate::KillFeed => TemplateOptions { accent: Rgba::new(1.0, 0.8, 0.1, 1.0), ..Self::new("Player1", "Player2") },
            GraphicTemplate::FacecamFrame => Self::new("LIVE", ""),
        }
    }
}

/// One clip of a template, lowest first.
#[derive(Clone, Debug, PartialEq)]
pub struct TemplatePart {
    pub name: String,
    /// The words and their look (as the iPad writes a title).
    pub title: Value,
    /// None: a plain title.
    pub graphic: Option<GraphicContent>,
    pub transform: ClipTransform,
}

/// A shape with the numbers the templates set: only those not at their defaults are kept, as the iPad keeps them.
#[allow(clippy::too_many_arguments)]
fn shape(kind: ShapeKind, values: &[(GraphicParameter, f64)], fill: Option<Rgba>, stroke: Option<Rgba>, shadow: Option<GraphicShadow>,
         arrow_head: f64, reveal_follows_clip: bool) -> GraphicShape {
    let mut parameters = BTreeMap::new();
    for &(p, v) in values {
        if v != p.default_value() { parameters.insert(p.key().to_string(), ShapeValue::new(p.clamp(v))); }
    }
    GraphicShape { id: Id::new(), kind, parameters, sides: 5, inner_ratio: 0.45, fill, gradient: None, stroke, shadow, arrow_head,
                   reveal_follows_clip }
}

/// A reveal from nothing to all over the first moments: the bar slides open.
fn opening(s: &mut GraphicShape, seconds: f64) {
    s.parameters.insert("reveal".into(), ShapeValue { value: 1.0, keyframes: vec![
        ShapeKeyframe { time: Time::ZERO, value: 0.0, easing: Easing::EaseOut },
        ShapeKeyframe { time: Time::seconds(seconds), value: 1.0, easing: Easing::Linear },
    ] });
}

fn animation(in_style: &str, out_style: &str, in_seconds: f64, out_seconds: f64) -> Value {
    json!({"inStyle": in_style, "outStyle": out_style, "inDuration": Time::seconds(in_seconds), "outDuration": Time::seconds(out_seconds)})
}

impl GraphicTemplate {
    /// The clips of the template for a frame of this shape (width / height), lowest first.
    pub fn parts(self, options: &TemplateOptions, aspect: f64) -> Vec<TemplatePart> {
        use GraphicParameter::*;
        let aspect = if aspect.is_finite() && aspect > 0.0 { aspect } else { 16.0 / 9.0 };
        let accent = options.accent.clamped();
        let white = Rgba::WHITE;
        let dark = Rgba::new(0.06, 0.06, 0.08, 0.85);
        let shadow = GraphicShadow { color: Rgba::new(0.0, 0.0, 0.0, 0.45), radius: 0.012, offset_x: 0.0, offset_y: 0.006 };
        let text = |words: &str, size: f64, color: Rgba, anim: Option<Value>| -> Value {
            let mut t = crate::title::default_title(words);
            t["fontName"] = json!(options.font_name);
            t["size"] = json!(size);
            t["color"] = json!(color);
            if let Some(a) = anim { t["animation"] = a; }
            t
        };
        let at = |x: f64, y: f64| ClipTransform { x, y, ..ClipTransform::default() };
        let id = ClipTransform::default();
        let slide_in = animation("slideUp", "fade", 0.35, 0.25);
        let pop = animation("pop", "fade", 0.3, 0.2);
        let part = |name: &str, title: Value, graphic: Option<GraphicContent>, transform: ClipTransform| TemplatePart {
            name: name.to_string(), title, graphic, transform,
        };
        let shapes = |list: Vec<GraphicShape>| Some(GraphicContent { shapes: list, counter: None });
        let keep_some = |parts: Vec<TemplatePart>| parts.into_iter()
            .filter(|p| p.graphic.is_some() || !p.title["text"].as_str().unwrap_or("").is_empty()).collect::<Vec<_>>();

        match self {
            GraphicTemplate::LowerThird => {
                let mut bar = shape(ShapeKind::Rectangle, &[(X, -0.22), (Y, 0.33), (Width, 0.4), (Height, 0.13)], Some(dark), None, Some(shadow), 0.2, false);
                opening(&mut bar, 0.4);
                let mut stripe = shape(ShapeKind::Rectangle, &[(X, -0.42 - 0.004), (Y, 0.33), (Width, 0.008), (Height, 0.13)], Some(accent), None, None, 0.2, false);
                opening(&mut stripe, 0.1);
                keep_some(vec![
                    part("Lower third", text("", 0.05, white, None), shapes(vec![bar, stripe]), id),
                    part(&options.text, text(&options.text, 0.05, white, Some(slide_in.clone())), None, at(-0.22, 0.31)),
                    part(&options.detail, text(&options.detail, 0.032, Rgba::new(0.85, 0.85, 0.9, 1.0), Some(slide_in)), None, at(-0.22, 0.36)),
                ])
            }
            GraphicTemplate::SubscribeButton => {
                let button = shape(ShapeKind::RoundedRectangle, &[(Width, 0.2), (Height, 0.1), (CornerRadius, 0.5)],
                                   Some(Rgba::new(0.85, 0.05, 0.05, 1.0)), None, Some(shadow), 0.2, false);
                vec![part("Subscribe", text(&options.text, 0.045, white, Some(pop)), shapes(vec![button]), at(0.32, 0.36))]
            }
            GraphicTemplate::ProgressBar => {
                let back = shape(ShapeKind::Rectangle, &[(Y, 0.48), (Width, 1.0), (Height, 0.012)], Some(Rgba::new(1.0, 1.0, 1.0, 0.25)), None, None, 0.2, false);
                let front = shape(ShapeKind::Rectangle, &[(Y, 0.48), (Width, 1.0), (Height, 0.012)], Some(accent), None, None, 0.2, true);
                vec![part("Progress bar", text("", 0.04, white, None), shapes(vec![back, front]), id)]
            }
            GraphicTemplate::Countdown => {
                // A circle: as many pixels high as wide.
                let w = 0.14;
                let ring = shape(ShapeKind::Ellipse, &[(Width, w), (Height, w * aspect), (StrokeWidth, 0.008)], Some(dark), Some(accent), Some(shadow), 0.2, false);
                let counter = GraphicCounter { mode: CounterMode::Countdown, format: CounterFormat::Seconds, ..Default::default() };
                vec![part("Countdown", text("", 0.09, white, None), Some(GraphicContent { shapes: vec![ring], counter: Some(counter) }), id)]
            }
            GraphicTemplate::KillFeed => {
                let mut b = shape(ShapeKind::RoundedRectangle, &[(X, 0.3), (Y, -0.4), (Width, 0.32), (Height, 0.065), (CornerRadius, 0.15)],
                                  Some(Rgba::new(0.0, 0.0, 0.0, 0.6)), None, None, 0.2, false);
                opening(&mut b, 0.15);
                let edge = shape(ShapeKind::Rectangle, &[(X, 0.3 - 0.16 + 0.003), (Y, -0.4), (Width, 0.006), (Height, 0.065)], Some(accent), None, None, 0.2, false);
                let arrow = shape(ShapeKind::Arrow, &[(X, 0.3), (Y, -0.4), (Width, 0.03), (StrokeWidth, 0.006)], None, Some(white), None, 0.4, false);
                let quick = animation("fade", "fade", 0.15, 0.3);
                keep_some(vec![
                    part("Kill feed", text("", 0.035, white, None), shapes(vec![b, edge, arrow]), id),
                    part(&options.text, text(&options.text, 0.03, accent, Some(quick.clone())), None, at(0.22, -0.4)),
                    part(&options.detail, text(&options.detail, 0.03, white, Some(quick)), None, at(0.38, -0.4)),
                ])
            }
            GraphicTemplate::FacecamFrame => {
                // A 4:3 camera picture in the lower left corner.
                let (w, h) = (0.3, 0.3 * aspect * 3.0 / 4.0);
                let glow = GraphicShadow { color: Rgba { alpha: 0.6, ..accent }, radius: 0.02, offset_x: 0.0, offset_y: 0.0 };
                let border = shape(ShapeKind::RoundedRectangle, &[(X, -0.32), (Y, 0.5 - h / 2.0 - 0.04), (Width, w), (Height, h),
                                   (CornerRadius, 0.06), (StrokeWidth, 0.008)], None, Some(accent), Some(glow), 0.2, false);
                let mut parts = vec![part("Facecam frame", text("", 0.03, white, None), shapes(vec![border]), id)];
                if !options.text.is_empty() {
                    let tag_y = 0.5 - h - 0.04;
                    // The tag is drawn in the middle of its clip's picture, and the clip moves it onto the frame's edge,
                    // so the words (always drawn in the middle) sit on it.
                    let tag = shape(ShapeKind::RoundedRectangle, &[(Width, 0.08), (Height, 0.045), (CornerRadius, 0.3)], Some(accent), None, None, 0.2, false);
                    parts.push(part(&options.text, text(&options.text, 0.026, white, None), shapes(vec![tag]), at(-0.32, tag_y)));
                }
                parts
            }
        }
    }
}

impl Project {
    /// Puts a template on the timeline at `start` (on frames), each part on a video track of its own above the lowest
    /// one, free there (new tracks are added on top where needed), linked together; with `nest`, nested into one
    /// compound clip. `duration` None: the template's own. Gives the clips placed, lowest first (the compound clip
    /// alone with `nest`).
    pub fn add_template(&mut self, template: GraphicTemplate, options: Option<&TemplateOptions>, start: Time, duration: Option<Time>,
                        nest: bool) -> EditResult<Vec<Id>> {
        let rate = self.settings.frame_rate;
        let begin = rate.snap(start).max(Time::ZERO);
        let length = duration.or(template.default_duration()).unwrap_or_else(|| Project::STILL_DURATION.max(self.duration() - begin));
        let length = rate.frame().max(rate.floor(length));
        let defaults = TemplateOptions::defaults(template);
        let parts = template.parts(options.unwrap_or(&defaults), self.settings.width as f64 / self.settings.height.max(1) as f64);
        if parts.is_empty() { return Err(EditError::OutOfRange); }
        let range = TimeRange::new(begin, length);
        self.transact(|p| {
            // Never the lowest video track: that is the main picture's.
            let mut avoid: HashSet<Id> = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).take(1).map(|t| t.id).collect();
            let mut placed = vec![];
            let link = if parts.len() > 1 { Some(Id::new()) } else { None };
            for part in &parts {
                let t = p.free_track(TrackKind::Video, &[range], &[], &avoid);
                // The next part goes higher, so it is drawn over this one.
                let videos: Vec<Id> = p.tracks.iter().filter(|x| x.kind == TrackKind::Video).map(|x| x.id).collect();
                if let Some(k) = videos.iter().position(|&x| x == p.tracks[t].id) { avoid.extend(videos[..=k].iter().copied()); }
                let text = part.title["text"].as_str().unwrap_or("");
                let words = text.lines().find(|l| !l.is_empty()).unwrap_or("");
                let name = if !part.name.is_empty() { part.name.as_str() } else if !words.is_empty() { words } else { template.title() };
                let item = MediaItem::new(name, MediaKind::Title, "", Time::ZERO);
                let media_id = item.id;
                p.media.push(item);
                let mut clip = Clip::new(media_id, begin, length);
                clip.transform = part.transform;
                clip.title = Some(part.title.clone());
                clip.link_id = link;
                clip.graphic = part.graphic.as_ref().map(|g| g.clamped());
                placed.push(clip.id);
                p.tracks[t].clips.push(clip);
                p.tracks[t].clips.sort_by_key(|c| c.start);
            }
            if nest && !placed.is_empty() { return Ok(vec![p.nest(&placed, Some(template.title()))?]); }
            Ok(placed)
        })
    }
}
