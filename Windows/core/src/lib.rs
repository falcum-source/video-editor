//! The editor's model and edit rules for the Windows app: a copy of the Swift core (Core/Sources/EditorCore), kept
//! the same by tests/agrees_with_swift.rs. Only the parts the Windows app uses so far are here.

pub mod edits;
pub mod history;
pub mod model;
pub mod placing;
pub mod session;
pub mod time;
pub mod title;

pub use edits::{EditError, PlaceMode};
pub use history::History;
pub use model::*;
pub use time::{FrameRate, Time, TimeRange};
