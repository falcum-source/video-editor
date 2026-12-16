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

## iPad grading status
Tone, creative adjustments, vignette and the six section switches are implemented in the inspector and
renderer. Preview and export use `grade.active` and follow the [drawing order](../effects-and-keyframes.md#looks-luts)
described above the LUT reference. The simulator pixel tests and device HDR comparison still need verification.

## Animated colour
The iOS controls, value and speed graphs, preview and export now use all 16 `ColorParameter` cases.
Basic presets and resets preserve grading animation and the LUT. Auto keys an animated exposure at
the measured frame. Section resets clear only that section’s keys. Trimmed archives shift source-time
animation and censor intervals with the media. Run the encoded frame comparison and UI tests on a Mac.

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
