//! Effect Controls, the right panel: what the selected clip is and everything that can be changed on it, in cards
//! that fold (Title, Motion, Opacity, Effects, Volume, Fades, Speed, Transition, Clip). Each value has its number in
//! blue (drag it or double-click to type), a reset button and a slider under it; values that can be animated have
//! keyframe controls beside their name (keyframes.rs). Each change is one undo step; dragging a slider is one step
//! for the whole drag.

use super::media_bin::{kind_colour, kind_icon, kind_name};
use super::keyframes::{self, Target};
use super::titles::{self, TitleState};
use super::{icons, theme, widgets};
use crate::editor::looks::{self, ClipProperty, Effect};
use crate::editor::Editor;
use editor_core::masks::BlendMode;
use editor_core::{SlowMotionQuality, SpeedRampPreset};
use editor_core::{Clip, FitMode, Id, MediaKind, Project, Time, TrackKind, Transition, TransitionKind};
use egui::RichText;
use std::ops::RangeInclusive;

#[derive(Default)]
pub struct Inspector {
    /// The title being typed or recoloured, if any.
    title: TitleState,
    graphic: super::graphics_inspector::GraphicState,
    template: super::template_inspector::TemplateEditing,
    /// "Remove background (cutout)…" was pressed this frame; the editor screen runs it (the models and the masker
    /// are its).
    pub wants_cutout: bool,
}

const SPEEDS: [(f64, &str); 6] = [(0.25, "¼×"), (0.5, "½×"), (1.0, "1×"), (1.5, "1.5×"), (2.0, "2×"), (4.0, "4×")];

impl Inspector {
    /// `cards`: more cards after the clip's own (stabilise, tracking, reverse).
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, cards: impl FnOnce(&mut egui::Ui, &mut Editor)) {
        self.title.settle(ui.ctx(), editor);
        let Some(clip) = editor.selected_clip().cloned() else {
            nothing_selected(ui, editor.project());
            return;
        };
        // Wide enough: the values at the left, the clip's own small timeline at the right (as Premiere's), its
        // keyframes on each value's row.
        let full = ui.max_rect();
        let lane = (full.width() >= LANE_FROM_WIDTH).then(|| {
            let width = (full.width() * 0.36).round();
            egui::Rangef::new(full.right() - width, full.right())
        });
        let left = lane.map_or(full.width(), |l| l.min - full.left() - 1.0);
        let columns = Columns { name: (left * 0.42).clamp(150.0, 230.0), lane, narrow: left < 430.0 };
        ui.data_mut(|d| d.insert_temp(columns_id(), columns));
        if let Some(lane) = lane {
            let now = editor.playhead();
            let name = clip.title_text().map(|t| t.lines().next().unwrap_or("").to_string())
                .or_else(|| editor.project().media_item(clip.media_id).map(|m| m.name.clone())).unwrap_or_default();
            mini_ruler(ui, &clip, &name, lane, now, editor.project().settings.frame_rate);
        }
        let area = egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
            ui.set_max_width(left);
            if let Some(lane) = lane {
                // The lane's background, under the rows.
                let r = egui::Rect::from_x_y_ranges(lane, ui.clip_rect().y_range());
                ui.painter().rect_filled(r, 0, theme::SUNKEN);
                ui.painter().vline(lane.min - 0.5, r.y_range(), egui::Stroke::new(1.0_f32, theme::LINE));
            }
            clip_ui(ui, editor, &clip, &mut self.title, &mut self.graphic, &mut self.template, &mut self.wants_cutout);
            cards(ui, editor);
        });
        widgets::fade_bottom(ui, &area);
        // The playhead across the small timeline.
        if let Some(lane) = lane {
            let span = (clip.end() - clip.start).as_seconds().max(1e-6);
            let now = editor.playhead();
            if clip.start <= now && now <= clip.end() {
                let x = lane.min + ((now - clip.start).as_seconds() / span) as f32 * lane.span();
                ui.painter().vline(x, egui::Rangef::new(full.top(), area.inner_rect.bottom()), egui::Stroke::new(1.0_f32, theme::PLAYHEAD));
            }
        }
    }
}

/// The columns of Effect Controls this frame: the width of the names (stopwatch included), the small timeline at the
/// right if there is room, and whether the rows are too narrow for the keyframe controls beside the value.
#[derive(Clone, Copy, Debug)]
struct Columns { name: f32, lane: Option<egui::Rangef>, narrow: bool }

fn columns_id() -> egui::Id { egui::Id::new("effect-controls-columns") }

fn columns(ui: &egui::Ui) -> Columns {
    ui.data(|d| d.get_temp(columns_id())).unwrap_or(Columns { name: 150.0, lane: None, narrow: true })
}

/// From this width the panel shows the clip's small timeline at its right.
const LANE_FROM_WIDTH: f32 = 600.0;

/// The top of the small timeline: the clip's times along a ruler, and a bar with its name.
fn mini_ruler(ui: &mut egui::Ui, clip: &Clip, name: &str, lane: egui::Rangef, now: Time, rate: editor_core::FrameRate) {
    let (row, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 34.0), egui::Sense::hover());
    let p = ui.painter();
    let r = egui::Rect::from_x_y_ranges(lane, row.y_range());
    p.rect_filled(r, 0, theme::SURFACE);
    let span = (clip.end() - clip.start).as_seconds().max(1e-6);
    // About five times along it.
    let steps = 4;
    for i in 0..=steps {
        let f = i as f32 / steps as f32;
        let x = lane.min + f * lane.span();
        p.vline(x, egui::Rangef::new(r.top() + 12.0, r.top() + 17.0), egui::Stroke::new(1.0_f32, theme::LINE_STRONG));
        if i < steps {
            let t = clip.start + Time::seconds(span * f as f64);
            p.text(egui::pos2(x + 3.0, r.top() + 2.0), egui::Align2::LEFT_TOP, widgets::time_text(rate, t), theme::timecode(9.5), *theme::TEXT_DIM);
        }
    }
    let bar = egui::Rect::from_min_max(egui::pos2(lane.min, r.top() + 18.0), egui::pos2(lane.max, r.bottom() - 1.0));
    p.rect_filled(bar, 0, theme::HIGHLIGHT);
    if !name.is_empty() {
        p.with_clip_rect(bar).text(egui::pos2(bar.left() + 4.0, bar.center().y), egui::Align2::LEFT_CENTER, name.to_string(), egui::FontId::proportional(theme::SMALL_SIZE), egui::Color32::WHITE);
    }
    if clip.start <= now && now <= clip.end() {
        let x = lane.min + ((now - clip.start).as_seconds() / span) as f32 * lane.span();
        p.add(egui::Shape::convex_polygon(vec![egui::pos2(x - 4.0, r.top() + 11.0), egui::pos2(x + 4.0, r.top() + 11.0), egui::pos2(x, r.top() + 17.0)], theme::PLAYHEAD, egui::Stroke::NONE));
    }
}

