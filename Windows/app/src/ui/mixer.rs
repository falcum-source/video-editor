//! The Audio Track Mixer, as in desktop editors: a channel strip for each audio track and one for the master, side
//! by side. Each strip has a pan knob, mute and solo, a fader in dB beside a stereo meter with a peak-hold line and
//! a clip light, and the track's name. Under the strips: the mix's loudness as it plays (momentary LUFS) and
//! "Analyse loudness", which measures the whole mix in the background (EBU R128), and "Normalise", which measures
//! it and brings it to a target with the master fader, as the iPad's `normalizeLoudness(target:scope: .mix)` does.
//!
//! Past the faders (MixRouting, as the iPad): submix strips after the tracks, an effects button on every strip
//! (track, submix and master inserts, edited in a window of their own), and on a track strip where it goes (the
//! master or a submix) and its sends to submixes.
//!
//! Every fader or knob drag is one undo step (`Editor::begin_drag` … `end_drag`); a click on mute or solo is one.
//! The rules are editor_core's mixer.rs. The mixer works on the main timeline's tracks.


use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::audio_fx::{LoudnessReport, LoudnessTarget};
use crate::media::{self, AudioLevels};
use crossbeam_channel::Receiver;
use crate::automation::{self, Mode, Pass};
use editor_core::mix::{MixAutomation, MixStrip};
use editor_core::Time;
use editor_core::{mixer as rules, EditError, Id, Project, TrackKind};
use egui::{Align2, Color32, CornerRadius, FontId, Pos2, Rect, Response, RichText, Sense, Stroke, Ui, Vec2};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// The width of one channel strip.
const STRIP_WIDTH: f32 = 76.0;
/// The quietest level the meters show, dBFS.
const METER_FLOOR: f64 = -60.0;
/// How long a peak-hold line stays before it falls.
const HOLD_TIME: Duration = Duration::from_millis(1500);
/// How fast a meter falls once the sound gets quieter, dB per second (as a peak programme meter).
const FALL_RATE: f64 = 24.0;
/// Pixels of drag for the whole pan range.
const KNOB_TRAVEL: f32 = 160.0;
const METER_GREEN: Color32 = Color32::from_rgb(86, 196, 118);

/// Fader positions (0 at the bottom … 1 at the top) of some levels in dB (the top is +12.04 dB, a gain of 4): the
/// scale is spread out around 0 dB, where the fine work is, and squeezed at the quiet end, as on a mixing desk.
const FADER_SCALE: [(f64, f32); 8] =
    [(-90.0, 0.0), (-60.0, 0.05), (-40.0, 0.2), (-20.0, 0.43), (-10.0, 0.6), (0.0, 0.78), (6.0, 0.89), (12.041_199_826_559_248, 1.0)];
/// The marks drawn beside a fader.
const FADER_MARKS: [f64; 7] = [12.0, 6.0, 0.0, -6.0, -12.0, -24.0, -48.0];

/// The fader position (0…1) of a gain (0…4).
pub fn fader_position(gain: f64) -> f32 {
    let db = rules::decibels(gain);
    if !db.is_finite() || db <= FADER_SCALE[0].0 { return 0.0; }
    for pair in FADER_SCALE.windows(2) {
        let ((d0, p0), (d1, p1)) = (pair[0], pair[1]);
        if db <= d1 { return p0 + (p1 - p0) * ((db - d0) / (d1 - d0)) as f32; }
    }
    1.0
}

/// The gain of a fader position; the bottom is silence.
pub fn fader_gain(position: f32) -> f64 {
    let p = position.clamp(0.0, 1.0);
    if p <= 0.0 { return 0.0; }
    for pair in FADER_SCALE.windows(2) {
        let ((d0, p0), (d1, p1)) = (pair[0], pair[1]);
        if p <= p1 { return rules::clamp(rules::gain(d0 + (d1 - d0) * f64::from((p - p0) / (p1 - p0)))); }
    }
    rules::VOLUME_MAX
}

/// A gain as a fader shows it: "+3.5", "0.0", "−12.0", "−∞".
pub fn db_text(gain: f64) -> String {
    let db = rules::decibels(gain);
    if !db.is_finite() || db < -89.95 { return "−∞".into(); }
    let tenths = (db * 10.0).round() as i64;
    let text = format!("{}.{}", tenths.abs() / 10, tenths.abs() % 10);
    match tenths { 0 => text, t if t > 0 => format!("+{text}"), _ => format!("−{text}") }
}

/// A pan as a knob shows it: "C", "L40", "R100".
pub fn pan_text(pan: f64) -> String {
    let n = (pan.clamp(-1.0, 1.0) * 100.0).round() as i64;
    match n { 0 => "C".into(), n if n < 0 => format!("L{}", -n), n => format!("R{n}") }
}

/// A level (dBFS, LUFS…) with one decimal, or a dash.
fn level_text(v: Option<f64>, unit: &str) -> String {
    match v.filter(|v| v.is_finite()) {
        Some(v) => format!("{}{:.1} {unit}", if v < 0.0 { "−" } else { "" }, v.abs()),
        None => format!("– {unit}"),
    }
}

/// What one strip's meter shows: its level (falling slowly), the peak held for a moment, and whether it went over
/// 0 dBFS since the clip light was last cleared.
#[derive(Clone, Copy)]
struct MeterState {
    level: [f64; 2],
    rms: [f64; 2],
    hold: [f64; 2],
    held_at: [Instant; 2],
    clipped: bool,
}

impl MeterState {
    fn new() -> MeterState {
        let now = Instant::now();
        MeterState { level: [METER_FLOOR; 2], rms: [METER_FLOOR; 2], hold: [METER_FLOOR; 2], held_at: [now; 2], clipped: false }
    }

    /// Takes in the newest peaks (dBFS, left and right), `dt` seconds after the last.
    fn feed(&mut self, peaks: [f64; 2], rms: [f64; 2], dt: f64) {
        let now = Instant::now();
        for i in 0..2 {
            let p = if peaks[i].is_finite() { peaks[i] } else { METER_FLOOR };
            self.level[i] = p.max(self.level[i] - FALL_RATE * dt).max(METER_FLOOR);
            let r = if rms[i].is_finite() { rms[i] } else { METER_FLOOR };
            self.rms[i] = r.max(self.rms[i] - FALL_RATE * dt).max(METER_FLOOR);
            if p >= self.hold[i] || now.duration_since(self.held_at[i]) > HOLD_TIME {
                self.hold[i] = p.max(METER_FLOOR);
                self.held_at[i] = now;
            }
            if p >= 0.0 { self.clipped = true; }
        }
    }

    fn quiet(&self) -> bool { self.level.iter().chain(&self.hold).chain(&self.rms).all(|&l| l <= METER_FLOOR) }
}

/// A loudness measurement running on its own thread.
struct Measuring {
    progress: Arc<AtomicU64>,
    cancel: Arc<AtomicBool>,
    result: Receiver<Result<LoudnessReport, String>>,
    /// The project measured: the report says whether the mix changed since.
    project: Arc<Project>,
    /// Set for "Normalise": the master fader is set for this target once measured.
    then_normalise: Option<LoudnessTarget>,
}

impl Measuring {
    fn fraction(&self) -> f64 { f64::from_bits(self.progress.load(Ordering::Relaxed)) }
}

/// A fader or knob being dragged: which (a track, or None for the master), and its value when the drag began.
#[derive(Clone, Copy, PartialEq)]
struct Drag {
    track: MixStrip,
    knob: bool,
    start: f32,
    moved: f32,
}

/// What the mixer remembers between frames. Keep one for the editor (it holds the meters' fall and peak hold, and
/// a measurement going on).
pub struct Mixer {
    meters: HashMap<Id, MeterState>,
    master: MeterState,
    last_feed: Instant,
    drag: Option<Drag>,
    measuring: Option<Measuring>,
    /// The last measurement, and the project it was made of.
    report: Option<(LoudnessReport, Arc<Project>)>,
    /// A normalisation measured during a drag waits for the drag to end.
    waiting_gain: Option<(f64, LoudnessTarget)>,
    target: LoudnessTarget,
    /// For the build's screenshot: made-up levels in place of the player's.
    demo: bool,
    /// The strip whose effects window is open.
    effects_open: Option<MixStrip>,
    /// Each strip's automation mode (Read when not set).
    modes: HashMap<MixStrip, Mode>,
    /// While playing with a strip in Write, Touch or Latch: each control's pass, and the playhead last sampled.
    passes: Vec<(MixStrip, MixAutomation, Pass)>,
    recording: Option<Time>,
    /// A control held during a pass: its value now.
    live: HashMap<(MixStrip, MixAutomation), f64>,
    /// Strips picked by their names (click; Ctrl-click for more), for pasting effects to all of them.
    picked: Vec<MixStrip>,
    /// Effects copied from a strip ("Copy effects"), with where they came from.
    copied: Option<(String, Vec<editor_core::audio_effects::AudioEffect>)>,
}

