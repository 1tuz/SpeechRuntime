#!/usr/bin/env python3
"""Run one CoreML Nemotron variant against the three fixed local meetings.

Each measured WAV gets its own process. An optional unmeasured first run primes
CoreML's model cache; the JSON and RTTM outputs stay outside the repository.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import wave

NAMES = ("2-one-to-one", "5-it-product", "7-bi-platform")
ROOT = Path(__file__).resolve().parents[2]


def run(host: Path, model: Path, assets: Path, wav: Path, output: Path) -> tuple[float, int]:
    environment = os.environ.copy()
    environment["OUT_DIR"] = str(output)
    result = subprocess.run(
        ["/usr/bin/time", "-lp", str(host), str(model), str(assets), str(wav)],
        env=environment,
        text=True,
        capture_output=True,
        check=True,
    )
    (output / f"{wav.stem}.stdout.log").write_text(result.stdout)
    (output / f"{wav.stem}.time.log").write_text(result.stderr)
    real = re.search(r"(?m)^real ([0-9.]+)$", result.stderr)
    rss = re.search(r"(?m)^\s*(\d+)  maximum resident set size$", result.stderr)
    if not real or not rss:
        raise ValueError(f"Could not parse /usr/bin/time output for {wav}")
    return float(real.group(1)), int(rss.group(1))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--no-warmup", action="store_true")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    corpus = ROOT / "experiments/corpus/local/veche-bench/data_simple"
    wavs = [corpus / name / f"{name}.wav" for name in NAMES]
    if not args.no_warmup:
        warmup = args.out / "warmup"
        warmup.mkdir(exist_ok=True)
        run(args.host, args.model, args.assets, wavs[0], warmup)
    measurements = {}
    for name, wav in zip(NAMES, wavs):
        real, rss = run(args.host, args.model, args.assets, wav, args.out)
        with wave.open(str(wav)) as reader:
            duration = reader.getnframes() / reader.getframerate()
        measurements[name] = {"duration_s": duration, "real_s": real, "rtf": real / duration, "peak_rss_bytes": rss}
    combined = args.out / "all.rttm"
    combined.write_bytes(b"".join((args.out / f"{name}.rttm").read_bytes() for name in NAMES))
    scorer = ROOT / "experiments/runners/der.py"
    reference = ROOT / "experiments/corpus/local/veche-prepared/simple/rttm/data_simple.rttm"
    with (args.out / "scorer.log").open("w") as scorer_log:
        subprocess.run(
            ["python3", str(scorer), "--ref", str(reference), "--hyp", str(combined),
             "--step", "0.01", "--collar", "0.25", "--json", str(args.out / "der.json")],
            check=True,
            stdout=scorer_log,
        )
    scores = json.loads((args.out / "der.json").read_text())
    for name in NAMES:
        measurements[name]["der"] = scores[f"{name}/with_overlap"]["der"]
    total_audio = sum(item["duration_s"] for item in measurements.values())
    total_real = sum(item["real_s"] for item in measurements.values())
    total_ref = sum(scores[f"{name}/with_overlap"]["ref_speech_s"] for name in NAMES)
    total_error = sum(
        sum(scores[f"{name}/with_overlap"][key] for key in ("miss_s", "false_alarm_s", "confusion_s"))
        for name in NAMES
    )
    summary = {
        "model": str(args.model), "meetings": measurements,
        "weighted_der": total_error / total_ref, "total_real_s": total_real,
        "total_audio_s": total_audio, "overall_rtf": total_real / total_audio,
        "max_peak_rss_bytes": max(item["peak_rss_bytes"] for item in measurements.values()),
    }
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps(summary, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
