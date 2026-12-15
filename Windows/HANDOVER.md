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
Already merged into the lead branch: the Program monitor drawing every layer (`ui/program.rs`), the export dialog
(codecs, 10-bit, ranges, `export_smoke`), the mixer, multicam split view and compound clips, and the captions,
proxies, stabilise and tracking panels (`ui/analysis_panels.rs`). A branch below may have newer commits.

| Branch | Job now |
|---|---|
| `claude/win-gpu-render` | the picture renderer on the GPU (wgpu); hook it in at `program::render()` (`// GPU RENDERER GOES HERE`) |
| `claude/win-gpu-decode` | timeline speed with 500 clips (a 500-clip demo flag) |
| `claude/win-hw-export` | render cache in `app/src/render_cache/` (plan, store, background renderer) |
| `claude/win-mixer-nesting-ui` | app icon (`.ico` built in), then an Inno Setup per-user installer in the workflow |
| `claude/win-analysis-ui` | multi-select: `selection` stays the primary clip, plus `extra_selection: Vec<Id>` on Editor |
| `claude/win-curves` | keyframe curve editor, then keyframe lines drawn on the clips in the timeline |
| `claude/win-looks-core` | changing a project's frame rate/size with clips in it; re-linking clips |
| `claude/win-core-edits` | Swift's new rules in Rust: clipboard, groups, bins, transcripts, graphics |
| `claude/win-core-analysis` | paused: HDR on Windows |
| `claude/win-e2e` | real-media self-test on Windows for every new feature, and fixing what it finds |

To see what a branch did: `git log --oneline claude/focused-hypatia-2pwj6m..origin/<branch>`.

## Next jobs (backlog), after the ones above
1. Screens for bins, editing by transcript, graphics templates (after `claude/win-core-edits` lands).
2. "Recent projects" on the start screen, with thumbnails, pinning and "Open containing folder".
3. The GPU picture straight from the decoder (NV12 texture shared with wgpu), as `ui/program.rs` notes.
4. HDR on Windows; project archives and versions screen.
5. Things only the owner can check on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD),
   the updater's swap, 10-bit HEVC export, and that a hardware encoder doesn't put B-frames back.

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
