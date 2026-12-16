//! The shortcut checks of Core/Tests/EditorCoreTests/ActionTests.swift.

use editor_core::key_shortcuts::*;
use std::collections::HashMap;

fn k(key: &str) -> KeyShortcut { KeyShortcut::new(key, KeyModifiers::NONE) }
fn km(key: &str, m: KeyModifiers) -> KeyShortcut { KeyShortcut::new(key, m) }
const CMD: KeyModifiers = KeyModifiers::COMMAND;

#[test]
fn ids_are_unique() {
    let ids: Vec<String> = default_actions().into_iter().map(|(id, _)| id).collect();
    let set: std::collections::HashSet<&String> = ids.iter().collect();
    assert_eq!(set.len(), ids.len());
}

#[test]
fn default_shortcuts_have_no_conflicts() {
    let map = ShortcutMap::default();
    assert!(map.conflicts().is_empty(), "{:?}", map.conflicts());
    let mut seen: HashMap<KeyShortcut, String> = HashMap::new();
    for (id, shortcut) in default_actions() {
        let Some(shortcut) = shortcut else { continue };
        assert!(shortcut.is_valid(), "{id}");
        assert!(!KeyShortcut::reserved().contains(&shortcut), "{id} uses {shortcut}, kept by the system");
        if let Some(other) = seen.get(&shortcut) { panic!("{shortcut} for both {other} and {id}"); }
        seen.insert(shortcut, id);
    }
}

#[test]
fn premiere_like_defaults() {
    let map = ShortcutMap::default();
    assert_eq!(map.action(&k("j")), Some("playback.shuttleBackward"));
    assert_eq!(map.action(&k("k")), Some("playback.stop"));
    assert_eq!(map.action(&k("l")), Some("playback.shuttleForward"));
    assert_eq!(map.action(&k("i")), Some("marks.in"));
    assert_eq!(map.action(&k("o")), Some("marks.out"));
    assert_eq!(map.action(&km("k", CMD)), Some("edit.split"));
    assert_eq!(map.action(&km("z", CMD)), Some("edit.undo"));
    assert_eq!(map.action(&km("Z", CMD)), Some("edit.redo")); // capital: Shift
    assert_eq!(map.action(&KeyShortcut::named(NamedKey::Delete, KeyModifiers::SHIFT)), Some("edit.rippleDelete"));
    assert_eq!(map.action(&k("+")), None); // Shift and "=": not bound
    assert_eq!(map.action(&k("=")), Some("view.zoomIn"));
    assert_eq!(map.action(&k(" ")), Some("playback.playPause"));
    assert_eq!(map.action(&KeyShortcut::named(NamedKey::UpArrow, KeyModifiers::NONE)), Some("playback.previousEdit"));
    assert_eq!(km("z", CMD | KeyModifiers::SHIFT).display(), "⇧⌘Z");
    assert_eq!(KeyShortcut::named(NamedKey::LeftArrow, KeyModifiers::OPTION).display(), "⌥←");
}

#[test]
fn setting_shortcuts_checks_conflicts() {
    let mut map = ShortcutMap::default();
    // Taken by Mark In.
    assert_eq!(map.set(Some(k("i")), "edit.razor", false), Err(ShortcutError::Conflict(vec!["marks.in".into()])));
    assert_eq!(map.shortcut("edit.razor"), Some(&k("c")));
    // Replacing takes it from Mark In.
    assert_eq!(map.set(Some(k("i")), "edit.razor", true), Ok(vec!["marks.in".to_string()]));
    assert_eq!(map.shortcut("edit.razor"), Some(&k("i")));
    assert_eq!(map.shortcut("marks.in"), None);
    assert_eq!(map.action(&k("i")), Some("edit.razor"));
    assert_eq!(map.action(&k("c")), None);
    assert!(map.conflicts().is_empty());

    assert_eq!(map.set(Some(km("h", CMD)), "edit.razor", false), Err(ShortcutError::Reserved));
    assert_eq!(map.set(Some(k("ab")), "edit.razor", false), Err(ShortcutError::InvalidKey));
    assert_eq!(map.set(Some(k("y")), "edit.nothing", false), Err(ShortcutError::UnknownAction("edit.nothing".into())));

    // A shortcut for an action that had none, and removing one.
    map.set(Some(km("f", KeyModifiers::OPTION | KeyModifiers::SHIFT)), "clip.freezeFrame", false).unwrap();
    assert_eq!(map.action(&km("F", KeyModifiers::OPTION)), Some("clip.freezeFrame"));
    map.set(None, "playback.stop", false).unwrap();
    assert_eq!(map.action(&k("k")), None);

    // Back to the defaults.
    map.reset("marks.in");
    assert_eq!(map.shortcut("marks.in"), Some(&k("i")));
    assert_eq!(map.conflicts().get(&k("i")), Some(&vec!["edit.razor".to_string(), "marks.in".to_string()]));
    assert_eq!(map.action(&k("i")), Some("edit.razor")); // the user's own choice wins
    map.reset_all();
    assert!(map.is_default());
    assert_eq!(map, ShortcutMap::default());
    // Setting a default again stores nothing.
    map.set(Some(k("c")), "edit.razor", false).unwrap();
    assert!(map.is_default());
}

#[test]
fn shortcut_map_saves_only_changes() {
    let mut map = ShortcutMap::default();
    map.set(Some(k("b")), "edit.razor", false).unwrap();
    map.set(None, "markers.add", false).unwrap();
    let back = ShortcutMap::decode(&map.encode(), &default_actions()).unwrap();
    assert_eq!(back, map);
    assert_eq!(back.shortcut("edit.razor"), Some(&k("b")));
    assert_eq!(back.shortcut("markers.add"), None);
    assert_eq!(back.shortcut("edit.split"), Some(&km("k", CMD)));
    assert_eq!(map.encode(), serde_json::json!({"custom": {"edit.razor": {"key": "b", "modifiers": 0}}, "cleared": ["markers.add"]}));

    // An action a later version dropped is ignored.
    let old: serde_json::Value =
        serde_json::from_str(r#"{"custom":{"edit.gone":{"key":"g","modifiers":0}},"cleared":["edit.alsoGone"]}"#).unwrap();
    assert!(ShortcutMap::decode(&old, &default_actions()).unwrap().is_default());
}
