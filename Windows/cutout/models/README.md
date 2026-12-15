# Models for the cutout engine

Model files aren't kept in git (the SAM 2.1 Tiny graphs are about 260 MB together). These scripts make them, and
prove they compute what the originals do.

| Model | What it does | Licence (code / weights / training data) |
| --- | --- | --- |
| SAM 2.1 Hiera Tiny (Meta) | picks one subject from a click or a corrected mask and follows it through the video | Apache 2.0 / Apache 2.0 / SA-V, CC BY 4.0 |

Edge refinement (BiRefNet or BEN2, both MIT weights, trained partly on DIS5K) is next; it will be added here with
the same kind of check.

- `export_sam2.py` converts SAM 2.1 into seven ONNX graphs; `--check` compares each with PyTorch (all within
  1e-5 of the output's range).
- `sam2_loop.py` is the video loop over those graphs (the reference for the Rust port).
- `compare_with_official.py` runs Meta's own `SAM2VideoPredictor` and the loop on the same synthetic 24-frame
  video with a crossing occluder. Result on Dec 15, 2026 (CPU, SAM 2.1 Tiny): every frame's mask agrees, IoU
  0.9999 or 1.0 at 640 × 360, largest logit difference 0.031.

Note: the official predictor's small-hole filling needs a CUDA extension; on CPU it is skipped on both sides.
