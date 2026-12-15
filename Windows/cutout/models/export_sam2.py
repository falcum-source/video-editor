"""Converts SAM 2.1 (Meta, Apache 2.0 code and weights) to the ONNX graphs the Windows cutout engine runs.

Usage (Python 3.10+, CPU is enough):
    pip install torch torchvision onnx onnxruntime onnxscript hydra-core iopath pillow numpy
    git clone https://github.com/facebookresearch/sam2  &&  download sam2.1_hiera_tiny.pt from
    https://huggingface.co/facebook/sam2.1-hiera-tiny
    python export_sam2.py --sam2 path/to/sam2 --checkpoint sam2.1_hiera_tiny.pt --config sam2.1/sam2.1_hiera_t.yaml --out out/

The video model is split into five graphs; the loop that joins them (which memories to keep, which pointers) is
in Rust (Windows/cutout/src/sam2.rs), as it is in Python in sam2_base.py:

  sam2_encoder.onnx           image 1×3×1024×1024 (RGB 0…1) → feat0, feat1, vision, vision_pos
  sam2_decoder_multi.onnx     clicks (0 or 1 point) or tracking: three candidate masks, the best one kept
  sam2_decoder_single.onnx    two or more points: one mask
  sam2_decoder_candidates.onnx  a click's three candidate masks and their predicted IoU
  sam2_mask_pointer.onnx      a hand-corrected mask → its object pointer
  sam2_memory_encoder.onnx    a frame's result → its memory
  sam2_memory_attention.onnx  the current frame conditioned on up to 7 memories and 16 object pointers

Two changes make the graphs exportable without changing what they compute:
- Rotary position encoding is done with cos/sin instead of complex numbers (ONNX has no complex type).
- Memories and pointers go in fixed slots (7 and 16) with a validity flag each; empty slots are masked out of the
  attention, which gives the same result as leaving them out, and keeps every shape fixed.
`--check` compares each graph with the PyTorch model on random inputs.
"""

import argparse
import math
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F

MEM_SLOTS = 7
PTR_SLOTS = 16
TOKENS = 64 * 64
MEM_DIM = 64
HIDDEN = 256


def load(sam2_dir, checkpoint, config):
    sys.path.insert(0, sam2_dir)
    from sam2.build_sam import build_sam2_video_predictor

    model = build_sam2_video_predictor(config, checkpoint, device="cpu")
    model.eval()
    return model


# --- Rotary encoding without complex numbers --------------------------------------------------------------------

KEY_BIAS = {"value": None}


def patch_rope(model):
    from sam2.modeling.sam.transformer import RoPEAttention

    for module in model.modules():
        if isinstance(module, RoPEAttention):
            angle = torch.angle(module.freqs_cis.cpu())  # [tokens, head_dim / 2]
            module.register_buffer("rope_cos", torch.cos(angle), persistent=False)
            module.register_buffer("rope_sin", torch.sin(angle), persistent=False)

    def rotate(x, cos, sin):
        # x: [B, heads, N, d]; pairs (2i, 2i+1) rotated by the angle of token n, feature i.
        b, h, n, d = x.shape
        pairs = x.reshape(b, h, n, d // 2, 2)
        a, c = pairs[..., 0], pairs[..., 1]
        out = torch.stack([a * cos - c * sin, a * sin + c * cos], dim=-1)
        return out.reshape(b, h, n, d)

    def forward(self, q, k, v, num_k_exclude_rope=0):
        q = self._separate_heads(self.q_proj(q), self.num_heads)
        k = self._separate_heads(self.k_proj(k), self.num_heads)
        v = self._separate_heads(self.v_proj(v), self.num_heads)
        cos, sin = self.rope_cos, self.rope_sin
        q = rotate(q, cos, sin)
        num_k_rope = k.shape[-2] - num_k_exclude_rope
        repeat = num_k_rope // cos.shape[0]
        k_rope = rotate(k[:, :, :num_k_rope], cos.repeat(repeat, 1), sin.repeat(repeat, 1))
        k = torch.cat([k_rope, k[:, :, num_k_rope:]], dim=2) if num_k_exclude_rope > 0 else k_rope
        bias = KEY_BIAS["value"] if q.shape[-2] != k.shape[-2] else None
        out = F.scaled_dot_product_attention(q, k, v, attn_mask=bias)
        return self.out_proj(self._recombine_heads(out))

    RoPEAttention.forward = forward


# --- The graphs -------------------------------------------------------------------------------------------------

MEAN = torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1)
STD = torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1)


