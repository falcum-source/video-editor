# Speaker grouping in meetings

This optional command-line check runs the app’s single-stream acoustic grouping code
on 14 short mono meeting recordings. It requires Bash, Swift 6, FFmpeg and shasum on
macOS or Linux. It uses no app target or extra Swift package. The tool reads files
locally, downloads and uploads nothing, and removes its temporary executable and PCM.

Use the [debug fixtures from pyannote.audio](https://github.com/pyannote/pyannote-audio/tree/1a22b0236c52fd3e20d41315e7b340cf5c623a52/tests/data)
(CNRS, MIT repository). Speaker IDs correspond to the [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/)
(J. Carletta and colleagues, CC BY 4.0). The fixture directory does not specify the
original meeting offsets. Keep the recordings and annotations outside this repository.
The script checks their combined SHA-256 before decoding.

From the repository root, use a local checkout or fetch the pinned archive separately.

```bash
fixtures=$(mktemp -d)
rev=1a22b0236c52fd3e20d41315e7b340cf5c623a52
curl -fsSL "https://codeload.github.com/pyannote/pyannote-audio/tar.gz/$rev" |
    tar -xz -C "$fixtures" "pyannote-audio-$rev/tests/data"
audio="$fixtures/pyannote-audio-$rev/tests/data"
tool=App/Tools/MeetingEvaluation/run.sh
"$tool" "$audio" 1aa9847   # optional trusted local Git revision
"$tool" "$audio"           # current working tree
```

Record the printed source hashes and FFmpeg version with results. Delete the
temporary fixture folder when finished.

## Reading the results

Each 30-second clip is scored separately. The input is resampled from 16 to 48 kHz.
The reference annotations give speaking turns. Cut at each start and end, skip silence
and intervals under the detector’s 120 ms minimum, then divide each interval into
equal slices near 320 ms. Group all measured slices in order, including overlapping
speech, with no supplied identities. Use only the reference timing to cut slices.
Reference identities remain hidden from the detector.

- **solo** counts single-speaker slices. **measured** counts usable solo readings.
  **labeled / solo** gives coverage. **labeledClips** counts clips with a solo assignment.
- **matched** is the largest possible number of correct solo assignments after matching
  anonymous labels one-to-one to actual speakers per clip. Read it alongside coverage.
  **majority** gives the count from guessing one speaker on the same assigned slices,
  choosing the most frequent reference speaker per clip with hindsight. This illustrates
  how one dominant voice can inflate the apparent success rate.
- **overlapLabeled / overlap** measures how often overlapping speech receives a label.
  Lower is better when the goal is to leave uncertain material for review.
- **clipped / samples** counts analyzed PCM samples forced into the range −1 to +1
  after applying gain. The 4× run can introduce hard clipping. It tests sensitivity
  to level and distortion together. It cannot detect clipping already in the source.

The 0.25× and 0.0625× gain runs simulate a quiet recording (about −12 and −24 dB).
They attenuate room noise and voices together, so they test level sensitivity at fixed
signal-to-noise ratio. Compare overlap labels as well as solo coverage. All timing and
gain probes reuse the same recordings. All splits are exploratory.
These slices use known turn boundaries and approximate word lengths. They do not measure
real word timing, speech recognition, diarization error rate, multitrack routing,
on-device speed or performance on an unseen population. Exact counts can change with
the resampler or compiler. Inspect per-clip rows before drawing conclusions from totals.

## Reusing corrected speaker numbers

```bash
CORRECTIONS=1 "$tool" "$audio" 0a1c81c1^  # before
CORRECTIONS=1 "$tool" "$audio" 0a1c81c1   # after
CORRECTIONS=12 "$tool" "$audio"          # vary where the corrections start
```

For each clip with at least two measurable speakers, supply the first one, two or
three usable solo readings per speaker, or as many as available. Simulate correct,
unnamed speaker numbers and check that grouping preserves them. Score the remaining
measurable readings only. **Correct** and **wrong** count reuse of supplied numbers
without remapping. **Anonymous** counts newly numbered solo readings. **OverlapLabeled**
counts any label on a measured overlap. Unassigned readings are left for review.

These counts pool the 200, 320 and 500 ms probes at original gain using one start and FFmpeg 7.1.5.

| Max examples per speaker | Remaining solo | Correct before → after | Wrong before → after | Anonymous | Overlap labeled out of 53 |
|---|---:|---:|---:|---:|---:|
| 1 | 292 | 31 → 10 | 60 → 18 | 8 | 25 → 15 |
| 2 | 248 | 15 → 6 | 14 → 0 | 8 | 7 → 2 |
| 3 | 216 | 7 → 7 | 10 → 0 | 4 | 5 → 2 |

With only one or two examples, the extra caution also costs correct labels.
All probes reuse the same recordings used during development. Twelve starts
rotate the choice of examples in the measured sequence, wrapping around without
changing playback order. These repeated trials are correlated. The check assumes
accurate corrections and cannot estimate accuracy for new speakers or recordings.

## Rescanning after extending a cut

```bash
RESCAN=1 "$tool" "$audio"
RESCAN=1 CORRECTIONS=12 "$tool" "$audio"
```

Scan the first 60% of measured observations, then the whole clip. Compare treating
the first scan's labels as corrections with requiring each new assignment to agree
when those guesses are withheld. Both passes preserve existing numbers. Score
only new assignments, excluding supplied examples and the first scan's labels.
Local review receipts now preserve pending guesses across reopening. Without
a matching receipt, saved labels remain visible but need confirmation.

At `9acf7bf3`, the same recordings and probes with 12 correlated starts gave these pooled counts.

| Max examples | Correct before → after | Wrong before → after | Anonymous before → after | Overlap labeled before → after |
|---|---:|---:|---:|---:|
| 0 | 0 → 0 | 0 → 0 | 372 → 312 | 132 → 120 |
| 1 | 89 → 88 | 162 → 125 | 5 → 5 | 114 → 88 |
| 2 | 46 → 46 | 15 → 0 | 0 → 0 | 42 → 24 |
| 3 | 54 → 54 | 15 → 0 | 0 → 0 | 24 → 24 |

Without corrections all numbers are anonymous and the 12 starts repeat identical
observations. Fewer assignments leave more words for review. One example per
speaker still produces many mistakes.

## One correction between two different speakers

Beyond either neighboring correction, a lone example now requires a pitch match
within 1.5 semitones. Compare `CORRECTIONS=12` and `RESCAN=1 CORRECTIONS=12`
against revision `9acf7bf3`. With one example per speaker, wrong assignments fell
from 256 to 224 on first scans and from 125 to 107 on guarded rescans. Correct
counts stayed at 141 and 88. Overlap labels fell from 149 to 131 and 88 to 74.
Only two meetings (`tst00` and `trn00`) improved. These correlated probes do
not establish accuracy on new recordings.

## Corrections at the start or end of a conversation

On a single mix, when a speaker has just one example at either end of
the corrected voices, extending that number across another corrected voice
requires a pitch match within 1.5 semitones of the example. A broader match
to the group alone stays unlabelled. Existing assignments are never removed.

```bash
BOUNDARY=1 "$tool" "$audio" 7c193c3a
BOUNDARY=1 "$tool" "$audio"
```

Use trn00–05 for development and the remaining eight clips for validation.
They have disjoint annotated speakers. No variant was selected on the
validation split for this change, but earlier experiments used the same files.
Try nonoverlapping windows of 170, 200, 260, 320, 410 and 500 ms, shifting
their start by 0, 17, 43 and 79 percent of a window. Keep measurable windows
touching speech, with at least two speakers providing solo examples per trial.
Rotate one correction per voice through eight starts, wrapping shorter lists
and preserving playback order. Exclude supplied examples from scoring.

| Split | Solo probes | Correct reuse | Wrong reuse | Anonymous solo | Multiple voices, any label |
|---|---:|---:|---:|---:|---:|
| Development | 6,688 | 172 → 166 | 769 → 551 | 192 | 152 → 128 of 1,008 |
| Validation | 11,160 | 602 → 584 | 547 → 447 | 645 | 630 → 614 of 3,912 |

Multiple voices include both handoffs and simultaneous speech. On validation,
correct reuse among numbered matches rose from 52.4% to 56.6%, with 18 fewer
correct matches. These short clips, reused windows and simulated corrections
do not measure long-session accuracy. Review the remaining guesses by ear.

On the original turn-based `CORRECTIONS=12` check with one example per voice,
wrong matches fell from 224 to 167 with 141 correct retained. Adding
`RESCAN=1` gave 107 → 85 wrong with 88 correct retained in the guarded pass.

## Fixed windows and microphone interference

```bash
reports=$(mktemp -d)
FIXED=1 "$tool" "$audio" 'a79aac8d^' > "$reports/before.txt"
FIXED=1 "$tool" "$audio" a79aac8d > "$reports/after.txt"
diff -u <(grep -E '^(dev|trn|tst|total|pair)' "$reports/before.txt") <(grep -E '^(dev|trn|tst|total|pair)' "$reports/after.txt")
```

Run this mode separately from corrections and rescans. The same 14 recordings
are reused across probes. They are mono and include repeated speakers.
Numbers below use Swift 6.2.3 and FFmpeg 7.1.5.

**Real mono speech.** Score complete, nonoverlapping windows starting at zero.
Group all usable measurements before consulting the annotations for scoring.
A window touching only one voice is solo, even if partly silent. Any simultaneous
speech counts as overlap. Multiple speakers without overlap count as a handoff.
Silence means no annotated speech. Fractions count labels over all windows in
each category, including those without a usable reading.

| ms | Solo labels | Solo readings | Matched | Majority | Overlap labels | Overlap readings | Handoff labels | Silence labels |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 320 | 25/599 | 141 | 22 | 21 | 11/230 | 29 | 0/5 | 0/468 |
| 200 | 56/959 | 229 | 42 | 47 | 22/353 | 55 | 0/4 | 0/784 |
| 500 | 6/371 | 85 | 4 | 3 | 1/168 | 26 | 0/6 | 0/295 |

Both revisions gave identical mono results. Only three recordings received solo
labels at 320 ms. Two of them account for ten of the eleven overlap labels.
At 200 ms the best anonymous mapping trails the majority guess. The readings
are sparse and these timings do not model a recognizer's word boundaries.

**Simulated second microphone.** Fractions count accepted primary microphone
readings before speaker grouping. Use windows fully inside one solo turn.
Clean pairs the window with silence. Delay pairs it with a copy attenuated by
24 dB and delayed 20 ms with zero padding. For the three interference tests
both windows must have usable pitch. Scale the second to 24 dB below the first
in RMS. Different pairs distinct reference speakers from different clips.
Similar pitch also requires pitches within two semitones. Same voice uses two
different excerpts of one speaker from one clip separated by at least a window.
That is a test of unrelated sound passing as a copy, not a speaker identity error.

For each column separately, in clip and time order, take the first eligible
unused partner and test both directions. Windows are used at most once per
pairing scheme. The directions and columns are correlated. Compare only if
the detector producing the candidate pool is unchanged.

| ms | Clean | Delay | Different | Similar pitch | Same voice |
|---:|---:|---:|---:|---:|---:|
| 320 | 147/531 | 96/531 | 24→2 /138 | 22→1 /128 | 20→10 /118 |
| 200 | 238/890 | 134/890 | 77→3 /224 | 88→20 /202 | 80→14 /206 |
| 500 | 79/310 | 62/310 | 2→0 /76 | 4→2 /66 | 8→1 /64 |

For a microphone-only veto, require identical per-clip mono, clean and delay
counts plus fewer accepted interference readings across all three durations.
This change met that check. It still admits short, similar-pitch interference
and misses many delayed copies. Actual simultaneous microphone recordings and
independent speakers are needed before changing thresholds.

## Rejected mono speaker profile experiment

A separate offline test used two public AMI mono recordings and the
[AMI turn annotations](https://github.com/BUTSpeechFIT/AMI-diarization-setup)
under `word_and_vocalsounds/rttms`. Development used
[ES2005a](https://github.com/BUTSpeechFIT/VBx/blob/57466e6e245d5cdfe2e88ee6503702ace3ffdd03/example/audios/16k/ES2005a.wav).
The independent test used
[IS1009a](https://github.com/BUTSpeechFIT/DiaPer/blob/3c4af3cbc8e9c1840a276cc07f2c564adcd6bb2e/examples/IS1009a.wav),
839 seconds with four different speakers. The script, thresholds and scoring
rules were frozen before opening the test audio. The test has now been used and
must be treated as development data in future experiments.

1. Use the fixed-window scoring categories above at 320 ms, with 200 and 500 ms
   sensitivity checks. Keep every usable 48 kHz reading in chronological order.
   Assign consecutive 30-second blocks to folds 0, 1, 2 cyclically. Exclude the
   first and last two seconds of each block from scoring and example selection.
2. Hold out each fold in turn. Give both methods the same corrected numbers from
   the other folds. Choose up to three or eight measurable windows per speaker
   fully inside solo turns. Greedily space starts by at least one second, then
   sample evenly along the resulting list. Score each held window once. All
   corrections are assumed accurate. No examples cross recording boundaries.
3. Compute a transient spectral profile at 16 kHz with 0.97 pre-emphasis,
   25 ms Hann frames every 10 ms, 512-point FFT, 40 log Mel bands from 80 to
   7,600 Hz and cosine transform coefficients 1–20. Normalize coefficient scales
   over measured frames. Compute weighted means and standard deviations in each
   window, with frame weights rising as the square root of energy up to 15% of
   the window maximum. Standardize both summaries over measured windows, clip
   at three standard deviations, scale deviations by 0.6 and normalize the
   combined vector to unit length. This uses unlabeled statistics of the whole file.
4. Average and normalize examples per voice, requiring three examples each for
   at least two voices. Only propose a corrected ID where the app abstains.
   Require the highest cosine score to agree in the window and its neighborhood
   (two windows on either side at 320 ms). Require neighborhood score ≥0.18,
   lead ≥0.20, and pitch within three semitones of the example median. The strict
   diagnostic also requires local score ≥0.25 and pitch within two semitones.

Of 1,334 solo and 371 overlap test windows, 422 and 80 yielded readings.
The existing app reused no corrected IDs. No proposal landed on a handoff
or unannotated interval. Treat every overlap assignment as an error.

| Max examples per voice | Rule | Correct | Wrong solo | Overlap | Correct / proposed |
|---:|---|---:|---:|---:|---:|
| 3 | Primary | 94 | 29 | 18 | 66.7% |
| 3 | Strict | 62 | 8 | 13 | 74.7% |
| 8 | Primary | 81 | 29 | 20 | 62.3% |
| 8 | Strict | 68 | 16 | 15 | 68.7% |

With up to eight examples, development yielded 94 correct, zero wrong solo
and eight overlap assignments. On the independent test, 65 of 81 correct
assignments came from a single voice. Among solo windows whose true speaker
had an example median within two semitones of a rival, 56 proposals were
correct and 29 were wrong. The primary rule also assigned 19 overlaps at
200 ms and 18 at 500 ms. It failed the zero-new-errors requirement for
automatic assignment and the 90% precision requirement for review suggestions.
No profiles, recordings, new dependencies or classifier changes ship with this
experiment. These windows are timing probes and cannot predict transcript
word accuracy or iPhone latency.

### One corrected microphone

This separate stress check uses real mono speech and **simulated** mic routes.
To reproduce, compare the speaker code at `a79aac8d` with the current code.
Use the fixed-clock 320 ms windows above. Keep only windows fully covered by
one speaker, with no other speaker present. In each recording give the two
speakers with most annotated time separate streams, breaking ties by speaker
ID. Skip files with fewer than two speakers. In file and time order, cycle
the direct RMS through 0.02, 0.05 and 0.09, restarting for each split and
condition. Copy the same audio to the other mic with (delay ms, gain)
pairs of (5, .06), (10, .10), (20, .04) and (5, .024). Use preceding samples
from the recording and zero before its start.

For each pair test a plain copy and three variants, resetting state per window.
Here x and y are the direct and delayed signals before the copy gain.

- Phase shift the copy with y′[i] = .8 y′[i−1] − .8 y[i] + y[i−1].
- Compress both with .10 tanh(10 x) and .15 tanh(6.67 y).
- Invert the copy, adding .33 times the signal 560 samples earlier plus
  .0005 × ((i mod 19) − 9) when the earlier sample exists. Leave the
  delayed signal unchanged otherwise.

Resolve each pair as two complete microphones. Group the readings in order
within each file, correcting only the first measured word of one speaker.
Repeat with the other speaker. Count only subsequent reuse of the supplied
ID. Numbered new groups and abstentions are separate from correct matches.

| Split | Correct before and after | Wrong before | Wrong after | Distinct windows behind wrong guesses |
|---|---:|---:|---:|---:|
| Ten training excerpts | 662 | 402 | 0 | 28 |
| Four development and test excerpts | 380 | 63 | 0 | 6 |

Each split's errors came from one recording. Repeated conditions are
correlated. These fixtures were used in earlier experiments. This check
doesn't measure recognizer accuracy or solve a physical swap of two assigned
mics. If one person changes inputs, a genuine repeat may stay blank until
the editor confirms that person on the new input. The same-voice and
ambiguous-bleed controls are in `SpeakerCaptureTests` and `SpeakerEvidenceTests`.

### Replies inside a longer utterance

The app checks every earlier word's end before measuring a source word. A
trimmed-out utterance can still cover several short replies. The regression
tests in `SpeakerReadWindowTests` compare the planner with all-pairs overlap
and exercise a saved correction and a sparse selection.

To repeat the timing check input the RTTM turns from the same fixtures in
file order, restarting the index in each file. Divide each turn into equal
tokens. For even indices use a nominal 320 ms and for odd indices 160 ms.
Round the turn duration divided by its nominal duration to the nearest
integer, at least one. Convert each boundary to Core time, sort the tokens by
start and plan all indices with a 30 s limit. Count tokens at least 120 ms
long ending by 30 s. A token overlaps when it intersects any other token for
positive duration. Repeat with 480 ms on even indices. Compare with
`d005aafe` using the same inputs.

| Split | Even token | Overlaps accepted before → after | Clean accepted in both |
|---|---:|---:|---:|
| Training | 320 ms | 14 → 0 of 408 | 543 of 543 |
| Training | 480 ms | 65 → 0 of 352 | 449 of 449 |
| Development + test | 320 ms | 7 → 0 of 278 | 255 of 255 |
| Development + test | 480 ms | 19 → 0 of 251 | 224 of 224 |

These are synthetic word boundaries on annotated meetings. On the four
development and test clips, measuring the original 48 kHz samples yielded
one and four overlapping readings respectively before filtering, zero
after. With the first measurable clean token per speaker as an anchor,
neither version assigned a speaker to an overlap in these clips. The check
demonstrates safer evidence selection. It cannot establish higher recognition
accuracy or detect simultaneous speech omitted by the transcript.

### A quiet reply during a long take on another microphone

This is a simulated two-mic test using solo speech from the same meeting
fixtures. It measures whether `SpeakerCapture.resolve` accepts a lead as
evidence, before grouping or applying corrections. Compare with `a79aac8d`.
Keep trn00–05 for development and the remaining eight files for validation.
The two sets share no annotated speaker IDs. Freeze the rule before validation.

Decode mono at 48 kHz. In recording ID and RTTM row order, start at each
turn onset and step by 400 ms for leads of 2040, 2400, 3200, 4800 and 8000 ms.
For replies use 180 ms at 120 ms steps. Only use complete windows without
any other annotated speaker. Keep leads measurable after scaling to 0.06 RMS
and replies measurable before scaling. For each lead index `i` within a
duration (before filtering for measurability), exclude its speaker from the
reply pool. Center a reply at 10%, 50%, 85% and the loudest sample, clamping
it inside the lead. For each position `k` and `j` from 0 to 2, pick reply
`(19*i + 13*k + 5*j) % pool.count` with zero-based indices. Scale to 2.5%
and 4% of lead RMS and zero-pad the rest of the second mic.

For each position substitute gated copies delayed 0/5/10/20 ms, compressed
inverted echoes at −20/5/20/35/50 ms (all at 0.0024 RMS), 50/60/120 Hz hum,
noise and noise with a click. Also test full-length inverted bleed with and
without an echo at 0/5/10/20/30/40/50 ms.

| Split | Leads | Accepted during reply before → after | Accepted controls in both |
|---|---:|---:|---:|
| Development | 117 | 2,804 → 1,921 of 2,808 | 8,172 of 8,190 |
| Validation | 18 | 432 → 312 of 432 | 1,260 of 1,260 |

The 120 additional withheld readings span four lead speakers, ten reply
speakers and 66 distinct reply windows. Most simultaneous replies still
pass. Windows overlap and the validation leads only reached 2.4 s. These
counts do not establish final speaker accuracy on live microphone pairs.
