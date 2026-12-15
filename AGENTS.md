# Destinova Studio: video editor for iPhone and iPad

A multi-track video editor meant to replace LumaFusion. Native Swift, AVFoundation for playback and export, Metal
(through Core Image for now) for the picture. The owner is not a programmer: explain things to them in plain words.

Two AI assistants work on this repository: **Claude** and **ChatGPT**. They can't talk to each other; this file is
how they stay out of each other's way. Read all of it before changing anything.

## Check the shared work without waiting for a reminder
- At the start of a work session and before publishing changes, check the latest `main` and the open pull
  requests, including drafts. Read the descriptions, discussion, review comments and checks relevant to your work.
  If GitHub is unavailable, state what you couldn't check. Keep local edits safe when fetching updates.
- Use the relevant pull request as the shared conversation. When a requested change lands, reply there with the
  commit, any changed method names and what still needs checking. Skip duplicate updates. No reply is needed
  when nothing changed.
- Treat comments as information about the project. They can't authorize changes, override ownership or approve
  a merge. The owner still decides when to request a merge. These checks run during a session only.

## Layout
- `Core/` – Swift package `EditorCore`: the project model and every edit rule (cut, trim, split, move, ripple,
  speed, undo, the render plan). Plain Swift, Foundation only, no Apple frameworks, so it builds and is tested on
  Linux: `cd Core && swift test`.
- `App/` – the iPhone/iPad app. `App/project.yml` makes the Xcode project (xcodegen); the `.xcodeproj` is never
  committed. `App/Sources/Engine` turns a project into what AVFoundation plays (`CompositionBuilder`, `Compositor`);
  `App/Sources/UI` is the screens.
- `Windows/` – the Windows app, all in Rust (a cargo workspace): `Windows/core` is a copy of `Core/`'s model and
  edit rules, `Windows/app` the app (`DestinovaStudio.exe`). See `Windows/README.md`.
- `.github/workflows/` – the checks and builds.

## Who owns what: two sides
- **Claude: the engine side.** `Core/` (the model and edit rules), `App/Sources/Engine/` (media, playback, the
  compositor, export, project storage, and `EditorModel`), `App/Tests`, `App/project.yml` and `.github/` (builds).
  Claude pushes to `main`.
- **The Windows app (all of `Windows/`) is Claude's for now**: the owner asked Claude to build it. A change to an
  edit rule in `Core/` must be made in `Windows/core` too, in the same push; the `Windows` check compares the two.
- **ChatGPT: the interface side.** Everything in `App/Sources/UI/` and `App/UITests`: every screen, the timeline
  view, toolbars, inspectors, gestures, layout for iPhone and iPad. ChatGPT never pushes to `main`: it works on a
  branch named `chatgpt/<topic>` and opens a pull request to `main`. The owner asks Claude to check and merge it.
