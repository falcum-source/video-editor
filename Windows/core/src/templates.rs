//! Ready-made graphics built from shapes and titles, as in Core/Sources/EditorCore/GraphicTemplates.swift,
//! GraphicTemplateLayout.swift and GraphicTemplateLibrary.swift: lower thirds, subscribe reminders, kill feeds,
//! scoreboards, timers, badges, title cards, camera frames, callouts. A template is only a few ordinary clips: each
//! part on a video track of its own above the lowest one, all at the same place and length and linked; with `nest`,
//! one compound clip. Each is laid out in "short sides" (units of the frame's shorter side, from its centre) inside
//! the part of the frame apps don't cover, for 16:9, 9:16 and 1:1, and its moves stretch with its length.
//!
//! Every number is worked out in the same order as in Swift, so the shapes come out the same to the last bit.

use crate::easing::Easing;
use crate::edits::{EditError, EditResult};
use crate::graphics::*;
use crate::keyframes::{Animatable, Keyframe};
use crate::model::*;
use crate::time::{Time, TimeRange};
use crate::title::{TextAnimationStyle as In, TextOutStyle as Out, TitleAnimation, TitleContent};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeMap, HashSet};

macro_rules! templates {
    ($($v:ident = $raw:literal, $title:literal;)*) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
        pub enum GraphicTemplate { $(#[serde(rename = $raw)] $v),* }
        impl GraphicTemplate {
            pub const ALL: &'static [GraphicTemplate] = &[$(GraphicTemplate::$v),*];
            pub fn raw(self) -> &'static str { match self { $(GraphicTemplate::$v => $raw),* } }
            pub fn title(self) -> &'static str { match self { $(GraphicTemplate::$v => $title),* } }
        }
    };
}

templates! {
    LowerThird = "lowerThird", "Lower third"; LowerThirdNeon = "lowerThirdNeon", "Neon lower third";
    LowerThirdSplit = "lowerThirdSplit", "Split lower third"; LowerThirdMinimal = "lowerThirdMinimal", "Minimal lower third";
    LowerThirdBadge = "lowerThirdBadge", "Badge lower third";
    SubscribeButton = "subscribeButton", "Subscribe button"; FollowReminder = "followReminder", "Follow reminder";
    LikeSubscribeBar = "likeSubscribeBar", "Like and subscribe bar"; SocialHandle = "socialHandle", "Social handle";
    KillFeed = "killFeed", "Kill feed"; KillFeedStack = "killFeedStack", "Multi-kill feed"; Scoreboard = "scoreboard", "Scoreboard";
    RoundBanner = "roundBanner", "Round banner"; PunchTitle = "punchTitle", "Punch title"; VictoryBanner = "victoryBanner", "Victory banner";
    ClipOfTheWeek = "clipOfTheWeek", "Clip of the week"; HighlightTag = "highlightTag", "Highlight tag"; PlayerCard = "playerCard", "Player card";
    Countdown = "countdown", "Countdown"; Countdown321 = "countdown321", "3-2-1 countdown"; CountUpTimer = "countUpTimer", "Timer";
    ProgressBar = "progressBar", "Progress bar"; StartingSoon = "startingSoon", "Starting soon";
    LiveBadge = "liveBadge", "Live badge"; ChatBubble = "chatBubble", "Chat message"; FollowerAlert = "followerAlert", "New follower alert";
    IntroTitle = "introTitle", "Intro title"; IntroTitleBold = "introTitleBold", "Bold intro card"; ChapterHeader = "chapterHeader", "Chapter header";
    SectionDivider = "sectionDivider", "Section divider"; QuoteCard = "quoteCard", "Quote card";
    FacecamFrame = "facecamFrame", "Facecam frame"; WebcamNeon = "webcamNeon", "Neon camera frame";
    WebcamCorners = "webcamCorners", "Corner camera frame"; WebcamNamePlate = "webcamNamePlate", "Camera frame with name";
    EndScreen = "endScreen", "End screen";
    ArrowCallout = "arrowCallout", "Arrow callout"; CircleCallout = "circleCallout", "Circle callout"; EmojiReaction = "emojiReaction", "Emoji reaction";
}

/// What a template is for, to group them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TemplateCategory { LowerThirds, Social, Gaming, Timers, Badges, Titles, Frames, Callouts }

impl TemplateCategory {
    pub const ALL: [TemplateCategory; 8] = [TemplateCategory::LowerThirds, TemplateCategory::Social, TemplateCategory::Gaming,
        TemplateCategory::Timers, TemplateCategory::Badges, TemplateCategory::Titles, TemplateCategory::Frames, TemplateCategory::Callouts];
    pub fn title(self) -> &'static str {
        match self {
            TemplateCategory::LowerThirds => "Lower thirds", TemplateCategory::Social => "Social", TemplateCategory::Gaming => "Gaming",
            TemplateCategory::Timers => "Timers", TemplateCategory::Badges => "Badges and alerts", TemplateCategory::Titles => "Titles",
            TemplateCategory::Frames => "Frames and screens", TemplateCategory::Callouts => "Callouts",
        }
    }
}

/// The shape of frame a template is laid out for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TemplateAspect { Landscape, Portrait, Square }

impl TemplateAspect {
    /// Width / height.
    pub fn ratio(self) -> f64 { match self { TemplateAspect::Landscape => 16.0 / 9.0, TemplateAspect::Portrait => 9.0 / 16.0, TemplateAspect::Square => 1.0 } }
    pub fn title(self) -> &'static str { match self { TemplateAspect::Landscape => "16:9", TemplateAspect::Portrait => "9:16", TemplateAspect::Square => "1:1" } }
    /// The layout a frame of this width / height gets.
    pub fn of_ratio(ratio: f64) -> TemplateAspect {
        let r = if ratio.is_finite() && ratio > 0.0 { ratio } else { 16.0 / 9.0 };
        if r > 1.3 { TemplateAspect::Landscape } else if r < 0.77 { TemplateAspect::Portrait } else { TemplateAspect::Square }
    }
}

/// Words a template can be given.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TemplateField {
    /// "text", "detail", or a key of `TemplateOptions::fields`.
    pub id: &'static str,
    /// What to call it in a form.
    pub title: &'static str,
    /// What it shows when not given (empty: nothing shows).
    pub default_value: &'static str,
    /// More than a line is expected (a quote).
    pub multiline: bool,
}

const fn f(id: &'static str, title: &'static str, default_value: &'static str) -> TemplateField {
    TemplateField { id, title, default_value, multiline: false }
}

impl GraphicTemplate {
    /// How long it lasts when no length is asked for. None: to the end of the timeline (at least 5 seconds).
    pub fn default_duration(self) -> Option<Time> {
        use GraphicTemplate::*;
        let s = |x: f64| Some(Time::seconds(x));
        match self {
            ProgressBar | FacecamFrame | WebcamNeon | WebcamCorners | WebcamNamePlate | CountUpTimer => None,
            Countdown => s(10.0),
            Countdown321 | PunchTitle | RoundBanner | IntroTitleBold | EmojiReaction => s(3.0),
            SubscribeButton | KillFeed | KillFeedStack | FollowReminder | HighlightTag | ChatBubble | FollowerAlert | ArrowCallout
                | CircleCallout | SectionDivider | VictoryBanner => s(4.0),
            StartingSoon => s(60.0),
            EndScreen => s(15.0),
            Scoreboard | LiveBadge => s(8.0),
            QuoteCard => s(6.0),
            LowerThird | LowerThirdNeon | LowerThirdSplit | LowerThirdMinimal | LowerThirdBadge | LikeSubscribeBar | SocialHandle
                | ClipOfTheWeek | PlayerCard | IntroTitle | ChapterHeader => s(5.0),
        }
    }

    /// The length its moves are designed for.
    pub fn reference_duration(self) -> Time { self.default_duration().unwrap_or(Time::seconds(5.0)) }

    pub fn category(self) -> TemplateCategory {
        use GraphicTemplate::*;
        match self {
            LowerThird | LowerThirdNeon | LowerThirdSplit | LowerThirdMinimal | LowerThirdBadge => TemplateCategory::LowerThirds,
            SubscribeButton | FollowReminder | LikeSubscribeBar | SocialHandle => TemplateCategory::Social,
            KillFeed | KillFeedStack | Scoreboard | RoundBanner | PunchTitle | VictoryBanner | ClipOfTheWeek | HighlightTag | PlayerCard =>
                TemplateCategory::Gaming,
            Countdown | Countdown321 | CountUpTimer | ProgressBar | StartingSoon => TemplateCategory::Timers,
            LiveBadge | ChatBubble | FollowerAlert => TemplateCategory::Badges,
            IntroTitle | IntroTitleBold | ChapterHeader | SectionDivider | QuoteCard => TemplateCategory::Titles,
            FacecamFrame | WebcamNeon | WebcamCorners | WebcamNamePlate | EndScreen => TemplateCategory::Frames,
            ArrowCallout | CircleCallout | EmojiReaction => TemplateCategory::Callouts,
        }
    }

