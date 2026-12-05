#!/usr/bin/env python3
"""Add an opt-in CPU/ANE switch to the pinned FluidAudio LS-EEND CLI checkout."""

import argparse
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("checkout", type=Path)
    args = parser.parse_args()
    source = args.checkout / "Sources/FluidAudioCLI/Commands/LSEENDCommand.swift"
    text = source.read_text(encoding="utf-8")
    old = "                computeUnits: .cpuOnly\n"
    new = (
        '                computeUnits: ProcessInfo.processInfo.environment["SR_LSEEND_COMPUTE"] '
        '== "ane" ? .cpuAndNeuralEngine : .cpuOnly\n'
    )
    if text.count(old) != 1:
        parser.error("expected one pinned .cpuOnly load call; checkout may have changed")
    source.write_text(text.replace(old, new), encoding="utf-8")


if __name__ == "__main__":
    main()
