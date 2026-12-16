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

## Crop and clip appearance
Crop uses four animatable sides and a feather control in the effects stack. The renderer keeps the
cut area transparent. Check a keyframed wipe over a second layer on device. Timeline clips show names,
labels and dimmed disabled states. Clip actions include Rename, Label and Enable. Shift+E toggles a
single selection with its linked media. Disabled clips also stay out of speech preflight.

## Sync lock and split edits
The track header toggles sync lock independently of track lock. The editor explains when an overlapping
clip blocks a ripple edit. Use the J and L cut tool to trim picture or sound independently.
Check touch targets, undo and VoiceOver on an iPad.

## iPad grading status
Tone, creative adjustments, vignette and the six section switches are implemented in the inspector and
renderer. Preview and export use `grade.active` and follow the [drawing order](../effects-and-keyframes.md#looks-luts)
described above the LUT reference. The simulator pixel tests and device HDR comparison still need verification.

## Animated colour
The iOS controls, value and speed graphs, preview and export now use all 16 `ColorParameter` cases.
Basic presets and resets preserve grading animation and the LUT. Auto keys an animated exposure at
the measured frame. Section resets clear only that section’s keys. Trimmed archives shift source-time
animation and censor intervals with the media. Run the encoded frame comparison and UI tests on a Mac.

## Mixer automation
Arm Touch, start playback and drag a track or submix fader, pan control or the master fader.
Active preview taps read the new value once per audio buffer and smooth the change over up to 2 ms.
Releasing the control saves one undoable pass. Cancelling returns to the stored mix. Mute, solo and
pre-fader routing still apply. Export reads only committed automation.

A fader at zero can be monitored if its curve rises elsewhere. If it stays at zero for the entire
timeline, Core leaves that route out of the composition. Write one nonzero volume key while paused
before recording a live pass there. A pre-fader send can still be heard independently.
Verify playback latency and the encoded audio test on Apple hardware.

## Auto Tone
Basic Correction uses the selected clip’s ungraded frame and applies the six shared Auto Tone values
in one undo step. Animated parameters get a key at the measured frame. Auto Colour in the grading
tools still uses exposure and colour wheels. Verify both actions with a trimmed clip on device.

## Colour curves and secondary
The inspector and renderer now include Hue vs Hue, Hue vs Luma, Luma vs Saturation and Saturation
vs Saturation. The eyedropper samples a Rec. 709 thumbnail before secondary correction. The secondary
supports mask modes, spatial blur, temperature, tint and contrast. The inspection mask stays in editable projects.
Rendered copies omit the mask and keep the correction, including queued snapshots. Verify HDR output
on Apple hardware.

## Changes after the TestFlight upload from c54b4bec
- The grading inspector supports eight ordered HSL corrections. Each eyedropper sees preceding
  corrections without masks. Hide all masks is one edit. Exported movies and stills omit every mask.
- Export .cube saves a 33-point look at the playhead through Files. Check the imported look and
  animated intensity in another editor. A LUT cannot represent vignette, sharpen or spatial mask blur.
- Auto Reframe keeps scale by default. Its optional zoom uses measured face height and warns before
  replacing scale keys. Verify on a video where a face disappears behind an object.
- These changes still need an Apple build. The previous TestFlight upload does not contain them.

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update each pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
