# Checking speaker labels on iPhone and iPad

Use a disposable project and two consenting adults reading neutral test phrases.
Keep the source, scratch projects and reference notes on the test device or a local
test machine. Avoid synced folders, cloud backups and real conversations. Use
anonymous speaker codes A and B. Share only aggregate counts, device class, OS,
build, language and test settings. Never attach recordings, names, text,
transcripts, screenshots or project archives to an issue. Delete the test material
when comparison is complete.

## Prepare the same material for both builds

1. Record two isolated, synchronized mono inputs in one file, one per person.
   Use similar voices where possible. Record a second set with different volunteers
   and new phrases for the final comparison. Reserve a fresh take of the first pair
   as a separate check. Decide the tests and acceptance criteria before listening
   to either reserved set.
2. Record four short blocks. Start with six clearly separated turns per person,
   at least five words per turn. Alternate rapidly for another six turns per person.
   Include six deliberate interruptions, then six full overlaps. Repeat one phrase
   in each voice. Finish with several seconds of room tone. Mark the speaker and
   start/end of each word and overlap in a private local reference before testing.
3. Keep an unchanged copy. If preparing variants locally, make separate files for
   each condition. Try a 6% copy delayed 5 ms on the opposite input, a second
   quieter echo, background noise, and a second speaker at 6% relative RMS during
   overlaps. Include a control with both speakers on one channel. Keep timing
   and direct levels fixed, avoid clipping, and record the exact gains and delays.
   Mark engineered mixtures separately from recordings made in a room.
4. For stereo testing use a separate file with one isolated input on each side.
   Also keep a normal stereo mix as a control. Never opt a normal mix into the
   separate-mic setting. Export and reuse the identical local fixtures for each
   build. No microphone or speech data belongs in the repository.

## Run one condition

- Use the same device, OS, speech language and device settings for both builds.
  Prepare an on-device language first. Disconnect networking, then open a new
  project. Import the original at its full length and normal speed, once. Avoid
  clips with stored transcripts. A rescan keeps earlier decisions and cannot
  measure fresh detection.
- In Auto captions select **Source → Detect speakers**, choose the on-device
  language and select both mono tracks under **Microphones**. For the isolated
  stereo fixture, select its one track and enable **One mic on each side**.
  Run **Detect & generate captions**. Detection uses local speech recognition.
  Stop if local recognition is unavailable. Do not switch to server recognition.
- Record elapsed time to the saved result and any cancellation, warning or missing
  words. In **Layout → Transcript → Speakers**, listen to passages including
  **Detected this session** and **Unlabelled**. Count source words, not captions
  or their repeated timeline appearances. Do this before changing any assignments.
  Use the saved words even if the app could not reliably separate voices.
- Repeat from a fresh project for each variant. Time at least three runs and report
  the median, noting the first run separately. Score the first completed run and
  record discrepancies across repeats. Never pool repeat runs as distinct speech.

## Compare results

Assign anonymous IDs to A and B by the best one-to-one mapping over clear solo
words in each recording. Count additional IDs as splits and a shared ID as a merge.
Keep the mapping fixed across that recording. If boundaries are ambiguous, record
the count separately and use the same exclusions for both builds.

| Per recording and condition | Counts to report |
| --- | --- |
| Recognition | Reference words, matched words, missing or incorrect words, insertions in room tone |
| Matched solo words | Correct ID, wrong ID, no label, and correct IDs divided by all matched solo words |
| Matched overlapping words | Any single-speaker label, no label, and the number of overlaps missed by recognition |
| Handoffs | Wrong or premature changes and labels extending into an interruption |
| Review | Splits, merges, elapsed time and any unexpected source or track changes |

Check results word by word. Reject a gain that trades clean labels for new wrong
IDs or newly labelled overlap words. Report changes separately for the reserved
speakers and reserved takes. A silence or missing word from recognition is never
a successful overlap rejection. Use the [portable benchmark](README.md) to check
grouping independently of device speech recognition.

After scoring, if **Name** is offered,
verify the recording, mic or stereo side, passage count and affected word count.
Saving a name must leave word membership unchanged. Correct one passage and
clear another. Repeat a clip and verify
that its source is counted once while timeline appearances increase. Cancel a
rescan, run a full rescan, then reopen. Manual assignments, clears, saved names
and track choices must survive. Session-only detection hints should disappear
on reopen.
