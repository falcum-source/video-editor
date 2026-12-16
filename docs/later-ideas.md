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

## Depth scanning and depth of field on iPhone, iPad and Windows

Let the editor scan a shot for depth, tap a subject to focus and adjust how much nearer and farther objects blur.
Keep edges stable as the subject or camera moves. Allow focus changes over time.

Keep scanning as lightweight as possible on both platforms. When work starts, coordinate the effect parameters
and depth map format on issue #8. Try embedded camera depth first. For ordinary footage, test low-resolution
depth estimation on sampled frames and reuse the result between frames where motion allows. Invalidate at cuts.
Cache maps within a memory budget, pause analysis when playback needs the resources and do no scanning for
clips without the effect. Compare dropped frames, memory, battery and export quality against the same shot
without the effect before choosing defaults.

Once approved, a first experiment could check the imported original for HEIF/JPEG auxiliary depth
or disparity, or a Cinematic video disparity track. A Photos edit or transcode can discard this data. A
subject mask supports simple background blur but cannot tell how far away objects are. Test ordinary footage
separately, without model downloads or running inference during playback.

Try a small rolling cache. At 256 × 144, a 16-bit map takes 72 KiB before padding, about 21 MiB per minute
at five samples per second. Keep the source timestamps and orientation with the maps. Test focus changes,
edge flicker and blur near cuts on rotated, variable-rate, reversed and HDR clips. Compare preview and export
on both platforms before settling on a shared format or sample rate.
