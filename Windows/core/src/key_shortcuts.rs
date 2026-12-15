//! Keyboard shortcuts for the editing actions, as Core/Sources/EditorCore/KeyShortcuts.swift: what a shortcut is,
//! and the user's map of shortcuts with conflict checks. Plain values that save as the iPad's do. On Windows, Command
//! is Ctrl (`KeyModifiers::COMMAND` is the platform's main modifier).

use serde::de::Error as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// The modifier keys held with a key (Swift's OptionSet, saved as its number).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct KeyModifiers(pub u32);

impl KeyModifiers {
    pub const NONE: KeyModifiers = KeyModifiers(0);
    pub const COMMAND: KeyModifiers = KeyModifiers(1 << 0);
    pub const SHIFT: KeyModifiers = KeyModifiers(1 << 1);
    pub const OPTION: KeyModifiers = KeyModifiers(1 << 2);
    pub const CONTROL: KeyModifiers = KeyModifiers(1 << 3);

    pub fn contains(self, other: KeyModifiers) -> bool { self.0 & other.0 == other.0 }
    pub fn union(self, other: KeyModifiers) -> KeyModifiers { KeyModifiers(self.0 | other.0) }

    /// In the order Apple's menus show them: ⌃⌥⇧⌘.
    pub fn symbols(self) -> String {
        let mut s = String::new();
        if self.contains(Self::CONTROL) { s.push('⌃'); }
        if self.contains(Self::OPTION) { s.push('⌥'); }
        if self.contains(Self::SHIFT) { s.push('⇧'); }
        if self.contains(Self::COMMAND) { s.push('⌘'); }
        s
    }
}

impl std::ops::BitOr for KeyModifiers {
    type Output = KeyModifiers;
    fn bitor(self, o: KeyModifiers) -> KeyModifiers { self.union(o) }
}

/// A key that types no character.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum NamedKey {
    LeftArrow, RightArrow, UpArrow, DownArrow, Delete, ForwardDelete, Escape, Space, Return, Tab, Home, End, PageUp, PageDown,
}

impl NamedKey {
    pub const ALL: [NamedKey; 14] = [NamedKey::LeftArrow, NamedKey::RightArrow, NamedKey::UpArrow, NamedKey::DownArrow,
        NamedKey::Delete, NamedKey::ForwardDelete, NamedKey::Escape, NamedKey::Space, NamedKey::Return, NamedKey::Tab,
        NamedKey::Home, NamedKey::End, NamedKey::PageUp, NamedKey::PageDown];

    /// Its name in saved shortcuts.
    pub fn raw(self) -> &'static str {
        match self {
            NamedKey::LeftArrow => "leftArrow", NamedKey::RightArrow => "rightArrow", NamedKey::UpArrow => "upArrow",
            NamedKey::DownArrow => "downArrow", NamedKey::Delete => "delete", NamedKey::ForwardDelete => "forwardDelete",
            NamedKey::Escape => "escape", NamedKey::Space => "space", NamedKey::Return => "return", NamedKey::Tab => "tab",
            NamedKey::Home => "home", NamedKey::End => "end", NamedKey::PageUp => "pageUp", NamedKey::PageDown => "pageDown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<NamedKey> { Self::ALL.into_iter().find(|k| k.raw() == raw) }

    pub fn symbol(self) -> &'static str {
        match self {
            NamedKey::LeftArrow => "←", NamedKey::RightArrow => "→", NamedKey::UpArrow => "↑", NamedKey::DownArrow => "↓",
            NamedKey::Delete => "⌫", NamedKey::ForwardDelete => "⌦", NamedKey::Escape => "⎋", NamedKey::Space => "Space",
            NamedKey::Return => "↩", NamedKey::Tab => "⇥", NamedKey::Home => "↖", NamedKey::End => "↘",
            NamedKey::PageUp => "⇞", NamedKey::PageDown => "⇟",
        }
    }
}

/// Characters typed with Shift on a US keyboard, and their key: a shortcut is about the key, so "+" is Shift and the
/// "=" key.
const SHIFTED: [(char, char); 21] = [
    ('+', '='), ('_', '-'), ('<', ','), ('>', '.'), ('?', '/'), (':', ';'), ('"', '\''), ('{', '['), ('}', ']'), ('|', '\\'),
    ('~', '`'), ('!', '1'), ('@', '2'), ('#', '3'), ('$', '4'), ('%', '5'), ('^', '6'), ('&', '7'), ('*', '8'), ('(', '9'), (')', '0'),
];

