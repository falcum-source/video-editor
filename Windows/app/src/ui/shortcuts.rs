//! Every command of the editor and its keyboard shortcuts. The keys are Premiere Pro's default Windows keymap
//! wherever the editor has the command, so hands that know Premiere know this editor. The person can change them
//! in the Keyboard Shortcuts window; their keys are kept in `%APPDATA%\Destinova Studio\shortcuts.json`.
//!
//! The menus, tooltips and the Keyboard Shortcuts window show the keys in use (`text`, `tip`), and `pressed` turns
//! key presses into commands.

use egui::{Event, Key};
use std::path::PathBuf;
use std::sync::{OnceLock, RwLock};

/// What the person can ask the editor to do, from a menu, a button, a key or a right-click.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Action {
    // File
    NewProject, NewSequence, OpenProject, Save, Import, ImportProject, Export, CloseProject, Exit,
    ArchiveProject, Versions, OpenArchive, ExportQueue, ProjectSettings, PlayAround, SoundReview, Caches, ExportFrame, ExportGif, ExportForEditors, ExportChapters,
    // Edit
    Undo, Redo, Cut, Copy, Paste, PasteInsert, Delete, RippleDelete, SelectAll, Deselect, Preferences,
    // Clip
    Split, SplitAll, RippleTrimPrevious, RippleTrimNext, Speed, DetachAudio, Unlink, Duplicate, AddTransition,
    AddAudioTransition, AddTitle, Nest, Unnest, OpenCompound, AddAdjustmentLayer, CreateMulticam,
    DetectBeats, SplitAtScenes, RemoveSilences, SourceShots, Facecam, FindHighlights, AutoDuck, ReduceNoise, RemixMusic, PrepareRemoveBackground, GetCutoutModels,
    // Sequence
    AddVideoTrack, AddAudioTrack, AddMarker, AddChapterMarker, AddRangeMarker, NextEdit, PreviousEdit, NextMarker, PreviousMarker,
    MarkIn, MarkOut, MarkClip, ClearInOut, GoToIn, GoToOut, ClearIn, ClearOut, RemoveMarker, SelectClipAtPlayhead, ToggleClipEnabled, RenameClip, ClearAllMarkers, MarkSelection, NextGap, PreviousGap, ExtendEdit, ReframeSequence, VoiceOver, MatchFrame, ReverseMatchFrame, RevealInBin, TrimMode, NudgeBackFive, NudgeForwardFive, NudgeClipBack, NudgeClipForward, NudgeClipBackFive, NudgeClipForwardFive, CloseGaps, FollowPage, FollowSmooth, FollowNone, Lift, Extract, ZoomIn, ZoomOut, ZoomFit, CloseCompound, RenderInToOut, RenderSelection, RenderAll, DeleteRenderFiles, ToggleSnap, SnapToBeats, RemixTrim, ClearBeats,
    // Playback
    PlayPause, ShuttleBack, Stop, ShuttleForward, FrameBack, FrameForward, FiveFramesBack, FiveFramesForward,
    GoToStart, GoToEnd, AudioScrubbing,
    // Timeline tools
    ToolSelect, ToolRazor, ToolRipple, ToolRoll, ToolSlip, ToolSlide,
    // View
    ToggleProjectPanel, ToggleControlsPanel, TogglePlaybackStats, ResetLayout, FullScreen,
    // Window
    ToggleMixer, ToggleMulticamView, ProgramOutput, ToggleEffectsPanel, ToggleProgramPanel, ToggleTimelinePanel, ToggleColorPanel,
    ToggleScopesPanel, ToggleMarkersPanel, ToggleSourcePanel, ToggleHistoryPanel, MaximizePanel, WorkspaceEditing, WorkspaceColor, WorkspaceAudio,
    WorkspaceEffects, SaveWorkspace, CommandPalette,
    // Help
    Shortcuts, CheckUpdates, About, GettingStarted,
    // Captions, proxies, stabilising, tracking and reversing (analysis_panels.rs)
    AutoCaptions, Stabilize, TrackObject, ReverseClip, ImportSubtitles, ExportSubtitles, ShowCaptions, ShowProxies, ShowTranscript, ShowTemplates, ShowLibrary,
    // The Source monitor's edits and their opposites on the timeline (source_monitor.rs)
    InsertSource, OverwriteSource, MakeSubclip,
    // Clip tools with a window, and groups (clip_tools.rs); media whose file is missing (relink.rs)
    PipLayout, Group, Ungroup, PasteAttributes, RemoveAttributes, ReplaceClip, RelinkMedia, BackgroundRender,
}

impl Action {
    /// Every action, in menu order.
    pub const ALL: [Action; 181] = {
        use Action::*;
        [NewProject, NewSequence, OpenProject, Save, Import, ImportProject, Export, CloseProject, Exit,
         ArchiveProject, Versions, OpenArchive, ExportQueue, ProjectSettings, PlayAround, SoundReview, Caches, ExportFrame, ExportGif, ExportForEditors, ExportChapters,
         Undo, Redo, Cut, Copy, Paste, PasteInsert, Delete, RippleDelete, SelectAll, Deselect, Preferences,
         Split, SplitAll, RippleTrimPrevious, RippleTrimNext, Speed, DetachAudio, Unlink, Duplicate, AddTransition,
         AddAudioTransition, AddTitle, Nest, Unnest, OpenCompound, AddAdjustmentLayer, CreateMulticam,
         DetectBeats, SplitAtScenes, RemoveSilences, SourceShots, Facecam, FindHighlights, AutoDuck, ReduceNoise, RemixMusic, PrepareRemoveBackground, GetCutoutModels,
         AddVideoTrack, AddAudioTrack, AddMarker, AddChapterMarker, AddRangeMarker, NextEdit, PreviousEdit, NextMarker, PreviousMarker,
         MarkIn, MarkOut, MarkClip, ClearInOut, GoToIn, GoToOut, ClearIn, ClearOut, RemoveMarker, SelectClipAtPlayhead, ToggleClipEnabled, RenameClip, ClearAllMarkers, MarkSelection, NextGap, PreviousGap, ExtendEdit, ReframeSequence, VoiceOver, MatchFrame, ReverseMatchFrame, RevealInBin, TrimMode, NudgeBackFive, NudgeForwardFive, NudgeClipBack, NudgeClipForward, NudgeClipBackFive, NudgeClipForwardFive, CloseGaps, FollowPage, FollowSmooth, FollowNone, Lift, Extract, ZoomIn, ZoomOut, ZoomFit, CloseCompound, RenderInToOut, RenderSelection, RenderAll, DeleteRenderFiles, ToggleSnap, SnapToBeats, RemixTrim, ClearBeats,
         PlayPause, ShuttleBack, Stop, ShuttleForward, FrameBack, FrameForward, FiveFramesBack, FiveFramesForward,
         GoToStart, GoToEnd, AudioScrubbing,
         ToolSelect, ToolRazor, ToolRipple, ToolRoll, ToolSlip, ToolSlide,
         ToggleProjectPanel, ToggleControlsPanel, TogglePlaybackStats, ResetLayout, FullScreen,
         ToggleMixer, ToggleMulticamView, ProgramOutput, ToggleEffectsPanel, ToggleProgramPanel, ToggleTimelinePanel, ToggleColorPanel,
         ToggleScopesPanel, ToggleMarkersPanel, ToggleSourcePanel, ToggleHistoryPanel, MaximizePanel, WorkspaceEditing, WorkspaceColor, WorkspaceAudio,
         WorkspaceEffects, SaveWorkspace, CommandPalette,
         Shortcuts, CheckUpdates, About, GettingStarted,
         AutoCaptions, Stabilize, TrackObject, ReverseClip, ImportSubtitles, ExportSubtitles, ShowCaptions, ShowProxies, ShowTranscript, ShowTemplates, ShowLibrary,
         InsertSource, OverwriteSource, MakeSubclip,
         PipLayout, Group, Ungroup, PasteAttributes, RemoveAttributes, ReplaceClip, RelinkMedia, BackgroundRender]
    };

