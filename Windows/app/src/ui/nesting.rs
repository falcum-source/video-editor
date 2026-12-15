//! Compound clips (nested sequences), adjustment layers and effect presets, as the iPad's EditorModel+Nesting.swift
//! and EditorModel+EffectPresets.swift: "Nest" and "Unnest", opening a compound clip to edit it on its own timeline
//! (double-click, as in Premiere) with a path bar "Main sequence › Compound 1" and a back button above the
//! timeline, "Add adjustment layer", and the built-in effect presets.
//!
//! The timeline being edited: `SequenceNav` keeps which nested sequences are open (outermost first). Inside one,
//! the timeline is a view of the project whose `tracks` are that sequence's (`Project::focused`), and every edit is
//! made on that view and written back (`Project::absorb`) as one undo step, as the session's ops openSequence,
//! closeSequence and `perform` do. `SequenceNav::view` gives what to draw; `SequenceNav::edit` makes an edit.

// Shown once the editor screen calls it (see the lead's hooks); until then nothing does.
#![allow(dead_code)]

use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::{EditError, EffectPreset, Id, MediaKind, PlaceMode, Project, Time, TrackKind};
use egui::{RichText, Ui};
use std::borrow::Cow;

/// Which nested sequences are open for editing, and where the playhead was on each timeline left.
#[derive(Default, Clone, Debug, PartialEq)]
pub struct SequenceNav {
    /// Outermost first; empty on the main timeline.
    path: Vec<Id>,
    /// The playhead on each timeline `path` left, to go back there on close.
    times: Vec<Time>,
}

impl SequenceNav {
    /// The nested sequence being edited, if any.
    pub fn open_sequence(&self) -> Option<Id> { self.path.last().copied() }
    pub fn is_inside(&self) -> bool { !self.path.is_empty() }
    /// How deep: 0 on the main timeline.
    pub fn depth(&self) -> usize { self.path.len() }

    /// The timeline being edited: the whole project, or inside a sequence a view whose `tracks` are that
    /// sequence's. Draw the timeline from this; find clips in it.
    pub fn view<'a>(&self, editor: &'a Editor) -> Cow<'a, Project> {
        match self.open_sequence().and_then(|id| editor.project().focused(id)) {
            Some(view) => Cow::Owned(view),
            None => Cow::Borrowed(editor.project()),
        }
    }

    /// One edit as one undo step, on the timeline being edited. False (the reason shown) if it isn't possible.
    pub fn edit<T>(&self, editor: &mut Editor, name: &str, change: impl FnOnce(&mut Project) -> Result<T, EditError>) -> bool {
        let Some(open) = self.open_sequence() else { return editor.edit(name, change) };
        editor.edit(name, |root| {
            let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
            let result = change(&mut inside)?;
            root.absorb(inside);
            Ok(result)
        })
    }

    /// The same during a drag (`Editor::begin_drag` … `end_drag`).
    pub fn drag_update<T>(&self, editor: &mut Editor, change: impl FnOnce(&mut Project) -> Result<T, EditError>) -> Result<T, EditError> {
        let Some(open) = self.open_sequence() else { return editor.drag_update(change) };
        editor.drag_update(|root| {
            let mut inside = root.focused(open).ok_or(EditError::NoSuchSequence)?;
            let result = change(&mut inside)?;
            root.absorb(inside);
            Ok(result)
        })
    }

    /// Opens a nested sequence for editing: give its id, or a compound clip's on the timeline being edited. One
    /// already open further out is gone back to. The playhead goes to the sequence's start; nothing is selected.
    /// False when there is no such sequence or a drag is going on.
    pub fn open(&mut self, editor: &mut Editor, id: Id) -> bool {
        if editor.is_dragging() { return false; }
        let sequence = self.view(editor).clip(id).map(|c| c.media_id).unwrap_or(id);
        if editor.project().nested_sequence(sequence).is_none() { return false; }
        if let Some(at) = self.path.iter().position(|&s| s == sequence) {
            return self.close_to(editor, at + 1);
        }
        editor.pause();
        self.times.push(editor.playhead());
        self.path.push(sequence);
        editor.selection = None;
        editor.seek(Time::ZERO);
        true
    }

    /// Back to the timeline the open sequence was opened from, the playhead where it was there.
    pub fn close(&mut self, editor: &mut Editor) -> bool {
        if self.path.is_empty() { return false; }
        let depth = self.path.len() - 1;
        self.close_to(editor, depth)
    }

    /// Back to the timeline at `depth` (0: the main one).
    pub fn close_to(&mut self, editor: &mut Editor, depth: usize) -> bool {
        if depth >= self.path.len() || editor.is_dragging() { return false; }
        editor.pause();
        let time = self.times.get(depth).copied().unwrap_or(Time::ZERO);
        self.path.truncate(depth);
        self.times.truncate(depth);
        editor.selection = None;
        editor.seek(time);
        true
    }

    /// Call once a frame: an undo can take away a sequence that is open; then the timeline goes back out to the
    /// last one still there.
    pub fn tidy(&mut self, editor: &mut Editor) {
        if let Some(gone) = self.path.iter().position(|&s| editor.project().nested_sequence(s).is_none()) {
            self.close_to(editor, gone);
        }
    }

    /// The names of the timelines from the main one to the open one, for the path bar.
    pub fn names(&self, project: &Project) -> Vec<String> {
        std::iter::once("Main sequence".to_string())
            .chain(self.path.iter().map(|&id| project.nested_sequence(id).map_or("Sequence".into(), |s| s.name.clone())))
            .collect()
    }
}

