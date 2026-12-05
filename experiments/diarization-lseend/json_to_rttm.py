#!/usr/bin/env python3
"""Convert FluidAudio's LS-EEND CLI JSON files to the repository RTTM scorer input."""

import argparse
import json
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--meeting", action="append", required=True, metavar="ID=JSON")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    lines = []
    for spec in args.meeting:
        meeting, separator, path = spec.partition("=")
        if not separator or not meeting or not path:
            parser.error(f"expected ID=JSON, got {spec!r}")
        result = json.loads(Path(path).read_text(encoding="utf-8"))
        for segment in result["segments"]:
            start = float(segment["startTimeSeconds"])
            duration = float(segment["endTimeSeconds"]) - start
            if duration <= 0:
                continue
            speaker = segment.get("speakerIndex", segment.get("speakerId"))
            lines.append(
                f"SPEAKER {meeting} 1 {start:.3f} {duration:.3f} "
                f"<NA> <NA> speaker_{speaker} <NA> <NA>"
            )

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