    /// The words in menus and in the shortcuts list.
    pub fn title(self) -> &'static str {
        use Action::*;
        match self {
            NewProject => "New project", NewSequence => "New sequence", OpenProject => "Open project…", Save => "Save", Import => "Import media…",
            ImportProject => "Import project…", Export => "Export…", CloseProject => "Close project", Exit => "Exit",
            ArchiveProject => "Archive project…", Versions => "Versions…", Caches => "Caches…", OpenArchive => "Open archive…",
            ExportFrame => "Export frame…", ExportGif => "Export GIF…",
            ExportQueue => "Export queue…", ProjectSettings => "Project settings…", PlayAround => "Play around playhead", SoundReview => "Sound review…", ExportForEditors => "Export for other editors…", ExportChapters => "Export chapters…",
            Undo => "Undo", Redo => "Redo", Cut => "Cut", Copy => "Copy", Paste => "Paste", PasteInsert => "Paste insert", Delete => "Delete",
            RippleDelete => "Ripple delete", SelectAll => "Select all", Deselect => "Deselect all",
            Split => "Add edit", SplitAll => "Add edit to all tracks", RippleTrimPrevious => "Ripple trim previous edit to playhead",
            RippleTrimNext => "Ripple trim next edit to playhead", Speed => "Speed / duration…", DetachAudio => "Detach audio",
            Unlink => "Unlink", Duplicate => "Duplicate", AddTransition => "Apply video transition",
            AddAudioTransition => "Apply audio transition", AddTitle => "Add title", Nest => "Nest",
            Unnest => "Unnest", OpenCompound => "Open compound clip", AddAdjustmentLayer => "Add adjustment layer",
            CreateMulticam => "Create multicam…", DetectBeats => "Detect beats…", SplitAtScenes => "Split at scene cuts…",
            RemoveSilences => "Remove silences…", SourceShots => "Source shots…", Facecam => "Facecam…", FindHighlights => "Find highlights…", AutoDuck => "Auto duck…", ReduceNoise => "Reduce noise…", RemixMusic => "Remix music…", PrepareRemoveBackground => "Remove background (cutout)…", GetCutoutModels => "Get the cutout models…", CloseCompound => "Back to the outer timeline", Preferences => "Preferences…", ToggleSnap => "Snap", AudioScrubbing => "Audio scrubbing", SnapToBeats => "Snap to beats", RemixTrim => "Remix when trimming music", ClearBeats => "Clear beats",
            ToggleMixer => "Audio Track Mixer", ToggleMulticamView => "Multi-camera view", ProgramOutput => "Show program on second display…",
            ToggleEffectsPanel => "Effects", ToggleProgramPanel => "Program monitor", ToggleTimelinePanel => "Timeline",
            ToggleColorPanel => "Color", ToggleScopesPanel => "Scopes", ToggleMarkersPanel => "Markers", ToggleSourcePanel => "Source monitor", ToggleHistoryPanel => "History", CommandPalette => "Find a command…", MaximizePanel => "Maximise panel under the mouse",
            WorkspaceEditing => "Editing", WorkspaceColor => "Color", WorkspaceAudio => "Audio", WorkspaceEffects => "Effects",
            SaveWorkspace => "Save as new workspace…",
            AddVideoTrack => "Add video track", AddAudioTrack => "Add audio track", AddMarker => "Add marker", AddChapterMarker => "Add chapter marker", AddRangeMarker => "Add marker from in to out",
            NextEdit => "Go to next edit", PreviousEdit => "Go to previous edit", NextMarker => "Go to next marker",
            PreviousMarker => "Go to previous marker", MarkIn => "Mark in", MarkOut => "Mark out", MarkClip => "Mark clip", ReframeSequence => "Auto reframe sequence…", VoiceOver => "Record voice-over", MatchFrame => "Match frame", ReverseMatchFrame => "Reverse match frame", RevealInBin => "Reveal in Project panel", TrimMode => "Trim mode", NudgeBackFive => "Nudge edit back five frames", NudgeForwardFive => "Nudge edit forward five frames", NudgeClipBack => "Nudge clip back one frame", NudgeClipForward => "Nudge clip forward one frame", NudgeClipBackFive => "Nudge clip back five frames", NudgeClipForwardFive => "Nudge clip forward five frames", CloseGaps => "Close gaps", FollowPage => "Page scroll", FollowSmooth => "Smooth scroll", FollowNone => "No scroll", Lift => "Lift", Extract => "Extract", ClearInOut => "Clear in and out", GoToIn => "Go to in", GoToOut => "Go to out", ClearIn => "Clear in", ClearOut => "Clear out",
            RemoveMarker => "Delete marker at playhead", SelectClipAtPlayhead => "Select clip at playhead",
            ToggleClipEnabled => "Enable / disable clip", RenameClip => "Rename clip…", ClearAllMarkers => "Clear all markers", MarkSelection => "Mark selection", NextGap => "Go to next gap",
            PreviousGap => "Go to previous gap", ExtendEdit => "Extend selected edit to playhead",
            ZoomIn => "Zoom in", ZoomOut => "Zoom out", ZoomFit => "Zoom to sequence",
            RenderInToOut => "Render in to out", RenderSelection => "Render selection", RenderAll => "Render all", DeleteRenderFiles => "Delete render files",
            PlayPause => "Play / stop", ShuttleBack => "Shuttle left", Stop => "Shuttle stop", ShuttleForward => "Shuttle right",
            FrameBack => "Step back one frame", FrameForward => "Step forward one frame", FiveFramesBack => "Step back five frames",
            FiveFramesForward => "Step forward five frames", GoToStart => "Go to start", GoToEnd => "Go to end",
            ToolSelect => "Selection tool", ToolRazor => "Razor tool", ToolRipple => "Ripple edit tool",
            ToolRoll => "Rolling edit tool", ToolSlip => "Slip tool", ToolSlide => "Slide tool",
            ToggleProjectPanel => "Project", ToggleControlsPanel => "Effect Controls",
            TogglePlaybackStats => "Playback statistics", ResetLayout => "Reset to saved layout", FullScreen => "Full screen",
            Shortcuts => "Keyboard shortcuts…", CheckUpdates => "Check for updates…", About => "About Destinova Studio", GettingStarted => "Getting started",
            AutoCaptions => "Auto captions…", Stabilize => "Stabilise…", TrackObject => "Track an object…",
            ReverseClip => "Reverse clip", ImportSubtitles => "Import subtitles…", ExportSubtitles => "Export subtitles…",
            ShowCaptions => "Captions", ShowProxies => "Proxies", ShowTranscript => "Transcript", ShowTemplates => "Templates", ShowLibrary => "Library",
            InsertSource => "Insert from source", OverwriteSource => "Overwrite from source", MakeSubclip => "Make subclip from source in to out",
            PipLayout => "Picture in picture…", Group => "Group", Ungroup => "Ungroup", PasteAttributes => "Paste attributes…",
            RemoveAttributes => "Remove attributes…", ReplaceClip => "Replace with clip…", RelinkMedia => "Relink media…",
            BackgroundRender => "Render in background",
        }
    }

    /// The group it is listed under in the Keyboard Shortcuts window.
    pub fn group(self) -> &'static str {
        use Action::*;
        match self {
            NewProject | NewSequence | OpenProject | Save | Import | ImportProject | Export | CloseProject | Exit | ArchiveProject
            | Versions | Caches | OpenArchive | ExportQueue | ProjectSettings | ExportFrame | ExportGif | ExportForEditors | ExportChapters => "File",
            Undo | Redo | Cut | Copy | Paste | PasteInsert | Delete | RippleDelete | SelectAll | Deselect | Preferences => "Edit",
            Split | SplitAll | RippleTrimPrevious | RippleTrimNext | Speed | DetachAudio | Unlink | Duplicate
            | AddTransition | AddAudioTransition | AddTitle | Nest | Unnest | OpenCompound | AddAdjustmentLayer
            | CreateMulticam | DetectBeats | SplitAtScenes | RemoveSilences | SoundReview | SourceShots | Facecam | FindHighlights | AutoDuck | ReduceNoise | RemixMusic | PrepareRemoveBackground | GetCutoutModels => "Clip",
            AddVideoTrack | AddAudioTrack | AddMarker | AddChapterMarker | AddRangeMarker | NextEdit | PreviousEdit | NextMarker | PreviousMarker | MarkIn
            | MarkOut | MarkClip | Lift | Extract | ClearInOut | GoToIn | GoToOut | ClearIn | ClearOut | RemoveMarker | SelectClipAtPlayhead | ToggleClipEnabled | RenameClip | ClearAllMarkers | MarkSelection | NextGap | PreviousGap | ExtendEdit | ZoomIn | ZoomOut | ZoomFit | CloseCompound | RenderInToOut | RenderSelection | RenderAll
            | DeleteRenderFiles | ToggleSnap | SnapToBeats | RemixTrim | ClearBeats | ReframeSequence | VoiceOver | MatchFrame | ReverseMatchFrame | RevealInBin | TrimMode | NudgeBackFive | NudgeForwardFive | NudgeClipBack | NudgeClipForward | NudgeClipBackFive | NudgeClipForwardFive | CloseGaps
            | FollowPage | FollowSmooth | FollowNone => "Sequence",
            PlayAround | PlayPause | ShuttleBack | Stop | ShuttleForward | FrameBack | FrameForward | FiveFramesBack | FiveFramesForward
            | GoToStart | GoToEnd | AudioScrubbing => "Playback",
            ToolSelect | ToolRazor | ToolRipple | ToolRoll | ToolSlip | ToolSlide => "Tools",
            TogglePlaybackStats | FullScreen => "View",
            ToggleProjectPanel | ToggleControlsPanel | ResetLayout | ToggleMixer | ToggleMulticamView | ProgramOutput | ToggleEffectsPanel
            | ToggleProgramPanel | ToggleTimelinePanel | ToggleColorPanel | ToggleScopesPanel | ToggleMarkersPanel | ToggleSourcePanel | ToggleHistoryPanel | CommandPalette | MaximizePanel
            | WorkspaceEditing | WorkspaceColor | WorkspaceAudio | WorkspaceEffects | SaveWorkspace => "Window",
            Shortcuts | CheckUpdates | About | GettingStarted => "Help",
            ImportSubtitles | ExportSubtitles => "File",
            AutoCaptions | Stabilize | TrackObject | ReverseClip => "Clip",
            ShowCaptions | ShowProxies | ShowTranscript | ShowTemplates | ShowLibrary => "Window",
            InsertSource | OverwriteSource | MakeSubclip => "Clip",
            PipLayout | Group | Ungroup | ReplaceClip => "Clip",
            PasteAttributes | RemoveAttributes => "Edit",
            RelinkMedia => "File",
            BackgroundRender => "Sequence",
        }
    }

    /// Its name in the shortcuts file (the Rust name, which stays the same when the words change).
    fn file_name(self) -> String { format!("{self:?}") }

    /// Held down, it acts again and again (moving the playhead, zooming, undoing); others act once per press.
    fn repeats(self) -> bool {
        use Action::*;
        matches!(self, NudgeClipBack | NudgeClipForward | NudgeClipBackFive | NudgeClipForwardFive | FrameBack | FrameForward | FiveFramesBack | FiveFramesForward | NextEdit | PreviousEdit | ZoomIn
            | ZoomOut | Undo | Redo | NextMarker | PreviousMarker)
    }
}

