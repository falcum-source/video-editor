//! Effect Controls, the right panel: what the selected clip is and everything that can be changed on it, in cards
//! that fold (Motion, Opacity, Volume, Fades, Speed, Transition, Clip). Each value has its number in blue (drag it
//! or double-click to type), a reset button and a slider under it. Each change is one undo step; dragging a slider
//! is one step for the whole drag.

use super::media_bin::{kind_colour, kind_icon, kind_name};
use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::{Clip, FitMode, Id, MediaKind, Project, Time, TrackKind, Transition, TransitionKind};
use egui::{RichText, Slider};
use std::ops::RangeInclusive;

#[derive(Default)]
pub struct Inspector;

const SPEEDS: [(f64, &str); 6] = [(0.25, "¼×"), (0.5, "½×"), (1.0, "1×"), (1.5, "1.5×"), (2.0, "2×"), (4.0, "4×")];

impl Inspector {
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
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
    ui.add_space(8.0);
    ui.label(RichText::new("Select a clip on the timeline to change it.").color(theme::TEXT_DIM));
    ui.add_space(6.0);
    let s = &p.settings;
    widgets::card().show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.label(RichText::new("Project").font(theme::bold(14.0)));
        ui.add_space(4.0);
        egui::Grid::new("project-info").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
            let row = |ui: &mut egui::Ui, name: &str, value: String| {
                ui.label(RichText::new(name).color(theme::TEXT_DIM));
                ui.label(RichText::new(value).monospace().color(theme::ACCENT));
                ui.end_row();
            };
            row(ui, "Size", format!("{} × {}", s.width, s.height));
            row(ui, "Frame rate", widgets::rate_text(s.frame_rate));
            row(ui, "Length", s.frame_rate.timecode(p.duration()));
            row(ui, "Clips", p.tracks.iter().map(|t| t.clips.len()).sum::<usize>().to_string());
        });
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
    let timed = matches!(item.kind, MediaKind::Video | MediaKind::Audio);

    ui.add_space(8.0);
    let name = clip.title_text().map(|t| t.lines().next().unwrap_or("").to_string()).unwrap_or_else(|| item.name.clone());
    ui.horizontal(|ui| {
        ui.label(RichText::new(kind_icon(item.kind)).size(18.0).color(kind_colour(item.kind)));
        ui.vertical(|ui| {
            ui.spacing_mut().item_spacing.y = 2.0;
            ui.add(egui::Label::new(RichText::new(name).font(theme::bold(15.0)).color(egui::Color32::WHITE)).truncate());
            let mut detail = format!("{} on {}", kind_name(item.kind), track.name);
            if track.locked { detail.push_str(" (locked)"); }
            if clip.link_id.is_some() { detail.push_str(" · linked"); }
            ui.add(egui::Label::new(RichText::new(detail).color(theme::TEXT_DIM).size(12.0)).truncate());
        });
    });
    ui.add_space(4.0);
    // Where it sits, in small grey timecodes.
    let times = format!("{} – {}", rate.timecode(clip.start), rate.timecode(clip.end()));
    ui.add(egui::Label::new(RichText::new(times).monospace().size(11.5).color(theme::TEXT_DIM)).truncate())
        .on_hover_text("Where the clip starts and ends on the timeline");
    if timed {
        ui.add(egui::Label::new(RichText::new(format!("From {} in the media", rate.timecode(clip.source_start))).size(11.5).color(theme::TEXT_DIM)).truncate());
    }
    ui.add_space(6.0);

    if track.kind == TrackKind::Video {
        fold(ui, "Motion", true, |ui| {
            let tr = clip.transform;
            param(ui, editor, "Scale", tr.scale * 100.0, 10.0..=400.0, 100.0, |v| format!("{v:.0}%"),
                move |p, v| p.adjust(id, |c| c.transform.scale = v / 100.0));
            param(ui, editor, "Position X", tr.x * 100.0, -100.0..=100.0, 0.0, |v| format!("{v:.1}%"),
                move |p, v| p.adjust(id, |c| c.transform.x = v / 100.0));
            param(ui, editor, "Position Y", tr.y * 100.0, -100.0..=100.0, 0.0, |v| format!("{v:.1}%"),
                move |p, v| p.adjust(id, |c| c.transform.y = v / 100.0));
            param(ui, editor, "Rotation", tr.rotation, -180.0..=180.0, 0.0, |v| format!("{v:.0}°"),
                move |p, v| p.adjust(id, |c| c.transform.rotation = v));
            ui.horizontal(|ui| {
                ui.label(RichText::new("Fit").color(theme::TEXT_DIM));
                let mut fit = tr.fit;
                let combo = egui::ComboBox::from_id_salt(("fit", id)).selected_text(fit.title()).width(140.0).show_ui(ui, |ui| {
                    for f in FitMode::ALL { ui.selectable_value(&mut fit, f, f.title()); }
                });
                combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "How the picture fits the frame"));
                if fit != tr.fit { editor.adjust_selection("Fit", |c| c.transform.fit = fit); }
            });
        });
        fold(ui, "Opacity", true, |ui| {
            param(ui, editor, "Opacity", clip.opacity * 100.0, 0.0..=100.0, 100.0, |v| format!("{v:.0}%"),
                move |p, v| p.adjust(id, |c| c.opacity = v / 100.0));
        });
    }
    if has_sound && plays_sound {
        fold(ui, "Volume", true, |ui| {
            param(ui, editor, "Volume", clip.volume * 100.0, 0.0..=200.0, 100.0, |v| format!("{v:.0}%"),
                move |p, v| p.adjust(id, |c| c.volume = v / 100.0));
            let mut muted = clip.muted;
            if ui.checkbox(&mut muted, "Muted").changed() { editor.adjust_selection("Mute", |c| c.muted = muted); }
        });
    } else if has_sound && clip.link_id.is_some() {
        fold(ui, "Volume", false, |ui| {
            ui.label(RichText::new("Its sound is the linked clip on an audio track.").color(theme::TEXT_DIM).size(12.0));
        });
    }
    fold(ui, "Fades", true, |ui| {
        let max_fade = clip.duration.as_seconds();
        param(ui, editor, "Fade in", clip.fade_in.as_seconds(), 0.0..=max_fade, 0.0, |v| format!("{v:.2} s"),
            move |p, v| p.adjust(id, |c| c.fade_in = Time::seconds(v)));
        param(ui, editor, "Fade out", clip.fade_out.as_seconds(), 0.0..=max_fade, 0.0, |v| format!("{v:.2} s"),
            move |p, v| p.adjust(id, |c| c.fade_out = Time::seconds(v)));
    });
    if timed {
        fold(ui, "Speed", true, |ui| {
            speed_presets(ui, editor, clip.speed);
            param(ui, editor, "Speed", clip.speed * 100.0, Project::SPEED_MIN * 100.0..=Project::SPEED_MAX * 100.0, 100.0,
                |v| format!("{v:.0}%"), move |p, v| p.set_speed(id, v / 100.0).map(|_| ()));
        });
    }
    if can_transition {
        fold(ui, "Transition", true, |ui| transition_ui(ui, editor, clip));
    }
    fold(ui, "Clip", true, |ui| {
        ui.horizontal_wrapped(|ui| {
            let unlocked = !track.locked;
            let b = |ui: &mut egui::Ui, icon: &str, text: &str, label: &str| {
                let r = widgets::flat_tool(ui, icon, text, label, unlocked, true, None);
                r.on_hover_text(label).clicked()
            };
            if b(ui, icons::SCISSORS, "Split", "Split at the playhead") { editor.split_at_playhead(); }
            if b(ui, icons::COPY, "Duplicate", "Duplicate the clip") { editor.duplicate_selection(); }
            if clip.link_id.is_some() {
                if b(ui, icons::UNLINK, "Unlink", "Unlink picture and sound") { editor.detach_or_unlink_selection(); }
            } else if track.kind == TrackKind::Video && item.kind == MediaKind::Video && item.has_audio && !clip.muted
                && b(ui, icons::WAVEFORM, "Detach audio", "Put the sound on an audio track of its own") {
                editor.detach_or_unlink_selection();
            }
            if b(ui, icons::TRASH, "Delete", "Delete the clip") { editor.delete_selection(false); }
            if b(ui, icons::RIPPLE, "Ripple delete", "Delete the clip and close the gap") { editor.delete_selection(true); }
        });
    });
}

