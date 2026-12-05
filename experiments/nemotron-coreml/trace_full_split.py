#!/usr/bin/env python3
"""Trace the official Nemotron 3 encoder and diarization head at fixed c128 shape.

This isolates the neural graph behind the published split CoreML interface. It
does not export audio preprocessing or the host speaker-cache update algorithm.
Run with the pinned NeMo Speech source and checkpoint; output stays outside Git.
"""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path

os.environ.setdefault("TORCH_FORCE_NO_WEIGHTS_ONLY_LOAD", "1")

import torch
from torch import nn
from nemo.collections.asr.models import SortformerEncLabelModel

CHECKPOINT_SHA256 = "867c53f552998f772e5b5e5c082962ae85ee7ca5669c2bc17d7f615133d4e96d"
PACKED_FRAMES = 436
WIDTH = 512
SPEAKERS = 8
UPSAMPLE = 8


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


class SplitStep(nn.Module):
    def __init__(self, model: SortformerEncLabelModel):
        super().__init__()
        self.encoder = model.encoder
        self.parts = model.sortformer_modules

    def forward(self, packed: torch.Tensor, lengths: torch.Tensor):
        encoded, output_lengths = self.encoder.forward_internal(
            packed, lengths, bypass_pre_encode=True, for_export=True
        )
        encoded = encoded.transpose(1, 2)
        if self.parts.encoder_proj is not None:
            encoded = self.parts.encoder_proj(encoded)
        frame_mask = (
            torch.arange(PACKED_FRAMES, device=packed.device).unsqueeze(0)
            < output_lengths.unsqueeze(1)
        )
        hidden = self.parts.upsample_hidden(encoded)
        logits = self.parts.forward_speaker_logits(hidden)
        high_res = torch.sigmoid(logits) * frame_mask.repeat_interleave(UPSAMPLE, dim=1).unsqueeze(-1)
        low_res = self.parts.downsample_preds(high_res, UPSAMPLE)
        return low_res, high_res


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nemo", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    actual = sha256(args.nemo)
    if actual != CHECKPOINT_SHA256:
        raise ValueError(f"Checkpoint SHA-256 mismatch: {actual}")
    args.out_dir.mkdir(parents=True, exist_ok=True)

    model = SortformerEncLabelModel.restore_from(str(args.nemo), map_location="cpu").float().eval()
    wrapper = SplitStep(model).eval()
    torch.manual_seed(20261205)
    packed = torch.randn((1, PACKED_FRAMES, WIDTH), dtype=torch.float32)
    lengths = torch.tensor([PACKED_FRAMES], dtype=torch.int64)
    with torch.inference_mode():
        low_ref, high_ref = wrapper(packed, lengths)
    if tuple(low_ref.shape) != (1, PACKED_FRAMES, SPEAKERS):
        raise RuntimeError(f"Unexpected low-resolution shape: {tuple(low_ref.shape)}")
    if tuple(high_ref.shape) != (1, PACKED_FRAMES * UPSAMPLE, SPEAKERS):
        raise RuntimeError(f"Unexpected high-resolution shape: {tuple(high_ref.shape)}")

    traced = torch.jit.trace(wrapper, (packed, lengths), strict=False)
    with torch.inference_mode():
        low_trace, high_trace = traced(packed, lengths)
    low_error = (low_ref - low_trace).abs().max().item()
    high_error = (high_ref - high_trace).abs().max().item()
    torch.testing.assert_close(low_ref, low_trace, atol=1e-5, rtol=0)
    torch.testing.assert_close(high_ref, high_trace, atol=1e-5, rtol=0)

    trace_path = args.out_dir / "nemotron-c128-split.pt"
    traced.save(str(trace_path))
    packed.numpy().tofile(args.out_dir / "packed.f32")
    lengths.numpy().tofile(args.out_dir / "lengths.i64")
    low_ref.numpy().tofile(args.out_dir / "speaker_preds.f32")
    high_ref.numpy().tofile(args.out_dir / "speaker_preds_10ms.f32")
    print(f"checkpoint_sha256={actual}")
    print(f"trace={trace_path} bytes={trace_path.stat().st_size} sha256={sha256(trace_path)}")
    print(f"parameters={sum(p.numel() for p in wrapper.parameters())}")
    print(f"low_shape={tuple(low_ref.shape)} high_shape={tuple(high_ref.shape)}")
    print(f"trace_parity_max_abs_low={low_error:.9g} high={high_error:.9g}")


if __name__ == "__main__":
    main()
