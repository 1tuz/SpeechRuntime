#!/usr/bin/env python3
"""Convert the fixed-shape Nemotron 3 split TorchScript to CoreML.

Run ``trace_full_split.py`` first in the pinned NeMo environment. Conversion
uses Python 3.12, NumPy 1.26.4, SciPy 1.13.1, PyTorch 2.7.1, and CoreMLTools
9.0. Keep ``fp16`` and ``palette`` stages separate so a failed optimization
does not repeat the expensive source conversion.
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

INPUT_SHAPE = (1, 436, 512)
LOW_SHAPE = (1, 436, 8)
HIGH_SHAPE = (1, 3488, 8)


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
    parser.add_argument("stage", choices=("fp16", "fp32", "palette", "encoder-palette", "encoder-palette-fp32", "compile", "verify"))
    parser.add_argument("--trace", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    fp16_path = args.out_dir / "nemotron-c128-fp16.mlpackage"
    fp32_path = args.out_dir / "nemotron-c128-fp32.mlpackage"
    palette_path = args.out_dir / "nemotron-c128-kmeans8.mlpackage"
    encoder_palette_path = args.out_dir / "nemotron-c128-encoder-kmeans8.mlpackage"
    encoder_fp32_palette_path = args.out_dir / "nemotron-c128-encoder-kmeans8-head-fp32.mlpackage"
    print(f"trace_sha256={sha256(args.trace)}")
    print(f"torch={torch.__version__} numpy={np.__version__} coremltools={ct.__version__}")

    if args.stage in ("fp16", "fp32"):
        traced = torch.jit.load(str(args.trace), map_location="cpu").eval()
        start = time.perf_counter()
        model = ct.convert(
            traced,
            source="pytorch",
            convert_to="mlprogram",
            inputs=[
                ct.TensorType(name="packed", shape=INPUT_SHAPE),
                ct.TensorType(name="lengths", shape=(1,), dtype=np.int32),
            ],
            outputs=[
                ct.TensorType(name="speaker_preds"),
                ct.TensorType(name="speaker_preds_10ms"),
            ],
            minimum_deployment_target=ct.target.macOS14,
            compute_precision=ct.precision.FLOAT32 if args.stage == "fp32" else ct.precision.FLOAT16,
            skip_model_load=True,
        )
        output_path = fp32_path if args.stage == "fp32" else fp16_path
        if output_path.exists():
            shutil.rmtree(output_path)
        model.save(str(output_path))
        print(f"{args.stage}_convert_seconds={time.perf_counter() - start:.3f}")
        print(f"{args.stage}_package_bytes={bytes_in(output_path)}")

    elif args.stage in ("palette", "encoder-palette", "encoder-palette-fp32"):
        source_path = fp32_path if args.stage == "encoder-palette-fp32" else fp16_path
        if not source_path.is_dir():
            raise FileNotFoundError(source_path)
        model = ct.models.MLModel(str(source_path), skip_model_load=True)
        excluded: dict[str, None] = {}
        if args.stage.startswith("encoder-palette"):
            spec = model.get_spec()
            for function in spec.mlProgram.functions.values():
                for block in function.block_specializations.values():
                    for op in block.operations:
                        if "weight" not in op.inputs:
                            continue
                        weight_name = op.inputs["weight"].arguments[0].name
                        if weight_name.startswith("parts_"):
                            name = op.attributes["name"].immediateValue.tensor.strings.values[0]
                            excluded[name] = None
            if len(excluded) != 4:
                raise RuntimeError(f"Expected four unpalettized projection/head ops, got {sorted(excluded)}")
            print(f"unpalettized_fp16_ops={sorted(excluded)}")
        config = ct.optimize.coreml.OptimizationConfig(
            global_config=ct.optimize.coreml.OpPalettizerConfig(
                mode="kmeans", nbits=8, weight_threshold=1
            ),
            op_name_configs=excluded,
        )
        start = time.perf_counter()
        palette = ct.optimize.coreml.palettize_weights(model, config=config)
        output_path = {
            "palette": palette_path,
            "encoder-palette": encoder_palette_path,
            "encoder-palette-fp32": encoder_fp32_palette_path,
        }[args.stage]
        if output_path.exists():
            shutil.rmtree(output_path)
        palette.save(str(output_path))
        print(f"palette_seconds={time.perf_counter() - start:.3f}")
        print(f"palette_package_bytes={bytes_in(output_path)}")

    elif args.stage == "compile":
        for label, path in (("fp16", fp16_path), ("fp32", fp32_path), ("kmeans8", palette_path), ("encoder-kmeans8", encoder_palette_path), ("encoder-kmeans8-head-fp32", encoder_fp32_palette_path)):
            if not path.is_dir():
                continue
            compiled_path = args.out_dir / f"nemotron-c128-{label}.mlmodelc"
            if compiled_path.exists():
                shutil.rmtree(compiled_path)
            start = time.perf_counter()
            compiled = ct.models.utils.compile_model(str(path), destination_path=str(compiled_path))
            print(f"{label}_compile_seconds={time.perf_counter() - start:.3f}")
            print(f"{label}_modelc_bytes={bytes_in(Path(compiled))}")

    else:
        data_dir = args.trace.parent
        packed = np.fromfile(data_dir / "packed.f32", dtype=np.float32).reshape(INPUT_SHAPE)
        lengths = np.fromfile(data_dir / "lengths.i64", dtype=np.int64).astype(np.int32)
        expected = {
            "speaker_preds": np.fromfile(data_dir / "speaker_preds.f32", dtype=np.float32).reshape(LOW_SHAPE),
            "speaker_preds_10ms": np.fromfile(data_dir / "speaker_preds_10ms.f32", dtype=np.float32).reshape(HIGH_SHAPE),
        }
        for label, path in (("fp16", fp16_path), ("fp32", fp32_path), ("kmeans8", palette_path), ("encoder-kmeans8", encoder_palette_path), ("encoder-kmeans8-head-fp32", encoder_fp32_palette_path)):
            if not path.is_dir():
                continue
            model = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_ONLY)
            actual = model.predict({"packed": packed, "lengths": lengths})
            for name, reference in expected.items():
                error = np.abs(np.asarray(actual[name], dtype=np.float32) - reference)
                print(f"{label}_{name}_mae={error.mean():.9g} max={error.max():.9g}")


if __name__ == "__main__":
    main()
