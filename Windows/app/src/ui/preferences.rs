//! The Preferences window (Edit → Preferences, Ctrl+,), laid out like Premiere's: the sections down the left,
//! their settings on the right, OK and Cancel at the bottom. Nothing changes until OK; then the settings are kept
//! in `preferences.json` (crate::prefs) and the editor screen applies what can change at once (`Outcome::Applied`).

use super::layout::PreviewQuality;
use super::proxies::ProxySettings;
use super::{icons, theme, widgets};
use crate::analysis::proxies::ProxyMode;
use crate::prefs::{self, Prefs, Renderer};
use crossbeam_channel::Receiver;
use egui::RichText;
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
enum Page {
    #[default]
    General,
    Appearance,
    Playback,
    Audio,
    Media,
    Timeline,
    Updates,
}

impl Page {
    const ALL: [Page; 7] = [Page::General, Page::Appearance, Page::Playback, Page::Audio, Page::Media, Page::Timeline, Page::Updates];
    fn title(self) -> &'static str {
        match self {
            Page::General => "General", Page::Appearance => "Appearance", Page::Playback => "Playback", Page::Audio => "Audio", Page::Media => "Media", Page::Timeline => "Timeline",
            Page::Updates => "Updates",
        }
    }
}

/// What the window asks of the editor screen.
#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    /// OK: these are now the preferences (already saved); proxies' mode as chosen.
    Applied { prefs: Prefs, proxy_mode: ProxyMode },
    /// "Clean cache" (the window stays open).
    CleanCache,
}

#[derive(Default)]
pub struct PreferencesWindow {
    open: bool,
    page: Page,
    draft: Prefs,
    proxy_mode: ProxyMode,
    /// A folder chosen in the folder dialog, which runs on a thread of its own.
    picked: Option<Receiver<Option<PathBuf>>>,
    /// The folder being chosen is the Library's (else the render cache's).
    picking_library: bool,
    problem: Option<String>,
    /// The PC's speakers, read when the Audio page is first shown.
    outputs: Option<Vec<crate::media::recording::Microphone>>,
}

impl PreferencesWindow {
    pub fn is_open(&self) -> bool { self.open }

    /// Opens on the preferences in use.
    pub fn open(&mut self) {
        *self = PreferencesWindow { open: true, page: self.page, draft: prefs::get(), proxy_mode: ProxySettings::load().mode,
            ..Default::default() };
    }

    /// Opens on the Appearance page (the build's screenshot of it).
    pub fn open_on_appearance(&mut self) {
        self.open();
        self.page = Page::Appearance;
    }

    /// Opens on the Audio page (the build's screenshot of it).
    pub fn open_on_audio(&mut self) {
        self.open();
        self.page = Page::Audio;
    }

