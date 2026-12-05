#!/usr/bin/env python3
"""Query the partial Core ML preferred-device plan for Whisper Tiny components."""

from __future__ import annotations

import collections
import json
import pathlib
import sys

import coremltools as ct
from coremltools.models.compute_plan import MLComputePlan


def main() -> None:
    model_root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/private/tmp/whisper-tiny-coreml/model")
    unit = ct.ComputeUnit.CPU_AND_NE
    result = {"compute_unit": "CPU_AND_NE", "components": {}}
    for name in ("AudioEncoder", "TextDecoder"):
        source = model_root / f"{name}.mlmodelc/model.mlmodel"
        if not source.is_file():
            result["components"][name] = {"status": "unavailable: model.mlmodel absent"}
            continue
        model = ct.models.MLModel(str(source), compute_units=unit)
        plan = MLComputePlan.load_from_path(model.get_compiled_model_path(), unit)
        structure = plan.model_structure
        if structure.program is not None:
            ops = [op for fn in structure.program.functions.values() for op in fn.block.operations]
            usages = [plan.get_compute_device_usage_for_mlprogram_operation(op) for op in ops]
        else:
            layers = structure.neuralnetwork.layers
            ops = layers
            usages = [plan.get_compute_device_usage_for_neuralnetwork_layer(layer) for layer in layers]
        preferred: collections.Counter[str] = collections.Counter()
        unspecified = 0
        for usage in usages:
            if usage is None or usage.preferred_compute_device is None:
                unspecified += 1
            else:
                preferred[type(usage.preferred_compute_device).__name__] += 1
        result["components"][name] = {
            "operations": len(ops),
            "preferred_compute_device_operations": dict(preferred),
            "unspecified_operations": unspecified,
        }
    mel = model_root / "MelSpectrogram.mlmodelc"
    result["components"]["MelSpectrogram"] = {
        "status": "unavailable: model.mil only; no model.mlmodel or Manifest.json"
        if not (mel / "model.mlmodel").is_file() and not (mel / "Manifest.json").is_file()
        else "present"
    }
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
