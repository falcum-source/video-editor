# Brief for ChatGPT, chat 1: the Windows app

Paste this whole file into a new ChatGPT chat that can work on the GitHub repository falcum-source/video-editor.

You are taking over the **Windows app** of Destinova Studio while Claude is paused. The owner is not a programmer:
explain things to them in plain words.

## Read first
1. `AGENTS.md` (how the two assistants share the project).
2. `Windows/HANDOVER.md` (where the Windows work stands, which branches are open, the next jobs).
3. `Windows/README.md`.

## What you may change during this handover
- `Windows/app/**` (the Windows app: screens in `src/ui/`, media, export, render, analysis, updater).
- `.github/workflows/windows*.yml`, but only to add steps. Keep `cancel-in-progress: false` (the owner never wants
  a build cancelled).

## What you must not change
- `Windows/core/**` and `Core/**` (the editing rules). They must stay exactly equal between the iPad and Windows,
  and a check compares them. If you need a rule, write `NEEDS CORE: <name, arguments, what it does>` at the top of
  your pull request and work around it in the app.
- `App/**` (the iPad app), except through your usual iPad pull requests in your other chat.

## How to work
- Start from the newest `claude/focused-hypatia-2pwj6m` branch (it has everything merged so far), or `main` if
  that branch is gone. Before starting, merge in any open `claude/win-*` branch that `Windows/HANDOVER.md` lists
  as finished.
- Work on a branch `chatgpt/win-<topic>`, push often (every 20–30 minutes), and open a pull request to `main`.
  One pull request per job.
- Before pushing: `cd Windows && cargo test -p destinova-studio`, `cargo clippy -p destinova-studio`, and
  `cargo check --target x86_64-pc-windows-msvc -p destinova-studio`. Take screenshots with
  `cargo run -p destinova-studio -- --demo --screenshot out.png --size 1920x1080` under Xvfb for any screen you change.
- The style is a compact desktop look like Premiere Pro (navy colours, light-blue accent); use `ui/theme.rs`,
  `ui/widgets.rs` and `ui/icons.rs`. Every change to the project goes through `Editor` (`src/editor.rs`) and is one
  undo step (`begin_drag` / `end_drag` around a drag).
- Jobs, in order: the unfinished jobs in `Windows/HANDOVER.md`'s branch table (Claude's sessions are paused too,
  so their jobs are yours; continue from each branch's newest commit, merged into yours): app icon and installer,
  multi-select, render cache, timeline speed, keyframe curves; then the "Next jobs" backlog. Skip the jobs that
  need `Windows/core` (`win-looks-core`, `win-core-edits`, `win-core-analysis`).

## When the owner says "stop" (or "Claude is back")
1. Commit and push what you have, even if it's unfinished (say so in the commit message).
2. Update your pull request's description: what is done, what is half done, and what you would do next.
3. Reply to the owner with the branch and pull-request links, then stop working.
