"""A test bench for cutout edges: synthetic scenes whose exact alpha is known (drawn at 4× and averaged), scored for
SAM 2 alone, the edge model alone, and the two stacked (SAM 2 chooses the subject, the edge model draws its edge).

    python benchmark_edges.py --onnx out/ --ben2 BEN2_Base.onnx [--save pictures/]

Scenes: dark hair strands on a light textured wall; blonde hair on a beige wall (similar colours); two people side
by side with the left one chosen; a subject with motion blur. Scores (lower is better except IoU):
- SAD: sum of |alpha − truth| / 1000, the usual matting score;
- MSE ×1000, and the same in the edge band (within 12 px of the true edge), where hair is;
- leak: alpha given to the other person in the two-person scene;
- IoU of alpha > 0.5 with the truth.
The images are synthetic, so the numbers show differences between methods, not how real footage will look.
"""

import argparse
import os

import cv2
import numpy as np
from scipy import ndimage

W, H, SS = 1280, 720, 4


def person(canvas, mask, cx, cy, scale, skin, shirt, hair, rng, strands=500, curly=0.6):
    """Draws a head, shoulders and hair at 4× scale into canvas (RGB float) and mask (bool)."""
    s = SS * scale
    body = np.zeros(mask.shape, np.uint8)
    cv2.ellipse(body, (int(cx * SS), int((cy + 260 * scale) * SS)), (int(200 * s), int(150 * s)), 0, 180, 360, 1, -1)
    cv2.rectangle(body, (int((cx - 200 * scale) * SS), int((cy + 260 * scale) * SS)),
                  (int((cx + 200 * scale) * SS), mask.shape[0]), 1, -1)
    head = np.zeros(mask.shape, np.uint8)
    cv2.ellipse(head, (int(cx * SS), int(cy * SS)), (int(85 * s), int(110 * s)), 0, 0, 360, 1, -1)
    cv2.rectangle(head, (int((cx - 35 * scale) * SS), int((cy + 80 * scale) * SS)),
                  (int((cx + 35 * scale) * SS), int((cy + 180 * scale) * SS)), 1, -1)
    canvas[body > 0] = shirt
    canvas[head > 0] = skin
    hair_mask = np.zeros(mask.shape, np.uint8)
    cv2.ellipse(hair_mask, (int(cx * SS), int((cy - 20 * scale) * SS)), (int(92 * s), int(100 * s)), 0, 180, 360, 1, -1)
    for _ in range(strands):
        a = rng.uniform(np.pi * 1.05, np.pi * 1.95)
        x0, y0 = cx + 88 * scale * np.cos(a), cy - 20 * scale + 98 * scale * np.sin(a)
        length = rng.uniform(40, 150) * scale
        pts = []
        ang = a + rng.normal(0, 0.3)
        x, y = x0, y0
        for t in range(24):
            pts.append((int(x * SS), int(y * SS)))
            ang += rng.normal(0, curly * 0.25)
            x += np.cos(ang) * length / 24
            y += np.sin(ang) * length / 24 + 0.8 * scale  # gravity
        width = max(1, int(rng.uniform(0.3, 1.4) * SS * scale))
        cv2.polylines(hair_mask, [np.array(pts, np.int32)], False, 1, width, lineType=cv2.LINE_8)
    canvas[hair_mask > 0] = hair
    mask |= (body > 0) | (head > 0) | (hair_mask > 0)


