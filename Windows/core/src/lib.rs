//! The editor's model and edit rules for the Windows app: a copy of the Swift core (Core/Sources/EditorCore), kept
//! the same by tests/agrees_with_swift.rs. Effects, masks, keyframes, colour, titles' look and stabilising are kept as
//! read (the iPad edits them); every rule that places, cuts or times clips is here.

pub mod easing;
pub mod edits;
pub mod history;
pub mod marks;
pub mod model;
pub mod placing;
pub mod remap;
pub mod session;
pub mod time;
pub mod title;
pub mod trim_tools;

pub use easing::Easing;
pub use edits::{EditError, PlaceMode};
pub use marks::SourceEditMode;
pub use trim_tools::EditDirection;
pub use history::History;
pub use model::*;
pub use time::{FrameRate, Time, TimeRange};