fn nothing_selected(ui: &mut egui::Ui, p: &Project) {
    ui.add_space(8.0);
    ui.label(RichText::new("Select a clip on the timeline to change it.").color(theme::TEXT_DIM));
    ui.add_space(6.0);
    let s = &p.settings;
    widgets::card().show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.label(RichText::new("Project").font(theme::bold(theme::TEXT_SIZE + 0.5)));
        ui.add_space(4.0);
        egui::Grid::new("project-info").num_columns(2).spacing([12.0, 6.0]).show(ui, |ui| {
            let row = |ui: &mut egui::Ui, name: &str, value: String| {
                ui.label(RichText::new(name).color(theme::TEXT_DIM));
                ui.label(RichText::new(value).monospace().color(theme::ACCENT));
                ui.end_row();
            };
            row(ui, "Size", format!("{} × {}", s.width, s.height));
            row(ui, "Frame rate", widgets::rate_text(s.frame_rate));
            row(ui, "Length", widgets::time_text(s.frame_rate, p.duration()));
            row(ui, "Clips", p.tracks.iter().map(|t| t.clips.len()).sum::<usize>().to_string());
        });
    });
}

fn clip_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, title: &mut TitleState, graphic: &mut super::graphics_inspector::GraphicState,
           template: &mut super::template_inspector::TemplateEditing, wants_cutout: &mut bool) {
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
        // The kind's icon on a tile of its colour.
        let (tile, _) = ui.allocate_exact_size(egui::vec2(34.0, 34.0), egui::Sense::hover());
        ui.painter().rect_filled(tile, theme::RADIUS + 2, kind_colour(item.kind).gamma_multiply(0.22));
        ui.painter().rect_stroke(tile, theme::RADIUS + 2, egui::Stroke::new(1.0_f32, kind_colour(item.kind).gamma_multiply(0.45)), egui::StrokeKind::Inside);
        ui.painter().text(tile.center(), egui::Align2::CENTER_CENTER, kind_icon(item.kind), egui::FontId::proportional(16.0), kind_colour(item.kind));
        ui.add_space(4.0);
        ui.vertical(|ui| {
            ui.spacing_mut().item_spacing.y = 2.0;
            ui.add(egui::Label::new(RichText::new(name).font(theme::bold(theme::TEXT_SIZE + 1.0)).color(egui::Color32::WHITE)).truncate());
            let mut detail = format!("{} on {}", kind_name(item.kind), track.name);
            if track.locked { detail.push_str(" (locked)"); }
            if clip.link_id.is_some() { detail.push_str(" · linked"); }
            ui.add(egui::Label::new(RichText::new(detail).color(theme::TEXT_DIM).size(theme::SMALL_SIZE)).truncate());
        });
    });
    ui.add_space(4.0);
    // Where it sits, in small timecodes on a strip.
    egui::Frame::new().fill(*theme::SUNKEN).stroke(egui::Stroke::new(1.0_f32, theme::LINE)).corner_radius(theme::RADIUS)
        .inner_margin(egui::Margin::symmetric(8, 5)).show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.spacing_mut().item_spacing.y = 2.0;
            let times = format!("{}  –  {}", widgets::time_text(rate, clip.start), widgets::time_text(rate, clip.end()));
            ui.add(egui::Label::new(RichText::new(times).font(theme::timecode(theme::SMALL_SIZE)).color(theme::TEXT)).truncate())
                .on_hover_text("Where the clip starts and ends on the timeline");
            if timed {
                ui.add(egui::Label::new(RichText::new(format!("From {} in the media", widgets::time_text(rate, clip.source_start))).size(theme::SMALL_SIZE).color(theme::TEXT_DIM)).truncate());
            }
        });
    ui.add_space(8.0);

    // A placed template: its own card first, like Premiere's Essential Graphics.
    super::template_inspector::ui(ui, editor, clip, template);
    if track.kind == TrackKind::Video { group(ui, "Video", |ui| {
    if item.kind == MediaKind::Title && clip.title.is_some() {
        fold(ui, "Title", true, |ui| titles::ui(ui, editor, clip, title));
    }
    if editor.project().is_graphic(clip) {
        fold(ui, "Graphic", true, |ui| super::graphics_inspector::ui(ui, editor, clip, graphic));
    }
    {
        let playhead = editor.playhead();
        let anim = |p: ClipProperty| Some((clip, Target::Property(p)));
        fold(ui, "Motion", true, |ui| {
            let at = |p| looks::clip_value(clip, p, playhead);
            param(ui, editor, "Scale", at(ClipProperty::Scale) * 100.0, 10.0..=400.0, 100.0, |v| format!("{v:.0}%"),
                move |p, v| looks::set_clip_value(p, ClipProperty::Scale, id, v / 100.0, playhead), anim(ClipProperty::Scale));
            param(ui, editor, "Position X", at(ClipProperty::X) * 100.0, -100.0..=100.0, 0.0, |v| format!("{v:.1}%"),
                move |p, v| looks::set_clip_value(p, ClipProperty::X, id, v / 100.0, playhead), anim(ClipProperty::X));
            param(ui, editor, "Position Y", at(ClipProperty::Y) * 100.0, -100.0..=100.0, 0.0, |v| format!("{v:.1}%"),
                move |p, v| looks::set_clip_value(p, ClipProperty::Y, id, v / 100.0, playhead), anim(ClipProperty::Y));
            // A motion path: the position follows a smooth curve through its keyframes, as the iPad's.
            let keys = clip.clip_keyframes();
            if keys.x.len() >= 2 {
                let on = keys.motion_path.is_some();
                let mut want = on;
                if ui.checkbox(&mut want, "Smooth motion path").on_hover_text("The position follows a curve through its keyframes instead of straight lines").changed() {
                    editor.edit("Motion path", |p| p.set_motion_path(want, id));
                }
                if on {
                    // How the path goes through the keyframe at the playhead.
                    let at_playhead = keys.x.iter().find(|k| clip.key_position(k) == Some(playhead));
                    let current = at_playhead.and_then(|k| k.spatial).map(|s| s.interpolation).unwrap_or_default();
                    ui.horizontal(|ui| {
                        ui.label("Path point");
                        let mut chosen = None;
                        ui.add_enabled_ui(at_playhead.is_some(), |ui| {
                            egui::ComboBox::from_id_salt("path point kind").selected_text(current.title()).show_ui(ui, |ui| {
                                for kind in looks::SpatialInterpolation::ALL {
                                    if ui.selectable_label(kind == current, kind.title()).clicked() { chosen = Some(kind); }
                                }
                            });
                        });
                        if let Some(kind) = chosen { editor.edit("Path point", |p| p.set_spatial_interpolation(kind, id, &[playhead])); }
                    });
                }
            }
            param(ui, editor, "Rotation", at(ClipProperty::Rotation), -180.0..=180.0, 0.0, |v| format!("{v:.0}°"),
                move |p, v| looks::set_clip_value(p, ClipProperty::Rotation, id, v, playhead), anim(ClipProperty::Rotation));
            ui.horizontal(|ui| {
                name_cell(ui, "Fit");
                let tr = clip.transform;
                let mut fit = tr.fit;
                let combo = egui::ComboBox::from_id_salt(("fit", id)).selected_text(fit.title()).width(140.0).show_ui(ui, |ui| {
                    for f in FitMode::ALL { ui.selectable_value(&mut fit, f, f.title()); }
                });
                combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "How the picture fits the frame"));
                if fit != tr.fit { editor.adjust_selected("Fit", |c| c.transform.fit = fit); }
            });
        });
        fold(ui, "Opacity", true, |ui| {
            param(ui, editor, "Opacity", looks::clip_value(clip, ClipProperty::Opacity, playhead) * 100.0, 0.0..=100.0, 100.0,
                |v| format!("{v:.0}%"), move |p, v| looks::set_clip_value(p, ClipProperty::Opacity, id, v / 100.0, playhead),
                anim(ClipProperty::Opacity));
            ui.horizontal(|ui| {
                name_cell(ui, "Blend");
                let current = clip.blend();
                let mut mode = current;
                let combo = egui::ComboBox::from_id_salt(("blend", id)).selected_text(mode.title()).width(140.0).show_ui(ui, |ui| {
                    for m in BlendMode::ALL { ui.selectable_value(&mut mode, m, m.title()); }
                });
                combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "How the picture mixes with the tracks below"));
                if mode != current {
                    let ids = editor.selected_ids();
                    editor.edit("Blend mode", |p| { for &c in &ids { p.set_blend_mode(mode, c)?; } Ok(()) });
                }
            });
        });
        fold(ui, "Masks", true, |ui| {
            super::mask_controls::ui(ui, editor, clip, track.locked);
            // The subject cut out of its background (as the Clip menu's and the clip's right-click menu's).
            let blocked = super::subject_masker::SubjectMasker::cutout_blocked(editor, Some(clip.id));
            let r = widgets::flat_tool(ui, icons::SQUARE_USER, "Remove background (cutout)…", "Remove background (cutout)…", blocked.is_none(), true, None);
            let r = match blocked { Some(why) => r.on_disabled_hover_text(why), None => r.on_hover_text("Cut the subject out of its background: click it on the Program monitor") };
            if r.clicked() { *wants_cutout = true; }
        });
        effects_ui(ui, editor, clip, track.locked);
    }
    if let Some(color) = editor_core::hdr::media_color(&item).filter(|c| c.is_hdr()) {
        fold(ui, "HDR", true, |ui| hdr_ui(ui, editor, clip, color.title(), track.locked));
    }
    }); }
    if has_sound { group(ui, "Audio", |ui| {
    if plays_sound {
        fold(ui, "Volume", true, |ui| {
            let playhead = editor.playhead();
            param(ui, editor, "Volume", looks::clip_value(clip, ClipProperty::Volume, playhead) * 100.0, 0.0..=200.0, 100.0,
                |v| format!("{v:.0}%"), move |p, v| looks::set_clip_value(p, ClipProperty::Volume, id, v / 100.0, playhead),
                Some((clip, Target::Property(ClipProperty::Volume))));
            let mut muted = clip.muted;
            if ui.checkbox(&mut muted, "Muted").changed() { editor.adjust_selected("Mute", |c| c.muted = muted); }
        });
        fold(ui, "Audio effects", true, |ui| super::audio_effects::ui(ui, editor, clip, track.locked));
    } else if clip.link_id.is_some() {
        fold(ui, "Volume", false, |ui| {
            ui.label(RichText::new("Its sound is the linked clip on an audio track.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        });
    }
    if item.audio_stream_count() > 1 {
        fold(ui, "Sound tracks", true, |ui| streams_ui(ui, editor, clip, &item, track.locked));
    }
    }); }
    group(ui, "Clip", |ui| {
    fold(ui, "Fades", true, |ui| {
        let max_fade = clip.duration.as_seconds();
        param(ui, editor, "Fade in", clip.fade_in.as_seconds(), 0.0..=max_fade, 0.0, |v| format!("{v:.2} s"),
            move |p, v| p.adjust(id, |c| c.fade_in = Time::seconds(v)), None);
        param(ui, editor, "Fade out", clip.fade_out.as_seconds(), 0.0..=max_fade, 0.0, |v| format!("{v:.2} s"),
            move |p, v| p.adjust(id, |c| c.fade_out = Time::seconds(v)), None);
    });
    if timed {
        fold(ui, "Speed", true, |ui| {
            speed_presets(ui, editor, clip.speed);
            param(ui, editor, "Speed", clip.speed * 100.0, Project::SPEED_MIN * 100.0..=Project::SPEED_MAX * 100.0, 100.0,
                |v| format!("{v:.0}%"), move |p, v| p.set_speed(id, v / 100.0).map(|_| ()), None);
            if track.kind == TrackKind::Video { retime_ui(ui, editor, clip, item.kind == MediaKind::Video, track.locked); }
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
    });
}

/// A row of Effect Controls: this high, with a hairline under it.
const ROW_HEIGHT: f32 = 23.0;
/// Where the values' names start, from the left of a row; what's inside an effect is indented this much.
const BODY_INDENT: f32 = 54.0;

/// A hairline under a row, across the values and the small timeline.
fn row_line(ui: &egui::Ui, row: egui::Rect) {
    let right = columns(ui).lane.map_or(row.right(), |l| l.max);
    ui.painter().hline(egui::Rangef::new(row.left(), right), row.bottom() - 0.5, egui::Stroke::new(1.0_f32, theme::LANE_LINE));
}

/// A group of effects, as Premiere's "Video" and "Audio": a plain heading on a slightly lighter band that folds
/// the group; remembered while the app runs.
fn group(ui: &mut egui::Ui, title: &str, body: impl FnOnce(&mut egui::Ui)) {
    let id = ui.make_persistent_id(("group", title));
    let open = ui.data(|d| d.get_temp::<bool>(id)).unwrap_or(true);
    let (row, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), ROW_HEIGHT), egui::Sense::click());
    let right = columns(ui).lane.map_or(row.right(), |l| l.max);
    let band = egui::Rect::from_x_y_ranges(egui::Rangef::new(row.left(), right), row.y_range());
    ui.painter().rect_filled(band, 0, if r.hovered() { *theme::HOVER } else { *theme::SURFACE });
    ui.painter().text(egui::pos2(row.left() + 8.0, row.center().y), egui::Align2::LEFT_CENTER, title, egui::FontId::proportional(theme::TEXT_SIZE), *theme::TEXT);
    ui.painter().text(egui::pos2(row.right() - 12.0, row.center().y), egui::Align2::CENTER_CENTER, if open { icons::UP } else { icons::DOWN },
        egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
    row_line(ui, row);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, title));
    if r.clicked() { ui.data_mut(|d| d.insert_temp(id, !open)); }
    if open {
        ui.spacing_mut().item_spacing.y = 0.0;
        body(ui);
    }
}

/// An effect's row ("▾ fx Motion"): a chevron that folds it, the fx mark, its name; its settings under it, indented.
/// Remembered while the app runs.
pub(super) fn fold(ui: &mut egui::Ui, title: &str, open_at_first: bool, body: impl FnOnce(&mut egui::Ui)) {
    let id = ui.make_persistent_id(("fold", title));
    let open = ui.data(|d| d.get_temp::<bool>(id)).unwrap_or(open_at_first && !super::demo_scene::folded(title));
    let (row, r) = fx_row(ui, title, open, true, |_| {});
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, title));
    if r.clicked() { ui.data_mut(|d| d.insert_temp(id, !open)); }
    let _ = row;
    if open { body_frame(ui, body); }
}

/// What's inside an effect: indented to the names' column, a little room above and below loose controls.
fn body_frame(ui: &mut egui::Ui, body: impl FnOnce(&mut egui::Ui)) {
    egui::Frame::new().inner_margin(egui::Margin { left: BODY_INDENT as i8, right: 4, top: 0, bottom: 2 }).show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.spacing_mut().item_spacing.y = 2.0;
        body(ui);
    });
}

