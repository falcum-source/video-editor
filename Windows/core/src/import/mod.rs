//! Bringing in a project from another editor's timeline file, as Core/Sources/EditorCore/Import does: FCPXML
//! (Final Cut Pro, LumaFusion, DaVinci Resolve), Final Cut Pro 7 XML (Premiere Pro, Resolve) and CMX 3600 EDLs.
//! The imported project's media has no files yet: the app points each item at a file with `Project::relink`.
//! tests/imports_agree_with_swift.rs checks that both cores read the same files into the same projects.

pub mod builder;
pub mod edl;
pub mod fcpxml;
pub mod project_importer;
pub mod relink;
pub mod xmeml;
pub mod xml_tree;

pub use project_importer::{import_project, ImportError, ImportFormat, ImportedMedia, ImportedProject};

#[cfg(test)]
mod tests;
