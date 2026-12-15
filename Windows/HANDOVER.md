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
12. Track headers: height drag, collapse, solo/mute/lock/record buttons like Premiere; track colours.
13. Timeline: ripple/roll/slip/slide tools' on-screen readouts, a snap indicator line, J/K/L shuttle speed display.
14. Project panel: icon view with hover-scrub thumbnails, list/icon toggle, column sorting, a search that filters.
15. Export presets (YouTube, TikTok 9:16, Instagram 1:1, ProRes-like master), a queue of several exports.
16. Proxies: make them in the background with progress, a toggle on the Program monitor, relink to originals.
17. Captions: style presets, word-by-word highlight (karaoke), burn-in, SRT/VTT round trip.
18. Colour: Lumetri-like sections (Basic, Creative, Curves, Wheels, HSL secondary, Vignette) with the scopes beside.
19. Audio: loudness normalise to -14 LUFS on export, ducking music under speech, noise reduction.
20. Undo history panel; autosave status in the status bar; crash-report window that shows the last log.
21. Keyboard shortcut editor: search, conflicts warning, Premiere / Final Cut presets, import/export of a key map.
22. Accessibility and scale: UI scale 90–150 % in Preferences, high-contrast option, every control keyboard-reachable.
23. ~~Start-up time and memory: measure cold start and RAM with a 200-clip project; make both smaller.~~ Measured by windows-e2e on every run (summary table): a GitHub Windows runner starts to a drawn, saved picture in 0.8 s (projects page), 1.0 s (demo) and 1.3 s (500 clips, 12 tracks), at 78, 93 and 117 MB working set (about 480–510 MB private). Nothing to shrink yet; the step fails above 90 s or 2.5 GB. Real hardware and long editing sessions are still the owner's to check (item 25).
24. ~~Installer: file association for .destinova projects and archives, a Start menu entry, uninstall clean-up.~~ Done: the installer registers `.destinova` for the user (HKCU) and the app unpacks and opens a `.destinova` file it is started with; windows-e2e installs, opens an archive through the registered command and uninstalls, checking the keys come and go. (A project *folder* has no association, only archives.)
25. Things only the owner can check on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel,
    AMD), the graphics-card preview and export, 10-bit HEVC export, the updater's swap.

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