/// The heading row of an effect: chevron, fx (grey when the effect is off), name; `right` adds buttons at its right
/// end. Gives the row and its click (on the chevron and name).
fn fx_row(ui: &mut egui::Ui, title: &str, open: bool, on: bool, right: impl FnOnce(&mut egui::Ui)) -> (egui::Rect, egui::Response) {
    let (row, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), ROW_HEIGHT), egui::Sense::hover());
    let click = egui::Rect::from_min_max(row.min, egui::pos2(row.left() + 40.0 + 200.0f32.min(row.width() - 140.0).max(60.0), row.max.y));
    let r = ui.interact(click, ui.id().with(("fx-row", title)), egui::Sense::click());
    if r.hovered() { ui.painter().rect_filled(row, 0, theme::HOVER); }
    let p = ui.painter();
    let y = row.center().y;
    p.text(egui::pos2(row.left() + 10.0, y), egui::Align2::CENTER_CENTER, if open { icons::DOWN } else { icons::RIGHT }, egui::FontId::proportional(theme::SMALL_SIZE), *theme::TEXT_DIM);
    p.text(egui::pos2(row.left() + 20.0, y), egui::Align2::LEFT_CENTER, "fx", theme::bold(theme::SMALL_SIZE),
        if on { *theme::TEXT_DIM } else { theme::TEXT_FAINT.gamma_multiply(0.7) });
    p.text(egui::pos2(row.left() + 38.0, y), egui::Align2::LEFT_CENTER, title, egui::FontId::proportional(theme::TEXT_SIZE),
        if on { *theme::TEXT } else { *theme::TEXT_DIM });
    let buttons = egui::Rect::from_min_max(egui::pos2(row.right() - 160.0, row.top()), row.max);
    // A child of its own, so an effect with no buttons doesn't move the next row up.
    let mut child = ui.new_child(egui::UiBuilder::new().max_rect(buttons).layout(egui::Layout::right_to_left(egui::Align::Center)));
    child.spacing_mut().item_spacing.x = 0.0;
    right(&mut child);
    row_line(ui, row);
    (row, r)
}