/// Which keys must be held with a key. Exact: Ctrl+Z is not Ctrl+Shift+Z.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub struct Mods { pub ctrl: bool, pub shift: bool, pub alt: bool }

const NONE: Mods = Mods { ctrl: false, shift: false, alt: false };
const CTRL: Mods = Mods { ctrl: true, shift: false, alt: false };
const SHIFT: Mods = Mods { ctrl: false, shift: true, alt: false };
const CTRL_SHIFT: Mods = Mods { ctrl: true, shift: true, alt: false };
const CTRL_ALT: Mods = Mods { ctrl: true, shift: false, alt: true };
const ALT: Mods = Mods { ctrl: false, shift: false, alt: true };
const ALT_SHIFT: Mods = Mods { ctrl: false, shift: true, alt: true };

impl Mods {
    pub fn of(m: &egui::Modifiers) -> Mods { Mods { ctrl: m.ctrl || m.command, shift: m.shift, alt: m.alt } }
}

/// A key with the keys held with it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Keys { pub mods: Mods, pub key: Key }

impl Keys {
    /// As menus show it: "Ctrl+Shift+Z".
    pub fn text(&self) -> String {
        let mut out = String::new();
        if self.mods.ctrl { out.push_str("Ctrl+"); }
        if self.mods.alt { out.push_str("Alt+"); }
        if self.mods.shift { out.push_str("Shift+"); }
        out.push_str(key_name(self.key));
        out
    }

