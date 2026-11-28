#!/usr/bin/env python3
"""Fetch exactly one LocalVQE bundle from its immutable Hugging Face revision."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import PurePosixPath
import sys
import urllib.request

REPOSITORY = "FluidInference/localvqe-coreml"
REVISION = "4205430781c240397073d6f7bf676fb4c732fc12"
BUNDLE = "localvqe-v1.3-4.8M-16ms.mlmodelc"
PREFIX = BUNDLE + "/"
EXPECTED_FILES = {
    "localvqe-v1.3-4.8M-16ms.mlmodelc/analytics/coremldata.bin": {
        "bytes": 243,
        "sha256": "b38b26719f7fdb1d37d0ea66e2a72c0cb2f111105b606636d733b958ea3d7892",
        "hub_oid": "6018b1129df5852abde651ee7ac7d37a4514e58d",
    },
    "localvqe-v1.3-4.8M-16ms.mlmodelc/coremldata.bin": {
        "bytes": 3528,
        "sha256": "795709e1ad528f94a7d76226e0e408d1897ee0a6603d32fdfad9ffb5b668fd22",
        "hub_oid": "733100b45f021954724d01e2c87382cc924d4927",
    },
    "localvqe-v1.3-4.8M-16ms.mlmodelc/model.mil": {
        "bytes": 311978,
        "sha256": "8dddf32c801cdb90329e43748a46e9321ef2b14c8d41d6515c541c81a43cbbf4",
        "hub_oid": "860f88ff49870743958fd41984d79546729182c8",
    },
    "localvqe-v1.3-4.8M-16ms.mlmodelc/weights/weight.bin": {
        "bytes": 19281728,
        "sha256": "fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826",
        "hub_oid": "a07315b4e498c38aafdd79ac9f8ce54460d36faa",
    },
}


def digest_file(path):
    sha256 = hashlib.sha256()
    size = 0
    with path.open("rb") as stream:
        while block := stream.read(1024 * 1024):
            size += len(block)
            sha256.update(block)
    return size, sha256.hexdigest()


def download_and_verify(row, destination):
    relative = row["path"]
    pure = PurePosixPath(relative)
    if pure.is_absolute() or ".." in pure.parts or not relative.startswith(PREFIX):
        raise ValueError(f"unexpected Hub path: {relative}")

    target = destination.joinpath(*pure.parts)
    expected = EXPECTED_FILES[relative]
    if row.get("size") != expected["bytes"] or row.get("oid") != expected["hub_oid"]:
        raise ValueError(f"Hub metadata does not match checked-in pin: {relative}")

    if target.exists():
        size, sha256 = digest_file(target)
        if size != expected["bytes"] or sha256 != expected["sha256"]:
            raise ValueError(f"existing file does not match pinned revision: {relative}")
        return "cached", size

    target.parent.mkdir(parents=True, exist_ok=True)
    partial = target.with_name(target.name + ".partial")
    url = f"https://huggingface.co/{REPOSITORY}/resolve/{REVISION}/{relative}?download=true"
    request = urllib.request.Request(url, headers={"User-Agent": "Speech-Runtime-LocalVQE-Spike/1"})
    sha256 = hashlib.sha256()
    size = 0
    try:
        with urllib.request.urlopen(request, timeout=60) as response, partial.open("wb") as output:
            while block := response.read(1024 * 1024):
                output.write(block)
                size += len(block)
                sha256.update(block)
        if size != expected["bytes"]:
            raise ValueError(f"size mismatch for {relative}: expected {expected['bytes']}, got {size}")
        if sha256.hexdigest() != expected["sha256"]:
            raise ValueError(f"pinned object digest mismatch for {relative}")
        os.replace(partial, target)
    except BaseException:
        partial.unlink(missing_ok=True)
        raise
    return "downloaded", size


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--destination", required=True, help="temporary model root; not user model storage")
    args = parser.parse_args()
    destination = __import__("pathlib").Path(args.destination).expanduser().resolve()
    api = f"https://huggingface.co/api/models/{REPOSITORY}/tree/{REVISION}?recursive=true&expand=true"
    request = urllib.request.Request(api, headers={"User-Agent": "Speech-Runtime-LocalVQE-Spike/1"})
    with urllib.request.urlopen(request, timeout=30) as response:
        rows = json.load(response)
    selected = {
        row["path"]: row for row in rows
        if row.get("type") == "file" and row.get("path", "").startswith(PREFIX)
    }
    if set(selected) != set(EXPECTED_FILES):
        raise RuntimeError("Hub file list differs from the checked-in bundle manifest")

    for path in sorted(selected):
        row = selected[path]
        status, size = download_and_verify(row, destination)
        print(f"{status} {row['path'].removeprefix(PREFIX)} {size}")
    print(f"bundle={destination / BUNDLE}")
    print(f"revision={REVISION}")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"fetch failed: {type(error).__name__}: {error}", file=sys.stderr)
        raise SystemExit(1)
