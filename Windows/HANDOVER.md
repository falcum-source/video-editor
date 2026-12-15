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
On main (Dec 15, evening): the Program monitor drawing every layer on the graphics card (`ui/program.rs`,
`render/gpu/`), the export drawn on the card with decoded frames shared to it, the export dialog (codecs, 10-bit,
ranges), the render cache with its timeline bar and menu, the mixer, multicam, compound clips, captions, proxies,
stabilise, tracking, the curve editor and value graphs, multi-select, Recent projects, the icon and installer
(`DestinovaStudio-Setup.exe` on every release), detection rules (beats, scenes, silence, sound sync, archives) and
a clip's look as typed core rules. Releases publish to the Releases page and the updater finds them.

| Branch | Job now | State |
|---|---|---|
| `claude/win-screens` | keyframe lines on clips in the timeline (Show Clip Keyframes) | in progress |
| `claude/win-gpu-decode` | preview consumers handle card frames, then `send_to_card` on | in progress |
| `claude/win-looks-core` | remove duplicate looks rules in ui/color and render/look.rs; ProjectSettingsChange; re-linking; `dynamicRange` in ProjectSettings | in progress (core: not for ChatGPT) |
| `claude/win-core-edits` | Swift's clipboard, groups, bins, transcripts, graphics rules in Rust | in progress (core: not for ChatGPT) |
| `claude/win-e2e` | windows-e2e on the newest release; updater check | in progress |
| `claude/win-core-analysis` | HDR (probe tags, HDR10/HLG export, tone-mapping) | paused |

To see what a branch did: `git log --oneline claude/focused-hypatia-2pwj6m..origin/<branch>`.

## Next jobs (backlog), after the ones above
1. Screens for beats/scenes/silence (core and app analysis are in: `analysis/{beats,scenes,silence,sound_sync}.rs`):
   "Detect beats" adding markers, "Split at scene cuts", "Remove silences", "Sync by sound" for multicam.
2. Screens for bins, editing by transcript, graphics templates (after `claude/win-core-edits` lands).
3. Duplicate for a multi-selection; Recent projects' first-frame thumbnails.
4. Things only the owner can check on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD),
   the graphics-card preview and export, 10-bit HEVC export, the updater's swap.

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
