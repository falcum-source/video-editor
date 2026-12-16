//! Voice-over: the "Voice" tool records the microphone while the timeline plays, as on the iPad, and puts the
//! recording on the timeline where recording began (`Editor::place_voice_over`). While recording, the tool becomes
//! a strip with a red dot, the time recorded, the microphone's level, Stop and Cancel. Also the slim sound meter
//! by the preview's transport.

use super::{icons, theme, widgets};
use crate::editor::Editor;
use crate::media::recording::{self, Microphone, Recording, VoiceRecorder};
use crate::media::waveform::Waveforms;
use crate::media::AudioLevels;
use editor_core::Time;
use egui::{Color32, Rect, RichText, Sense};

#[derive(Default)]
pub struct VoiceOver {
    /// Made on the first recording: opening the microphone isn't needed before.
    recorder: Option<VoiceRecorder>,
    /// Where the recording began on the timeline.
    start: Time,
    /// A finished recording waiting for a drag to end (a drag takes every change into its own undo step).
    waiting: Option<(Recording, Time)>,
    /// The microphone's level, eased so the meter doesn't flicker.
    level: f32,
    /// The sound track armed on its header (its record button): where the recording goes when it is free there.
    pub armed: Option<editor_core::Id>,
    /// The PC's microphones, read when the microphone menu opens.
    microphones: Option<Vec<Microphone>>,
    /// "Test the microphone": a recording into a scratch file, only for its level, thrown away when it stops.
    tester: Option<VoiceRecorder>,
    test_level: f32,
}

impl VoiceOver {
    pub fn is_recording(&self) -> bool { self.recorder.as_ref().is_some_and(|r| r.is_recording()) }

    /// The tool in the timeline's toolbar: a microphone button, or while recording the recording strip.
    pub fn ui(&mut self, ui: &mut egui::Ui, editor: &mut Editor, waveforms: &Waveforms) {
        self.settle(editor, waveforms);
        if !self.is_recording() {
            let r = widgets::flat_tool(ui, icons::MIC, "Voice", "Record a voice-over from the microphone at the playhead", true, true, None);
            if r.clicked() { self.start(editor); }
            self.microphone_menu(ui, editor);
            return;
        }
        ui.ctx().request_repaint();
        let Some(recorder) = self.recorder.as_ref() else { return };
        self.level = recorder.level().max(self.level * 0.85);
        let elapsed = recorder.elapsed();

        // A red dot that pulses, the time recorded and the level.
        let (dot, r) = ui.allocate_exact_size(egui::vec2(theme::CONTROL - 6.0, theme::CONTROL), Sense::hover());
        let t = ui.input(|i| i.time);
        let alpha = 0.65 + 0.35 * (t * 3.0).sin().abs() as f32;
        ui.painter().circle_filled(dot.center(), 5.0, theme::DANGER.gamma_multiply(alpha));
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Label, true, "Recording"));
        let clock = crate::ui::widgets::time_text(editor.project().settings.frame_rate, elapsed);
        ui.label(RichText::new(clock).monospace().size(theme::TEXT_SIZE).color(theme::DANGER))
            .on_hover_text("Time recorded");
        mic_meter(ui, self.level);

        let stop = ui.add(egui::Button::new(RichText::new(format!("{} Stop", icons::CHECK)).size(theme::TEXT_SIZE))
            .min_size(egui::vec2(0.0, theme::CONTROL)));
        stop.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Stop and keep the voice-over"));
        if stop.on_hover_text("Stop and put the voice-over on the timeline").clicked() { self.stop(editor, waveforms); }
        if widgets::icon_button(ui, icons::CLOSE, "Cancel the recording and throw it away", true).clicked() { self.cancel(editor); }
    }

    /// The key: starts recording at the playhead, or stops and keeps it.
    pub fn toggle(&mut self, editor: &mut Editor, waveforms: &Waveforms) {
        if self.is_recording() { self.stop(editor, waveforms); } else { self.start(editor); }
    }

    fn start(&mut self, editor: &mut Editor) {
        if self.is_recording() { return; }
        self.stop_test();
        recording::set_microphone(crate::prefs::get().microphone);
        editor.pause();
        let start = editor.project().settings.frame_rate.snap(editor.playhead()).max(Time::ZERO);
        let folder = editor.media_folder();
        let _ = std::fs::create_dir_all(&folder);
        let recorder = self.recorder.get_or_insert_with(VoiceRecorder::new);
        match recorder.start(&folder) {
            Ok(_) => {
                self.start = start;
                self.level = 0.0;
                editor.seek(start);
                // So the speaker hears what they talk over; at the end there is nothing to play, but it still records.
                if start < editor.project().duration() { editor.play(); }
            }
            Err(e) => editor.show_message(e.to_string()),
        }
    }

    fn stop(&mut self, editor: &mut Editor, waveforms: &Waveforms) {
        let Some(recorder) = self.recorder.as_mut() else { return };
        editor.pause();
        let recording = recorder.stop();
        editor.seek(self.start);
        if let Some(recording) = recording { self.waiting = Some((recording, self.start)); }
        self.settle(editor, waveforms);
    }

    fn cancel(&mut self, editor: &mut Editor) {
        let Some(recorder) = self.recorder.as_mut() else { return };
        editor.pause();
        recorder.cancel();
        editor.seek(self.start);
    }

    /// Places a finished recording once no drag is open, and stops a recording that ended by itself (the
    /// microphone unplugged, the disk full), keeping what was recorded.
    fn settle(&mut self, editor: &mut Editor, waveforms: &Waveforms) {
        if let Some(recorder) = self.recorder.as_ref().filter(|r| r.stopped_by_itself()) {
            let why = recorder.error();
            self.stop(editor, waveforms);
            if let Some(why) = why { editor.show_message(format!("Recording stopped: {why}")); }
        }
        if editor.is_dragging() { return; }
        if let Some((recording, start)) = self.waiting.take() {
            if editor.place_voice_over(&recording, start, self.armed) {
                // Made now, so the timeline can draw it straight away.
                waveforms.forget(&recording.path);
                waveforms.waveform(&recording.path);
            }
        }
    }
}