class Encoder(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, image):
        x = (image - MEAN) / STD
        out = self.m.forward_image(x)
        _, feats, pos, _ = self.m._prepare_backbone_features(out)
        f0 = feats[0].permute(1, 2, 0).reshape(1, 32, 256, 256)
        f1 = feats[1].permute(1, 2, 0).reshape(1, 64, 128, 128)
        vision = feats[2].permute(1, 2, 0).reshape(1, HIDDEN, 64, 64)
        vision_pos = pos[2].permute(1, 2, 0).reshape(1, HIDDEN, 64, 64)
        return f0, f1, vision, vision_pos


class Decoder(torch.nn.Module):
    """`pix_feat` is the memory-conditioned feature (or vision + no_mem_embed on a first click)."""

    def __init__(self, m, multimask):
        super().__init__()
        self.m, self.multimask = m, multimask

    def forward(self, pix_feat, feat0, feat1, points, labels):
        out = self.m._forward_sam_heads(
            backbone_features=pix_feat,
            point_inputs={"point_coords": points, "point_labels": labels},
            mask_inputs=None,
            high_res_features=[feat0, feat1],
            multimask_output=self.multimask,
        )
        _, _, ious, low, high, ptr, score = out
        best_iou = ious.max(dim=1, keepdim=True).values if self.multimask else ious
        return low, high, best_iou, ptr, score


class Candidates(torch.nn.Module):
    """All three of a click's candidate masks (part, larger part, whole) with their predicted IoU, so the caller can
    choose (the engine picks the one that best matches the edge model's object under the click)."""

    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, pix_feat, feat0, feat1, points, labels):
        out = self.m._forward_sam_heads(
            backbone_features=pix_feat,
            point_inputs={"point_coords": points, "point_labels": labels},
            mask_inputs=None,
            high_res_features=[feat0, feat1],
            multimask_output=True,
        )
        low_multi, _, ious, _, _, _, score = out
        return low_multi, ious, score


class NoMem(torch.nn.Module):
    """vision + no_mem_embed, for a first click (directly_add_no_mem_embed)."""

    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, vision):
        return vision + self.m.no_mem_embed.reshape(1, HIDDEN, 1, 1)


class MaskPointer(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, vision, feat0, feat1, mask):
        m = self.m
        mask = (mask > 0.5).float()
        _, _, _, _, _, ptr, _ = m._forward_sam_heads(
            backbone_features=vision, mask_inputs=m.mask_downsample(mask), high_res_features=[feat0, feat1])
        appearing = (mask.flatten(1).amax(dim=1, keepdim=True) > 0).float()
        ptr = appearing * ptr + (1 - appearing) * m.no_obj_ptr
        score = 20.0 * appearing - 10.0
        return ptr, score


class MemoryEncoder(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, vision, high_res_logits, object_score, binarize):
        m = self.m
        prob = torch.sigmoid(high_res_logits)
        hard = (high_res_logits > 0).float()
        mask = binarize * hard + (1 - binarize) * prob
        mask = mask * m.sigmoid_scale_for_mem_enc + m.sigmoid_bias_for_mem_enc
        out = m.memory_encoder(vision, mask, skip_mask_sigmoid=True)
        feats, pos = out["vision_features"], out["vision_pos_enc"][-1]
        appearing = (object_score > 0).float()
        feats = feats + (1 - appearing[..., None, None]) * m.no_obj_embed_spatial[..., None, None]
        return feats, pos


