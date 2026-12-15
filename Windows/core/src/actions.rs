//! The editor's commands, described once, as Core/Sources/EditorCore/Actions.swift and ActionList.swift: menus,
//! shortcuts, the command palette and an assistant all use the same list. What each action does is the app's.
//!
//! The list itself is `actions.json`, the Swift helper's own catalogue (`{"op": "actions"}`) kept as it writes it,
//! so titles, summaries and the families made from other lists (presets, transitions, moods…) stay word for word
//! the iPad's. The `Windows` check compares it with Swift's on every push (tests/agrees_with_swift.rs); after a
//! change to ActionList.swift, write it again with
//! `echo '{"op":"actions"}' | Core/.build/debug/EditorService | python3 -c "import json,sys; print(json.dumps(json.loads(input())['actions'], indent=1, sort_keys=True, ensure_ascii=False))" > Windows/core/src/actions.json`.

use crate::key_shortcuts::KeyShortcut;
use crate::model::Id;
use crate::time::Time;
use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::OnceLock;

/// Where an action is listed in menus, the command palette and the shortcuts editor.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ActionCategory {
    File, Media, Edit, Trim, Marks, Playback, Markers, Clip, Speed, Effects, Transitions, Text, Color, Audio,
    Tracks, Sequence, Transcript, View,
}

/// What running an action does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ActionEffect {
    /// Changes the project as one undo step.
    Edit,
    /// Moves the playhead, plays, or changes the selection or the timeline shown; nothing to undo.
    Navigation,
    /// Analyses media in the background first, then changes the project as one undo step.
    Background,
    /// Asks the screens to open something; changes nothing by itself.
    Interface,
}

/// The kind of value an action takes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ActionParameterKind {
    Number, Integer, Text, Choice, Time, Flag,
    /// The id of a clip, a media item, a track or a marker of the project.
    Clip, Media, Track, Marker,
}

/// A value given to an action. JSON: `{"type": "number", "value": 0.5}`; times are whole flicks; ids are UUID
/// strings, written with the type "id" (or the kind of thing they name).
#[derive(Clone, Debug, PartialEq)]
pub enum ActionArgument { Number(f64), Integer(i64), Text(String), Choice(String), Time(Time), Flag(bool), Id(Id) }

impl ActionArgument {
    pub fn number(&self) -> Option<f64> {
        match self { ActionArgument::Number(v) => Some(*v), ActionArgument::Integer(v) => Some(*v as f64), _ => None }
    }
    pub fn integer(&self) -> Option<i64> {
        match self {
            ActionArgument::Integer(v) => Some(*v),
            ActionArgument::Number(v) if v.is_finite() && v.round() == *v && v.abs() < 1e15 => Some(*v as i64),
            _ => None,
        }
    }
    pub fn text(&self) -> Option<&str> {
        match self { ActionArgument::Text(v) | ActionArgument::Choice(v) => Some(v), _ => None }
    }
    pub fn time(&self) -> Option<Time> { if let ActionArgument::Time(v) = self { Some(*v) } else { None } }
    pub fn flag(&self) -> Option<bool> { if let ActionArgument::Flag(v) = self { Some(*v) } else { None } }
    pub fn id(&self) -> Option<Id> { if let ActionArgument::Id(v) = self { Some(*v) } else { None } }
}

impl Serialize for ActionArgument {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            ActionArgument::Number(v) => json!({"type": "number", "value": v}),
            ActionArgument::Integer(v) => json!({"type": "integer", "value": v}),
            ActionArgument::Text(v) => json!({"type": "text", "value": v}),
            ActionArgument::Choice(v) => json!({"type": "choice", "value": v}),
            ActionArgument::Time(v) => json!({"type": "time", "value": v.0}),
            ActionArgument::Flag(v) => json!({"type": "flag", "value": v}),
            ActionArgument::Id(v) => json!({"type": "id", "value": v}),
        }.serialize(s)
    }
}

impl<'de> Deserialize<'de> for ActionArgument {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { #[serde(rename = "type")] kind: String, value: Value }
        let r = Raw::deserialize(d)?;
        let bad = || D::Error::custom(format!("a {} argument with a value of the wrong kind", r.kind));
        Ok(match r.kind.as_str() {
            "number" => ActionArgument::Number(r.value.as_f64().ok_or_else(bad)?),
            "integer" => ActionArgument::Integer(r.value.as_i64().ok_or_else(bad)?),
            "text" => ActionArgument::Text(r.value.as_str().ok_or_else(bad)?.into()),
            "choice" => ActionArgument::Choice(r.value.as_str().ok_or_else(bad)?.into()),
            "time" => ActionArgument::Time(Time(r.value.as_i64().ok_or_else(bad)?)),
            "flag" => ActionArgument::Flag(r.value.as_bool().ok_or_else(bad)?),
            "id" | "clip" | "media" | "track" | "marker" => ActionArgument::Id(r.value.as_str().and_then(Id::parse).ok_or_else(bad)?),
            other => return Err(D::Error::custom(format!("Unknown argument type {other}"))),
        })
    }
}

/// The one value an action may take, written like a JSON Schema property.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ActionParameter {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: ActionParameterKind,
    #[serde(rename = "description")]
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub maximum: Option<f64>,
    /// For a choice: the values it takes.
    #[serde(rename = "enum", default, skip_serializing_if = "Option::is_none")]
    pub choices: Option<Vec<String>>,
    /// Used when no argument is given; None with `required`.
    #[serde(rename = "default", default, skip_serializing_if = "Option::is_none")]
    pub default_value: Option<ActionArgument>,
    /// Without an argument the action does nothing.
    pub required: bool,
}

