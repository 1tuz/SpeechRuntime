# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
# SPDX-License-Identifier: GPL-3.0-or-later
# Experimental adapter derived from dkaraush/tinyasr TZF format and encoder.
import struct, numpy as np
from pathlib import Path
b=Path.home().joinpath('Library/Application Support/SpeechRuntime/Models/tinyasr-en-ru-uk/model.tzf').read_bytes(); p=4

def read(fmt):
 global p
 v=struct.unpack_from('<'+fmt,b,p); p+=struct.calcsize('<'+fmt); return v[0]
def string():
 global p
 n=read('H'); s=b[p:p+n].decode(); p+=n; return s
def align():
 global p
 p=(p+3)&~3
print('format',b[:4])
cfg={}
for _ in range(read('I')):
 k=string(); cfg[k]=read('i')
if b[:4] not in (b'TZF1',b'TZF2'):
 for _ in range(read('I')): k=string(); v=string()
tensors={}
for _ in range(read('I')):
 k=string(); integer=read('B') if b[:4]!=b'TZF1' else 0; nd=read('B'); dims=[read('I') for _ in range(nd)]; n=int(np.prod(dims))
 if not integer:
  align(); v=np.frombuffer(b,dtype='<f4',count=n,offset=p); p+=n*4
 else:
  bits=read('B'); group=read('I'); st=read('B'); align(); rows=dims[0]; row=((n//rows+group-1)//group)*group; total=rows*row; count=total if bits==8 else (total+1)//2
  raw=np.frombuffer(b,dtype=np.uint8,count=count,offset=p); p+=count; align(); ns=total//group; dt='<f2' if st==1 else '<f4'; scales=np.frombuffer(b,dtype=dt,count=ns,offset=p).astype(np.float32); p+=ns*np.dtype(dt).itemsize
  if k.startswith(('encoder.encoders.0.layers.0.feed_forward1.', 'encoder.encoders.0.layers.0.nonlin_attention.', 'encoder.encoders.0.layers.0.self_attn1.')):
   if bits==4:
    q=np.empty(total,dtype=np.int8); q[0::2]=(raw&15).astype(np.int8)-8; q[1::2]=(raw>>4).astype(np.int8)-8
   else: q=raw.view(np.int8)
   v=(q.reshape(rows,row)*np.repeat(scales,group).reshape(rows,row))[:,:n//rows].reshape(dims)
  else: continue
 if k.startswith(('encoder.encoders.0.layers.0.feed_forward1.', 'encoder.encoders.0.layers.0.nonlin_attention.', 'encoder.encoders.0.layers.0.self_attn1.')): tensors[k]=v.reshape(dims).copy(); print(k,dims, 'int',integer)
print('cfg',cfg)
np.savez('/tmp/sr-tiny-coreml/weights3.npz',**tensors)
