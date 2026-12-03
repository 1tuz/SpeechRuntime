# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
import os,time,statistics
import numpy as np
import coremltools as ct
from coremltools.models import datatypes
from coremltools.models.neural_network import NeuralNetworkBuilder
w=np.load('/tmp/sr-tiny-coreml/weights.npz'); prefix='encoder.encoders.0.layers.0.feed_forward1.'
w1=w[prefix+'in_proj.weight']; b1=w[prefix+'in_proj.bias']; w2=w[prefix+'out_proj.weight']; b2=w[prefix+'out_proj.bias']
b=NeuralNetworkBuilder([('x',datatypes.Array(192))],[('y',datatypes.Array(192))],disable_rank5_shape_mapping=True)
b.add_inner_product('in',w1,b1,192,384,True,'x','h')
b.add_activation('shift','LINEAR','h','shifted',params=[1.,-4.])
b.add_activation('softplus','SOFTPLUS','shifted','sp')
b.add_activation('linear','LINEAR','h','lin',params=[-0.08,-0.035])
b.add_elementwise('swoosh',['sp','lin'],'act','ADD')
b.add_inner_product('out',w2,b2,384,192,True,'act','out')
b.add_elementwise('residual',['x','out'],'y','ADD')
ct.utils.save_spec(b.spec,'/tmp/sr-tiny-coreml/ff.mlmodel')
rng=np.random.default_rng(42); x=rng.normal(size=192).astype(np.float32); h=w1@x+b1; reference=x+w2@(np.logaddexp(0,h-4)-0.08*h-0.035)+b2
for name in ['CPU_ONLY','CPU_AND_GPU','CPU_AND_NE','ALL']:
 try:
  model=ct.models.MLModel('/tmp/sr-tiny-coreml/ff.mlmodel',compute_units=getattr(ct.ComputeUnit,name)); inputs={'x':x}
  for _ in range(10): y=model.predict(inputs)['y'].reshape(-1)
  times=[]
  for _ in range(100):
   t=time.perf_counter_ns(); y=model.predict(inputs)['y'].reshape(-1); times.append((time.perf_counter_ns()-t)/1e6)
  print(name,'max_abs_err',float(np.max(np.abs(y-reference))),'median_ms',round(statistics.median(times),4),'p95_ms',round(sorted(times)[94],4),flush=True)
 except Exception as e: print(name,'ERROR',repr(e),flush=True)
print('available devices',ct.models.MLModel.get_available_compute_devices())
