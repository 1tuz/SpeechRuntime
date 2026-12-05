#!/usr/bin/env python3
"""Convert the pinned Nemotron first Transformer layer TorchScript to CoreML.

Run with Python 3.12, NumPy 1.26.4, SciPy 1.13.1, PyTorch 2.7.1, and
coremltools 9.0. ``trace_first_layer.py`` creates the three input files.
This checks one layer, not the complete diarization model.
"""

from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import shutil
import time

import coremltools as ct
import numpy as np
import torch

SHAPE = (1, 132, 512)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def bytes_in(path: Path) -> int:
    return sum(file.stat().st_size for file in path.rglob("*") if file.is_file())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--trace", type=Path, required=True)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()

    inputs = np.fromfile(args.input, dtype=np.float32).reshape(SHAPE)
    reference = np.fromfile(args.reference, dtype=np.float32).reshape(SHAPE)
    traced = torch.jit.load(str(args.trace), map_location="cpu").eval()
    with torch.inference_mode():
        trace_output = traced(torch.from_numpy(inputs)).numpy()
    trace_error = np.abs(trace_output - reference)
    print(f"trace_sha256={sha256(args.trace)}")
    print(f"torch={torch.__version__} numpy={np.__version__} coremltools={ct.__version__}")
    print(f"trace_parity_mae={trace_error.mean():.9g} max={trace_error.max():.9g}")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    start = time.perf_counter()
    fp16 = ct.convert(
        traced,
        source="pytorch",
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="encoded_frames", shape=SHAPE)],
        minimum_deployment_target=ct.target.macOS14,
    )
    print(f"convert_seconds={time.perf_counter() - start:.3f}")
    fp16_path = args.out_dir / "first-layer-fp16.mlpackage"
    if fp16_path.exists():
        shutil.rmtree(fp16_path)
    fp16.save(str(fp16_path))

    config = ct.optimize.coreml.OptimizationConfig(
        global_config=ct.optimize.coreml.OpPalettizerConfig(
            mode="kmeans", nbits=8, weight_threshold=1
        )
    )
    start = time.perf_counter()
    palette = ct.optimize.coreml.palettize_weights(fp16, config=config)
    print(f"palette_seconds={time.perf_counter() - start:.3f}")
    palette_path = args.out_dir / "first-layer-kmeans8.mlpackage"
    if palette_path.exists():
        shutil.rmtree(palette_path)
    palette.save(str(palette_path))

    for label, path in (("fp16", fp16_path), ("kmeans8", palette_path)):
        model = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_ONLY)
        outputs = model.predict({"encoded_frames": inputs})
        if len(outputs) != 1:
            raise RuntimeError(f"Expected one CoreML output, got {list(outputs)}")
        values = np.asarray(next(iter(outputs.values())), dtype=np.float32)
        error = np.abs(values - reference)
        spec = model.get_spec()
        ops = [
            op.type
            for function in spec.mlProgram.functions.values()
            for block in function.block_specializations.values()
            for op in block.operations
        ]
        compiled_path = args.out_dir / f"first-layer-{label}.mlmodelc"
        if compiled_path.exists():
            shutil.rmtree(compiled_path)
        compiled = ct.models.utils.compile_model(str(path), destination_path=str(compiled_path))
        print(
            f"{label}_package_bytes={bytes_in(path)} compiled_bytes={bytes_in(Path(compiled))} "
            f"mae={error.mean():.9g} max={error.max():.9g} "
            f"lut_ops={ops.count('constexpr_lut_to_dense')}"
        )


if __name__ == "__main__":
    main()