// MARK: The path bar

/// The bar above the timeline while a nested sequence is open: a back button and "Main sequence › Compound 1",
/// each name before the last going back to that timeline. Draws nothing on the main timeline. Gives whether it drew.
pub fn sequence_breadcrumb(ui: &mut Ui, nav: &mut SequenceNav, editor: &mut Editor) -> bool {
    nav.tidy(editor);
    if !nav.is_inside() { return false; }
    let names = nav.names(editor.project());
    let mut go_to = None;
    ui.horizontal(|ui| {
        ui.set_min_height(theme::ROW);
        ui.spacing_mut().item_spacing.x = 4.0;
        if widgets::flat_tool(ui, icons::LEFT, "Back", "Back to the timeline this one was opened from (Esc)", true, true, None).clicked() {
            go_to = Some(names.len() - 2);
        }
        ui.separator();
        for (i, name) in names.iter().enumerate() {
            let last = i + 1 == names.len();
            if i > 0 { ui.label(RichText::new(icons::RIGHT).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)); }
            if last {
                ui.label(RichText::new(format!("{} {name}", icons::LAYERS)).font(theme::bold(theme::TEXT_SIZE)).color(theme::ACCENT));
            } else {
                let r = ui.add(egui::Button::new(RichText::new(name).color(theme::TEXT)).frame_when_inactive(false));
                if r.on_hover_text(format!("Back to {name}")).clicked() { go_to = Some(i); }
            }
        }
    });
    if ui.input(|i| i.key_pressed(egui::Key::Escape)) && !ui.ctx().wants_keyboard_input() && go_to.is_none() {
        go_to = Some(names.len() - 2);
    }
    if let Some(depth) = go_to { nav.close_to(editor, depth); }
    true
}

// MARK: Opening

/// Whether a clip on the timeline being edited is a compound clip (a multicam clip is one too).
pub fn is_compound_clip(nav: &SequenceNav, editor: &Editor, clip_id: Id) -> bool {
    let view = nav.view(editor);
    view.clip(clip_id).is_some_and(|c| view.is_compound_clip(c))
}

/// Whether a clip is an adjustment layer (the timeline draws it as a plain bar with its name).
pub fn is_adjustment_layer(nav: &SequenceNav, editor: &Editor, clip_id: Id) -> bool {
    let view = nav.view(editor);
    view.clip(clip_id).is_some_and(|c| view.is_adjustment_layer(c))
}

/// For the timeline's double-click on a clip: opens it when it is a compound clip. Gives whether it did.
pub fn open_on_double_click(nav: &mut SequenceNav, editor: &mut Editor, clip_id: Id) -> bool {
    is_compound_clip(nav, editor, clip_id) && nav.open(editor, clip_id)
}

pub fn can_open_selection(nav: &SequenceNav, editor: &Editor) -> bool {
    editor.selection.is_some_and(|id| is_compound_clip(nav, editor, id))
}

/// Clip → Open compound clip.
pub fn open_selection(nav: &mut SequenceNav, editor: &mut Editor) -> bool {
    match editor.selection { Some(id) if can_open_selection(nav, editor) => nav.open(editor, id), _ => false }
}

// MARK: Nest and unnest

