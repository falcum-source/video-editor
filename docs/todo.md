# Engine work and verification

## Auto censor (owner request, Dec 15, 2026)

**Implemented for iPhone and iPad. Device verification is still open.**

Transcribe first, then open **Transcript → Auto censor** or run `audio.autoCensor`.
See [Auto censor in the engine reference](effects-and-keyframes.md#auto-censor).

- [x] Review the sequence or selected sound clip using transcript word timings, seven languages’ word lists,
  extra words and exceptions. Play a match on the current timeline or skip it.
- [x] Choose Bleep, Mute, Reverse or Project sound per word. Adjust bleep pitch and level.
  The audio tap fades each edge over 3 ms. Multi-stream files use confirmed microphones when available, otherwise likely voice tracks. Unknown layouts are skipped.
- [x] Mask matching timed captions with stars, keeping the first letter or hiding every letter.
  Optional mouth blur uses Vision lip landmarks on linked video. Multiple faces or no usable path stop the edit.
- [x] Apply reviewed changes in one undo step. Transcript changes refresh the review.
  Existing audio edits stay until explicitly replaced or removed.

`Project.censorHits` and `Project.previousCensors` populate the review. `EditorModel.autoCensor` prepares
replacement samples and blur masks, then calls `Project.autoCensor`. `Clip.censors` stores source times and
stream numbers. `AutoCensorTests` covers the Core rules. `StreamCensorTests` covers iOS stream changes,
and `TranscriptPanelTests` checks that the review opens.

After reversing a censored clip, wait for the reversed copy to finish before checking mouth coverage
frame by frame. The temporary preview holds pictures for several frames. Reverse and Freeze realign
recent mouth scans while the project is open, provided the source recording and mask are unchanged.
The editor remembers up to 128 scans and 4,096 sampled positions. The new keys save with the project.

After reopening, or with edited or copied masks, reversing can put the blur one picture out of step.
Select the treatment again in Auto censor, enable **Blur mouth** and apply. A single exact match from
the rescan is updated in place. Changed or ambiguous masks stay in place, so check for an extra mask.
Inspect frozen frames separately and adjust their masks manually if needed. Reverse audio may play
forwards. Choose Mute or Bleep for privacy.

### Remaining checks

- [ ] On iPhone and iPad, compare playback and exported audio for all four treatments. Listen for clicks,
  missed syllables and uncensored speech after trimming, reversing, swapping, merging or separating tracks.
  Split a marked 400 ms word at 100 ms and again at 250 ms. Review all three pieces and compare with
  treating only the middle clip. Reopen a project that was reviewed before split fragments were included.
  Check that game audio stays unchanged. Reverse is recoverable, so use Mute or Bleep for privacy.
- [ ] Check caption timing and mouth coverage frame by frame on moving faces. Try a second face and
  missing landmarks. Verify that a failed or cancelled review leaves the timeline unchanged.
- [ ] Correct a transcript and review the new timing. Remove the old treatment only if intended, apply the
  new one and check Undo and Redo. Removing an audio edit leaves caption stars and blur masks in place.
  Adjust those manually if the word moved. Check skipped tracks and untranscribed speech before sharing.