/// A card with a title that folds it open and shut ("▼ Motion"); remembered while the app runs.
fn fold(ui: &mut egui::Ui, title: &str, open_at_first: bool, body: impl FnOnce(&mut egui::Ui)) {
    let id = ui.make_persistent_id(("fold", title));
    let open = ui.data(|d| d.get_temp::<bool>(id)).unwrap_or(open_at_first);
    widgets::card().inner_margin(egui::Margin { left: 6, right: 6, top: 1, bottom: if open { 4 } else { 1 } }).show(ui, |ui| {
        ui.set_width(ui.available_width());
        let caption = format!("{}  {title}", if open { icons::DOWN } else { icons::RIGHT });
        let head = ui.add(egui::Button::new(RichText::new(caption).font(theme::bold(theme::TEXT_SIZE)).color(egui::Color32::WHITE))
            .frame_when_inactive(false).min_size(egui::vec2(ui.available_width(), theme::ROW)));
        // The button's words sit at its left, like a heading.
        head.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, title));
        if head.clicked() { ui.data_mut(|d| d.insert_temp(id, !open)); }
        if open {
            ui.painter().hline(ui.max_rect().x_range(), head.rect.max.y + 2.0, egui::Stroke::new(1.0_f32, theme::LINE));
            ui.add_space(3.0);
            body(ui);
        }
    });
    ui.add_space(3.0);
}

