#!/usr/bin/env python3
"""Fetch and verify only the pinned legacy Pyannote + WeSpeaker bundles."""

import argparse
import hashlib
import json
import os
import tempfile
import urllib.request
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--lock", type=Path, default=Path(__file__).with_name("models.lock.json"))
    args = parser.parse_args()
    lock = json.loads(args.lock.read_text(encoding="utf-8"))
    revision = lock["revision"]
    root = args.directory
    expected_total = sum(asset["bytes"] for asset in lock["files"])
    if expected_total != lock["total_bytes"]:
        raise SystemExit(f"manifest total mismatch: files={expected_total} declared={lock['total_bytes']}")
    for asset in lock["files"]:
        relative = asset["path"]
        destination = root / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        if destination.is_file():
            data = destination.read_bytes()
            digest = hashlib.sha256(data).hexdigest()
            if len(data) == asset["bytes"] and digest == asset["sha256"]:
                print(f"already verified {relative} {len(data)} bytes")
                continue
        url = (f"https://huggingface.co/{lock['repository']}/resolve/{revision}/"
               f"{relative}")
        digest = hashlib.sha256()
        size = 0
        fd, temporary = tempfile.mkstemp(prefix=".model-download-", dir=destination.parent)
        try:
            with os.fdopen(fd, "wb") as output, urllib.request.urlopen(url, timeout=60) as response:
                while chunk := response.read(1024 * 1024):
                    output.write(chunk)
                    digest.update(chunk)
                    size += len(chunk)
            if size != asset["bytes"] or digest.hexdigest() != asset["sha256"]:
                raise SystemExit(f"integrity mismatch: {relative} bytes={size} sha256={digest.hexdigest()}")
            os.chmod(temporary, 0o644)
            os.replace(temporary, destination)
            print(f"verified {relative} {size} bytes sha256={digest.hexdigest()}")
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    print(f"verified total={lock['total_bytes']} bytes directory={root}")


if __name__ == "__main__":
    main()
