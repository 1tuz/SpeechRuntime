#!/usr/bin/env python3
"""Run pinned WhisperKit Core ML on a local asr_eval manifest split."""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dataset", type=pathlib.Path, default=ROOT / "experiments/corpus/local/veche-prepared/simple")
    ap.add_argument("--split", default="dev")
    ap.add_argument("--language", default="ru", help="WhisperKit language code; omit via --language '' for autodetection")
    ap.add_argument("--model", type=pathlib.Path, default=pathlib.Path("/private/tmp/whisper-tiny-coreml/model"))
    ap.add_argument("--tokenizer", type=pathlib.Path, default=pathlib.Path("/private/tmp/whisper-tiny-coreml/tokenizer"))
    ap.add_argument("--runner", type=pathlib.Path, default=pathlib.Path("/private/tmp/whisperkit-oss/.build/release/argmax-cli"))
    ap.add_argument("--out", type=pathlib.Path, default=pathlib.Path("/private/tmp/whisper-tiny-coreml/output"))
    args = ap.parse_args()

    args.out.mkdir(parents=True, exist_ok=True)
    reports = args.out / "json"
    reports.mkdir(parents=True, exist_ok=True)
    metadata = {
        row["segment_id"]: row
        for row in (json.loads(line) for line in (args.dataset / "metadata.jsonl").open(encoding="utf-8"))
        if row.get("split") == args.split
    }
    paths: list[pathlib.Path] = []
    for line in (args.dataset / "manifest.tsv").open(encoding="utf-8"):
        rel, _reference = line.rstrip("\n").split("\t", 1)
        segment_id = pathlib.Path(rel).stem
        if segment_id in metadata:
            paths.append(args.dataset / rel)
    if not paths:
        raise SystemExit(f"no audio files for split {args.split!r}")
    missing = [str(path) for path in paths if not path.is_file()]
    if missing:
        raise SystemExit(f"missing {len(missing)} audio files; first: {missing[0]}")

    cmd = [
        str(args.runner), "transcribe",
        "--model-path", str(args.model),
        "--download-tokenizer-path", str(args.tokenizer),
        "--report", "--report-path", str(reports),
        "--without-timestamps", "--concurrent-worker-count", "1",
    ]
    if args.language:
        cmd += ["--language", args.language]
    for path in paths:
        cmd += ["--audio-path", str(path)]
    log_path = args.out / "runner.log"
    with log_path.open("w", encoding="utf-8") as log:
        completed = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT, cwd=ROOT)
    if completed.returncode:
        raise SystemExit(f"runner exited {completed.returncode}; see {log_path}")

    rows = []
    for path in paths:
        report_path = reports / f"{path.stem}.json"
        result = json.loads(report_path.read_text(encoding="utf-8"))
        rows.append((path.stem, " ".join(result["text"].split())))
    hyp_path = args.out / "hypotheses.tsv"
    hyp_path.write_text("".join(f"{sid}\t{text}\n" for sid, text in rows), encoding="utf-8")
    print(f"split={args.split} hypotheses={len(rows)} log={log_path} tsv={hyp_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
