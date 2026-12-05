#!/usr/bin/env python3
"""Convert `diarization-fluid` or Wavo turns JSON into meeting RTTM."""

import argparse
import json
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--meeting", action="append", required=True,
                        help="meeting-id=path-to-turns-json; repeat per meeting")
    args = parser.parse_args()
    rows = []
    for spec in args.meeting:
        meeting, path = spec.split("=", 1)
        turns = json.loads(Path(path).read_text(encoding="utf-8"))["turns"]
        for turn in turns:
            start = turn["start_ms"] / 1000
            end = turn["end_ms"] / 1000
            rows.append(
                f"SPEAKER {meeting} 1 {start:.3f} {end - start:.3f} "
                f"<NA> <NA> S{turn['speaker']} <NA> <NA>"
            )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(rows) + "\n", encoding="utf-8")
    print(f"meetings={len(args.meeting)} turns={len(rows)} rttm={args.out}")


if __name__ == "__main__":
    main()
