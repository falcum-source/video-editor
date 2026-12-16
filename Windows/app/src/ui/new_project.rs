//! The New project window: a name, a shape to start from (1080p, 4K, vertical for TikTok, Shorts and Reels, square)
//! or a size of your own with a frame rate. The project is made empty at that size; the first video put in it
//! doesn't change it, as the size was chosen.

use super::projects::RATES;
use super::{theme, widgets};
use editor_core::FrameRate;
use egui::RichText;

/// A ready-made shape: its name, what it is for, the size and the frame rate.
pub const PRESETS: [(&str, &str, i64, i64, FrameRate); 4] = [
    ("1080p, 30 fps", "Full HD, for most screens and sites", 1920, 1080, FrameRate::FPS30),
    ("4K, 30 fps", "Ultra HD, 3840 × 2160", 3840, 2160, FrameRate::FPS30),
    ("Vertical, 30 fps", "1080 × 1920 for TikTok, Shorts and Reels", 1080, 1920, FrameRate::FPS30),
    ("Square, 30 fps", "1080 × 1080 for feeds", 1080, 1080, FrameRate::FPS30),
];

/// What the window asks for.
#[derive(Clone, Debug, PartialEq)]
pub struct NewSpec {
    pub name: String,
    pub width: i64,
    pub height: i64,
    pub rate: FrameRate,
}

#[derive(Default)]
pub struct NewProjectDialog {
    open: bool,
    name: String,
    /// A preset's place in `PRESETS`; None: the custom size below.
    preset: Option<usize>,
    custom: bool,
    width: i64,
    height: i64,
    rate: Option<FrameRate>,
    /// Names already used, so a copy isn't made with the same one.
    taken: Vec<String>,
}

impl NewProjectDialog {
    pub fn is_open(&self) -> bool { self.open }

    /// Opens with `name` typed and 1080p chosen.
    pub fn open(&mut self, name: String, taken: Vec<String>) {
        *self = NewProjectDialog { open: true, name, preset: Some(0), width: 1920, height: 1080, rate: Some(FrameRate::FPS30), taken, ..Default::default() };
        self.remember_from(crate::prefs::get().new_project_shape);
    }

    /// Starts on the shape used last time: a preset when it is one, else the custom size.
    fn remember_from(&mut self, last: Option<[i64; 4]>) {
        let Some([w, h, n, d]) = last else { return };
        if w <= 0 || h <= 0 || n <= 0 || d <= 0 { return; }
        let rate = FrameRate::new(n, d);
        match PRESETS.iter().position(|p| (p.2, p.3, p.4) == (w, h, rate)) {
            Some(i) => { self.preset = Some(i); self.custom = false; }
            None => { self.custom = true; self.preset = None; self.width = w; self.height = h; self.rate = Some(rate); }
        }
    }

    fn shape_of(spec: &NewSpec) -> [i64; 4] { [spec.width, spec.height, spec.rate.numerator, spec.rate.denominator] }

    /// What is chosen now.
    pub fn spec(&self) -> NewSpec {
        let (width, height, rate) = match (self.custom, self.preset.and_then(|i| PRESETS.get(i))) {
            (false, Some((_, _, w, h, r))) => (*w, *h, *r),
            _ => (self.width.clamp(16, 8192), self.height.clamp(16, 8192), self.rate.unwrap_or(FrameRate::FPS30)),
        };
        NewSpec { name: self.name.trim().to_string(), width, height, rate }
    }

