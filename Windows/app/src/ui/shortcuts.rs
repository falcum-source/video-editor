//! Every command of the editor and its keyboard shortcuts, in one table: the menus show the keys from here, the
//! Keyboard Shortcuts window lists them, and `pressed` turns key presses into commands. The keys are the ones
//! Premiere Pro and DaVinci Resolve use, so hands that know those editors know this one.

use egui::{Event, Key};

/// What the person can ask the editor to do, from a menu, a button, a key or a right-click.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Action {
    // File
    NewProject, OpenProject, Save, Import, Export, CloseProject, Exit,
    // Edit
    Undo, Redo, Delete, RippleDelete, Deselect,
    // Clip
    Split, Speed, DetachAudio, Unlink, Duplicate, AddTransition, AddTitle,
    // Sequence
    AddVideoTrack, AddAudioTrack, AddMarker, NextEdit, PreviousEdit, NextMarker, PreviousMarker,
    MarkIn, MarkOut, ClearInOut, ZoomIn, ZoomOut, ZoomFit,
    // Playback
    PlayPause, ShuttleBack, Stop, ShuttleForward, FrameBack, FrameForward, TenFramesBack, TenFramesForward,
    GoToStart, GoToEnd,
    // Timeline tools
    ToolSelect, ToolRazor, ToolRipple, ToolRoll, ToolSlip, ToolSlide,
    // View
    ToggleProjectPanel, ToggleControlsPanel, TogglePlaybackStats, ResetLayout, FullScreen,
    // Help
    Shortcuts, About,
}

impl Action {
    /// Every action, in menu order.
    pub const ALL: [Action; 55] = {
        use Action::*;
        [NewProject, OpenProject, Save, Import, Export, CloseProject, Exit,
         Undo, Redo, Delete, RippleDelete, Deselect,
         Split, Speed, DetachAudio, Unlink, Duplicate, AddTransition, AddTitle,
         AddVideoTrack, AddAudioTrack, AddMarker, NextEdit, PreviousEdit, NextMarker, PreviousMarker,
         MarkIn, MarkOut, ClearInOut, ZoomIn, ZoomOut, ZoomFit,
         PlayPause, ShuttleBack, Stop, ShuttleForward, FrameBack, FrameForward, TenFramesBack, TenFramesForward,
         GoToStart, GoToEnd,
         ToolSelect, ToolRazor, ToolRipple, ToolRoll, ToolSlip, ToolSlide,
         ToggleProjectPanel, ToggleControlsPanel, TogglePlaybackStats, ResetLayout, FullScreen,
         Shortcuts, About]
    };
}

/// Which keys must be held with a key. Exact: Ctrl+Z is not Ctrl+Shift+Z.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub struct Mods { pub ctrl: bool, pub shift: bool, pub alt: bool }

const NONE: Mods = Mods { ctrl: false, shift: false, alt: false };
const CTRL: Mods = Mods { ctrl: true, shift: false, alt: false };
const SHIFT: Mods = Mods { ctrl: false, shift: true, alt: false };
const CTRL_SHIFT: Mods = Mods { ctrl: true, shift: true, alt: false };

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Shortcut { pub action: Action, pub mods: Mods, pub key: Key }

const fn k(action: Action, mods: Mods, key: Key) -> Shortcut { Shortcut { action, mods, key } }

