//! The engine's work on media that analyses it or prepares it, as on the iPad (Core/Sources/EditorCore/{Captions,
//! Proxies,Stabilize,Tracking}.swift and App/Sources/Engine/{Captions.swift,Proxies/,Analysis/,ReverseProxy.swift}):
//!
//! - `captions`: captions cut from heard words, put on the timeline as title clips; SRT and WebVTT in and out; the
//!   laid-out captions for the picture renderer. `speech` hears the words (Windows' own offline recogniser).
//! - `proxies`: small H.264 copies of heavy video files for the preview, made one at a time in the background.
//! - `reverse`: reversed copies of a file (picture and sound) for reversed clips.
//! - `beats`, `scenes`, `silence`, `sound_sync`: beats of a file's sound, the shots of a video file, the silences on
//!   the timeline and lining recordings up by their sound, worked out by the core (editor_core::{beats,scenes,
//!   silence,audio_sync}) from sound read by `sound_signal`, frames and waveforms.
//! - `stabilize`, `tracking`: the picture's motion and a followed box, measured in plain Rust (`flow`) from frames
//!   handed over by a `FrameSource`; the same data the iPad keeps.
//!
//! Nothing here touches the screen: slow work runs on background threads (`job::Job`), with progress and cancel.
//! Frames and sound come from Media Foundation on Windows (`windows/`); elsewhere those calls say they need Windows,
//! and the tests feed made-up frames.

// The screens that call this come later; until then most of it is used only by its tests.
#![allow(dead_code)]

pub mod beats;
pub mod captions;
pub mod flow;
pub mod frames;
pub mod job;
pub mod noise;
pub mod subject_masks;
pub mod model_download;
pub mod proxies;
pub mod reframe;
pub mod reverse;
pub mod highlights;
pub mod scenes;
pub mod silence;
pub mod sound_signal;
pub mod sound_sync;
pub mod speech;
pub mod speakers;
pub mod stabilize;
pub mod transcripts;
pub mod whisper;
pub mod tracking;

#[cfg(windows)]
mod windows;

