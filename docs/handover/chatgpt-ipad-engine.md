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

## Waiting in `Core/` for the iPad renderer
- **Lumetri tone, creative section, vignette and section switches** (`Core/Sources/EditorCore/LumetriTone.swift`,
  `ColorGrade.swift`). They're new fields on `clip.color.grade`: `tone` (highlights, shadows, whites, blacks),
  `creative` (vibrance, faded film, sharpen, shadow and highlight tints, tint balance), `vignette` (amount,
  midpoint, roundness, feather), and `off` (sections switched off). The compositor doesn't draw them yet. Draw
  `grade.active` (the grade with the switched-off sections reset), in this order: `tone.apply` first, then the match
  and the look, then `creative.apply`, curves, wheels, secondary, which is `ColorAdjustment.applyGrade`. Then do
  sharpen (`creative.sharpen`, on the picture) and the vignette last (`vignette.apply` with `vignette.strength` at
  each pixel; x and y are measured from the frame's centre, in frame widths and heights). These functions are the reference: a
  Core Image kernel should give the same numbers. All of them default to doing nothing, so old projects look the
  same.

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update each pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
