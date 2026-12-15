//! Transitions, as `TransitionKind` and `Transition` in Core/Sources/EditorCore/Looks.swift and
//! GamingTransitions.swift. The kinds every version has had are saved as they always were; a newer kind is saved
//! with one of those in "kind" (`older_kind`) and the real one in "style", so older versions still open the project.

use crate::easing::Easing;
use crate::time::Time;
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{Map, Value};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TransitionKind {
    CrossDissolve,
    DipToBlack,
    DipToWhite,
    WipeLeft,
    WipeRight,
    ZoomIn,
    ZoomOut,
    Spin,
    Glitch,
    Flash,
    LightLeak,
    LumaFade,
    WhipPanLeft,
    WhipPanRight,
    WhipPanUp,
    WhipPanDown,
    SlideLeft,
    SlideRight,
    SlideUp,
    SlideDown,
    PushLeft,
    PushRight,
    PushUp,
    PushDown,
}

use TransitionKind as K;

/// Which way a transition moves the pictures.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TransitionDirection { Left, Right, Up, Down }

impl TransitionKind {
    /// Every kind, in the order to offer them.
    pub const ALL: [TransitionKind; 24] = [K::CrossDissolve, K::DipToBlack, K::DipToWhite, K::WipeLeft, K::WipeRight, K::ZoomIn, K::ZoomOut, K::Spin, K::Glitch, K::Flash, K::LightLeak, K::LumaFade, K::WhipPanLeft, K::WhipPanRight, K::WhipPanUp, K::WhipPanDown, K::SlideLeft, K::SlideRight, K::SlideUp, K::SlideDown, K::PushLeft, K::PushRight, K::PushUp, K::PushDown];
    /// The kinds every version has had.
    pub const OLDER: [TransitionKind; 5] = [K::CrossDissolve, K::DipToBlack, K::DipToWhite, K::WipeLeft, K::WipeRight];

    pub fn title(self) -> &'static str {
        match self {
            K::CrossDissolve => "Cross dissolve",
            K::DipToBlack => "Dip to black",
            K::DipToWhite => "Dip to white",
            K::WipeLeft => "Wipe left",
            K::WipeRight => "Wipe right",
            K::ZoomIn => "Zoom in",
            K::ZoomOut => "Zoom out",
            K::Spin => "Spin",
            K::Glitch => "Glitch",
            K::Flash => "Flash",
            K::LightLeak => "Light leak",
            K::LumaFade => "Luma fade",
            K::WhipPanLeft => "Whip pan left",
            K::WhipPanRight => "Whip pan right",
            K::WhipPanUp => "Whip pan up",
            K::WhipPanDown => "Whip pan down",
            K::SlideLeft => "Slide left",
            K::SlideRight => "Slide right",
            K::SlideUp => "Slide up",
            K::SlideDown => "Slide down",
            K::PushLeft => "Push left",
            K::PushRight => "Push right",
            K::PushUp => "Push up",
            K::PushDown => "Push down",
        }
    }

    /// The name it is saved under.
    pub fn raw(self) -> &'static str {
        match self {
            K::CrossDissolve => "crossDissolve",
            K::DipToBlack => "dipToBlack",
            K::DipToWhite => "dipToWhite",
            K::WipeLeft => "wipeLeft",
            K::WipeRight => "wipeRight",
            K::ZoomIn => "zoomIn",
            K::ZoomOut => "zoomOut",
            K::Spin => "spin",
            K::Glitch => "glitch",
            K::Flash => "flash",
            K::LightLeak => "lightLeak",
            K::LumaFade => "lumaFade",
            K::WhipPanLeft => "whipPanLeft",
            K::WhipPanRight => "whipPanRight",
            K::WhipPanUp => "whipPanUp",
            K::WhipPanDown => "whipPanDown",
            K::SlideLeft => "slideLeft",
            K::SlideRight => "slideRight",
            K::SlideUp => "slideUp",
            K::SlideDown => "slideDown",
            K::PushLeft => "pushLeft",
            K::PushRight => "pushRight",
            K::PushUp => "pushUp",
            K::PushDown => "pushDown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<TransitionKind> { TransitionKind::ALL.into_iter().find(|k| k.raw() == raw) }

    /// The kind a version without this one shows instead (saved as "kind").
    pub fn older_kind(self) -> TransitionKind {
        match self {
            K::CrossDissolve | K::DipToBlack | K::DipToWhite | K::WipeLeft | K::WipeRight => self,
            K::Flash | K::LightLeak => K::DipToWhite,
            K::SlideLeft | K::PushLeft | K::WhipPanLeft => K::WipeLeft,
            K::SlideRight | K::PushRight | K::WhipPanRight => K::WipeRight,
            _ => K::CrossDissolve,
        }
    }

    /// The direction the pictures move in, for whip pans, slides and pushes.
    pub fn direction(self) -> Option<TransitionDirection> {
        match self {
            K::WhipPanLeft | K::SlideLeft | K::PushLeft => Some(TransitionDirection::Left),
            K::WhipPanRight | K::SlideRight | K::PushRight => Some(TransitionDirection::Right),
            K::WhipPanUp | K::SlideUp | K::PushUp => Some(TransitionDirection::Up),
            K::WhipPanDown | K::SlideDown | K::PushDown => Some(TransitionDirection::Down),
            _ => None,
        }
    }

    /// The curve a new transition of this kind gets (and one saved without its own). The older kinds keep linear.
    pub fn default_easing(self) -> Easing {
        match self {
            K::CrossDissolve | K::DipToBlack | K::DipToWhite | K::WipeLeft | K::WipeRight | K::LumaFade | K::Glitch => Easing::Linear,
            K::SlideLeft | K::SlideRight | K::SlideUp | K::SlideDown | K::PushLeft | K::PushRight | K::PushUp | K::PushDown => Easing::EaseOut,
            _ => Easing::EaseInOut,
        }
    }

    /// A good length for a new one: quick moves are short.
    pub fn suggested_duration(self) -> Time {
        match self {
            K::WhipPanLeft | K::WhipPanRight | K::WhipPanUp | K::WhipPanDown | K::Glitch | K::Flash => Time::seconds(0.4),
            K::ZoomIn | K::ZoomOut | K::Spin | K::SlideLeft | K::SlideRight | K::SlideUp | K::SlideDown
            | K::PushLeft | K::PushRight | K::PushUp | K::PushDown => Time::seconds(0.5),
            K::LightLeak => Time::seconds(1.2),
            _ => Time::seconds(1.0),
        }
    }

    /// A share of the way 0…1 through a curve, kept inside 0…1. Hold is played as a cut in the middle.
    pub fn ease(x: f64, easing: Easing) -> f64 {
        let x = x.clamp(0.0, 1.0);
        if easing == Easing::Hold { return if x < 0.5 { 0.0 } else { 1.0 }; }
        let y = easing.progress(x);
        if y.is_finite() { y.clamp(0.0, 1.0) } else { x }
    }
}

