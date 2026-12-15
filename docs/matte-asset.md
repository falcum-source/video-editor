# Saved cutouts (matte assets), format 1

A cutout is saved once, as a *matte* (grayscale coverage for each source frame), and from then on preview and
export only read it: nothing runs segmentation again on its own. The Windows code is `Windows/cutout`
(`asset.rs`, `dmat.rs`, `timing.rs`, `store.rs`). Draft for issue #63; the iPhone/iPad side doesn't read it yet.

## Where it lives

`Analysis/Mattes/<asset id>/` in the project folder. Project archives already carry `Analysis/`, so a cutout
travels with the project. Inside:

- `matte.json` – the description below.
- `frames-r<correctionRevision>.dmat` – the frames. Only the current revision is kept.

No absolute paths anywhere.

## matte.json

| Key | Meaning |
| --- | --- |
| `format` | 1. A reader that finds a higher number says the cutout was made by a newer version. |
| `id`, `mediaID` | The asset, and the media item it was made from. |
| `source.revision`, `source.byteCount` | Fingerprint of the media file: `sha256:` + SHA-256 of `"DSTV-SRC1"`, the file length (u64 little-endian), its first MiB and its last MiB (each byte once when the file is 2 MiB or less). A different fingerprint means the file was replaced: the cutout is shown as out of date, not used. A relinked copy of the same file still matches. |
| `mapping.sourceWidth/sourceHeight` | The source picture as shown (after its rotation flag). |
| `mapping.orientation` | The coded frames' rotation flag, degrees clockwise. The matte is already in shown orientation. |
| `mapping.space` | `"displayedSource"`: the matte stretches over the whole shown picture, pixel centres at (i + 0.5) / size. |
| `width`, `height`, `bitsPerSample` | The matte's own size, and 8 or 16 bits. |
| `correctionRevision` | Raised on every change of the frames; names the frames file and keys caches. |
| `frames` | The frames file's name (in the same folder). |
| `coveredStart`, `coveredEnd` | Source range the frames cover, flicks, end exclusive. |
| `seeds` | Points clicked to choose the subject: `{time, x, y}`, x and y fractions of the shown picture. |
| `strokes` | Correction strokes: `{time, mode: "add" or "subtract", radius (fraction of height), points: [[x, y], …]}`. |
| `generator` | What made it (name, version, platform); for the record only. |

Unknown keys are kept when a file is written back.

## The .dmat frames file

Little-endian. A 24-byte header: `"DMAT"`, u16 version (1), u16 bits per sample, u32 width, u32 height, u32 frame
count, u32 reserved. Then a 40-byte entry per frame, sorted by time with no two at the same time: i64 time, i64
duration (source flicks, the decoder's presentation times), u64 offset, u32 length, u32 CRC-32 of the payload, u8
flags, u8 confidence (0–255), u16 and u32 reserved. Payloads are the samples row by row from the top,
PackBits-compressed (16-bit samples low byte first). An empty payload means an all-zero frame.

Flags: 1 unsure, 2 subject lost, 4 corrected by hand, 8 first frame after a scene change.

## Timing

Frames are in *media* time, so trimming, splitting, moving and speed changes need nothing from the matte: the clip
turns timeline time into media time and the matte follows. The frame at media time `t` is the last one starting at
or before `t`, while `t` is before its end. A reversed clip's first moment is the end of its range, which belongs to
the frame before it, so backwards the rule is "starting strictly before `t`". Both allow 1000 flicks for rounding.
Tested with NTSC rates, variable frame rates, split, trim, speed 0.5–2 and reverse
(`Windows/cutout/tests/milestones.rs`). Speed ramps and freeze frames aren't in the Windows core yet.