/// One key with its modifiers, e.g. ⇧⌘Z. `key` is one lower-case character as on an unshifted US keyboard ("z", "=",
/// ",") or a `NamedKey`'s raw name ("leftArrow"). Built through `new`, so equal shortcuts compare equal.
#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct KeyShortcut {
    key: String,
    modifiers: KeyModifiers,
}

impl KeyShortcut {
    pub fn new(key: &str, modifiers: KeyModifiers) -> KeyShortcut {
        let (key, shifted) = Self::normalize(key);
        KeyShortcut { key, modifiers: if shifted { modifiers.union(KeyModifiers::SHIFT) } else { modifiers } }
    }

    pub fn named(key: NamedKey, modifiers: KeyModifiers) -> KeyShortcut { KeyShortcut { key: key.raw().into(), modifiers } }

    pub fn key(&self) -> &str { &self.key }
    pub fn modifiers(&self) -> KeyModifiers { self.modifiers }
    pub fn named_key(&self) -> Option<NamedKey> { NamedKey::from_raw(&self.key) }

    /// One character or a named key; no empty or several-character keys.
    pub fn is_valid(&self) -> bool { self.named_key().is_some() || self.key.chars().count() == 1 }

    /// As shown in menus and the shortcuts editor: "⇧⌘Z", "⌥←", "Space".
    pub fn display(&self) -> String {
        let name = self.named_key().map(|k| k.symbol().to_string()).unwrap_or_else(|| self.key.to_uppercase());
        self.modifiers.symbols() + &name
    }

    /// A capital letter is Shift and the letter; " " is the space bar.
    fn normalize(key: &str) -> (String, bool) {
        if key == " " { return (NamedKey::Space.raw().into(), false); }
        if NamedKey::from_raw(key).is_some() { return (key.into(), false); }
        let mut chars = key.chars();
        let (Some(c), None) = (chars.next(), chars.next()) else { return (key.into(), false) };
        if let Some(&(_, unshifted)) = SHIFTED.iter().find(|(s, _)| *s == c) { return (unshifted.to_string(), true); }
        let lower = key.to_lowercase();
        let shifted = lower != key;
        (lower, shifted)
    }

    /// Shortcuts the system keeps for itself on iPad (home, app switcher, Spotlight, screenshots, dock): they never
    /// reach the app, so they can't be given to an action. Kept the same here, so a map works on both.
    pub fn reserved() -> [KeyShortcut; 8] {
        let cmd = KeyModifiers::COMMAND;
        [
            KeyShortcut::new("h", cmd), KeyShortcut::new("q", cmd), KeyShortcut::named(NamedKey::Tab, cmd),
            KeyShortcut::named(NamedKey::Space, cmd), KeyShortcut::new("3", cmd | KeyModifiers::SHIFT),
            KeyShortcut::new("4", cmd | KeyModifiers::SHIFT), KeyShortcut::new("5", cmd | KeyModifiers::SHIFT),
            KeyShortcut::new("d", cmd | KeyModifiers::OPTION),
        ]
    }
}

impl std::fmt::Display for KeyShortcut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str(&self.display()) }
}

impl Serialize for KeyShortcut {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        #[derive(Serialize)]
        struct Raw<'a> { key: &'a str, modifiers: KeyModifiers }
        Raw { key: &self.key, modifiers: self.modifiers }.serialize(s)
    }
}
impl<'de> Deserialize<'de> for KeyShortcut {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw { key: String, #[serde(default)] modifiers: KeyModifiers }
        let r = Raw::deserialize(d)?;
        Ok(KeyShortcut::new(&r.key, r.modifiers))
    }
}

/// Why a shortcut couldn't be set.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShortcutError {
    /// No action has this id.
    UnknownAction(String),
    /// Not one key (`KeyShortcut::is_valid`).
    InvalidKey,
    /// The system keeps it (`KeyShortcut::reserved`).
    Reserved,
    /// Other actions have it; set again with `replacing` to take it from them.
    Conflict(Vec<String>),
}

/// The user's shortcuts: the actions' defaults with their changes. Only the changes are saved, so a new default in a
/// later version reaches users who didn't change that action.
#[derive(Clone, Debug)]
pub struct ShortcutMap {
    /// Shortcuts the user gave, by action id.
    custom: HashMap<String, KeyShortcut>,
    /// Actions whose default the user took away.
    cleared: BTreeSet<String>,
    /// The defaults, by action id (not saved).
    defaults: HashMap<String, KeyShortcut>,
    /// The catalogue's order of ids.
    order: Vec<String>,
}

impl PartialEq for ShortcutMap {
    fn eq(&self, o: &Self) -> bool { self.custom == o.custom && self.cleared == o.cleared && self.defaults == o.defaults }
}

