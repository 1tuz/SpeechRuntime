#!/usr/bin/env python3
"""Restore the official checkpoint with pinned NeMo source and trace encoder layer 0."""
import argparse
import hashlib
import os
import tarfile

import numpy as np
import torch
from torch import nn
from nemo.collections.asr.models import SortformerEncLabelModel

NEMO_SHA256 = "867c53f552998f772e5b5e5c082962ae85ee7ca5669c2bc17d7f615133d4e96d"


class FirstTransformerLayer(nn.Module):
    def __init__(self, layer):
        super().__init__()
        self.layer = layer
        self.register_buffer("valid_mask", torch.ones((1, 1, 132, 132), dtype=torch.bool))

    def forward(self, encoded_frames):
        return self.layer(encoded_frames, attn_mask=self.valid_mask)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--nemo", default="/tmp/Nemotron-3-Diarization-52a4326.nemo")
    parser.add_argument("--out-dir", default="/tmp/sr-nemotron-coreml/first-layer")
    args = parser.parse_args()
    checkpoint_hash = sha256_file(args.nemo)
    if checkpoint_hash != NEMO_SHA256:
        raise ValueError(f"checkpoint SHA-256 {checkpoint_hash} != pinned {NEMO_SHA256}")
    with tarfile.open(args.nemo, "r:*") as archive:
        weights_file = archive.extractfile("model_weights.ckpt")
        if weights_file is None:
            raise FileNotFoundError("model_weights.ckpt missing from .nemo archive")
        state = torch.load(weights_file, map_location="cpu", weights_only=True)
    tensor = state["encoder.layers.0.attn.w_qkv.weight"]
    raw_hash = hashlib.sha256(tensor.contiguous().view(torch.uint8).numpy().tobytes()).hexdigest()
    del state
    print(f"checkpoint_sha256={checkpoint_hash}")
    print(f"encoder.layers.0.attn.w_qkv.weight shape={tuple(tensor.shape)} dtype={tensor.dtype} raw_sha256={raw_hash}")
    del tensor

    model = SortformerEncLabelModel.restore_from(args.nemo, map_location="cpu").eval()
    layer = model.encoder.layers[0].float().eval()
    wrapper = FirstTransformerLayer(layer).eval()
    torch.manual_seed(20261204)
    example = torch.randn((1, 132, 512), dtype=torch.float32)
    with torch.no_grad():
        reference = wrapper(example)
    trace = torch.jit.trace(wrapper, example, strict=False)
    os.makedirs(args.out_dir, exist_ok=True)
    module_path = os.path.join(args.out_dir, "official-first-layer.pt")
    trace.save(module_path)
    example.numpy().tofile(os.path.join(args.out_dir, "first-layer-input.f32"))
    reference.numpy().tofile(os.path.join(args.out_dir, "first-layer-reference.f32"))
    print(f"parameters={sum(p.numel() for p in layer.parameters())} input_shape={tuple(example.shape)}")
    print(f"reference_output_shape={tuple(reference.shape)} module_bytes={os.path.getsize(module_path)}")


if __name__ == "__main__":
    main()
