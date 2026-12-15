//! The right panel: what the selected clip is and everything that can be changed on it. Each change is one undo
//! step; dragging a slider is one step for the whole drag.

use super::media_bin::{kind_icon, kind_name};
use super::{theme, widgets};
use crate::editor::Editor;
use editor_core::{Clip, MediaKind, Project, Time, TrackKind, Transition, TransitionKind};
use egui::{RichText, Slider};

#[derive(Default)]
pub struct Inspector;

const SPEEDS: [(f64, &str); 6] = [(0.25, "¼×"), (0.5, "½×"), (1.0, "1×"), (1.5, "1.5×"), (2.0, "2×"), (4.0, "4×")];

impl Inspector {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        ui.label(RichText::new("Inspector").size(16.0).strong());
        ui.add_space(4.0);
        let Some(clip) = editor.selected_clip().cloned() else {
            nothing_selected(ui, editor.project());
            return;
        };
        egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            clip_ui(ui, editor, &clip);
        });
    }
}

fn nothing_selected(ui: &mut egui::Ui, p: &Project) {
    ui.label(RichText::new("Select a clip on the timeline to change it.").color(theme::TEXT_DIM));
    widgets::section(ui, "Project");
    let s = &p.settings;
    egui::Grid::new("project-info").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
        ui.label("Size");
        ui.label(format!("{} × {}", s.width, s.height));
        ui.end_row();
        ui.label("Frame rate");
        ui.label(widgets::rate_text(s.frame_rate));
        ui.end_row();
        ui.label("Length");
        ui.label(s.frame_rate.timecode(p.duration()));
        ui.end_row();
        ui.label("Clips");
        ui.label(p.tracks.iter().map(|t| t.clips.len()).sum::<usize>().to_string());
        ui.end_row();
    });
}