/// One value, as a row of Premiere's Effect Controls: a chevron that shows its slider, the stopwatch (when it can be
/// animated), its name, the number in blue (drag it, or double-click to type), the keyframe controls while it is
/// animated, and a reset at the right end; its keyframes on the small timeline. Any change goes through `change` as
/// one undo step. An animated value can't be changed while the playhead is outside its clip.
#[allow(clippy::too_many_arguments)]
pub(super) fn param(ui: &mut egui::Ui, editor: &mut Editor, name: &str, value: f64, range: RangeInclusive<f64>, default: f64,
    show: impl Fn(f64) -> String + Copy, change: impl Fn(&mut Project, f64) -> Result<(), editor_core::EditError> + Copy,
    anim: Option<(&Clip, Target)>) {
    let enabled = !anim.is_some_and(|(clip, target)| keyframes::locked_out(editor, clip, target));
    // With several clips selected a change goes to all of them (multi_edit.rs), and a value that differs shows "—".
    let ids = editor.selected_ids();
    let now = editor.playhead();
    let slot = if ids.len() > 1 { super::multi_edit::Slot::of(anim.map(|(_, t)| t), name) } else { None };
    let mixed = slot.is_some_and(|s| super::multi_edit::is_mixed(editor.project(), &ids, s, now));
    let all = |p: &mut Project, v: f64| -> Result<(), editor_core::EditError> {
        change(p, v)?;
        if let Some(s) = slot { super::multi_edit::set_others(p, &ids, s, v, now); }
        Ok(())
    };
    let show = move |v: f64| if mixed { "—".to_string() } else { show(v) };
    let animated = anim.is_some_and(|(clip, target)| !target.keys(clip).is_empty());
    let cols = columns(ui);
    // Two effects can each have a "Radius": the value's own target tells them apart.
    let open_id = match anim { Some((clip, target)) => egui::Id::new(("param-open", clip.id, target)), None => ui.make_persistent_id(("param-open", name)) };
    let open = ui.data(|d| d.get_temp::<bool>(open_id)).unwrap_or(false);
    let (slot, _) = ui.allocate_exact_size(egui::vec2(ui.available_width(), ROW_HEIGHT), egui::Sense::hover());
    // The row reaches back to the effect's left edge: its chevron and stopwatch sit in the indent.
    let row = egui::Rect::from_min_max(egui::pos2(slot.left() - BODY_INDENT, slot.top()), egui::pos2(slot.right() + 4.0, slot.bottom()));
    let y = row.center().y;

    let chevron = egui::Rect::from_center_size(egui::pos2(row.left() + 26.0, y), egui::vec2(16.0, ROW_HEIGHT));
    let c = ui.interact(chevron, open_id.with("chevron"), egui::Sense::click());
    ui.painter().text(chevron.center(), egui::Align2::CENTER_CENTER, if open { icons::DOWN } else { icons::RIGHT },
        egui::FontId::proportional(theme::SMALL_SIZE), if c.hovered() { *theme::TEXT } else { *theme::TEXT_DIM });
    c.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, format!("{name} slider")));
    if c.on_hover_text(if open { "Hide the slider" } else { "Show the slider" }).clicked() { ui.data_mut(|d| d.insert_temp(open_id, !open)); }
    if let Some((clip, target)) = anim {
        keyframes::stopwatch(ui, egui::Rect::from_center_size(egui::pos2(row.left() + 42.0, y), egui::vec2(16.0, ROW_HEIGHT)), editor, clip, target, name);
    }
    paint_name(ui, name, egui::pos2(row.left() + BODY_INDENT, y), cols.name - BODY_INDENT - 6.0, if enabled { *theme::TEXT } else { *theme::TEXT_DIM });

    let value_rect = egui::Rect::from_min_max(egui::pos2(row.left() + cols.name, row.top()), egui::pos2(row.left() + cols.name + VALUE_WIDTH + 16.0, row.bottom()));
    let mut v = value;
    let r = scrub_number(&mut ui.new_child(egui::UiBuilder::new().max_rect(value_rect).layout(egui::Layout::left_to_right(egui::Align::Center))),
        enabled, &mut v, range.clone(), show, name);
    dragged(editor, &r, name, |p| all(p, v));
    let right = egui::Rect::from_min_max(egui::pos2(value_rect.right(), row.top()), egui::pos2(row.right() - 2.0, row.bottom()));
    {
        let mut ui = ui.new_child(egui::UiBuilder::new().max_rect(right).layout(egui::Layout::right_to_left(egui::Align::Center)));
        reset_button(&mut ui, editor, name, if mixed { default + 1.0 } else { value }, default, enabled, &all);
        if let (Some((clip, target)), false) = (anim, cols.narrow) {
            if animated {
                ui.allocate_ui_with_layout(egui::vec2(KEYFRAME_WIDTH, ROW_HEIGHT), egui::Layout::left_to_right(egui::Align::Center),
                    |ui| keyframes::controls(ui, editor, clip, target, name));
            }
        }
    }
    if let (Some(lane), Some((clip, target))) = (cols.lane, anim) {
        let now = editor.project().settings.frame_rate.snap(editor.playhead());
        keyframes::paint_lane(ui.painter(), clip, target, lane, y, now);
    }
    row_line(ui, row);

    if open || (animated && cols.narrow) {
        let mut slider_value = value;
        let mut slider = None;
        ui.horizontal(|ui| {
            ui.set_min_height(ROW_HEIGHT);
            ui.add_space(cols.name - BODY_INDENT);
            if let (Some((clip, target)), true) = (anim, animated && cols.narrow) { ui.scope(|ui| keyframes::controls(ui, editor, clip, target, name)); }
            if open {
                ui.add_space(4.0);
                ui.spacing_mut().item_spacing.x = 8.0;
                slider = Some(widgets::slider(ui, enabled, &mut slider_value, range.clone()));
            }
        });
        if let Some(r) = slider {
            r.widget_info(|| egui::WidgetInfo::slider(enabled, slider_value, name));
            let r = r.on_disabled_hover_text("Animated: move the playhead into the clip to change it");
            dragged(editor, &r, name, |p| all(p, slider_value));
        }
    }
    if let Some((clip, target)) = anim {
        let factor = target.display_factor();
        super::value_graph::ui(ui, editor, clip, target, name, |v| show(v * factor));
    }
}

