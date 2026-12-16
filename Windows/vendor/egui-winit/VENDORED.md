# egui-winit 0.33.3, vendored with one change

This is egui-winit 0.33.3 exactly as published on crates.io (the version in `Windows/Cargo.lock`), used through
`[patch.crates-io]` in `Windows/Cargo.toml`. Licence: MIT OR Apache-2.0, as its `Cargo.toml` says (the published
crate carries no licence file of its own; the texts are egui's `LICENSE-MIT` and `LICENSE-APACHE`).

## What changed

`src/lib.rs`, `State::on_window_event`: `WindowEvent::Moved` no longer asks for a repaint (it was in the list of
events that do). Nothing else.

## Why

On Windows, dragging the window runs the system's own move loop, and every move is reported as `Moved`. egui-winit
asked for a repaint for each, so the whole editor was laid out, painted and presented once per move, each present
waiting for the screen: dragging the window, on one monitor or between two, was jerky. Moving changes nothing
drawn in the window. A change of scale between monitors still repaints (`ScaleFactorChanged` and `Resized` are
untouched), and the window's position is read again at the next repaint, as before.

## When to drop it

When egui-winit stops repainting on `Moved` (or eframe lets an app filter window events), delete
`Windows/vendor/egui-winit` and the `[patch.crates-io]` lines in `Windows/Cargo.toml`.