    /// Reads `text`'s words back ("Ctrl+Shift+Z", "Shift+Left", "\\"); None for anything else.
    pub fn parse(text: &str) -> Option<Keys> {
        let mut mods = NONE;
        let mut rest = text.trim();
        loop {
            if let Some(r) = rest.strip_prefix("Ctrl+") { mods.ctrl = true; rest = r; }
            else if let Some(r) = rest.strip_prefix("Alt+") { mods.alt = true; rest = r; }
            else if let Some(r) = rest.strip_prefix("Shift+") { mods.shift = true; rest = r; }
            else { break; }
        }
        let key = KEY_NAMES.iter().find(|(_, n)| *n == rest).map(|(k, _)| *k).or_else(|| Key::from_name(rest))?;
        Some(Keys { mods, key })
    }
}

const KEY_NAMES: &[(Key, &str)] = &[
    (Key::ArrowLeft, "Left"), (Key::ArrowRight, "Right"), (Key::ArrowUp, "Up"), (Key::ArrowDown, "Down"),
    (Key::Equals, "="), (Key::Plus, "+"), (Key::Minus, "-"), (Key::Backslash, "\\"), (Key::Delete, "Delete"),
    (Key::Backspace, "Backspace"), (Key::Space, "Space"), (Key::Escape, "Esc"), (Key::Comma, ","), (Key::Period, "."),
    (Key::Semicolon, ";"), (Key::Quote, "'"), (Key::OpenBracket, "["), (Key::CloseBracket, "]"), (Key::Slash, "/"),
    (Key::Backtick, "`"), (Key::PageUp, "Page Up"), (Key::PageDown, "Page Down"),
];

fn key_name(key: Key) -> &'static str {
    KEY_NAMES.iter().find(|(k, _)| *k == key).map(|(_, n)| *n).unwrap_or_else(|| key.name())
}

/// A key's name as the drawing and the lists show it ("Left", "=", "Z").
pub fn key_label(key: Key) -> &'static str { key_name(key) }

/// Keys the person may give a command: not Esc, Tab or Enter on their own, which close windows and move between
/// controls.
pub fn assignable(keys: Keys) -> bool { !(matches!(keys.key, Key::Escape | Key::Tab | Key::Enter) && keys.mods == NONE) }

/// One key for one action. An action can have several; the first is the one menus show.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Binding { pub action: Action, pub keys: Keys }

const fn k(action: Action, mods: Mods, key: Key) -> Binding { Binding { action, keys: Keys { mods, key } } }

