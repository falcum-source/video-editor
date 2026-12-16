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
- win-parity: Premiere's Morph Cut-like 'smooth jump cut' is out of scope; instead: Paste attributes (Ctrl+Alt+V, pick which: motion, opacity, effects, colour, speed, audio) and Remove attributes.
- win-screens: keyboard and screen-reader pass: Tab/Shift+Tab through every panel and dialog, visible focus ring, AccessKit labels on every control, Esc closes every dialog, Enter confirms; a self-test that every dialog has a labelled default button.
- win-analysis-ui: 16 done; a titler with motion presets, then background rendering of in-to-out while idle.
- win-docking: Timeline panel polish: track header height drag, audio track meters in headers, show/hide video/audio track groups, solo/mute/lock/sync-lock icons consistent, clip name/label colour display options.
- win-core-analysis: Swift Core ports: caption tracks/rules, keyframe graph (with win-curves), MusicRemix; then connect Remove background to Windows/cutout (SAM 2.1 + BEN2).
- win-design: a consistency pass over every window (no new features).
- win-gpu-decode: hardware (D3D11) decode for preview with no CPU copy where possible, CPU and late-frame numbers for 4K; then HEVC joining in smart rendering.
- win-gpu-render: move every effect/look/transition that still falls back to the CPU in preview onto the card (owner: preview lags with a filter); self-test late-frame number; sample keyframed grade fields.
- win-e2e: self-test checks for what landed since: auto reframe sequence, Library import, saved export presets and the export queue, moods/voice enhancer/limiter, HDR10 export tags, sequence tabs and multicam source, trim mode; then a check that a big project (500 clips) opens, scrolls and exports in a set time.
- win-mixer-nesting-ui: submix meters; then mixer automation (Read/Write/Touch/Latch: fader and pan moves while playing become keyframes); then the MusicRemix UI once win-core-analysis ports it.
- win-core-edits: Swift Core ports (Reframe, Highlights, pure rules); also port Windows-only rules to Swift: close_gaps (groups.rs), new_sequence and duplicate_sequence (nesting.rs), with session ops and comparison.
- win-looks-core: keyframes for colour grade fields in both cores (KeyframedProperty for exposure, contrast, saturation, temperature, tint, tone, vignette), comparison, then keyframe diamonds in the Color panel.
- win-curves: transform handles and mask editing on the Program monitor; the keyframe graph editor and motion path.
- Track colours are stored in `track.extra["color"]` (win-parity); no new core field.
- Owner-only checks on a real PC: sound out, the microphone, hardware encoders (NVIDIA, Intel, AMD), the card preview
  and export, 10-bit HEVC export, the updater's swap, `DestinovaStudio.exe --benchmark` and `--self-test <folder>`.

- Dec 16 night jobs: win-parity Paste/Remove attributes; win-gpu-render preview frame-time self-test and fixes;
  win-gpu-decode decode-ahead ring, scrub cache, 10-minute drift test; win-design full visual pass against
  reference.png (before/after in Windows/design/after/); win-curves transform handles and mask editing on Program,
  graph editor and motion path; win-screens caption panel options once captions are on main.

- Dec 16 early-morning jobs: win-core-edits clipboard fix (pasted compound clip keeps colliding ids) and render-time
  adaptive preview; win-looks-core Auto colour (both cores) and before/after view; win-design one dialog title style;
  win-parity gap audit to Windows/PARITY.md, then the top three; win-docking source patching and track targeting
  (slots 121|122); win-screens Project panel (hover scrub, columns, search, filters); win-core-analysis optical-flow
  slow motion on the card; win-mixer-nesting-ui the Remix screen.

- Dec 16 04:30 jobs: win-mixer-nesting-ui automation lines on the timeline, then a Remix toggle on dragging a music
  clip's end; win-gpu-render export speed on the card into the hardware encoder; win-docking timeline speed with
  2,000 clips; win-screens title/graphic style presets; win-design 125%/150% scaling, shortcuts in tooltips, Start
  page; win-parity drops its duplicate remix screen, then speaker labels.

