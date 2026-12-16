# Speaker grouping benchmark

For a private on-device baseline, follow the [iPhone and iPad checks](DeviceChecks.md).

Requires Bash and Swift 6 on macOS or Linux. Use a local copy of the
[Free Spoken Digit Dataset](https://github.com/Jakobovski/free-spoken-digit-dataset/tree/26eb9aaf76e81b692f806f9140c2d2777410d7a1)
by Jakobovski and contributors (CC BY-SA 4.0), pinned to that revision.
Keep the audio outside the repository. The tool reads WAVs locally, makes mixtures in memory
and compiles a temporary executable outside the app. It downloads and uploads nothing.

Run from the repository root with the folder containing `0_george_0.wav`.

```bash
tool=App/Tools/SpeakerEvaluation/run.sh
audio=/path/to/free-spoken-digit-dataset/recordings
"$tool" "$audio"                 # current working tree, development only
"$tool" "$audio" all 6bf8d3a     # reference revision, requires local Git history
"$tool" "$audio" all             # final comparison after freezing the change
```

The second argument accepts `dev`, `held` or `all`. Keep the held-out speakers out of tuning.
The optional third argument selects a trusted local revision of the grouping code.

| Split | Speakers | Takes |
| --- | --- | --- |
| dev | george, jackson, lucas | 0–24 |
| held | nicolas, theo, yweweler | 25–49 |

Each split runs five batches of five takes per digit, using 750 unique recordings.
Each speaker appears solo and in two pairs per batch. Clean trials alternate five-word turns.
Extra trials interleave five two-voice mixtures per ten clean words. Mixtures use the centered
common duration and equal or alternating 2:1 RMS levels. All audio is resampled from 8 to 48 kHz.

- **Separated** counts pair trials where different labels have different strict majority speakers.
- **Purity** sums each label’s majority count per clean trial over all labeled clean words.
  Check **coverage** too. A few confident labels can give high purity while missing most words.
  **Measured** includes usable readings that grouping left unlabeled.
- **Equal** and **unequal** count mixed windows assigned a label. **Solo splits** counts
  single-speaker trials assigned multiple labels. Lower is better for all three.

This exercises `SpeakerReading.measure`, `dominant` and `labels` on isolated digits with exact
boundaries. It cannot establish conversational accuracy or test recognition, microphone routing
or device performance. Trials reuse six speakers and are correlated. The splits are fixed for
this benchmark and were chosen independently of earlier reports that omitted take IDs.

## Simulated isolated microphones

Run `MIC_TEST=1 App/Tools/SpeakerEvaluation/run.sh /path/to/recordings all` from the repository
root with a revision containing SpeakerCapture and microphone grouping. This uses the same
speakers and windows, one fixed input per speaker, and a 5 ms delayed copy at 6% amplitude
on the other microphone. Each direct signal is normalized to 0.04 RMS before applying the
second voice's relative gain. Samples are limited to ±1. The capture code gets both streams
and a new recording ID for each pair. A solo trial puts the same speaker on the first input
for the whole recording, with only bleed on the second.

This is an idealized test of stream isolation and grouping. Isolation supplies extra
information about who is talking. It does not show the app can distinguish those same
people in a mixed recording, with a shared microphone, or in a real room with echoes.

## Quiet competing voice

Use `MIC_TEST=quiet` to put a different voice on the second mic during overlaps, without
simulated bleed. Its RMS is 6% of the lead in one trial and alternates between 3% and 12%
in another. Clean turns still use one fixed input per speaker. Only this mode’s `all` run
adds extraA (development speakers, takes 25–49) and extraB (held-out speakers, takes 0–24).

```bash
MIC_TEST=quiet "$tool" "$audio" all 046ca74    # before the microphone envelope check
MIC_TEST=quiet "$tool" "$audio" all 320bf9b    # with the check
```

| Overlapping windows assigned a speaker | Dev | Held | Extra A | Extra B | Total |
|---|---:|---:|---:|---:|---:|
| Before | 442 | 422 | 284 | 298 | 1,446 / 6,000 |
| With the check | 130 | 139 | 65 | 138 | 472 / 6,000 |

Clean coverage and speaker separation were unchanged in each batch. These trials simulate
isolated microphones. Room noise, echoes and voices mixed onto one track need separate checks.

## Low recording levels

Set `MIC_LEVEL=low` with either microphone mode to reduce the direct signal to 0.002 RMS
(about −54 dBFS) before applying the same relative gains and delays. For example, run
these commands with the variables above. Omit the revision to evaluate the working tree.

```bash
MIC_LEVEL=low MIC_TEST=1 "$tool" "$audio" all 630e949
MIC_LEVEL=low MIC_TEST=quiet "$tool" "$audio" all 630e949
```

At that level the previous detector assigned no labels. With the isolated microphone
retry, the delayed bleed test labeled 308/1,500 clean development windows and 438/1,500
held-out windows. Each label belonged to one reference speaker in these trials.
None of the 3,000 comparable-level overlap windows received a label. A much quieter
second speaker remains harder to distinguish from bleed. In the independent voice
test the retry labeled 24/6,000 overlaps across the four batches. At the original
0.04 RMS, both microphone tests gave the same results as before.

A separate experiment lowered both pitch and overlap thresholds on shared recordings.
That increased overlap assignments from 1 to 14 of 194 at 0.25× gain in the
[meeting check](../MeetingEvaluation/README.md), so the shared recording thresholds
remain unchanged. Low-level readings need repeated evidence from two distinct inputs.
These simulations use known word boundaries and cannot measure speech recognition
on a quiet recording.

## Distinguishing delayed copies from similar voices

For words up to two seconds, compare the lower speech band of the two inputs at
several delays. If the quieter signal has enough energy there but never matches,
leave the word for review. This only vetoes readings on separate inputs.

```bash
for revision in 474d9f4c HEAD; do
    MIC_TEST=quiet "$tool" "$audio" all "$revision"
    MIC_TEST=quiet MIC_LEVEL=low "$tool" "$audio" all "$revision"
    MIC_TEST=1 "$tool" "$audio" all "$revision"
done
```

| Overlap labels in 6,000 simulated windows | Before | With delay check | Clean labels in 6,000, both |
|---|---:|---:|---:|
| 0.04 direct RMS | 472 | 14 | 1,380 |
| 0.002 direct RMS | 24 | 0 | 1,276 |

At 0.04 RMS the held-out overlap count fell from 139 to 3 out of 1,500.
The separate 5 ms bleed check kept 779 clean labels in 3,000 windows and
zero labels on equal or 2:1 overlaps. Most clean words still went unassigned.
Brief interjections or a second voice buried under a delayed copy may escape
the check. Use Transcript → Speakers to listen before confirming a group.

### Where clean words drop out

At revision `a79aac8d`, a local trace of `MIC_TEST=quiet` at 0.04 RMS gave
the following first failing checks. Count each direct input once in the clean
trial only. Exclude solo trials, silent competitors and copies reused as context
in overlap trials. The 6,000 opportunities include repeated recordings.

| First outcome | Windows |
|---|---:|
| Fewer than three pitched frames | 864 |
| Pitch-strength-weighted energy below 80% | 3,014 |
| Middle half of pitches spans at least three semitones | 544 |
| Simultaneous pitches detected | 18 |
| Measured but left unassigned by grouping | 180 |
| Assigned a speaker | 1,380 |

To check the last two rows, sum the four `measured` numerators and subtract
the four `coverage` numerators. For a full breakdown, count the first failed
guard in `SpeakerReading.measure` on the direct channel of those clean trials.
Relaxing the energy gate also admitted overlapping speech during quick handoffs,
even with a second measurement shifted by 15 ms. Keep a separate interruption
test whenever evaluating a change to that gate.

## Stereo pair versus mono downmix

Use `MIC_TEST=stereo` to compare two ways to analyze the same signals. Run both commands
with the local recordings path defined above. The second pins the analysis code used below.

```bash
MIC_TEST=stereo "$tool" "$audio" dev
MIC_TEST=stereo "$tool" "$audio" all 445d8034
```

Each person has a fixed channel. Both channels use the isolated microphone setup above,
including the 5 ms delay and clipping to ±1. The test repeats the comparison at 6% and 20%
bleed by amplitude. The mono route sends the arithmetic mean of the two clipped signals
to `SpeakerReading.measure`. The split route sends each channel to `SpeakerCapture` with
a distinct input number. As in the app’s stereo mode, a reading needs evidence from a
second input before it can seed a group. Both routes use the same grouping and scoring.

Results at 0.04 direct RMS with Swift 6.2.3 on Linux. Each cell lists development / held-out
counts, with the denominator in the column heading applying to each split separately.

| Bleed | Route | Pairs separated (15) | Clean words labeled (1,500) | Overlaps labeled (1,500) | Solo splits (15) |
| --- | --- | ---: | ---: | ---: | ---: |
| 6% | Mono | 7 / 1 | 330 / 42 | 6 / 1 | 0 / 1 |
| 6% | Split | 9 / 13 | 314 / 392 | 0 / 0 | 0 / 0 |
| 20% | Mono | 7 / 0 | 281 / 0 | 2 / 0 | 0 / 0 |
| 20% | Split | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |

At 6% bleed the split route reached 100% purity among labeled clean words, with 21%
development coverage, 26% held-out coverage and no solo splits. At 20% bleed the direct signal leads
by about 14 dB, short of the capture check’s 18 dB requirement. The split route rejected
every clean word, so its zero overlap assignments there give no evidence of useful separation.

These synthetic pairs assume one microphone per speaker and exact digit boundaries. They
cannot validate stereo file decoding, automatic channel selection, conventional left/right
stereo mixes or conversational speech. Audio stays in memory and no stereo files are written.