    /// Words to find it by, besides its title and category (lower case).
    pub fn tags(self) -> &'static [&'static str] {
        use GraphicTemplate::*;
        match self {
            LowerThird => &["name", "intro", "classic", "bar"],
            LowerThirdNeon => &["name", "glow", "neon", "outline"],
            LowerThirdSplit => &["name", "two colour", "blocks"],
            LowerThirdMinimal => &["name", "clean", "simple", "line"],
            LowerThirdBadge => &["name", "gamer", "handle", "tag", "rank"],
            SubscribeButton => &["youtube", "button", "reminder", "cta"],
            FollowReminder => &["twitch", "follow", "reminder", "cta", "star"],
            LikeSubscribeBar => &["like", "comment", "subscribe", "cta", "reminder"],
            SocialHandle => &["handle", "username", "socials", "at"],
            KillFeed => &["kill", "elimination", "fps", "feed", "frag"],
            KillFeedStack => &["kill", "multi kill", "triple", "fps", "feed", "frag"],
            Scoreboard => &["score", "round", "match", "teams", "esports", "counter"],
            RoundBanner => &["round", "match point", "overtime", "banner"],
            PunchTitle => &["gg", "ace", "clutch", "hype", "big text", "impact"],
            VictoryBanner => &["win", "victory", "gg", "result", "match"],
            ClipOfTheWeek => &["highlight", "clip", "best play", "weekly", "montage"],
            HighlightTag => &["highlight", "replay", "corner", "tag"],
            PlayerCard => &["player", "stats", "mvp", "profile", "esports"],
            Countdown => &["timer", "seconds", "ring", "clock"],
            Countdown321 => &["timer", "3 2 1", "get ready", "start"],
            CountUpTimer => &["timer", "stopwatch", "clock", "speedrun", "count up"],
            ProgressBar => &["progress", "bar", "loading", "timeline"],
            StartingSoon => &["stream", "intro", "waiting", "break", "countdown", "screen"],
            LiveBadge => &["live", "stream", "on air", "red", "badge"],
            ChatBubble => &["chat", "message", "comment", "viewer", "bubble"],
            FollowerAlert => &["alert", "follower", "notification", "stream", "new"],
            IntroTitle => &["intro", "title", "opening", "episode"],
            IntroTitleBold => &["intro", "title", "card", "bold", "opening"],
            ChapterHeader => &["chapter", "section", "part", "header"],
            SectionDivider => &["section", "divider", "part", "header", "line"],
            QuoteCard => &["quote", "text", "comment", "card"],
            FacecamFrame => &["webcam", "camera", "facecam", "border", "glow"],
            WebcamNeon => &["webcam", "camera", "facecam", "border", "neon", "glow"],
            WebcamCorners => &["webcam", "camera", "facecam", "corners", "brackets"],
            WebcamNamePlate => &["webcam", "camera", "facecam", "name", "border"],
            EndScreen => &["outro", "end card", "watch next", "videos", "subscribe"],
            ArrowCallout => &["arrow", "pointer", "look", "annotation"],
            CircleCallout => &["circle", "ring", "spot", "annotation", "highlight"],
            EmojiReaction => &["emoji", "reaction", "sticker", "fire", "funny"],
        }
    }

    /// The templates of a category, in the order to offer them.
    pub fn all_in(category: TemplateCategory) -> Vec<GraphicTemplate> {
        Self::ALL.iter().copied().filter(|t| t.category() == category).collect()
    }

    /// Templates whose title, category or tags hold every word of `query` (case and accents ignored; a word matches
    /// the start of a word there, or the middle of the title), best first. An empty query gives them all.
    pub fn search(query: &str, category: Option<TemplateCategory>) -> Vec<GraphicTemplate> {
        let pool = category.map(Self::all_in).unwrap_or_else(|| Self::ALL.to_vec());
        let words = search_words(query);
        if words.is_empty() { return pool; }
        let mut scored = vec![];
        for (i, t) in pool.into_iter().enumerate() {
            let title = crate::bins::fold_text(t.title());
            let title_words = search_words(t.title());
            let other = search_words(&std::iter::once(t.category().title()).chain(t.tags().iter().copied()).collect::<Vec<_>>().join(" "));
            let mut score = 0;
            let mut all = true;
            for w in &words {
                if title_words.iter().any(|x| x.starts_with(w.as_str())) { score += 3 }
                else if title.contains(w.as_str()) { score += 2 }
                else if other.iter().any(|x| x.starts_with(w.as_str())) { score += 1 }
                else { all = false; break }
            }
            if all { scored.push((t, score, i)); }
        }
        scored.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
        scored.into_iter().map(|s| s.0).collect()
    }

    /// The words it can be given, in the order to ask for them, with what they show when not given.
    pub fn fields(self) -> Vec<TemplateField> {
        use GraphicTemplate::*;
        match self {
            LowerThird | LowerThirdNeon | LowerThirdSplit | LowerThirdMinimal => vec![f("text", "Name", "Your Name"), f("detail", "Role", "What you do")],
            LowerThirdBadge => vec![f("text", "Name", "Your Name"), f("detail", "Handle", "@yourhandle"), f("tag", "Badge", "PRO")],
            SubscribeButton => vec![f("text", "Button", "SUBSCRIBE")],
            FollowReminder => vec![f("text", "Message", "FOLLOW FOR MORE"), f("detail", "Channel", "@yourchannel")],
            LikeSubscribeBar => vec![f("text", "First", "LIKE"), f("detail", "Second", "COMMENT"), f("third", "Third", "SUBSCRIBE")],
            SocialHandle => vec![f("text", "Handle", "@yourhandle"), f("detail", "Where", "")],
            KillFeed => vec![f("text", "Player", "Player1"), f("detail", "Opponent", "Player2")],
            KillFeedStack => vec![f("text", "Player", "Player1"), f("detail", "First opponent", "Enemy1"),
                                  f("second", "Second opponent", "Enemy2"), f("third", "Third opponent", "Enemy3")],
            Scoreboard => vec![f("text", "Left team", "ALPHA"), f("detail", "Right team", "BRAVO"), f("score1", "Left score", "3"),
                               f("score2", "Right score", "2"), f("round", "Round", "ROUND 6")],
            RoundBanner => vec![f("text", "Round", "ROUND 5"), f("detail", "Note", "MATCH POINT")],
            PunchTitle => vec![f("text", "Word", "CLUTCH!"), f("detail", "Line under", "")],
            VictoryBanner => vec![f("text", "Word", "VICTORY"), f("detail", "Score", "13 - 7")],
            ClipOfTheWeek => vec![f("text", "Banner", "CLIP OF THE WEEK"), f("detail", "By", "by Player1")],
            HighlightTag => vec![f("text", "Tag", "HIGHLIGHT")],
            PlayerCard => vec![f("text", "Name", "Player1"), f("detail", "Title", "MVP"), f("stats", "Stats", "24 / 3 / 7")],
            Countdown | ProgressBar => vec![],
            Countdown321 => vec![f("text", "Over the numbers", "GET READY")],
            CountUpTimer => vec![f("text", "Label", "TIME")],
            StartingSoon => vec![f("text", "Title", "STARTING SOON"), f("detail", "Line under", "grab a drink")],
            LiveBadge => vec![f("text", "Badge", "LIVE")],
            ChatBubble => vec![f("text", "Name", "viewer42"), f("detail", "Message", "no way that just happened")],
            FollowerAlert => vec![f("text", "Alert", "NEW FOLLOWER"), f("detail", "Name", "Username")],
            IntroTitle => vec![f("text", "Title", "YOUR TITLE"), f("detail", "Subtitle", "Episode one")],
            IntroTitleBold => vec![f("text", "Title", "LET'S GO"), f("detail", "Subtitle", "")],
            ChapterHeader => vec![f("text", "Title", "The comeback"), f("detail", "Chapter", "CHAPTER 1")],
            SectionDivider => vec![f("text", "Title", "PART TWO")],
            QuoteCard => vec![TemplateField { multiline: true, ..f("text", "Quote", "Every round is a new chance.") }, f("detail", "Who", "Coach")],
            FacecamFrame => vec![f("text", "Label", "LIVE")],
            WebcamNeon => vec![f("text", "Label", "")],
            WebcamCorners => vec![f("text", "Label", "CAM")],
            WebcamNamePlate => vec![f("text", "Name", "Your Name")],
            EndScreen => vec![f("text", "Title", "THANKS FOR WATCHING"), f("detail", "Button", "SUBSCRIBE"),
                              f("video1", "First video label", "Watch next"), f("video2", "Second video label", "Best clip")],
            ArrowCallout => vec![f("text", "Label", "LOOK!")],
            CircleCallout => vec![f("text", "Label", "HERE")],
            EmojiReaction => vec![f("text", "Emoji", "🔥"), f("detail", "Caption", "")],
        }
    }

    /// The accent colour it has unless given one.
    pub fn default_accent(self) -> Rgba {
        use GraphicTemplate::*;
        match self {
            KillFeed | KillFeedStack | ClipOfTheWeek | VictoryBanner | PunchTitle => rgb(1.0, 0.8, 0.1),
            LowerThirdNeon | WebcamNeon | FollowReminder | CountUpTimer => rgb(0.2, 0.9, 1.0),
            FollowerAlert | SocialHandle | ChatBubble => rgb(0.6, 0.35, 1.0),
            PlayerCard | Scoreboard => rgb(0.25, 0.6, 1.0),
            _ => rgb(0.95, 0.2, 0.25),
        }
    }

    /// The second colour it has unless given one.
    pub fn default_secondary(self) -> Rgba {
        use GraphicTemplate::*;
        match self {
            SubscribeButton | LiveBadge => rgb(0.85, 0.05, 0.05),
            Scoreboard => rgb(0.95, 0.25, 0.25),
            LowerThirdNeon | WebcamNeon => rgb(1.0, 0.2, 0.8),
            VictoryBanner | PunchTitle => rgb(0.95, 0.2, 0.25),
            _ => Rgba::new(0.06, 0.06, 0.08, 0.85),
        }
    }
}

fn rgb(r: f64, g: f64, b: f64) -> Rgba { Rgba::new(r, g, b, 1.0) }
fn with_alpha(c: Rgba, a: f64) -> Rgba { Rgba::new(c.red, c.green, c.blue, a) }
/// Blended `amount` (0…1) of the way towards `other` (RGBA.mixed in Looks.swift).
fn mixed(a: Rgba, b: Rgba, amount: f64) -> Rgba {
    let t = if amount.is_finite() { amount.clamp(0.0, 1.0) } else { 0.0 };
    if t == 0.0 { return a; }
    if t == 1.0 { return b; }
    let m = |x: f64, y: f64| x + (y - x) * t;
    Rgba::new(m(a.red, b.red), m(a.green, b.green), m(a.blue, b.blue), m(a.alpha, b.alpha))
}

/// Lower case, accents off, split at anything that isn't a letter or a number.
fn search_words(s: &str) -> Vec<String> {
    crate::bins::fold_text(s).split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(String::from).collect()
}

/// The words and colours a template is made with.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TemplateOptions {
    /// The main words (a name; the killer's name in a kill feed; the facecam's label).
    pub text: String,
    /// The second line (a role; the other player in a kill feed).
    pub detail: String,
    pub accent: Rgba,
    pub font_name: String,
    /// The template's second colour (`default_secondary` when None).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secondary: Option<Rgba>,
    /// Words for the template's other fields, by id.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub fields: BTreeMap<String, String>,
}

impl Default for TemplateOptions {
    fn default() -> Self {
        TemplateOptions { text: String::new(), detail: String::new(), accent: rgb(0.95, 0.2, 0.25), font_name: "AvenirNext-Heavy".into(),
                          secondary: None, fields: BTreeMap::new() }
    }
}

impl<'de> Deserialize<'de> for TemplateOptions {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw { text: Option<String>, detail: Option<String>, accent: Option<Rgba>, font_name: Option<String>,
                     secondary: Option<Rgba>, fields: Option<BTreeMap<String, String>> }
        let r = Raw::deserialize(d)?;
        let o = TemplateOptions::default();
        Ok(TemplateOptions { text: r.text.unwrap_or_default(), detail: r.detail.unwrap_or_default(), accent: r.accent.unwrap_or(o.accent),
                             font_name: r.font_name.unwrap_or(o.font_name), secondary: r.secondary, fields: r.fields.unwrap_or_default() })
    }
}

impl TemplateOptions {
    /// The words of a field: "text" and "detail" as set, any other from `fields`.
    pub fn field(&self, id: &str) -> Option<&str> {
        match id { "text" => Some(&self.text), "detail" => Some(&self.detail), _ => self.fields.get(id).map(|s| s.as_str()) }
    }
    pub fn set_field(&mut self, id: &str, value: &str) {
        match id { "text" => self.text = value.into(), "detail" => self.detail = value.into(), _ => { self.fields.insert(id.into(), value.into()); } }
    }
    /// The words and colours each template shows when none are given.
    pub fn defaults(template: GraphicTemplate) -> TemplateOptions {
        let mut o = TemplateOptions { accent: template.default_accent(), ..Default::default() };
        for field in template.fields() { o.set_field(field.id, field.default_value); }
        o
    }
}

/// One clip of a template, lowest first.
#[derive(Clone, Debug, PartialEq)]
pub struct TemplatePart {
    pub name: String,
    /// The words (empty text for shapes alone).
    pub title: TitleContent,
    /// None: a plain title.
    pub graphic: Option<GraphicContent>,
    pub transform: ClipTransform,
    /// The template field its words come from; None for words of the design's own.
    pub field: Option<String>,
}

// MARK: Layout (GraphicTemplateLayout.swift)

#[derive(Clone, Copy)]
struct Canvas { aspect: f64, format: TemplateAspect }

impl Canvas {
    fn new(aspect: f64) -> Canvas {
        let aspect = if aspect.is_finite() && aspect > 0.0 { aspect } else { 16.0 / 9.0 };
        Canvas { aspect, format: TemplateAspect::of_ratio(aspect) }
    }
    fn sw(&self) -> f64 { if self.aspect >= 1.0 { 1.0 / self.aspect } else { 1.0 } }
    fn sh(&self) -> f64 { if self.aspect >= 1.0 { 1.0 } else { self.aspect } }
    fn half_w(&self) -> f64 { if self.aspect >= 1.0 { self.aspect / 2.0 } else { 0.5 } }
    fn half_h(&self) -> f64 { if self.aspect >= 1.0 { 0.5 } else { 0.5 / self.aspect } }
    fn safe_left(&self) -> f64 { -self.half_w() + 0.07 }
    fn safe_right(&self) -> f64 { self.half_w() - 0.07 }
    fn safe_top(&self) -> f64 { -self.half_h() + if self.format == TemplateAspect::Portrait { 0.2 } else { 0.07 } }
    fn safe_bottom(&self) -> f64 { self.half_h() - if self.format == TemplateAspect::Portrait { 0.42 } else { 0.08 } }
    fn safe_width(&self) -> f64 { self.safe_right() - self.safe_left() }
    fn fx(&self, u: f64) -> f64 { u * self.sw() }
    fn fy(&self, u: f64) -> f64 { u * self.sh() }
    fn at(&self, cx: f64, cy: f64) -> ClipTransform { ClipTransform { x: self.fx(cx), y: self.fy(cy), ..ClipTransform::default() } }
    fn shadow(&self) -> GraphicShadow { self.shadow_of(Rgba::new(0.0, 0.0, 0.0, 0.45), 0.012, 0.006) }
    fn shadow_of(&self, color: Rgba, radius: f64, dy: f64) -> GraphicShadow {
        GraphicShadow { color, radius: self.fy(radius), offset_x: 0.0, offset_y: self.fy(dy) }
    }
    fn glow(&self, color: Rgba) -> GraphicShadow { self.glow_r(color, 0.02) }
    fn glow_r(&self, color: Rgba, radius: f64) -> GraphicShadow { GraphicShadow { color, radius: self.fy(radius), offset_x: 0.0, offset_y: 0.0 } }

