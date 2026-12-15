# Models for the cutout engine

Model files aren't kept in git (the SAM 2.1 Tiny graphs are about 260 MB together). These scripts make them, and
prove they compute what the originals do.

| Model | What it does | Licence (code / weights / training data) |
| --- | --- | --- |
| SAM 2.1 Hiera Tiny (Meta) | picks one subject from a click or a corrected mask and follows it through the video | Apache 2.0 / Apache 2.0 / SA-V, CC BY 4.0 |
| BEN2 Base (PramaLLC) | draws the edge: hair, fur, motion blur | MIT / MIT (Hugging Face `PramaLLC/BEN2`, `BEN2_Base.onnx` as published, 223 MB, SHA-256 `22cea621…`) / DIS5K plus their own set |

- `export_sam2.py` converts SAM 2.1 into eight ONNX graphs; `--check` compares each with PyTorch (all within
  1e-5 of the output's range). `sam2_decoder_candidates` gives a click's three readings (part, larger part,
  whole); older folders without it still work, with SAM's own choice.
- `sam2_loop.py` is the video loop over those graphs (the reference for the Rust port).
- `compare_with_official.py` runs Meta's own `SAM2VideoPredictor` and the loop on the same synthetic 24-frame
  video with a crossing occluder. Result on Dec 15, 2026 (CPU, SAM 2.1 Tiny): every frame's mask agrees, IoU
  0.9999 or 1.0 at 640 × 360, largest logit difference 0.031.

Note: the official predictor's small-hole filling needs a CUDA extension; on CPU it is skipped on both sides.

## Stacking the two (`benchmark_edges.py`)

SAM 2 alone knows which subject but draws a coarse edge; BEN2 alone draws hair beautifully but takes every
person in the picture. Stacked (src/stack.rs, src/stacked.rs): a click looks at SAM's three readings and takes the
one that matches BEN2's object under the click (so a click on a shirt means the person); BEN2 looks again at a
square around the subject; BEN2's pieces that belong to the subject are kept with their faint hair, other people's
are dropped; while following, someone who touches the subject is cut off where they meet.

Scenes at 1280 × 720 with known mattes (sub-pixel hair strands), lower is better (SAD: summed error / 1000):

| Scene | SAM 2 alone | BEN2 alone | Stacked |
| --- | --- | --- | --- |
| Dark hair on a light background | 164.1 (one click picks the face only) | 11.1 | **8.9** |
| Blonde hair on beige | 165.8 | 18.1 | **14.6** |
| Two people, click on one | 147.1 | 169.8 (takes both) | **6.6**, nothing of the other |
| Motion blur (24 px) | 150.5 | **13.3** | 15.2 |

The Rust port gives the same numbers (`tests/stack_quality.rs`). Following one person who walks up to another
until their hair and shoulders touch (8 frames): IoU 0.94–0.97 on every frame; without the split, the touching
frames took both people (IoU 0.48).

Speed on a 4-core CPU without a graphics card: about 18 s for the click frame, about 20 s a frame while following
(SAM 2 plus two BEN2 passes). This is the full-quality path for export. On Windows the models run on the
graphics card through DirectML when ONNX Runtime's DirectML build is installed (src/runtime.rs), else on the
processor; the Windows check proves that build loads and offers DirectML (GitHub's machine has no card, so the
speed on a real card is still to be measured).

Tried and dropped (Dec 15, 2026): one BEN2 pass a frame while following, with the crop taken from the previous
frame's result. It's a third faster, but where the two people first touch, the crop cut the other person in half
and the half wasn't recognised as someone else (IoU 0.91, leak 8.6 instead of 0.95 and 2.1).
