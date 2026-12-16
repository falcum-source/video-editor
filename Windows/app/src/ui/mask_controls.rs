//! The Masks section of Effect Controls (as the iPad's mask inspector, Masks.swift): add a rectangle or an ellipse,
//! then per mask its mode (cut the picture to it, or blur or pixelate what is inside), Invert, and its numbers,
//! each with keyframes, the curve editor and the value graph. "Edit on monitor" shows its outline and points on the
//! Program monitor to drag (program_handles.rs). Each change is one undo step.

use super::inspector::param;
use super::keyframes::Target;
use super::program_handles;
use super::{icons, theme, widgets};
use crate::editor::Editor;
use editor_core::masks::{Mask, MaskMode, MaskParameter, MaskShape};
use editor_core::Clip;
use egui::RichText;

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, locked: bool) {
    let id = clip.id;
    ui.horizontal(|ui| {
        for shape in [MaskShape::Rectangle, MaskShape::Ellipse] {
            let words = format!("{}  {}", icons::PLUS, shape.title());
            if widgets::plain_button(ui, &words, &format!("Add a {} mask", shape.title().to_lowercase()), !locked).clicked() {
                let mut made = None;
                editor.edit("Add mask", |p| { made = Some(p.add_mask(shape, id)?.id); Ok(()) });
                if let Some(mask) = made { program_handles::set_editing_mask(ui.ctx(), Some((id, mask))); }
            }
        }
    });
    let masks = clip.mask_list();
    if masks.is_empty() {
        ui.label(RichText::new("No masks. A mask keeps part of the picture, or blurs or pixelates it (to hide a face or a plate).")
            .color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
        return;
    }
    let playhead = editor.playhead();
    let editing = program_handles::editing_mask(ui.ctx());
    for (n, mask) in masks.into_iter().enumerate() {
        ui.add_space(6.0);
        let Some(mask) = mask else {
            ui.label(RichText::new(format!("Mask {}: made by a newer version; kept as it is", n + 1)).color(theme::TEXT_DIM));
            continue;
        };
        card(ui, editor, clip, &mask, n, editing == Some((id, mask.id)), locked, playhead);
    }
}

#[allow(clippy::too_many_arguments)]
fn card(ui: &mut egui::Ui, editor: &mut Editor, clip: &Clip, mask: &Mask, n: usize, on_monitor: bool, locked: bool, playhead: editor_core::Time) {
    let (clip_id, mask_id) = (clip.id, mask.id);
    ui.horizontal(|ui| {
        ui.label(RichText::new(format!("Mask {}", n + 1)).font(theme::bold(theme::TEXT_SIZE)));
        ui.label(RichText::new(mask.shape.title()).color(theme::TEXT_DIM));
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            if widgets::icon_button(ui, icons::TRASH, "Remove mask", !locked).clicked() {
                editor.edit("Remove mask", |p| p.remove_mask(mask_id, clip_id));
                if on_monitor { program_handles::set_editing_mask(ui.ctx(), None); }
            }
            let words = if on_monitor { "Done" } else { "Edit on monitor" };
            let b = ui.add(egui::Button::selectable(on_monitor, RichText::new(words).size(theme::SMALL_SIZE)).min_size(egui::vec2(0.0, theme::CONTROL)));
            b.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on_monitor, "Edit the mask on the Program monitor"));
            if b.on_hover_text("Show this mask's outline on the Program monitor, to drag its points (Esc stops)").clicked() {
                program_handles::set_editing_mask(ui.ctx(), if on_monitor { None } else { Some((clip_id, mask_id)) });
            }
        });
    });
    ui.horizontal(|ui| {
        let mut mode = mask.mode;
        let combo = egui::ComboBox::from_id_salt(("mask-mode", mask_id)).selected_text(mode.title()).width(110.0).show_ui(ui, |ui| {
            for m in [MaskMode::Cut, MaskMode::Blur, MaskMode::Pixelate] { ui.selectable_value(&mut mode, m, m.title()); }
        });
        combo.response.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ComboBox, true, "What the mask does"));
        if mode != mask.mode { editor.edit("Mask mode", |p| p.update_mask(mask_id, clip_id, |m| m.mode = mode)); }
        let mut inverted = mask.inverted;
        if ui.checkbox(&mut inverted, "Invert").on_hover_text("Use everything outside the shape instead").changed() {
            editor.edit("Invert mask", |p| p.update_mask(mask_id, clip_id, |m| m.inverted = inverted));
        }
    });
    if mask.mode != MaskMode::Cut {
        let (low, high) = Mask::AMOUNT_RANGE;
        let name = if mask.mode == MaskMode::Blur { "Blur amount" } else { "Block size" };
        param(ui, editor, name, mask.amount, low..=high, Mask::DEFAULT_AMOUNT, |v| format!("{v:.0}"),
            move |p, v| p.update_mask(mask_id, clip_id, |m| m.amount = v), None);
    }
    for parameter in MaskParameter::ALL {
        if parameter == MaskParameter::Roundness && mask.shape != MaskShape::Rectangle { continue; }
        let target = Target::Mask { mask: mask_id, parameter };
        let factor = target.display_factor();
        let (low, high) = parameter.range();
        // The sliders cover the usual values; typing reaches the whole range.
        let (low, high) = match parameter {
            MaskParameter::CenterX | MaskParameter::CenterY => (-1.0, 1.0),
            MaskParameter::Width | MaskParameter::Height => (0.0, 2.0),
            MaskParameter::Rotation => (-180.0, 180.0),
            MaskParameter::Feather => (0.0, 200.0),
            _ => (low, high),
        };
        let value = target.value(clip, playhead) * factor;
        let unit = match parameter { MaskParameter::Rotation => "°", MaskParameter::Feather => " px", _ => "%" };
        param(ui, editor, parameter.title(), value, low * factor..=high * factor, parameter.default_value() * factor,
            move |v| format!("{v:.1}{unit}"),
            move |p, v| p.set_mask_parameter(parameter, mask_id, clip_id, v / factor, Some(playhead)),
            Some((clip, target)));
    }
}