class MemoryAttention(torch.nn.Module):
    """mem_tpos: index into maskmem_tpos_enc (num_maskmem − t_pos − 1); ptr_pos: signed distance / t_diff_max."""

    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, vision, vision_pos, mem, mem_pos, mem_tpos, mem_valid, ptrs, ptr_pos, ptr_valid):
        from sam2.modeling.sam2_utils import get_1d_sine_pe

        m = self.m
        curr = vision.flatten(2).permute(2, 0, 1)
        curr_pos = vision_pos.flatten(2).permute(2, 0, 1)
        memory = mem.reshape(MEM_SLOTS, MEM_DIM, TOKENS).permute(0, 2, 1).reshape(MEM_SLOTS * TOKENS, 1, MEM_DIM)
        tpos = m.maskmem_tpos_enc[mem_tpos].reshape(MEM_SLOTS, 1, MEM_DIM)
        memory_pos = (mem_pos.reshape(MEM_SLOTS, MEM_DIM, TOKENS).permute(0, 2, 1) + tpos)
        memory_pos = memory_pos.reshape(MEM_SLOTS * TOKENS, 1, MEM_DIM)
        split = HIDDEN // MEM_DIM
        obj = ptrs.reshape(PTR_SLOTS, 1, split, MEM_DIM).permute(0, 2, 1, 3).flatten(0, 1)
        obj_pos = m.obj_ptr_tpos_proj(get_1d_sine_pe(ptr_pos, dim=HIDDEN))
        obj_pos = obj_pos.unsqueeze(1).repeat_interleave(split, dim=0)
        memory = torch.cat([memory, obj], dim=0)
        memory_pos = torch.cat([memory_pos, obj_pos], dim=0)
        valid = torch.cat([mem_valid.repeat_interleave(TOKENS), ptr_valid.repeat_interleave(split)])
        KEY_BIAS["value"] = ((1.0 - valid) * -1e9).reshape(1, 1, 1, -1)
        out = m.memory_attention(curr=[curr], curr_pos=[curr_pos], memory=memory, memory_pos=memory_pos,
                                 num_obj_ptr_tokens=PTR_SLOTS * split)
        KEY_BIAS["value"] = None
        return out.permute(1, 2, 0).reshape(1, HIDDEN, 64, 64)


