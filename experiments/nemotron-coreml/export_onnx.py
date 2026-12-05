#!/usr/bin/env python3
"""Export the pinned Nemotron 3 diarization checkpoint to a streaming ONNX graph.

This is an isolated conversion experiment. It does not modify the runtime or the
upstream NeMo installation. See README.md for the source/checkpoint revisions.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import types
from pathlib import Path

# The .nemo checkpoint is a trusted, locally pinned NVIDIA artifact. NeMo 3.1's
# restore path uses torch.load without explicitly specifying weights_only.
os.environ.setdefault("TORCH_FORCE_NO_WEIGHTS_ONLY_LOAD", "1")

import onnx
import torch
import nemo
from nemo.collections.asr.models import SortformerEncLabelModel

PINNED_CHECKPOINT_SHA256 = "867c53f552998f772e5b5e5c082962ae85ee7ca5669c2bc17d7f615133d4e96d"
PINNED_NEMO_SPEECH_COMMIT = "7cf9190a1a6471c4dd1696e80b9755eb2c17a303"
PINNED_SOURCE_FILE_SHA256 = {
    "collections/asr/models/sortformer_diar_models.py": "d50bb9448bec5cd8b35c18129e2c6a9ce0ac938ea3d7fea2a0668a540e4b6f16",
    "collections/asr/modules/transformer_encoder.py": "e06aa00a3a87fbbc75ab5277eb40f61f3543b262a67ca15ee4dfa874de0fc20a",
    "collections/asr/modules/transformer_encoder_utils.py": "1de045b6db9671406ed37f236495085ef2394443aabfa84549f190e95890ef7a",
    "core/classes/exportable.py": "9fa77b1a0d60f6a4b27bf9092cc19e8b9291662f1807fc783b3a32525b9201bf",
}


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", type=Path, required=True, help="Pinned official .nemo checkpoint")
    parser.add_argument("--output", type=Path, required=True, help="Destination .onnx path")
    parser.add_argument(
        "--allow-unverified-checkpoint",
        action="store_true",
        help="Allow a checkpoint whose SHA-256 differs from the pinned official artifact",
    )
    parser.add_argument(
        "--geometry",
        choices=("checkpoint-default", "c128"),
        default="checkpoint-default",
        help="Use checkpoint streaming dimensions, or the optional c128/fifo geometry",
    )
    return parser.parse_args()


def patched_frontend_encoder(
    self: SortformerEncLabelModel,
    processed_signal: torch.Tensor,
    processed_signal_length: torch.Tensor,
    bypass_pre_encode: bool = False,
) -> tuple[torch.Tensor, torch.Tensor]:
    """Use the upstream encoder's explicit-export mask construction.

    NeMo's ``forward_for_export`` currently calls ``frontend_encoder``, whose
    normal encoder forward builds a FlexAttention BlockMask. The encoder has an
    existing ``for_export=True`` path that builds an equivalent boolean mask
    without BlockMask/vmap, so this instance-local wrapper routes only that call
    through the provided path and preserves the same projection/layout.
    """
    encoded, lengths = self.encoder.forward_internal(
        processed_signal,
        processed_signal_length,
        bypass_pre_encode=bypass_pre_encode,
        for_export=True,
    )
    encoded = encoded.transpose(1, 2)
    if self.sortformer_modules.encoder_proj is not None:
        encoded = self.sortformer_modules.encoder_proj(encoded)
    return encoded, lengths


def set_c128_geometry(model: SortformerEncLabelModel) -> None:
    """Set the optional 128-frame chunk geometry before generating example inputs."""
    modules = model.sortformer_modules
    modules.chunk_len = 128
    modules.chunk_right_context = 4
    modules.fifo_len = 40
    modules.spkcache_len = 264
    modules.spkcache_update_period = 40


def compare_outputs(
    reference: tuple[torch.Tensor, ...], candidate: tuple[torch.Tensor, ...]
) -> list[float]:
    if len(reference) != len(candidate):
        raise RuntimeError(f"Output count changed: {len(reference)} vs {len(candidate)}")
    max_diffs: list[float] = []
    for index, (expected, actual) in enumerate(zip(reference, candidate, strict=True)):
        if expected.shape != actual.shape or expected.dtype != actual.dtype:
            raise RuntimeError(
                f"Output {index} metadata differs: {tuple(expected.shape)}/{expected.dtype} "
                f"vs {tuple(actual.shape)}/{actual.dtype}"
            )
        difference = (expected.float() - actual.float()).abs()
        max_difference = float(difference.max().item()) if difference.numel() else 0.0
        max_diffs.append(max_difference)
        torch.testing.assert_close(expected, actual, rtol=0.0, atol=1e-6)
    return max_diffs


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def verify_pinned_source() -> None:
    nemo_root = Path(nemo.__file__).resolve().parent
    mismatches = []
    for relative_path, expected_sha in PINNED_SOURCE_FILE_SHA256.items():
        path = nemo_root / relative_path
        actual_sha = sha256_file(path)
        if actual_sha != expected_sha:
            mismatches.append(f"{relative_path}: expected {expected_sha}, got {actual_sha}")
    if mismatches:
        raise RuntimeError(
            f"NeMo source does not match pinned Speech commit {PINNED_NEMO_SPEECH_COMMIT}: "
            + "; ".join(mismatches)
        )


def main() -> None:
    args = parse_args()
    if not args.checkpoint.is_file():
        raise FileNotFoundError(args.checkpoint)
    if args.output.suffix.lower() != ".onnx":
        raise ValueError("Output must end in .onnx")

    verify_pinned_source()
    checkpoint_sha = sha256_file(args.checkpoint)
    if checkpoint_sha != PINNED_CHECKPOINT_SHA256 and not args.allow_unverified_checkpoint:
        raise RuntimeError(
            f"Checkpoint SHA-256 mismatch: expected {PINNED_CHECKPOINT_SHA256}, got {checkpoint_sha}. "
            "Pass --allow-unverified-checkpoint only if this alternate artifact is intentional."
        )

    model = SortformerEncLabelModel.restore_from(str(args.checkpoint), map_location="cpu").eval()
    if args.geometry == "c128":
        set_c128_geometry(model)

    inputs = model.streaming_input_examples(batch_size=1)
    with torch.inference_mode():
        reference = model.forward_for_export(*inputs)

    # This monkeypatch is confined to this model instance/process.
    model.frontend_encoder = types.MethodType(patched_frontend_encoder, model)
    with torch.inference_mode():
        candidate = model.forward_for_export(*inputs)
    max_diffs = compare_outputs(reference, candidate)

    args.output.parent.mkdir(parents=True, exist_ok=True)
    exported_paths, descriptions = model.streaming_export(str(args.output), input_example=inputs)
    if len(exported_paths) != 1:
        raise RuntimeError(f"Expected one ONNX output, got {exported_paths}")

    onnx.checker.check_model(str(args.output))
    graph = onnx.load(str(args.output), load_external_data=False).graph

    print(f"checkpoint={args.checkpoint}")
    print(f"checkpoint_sha256={checkpoint_sha}")
    print(f"nemo_speech_commit={PINNED_NEMO_SPEECH_COMMIT}")
    print(f"torch_version={torch.__version__} nemo_version={nemo.__version__} onnx_version={onnx.__version__}")
    print(f"geometry={args.geometry}")
    print(f"source_api={type(model).__module__}.{type(model).__name__}.streaming_export")
    print(f"parity_max_abs={max_diffs}")
    print(f"onnx={args.output} bytes={args.output.stat().st_size} checker=ok")
    print(f"description={descriptions[0]}")
    print(f"inputs={[(v.name, [d.dim_value or d.dim_param for d in v.type.tensor_type.shape.dim]) for v in graph.input]}")
    print(f"outputs={[(v.name, [d.dim_value or d.dim_param for d in v.type.tensor_type.shape.dim]) for v in graph.output]}")


if __name__ == "__main__":
    main()