impl Default for Mixer {
    fn default() -> Mixer {
        Mixer {
            meters: HashMap::new(), master: MeterState::new(), last_feed: Instant::now(), drag: None, measuring: None,
            report: None, waiting_gain: None, target: LoudnessTarget::Streaming, demo: false, effects_open: None,
            modes: HashMap::new(), passes: vec![], recording: None, live: HashMap::new(), picked: vec![], copied: None,
        }
    }
}

/// The Audio Track Mixer panel, to put in a panel or a window of the editor: the strips (scrolling sideways when
/// there are many tracks), then the loudness bar.
pub fn mixer_panel(ui: &mut Ui, mixer: &mut Mixer, editor: &mut Editor) { mixer.ui(ui, editor) }

impl Mixer {
    /// Esc on the effects window of a strip.
    pub fn close_effects(&mut self) { self.effects_open = None; }
    /// For the build's screenshot (DESTINOVA_DEMO_SCENE "dlg-mixer-fx").
    pub fn open_master_effects_for_demo(&mut self) { self.effects_open = Some(MixStrip::Master); }

    pub fn ui(&mut self, ui: &mut Ui, editor: &mut Editor) {
        self.automate(editor);
        let levels = self.levels(editor);
        self.feed(levels, editor.project());
        self.settle_measurement(editor);
        if editor.is_playing() || self.measuring.is_some() || !self.all_quiet() { ui.ctx().request_repaint(); }

        let bar_height = 52.0;
        let strips_height = (ui.available_height() - bar_height - 8.0).max(250.0);
        egui::ScrollArea::horizontal().id_salt("mixer strips").auto_shrink([false, true]).show(ui, |ui| {
            ui.horizontal_top(|ui| {
                ui.spacing_mut().item_spacing.x = 3.0;
                let tracks: Vec<Id> = editor.project().tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| t.id).collect();
                for id in tracks { self.strip(ui, editor, MixStrip::Track(id), strips_height); }
                if editor.project().tracks.iter().all(|t| t.kind != TrackKind::Audio) {
                    ui.allocate_ui(Vec2::new(120.0, strips_height), |ui| {
                        ui.label(RichText::new("No audio tracks").color(theme::TEXT_DIM));
                    });
                }
                let submixes: Vec<Id> = editor.project().mix().submixes.iter().map(|s| s.id).collect();
                if !submixes.is_empty() { ui.add_space(6.0); }
                for id in submixes { self.strip(ui, editor, MixStrip::Submix(id), strips_height); }
                // A new submix, between the submixes and the master.
                let (rect, _) = ui.allocate_exact_size(Vec2::new(26.0, strips_height), Sense::hover());
                let r = ui.put(Rect::from_center_size(Pos2::new(rect.center().x, rect.top() + 14.0), Vec2::splat(24.0)),
                    egui::Button::new(icons::PLUS).frame(false));
                r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Add submix"));
                if r.on_hover_text("Add a submix (a bus): send tracks to it to treat them together").clicked() {
                    editor.edit("Add submix", |p| { p.add_submix(None); Ok(()) });
                }
                self.strip(ui, editor, MixStrip::Master, strips_height);
            });
        });
        self.effects_window(ui, editor);
        ui.add_space(2.0);
        self.loudness_bar(ui, editor);
    }

    fn levels(&self, editor: &Editor) -> AudioLevels { if self.demo { demo_levels(editor.project()) } else { editor.meters() } }

    /// For the build's screenshot (the demo project): a second audio track, faders, pans, a solo and a mute set,
    /// made-up levels as if playing, one clip light lit and a loudness measurement.
    pub fn set_up_demo(&mut self, editor: &mut Editor) {
        self.demo = true;
        editor.edit("Demo", |p| {
            let voice = p.add_track(TrackKind::Audio);
            if let Some(t) = p.tracks.iter_mut().find(|t| t.id == voice) { t.name = "Voice-over".into(); }
            let audio: Vec<Id> = p.tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| t.id).collect();
            p.set_track_volume(audio[0], rules::gain(-4.5))?;
            p.set_track_pan(audio[0], -0.3)?;
            p.set_track_volume(voice, rules::gain(2.0))?;
            if let Some(&third) = audio.get(2) { p.set_track_muted(third, true)?; }
            // Routing: a reverb bus the voice-over is sent to, and a limiter on the master.
            let bus = p.add_submix(Some("Reverb bus")).id;
            p.add_mix_effect("reverb", MixStrip::Submix(bus))?;
            p.set_submix_volume(bus, rules::gain(-6.0))?;
            p.add_send(voice, bus, rules::gain(-3.0), false)?;
            p.add_mix_effect("compressor", MixStrip::Track(voice))?;
            p.add_mix_effect("limiter", MixStrip::Master)?;
            // The voice-over's fader written down and back up (its strip shows Touch with a keyframe diamond).
            let s = Time::seconds;
            p.set_mix_automation(&[(s(0.0), 1.0), (s(2.0), 0.4), (s(4.0), 1.0)], MixAutomation::Volume, MixStrip::Track(voice))?;
            p.set_master_volume(rules::gain(-1.0))
        });
        let mut report = LoudnessReport::SILENT;
        report.integrated = Some(-15.2);
        report.loudness_range = 6.4;
        report.true_peak = Some(-0.6);
        report.seconds = 20.0;
        if let Some(voice) = editor.project().tracks.iter().rev().find(|t| t.kind == TrackKind::Audio) {
            self.modes.insert(MixStrip::Track(voice.id), Mode::Touch);
        }
        self.report = Some((report, Arc::new(editor.project().clone())));
        for _ in 0..3 { self.feed(demo_levels(editor.project()), editor.project()); }
        if let Some(m) = self.meters.values_mut().next() { m.clipped = true; }
    }

    fn all_quiet(&self) -> bool { self.master.quiet() && self.meters.values().all(MeterState::quiet) }

    /// Takes in the player's newest levels: the master's, and each audio track's (`levels.tracks` is by the
    /// track's place in the project).
    fn feed(&mut self, levels: AudioLevels, project: &Project) {
        let dt = self.last_feed.elapsed().as_secs_f64().min(0.5);
        self.last_feed = Instant::now();
        let c = &levels.channels;
        self.master.feed([c[0].peak, c[1].peak], [c[0].rms, c[1].rms], dt);
        let floor = [AudioLevels::FLOOR; 2];
        for (i, track) in project.tracks.iter().enumerate() {
            if track.kind != TrackKind::Audio { continue; }
            let peaks = levels.tracks.get(i).copied().unwrap_or(floor);
            self.meters.entry(track.id).or_insert_with(MeterState::new).feed(peaks, floor, dt);
        }
        for (k, submix) in project.mix().submixes.iter().enumerate() {
            let peaks = levels.submixes.get(k).copied().unwrap_or(floor);
            self.meters.entry(submix.id).or_insert_with(MeterState::new).feed(peaks, floor, dt);
        }
        let sends = media::mix::send_order(project);
        for (k, send) in sends.iter().enumerate() {
            let peaks = levels.sends.get(k).copied().unwrap_or(floor);
            self.meters.entry(*send).or_insert_with(MeterState::new).feed(peaks, floor, dt);
        }
        self.meters.retain(|id, _| project.track(*id).is_some() || project.submix(*id).is_some() || sends.contains(id));
    }

    // MARK: A strip

    /// One channel strip: a track's, a submix's or the master's.
    fn strip(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, height: f32) {
        let (rect, _) = ui.allocate_exact_size(Vec2::new(STRIP_WIDTH, height), Sense::hover());
        let master = strip == MixStrip::Master;
        let submix = matches!(strip, MixStrip::Submix(_));
        let fill = if master { theme::BG } else if submix { theme::PANEL } else { theme::RAISED };
        let picked = self.picked.contains(&strip);
        ui.painter().rect(rect, CornerRadius::same(*theme::RADIUS), fill,
            if picked { Stroke::new(2.0_f32, theme::ACCENT) } else { Stroke::new(1.0_f32, theme::LINE) }, egui::StrokeKind::Inside);
        let p = editor.project();
        let heard = media::mix::with_solo_safe(p);
        let (name, volume, pan, muted, solo, audible) = match strip {
            MixStrip::Track(id) => match heard.track(id) {
                Some(t) => (t.name.clone(), t.volume, t.pan, t.muted, p.track(id).is_some_and(|t| t.solo), heard.is_audible(t)),
                None => return,
            },
            MixStrip::Submix(id) => match p.submix(id) {
                Some(s) => (s.name.clone(), s.volume, s.pan, s.muted, s.solo, !s.muted),
                None => return,
            },
            MixStrip::Master => ("Master".to_string(), p.master_volume, 0.0, false, false, true),
        };
        let effects = p.mix_effects(strip).len();
        // While playing the controls show what is heard: what is being written, else the automation.
        let volume = self.shown(editor, strip, MixAutomation::Volume, volume);
        let pan = if master { pan } else { self.shown(editor, strip, MixAutomation::Pan, pan) };
        // The track's colour across the top, as its header on the timeline.
        if let MixStrip::Track(id) = strip {
            if let Some(index) = p.tracks.iter().position(|t| t.id == id) {
                let band = Rect::from_min_size(rect.min + Vec2::new(1.0, 1.0), Vec2::new(rect.width() - 2.0, 4.0));
                ui.painter().rect_filled(band, CornerRadius { nw: *theme::RADIUS, ne: *theme::RADIUS, sw: 0, se: 0 },
                    super::timeline::track_colour(p, index).gamma_multiply(if audible { 1.0 } else { 0.4 }));
            }
        }
        let safe = match strip { MixStrip::Track(id) => p.track(id).is_some_and(media::mix::solo_safe), _ => false };
        let inner = rect.shrink2(Vec2::new(5.0, 5.0));
        let mut y = inner.top();

        // The pan knob (the master has none: a heading in its place keeps the faders level).
        let knob_rect = Rect::from_min_size(Pos2::new(inner.left(), y), Vec2::new(inner.width(), 40.0));
        if master {
            ui.painter().text(knob_rect.center(), Align2::CENTER_CENTER, "MASTER", theme::bold(theme::SMALL_SIZE), theme::ACCENT);
        } else {
            self.pan_knob(ui, editor, strip, pan, knob_rect);
        }
        y += 44.0;

        // Mute and solo.
        let buttons = Rect::from_min_size(Pos2::new(inner.left(), y), Vec2::new(inner.width(), 18.0));
        if !master {
            let half = (buttons.width() - 4.0) / 2.0;
            let m = Rect::from_min_size(buttons.min, Vec2::new(half, buttons.height()));
            let s = Rect::from_min_size(Pos2::new(m.right() + 4.0, buttons.top()), Vec2::new(half, buttons.height()));
            if letter_button(ui, m, "M", muted, theme::AMBER, &format!("Mute {name}")).clicked() {
                let what = if muted { "Unmute" } else { "Mute" };
                match strip {
                    MixStrip::Track(id) => { editor.edit(&format!("{what} track"), |p| p.set_track_muted(id, !muted)); }
                    MixStrip::Submix(id) => { editor.edit(&format!("{what} submix"), |p| p.set_submix_muted(id, !muted)); }
                    MixStrip::Master => {}
                }
            }
            let tip = if safe { format!("Solo {name} (Ctrl-click: solo only this one). Solo safe: heard when others are soloed (right-click to change)") }
                else { format!("Solo {name} (Ctrl-click: solo only this one; right-click: solo safe)") };
            let r = letter_button(ui, s, "S", solo, ACCENT_SOLO, &tip);
            if safe {
                // Solo safe: a second outline inside the button.
                ui.painter().rect_stroke(s.shrink(2.5), CornerRadius::same(1), Stroke::new(1.0_f32, ACCENT_SOLO), egui::StrokeKind::Inside);
            }
            if let MixStrip::Track(id) = strip {
                r.context_menu(|ui| {
                    if widgets::menu_check(ui, "Solo safe", "", safe) {
                        editor.edit(if safe { "Solo safe off" } else { "Solo safe" }, |p| media::mix::set_solo_safe(p, id, !safe));
                        ui.close();
                    }
                    ui.label(RichText::new("Stays heard when other tracks are soloed").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
                });
            }
            if r.clicked() {
                let exclusive = ui.input(|i| i.modifiers.command);
                let what = if solo { "Unsolo" } else { "Solo" };
                match strip {
                    MixStrip::Track(id) => { editor.edit(&format!("{what} track"), |p| p.set_track_solo(id, !solo || exclusive, exclusive)); }
                    MixStrip::Submix(id) => { editor.edit(&format!("{what} submix"), |p| p.set_submix_solo(id, !solo || exclusive, exclusive)); }
                    MixStrip::Master => {}
                }
            }
        }
        y += 24.0;

        // Past the fader: effects, where it goes, sends.
        let row = |y: f32| Rect::from_min_size(Pos2::new(inner.left(), y), Vec2::new(inner.width(), 18.0));
        self.effects_button(ui, editor, strip, &name, effects, row(y));
        y += 22.0;
        self.mode_menu(ui, editor, strip, row(y));
        y += 22.0;
        if !master {
            self.output_menu(ui, editor, strip, row(y));
            y += 22.0;
        }
        if let MixStrip::Track(id) = strip {
            self.sends_menu(ui, editor, id, &name, row(y));
            y += 22.0;
        }

        // The fader and the meter, down to the value and the name.
        let bottom = inner.bottom() - 34.0;
        let area = Rect::from_min_max(Pos2::new(inner.left(), y + 6.0), Pos2::new(inner.right(), bottom - 6.0));
        let fader_rect = Rect::from_min_max(area.min, Pos2::new(area.left() + 34.0, area.bottom()));
        let meter_rect = Rect::from_min_max(Pos2::new(area.right() - 20.0, area.top()), area.max);
        self.fader(ui, editor, strip, volume, fader_rect, &name);
        let state = match strip {
            MixStrip::Track(id) | MixStrip::Submix(id) => self.meters.entry(id).or_insert_with(MeterState::new),
            MixStrip::Master => &mut self.master,
        };
        if meter(ui, state, meter_rect, master, !audible) { state.clipped = false; }

        // The fader's value and the name.
        let value = Rect::from_min_size(Pos2::new(inner.left(), bottom), Vec2::new(inner.width(), 16.0));
        ui.painter().rect_filled(value, CornerRadius::same(2), theme::BG);
        ui.painter().text(value.center(), Align2::CENTER_CENTER, format!("{} dB", db_text(volume)),
            FontId::monospace(theme::SMALL_SIZE), if audible { theme::ACCENT } else { *theme::TEXT_DIM });
        let name_pos = Pos2::new(inner.center().x, inner.bottom() - 7.0);
        let shown = if name.chars().count() > 11 { format!("{}…", name.chars().take(10).collect::<String>()) } else { name.clone() };
        let name_r = ui.interact(Rect::from_center_size(name_pos, Vec2::new(inner.width(), 14.0)), ui.id().with(("strip name", strip)), Sense::click());
        // Picking strips by name, to paste effects to several at once.
        if name_r.clicked() {
            if ui.input(|i| i.modifiers.command) {
                if let Some(i) = self.picked.iter().position(|s| *s == strip) { self.picked.remove(i); } else { self.picked.push(strip); }
            } else {
                self.picked = if self.picked == [strip] { vec![] } else { vec![strip] };
            }
        }
        if let MixStrip::Submix(id) = strip {
            // A submix is renamed and removed from its name.
            name_r.on_hover_text(format!("{name} (right-click to rename or remove)")).context_menu(|ui| {
                let key = ui.id().with(("rename submix", id));
                let mut text = ui.data(|d| d.get_temp::<String>(key)).unwrap_or_else(|| name.clone());
                let edit = ui.text_edit_singleline(&mut text);
                ui.data_mut(|d| d.insert_temp(key, text.clone()));
                if edit.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) && text.trim() != name && !text.trim().is_empty() {
                    editor.edit("Rename submix", |p| p.rename_submix(id, text.trim()));
                    ui.data_mut(|d| d.remove::<String>(key));
                    ui.close();
                }
                if ui.button("Remove submix").clicked() {
                    editor.edit("Remove submix", |p| p.remove_submix(id));
                    ui.close();
                }
            });
        }
        ui.painter().text(name_pos, Align2::CENTER_CENTER, shown, FontId::proportional(theme::SMALL_SIZE),
            if master || submix { theme::ACCENT } else { *theme::TEXT });
    }

    /// "FX" and how many effects the strip has; opens its effects window.
    fn effects_button(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, name: &str, count: usize, rect: Rect) {
        let open = self.effects_open == Some(strip);
        let label = if count == 0 { "FX".to_string() } else { format!("FX {count}") };
        let r = ui.interact(rect, ui.id().with(("fx", strip)), Sense::click());
        r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Button, true, open, format!("{name} effects")));
        let fill = if open { theme::ACCENT_FILL } else if r.hovered() { *theme::HOVER } else { *theme::PANEL };
        ui.painter().rect(rect, CornerRadius::same(2), fill, Stroke::new(1.0_f32, theme::LINE), egui::StrokeKind::Inside);
        ui.painter().text(rect.center(), Align2::CENTER_CENTER, label, theme::bold(theme::SMALL_SIZE),
            if open { *theme::BG } else if count > 0 { theme::ACCENT } else { *theme::TEXT_DIM });
        let r = r.on_hover_text(format!("Effects on everything through {name}: EQ, compressor, limiter, reverb… (right-click to copy or paste them)"));
        if r.clicked() {
            self.effects_open = if open { None } else { Some(strip) };
        }
        r.context_menu(|ui| self.chain_menu(ui, editor, strip, name, count));
    }

    /// Copying a strip's effects and pasting them on others (Premiere's habit): onto this strip, or onto every
    /// picked strip when this is one of them. One undo step.
    fn chain_menu(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, name: &str, count: usize) {
        if ui.add_enabled(count > 0, egui::Button::new(format!("Copy {name}'s effects"))).clicked() {
            self.copied = Some((name.to_string(), editor.project().mix_effects(strip)));
            ui.close();
        }
        let targets: Vec<MixStrip> = if self.picked.len() > 1 && self.picked.contains(&strip) { self.picked.clone() } else { vec![strip] };
        let whom = if targets.len() > 1 { format!("the {} picked strips", targets.len()) } else { name.to_string() };
        match self.copied.clone() {
            Some((from, effects)) => {
                let n = effects.len();
                let what = if n == 1 { "1 effect".to_string() } else { format!("{n} effects") };
                if ui.button(format!("Add {from}'s {what} to {whom}")).clicked() {
                    editor.edit("Paste effects", |p| targets.iter().try_for_each(|t| paste_chain(p, *t, &effects, true)));
                    ui.close();
                }
                if ui.button(format!("Replace {whom}'s effects with {from}'s")).clicked() {
                    editor.edit("Replace effects", |p| targets.iter().try_for_each(|t| paste_chain(p, *t, &effects, false)));
                    ui.close();
                }
            }
            None => { ui.add_enabled(false, egui::Button::new("Paste effects (copy a strip's first)")); }
        }
        ui.separator();
        let any = targets.iter().any(|t| !editor.project().mix_effects(*t).is_empty());
        if ui.add_enabled(any, egui::Button::new(format!("Remove all effects from {whom}"))).clicked() {
            editor.edit("Remove effects", |p| targets.iter().try_for_each(|t| paste_chain(p, *t, &[], false)));
            ui.close();
        }
        if !self.picked.is_empty() {
            ui.label(RichText::new("Click a strip's name to pick it; Ctrl-click to pick more.").size(theme::SMALL_SIZE).color(theme::TEXT_DIM));
        }
    }

    /// The open strip's effects, in a window beside the mixer.
    fn effects_window(&mut self, ui: &mut Ui, editor: &mut Editor) {
        let Some(strip) = self.effects_open else { return };
        let p = editor.project();
        let name = match strip {
            MixStrip::Track(id) => p.track(id).map(|t| t.name.clone()),
            MixStrip::Submix(id) => p.submix(id).map(|s| s.name.clone()),
            MixStrip::Master => Some("Master".to_string()),
        };
        let Some(name) = name else { self.effects_open = None; return };
        let (mut open, mut close) = (true, false);
        egui::Window::new(format!("{name}: effects"))
            .id(egui::Id::new("mixer effects"))
            .open(&mut open)
            .default_width(300.0)
            .resizable(true)
            .show(ui.ctx(), |ui| {
                ui.set_min_width(440.0);
                widgets::dialog_intro(ui, match strip {
                    MixStrip::Master => "After every track and submix, before the master fader.",
                    MixStrip::Submix(_) => "On everything going into this submix, before its fader.",
                    MixStrip::Track(_) => "After the clips' own effects, before the track's fader.",
                });
                widgets::dialog_heading(ui, "Effects");
                egui::ScrollArea::vertical().max_height(420.0).show(ui, |ui| super::audio_effects::strip_ui(ui, editor, strip));
                if widgets::dialog_buttons(ui, |_| {}, "Close", None).cancel { close = true; }
            });
        if close || ui.ctx().input(|i| i.key_pressed(egui::Key::Escape)) { open = false; }
        if !open { self.effects_open = None; }
    }

    /// Where a track or submix goes: the master or a submix (never one that would make a loop: the core refuses).
    fn output_menu(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, rect: Rect) {
        let p = editor.project();
        let current = match strip {
            MixStrip::Track(id) => p.track_mix(id).output,
            MixStrip::Submix(id) => p.submix(id).and_then(|s| s.output),
            MixStrip::Master => return,
        };
        let choices: Vec<(Id, String)> = p.mix().submixes.iter()
            .filter(|s| strip != MixStrip::Submix(s.id))
            .map(|s| (s.id, s.name.clone())).collect();
        let shown = current.and_then(|id| choices.iter().find(|c| c.0 == id)).map_or("Master".to_string(), |c| c.1.clone());
        let mut chosen = current;
        ui.scope_builder(egui::UiBuilder::new().max_rect(rect), |ui| {
            ui.spacing_mut().interact_size.y = rect.height();
            egui::ComboBox::from_id_salt(("output", strip))
                .selected_text(RichText::new(shown).size(theme::SMALL_SIZE))
                .width(rect.width() - 10.0)
                .show_ui(ui, |ui| {
                    ui.selectable_value(&mut chosen, None, "Master");
                    for (id, name) in &choices { ui.selectable_value(&mut chosen, Some(*id), name); }
                })
                .response
                .on_hover_text("Where this goes: the master, or a submix");
        });
        if chosen != current {
            match strip {
                MixStrip::Track(id) => { editor.edit("Track output", |p| p.set_track_output(id, chosen)); }
                MixStrip::Submix(id) => { editor.edit("Submix output", |p| p.set_submix_output(id, chosen)); }
                MixStrip::Master => {}
            }
        }
    }

    /// A track's sends: one per submix, each with its level and whether it is taken before the fader.
    fn sends_menu(&mut self, ui: &mut Ui, editor: &mut Editor, track: Id, name: &str, rect: Rect) {
        let p = editor.project();
        let sends = p.track_mix(track).sends;
        let submixes: Vec<(Id, String)> = p.mix().submixes.iter().map(|s| (s.id, s.name.clone())).collect();
        let label = if sends.is_empty() { "Sends".to_string() } else { format!("Sends {}", sends.len()) };
        let button = egui::Button::new(RichText::new(label).size(theme::SMALL_SIZE).color(if sends.is_empty() { *theme::TEXT_DIM } else { theme::ACCENT }))
            .min_size(rect.size());
        ui.scope_builder(egui::UiBuilder::new().max_rect(rect), |ui| {
            let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
                ui.set_min_width(230.0);
                if submixes.is_empty() {
                    ui.label(RichText::new("Add a submix first (+ beside the master).").color(theme::TEXT_DIM));
                }
                for (submix, submix_name) in &submixes {
                    let send = sends.iter().find(|s| s.submix == *submix);
                    ui.horizontal(|ui| {
                        let mut on = send.is_some();
                        if ui.checkbox(&mut on, submix_name).changed() {
                            match send {
                                None => { editor.edit("Add send", |p| p.add_send(track, *submix, 1.0, false).map(|_| ())); }
                                Some(s) => { editor.edit("Remove send", |p| p.remove_send(s.id, track)); }
                            }
                        }
                        if let Some(s) = send {
                            let mut db = rules::decibels(s.level).max(-60.0);
                            let r = ui.add(egui::DragValue::new(&mut db).range(-60.0..=12.0).speed(0.2).suffix(" dB"))
                                .on_hover_text("How much of the track goes to the submix");
                            if r.drag_started() { editor.begin_drag(); }
                            if r.changed() {
                                let level = if db <= -60.0 { 0.0 } else { rules::gain(db) };
                                if r.dragged() { let _ = editor.drag_update(|p| p.set_send_level(s.id, track, level)); }
                                else { editor.edit("Send level", |p| p.set_send_level(s.id, track, level)); }
                            }
                            if r.drag_stopped() { editor.end_drag("Send level"); }
                            // What the send takes to the submix now.
                            let level = self.meters.get(&s.id).map_or([METER_FLOOR; 2], |m| m.level);
                            send_meter(ui, level);
                            let mut pre = s.pre_fader;
                            if ui.checkbox(&mut pre, "Pre").on_hover_text("Taken before the track's fader and pan").changed() {
                                editor.edit("Send before fader", |p| p.set_send_pre_fader(s.id, track, pre));
                            }
                        }
                    });
                }
            });
            r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, format!("{name} sends")));
        });
    }

    /// The pan knob: drag up or right to turn it right, double-click to centre it.
    fn pan_knob(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, pan: f64, rect: Rect) {
        let set = move |p: &mut Project, v: f64| -> Result<(), EditError> {
            match strip { MixStrip::Track(id) => p.set_track_pan(id, v), MixStrip::Submix(id) => p.set_submix_pan(id, v), MixStrip::Master => Ok(()) }
        };
        let r = ui.interact(rect, ui.id().with(("pan", strip)), Sense::click_and_drag());
        let r = r.on_hover_text(format!("Pan {} (drag; double-click to centre)", pan_text(pan)));
        r.widget_info(|| egui::WidgetInfo::slider(true, pan * 100.0, "Pan"));
        // During a pass the knob is written as automation (`automate`), not set.
        let writing = self.pass_index(strip, MixAutomation::Pan).is_some();
        if r.double_clicked() && !writing {
            editor.edit("Pan", |p| set(p, 0.0));
        } else if r.drag_started() {
            if writing { self.grab(editor, strip, MixAutomation::Pan, pan) } else { editor.begin_drag(); }
            self.drag = Some(Drag { track: strip, knob: true, start: pan as f32, moved: 0.0 });
        }
        if r.dragged() {
            if let Some(d) = self.drag.as_mut().filter(|d| d.track == strip && d.knob) {
                let delta = r.drag_delta();
                let fine = if ui.input(|i| i.modifiers.shift) { 0.2 } else { 1.0 };
                d.moved += (delta.x - delta.y) * fine;
                let value = (d.start + 2.0 * d.moved / KNOB_TRAVEL).clamp(-1.0, 1.0);
                if writing { self.live.insert((strip, MixAutomation::Pan), f64::from(value)); }
                else { let _ = editor.drag_update(|p| set(p, f64::from(value))); }
            }
        }
        if r.drag_stopped() && self.drag.is_some_and(|d| d.knob) {
            self.drag = None;
            if writing { self.release(editor, strip, MixAutomation::Pan) } else { editor.end_drag("Pan"); }
        }

        // A dial with a line from 12 o'clock to where it points, an arc filled from the centre, and the value.
        let painter = ui.painter();
        let centre = Pos2::new(rect.center().x, rect.top() + 14.0);
        let radius = 11.0;
        let active = r.hovered() || r.dragged();
        painter.circle(centre, radius, theme::PANEL, Stroke::new(1.0_f32, if active { theme::ACCENT } else { *theme::LINE }));
        // From −135° (full left) to +135° (full right), 0 being straight up.
        let angle = |v: f64| (v as f32) * 135f32.to_radians();
        let point = |a: f32, r: f32| centre + Vec2::new(a.sin() * r, -a.cos() * r);
        let steps = 16;
        let (a0, a1) = (0.0, angle(pan));
        let arc: Vec<Pos2> = (0..=steps).map(|i| point(a0 + (a1 - a0) * i as f32 / steps as f32, radius + 3.0)).collect();
        if pan.abs() > 0.005 { painter.add(egui::Shape::line(arc, Stroke::new(2.0_f32, theme::ACCENT))); }
        painter.line_segment([centre, point(a1, radius - 2.0)], Stroke::new(2.0_f32, theme::TEXT));
        painter.text(Pos2::new(rect.center().x, rect.bottom() - 5.0), Align2::CENTER_CENTER, pan_text(pan),
            FontId::proportional(theme::SMALL_SIZE - 0.5), *theme::TEXT_DIM);
    }

    /// A fader: drag the cap (Shift for fine moves), double-click for 0 dB.
    fn fader(&mut self, ui: &mut Ui, editor: &mut Editor, track: MixStrip, volume: f64, rect: Rect, name: &str) {
        let r = ui.interact(rect, ui.id().with(("fader", track)), Sense::click_and_drag());
        let r = r.on_hover_text(format!("{name}: {} dB (drag; double-click for 0 dB)", db_text(volume)));
        r.widget_info(|| egui::WidgetInfo::slider(true, rules::decibels(volume).max(-90.0), format!("{name} volume")));
        let set = move |p: &mut Project, v: f64| -> Result<(), EditError> {
            match track {
                MixStrip::Track(id) => p.set_track_volume(id, v),
                MixStrip::Submix(id) => p.set_submix_volume(id, v),
                MixStrip::Master => p.set_master_volume(v),
            }
        };
        let name_of_edit = match track { MixStrip::Track(_) => "Track volume", MixStrip::Submix(_) => "Submix volume", MixStrip::Master => "Master volume" };
        let travel = (rect.height() - 16.0).max(1.0);
        let writing = self.pass_index(track, MixAutomation::Volume).is_some();
        if r.double_clicked() && !writing {
            editor.edit(name_of_edit, |p| set(p, 1.0));
        } else if r.drag_started() {
            if writing { self.grab(editor, track, MixAutomation::Volume, volume) } else { editor.begin_drag(); }
            self.drag = Some(Drag { track, knob: false, start: fader_position(volume), moved: 0.0 });
        }
        if r.dragged() {
            if let Some(d) = self.drag.as_mut().filter(|d| d.track == track && !d.knob) {
                let fine = if ui.input(|i| i.modifiers.shift) { 0.2 } else { 1.0 };
                d.moved -= r.drag_delta().y * fine;
                let gain = fader_gain(d.start + d.moved / travel);
                if writing { self.live.insert((track, MixAutomation::Volume), gain); }
                else { let _ = editor.drag_update(|p| set(p, gain)); }
            }
        }
        if r.drag_stopped() && self.drag.is_some_and(|d| !d.knob) {
            self.drag = None;
            if writing { self.release(editor, track, MixAutomation::Volume) } else { editor.end_drag(name_of_edit); }
        }

        // The slot, the dB marks, and the cap.
        let painter = ui.painter();
        let slot_x = rect.left() + 9.0;
        let y_of = |pos: f32| rect.bottom() - 8.0 - pos * travel;
        painter.rect_filled(Rect::from_min_max(Pos2::new(slot_x - 1.5, rect.top() + 8.0), Pos2::new(slot_x + 1.5, rect.bottom() - 8.0)),
            CornerRadius::same(1), theme::BG);
        for db in FADER_MARKS {
            let y = y_of(fader_position(rules::gain(db)));
            let strong = db == 0.0;
            painter.line_segment([Pos2::new(slot_x + 6.0, y), Pos2::new(slot_x + 10.0, y)],
                Stroke::new(1.0_f32, if strong { theme::TEXT_DIM } else { theme::LINE }));
            let label = if db > 0.0 { format!("+{db:.0}") } else { format!("{db:.0}").replace('-', "−") };
            painter.text(Pos2::new(rect.right(), y), Align2::RIGHT_CENTER, label, FontId::proportional(8.5),
                if strong { *theme::TEXT } else { *theme::TEXT_DIM });
        }
        let cap = Rect::from_center_size(Pos2::new(slot_x, y_of(fader_position(volume))), Vec2::new(16.0, 9.0));
        let lit = r.hovered() || r.dragged();
        painter.rect(cap, CornerRadius::same(2), if lit { theme::ACCENT_FILL } else { Color32::from_rgb(196, 202, 214) },
            Stroke::new(1.0_f32, theme::BG), egui::StrokeKind::Inside);
        painter.line_segment([Pos2::new(cap.left() + 2.0, cap.center().y), Pos2::new(cap.right() - 2.0, cap.center().y)],
            Stroke::new(1.0_f32, theme::BG));
    }

    // MARK: Automation

    fn mode(&self, strip: MixStrip) -> Mode { self.modes.get(&strip).copied().unwrap_or_default() }

    fn pass_index(&self, strip: MixStrip, param: MixAutomation) -> Option<usize> {
        self.passes.iter().position(|(s, a, _)| *s == strip && *a == param)
    }

    /// A control's value at the playhead: what is being written, else its automation, else `fixed`.
    fn shown(&self, editor: &Editor, strip: MixStrip, param: MixAutomation, fixed: f64) -> f64 {
        if let Some(v) = self.live.get(&(strip, param)) { return *v; }
        editor.project().mix_automation_value(param, strip, editor.playhead()).unwrap_or(fixed)
    }

    fn grab(&mut self, editor: &Editor, strip: MixStrip, param: MixAutomation, value: f64) {
        self.live.insert((strip, param), value);
        if let Some(i) = self.pass_index(strip, param) { self.passes[i].2.grab(editor.playhead()); }
    }

    fn release(&mut self, editor: &Editor, strip: MixStrip, param: MixAutomation) {
        if let Some(i) = self.pass_index(strip, param) {
            // The last value counts once more where it was let go.
            if let Some(v) = self.live.get(&(strip, param)) { self.passes[i].2.sample(editor.playhead(), *v); }
            self.passes[i].2.release(editor.playhead());
        }
        self.live.remove(&(strip, param));
    }

    /// Runs the automation passes, each frame. Playback starting with a strip in Write, Touch or Latch starts a
    /// pass for its fader and pan; while playing what they write goes into the project as one drag (so it is heard
    /// at once); when playback stops the pass ends as one undo step, "Automation".
    fn automate(&mut self, editor: &mut Editor) {
        let (playing, t) = (editor.is_playing(), editor.playhead());
        match (playing, self.recording) {
            (true, None) => {
                if editor.is_dragging() { return; }
                let p = editor.project();
                let mut strips: Vec<MixStrip> = p.tracks.iter().filter(|t| t.kind == TrackKind::Audio).map(|t| MixStrip::Track(t.id)).collect();
                strips.extend(p.mix().submixes.iter().map(|s| MixStrip::Submix(s.id)));
                strips.push(MixStrip::Master);
                let writing: Vec<(MixStrip, Mode)> = strips.into_iter().map(|s| (s, self.mode(s))).filter(|(_, m)| m.writes()).collect();
                for (strip, mode) in writing {
                    for param in [MixAutomation::Volume, MixAutomation::Pan] {
                        if strip == MixStrip::Master && param == MixAutomation::Pan { continue; }
                        let value = self.shown(editor, strip, param, fixed_value(editor.project(), strip, param));
                        let tolerance = if param == MixAutomation::Volume { automation::VOLUME_TOLERANCE } else { automation::PAN_TOLERANCE };
                        self.passes.push((strip, param, Pass::start(mode, t, value, tolerance)));
                    }
                }
                if !self.passes.is_empty() { self.recording = Some(t); }
            }
            (true, Some(_)) => {
                for (strip, param, pass) in &mut self.passes {
                    let value = match self.live.get(&(*strip, *param)) {
                        Some(v) => *v,
                        None => editor.project().mix_automation_value(*param, *strip, t)
                            .unwrap_or_else(|| fixed_value(editor.project(), *strip, *param)),
                    };
                    pass.sample(t, value);
                }
                self.recording = Some(t);
                let written: Vec<(MixStrip, MixAutomation, Vec<Vec<(Time, f64)>>)> =
                    self.passes.iter().map(|(s, a, p)| (*s, *a, p.written())).filter(|w| !w.2.is_empty()).collect();
                if !written.is_empty() { let _ = editor.drag_update(|p| write_all(p, &written)); }
            }
            (false, Some(last)) => {
                let finished: Vec<(MixStrip, MixAutomation, Vec<Vec<(Time, f64)>>)> = std::mem::take(&mut self.passes)
                    .into_iter()
                    .map(|(s, a, p)| (s, a, p.finish(last).into_iter().map(|st| st.points).collect::<Vec<_>>()))
                    .filter(|w| !w.2.is_empty())
                    .collect();
                if finished.is_empty() {
                    editor.cancel_drag();
                } else if editor.drag_update(|p| write_all(p, &finished)).is_ok() {
                    editor.end_drag("Automation");
                } else {
                    editor.cancel_drag();
                }
                self.recording = None;
                self.live.clear();
            }
            (false, None) => {}
        }
    }

    /// The strip's automation mode, and clearing what it has written.
    fn mode_menu(&mut self, ui: &mut Ui, editor: &mut Editor, strip: MixStrip, rect: Rect) {
        let current = self.mode(strip);
        let mut chosen = current;
        let mut clear: Option<MixAutomation> = None;
        let p = editor.project();
        let has = |param| p.mix_automation_value(param, strip, Time::ZERO).is_some();
        let (has_volume, has_pan) = (has(MixAutomation::Volume), strip != MixStrip::Master && has(MixAutomation::Pan));
        let recording = self.recording.is_some();
        ui.scope_builder(egui::UiBuilder::new().max_rect(rect), |ui| {
            ui.spacing_mut().interact_size.y = rect.height();
            let colour = match current { Mode::Read => *theme::TEXT_DIM, _ => theme::AMBER };
            let marked = if has_volume || has_pan { format!("{} {}", current.title(), icons::DIAMOND) } else { current.title().to_string() };
            ui.add_enabled_ui(!recording, |ui| {
                egui::ComboBox::from_id_salt(("automation", strip))
                    .selected_text(RichText::new(marked).size(theme::SMALL_SIZE).color(colour))
                    .width(rect.width() - 10.0)
                    .show_ui(ui, |ui| {
                        for m in Mode::ALL { ui.selectable_value(&mut chosen, m, m.title()).on_hover_text(m.summary()); }
                        ui.separator();
                        if ui.add_enabled(has_volume, egui::Button::new("Clear volume automation")).clicked() { clear = Some(MixAutomation::Volume); }
                        if strip != MixStrip::Master && ui.add_enabled(has_pan, egui::Button::new("Clear pan automation")).clicked() {
                            clear = Some(MixAutomation::Pan);
                        }
                    })
                    .response
                    .on_hover_text("Automation: Read plays the written moves; Write, Touch and Latch write the fader and pan while playing");
            });
        });
        if chosen != current { self.modes.insert(strip, chosen); }
        if let Some(param) = clear {
            editor.edit("Clear automation", |p| p.clear_mix_automation(param, strip));
        }
    }

    // MARK: Loudness

    /// The loudness bar under the strips.
    fn loudness_bar(&mut self, ui: &mut Ui, editor: &mut Editor) {
        let momentary = self.levels(editor).momentary;
        ui.horizontal(|ui| {
            ui.label(RichText::new(icons::GAUGE).size(theme::ICON_SIZE).color(theme::TEXT_DIM));
            ui.label(RichText::new("Momentary").color(theme::TEXT_DIM));
            ui.label(RichText::new(level_text(momentary, "LUFS")).monospace().color(theme::ACCENT));
            ui.separator();
            match &self.report {
                Some((report, measured)) => {
                    let stale = measured.as_ref() != editor.project();
                    let colour = if stale { theme::TEXT_DIM } else { theme::TEXT };
                    ui.label(RichText::new("Integrated").color(theme::TEXT_DIM));
                    ui.label(RichText::new(level_text(report.integrated, "LUFS")).monospace().color(colour));
                    ui.label(RichText::new("Range").color(theme::TEXT_DIM));
                    ui.label(RichText::new(format!("{:.1} LU", report.loudness_range)).monospace().color(colour));
                    ui.label(RichText::new("True peak").color(theme::TEXT_DIM));
                    let over = report.true_peak.is_some_and(|p| p > LoudnessTarget::TRUE_PEAK_CEILING);
                    ui.label(RichText::new(level_text(report.true_peak, "dBTP")).monospace().color(if over { theme::DANGER } else { *colour }));
                    if stale { ui.label(RichText::new("(the mix changed since)").small().color(theme::TEXT_DIM)); }
                }
                None => { ui.label(RichText::new("Not measured yet").color(theme::TEXT_DIM)); }
            }
        });
        ui.horizontal(|ui| {
            if let Some(m) = &self.measuring {
                let label = if m.then_normalise.is_some() { "Normalising…" } else { "Measuring…" };
                ui.add(egui::ProgressBar::new(m.fraction() as f32).desired_width(180.0).text(label));
                if widgets::icon_button(ui, icons::CLOSE, "Stop measuring", true).clicked() { m.cancel.store(true, Ordering::Relaxed); }
            } else {
                if widgets::plain_button(ui, &format!("{} Analyse loudness", icons::WAVEFORM), "Measure the whole mix's loudness", true).clicked() {
                    self.start_measuring(editor, None);
                }
            }
            ui.separator();
            ui.label(RichText::new("Target").color(theme::TEXT_DIM));
            let mut custom = matches!(self.target, LoudnessTarget::Custom(_));
            egui::ComboBox::from_id_salt("loudness target").width(200.0).selected_text(self.target.title()).show_ui(ui, |ui| {
                for t in LoudnessTarget::PRESETS { ui.selectable_value(&mut self.target, t, t.title()); }
                if ui.selectable_label(custom, "Custom…").clicked() && !custom {
                    self.target = LoudnessTarget::Custom(-18.0);
                    custom = true;
                }
            });
            if let LoudnessTarget::Custom(v) = &mut self.target {
                let mut lufs = *v;
                ui.add(egui::DragValue::new(&mut lufs).range(-40.0..=-5.0).speed(0.1).suffix(" LUFS"));
                *v = lufs;
            }
            let can = self.measuring.is_none();
            let r = widgets::accent_button(ui, "Normalise", "Measure the mix and set the master fader to reach the target", can);
            if r.on_hover_text("Measures the mix and sets the master fader so it reaches the target").clicked() {
                let target = self.target;
                self.start_measuring(editor, Some(target));
            }
        });
    }

    /// Measures the main timeline's mix on a thread of its own; with `then_normalise`, sets the master fader after.
    fn start_measuring(&mut self, editor: &mut Editor, then_normalise: Option<LoudnessTarget>) {
        if self.measuring.is_some() { return; }
        if editor.project().duration() <= editor_core::Time::ZERO {
            editor.show_message("There's no sound to measure.");
            return;
        }
        let project = Arc::new(editor.project().clone());
        let folder = editor.media_folder();
        let progress = Arc::new(AtomicU64::new(0f64.to_bits()));
        let cancel = Arc::new(AtomicBool::new(false));
        let (tx, rx) = crossbeam_channel::bounded(1);
        let (p, pr, c) = (project.clone(), progress.clone(), cancel.clone());
        let started = std::thread::Builder::new().name("loudness".into()).spawn(move || {
            let mut report_progress = |f: f64| pr.store(f.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
            let result = media::measure_loudness(&p, &folder, None, &mut report_progress, &|| c.load(Ordering::Relaxed));
            let _ = tx.send(result);
        });
        match started {
            Ok(_) => self.measuring = Some(Measuring { progress, cancel, result: rx, project, then_normalise }),
            Err(e) => editor.show_message(format!("Couldn't start measuring: {e}")),
        }
    }

    /// Takes a finished measurement: shows it, and for "Normalise" sets the master fader (after any drag).
    fn settle_measurement(&mut self, editor: &mut Editor) {
        if let Some(m) = &self.measuring {
            if let Ok(result) = m.result.try_recv() {
                let m = self.measuring.take().expect("measuring");
                match result {
                    Ok(report) => {
                        self.report = Some((report, m.project));
                        if let Some(target) = m.then_normalise {
                            match media::normalising_gain(&report, target) {
                                Some(gain) => self.waiting_gain = Some((gain, target)),
                                None => editor.show_message("There's no sound there to normalise."),
                            }
                        }
                    }
                    Err(e) if !m.cancel.load(Ordering::Relaxed) => editor.show_message(format!("Couldn't measure the loudness: {e}")),
                    Err(_) => {}
                }
            }
        }
        if editor.is_dragging() { return; }
        if let Some((gain, target)) = self.waiting_gain.take() {
            let wanted = editor.project().master_volume * rules::gain(gain);
            if editor.edit("Normalise loudness", |p| p.set_master_volume(wanted)) && wanted > rules::VOLUME_MAX {
                editor.show_message(format!("The mix is too quiet to reach {} LUFS with the master alone.", target.lufs().round() as i64));
            }
        }
    }
}