    fn shape(&self, kind: ShapeKind, cx: f64, cy: f64, w: f64, h: f64, s: &Look) -> GraphicShape {
        new_shape(kind, &ShapeNumbers {
            x: self.fx(cx), y: self.fy(cy), width: self.fx(w), height: if kind.is_open() { 0.0 } else { self.fy(h) },
            rotation: s.rotation, corner: s.corner, stroke_width: self.fy(s.stroke_width), opacity: s.opacity,
        }, if kind.is_open() { None } else { s.fill }, s.gradient.clone(), s.stroke, s.shadow, s.sides, s.inner, s.arrow_head)
    }

    /// A line from `a` to `b`: a box as long as the line, turned for upright ones.
    fn line(&self, a: (f64, f64), b: (f64, f64), color: Rgba, width: f64) -> GraphicShape {
        let (dx, dy) = (b.0 - a.0, b.1 - a.1);
        let length = (dx * dx + dy * dy).sqrt();
        let angle = dy.atan2(dx) * 180.0 / std::f64::consts::PI;
        new_shape(ShapeKind::Line, &ShapeNumbers {
            x: self.fx((a.0 + b.0) / 2.0), y: self.fy((a.1 + b.1) / 2.0), width: self.fx(length), height: 0.0, rotation: angle,
            corner: 0.0, stroke_width: self.fy(width), opacity: 1.0,
        }, None, None, Some(color), None, 5, 0.45, 0.2)
    }
}

/// About how wide a line of words is at a letter size (short sides).
fn text_width(words: &str, size: f64) -> f64 {
    let widest = words.split('\n').map(|line| line.chars().fold(0.0, |sum, ch| {
        let wide = ch.is_uppercase() || ch.is_numeric() || is_emoji(ch);
        sum + if ch == ' ' { 0.3 } else if wide { 0.72 } else { 0.6 }
    })).fold(None, |m: Option<f64>, x| Some(m.map_or(x, |m| m.max(x)))).unwrap_or(0.0);
    widest * size
}

/// Signs drawn as pictures by default (most emoji).
fn is_emoji(c: char) -> bool {
    matches!(c as u32, 0x231A..=0x231B | 0x23E9..=0x23EC | 0x23F0 | 0x23F3 | 0x25FD..=0x25FE | 0x2614..=0x2615 | 0x2648..=0x2653
        | 0x267F | 0x2693 | 0x26A1 | 0x26AA..=0x26AB | 0x26BD..=0x26BE | 0x26C4..=0x26C5 | 0x26CE | 0x26D4 | 0x26EA | 0x26F2..=0x26F3
        | 0x26F5 | 0x26FA | 0x26FD | 0x2705 | 0x270A..=0x270B | 0x2728 | 0x274C | 0x274E | 0x2753..=0x2755 | 0x2757 | 0x2795..=0x2797
        | 0x27B0 | 0x27BF | 0x2B1B..=0x2B1C | 0x2B50 | 0x2B55 | 0x1F004 | 0x1F0CF | 0x1F18E | 0x1F191..=0x1F19A | 0x1F1E6..=0x1F1FF
        | 0x1F201 | 0x1F21A | 0x1F22F | 0x1F232..=0x1F236 | 0x1F238..=0x1F23A | 0x1F250..=0x1F251 | 0x1F300..=0x1F320
        | 0x1F32D..=0x1F335 | 0x1F337..=0x1F37C | 0x1F37E..=0x1F393 | 0x1F3A0..=0x1F3CA | 0x1F3CF..=0x1F3D3 | 0x1F3E0..=0x1F3F0
        | 0x1F3F4 | 0x1F3F8..=0x1F43E | 0x1F440 | 0x1F442..=0x1F4FC | 0x1F4FF..=0x1F53D | 0x1F54B..=0x1F54E | 0x1F550..=0x1F567
        | 0x1F57A | 0x1F595..=0x1F596 | 0x1F5A4 | 0x1F5FB..=0x1F64F | 0x1F680..=0x1F6C5 | 0x1F6CC | 0x1F6D0..=0x1F6D2
        | 0x1F6D5..=0x1F6D7 | 0x1F6DC..=0x1F6DF | 0x1F6EB..=0x1F6EC | 0x1F6F4..=0x1F6FC | 0x1F7E0..=0x1F7EB | 0x1F7F0
        | 0x1F90C..=0x1F93A | 0x1F93C..=0x1F945 | 0x1F947..=0x1F9FF | 0x1FA70..=0x1FAFF)
}

fn line_count(words: &str) -> usize { words.split('\n').count().max(1) }

/// The letter size, at most `size`, at which the words fit `max_width` (but not below a quarter of `size`).
fn fit_size(words: &str, size: f64, max_width: f64) -> f64 {
    let w = text_width(words, size);
    if !(w > max_width && w > 0.0) { return size; }
    (size * 0.25).max(size * max_width / w)
}

/// The words broken into lines no wider than `max_width` at `size` (lines typed by hand kept).
fn wrap(words: &str, size: f64, max_width: f64) -> String {
    let mut out: Vec<String> = vec![];
    for typed in words.split('\n') {
        let mut line = String::new();
        for word in typed.split(' ').filter(|w| !w.is_empty()) {
            let candidate = if line.is_empty() { word.to_string() } else { format!("{line} {word}") };
            if !line.is_empty() && text_width(&candidate, size) > max_width {
                out.push(std::mem::replace(&mut line, word.to_string()));
            } else {
                line = candidate;
            }
        }
        out.push(line);
    }
    out.join("\n")
}

/// How long a template's moves take, for its length.
#[derive(Clone, Copy)]
struct Timing { duration: f64, scale: f64 }

impl Timing {
    fn new(duration: Time, reference: Time) -> Timing {
        let d = duration.as_seconds().max(0.001);
        let r = reference.as_seconds().max(0.001);
        Timing { duration: d, scale: (d / r).max(0.5).min(2.0) }
    }
    /// A move's length: its own stretched, at most a third of the template's length.
    fn len(&self, seconds: f64) -> f64 { (seconds * self.scale).min(self.duration / 3.0) }
    fn delay(&self, seconds: f64) -> f64 { (seconds * self.scale).min(self.duration / 3.0) }
    fn title(&self, in_style: In, out_style: Out, a: f64, b: f64) -> TitleAnimation {
        TitleAnimation {
            in_style, out_style,
            in_duration: Time::seconds(if in_style == In::None { 0.3 } else { self.len(a) }),
            out_duration: Time::seconds(if out_style == Out::None { 0.2 } else { self.len(b) }),
            extra: Default::default(),
        }
    }
}

/// How a template's shape comes in or goes out.
#[derive(Clone, Copy, PartialEq)]
enum Motion { Still, Fade, Reveal, Grow, Stretch, Open, Slide(f64, f64), Spin }

/// Ends past its target, then settles.
const OVERSHOOT: Easing = Easing::CubicBezier { x1: 0.34, y1: 1.56, x2: 0.64, y2: 1.0 };

struct ShapeNumbers { x: f64, y: f64, width: f64, height: f64, rotation: f64, corner: f64, stroke_width: f64, opacity: f64 }

/// A shape as Swift's `GraphicShape(kind:…)` makes it: only numbers not at their defaults are kept, in range.
#[allow(clippy::too_many_arguments)]
fn new_shape(kind: ShapeKind, n: &ShapeNumbers, fill: Option<Rgba>, gradient: Option<GraphicGradient>, stroke: Option<Rgba>,
             shadow: Option<GraphicShadow>, sides: i64, inner: f64, arrow_head: f64) -> GraphicShape {
    use GraphicParameter as P;
    let mut parameters = BTreeMap::new();
    for (p, v) in [(P::X, n.x), (P::Y, n.y), (P::Width, n.width), (P::Height, n.height), (P::Rotation, n.rotation),
                   (P::CornerRadius, n.corner), (P::StrokeWidth, n.stroke_width), (P::Reveal, 1.0), (P::Opacity, n.opacity)] {
        if v != p.default_value() { parameters.insert(p.key().to_string(), Animatable::constant(p.clamp(v))); }
    }
    GraphicShape { id: Id::new(), kind, parameters, sides, inner_ratio: inner, fill, gradient, stroke, shadow, arrow_head,
                   reveal_follows_clip: false }
}

fn value_of(s: &GraphicShape, p: GraphicParameter) -> f64 { s.value(p, Time::ZERO) }

/// Gives a shape keyframes for coming in after `delay` and going out at the end of the template.
#[allow(clippy::too_many_arguments)]
fn animate(s: &mut GraphicShape, a: Motion, b: Motion, delay: f64, in_length: f64, out_length: f64, timing: &Timing, c: &Canvas) {
    use GraphicParameter as P;
    let d = timing.duration;
    let out_len = timing.len(out_length);
    let out_start = d - out_len;
    let start = timing.delay(delay).min(out_start);
    let in_end = (start + timing.len(in_length)).min(out_start);
    let mut keys: Vec<(P, Vec<Keyframe>)> = vec![];
    let t = |x: f64| Time::seconds(x.min(d).max(0.0));
    let mut add = |p: P, list: [(f64, f64, Easing); 2]| {
        let entry = match keys.iter().position(|k| k.0 == p) { Some(i) => i, None => { keys.push((p, vec![])); keys.len() - 1 } };
        for (x, v, e) in list { keys[entry].1.push(Keyframe::new(t(x), v, e)); }
    };
    let shape = s.clone();
    let motion = |m: Motion, coming: bool, add: &mut dyn FnMut(P, [(f64, f64, Easing); 2])| {
        let (from, to) = if coming { (start, in_end) } else { (out_start, d) };
        let mut mv = |p: P, away: f64, ease: Easing| {
            let v = value_of(&shape, p);
            add(p, if coming { [(from, away, ease), (to, v, Easing::Linear)] } else { [(from, v, ease), (to, away, Easing::Linear)] });
        };
        let (ein, eout) = (Easing::EaseOut, Easing::EaseIn);
        let ease = if coming { ein } else { eout };
        let grow = if coming { OVERSHOOT } else { eout };
        match m {
            Motion::Still => {}
            Motion::Fade => mv(P::Opacity, 0.0, ease),
            Motion::Reveal => mv(P::Reveal, 0.0, ease),
            Motion::Grow => {
                mv(P::Width, 0.0, grow);
                if !shape.kind.is_open() { mv(P::Height, 0.0, grow); }
                mv(P::Opacity, 0.0, ease);
            }
            Motion::Stretch => mv(P::Width, 0.0, ease),
            Motion::Open => mv(P::Height, 0.0, ease),
            Motion::Slide(dx, dy) => {
                if dx != 0.0 { mv(P::X, value_of(&shape, P::X) + c.fx(dx), ease); }
                if dy != 0.0 { mv(P::Y, value_of(&shape, P::Y) + c.fy(dy), ease); }
                mv(P::Opacity, 0.0, ease);
            }
            Motion::Spin => {
                mv(P::Rotation, value_of(&shape, P::Rotation) + if coming { -120.0 } else { 90.0 }, ease);
                mv(P::Width, 0.0, grow);
                if !shape.kind.is_open() { mv(P::Height, 0.0, grow); }
            }
        }
    };
    motion(a, true, &mut add);
    motion(b, false, &mut add);
    for (p, mut list) in keys {
        list.sort_by_key(|k| k.time);
        let mut unique: Vec<Keyframe> = vec![];
        for k in list {
            // Two moves meeting at one time (a very short template): the later move's start wins.
            match unique.last_mut() { Some(last) if last.time == k.time => *last = k, _ => unique.push(k) }
        }
        let v = value_of(s, p);
        s.parameters.insert(p.key().to_string(), Animatable { value: v, keyframes: unique });
    }
}

