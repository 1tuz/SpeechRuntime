#!/usr/bin/env python3
"""Fetch only the published c128 split W8A8 CoreML bundle and host-side tensors."""
import argparse
import hashlib
import os
import tempfile
import urllib.request

REPO = "FluidInference/nemotron-3-diarization-coreml"
REVISION = "25a90f97f254428d4b30374b76af9c74fdee8327"
FILES = {
    "split/Nemotron3Diarizer_c128_split_w8a8.mlmodelc/model.mil": (
        "c128_split_w8a8.mlmodelc/model.mil", 759134,
        "fdc429dae043fd0e10c9c91408a6002df6b90c71ef5c30877c56f7796abb6c53"),
    "split/Nemotron3Diarizer_c128_split_w8a8.mlmodelc/coremldata.bin": (
        "c128_split_w8a8.mlmodelc/coremldata.bin", 605,
        "777c6c6240baef5973b99b6984e9bb3a1f6a4812de28d3c65317be8911491421"),
    "split/Nemotron3Diarizer_c128_split_w8a8.mlmodelc/analytics/coremldata.bin": (
        "c128_split_w8a8.mlmodelc/analytics/coremldata.bin", 243,
        "9522ac23edf90deb9bc4d3ef97ca435a90df499d346c4806351784b5a8decb60"),
    "split/Nemotron3Diarizer_c128_split_w8a8.mlmodelc/weights/weight.bin": (
        "c128_split_w8a8.mlmodelc/weights/weight.bin", 99249792,
        "9a4c5de6ba011560713206b76c357d99ee596d1f1a58c66368b82834f9e12f95"),
    "learnable_sil_emb.bin": (
        "learnable_sil_emb.bin", 2048,
        "d4417b3c0eabdf7c47032fac2b5b5a7ee83d819a6ddda8fd8eaf74e2b5cc4ac7"),
    "pre_encode_proj_t.bin": (
        "pre_encode_proj_t.bin", 2097152,
        "eb15b89e7af9813331a7d8db02e83e30bf97463d272c748e72086bafd4e81c60"),
    "README.md": (
        "UPSTREAM_README.md", 7948,
        "a091d8d252882018a82593cafdd8020b924102b2d9b8d38a0db0c57413e84115"),
    "CONVERSION_NOTES.md": (
        "CONVERSION_NOTES.md", 16803,
        "2caef2025f0cadee7a7cce1643f9f2af17c6293418bd3d016c377cbeb947dfa1"),
    "BENCHMARKS.md": (
        "UPSTREAM_BENCHMARKS.md", 7328,
        "9c8706f915daa4fdc5e170c5ac9a4f9ae93ed66b91d65b4e3e53138356a3242e"),
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dest", default="/tmp/sr-nemotron-coreml")
    args = parser.parse_args()
    base = f"https://huggingface.co/{REPO}/resolve/{REVISION}/"
    for source, (relative, expected_size, expected_hash) in FILES.items():
        path = os.path.join(args.dest, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        if os.path.exists(path):
            with open(path, "rb") as existing_file:
                existing_hash = hashlib.sha256(existing_file.read()).hexdigest()
            if os.path.getsize(path) == expected_size and existing_hash == expected_hash:
                print(f"{relative}\t{expected_size}\t{expected_hash}\tverified-existing")
                continue
        request = urllib.request.Request(base + source, headers={"User-Agent": "Speech-Runtime-nemotron-experiment"})
        digest = hashlib.sha256()
        size = 0
        fd, partial_path = tempfile.mkstemp(prefix=".download-", dir=os.path.dirname(path))
        try:
            with urllib.request.urlopen(request, timeout=180) as response, os.fdopen(fd, "wb") as output:
                while True:
                    block = response.read(1024 * 1024)
                    if not block:
                        break
                    output.write(block)
                    digest.update(block)
                    size += len(block)
            actual_hash = digest.hexdigest()
            if size != expected_size or actual_hash != expected_hash:
                raise RuntimeError(
                    f"snapshot mismatch for {source}: size={size}, sha256={actual_hash}; "
                    f"expected size={expected_size}, sha256={expected_hash}"
                )
            os.replace(partial_path, path)
            print(f"{relative}\t{size}\t{actual_hash}\tdownloaded")
        finally:
            if os.path.exists(partial_path):
                os.unlink(partial_path)


if __name__ == "__main__":
    main()
