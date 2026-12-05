#!/usr/bin/env python3
"""Convert only Nemotron-3's official feature projection to FP16 and kmeans-8 CoreML."""
import argparse
import hashlib
import os
import shutil
import tarfile
import time

import coremltools as ct
import numpy as np
import torch
from torch import nn

NEMO_SHA256 = "867c53f552998f772e5b5e5c082962ae85ee7ca5669c2bc17d7f615133d4e96d"
WEIGHT_KEY = "encoder.pre_encode.proj.weight"
WEIGHT_SHAPE = (512, 1024)


class OfficialProjection(nn.Module):
    def __init__(self, weight: torch.Tensor):
        super().__init__()
        self.proj = nn.Linear(1024, 512, bias=False)
        with torch.no_grad():
            self.proj.weight.copy_(weight.float())

    def forward(self, stacked_features):
        return self.proj(stacked_features)


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def package_size(path: str) -> int:
    return sum(os.path.getsize(os.path.join(root, name))
               for root, _, names in os.walk(path) for name in names)


def lut_op_count(path: str) -> tuple[int, int]:
    spec = ct.models.MLModel(path, compute_units=ct.ComputeUnit.CPU_ONLY).get_spec()
    ops = [op.type for function in spec.mlProgram.functions.values()
           for block in function.block_specializations.values() for op in block.operations]
    return ops.count("constexpr_lut_to_dense"), len(ops)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--nemo", default="/tmp/Nemotron-3-Diarization-52a4326.nemo")
    parser.add_argument("--out-dir", default="/tmp/sr-nemotron-coreml/official-projection")
    parser.add_argument("--frames", type=int, default=132)
    args = parser.parse_args()

    actual_nemo_hash = sha256_file(args.nemo)
    if actual_nemo_hash != NEMO_SHA256:
        raise ValueError(f"checkpoint SHA-256 {actual_nemo_hash} != pinned {NEMO_SHA256}")
    with tarfile.open(args.nemo, "r:*") as archive:
        weight_file = archive.extractfile("model_weights.ckpt")
        if weight_file is None:
            raise FileNotFoundError("model_weights.ckpt missing from .nemo archive")
        state = torch.load(weight_file, map_location="cpu", weights_only=True)
    weight = state[WEIGHT_KEY]
    if tuple(weight.shape) != WEIGHT_SHAPE or weight.dtype != torch.bfloat16:
        raise ValueError(f"unexpected checkpoint tensor: shape={tuple(weight.shape)}, dtype={weight.dtype}")
    tensor_sha256 = hashlib.sha256(weight.contiguous().view(torch.uint8).numpy().tobytes()).hexdigest()
    print(f"checkpoint_sha256={actual_nemo_hash}")
    print(f"weight_key={WEIGHT_KEY} shape={tuple(weight.shape)} dtype={weight.dtype} params={weight.numel()}")
    print(f"weight_raw_sha256={tensor_sha256}")

    model = OfficialProjection(weight).eval()
    torch.manual_seed(20261204)
    example = torch.randn((1, args.frames, 1024), dtype=torch.float32)
    with torch.no_grad():
        expected = model(example).numpy()
    traced = torch.jit.trace(model, example)

    os.makedirs(args.out_dir, exist_ok=True)
    example.numpy().tofile(os.path.join(args.out_dir, "probe-input.f32"))
    expected.astype(np.float32).tofile(os.path.join(args.out_dir, "probe-reference.f32"))
    fp16_path = os.path.join(args.out_dir, "projection-fp16.mlpackage")
    palette_path = os.path.join(args.out_dir, "projection-kmeans8.mlpackage")
    for path in (fp16_path, palette_path):
        if os.path.isdir(path):
            shutil.rmtree(path)

    start = time.perf_counter()
    fp16 = ct.convert(
        traced,
        source="pytorch",
        inputs=[ct.TensorType(name="stacked_features", shape=(1, args.frames, 1024))],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS14,
    )
    print(f"torch_to_coreml_seconds={time.perf_counter() - start:.4f}")
    fp16.save(fp16_path)

    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpPalettizerConfig(
            mode="kmeans", nbits=8, weight_threshold=1
        )
    )
    start = time.perf_counter()
    palette = ct.optimize.coreml.palettize_weights(fp16, config=config)
    print(f"kmeans8_palettize_seconds={time.perf_counter() - start:.4f}")
    palette.save(palette_path)

    for label, path in (("fp16", fp16_path), ("kmeans8", palette_path)):
        model = ct.models.MLModel(path, compute_units=ct.ComputeUnit.CPU_ONLY)
        result = model.predict({"stacked_features": example.numpy()})
        output = next(iter(result.values()))
        np.asarray(output, dtype=np.float32).tofile(os.path.join(args.out_dir, f"probe-output-{label}-python.f32"))
        error = np.asarray(output, dtype=np.float32) - expected
        lut_count, op_count = lut_op_count(path)
        print(
            f"{label}_package_bytes={package_size(path)} "
            f"lut_ops={lut_count}/{op_count} output_shape={tuple(output.shape)} "
            f"mae={np.abs(error).mean():.9g} max_abs={np.abs(error).max():.9g} "
            f"rmse={np.sqrt(np.mean(error**2)):.9g}"
        )
        compiled_path = os.path.join(args.out_dir, f"projection-{label}.mlmodelc")
        if os.path.isdir(compiled_path):
            shutil.rmtree(compiled_path)
        compiled_path = ct.models.utils.compile_model(path, destination_path=compiled_path)
        print(f"{label}_compiled_path={compiled_path} compiled_bytes={package_size(compiled_path)}")


if __name__ == "__main__":
    main()