impl Default for ShortcutMap {
    fn default() -> Self { ShortcutMap::new(&default_actions()) }
}

/// The catalogue's actions with their default shortcuts (`ACTION_DEFAULTS`).
pub fn default_actions() -> Vec<(String, Option<KeyShortcut>)> {
    ACTION_DEFAULTS.iter()
        .map(|(id, s)| (id.to_string(), s.map(|(key, m)| KeyShortcut::new(key, KeyModifiers(m)))))
        .collect()
}

impl ShortcutMap {
    pub fn new(actions: &[(String, Option<KeyShortcut>)]) -> ShortcutMap {
        let defaults = actions.iter().filter_map(|(id, s)| s.clone().map(|s| (id.clone(), s))).collect();
        ShortcutMap { custom: HashMap::new(), cleared: BTreeSet::new(), defaults, order: actions.iter().map(|(id, _)| id.clone()).collect() }
    }

    pub fn defaults(&self) -> &HashMap<String, KeyShortcut> { &self.defaults }
    pub fn custom(&self) -> &HashMap<String, KeyShortcut> { &self.custom }
    pub fn cleared(&self) -> &BTreeSet<String> { &self.cleared }

    /// Nothing changed from the defaults.
    pub fn is_default(&self) -> bool { self.custom.is_empty() && self.cleared.is_empty() }

    /// The shortcut an action has now (None: none).
    pub fn shortcut(&self, id: &str) -> Option<&KeyShortcut> {
        if self.cleared.contains(id) { return None; }
        self.custom.get(id).or_else(|| self.defaults.get(id))
    }

    /// Every action with a shortcut, by id.
    pub fn bindings(&self) -> HashMap<String, KeyShortcut> {
        self.order.iter().filter_map(|id| self.shortcut(id).map(|s| (id.clone(), s.clone()))).collect()
    }

    /// The action a shortcut runs. Where two have it (a default added later than a user's own choice), the user's own
    /// choice wins, then the earlier action in the catalogue.
    pub fn action(&self, shortcut: &KeyShortcut) -> Option<&str> {
        if let Some(own) = self.order.iter().find(|id| self.custom.get(*id) == Some(shortcut) && !self.cleared.contains(*id)) {
            return Some(own);
        }
        self.order.iter().find(|id| self.shortcut(id) == Some(shortcut)).map(|s| s.as_str())
    }

    /// The other actions that have this shortcut now.
    pub fn actions_using(&self, shortcut: &KeyShortcut, except: Option<&str>) -> Vec<String> {
        self.order.iter().filter(|id| Some(id.as_str()) != except && self.shortcut(id) == Some(shortcut)).cloned().collect()
    }

    /// Shortcuts that more than one action has, with those actions in catalogue order. Empty for the defaults.
    pub fn conflicts(&self) -> BTreeMap<KeyShortcut, Vec<String>> {
        let mut users: BTreeMap<KeyShortcut, Vec<String>> = BTreeMap::new();
        for id in &self.order {
            if let Some(s) = self.shortcut(id) { users.entry(s.clone()).or_default().push(id.clone()); }
        }
        users.retain(|_, ids| ids.len() > 1);
        users
    }

    /// Gives an action a shortcut (None: none). `Conflict` with the actions that have it unless `replacing`; with
    /// `replacing` those actions lose it (as Premiere's shortcut editor does) and their ids are returned.
    pub fn set(&mut self, shortcut: Option<KeyShortcut>, id: &str, replacing: bool) -> Result<Vec<String>, ShortcutError> {
        if !self.order.iter().any(|o| o == id) { return Err(ShortcutError::UnknownAction(id.into())); }
        let Some(shortcut) = shortcut else {
            self.assign(None, id);
            return Ok(vec![]);
        };
        if !shortcut.is_valid() { return Err(ShortcutError::InvalidKey); }
        if KeyShortcut::reserved().contains(&shortcut) { return Err(ShortcutError::Reserved); }
        let others = self.actions_using(&shortcut, Some(id));
        if !others.is_empty() && !replacing { return Err(ShortcutError::Conflict(others)); }
        for other in &others { self.assign(None, other); }
        self.assign(Some(shortcut), id);
        Ok(others)
    }

    /// One action back to its default shortcut. The default may now clash with another action's own choice:
    /// `conflicts` shows it.
    pub fn reset(&mut self, id: &str) {
        self.custom.remove(id);
        self.cleared.remove(id);
    }

    pub fn reset_all(&mut self) {
        self.custom.clear();
        self.cleared.clear();
    }

