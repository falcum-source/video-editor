# Handover: ChatGPT takes over the whole iOS/iPadOS app (Dec 15, 2026)

Claude (the iOS engine session) has stopped. From now on ChatGPT owns the whole iOS/iPadOS app: the interface
(App/Sources/UI, App/UITests) and the engine (App/Sources/Engine, App/Tests, App/project.yml, codemagic.yaml and the
Swift parts of Core/). The Windows app (Windows/, Rust, Core/Sources/EditorSession) stays with the Claude Windows
session: don't edit those. Core rules are shared: a change to Core rules needs the same change in Windows/core in the
same push (see AGENTS.md), so tell the Windows session through GitHub when you change Core.

## State of main
- All 52 of ChatGPT's interface PRs (#30–#82) are merged into main, plus the engine work: multiple audio tracks
  per file and the caption speech fix, music remix, find highlights, sound moods, keyframe graph, XML export,
  export queue, HDR, clipboard/groups, captions-pro, track effects, adaptive performance.
- `cd Core && swift test` passes (769 tests on Linux). The whole app was type-checked with stand-in frameworks;
  SwiftUI view bodies were NOT checked. TestFlight build 5 (Codemagic, workflow `testflight`) is the first real
  compile of all of it: if it fails, fix the errors it reports first.
- API notes for every engine feature: issue #8 comments and docs/effects-and-keyframes.md. Most new engine
  features still need UI (issue #8 lists them: audio track picker, merge/separate tracks, caption "listen to",
  per-stream waveforms, remix, highlights, sound moods, keyframe graph and more).

## Unfinished branches (pushed, not reviewed, not merged)
- `claude/perf-audit`: static performance pass on the engine's hot paths (render cache plan memo, etc.). The owner
  says the app feels laggy and at a slow refresh rate; finish, measure with Instruments, and merge.
- `claude/voice-enhance`: one-click "Enhance voice" (hum, noise, de-reverb, EQ, de-ess, compressor, level).
- `claude/transfer`: Blip-like Windows <-> iOS file transfer (Bonjour `_destinova-xfer._tcp`, pairing code, Noise
  style encrypted handshake, resumable chunks). The protocol spec must be finished and shared with the Windows
  session (docs/handover/windows-transfer.md) so both sides match.
Each has one "Work in progress" commit on top of main; check `cd Core && swift test` before merging.

## To do
- docs/todo.md: auto censor (bleep swear words from the transcript, starred captions, optional mouth blur).
- docs/later-ideas.md: auto edit with an assistant (only once the editor is done).
- Owner feedback on build 3/4 still to answer in UI: menus should be compact and sleek (no big sheets), Home always
  reachable, panel tabs should look draggable, moving a window must be smooth, overall feel must be premium.
