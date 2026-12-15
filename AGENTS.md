# Video editor for iPhone and iPad

A multi-track video editor meant to replace LumaFusion. Native Swift, AVFoundation for playback and export, Metal
(through Core Image for now) for the picture. The owner is not a programmer: explain things to them in plain words.

Two AI assistants work on this repository: **Claude** and **ChatGPT**. They can't talk to each other; this file is
how they stay out of each other's way. Read all of it before changing anything.

## Layout
- `Core/` – Swift package `EditorCore`: the project model and every edit rule (cut, trim, split, move, ripple,
  speed, undo, the render plan). Plain Swift, Foundation only, no Apple frameworks, so it builds and is tested on
  Linux: `cd Core && swift test`.
- `App/` – the iPhone/iPad app. `App/project.yml` makes the Xcode project (xcodegen); the `.xcodeproj` is never
  committed. `App/Sources/Engine` turns a project into what AVFoundation plays (`CompositionBuilder`, `Compositor`);
  `App/Sources/UI` is the screens.
- `.github/workflows/` – the checks and builds.

## Who owns what
- **Claude**: `App/`, `.github/`, and the existing files in `Core/Sources/EditorCore` (`Time.swift`, `Model.swift`,
  `Edits.swift`, `History.swift`, `RenderPlan.swift`). Claude pushes to `main`.
- **ChatGPT**: new files in `Core/` for the features in its work list below, with their tests, and reviewing.
  ChatGPT never pushes to `main`: it works on a branch named `chatgpt/<topic>` and opens a pull request to `main`.
  The owner asks Claude to check and merge it.
- Need a change in a file the other one owns? Keep it as small as possible, put it in its own commit, and say so at
  the top of the pull request. Never reformat, rename or reorganise the other's files.
- One pull request per feature, small enough to read in ten minutes.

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
- Comments say why, in plain words, where it isn't obvious. No comments that repeat the code.
- Nothing in commits, code or pull requests about which AI model wrote it.

## The plan
1. Core editor (in progress, Claude): tracks, cut, trim, split, move, snap, undo, projects that save, preview,
   export.
2. Picture and sound: transitions, titles, colour, volume and fades, waveforms, voice-over.
3. Pro tools: keyframes, masks, green screen, blend modes, audio effects.
4. HDR, ProRes, proxies, multi-camera, tracking, captions.

## ChatGPT's work list
Do them in order, one pull request each. Each is a new file in `Core/Sources/EditorCore` with a new test file, and
touches no existing file.
1. `Keyframes.swift` – a value that changes over time, for stage 3: `Keyframed<Value>` holding keyframes at `Time`s
   (kept sorted, one per time), each with an interpolation to the next (hold, linear, ease in, ease out, ease
   in-out, and a cubic Bézier with two control points). `value(at:)` before the first key gives the first value,
   after the last the last. Values: `Double`, and a protocol so `ClipTransform`-like types can be added later.
   Adding, moving and removing keys; shifting and scaling all keys (for when a clip is trimmed or its speed
   changes); splitting at a time so both halves look the same as before (for when a clip is cut).
2. `Waveform.swift` – for drawing sound on the timeline, stage 2: from a stream of PCM samples (`[Float]`, any
   channel count, fed in chunks), build min/max peaks at a base resolution and a pyramid of halved levels, so any
   zoom level reads at most a few thousand values. `Codable` in a compact binary form, since it is cached on disk.
   No AVFoundation: the app feeds it the samples.
3. `Markers.swift` – named, coloured markers at timeline times, kept sorted, with next/previous from a time, and
   moved along by ripple edits when asked.
4. Review: read `Core/Sources/EditorCore/Edits.swift` and its tests and look for edits that could leave a project
   unsound or lose the user's work. Report each as a failing test in a pull request; fix only what is in your own
   files.

When the list is done, stop and tell the owner; Claude writes the next list here.