/// Levels as if the demo project were playing loud music.
/// A send's level in the Sends menu: a short bar per side, on the meters' scale and colours.
fn send_meter(ui: &mut Ui, level: [f64; 2]) {
    let (rect, r) = ui.allocate_exact_size(Vec2::new(60.0, 12.0), Sense::hover());
    let p = ui.painter();
    p.rect_filled(rect, CornerRadius::same(2), theme::BG);
    for (side, db) in level.iter().enumerate() {
        let row = Rect::from_min_size(Pos2::new(rect.left(), rect.top() + 1.0 + side as f32 * 5.5), Vec2::new(rect.width(), 4.5));
        let f = fader_position(rules::gain(db.max(METER_FLOOR))) / fader_position(1.0);
        let lit = Rect::from_min_size(row.min, Vec2::new(row.width() * f.clamp(0.0, 1.0), row.height()));
        let colour = if *db > -6.0 { Color32::from_rgb(230, 80, 70) } else if *db > -18.0 { theme::AMBER } else { METER_GREEN };
        if *db > METER_FLOOR { p.rect_filled(lit, CornerRadius::ZERO, colour); }
    }
    let loudest = level[0].max(level[1]);
    r.on_hover_text(if loudest > METER_FLOOR { format!("Sending {loudest:.1} dB") } else { "Nothing sent now".to_string() });
}