/// Every shortcut. An action with several lines has several keys; the first is the one menus show.
pub const TABLE: &[Shortcut] = &[
    k(Action::NewProject, CTRL, Key::N),
    k(Action::OpenProject, CTRL, Key::O),
    k(Action::Save, CTRL, Key::S),
    k(Action::Import, CTRL, Key::I),
    k(Action::Export, CTRL, Key::M),
    k(Action::CloseProject, CTRL, Key::W),
    k(Action::Undo, CTRL, Key::Z),
    k(Action::Redo, CTRL_SHIFT, Key::Z),
    k(Action::Redo, CTRL, Key::Y),
    k(Action::Delete, NONE, Key::Delete),
    k(Action::Delete, NONE, Key::Backspace),
    k(Action::RippleDelete, SHIFT, Key::Delete),
    k(Action::RippleDelete, SHIFT, Key::Backspace),
    k(Action::Deselect, CTRL_SHIFT, Key::A),
    k(Action::Split, CTRL, Key::K),
    k(Action::Split, NONE, Key::S),
    k(Action::Speed, CTRL, Key::R),
    k(Action::AddTransition, CTRL, Key::D),
    k(Action::AddTitle, CTRL, Key::T),
    k(Action::AddMarker, NONE, Key::M),
    k(Action::NextEdit, NONE, Key::ArrowDown),
    k(Action::PreviousEdit, NONE, Key::ArrowUp),
    k(Action::NextMarker, SHIFT, Key::M),
    k(Action::PreviousMarker, CTRL_SHIFT, Key::M),
    k(Action::MarkIn, NONE, Key::I),
    k(Action::MarkOut, NONE, Key::O),
    k(Action::ClearInOut, CTRL_SHIFT, Key::X),
    k(Action::ZoomIn, NONE, Key::Equals),
    k(Action::ZoomIn, NONE, Key::Plus),
    k(Action::ZoomOut, NONE, Key::Minus),
    k(Action::ZoomFit, SHIFT, Key::Z),
    k(Action::ZoomFit, NONE, Key::Backslash),
    k(Action::PlayPause, NONE, Key::Space),
    k(Action::ShuttleBack, NONE, Key::J),
    k(Action::Stop, NONE, Key::K),
    k(Action::ShuttleForward, NONE, Key::L),
    k(Action::FrameBack, NONE, Key::ArrowLeft),
    k(Action::FrameForward, NONE, Key::ArrowRight),
    k(Action::TenFramesBack, SHIFT, Key::ArrowLeft),
    k(Action::TenFramesForward, SHIFT, Key::ArrowRight),
    k(Action::GoToStart, NONE, Key::Home),
    k(Action::GoToEnd, NONE, Key::End),
    k(Action::ToolSelect, NONE, Key::V),
    k(Action::ToolRazor, NONE, Key::C),
    k(Action::ToolRipple, NONE, Key::B),
    k(Action::ToolRoll, NONE, Key::N),
    k(Action::ToolSlip, NONE, Key::Y),
    k(Action::ToolSlide, NONE, Key::U),
    k(Action::FullScreen, NONE, Key::F11),
    k(Action::Shortcuts, NONE, Key::F1),
];

impl Action {
    /// The words in menus and in the shortcuts list.
    pub fn title(self) -> &'static str {
        use Action::*;
        match self {
            NewProject => "New project", OpenProject => "Open project…", Save => "Save", Import => "Import media…",
            Export => "Export…", CloseProject => "Close project", Exit => "Exit",
            Undo => "Undo", Redo => "Redo", Delete => "Delete", RippleDelete => "Ripple delete", Deselect => "Deselect all",
            Split => "Split at playhead", Speed => "Speed…", DetachAudio => "Detach audio", Unlink => "Unlink",
            Duplicate => "Duplicate", AddTransition => "Add transition", AddTitle => "Add title",
            AddVideoTrack => "Add video track", AddAudioTrack => "Add audio track", AddMarker => "Add marker",
            NextEdit => "Go to next edit", PreviousEdit => "Go to previous edit", NextMarker => "Go to next marker",
            PreviousMarker => "Go to previous marker", MarkIn => "Mark in", MarkOut => "Mark out", ClearInOut => "Clear in and out",
            ZoomIn => "Zoom in", ZoomOut => "Zoom out", ZoomFit => "Zoom to fit",
            PlayPause => "Play / pause", ShuttleBack => "Step back one second", Stop => "Stop", ShuttleForward => "Play forward",
            FrameBack => "Previous frame", FrameForward => "Next frame", TenFramesBack => "Back ten frames",
            TenFramesForward => "Forward ten frames", GoToStart => "Go to start", GoToEnd => "Go to end",
            ToolSelect => "Selection tool", ToolRazor => "Razor tool", ToolRipple => "Ripple edit tool",
            ToolRoll => "Rolling edit tool", ToolSlip => "Slip tool", ToolSlide => "Slide tool",
            ToggleProjectPanel => "Project and Effects panel", ToggleControlsPanel => "Effect Controls panel",
            TogglePlaybackStats => "Playback statistics", ResetLayout => "Reset layout", FullScreen => "Full screen",
            Shortcuts => "Keyboard shortcuts…", About => "About Destinova Studio",
        }
    }

    /// The group it is listed under in the Keyboard Shortcuts window.
    pub fn group(self) -> &'static str {
        use Action::*;
        match self {
            NewProject | OpenProject | Save | Import | Export | CloseProject | Exit => "File",
            Undo | Redo | Delete | RippleDelete | Deselect => "Edit",
            Split | Speed | DetachAudio | Unlink | Duplicate | AddTransition | AddTitle => "Clip",
            AddVideoTrack | AddAudioTrack | AddMarker | NextEdit | PreviousEdit | NextMarker | PreviousMarker | MarkIn
            | MarkOut | ClearInOut | ZoomIn | ZoomOut | ZoomFit => "Sequence",
            PlayPause | ShuttleBack | Stop | ShuttleForward | FrameBack | FrameForward | TenFramesBack | TenFramesForward
            | GoToStart | GoToEnd => "Playback",
            ToolSelect | ToolRazor | ToolRipple | ToolRoll | ToolSlip | ToolSlide => "Tools",
            ToggleProjectPanel | ToggleControlsPanel | TogglePlaybackStats | ResetLayout | FullScreen => "View",
            Shortcuts | About => "Help",
        }
    }
}