/// Premiere Pro's default keys (Windows), for the commands this editor has. A few have a second key Windows
/// users expect (Ctrl+Y, Backspace, the + key). Not Premiere's: Ctrl+T (add title) and F11 (full screen).
pub const PREMIERE: &[Binding] = &[
    k(Action::NewProject, CTRL_ALT, Key::N),
    // Premiere: Ctrl+N is a new sequence (a new project is Ctrl+Alt+N).
    k(Action::NewSequence, CTRL, Key::N),
    k(Action::OpenProject, CTRL, Key::O),
    k(Action::Save, CTRL, Key::S),
    k(Action::Import, CTRL, Key::I),
    k(Action::Export, CTRL, Key::M),
    k(Action::CloseProject, CTRL_SHIFT, Key::W),
    k(Action::Exit, CTRL, Key::Q),
    k(Action::Undo, CTRL, Key::Z),
    k(Action::Redo, CTRL_SHIFT, Key::Z),
    k(Action::Redo, CTRL, Key::Y),
    k(Action::Cut, CTRL, Key::X),
    k(Action::Copy, CTRL, Key::C),
    k(Action::Paste, CTRL, Key::V),
    k(Action::PasteAttributes, CTRL_ALT, Key::V),
    k(Action::Group, CTRL, Key::G),
    k(Action::Ungroup, CTRL_SHIFT, Key::G),
    k(Action::Delete, NONE, Key::Delete),
    k(Action::Delete, NONE, Key::Backspace),
    k(Action::RippleDelete, SHIFT, Key::Delete),
    k(Action::RippleDelete, SHIFT, Key::Backspace),
    k(Action::SelectAll, CTRL, Key::A),
    k(Action::Deselect, CTRL_SHIFT, Key::A),
    k(Action::Preferences, CTRL, Key::Comma),
    k(Action::Split, CTRL, Key::K),
    k(Action::SplitAll, CTRL_SHIFT, Key::K),
    k(Action::RippleTrimPrevious, NONE, Key::Q),
    k(Action::RippleTrimNext, NONE, Key::W),
    k(Action::Speed, CTRL, Key::R),
    k(Action::Unlink, CTRL, Key::L),
    k(Action::AddTransition, CTRL, Key::D),
    k(Action::AddAudioTransition, CTRL_SHIFT, Key::D),
    k(Action::AddTitle, CTRL, Key::T),
    k(Action::AddMarker, NONE, Key::M),
    k(Action::NextEdit, NONE, Key::ArrowDown),
    k(Action::PreviousEdit, NONE, Key::ArrowUp),
    k(Action::NextMarker, SHIFT, Key::M),
    k(Action::PreviousMarker, CTRL_SHIFT, Key::M),
    k(Action::MarkIn, NONE, Key::I),
    k(Action::MarkOut, NONE, Key::O),
    k(Action::ClearInOut, CTRL_SHIFT, Key::X),
    k(Action::GoToIn, SHIFT, Key::I),
    k(Action::GoToOut, SHIFT, Key::O),
    k(Action::ClearIn, CTRL_SHIFT, Key::I),
    k(Action::ClearOut, CTRL_SHIFT, Key::O),
    k(Action::RemoveMarker, ALT, Key::M),
    k(Action::SelectClipAtPlayhead, NONE, Key::D),
    k(Action::PasteInsert, CTRL_SHIFT, Key::V),
    k(Action::ToggleClipEnabled, SHIFT, Key::E),
    k(Action::RenameClip, NONE, Key::F2),
    k(Action::MarkSelection, NONE, Key::Slash),
    k(Action::ExtendEdit, NONE, Key::E),
    k(Action::NextGap, SHIFT, Key::Quote),
    k(Action::PreviousGap, SHIFT, Key::Semicolon),
    k(Action::ClearAllMarkers, CTRL_ALT, Key::M),
    k(Action::TrimMode, NONE, Key::T),
    k(Action::VoiceOver, SHIFT, Key::R),
    k(Action::Duplicate, CTRL_ALT, Key::D),
    k(Action::MatchFrame, NONE, Key::F),
    k(Action::ReverseMatchFrame, SHIFT, Key::F),
    // Premiere: Alt+arrows nudge the selected clips a frame, with Shift five.
    k(Action::NudgeClipBack, ALT, Key::ArrowLeft),
    k(Action::NudgeClipForward, ALT, Key::ArrowRight),
    k(Action::NudgeClipBackFive, ALT_SHIFT, Key::ArrowLeft),
    k(Action::NudgeClipForwardFive, ALT_SHIFT, Key::ArrowRight),
    // Premiere: Ctrl+U makes a subclip of the Source monitor's marked part.
    k(Action::MakeSubclip, CTRL, Key::U),
    k(Action::NudgeBackFive, SHIFT, Key::Comma),
    k(Action::NudgeForwardFive, SHIFT, Key::Period),
    k(Action::InsertSource, NONE, Key::Comma),
    k(Action::OverwriteSource, NONE, Key::Period),
    k(Action::MarkClip, NONE, Key::X),
    k(Action::Lift, NONE, Key::Semicolon),
    k(Action::Extract, NONE, Key::Quote),
    k(Action::ZoomIn, NONE, Key::Equals),
    k(Action::ZoomIn, NONE, Key::Plus),
    k(Action::ZoomOut, NONE, Key::Minus),
    k(Action::ZoomFit, NONE, Key::Backslash),
    k(Action::PlayPause, NONE, Key::Space),
    k(Action::ShuttleBack, NONE, Key::J),
    k(Action::Stop, NONE, Key::K),
    k(Action::ShuttleForward, NONE, Key::L),
    k(Action::FrameBack, NONE, Key::ArrowLeft),
    k(Action::FrameForward, NONE, Key::ArrowRight),
    k(Action::FiveFramesBack, SHIFT, Key::ArrowLeft),
    k(Action::FiveFramesForward, SHIFT, Key::ArrowRight),
    k(Action::GoToStart, NONE, Key::Home),
    k(Action::GoToEnd, NONE, Key::End),
    k(Action::ToolSelect, NONE, Key::V),
    k(Action::ToolRazor, NONE, Key::C),
    k(Action::ToolRipple, NONE, Key::B),
    k(Action::ToolRoll, NONE, Key::N),
    k(Action::ToolSlip, NONE, Key::Y),
    k(Action::ToolSlide, NONE, Key::U),
    k(Action::FullScreen, NONE, Key::F11),
    // Premiere's panel keys (Shift+8/9 have no panel here), its workspace keys and
    // ` to maximise the panel under the mouse.
    k(Action::ToggleProjectPanel, SHIFT, Key::Num1),
    k(Action::ToggleSourcePanel, SHIFT, Key::Num2),
    k(Action::ToggleTimelinePanel, SHIFT, Key::Num3),
    k(Action::ToggleProgramPanel, SHIFT, Key::Num4),
    k(Action::ToggleControlsPanel, SHIFT, Key::Num5),
    k(Action::ToggleMixer, SHIFT, Key::Num6),
    k(Action::ToggleEffectsPanel, SHIFT, Key::Num7),
    k(Action::MaximizePanel, NONE, Key::Backtick),
    k(Action::CommandPalette, CTRL_SHIFT, Key::P),
    k(Action::CommandPalette, CTRL, Key::Space),
    k(Action::WorkspaceEditing, ALT_SHIFT, Key::Num1),
    k(Action::WorkspaceColor, ALT_SHIFT, Key::Num2),
    k(Action::WorkspaceAudio, ALT_SHIFT, Key::Num3),
    k(Action::WorkspaceEffects, ALT_SHIFT, Key::Num4),
    k(Action::Shortcuts, CTRL_ALT, Key::K),
];

/// Final Cut Pro's keys (Command as Ctrl) for the commands this editor has, where they differ from Premiere's; the
/// rest stay Premiere's. For hands that know Final Cut.
const FINAL_CUT_KEYS: &[Binding] = &[
    k(Action::Split, CTRL, Key::B),
    k(Action::SplitAll, CTRL_SHIFT, Key::B),
    k(Action::ToolSelect, NONE, Key::A),
    k(Action::ToolRazor, NONE, Key::B),
    k(Action::ToolRipple, NONE, Key::T),
    k(Action::ToolRoll, NONE, Key::R),
    k(Action::ClearInOut, ALT, Key::X),
    k(Action::NextMarker, CTRL, Key::Quote),
    k(Action::PreviousMarker, CTRL, Key::Semicolon),
    k(Action::NextEdit, NONE, Key::Quote),
    k(Action::PreviousEdit, NONE, Key::Semicolon),
    k(Action::ZoomIn, CTRL, Key::Equals),
    k(Action::ZoomOut, CTRL, Key::Minus),
    k(Action::ZoomFit, SHIFT, Key::Z),
    k(Action::AddTransition, CTRL, Key::T),
    k(Action::AddTitle, CTRL_ALT, Key::T),
    k(Action::Export, CTRL, Key::E),
    k(Action::NewProject, CTRL, Key::N),
    k(Action::DetachAudio, CTRL_SHIFT, Key::S),
    k(Action::FullScreen, CTRL_SHIFT, Key::F),
    k(Action::FiveFramesBack, SHIFT, Key::ArrowLeft),
    k(Action::FiveFramesForward, SHIFT, Key::ArrowRight),
];

/// Final Cut Pro's keys where it has them, Premiere's for the rest: every Final Cut key, and each Premiere key
/// whose command Final Cut doesn't name and whose keys Final Cut doesn't use.
pub fn final_cut() -> Vec<Binding> {
    let mut out: Vec<Binding> = PREMIERE.iter().copied()
        .filter(|b| !FINAL_CUT_KEYS.iter().any(|f| f.action == b.action || f.keys == b.keys)).collect();
    out.extend_from_slice(FINAL_CUT_KEYS);
    out
}