/// A strip's effects set to copies of `effects` (each a new effect of its own), after its own when `append`. The
/// keyframes come along (they are timeline times, so they stay where they were).
fn paste_chain(p: &mut Project, strip: MixStrip, effects: &[editor_core::audio_effects::AudioEffect], append: bool) -> Result<(), EditError> {
    let copies = effects.iter().map(|e| editor_core::audio_effects::AudioEffect { id: Id::new(), ..e.clone() });
    let mut routing = p.mix();
    let chain = match strip {
        MixStrip::Master => &mut routing.master_effects,
        MixStrip::Submix(id) => &mut routing.submixes.iter_mut().find(|s| s.id == id).ok_or(EditError::NoSuchTrack)?.effects,
        MixStrip::Track(id) => {
            if p.track(id).is_none() { return Err(EditError::NoSuchTrack); }
            if !routing.tracks.iter().any(|t| t.track_id == id) { routing.tracks.push(editor_core::mix::TrackMix::new(id)); }
            &mut routing.tracks.iter_mut().find(|t| t.track_id == id).ok_or(EditError::NoSuchTrack)?.effects
        }
    };
    if !append { chain.clear(); }
    chain.extend(copies);
    // A track left with nothing set has no entry, as the core's own edits leave it.
    routing.tracks.retain(|t| !t.is_default());
    p.set_mix(routing);
    Ok(())
}