pub fn can_nest(nav: &SequenceNav, editor: &Editor) -> bool {
    editor.selection.is_some_and(|id| nav.view(editor).clip(id).is_some())
}

/// Turns clips (none given: the selected clip, with its linked clips) into one compound clip, which is then
/// selected. One undo step "Nest".
pub fn nest_selection(nav: &SequenceNav, editor: &mut Editor, clip_ids: &[Id]) -> bool {
    let ids: Vec<Id> = if clip_ids.is_empty() { editor.selection.into_iter().collect() } else { clip_ids.to_vec() };
    if ids.is_empty() { return false; }
    let mut made = None;
    let done = nav.edit(editor, "Nest", |p| p.nest(&ids, None).map(|id| made = Some(id)));
    if done { editor.selection = made; }
    done
}

pub fn can_unnest(nav: &SequenceNav, editor: &Editor) -> bool { can_open_selection(nav, editor) }

/// Puts the selected compound clip's content back on the timeline; the first clip put back is selected.
pub fn unnest_selection(nav: &SequenceNav, editor: &mut Editor) -> bool {
    let Some(id) = editor.selection.filter(|&id| is_compound_clip(nav, editor, id)) else { return false };
    let mut placed = vec![];
    let done = nav.edit(editor, "Unnest", |p| p.unnest(id).map(|ids| placed = ids));
    if done { editor.selection = placed.first().copied(); }
    done
}

// MARK: Adjustment layers

/// A new adjustment layer at the playhead, five seconds long, on the highest unlocked video track above the lowest
/// (a video track is added for it when there is none), selected. One undo step.
pub fn add_adjustment_layer(nav: &SequenceNav, editor: &mut Editor) -> bool {
    let time = editor.project().settings.frame_rate.snap(editor.playhead()).max(Time::ZERO);
    let mut made = None;
    let done = nav.edit(editor, "Add adjustment layer", |p| {
        let above_lowest = p.tracks.iter().filter(|t| t.kind == TrackKind::Video).skip(1).filter(|t| !t.locked).last().map(|t| t.id);
        let track = match above_lowest { Some(t) => t, None => p.add_track(TrackKind::Video) };
        p.insert_adjustment_layer(time, Project::STILL_DURATION, track, PlaceMode::NearestFree).map(|c| made = Some(c.id))
    });
    if done { editor.selection = made; }
    done
}

// MARK: Effect presets

/// Whether a preset can go on the selected clip (a picture clip on the timeline being edited).
pub fn can_apply_preset(nav: &SequenceNav, editor: &Editor) -> bool {
    let view = nav.view(editor);
    editor.selection.and_then(|id| view.clip(id)).is_some_and(|c| {
        view.media_item(c.media_id).is_some_and(|m| m.kind != MediaKind::Audio)
            && view.tracks.iter().any(|t| t.kind == TrackKind::Video && t.clips.iter().any(|x| x.id == c.id))
    })
}

/// Adds a preset's effects to the selected clip, after its own; animated presets start at the playhead. One undo
/// step named after the preset.
pub fn apply_effect_preset(nav: &SequenceNav, editor: &mut Editor, preset: &EffectPreset) -> bool {
    let Some(id) = editor.selection else { return false };
    let time = editor.playhead();
    let done = nav.edit(editor, preset.name, |p| p.apply_effect_preset(preset, id, time));
    if !done { editor.show_message(format!("Couldn't add {} here.", preset.name)); }
    done
}

/// The presets as menu items (for a "Effect presets" submenu of the Clip menu, or a clip's right-click menu).
/// Gives true when one was applied (the menu can close).
pub fn effect_presets_menu(ui: &mut Ui, nav: &SequenceNav, editor: &mut Editor) -> bool {
    let enabled = can_apply_preset(nav, editor);
    let mut applied = false;
    for preset in EffectPreset::built_in() {
        let label = if preset.is_timed() { format!("{}  {}", icons::SPARKLES, preset.name) } else { format!("{}  {}", icons::DROPLET, preset.name) };
        let r = ui.add_enabled(enabled, egui::Button::new(label));
        let r = if preset.is_timed() { r.on_hover_text("Animated: starts at the playhead") } else { r };
        if r.clicked() {
            applied = apply_effect_preset(nav, editor, &preset);
            ui.close();
        }
    }
    applied
}

/// What a menu item of `nesting_menu` asks the editor screen to do that isn't done here.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NestingCommand {
    /// Open the "Create multicam" window (multicam.rs).
    CreateMulticam,
}

