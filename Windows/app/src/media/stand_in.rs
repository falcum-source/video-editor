//! Stand-ins for machines that aren't Windows: nothing decodes or plays, but the clock runs so the app can be
//! tried out. Only for compiling and checking on Linux and macOS.

use super::{mix, AudioLevels, Frame, Probe, SoundMix};
use editor_core::Time;
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

pub fn probe(path: &Path) -> Result<Probe, String> {
    Err(format!("Reading {} needs Windows.", path.display()))
}

pub struct FrameServer;
impl FrameServer {
    pub fn new() -> Self { FrameServer }
    pub fn send_to_card(&self, _: Option<&wgpu::Device>) -> bool { false }
    pub fn budget(&self) -> usize { 0 }
    pub fn send_to_card_or_why(&self, _: &wgpu::Device) -> Result<(), String> { Err("only on Windows".into()) }
    pub fn frame(&self, _: &Path, _: Time, _: bool, _: u32) -> Option<Arc<Frame>> { None }
    pub fn thumbnail(&self, _: &Path, _: Time, _: u32) -> Option<Arc<Frame>> { None }
    pub fn take_news(&self) -> bool { false }
    pub fn set_waker(&self, _: Box<dyn Fn() + Send + Sync>) {}
}

pub struct AudioPlayer { started: Option<(Instant, Time)> }
impl AudioPlayer {
    pub fn new() -> Self { AudioPlayer { started: None } }
    pub fn play(&mut self, _: SoundMix, from: Time) { self.started = Some((Instant::now(), from)) }
    pub fn update(&mut self, _: SoundMix) {}
    pub fn scrub(&mut self, _: std::sync::Arc<super::scrub_sound::ScrubFeed>) { self.started = None }
    pub fn stop(&mut self) { self.started = None }
    pub fn position(&self) -> Option<Time> {
        self.started.map(|(at, from)| from + Time::seconds(at.elapsed().as_secs_f64()))
    }
    pub fn levels(&self) -> (f32, f32) { (0.0, 0.0) }
    pub fn meters(&self) -> AudioLevels { AudioLevels::silent() }
    pub fn peak_hold(&self) -> f64 { AudioLevels::FLOOR }
    pub fn reset_peak_hold(&self) {}
}

pub fn open_sound_source(path: &Path, _: Time) -> Result<Box<dyn mix::SoundSource>, String> {
    Err(format!("Reading {} needs Windows.", path.display()))
}

pub fn check_sound_reading() -> Result<(), String> { Err("Measuring loudness needs Windows.".into()) }

pub fn read_waveform(path: &Path) -> Result<super::waveform::Waveform, String> {
    Err(format!("Reading {} needs Windows.", path.display()))
}

pub fn microphones() -> Vec<super::recording::Microphone> { vec![] }
pub fn output_changed() {}
pub fn output_devices() -> Vec<super::recording::Microphone> { vec![] }

pub fn start_capture(_: Arc<super::recording::CaptureSink>) -> Result<super::recording::CaptureThread, super::recording::RecordError> {
    Err(super::recording::RecordError::Failed("recording needs Windows.".into()))
}