/// A name in the names' column, cut short with "…" to fit `width`.
fn paint_name(ui: &egui::Ui, name: &str, at: egui::Pos2, width: f32, colour: egui::Color32) {
    let mut job = egui::text::LayoutJob::simple_singleline(name.to_string(), egui::FontId::proportional(theme::LABEL_SIZE), colour);
    job.wrap = egui::text::TextWrapping::truncate_at_width(width.max(10.0));
    let g = ui.painter().layout_job(job);
    ui.painter().galley(egui::pos2(at.x, at.y - g.size().y / 2.0), g, colour);
}

/// A setting's name in the names' column (inside an effect, before a drop-down or a box), so what follows it
/// starts where the numbers do.
fn name_cell(ui: &mut egui::Ui, name: &str) {
    let width = columns(ui).name - BODY_INDENT - ui.spacing().item_spacing.x;
    let (cell, _) = ui.allocate_exact_size(egui::vec2(width, ROW_HEIGHT), egui::Sense::hover());
    paint_name(ui, name, egui::pos2(cell.min.x, cell.center().y), width - 4.0, *theme::TEXT);
}

/// The number as Premiere shows it: blue, no box, a dotted line under it while the pointer is over it; drag
/// sideways to change it, double-click to type.
fn scrub_number(ui: &mut egui::Ui, enabled: bool, v: &mut f64, range: RangeInclusive<f64>, show: impl Fn(f64) -> String + Copy, name: &str) -> egui::Response {
    ui.scope(|ui| {
        let s = ui.style_mut();
        s.drag_value_text_style = egui::TextStyle::Monospace;
        s.visuals.override_text_color = Some(theme::ACCENT);
        for w in [&mut s.visuals.widgets.inactive, &mut s.visuals.widgets.hovered, &mut s.visuals.widgets.active] {
            w.weak_bg_fill = egui::Color32::TRANSPARENT;
            w.bg_fill = egui::Color32::TRANSPARENT;
            w.bg_stroke = egui::Stroke::NONE;
        }
        // As wide as the digits, so the numbers line up at their left as in Premiere.
        s.spacing.interact_size.x = 0.0;
        s.spacing.button_padding.x = 0.0;
        let r = ui.add_enabled(enabled, egui::DragValue::new(v).range(range.clone()).custom_formatter(move |v, _| show(v))
            .speed((range.end() - range.start()) / 400.0));
        if r.hovered() || r.dragged() {
            // A dotted underline under the digits.
            let y = r.rect.center().y + 7.0;
            let mut x = r.rect.min.x + 2.0;
            while x < r.rect.max.x - 2.0 {
                ui.painter().hline(egui::Rangef::new(x, (x + 2.0).min(r.rect.max.x - 2.0)), y, egui::Stroke::new(1.0_f32, theme::ACCENT));
                x += 4.0;
            }
            ui.ctx().set_cursor_icon(egui::CursorIcon::ResizeHorizontal);
        }
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::DragValue, enabled, name));
        r.on_hover_text("Drag sideways to change, double-click to type")
    }).inner
}

