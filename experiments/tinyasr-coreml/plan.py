# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
import coremltools as c
from coremltools.models.compute_plan import MLComputePlan
for name in ['CPU_ONLY','CPU_AND_GPU','CPU_AND_NE','ALL']:
 unit=getattr(c.ComputeUnit,name); m=c.models.MLModel('/tmp/sr-tiny-coreml/ff.mlmodel',compute_units=unit); plan=MLComputePlan.load_from_path(m.get_compiled_model_path(),unit)
 print(name)
 for layer in plan.model_structure.neuralnetwork.layers:
  print(' ',layer.name,plan.get_compute_device_usage_for_neuralnetwork_layer(layer))
