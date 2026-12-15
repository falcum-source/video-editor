"""Checks the exported graphs and sam2_loop.py against Meta's own SAM2VideoPredictor on a synthetic video
(a textured subject moving over a textured background, briefly crossed by a second object).

    python compare_with_official.py --sam2 path/to/sam2 --checkpoint sam2.1_hiera_tiny.pt --onnx out/ --work tmp/

Runs the official predictor in its own process first (exporting changes PyTorch's state), then the ONNX loop, and
prints per-frame mask agreement (IoU of the masks at video resolution, and the largest logit difference).
"""

import argparse
import os
import subprocess
import sys

import numpy as np

W, H, FRAMES = 640, 360, 24


def make_video(folder):
    from PIL import Image

    os.makedirs(folder, exist_ok=True)
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    for i in range(FRAMES):
        p = i / (FRAMES - 1)
        bg = np.stack([120 + 60 * np.sin(xx / 23.0) + 20 * ((xx // 16 + yy // 16) % 2),
                       130 + 40 * np.cos(yy / 17.0), 150 - 50 * yy / H], -1)
        cx, cy = W * (0.25 + 0.5 * p), H * 0.55
        body = ((xx - cx) / (W * 0.1)) ** 2 + ((yy - cy) / (H * 0.3)) ** 2 <= 1
        head = ((xx - cx) ** 2 + (yy - (cy - H * 0.36)) ** 2) <= (H * 0.09) ** 2
        subject = body | head
        img = bg.copy()
        img[subject] = np.stack([200 + 30 * np.sin(yy / 5.0), 90 + 0 * yy, 70 + 0 * yy], -1)[subject]
        bar = np.abs(xx - W * (0.85 - 0.7 * p)) < W * 0.03
        img[bar] = [40, 80, 200]
        Image.fromarray(np.clip(img, 0, 255).astype(np.uint8)).save(f"{folder}/{i:05d}.jpg", quality=95)
    return (W * 0.25, H * 0.5)


def official(args):
    sys.path.insert(0, args.sam2)
    import torch
    from sam2.build_sam import build_sam2_video_predictor

    predictor = build_sam2_video_predictor(args.config, args.checkpoint, device="cpu")
    state = predictor.init_state(video_path=args.video)
    x, y = [float(v) for v in args.point.split(",")]
    with torch.no_grad():
        predictor.add_new_points_or_box(state, frame_idx=0, obj_id=1, points=np.array([[x, y]], np.float32),
                                        labels=np.array([1], np.int32))
        masks = {}
        for f, _, logits in predictor.propagate_in_video(state):
            masks[f] = logits[0, 0].numpy()
    images = torch.stack([state["images"][i] for i in range(FRAMES)]).numpy()
    mean = np.array([0.485, 0.456, 0.406], np.float32).reshape(1, 3, 1, 1)
    std = np.array([0.229, 0.224, 0.225], np.float32).reshape(1, 3, 1, 1)
    np.savez(args.result, images=images * std + mean, **{f"m{f}": m for f, m in masks.items()})


def dump(args):
    """Raw files for the Rust test (tests/sam2_official.rs): frames.rgba (each frame W×H×4, the JPEGs as decoded),
    official.f32 (each frame's logits, W×H little-endian float), point.txt."""
    from PIL import Image

    data = np.load(args.result)
    with open(os.path.join(args.work, "frames.rgba"), "wb") as f:
        for i in range(FRAMES):
            f.write(np.asarray(Image.open(f"{args.video}/{i:05d}.jpg").convert("RGBA"), np.uint8).tobytes())
    with open(os.path.join(args.work, "official.f32"), "wb") as f:
        for i in range(FRAMES):
            f.write(data[f"m{i}"].astype("<f4").tobytes())
    with open(os.path.join(args.work, "point.txt"), "w") as f:
        f.write(f"{W} {H} {FRAMES} {args.point}")


def ours(args):
    import torch
    import torch.nn.functional as F
    from sam2_loop import Sam2Onnx

    data = np.load(args.result)
    images = [data["images"][i:i + 1].astype(np.float32) for i in range(FRAMES)]
    x, y = [float(v) for v in args.point.split(",")]
    lows = Sam2Onnx(args.onnx).track(images, 0, [[x / W * 1024, y / H * 1024]], [1])
    worst = 1.0
    for f in range(FRAMES):
        mine = F.interpolate(torch.from_numpy(lows[f]), size=(H, W), mode="bilinear", align_corners=False)[0, 0].numpy()
        theirs = data[f"m{f}"]
        a, b = mine > 0, theirs > 0
        iou = (a & b).sum() / max((a | b).sum(), 1)
        worst = min(worst, iou)
        print(f"frame {f:2d}: IoU {iou:.4f}  mask pixels {a.sum():6d} vs {b.sum():6d}  "
              f"largest logit difference {np.abs(np.clip(mine, -32, 32) - np.clip(theirs, -32, 32)).max():.3f}")
    print(f"worst IoU {worst:.4f}")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--sam2", required=True)
    p.add_argument("--checkpoint", required=True)
    p.add_argument("--config", default="configs/sam2.1/sam2.1_hiera_t.yaml")
    p.add_argument("--onnx", default="out")
    p.add_argument("--work", default="compare")
    p.add_argument("--stage", default="all")
    p.add_argument("--video")
    p.add_argument("--result")
    p.add_argument("--point")
    a = p.parse_args()
    if a.stage == "official":
        official(a)
    elif a.stage == "dump":
        dump(a)
    elif a.stage == "ours":
        ours(a)
    else:
        video = os.path.join(a.work, "frames")
        point = make_video(video)
        common = ["--sam2", a.sam2, "--checkpoint", a.checkpoint, "--config", a.config, "--onnx", a.onnx,
                  "--video", video, "--result", os.path.join(a.work, "official.npz"), "--point", f"{point[0]},{point[1]}"]
        subprocess.run([sys.executable, __file__, "--stage", "official"] + common, check=True)
        subprocess.run([sys.executable, __file__, "--stage", "ours"] + common, check=True)
        subprocess.run([sys.executable, __file__, "--stage", "dump", "--work", a.work] + common, check=True)
