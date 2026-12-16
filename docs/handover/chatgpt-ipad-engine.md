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
- Dec 16: commit 62c4c86c changed `Core/` (switched-off clips in `playedTransitions`, `expandedTracks`,
  `transcribedClips`) and 4cfbc2a changed `.github/workflows/checks.yml`. Both were fine, and Claude made the same
  Core change in the Windows rules (c8d85d7), but next time ask with `NEEDS CORE` / at the top of the pull request
  instead: a Core change without the Windows copy breaks the Windows check.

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

## New track setting: sync lock
`Track.syncLocked` (off by default; written to the file only when on) is in `Core/` and on Windows. When it is
on, a ripple edit on other tracks (ripple insert, ripple delete, extract, ripple trim, a speed change that
ripples) moves that track's later clips by the same amount, as Premiere's sync lock does. A locked track never
moves. If a clip on a sync-locked track sits across the stretch being closed, the edit is refused with
`EditError.syncLockedClipInTheWay` ("A clip on a sync-locked track is in the way."). The engine needs nothing
new for it (the rules are in `Project.rippleShift`). Interface side: a sync-lock toggle on each track header
(Windows uses the `refresh-cw` icon, between lock and hide/mute), and a message for the new error.

## iPad grading status
Tone, creative adjustments, vignette and the six section switches are implemented in the inspector and
renderer. Preview and export use `grade.active` and follow the [drawing order](../effects-and-keyframes.md#looks-luts)
described above the LUT reference. The simulator pixel tests and device HDR comparison still need verification.

## Animated colour
The iOS controls, value and speed graphs, preview and export now use all 16 `ColorParameter` cases.
Basic presets and resets preserve grading animation and the LUT. Auto keys an animated exposure at
the measured frame. Section resets clear only that section’s keys. Trimmed archives shift source-time
animation and censor intervals with the media. Run the encoded frame comparison and UI tests on a Mac.

## Waiting in `Core/` for the iPad engine: Lumetri's Auto
`Core/Sources/EditorCore/AutoTone.swift`: an Auto button in the Basic correction measures the frame at the playhead
(the clip's own picture, no colour) with `FrameColorStats.measure` (a few hundred pixels are enough, e.g. the
256-wide scope frame), then applies `Project.applyAutoTone(AutoTone.suggest(stats), to:at:)` through the model, one undo
step. The Windows app does exactly this (its Color panel's Auto button).

## Mixer automation: an engine job waiting for you
The rules now keep **fader and pan automation** (written by the Windows mixer's Write, Touch and Latch modes, and
to be written by the iPad's later). The iPad engine doesn't play it yet: until it does, an automated project
sounds at the faders' fixed values on the iPad.

Where the data is (all in `Core/Sources/EditorCore/MixRouting.swift`, timeline times, linear easing):
- `TrackMix.volumeKeyframes` / `panKeyframes`, `Submix.volumeKeyframes` / `panKeyframes`, and
  `MixRouting.masterVolumeKeyframes`. Volume values are linear gains (0…4, like the faders), pan −1…1.
- `Project.mixPaths(for:)` already puts them on each `MixStage` as `gainKeyframes` and `panKeyframes`. When
  those are not empty they replace the stage's `gain` / `pan` over time. Pre-fader sends carry none.
- `MixPath.hasAutomation` says a path has any; `foldingGains()` never folds such a path.

What `AudioLaneProgram` / `AudioEffectsTap` must do:
1. `AudioPath` in `CompositionBuilder.swift`: a path with `hasAutomation` must go through the tap (like a path
   with effects), not be folded into the clips' volume ramps.
2. `AudioLaneProgram.Stage`: take the stage's `gainKeyframes` and `panKeyframes` as well as `gain` and `pan`.
3. In the tap, per stage, after its effects: for each block, the gain and pan at the block's timeline time from
   the keyframes (`Keyframe.value(_:at:fallback:)`, fallback the static value), ramped across the block so a
   moving fader doesn't step (the Windows app takes the value per block of up to 256 frames the same way it does
   for strip effects; a linear ramp between the block's start and end values is better). The meters read after
   that, as now.
4. A test in `App/Tests` that a lane with a volume keyframe ramp from 1 to 0 gets quieter across the stretch.

The Windows app's lanes (`Windows/app/src/media/lanes.rs`) do the same and can be read as a reference.

## Waiting in `Core/` for the iPad engine: Lumetri curves and secondary
`Core/Sources/EditorCore/ColorGrade.swift` has four more curves: `hueVsHue`, `hueVsLuma` (`HueCurve`),
`lumaVsSaturation` and `saturationVsSaturation` (`LevelCurve`). The HSL secondary also has new fields:
`maskPreview` (colour on grey, colour on black, white on black), `blur` (soften the key in the picture), and
`contrast`, `temperature` and `tint` inside the range. Its eyedropper is `secondary.picked(from:)`. The compositor
should draw them as `ColorCurves.apply` and `HSLSecondary.apply` do (those are the reference, number for number). It
should blur the secondary's mask by `blur` × 2 % of the frame's height before mixing. The inspector needs the four
curve tabs, the preview picker, the blur slider, the three new sliders and the eyedropper. Old projects have none of
these and look the same.

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update each pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