/// A control's own setting (the fader or pan as set, without automation).
fn fixed_value(p: &Project, strip: MixStrip, param: MixAutomation) -> f64 {
    let pan = param == MixAutomation::Pan;
    match strip {
        MixStrip::Track(id) => p.track(id).map_or(if pan { 0.0 } else { 1.0 }, |t| if pan { t.pan } else { t.volume }),
        MixStrip::Submix(id) => p.submix(id).map_or(if pan { 0.0 } else { 1.0 }, |s| if pan { s.pan } else { s.volume }),
        MixStrip::Master => if pan { 0.0 } else { p.master_volume },
    }
}

/// Every pass's stretches written into the project (from where the drag began, so each frame writes them all).
fn write_all(p: &mut Project, written: &[(MixStrip, MixAutomation, Vec<Vec<(Time, f64)>>)]) -> Result<(), EditError> {
    for (strip, param, stretches) in written {
        for points in stretches.iter().filter(|s| !s.is_empty()) { p.set_mix_automation(points, *param, *strip)?; }
    }
    Ok(())
}

fn demo_levels(project: &Project) -> AudioLevels {
    let mut levels = AudioLevels::silent();
    levels.channels[0] = media::ChannelLevel { peak: -4.2, rms: -14.5 };
    levels.channels[1] = media::ChannelLevel { peak: -6.0, rms: -16.0 };
    levels.momentary = Some(-14.6);
    let mut n = 0;
    levels.tracks = project.tracks.iter().map(|t| {
        if t.kind != TrackKind::Audio { return [AudioLevels::FLOOR; 2]; }
        n += 1;
        match n { 1 => [-7.5, -9.0], 2 => [-12.0, -12.0], _ => [AudioLevels::FLOOR; 2] }
    }).collect();
    levels.submixes = project.mix().submixes.iter().map(|_| [-21.0, -19.5]).collect();
    levels.sends = media::mix::send_order(project).iter().map(|_| [-24.0, -23.0]).collect();
    levels
}

