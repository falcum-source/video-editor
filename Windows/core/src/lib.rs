//! The editor's model and edit rules for the Windows app: a copy of the Swift core (Core/Sources/EditorCore), kept
//! the same by tests/agrees_with_swift.rs. The rules that place, cut, time, nest and mix clips are here, and those of a
//! clip's look: effects, keyframes, masks, colour and titles. Stabilising is kept as read (the iPad does it).

pub mod archive;
pub mod audio_sync;
pub mod beats;
pub mod color;
pub mod easing;
pub mod edits;
pub mod effects;
pub mod export_settings;
pub mod fft;
pub mod hdr;
pub mod history;
pub mod import;
pub mod key_shortcuts;
pub mod keyframes;
pub mod layouts;
pub mod marks;
pub mod masks;
pub mod mixer;
pub mod model;
pub mod multicam;
pub mod nesting;
pub mod placing;
pub mod remap;
pub mod render_cache;
pub mod scenes;
pub mod session;
pub mod settings_change;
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
pub use color::{ColorAdjustment, ColorGrade, LutReference};
pub use effects::{Effect, EffectPreset};
pub use keyframes::{Animatable, ClipKeyframes, ClipProperty, Keyframe};
pub use masks::{BlendMode, Mask, MaskParameter, MaskShape};
pub use title::{Rgba, TitleAnimation, TitleContent};
pub use marks::SourceEditMode;
pub use multicam::MulticamSync;
pub use nesting::ContentIds;
pub use trim_tools::EditDirection;
pub use history::History;
pub use model::*;
pub use time::{FrameRate, Time, TimeRange};
