#!/usr/bin/env python3
"""Run pinned FluidAudio LS-EEND on the three fixed Veche meetings."""

import argparse
import os
from pathlib import Path
import subprocess


MEETINGS = ("2-one-to-one", "5-it-product", "7-bi-platform")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--corpus", type=Path, required=True)
    parser.add_argument("--compute", choices=("cpu", "ane"), required=True)
    parser.add_argument("--pipeline", choices=("lseend", "community1"), default="lseend")
    parser.add_argument("--out-dir", type=Path, required=True)
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["SR_LSEEND_COMPUTE"] = args.compute

    for meeting in MEETINGS:
        audio = args.corpus / meeting / f"{meeting}.wav"
        output = args.out_dir / f"{meeting}.json"
        if args.pipeline == "lseend":
            command = (
                "/usr/bin/time", "-lp", str(args.binary), "lseend", str(audio),
                "--variant", "dihard3", "--step-size", "500ms", "--output", str(output),
            )
        else:
            command = (
                "/usr/bin/time", "-lp", str(args.binary), "process", str(audio),
                "--mode", "offline", "--compute-units", "cpu-only" if args.compute == "cpu" else "ane",
                "--output", str(output),
            )
        with (args.out_dir / f"{meeting}.log").open("w") as stdout, (
            args.out_dir / f"{meeting}.time"
        ).open("w") as stderr:
            subprocess.run(command, env=env, stdout=stdout, stderr=stderr, check=True)
        print(meeting, args.compute, flush=True)


if __name__ == "__main__":
    main()
