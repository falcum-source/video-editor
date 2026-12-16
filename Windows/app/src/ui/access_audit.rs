//! Walks what a screen tells a screen reader (AccessKit) and fails for a control that has no name: an icon-only
//! button must say what it does. Runs a screen for a few frames in a bare egui context, then reads the tree.

#![cfg(test)]

use super::editor_screen::EditorScreen;
use super::theme;
use crate::editor::Editor;
use crate::media::{waveform::Waveforms, AudioPlayer, FrameServer};
use std::collections::HashMap;

/// Roles a person can operate: each needs a name.
const OPERABLE: [&str; 11] = ["Button", "CheckBox", "RadioButton", "ComboBox", "Slider", "SpinButton", "TextInput", "MultilineTextInput",
    "Link", "Tab", "MenuItem"];

/// The nodes of the last frames, by id, as (role, label, value or placeholder, bounds).
fn collect(updates: &mut HashMap<String, (String, String, String, String)>, out: &egui::FullOutput) {
    let Some(update) = &out.platform_output.accesskit_update else { return };
    for (id, node) in &update.nodes {
        updates.insert(format!("{id:?}"), (format!("{:?}", node.role()), node.label().unwrap_or("").to_string(), format!("{}{}", node.value().unwrap_or(""), node.placeholder().unwrap_or("")), format!("{:?}", node.bounds())));
    }
}

/// Controls without a name, as "Role (value)".
fn nameless(nodes: &HashMap<String, (String, String, String, String)>) -> Vec<String> {
    let mut out: Vec<String> = nodes.values()
        .filter(|(role, label, value, _)| OPERABLE.contains(&role.as_str()) && label.trim().is_empty() && value.trim().is_empty())
        .map(|(role, _, _, at)| format!("{role} at {at}")).collect();
    out.sort();
    out
}

/// Runs a screen for some frames; gives its nodes and what has the keyboard at the end, as (role, label).
fn run_frames_focus(frames_count: usize, mut draw: impl FnMut(&egui::Context)) -> (HashMap<String, (String, String, String, String)>, Option<(String, String)>) {
    let ctx = egui::Context::default();
    theme::apply(&ctx);
    ctx.enable_accesskit();
    let screen = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 1080.0));
    let mut nodes = HashMap::new();
    let mut focus = None;
    for _ in 0..frames_count {
        let out = ctx.run(egui::RawInput { screen_rect: Some(screen), ..Default::default() }, |ctx| draw(ctx));
        collect(&mut nodes, &out);
        if let Some(update) = &out.platform_output.accesskit_update { focus = Some(format!("{:?}", update.focus)); }
    }
    let focused = focus.and_then(|id| nodes.get(&id)).map(|(role, label, _, _)| (role.clone(), label.clone()));
    (nodes, focused)
}

fn run_frames(frames_count: usize, draw: impl FnMut(&egui::Context)) -> HashMap<String, (String, String, String, String)> { run_frames_focus(frames_count, draw).0 }

/// Dialog layers on screen: windows and modals, not the panels.
fn dialog_layers(ctx: &egui::Context) -> usize {
    ctx.memory(|m| m.areas().visible_layer_ids().into_iter().filter(|l| matches!(l.order, egui::Order::Middle | egui::Order::Foreground)).count())
}

