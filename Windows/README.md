# Destinova Studio for Windows

This is the Windows version of Destinova Studio, the video editor that also runs on iPhone and iPad. It is a
separate program written for Windows, but it follows exactly the same editing rules as the iPad app and opens the
same project files.

## Getting the latest version

**The easy way: the installer.** On the repository's **Releases** page (or in a Windows run's Artifacts, as
**Destinova-Studio-Windows-Installer**), download **DestinovaStudio-Setup.exe** and double-click it. It needs no
administrator password: it installs just for you, puts **Destinova Studio** in the Start menu (and on the desktop if
you tick that), and can be removed in **Settings → Apps**. The app keeps updating itself after that. Removing it
never touches your projects.

**Without installing:** download **DestinovaStudio-windows-x64.zip** instead (or, from a run's Artifacts,
**Destinova-Studio-Windows**), unzip it (right-click → **Extract All**) and double-click **DestinovaStudio.exe**.

Every time the Windows code changes, GitHub builds both. To find a build that isn't released yet: on GitHub,
**Actions** → **Windows** → the newest run with a green tick → **Artifacts**.

The first time, Windows may show **"Windows protected your PC"**. That is because the app isn't signed with a
certificate yet, not because something is wrong. Click **More info**, then **Run anyway**.

The same run also keeps **windows-screenshots**: pictures of the app taken on GitHub's computer, a quick way to see
what changed without downloading anything.

## What works in this first version

- Projects: making new ones and opening the ones you have.
- Importing video, sound and pictures.
- The timeline: moving, trimming, splitting and deleting clips, with undo and redo.
- Preview: playing the project and scrubbing through it.

Being built now: sound during playback, and exporting the finished video. After that: effects, colour, and editing
titles, in about the same order as on the iPad.

## Where projects are kept

In your Documents folder: **Documents\Destinova Studio\Projects**. Each project is a file in the same format as
the iPad's, so a project can move between the two (the video files it uses have to come along too).

## Keyboard shortcuts

| Key | What it does |
| --- | --- |
| Space | Play / pause |
| J, K, L | Play backwards, stop, play forwards |
| Left / Right arrow | One frame back / forward |
| Home / End | Go to the start / end |
| S or Ctrl+K | Split the clip at the playhead |
| Delete | Delete the selected clips (leaves a gap) |
| Shift+Delete | Delete the selected clips and close the gap |
| Ctrl+click | Add a clip to the selection (or take it out); right-click it to group or ungroup |
| Ctrl+C, Ctrl+X, Ctrl+V | Copy, cut and paste clips (pasted at the playhead, over what is there) |
| Ctrl+Z | Undo |
| Ctrl+Shift+Z or Ctrl+Y | Redo |
| M | Add a marker |
| + / - | Zoom the timeline in / out |
| Ctrl+I | Import media |

## For developers

Everything for Windows is in this folder, as one Rust workspace:

- `core/` – the crate `editor-core`: the project model and every edit rule. It is a copy of the Swift core in
  `../Core`, in Rust, and saves and reads the same JSON project files.
- `cutout/` – the crate `cutout`: subject cutouts. Saved mattes (`docs/matte-asset.md`), compositing them onto
  frames, and the interface a local segmentation backend plugs into, run off the UI thread. Issue #63.
- `app/` – the crate `destinova-studio`, which builds `DestinovaStudio.exe`: the window and screens (eframe/egui,
  drawn with wgpu on Direct3D 12) and the media side (Windows Media Foundation through the `windows` crate).

**Keeping the two cores identical.** `core/tests/agrees_with_swift.rs` makes random edits, sends each one both to
the Rust rules and to the Swift ones (through the small Swift program `EditorService` in `../Core`), and checks that
both end with the same project. So a change to an edit rule goes into `Core/` and `Windows/core/` in the same push.
Without the Swift program the test says so and passes; `REQUIRE_SWIFT=1` makes it fail instead (as on GitHub), and
`AGREE_RUNS` sets how many random runs it does (150 unless set).

**Building and testing.**

```sh
# The Swift helper, for the comparison (Linux or Mac; Swift from swift.org)
cd Core && swift build --product EditorService && cd ..

# The tests (the comparison finds the helper at Core/.build/debug/EditorService, or at SWIFT_EDITOR_SERVICE)
cd Windows && cargo test

# The app (on Windows)
cargo build --release -p destinova-studio
target\release\DestinovaStudio.exe --demo                     # opens a demo project
target\release\DestinovaStudio.exe --demo --screenshot a.png  # saves a picture of the window and quits
```

`--screenshot <file.png>` (with an optional `--size 1600x900`) saves the window as a picture and quits with exit code
0, or 1 if it failed; without `--demo` it shows the projects screen. The `Windows` workflow on GitHub
(`.github/workflows/windows.yml`) runs the comparison on Linux with 400 runs, then on a Windows machine runs the
tests, builds the app, starts it twice to take the screenshots (with Windows' software graphics, as GitHub's
machines have no graphics card), and keeps the app and the screenshots as downloads.