def background(kind, rng):
    yy, xx = np.mgrid[0:H * SS, 0:W * SS].astype(np.float32) / SS
    if kind == "light":
        base = np.stack([200 + 20 * np.sin(xx / 37), 195 + 15 * np.cos(yy / 23), 185 + 10 * np.sin((xx + yy) / 51)], -1)
    else:  # beige, close to blonde hair
        base = np.stack([215 + 10 * np.sin(xx / 29), 190 + 10 * np.cos(yy / 31), 150 + 10 * np.sin((xx - yy) / 43)], -1)
    noise = cv2.resize(rng.normal(0, 8, (H // 8, W // 8, 3)).astype(np.float32), (W * SS, H * SS))
    return base + noise


def scene(name, seed=1):
    rng = np.random.default_rng(seed)
    if name == "dark_hair":
        img = background("light", rng)
        m = np.zeros((H * SS, W * SS), bool)
        person(img, m, 640, 300, 1.2, (205, 160, 130), (40, 70, 120), (35, 25, 20), rng)
        other, click = None, (640, 420)
    elif name == "blonde_on_beige":
        img = background("beige", rng)
        m = np.zeros((H * SS, W * SS), bool)
        person(img, m, 640, 300, 1.2, (225, 185, 160), (120, 40, 50), (225, 195, 140), rng, curly=1.0)
        other, click = None, (640, 420)
    elif name == "two_people":
        img = background("light", rng)
        m = np.zeros((H * SS, W * SS), bool)
        other = np.zeros_like(m)
        person(img, other, 900, 320, 1.0, (180, 130, 100), (30, 110, 60), (60, 40, 25), rng)
        person(img, m, 380, 300, 1.0, (205, 160, 130), (40, 70, 120), (35, 25, 20), rng)
        other &= ~m
        click = (380, 420)
    elif name == "motion_blur":
        img = background("light", rng)
        m = np.zeros((H * SS, W * SS), bool)
        person(img, m, 640, 300, 1.2, (205, 160, 130), (40, 70, 120), (35, 25, 20), rng, strands=200)
        other, click = None, (640, 420)
    img = cv2.resize(np.clip(img, 0, 255), (W, H), interpolation=cv2.INTER_AREA)
    alpha = cv2.resize(m.astype(np.float32), (W, H), interpolation=cv2.INTER_AREA)
    other_a = cv2.resize(other.astype(np.float32), (W, H), interpolation=cv2.INTER_AREA) if other is not None else None
    if name == "motion_blur":
        # The whole frame moved 24 px sideways during the exposure: both picture and alpha are smeared.
        k = np.ones((1, 25), np.float32) / 25
        img, alpha = cv2.filter2D(img, -1, k), cv2.filter2D(alpha, -1, k)
    return img.astype(np.uint8), alpha, other_a, click


def walk(i, n):
    """Frame i of n: the subject walks right, towards a second person who stays put (for following over frames)."""
    bg = background("light", np.random.default_rng(7))
    img = bg.copy()
    m = np.zeros((H * SS, W * SS), bool)
    other = np.zeros_like(m)
    person(img, other, 980, 320, 1.0, (180, 130, 100), (30, 110, 60), (60, 40, 25), np.random.default_rng(3))
    x = 300 + 320 * i / max(n - 1, 1)
    person(img, m, x, 300 + 10 * np.sin(i), 1.0, (205, 160, 130), (40, 70, 120), (35, 25, 20), np.random.default_rng(5))
    other &= ~m
    img = cv2.resize(np.clip(img, 0, 255), (W, H), interpolation=cv2.INTER_AREA)
    alpha = cv2.resize(m.astype(np.float32), (W, H), interpolation=cv2.INTER_AREA)
    other_a = cv2.resize(other.astype(np.float32), (W, H), interpolation=cv2.INTER_AREA)
    return img.astype(np.uint8), alpha, other_a, (300, 420)


def dump_walk(folder, n=8):
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "frames.rgba"), "wb") as fr, open(os.path.join(folder, "truth.f32"), "wb") as ft, \
            open(os.path.join(folder, "other.f32"), "wb") as fo:
        for i in range(n):
            rgb, truth, other, click = walk(i, n)
            np.concatenate([rgb, np.full(rgb.shape[:2] + (1,), 255, np.uint8)], 2).tofile(fr)
            truth.astype("<f4").tofile(ft)
            other.astype("<f4").tofile(fo)
    with open(os.path.join(folder, "walk.txt"), "w") as f:
        f.write(f"{W} {H} {n} {click[0]} {click[1]}\n")


def ben2_alpha(session, rgb):
    from PIL import Image

    x = np.asarray(Image.fromarray(rgb).resize((1024, 1024), Image.LANCZOS), np.float32) / 255
    x = (x - [0.485, 0.456, 0.406]) / [0.229, 0.224, 0.225]
    out = session.run(None, {session.get_inputs()[0].name: x.transpose(2, 0, 1)[None].astype(np.float32)})[0]
    return out[0, 0].astype(np.float32)


def sam_probability(sam, rgb, click):
    from sam2_loop import upsample
    from PIL import Image

    img = np.asarray(Image.fromarray(rgb).resize((1024, 1024)), np.float32).transpose(2, 0, 1)[None] / 255
    h, w = rgb.shape[:2]
    low = sam.track([img], 0, [[click[0] / w * 1024, click[1] / h * 1024]], [1])[0]
    import torch
    import torch.nn.functional as F

    up = F.interpolate(torch.from_numpy(low), size=(h, w), mode="bilinear", align_corners=False)[0, 0].numpy()
    return 1 / (1 + np.exp(-np.clip(up, -32, 32)))


def sam_candidates(sam, rgb, click):
    """A click's three candidate masks (SAM's part / larger part / whole) as probabilities, with predicted IoU."""
    import onnxruntime as ort
    from PIL import Image
    import torch
    import torch.nn.functional as F

    if not hasattr(sam, "candidates"):
        sam.candidates = ort.InferenceSession(sam.folder + "/sam2_decoder_candidates.onnx", providers=["CPUExecutionProvider"])
    img = np.asarray(Image.fromarray(rgb).resize((1024, 1024), Image.BICUBIC), np.float32).transpose(2, 0, 1)[None] / 255
    h, w = rgb.shape[:2]
    f0, f1, v, vp = sam.run(sam.encoder, image=img)
    pix = sam.run(sam.no_memory, vision=v)[0]
    low, iou, score = sam.run(sam.candidates, pix_feat=pix, feat0=f0, feat1=f1,
                              points=np.array([[[click[0] / w * 1024, click[1] / h * 1024]]], np.float32),
                              labels=np.array([[1]], np.int32))
    up = F.interpolate(torch.from_numpy(low), size=(h, w), mode="bilinear", align_corners=False)[0].numpy()
    return 1 / (1 + np.exp(-np.clip(up, -32, 32))), iou[0]


def select_subject(cands, ious, edge_alpha, click):
    """Which of SAM's candidates is the subject the person meant. A click on a shirt means the person, not the shirt:
    the edge model's object under the click (its connected piece) says how far the subject reaches, and the
    candidate that best agrees with it wins. Where the edge model sees nothing under the click (an object it does
    not treat as foreground), SAM's own most confident candidate is kept."""
    fg = edge_alpha > 0.5
    labels, _ = ndimage.label(fg)
    cx, cy = int(click[0]), int(click[1])
    piece = labels[cy, cx]
    if piece == 0:
        return int(np.argmax(ious)), None
    obj = labels == piece
    best, best_iou = 0, -1.0
    for i, c in enumerate(cands):
        m = c > 0.5
        j = (m & obj).sum() / max((m | obj).sum(), 1)
        if j > best_iou:
            best, best_iou = i, j
    return best, obj


def crop_box(sam_prob, pad=0.15):
    """A square-ish box around the chosen subject, a little larger, inside the frame."""
    ys, xs = np.nonzero(sam_prob > 0.5)
    h, w = sam_prob.shape
    if len(xs) == 0:
        return 0, 0, w, h
    x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1
    side = max(x1 - x0, y1 - y0) * (1 + 2 * pad)
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    side = min(side, w, h)
    x0 = int(np.clip(cx - side / 2, 0, w - side)); y0 = int(np.clip(cy - side / 2, 0, h - side))
    return x0, y0, x0 + int(side), y0 + int(side)


def stack(sam_prob, edge_alpha, split=False):
    """SAM 2 decides which subject; the edge model draws it. The edge model's foreground falls into separate pieces
    (one per person or object). A piece is the subject's when SAM's mask covers a good part of it, or it covers a
    good part of SAM's mask; other pieces (a neighbour) are dropped whole. Thin strands outside the pieces' solid
    part are kept within a band around the kept pieces. Where the edge model sees nothing but SAM is sure (an object
    the edge model doesn't treat as foreground), SAM's own mask is used."""
    binary = sam_prob > 0.5
    sam_area = max(int(binary.sum()), 1)
    labels, n = ndimage.label(edge_alpha > 0.5)
    if n == 0:
        return sam_prob
    idx = range(1, n + 1)
    inside = np.concatenate([[0], ndimage.sum(binary, labels, idx)])
    size = np.concatenate([[1], ndimage.sum(np.ones_like(binary), labels, idx)])
    # Only big pieces are judged (a person, an object); small ones (a clump of hair, a bit of blur) follow the big
    # piece nearest them.
    big = size >= 0.05 * sam_area
    big[0] = False
    keep = big & ((inside >= 0.3 * size) | (inside >= 0.3 * sam_area))
    if not keep.any():
        return sam_prob
    big_px = big[labels]
    _, (iy, ix) = ndimage.distance_transform_edt(~big_px, return_indices=True)
    nearest_kept = keep[labels[iy, ix]]
    kept = keep[labels]
    band = max(8, int(0.06 * np.sqrt(kept.sum())))
    # Two people touching are one piece to the edge model. While following (`split`, where SAM's mask is the whole
    # subject; on the click frame it may be only part), a solid lump of a kept piece well outside SAM's subject (a
    # body, not hair strands, which an opening removes) is someone else: each pixel goes to whichever is nearer.
    outside = split & kept & (ndimage.distance_transform_cdt(~binary, metric="taxicab") > band)
    lumps, nl = ndimage.label(ndimage.binary_opening(outside, iterations=4))
    if nl:
        lump_size = ndimage.sum(np.ones_like(binary), lumps, range(1, nl + 1))
        seed = np.isin(lumps, 1 + np.flatnonzero(lump_size >= 0.05 * sam_area))
        if seed.any():
            _, (sy, sx) = ndimage.distance_transform_edt(~(binary | seed), return_indices=True)
            theirs = seed[sy, sx]
            kept &= ~theirs
            nearest_kept &= ~theirs
    # Faint parts (hair strands, a blur trail) are kept when the nearest big piece is the subject's and they're
    # joined to it through faint foreground, or lie close to it.
    faint, _ = ndimage.label(edge_alpha > 0.02)
    touching = np.unique(faint[kept])
    joined = np.isin(faint, touching[touching > 0])
    near = ndimage.binary_dilation(kept, iterations=band)
    region = ((joined | near) & nearest_kept) | kept | binary
    soft = np.maximum(ndimage.gaussian_filter(region.astype(np.float32), 1.0), region * 1.0)
    alpha = edge_alpha * soft
    sure_sam = sam_prob > 0.9
    covered = (edge_alpha > 0.5).sum() > 0 and ((edge_alpha > 0.5) & sure_sam).sum() / max(sure_sam.sum(), 1)
    if covered is not False and covered < 0.2:  # the edge model doesn't see this object: trust SAM inside its mask
        alpha = np.maximum(alpha, sam_prob * sure_sam)
    return np.clip(alpha, 0, 1)


def scores(alpha, truth, other):
    edge = ndimage.binary_dilation(np.abs(ndimage.sobel(truth)) > 0.01, iterations=12)
    return {
        "SAD": np.abs(alpha - truth).sum() / 1000,
        "MSEx1000": ((alpha - truth) ** 2).mean() * 1000,
        "edgeMSEx1000": ((alpha - truth)[edge] ** 2).mean() * 1000,
        "IoU": ((alpha > 0.5) & (truth > 0.5)).sum() / max(((alpha > 0.5) | (truth > 0.5)).sum(), 1),
        "leak": float((alpha * (other > 0.5)).sum() / 1000) if other is not None else 0.0,
    }


def main():
    import onnxruntime as ort
    from sam2_loop import Sam2Onnx

    p = argparse.ArgumentParser()
    p.add_argument("--onnx", required=True)
    p.add_argument("--ben2", required=True)
    p.add_argument("--save")
    p.add_argument("--dump", help="folder for the Rust check (tests/stack_quality.rs): scenes, truths and scores")
    p.add_argument("--walk", help="only write the walking video for tests/stack_quality.rs to this folder")
    a = p.parse_args()
    if a.walk:
        return dump_walk(a.walk)
    sam = Sam2Onnx(a.onnx)
    ben = ort.InferenceSession(a.ben2, providers=["CPUExecutionProvider"])
    rows = []
    for name in ["dark_hair", "blonde_on_beige", "two_people", "motion_blur"]:
        rgb, truth, other, click = scene(name)
        whole = cv2.resize(ben2_alpha(ben, rgb), (W, H), interpolation=cv2.INTER_LINEAR)
        cands, ious = sam_candidates(sam, rgb, click)
        pick, _ = select_subject(cands, ious, whole, click)
        print(name, "candidate IoU", np.round(ious, 3), "areas", [int((c > 0.5).sum()) for c in cands], "picked", pick)
        sam_p = cands[pick]
        first = stack(sam_p, whole)  # whole-frame pass: where the subject reaches, blur trail and stray hair included
        x0, y0, x1, y1 = crop_box(np.maximum(first > 0.05, sam_p > 0.5).astype(np.float32))
        crop = cv2.resize(ben2_alpha(ben, np.ascontiguousarray(rgb[y0:y1, x0:x1])), (x1 - x0, y1 - y0),
                          interpolation=cv2.INTER_LINEAR)
        cropped = np.zeros_like(truth)
        cropped[y0:y1, x0:x1] = crop
        results = {"SAM 2 (first click)": sam_probability(sam, rgb, click), "SAM 2 (chosen)": sam_p, "BEN2 alone": whole, "stack (whole frame)": first,
                   "stack (crop)": stack(sam_p, cropped),
                   "stack (crop, mean)": stack(sam_p, np.where(cropped > 0, (cropped + whole) / 2, whole))}
        for method, alpha in results.items():
            s = scores(alpha, truth, other)
            rows.append((name, method, s))
            if a.save:
                os.makedirs(a.save, exist_ok=True)
                cv2.imwrite(os.path.join(a.save, f"{name}-{method.replace(' ', '_')}.png"), (alpha * 255).astype(np.uint8))
        if a.dump:
            os.makedirs(a.dump, exist_ok=True)
            rgba = np.concatenate([rgb, np.full(rgb.shape[:2] + (1,), 255, np.uint8)], 2)
            rgba.tofile(os.path.join(a.dump, f"{name}.rgba"))
            truth.astype("<f4").tofile(os.path.join(a.dump, f"{name}.truth.f32"))
            (other if other is not None else np.zeros_like(truth)).astype("<f4").tofile(os.path.join(a.dump, f"{name}.other.f32"))
            s_stack, s_ben = scores(results["stack (crop)"], truth, other), scores(whole, truth, other)
            with open(os.path.join(a.dump, "scenes.txt"), "a") as f:
                f.write(f"{name} {W} {H} {click[0]} {click[1]} {s_stack['SAD']:.3f} {s_ben['SAD']:.3f}\n")
        if a.save:
            cv2.imwrite(os.path.join(a.save, f"{name}-picture.png"), cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR))
            cv2.imwrite(os.path.join(a.save, f"{name}-truth.png"), (truth * 255).astype(np.uint8))
    print(f"{'scene':16} {'method':22} {'SAD':>8} {'MSE':>7} {'edgeMSE':>8} {'IoU':>6} {'leak':>7}")
    for name, method, s in rows:
        print(f"{name:16} {method:22} {s['SAD']:8.1f} {s['MSEx1000']:7.2f} {s['edgeMSEx1000']:8.2f} {s['IoU']:6.3f} {s['leak']:7.1f}")


if __name__ == "__main__":
    main()
