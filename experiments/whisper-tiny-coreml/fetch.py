#!/usr/bin/env python3
"""Fetch pinned Whisper Tiny multilingual Core ML assets to a scratch directory."""

from __future__ import annotations

import hashlib
import json
import pathlib
import sys
import urllib.request

MODEL_REPO = "argmaxinc/whisperkit-coreml"
MODEL_REV = "0f63a7800b00dd0226abd051b906c246e1907482"
MODEL_PREFIX = "openai_whisper-tiny/"
TOKENIZER_REPO = "openai/whisper-tiny"
TOKENIZER_REV = "169d4a4341b33bc18d8881c4b69c2e104e1cc0af"


def download(url: str, dest: pathlib.Path, expected_size: int | None = None) -> str:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if expected_size is not None and dest.is_file() and dest.stat().st_size == expected_size:
        digest = hashlib.sha256(dest.read_bytes()).hexdigest()
        print(f"already present ({expected_size} bytes): {dest}", file=sys.stderr)
        return digest
    digest = hashlib.sha256()
    with urllib.request.urlopen(url, timeout=120) as response, dest.open("wb") as out:
        while chunk := response.read(1024 * 1024):
            out.write(chunk)
            digest.update(chunk)
    return digest.hexdigest()


def main() -> None:
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/private/tmp/whisper-tiny-coreml")
    model_root = root / "model"
    api = f"https://huggingface.co/api/models/{MODEL_REPO}/tree/{MODEL_REV}/openai_whisper-tiny?recursive=true"
    entries = json.load(urllib.request.urlopen(api, timeout=60))
    for item in entries:
        if item.get("type") != "file":
            continue
        rel = item["path"][len(MODEL_PREFIX):]
        url = f"https://huggingface.co/{MODEL_REPO}/resolve/{MODEL_REV}/{item['path']}?download=true"
        digest = download(url, model_root / rel, item.get("size"))
        print(f"{digest}  model/{rel}")
    token_entries = json.load(urllib.request.urlopen(
        f"https://huggingface.co/api/models/{TOKENIZER_REPO}/tree/{TOKENIZER_REV}?recursive=false", timeout=60
    ))
    tokenizer = next(x for x in token_entries if x.get("path") == "tokenizer.json")
    tokenizer_url = f"https://huggingface.co/{TOKENIZER_REPO}/resolve/{TOKENIZER_REV}/tokenizer.json?download=true"
    print(f"{download(tokenizer_url, root / 'tokenizer/tokenizer.json', tokenizer.get('size'))}  tokenizer/tokenizer.json")


if __name__ == "__main__":
    main()