/// Solo's colour when on.
const ACCENT_SOLO: Color32 = Color32::from_rgb(236, 214, 92);

/// A small square button with a letter (M, S), filled with its colour when on.
fn letter_button(ui: &mut Ui, rect: Rect, letter: &str, on: bool, colour: Color32, label: &str) -> Response {
    let r = ui.interact(rect, ui.id().with((label, rect.min.x as i32, rect.min.y as i32)), Sense::click());
    r.widget_info(|| egui::WidgetInfo::selected(egui::WidgetType::Checkbox, true, on, label));
    let fill = if on { colour } else if r.hovered() { *theme::HOVER } else { *theme::PANEL };
    ui.painter().rect(rect, CornerRadius::same(2), fill, Stroke::new(1.0_f32, if on { colour } else { *theme::LINE }), egui::StrokeKind::Inside);
    ui.painter().text(rect.center(), Align2::CENTER_CENTER, letter, theme::bold(theme::SMALL_SIZE), if on { *theme::BG } else { *theme::TEXT_DIM });
    r.on_hover_text(label)
}

/// The y of a level on a meter.
/// On the fader's scale, so the fader's marks read for the meter too (as on a mixing desk).
fn meter_y(rect: Rect, db: f64) -> f32 {
    rect.bottom() - fader_position(rules::gain(db.max(METER_FLOOR))) * rect.height()
}

