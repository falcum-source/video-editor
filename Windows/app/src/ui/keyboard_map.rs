//! The drawn keyboard of the Keyboard Shortcuts window: every key coloured by the kind of command on it (for the
//! modifier keys chosen), click a key to see and change what its combinations do, keys that two commands share shown
//! in red, and a search that lights the keys of the commands it finds.

use super::shortcuts::{self, Action, Binding, Keys, Mods};
use egui::{Color32, Key, Pos2, Rect, Vec2};

/// One key of the drawing, in key widths from the top left. `key` None: a key that is drawn but can't have a command
/// (Esc, Tab, Enter, the modifiers).
#[derive(Clone, Copy, Debug)]
pub struct Cap { pub label: &'static str, pub key: Option<Key>, pub x: f32, pub y: f32, pub w: f32 }

const fn cap(label: &'static str, key: Option<Key>, x: f32, y: f32, w: f32) -> Cap { Cap { label, key, x, y, w } }

/// A US keyboard with the navigation keys and the arrows: 18.5 key widths wide, 6.5 high.
pub fn layout() -> Vec<Cap> {
    let mut out = vec![];
    let k = |l: &'static str, key: Key| Some((l, key));
    // Function row.
    out.push(cap("Esc", None, 0.0, 0.0, 1.0));
    let f = [("F1", Key::F1), ("F2", Key::F2), ("F3", Key::F3), ("F4", Key::F4), ("F5", Key::F5), ("F6", Key::F6), ("F7", Key::F7),
             ("F8", Key::F8), ("F9", Key::F9), ("F10", Key::F10), ("F11", Key::F11), ("F12", Key::F12)];
    for (i, (l, key)) in f.into_iter().enumerate() { out.push(cap(l, Some(key), 2.0 + i as f32 + (i / 4) as f32 * 0.5, 0.0, 1.0)); }
    // Number row.
    let nums = [("`", Key::Backtick), ("1", Key::Num1), ("2", Key::Num2), ("3", Key::Num3), ("4", Key::Num4), ("5", Key::Num5), ("6", Key::Num6),
                ("7", Key::Num7), ("8", Key::Num8), ("9", Key::Num9), ("0", Key::Num0), ("-", Key::Minus), ("=", Key::Equals)];
    for (i, (l, key)) in nums.into_iter().enumerate() { out.push(cap(l, Some(key), i as f32, 1.5, 1.0)); }
    out.push(cap("Backspace", Some(Key::Backspace), 13.0, 1.5, 2.0));
    // Letter rows.
    out.push(cap("Tab", None, 0.0, 2.5, 1.5));
    for (i, (l, key)) in [("Q", Key::Q), ("W", Key::W), ("E", Key::E), ("R", Key::R), ("T", Key::T), ("Y", Key::Y), ("U", Key::U), ("I", Key::I),
                          ("O", Key::O), ("P", Key::P), ("[", Key::OpenBracket), ("]", Key::CloseBracket)].into_iter().enumerate() {
        out.push(cap(l, Some(key), 1.5 + i as f32, 2.5, 1.0));
    }
    out.push(cap("\\", Some(Key::Backslash), 13.5, 2.5, 1.5));
    out.push(cap("Caps", None, 0.0, 3.5, 1.75));
    for (i, (l, key)) in [("A", Key::A), ("S", Key::S), ("D", Key::D), ("F", Key::F), ("G", Key::G), ("H", Key::H), ("J", Key::J), ("K", Key::K),
                          ("L", Key::L), (";", Key::Semicolon), ("'", Key::Quote)].into_iter().enumerate() {
        out.push(cap(l, Some(key), 1.75 + i as f32, 3.5, 1.0));
    }
    out.push(cap("Enter", None, 12.75, 3.5, 2.25));
    out.push(cap("Shift", None, 0.0, 4.5, 2.25));
    for (i, (l, key)) in [("Z", Key::Z), ("X", Key::X), ("C", Key::C), ("V", Key::V), ("B", Key::B), ("N", Key::N), ("M", Key::M), (",", Key::Comma),
                          (".", Key::Period), ("/", Key::Slash)].into_iter().enumerate() {
        out.push(cap(l, Some(key), 2.25 + i as f32, 4.5, 1.0));
    }
    out.push(cap("Shift", None, 12.25, 4.5, 2.75));
    // Bottom row.
    out.push(cap("Ctrl", None, 0.0, 5.5, 1.5));
    out.push(cap("Alt", None, 3.0, 5.5, 1.5));
    out.push(cap("Space", Some(Key::Space), 4.5, 5.5, 6.0));
    out.push(cap("Alt", None, 10.5, 5.5, 1.5));
    out.push(cap("Ctrl", None, 13.5, 5.5, 1.5));
    // Navigation keys and arrows.
    for (l, key, x, y) in [("Ins", Key::Insert, 15.5, 1.5), ("Home", Key::Home, 16.5, 1.5), ("PgUp", Key::PageUp, 17.5, 1.5),
                           ("Del", Key::Delete, 15.5, 2.5), ("End", Key::End, 16.5, 2.5), ("PgDn", Key::PageDown, 17.5, 2.5),
                           ("Up", Key::ArrowUp, 16.5, 4.5), ("Left", Key::ArrowLeft, 15.5, 5.5), ("Down", Key::ArrowDown, 16.5, 5.5), ("Right", Key::ArrowRight, 17.5, 5.5)] {
        out.push(cap(l, k(l, key).map(|x| x.1), x, y, 1.0));
    }
    out
}

pub const WIDTH_UNITS: f32 = 18.5;
pub const HEIGHT_UNITS: f32 = 6.5;

/// The colour of a kind of command (the group it is listed under).
pub fn group_colour(group: &str) -> Color32 {
    match group {
        "File" => Color32::from_rgb(86, 132, 214),
        "Edit" => Color32::from_rgb(214, 120, 80),
        "Clip" => Color32::from_rgb(160, 110, 220),
        "Sequence" => Color32::from_rgb(70, 170, 160),
        "Playback" => Color32::from_rgb(90, 180, 100),
        "Tools" => Color32::from_rgb(220, 180, 60),
        "View" => Color32::from_rgb(120, 160, 200),
        "Window" => Color32::from_rgb(190, 110, 170),
        _ => Color32::from_rgb(140, 150, 165),
    }
}

/// The groups drawn in the legend, in order.
pub const GROUPS: [&str; 8] = ["File", "Edit", "Clip", "Sequence", "Playback", "Tools", "View", "Window"];

/// What is on a key with these modifiers.
pub fn action_on(map: &[Binding], mods: Mods, key: Key) -> Option<Action> { shortcuts::action_of(map, Keys { mods, key }) }

/// Every command on a key, whatever is held with it, with the keys it has.
pub fn on_key(map: &[Binding], key: Key) -> Vec<Binding> { map.iter().filter(|b| b.keys.key == key).copied().collect() }

/// The keys (with modifiers) that two or more commands share. Normally none: assigning takes a key from its owner; a
/// key map file can hold them.
pub fn conflicts(map: &[Binding]) -> Vec<(Keys, Vec<Action>)> {
    let mut out: Vec<(Keys, Vec<Action>)> = vec![];
    for b in map {
        match out.iter_mut().find(|(k, _)| *k == b.keys) {
            Some((_, a)) => if !a.contains(&b.action) { a.push(b.action) },
            None => out.push((b.keys, vec![b.action])),
        }
    }
    out.retain(|(_, a)| a.len() > 1);
    out
}

/// A short name for a command on a key cap: the title without its trailing dots, cut to fit.
pub fn short_title(a: Action, max: usize) -> String {
    let t = a.title().trim_end_matches('…');
    if t.chars().count() <= max { t.to_string() } else { format!("{}…", t.chars().take(max.saturating_sub(1)).collect::<String>().trim_end()) }
}

/// Where a cap is drawn inside `area`, which holds the whole drawing.
pub fn cap_rect(area: Rect, c: &Cap) -> Rect {
    let unit = (area.width() / WIDTH_UNITS).min(area.height() / HEIGHT_UNITS);
    let gap = 2.0;
    Rect::from_min_size(Pos2::new(area.min.x + c.x * unit + gap / 2.0, area.min.y + c.y * unit + gap / 2.0), Vec2::new(c.w * unit - gap, unit - gap))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caps_do_not_overlap_and_stay_inside_the_drawing() {
        let caps = layout();
        let area = Rect::from_min_size(Pos2::ZERO, Vec2::new(WIDTH_UNITS * 40.0, HEIGHT_UNITS * 40.0));
        for (i, a) in caps.iter().enumerate() {
            let r = cap_rect(area, a);
            assert!(area.contains_rect(r.expand(0.5)), "{} sticks out", a.label);
            for b in &caps[i + 1..] { assert!(!r.shrink(1.0).intersects(cap_rect(area, b).shrink(1.0)), "{} overlaps {}", a.label, b.label); }
        }
    }

    #[test]
    fn every_key_a_command_can_have_is_on_the_keyboard_once() {
        let caps = layout();
        for c in caps.iter().filter_map(|c| c.key) { assert_eq!(caps.iter().filter(|x| x.key == Some(c)).count(), 1, "{c:?}"); }
        // Every key the built-in sets use can be found on it (the + key is the = key with Shift on most boards).
        for (name, set) in shortcuts::key_sets() {
            for b in set {
                if b.keys.key == Key::Plus { continue; }
                assert!(caps.iter().any(|c| c.key == Some(b.keys.key)), "{name}: {:?} has no key on the drawing", b.keys.key);
            }
        }
    }

    #[test]
    fn shared_keys_are_found_and_the_built_in_sets_have_none() {
        for (name, set) in shortcuts::key_sets() { assert!(conflicts(&set).is_empty(), "{name}"); }
        let mut map = shortcuts::current();
        let b = map[0];
        map.push(Binding { action: Action::About, keys: b.keys });
        let c = conflicts(&map);
        assert_eq!(c.len(), 1);
        assert!(c[0].1.contains(&Action::About) && c[0].1.contains(&b.action));
    }

    #[test]
    fn every_group_has_its_own_colour_and_titles_are_cut_to_fit() {
        let mut colours: Vec<Color32> = GROUPS.iter().map(|g| group_colour(g)).collect();
        colours.sort_by_key(|c| (c.r(), c.g(), c.b()));
        colours.dedup();
        assert_eq!(colours.len(), GROUPS.len());
        assert_eq!(short_title(Action::Undo, 20), "Undo");
        assert!(short_title(Action::ExportForEditors, 8).chars().count() <= 8);
        assert!(!short_title(Action::Export, 20).ends_with('…') || Action::Export.title().len() > 20);
    }
}