/// Keyframes repeating `pattern` every `period` seconds from `start` to the end (at most 240 beats): a pulse.
fn pulse(s: &mut GraphicShape, p: GraphicParameter, period: f64, start: f64, pattern: &[(f64, f64, Easing)], timing: &Timing) {
    if period <= 0.0 { return; }
    let mut list: Vec<Keyframe> = vec![];
    let (mut beat, mut count) = (start, 0);
    while beat < timing.duration && count < 240 {
        for &(x, v, e) in pattern {
            if beat + x > timing.duration { continue; }
            let time = Time::seconds(beat + x);
            if list.last().is_none_or(|l| l.time < time) { list.push(Keyframe::new(time, v, e)); }
        }
        beat += period;
        count += 1;
    }
    if list.is_empty() { return; }
    let v = value_of(s, p);
    s.parameters.insert(p.key().to_string(), Animatable { value: v, keyframes: list });
}

/// How a shape looks and moves, with Swift's defaults.
#[derive(Clone)]
struct Look {
    corner: f64, fill: Option<Rgba>, gradient: Option<GraphicGradient>, stroke: Option<Rgba>, stroke_width: f64,
    shadow: Option<GraphicShadow>, rotation: f64, sides: i64, inner: f64, arrow_head: f64, opacity: f64,
    a: Motion, b: Motion, delay: f64, in_length: f64, out_length: f64,
}

impl Default for Look {
    fn default() -> Self {
        Look { corner: 0.0, fill: None, gradient: None, stroke: None, stroke_width: 0.0, shadow: None, rotation: 0.0, sides: 5,
               inner: 0.45, arrow_head: 0.2, opacity: 1.0, a: Motion::Fade, b: Motion::Fade, delay: 0.0, in_length: 0.35, out_length: 0.25 }
    }
}

// Short ways to write a look: `fill(x).shadow(y).moves(Grow, Grow)`.
impl Look {
    fn fill(c: Rgba) -> Look { Look { fill: Some(c), ..Default::default() } }
    fn stroke(c: Rgba, w: f64) -> Look { Look { stroke: Some(c), stroke_width: w, ..Default::default() } }
    fn corner(mut self, v: f64) -> Look { self.corner = v; self }
    fn with_stroke(mut self, c: Rgba, w: f64) -> Look { self.stroke = Some(c); self.stroke_width = w; self }
    fn shadow(mut self, s: GraphicShadow) -> Look { self.shadow = Some(s); self }
    fn rotation(mut self, r: f64) -> Look { self.rotation = r; self }
    fn sides(mut self, n: i64) -> Look { self.sides = n; self }
    fn inner(mut self, v: f64) -> Look { self.inner = v; self }
    fn moves(mut self, a: Motion, b: Motion) -> Look { self.a = a; self.b = b; self }
    fn delay(mut self, d: f64) -> Look { self.delay = d; self }
    fn in_len(mut self, v: f64) -> Look { self.in_length = v; self }
    fn out_len(mut self, v: f64) -> Look { self.out_length = v; self }
}

// MARK: The designs (GraphicTemplateLibrary.swift)

struct Builder<'a> {
    template: GraphicTemplate,
    options: &'a TemplateOptions,
    c: Canvas,
    timing: Timing,
    accent: Rgba,
    second: Rgba,
    parts: Vec<TemplatePart>,
}

const DARK: Rgba = Rgba { red: 0.06, green: 0.06, blue: 0.08, alpha: 0.85 };
const SOFT: Rgba = Rgba { red: 0.85, green: 0.85, blue: 0.9, alpha: 1.0 };
const WHITE: Rgba = Rgba::WHITE;
const BLACK: Rgba = Rgba::BLACK;
const INK: Rgba = Rgba { red: 0.05, green: 0.05, blue: 0.07, alpha: 1.0 };

impl GraphicTemplate {
    /// The clips of the template for a frame of this shape (width / height) and length, lowest first; its moves are
    /// stretched with `duration` (None: its own length).
    pub fn parts(self, options: &TemplateOptions, aspect: f64, duration: Option<Time>) -> Vec<TemplatePart> {
        let length = duration.map(|d| d.max(Time::seconds(0.04))).unwrap_or(self.reference_duration());
        let mut b = Builder {
            template: self, options, c: Canvas::new(aspect), timing: Timing::new(length, self.reference_duration()),
            accent: options.accent.clamped(), second: options.secondary.unwrap_or(self.default_secondary()).clamped(), parts: vec![],
        };
        b.build();
        b.parts
    }
}