/// A stereo meter with its clip light on top: green, amber from −18 dBFS, red from −6; the peak held as a line.
/// `rms` (the master) draws the average level brighter over the peaks. Gives true when the clip light was clicked
/// (to clear it).
fn meter(ui: &mut Ui, state: &MeterState, rect: Rect, rms: bool, silenced: bool) -> bool {
    let painter = ui.painter();
    // The bars span the fader's travel (8 points in from each end), the light just above.
    let bars = rect.shrink2(Vec2::new(0.0, 8.0));
    let light = Rect::from_min_size(Pos2::new(rect.left(), rect.top() - 4.0), Vec2::new(rect.width(), 6.0));
    let clicked = ui.interact(light.expand(2.0), ui.id().with(("clip light", rect.min.x as i32, rect.min.y as i32)), Sense::click())
        .on_hover_text(if state.clipped { "The sound went over 0 dBFS (click to clear)" } else { "Lights when the sound goes over 0 dBFS" })
        .clicked();
    painter.rect_filled(light, CornerRadius::same(1), if state.clipped { theme::DANGER } else { Color32::from_rgb(60, 32, 32) });
    let w = (bars.width() - 2.0) / 2.0;
    for ch in 0..2 {
        let x = bars.left() + ch as f32 * (w + 2.0);
        let bar = Rect::from_min_max(Pos2::new(x, bars.top()), Pos2::new(x + w, bars.bottom()));
        painter.rect_filled(bar, CornerRadius::ZERO, theme::BG);
        let dim = |c: Color32, a: f32| if silenced { c.gamma_multiply(0.35 * a) } else { c.gamma_multiply(a) };
        let fill = |level: f64, a: f32| {
            for (from, to, colour) in [(METER_FLOOR, -18.0, METER_GREEN), (-18.0, -6.0, theme::AMBER), (-6.0, 12.0, theme::DANGER)] {
                if level <= from { break; }
                let top = meter_y(bar, level.min(to));
                painter.rect_filled(Rect::from_min_max(Pos2::new(bar.left(), top), Pos2::new(bar.right(), meter_y(bar, from))),
                    CornerRadius::ZERO, dim(colour, a));
            }
        };
        fill(state.level[ch], if rms { 0.45 } else { 1.0 });
        if rms { fill(state.rms[ch], 1.0); }
        if state.hold[ch] > METER_FLOOR {
            let y = meter_y(bar, state.hold[ch]);
            let colour = if state.hold[ch] >= 0.0 { theme::DANGER } else { *theme::TEXT };
            painter.line_segment([Pos2::new(bar.left(), y), Pos2::new(bar.right(), y)], Stroke::new(1.5_f32, dim(colour, 1.0)));
        }
    }
    // 0 dBFS and −18 (the usual alignment level) across both bars.
    for db in [0.0, -18.0] {
        let y = meter_y(bars, db);
        painter.line_segment([Pos2::new(bars.left(), y), Pos2::new(bars.right(), y)], Stroke::new(1.0_f32, Color32::from_black_alpha(150)));
    }
    clicked
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_touch_pass_writes_the_fader_while_held_as_one_undo_step() {
        let project = crate::store::sized_demo_project(1);
        let track = project.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), Arc::new(|| {}));
        let strip = MixStrip::Track(track);
        let mut mixer = Mixer::default();
        mixer.modes.insert(strip, Mode::Touch);
        let at = |s: f64| Time::seconds(s);
        editor.play();
        mixer.automate(&mut editor);
        assert!(mixer.recording.is_some());
        editor.seek(at(1.0));
        mixer.automate(&mut editor);
        mixer.grab(&editor, strip, MixAutomation::Volume, 1.0);
        mixer.live.insert((strip, MixAutomation::Volume), 0.25);
        for k in 1..=10 {
            editor.seek(at(1.0 + k as f64 * 0.1));
            mixer.automate(&mut editor);
        }
        // Heard at once: the drag already holds what was written.
        assert!((editor.project().mix_automation_value(MixAutomation::Volume, strip, at(1.5)).unwrap() - 0.25).abs() < 1e-9);
        mixer.release(&editor, strip, MixAutomation::Volume);
        editor.seek(at(3.0));
        mixer.automate(&mut editor);
        editor.pause();
        mixer.automate(&mut editor);
        assert!(mixer.recording.is_none() && !editor.is_dragging());
        assert_eq!(editor.undo_name(), Some("Automation"));
        let p = editor.project();
        assert!((p.mix_automation_value(MixAutomation::Volume, strip, at(1.5)).unwrap() - 0.25).abs() < 1e-9);
        // Touch: nothing was written past the release, and the pan was never touched.
        assert!(p.mix_automation(MixAutomation::Volume, strip).iter().all(|k| k.time <= at(2.1)));
        assert!(p.mix_automation_value(MixAutomation::Pan, strip, at(1.5)).is_none());
        editor.undo();
        assert!(editor.project().mix_automation_value(MixAutomation::Volume, strip, at(1.5)).is_none());
    }

    #[test]
    fn effects_paste_as_copies_onto_several_strips_in_one_step() {
        let mut p = crate::store::sized_demo_project(1);
        let track = p.tracks.iter().find(|t| t.kind == TrackKind::Audio).unwrap().id;
        let bus = p.add_submix(Some("Bus")).id;
        p.add_mix_effect("compressor", MixStrip::Master).unwrap();
        p.add_mix_effect("limiter", MixStrip::Master).unwrap();
        let chain = p.mix_effects(MixStrip::Master);
        p.add_mix_effect("reverb", MixStrip::Submix(bus)).unwrap();
        for t in [MixStrip::Track(track), MixStrip::Submix(bus)] { paste_chain(&mut p, t, &chain, true).unwrap(); }
        let on_track = p.mix_effects(MixStrip::Track(track));
        assert_eq!(on_track.iter().map(|e| e.kind.as_str()).collect::<Vec<_>>(), ["compressor", "limiter"]);
        assert!(on_track.iter().all(|e| chain.iter().all(|c| c.id != e.id)), "copies, not the same effects");
        assert_eq!(p.mix_effects(MixStrip::Submix(bus)).len(), 3, "added after the bus's own reverb");
        paste_chain(&mut p, MixStrip::Submix(bus), &chain[..1], false).unwrap();
        assert_eq!(p.mix_effects(MixStrip::Submix(bus)).len(), 1);
        assert!(p.problems().is_empty(), "{:?}", p.problems());
        // Taking every effect off a track leaves it with no routing entry.
        paste_chain(&mut p, MixStrip::Track(track), &[], false).unwrap();
        assert!(p.mix().track(track).is_none());
        assert_eq!(paste_chain(&mut p, MixStrip::Submix(Id::new()), &chain, true), Err(EditError::NoSuchTrack));
    }

    #[test]
    fn read_mode_writes_nothing() {
        let project = crate::store::sized_demo_project(1);
        let mut editor = Editor::new(std::path::PathBuf::from("no such folder"), project, crate::media::AudioPlayer::new(), Arc::new(|| {}));
        let before = editor.undo_name().map(String::from);
        let mut mixer = Mixer::default();
        editor.play();
        mixer.automate(&mut editor);
        editor.seek(Time::seconds(2.0));
        mixer.automate(&mut editor);
        editor.pause();
        mixer.automate(&mut editor);
        assert!(mixer.recording.is_none());
        assert_eq!(editor.undo_name().map(String::from), before);
    }

    #[test]
    fn fader_scale_goes_both_ways() {
        for gain in [0.001, 0.01, 0.1, 0.5, 1.0, 1.5, 2.0, 3.9] {
            let back = fader_gain(fader_position(gain));
            assert!((rules::decibels(back) - rules::decibels(gain)).abs() < 0.01, "{gain} came back as {back}");
        }
        assert_eq!(fader_position(0.0), 0.0);
        assert_eq!(fader_gain(0.0), 0.0);
        assert_eq!(fader_gain(1.0), rules::VOLUME_MAX);
        assert!((fader_position(1.0) - 0.78).abs() < 1e-6);
    }

    #[test]
    fn texts() {
        assert_eq!(db_text(1.0), "0.0");
        assert_eq!(db_text(0.0), "−∞");
        assert_eq!(db_text(2.0), "+6.0");
        assert_eq!(db_text(0.5), "−6.0");
        assert_eq!(pan_text(0.0), "C");
        assert_eq!(pan_text(-0.4), "L40");
        assert_eq!(pan_text(1.0), "R100");
        assert_eq!(level_text(Some(-14.04), "LUFS"), "−14.0 LUFS");
        assert_eq!(level_text(None, "LUFS"), "– LUFS");
    }

    #[test]
    fn meter_holds_peaks_and_latches_clips() {
        let mut m = MeterState::new();
        m.feed([-6.0, -12.0], [-20.0, -20.0], 0.05);
        assert_eq!(m.hold, [-6.0, -12.0]);
        m.feed([-30.0, -30.0], [-40.0, -40.0], 0.5);
        // Falls at its rate, not at once; the peak stays held.
        assert!((m.level[0] - -18.0).abs() < 1e-9);
        assert_eq!(m.hold, [-6.0, -12.0]);
        assert!(!m.clipped);
        m.feed([0.5, -3.0], [-10.0, -10.0], 0.05);
        assert!(m.clipped);
    }
}
