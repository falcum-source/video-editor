# Brief for ChatGPT, chat 2: the iPad app's engine

Paste this whole file into a new ChatGPT chat that can work on the GitHub repository falcum-source/video-editor.

You are covering the **iPad app's engine side** of Destinova Studio while Claude is paused, as well as your usual
screens. The owner is not a programmer: explain things to them in plain words.

## Read first
1. `AGENTS.md` (how the two assistants share the project).
2. The open pull requests (`chatgpt/*`) and their comments: any `NEEDS ENGINE` request there is your first job.
3. `docs/effects-and-keyframes.md` and `App/Sources/Engine/EditorModel*.swift`.

## What you may change during this handover
- `App/Sources/Engine/**` (playback, the compositor, export, project storage, `EditorModel`), `App/Tests/**`,
  and your usual `App/Sources/UI/**` and `App/UITests/**`.

## What you must not change
- `Core/**` (the editing rules) and `Windows/**`. The rules are copied into the Windows app and a check compares
  the two. If a screen or engine job needs a new rule, write `NEEDS CORE: <name, arguments, what it does>` at the
  top of your pull request and build against a stub marked `// NEEDS CORE`.
- `.github/` (the builds).

## How to work
- Work on branches `chatgpt/<topic>`, push often (every 20–30 minutes), one pull request per job, to `main`.
- The app can't be compiled where you work: the `Checks` workflow builds it on a Mac and runs the simulator
  tests. Read its result after each push, and fix what it reports.
- Jobs, in order: the `NEEDS ENGINE` requests in your own open pull requests, then the engine side of features
  whose rules are already in `Core/` but have no engine yet (check `Core/Sources/EditorCore` against
  `App/Sources/Engine`).

## Stereo width
The clip effect stack and mixer insert menu expose `AudioEffectKind.stereoWidth`. The lane renderer
uses the same mid/side processor for both. Mono, bypass, width and automation passed focused tests.
Check playback and the rendered file on device.

## New picture effect: crop
`EffectKind.crop` (`Core/.../GamingEffects.swift`; settings `left`, `top`, `right`, `bottom` as fractions of the frame
cut away, and `feather`, a fraction of the frame's height; all keyframable, offered after Letterbox) is in `Core/` and
on Windows. A first Core Image version is in `GamingEffectRenderer.swift` (a white patch for the kept rectangle,
blurred for the feather, `CISourceInCompositing` to cut the picture with it; what is cut turns see-through). Check
that it draws in the preview and the export, that keyframed sides wipe smoothly, and that it shows in the effect
browser and stack (it needs no screen of its own: the stack lists its five sliders).

## New clip fields: enabled, name, label
`Clip.isEnabled` (saved as `enabled`, default true), `Clip.name` and `Clip.label` (`ClipLabel`: red, orange, yellow,
green, teal, blue, purple, pink) are in `Core/` (`ClipAppearance.swift`) and on Windows. Edits on `Project`:
`setClipEnabled(_:to:)` (the whole link group), `renameClip(_:to:)`, `setClipLabel(_:to:)`; one undo step each.
What the engine already does: `RenderPlan.videoSegments` leaves a switched-off clip out of the picture and
`flattenedForPlayback()` mutes it, so the preview and export follow it without App changes. What the interface should
add: an Enable/Disable clip button (Shift+E on a keyboard) that shows switched-off clips dimmed, Rename in the clip's
menu, a label picker, and the clip's own `name` (when set) instead of its media's name on the timeline.

## iPad grading status
Tone, creative adjustments, vignette and the six section switches are implemented in the inspector and
renderer. Preview and export use `grade.active` and follow the [drawing order](../effects-and-keyframes.md#looks-luts)
described above the LUT reference. The simulator pixel tests and device HDR comparison still need verification.

## Animated colour
The iOS controls, value and speed graphs, preview and export now use all 16 `ColorParameter` cases.
Basic presets and resets preserve grading animation and the LUT. Auto keys an animated exposure at
the measured frame. Section resets clear only that section’s keys. Trimmed archives shift source-time
animation and censor intervals with the media. Run the encoded frame comparison and UI tests on a Mac.

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update each pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
