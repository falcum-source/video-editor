//! Subject cutouts for the Windows app.
//!
//! A cutout is kept as a *matte*: for each frame of the source video, a grayscale picture saying how much of each
//! pixel belongs to the subject (0 background, 1 subject, in between on soft edges such as hair). Mattes are made
//! once (by a segmentation backend, then corrected by hand), saved with the project, and from then on only *read*:
//! preview and export composite the saved matte and never run segmentation again on their own.
//!
//! - [`matte`]: the matte picture, resampling and feathering.
//! - [`composite`]: a frame and its matte made into the cut-out picture (see-through, blurred or colour background),
//!   with the same settings as the Remove background effect on iPhone and iPad.
//! - [`dmat`] and [`asset`]: the saved, platform-neutral matte asset (docs/matte-asset.md).
//! - [`timing`]: which saved matte frame belongs to a moment of a clip (trim, split, speed, reverse, NTSC, VFR).
//! - [`store`]: saved mattes opened from a project folder, checked against their media, cached within a memory cap.
//! - [`backend`] and [`job`]: the replaceable local segmentation interface, and running it off the UI thread with
//!   progress, cancellation and stale results thrown away.
//! - [`sam2`] (with the `onnx` feature): SAM 2.1 as a backend: click a subject, follow it (models/README.md).
//! - [`select`]: choosing a subject on one frame (points, a box, a lasso; adding and taking away), as prompts.
//! - [`fixture`]: a synthetic, exactly known clip and matte for tests.

pub mod asset;
pub mod backend;
pub mod blur;
pub mod brush;
pub mod composite;
pub mod crc32;
pub mod dmat;
pub mod fixture;
pub mod image;
pub mod job;
pub mod matte;
pub mod resample;
pub mod select;
#[cfg(feature = "onnx")]
pub mod sam2;
#[cfg(feature = "onnx")]
pub mod runtime;
#[cfg(feature = "onnx")]
pub mod ben2;
#[cfg(feature = "onnx")]
pub mod stacked;
/// The ONNX Runtime binding and half floats, for the app's other local models (Whisper) on the same runtime.
#[cfg(feature = "onnx")]
pub use {half, ort};
pub mod sha256;
pub mod stack;
pub mod store;
pub mod timing;

pub use asset::{MatteAsset, SourceIdentity};
pub use composite::{composite, Background, CutoutLook};
pub use image::RgbaImage;
pub use matte::{Matte, Precision};
