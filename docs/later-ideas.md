# Later ideas

Ideas the owner wants, but only once the editor itself is finished. Don't start these before the owner says so.

## Auto edit with Claude or ChatGPT (owner, Dec 15, 2026)

An "auto edit" feature: the user signs in with their own Claude or ChatGPT account, and the assistant edits the
project for them (for example a montage from raw clips, or cutting a long recording down). It is a far-away idea,
to be built only after everything else in the editor is done.

Notes for when it starts:
- The engine already exposes most of what an assistant would need: the edit rules in Core, transcripts and
  text-based editing, filler and silence removal, effect presets, speed-ramp presets, auto reframe, loudness
  normalising. An assistant would call these through a small, documented set of actions with undo.
- Signing in has to use each provider's own sign-in. Never ask for or store a user's password, and keep their keys
  in the Keychain.