/// The keys of an action as menus show them ("Ctrl+Shift+Z"), the first if it has several; empty if none.
pub fn text(action: Action) -> String {
    if action == Action::Exit { return "Alt+F4".into(); }
    TABLE.iter().find(|s| s.action == action).map(describe).unwrap_or_default()
}

/// Every key of an action, as "S, Ctrl+K".
pub fn all_text(action: Action) -> String {
    if action == Action::Exit { return "Alt+F4".into(); }
    TABLE.iter().filter(|s| s.action == action).map(describe).collect::<Vec<_>>().join(", ")
}

pub fn describe(s: &Shortcut) -> String {
    let mut out = String::new();
    if s.mods.ctrl { out.push_str("Ctrl+"); }
    if s.mods.shift { out.push_str("Shift+"); }
    if s.mods.alt { out.push_str("Alt+"); }
    out.push_str(match s.key {
        Key::ArrowLeft => "Left", Key::ArrowRight => "Right", Key::ArrowUp => "Up", Key::ArrowDown => "Down",
        Key::Equals => "=", Key::Plus => "+", Key::Minus => "-", Key::Backslash => "\\", Key::Delete => "Delete",
        Key::Backspace => "Backspace", Key::Space => "Space", Key::Escape => "Esc",
        other => other.name(),
    });
    out
}

/// The actions the key presses among `events` ask for, in order. None while `typing` (a text field has the
/// keyboard), so letters typed into a name never split clips. Held keys repeat only for moving the playhead.
pub fn pressed(events: &[Event], typing: bool) -> Vec<Shortcut> {
    if typing { return vec![]; }
    let mut out = vec![];
    for e in events {
        let Event::Key { key, pressed: true, repeat, modifiers, .. } = e else { continue };
        let mods = Mods { ctrl: modifiers.ctrl || modifiers.command, shift: modifiers.shift, alt: modifiers.alt };
        if let Some(s) = TABLE.iter().find(|s| s.key == *key && s.mods == mods) {
            let repeats = matches!(s.action, Action::FrameBack | Action::FrameForward | Action::TenFramesBack
                | Action::TenFramesForward | Action::NextEdit | Action::PreviousEdit | Action::ZoomIn | Action::ZoomOut | Action::Undo | Action::Redo);
            if !*repeat || repeats { out.push(*s); }
        }
    }
    out
}

