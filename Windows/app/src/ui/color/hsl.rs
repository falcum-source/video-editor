//! The HSL secondaries (Lumetri's, several stacked): each picks a range of colours by hue, saturation and
//! brightness, with the eyedropper on the picture or by hand, softens the key's edges, then changes only those
//! colours (skin warmer, a sky bluer). They apply in order, each keyed on what the ones before it made; tabs choose
//! which one is edited, and it can be moved earlier or later, or removed.
//! "Show mask" shows what is picked, as colour on grey, colour on black or the key in white on black; it shows in
//! exports too.

use super::model::{ColorAdjustment, HslSecondary, SecondaryPreview};
use super::{choices, commit, hint, slider, theme};
use crate::editor::Editor;
use crate::scopes::{FramePixels, Layout};
use editor_core::Id;
use egui::RichText;

/// The eyedropper: the clip's picture at the playhead (with its colour, but not the secondary: what the key sees)
/// to drag across, and the colours dragged over so far.
#[derive(Default)]
pub struct Picker {
    pub on: bool,
    /// Which secondary is edited (one past the last: a new one, made by the first change).
    pub selected: usize,
    /// Which clip the picture is of, what it was read for (the playhead and the colour), the picture, and it on
    /// screen.
    frame: Option<(Id, u64, FramePixels, egui::TextureHandle)>,
    samples: Vec<[f64; 3]>,
    /// Where they were taken, as shares of the picture, to mark them.
    marks: Vec<egui::Vec2>,
}

impl Picker {
    /// Whether the picture held is a clip's, read for `key`.
    pub fn has(&self, clip: Id, key: u64) -> bool { self.frame.as_ref().is_some_and(|f| f.0 == clip && f.1 == key) }

    pub fn hold(&mut self, ctx: &egui::Context, clip: Id, key: u64, pixels: FramePixels) {
        let rgba: Vec<u8> = (0..pixels.height).flat_map(|y| (0..pixels.width).map(move |x| (x, y)))
            .flat_map(|(x, y)| { let c = pixel(&pixels, x, y); [c[0], c[1], c[2], 255] }).collect();
        let image = egui::ColorImage::from_rgba_unmultiplied([pixels.width, pixels.height], &rgba);
        let texture = ctx.load_texture("hsl-picker", image, egui::TextureOptions::LINEAR);
        self.frame = Some((clip, key, pixels, texture));
    }
}

fn pixel(p: &FramePixels, x: usize, y: usize) -> [u8; 3] {
    let i = y * p.bytes_per_row + x * 4;
    let b = &p.bytes[i..i + 3];
    if p.layout == Layout::Rgba { [b[0], b[1], b[2]] } else { [b[2], b[1], b[0]] }
}

/// The average colour (0…1) of the 3×3 pixels around a point given as shares of the picture.
fn sample(p: &FramePixels, at: egui::Vec2) -> [f64; 3] {
    let cx = ((at.x as f64 * p.width as f64) as isize).clamp(0, p.width as isize - 1);
    let cy = ((at.y as f64 * p.height as f64) as isize).clamp(0, p.height as isize - 1);
    let mut sum = [0.0; 3];
    let mut n = 0.0;
    for dy in -1..=1 {
        for dx in -1..=1 {
            let (x, y) = (cx + dx, cy + dy);
            if x < 0 || y < 0 || x >= p.width as isize || y >= p.height as isize { continue; }
            let c = pixel(p, x as usize, y as usize);
            for k in 0..3 { sum[k] += c[k] as f64 / 255.0; }
            n += 1.0;
        }
    }
    sum.map(|v| v / n)
}

