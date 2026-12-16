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

## New audio effect: stereo width
`AudioEffectKind.stereoWidth` (one setting, `width`, 0…2, default 1) is in `Core/` and on Windows. The iPad's
`AudioEffectUnits.swift` has a first `StereoWidthProcessor` (mid/side on the first two channels, nothing for mono
sound); check that it plays in the preview and the export, and that the effect shows in the audio effect stack.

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

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update each pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