impl VoiceOver {
    /// The small menu beside the Voice tool: which microphone, and a test of its level before recording.
    fn microphone_menu(&mut self, ui: &mut egui::Ui, editor: &mut Editor) {
        let button = egui::Button::new(RichText::new(icons::DOWN).size(theme::SMALL_SIZE)).frame_when_inactive(false)
            .min_size(egui::vec2(14.0, theme::CONTROL));
        let mut open_now = false;
        let (r, _) = egui::containers::menu::MenuButton::from_button(button).ui(ui, |ui| {
            open_now = true;
            ui.set_min_width(260.0);
            ui.label(RichText::new("Microphone").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            let mics = self.microphones.get_or_insert_with(recording::microphones).clone();
            let chosen = crate::prefs::get().microphone;
            let mut pick: Option<Option<String>> = None;
            if ui.radio(chosen.is_none(), "Windows' default").clicked() { pick = Some(None); }
            for m in &mics {
                if ui.radio(chosen.as_deref() == Some(m.id.as_str()), &m.name).clicked() { pick = Some(Some(m.id.clone())); }
            }
            if mics.is_empty() {
                ui.label(RichText::new("No other microphones found.").color(theme::TEXT_DIM).size(theme::SMALL_SIZE));
            }
            if let Some(id) = pick {
                let mut p = crate::prefs::get();
                p.microphone = id;
                if let Err(e) = crate::prefs::set(p) { editor.show_message(format!("Couldn't keep the choice: {e}")); }
                // A test going on moves to the new microphone.
                if self.tester.is_some() { self.stop_test(); self.start_test(editor); }
            }
            ui.separator();
            ui.horizontal(|ui| {
                let testing = self.tester.as_ref().is_some_and(|t| t.is_recording());
                let label = if testing { "Stop the test" } else { "Test the level" };
                if ui.button(format!("{} {label}", icons::MIC)).on_hover_text("Speak and watch the bar: aim for green to amber, never red").clicked() {
                    if testing { self.stop_test() } else { self.start_test(editor) }
                }
                if let Some(t) = &self.tester {
                    self.test_level = t.level().max(self.test_level * 0.85);
                    mic_meter(ui, self.test_level);
                    ui.ctx().request_repaint();
                }
            });
            if ui.button("Look for microphones again").clicked() { self.microphones = Some(recording::microphones()); }
        });
        r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::Button, true, "Microphone"));
        r.on_hover_text("Choose the microphone and test its level");
        // The test stops when the menu closes.
        if !open_now && self.tester.is_some() { self.stop_test(); }
        if !open_now { self.microphones = None; }
    }

    fn start_test(&mut self, editor: &mut Editor) {
        recording::set_microphone(crate::prefs::get().microphone);
        let folder = std::env::temp_dir().join("Destinova Studio microphone test");
        let _ = std::fs::create_dir_all(&folder);
        let mut tester = VoiceRecorder::new();
        match tester.start(&folder) {
            Ok(_) => { self.tester = Some(tester); self.test_level = 0.0; }
            Err(e) => editor.show_message(e.to_string()),
        }
    }

    fn stop_test(&mut self) {
        if let Some(mut t) = self.tester.take() { t.cancel(); }
        self.test_level = 0.0;
    }
}

