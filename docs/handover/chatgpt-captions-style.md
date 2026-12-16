# Brief for ChatGPT: the owner's caption style on iPad/iPhone

The owner wants automatic captions that look and move like the example they sent. It's written up in
`docs/captions-reference-style.md`; read it first. The same work is being done in the Windows app.

## What to build (iPad/iPhone app)
1. **A "Game dialogue" caption preset** with the look in that file:
   - heavy capitals, white fill, an outline in the speaker's colour, a darker offset shadow in the same colour
   - a 1–3 word pop-in, and a fade at the end of a line
   - one line only, about 5–6 % of the frame's height
2. **A colour per speaker:**
   - speaker 1 red #E0101E, speaker 2 cyan #19C8E6, then yellow, green, purple and orange
   - set through `CaptionStyle.speakerStyles` (`CaptionSpeakerStyle.color`), so each caption gets its speaker's
     colour
   - a small list in the caption inspector to rename speakers and change their colour
3. **Speaker detection** (diarisation) on the device: give each `TranscribedWord` its `speaker`. Several voices
   can be on one audio track. Read the audio track(s) that actually have sound: recordings can have several
   tracks, some of them silent.
4. **Follow the speaker:** a switch, on in this preset. When the speaker is on screen, the caption sits above
   their head and follows them, eased with no jitter. Do it through `Tracking` (`attach(_:to:of:anchor:)`) with
   Vision person/face tracking. With nobody to follow, it goes back to bottom centre.
5. **Word-by-word build-up:** a short phrase appears word by word as it is said (`TextAnimationStyle.wordPop`).
6. **No captions where nobody speaks:** drop Whisper's no-speech windows and anything with a very low
   probability.

## Rules
- The model types live in `Core/` (Claude's side). If a field is missing (e.g. a "follow speaker" flag, the
  outline/shadow settings or the glow), say exactly what at the top of your pull request and build against a
  stub marked `// NEEDS ENGINE`. Claude adds it to Core and to the Windows copy.
- Work on a branch `chatgpt/captions-style` and open a pull request to `main`, with screenshots from the
  `-demo` project.
- Don't put the owner's video, or frames from it, in the repository.

## Also coming: the "Radiant glow" effect
Claude is adding a new effect kind, `radiantGlow` (a wide, physically based glow, like After Effects' Deep Glow
plugin), to Core. When it lands, `docs/effects-and-keyframes.md` will describe its parameters and how it is drawn.
Render it the same way on iPad (Metal / Core Image), and put it in the effects browser under Stylize.
