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
    Timeline,
    Audio,
    Captions,
    Export,
    Media,
    Shortcuts,
    Updates,
}

impl Page {
    const ALL: [Page; 10] = [Page::General, Page::Appearance, Page::Playback, Page::Timeline, Page::Audio, Page::Captions, Page::Export,
        Page::Media, Page::Shortcuts, Page::Updates];
    fn title(self) -> &'static str {
        match self {
            Page::General => "General", Page::Appearance => "Appearance", Page::Playback => "Playback", Page::Timeline => "Timeline",
            Page::Audio => "Audio", Page::Captions => "Captions", Page::Export => "Export", Page::Media => "Media & cache",
            Page::Shortcuts => "Keyboard shortcuts", Page::Updates => "Updates",
        }
    }
    fn icon(self) -> &'static str {
        match self {
            Page::General => icons::GRID, Page::Appearance => icons::DROPLET, Page::Playback => icons::PLAY, Page::Timeline => icons::LAYERS,
            Page::Audio => icons::VOLUME, Page::Captions => icons::TYPE, Page::Export => icons::SHARE, Page::Media => icons::FOLDER,
            Page::Shortcuts => icons::DOTS, Page::Updates => icons::DOWNLOAD,
        }
    }
}

/// The width of the names at the left of the settings, so the controls after them line up as in Effect Controls.
const NAME_WIDTH: f32 = widgets::NAME_WIDTH;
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
    /// "Open Keyboard Shortcuts" on its page (the window stays open).
    Shortcuts,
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

    /// Opens on a page by name, for the build's screenshots (DESTINOVA_DEMO_SCENE "dlg-prefs-<page>").
    pub fn open_on(&mut self, name: &str) {
        self.open();
        if let Some(p) = Page::ALL.iter().find(|p| p.title().to_lowercase().starts_with(name)) { self.page = *p; }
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
            .anchor(egui::Align2::CENTER_CENTER, egui::Vec2::ZERO).fixed_size(egui::vec2(SIDEBAR_WIDTH + PAGE_WIDTH + 24.0, 460.0)).show(ctx, |ui| {
            ui.horizontal_top(|ui| {
                // The sections, in a darker column: an icon and the name, the chosen one in the accent.
                egui::Frame::new().fill(*theme::SURFACE).corner_radius(theme::RADIUS + 1).inner_margin(egui::Margin::same(4)).show(ui, |ui| {
                    ui.set_width(SIDEBAR_WIDTH - 8.0);
                    ui.set_min_height(444.0);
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
                    ui.set_min_height(444.0);
                    ui.add_space(2.0);
                    ui.label(RichText::new(self.page.title()).font(theme::bold(theme::HEADING_SIZE)).color(egui::Color32::WHITE));
                    ui.add_space(4.0);
                    let (line, _) = ui.allocate_exact_size(egui::vec2(PAGE_WIDTH, 1.0), egui::Sense::hover());
                    ui.painter().hline(line.x_range(), line.center().y, egui::Stroke::new(1.0_f32, theme::LINE));
                    ui.add_space(8.0);
                    // A long page scrolls; the sections and the buttons stay.
                    egui::ScrollArea::vertical().max_height(390.0).auto_shrink([false, true]).show(ui, |ui| match self.page {
                        Page::General => self.general(ui),
                        Page::Appearance => self.appearance(ui),
                        Page::Playback => self.playback(ui),
                        Page::Audio => self.audio(ui),
                        Page::Media => if self.media(ui, ctx) { outcome = Some(Outcome::CleanCache); },
                        Page::Timeline => self.timeline(ui),
                        Page::Captions => self.captions(ui),
                        Page::Export => self.export(ui),
                        Page::Shortcuts => if self.shortcuts(ui) { outcome = Some(Outcome::Shortcuts); },
                        Page::Updates => self.updates(ui),
                    });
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
        heading(ui, "Backups");
        row(ui, "Backup copy every", |ui| {
            let (low, high) = Prefs::AUTOSAVE_MINUTES;
            widgets::scrub(ui, egui::DragValue::new(&mut d.autosave_minutes).range(low..=high).speed(0.2))
                .on_hover_text("0 makes none");
            ui.label(RichText::new(if d.autosave_minutes == 0 { "minutes (off)" } else { "minutes" }).color(theme::TEXT_DIM));
        });
        ui.add_enabled_ui(d.autosave_minutes > 0, |ui| {
            row(ui, "Keep", |ui| {
                let (low, high) = Prefs::AUTOSAVE_KEEP;
                widgets::scrub(ui, egui::DragValue::new(&mut d.autosave_keep).range(low..=high).speed(0.2));
                ui.label(RichText::new("copies of each project").color(theme::TEXT_DIM));
            });
        });
        hint(ui, "The project is saved as you work; these are extra copies, in the project's Auto-Save folder. After a crash the start page offers the newest.");
        heading(ui, "Time");
        row(ui, "Show times as", |ui| {
            egui::ComboBox::from_id_salt("prefs time display").selected_text(d.time_display.title()).width(200.0).show_ui(ui, |ui| {
                for t in prefs::TimeDisplay::ALL { ui.selectable_value(&mut d.time_display, t, t.title()); }
            });
        });
    }

    fn captions(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        heading(ui, "Automatic captions");
        let languages = crate::analysis::whisper::languages();
        let shown = d.caption_language.as_deref().and_then(|c| languages.iter().find(|l| l.0 == c)).map_or("Detect automatically", |l| l.1);
        row(ui, "Language", |ui| {
            egui::ComboBox::from_id_salt("prefs caption language").selected_text(shown).width(200.0).height(320.0).show_ui(ui, |ui| {
                ui.selectable_value(&mut d.caption_language, None, "Detect automatically");
                ui.separator();
                for (code, name) in &languages { ui.selectable_value(&mut d.caption_language, Some(code.to_string()), *name); }
            });
        });
        hint(ui, "The language the speech is heard in. Whisper (downloaded from the Captions panel) uses it; Windows' own speech recognition hears the language set in Windows' speech settings.");
    }

    fn export(&mut self, ui: &mut egui::Ui) {
        heading(ui, "Your presets");
        let presets = super::export_presets::list();
        if presets.is_empty() {
            hint(ui, "None yet. Press the star beside Preset in the Export window to keep the choices you made as a preset.");
        }
        for p in &presets {
            row(ui, &p.name, |ui| {
                if widgets::plain_button(ui, "Delete", &format!("Delete the preset {}", p.name), true).clicked() { super::export_presets::remove(&p.name); }
            });
        }
        if !presets.is_empty() { hint(ui, "Deleting a preset doesn't change files already exported. This happens at once, not at OK."); }
    }

    /// Gives true when "Open Keyboard Shortcuts" was pressed.
    fn shortcuts(&mut self, ui: &mut egui::Ui) -> bool {
        let mut open = false;
        heading(ui, "Keys");
        row(ui, "Commands", |ui| {
            if widgets::plain_button(ui, "Open Keyboard Shortcuts…", "Change the key of any command, or use Premiere Pro's, Final Cut Pro's or DaVinci Resolve's keys", true).clicked() { open = true; }
        });
        hint(ui, "Every command and its keys, on a keyboard or as a list. Changes there are kept as you make them; export them to use the same keys on another PC.");
        open
    }

    fn updates(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        heading(ui, "Updates");
        row(ui, "New versions", |ui| {
            ui.checkbox(&mut d.check_updates, "Look for one once a day");
        });
        row(ui, "", |ui| {
            if widgets::plain_button(ui, "Check now", "Look for a new version now", true).clicked() { crate::update::updater().check_now(); }
        });
        hint(ui, "When one is out, the status bar offers it.");
        heading(ui, "This version");
        row(ui, "Destinova Studio", |ui| { ui.label(format!("{} for Windows", env!("CARGO_PKG_VERSION"))); });
        hint(ui, &crate::update::about_text(&crate::update::updater()));
    }

    fn appearance(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        heading(ui, "Look");
        row(ui, "Style", |ui| {
            egui::ComboBox::from_id_salt("prefs interface style").selected_text(d.interface_style.title()).width(180.0).show_ui(ui, |ui| {
                for s in prefs::InterfaceStyle::ALL { ui.selectable_value(&mut d.interface_style, s, s.title()); }
            });
        });
        hint(ui, "Dark: neutral greys, as in Premiere. Midnight blue: navy panels with rounded corners.");
        row(ui, "Interface size", |ui| {
            // In steps of 10 %, from 90 % to 150 %.
            let mut percent = (d.ui_scale * 100.0).round() as i64;
            let (low, high) = Prefs::UI_SCALE;
            let slider = ui.add(egui::Slider::new(&mut percent, (low * 100.0) as i64..=(high * 100.0) as i64).step_by(10.0).suffix(" %"));
            slider.widget_info(|| egui::WidgetInfo::slider(true, percent as f64, "Interface size"));
            d.ui_scale = percent as f64 / 100.0;
            if widgets::plain_button(ui, "Reset", "Back to the usual size, 100 %", d.ui_scale != 1.0).clicked() { d.ui_scale = 1.0; }
        });
        row(ui, "High contrast", |ui| {
            ui.checkbox(&mut d.high_contrast, "Brighter words and lines, an edge round every control");
        });
        hint(ui, "All three change when you press OK.");
    }

    fn playback(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        heading(ui, "Preview");
        row(ui, "Quality", |ui| {
            egui::ComboBox::from_id_salt("prefs quality").selected_text(d.preview_quality.title()).width(180.0).show_ui(ui, |ui| {
                for q in PreviewQuality::ALL { ui.selectable_value(&mut d.preview_quality, q, q.title()); }
            });
        });
        hint(ui, "Where a new layout starts; the Program monitor's own menu changes it for now.");
        row(ui, "Drawn by", |ui| {
            egui::ComboBox::from_id_salt("prefs renderer").selected_text(d.renderer.title()).width(180.0).show_ui(ui, |ui| {
                for r in Renderer::ALL { ui.selectable_value(&mut d.renderer, r, r.title()); }
            });
        });
        hint(ui, "The processor is for a graphics card whose drivers draw the picture wrongly. Used from the next start.");
        heading(ui, "Play around the playhead");
        let (low, high) = Prefs::ROLL_SECONDS;
        row(ui, "Before (pre-roll)", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.pre_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        row(ui, "After (post-roll)", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.post_roll_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        hint(ui, "Sequence > Playback > Play around playhead plays this much before and after, then puts the playhead back.");
    }

    fn audio(&mut self, ui: &mut egui::Ui) {
        let outputs = self.outputs.get_or_insert_with(crate::media::recording::output_devices).clone();
        let d = &mut self.draft;
        heading(ui, "Output");
        row(ui, "Speakers", |ui| {
            let shown = match &d.audio_output {
                None => "Windows' default".to_string(),
                Some(id) => outputs.iter().find(|o| &o.id == id).map(|o| o.name.clone()).unwrap_or_else(|| "Not connected".into()),
            };
            egui::ComboBox::from_id_salt("prefs output").selected_text(shown).width(300.0).show_ui(ui, |ui| {
                ui.selectable_value(&mut d.audio_output, None, "Windows' default");
                for o in &outputs { ui.selectable_value(&mut d.audio_output, Some(o.id.clone()), &o.name); }
            });
        });
        hint(ui, "Used from the next time playback starts. When they are unplugged, Windows' default takes over.");
        row(ui, "Sample rate", |ui| {
            ui.label(RichText::new("The device's own; exports are 48 kHz").color(theme::TEXT));
        });
        hint(ui, "Set in Windows: Settings > System > Sound > the device > Properties.");
        heading(ui, "Scrubbing");
        row(ui, "Dragging the playhead", |ui| {
            ui.checkbox(&mut d.audio_scrubbing, "Plays the sound under it");
        });
        row(ui, "Shuttle (J, L)", |ui| {
            egui::ComboBox::from_id_salt("prefs shuttle sound").selected_text(d.shuttle_sound.title()).width(220.0).show_ui(ui, |ui| {
                for s in crate::media::scrub_sound::ShuttleSound::ALL { ui.selectable_value(&mut d.shuttle_sound, s, s.title()); }
            });
        });
        hint(ui, "At 2×, 4× and 8× (and backwards): its pitch kept, or sped up like a tape.");
    }

    /// Gives true when "Clean cache" was pressed.
    fn media(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) -> bool {
        let mut clean = false;
        heading(ui, "Proxies");
        row(ui, "Make proxies", |ui| {
            egui::ComboBox::from_id_salt("prefs proxies").selected_text(self.proxy_mode.title()).width(180.0).show_ui(ui, |ui| {
                for m in ProxyMode::ALL { ui.selectable_value(&mut self.proxy_mode, m, m.title()); }
            });
        });
        hint(ui, "Automatic: for heavy files. Always: for every video larger than a proxy.");
        heading(ui, "Render cache");
        tall_row(ui, "Folder", |ui| {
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
        row(ui, "Size", |ui| {
            let (low, high) = Prefs::CACHE_GB;
            widgets::scrub(ui, egui::DragValue::new(&mut self.draft.cache_limit_gb).range(low..=high).speed(0.5).suffix(" GB").max_decimals(0));
            ui.label(RichText::new("at most; the least used files go first").color(theme::TEXT_DIM));
        });
        row(ui, "While idle", |ui| {
            let r = ui.checkbox(&mut self.draft.render_while_idle, "Render heavy (red) stretches");
            r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, self.draft.render_while_idle, "Render while idle"));
        });
        row(ui, "", |ui| {
            if widgets::plain_button(ui, &format!("{} Clean cache", icons::TRASH), "Delete every rendered preview file now", true).clicked() {
                clean = true;
            }
        });
        hint(ui, "The folder and size count for projects opened from now on.");
        heading(ui, "Library");
        tall_row(ui, "Music and sounds", |ui| {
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
        clean
    }

    fn timeline(&mut self, ui: &mut egui::Ui) {
        let d = &mut self.draft;
        heading(ui, "Transitions");
        row(ui, "Video transition", |ui| {
            egui::ComboBox::from_id_salt("prefs default transition")
                .selected_text(editor_core::TransitionKind::from_raw(&d.default_transition).map(|k| k.title()).unwrap_or("Cross dissolve"))
                .width(180.0)
                .show_ui(ui, |ui| {
                    for k in editor_core::TransitionKind::ALL {
                        if ui.selectable_label(d.default_transition == k.raw(), k.title()).clicked() { d.default_transition = k.raw().to_string(); }
                    }
                });
        });
        let (low, high) = Prefs::TRANSITION_SECONDS;
        row(ui, "Its length", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.transition_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
        });
        row(ui, "Audio crossfade length", |ui| {
            widgets::scrub(ui, egui::DragValue::new(&mut d.audio_crossfade_seconds).range(low..=high).speed(0.02).suffix(" s").max_decimals(2));
        });
        hint(ui, "What Ctrl+D and Ctrl+Shift+D put on a cut. Lengths are rounded to the project's frames.");
        heading(ui, "Editing");
        row(ui, "Still image length", |ui| {
            let (low, high) = Prefs::STILL_SECONDS;
            widgets::scrub(ui, egui::DragValue::new(&mut d.still_seconds).range(low..=high).speed(0.05).suffix(" s").max_decimals(2));
        });
        hint(ui, "Pictures, titles and adjustment layers, when put on the timeline.");
        row(ui, "Snapping", |ui| {
            ui.checkbox(&mut d.snap, "Clips snap to edits, markers and the playhead");
        });
    }
}

/// A group of settings on a page: its name in small grey capitals, a hairline after it.
fn heading(ui: &mut egui::Ui, title: &str) { widgets::dialog_heading(ui, title); }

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
fn row(ui: &mut egui::Ui, name: &str, add: impl FnOnce(&mut egui::Ui)) { widgets::dialog_row(ui, name, add); }

/// A setting whose controls take more than one line (a folder and its buttons): the name stays on the first line.
fn tall_row(ui: &mut egui::Ui, name: &str, add: impl FnOnce(&mut egui::Ui)) { widgets::dialog_tall_row(ui, name, add); }

/// A folder's path, in a sunken field so it reads as a value.
fn path_label(ui: &mut egui::Ui, path: &std::path::Path) {
    egui::Frame::new().fill(ui.visuals().extreme_bg_color).corner_radius(theme::RADIUS).inner_margin(egui::Margin::symmetric(6, 3)).show(ui, |ui| {
        ui.set_width(PAGE_WIDTH - NAME_WIDTH - 20.0);
        ui.add(egui::Label::new(RichText::new(path.display().to_string()).monospace().size(theme::SMALL_SIZE).color(theme::TEXT)).truncate());
    });
}

/// Small grey words under the settings, explaining them; lined up with the controls, under the names' column.
fn hint(ui: &mut egui::Ui, text: &str) { widgets::dialog_hint(ui, text); }