/// One value: its name, the number in blue (drag it, or double-click to type), a reset button, and a slider under
/// it. Any change goes through `change` as one undo step.
#[allow(clippy::too_many_arguments)]
fn param(ui: &mut egui::Ui, editor: &mut Editor, name: &str, value: f64, range: RangeInclusive<f64>, default: f64,
    show: impl Fn(f64) -> String + Copy, change: impl Fn(&mut Project, f64) -> Result<(), editor_core::EditError> + Copy) {
    let mut v = value;
    ui.horizontal(|ui| {
        ui.label(name);
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            let changed = (value - default).abs() > 1e-9;
            let reset = ui.add_enabled(changed, egui::Button::new(RichText::new(icons::RESET).size(14.0)).frame_when_inactive(false)
                .min_size(egui::vec2(theme::CONTROL, theme::CONTROL - 4.0)));
            reset.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, changed, format!("Reset {name}")));
            let reset = reset.on_hover_text(format!("Reset {name}"));
            if reset.clicked() { editor.edit(&format!("Reset {name}"), |p| change(p, default)); }
            ui.scope(|ui| {
                let s = ui.style_mut();
                s.drag_value_text_style = egui::TextStyle::Monospace;
                s.visuals.override_text_color = Some(theme::ACCENT);
                s.visuals.widgets.inactive.weak_bg_fill = egui::Color32::TRANSPARENT;
                s.visuals.widgets.inactive.bg_stroke = egui::Stroke::NONE;
                let r = ui.add(egui::DragValue::new(&mut v).range(range.clone()).custom_formatter(move |v, _| show(v))
                    .speed((range.end() - range.start()) / 400.0));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, true, name));
                dragged(editor, &r, name, |p| change(p, v));
            });
        });
    });
    let mut s = value;
    ui.spacing_mut().slider_width = ui.available_width();
    // A smaller round thumb than egui's usual.
    ui.spacing_mut().interact_size.y = 14.0;
    let r = ui.add(Slider::new(&mut s, range).show_value(false));
    r.widget_info(|| egui::WidgetInfo::slider(true, s, name));
    dragged(editor, &r, name, |p| change(p, s));
    ui.add_space(1.0);
}

/// ¼× to 4×, as buttons sharing the row's width equally.
fn speed_presets(ui: &mut egui::Ui, editor: &mut Editor, speed: f64) {
    ui.horizontal(|ui| {
        let gap = 4.0;
        ui.spacing_mut().item_spacing.x = gap;
        ui.spacing_mut().button_padding.x = 2.0;
        let width = ((ui.available_width() - gap * (SPEEDS.len() as f32 - 1.0)) / SPEEDS.len() as f32).floor();
        for (value, label) in SPEEDS {
            let on = (speed - value).abs() < 1e-6;
            let text = RichText::new(label).size(13.0).color(if on { theme::ACCENT } else { theme::TEXT });
            let b = ui.add(egui::Button::new(text).selected(on).min_size(egui::vec2(width, theme::CONTROL)));
            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("Speed {label}")));
            if b.clicked() { editor.set_speed(value); }
        }
    });
    ui.add_space(4.0);
}

fn transition_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip) {
    let id: Id = clip.id;
    let current = clip.transition_in;
    let mut kind: Option<TransitionKind> = current.map(|t| t.kind);
    let shown = kind.map(|k| k.title()).unwrap_or("None");
    let combo = egui::ComboBox::from_id_salt(("transition", id)).selected_text(shown).width(ui.available_width() - 8.0).show_ui(ui, |ui| {
        ui.selectable_value(&mut kind, None, "None");
        for k in TransitionKind::ALL { ui.selectable_value(&mut kind, Some(k), k.title()); }
    });
    combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Transition from the clip before"));
    if kind != current.map(|t| t.kind) {
        let duration = current.map(|t| t.duration).unwrap_or(Time::seconds(1.0));
        editor.set_transition(id, kind.map(|kind| Transition::new(kind, duration)));
    }
    if let Some(t) = clip.transition_in {
        ui.add_space(4.0);
        // A new length keeps the transition's kind and curve.
        param(ui, editor, "Length", t.duration.as_seconds(), 0.1..=clip.duration.as_seconds().max(0.1), 1.0, |v| format!("{v:.2} s"),
            move |p, v| p.set_transition(id, Some(Transition { duration: Time::seconds(v), ..t })));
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