    /// Why Create can't be pressed yet, or None.
    pub fn problem(&self) -> Option<&'static str> {
        if self.name.trim().is_empty() { return Some("Give the project a name."); }
        None
    }

    /// For the build's screenshot ("new-project"): the vertical shape chosen.
    pub fn set_up_demo(&mut self) { self.open("My project".into(), vec![]); self.preset = Some(2); }

    /// Draws the window while it is open; gives what to make once Create is pressed.
    pub fn ui(&mut self, ctx: &egui::Context) -> Option<NewSpec> {
        if !self.open { return None; }
        let (mut create, mut cancel) = (false, false);
        let modal = egui::Modal::new(egui::Id::new("new-project")).frame(widgets::dialog_frame(ctx)).show(ctx, |ui| {
            ui.set_width(440.0);
            widgets::dialog_title(ui, "New project", true);
            widgets::dialog_heading(ui, "Project");
            widgets::dialog_row(ui, "Name", |ui| {
                let field = ui.add(egui::TextEdit::singleline(&mut self.name).desired_width(f32::INFINITY));
                field.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::TextEdit, true, "Project name"));
            });
            if self.taken.iter().any(|n| n == self.name.trim()) {
                ui.horizontal_top(|ui| {
                    ui.add_space(widgets::NAME_WIDTH + ui.spacing().item_spacing.x);
                    ui.label(RichText::new("A project with this name already exists; both are kept.").size(theme::SMALL_SIZE).color(theme::AMBER));
                });
            }
            widgets::dialog_heading(ui, "Shape");
            widgets::dialog_tall_row(ui, "Size", |ui| {
                ui.set_width(ui.available_width());
                for (i, (name, note, w, h, _)) in PRESETS.iter().enumerate() {
                    let on = !self.custom && self.preset == Some(i);
                    let r = ui.add(egui::Button::new(RichText::new(format!("{name}   {w} × {h}")).color(if on { egui::Color32::WHITE } else { *theme::TEXT }))
                        .selected(on).min_size(egui::vec2(ui.available_width(), theme::CONTROL)));
                    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::RadioButton, true, on, format!("{name}, {w} by {h}")));
                    if r.on_hover_text(*note).clicked() { self.preset = Some(i); self.custom = false; }
                }
                let r = ui.add(egui::Button::new(RichText::new("Custom size").color(if self.custom { egui::Color32::WHITE } else { *theme::TEXT }))
                    .selected(self.custom).min_size(egui::vec2(ui.available_width(), theme::CONTROL)));
                r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::RadioButton, true, self.custom, "Custom size"));
                if r.clicked() { self.custom = true; }
            });
            if self.custom {
                widgets::dialog_row(ui, "Custom", |ui| {
                    widgets::scrub(ui, egui::DragValue::new(&mut self.width).range(16..=8192).suffix(" px"));
                    ui.label(RichText::new("×").color(theme::TEXT_DIM));
                    widgets::scrub(ui, egui::DragValue::new(&mut self.height).range(16..=8192).suffix(" px"));
                });
                widgets::dialog_row(ui, "Frame rate", |ui| {
                    let rate = self.rate.unwrap_or(FrameRate::FPS30);
                    let name = RATES.iter().find(|(r, _)| *r == rate).map(|r| r.1.to_string()).unwrap_or_else(|| widgets::rate_text(rate));
                    egui::ComboBox::from_id_salt("new-project-rate").selected_text(name).width(110.0).show_ui(ui, |ui| {
                        for (r, name) in RATES { if ui.selectable_label(r == rate, name).clicked() { self.rate = Some(r); } }
                    });
                });
            }
            let spec = self.spec();
            widgets::dialog_hint(ui, &format!("{} × {} px, {}. You can change the size and frame rate later in Project settings.", spec.width, spec.height, widgets::rate_text(spec.rate)));
            if let Some(p) = self.problem() { widgets::dialog_hint(ui, p); }
            let buttons = widgets::dialog_buttons(ui, |_| {}, "Cancel", Some(("Create", self.problem().is_none())));
            if buttons.primary { create = true; }
            if buttons.cancel { cancel = true; }
        });
        if cancel || modal.should_close() { self.open = false; return None; }
        if create {
            self.open = false;
            let spec = self.spec();
            let mut prefs = crate::prefs::get();
            prefs.new_project_shape = Some(Self::shape_of(&spec));
            let _ = crate::prefs::set(prefs);
            return Some(spec);
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_preset_gives_its_size_and_rate_and_custom_gives_the_typed_ones() {
        let mut d = NewProjectDialog::default();
        d.open("A".into(), vec![]);
        assert_eq!(d.spec(), NewSpec { name: "A".into(), width: 1920, height: 1080, rate: FrameRate::FPS30 });
        d.preset = Some(2);
        assert_eq!((d.spec().width, d.spec().height), (1080, 1920));
        d.preset = Some(1);
        assert_eq!((d.spec().width, d.spec().height), (3840, 2160));
        d.custom = true;
        d.width = 1000; d.height = 99_999; d.rate = Some(FrameRate::FPS24);
        let s = d.spec();
        assert_eq!((s.width, s.height, s.rate), (1000, 8192, FrameRate::FPS24), "a size is kept in range");
    }

    #[test]
    fn the_last_shape_comes_back_as_a_preset_or_as_the_custom_size() {
        let mut d = NewProjectDialog::default();
        d.open("A".into(), vec![]);
        d.remember_from(Some(NewProjectDialog::shape_of(&NewSpec { name: "x".into(), width: 1080, height: 1920, rate: FrameRate::FPS30 })));
        assert_eq!((d.custom, d.preset), (false, Some(2)));
        d.remember_from(Some([1000, 800, 24, 1]));
        assert!(d.custom);
        assert_eq!((d.spec().width, d.spec().height, d.spec().rate), (1000, 800, FrameRate::FPS24));
        // Nonsense in the preferences file changes nothing.
        let before = d.spec();
        d.remember_from(Some([0, -5, 0, 0]));
        d.remember_from(None);
        assert_eq!(d.spec(), before);
    }

    #[test]
    fn a_blank_name_stops_create_and_names_are_trimmed() {
        let mut d = NewProjectDialog::default();
        d.open("  ".into(), vec![]);
        assert!(d.problem().is_some());
        d.name = "  Trip ".into();
        assert!(d.problem().is_none());
        assert_eq!(d.spec().name, "Trip");
    }

    #[test]
    fn the_presets_are_the_four_asked_for_and_all_even_and_in_range() {
        assert_eq!(PRESETS.len(), 4);
        for (_, _, w, h, _) in PRESETS { assert!(w % 2 == 0 && h % 2 == 0 && (16..=8192).contains(&w) && (16..=8192).contains(&h)); }
        assert!(PRESETS.iter().any(|p| p.3 > p.2), "a vertical one");
        assert!(PRESETS.iter().any(|p| p.2 == p.3), "a square one");
    }
}