/// The eyedropper's picture: drag across the colours to pick (or click one); letting go picks the range.
fn picker_ui(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, picker: &mut Picker) {
    let Some((clip, _, pixels, texture)) = &picker.frame else {
        ui.horizontal(|ui| { ui.spinner(); ui.label(RichText::new("Reading the picture at the playhead…").size(12.0)); });
        return;
    };
    if *clip != id { return; }
    let width = ui.available_width().min(320.0);
    let size = egui::vec2(width, width * pixels.height as f32 / pixels.width.max(1) as f32);
    let r = ui.add(egui::Image::new((texture.id(), size)).sense(egui::Sense::click_and_drag()));
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Other, true, "Picture to pick colours from"));
    let r = r.on_hover_cursor(egui::CursorIcon::Crosshair).on_hover_text("Drag across the colours to pick, or click one");
    if let Some(p) = r.interact_pointer_pos().filter(|_| r.dragged() || r.clicked() || r.drag_started()) {
        let at = ((p - r.rect.min) / r.rect.size()).clamp(egui::Vec2::ZERO, egui::Vec2::splat(1.0));
        picker.samples.push(sample(pixels, at));
        picker.marks.push(at);
    }
    for m in &picker.marks {
        ui.painter().circle_stroke(r.rect.min + *m * r.rect.size(), 3.0, egui::Stroke::new(1.5_f32, egui::Color32::WHITE));
    }
    if (r.drag_stopped() || r.clicked()) && !picker.samples.is_empty() {
        let i = picker.selected;
        if let Some(picked) = get(color, i).picked(&picker.samples) {
            let mut next = color.clone();
            put(&mut next, i, picked);
            commit(editor, id, "Pick colours", &next);
        }
        picker.samples.clear();
        picker.marks.clear();
    }
}

/// The secondary at `i` (a new one past the end).
fn get(c: &ColorAdjustment, i: usize) -> HslSecondary { c.grade.secondaries.get(i).copied().unwrap_or_default() }

/// Puts the secondary at `i`, or adds it after the others when `i` is past the end.
fn put(c: &mut ColorAdjustment, i: usize, s: HslSecondary) {
    match c.grade.secondaries.get_mut(i) {
        Some(slot) => *slot = s,
        None => c.grade.secondaries.push(s),
    }
}

/// The tabs: one per secondary, Add, and for the one chosen: earlier, later, remove.
fn list_ui(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, picker: &mut Picker) {
    let n = color.grade.secondaries.len();
    let max = editor_core::color::ColorGrade::MAX_SECONDARIES;
    picker.selected = picker.selected.min(n);
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing.x = 4.0;
        for i in 0..n {
            let on = picker.selected == i;
            let r = ui.add(egui::Button::new(RichText::new(format!("{}", i + 1)).size(12.5)).selected(on).min_size(egui::vec2(28.0, 26.0)));
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, on, format!("Secondary {}", i + 1)));
            if r.on_hover_text(format!("Edit secondary {} (they apply in order)", i + 1)).clicked() && !on {
                picker.selected = i;
                picker.frame = None;
            }
        }
        let add = ui.add_enabled(n < max && picker.selected < n, egui::Button::new(format!("{}  Add", super::icons::PLUS)).small())
            .on_hover_text("Another secondary, applied after the ones before it");
        if add.clicked() {
            let mut next = color.clone();
            next.grade.secondaries.push(HslSecondary::default());
            commit(editor, id, "Add HSL secondary", &next);
            picker.selected = n;
            picker.frame = None;
        }
        let i = picker.selected;
        if i < n {
            let mut moved = |to: usize, name: &str| {
                let mut next = color.clone();
                next.grade.secondaries.swap(i, to);
                commit(editor, id, name, &next);
                picker.selected = to;
                picker.frame = None;
            };
            if ui.add_enabled(i > 0, egui::Button::new(super::icons::LEFT).small()).on_hover_text("Apply earlier").clicked() { moved(i - 1, "Move HSL secondary earlier"); }
            if ui.add_enabled(i + 1 < n, egui::Button::new(super::icons::RIGHT).small()).on_hover_text("Apply later").clicked() { moved(i + 1, "Move HSL secondary later"); }
            if ui.add(egui::Button::new(super::icons::TRASH).small()).on_hover_text(format!("Remove secondary {}", i + 1)).clicked() {
                let mut next = color.clone();
                next.grade.secondaries.remove(i);
                commit(editor, id, "Remove HSL secondary", &next);
                picker.selected = i.saturating_sub(1);
                picker.frame = None;
            }
        }
    });
}

