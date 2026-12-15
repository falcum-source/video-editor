"""The SAM 2.1 video loop over the exported ONNX graphs, in plain Python: the reference the Rust port
(Windows/cutout/src/sam2.rs) is checked against, and itself checked against Meta's own SAM2VideoPredictor by
compare_with_official.py.

One object, one click (or a corrected mask) on a starting frame, then frame by frame forwards or backwards, as
sam2_base.py's track_step and sam2_video_predictor.py do it:
- memory: the starting frame (temporal slot 6) plus the 6 frames just before (slots 0…5 from the most recent);
- object pointers: the starting frame's, plus those of up to 15 frames just before, signed distance / t_diff_max;
- the starting frame's memory is made from its mask binarised (as the predictor's "is_mask_from_pts");
- each tracked frame uses the decoder with the padding point (label −1) and three candidates.
"""

import numpy as np
import onnxruntime as ort

MEM_SLOTS, PTR_SLOTS, NUM_MASKMEM, MAX_PTRS = 7, 16, 7, 16


class Sam2Onnx:
    def __init__(self, folder):
        self.folder = folder
        s = lambda n: ort.InferenceSession(f"{folder}/{n}.onnx", providers=["CPUExecutionProvider"])
        self.encoder, self.no_memory = s("sam2_encoder"), s("sam2_no_memory")
        self.multi, self.single = s("sam2_decoder_multi"), s("sam2_decoder_single")
        self.mask_pointer, self.memory_encoder = s("sam2_mask_pointer"), s("sam2_memory_encoder")
        self.attention = s("sam2_memory_attention")

    @staticmethod
    def run(session, **feeds):
        used = {i.name for i in session.get_inputs()}
        return session.run(None, {k: v for k, v in feeds.items() if k in used})

    def track(self, images, start, points, labels, num_frames=None, reverse=False):
        """images: list of 1×3×1024×1024 float32 (RGB 0…1, already resized); points in 1024-pixel coordinates.
        Returns {frame index: low-res logits 1×1×256×256}, frames in order of processing."""
        num_frames = num_frames or len(images)
        out = {}
        f0, f1, v, vp = self.run(self.encoder, image=images[start])
        pix = self.run(self.no_memory, vision=v)[0]
        dec = self.multi if len(points) <= 1 else self.single
        low, high, iou, ptr, score = self.run(dec, pix_feat=pix, feat0=f0, feat1=f1,
                                              points=np.array([points], np.float32), labels=np.array([labels], np.int32))
        # The predictor re-encodes the starting frame from its low-res mask brought back to 1024 (consolidation).
        high = upsample(low, 1024)
        mem, mem_pos = self.run(self.memory_encoder, vision=v, high_res=high, object_score=score,
                                binarize=np.array(1.0, np.float32))
        cond = {"mem": mem, "pos": mem_pos, "ptr": ptr}
        out[start] = low
        history = {}  # frame → mem, pos, ptr
        step = -1 if reverse else 1
        t_diff_max = min(num_frames, MAX_PTRS) - 1
        frame = start + step
        while 0 <= frame < len(images):
            f0, f1, v, vp = self.run(self.encoder, image=images[frame])
            mems = np.zeros((MEM_SLOTS, 64, 64, 64), np.float32)
            poss = np.zeros_like(mems)
            tpos = np.zeros(MEM_SLOTS, np.int64)
            mvalid = np.zeros(MEM_SLOTS, np.float32)
            slot = 0
            entries = [(0, cond)] + [(t_pos, history.get(frame - (NUM_MASKMEM - t_pos) * step))
                                     for t_pos in range(1, NUM_MASKMEM)]
            for t_pos, e in entries:
                if e is None:
                    continue
                mems[slot], poss[slot] = e["mem"][0], e["pos"][0]
                tpos[slot], mvalid[slot] = NUM_MASKMEM - t_pos - 1, 1
                slot += 1
            ptrs = np.zeros((PTR_SLOTS, 256), np.float32)
            ppos = np.zeros(PTR_SLOTS, np.float32)
            pvalid = np.zeros(PTR_SLOTS, np.float32)
            plist = [((frame - start) * step, cond["ptr"])]
            for t_diff in range(1, min(num_frames, MAX_PTRS)):
                t = frame - t_diff * step
                if t < 0 or t >= num_frames:
                    break
                e = history.get(t)
                if e is not None:
                    plist.append((t_diff, e["ptr"]))
            for i, (d, p) in enumerate(plist):
                ptrs[i], ppos[i], pvalid[i] = p[0], d / t_diff_max, 1
            pix = self.run(self.attention, vision=v, vision_pos=vp, mem=mems, mem_pos=poss, mem_tpos=tpos,
                           mem_valid=mvalid, ptrs=ptrs, ptr_pos=ppos, ptr_valid=pvalid)[0]
            low, high, iou, ptr, score = self.run(self.multi, pix_feat=pix, feat0=f0, feat1=f1,
                                                  points=np.zeros((1, 1, 2), np.float32),
                                                  labels=-np.ones((1, 1), np.int32))
            mem, mem_pos = self.run(self.memory_encoder, vision=v, high_res=high, object_score=score,
                                    binarize=np.array(0.0, np.float32))
            history[frame] = {"mem": mem, "pos": mem_pos, "ptr": ptr}
            out[frame] = low
            frame += step
        return out


def upsample(low, size):
    """Bilinear, align_corners=False, as F.interpolate."""
    import torch
    import torch.nn.functional as F

    return F.interpolate(torch.from_numpy(low), size=(size, size), mode="bilinear", align_corners=False).numpy()