/// The nesting items for the Clip menu (or a clip's right-click menu): Nest, Unnest, Open compound clip, Add
/// adjustment layer, Create multicam…, and Effect presets ▸. Gives a command for the caller when one needs it.
pub fn nesting_menu(ui: &mut Ui, nav: &mut SequenceNav, editor: &mut Editor) -> Option<NestingCommand> {
    let mut command = None;
    if widgets::menu_item(ui, "Nest", "", can_nest(nav, editor)) { nest_selection(nav, editor, &[]); }
    if widgets::menu_item(ui, "Unnest", "", can_unnest(nav, editor)) { unnest_selection(nav, editor); }
    if widgets::menu_item(ui, "Open compound clip", "", can_open_selection(nav, editor)) { open_selection(nav, editor); }
    if widgets::menu_item(ui, "Back to the outer timeline", "Esc", nav.is_inside()) { nav.close(editor); }
    ui.separator();
    if widgets::menu_item(ui, "Add adjustment layer", "", true) { add_adjustment_layer(nav, editor); }
    if widgets::menu_item(ui, "Create multicam…", "", super::multicam::can_create_multicam(editor)) {
        command = Some(NestingCommand::CreateMulticam);
    }
    ui.menu_button("Effect presets", |ui| { effect_presets_menu(ui, nav, editor); });
    command
}

/// For the build's screenshot (the demo project): the title and the clips under it nested into "Compound 1",
/// opened. Gives whether it worked.
pub fn set_up_demo(nav: &mut SequenceNav, editor: &mut Editor) -> bool {
    let title = editor.project().tracks.iter().flat_map(|t| &t.clips).find(|c| c.title.is_some()).map(|c| c.id);
    let Some(title) = title else { return false };
    editor.selection = Some(title);
    if !nest_selection(nav, editor, &[title]) { return false; }
    let Some(compound) = editor.selection else { return false };
    editor.edit("Demo", |p| {
        let seq = p.clip(compound).map(|c| c.media_id).ok_or(EditError::NoSuchClip)?;
        if let Some(s) = p.nested.iter_mut().find(|s| s.id == seq) { s.name = "Opening titles".into(); }
        if let Some(m) = p.media.iter_mut().find(|m| m.id == seq) { m.name = "Opening titles".into(); }
        p.refresh_nested_media();
        Ok(())
    });
    nav.open(editor, compound)
}

#[cfg(test)]
mod tests {
    use super::*;
    use editor_core::{Clip, MediaItem};

    fn project_with_compound() -> (Project, Id, Id) {
        let mut p = Project::new("Test");
        let item = MediaItem { id: Id::new(), name: "A".into(), kind: MediaKind::Video, file_name: "a.mp4".into(),
            duration: Time::seconds(10.0), width: 1920, height: 1080, frame_rate: None, has_audio: false, extra: Default::default() };
        p.media.push(item.clone());
        let v = p.tracks.iter().position(|t| t.kind == TrackKind::Video).unwrap();
        let clip = Clip::new(item.id, Time::ZERO, Time::seconds(4.0));
        let clip_id = clip.id;
        p.tracks[v].clips.push(clip);
        let compound = p.nest(&[clip_id], Some("Compound 1")).unwrap();
        let seq = p.clip(compound).unwrap().media_id;
        (p, compound, seq)
    }

    #[test]
    fn edits_inside_go_to_the_sequence() {
        let (mut p, _, seq) = project_with_compound();
        let mut inside = p.focused(seq).unwrap();
        let before = p.nested_sequence(seq).unwrap().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        let first = inside.tracks.iter().flat_map(|t| &t.clips).next().unwrap().id;
        inside.split(first, Time::seconds(1.0)).unwrap();
        p.absorb(inside);
        let after = p.nested_sequence(seq).unwrap().tracks.iter().map(|t| t.clips.len()).sum::<usize>();
        assert_eq!(after, before + 1);
        assert!(p.problems().is_empty());
    }

    #[test]
    fn names_follow_the_path() {
        let (p, _, seq) = project_with_compound();
        let nav = SequenceNav { path: vec![seq], times: vec![Time::ZERO] };
        assert_eq!(nav.names(&p), vec!["Main sequence".to_string(), "Compound 1".to_string()]);
        assert_eq!(SequenceNav::default().names(&p), vec!["Main sequence".to_string()]);
    }
}
