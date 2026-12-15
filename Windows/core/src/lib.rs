//! The editor's model and edit rules for the Windows app: a copy of the Swift core (Core/Sources/EditorCore), kept
//! the same by tests/agrees_with_swift.rs. The rules that place, cut, time, nest and mix clips are here, and putting an
//! effect preset on a clip; most settings of effects, masks, keyframes, colour, titles' look and stabilising are kept
//! as read (the iPad edits them).

pub mod attributes;
pub mod bins;
pub mod clipboard;
pub mod easing;
pub mod edits;
pub mod effects;
pub mod graphics;
pub mod groups;
pub mod history;
pub mod import;
pub mod marks;
pub mod mixer;
pub mod model;
pub mod multicam;
pub mod nesting;
pub mod placing;
pub mod remap;
pub mod replace;
pub mod session;
pub mod still;
pub mod templates;
pub mod time;
pub mod title;
pub mod transcript;
pub mod transitions;
pub mod trim_tools;

pub use attributes::ClipAttributes;
pub use bins::{BinError, MediaFilter, MediaSort, ProjectPanel};
pub use clipboard::ClipClipboard;
pub use easing::Easing;
pub use edits::{EditError, PlaceMode};
pub use effects::EffectPreset;
pub use graphics::{GraphicContent, GraphicError};
pub use marks::SourceEditMode;
pub use multicam::MulticamSync;
pub use nesting::ContentIds;
pub use replace::{ReplaceAlignment, ReplaceReport};
pub use trim_tools::EditDirection;
pub use history::History;
pub use model::*;
pub use time::{FrameRate, Time, TimeRange};