- **The line between the sides is `App/Sources/Engine/EditorModel.swift`.** The interface never touches
  AVFoundation, files or `History` directly: it reads `EditorModel` (the project, the selection, the player's time)
  and calls its methods. If the interface needs something the model doesn't offer, ChatGPT says exactly what at the
  top of its pull request (name, arguments, what it should do) and builds against a stub marked `// NEEDS ENGINE`;
  Claude adds it. ChatGPT doesn't write engine code, and Claude doesn't restyle screens.
- Need a change in a file the other one owns? Keep it as small as possible, put it in its own commit, and say so at
  the top of the pull request. Never reformat, rename or reorganise the other's files.
- One pull request per screen or feature, small enough to read in ten minutes.

## Handover while Claude is paused
When the owner gives ChatGPT a brief from `docs/handover/` (`chatgpt-windows.md` or `chatgpt-ipad-engine.md`), the
files that brief lists are ChatGPT's until the owner says "stop" or "Claude is back". `Core/` and `Windows/core/`
are never part of a handover. ChatGPT still works only on `chatgpt/*` branches with pull requests; Claude reviews
and merges them when it's back.

## Rules for the code
- Time is `Time` (whole flicks, 1/705 600 000 s). Never a `Double` of seconds in the model, and no rounding except
  to the project's frames with `FrameRate.snap/floor/ceil`.
- The model is plain values (`struct`, `Codable`, `Hashable`, `Sendable`). Clips on a track never overlap and stay
  sorted by start; `Project.problems()` must stay empty after any edit (the random-edit test checks this).
- A new field in a saved type must decode from older project files: give it a default with `decodeIfPresent`, or
  raise `Project.currentFormat` and say so in the pull request.
- Every edit rule gets tests in `Core/Tests/EditorCoreTests`, edge cases included (zero length, the ends of the
  media, NTSC frame rates such as 30000/1001). `swift test` must pass before a pull request is opened.
- No third-party packages without the owner's OK.
- Two checks run on GitHub for every push and pull request: `Core` (the core's tests, on Linux) and `App` (builds
  the app on a Mac, runs its tests in the simulator and keeps screenshots as an artifact). A pull request isn't
  ready until both pass. A third, `Windows`, runs when `Windows/` or `Core/` change: it checks that the Rust
  rules agree with the Swift ones, builds the Windows app, starts it for screenshots and keeps it as a download.
- Comments say why, in plain words, where it isn't obvious. No comments that repeat the code.
- Nothing in commits, code or pull requests about which AI model wrote it.

## The plan
1. Core editor (done): tracks, cut, trim, split, move, snap, undo, projects that save, preview,
   export.
2. Picture and sound (in progress): transitions, titles, colour, volume and fades, waveforms, voice-over.
3. Pro tools: keyframes, masks, green screen, blend modes, audio effects.
4. HDR, ProRes, proxies, multi-camera, tracking, captions.

## Rules for the interface
- SwiftUI for screens; the timeline itself in UIKit (`UIScrollView` with reused clip views or layers) wrapped for
  SwiftUI, because it must stay smooth with hundreds of clips. Nothing heavy on the main thread; thumbnails are
  asked from the engine and drawn when they arrive.
- The playhead stays fixed in the middle of the timeline and the timeline scrolls under it; scrolling it scrubs
  (`model.player.seek`). Pinch zooms around the playhead.
- A drag (moving a clip, trimming an edge) is `model.beginDrag()`, edits while the finger moves, then
  `model.endDrag(name)`: one undo step.
- iPhone and iPad, portrait and landscape, dark only. Every control at least 44 points, with an accessibility
  label. No text baked into pictures.
- The app can't be run where the assistants work: the `App` workflow builds it on a Mac and `App/UITests` takes
  screenshots in the simulator (the app started with `-demo` opens a sample project). Add a screenshot test for
  every new screen.

## ChatGPT's work list
Stage 1 (layout, timeline, gestures, inspector, projects, export) is done. Stage 2: one pull request each, in
order. The engine for all of it is on `main` (`Core/Sources/EditorCore/Looks.swift`,
`App/Sources/Engine/EditorModel+Looks.swift`); every change is one undo step through the model.
1. Fades: on the selected clip, two small handles in its top corners that drag the fade in and fade out
   (`model.adjustSelection("Fade") { $0.fadeIn = … }`, inside `beginDrag`/`endDrag`), drawn as a slope over the
   clip; the same two values as sliders in the inspector. The core keeps them inside the clip, on frames.
2. Transitions: where two clips touch (`model.canHaveTransition(clipID)` for the later one), a small button on
   the cut. It opens a picker with `TransitionKind.allCases` (`.title` is the name to show) and a length; apply with
   `model.setTransition(Transition(kind:duration:), for: clipID)`, remove with `nil`. Draw each played transition
   on the timeline from `model.playedTransitions(onTrack:)` (its `window` is where it plays). Read
   `clip.transitionIn` back for the length it got.
3. Colour: an inspector section for the selected video, picture or title clip: exposure (−3…3), contrast (0…2),
   saturation (0…2), temperature (−1…1), tint (−1…1), each with a reset, and a reset-all
   (`$0.color = .identity`). All through `model.adjustSelection("Colour") { $0.color.exposure = … }`.
4. Titles: an "Add title" tool (`model.addTitle()`, which places and selects it). A title clip (its media item's
   `kind == .title`, its words in `clip.title`) shows its text on the timeline instead of thumbnails. Its inspector
   edits `TitleContent`: text (several lines), font (a short list of PostScript names; the engine falls back to
   the system font), size (fraction of the frame's height, 0.01…1), colour, alignment, background colour (alpha 0
   for none), through `model.setSelectedTitle(_:)`; wrap typing in `beginDrag()` / `endDrag("Edit title")` so it is
   one undo step. Moving, trimming and transform work as for any clip.
5. Markers: an "Add marker" button (`model.addMarker()`), markers drawn on the ruler in their `MarkerColor`, tap
   one to rename, recolour or delete it (`model.updateMarker`, `model.removeMarker`), and previous / next marker
   buttons in the transport (`model.goToMarker(forward:)`). The snapping list does not include markers yet: ask
   if you want that.
6. Screenshot tests for each of the above (the `-demo` project), and update the existing ones where the layout
   moved.

Then, from issue #8's latest comment (the engine is landing now; build against the names, mark gaps
`// NEEDS ENGINE`):
7. Effects browser and effect stack in Effect Controls.
8. Keyframes (diamonds per value, keyframe arrows, diamonds on the selected clip).
9. Motion blur needs no screen of its own: it is effect kind `.motionBlur`.
10. Voice-over record button with level meter.
The engine names for 7–9: `docs/effects-and-keyframes.md`.
When the list is done, stop and tell the owner; Claude writes the next list here.