/// DaVinci Resolve's keys (Edit page, Windows) for the commands this editor has, where they differ from Premiere's;
/// the rest stay Premiere's. For hands that know Resolve.
const DAVINCI_KEYS: &[Binding] = &[
    k(Action::Undo, CTRL, Key::Z),
    k(Action::Redo, CTRL_SHIFT, Key::Z),
    k(Action::Split, CTRL, Key::Backslash),
    k(Action::ToolSelect, NONE, Key::A),
    k(Action::ToolRazor, NONE, Key::B),
    k(Action::ToolRipple, NONE, Key::T),
    k(Action::Delete, NONE, Key::Backspace),
    k(Action::RippleDelete, SHIFT, Key::Delete),
    k(Action::MarkIn, NONE, Key::I),
    k(Action::MarkOut, NONE, Key::O),
    k(Action::GoToIn, SHIFT, Key::I),
    k(Action::GoToOut, SHIFT, Key::O),
    k(Action::ClearInOut, ALT, Key::X),
    k(Action::AddMarker, NONE, Key::M),
    k(Action::NextMarker, SHIFT, Key::ArrowDown),
    k(Action::PreviousMarker, SHIFT, Key::ArrowUp),
    k(Action::NextEdit, NONE, Key::ArrowDown),
    k(Action::PreviousEdit, NONE, Key::ArrowUp),
    k(Action::InsertSource, NONE, Key::F9),
    k(Action::OverwriteSource, NONE, Key::F10),
    k(Action::MatchFrame, NONE, Key::F),
    k(Action::ZoomIn, CTRL, Key::Equals),
    k(Action::ZoomOut, CTRL, Key::Minus),
    k(Action::ZoomFit, SHIFT, Key::Z),
    k(Action::ToggleSnap, NONE, Key::N),
    k(Action::Speed, CTRL, Key::R),
    k(Action::AddTransition, CTRL, Key::T),
    k(Action::Unlink, CTRL_ALT, Key::L),
    k(Action::FullScreen, CTRL, Key::F),
];

/// DaVinci Resolve's keys where it has them, Premiere's for the rest (as `final_cut`).
pub fn davinci_resolve() -> Vec<Binding> {
    let mut out: Vec<Binding> = PREMIERE.iter().copied()
        .filter(|b| !DAVINCI_KEYS.iter().any(|f| f.action == b.action || f.keys == b.keys)).collect();
    out.extend_from_slice(DAVINCI_KEYS);
    out
}

/// The ready-made key sets the Keyboard Shortcuts window offers.
/// The first is what the app starts with (it began from Premiere Pro's keys, so the two are the same until you
/// change one of them).
pub fn key_sets() -> [(&'static str, Vec<Binding>); 4] {
    [("Destinova default", PREMIERE.to_vec()), ("Premiere Pro", PREMIERE.to_vec()), ("Final Cut Pro", final_cut()),
     ("DaVinci Resolve", davinci_resolve())]
}

// MARK: The keys in use

fn cell() -> &'static RwLock<Vec<Binding>> {
    static CURRENT: OnceLock<RwLock<Vec<Binding>>> = OnceLock::new();
    CURRENT.get_or_init(|| RwLock::new(PREMIERE.to_vec()))
}

/// The keys in use now.
pub fn current() -> Vec<Binding> { cell().read().map(|m| m.clone()).unwrap_or_else(|_| PREMIERE.to_vec()) }

/// Uses these keys from now on (not saved: see `save`).
pub fn install(map: Vec<Binding>) {
    if let Ok(mut m) = cell().write() { *m = map; }
}

/// Reads the person's keys at start-up; Premiere's when there are none.
pub fn load_saved() {
    let map = file().and_then(|f| std::fs::read_to_string(f).ok()).and_then(|t| from_json(&t)).unwrap_or_else(|| PREMIERE.to_vec());
    install(map);
}

/// Writes the keys in use to the shortcuts file.
pub fn save() -> Result<(), String> {
    let Some(path) = file() else { return Err("Windows names no settings folder.".into()) };
    if let Some(dir) = path.parent() { std::fs::create_dir_all(dir).map_err(|e| e.to_string())?; }
    std::fs::write(&path, to_json(&current())).map_err(|e| format!("Couldn't save the shortcuts: {e}"))
}

fn file() -> Option<PathBuf> { dirs::config_dir().map(|d| d.join("Destinova Studio").join("shortcuts.json")) }

/// The file's words: every action with its keys (an empty list when the person took them all away), so actions
/// added in later versions, missing from older files, get their default keys.
pub fn to_json(map: &[Binding]) -> String {
    let mut out = serde_json::Map::new();
    for a in Action::ALL {
        let keys: Vec<serde_json::Value> = map.iter().filter(|b| b.action == a).map(|b| b.keys.text().into()).collect();
        out.insert(a.file_name(), keys.into());
    }
    let doc = serde_json::json!({ "format": 1, "keys": out });
    serde_json::to_string_pretty(&doc).unwrap_or_default()
}

/// Reads `to_json`'s words. Keys it can't read, or that another action already has, are left out.
pub fn from_json(text: &str) -> Option<Vec<Binding>> {
    let doc: serde_json::Value = serde_json::from_str(text).ok()?;
    let keys = doc.get("keys")?.as_object()?;
    let mut out: Vec<Binding> = vec![];
    let mut add = |b: Binding| if !out.iter().any(|o| o.keys == b.keys) { out.push(b) };
    for a in Action::ALL {
        match keys.get(&a.file_name()).and_then(|v| v.as_array()) {
            Some(list) => {
                for keys in list.iter().filter_map(|v| v.as_str()).filter_map(Keys::parse).filter(|k| assignable(*k)) {
                    add(Binding { action: a, keys });
                }
            }
            None => PREMIERE.iter().filter(|b| b.action == a).for_each(|b| add(*b)),
        }
    }
    Some(out)
}

/// The action that has these keys, if any.
pub fn action_of(map: &[Binding], keys: Keys) -> Option<Action> { map.iter().find(|b| b.keys == keys).map(|b| b.action) }

/// Gives `action` the keys `keys` (taking them from any other action), in place of `replacing` if given.
pub fn assign(map: &mut Vec<Binding>, action: Action, keys: Keys, replacing: Option<Keys>) {
    map.retain(|b| b.keys != keys || b.action == action && Some(b.keys) == replacing);
    match replacing.and_then(|old| map.iter().position(|b| b.action == action && b.keys == old)) {
        Some(i) => map[i].keys = keys,
        None => {
            // After the action's other keys, so the first (shown in menus) stays.
            let at = map.iter().rposition(|b| b.action == action).map(|i| i + 1).unwrap_or(map.len());
            map.insert(at, Binding { action, keys });
        }
    }
}

