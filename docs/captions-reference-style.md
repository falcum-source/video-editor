# The owner's reference caption style ("game dialogue")

The owner sent a 24-second example: a 1440p60 horror-game recording with two talking characters. The video stays
private and isn't in this repository. This file describes what it shows, so both apps can match it.

## Look
- Heavy, bold sans-serif in capitals: the weight of Roboto Black or Montserrat ExtraBold. Use the system's
  heaviest sans-serif with no bundled font, and pick that as the preset's font.
- White fill with an outline in **the speaker's colour**, about 7 % of the letter height, with rounded joins.
  Behind it is a solid offset shadow in a darker shade of the same colour, shifted down and right by about 5 % of
  the letter height, which makes the letters look thick and 3D.
  - One speaker is red (about #E0101E).
  - The other is cyan (about #19C8E6). There is no glow: the softness round the letters is the shadow below.
- A faint dark soft shadow under all of it, so it reads on any scene. There's no box behind it.
- About 5–6 % of the frame's height per line. One line only.
- Punctuation as spoken: "...", "?", "!", "!?". Accents are kept ("DÉJÀ VU..."). Apostrophes for dropped letters
  ("LEAVIN'").

## Timing
- 1–3 words per caption, usually 1–2. Short phrases ("HERE WE GO AGAIN...") build up word by word: the first word
  ("OH") shows alone, then the rest appear as they are said.
- Each caption starts when its first word is said and stays until the next one replaces it (no gaps between
  captions of the same speaker). It hides after about 0.5 s when nobody speaks.
- In: a very quick pop. On its first frame the caption is about 5 % larger and motion-blurred, and it settles to
  100 % within 2–3 frames at 60 fps (about 40 ms).
- Out: on a change of speaker, it cuts straight to the next caption. At the end of a line it fades out over about
  0.25 s (17.0–17.5 s in the example).
- **Never** a caption where nobody speaks.

## Placement
- At first, bottom centre (about 20 % up from the bottom).
- When the speaker is visible on screen, the caption sits **just above that character's head and follows them** as
  the camera moves (tracking), easing smoothly with no jitter. When the character leaves the frame, it moves back to
  bottom centre.

## Speakers
- Each speaker gets their own colour, the same for the whole video: speaker 1 red, speaker 2 cyan, then yellow,
  green, purple and orange for more.
- Speakers are found from the voices (diarisation). Several voices can be on one audio track. Recordings can have
  several audio tracks (this one has 4, with only the first holding sound), so the app must read the track(s)
  that actually have sound.

## What the core already has (Core/ and Windows/core)
- `TranscribedWord.speaker`, `CaptionStyle.speakerStyles` (`CaptionSpeakerStyle`: colour, highlight, position).
- `TextAnimationStyle` `.pop` / `.wordPop`, `TextOutStyle` `.fade`.
- `Tracking` (`attach(_:to:of:anchor:)`) to make a clip follow a tracked box.

A preset named "Game dialogue" should set all of this. "Follow the speaker" should be a switch, on in this preset.
