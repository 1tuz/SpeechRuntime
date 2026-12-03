import Foundation
import Metal

let source = """
#include <metal_stdlib>
using namespace metal;
kernel void ff1(const device float* x [[buffer(0)]], const device float* w [[buffer(1)]], const device float* b [[buffer(2)]], device float* h [[buffer(3)]], constant uint& rows [[buffer(4)]], uint id [[thread_position_in_grid]]) {
 uint r=id/384, c=id%384; if (r>=rows) return;
 float sum=b[c]; for(uint k=0;k<192;k++) sum += x[r*192+k]*w[c*192+k];
 float z=sum-4.0; h[id]=max(z,0.0)+log(1.0+exp(-abs(z)))-0.08*sum-0.035;
}
kernel void ff2(const device float* x [[buffer(0)]], const device float* h [[buffer(1)]], const device float* w [[buffer(2)]], const device float* b [[buffer(3)]], device float* y [[buffer(4)]], constant uint& rows [[buffer(5)]], uint id [[thread_position_in_grid]]) {
 uint r=id/192, c=id%192; if (r>=rows) return;
 float sum=b[c]; for(uint k=0;k<384;k++) sum += h[r*384+k]*w[c*384+k]; y[id]=x[id]+sum;
}
"""
final class Engine {
 let device: MTLDevice, queue: MTLCommandQueue, a: MTLComputePipelineState, b: MTLComputePipelineState
 let w1: MTLBuffer, b1: MTLBuffer, w2: MTLBuffer, b2: MTLBuffer
 var calls=0; var gpuSeconds:Double=0
 init() throws {
  guard let d=MTLCreateSystemDefaultDevice(), let q=d.makeCommandQueue() else { throw NSError(domain:"Metal",code:1) }; device=d; queue=q
  let lib=try d.makeLibrary(source:source,options:nil)
  guard let f=lib.makeFunction(name:"ff1"),let g=lib.makeFunction(name:"ff2") else {throw NSError(domain:"Metal",code:2)}
  a=try d.makeComputePipelineState(function:f); b=try d.makeComputePipelineState(function:g)
  func load(_ name:String) throws -> MTLBuffer {
   let data=try Data(contentsOf:URL(fileURLWithPath:"/tmp/tiny-gpu/\(name).f32"))
   guard let buffer=data.withUnsafeBytes({ d.makeBuffer(bytes:$0.baseAddress!,length:data.count,options:.storageModeShared) }) else { throw NSError(domain:"Metal",code:3) }; return buffer
  }
  w1=try load("w1"); b1=try load("b1"); w2=try load("w2"); b2=try load("b2")
  fputs("tiny-gpu device=\(d.name)\n",stderr)
 }
 func run(_ ptr:UnsafeMutablePointer<Float>, _ rows:Int) -> Int32 {
  guard rows>0 && rows<=10000, let x=device.makeBuffer(bytes:ptr,length:rows*192*4,options:.storageModeShared), let h=device.makeBuffer(length:rows*384*4,options:.storageModeShared), let y=device.makeBuffer(length:rows*192*4,options:.storageModeShared), let cmd=queue.makeCommandBuffer(),let e=cmd.makeComputeCommandEncoder() else {return -1}
  var n=UInt32(rows)
  e.setComputePipelineState(a); e.setBuffer(x,offset:0,index:0); e.setBuffer(w1,offset:0,index:1); e.setBuffer(b1,offset:0,index:2); e.setBuffer(h,offset:0,index:3); e.setBytes(&n,length:4,index:4)
  e.dispatchThreads(MTLSize(width:rows*384,height:1,depth:1),threadsPerThreadgroup:MTLSize(width:128,height:1,depth:1))
  e.setComputePipelineState(b); e.setBuffer(x,offset:0,index:0); e.setBuffer(h,offset:0,index:1); e.setBuffer(w2,offset:0,index:2); e.setBuffer(b2,offset:0,index:3); e.setBuffer(y,offset:0,index:4); e.setBytes(&n,length:4,index:5)
  e.dispatchThreads(MTLSize(width:rows*192,height:1,depth:1),threadsPerThreadgroup:MTLSize(width:128,height:1,depth:1)); e.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
  guard cmd.status == .completed else { fputs("tiny-gpu error=\(String(describing:cmd.error))\n",stderr); return -2 }
  memcpy(ptr,y.contents(),rows*192*4); calls += 1; gpuSeconds += max(0,cmd.gpuEndTime-cmd.gpuStartTime)
  if calls == 1 { fputs("tiny-gpu executed rows=\(rows) GPU_ms=\((cmd.gpuEndTime-cmd.gpuStartTime)*1000)\n",stderr) }
  return 0
 }
}
var engine:Engine? = nil
@_cdecl("tiny_gpu_forward") public func tiny_gpu_forward(_ ptr:UnsafeMutablePointer<Float>?,_ rows:Int) -> Int32 {
 guard let p=ptr else {return -1}
 if engine == nil {do {engine=try Engine()} catch {fputs("tiny-gpu init error: \(error)\n",stderr);return -1}}
 return engine!.run(p,rows)
}
@_cdecl("tiny_gpu_stats") public func tiny_gpu_stats() { if let e=engine {fputs("tiny-gpu calls=\(e.calls) gpu_ms=\(e.gpuSeconds*1000)\n",stderr)} }
