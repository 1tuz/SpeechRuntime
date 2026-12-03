#!/usr/bin/env python3
import argparse, array, hashlib, json, statistics, struct, subprocess, sys, time, wave
from pathlib import Path

def exact(stream, count):
    out = bytearray()
    while len(out) < count:
        part = stream.read(count - len(out))
        if not part:
            raise RuntimeError('helper terminated during response')
        out.extend(part)
    return out

def receive(stream):
    n = struct.unpack('<I', exact(stream, 4))[0]
    if n > 4 * 1024 * 1024:
        raise ValueError('oversized response')
    data = exact(stream, n)
    status = data[0]; text_len = struct.unpack_from('<I', data, 1)[0]
    if 5 + text_len + 4 > len(data):
        raise ValueError('invalid response')
    text = bytes(data[5:5+text_len]).decode('utf-8')
    if status:
        raise RuntimeError(text)
    return text

def run_helper(helper, model, vad, pcm, language, repeats):
    p = subprocess.Popen([helper, '--serve', model, vad], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        if not receive(p.stdout).startswith('tinyasr-ready'):
            raise RuntimeError('unexpected helper handshake')
        lang = language.encode('ascii')
        frame = struct.pack('<IB', len(pcm)//4, len(lang)) + lang + pcm
        outputs=[]; times=[]
        for i in range(repeats+1):
            start=time.perf_counter()
            p.stdin.write(frame); p.stdin.flush(); text=receive(p.stdout)
            elapsed=time.perf_counter()-start
            if i:
                outputs.append(text); times.append(elapsed)
        if len(set(outputs)) != 1:
            raise RuntimeError('non-deterministic transcripts')
        return outputs[0], times
    finally:
        p.stdin.close()
        try: p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.terminate(); p.wait()

def distance(a, b):
    previous=list(range(len(b)+1))
    for i, x in enumerate(a, 1):
        row=[i]
        for j,y in enumerate(b,1):
            row.append(min(row[-1]+1,previous[j]+1,previous[j-1]+(x!=y)))
        previous=row
    return previous[-1]

def main():
    a=argparse.ArgumentParser(); a.add_argument('--cpu',required=True); a.add_argument('--gpu',required=True); a.add_argument('--model',required=True); a.add_argument('--vad',required=True); a.add_argument('--audio',required=True); a.add_argument('--offset',type=int,default=20); a.add_argument('--seconds',type=int,default=30); a.add_argument('--repeats',type=int,default=3); a.add_argument('--language',choices=['','ru','en'],default=''); a.add_argument('--output-dir',required=True); o=a.parse_args()
    if not (1 <= o.seconds <= 180 and o.offset >= 0 and o.repeats >= 1): raise ValueError('invalid duration/repeats')
    with wave.open(o.audio,'rb') as f:
        if (f.getnchannels(),f.getsampwidth(),f.getframerate()) != (1,2,16000): raise ValueError('expected PCM16 mono 16kHz WAV')
        f.setpos(o.offset*16000); data=f.readframes(o.seconds*16000)
    samples=array.array('h'); samples.frombytes(data)
    if sys.byteorder != 'little': samples.byteswap()
    pcm=array.array('f',(i/32768.0 for i in samples))
    if sys.byteorder != 'little': pcm.byteswap()
    b=pcm.tobytes(); out=Path(o.output_dir); out.mkdir(mode=0o700,parents=True,exist_ok=True)
    results={}; texts={}
    for name in ['cpu','gpu']:
        transcript,times=run_helper(getattr(o,name),o.model,o.vad,b,o.language,o.repeats)
        path=out/(name+'.txt'); path.write_text(transcript,encoding='utf-8'); path.chmod(0o600)
        texts[name]=transcript; results[name]={'seconds':times,'median_seconds':statistics.median(times),'words':len(transcript.split()),'sha256':hashlib.sha256(transcript.encode()).hexdigest()}
    cw=texts['cpu'].lower().split(); gw=texts['gpu'].lower().split()
    results['comparison']={'exact_equal':texts['cpu']==texts['gpu'],'cpu_as_reference_word_edits':distance(cw,gw),'cpu_reference_words':len(cw),'note':'Agreement with CPU is not accuracy without a human reference.'}
    results['audio']={'offset_s':o.offset,'duration_s':len(samples)/16000,'pcm_sha256':hashlib.sha256(b).hexdigest(),'language':o.language}
    path=out/'metrics.json'; path.write_text(json.dumps(results,ensure_ascii=False,indent=2)+'\n'); path.chmod(0o600)
    print(json.dumps(results,ensure_ascii=False,indent=2))
if __name__=='__main__': main()
