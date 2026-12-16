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
The lead assigns items here (claims made on a branch aren't seen by the others until merged). Before reporting a
piece done, merge origin/main into your branch so it merges cleanly; the lead only merges clean branches.
Done: 1 detection screens; 2, 9, 17 (win-screens); 3, 5, 12, 13, 16 (win-analysis-ui); 6 (win-core-analysis); 7, 20
(win-docking); 14, 15 (win-parity); 18 (win-gpu-render); 22 (win-design); 24 (win-e2e).
- win-parity: Essential Sound panel (tag clips Dialogue/Music/SFX/Ambience; per-type simple controls built on existing effects: loudness auto-match, repair, clarity, ducking, reverb), using existing core rules.
- win-screens: fill MediaDetails.video_codec in the Windows import probe; then timeline display options (thumbnails: none/head/filmstrip; waveform: rectified/log; track height presets S/M/L).
- win-analysis-ui: 16 done; a titler with motion presets, then background rendering of in-to-out while idle.
- win-docking: timeline navigation polish (check what exists): zoom to sequence (\\), previous/next edit (Up/Down), nudge clips Alt+arrows, close gaps, J/K/L shuttle steps, timeline scroll follows playhead options (page / smooth / none).
- win-core-analysis: Swift Core ports: caption tracks/rules, keyframe graph (with win-curves), MusicRemix; then connect Remove background to Windows/cutout (SAM 2.1 + BEN2).
- win-design: a consistency pass over every window (no new features).
- win-gpu-decode: smooth reverse and speed-ramp playback; smart rendering (copy untouched segments on export).
- win-gpu-render: draw the Lumetri fields (tone, creative, vignette) on the GPU and CPU paths matching Swift; Remove background on the GPU; 10-bit HDR preview.
- win-e2e: self-test checks for what landed since: auto reframe sequence, Library import, saved export presets and the export queue, moods/voice enhancer/limiter, HDR10 export tags, sequence tabs and multicam source, trim mode; then a check that a big project (500 clips) opens, scrolls and exports in a set time.
- win-mixer-nesting-ui: submix meters; then mixer automation (Read/Write/Touch/Latch: fader and pan moves while playing become keyframes); then the MusicRemix UI once win-core-analysis ports it.
- win-core-edits: Swift Core ports: Reframe (TrackedPath, KeyframeReducer into core), Highlights, then pure rules (ExportSizeTarget, PlatformPresets, SafeZones, Loudness, SpeechPresence, Shuttle, CaptionListening, AdaptivePreview).
- win-looks-core: keyframes for colour grade fields in both cores (KeyframedProperty for exposure, contrast, saturation, temperature, tint, tone, vignette), comparison, then keyframe diamonds in the Color panel.
- win-curves: transform handles and mask editing on the Program monitor; the keyframe graph editor and motion path.
- Track colours are stored in `track.extra["color"]` (win-parity); no new core field.
- Owner-only checks on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD), the card preview
  and export, 10-bit HEVC export, the updater's swap, `DestinovaStudio.exe --benchmark` and `--self-test <folder>`.

Still unassigned (ask the lead first): ideas welcome.

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