/// Opens one dialog on a fresh editor screen; gives what has the keyboard, the unnamed controls, and the dialog layers
/// before and after Esc.
fn dialog_run(step: usize) -> Option<(Option<(String, String)>, Vec<String>, usize, usize)> {
    let project = crate::store::demo_project().unwrap();
    let editor = Editor::new(std::env::temp_dir().join("destinova-access-audit"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
    let mut screen = EditorScreen::new(editor);
    let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
    let ctx = egui::Context::default();
    theme::apply(&ctx);
    ctx.enable_accesskit();
    let screen_rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 1080.0));
    let nodes = std::cell::RefCell::new(HashMap::new());
    let focus = std::cell::RefCell::new(None::<String>);
    let opened = std::cell::Cell::new(false);
    let frame = |screen: &mut EditorScreen, escape: bool, open: bool| {
        let mut input = egui::RawInput { screen_rect: Some(screen_rect), ..Default::default() };
        if escape {
            input.events.push(egui::Event::Key { key: egui::Key::Escape, physical_key: None, pressed: true, repeat: false, modifiers: Default::default() });
        }
        let out = ctx.run(input, |ctx| {
            if open { opened.set(screen.audit_open(step, ctx)); }
            let _ = screen.ui(ctx, &frames, &waveforms, false);
        });
        collect(&mut nodes.borrow_mut(), &out);
        if let Some(update) = &out.platform_output.accesskit_update { *focus.borrow_mut() = Some(format!("{:?}", update.focus)); }
    };
    for _ in 0..3 { frame(&mut screen, false, false); }
    let baseline = dialog_layers(&ctx);
    frame(&mut screen, false, true);
    for _ in 0..3 { frame(&mut screen, false, false); }
    if !opened.get() { return None; }
    let nodes = nodes.borrow().clone();
    let before = dialog_layers(&ctx) - baseline;
    let focused = focus.borrow().clone().and_then(|id| nodes.get(&id)).map(|(role, label, _, _)| (role.clone(), label.clone()));
    let bad = nameless(&nodes);
    let before_nodes = nodes;
    for _ in 0..3 { frame(&mut screen, true, false); }
    let _ = &before_nodes;
    Some((focused, bad, before, dialog_layers(&ctx) - baseline))
}