- Dec 16 05:00 jobs: win-e2e checks for everything merged overnight plus per-group self-test times; win-gpu-decode
  audio scrubbing and J/K/L sound; win-gpu-render blending/optical flow in the preview; win-looks-core .cube export
  and several HSL secondaries; win-core-edits Premiere XML / FCPXML round trip in both cores; win-mixer-nesting-ui
  strip-effect automation; win-screens preview quality indicator and sound review; win-core-analysis HDR tone
  mapping; win-parity speaker names and shot review; win-design effect/transition preview tiles.
- Comparison slots: top-level 119|120 sync lock, 121|122 win-core-analysis (HDR), 123..=127 captions, below(128);
  random_newer_request 51..=53 sequences, 54|55 clip appearance, 56|57 split edit, 58 compound copy, 59|60
  win-core-analysis (auto reframe), below(61). Ask the lead for the next numbers.

- Dec 16 05:20 jobs: win-parity facecam layouts; win-core-analysis cutout re-tracking from a later frame and a
  matte check view; win-design the timeline's clip look; win-mixer-nesting-ui copy/paste strip effect chains, send
  meters; win-screens keyboard map with Premiere/FCP/Resolve sets; win-gpu-render Lumetri scopes on the card.

- Dec 16 05:40 jobs: win-parity face model (YuNet/UltraFace only if code and weights are permissive; via the models
  dialog, off until the owner agrees); win-core-analysis brush corrections and backward re-tracking; win-design the
  Inspector/Effect Controls look; win-screens Start page, New Project presets, autosave recovery.

- Dec 16 06:00 jobs: win-mixer-nesting-ui track colours and solo-safe on mixer strips, then a Mixer workspace
  preset; win-gpu-decode 4K60 HEVC playback with three layers without drops (dropped-frame count in the self-test);
  win-design menus, toolbar and title bar pass, then the Preferences window; win-core-analysis Auto reframe to 9:16
  following the tracked subject (both cores, comparison slots 59|60 of random_newer_request); win-parity embedded
  subtitle track and marker chapters in the Windows MP4/MOV writer.

- Dec 16 06:10 jobs: win-screens remembered New-project shape, Project Settings window, export presets;
  win-core-edits nested sequences / compound clips on XML import (both cores), reversed clips; win-gpu-render
  blend modes and frame blending in the preview, GPU curves and HSL secondaries; win-e2e checks for card-to-encoder,
  render cache, source patching, optical-flow export, style presets, Lumetri Auto, compound paste.

- Dec 16 06:30: the owner's weekly usage is half spent. Only win-e2e, win-gpu-render and win-design keep working;
  the others finish their current job, report and stop until the lead messages them. Open owner reports: SDR
  clips too contrasty (fixed: card-decoded NV12 now reads the file's range/matrix, `CardFrame::yuv`), and automatic
  captions badly wrong (Windows' SAPI dictation recogniser; a better offline model needs the owner's licence OK).

- Dec 16 07:30: the owner wants fewer workers (2–3) and cheaper models for simple jobs. Still open for a later
  session: built-in template designs (core/src/templates.rs and Core's Templates, changed in both, with the
  comparison); the Program monitor looking too dark/contrasty on SDR game footage (not fixed yet: start with a grey-ramp self-test through card path, CPU path and export; screenshots in Windows/design/owner-program-*.webp); preview lag with a filter on (needs numbers from the owner's PC); stacked 4K drawing on the processor; caption
  recognition quality (owner to choose a speech model).

Still unassigned (ask the lead first): ideas welcome.

## Rules that still hold
- Never cancel a build that has started (`cancel-in-progress: false`).
- A rule changed in `Core/` is changed in `Windows/core` in the same push, and the comparison test must pass.
- Test with `cargo test -p destinova-studio`, `cargo clippy`, and `cargo check --target x86_64-pc-windows-msvc
  -p destinova-studio` before pushing; the app can't be run on Linux except with Xvfb screenshots
  (`--demo --screenshot out.png --size 1920x1080`).