// MARK: Showing them

/// The keys of an action as menus show them ("Ctrl+Shift+Z"), the first if it has several; empty if none.
pub fn text(action: Action) -> String {
    let first = current().iter().find(|b| b.action == action).map(|b| b.keys.text());
    match (first, action) {
        (Some(t), _) => t,
        (None, Action::Exit) => "Alt+F4".into(),
        (None, _) => String::new(),
    }
}

/// Every key of an action, as "Ctrl+Shift+Z, Ctrl+Y".
#[cfg(test)]
pub fn all_text(action: Action) -> String {
    current().iter().filter(|b| b.action == action).map(|b| b.keys.text()).collect::<Vec<_>>().join(", ")
}

/// A tooltip with the keys: "Add edit (Ctrl+K)".
pub fn tip(words: &str, action: Action) -> String {
    let keys = text(action);
    if keys.is_empty() { words.to_string() } else { format!("{words} ({keys})") }
}

// MARK: Pressing them

/// The bindings the key presses among `events` ask for, in order. None while `typing` (a text field has the
/// keyboard), so letters typed into a name never split clips.
pub fn pressed(map: &[Binding], events: &[Event], typing: bool) -> Vec<Binding> {
    if typing { return vec![]; }
    let mut out = vec![];
    for e in events {
        let Event::Key { key, physical_key, pressed: true, repeat, modifiers } = e else { continue };
        let keys = Keys { mods: Mods::of(modifiers), key: digit_key(*key, *physical_key) };
        if let Some(b) = map.iter().find(|b| b.keys == keys) {
            if !*repeat || b.action.repeats() { out.push(*b); }
        }
    }
    out
}

/// Takes the presses of these keys out of the frame's input, so a focused button or the timeline doesn't also act
/// on them.
pub fn consume(ctx: &egui::Context, used: &[Binding]) {
    ctx.input_mut(|i| {
        for b in used {
            let s = b.keys.mods;
            let mut m = egui::Modifiers::NONE;
            if s.ctrl { m |= egui::Modifiers::COMMAND; }
            if s.shift { m |= egui::Modifiers::SHIFT; }
            if s.alt { m |= egui::Modifiers::ALT; }
            while i.consume_key(m, b.keys.key) {}
            // Shift+1 arrives as "!" (see digit_key): take that press away too.
            i.events.retain(|e| !matches!(e, Event::Key { key, physical_key, modifiers, .. }
                if digit_key(*key, *physical_key) == b.keys.key && *key != b.keys.key && Mods::of(modifiers) == s));
        }
    });
}

/// With Shift held, the number keys arrive as the sign on them ("!" for Shift+1 on an English keyboard, other signs
/// on others); Premiere's Shift+number keys mean the key itself, so a number key counts as its number.
pub(crate) fn digit_key(key: Key, physical: Option<Key>) -> Key {
    use Key::*;
    match physical {
        Some(p @ (Num0 | Num1 | Num2 | Num3 | Num4 | Num5 | Num6 | Num7 | Num8 | Num9)) => p,
        _ => key,
    }
}

