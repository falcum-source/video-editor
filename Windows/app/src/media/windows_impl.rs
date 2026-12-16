//! The Windows media engine: Media Foundation reads and decodes files (video on the graphics chip when it can),
//! WIC decodes pictures, WASAPI plays the sound. The parts live in media/windows/; the arithmetic they share,
//! which is tested on every machine, in media/maths.rs.

#[path = "windows/capture.rs"]
mod capture;
#[path = "windows/card.rs"]
mod card;
#[path = "windows/com.rs"]
mod com;
#[path = "windows/frames.rs"]
mod frames;
#[path = "windows/picture.rs"]
mod picture;
#[path = "windows/probe.rs"]
mod probe;
#[path = "windows/sound.rs"]
mod sound;
#[path = "windows/sound_file.rs"]
mod sound_file;
#[path = "windows/video.rs"]
mod video;

pub use capture::{microphones, output_devices, start_capture};
pub(crate) use card::{video_memory, yuv_of, CardShare};
pub use frames::FrameServer;
pub use probe::probe;
pub use sound::{output_changed, AudioPlayer};

pub fn open_sound_source(path: &std::path::Path, from: editor_core::Time) -> Result<Box<dyn super::mix::SoundSource>, String> {
    sound_file::FileSound::open(path, from)
        .map(|s| Box::new(s) as Box<dyn super::mix::SoundSource>)
        .map_err(|e| format!("{}: {}", path.display(), e.message()))
}

/// Media Foundation reads every file here.
pub fn check_sound_reading() -> Result<(), String> { Ok(()) }

pub fn read_waveform(path: &std::path::Path) -> Result<super::waveform::Waveform, String> { sound_file::read_waveform(path) }
