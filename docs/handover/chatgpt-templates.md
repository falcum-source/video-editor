# Brief for ChatGPT: redesign the built-in motion templates

The owner asked (Dec 16, 2026) for ChatGPT to redesign the built-in templates (lower thirds, titles, social,
gaming, timers, badges and alerts, frames and screens, callouts) so they look professional: today they are plain
boxes and text. This brief makes the template files below ChatGPT's for this job only, until the owner says
"stop" or "Claude is back". Everything else in AGENTS.md still holds.

## Your files
- `Core/Sources/EditorCore/GraphicTemplateLibrary.swift`: the built-in templates (their shapes, colours, text
  styles, timing and title motion).
- `Core/Sources/EditorCore/GraphicTemplates.swift` and `GraphicTemplateLayout.swift`: only if a design needs
  something the template model can't say yet (keep old saved projects decoding: new fields get defaults with
  `decodeIfPresent`).
- `Core/Tests/EditorCoreTests/TemplateLibraryTests.swift`: update and add tests.
Nothing else. Claude copies the result into the Windows core (`Windows/core/src/templates.rs`) and keeps the
check that compares the two; don't edit `Windows/`.

## What good looks like
- Every template looks like something from a paid motion pack: a clear layout, deliberate spacing (use the
  safe area), two or three colours that work together, a strong type hierarchy (name bold, title lighter and
  smaller), accent bars or shapes that animate in a staggered order, and a matching way out.
- Each one stays customisable through its fields: texts, accent and second colour, font, boxes on/off, size,
  position, in/out speed. Defaults must look good with no edits, and still look good in 9:16 as well as 16:9.
- Animation uses the existing title motion styles and keyframed shapes; ease in and out, no linear moves.
  Lengths 3–6 s; timers and frames run to the end.
- Keep each template's id and category (projects refer to them); you may add new ones (give them new ids).
- Aim for about 30 templates in all, at least 3 per category, all distinct.

## Rules
- Work on a branch `chatgpt/templates-redesign` with one pull request to `main`. Say at the top of the pull
  request that it touches `Core/` under this brief.
- `cd Core && swift test` must pass. Describe every template in the pull request (one line each) so the owner
  can picture it; screenshots come from the app's checks once Claude has copied it to Windows.
- No third-party fonts or assets: system fonts only (the app falls back to the system font).
