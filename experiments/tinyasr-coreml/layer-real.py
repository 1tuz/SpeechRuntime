# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
import coremltools as ct,numpy as np,time,statistics,sys
from coremltools.converters.mil import Builder as mb
from coremltools.models.compute_plan import MLComputePlan
w=np.load('/tmp/sr-tiny-coreml/weights3.npz'); pre='encoder.encoders.0.layers.0.'
def weights(name): return w[pre+name+'.weight'][:,:,None,None],w[pre+name+'.bias']
f1,fb1=weights('feed_forward1.in_proj'); f2,fb2=weights('feed_forward1.out_proj'); n1,nb1=weights('nonlin_attention.in_proj'); n2,nb2=weights('nonlin_attention.out_proj'); s1,sb1=weights('self_attn1.in_proj'); s2,sb2=weights('self_attn1.out_proj')
T=int(sys.argv[1]) if len(sys.argv)>1 else 96
def make():
 @mb.program(input_specs=[mb.TensorSpec(shape=(1,192,1,T)),mb.TensorSpec(shape=(1,4,T,T))])
 def program(x,attn):
  h=mb.conv(x=x,weight=f1,bias=fb1); z=mb.sub(x=h,y=4.); sp=mb.add(x=mb.maximum(x=z,y=0.),y=mb.log(x=mb.add(x=mb.exp(x=mb.mul(x=mb.abs(x=z),y=-1.)),y=1.))); a=mb.sub(x=mb.sub(x=sp,y=mb.mul(x=h,y=.08)),y=.035); x=mb.add(x=x,y=mb.conv(x=a,weight=f2,bias=fb2))
  z=mb.conv(x=x,weight=n1,bias=nb1); z1,z2,z3=mb.split(x=z,num_splits=3,axis=1); h=mb.mul(x=z2,y=mb.tanh(x=z1)); h=mb.reshape(x=h,shape=(1,144,T)); h=mb.transpose(x=h,perm=(0,2,1)); a0=mb.slice_by_index(x=attn,begin=[0,0,0,0],end=[1,1,T,T]); a0=mb.reshape(x=a0,shape=(1,T,T)); h=mb.matmul(x=a0,y=h); h=mb.transpose(x=h,perm=(0,2,1)); h=mb.reshape(x=h,shape=(1,144,1,T)); h=mb.mul(x=h,y=z3); x=mb.add(x=x,y=mb.conv(x=h,weight=n2,bias=nb2))
  h=mb.conv(x=x,weight=s1,bias=sb1); h=mb.reshape(x=h,shape=(1,4,12,T)); h=mb.transpose(x=h,perm=(0,1,3,2)); h=mb.matmul(x=attn,y=h); h=mb.transpose(x=h,perm=(0,1,3,2)); h=mb.reshape(x=h,shape=(1,48,1,T)); return mb.add(x=x,y=mb.conv(x=h,weight=s2,bias=sb2),name='output')
 return program
x=np.fromfile('/tmp/tiny-ref-input.f32', dtype='<f4').reshape(T,192).T.reshape(1,192,1,T).copy(); attn=np.fromfile('/tmp/tiny-ref-attention.f32', dtype='<f4').reshape(1,4,T,T).copy(); reference=np.fromfile('/tmp/tiny-ref-output.f32',dtype='<f4').reshape(T,192).T.reshape(1,192,1,T)
for name in ['CPU_ONLY','CPU_AND_GPU','CPU_AND_NE','ALL']:
 unit=getattr(ct.ComputeUnit,name)
 try:
  m=ct.convert(make(),convert_to='mlprogram',compute_precision=ct.precision.FLOAT16,compute_units=unit,minimum_deployment_target=ct.target.macOS13)
  plan=MLComputePlan.load_from_path(m.get_compiled_model_path(),unit); counts={}
  for op in plan.model_structure.program.functions['main'].block.operations:
   usage=plan.get_compute_device_usage_for_mlprogram_operation(op)
   if usage:
    k=type(usage.preferred_compute_device).__name__; counts[k]=counts.get(k,0)+1

  for _ in range(10): y=m.predict({'x':x,'attn':attn})['output']
  ts=[]
  for _ in range(100):
   t=time.perf_counter_ns(); y=m.predict({'x':x,'attn':attn})['output']; ts.append((time.perf_counter_ns()-t)/1e6)
  err=np.abs(y-reference); assert np.isfinite(y).all() and err.max() < 0.02, 'Rust parity check failed'; print('RESULT',name,counts,'max_error',float(err.max()),'rmse',float(np.sqrt(np.mean(err**2))),'median_ms',statistics.median(ts),'p95_ms',sorted(ts)[94],flush=True)
 except Exception as e:
  print('ERROR',name,repr(e),flush=True)
  raise