/// The reset button, the same size in every row; grey while the value is at its usual setting.
fn reset_button(ui: &mut egui::Ui, editor: &mut Editor, name: &str, value: f64, default: f64, enabled: bool,
    change: &dyn Fn(&mut Project, f64) -> Result<(), editor_core::EditError>) {
    let changed = (value - default).abs() > 1e-9;
    let can_reset = changed && enabled;
    let reset = ui.add_enabled(can_reset, egui::Button::new(RichText::new(icons::RESET).size(theme::ICON_SIZE - 1.0)
        .color(if can_reset { *theme::TEXT_DIM } else { theme::TEXT_FAINT.gamma_multiply(0.6) })).frame_when_inactive(false)
        .min_size(egui::vec2(RESET_WIDTH, theme::CONTROL - 2.0)));
    reset.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, can_reset, format!("Reset {name}")));
    let reset = reset.on_hover_text(format!("Reset {name}"));
    if reset.clicked() { editor.edit(&format!("Reset {name}"), |p| change(p, default)); }
}

/// The columns of a value's row: the number and the reset.
const VALUE_WIDTH: f32 = 64.0;
const RESET_WIDTH: f32 = 22.0;
/// The keyframe controls of an animated value: ◀ ◆ ▶, its curve and its graph.
const KEYFRAME_WIDTH: f32 = 104.0;

// MARK: The effect stack

/// The clip's effects in order, each a card that folds, with its on/off switch, its place in the order and
/// Remove, and its settings (each can be animated).
/// A file with several sound tracks (OBS: the game, the microphone, voice chat): which one the clip plays, or all
/// mixed, and turning the sound into a clip for every track, or back into one.
fn streams_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, item: &editor_core::MediaItem, locked: bool) {
    let id = clip.id;
    let count = item.audio_stream_count();
    let label_of = |i: i64| item.audio_stream(i).map_or_else(|| format!("Track {}", i + 1), |s| s.label());
    let shown = if clip.plays_all_audio_streams() { "All tracks mixed".to_string() } else { label_of(clip.audio_stream_index()) };
    ui.add_enabled_ui(!locked, |ui| {
        let mut chosen: Option<Option<i64>> = None;
        ui.horizontal(|ui| {
            name_cell(ui, "Plays");
            let combo = egui::ComboBox::from_id_salt(("streams", id)).selected_text(shown).width(ui.available_width() - 8.0).show_ui(ui, |ui| {
                for i in 0..count { if ui.selectable_label(!clip.plays_all_audio_streams() && clip.audio_stream_index() == i, label_of(i)).clicked() { chosen = Some(Some(i)); } }
                if ui.selectable_label(clip.plays_all_audio_streams(), "All tracks mixed").clicked() { chosen = Some(Some(Clip::ALL_AUDIO_STREAMS)); }
            });
            combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "Which sound track the clip plays"));
        });
        if let Some(stream) = chosen { editor.edit("Sound track", |p| p.set_audio_stream(id, stream)); }
        ui.horizontal(|ui| {
            if ui.button("One clip for each track").on_hover_text("Each sound track becomes a clip of its own on its own audio track, linked with this one").clicked() {
                editor.edit("Separate sound tracks", |p| p.separate_audio_streams(id).map(|_| ()));
            }
            if ui.button("Merge into one clip").on_hover_text("One clip plays every sound track mixed; the others go").clicked() {
                editor.edit("Merge sound tracks", |p| p.merge_audio_streams(id).map(|_| ()));
            }
        });
    });
}