#[test]
fn every_panel_and_dialog_names_every_control() {
    let project = crate::store::demo_project().unwrap();
    let editor = Editor::new(std::env::temp_dir().join("destinova-access-audit"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
    let mut screen = EditorScreen::new(editor);
    let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
    let mut bad = vec![];
    // Every panel, brought to the front in turn.
    for step in 0..super::editor_screen::AUDIT_STEPS.0 {
        let nodes = run_frames(3, |ctx| { screen.audit_open(step, ctx); let _ = screen.ui(ctx, &frames, &waveforms, false); });
        for b in nameless(&nodes) { bad.push(format!("panel {step}: {b}")); }
    }
    assert!(bad.is_empty(), "{} controls with no name: {bad:#?}", bad.len());
}

/// Each dialog: its controls have names, Esc closes it, and Enter has a default button (the keyboard is on a button
/// with a name when it opens). The dialogs that start with the keyboard in a text field are listed.
#[test]
fn every_dialog_names_its_controls_closes_on_esc_and_has_a_default_button() {
    let mut problems = vec![];
    let (panels, dialogs) = super::editor_screen::AUDIT_STEPS;
    for step in panels..panels + dialogs {
        let Some((focus, bad, before, after)) = dialog_run(step) else { continue };
        let name = format!("dialog {}", step - panels);
        eprintln!("{name}: keyboard {focus:?}, layers {before} -> {after}");
        if !bad.is_empty() { problems.push(format!("{name}: unnamed controls {bad:?}")); }
        if before > 0 && after > 0 { problems.push(format!("{name}: Esc left it open")); }
        // The queue and Picture in picture windows only list choices; the project settings, silence and multicam
        // windows have nothing to apply until a setting is changed or clips are picked.
        let no_default_needed = matches!(step - panels, 1 | 2 | 9 | 14 | 15 | 16);
        if before > 0 && !no_default_needed {
            match &focus {
                Some((role, label)) if (role == "Button" && !label.is_empty()) || role == "TextInput" => {}
                other => problems.push(format!("{name}: no default button, the keyboard is on {other:?}")),
            }
        }
    }
    assert!(problems.is_empty(), "{problems:#?}");
}

#[test]
fn the_editor_screen_names_every_control() {
    let project = crate::store::demo_project().unwrap();
    let editor = Editor::new(std::env::temp_dir().join("destinova-access-audit"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
    let mut screen = EditorScreen::new(editor);
    let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
    let nodes = run_frames(4, |ctx| { let _ = screen.ui(ctx, &frames, &waveforms, false); });
    assert!(nodes.len() > 50, "the tree was read: {} nodes", nodes.len());
    let bad = nameless(&nodes);
    assert!(bad.is_empty(), "{} controls with no name: {bad:?}", bad.len());
}

/// Tab reaches control after control and never sticks: the keyboard moves on every press, through many different controls.
#[test]
fn tab_moves_through_the_controls_of_the_editor() {
    let project = crate::store::demo_project().unwrap();
    let editor = Editor::new(std::env::temp_dir().join("destinova-access-audit"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
    let mut screen = EditorScreen::new(editor);
    let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
    let ctx = egui::Context::default();
    theme::apply(&ctx);
    ctx.enable_accesskit();
    let screen_rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 1080.0));
    let mut seen = std::collections::HashSet::new();
    let mut stuck = 0;
    let mut last = String::new();
    for n in 0..80 {
        let mut input = egui::RawInput { screen_rect: Some(screen_rect), ..Default::default() };
        if n >= 3 {
            input.events.push(egui::Event::Key { key: egui::Key::Tab, physical_key: None, pressed: true, repeat: false, modifiers: Default::default() });
        }
        let out = ctx.run(input, |ctx| { let _ = screen.ui(ctx, &frames, &waveforms, false); });
        if let Some(update) = &out.platform_output.accesskit_update {
            let now = format!("{:?}", update.focus);
            if n >= 4 && now == last { stuck += 1; }
            seen.insert(now.clone());
            last = now;
        }
    }
    assert!(seen.len() >= 30, "Tab reached {} different controls", seen.len());
    assert!(stuck <= 3, "Tab stood still {stuck} times");
}

/// The owner's crash: deleting a caption track. The editor screen is run with each panel in front, the Captions track
/// is deleted (as the track header's menu does), the screen runs on, the delete is undone and redone, with the playhead
/// on a caption and while playing: nothing may panic, and the project stays whole.
#[test]
fn deleting_a_caption_track_crashes_nothing() {
    use crate::analysis::captions::{add_captions, caption_tracks, CaptionStyle, TimedCaption};
    use editor_core::{Time, TimeRange};
    let s = Time::seconds;
    for step in 0..super::editor_screen::AUDIT_STEPS.0 {
        for playing in [false, true] {
            let mut project = crate::store::demo_project().unwrap();
            let lines = vec![TimedCaption::new("Hello there", TimeRange::new(s(0.5), s(1.0))), TimedCaption::new("Second line", TimeRange::new(s(2.0), s(1.0)))];
            add_captions(&mut project, &lines, &CaptionStyle::default()).unwrap();
            let editor = Editor::new(std::env::temp_dir().join("destinova-caption-delete"), project, AudioPlayer::new(), std::sync::Arc::new(|| {}));
            let mut screen = EditorScreen::new(editor);
            let (frames, waveforms) = (FrameServer::new(), Waveforms::new());
            let ctx = egui::Context::default();
            theme::apply(&ctx);
            let rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(1920.0, 1080.0));
            let mut frame = |screen: &mut EditorScreen, open: bool| {
                let _ = ctx.run(egui::RawInput { screen_rect: Some(rect), ..Default::default() }, |ctx| {
                    if open { screen.audit_open(step, ctx); }
                    let _ = screen.ui(ctx, &frames, &waveforms, false);
                });
            };
            frame(&mut screen, true);
            for _ in 0..3 { frame(&mut screen, false); }
            // On a caption, a caption selected, perhaps playing.
            let first = caption_tracks(screen.editor.project()).first().copied().expect("a captions track");
            let clip = screen.editor.project().track(first).unwrap().clips[0].id;
            screen.editor.set_selection(Some(clip), vec![]);
            screen.editor.seek(s(0.7));
            if playing { screen.editor.play(); }
            for _ in 0..3 { frame(&mut screen, false); }
            screen.editor.remove_track(first);
            assert!(screen.editor.project().track(first).is_none(), "the captions track is gone");
            for _ in 0..4 { frame(&mut screen, false); }
            screen.editor.undo();
            assert!(screen.editor.project().track(first).is_some(), "undo brings it back");
            for _ in 0..4 { frame(&mut screen, false); }
            screen.editor.redo();
            for _ in 0..4 { frame(&mut screen, false); }
            assert!(screen.editor.project().problems().is_empty(), "{:?}", screen.editor.project().problems());
        }
    }
}
