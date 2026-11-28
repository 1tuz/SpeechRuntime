"""Generate a small Rust-comparable fixture from Pipecat's pinned extractor."""

from __future__ import annotations

import json
import pathlib
import sys

import numpy as np

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from pipecat_whisper_features import compute_whisper_log_mel_features  # noqa: E402


def tone() -> np.ndarray:
    indices = np.arange(128_000, dtype=np.float32)
    t = indices / np.float32(16_000.0)
    f1 = np.float32(2.0 * np.pi * 440.0)
    f2 = np.float32(2.0 * np.pi * 997.0)
    return (
        np.float32(0.2) * np.sin(f1 * t)
        + np.float32(0.07) * np.sin(f2 * t)
    ).astype(np.float32)


def main() -> None:
    features = compute_whisper_log_mel_features(tone(), do_normalize=True)
    positions = [0, 10 * 800 + 23, 40 * 800 + 400, 79 * 800 + 799]
    flattened = features.reshape(-1)
    result = {
        "schema": "smart-turn-whisper-features/v1",
        "upstream": "pipecat-ai/pipecat@fed424ba855a51047036366603219edb461937e8",
        "extractor_sha256": "139b047d10dee42ad5b4894489012e515a882d8f5e2bffe8ad27b30728fc9968",
        "numpy": np.__version__,
        "input": "two-tone 440Hz+997Hz, 0.2+0.07 amplitude, 8s, 16kHz float32",
        "shape": list(features.shape),
        "positions": positions,
        "values": [float(flattened[i]) for i in positions],
        "min": float(features.min()),
        "max": float(features.max()),
        "mean": float(features.mean()),
        "std": float(features.std()),
    }
    destination = pathlib.Path(__file__).parents[1] / "fixtures" / "whisper_features_tone.json"
    destination.write_text(json.dumps(result, indent=2) + "\n")
    print(destination)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
