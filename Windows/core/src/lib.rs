//! The editor's model and edit rules for the Windows app: a copy of the Swift core (Core/Sources/EditorCore), kept
//! the same by tests/agrees_with_swift.rs. The rules that place, cut, time, nest and mix clips are here, and putting an
//! effect preset on a clip; most settings of effects, masks, keyframes, colour, titles' look and stabilising are kept
//! as read (the iPad edits them).

pub mod archive;
pub mod audio_sync;
pub mod beats;
pub mod easing;
pub mod edits;
pub mod effects;
pub mod export_range;
pub mod export_settings;
pub mod fft;
pub mod hdr;
pub mod history;
pub mod import;
pub mod key_shortcuts;
pub mod layouts;
pub mod marks;
pub mod mixer;
pub mod model;
pub mod multicam;
pub mod nesting;
pub mod placing;
pub mod remap;
pub mod render_cache;
pub mod scenes;
pub mod session;
pub mod sha256;
pub mod silence;
pub mod still_export;
pub mod subtitles;
pub mod time;
pub mod title;
pub mod transitions;
pub mod trim_tools;

pub use easing::Easing;
pub use edits::{EditError, PlaceMode};
pub use effects::EffectPreset;
pub use marks::SourceEditMode;
pub use multicam::MulticamSync;
pub use nesting::ContentIds;
pub use trim_tools::EditDirection;
pub use history::History;
pub use model::*;
pub use time::{FrameRate, Time, TimeRange};