/// Takes the presses of these shortcuts out of the frame's input, so a focused button or the timeline doesn't
/// also act on them.
pub fn consume(ctx: &egui::Context, used: &[Shortcut]) {
    ctx.input_mut(|i| {
        for s in used {
            let mut m = egui::Modifiers::NONE;
            if s.mods.ctrl { m |= egui::Modifiers::COMMAND; }
            if s.mods.shift { m |= egui::Modifiers::SHIFT; }
            if s.mods.alt { m |= egui::Modifiers::ALT; }
            while i.consume_key(m, s.key) {}
        }
    });
}

/// The mouse's part, for the Keyboard Shortcuts window.
pub const MOUSE: &[(&str, &str)] = &[
    ("Ctrl+Wheel", "Zoom the timeline at the mouse"),
    ("Wheel", "Scroll the tracks"),
    ("Shift+Wheel", "Scroll through time"),
    ("Middle drag", "Pan the timeline"),
    ("Alt+drag a clip's end", "Ripple trim with the Selection tool"),
    ("Double-click a clip", "Select it and show its Effect Controls"),
    ("Right-click", "Commands for the clip, track or place clicked"),
    ("Drag a track's bottom edge", "Make the track taller or shorter"),
    ("Drop files on the window", "Import them; on the timeline, at that time"),
];

#[cfg(test)]
mod tests {
    use super::*;

    fn press(key: Key, modifiers: egui::Modifiers) -> Event {
        Event::Key { key, physical_key: None, pressed: true, repeat: false, modifiers }
    }

    #[test]
    fn no_key_does_two_things() {
        for (i, a) in TABLE.iter().enumerate() {
            for b in &TABLE[i + 1..] {
                assert!(!(a.key == b.key && a.mods == b.mods), "{} is both {:?} and {:?}", describe(a), a.action, b.action);
            }
        }
    }

    #[test]
    fn keys_become_actions() {
        let events = [press(Key::Z, egui::Modifiers::COMMAND), press(Key::Z, egui::Modifiers::COMMAND | egui::Modifiers::SHIFT),
            press(Key::Space, egui::Modifiers::NONE), press(Key::Q, egui::Modifiers::NONE)];
        let got: Vec<Action> = pressed(&events, false).iter().map(|s| s.action).collect();
        assert_eq!(got, vec![Action::Undo, Action::Redo, Action::PlayPause]);
        // Shift+M is "next marker", not "add marker".
        let got: Vec<Action> = pressed(&[press(Key::M, egui::Modifiers::SHIFT)], false).iter().map(|s| s.action).collect();
        assert_eq!(got, vec![Action::NextMarker]);
    }

    #[test]
    fn nothing_fires_while_typing() {
        let events = [press(Key::S, egui::Modifiers::NONE), press(Key::Delete, egui::Modifiers::NONE),
            press(Key::Z, egui::Modifiers::COMMAND), press(Key::Space, egui::Modifiers::NONE)];
        assert!(pressed(&events, true).is_empty());
        assert_eq!(pressed(&events, false).len(), 4);
    }

    #[test]
    fn held_keys_repeat_only_where_it_makes_sense() {
        let held = |key| Event::Key { key, physical_key: None, pressed: true, repeat: true, modifiers: egui::Modifiers::NONE };
        assert_eq!(pressed(&[held(Key::ArrowRight)], false).len(), 1);
        assert!(pressed(&[held(Key::S)], false).is_empty());
    }

    #[test]
    fn every_shortcut_is_for_a_listed_action() {
        for s in TABLE { assert!(Action::ALL.contains(&s.action), "{:?}", s.action); }
        for (i, a) in Action::ALL.iter().enumerate() { assert!(!Action::ALL[i + 1..].contains(a), "{a:?} twice"); }
    }

    #[test]
    fn menus_show_the_first_key() {
        assert_eq!(text(Action::Redo), "Ctrl+Shift+Z");
        assert_eq!(all_text(Action::Split), "Ctrl+K, S");
        assert_eq!(text(Action::TenFramesBack), "Shift+Left");
        assert_eq!(text(Action::Exit), "Alt+F4");
        assert_eq!(text(Action::Duplicate), "");
    }
}