fn clip_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip) {
    let p = editor.project();
    let Some(item) = p.media_item(clip.media_id).cloned() else { return };
    let Some((t, _)) = p.locate(clip.id) else { return };
    let track = p.tracks[t].clone();
    let rate = p.settings.frame_rate;
    let has_sound = p.has_sound(clip);
    let plays_sound = track.kind == TrackKind::Audio || p.plays_own_sound(clip);
    let can_transition = p.can_have_transition(clip.id);
    let id = clip.id;

    let name = clip.title_text().map(|t| t.lines().next().unwrap_or("").to_string()).unwrap_or_else(|| item.name.clone());
    ui.horizontal(|ui| {
        ui.label(RichText::new(kind_icon(item.kind)).size(20.0));
        ui.vertical(|ui| {
            ui.add(egui::Label::new(RichText::new(name).size(15.0).strong()).truncate());
            let mut detail = format!("{} on {}", kind_name(item.kind), track.name);
            if track.locked { detail.push_str(" (locked)"); }
            if clip.link_id.is_some() { detail.push_str(" · linked"); }
            ui.label(RichText::new(detail).color(theme::TEXT_DIM).size(12.0));
        });
    });

    widgets::section(ui, "Timing");
    egui::Grid::new("clip-timing").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
        ui.label("Start");
        ui.monospace(rate.timecode(clip.start));
        ui.end_row();
        ui.label("Length");
        ui.monospace(rate.timecode(clip.duration));
        ui.end_row();
        if matches!(item.kind, MediaKind::Video | MediaKind::Audio) {
            ui.label("From media at");
            ui.monospace(rate.timecode(clip.source_start));
            ui.end_row();
        }
    });

    if matches!(item.kind, MediaKind::Video | MediaKind::Audio) {
        widgets::section(ui, "Speed");
        ui.horizontal_wrapped(|ui| {
            for (speed, label) in SPEEDS {
                let on = (clip.speed - speed).abs() < 1e-6;
                let b = ui.add(egui::Button::new(label).selected(on).min_size(egui::vec2(40.0, 32.0)));
                b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("Speed {label}")));
                if b.clicked() { editor.set_speed(speed); }
            }
        });
        let mut percent = clip.speed * 100.0;
        let r = ui.add(egui::DragValue::new(&mut percent).range(Project::SPEED_MIN * 100.0..=Project::SPEED_MAX * 100.0)
            .suffix(" %").speed(1.0).max_decimals(1));
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, "Speed in percent"));
        dragged(editor, &r, "Change speed", |p| p.set_speed(id, percent / 100.0).map(|_| ()));
    }

    widgets::section(ui, "Look and sound");
    if track.kind == TrackKind::Video {
        let mut opacity = clip.opacity * 100.0;
        let r = ui.add(Slider::new(&mut opacity, 0.0..=100.0).suffix(" %").text("Opacity"));
        dragged(editor, &r, "Opacity", |p| p.adjust(id, |c| c.opacity = opacity / 100.0));
    }
    if has_sound && plays_sound {
        let mut volume = clip.volume * 100.0;
        let r = ui.add(Slider::new(&mut volume, 0.0..=200.0).suffix(" %").text("Volume"));
        dragged(editor, &r, "Volume", |p| p.adjust(id, |c| c.volume = volume / 100.0));
        let mut muted = clip.muted;
        if ui.checkbox(&mut muted, "Muted").changed() { editor.adjust_selection("Mute", |c| c.muted = muted); }
    } else if has_sound && clip.link_id.is_some() {
        ui.label(RichText::new("Its sound is the linked clip on an audio track.").color(theme::TEXT_DIM).size(12.0));
    }
    let max_fade = clip.duration.as_seconds();
    let mut fade_in = clip.fade_in.as_seconds();
    let r = ui.add(Slider::new(&mut fade_in, 0.0..=max_fade).suffix(" s").max_decimals(2).text("Fade in"));
    dragged(editor, &r, "Fade", |p| p.adjust(id, |c| c.fade_in = Time::seconds(fade_in)));
    let mut fade_out = clip.fade_out.as_seconds();
    let r = ui.add(Slider::new(&mut fade_out, 0.0..=max_fade).suffix(" s").max_decimals(2).text("Fade out"));
    dragged(editor, &r, "Fade", |p| p.adjust(id, |c| c.fade_out = Time::seconds(fade_out)));

    if can_transition {
        widgets::section(ui, "Transition from the clip before");
        transition_ui(ui, editor, clip);
    }

    widgets::section(ui, "Clip");
    ui.horizontal_wrapped(|ui| {
        let unlocked = !track.locked;
        if widgets::tool_button(ui, "✂", "Split", "Split at the playhead", unlocked).clicked() { editor.split_at_playhead(); }
        if widgets::tool_button(ui, "⧉", "Duplicate", "Duplicate the clip", unlocked).clicked() { editor.duplicate_selection(); }
        if clip.link_id.is_some() {
            if widgets::tool_button(ui, "⛓", "Unlink", "Unlink picture and sound", unlocked).clicked() { editor.detach_or_unlink_selection(); }
        } else if track.kind == TrackKind::Video && item.kind == MediaKind::Video && item.has_audio && !clip.muted
            && widgets::tool_button(ui, "🔈", "Detach audio", "Put the sound on an audio track of its own", unlocked).clicked() {
            editor.detach_or_unlink_selection();
        }
        if widgets::tool_button(ui, "🗑", "Delete", "Delete the clip", unlocked).clicked() { editor.delete_selection(false); }
        if widgets::tool_button(ui, "⇤", "Ripple delete", "Delete the clip and close the gap", unlocked).clicked() { editor.delete_selection(true); }
    });
}

fn transition_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip) {
    let id = clip.id;
    let current = clip.transition_in;
    let mut kind: Option<TransitionKind> = current.map(|t| t.kind);
    let shown = kind.map(|k| k.title()).unwrap_or("None");
    egui::ComboBox::from_id_salt(("transition", id)).selected_text(shown).width(180.0).show_ui(ui, |ui| {
        ui.selectable_value(&mut kind, None, "None");
        for k in TransitionKind::ALL { ui.selectable_value(&mut kind, Some(k), k.title()); }
    });
    if kind != current.map(|t| t.kind) {
        let duration = current.map(|t| t.duration).unwrap_or(Time::seconds(1.0));
        editor.set_transition(id, kind.map(|kind| Transition { kind, duration }));
    }
    if let Some(t) = clip.transition_in {
        let mut secs = t.duration.as_seconds();
        let r = ui.add(Slider::new(&mut secs, 0.1..=clip.duration.as_seconds().max(0.1)).suffix(" s").max_decimals(2).text("Length"));
        dragged(editor, &r, "Transition", |p| p.set_transition(id, Some(Transition { kind: t.kind, duration: Time::seconds(secs) })));
    }
}

/// A slider or number field: dragging it is one undo step for the whole drag, a click or typed value one step.
fn dragged(editor: &mut Editor, r: &egui::Response, name: &str, change: impl FnOnce(&mut Project) -> Result<(), editor_core::EditError>) {
    if r.drag_started() { editor.begin_drag(); }
    if r.changed() {
        if editor.is_dragging() {
            let _ = editor.drag_update(change);
        } else {
            editor.edit(name, change);
        }
    }
    if r.drag_stopped() { editor.end_drag(name); }
}
