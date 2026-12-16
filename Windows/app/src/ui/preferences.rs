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
    fn icon(self) -> &'static str {
        match self {
            Page::General => icons::GRID, Page::Appearance => icons::DROPLET, Page::Playback => icons::PLAY, Page::Audio => icons::VOLUME,
            Page::Media => icons::FOLDER, Page::Timeline => icons::LAYERS, Page::Updates => icons::DOWNLOAD,
        }
    }
}

/// The width of the names at the left of the settings, so the controls after them line up as in Effect Controls.
const NAME_WIDTH: f32 = 150.0;
/// The sections' column at the left.
const SIDEBAR_WIDTH: f32 = 168.0;
/// The settings' side.
const PAGE_WIDTH: f32 = 500.0;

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
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO).fixed_size(egui::vec2(SIDEBAR_WIDTH + PAGE_WIDTH + 24.0, 400.0)).show(ctx, |ui| {
            ui.horizontal_top(|ui| {
                // The sections, in a darker column: an icon and the name, the chosen one in the accent.
                egui::Frame::new().fill(*theme::SURFACE).corner_radius(theme::RADIUS + 1).inner_margin(egui::Margin::same(4)).show(ui, |ui| {
                    ui.set_width(SIDEBAR_WIDTH - 8.0);
                    ui.set_min_height(384.0);
                    ui.vertical(|ui| {
                        ui.spacing_mut().item_spacing.y = 2.0;
                        for page in Page::ALL {
                            if section_button(ui, page, self.page == page).clicked() { self.page = page; }
                        }
                    });
                });
                ui.add_space(14.0);
                ui.vertical(|ui| {
                    ui.set_width(PAGE_WIDTH);
                    ui.set_min_height(384.0);
                    ui.add_space(2.0);
                    ui.label(RichText::new(self.page.title()).font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
                    ui.add_space(4.0);
                    let (line, _) = ui.allocate_exact_size(egui::vec2(PAGE_WIDTH, 1.0), egui::Sense::hover());
                    ui.painter().hline(line.x_range(), line.center().y, egui::Stroke::new(1.0_f32, theme::LINE));
                    ui.add_space(8.0);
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
        note(ui, "The project is saved as you work. Besides, a backup copy of it can be made now and then, for going \
                  back to an earlier state or after something went wrong.");
        row(ui, "Backup copy every", |ui| {
            let (low, high) = Prefs::AUTOSAVE_MINUTES;
            widgets::scrub(ui, egui::DragValue::new(&mut d.autosave_minutes).range(low..=high).speed(0.2))
                .on_hover_text("0 makes none");
            ui.label(RichText::new(if d.autosave_minutes == 0 { "minutes (off)" } else { "minutes" }).color(theme::TEXT_DIM));
        });
        ui.add_enabled_ui(d.autosave_minutes > 0, |ui| {
            row(ui, "Keep the newest", |ui| {
                let (low, high) = Prefs::AUTOSAVE_KEEP;
                widgets::scrub(ui, egui::DragValue::new(&mut d.autosave_keep).range(low..=high).speed(0.2));
                ui.label(RichText::new("copies of each project").color(theme::TEXT_DIM));
            });
        });
        hint(ui, "The copies are in the project's folder, in Auto-Save. After a crash the start page offers the newest.");
        row(ui, "Show times as", |ui| {
            egui::ComboBox::from_id_salt("prefs time display").selected_text(d.time_display.title()).width(200.0).show_ui(ui, |ui| {
                for t in prefs::TimeDisplay::ALL { ui.selectable_value(&mut d.time_display, t, t.title()); }
            });
        });
        hint(ui, "The clocks, lengths and readouts. Frames count from 0 at the start, whatever the frame rate.");
    }

    fn appearance(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        row(ui, "Style", |ui| {
            egui::ComboBox::from_id_salt("prefs interface style").selected_text(d.interface_style.title()).width(180.0).show_ui(ui, |ui| {
                for s in prefs::InterfaceStyle::ALL { ui.selectable_value(&mut d.interface_style, s, s.title()); }
            });
        });
        row(ui, "Interface size", |ui| {
            // In steps of 10 %, from 90 % to 150 %.
            let mut percent = (d.ui_scale * 100.0).round() as i64;
            let (low, high) = Prefs::UI_SCALE;
            let slider = ui.add(egui::Slider::new(&mut percent, (low * 100.0) as i64..=(high * 100.0) as i64).step_by(10.0).suffix(" %"));
            slider.widget_info(|| egui::WidgetInfo::slider(true, percent as f64, "Interface size"));
            d.ui_scale = percent as f64 / 100.0;
            if widgets::plain_button(ui, "100 %", "The usual size", d.ui_scale != 1.0).clicked() { d.ui_scale = 1.0; }
        });
        row(ui, "Contrast", |ui| {
            ui.checkbox(&mut d.high_contrast, "High contrast");
        });
        hint(ui, "High contrast: brighter words and lines, an edge round every control.");
        hint(ui, "Bigger sizes suit high-resolution screens and reading from further away. Both change when you press OK.");
        hint(ui, "Every control can also be reached with the keyboard: Tab moves between them, Space or Enter presses one.");
    }

    fn playback(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        row(ui, "Preview quality", |ui| {
            egui::ComboBox::from_id_salt("prefs quality").selected_text(d.preview_quality.title()).width(180.0).show_ui(ui, |ui| {
                for q in PreviewQuality::ALL { ui.selectable_value(&mut d.preview_quality, q, q.title()); }
            });
        });
        row(ui, "Renderer", |ui| {
            egui::ComboBox::from_id_salt("prefs renderer").selected_text(d.renderer.title()).width(180.0).show_ui(ui, |ui| {
                for r in Renderer::ALL { ui.selectable_value(&mut d.renderer, r, r.title()); }
            });
        });
        let (low, high) = Prefs::ROLL_SECONDS;
        row(ui, "Pre-roll", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.pre_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        row(ui, "Post-roll", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.post_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        hint(ui, "Sequence > Playback > Play around playhead plays from the pre-roll before the playhead to the post-roll after it, then stops with the playhead back where it was.");
        hint(ui, "Preview quality is where a new layout starts; the Program monitor's own menu changes it for now.");
        hint(ui, "Processor: for a graphics card whose drivers draw the picture wrongly. A new renderer is used from the \
                  next time Destinova Studio starts.");
    }

    fn audio(&mut self, ui: &mut egui::Ui) {
        let outputs = self.outputs.get_or_insert_with(crate::media::recording::output_devices).clone();
        let d = &mut self.draft;
        row(ui, "Output", |ui| {
            let shown = match &d.audio_output {
                None => "Windows' default".to_string(),
                Some(id) => outputs.iter().find(|o| &o.id == id).map(|o| o.name.clone()).unwrap_or_else(|| "Not connected".into()),
            };
            egui::ComboBox::from_id_salt("prefs output").selected_text(shown).width(300.0).show_ui(ui, |ui| {
                ui.selectable_value(&mut d.audio_output, None, "Windows' default");
                for o in &outputs { ui.selectable_value(&mut d.audio_output, Some(o.id.clone()), &o.name); }
            });
        });
        row(ui, "Sample rate", |ui| {
            ui.label(RichText::new("The device's own; exports are 48 kHz").color(theme::TEXT));
        });
        row(ui, "Scrubbing", |ui| {
            ui.checkbox(&mut d.audio_scrubbing, "Play the sound while dragging the playhead");
        });
        row(ui, "Shuttle (J, L)", |ui| {
            egui::ComboBox::from_id_salt("prefs shuttle sound").selected_text(d.shuttle_sound.title()).width(220.0).show_ui(ui, |ui| {
                for s in crate::media::scrub_sound::ShuttleSound::ALL { ui.selectable_value(&mut d.shuttle_sound, s, s.title()); }
            });
        });
        hint(ui, "Shuttling at 2×, 4× and 8× (and backwards) plays the sound too: with its pitch kept (short pieces of it at normal speed), or simply sped up like a tape.");
        hint(ui, "The sound plays on these speakers or headphones from the next time playback starts. When they are unplugged, Windows' default takes over.");
        hint(ui, "The sample rate of playback is the one the device is set to in Windows (Settings > System > Sound > the device > Properties); Destinova Studio follows it.");
    }

    /// Gives true when "Clean cache" was pressed.
    fn media(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) -> bool {
        let mut clean = false;
        row(ui, "Proxies", |ui| {
            egui::ComboBox::from_id_salt("prefs proxies").selected_text(self.proxy_mode.title()).width(180.0).show_ui(ui, |ui| {
                for m in ProxyMode::ALL { ui.selectable_value(&mut self.proxy_mode, m, m.title()); }
            });
        });
        tall_row(ui, "Render cache folder", |ui| {
            let shown = self.draft.cache_folder.clone().unwrap_or_else(crate::render_cache::CacheStore::default_folder);
            path_label(ui, &shown);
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
        tall_row(ui, "Library folder", |ui| {
            path_label(ui, &prefs::library_folder_of(&self.draft));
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
        row(ui, "Background rendering", |ui| {
            let r = ui.checkbox(&mut self.draft.render_while_idle, "Render heavy (red) stretches while the app is idle");
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, self.draft.render_while_idle, "Render while idle"));
        });
        row(ui, "Render cache size", |ui| {
            let (low, high) = Prefs::CACHE_GB;
            widgets::scrub(ui, egui::DragValue::new(&mut self.draft.cache_limit_gb).range(low..=high).speed(0.5).suffix(" GB").max_decimals(0));
            ui.label(RichText::new("at most; the least used files go first").color(theme::TEXT_DIM));
        });
        row(ui, "", |ui| {
            if widgets::plain_button(ui, &format!("{} Clean cache", icons::TRASH), "Delete every rendered preview file now", true).clicked() {
                clean = true;
            }
        });
        hint(ui, "Proxies: Automatic makes them for heavy files; Always for every video larger than a proxy.");
        hint(ui, "The cache's folder and size count for projects opened from now on.");
        clean
    }

    fn timeline(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        let (low, high) = Prefs::TRANSITION_SECONDS;
        row(ui, "Transition length", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.transition_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
        });
        row(ui, "Default video transition", |ui| {
            egui::ComboBox::from_id_salt("prefs default transition")
                .selected_text(editor_core::TransitionKind::from_raw(&d.default_transition).map(|k| k.title()).unwrap_or("Cross dissolve"))
                .show_ui(ui, |ui| {
                    for k in editor_core::TransitionKind::ALL {
                        if ui.selectable_label(d.default_transition == k.raw(), k.title()).clicked() { d.default_transition = k.raw().to_string(); }
                    }
                });
        });
        row(ui, "Audio crossfade length", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.audio_crossfade_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
        });
        row(ui, "Still image length", |ui| {
            let (low, high) = Prefs::STILL_SECONDS;
            widgets::scrub(ui, egui::DragValue::new(&mut d.still_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        row(ui, "Snapping", |ui| {
            ui.checkbox(&mut d.snap, "Clips snap to edits, markers and the playhead");
        });
        hint(ui, "Lengths are rounded to the project's frames. Still images are pictures, titles and adjustment layers.");
    }

    fn updates(&mut self, ui: &mut egui::Ui) {
        row(ui, "New versions", |ui| {
            ui.checkbox(&mut self.draft.check_updates, "Look for one once a day");
        });
        row(ui, "", |ui| {
            if widgets::plain_button(ui, "Check now", "Look for a new version now", true).clicked() { crate::update::updater().check_now(); }
        });
        hint(ui, "When one is out, the status bar offers it. Help → Check for updates looks at any time.");
    }
}

/// A section in the column at the left: its icon and name, a band of the accent with a bar at its left edge when
/// it is the one shown, a grey band while hovered.
fn section_button(ui: &mut egui::Ui, page: Page, chosen: bool) -> egui::Response {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(ui.available_width(), theme::ROW + 4.0), egui::Sense::click());
    let p = ui.painter();
    if chosen {
        p.rect_filled(rect, theme::RADIUS, theme::ACCENT_DIM);
        p.rect_filled(egui::Rect::from_min_size(rect.min + egui::vec2(0.0, 6.0), egui::vec2(3.0, rect.height() - 12.0)), 1.5, theme::ACCENT);
    } else if r.hovered() {
        p.rect_filled(rect, theme::RADIUS, theme::HOVER);
    }
    let colour = if chosen { egui::Color32::WHITE } else if r.hovered() { *theme::TEXT } else { *theme::TEXT_DIM };
    p.text(egui::pos2(rect.left() + 20.0, rect.center().y), egui::Align2::CENTER_CENTER, page.icon(), egui::FontId::proportional(theme::ICON_SIZE - 1.0),
        if chosen { theme::ACCENT } else { colour });
    p.text(egui::pos2(rect.left() + 36.0, rect.center().y), egui::Align2::LEFT_CENTER, page.title(), egui::FontId::proportional(theme::TEXT_SIZE), colour);
    widgets::focus_ring(ui, &r, rect);
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::SelectableLabel, true, chosen, page.title()));
    r
}

/// One setting: its name in a fixed column at the left, its controls after it on the same line.
fn row(ui: &mut egui::Ui, name: &str, add: impl FnOnce(&mut egui::Ui)) {
    ui.horizontal(|ui| {
        ui.set_min_height(theme::ROW + 2.0);
        widgets::row_name(ui, name, NAME_WIDTH);
        add(ui);
    });
}

/// A setting whose controls take more than one line (a folder and its buttons): the name stays on the first line.
fn tall_row(ui: &mut egui::Ui, name: &str, add: impl FnOnce(&mut egui::Ui)) {
    ui.horizontal_top(|ui| {
        widgets::row_name(ui, name, NAME_WIDTH);
        ui.vertical(|ui| {
            ui.add_space(4.0);
            add(ui);
        });
    });
    ui.add_space(4.0);
}

/// A folder's path, in a sunken field so it reads as a value.
fn path_label(ui: &mut egui::Ui, path: &std::path::Path) {
    egui::Frame::new().fill(ui.visuals().extreme_bg_color).corner_radius(theme::RADIUS).inner_margin(egui::Margin::symmetric(6, 3)).show(ui, |ui| {
        ui.set_width(PAGE_WIDTH - NAME_WIDTH - 20.0);
        ui.add(egui::Label::new(RichText::new(path.display().to_string()).monospace().size(theme::SMALL_SIZE).color(theme::TEXT)).truncate());
    });
}

/// Words that introduce a page, at the top of it.
fn note(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).color(theme::TEXT_DIM));
    ui.add_space(6.0);
}

/// Small grey words under the settings, explaining them; lined up with the controls, under the names' column.
fn hint(ui: &mut egui::Ui, text: &str) {
    ui.add_space(2.0);
    ui.horizontal_top(|ui| {
        ui.add_space(NAME_WIDTH + ui.spacing().item_spacing.x);
        ui.add(egui::Label::new(RichText::new(text).size(theme::SMALL_SIZE).color(theme::TEXT_FAINT)).wrap());
    });
}