fn effects_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, locked: bool) {
    let list = looks::effects(clip);
    if list.is_empty() { return; }
    // Several clips selected: the effects they all have (matched by kind, in order), without moving them about.
    let ids = editor.selected_ids();
    let multi = ids.len() > 1;
    let shared = super::multi_edit::shared_effects(editor.project(), &ids);
    let count = if multi { 1 } else { list.len() };
    for (index, effect) in list.into_iter().enumerate() {
        if multi && !shared.contains(&index) { continue; }
        match effect {
            Some(effect) if effect.info().is_some() => effect_card(ui, editor, clip, index, count, &effect, locked),
            _ => {
                // An effect from a newer iPad app: kept in the project as it is.
                fx_row(ui, &format!("An effect this version can't show ({})", index + 1), false, false, |_| {});
            }
        }
    }
    body_frame(ui, |ui| { ui.horizontal(|ui| { super::effect_presets::save_button(ui, clip); }); });
}

fn effect_card(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, index: usize, count: usize, effect: &Effect, locked: bool) {
    let Some(kind) = effect.info() else { return };
    let (clip_id, effect_id) = (clip.id, effect.id);
    let open_id = ui.make_persistent_id(("effect-open", effect_id));
    let open = ui.data(|d| d.get_temp::<bool>(open_id)).unwrap_or(true);
    let can = !locked;
    let mut action: Option<EffectAction> = None;
    let title = kind.title;
    let (_, head) = fx_row(ui, title, open, effect.enabled, |ui| {
        if widgets::icon_button(ui, icons::TRASH, &format!("Remove {title}"), can).clicked() { action = Some(EffectAction::Remove); }
        if count > 1 {
            if widgets::icon_button(ui, icons::ARROW_DOWN, &format!("Move {title} down"), can && index + 1 < count).clicked() {
                action = Some(EffectAction::Move(index + 1));
            }
            if widgets::icon_button(ui, icons::ARROW_UP, &format!("Move {title} up"), can && index > 0).clicked() {
                action = Some(EffectAction::Move(index.saturating_sub(1)));
            }
        }
        let label = format!("{title} on");
        if switch(ui, effect.enabled, can, &label).clicked() { action = Some(EffectAction::Enable(!effect.enabled)); }
    });
    head.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::CollapsingHeader, true, open, format!("{title}, effect {}", index + 1)));
    let head = head.on_hover_text(if open { "Fold" } else { "Show its settings" });
    if head.clicked() { ui.data_mut(|d| d.insert_temp(open_id, !open)); }
    head.context_menu(|ui| {
        if widgets::menu_item(ui, "Move up", "", can && index > 0) { action = Some(EffectAction::Move(index - 1)); }
        if widgets::menu_item(ui, "Move down", "", can && index + 1 < count) { action = Some(EffectAction::Move(index + 1)); }
        if widgets::menu_item(ui, if effect.enabled { "Turn off" } else { "Turn on" }, "", can) { action = Some(EffectAction::Enable(!effect.enabled)); }
        ui.separator();
        if widgets::menu_item(ui, "Remove", "", can) { action = Some(EffectAction::Remove); }
    });
    if open {
        body_frame(ui, |ui| {
            let playhead = editor.playhead();
            let source = clip.source_time(playhead);
            for p in kind.params {
                let key = p.key;
                let animated = !effect.keys(key).is_empty();
                let stepped = kind.raw == "motionBlur" && key == "quality";
                let unit = p.unit;
                let value = effect.value(key, source);
                let value = if stepped { value.round() } else { value };
                param(ui, editor, p.title, value, p.min..=p.max, p.default,
                    move |v| if stepped { format!("{v:.0}") } else { number(v, unit) },
                    move |pr, v| looks::set_effect_parameter(pr, key, effect_id, clip_id, if stepped { v.round() } else { v },
                        animated.then_some(playhead)),
                    Some((clip, Target::Effect { effect: effect_id, key })));
                if stepped {
                    let hint = match value as i64 { 1 => "Clip transforms only", 2 => "Optical flow at quarter resolution", _ => "Optical flow at half resolution" };
                    ui.label(RichText::new(hint).color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
                }
            }
        });
    }
    let ids = editor.selected_ids();
    match action {
        Some(EffectAction::Remove) => {
            editor.edit("Remove effect", |p| {
                super::multi_edit::card_action_others(p, &ids, effect_id, super::multi_edit::CardAction::Remove);
                looks::remove_effect(p, effect_id, clip_id)
            });
        }
        Some(EffectAction::Move(to)) => { editor.edit("Move effect", |p| looks::move_effect(p, effect_id, clip_id, to)); }
        Some(EffectAction::Enable(on)) => {
            editor.edit("Toggle effect", |p| {
                super::multi_edit::card_action_others(p, &ids, effect_id, super::multi_edit::CardAction::Enable(on));
                looks::set_effect_enabled(p, effect_id, clip_id, on)
            });
        }
        None => {}
    }
}

enum EffectAction { Remove, Move(usize), Enable(bool) }

/// A number with up to two decimals and its unit: "10px", "0.25", "180°".
fn number(v: f64, unit: &str) -> String {
    let s = format!("{v:.2}");
    let s = s.trim_end_matches('0').trim_end_matches('.');
    format!("{s}{unit}")
}