impl ActionParameter {
    /// Whether a value fits this parameter (its kind, range and choices).
    pub fn accepts(&self, argument: &ActionArgument) -> bool {
        use ActionArgument as A;
        use ActionParameterKind as K;
        let in_range = |v: f64| self.minimum.is_none_or(|m| v >= m) && self.maximum.is_none_or(|m| v <= m);
        match (self.kind, argument) {
            (K::Number, _) => argument.number().is_some_and(|v| v.is_finite() && in_range(v)),
            (K::Integer, _) => argument.integer().is_some_and(|v| in_range(v as f64)),
            (K::Text, A::Text(_)) | (K::Flag, A::Flag(_)) => true,
            (K::Choice, A::Choice(v) | A::Text(v)) => self.choices.as_ref().is_none_or(|c| c.contains(v)),
            (K::Time, A::Time(v)) => *v >= Time::ZERO,
            (K::Clip | K::Media | K::Track | K::Marker, A::Id(_)) => true,
            _ => false,
        }
    }
}

/// One command: its stable id (`"edit.split"`; ids never change), how it is shown and its default shortcut.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ActionSpec {
    pub id: String,
    pub title: String,
    pub category: ActionCategory,
    /// An SF Symbol name (the iPad's icon; Windows picks its own).
    pub symbol: String,
    /// One sentence on what it does.
    pub summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<KeyShortcut>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parameter: Option<ActionParameter>,
    pub effect: ActionEffect,
}

impl ActionSpec {
    /// Every action, in menu order.
    pub fn all() -> &'static [ActionSpec] { &ActionCatalog::standard().actions }

    pub fn find(id: &str) -> Option<&'static ActionSpec> {
        static BY_ID: OnceLock<HashMap<&'static str, &'static ActionSpec>> = OnceLock::new();
        BY_ID.get_or_init(|| {
            let mut map = HashMap::new();
            for a in ActionSpec::all() { map.entry(a.id.as_str()).or_insert(a); }
            map
        }).get(id).copied()
    }

    /// Every action that has a default shortcut, by id.
    pub fn default_shortcuts() -> HashMap<String, KeyShortcut> {
        Self::all().iter().filter_map(|a| a.shortcut.clone().map(|s| (a.id.clone(), s))).collect()
    }

    /// The argument the action runs with: the one given if it fits, else the parameter's default. None when it
    /// takes none, or a required one is missing or doesn't fit.
    pub fn resolve(&self, argument: Option<&ActionArgument>) -> Option<ActionArgument> {
        let parameter = self.parameter.as_ref()?;
        match argument {
            Some(a) => parameter.accepts(a).then(|| a.clone()),
            None => parameter.default_value.clone(),
        }
    }

    /// Whether the action can run with this argument as far as its description goes (the app also checks the
    /// project).
    pub fn accepts(&self, argument: Option<&ActionArgument>) -> bool {
        match (&self.parameter, argument) {
            (None, _) => true,
            (Some(p), Some(a)) => p.accepts(a),
            (Some(p), None) => !p.required,
        }
    }
}

/// A category with its name to show.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ActionCategoryEntry {
    pub id: ActionCategory,
    pub title: String,
}

/// Every action, as one JSON document (`ActionCatalog` in Swift).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ActionCatalog {
    pub format: i64,
    /// How arguments are written and how times count, in words.
    pub conventions: Vec<String>,
    pub categories: Vec<ActionCategoryEntry>,
    pub actions: Vec<ActionSpec>,
}

impl ActionCatalog {
    pub const CURRENT_FORMAT: i64 = 1;

    /// The editor's catalogue (actions.json).
    pub fn standard() -> &'static ActionCatalog {
        static CATALOG: OnceLock<ActionCatalog> = OnceLock::new();
        CATALOG.get_or_init(|| serde_json::from_str(include_str!("actions.json")).expect("actions.json is the Swift catalogue"))
    }

    /// The title of a category.
    pub fn category_title(&self, category: ActionCategory) -> &str {
        self.categories.iter().find(|c| c.id == category).map_or("", |c| c.title.as_str())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_catalogue_reads_and_its_ids_are_unique() {
        let all = ActionSpec::all();
        assert!(all.len() > 150);
        let ids: std::collections::HashSet<&str> = all.iter().map(|a| a.id.as_str()).collect();
        assert_eq!(ids.len(), all.len());
        assert_eq!(ActionCatalog::standard().format, ActionCatalog::CURRENT_FORMAT);
        assert_eq!(ActionSpec::find("edit.split").unwrap().title, "Split at Playhead");
        // Written back, it is the same document.
        let again: ActionCatalog = serde_json::from_value(serde_json::to_value(ActionCatalog::standard()).unwrap()).unwrap();
        assert_eq!(&again, ActionCatalog::standard());
    }

    #[test]
    fn arguments_are_checked_against_the_parameter() {
        let p = ActionParameter { name: "amount".into(), kind: ActionParameterKind::Number, summary: String::new(),
            minimum: Some(0.0), maximum: Some(1.0), choices: None, default_value: Some(ActionArgument::Number(0.5)), required: false };
        assert!(p.accepts(&ActionArgument::Integer(1)));
        assert!(!p.accepts(&ActionArgument::Number(1.5)));
        assert!(!p.accepts(&ActionArgument::Text("1".into())));
        let a: ActionArgument = serde_json::from_value(json!({"type": "clip", "value": "00000000-0000-0000-0000-000000000001"})).unwrap();
        assert!(a.id().is_some());
        assert_eq!(serde_json::to_value(&a).unwrap()["type"], "id");
        assert_eq!(ActionArgument::Number(2.0).integer(), Some(2));
    }
}