def graphs(model):
    r = lambda *s: torch.randn(*s)
    f0, f1, v, vp = r(1, 32, 256, 256), r(1, 64, 128, 128), r(1, HIDDEN, 64, 64), r(1, HIDDEN, 64, 64)
    pts, labels = torch.tensor([[[512.0, 400.0]]]), torch.tensor([[1]], dtype=torch.int32)
    pts2, labels2 = torch.tensor([[[512.0, 400.0], [100.0, 100.0]]]), torch.tensor([[1, 0]], dtype=torch.int32)
    mem_valid = torch.tensor([1.0, 1, 1, 0, 0, 0, 0])
    ptr_valid = torch.zeros(PTR_SLOTS)
    ptr_valid[:5] = 1
    return [
        ("sam2_encoder", Encoder(model), (torch.rand(1, 3, 1024, 1024),), ["image"],
         ["feat0", "feat1", "vision", "vision_pos"], {}),
        ("sam2_no_memory", NoMem(model), (v,), ["vision"], ["pix_feat"], {}),
        ("sam2_decoder_multi", Decoder(model, True), (v, f0, f1, pts, labels),
         ["pix_feat", "feat0", "feat1", "points", "labels"], ["low_res", "high_res", "iou", "obj_ptr", "object_score"],
         {"points": {1: "n"}, "labels": {1: "n"}}),
        ("sam2_decoder_single", Decoder(model, False), (v, f0, f1, pts2, labels2),
         ["pix_feat", "feat0", "feat1", "points", "labels"], ["low_res", "high_res", "iou", "obj_ptr", "object_score"],
         {"points": {1: "n"}, "labels": {1: "n"}}),
        ("sam2_decoder_candidates", Candidates(model), (v, f0, f1, pts, labels),
         ["pix_feat", "feat0", "feat1", "points", "labels"], ["low_res", "iou", "object_score"],
         {"points": {1: "n"}, "labels": {1: "n"}}),
        ("sam2_mask_pointer", MaskPointer(model), (v, f0, f1, (torch.rand(1, 1, 1024, 1024) > 0.7).float()),
         ["vision", "feat0", "feat1", "mask"], ["obj_ptr", "object_score"], {}),
        ("sam2_memory_encoder", MemoryEncoder(model), (v, r(1, 1, 1024, 1024) * 5, torch.tensor([[3.0]]), torch.tensor(1.0)),
         ["vision", "high_res", "object_score", "binarize"], ["memory", "memory_pos"], {}),
        ("sam2_memory_attention", MemoryAttention(model),
         (v, vp, r(MEM_SLOTS, MEM_DIM, 64, 64) * mem_valid.view(-1, 1, 1, 1), r(MEM_SLOTS, MEM_DIM, 64, 64),
          torch.tensor([6, 5, 4, 0, 0, 0, 0]), mem_valid, r(PTR_SLOTS, HIDDEN) * ptr_valid.view(-1, 1),
          torch.linspace(0, 1, PTR_SLOTS), ptr_valid),
         ["vision", "vision_pos", "mem", "mem_pos", "mem_tpos", "mem_valid", "ptrs", "ptr_pos", "ptr_valid"],
         ["pix_feat"], {}),
    ]


def export(model, out_dir, check):
    import onnxruntime as ort

    os.makedirs(out_dir, exist_ok=True)
    # Fixed inputs: with random ones a mask can sit right on the decoder's stability threshold, where rounding
    # alone picks the other candidate.
    torch.manual_seed(0)
    items = graphs(model)
    # The legacy exporter leaves PyTorch in a state where the model's own later results differ (seen as a 17%
    # change in a memory-attention layer's output for the same input), so every reference is computed before
    # the first export.
    references = {}
    if check:
        with torch.no_grad():
            for name, module, args, _, _, _ in items:
                want = module(*args)
                references[name] = [w.numpy().copy() for w in (want if isinstance(want, tuple) else (want,))]
    for name, module, args, inputs, outputs, dynamic in items:
        path = os.path.join(out_dir, name + ".onnx")
        with torch.no_grad():
            torch.onnx.export(module, args, path, input_names=inputs, output_names=outputs,
                              dynamic_axes=dynamic or None, opset_version=17, dynamo=False)
        if check:
            session = ort.InferenceSession(path, providers=["CPUExecutionProvider"])
            # Inputs a graph doesn't use (the pointer needs no fine features) are dropped by the exporter.
            used = {i.name for i in session.get_inputs()}
            got = session.run(None, {n: a.numpy() for n, a in zip(inputs, args) if n in used})
            worst = max(float(np.abs(g - w).max() / (np.abs(w).max() + 1e-6)) for g, w in zip(got, references[name]))
            print(f"{name}: largest difference {worst:.2e} of the output's range")
            assert worst < 1e-3, name
        print(f"wrote {path} ({os.path.getsize(path) / 1e6:.1f} MB)")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--sam2", required=True)
    p.add_argument("--checkpoint", required=True)
    p.add_argument("--config", default="configs/sam2.1/sam2.1_hiera_t.yaml")
    p.add_argument("--out", default="out")
    p.add_argument("--check", action="store_true")
    a = p.parse_args()
    m = load(a.sam2, a.checkpoint, a.config)
    patch_rope(m)
    export(m, a.out, a.check)