// A name this version doesn't know (saved by a newer one) opens as a cross dissolve.
impl<'de> Deserialize<'de> for TransitionKind {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(TransitionKind::from_raw(&String::deserialize(d)?).unwrap_or(K::CrossDissolve))
    }
}
impl Serialize for TransitionKind {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> { s.serialize_str(self.raw()) }
}

/// How a clip takes over from the one before it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Transition {
    pub kind: TransitionKind,
    pub duration: Time,
    /// How the change speeds up and slows down over its length (`kind.default_easing()` unless set).
    pub easing: Easing,
}

impl Transition {
    /// With the kind's own easing.
    pub fn new(kind: TransitionKind, duration: Time) -> Transition { Transition { kind, duration, easing: kind.default_easing() } }
}

impl Serialize for Transition {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut m = Map::new();
        let older = self.kind.older_kind();
        m.insert("kind".into(), Value::from(older.raw()));
        if older != self.kind { m.insert("style".into(), Value::from(self.kind.raw())); }
        m.insert("duration".into(), Value::from(self.duration.0));
        if self.easing != self.kind.default_easing() {
            m.insert("easing".into(), serde_json::to_value(self.easing).map_err(serde::ser::Error::custom)?);
        }
        m.serialize(s)
    }
}

impl<'de> Deserialize<'de> for Transition {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let v = Value::deserialize(d)?;
        let older: TransitionKind = serde_json::from_value(v.get("kind").cloned().unwrap_or(Value::Null)).map_err(D::Error::custom)?;
        // A style this version doesn't know falls back to "kind".
        let kind = v.get("style").and_then(Value::as_str).and_then(TransitionKind::from_raw).unwrap_or(older);
        let duration: Time = serde_json::from_value(v.get("duration").cloned().unwrap_or(Value::Null)).map_err(D::Error::custom)?;
        let easing = v.get("easing").and_then(|e| serde_json::from_value::<Easing>(e.clone()).ok()).unwrap_or(kind.default_easing());
        Ok(Transition { kind, duration, easing: easing.normalized() })
    }
}
