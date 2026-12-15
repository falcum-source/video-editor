//! The Windows media engine: Media Foundation reads and decodes files (video on the graphics chip when it can),
//! WIC decodes pictures, WASAPI plays the sound. The parts live in media/windows/; the arithmetic they share,
//! which is tested on every machine, in media/maths.rs.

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

pub use frames::FrameServer;
pub use probe::probe;
pub use sound::AudioPlayer;
