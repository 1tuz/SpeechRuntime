#!/usr/bin/env python3
"""Compare a pre-exported c128 ONNX graph with the pinned NeMo PyTorch model."""

from __future__ import annotations

import argparse
import os
import types
from pathlib import Path

os.environ.setdefault("TORCH_FORCE_NO_WEIGHTS_ONLY_LOAD", "1")

import numpy as np
import onnxruntime as ort
import torch
from nemo.collections.asr.models import SortformerEncLabelModel

from export_onnx import (
    PINNED_CHECKPOINT_SHA256,
    PINNED_NEMO_SPEECH_COMMIT,
    patched_frontend_encoder,
    set_c128_geometry,
    sha256_file,
    verify_pinned_source,
)

SEED = 20261204
MAX_PREDICTION_ABS_ERROR = 2e-5
MAX_EMBEDDING_ABS_ERROR = 2e-5


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True, help="Pinned official .nemo checkpoint")
    parser.add_argument("--onnx", type=Path, required=True, help="Existing c128 ONNX graph")
    parser.add_argument(
        "--allow-unverified-checkpoint",
        action="store_true",
        help="Allow a checkpoint whose SHA-256 differs from the pinned official artifact",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    if not args.checkpoint.is_file():
        raise FileNotFoundError(args.checkpoint)
    if not args.onnx.is_file():
        raise FileNotFoundError(args.onnx)

    verify_pinned_source()
    checkpoint_sha = sha256_file(args.checkpoint)
    if checkpoint_sha != PINNED_CHECKPOINT_SHA256 and not args.allow_unverified_checkpoint:
        raise RuntimeError(
            f"Checkpoint SHA-256 mismatch: expected {PINNED_CHECKPOINT_SHA256}, got {checkpoint_sha}"
        )

    # Preserve the input generation order used for the measured validation run:
    # model initialization consumes RNG before streaming_input_examples().
    torch.manual_seed(SEED)
    model = SortformerEncLabelModel.restore_from(str(args.checkpoint), map_location="cpu").eval()
    set_c128_geometry(model)
    inputs = model.streaming_input_examples(batch_size=1)
    model.frontend_encoder = types.MethodType(patched_frontend_encoder, model)
    with torch.inference_mode():
        expected = model.forward_for_export(*inputs)

    input_names = ("chunk", "chunk_lengths", "spkcache", "spkcache_lengths", "fifo", "fifo_lengths")
    feed = {
        name: value.detach().cpu().numpy()
        for name, value in zip(input_names, inputs, strict=True)
    }
    session = ort.InferenceSession(str(args.onnx), providers=["CPUExecutionProvider"])
    actual = session.run(None, feed)
    if len(actual) != 3 or len(expected) != 3:
        raise RuntimeError(f"Expected three outputs, got ONNX={len(actual)} PyTorch={len(expected)}")

    output_names = [output.name for output in session.get_outputs()]
    maximum_errors: list[float] = []
    for index, (reference, candidate) in enumerate(zip(expected, actual, strict=True)):
        reference_array = reference.detach().cpu().numpy()
        if reference_array.shape != candidate.shape:
            raise AssertionError(
                f"Output {index} shape mismatch: PyTorch {reference_array.shape}, ONNX {candidate.shape}"
            )
        if reference_array.dtype != candidate.dtype:
            raise AssertionError(
                f"Output {index} dtype mismatch: PyTorch {reference_array.dtype}, ONNX {candidate.dtype}"
            )
        difference = np.abs(reference_array.astype(np.float64) - candidate.astype(np.float64))
        maximum_error = float(difference.max()) if difference.size else 0.0
        maximum_errors.append(maximum_error)
        print(
            f"output[{index}] name={output_names[index]} shape={candidate.shape} "
            f"dtype={candidate.dtype} max_abs_error={maximum_error:.10g}"
        )
        if index == 2:
            np.testing.assert_array_equal(reference_array, candidate)
        else:
            tolerance = MAX_PREDICTION_ABS_ERROR if index == 0 else MAX_EMBEDDING_ABS_ERROR
            np.testing.assert_allclose(reference_array, candidate, rtol=1e-4, atol=tolerance)

    expected_shapes = (
        (1, 436, 8),
        (1, 132, 512),
        (1,),
    )
    actual_shapes = tuple(tuple(value.shape) for value in actual)
    if actual_shapes != expected_shapes:
        raise AssertionError(f"Unexpected c128 output shapes: {actual_shapes}; expected {expected_shapes}")

    print(f"checkpoint_sha256={checkpoint_sha}")
    print(f"nemo_speech_commit={PINNED_NEMO_SPEECH_COMMIT}")
    print(f"torch_version={torch.__version__} onnxruntime_version={ort.__version__}")
    print(f"seed={SEED} provider=CPUExecutionProvider onnx={args.onnx} onnx_sha256={sha256_file(args.onnx)}")
    print(f"ORT_PARITY=PASS max_abs_errors={maximum_errors}")


if __name__ == "__main__":
    main()
