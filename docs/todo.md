# To do (engine)

Features the owner asked for that are queued for the next free helper. Unlike docs/later-ideas.md, these may be
started any time.

## Auto censor (owner, Dec 15, 2026)

Automatically censor swearing (and optionally other words) in a clip or the whole sequence:
- Find the words from the transcript's word timings (reuse Transcript.swift and the profanity lists in
  CaptionRules.swift / CaptionTracks.swift, several languages, with a user word list to add or allow words).
- Per word, choose: bleep (tone, pitch and level adjustable), mute, reverse, or a sound of the user's choice, with
  short fades so there are no clicks. Applied to the voice stream only when a file has several sound tracks.
- Captions show the word starred out (f***) or hidden, in step with the audio.
- Optional mouth blur: blur the speaker's mouth (Vision face landmarks) for the length of the word.
- Review list before applying (play each hit, skip it), one undo step, and it updates when the transcript changes.
- Engine API plus actions (for example `audio.autoCensor`), docs section, Core tests.