pub fn ui(ui: &mut egui::Ui, editor: &mut Editor, id: Id, color: &ColorAdjustment, picker: &mut Picker) {
    list_ui(ui, editor, id, color, picker);
    let i = picker.selected;
    let key = get(color, i);
    let deg = |v: f64| format!("{v:.0}°");
    let pct = super::percent;
    // Every change makes the secondary if it isn't there yet.
    let set = |f: fn(&mut HslSecondary, f64)| move |c: &mut ColorAdjustment, v: f64| {
        let mut s = get(c, i);
        f(&mut s, v);
        put(c, i, s);
    };
    let toggle = |ui: &mut egui::Ui, editor: &mut Editor, on: bool, text: &str, f: fn(&mut HslSecondary, bool)| {
        let mut v = on;
        if ui.checkbox(&mut v, text).changed() {
            let mut next = color.clone();
            let mut s = get(&next, i);
            f(&mut s, v);
            put(&mut next, i, s);
            commit(editor, id, text, &next);
        }
    };
    ui.horizontal_wrapped(|ui| {
        toggle(ui, editor, key.show_mask, "Show mask", |s, v| s.show_mask = v);
        toggle(ui, editor, key.invert, "Invert", |s, v| s.invert = v);
    });
    if key.show_mask {
        let mut preview = key.mask_preview;
        let options: Vec<(SecondaryPreview, &str)> = SecondaryPreview::ALL.iter().map(|p| (*p, p.title())).collect();
        choices(ui, &mut preview, &options, "Mask shown as");
        if preview != key.mask_preview {
            let mut next = color.clone();
            let mut s = get(&next, i);
            s.mask_preview = preview;
            put(&mut next, i, s);
            commit(editor, id, "Mask preview", &next);
        }
        ui.label(RichText::new("The mask shows in exports too. Hide it before exporting.").color(theme::AMBER).size(12.0));
    }
    super::widgets::section(ui, "Pick colours");
    let eyedropper = ui.selectable_label(picker.on, format!("{}  Pick from the picture", super::icons::EYEDROPPER))
        .on_hover_text("Drag across the colours to change in the picture at the playhead; the ranges below follow");
    if eyedropper.clicked() { picker.on = !picker.on; picker.samples.clear(); picker.marks.clear(); }
    if picker.on { picker_ui(ui, editor, id, color, picker); }
    slider(ui, editor, id, color, "Hue", key.hue, 0.0..=359.0, 30.0, deg, set(|s, v| s.hue = v));
    slider(ui, editor, id, color, "Hue range", key.hue_range, 0.0..=180.0, 25.0, deg, set(|s, v| s.hue_range = v));
    slider(ui, editor, id, color, "Hue softness", key.hue_softness, 0.0..=180.0, 20.0, deg, set(|s, v| s.hue_softness = v));
    // The minimum stays below the maximum, as on the iPad.
    slider(ui, editor, id, color, "Saturation minimum", key.saturation_low, 0.0..=1.0, 0.1, pct, set(|s, v| s.saturation_low = v.min(s.saturation_high)));
    slider(ui, editor, id, color, "Saturation maximum", key.saturation_high, 0.0..=1.0, 1.0, pct, set(|s, v| s.saturation_high = v.max(s.saturation_low)));
    slider(ui, editor, id, color, "Saturation softness", key.saturation_softness, 0.0..=1.0, 0.1, pct, set(|s, v| s.saturation_softness = v));
    slider(ui, editor, id, color, "Luma minimum", key.luma_low, 0.0..=1.0, 0.0, pct, set(|s, v| s.luma_low = v.min(s.luma_high)));
    slider(ui, editor, id, color, "Luma maximum", key.luma_high, 0.0..=1.0, 1.0, pct, set(|s, v| s.luma_high = v.max(s.luma_low)));
    slider(ui, editor, id, color, "Luma softness", key.luma_softness, 0.0..=1.0, 0.1, pct, set(|s, v| s.luma_softness = v));
    super::widgets::section(ui, "Refine");
    slider(ui, editor, id, color, "Blur", key.blur, 0.0..=1.0, 0.0, pct, set(|s, v| s.blur = v));
    super::widgets::section(ui, "Change them");
    slider(ui, editor, id, color, "Hue shift", key.hue_shift, -180.0..=180.0, 0.0, deg, set(|s, v| s.hue_shift = v));
    slider(ui, editor, id, color, "Saturation scale", key.saturation, 0.0..=2.0, 1.0, pct, set(|s, v| s.saturation = v));
    let signed = |v: f64| format!("{v:+.2}");
    slider(ui, editor, id, color, "Brightness", key.brightness, -1.0..=1.0, 0.0, signed, set(|s, v| s.brightness = v));
    slider(ui, editor, id, color, "Contrast", key.contrast, -1.0..=1.0, 0.0, signed, set(|s, v| s.contrast = v));
    slider(ui, editor, id, color, "Temperature", key.temperature, -1.0..=1.0, 0.0, signed, set(|s, v| s.temperature = v));
    slider(ui, editor, id, color, "Tint", key.tint, -1.0..=1.0, 0.0, signed, set(|s, v| s.tint = v));
    if i >= color.grade.secondaries.len() { hint(ui, "Nothing is picked until a value changes."); }
    let reset = ui.add_enabled(!color.grade.secondaries.is_empty(), egui::Button::new("Remove all HSL secondaries").small());
    if reset.clicked() {
        let mut next = color.clone();
        next.grade.secondaries.clear();
        commit(editor, id, "Reset HSL", &next);
        picker.selected = 0;
        picker.frame = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A picture: the left half skin-coloured, the right half sky blue, in BGRA as Windows gives frames.
    fn picture() -> FramePixels {
        let (w, h) = (20, 10);
        let mut bytes = vec![];
        for _ in 0..h {
            for x in 0..w {
                let [r, g, b] = if x < w / 2 { [230u8, 160, 120] } else { [70, 130, 230] };
                bytes.extend([b, g, r, 255]);
            }
        }
        FramePixels { width: w, height: h, bytes_per_row: w * 4, layout: Layout::Bgra, bytes }
    }

    #[test]
    fn secondaries_are_edited_by_place_and_a_new_one_is_added_at_the_end() {
        let mut c = ColorAdjustment::default();
        assert_eq!(get(&c, 0), HslSecondary::default());
        put(&mut c, 0, HslSecondary { hue: 10.0, ..Default::default() });
        put(&mut c, 5, HslSecondary { hue: 200.0, ..Default::default() });
        assert_eq!(c.grade.secondaries.iter().map(|s| s.hue).collect::<Vec<_>>(), [10.0, 200.0]);
        put(&mut c, 1, HslSecondary { hue: 220.0, ..Default::default() });
        assert_eq!(get(&c, 1).hue, 220.0);
        // Two secondaries draw in the panel, the second one chosen.
        let ctx = egui::Context::default();
        crate::ui::theme::apply(&ctx);
        let folder = std::env::temp_dir().join(format!("destinova-hsl-{}", Id::new()));
        let mut e = Editor::new(folder, crate::store::demo_project().unwrap(), crate::media::AudioPlayer::new(), std::sync::Arc::new(|| {}));
        let clip = e.project().tracks.iter().flat_map(|t| &t.clips).next().unwrap().id;
        let mut picker = Picker { selected: 1, ..Default::default() };
        let _ = ctx.run(egui::RawInput::default(), |ctx| {
            egui::CentralPanel::default().show(ctx, |ui| super::ui(ui, &mut e, clip, &c, &mut picker));
        });
        assert_eq!(picker.selected, 1);
    }

    #[test]
    fn the_eyedropper_samples_the_picture_and_picks_around_it() {
        let p = picture();
        let skin = sample(&p, egui::vec2(0.2, 0.5));
        assert!((skin[0] - 230.0 / 255.0).abs() < 1e-9 && (skin[2] - 120.0 / 255.0).abs() < 1e-9);
        // At the edge between the halves, the 3×3 average mixes them.
        let edge = sample(&p, egui::vec2(0.5, 0.5));
        assert!(edge[2] > skin[2] && edge[2] < 230.0 / 255.0);
        let picked = HslSecondary::default().picked(&[skin, sample(&p, egui::vec2(0.1, 0.1))]).unwrap();
        assert!(picked.mask(skin) > 0.99);
        assert!(picked.mask(sample(&p, egui::vec2(0.9, 0.5))) < 0.01);
    }
}