/// The microphone's level while recording: one bar, green to amber to red.
fn mic_meter(ui: &mut egui::Ui, level: f32) {
    let (rect, r) = ui.allocate_exact_size(egui::vec2(56.0, 6.0), Sense::hover());
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ProgressIndicator, true, "Microphone level"));
    let p = ui.painter();
    p.rect_filled(rect, 2, theme::RAISED);
    let level = level.clamp(0.0, 1.0);
    let fill = Rect::from_min_size(rect.min, egui::vec2(rect.width() * level, rect.height()));
    p.rect_filled(fill, 2, level_colour(level));
}

fn level_colour(level: f32) -> Color32 {
    if level > 0.9 { theme::DANGER } else if level > 0.7 { theme::AMBER } else { Color32::from_rgb(70, 200, 110) }
}

/// The lowest level the meter shows, dBFS.
const METER_FLOOR: f64 = -60.0;

/// Where a level sits on the meter, 0…1.
fn meter_position(db: f64) -> f32 { ((db.max(METER_FLOOR) - METER_FLOOR) / -METER_FLOOR).clamp(0.0, 1.0) as f32 }

/// The mix's sound meter, left and right: the average level filled, the peak as a bright line, red at the top
/// when the sound reaches full scale. Its tooltip gives the numbers and the momentary loudness.
pub fn meter(ui: &mut egui::Ui, levels: &AudioLevels, size: egui::Vec2) {
    let (rect, r) = ui.allocate_exact_size(size, Sense::hover());
    let text = |db: f64| if db <= AudioLevels::FLOOR { "silent".to_string() } else { format!("{db:.1} dB") };
    let [left, right] = levels.channels;
    let tip = match levels.momentary {
        Some(lufs) => format!("Sound level: left {}, right {}. Loudness {lufs:.1} LUFS", text(left.peak), text(right.peak)),
        None => format!("Sound level: left {}, right {}", text(left.peak), text(right.peak)),
    };
    r.widget_info(|| egui::WidgetInfo::labeled(egui::WidgetType::ProgressIndicator, true, "Sound level"));
    r.on_hover_text(tip);
    let p = ui.painter_at(rect);
    let gap = 2.0;
    let w = (rect.width() - gap) / 2.0;
    for (i, ch) in levels.channels.iter().enumerate() {
        let bar = Rect::from_min_size(rect.min + egui::vec2(i as f32 * (w + gap), 0.0), egui::vec2(w, rect.height()));
        p.rect_filled(bar, 1, theme::RAISED);
        let y = |pos: f32| bar.max.y - bar.height() * pos;
        let rms = meter_position(ch.rms);
        p.rect_filled(Rect::from_min_max(egui::pos2(bar.min.x, y(rms)), bar.max), 1, level_colour(rms).gamma_multiply(0.8));
        let peak = meter_position(ch.peak);
        if peak > 0.0 {
            p.line_segment([egui::pos2(bar.min.x, y(peak)), egui::pos2(bar.max.x, y(peak))], egui::Stroke::new(1.5_f32, level_colour(peak)));
        }
        if ch.clipped() { p.rect_filled(Rect::from_min_size(bar.min, egui::vec2(w, 3.0)), 1, theme::DANGER); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meter_scale() {
        assert_eq!(meter_position(AudioLevels::FLOOR), 0.0);
        assert_eq!(meter_position(-60.0), 0.0);
        assert_eq!(meter_position(-30.0), 0.5);
        assert_eq!(meter_position(0.0), 1.0);
        assert_eq!(meter_position(3.0), 1.0);
    }
}
