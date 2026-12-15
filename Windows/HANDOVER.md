# Windows app: where the work stands (Dec 15, 2026)

Anyone picking this up (Claude in a new chat, or ChatGPT when the owner asks): read AGENTS.md, then this.

## What is on `main`
The Windows app (`Windows/`, all Rust) builds on GitHub (`Windows` workflow) and publishes a release
`windows-build-<n>` with an updater. It has the restyled desktop interface (menu bar, Premiere shortcuts you can
change, right-click menus), editing, effects, titles, keyframes, colour grading, sound (waveforms, voice-over,
mixer, loudness), project import (FCPXML, Premiere XML, EDL), hardware decoding and export, and the analysis
engine (captions, proxies, stabilise, tracking). `Windows/core` must keep agreeing with Swift `Core/`
(`AGREE_RUNS=1500 REQUIRE_SWIFT=1 cargo test -p editor-core --release`, with `cd Core && swift build --product
EditorService` first). `windows-e2e.yml` runs a real-media self-test on Windows (`DestinovaStudio.exe --self-test`).

The lead's working branch is `claude/focused-hypatia-2pwj6m`; it is merged into main when it builds and its tests pass.

## Branches still being worked on (each a separate session; merge into the lead branch when finished)
| Branch | Job |
|---|---|
| `claude/win-gpu-render` | the picture renderer on the GPU (wgpu), same pixels as `src/render/` |
| `claude/win-gpu-decode` | the Program monitor drawing every layer like the export (blend modes, titles, transitions) |
| `claude/win-hw-export` | the export dialog's new options (codecs, AV1, 10-bit, sound-only, loudness) |
| `claude/win-mixer-nesting-ui` | mixer tab, multicam viewer, compound clips put into the menus and panels |
| `claude/win-analysis-ui` | captions, proxies, stabilise, tracking panels put into the menus and panels |
| `claude/win-curves` | keyframe curve editor (Bézier handles) and value graph; one easing function everywhere |
| `claude/win-looks-core` | effects/keyframes/titles/masks/colour rules moved into `Windows/core`, compared with Swift |
| `claude/win-core-edits` | Swift's new rules: clipboard, multi-select, groups, bins, transcripts, graphics |
| `claude/win-core-analysis` | Swift's new algorithms: beat/scene/silence detection, audio sync, HDR, archives, subtitles |

To see what a branch did: `git log --oneline claude/focused-hypatia-2pwj6m..origin/<branch>`.

## Next jobs (backlog)
1. Windows installer (Inno Setup or WiX) with a Start-menu shortcut and an app icon (`Windows/app/assets/icon.ico`).
2. Render cache ("render in to out"), following `Core/Sources/EditorCore/RenderCachePlan.swift`.
3. Timeline speed with 500 clips and 12 tracks: draw only visible clips, under 4 ms a frame.
4. Screens for multi-select, bins, editing by transcript, graphics templates (after `claude/win-core-edits` lands).
5. HDR on Windows; project archives and versions screen.
6. Things only the owner can check on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD),
   the updater's swap, and that a hardware encoder doesn't put B-frames back (picture 67 ms behind sound).

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
