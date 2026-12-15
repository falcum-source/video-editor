//! The engine's work on media that analyses it or prepares it, as on the iPad (Core/Sources/EditorCore/{Captions,
//! Proxies,Stabilize,Tracking}.swift and App/Sources/Engine/{Captions.swift,Proxies/,Analysis/,ReverseProxy.swift}):
//!
//! - `captions`: captions cut from heard words, put on the timeline as title clips; SRT and WebVTT in and out; the
//!   laid-out captions for the picture renderer. `speech` hears the words (Windows' own offline recogniser).
//! - `proxies`: small H.264 copies of heavy video files for the preview, made one at a time in the background.
//! - `reverse`: reversed copies of a file (picture and sound) for reversed clips.
//! - `stabilize`, `tracking`: the picture's motion and a followed box, measured in plain Rust (`flow`) from frames
//!   handed over by a `FrameSource`; the same data the iPad keeps.
//!
//! Nothing here touches the screen: slow work runs on background threads (`job::Job`), with progress and cancel.
//! Frames and sound come from Media Foundation on Windows (`windows/`); elsewhere those calls say they need Windows,
//! and the tests feed made-up frames.

// The screens that call this come later; until then most of it is used only by its tests.
#![allow(dead_code)]

pub mod captions;
pub mod flow;
pub mod frames;
pub mod job;
pub mod proxies;
pub mod reverse;
pub mod speech;
pub mod stabilize;
pub mod tracking;

#[cfg(windows)]
mod windows;

pub use job::{AnalysisError, Cancel, Job};
