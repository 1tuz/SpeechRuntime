#!/usr/bin/env python3
"""Developer/CI-only export of official GigaAM-v4 RNN-T full-context graphs.

This is not part of Speech Runtime's installed application or inference path.
Run in an isolated environment with GigaAM's pinned-source dependencies installed.
The output manifest records the exported bytes; pin it in the runtime catalog
only after validating the native implementation and the release artifact.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

UPSTREAM = "e9bbf2e773eedd217c6f0d3b89b9728c41332b7d"
MODEL = "v4_rnnt"
REQUIRED = {
    "v4_rnnt_encoder.onnx", "v4_rnnt_advance.onnx", "v4_rnnt.yaml",
    "v4_rnnt_e2e_tokenizer.model", "v4_rnnt_raw_tokenizer.model",
}


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path, help="Checkout of official GigaAM")
    parser.add_argument("--output", required=True, type=Path, help="New output directory")
    parser.add_argument("--cache", type=Path, help="Optional existing official checkpoint cache")
    args = parser.parse_args()
    source = args.source.resolve(strict=True)
    output = args.output.resolve()
    if output.exists():
        parser.error("--output must be a new directory")
    actual = subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True).strip()
    if actual != UPSTREAM:
        parser.error(f"GigaAM checkout must be {UPSTREAM}, found {actual}")
    if subprocess.check_output(["git", "-C", str(source), "status", "--porcelain"], text=True).strip():
        parser.error("GigaAM checkout must be clean")
    sys.path.insert(0, str(source))
    import gigaam
    import onnx
    import torch

    if not Path(gigaam.__file__).resolve().is_relative_to(source):
        raise RuntimeError("Wrong GigaAM source imported")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="gigaam-v4-export-", dir=output.parent) as temp:
        stage = Path(temp) / "bundle"
        stage.mkdir()
        model = gigaam.load_model(MODEL, device="cpu", fp16_encoder=False,
                                  download_root=str(args.cache.resolve()) if args.cache else None)
        model.to_onnx(str(stage), dtype=torch.float32)
        missing = REQUIRED - {path.name for path in stage.iterdir() if path.is_file()}
        if missing:
            raise RuntimeError(f"Incomplete official export: {sorted(missing)}")
        # Validate graph structure, including any external tensor data in stage.
        for path in sorted(stage.glob("*.onnx")):
            onnx.checker.check_model(str(path))
        shutil.copyfile(source / "LICENSE", stage / "LICENSE")
        assets = []
        for path in sorted(stage.rglob("*")):
            if path.is_symlink():
                raise RuntimeError(f"Unexpected symlink in export: {path}")
            if path.is_file():
                assets.append({"path": path.relative_to(stage).as_posix(),
                               "bytes": path.stat().st_size, "sha256": sha256(path)})
        manifest = {"schema": 1, "model_id": "gigaam-v4-rnnt", "upstream_git": UPSTREAM,
                    "upstream_model": MODEL, "precision": "fp32", "format": "onnx-full-context",
                    "assets": assets}
        (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        if output.exists():
            raise FileExistsError(output)
        stage.rename(output)
    print(f"Exported {output}; native inference is not yet validated")


if __name__ == "__main__":
    main()