impl Builder<'_> {
    fn value(&self, id: &str) -> String {
        match id {
            "text" => self.options.text.clone(),
            "detail" => self.options.detail.clone(),
            _ => self.options.fields.get(id).cloned()
                .or_else(|| self.template.fields().iter().find(|f| f.id == id).map(|f| f.default_value.to_string())).unwrap_or_default(),
        }
    }

    fn words(&self, text: &str, size: f64, color: Rgba, animation: TitleAnimation, outline: Option<Rgba>, glow: Option<Rgba>) -> TitleContent {
        let mut t = TitleContent::new(text);
        t.font_name = self.options.font_name.clone();
        t.size = self.c.fy(size).max(0.012);
        t.color = color;
        t.animation = animation;
        if let Some(o) = outline { t.outline = Some(o); t.outline_width = 0.1; }
        if let Some(g) = glow {
            t.shadow = Some(g); t.shadow_radius = 0.35; t.shadow_offset_x = 0.0; t.shadow_offset_y = 0.0;
        } else {
            t.shadow = Some(Rgba::new(0.0, 0.0, 0.0, 0.45)); t.shadow_radius = 0.12; t.shadow_offset_y = 0.04;
        }
        t
    }

    /// Shapes alone, laid out on the whole frame.
    fn shapes(&mut self, name: &str, list: Vec<GraphicShape>) {
        if list.is_empty() { return; }
        let title = self.words("", 0.05, WHITE, TitleAnimation::default(), None, None);
        self.parts.push(TemplatePart { name: name.into(), title, graphic: Some(GraphicContent { shapes: list, counter: None }),
                                       transform: ClipTransform::default(), field: None });
    }

    /// Words at (`cx`, `cy`); nothing when empty.
    #[allow(clippy::too_many_arguments)]
    fn text(&mut self, field: Option<&str>, text: &str, cx: f64, cy: f64, size: f64, color: Rgba, animation: TitleAnimation,
            outline: Option<Rgba>, glow: Option<Rgba>) {
        if text.trim().is_empty() { return; }
        let name = text.split(['\n', '\r']).find(|l| !l.is_empty()).unwrap_or(text).to_string();
        let title = self.words(text, size, color, animation, outline, glow);
        self.parts.push(TemplatePart { name, title, graphic: None, transform: self.c.at(cx, cy), field: field.map(String::from) });
    }

    /// Shapes drawn around (`cx`, `cy`) with words or a clock over them: a button and its label.
    #[allow(clippy::too_many_arguments)]
    fn group(&mut self, name: &str, field: Option<&str>, text: &str, cx: f64, cy: f64, size: f64, color: Rgba, animation: TitleAnimation,
             list: Vec<GraphicShape>, counter: Option<GraphicCounter>, outline: Option<Rgba>) {
        let title = self.words(text, size, color, animation, outline, None);
        self.parts.push(TemplatePart { name: name.into(), title, graphic: Some(GraphicContent { shapes: list, counter }),
                                       transform: self.c.at(cx, cy), field: field.map(String::from) });
    }

    fn w(&self, text: &str, size: f64) -> f64 { text_width(text, size) }
    fn fit(&self, text: &str, size: f64, max_width: f64) -> f64 { fit_size(text, size, max_width) }
    /// A centre for something `width` wide near `x`, moved in so it stays inside the safe area.
    fn inside(&self, x: f64, width: f64) -> f64 {
        let c = &self.c;
        if width >= c.safe_width() { (c.safe_left() + c.safe_right()) / 2.0 }
        else { x.max(c.safe_left() + width / 2.0).min(c.safe_right() - width / 2.0) }
    }

    fn shape(&self, kind: ShapeKind, cx: f64, cy: f64, width: f64, height: f64, look: Look) -> GraphicShape {
        let mut s = self.c.shape(kind, cx, cy, width, height, &look);
        animate(&mut s, look.a, look.b, look.delay, look.in_length, look.out_length, &self.timing, &self.c);
        s
    }

    fn slide_in(&self) -> TitleAnimation { self.timing.title(In::SlideUp, Out::Fade, 0.35, 0.25) }
    fn fade_in(&self) -> TitleAnimation { self.timing.title(In::Fade, Out::Fade, 0.25, 0.25) }
    fn pop_in(&self) -> TitleAnimation { self.timing.title(In::Pop, Out::Fade, 0.3, 0.2) }
    fn bounce_in(&self) -> TitleAnimation { self.timing.title(In::Bounce, Out::Pop, 0.5, 0.25) }

    fn build(&mut self) {
        use GraphicTemplate as G;
        use Motion::*;
        use ShapeKind::*;
        let c = self.c;
        let (l, r, t, b) = (c.safe_left(), c.safe_right(), c.safe_top(), c.safe_bottom());
        let (accent, second) = (self.accent, self.second);
        match self.template {
            G::LowerThird => {
                let (name, role) = (self.value("text"), self.value("detail"));
                let max_w = c.safe_width().min(1.2);
                let (ns, rs) = (self.fit(&name, 0.055, max_w - 0.1), self.fit(&role, 0.034, max_w - 0.1));
                let bw = max_w.min(0.6f64.max(self.w(&name, ns) + 0.12).max(self.w(&role, rs) + 0.12));
                let h = 0.14;
                let (cx, cy) = (l + bw / 2.0, b - h / 2.0);
                let list = vec![
                    self.shape(Rectangle, cx, cy, bw, h, Look::fill(DARK).shadow(c.shadow()).moves(Reveal, Reveal).in_len(0.4)),
                    self.shape(Rectangle, l + 0.006, cy, 0.012, h, Look::fill(accent).moves(Open, Fade).in_len(0.15)),
                ];
                self.shapes("Lower third", list);
                let a = self.slide_in();
                self.text(Some("text"), &name, cx, if role.is_empty() { cy } else { cy - 0.025 }, ns, WHITE, a.clone(), None, None);
                self.text(Some("detail"), &role, cx, cy + 0.037, rs, SOFT, a, None, None);
            }
            G::LowerThirdNeon => {
                let (name, role) = (self.value("text"), self.value("detail"));
                let max_w = c.safe_width().min(1.2);
                let (ns, rs) = (self.fit(&name, 0.055, max_w - 0.12), self.fit(&role, 0.032, max_w - 0.12));
                let bw = max_w.min(0.56f64.max(self.w(&name, ns) + 0.14).max(self.w(&role, rs) + 0.14));
                let h = 0.16;
                let (cx, cy) = (l + bw / 2.0, b - h / 2.0);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, bw, h, Look::fill(Rgba::new(0.0, 0.0, 0.0, 0.55)).corner(0.35).with_stroke(accent, 0.006)
                        .shadow(c.glow(with_alpha(accent, 0.8))).moves(Reveal, Fade).in_len(0.45)),
                    self.shape(Rectangle, cx, cy + 0.012, bw - 0.14, 0.004, Look::fill(second).shadow(c.glow_r(second, 0.01))
                        .moves(Stretch, Stretch).delay(0.2)),
                ];
                self.shapes("Neon lower third", list);
                let a = self.fade_in();
                self.text(Some("text"), &name, cx, cy - 0.03, ns, WHITE, a.clone(), None, Some(accent));
                self.text(Some("detail"), &role, cx, cy + 0.045, rs, second, a, None, None);
            }
            G::LowerThirdSplit => {
                let (name, role) = (self.value("text"), self.value("detail"));
                let max_w = c.safe_width().min(1.2);
                let (ns, rs) = (self.fit(&name, 0.05, max_w - 0.08), self.fit(&role, 0.03, max_w - 0.11));
                let (w1, w2) = (max_w.min(self.w(&name, ns) + 0.08), (max_w - 0.03).min(self.w(&role, rs) + 0.08));
                let (h1, h2) = (0.085, 0.06);
                let y2 = b - h2 / 2.0;
                let y1 = y2 - h2 / 2.0 - h1 / 2.0 + 0.005;
                let mut list = vec![self.shape(Rectangle, l + w1 / 2.0, y1, w1, h1, Look::fill(accent).shadow(c.shadow()).moves(Slide(-0.3, 0.0), Fade))];
                if !role.is_empty() {
                    list.insert(0, self.shape(Rectangle, l + 0.03 + w2 / 2.0, y2, w2, h2, Look::fill(second).moves(Slide(-0.3, 0.0), Fade).delay(0.12)));
                }
                self.shapes("Split lower third", list);
                let a = self.fade_in();
                self.text(Some("text"), &name, l + w1 / 2.0, y1, ns, WHITE, a, None, None);
                let a = self.timing.title(In::Fade, Out::Fade, 0.4, 0.25);
                self.text(Some("detail"), &role, l + 0.03 + w2 / 2.0, y2, rs, WHITE, a, None, None);
            }
            G::LowerThirdMinimal => {
                let (name, role) = (self.value("text"), self.value("detail"));
                let (ns, rs) = (self.fit(&name, 0.06, c.safe_width()), self.fit(&role, 0.034, c.safe_width()));
                let (name_w, role_w) = (self.w(&name, ns), self.w(&role, rs));
                let list = vec![self.shape(Rectangle, l + 0.06, b - 0.135, 0.12, 0.006, Look::fill(accent).moves(Reveal, Reveal))];
                self.shapes("Minimal lower third", list);
                let a = self.slide_in();
                self.text(Some("text"), &name, l + name_w / 2.0, b - 0.08, ns, WHITE, a.clone(), None, None);
                self.text(Some("detail"), &role, l + role_w / 2.0, b - 0.025, rs, SOFT, a, None, None);
            }
            G::LowerThirdBadge => {
                let (name, handle, tag) = (self.value("text"), self.value("detail"), self.value("tag"));
                let ts = self.fit(&tag, 0.032, 0.34);
                let d = 0.14f64.max(self.w(&tag, ts) + 0.06);
                let max_w = (c.safe_width() - d * 0.8).min(1.1);
                let (ns, hs) = (self.fit(&name, 0.05, max_w - 0.1), self.fit(&handle, 0.03, max_w - 0.1));
                let bw = max_w.min(0.45f64.max(self.w(&name, ns) + 0.1).max(self.w(&handle, hs) + 0.1));
                let h = 0.12;
                let (cy, bx) = (b - 0.07, l + d * 0.8 + bw / 2.0);
                let list = vec![self.shape(Rectangle, bx, cy, bw, h, Look::fill(DARK).shadow(c.shadow()).moves(Reveal, Reveal).delay(0.15).in_len(0.4))];
                self.shapes("Badge lower third", list);
                let badge = self.shape(Polygon, 0.0, 0.0, d, 0.14, Look::fill(accent).with_stroke(WHITE, 0.004).shadow(c.shadow()).sides(6).moves(Spin, Grow));
                let a = self.pop_in();
                self.group("Badge", Some("tag"), &tag, l + d / 2.0, cy, ts, WHITE, a, vec![badge], None, None);
                let a = self.slide_in();
                self.text(Some("text"), &name, bx, if handle.is_empty() { cy } else { cy - 0.022 }, ns, WHITE, a.clone(), None, None);
                self.text(Some("detail"), &handle, bx, cy + 0.034, hs, accent, a, None, None);
            }
            G::SubscribeButton => {
                let label = self.value("text");
                let size = self.fit(&label, 0.045, c.safe_width() - 0.1);
                let (bw, h) = (0.3f64.max(self.w(&label, size) + 0.1), 0.1);
                let button = self.shape(RoundedRectangle, 0.0, 0.0, bw, h, Look::fill(second).corner(0.5).shadow(c.shadow()).moves(Grow, Grow));
                let a = self.pop_in();
                self.group("Subscribe", Some("text"), &label, r - bw / 2.0, b - h / 2.0, size, WHITE, a, vec![button], None, None);
            }
            G::FollowReminder => {
                let (message, channel) = (self.value("text"), self.value("detail"));
                let size = self.fit(&message, 0.042, c.safe_width() - 0.16);
                let (bw, h) = (self.w(&message, size) + 0.16, 0.1);
                let cy = b - h / 2.0 - if channel.is_empty() { 0.0 } else { 0.055 };
                let list = vec![
                    self.shape(RoundedRectangle, 0.0, cy, bw, h, Look::fill(DARK).corner(0.5).with_stroke(accent, 0.004)
                        .shadow(c.glow(with_alpha(accent, 0.6))).moves(Grow, Grow)),
                    self.shape(Star, -bw / 2.0 + 0.06, cy, 0.055, 0.055, Look::fill(accent).moves(Spin, Spin).delay(0.15)),
                ];
                self.shapes("Follow reminder", list);
                let a = self.pop_in();
                self.text(Some("text"), &message, 0.03, cy, size, WHITE, a, None, None);
                let (s, a) = (self.fit(&channel, 0.032, c.safe_width()), self.slide_in());
                self.text(Some("detail"), &channel, 0.0, b - 0.02, s, accent, a, None, None);
            }
            G::LikeSubscribeBar => {
                let items: Vec<(&str, String, Rgba)> = [("text", self.value("text"), accent), ("detail", self.value("detail"), DARK),
                    ("third", self.value("third"), rgb(0.85, 0.05, 0.05))].into_iter().filter(|i| !i.1.is_empty()).collect();
                let (size, h, gap) = (0.04, 0.085, 0.04);
                let sizes: Vec<f64> = items.iter().map(|i| self.fit(&i.1, size, c.safe_width() - 0.08)).collect();
                let widths: Vec<f64> = items.iter().zip(&sizes).map(|(i, &s)| self.w(&i.1, s) + 0.08).collect();
                let row = widths.iter().fold(0.0, |a, x| a + x) + gap * (items.len().saturating_sub(1)) as f64;
                let mut x = -row / 2.0;
                for (i, item) in items.iter().enumerate() {
                    let (cx, cy);
                    if row <= c.safe_width() {
                        cx = x + widths[i] / 2.0; cy = b - h / 2.0;
                        x += widths[i] + gap;
                    } else {
                        // Too wide for a row (a tall frame): one above the other, the last lowest.
                        cx = 0.0; cy = b - h / 2.0 - (items.len() - 1 - i) as f64 * (h + 0.025);
                    }
                    let delay = 0.2 * i as f64;
                    let anim = TitleAnimation { in_style: In::Pop, out_style: Out::Fade,
                        in_duration: Time::seconds(self.timing.len(0.3) + self.timing.delay(delay)),
                        out_duration: Time::seconds(self.timing.len(0.2)), extra: Default::default() };
                    let pill = self.shape(RoundedRectangle, 0.0, 0.0, widths[i], h, Look::fill(item.2).corner(0.5)
                        .with_stroke(with_alpha(WHITE, 0.8), 0.003).shadow(c.shadow()).moves(Grow, Grow).delay(delay));
                    self.group(&item.1, Some(item.0), &item.1, cx, cy, sizes[i], WHITE, anim, vec![pill], None, None);
                }
            }
            G::SocialHandle => {
                let (handle, place) = (self.value("text"), self.value("detail"));
                let size = self.fit(&handle, 0.04, c.safe_width() - 0.12);
                let (bw, h) = (self.w(&handle, size) + 0.12, 0.08);
                let (cx, cy) = (l + bw / 2.0, b - h / 2.0);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, bw, h, Look::fill(DARK).corner(0.5).shadow(c.shadow()).moves(Reveal, Reveal)),
                    self.shape(Ellipse, l + 0.04, cy, 0.03, 0.03, Look::fill(accent).moves(Grow, Fade).delay(0.2)),
                ];
                self.shapes("Social handle", list);
                let a = self.fade_in();
                self.text(Some("text"), &handle, cx + 0.02, cy, size, WHITE, a, None, None);
                let (x, s, a) = (l + self.w(&place, 0.03) / 2.0, self.fit(&place, 0.03, c.safe_width()), self.slide_in());
                self.text(Some("detail"), &place, x, cy - h / 2.0 - 0.03, s, SOFT, a, None, None);
            }
            G::KillFeed => { let o = vec![self.value("detail")]; self.kill_rows(o); }
            G::KillFeedStack => { let o = vec![self.value("detail"), self.value("second"), self.value("third")]; self.kill_rows(o); }
            G::Scoreboard => {
                let (left, right, round) = (self.value("text"), self.value("detail"), self.value("round"));
                let (mid, h) = (0.26, 0.1);
                let cy = t + h / 2.0;
                let team_max = (c.safe_width() - mid) / 2.0;
                let (ls, rs) = (self.fit(&left, 0.038, team_max - 0.05), self.fit(&right, 0.038, team_max - 0.05));
                let tw = team_max.min(0.24f64.max(self.w(&left, ls) + 0.06).max(self.w(&right, rs) + 0.06));
                let slide = Slide(0.0, -0.12);
                let list = vec![
                    self.shape(Rectangle, -(mid + tw) / 2.0, cy, tw, h, Look::fill(accent).shadow(c.shadow()).moves(slide, slide)),
                    self.shape(Rectangle, (mid + tw) / 2.0, cy, tw, h, Look::fill(second).shadow(c.shadow()).moves(slide, slide)),
                    self.shape(Rectangle, 0.0, cy, mid, h + 0.02, Look::fill(DARK).shadow(c.shadow()).moves(slide, slide)),
                    self.shape(Rectangle, 0.0, cy, 0.025, 0.006, Look::fill(WHITE).moves(Fade, Fade).delay(0.2)),
                ];
                self.shapes("Scoreboard", list);
                let a = self.fade_in();
                self.text(Some("text"), &left, -(mid + tw) / 2.0, cy, ls, WHITE, a.clone(), None, None);
                self.text(Some("detail"), &right, (mid + tw) / 2.0, cy, rs, WHITE, a, None, None);
                let a = self.pop_in();
                let (s1, s2) = (self.value("score1"), self.value("score2"));
                self.text(Some("score1"), &s1, -0.065, cy, 0.06, WHITE, a.clone(), None, None);
                self.text(Some("score2"), &s2, 0.065, cy, 0.06, WHITE, a, None, None);
                if !round.is_empty() {
                    let size = self.fit(&round, 0.028, c.safe_width() - 0.06);
                    let rw = self.w(&round, size) + 0.06;
                    let pill = self.shape(RoundedRectangle, 0.0, 0.0, rw, 0.055, Look::fill(DARK).corner(0.5).moves(Grow, Fade).delay(0.25));
                    let a = self.fade_in();
                    self.group(&round, Some("round"), &round, 0.0, cy + h / 2.0 + 0.05, size, accent, a, vec![pill], None, None);
                }
            }
            G::RoundBanner => {
                let (title, note) = (self.value("text"), self.value("detail"));
                let h = if note.is_empty() { 0.2 } else { 0.26 };
                let full = c.half_w() * 2.0;
                let list = vec![
                    self.shape(Rectangle, 0.0, 0.0, full, h, Look::fill(DARK).moves(Open, Open)),
                    self.shape(Rectangle, 0.0, -h / 2.0, full, 0.008, Look::fill(accent).moves(Stretch, Stretch).delay(0.1)),
                    self.shape(Rectangle, 0.0, h / 2.0, full, 0.008, Look::fill(accent).moves(Stretch, Stretch).delay(0.1)),
                ];
                self.shapes("Round banner", list);
                let (s, a) = (self.fit(&title, 0.11, c.safe_width()), self.pop_in());
                self.text(Some("text"), &title, 0.0, if note.is_empty() { 0.0 } else { -0.025 }, s, WHITE, a, None, None);
                let (s, a) = (self.fit(&note, 0.04, c.safe_width()), self.fade_in());
                self.text(Some("detail"), &note, 0.0, 0.075, s, accent, a, None, None);
            }
            G::PunchTitle => {
                let (word, under) = (self.value("text"), self.value("detail"));
                let d = 0.8f64.min(c.safe_width());
                let list = vec![
                    self.shape(Star, 0.0, 0.0, d, d, Look::fill(accent).sides(12).inner(0.72).moves(Spin, Grow)),
                    self.shape(Star, 0.0, 0.0, d * 0.78, d * 0.78, Look::fill(second).rotation(15.0).sides(12).inner(0.72).moves(Spin, Grow).delay(0.06)),
                ];
                self.shapes("Burst", list);
                let (s, a) = (self.fit(&word, 0.16, c.safe_width()), self.bounce_in());
                self.text(Some("text"), &word, 0.0, 0.0, s, WHITE, a, Some(BLACK), None);
                let (s, a) = (self.fit(&under, 0.05, c.safe_width()), self.fade_in());
                self.text(Some("detail"), &under, 0.0, d / 2.0 + 0.04, s, WHITE, a, Some(BLACK), None);
            }
            G::VictoryBanner => {
                let (word, score) = (self.value("text"), self.value("detail"));
                let full = c.half_w() * 1.6;
                let list = vec![
                    self.shape(Rectangle, 0.0, -0.01, full, 0.2, Look::fill(accent).shadow(c.shadow()).rotation(-4.0).moves(Slide(-0.8, 0.0), Slide(0.8, 0.0))),
                    self.shape(Rectangle, 0.0, 0.13, full * 0.8, 0.05, Look::fill(second).rotation(-4.0).moves(Slide(0.8, 0.0), Slide(-0.8, 0.0)).delay(0.1)),
                ];
                self.shapes("Victory banner", list);
                let (s, a) = (self.fit(&word, 0.13, c.safe_width()), self.pop_in());
                self.text(Some("text"), &word, 0.0, -0.01, s, WHITE, a, Some(BLACK), None);
                let (s, a) = (self.fit(&score, 0.036, full * 0.7), self.fade_in());
                self.text(Some("detail"), &score, 0.0, 0.13, s, WHITE, a, None, None);
            }
            G::ClipOfTheWeek => {
                let (banner, by) = (self.value("text"), self.value("detail"));
                let (bs, ds) = (self.fit(&banner, 0.045, c.safe_width() - 0.2), self.fit(&by, 0.032, c.safe_width() - 0.08));
                let (w1, h1, w2, h2) = (self.w(&banner, bs) + 0.08, 0.085, self.w(&by, ds) + 0.08, 0.06);
                let (y1, y2) = (t + h1 / 2.0, t + h1 + 0.01 + h2 / 2.0);
                let mut list = vec![self.shape(Rectangle, l + w1 / 2.0, y1, w1, h1, Look::fill(accent).shadow(c.shadow()).moves(Reveal, Reveal))];
                if !by.is_empty() {
                    list.push(self.shape(Rectangle, l + w2 / 2.0, y2, w2, h2, Look::fill(DARK).moves(Reveal, Reveal).delay(0.15)));
                }
                if l + w1 + 0.1 <= r {
                    list.push(self.shape(Star, l + w1 + 0.055, y1, 0.07, 0.07, Look::fill(accent).shadow(c.glow(accent)).moves(Spin, Spin).delay(0.3)));
                }
                self.shapes("Clip of the week", list);
                let a = self.fade_in();
                self.text(Some("text"), &banner, l + w1 / 2.0, y1, bs, INK, a.clone(), None, None);
                self.text(Some("detail"), &by, l + w2 / 2.0, y2, ds, WHITE, a, None, None);
            }
            G::HighlightTag => {
                let tag = self.value("text");
                let size = self.fit(&tag, 0.036, c.safe_width() - 0.1);
                let (tw, h) = (self.w(&tag, size) + 0.1, 0.07);
                let (cx, cy) = (l + tw / 2.0, t + h / 2.0);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, tw, h, Look::fill(accent).corner(0.3).shadow(c.shadow()).moves(Reveal, Reveal)),
                    self.shape(Polygon, l + 0.035, cy, 0.03, 0.03, Look::fill(WHITE).rotation(90.0).sides(3).moves(Grow, Fade).delay(0.15)),
                ];
                self.shapes("Highlight tag", list);
                let a = self.fade_in();
                self.text(Some("text"), &tag, cx + 0.02, cy, size, WHITE, a, None, None);
            }
            G::PlayerCard => {
                let (name, title, stats) = (self.value("text"), self.value("detail"), self.value("stats"));
                let (cw, ch) = (0.55f64.min(c.safe_width()), 0.3);
                let (cx, cy) = (l + cw / 2.0, (t + b) / 2.0);
                let slide = Slide(-0.3, 0.0);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, cw, ch, Look::fill(DARK).corner(0.08).shadow(c.shadow()).moves(slide, slide)),
                    self.shape(Rectangle, cx, cy - ch / 2.0 + 0.03, cw - 0.02, 0.05, Look::fill(accent).moves(Reveal, Fade).delay(0.15)),
                ];
                self.shapes("Player card", list);
                let (s, a) = (self.fit(&title, 0.032, cw - 0.06), self.fade_in());
                self.text(Some("detail"), &title, cx, cy - ch / 2.0 + 0.03, s, WHITE, a, None, None);
                let (s, a) = (self.fit(&name, 0.06, cw - 0.06), self.slide_in());
                self.text(Some("text"), &name, cx, cy - 0.01, s, WHITE, a.clone(), None, None);
                let s = self.fit(&stats, 0.04, cw - 0.06);
                self.text(Some("stats"), &stats, cx, cy + 0.08, s, accent, a, None, None);
            }
            G::Countdown => {
                let d = 0.25;
                let ring = self.shape(Ellipse, 0.0, 0.0, d, d, Look::fill(DARK).with_stroke(accent, 0.008).shadow(c.shadow()).moves(Grow, Fade));
                let counter = GraphicCounter { mode: CounterMode::Countdown, format: CounterFormat::Seconds, ..Default::default() };
                self.group("Countdown", None, "", 0.0, 0.0, 0.09, WHITE, TitleAnimation::default(), vec![ring], Some(counter), None);
            }
            G::Countdown321 => {
                let label = self.value("text");
                let d = 0.45f64.min(c.safe_width());
                let mut ring = c.shape(Ellipse, 0.0, 0.0, d, d, &Look::fill(DARK).with_stroke(accent, 0.012).shadow(c.glow(with_alpha(accent, 0.7))));
                // A beat on every second the numbers change.
                for (p, full) in [(GraphicParameter::Width, c.fx(d)), (GraphicParameter::Height, c.fy(d))] {
                    pulse(&mut ring, p, 1.0, 0.0, &[(0.0, full * 0.82, OVERSHOOT), (0.3, full, Easing::Linear)], &self.timing);
                }
                let counter = GraphicCounter { mode: CounterMode::Countdown, format: CounterFormat::Seconds, ..Default::default() };
                self.group("Countdown", None, "", 0.0, 0.0, 0.22, WHITE, TitleAnimation::default(), vec![ring], Some(counter), Some(BLACK));
                let (s, a) = (self.fit(&label, 0.05, c.safe_width()), self.fade_in());
                self.text(Some("text"), &label, 0.0, -d / 2.0 - 0.07, s, WHITE, a, None, None);
            }
            G::CountUpTimer => {
                let label = self.value("text");
                let prefix = if label.is_empty() { String::new() } else { format!("{label} ") };
                let size = 0.04;
                let (tw, h) = (self.w(&format!("{prefix}00:00"), size) + 0.08, 0.075);
                let back = self.shape(RoundedRectangle, 0.0, 0.0, tw, h, Look::fill(DARK).corner(0.3).with_stroke(with_alpha(accent, 0.6), 0.003).moves(Fade, Fade));
                let counter = GraphicCounter { mode: CounterMode::CountUp, format: CounterFormat::MinutesSeconds, prefix, ..Default::default() };
                self.group("Timer", Some("text"), "", r - tw / 2.0, t + h / 2.0, size, accent, TitleAnimation::default(), vec![back], Some(counter), None);
            }
            G::ProgressBar => {
                let (full, h) = (c.half_w() * 2.0, 0.012);
                // Along the bottom; on a tall frame along the top, where the apps' own controls aren't.
                let y = if c.format == TemplateAspect::Portrait { -c.half_h() + h / 2.0 } else { c.half_h() - h / 2.0 };
                let mut back = c.shape(Rectangle, 0.0, y, full, h, &Look::fill(Rgba::new(1.0, 1.0, 1.0, 0.25)));
                animate(&mut back, Fade, Motion::Still, 0.0, 0.35, 0.25, &self.timing, &c);
                let mut front = c.shape(Rectangle, 0.0, y, full, h, &Look::fill(accent));
                front.reveal_follows_clip = true;
                self.shapes("Progress bar", vec![back, front]);
            }
            G::StartingSoon => {
                let (title, under) = (self.value("text"), self.value("detail"));
                let ts = self.fit(&title, 0.1, c.safe_width());
                let gradient = GraphicGradient { colors: vec![rgb(0.04, 0.04, 0.07), mixed(accent, BLACK, 0.7)], angle: 90.0, radial: false };
                let list = vec![
                    self.shape(Rectangle, 0.0, 0.0, c.half_w() * 2.0, c.half_h() * 2.0, Look { gradient: Some(gradient), ..Default::default() }
                        .moves(Fade, Fade).in_len(0.6).out_len(0.6)),
                    self.shape(Rectangle, 0.0, 0.01, c.safe_width().min(self.w(&title, ts) + 0.1), 0.008, Look::fill(accent).moves(Stretch, Stretch).delay(0.3)),
                ];
                self.shapes("Starting soon", list);
                let a = self.timing.title(In::ScaleUp, Out::Fade, 0.6, 0.25);
                self.text(Some("text"), &title, 0.0, -0.07, ts, WHITE, a, None, None);
                let counter = GraphicCounter { mode: CounterMode::Countdown, format: CounterFormat::MinutesSeconds, ..Default::default() };
                self.group("Time left", None, "", 0.0, 0.1, 0.08, accent, TitleAnimation::default(), vec![], Some(counter), None);
                let (s, a) = (self.fit(&under, 0.036, c.safe_width()), self.fade_in());
                self.text(Some("detail"), &under, 0.0, 0.2, s, SOFT, a, None, None);
            }
            G::LiveBadge => {
                let label = self.value("text");
                let size = self.fit(&label, 0.038, c.safe_width() - 0.11);
                let (bw, h) = (self.w(&label, size) + 0.11, 0.065);
                let (cx, cy) = (l + bw / 2.0, t + h / 2.0);
                let mut dot = c.shape(Ellipse, l + 0.035, cy, 0.022, 0.022, &Look::fill(WHITE));
                pulse(&mut dot, GraphicParameter::Opacity, 1.0, 0.0, &[(0.0, 1.0, Easing::EaseInOut), (0.5, 0.2, Easing::EaseInOut)], &self.timing);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, bw, h, Look::fill(second).corner(0.3).shadow(c.shadow()).moves(Grow, Fade)),
                    dot,
                ];
                self.shapes("Live badge", list);
                let a = self.pop_in();
                self.text(Some("text"), &label, cx + 0.016, cy, size, WHITE, a, None, None);
            }
            G::ChatBubble => {
                let (name, message) = (self.value("text"), self.value("detail"));
                let max_w = 0.7f64.min(c.safe_width() - 0.1);
                let ms = 0.038;
                let wrapped = wrap(&message, ms, max_w);
                let lines = line_count(&wrapped) as f64;
                let (msize, nsize) = (self.fit(&wrapped, ms, max_w), self.fit(&name, 0.03, max_w));
                let (mh, pad) = (lines * msize * 1.25, 0.025);
                let bw = self.w(&name, nsize).max(self.w(&wrapped, msize)) + 0.08;
                let bh = pad + if name.is_empty() { 0.0 } else { 0.03 + 0.012 } + mh + pad;
                let (cx, cy) = (l + bw / 2.0, b - 0.2 - bh / 2.0);
                let top = cy - bh / 2.0;
                let bubble = Rgba::new(0.12, 0.12, 0.16, 0.92);
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, bw, bh, Look::fill(bubble).corner(0.25).with_stroke(with_alpha(accent, 0.7), 0.003)
                        .shadow(c.shadow()).moves(Grow, Fade)),
                    self.shape(Polygon, l + 0.06, cy + bh / 2.0 + 0.01, 0.04, 0.03, Look::fill(bubble).rotation(180.0).sides(3).moves(Fade, Fade).delay(0.1)),
                ];
                self.shapes("Chat message", list);
                let a = self.fade_in();
                self.text(Some("text"), &name, cx, top + pad + 0.015, nsize, accent, a, None, None);
                let a = self.timing.title(In::Typewriter, Out::Fade, 0.6, 0.25);
                self.text(Some("detail"), &wrapped, cx, top + pad + if name.is_empty() { 0.0 } else { 0.042 } + mh / 2.0, msize, WHITE, a, None, None);
            }
            G::FollowerAlert => {
                let (alert, name) = (self.value("text"), self.value("detail"));
                let (asize, nsize) = (self.fit(&alert, 0.035, c.safe_width() - 0.2), self.fit(&name, 0.06, c.safe_width() - 0.2));
                let (pw, ph) = (c.safe_width().min(self.w(&alert, asize).max(self.w(&name, nsize)) + 0.2), 0.17);
                let cy = t + ph / 2.0 + 0.02;
                let slide = Slide(0.0, -0.25);
                let list = vec![
                    self.shape(RoundedRectangle, 0.0, cy, pw, ph, Look::fill(DARK).corner(0.2).with_stroke(accent, 0.005)
                        .shadow(c.glow(with_alpha(accent, 0.6))).moves(slide, slide)),
                    self.shape(Star, -pw / 2.0 + 0.05, cy, 0.05, 0.05, Look::fill(accent).moves(Spin, Fade).delay(0.25)),
                    self.shape(Star, pw / 2.0 - 0.05, cy, 0.05, 0.05, Look::fill(accent).moves(Spin, Fade).delay(0.3)),
                ];
                self.shapes("Follower alert", list);
                let a = self.fade_in();
                self.text(Some("text"), &alert, 0.0, cy - 0.04, asize, accent, a, None, None);
                let a = self.bounce_in();
                self.text(Some("detail"), &name, 0.0, cy + 0.025, nsize, WHITE, a, None, None);
            }
            G::IntroTitle => {
                let (title, sub) = (self.value("text"), self.value("detail"));
                let ts = self.fit(&title, 0.12, c.safe_width());
                let lw = c.safe_width().min(self.w(&title, ts) + 0.2);
                let list = vec![
                    self.shape(Rectangle, 0.0, -0.1, lw, 0.006, Look::fill(accent).moves(Stretch, Stretch).in_len(0.6)),
                    self.shape(Rectangle, 0.0, 0.08, lw, 0.006, Look::fill(accent).moves(Stretch, Stretch).delay(0.1).in_len(0.6)),
                ];
                self.shapes("Intro lines", list);
                let a = self.timing.title(In::ScaleUp, Out::Fade, 0.6, 0.4);
                self.text(Some("text"), &title, 0.0, -0.01, ts, WHITE, a, None, None);
                let (s, a) = (self.fit(&sub, 0.045, c.safe_width()), self.timing.title(In::Fade, Out::Fade, 0.8, 0.4));
                self.text(Some("detail"), &sub, 0.0, 0.14, s, SOFT, a, None, None);
            }
            G::IntroTitleBold => {
                let (title, sub) = (self.value("text"), self.value("detail"));
                let ts = self.fit(&title, 0.13, c.safe_width() - 0.1);
                let list = vec![
                    self.shape(Rectangle, 0.0, 0.0, c.half_w() * 2.0, c.half_h() * 2.0, Look::fill(accent).moves(Reveal, Reveal).in_len(0.3)),
                    self.shape(Rectangle, 0.0, 0.0, c.safe_width().min(self.w(&title, ts) + 0.14), ts + 0.1, Look::fill(INK).rotation(-3.0)
                        .moves(Grow, Grow).delay(0.15)),
                ];
                self.shapes("Bold intro", list);
                let a = self.pop_in();
                self.text(Some("text"), &title, 0.0, 0.0, ts, WHITE, a, None, None);
                let (s, a) = (self.fit(&sub, 0.045, c.safe_width()), self.fade_in());
                self.text(Some("detail"), &sub, 0.0, ts / 2.0 + 0.1, s, INK, a, None, None);
            }
            G::ChapterHeader => {
                let (title, chapter) = (self.value("text"), self.value("detail"));
                let (ts, cs) = (self.fit(&title, 0.08, c.safe_width()), self.fit(&chapter, 0.03, c.safe_width() - 0.06));
                let (tw, cw) = (self.w(&title, ts), self.w(&chapter, cs) + 0.06);
                let cy = (t + b) / 2.0;
                let mut list = vec![self.shape(Rectangle, l + tw / 2.0, cy + ts / 2.0 + 0.03, tw, 0.008, Look::fill(accent).moves(Reveal, Reveal).delay(0.2))];
                if !chapter.is_empty() {
                    list.push(self.shape(RoundedRectangle, l + cw / 2.0, cy - ts / 2.0 - 0.05, cw, 0.055, Look::fill(accent).corner(0.5).moves(Reveal, Fade)));
                }
                self.shapes("Chapter header", list);
                let a = self.fade_in();
                self.text(Some("detail"), &chapter, l + cw / 2.0, cy - ts / 2.0 - 0.05, cs, INK, a, None, None);
                let a = self.slide_in();
                self.text(Some("text"), &title, l + tw / 2.0, cy, ts, WHITE, a, None, None);
            }
            G::SectionDivider => {
                let title = self.value("text");
                let ts = self.fit(&title, 0.06, c.safe_width() - 0.12);
                let tw = self.w(&title, ts);
                let line = 0.3f64.min((c.safe_width() - tw) / 2.0 - 0.06);
                let mut list = vec![];
                if line > 0.04 {
                    for side in [-1.0, 1.0] {
                        list.push(self.shape(Rectangle, side * (tw / 2.0 + 0.04 + line / 2.0), 0.0, line, 0.005,
                                             Look::fill(accent).moves(Stretch, Stretch).in_len(0.5)));
                    }
                }
                self.shapes("Section lines", list);
                let a = self.timing.title(In::ScaleUp, Out::Fade, 0.5, 0.25);
                self.text(Some("text"), &title, 0.0, 0.0, ts, WHITE, a, None, None);
            }
            G::QuoteCard => {
                let (quote, who) = (self.value("text"), self.value("detail"));
                let pw = c.safe_width().min(1.0);
                let qs = 0.05;
                let wrapped = wrap(&quote, qs, pw - 0.2);
                let size = self.fit(&wrapped, qs, pw - 0.2);
                let lines = line_count(&wrapped) as f64;
                let qh = lines * size * 1.25;
                let ph = (c.half_h() * 2.0 - 0.1).min(qh + 0.2 + if who.is_empty() { 0.0 } else { 0.06 });
                let top = -ph / 2.0;
                let list = vec![
                    self.shape(RoundedRectangle, 0.0, 0.0, pw, ph, Look::fill(DARK).corner(0.06).shadow(c.shadow()).moves(Grow, Fade)),
                    self.shape(Rectangle, -pw / 2.0 + 0.008, 0.0, 0.016, ph - 0.06, Look::fill(accent).moves(Open, Fade).delay(0.15)),
                ];
                self.shapes("Quote card", list);
                let a = self.pop_in();
                self.text(None, "\u{201C}", -pw / 2.0 + 0.08, top + 0.07, 0.14, accent, a, None, None);
                let a = self.timing.title(In::Fade, Out::Fade, 0.6, 0.25);
                self.text(Some("text"), &wrapped, 0.0, top + 0.1 + qh / 2.0, size, WHITE, a, None, None);
                let words = if who.is_empty() { String::new() } else { format!("\u{2014} {who}") };
                let (s, a) = (self.fit(&who, 0.034, pw - 0.2), self.fade_in());
                self.text(Some("detail"), &words, 0.0, top + 0.1 + qh + 0.05, s, accent, a, None, None);
            }
            G::FacecamFrame | G::WebcamNeon | G::WebcamCorners | G::WebcamNamePlate => self.camera(),
            G::EndScreen => self.end_screen(),
            G::ArrowCallout => {
                let label = self.value("text");
                let size = self.fit(&label, 0.04, 0.5);
                let lw = self.w(&label, size) + 0.08;
                let from: (f64, f64) = (if c.format == TemplateAspect::Landscape { -0.45 } else { -0.2 }, -0.2);
                let to: (f64, f64) = (0.12, 0.05);
                let (dx, dy) = (to.0 - from.0, to.1 - from.1);
                let length = (dx * dx + dy * dy).sqrt();
                let mut arrow = c.shape(Arrow, (from.0 + to.0) / 2.0, (from.1 + to.1) / 2.0, length, 0.0, &Look {
                    stroke: Some(accent), stroke_width: 0.012, shadow: Some(c.shadow()), rotation: dy.atan2(dx) * 180.0 / std::f64::consts::PI,
                    arrow_head: 0.25, ..Default::default() });
                animate(&mut arrow, Reveal, Fade, 0.15, 0.35, 0.25, &self.timing, &c);
                self.shapes("Arrow", vec![arrow]);
                let pill = self.shape(RoundedRectangle, 0.0, 0.0, lw, 0.075, Look::fill(accent).corner(0.4).shadow(c.shadow()).moves(Grow, Grow));
                let (x, a) = (self.inside(from.0 - lw / 2.0 + 0.02, lw), self.pop_in());
                self.group(&label, Some("text"), &label, x, from.1 - 0.05, size, WHITE, a, vec![pill], None, None);
            }
            G::CircleCallout => {
                let label = self.value("text");
                let (d, cx, cy) = (0.3, 0.1, 0.0);
                let mut ring = c.shape(Ellipse, cx, cy, d, d, &Look::stroke(accent, 0.012).shadow(c.glow(accent)));
                animate(&mut ring, Grow, Fade, 0.0, 0.35, 0.25, &self.timing, &c);
                self.shapes("Circle", vec![ring]);
                let size = self.fit(&label, 0.04, c.safe_width() / 2.0);
                let lw = self.w(&label, size) + 0.08;
                let pill = self.shape(RoundedRectangle, 0.0, 0.0, lw, 0.07, Look::fill(accent).corner(0.4).moves(Grow, Grow).delay(0.15));
                let a = self.pop_in();
                self.group(&label, Some("text"), &label, cx, cy - d / 2.0 - 0.06, size, WHITE, a, vec![pill], None, None);
            }
            G::EmojiReaction => {
                let (emoji, caption) = (self.value("text"), self.value("detail"));
                let d = 0.36;
                let (cx, cy) = (r - d / 2.0, (t + b) / 2.0 - 0.05);
                let list = vec![self.shape(Star, cx, cy, d, d, Look::fill(with_alpha(accent, 0.45)).sides(10).inner(0.6).moves(Spin, Grow))];
                self.shapes("Burst", list);
                let (es, cs) = (self.fit(&emoji, 0.2, c.safe_width()), self.fit(&caption, 0.04, c.safe_width()));
                let (x, a) = (self.inside(cx, self.w(&emoji, es)), self.bounce_in());
                self.text(Some("text"), &emoji, x, cy, es, WHITE, a, None, None);
                let (x, a) = (self.inside(cx, self.w(&caption, cs)), self.fade_in());
                self.text(Some("detail"), &caption, x, cy + d / 2.0 + 0.04, cs, WHITE, a, Some(BLACK), None);
            }
        }
    }

    /// Kill-feed rows in the top right: the player, an arrow, an opponent; one row a line, each a moment later.
    fn kill_rows(&mut self, opponents: Vec<String>) {
        use Motion::*;
        let c = self.c;
        let player = self.value("text");
        let rows: Vec<String> = opponents.into_iter().filter(|o| !o.is_empty()).collect();
        let (size, h, pad, arrow) = (0.03, 0.065, 0.03, 0.05);
        let ps = self.fit(&player, size, c.safe_width() / 2.0 - 0.1);
        let mut list = vec![];
        let mut words: Vec<(&str, String, f64, f64, f64, Rgba, f64)> = vec![];
        let rows = if rows.is_empty() { vec![String::new()] } else { rows };
        for (i, opponent) in rows.iter().enumerate() {
            let os = self.fit(opponent, size, c.safe_width() / 2.0 - 0.1);
            let (wa, wb) = (self.w(&player, ps), self.w(opponent, os));
            let bw = 0.4f64.max(wa + wb + pad * 4.0 + arrow);
            let (left, cy) = (c.safe_right() - bw, c.safe_top() + h / 2.0 + i as f64 * (h + 0.015));
            let delay = 0.3 * i as f64;
            list.push(self.shape(ShapeKind::RoundedRectangle, left + bw / 2.0, cy, bw, h, Look::fill(Rgba::new(0.0, 0.0, 0.0, 0.6)).corner(0.15)
                .moves(Reveal, Fade).delay(delay).in_len(0.15)));
            list.push(self.shape(ShapeKind::Rectangle, left + 0.003, cy, 0.006, h, Look::fill(self.accent).moves(Fade, Fade).delay(delay).in_len(0.1)));
            let ax = left + pad + wa + pad + arrow / 2.0;
            list.push(self.shape(ShapeKind::Arrow, ax, cy, arrow, 0.0, Look::stroke(WHITE, 0.006).moves(Fade, Fade).delay(delay).in_len(0.15)));
            words.push(("text", player.clone(), left + pad + wa / 2.0, cy, ps, self.accent, delay));
            words.push((if i == 0 { "detail" } else if i == 1 { "second" } else { "third" }, opponent.clone(),
                        ax + arrow / 2.0 + pad + wb / 2.0, cy, os, WHITE, delay));
        }
        let title = self.template.title();
        self.shapes(title, list);
        for (field, text, x, y, size, color, delay) in words {
            let anim = TitleAnimation { in_style: In::Fade, out_style: Out::Fade,
                in_duration: Time::seconds(self.timing.len(0.15) + self.timing.delay(delay)),
                out_duration: Time::seconds(self.timing.len(0.3)), extra: Default::default() };
            self.text(Some(field), &text, x, y, size, color, anim, None, None);
        }
    }

    /// A frame for a 4:3 camera picture: in a corner of a wide or square frame, across the top of a tall one.
    fn camera(&mut self) {
        use Motion::*;
        use ShapeKind::*;
        let c = self.c;
        let (accent, second) = (self.accent, self.second);
        let label = self.value("text");
        let portrait = c.format == TemplateAspect::Portrait;
        let cw = if portrait { c.safe_width() } else if c.format == TemplateAspect::Square { 0.42 } else { 0.533 };
        let ch = cw * 3.0 / 4.0;
        let plate = if self.template == GraphicTemplate::WebcamNamePlate { 0.07 } else { 0.0 };
        let right = matches!(self.template, GraphicTemplate::WebcamNeon | GraphicTemplate::WebcamCorners);
        let cx = if portrait { 0.0 } else if right { c.safe_right() - cw / 2.0 } else { c.safe_left() + cw / 2.0 };
        let cy = if portrait || self.template == GraphicTemplate::WebcamCorners { c.safe_top() + ch / 2.0 }
                 else { c.safe_bottom() - ch / 2.0 - plate / 2.0 };
        let size = self.fit(&label, 0.03, cw - 0.06);
        let tag_w = self.w(&label, size) + 0.06;
        match self.template {
            GraphicTemplate::FacecamFrame => {
                let list = vec![self.shape(RoundedRectangle, cx, cy, cw, ch, Look::stroke(accent, 0.008).corner(0.06)
                    .shadow(c.glow(with_alpha(accent, 0.6))).moves(Fade, Fade))];
                self.shapes("Facecam frame", list);
                if !label.is_empty() {
                    let tag = self.shape(RoundedRectangle, 0.0, 0.0, tag_w, 0.045, Look::fill(accent).corner(0.3).moves(Grow, Fade));
                    let a = self.pop_in();
                    self.group(&label, Some("text"), &label, cx, cy - ch / 2.0, size, WHITE, a, vec![tag], None, None);
                }
            }
            GraphicTemplate::WebcamNeon => {
                let list = vec![
                    self.shape(RoundedRectangle, cx, cy, cw, ch, Look::stroke(accent, 0.008).corner(0.08).shadow(c.glow_r(accent, 0.03)).moves(Fade, Fade)),
                    self.shape(RoundedRectangle, cx, cy, cw - 0.03, ch - 0.03, Look::stroke(second, 0.003).corner(0.08)
                        .shadow(c.glow_r(second, 0.012)).moves(Fade, Fade).delay(0.15)),
                ];
                self.shapes("Neon camera frame", list);
                if !label.is_empty() {
                    let tag = self.shape(RoundedRectangle, 0.0, 0.0, tag_w, 0.045, Look::fill(DARK).corner(0.5).with_stroke(accent, 0.003).moves(Grow, Fade));
                    let a = self.fade_in();
                    self.group(&label, Some("text"), &label, cx, cy + ch / 2.0, size, accent, a, vec![tag], None, None);
                }
            }
            GraphicTemplate::WebcamCorners => {
                let (arm, th) = (0.08f64.min(cw / 4.0), 0.008);
                let mut list = vec![];
                let (lx, rx, top, bottom) = (cx - cw / 2.0, cx + cw / 2.0, cy - ch / 2.0, cy + ch / 2.0);
                for (x, y, sx, sy) in [(lx, top, 1.0, 1.0), (rx, top, -1.0, 1.0), (lx, bottom, 1.0, -1.0), (rx, bottom, -1.0, -1.0)] {
                    let mut a = c.line((x, y), (x + sx * arm, y), accent, th);
                    let mut b = c.line((x, y), (x, y + sy * arm), accent, th);
                    animate(&mut a, Grow, Fade, 0.0, 0.35, 0.25, &self.timing, &c);
                    animate(&mut b, Grow, Fade, 0.0, 0.35, 0.25, &self.timing, &c);
                    list.push(a);
                    list.push(b);
                }
                self.shapes("Corner camera frame", list);
                if !label.is_empty() {
                    let tag = self.shape(RoundedRectangle, 0.0, 0.0, tag_w, 0.045, Look::fill(DARK).corner(0.3).moves(Grow, Fade));
                    let a = self.fade_in();
                    self.group(&label, Some("text"), &label, cx, cy + ch / 2.0 + 0.04, size, WHITE, a, vec![tag], None, None);
                }
            }
            _ => {
                let list = vec![self.shape(RoundedRectangle, cx, cy, cw, ch, Look::stroke(accent, 0.012).corner(0.05).shadow(c.shadow()).moves(Fade, Fade))];
                self.shapes("Camera frame", list);
                if !label.is_empty() {
                    let band = self.shape(Rectangle, 0.0, 0.0, cw, plate, Look::fill(accent).moves(Reveal, Fade));
                    let (s, a) = (self.fit(&label, 0.036, cw - 0.06), self.slide_in());
                    self.group(&label, Some("text"), &label, cx, cy + ch / 2.0, s, WHITE, a, vec![band], None, None);
                }
            }
        }
    }

    /// Two places for videos to watch next, a round subscribe button and a title.
    fn end_screen(&mut self) {
        use Motion::*;
        let c = self.c;
        let (title, button) = (self.value("text"), self.value("detail"));
        let labels = [("video1", self.value("video1")), ("video2", self.value("video2"))];
        let (bw, bh, centres, circle): (f64, f64, [(f64, f64); 2], (f64, f64, f64)) = match c.format {
            TemplateAspect::Landscape => { let bw = 0.66; (bw, bw * 9.0 / 16.0, [(-0.39, 0.0), (0.39, 0.0)], (0.0, 0.3, 0.2)) }
            TemplateAspect::Square => { let bw = 0.4; (bw, bw * 9.0 / 16.0, [(-0.22, 0.0), (0.22, 0.0)], (0.0, 0.25, 0.16)) }
            TemplateAspect::Portrait => { let bw = 0.8; (bw, bw * 9.0 / 16.0, [(0.0, -0.33), (0.0, 0.15)], (0.0, 0.55, 0.18)) }
        };
        let gradient = GraphicGradient { colors: vec![rgb(0.05, 0.05, 0.08), mixed(self.accent, BLACK, 0.75)], angle: 90.0, radial: false };
        let mut list = vec![self.shape(ShapeKind::Rectangle, 0.0, 0.0, c.half_w() * 2.0, c.half_h() * 2.0,
                                       Look { gradient: Some(gradient), ..Default::default() }.moves(Fade, Fade).in_len(0.5))];
        for (i, p) in centres.iter().enumerate() {
            list.push(self.shape(ShapeKind::RoundedRectangle, p.0, p.1, bw, bh, Look::fill(Rgba::new(1.0, 1.0, 1.0, 0.08)).corner(0.06)
                .with_stroke(with_alpha(WHITE, 0.8), 0.004).moves(Grow, Fade).delay(0.2 + 0.15 * i as f64)));
        }
        self.shapes("End screen", list);
        let lowest = centres.iter().map(|p| p.1).fold(f64::INFINITY, f64::min);
        let (s, a) = (self.fit(&title, 0.07, c.safe_width()), self.slide_in());
        self.text(Some("text"), &title, 0.0, lowest - bh / 2.0 - 0.07, s, WHITE, a, None, None);
        for (i, (field, label)) in labels.iter().enumerate() {
            let (s, a) = (self.fit(label, 0.035, bw - 0.06), self.fade_in());
            self.text(Some(field), label, centres[i].0, centres[i].1, s, SOFT, a, None, None);
        }
        if !button.is_empty() {
            // Round, or a pill when the words are longer.
            let size = self.fit(&button, 0.03, c.safe_width() - 0.06);
            let bw = c.safe_width().min(circle.2.max(self.w(&button, size) + 0.06));
            let pill = self.shape(ShapeKind::RoundedRectangle, 0.0, 0.0, bw, circle.2, Look::fill(rgb(0.85, 0.05, 0.05)).corner(0.5)
                .with_stroke(WHITE, 0.004).moves(Grow, Grow).delay(0.5));
            let a = self.pop_in();
            self.group(&button, Some("detail"), &button, circle.0, circle.1, size, WHITE, a, vec![pill], None, None);
        }
    }
}