/// A small on/off switch, lit when on.
pub(super) fn switch(ui: &mut egui::Ui, on: bool, enabled: bool, label: &str) -> egui::Response {
    let size = egui::vec2(theme::CONTROL * 1.4, theme::CONTROL * 0.62);
    let (rect, r) = ui.allocate_exact_size(egui::vec2(size.x + 4.0, theme::CONTROL), if enabled { egui::Sense::click() } else { egui::Sense::hover() });
    let track = egui::Rect::from_center_size(rect.center(), size);
    let t = ui.ctx().animate_bool(r.id, on);
    let fill = if on { theme::ACCENT_DIM.lerp_to_gamma(theme::ACCENT, 0.35) } else { *theme::LINE };
    let fill = if enabled { fill } else { fill.gamma_multiply(0.5) };
    let p = ui.painter();
    p.rect(track, size.y / 2.0, fill, egui::Stroke::new(1.0_f32, if r.hovered() && enabled { theme::ACCENT } else { *theme::LINE }), egui::StrokeKind::Inside);
    let x = egui::lerp(track.min.x + size.y / 2.0..=track.max.x - size.y / 2.0, t);
    p.circle_filled(egui::pos2(x, track.center().y), size.y / 2.0 - 2.0, if on { egui::Color32::WHITE } else { *theme::TEXT_DIM });
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, enabled, on, label));
    r.on_hover_text(if on { "On: click to turn it off" } else { "Off: click to turn it on" })
}

/// An HDR clip: what it was recorded in, and how it is brought down to SDR (in an SDR project or export).
fn hdr_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, recorded: &str, locked: bool) {
    use editor_core::hdr::{clip_tone_mapping, HdrToneMapping};
    let id = clip.id;
    ui.label(RichText::new(format!("Recorded in {recorded}")).color(theme::TEXT_DIM));
    ui.horizontal(|ui| {
        name_cell(ui, "Tone mapping");
        let current = clip_tone_mapping(clip).unwrap_or(HdrToneMapping::Automatic);
        let mut method = current;
        ui.add_enabled_ui(!locked, |ui| {
            let combo = egui::ComboBox::from_id_salt(("tonemap", id)).selected_text(method.title()).width(160.0).show_ui(ui, |ui| {
                for m in HdrToneMapping::ALL { ui.selectable_value(&mut method, m, m.title()); }
            });
            combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, !locked, "How this HDR clip is brought down to SDR"));
        });
        if method != current { editor.edit("Tone mapping", |p| p.set_tone_mapping(Some(method), id)); }
    });
    if editor.project().settings.dynamic_range.is_hdr() {
        ui.label(RichText::new("Used when exporting in SDR; the project itself is HDR.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
    }
}

/// ¼× to 4×, as buttons sharing the row's width equally.
/// Speed ramps, the slow-motion method and a freeze frame at the playhead: the rest of a video clip's timing.
fn retime_ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, is_video: bool, locked: bool) {
    let id: Id = clip.id;
    let playhead = editor.playhead();
    ui.add_space(2.0);
    ui.label(RichText::new("Speed ramp").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
    ui.horizontal_wrapped(|ui| {
        for preset in SpeedRampPreset::ALL {
            let b = ui.add_enabled(!locked && !clip.freeze, egui::Button::new(preset.title()).min_size(egui::vec2(0.0, theme::CONTROL)));
            if b.clicked() { editor.edit("Speed ramp", |p| p.apply_speed_ramp_preset(preset, id, Some(playhead)).map(|_| ())); }
        }
        let b = ui.add_enabled(!locked && clip.speed_ramp.is_some(), egui::Button::new("Clear ramp").min_size(egui::vec2(0.0, theme::CONTROL)));
        if b.clicked() { editor.edit("Clear speed ramp", |p| p.clear_speed_ramp(id).map(|_| ())); }
    });
    ui.horizontal(|ui| {
        name_cell(ui, "Slow motion");
        let mut quality = clip.slow_motion_quality;
        let combo = egui::ComboBox::from_id_salt(("slowmo", id)).selected_text(quality.title()).width(140.0).show_ui(ui, |ui| {
            for q in SlowMotionQuality::ALL { ui.selectable_value(&mut quality, q, q.title()); }
        });
        combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "How slow motion fills in the frames between"));
        if quality != clip.slow_motion_quality { editor.edit("Slow motion quality", |p| p.set_slow_motion_quality(id, quality)); }
    });
    let inside = playhead > clip.start && playhead < clip.end();
    let can = is_video && !locked && !clip.freeze && inside;
    let b = ui.add_enabled(can, egui::Button::new("Freeze frame (2 s)").min_size(egui::vec2(0.0, theme::CONTROL)));
    let b = b.on_hover_text("Hold the picture at the playhead for two seconds");
    if b.clicked() { editor.edit("Freeze frame", |p| p.freeze_frame(playhead, Time::seconds(2.0), Some(id)).map(|_| ())); }
}

fn speed_presets(ui: &mut egui::Ui, editor: &mut Editor, speed: f64) {
    ui.horizontal(|ui| {
        let gap = 4.0;
        ui.spacing_mut().item_spacing.x = gap;
        ui.spacing_mut().button_padding.x = 2.0;
        let width = ((ui.available_width() - gap * (SPEEDS.len() as f32 - 1.0)) / SPEEDS.len() as f32).floor();
        for (value, label) in SPEEDS {
            let on = (speed - value).abs() < 1e-6;
            let text = RichText::new(label).size(theme::TEXT_SIZE).color(if on { theme::ACCENT } else { *theme::TEXT });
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
        let rate = editor.project().settings.frame_rate;
        let duration = current.map(|t| t.duration).unwrap_or_else(|| crate::prefs::transition_length(rate));
        editor.set_transition(id, kind.map(|kind| Transition::new(kind, duration)));
    }
    if let Some(t) = clip.transition_in {
        ui.add_space(4.0);
        // A new length keeps the transition's kind and curve.
        param(ui, editor, "Length", t.duration.as_seconds(), 0.1..=clip.duration.as_seconds().max(0.1), 1.0, |v| format!("{v:.2} s"),
            move |p, v| p.set_transition(id, Some(Transition { duration: Time::seconds(v), ..t })), None);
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
