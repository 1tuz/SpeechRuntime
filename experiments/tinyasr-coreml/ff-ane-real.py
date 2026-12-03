# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
import coremltools as ct,numpy as np,time,statistics
from coremltools.converters.mil import Builder as mb
from coremltools.models.compute_plan import MLComputePlan
w=np.load('/tmp/sr-tiny-coreml/weights.npz'); pre='encoder.encoders.0.layers.0.feed_forward1.'
w1=w[pre+'in_proj.weight'][:,:,None,None]; b1=w[pre+'in_proj.bias']; w2=w[pre+'out_proj.weight'][:,:,None,None]; b2=w[pre+'out_proj.bias']
N=96; T=256; x=np.zeros((1,192,1,T),dtype=np.float32); x[0,:,0,:N]=np.fromfile('/tmp/tiny-ref-input.f32',dtype='<f4').reshape(N,192).T; rust=np.fromfile('/tmp/tiny-ref-ff1.f32',dtype='<f4').reshape(N,192).T.reshape(1,192,N); h=np.einsum('oi,bit->bot',w1[:,:,0,0],x[:,:,0,:])+b1[None,:,None]; expected=x[:,:,0,:]+np.einsum('oi,bit->bot',w2[:,:,0,0],np.logaddexp(0,h-4)-.08*h-.035)+b2[None,:,None]
def make():
 @mb.program(input_specs=[mb.TensorSpec(shape=x.shape)])
 def prog(x):
  h=mb.conv(x=x,weight=w1,bias=b1); z=mb.sub(x=h,y=4.); n=mb.mul(x=mb.abs(x=z),y=-1.); sp=mb.add(x=mb.maximum(x=z,y=0.),y=mb.log(x=mb.add(x=mb.exp(x=n),y=1.))); a=mb.sub(x=mb.sub(x=sp,y=mb.mul(x=h,y=.08)),y=.035); out=mb.conv(x=a,weight=w2,bias=b2); return mb.add(x=x,y=out,name='output')
 return prog
for precision in [ct.precision.FLOAT16,ct.precision.FLOAT32]:
 for name in ['CPU_ONLY','CPU_AND_GPU','CPU_AND_NE','ALL']:
  unit=getattr(ct.ComputeUnit,name)
  try:
   m=ct.convert(make(),convert_to='mlprogram',compute_precision=precision,compute_units=unit,minimum_deployment_target=ct.target.macOS13)
   pl=MLComputePlan.load_from_path(m.get_compiled_model_path(),unit); counts={}
   for op in pl.model_structure.program.functions['main'].block.operations:
    usage=pl.get_compute_device_usage_for_mlprogram_operation(op)
    if usage:
     dev=type(usage.preferred_compute_device).__name__; counts[dev]=counts.get(dev,0)+1
   for _ in range(10): y=m.predict({'x':x})['output']
   t=[]
   for _ in range(100):
    start=time.perf_counter_ns(); y=m.predict({'x':x})['output']; t.append((time.perf_counter_ns()-start)/1e6)
   assert np.isfinite(y).all() and np.max(np.abs(y[:,:,0,:N]-rust)) < 0.02, 'Rust parity check failed'
   print('RESULT',precision,name, 'devices',counts,'err_numpy',np.max(np.abs(y[:,:,0,:]-expected)), 'err_rust',np.max(np.abs(y[:,:,0,:N]-rust)), 'rmse_rust',np.sqrt(np.mean((y[:,:,0,:N]-rust)**2)),'median_ms',statistics.median(t),'p95_ms',sorted(t)[94],flush=True)
  except Exception as e:
   print('ERROR',precision,name,repr(e),flush=True)
   raise