impl Project {
    /// Puts a template on the timeline at `start` (on frames), each part on a video track of its own above the lowest
    /// one, free there, linked together; with `nest`, nested into one compound clip. Laid out for the project's frame
    /// shape. `duration` None: the template's own. Gives the clips placed, lowest first (the compound clip alone with
    /// `nest`).
    pub fn add_template(&mut self, template: GraphicTemplate, options: Option<&TemplateOptions>, start: Time, duration: Option<Time>,
                        nest: bool) -> EditResult<Vec<Id>> {
        let rate = self.settings.frame_rate;
        let begin = rate.snap(start).max(Time::ZERO);
        let length = duration.or(template.default_duration()).unwrap_or_else(|| Project::STILL_DURATION.max(self.duration() - begin));
        let length = rate.frame().max(rate.floor(length));
        let defaults = TemplateOptions::defaults(template);
        let parts = template.parts(options.unwrap_or(&defaults), self.settings.width as f64 / self.settings.height.max(1) as f64, Some(length));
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
                let words = part.title.text.split(['\n', '\r']).find(|l| !l.is_empty()).unwrap_or("");
                let name = if !part.name.is_empty() { part.name.as_str() } else if !words.is_empty() { words } else { template.title() };
                let item = MediaItem::new(name, MediaKind::Title, "", Time::ZERO);
                let media_id = item.id;
                p.media.push(item);
                let mut clip = Clip::new(media_id, begin, length);
                clip.transform = part.transform;
                clip.title = Some(part.title.clamped().to_value());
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_template_lays_out_for_every_frame_shape() {
        for &t in GraphicTemplate::ALL {
            for aspect in [16.0 / 9.0, 9.0 / 16.0, 1.0] {
                let parts = t.parts(&TemplateOptions::defaults(t), aspect, None);
                assert!(!parts.is_empty(), "{}", t.title());
            }
        }
        assert_eq!(GraphicTemplate::search("kill", None)[0], GraphicTemplate::KillFeed);
        assert!(GraphicTemplate::search("zzz", None).is_empty());
    }
}