    pub fn ui(&mut self, ctx: &egui::Context) -> Option<Outcome> {
        if !self.open { return None; }
        if let Some(rx) = &self.picked {
            if let Ok(answer) = rx.try_recv() {
                self.picked = None;
                if let Some(folder) = answer {
                    if self.picking_library { self.draft.library_folder = Some(folder); } else { self.draft.cache_folder = Some(folder); }
                }
            }
        }
        let mut outcome = None;
        let (mut ok, mut cancel) = (false, false);
        let mut open = self.open;
        egui::Window::new("Preferences").open(&mut open).collapsible(false).resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO).fixed_size(egui::vec2(600.0, 360.0)).show(ctx, |ui| {
            ui.horizontal_top(|ui| {
                ui.vertical(|ui| {
                    ui.set_width(130.0);
                    for page in Page::ALL {
                        let r = ui.add_sized([130.0, theme::ROW], egui::Button::selectable(self.page == page, page.title()));
                        if r.clicked() { self.page = page; }
                    }
                });
                ui.separator();
                ui.vertical(|ui| {
                    ui.set_width(440.0);
                    ui.set_min_height(320.0);
                    ui.label(RichText::new(self.page.title()).font(theme::bold(theme::HEADING_SIZE)));
                    ui.add_space(6.0);
                    match self.page {
                        Page::General => self.general(ui),
                        Page::Appearance => self.appearance(ui),
                        Page::Playback => self.playback(ui),
                        Page::Audio => self.audio(ui),
                        Page::Media => if self.media(ui, ctx) { outcome = Some(Outcome::CleanCache); },
                        Page::Timeline => self.timeline(ui),
                        Page::Updates => self.updates(ui),
                    }
                });
            });
            ui.separator();
            if let Some(p) = &self.problem { ui.label(RichText::new(p).color(theme::DANGER)); }
            ui.horizontal(|ui| {
                if widgets::plain_button(ui, "Restore defaults", "Put every preference back as it came", true).clicked() {
                    self.draft = Prefs::default();
                    self.proxy_mode = ProxyMode::default();
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if widgets::accent_button(ui, "OK", "Keep these preferences", true).clicked() { ok = true; }
                    if widgets::plain_button(ui, "Cancel", "Close without changing anything", true).clicked() { cancel = true; }
                });
            });
        });
        if ok || ctx.input(|i| i.key_pressed(egui::Key::Enter)) && !ctx.wants_keyboard_input() {
            let speakers_changed = self.draft.audio_output != prefs::get().audio_output;
            match prefs::set(self.draft.clone()) {
                Ok(()) => {
                    if speakers_changed { crate::media::output_device_changed(); }
                    outcome = Some(Outcome::Applied { prefs: prefs::get(), proxy_mode: self.proxy_mode });
                    open = false;
                }
                Err(e) => self.problem = Some(format!("Couldn't keep the preferences: {e}")),
            }
        }
        if cancel || ctx.input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        self.open = open;
        outcome
    }

    fn general(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        ui.label("The project is saved as you work. Besides, a backup copy of it can be made now and then, for going \
                  back to an earlier state or after something went wrong.");
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui.label("Make a backup copy every");
            let (low, high) = Prefs::AUTOSAVE_MINUTES;
            ui.add(egui::DragValue::new(&mut d.autosave_minutes).range(low..=high).speed(0.2))
                .on_hover_text("0 makes none");
            ui.label(if d.autosave_minutes == 0 { "minutes (off)" } else { "minutes" });
        });
        ui.add_enabled_ui(d.autosave_minutes > 0, |ui| {
            ui.horizontal(|ui| {
                ui.label("Keep the newest");
                let (low, high) = Prefs::AUTOSAVE_KEEP;
                ui.add(egui::DragValue::new(&mut d.autosave_keep).range(low..=high).speed(0.2));
                ui.label("copies of each project");
            });
        });
        hint(ui, "The copies are in the project's folder, in Auto-Save. After a crash the start page offers the newest.");
        ui.add_space(10.0);
        ui.horizontal(|ui| {
            ui.label("Show times as");
            egui::ComboBox::from_id_salt("prefs time display").selected_text(d.time_display.title()).width(200.0).show_ui(ui, |ui| {
                for t in prefs::TimeDisplay::ALL { ui.selectable_value(&mut d.time_display, t, t.title()); }
            });
        });
        hint(ui, "The clocks, lengths and readouts. Frames count from 0 at the start, whatever the frame rate.");
    }

    fn appearance(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        egui::Grid::new("prefs appearance").num_columns(2).spacing([12.0, 8.0]).show(ui, |ui| {
            ui.label("Interface size");
            ui.horizontal(|ui| {
                // In steps of 10 %, from 90 % to 150 %.
                let mut percent = (d.ui_scale * 100.0).round() as i64;
                let (low, high) = Prefs::UI_SCALE;
                let slider = ui.add(egui::Slider::new(&mut percent, (low * 100.0) as i64..=(high * 100.0) as i64).step_by(10.0).suffix(" %"));
                slider.widget_info(|| egui::WidgetInfo::slider(true, percent as f64, "Interface size"));
                d.ui_scale = percent as f64 / 100.0;
                if widgets::plain_button(ui, "100 %", "The usual size", d.ui_scale != 1.0).clicked() { d.ui_scale = 1.0; }
            });
            ui.end_row();
            ui.label("Contrast");
            ui.checkbox(&mut d.high_contrast, "High contrast: brighter words and lines, an edge round every control");
            ui.end_row();
        });
        hint(ui, "Bigger sizes suit high-resolution screens and reading from further away. Both change when you press OK.");
        hint(ui, "Every control can also be reached with the keyboard: Tab moves between them, Space or Enter presses one.");
    }

    fn playback(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        egui::Grid::new("prefs playback").num_columns(2).spacing([12.0, 8.0]).show(ui, |ui| {
            ui.label("Preview quality");
            egui::ComboBox::from_id_salt("prefs quality").selected_text(d.preview_quality.title()).width(180.0).show_ui(ui, |ui| {
                for q in PreviewQuality::ALL { ui.selectable_value(&mut d.preview_quality, q, q.title()); }
            });
            ui.end_row();
            ui.label("Renderer");
            egui::ComboBox::from_id_salt("prefs renderer").selected_text(d.renderer.title()).width(180.0).show_ui(ui, |ui| {
                for r in Renderer::ALL { ui.selectable_value(&mut d.renderer, r, r.title()); }
            });
            ui.end_row();
            ui.label("Pre-roll");
            let (low, high) = Prefs::ROLL_SECONDS;
            ui.add(egui::DragValue::new(&mut d.pre_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
            ui.end_row();
            ui.label("Post-roll");
            ui.add(egui::DragValue::new(&mut d.post_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
            ui.end_row();
        });
        hint(ui, "Sequence > Playback > Play around playhead plays from the pre-roll before the playhead to the post-roll after it, then stops with the playhead back where it was.");
        hint(ui, "Preview quality is where a new layout starts; the Program monitor's own menu changes it for now.");
        hint(ui, "Processor: for a graphics card whose drivers draw the picture wrongly. A new renderer is used from the \
                  next time Destinova Studio starts.");
    }

    fn audio(&mut self, ui: &mut egui::Ui) {
        let outputs = self.outputs.get_or_insert_with(crate::media::recording::output_devices).clone();
        let d = &mut self.draft;
        egui::Grid::new("prefs audio").num_columns(2).spacing([12.0, 8.0]).show(ui, |ui| {
            ui.label("Output");
            let shown = match &d.audio_output {
                None => "Windows' default".to_string(),
                Some(id) => outputs.iter().find(|o| &o.id == id).map(|o| o.name.clone()).unwrap_or_else(|| "Not connected".into()),
            };
            egui::ComboBox::from_id_salt("prefs output").selected_text(shown).width(300.0).show_ui(ui, |ui| {
                ui.selectable_value(&mut d.audio_output, None, "Windows' default");
                for o in &outputs { ui.selectable_value(&mut d.audio_output, Some(o.id.clone()), &o.name); }
            });
            ui.end_row();
            ui.label("Sample rate");
            ui.label(RichText::new("The device's own (Windows Sound settings); exports are 48 kHz").color(theme::TEXT_DIM));
            ui.end_row();
            ui.label("Scrubbing");
            ui.checkbox(&mut d.audio_scrubbing, "Play the sound while dragging the playhead");
            ui.end_row();
            ui.label("Shuttle (J, L)");
            egui::ComboBox::from_id_salt("prefs shuttle sound").selected_text(d.shuttle_sound.title()).width(220.0).show_ui(ui, |ui| {
                for s in crate::media::scrub_sound::ShuttleSound::ALL { ui.selectable_value(&mut d.shuttle_sound, s, s.title()); }
            });
            ui.end_row();
        });
        hint(ui, "Shuttling at 2×, 4× and 8× (and backwards) plays the sound too: with its pitch kept (short pieces of it at normal speed), or simply sped up like a tape.");
        hint(ui, "The sound plays on these speakers or headphones from the next time playback starts. When they are unplugged, Windows' default takes over.");
        hint(ui, "The sample rate of playback is the one the device is set to in Windows (Settings > System > Sound > the device > Properties); Destinova Studio follows it.");
    }

    /// Gives true when "Clean cache" was pressed.
    fn media(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) -> bool {
        let mut clean = false;
        egui::Grid::new("prefs media").num_columns(2).spacing([12.0, 8.0]).show(ui, |ui| {
            ui.label("Proxies");
            egui::ComboBox::from_id_salt("prefs proxies").selected_text(self.proxy_mode.title()).width(180.0).show_ui(ui, |ui| {
                for m in ProxyMode::ALL { ui.selectable_value(&mut self.proxy_mode, m, m.title()); }
            });
            ui.end_row();
            ui.label("Render cache folder");
            ui.vertical(|ui| {
                let shown = self.draft.cache_folder.clone().unwrap_or_else(crate::render_cache::CacheStore::default_folder);
                ui.label(RichText::new(shown.display().to_string()).monospace().size(theme::SMALL_SIZE));
                ui.horizontal(|ui| {
                    if widgets::plain_button(ui, &format!("{} Choose…", icons::FOLDER), "Choose another folder", self.picked.is_none()).clicked() {
                        let (tx, rx) = crossbeam_channel::bounded(1);
                        let ctx = ctx.clone();
                        std::thread::spawn(move || {
                            let _ = tx.send(rfd::FileDialog::new().set_title("Render cache folder").pick_folder());
                            ctx.request_repaint();
                        });
                        self.picked = Some(rx);
                        self.picking_library = false;
                    }
                    if widgets::plain_button(ui, "Default", "Windows' local cache folder", self.draft.cache_folder.is_some()).clicked() {
                        self.draft.cache_folder = None;
                    }
                });
            });
            ui.end_row();
            ui.label("Library folder");
            ui.vertical(|ui| {
                ui.label(RichText::new(prefs::library_folder_of(&self.draft).display().to_string()).monospace().size(theme::SMALL_SIZE));
                ui.horizontal(|ui| {
                    if widgets::plain_button(ui, &format!("{} Choose…", icons::FOLDER), "Choose the folder of music and sound effects", self.picked.is_none()).clicked() {
                        let (tx, rx) = crossbeam_channel::bounded(1);
                        let ctx = ctx.clone();
                        std::thread::spawn(move || {
                            let _ = tx.send(rfd::FileDialog::new().set_title("Library folder").pick_folder());
                            ctx.request_repaint();
                        });
                        self.picked = Some(rx);
                        self.picking_library = true;
                    }
                    if widgets::plain_button(ui, "Default", "Documents\\Destinova Studio\\Library", self.draft.library_folder.is_some()).clicked() {
                        self.draft.library_folder = None;
                    }
                });
            });
            ui.end_row();
            ui.label("Render cache size");
            ui.horizontal(|ui| {
                let (low, high) = Prefs::CACHE_GB;
                ui.add(egui::DragValue::new(&mut self.draft.cache_limit_gb).range(low..=high).speed(0.5).suffix(" GB").max_decimals(0));
                ui.label(RichText::new("at most; the least used files go first").color(theme::TEXT_DIM));
            });
            ui.end_row();
            ui.label("Background rendering");
            let r = ui.checkbox(&mut self.draft.render_while_idle, "Render heavy (red) stretches while the app is idle");
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, self.draft.render_while_idle, "Render while idle"));
            ui.end_row();
            ui.label("");
            if widgets::plain_button(ui, &format!("{} Clean cache", icons::TRASH), "Delete every rendered preview file now", true).clicked() {
                clean = true;
            }
            ui.end_row();
        });
        hint(ui, "Proxies: Automatic makes them for heavy files; Always for every video larger than a proxy.");
        hint(ui, "The cache's folder and size count for projects opened from now on.");
        clean
    }

    fn timeline(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        egui::Grid::new("prefs timeline").num_columns(2).spacing([12.0, 8.0]).show(ui, |ui| {
            ui.label("Transition length");
            let (low, high) = Prefs::TRANSITION_SECONDS;
            ui.add(egui::DragValue::new(&mut d.transition_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
            ui.end_row();
            ui.label("Default video transition");
            egui::ComboBox::from_id_salt("prefs default transition")
                .selected_text(editor_core::TransitionKind::from_raw(&d.default_transition).map(|k| k.title()).unwrap_or("Cross dissolve"))
                .show_ui(ui, |ui| {
                    for k in editor_core::TransitionKind::ALL {
                        if ui.selectable_label(d.default_transition == k.raw(), k.title()).clicked() { d.default_transition = k.raw().to_string(); }
                    }
                });
            ui.end_row();
            ui.label("Audio crossfade length");
            let (low, high) = Prefs::TRANSITION_SECONDS;
            ui.add(egui::DragValue::new(&mut d.audio_crossfade_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
            ui.end_row();
            ui.label("Still image length");
            let (low, high) = Prefs::STILL_SECONDS;
            ui.add(egui::DragValue::new(&mut d.still_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
            ui.end_row();
            ui.label("Snapping");
            ui.checkbox(&mut d.snap, "Clips snap to edits, markers and the playhead");
            ui.end_row();
        });
        hint(ui, "Lengths are rounded to the project's frames. Still images are pictures, titles and adjustment layers.");
    }

    fn updates(&mut self, ui: &mut egui::Ui) {
        ui.checkbox(&mut self.draft.check_updates, "Look for a new version once a day");
        hint(ui, "When one is out, the status bar offers it. Help → Check for updates looks at any time.");
        ui.add_space(6.0);
        if widgets::plain_button(ui, "Check now", "Look for a new version now", true).clicked() { crate::update::updater().check_now(); }
    }
}

fn hint(ui: &mut egui::Ui, text: &str) {
    ui.add_space(4.0);
    ui.label(RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
}