    fn assign(&mut self, shortcut: Option<KeyShortcut>, id: &str) {
        let standard = self.defaults.get(id);
        if shortcut.as_ref() == standard {
            self.custom.remove(id);
            self.cleared.remove(id);
        } else if let Some(s) = shortcut {
            self.custom.insert(id.into(), s);
            self.cleared.remove(id);
        } else {
            self.custom.remove(id);
            self.cleared.insert(id.into());
        }
    }

    /// The saved form: `{"custom": {id: shortcut}, "cleared": [id]}`.
    pub fn encode(&self) -> serde_json::Value {
        let custom: BTreeMap<&String, &KeyShortcut> = self.custom.iter().collect();
        serde_json::json!({"custom": custom, "cleared": self.cleared})
    }

    /// Reads a saved map against the catalogue's actions. Actions a later version removed are dropped.
    pub fn decode(value: &serde_json::Value, actions: &[(String, Option<KeyShortcut>)]) -> Result<ShortcutMap, serde_json::Error> {
        #[derive(Deserialize)]
        struct Raw { #[serde(default)] custom: HashMap<String, KeyShortcut>, #[serde(default)] cleared: Vec<String> }
        let raw = Raw::deserialize(value).map_err(serde_json::Error::custom)?;
        let mut map = ShortcutMap::new(actions);
        let known: BTreeSet<&String> = map.order.iter().collect();
        map.custom = raw.custom.into_iter().filter(|(id, s)| known.contains(id) && s.is_valid()).collect();
        map.cleared = raw.cleared.into_iter().filter(|id| known.contains(id)).collect();
        Ok(map)
    }
}

/// The editor's actions in catalogue order (ActionList.swift's `ActionSpec.all`): id, and the default shortcut's key
/// and modifiers when it has one.
pub const ACTION_DEFAULTS: &[(&str, Option<(&str, u32)>)] = &[
    ("file.export", Some(("e", 1))),
    ("file.import", Some(("i", 1))),
    ("file.save", Some(("s", 1))),
    ("media.paste", Some(("v", 1))),
    ("media.replaceEverywhere", None),
    ("edit.undo", Some(("z", 1))),
    ("edit.redo", Some(("z", 3))),
    ("edit.split", Some(("k", 1))),
    ("edit.razor", Some(("c", 0))),
    ("edit.delete", Some(("delete", 0))),
    ("edit.rippleDelete", Some(("delete", 2))),
    ("edit.lift", Some((";", 0))),
    ("edit.extract", Some(("'", 0))),
    ("edit.insert", Some((",", 0))),
    ("edit.overwrite", Some((".", 0))),
    ("edit.selectClipAtPlayhead", Some(("d", 0))),
    ("edit.deselect", Some(("a", 3))),
    ("edit.selectAll", Some(("a", 1))),
    ("edit.copy", Some(("c", 1))),
    ("edit.cut", Some(("x", 1))),
    ("edit.paste", None),
    ("edit.pasteInsert", Some(("v", 3))),
    ("edit.pasteAttributes", Some(("v", 5))),
    ("edit.removeAttributes", None),
    ("edit.duplicate", Some(("d", 3))),
    ("edit.group", Some(("g", 1))),
    ("edit.ungroup", Some(("g", 3))),
    ("trim.rippleStartToPlayhead", Some(("q", 0))),
    ("trim.rippleEndToPlayhead", Some(("w", 0))),
    ("trim.rollLeft", Some(("leftArrow", 4))),
    ("trim.rollRight", Some(("rightArrow", 4))),
    ("trim.slipLeft", Some((",", 4))),
    ("trim.slipRight", Some((".", 4))),
    ("trim.slideLeft", Some((",", 6))),
    ("trim.slideRight", Some((".", 6))),
    ("marks.in", Some(("i", 0))),
    ("marks.out", Some(("o", 0))),
    ("marks.clip", Some(("x", 0))),
    ("marks.clearIn", Some(("i", 4))),
    ("marks.clearOut", Some(("o", 4))),
    ("marks.clear", Some(("x", 4))),
    ("marks.goToIn", Some(("i", 2))),
    ("marks.goToOut", Some(("o", 2))),
    ("playback.playPause", Some(("space", 0))),
    ("playback.shuttleBackward", Some(("j", 0))),
    ("playback.stop", Some(("k", 0))),
    ("playback.shuttleForward", Some(("l", 0))),
    ("playback.stepBackward", Some(("leftArrow", 0))),
    ("playback.stepForward", Some(("rightArrow", 0))),
    ("playback.stepBackward5", Some(("leftArrow", 2))),
    ("playback.stepForward5", Some(("rightArrow", 2))),
    ("playback.previousEdit", Some(("upArrow", 0))),
    ("playback.nextEdit", Some(("downArrow", 0))),
    ("playback.goToStart", Some(("home", 0))),
    ("playback.goToEnd", Some(("end", 0))),
    ("playback.goToTime", None),
    ("markers.add", Some(("m", 0))),
    ("markers.next", Some(("m", 2))),
    ("markers.previous", Some(("m", 3))),
    ("markers.remove", Some(("m", 4))),
    ("markers.addSceneMarkers", None),
    ("clip.unlink", Some(("l", 1))),
    ("clip.freezeFrame", None),
    ("clip.stabilize", None),
    ("clip.removeStabilization", None),
    ("clip.blurFaces", None),
    ("clip.autoReframe", None),
    ("clip.resetColor", None),
    ("clip.sceneEditDetection", None),
    ("clip.replaceWithMedia", None),
    ("clip.resetLayout", None),
    ("clip.layout.sideBySide", None),
    ("clip.layout.stacked", None),
    ("clip.layout.threeColumns", None),
    ("clip.layout.threeRows", None),
    ("clip.layout.oneAndTwo", None),
    ("clip.layout.grid", None),
    ("clip.pip.topLeft", None),
    ("clip.pip.topRight", None),
    ("clip.pip.bottomLeft", None),
    ("clip.pip.bottomRight", None),
    ("clip.fit.fit", None),
    ("clip.fit.fill", None),
    ("clip.fit.stretch", None),
    ("clip.fit.original", None),
    ("speed.set", None),
    ("speed.normal", None),
    ("speed.half", None),
    ("speed.double", None),
    ("speed.reverse", None),
    ("speed.clearRamp", None),
    ("speed.ramp.rampUp", None),
    ("speed.ramp.rampDown", None),
    ("speed.ramp.speedUpMiddle", None),
    ("speed.ramp.slowMoHit", None),
    ("effects.preset.hitShake", None),
    ("effects.preset.glitchHit", None),
    ("effects.preset.velocityPunch", None),
    ("effects.preset.flashHit", None),
    ("effects.preset.beatPulse", None),
    ("effects.preset.cinematicBars", None),
    ("effects.preset.vhsTape", None),
    ("effects.preset.fisheyeCam", None),
    ("effects.preset.neonCutout", None),
    ("transitions.default", Some(("d", 1))),
    ("transitions.remove", None),
    ("transitions.crossDissolve", None),
    ("transitions.dipToBlack", None),
    ("transitions.dipToWhite", None),
    ("transitions.wipeLeft", None),
    ("transitions.wipeRight", None),
    ("transitions.zoomIn", None),
    ("transitions.zoomOut", None),
    ("transitions.spin", None),
    ("transitions.glitch", None),
    ("transitions.flash", None),
    ("transitions.lightLeak", None),
    ("transitions.lumaFade", None),
    ("transitions.whipPanLeft", None),
    ("transitions.whipPanRight", None),
    ("transitions.whipPanUp", None),
    ("transitions.whipPanDown", None),
    ("transitions.slideLeft", None),
    ("transitions.slideRight", None),
    ("transitions.slideUp", None),
    ("transitions.slideDown", None),
    ("transitions.pushLeft", None),
    ("transitions.pushRight", None),
    ("transitions.pushUp", None),
    ("transitions.pushDown", None),
    ("text.addTitle", Some(("t", 1))),
    ("text.captions", None),
    ("color.auto", None),
    ("color.resetGrade", None),
    ("audio.normalizeClip", None),
    ("audio.normalizeMix", None),
    ("audio.voiceOver", Some(("r", 3))),
    ("audio.detectBeats", None),
    ("audio.snapToBeats", None),
    ("audio.beatMarkers", None),
    ("audio.cutToBeats", None),
    ("audio.splitAtBeats", None),
    ("audio.syncBySound", None),
    ("audio.removeSilences", None),
    ("tracks.addVideo", None),
    ("tracks.addAudio", None),
    ("sequence.nest", None),
    ("sequence.unnest", None),
    ("sequence.open", None),
    ("sequence.close", None),
    ("sequence.adjustmentLayer", None),
    ("transcript.transcribe", None),
    ("transcript.removeFillers", None),
    ("view.zoomIn", Some(("=", 0))),
    ("view.zoomOut", Some(("-", 0))),
    ("view.zoomToFit", Some(("\\", 0))),
    ("view.commandPalette", Some(("p", 3))),
    ("view.shortcuts", Some(("k", 5))),
];