/// The mouse's part, for the Keyboard Shortcuts window.
pub const MOUSE: &[(&str, &str)] = &[
    ("Ctrl+Wheel", "Zoom the timeline at the mouse"),
    ("Wheel", "Scroll the tracks"),
    ("Shift+Wheel", "Scroll through time"),
    ("Middle drag", "Pan the timeline"),
    ("Alt+drag a clip", "Copy it there"),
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

    fn actions(map: &[Binding], events: &[Event]) -> Vec<Action> { pressed(map, events, false).iter().map(|b| b.action).collect() }

    #[test]
    fn no_default_key_does_two_things() {
        for (i, a) in PREMIERE.iter().enumerate() {
            for b in &PREMIERE[i + 1..] {
                assert!(a.keys != b.keys, "{} is both {:?} and {:?}", a.keys.text(), a.action, b.action);
            }
            assert!(assignable(a.keys), "{}", a.keys.text());
        }
    }

    #[test]
    fn premiere_keys_become_actions() {
        let ctrl = egui::Modifiers::COMMAND;
        let events = [press(Key::Z, ctrl), press(Key::Z, ctrl | egui::Modifiers::SHIFT), press(Key::Space, egui::Modifiers::NONE),
            press(Key::K, ctrl), press(Key::K, ctrl | egui::Modifiers::SHIFT), press(Key::Q, egui::Modifiers::NONE),
            press(Key::W, egui::Modifiers::NONE), press(Key::Backslash, egui::Modifiers::NONE), press(Key::F12, egui::Modifiers::NONE),
            press(Key::K, ctrl | egui::Modifiers::ALT)];
        assert_eq!(actions(PREMIERE, &events), vec![Action::Undo, Action::Redo, Action::PlayPause, Action::Split,
            Action::SplitAll, Action::RippleTrimPrevious, Action::RippleTrimNext, Action::ZoomFit, Action::Shortcuts]);
        // Shift+M is "next marker", not "add marker"; Shift+Right moves five frames.
        assert_eq!(actions(PREMIERE, &[press(Key::M, egui::Modifiers::SHIFT), press(Key::ArrowRight, egui::Modifiers::SHIFT)]),
            vec![Action::NextMarker, Action::FiveFramesForward]);
    }

    #[test]
    fn shift_and_a_number_opens_its_panel_whatever_sign_the_key_types() {
        let shift = egui::Modifiers::SHIFT;
        let bang = Event::Key { key: Key::Exclamationmark, physical_key: Some(Key::Num1), pressed: true, repeat: false, modifiers: shift };
        assert_eq!(actions(PREMIERE, &[bang, press(Key::Num6, shift), press(Key::Backtick, egui::Modifiers::NONE)]),
            vec![Action::ToggleProjectPanel, Action::ToggleMixer, Action::MaximizePanel]);
        assert_eq!(actions(PREMIERE, &[press(Key::Num2, shift | egui::Modifiers::ALT)]), vec![Action::WorkspaceColor]);
    }

    #[test]
    fn the_final_cut_set_gives_no_key_two_commands() {
        let set = final_cut();
        for (i, a) in set.iter().enumerate() {
            for b in &set[i + 1..] { assert!(a.keys != b.keys, "{} is both {:?} and {:?}", a.keys.text(), a.action, b.action); }
            assert!(assignable(a.keys));
        }
        assert_eq!(action_of(&set, Keys { mods: CTRL, key: Key::B }), Some(Action::Split));
        // Ctrl+K is Premiere's add edit; Final Cut's set leaves it free rather than splitting twice.
        assert_eq!(action_of(&set, Keys { mods: CTRL, key: Key::K }), None);
        // A command Final Cut has no key for keeps Premiere's.
        assert_eq!(action_of(&set, Keys { mods: SHIFT, key: Key::Num6 }), Some(Action::ToggleMixer));
        // Round trip through the file.
        assert_eq!(from_json(&to_json(&set)).unwrap().len(), set.len());
    }

    #[test]
    fn every_key_set_gives_no_key_two_commands_and_has_the_commands_it_names() {
        for (name, set) in key_sets() {
            for (i, a) in set.iter().enumerate() {
                for b in &set[i + 1..] { assert!(a.keys != b.keys, "{name}: {} is both {:?} and {:?}", a.keys.text(), a.action, b.action); }
                assert!(assignable(a.keys), "{name}");
                assert!(Action::ALL.contains(&a.action));
            }
            assert_eq!(from_json(&to_json(&set)).unwrap().len(), set.len(), "{name}");
        }
        let resolve = davinci_resolve();
        assert_eq!(action_of(&resolve, Keys { mods: NONE, key: Key::B }), Some(Action::ToolRazor));
        assert_eq!(action_of(&resolve, Keys { mods: SHIFT, key: Key::Delete }), Some(Action::RippleDelete));
        assert_eq!(action_of(&resolve, Keys { mods: NONE, key: Key::F9 }), Some(Action::InsertSource));
        // A command Resolve has no key for here keeps Premiere's.
        assert_eq!(action_of(&resolve, Keys { mods: SHIFT, key: Key::Num6 }), Some(Action::ToggleMixer));
        assert_eq!(key_sets().len(), 4);
    }

    #[test]
    fn nothing_fires_while_typing() {
        let events = [press(Key::S, egui::Modifiers::NONE), press(Key::Delete, egui::Modifiers::NONE),
            press(Key::Z, egui::Modifiers::COMMAND), press(Key::Space, egui::Modifiers::NONE), press(Key::V, egui::Modifiers::COMMAND)];
        assert!(pressed(PREMIERE, &events, true).is_empty());
        assert_eq!(pressed(PREMIERE, &events, false).len(), 4);
    }

    #[test]
    fn held_keys_repeat_only_where_it_makes_sense() {
        let held = |key| Event::Key { key, physical_key: None, pressed: true, repeat: true, modifiers: egui::Modifiers::NONE };
        assert_eq!(pressed(PREMIERE, &[held(Key::ArrowRight)], false).len(), 1);
        assert!(pressed(PREMIERE, &[held(Key::M)], false).is_empty());
    }

    #[test]
    fn every_shortcut_is_for_a_listed_action() {
        for b in PREMIERE { assert!(Action::ALL.contains(&b.action), "{:?}", b.action); }
        for (i, a) in Action::ALL.iter().enumerate() { assert!(!Action::ALL[i + 1..].contains(a), "{a:?} twice"); }
    }

    #[test]
    fn keys_are_written_and_read_back() {
        for b in PREMIERE { assert_eq!(Keys::parse(&b.keys.text()), Some(b.keys), "{}", b.keys.text()); }
        assert_eq!(Keys::parse("Ctrl+Alt+K"), Some(Keys { mods: CTRL_ALT, key: Key::K }));
        assert_eq!(Keys::parse("Shift+Left").unwrap().key, Key::ArrowLeft);
        assert_eq!(Keys::parse("Ctrl+Nonsense"), None);
    }

    #[test]
    fn a_changed_keymap_is_saved_and_loaded() {
        let mut map = PREMIERE.to_vec();
        // Add edit on S instead of Ctrl+K; Q taken from "ripple trim previous" for the razor; Undo loses its key.
        assign(&mut map, Action::Split, Keys { mods: NONE, key: Key::S }, Some(Keys { mods: CTRL, key: Key::K }));
        assign(&mut map, Action::ToolRazor, Keys { mods: NONE, key: Key::Q }, None);
        map.retain(|b| b.action != Action::Undo);
        let back = from_json(&to_json(&map)).unwrap();
        assert_eq!(back.len(), map.len());
        for b in &map { assert!(back.contains(b), "{b:?}"); }
        assert_eq!(action_of(&back, Keys { mods: NONE, key: Key::S }), Some(Action::Split));
        assert_eq!(action_of(&back, Keys { mods: CTRL, key: Key::K }), None);
        assert_eq!(action_of(&back, Keys { mods: NONE, key: Key::Q }), Some(Action::ToolRazor));
        assert!(!back.iter().any(|b| b.action == Action::RippleTrimPrevious || b.action == Action::Undo));
        // C, the razor's first key, stays the one menus show.
        assert_eq!(back.iter().find(|b| b.action == Action::ToolRazor).unwrap().keys.key, Key::C);
        // An older file without some actions gives them their default keys; a broken file gives nothing.
        let old = r#"{"format":1,"keys":{"Split":["S"]}}"#;
        let read = from_json(old).unwrap();
        assert_eq!(action_of(&read, Keys { mods: NONE, key: Key::S }), Some(Action::Split));
        assert_eq!(action_of(&read, Keys { mods: CTRL, key: Key::Z }), Some(Action::Undo));
        assert!(from_json("not json").is_none());
    }

    #[test]
    fn keys_can_be_reassigned_without_clashing() {
        let mut map = PREMIERE.to_vec();
        assign(&mut map, Action::AddTitle, Keys { mods: CTRL, key: Key::K }, None);
        assert_eq!(action_of(&map, Keys { mods: CTRL, key: Key::K }), Some(Action::AddTitle));
        assert!(!map.iter().any(|b| b.action == Action::Split));
        for (i, a) in map.iter().enumerate() { assert!(!map[i + 1..].iter().any(|b| b.keys == a.keys)); }
        assert!(!assignable(Keys { mods: NONE, key: Key::Escape }));
    }

    #[test]
    fn menus_show_the_first_key() {
        // The defaults (no test changes the keys in use).
        assert_eq!(text(Action::Redo), "Ctrl+Shift+Z");
        assert_eq!(all_text(Action::Redo), "Ctrl+Shift+Z, Ctrl+Y");
        assert_eq!(text(Action::FiveFramesBack), "Shift+Left");
        assert_eq!(text(Action::Exit), "Ctrl+Q");
        assert_eq!(text(Action::Duplicate), "Ctrl+Alt+D");
        assert_eq!(tip("Split", Action::Split), "Split (Ctrl+K)");
        assert_eq!(tip("Duplicate", Action::Duplicate), "Duplicate (Ctrl+Alt+D)");
    }
}
