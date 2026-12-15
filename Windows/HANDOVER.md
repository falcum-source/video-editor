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
<<<<<<< HEAD
Take the first item nobody has claimed: write your branch after it in a commit of its own, push that commit to your
branch at once, and tell the lead. Claimed items show their branch in brackets. Done items are struck out.
1. Screens for beats/scenes/silence: "Detect beats" adding markers, "Split at scene cuts", "Remove silences",
   "Sync by sound" for multicam (core and app analysis are in `analysis/`).
2. On-preview transform handles (position, scale, rotation, anchor) and mask drawing on the Program monitor [win-curves].
3. Keyframe graph editor with bezier handles (value and speed graphs, like Premiere) [win-looks-core + win-curves].
4. Audio effects UI and a microphone picker [win-mixer-nesting-ui].
5. Source monitor: sound, Fit to fill; PiP presets, Group, Paste attributes, Replace, Relink [win-analysis-ui].
6. Still/GIF export, FCPXML/EDL export, chapters, burn-in [win-core-analysis].
7. Command palette, Source as its own dock panel, real OS windows for floating panels [win-docking].
8. Blend mode picker, speed ramp/freeze controls, marquee select, trim readout [win-parity].
9. Bins, edit by transcript, graphics templates browser [win-screens].
10. Every effect and transition on the card [win-gpu-render]; 4K playback, scrub latency, A/V sync [win-gpu-decode].
11. Graphics templates, audio streams, censors, chapters, ActionList in Windows/core [win-core-edits].
12. Track headers: height drag, collapse, solo/mute/lock/record buttons like Premiere; track colours. [win-parity]
13. Timeline: ripple/roll/slip/slide tools' on-screen readouts, a snap indicator line, J/K/L shuttle speed display. [win-parity] (win-parity: trim, roll, slip, slide and move readouts done; snap line and shuttle display already existed)
14. Project panel: icon view with hover-scrub thumbnails, list/icon toggle, column sorting, a search that filters. [win-parity] (win-parity: sort by clicking a heading, icon view with scrubbing done; search already existed)
15. Export presets (YouTube, TikTok 9:16, Instagram 1:1, ProRes-like master), a queue of several exports. (win-parity: presets for TikTok 9:16, Instagram 1:1 and a MOV master, and an Add to queue / Start queue; the master is H.264 in MOV, Windows has no ProRes writer)
16. Proxies: make them in the background with progress, a toggle on the Program monitor, relink to originals.
17. Captions: style presets, word-by-word highlight (karaoke), burn-in, SRT/VTT round trip.
18. Colour: Lumetri-like sections (Basic, Creative, Curves, Wheels, HSL secondary, Vignette) with the scopes beside.
19. Audio: loudness normalise to -14 LUFS on export, ducking music under speech, noise reduction.
20. Undo history panel; autosave status in the status bar; crash-report window that shows the last log.
21. Keyboard shortcut editor: search, conflicts warning, Premiere / Final Cut presets, import/export of a key map.
22. Accessibility and scale: UI scale 90–150 % in Preferences, high-contrast option, every control keyboard-reachable.
23. Start-up time and memory: measure cold start and RAM with a 200-clip project; make both smaller.
24. Installer: file association for .destinova projects and archives, a Start menu entry, uninstall clean-up.
25. Things only the owner can check on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel,
    AMD), the graphics-card preview and export, 10-bit HEVC export, the updater's swap.
=======
The lead assigns items here (claims made on a branch aren't seen by the others until merged). Before reporting a
piece done, merge origin/main into your branch so it merges cleanly; the lead only merges clean branches.
Done: 15 export presets and queue, 1 detection screens, 2 bins/transcript/templates (win-screens), 3, 5 (win-analysis-ui), 9, 12–14 (win-parity
and win-design), 7 (win-docking).
- win-parity: multicam polish and LUT browser done; timeline speed with 1000 clips (measure, cull, cache), then auto-reframe for 9:16 presets.
- win-screens: 17 and shape keyframes done; a music and sound-effects Library panel, then saved effect presets.
- win-analysis-ui: 16 done; a titler with motion presets, then background rendering of in-to-out while idle.
- win-docking: 20 undo history panel, autosave status, crash-report window; 21 shortcut editor; keys in separate windows.
- win-core-analysis: 6 (FCPXML/EDL/XMEML export, chapters); then 19 loudness, ducking, noise reduction.
- win-design: 22 UI scale and high contrast; then a consistency pass over every window (no new features).
- win-gpu-decode: scrub latency under 100 ms on the CI machine (warm decoders, smaller decode while scrubbing); then 23.
- win-gpu-render: 10-bit and HDR exports on the card; then 18 Lumetri-like colour sections.
- win-e2e: self-test checks for clip tools, relink, stills/GIF, templates, burn-in; then 24 installer.
- win-mixer-nesting-ui: audio effects UI, microphone picker, record-arm per track (voice-over target).
- win-looks-core: keyframe graph port, then Lumetri fields in both cores (highlights, shadows, whites, blacks, vibrance, faded film, sharpen, tints, vignette roundness/feather); win-core-edits: Swift ports (graphic templates done, censors, chapters, ActionList).
- Track colours are stored in `track.extra["color"]` (win-parity); no new core field.
- Owner-only checks on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD), the card preview
  and export, 10-bit HEVC export, the updater's swap, `DestinovaStudio.exe --benchmark` and `--self-test <folder>`.

Still unassigned (ask the lead first): 25 more ideas welcome — multicam polish, a titler with motion presets, LUT
browser, a stock-music library folder, a render queue in the background while editing.
>>>>>>> origin/main

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
