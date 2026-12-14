"""Summarize both VC stress traffic and the deliberately corrupted input."""
from pathlib import Path
import hashlib
import json
import re
import sys

base=Path(__file__).resolve().parents[2]
out=Path(sys.argv[1])
runs=[]
for seed in range(8911,8916):
    path,=out.glob(f'*_{seed}/sim.log')
    log=path.read_text()
    if seed==8915:
        if not re.search(r'^UVM_FATAL .*\[SHARD\] job=\s*1 rank=\s*1 lane=\s*2$',log,re.M):
            raise ValueError('negative control missed')
        continue
    for level in ('ERROR','FATAL'):
        if re.findall('^UVM_'+level+r'\s*:\s*(\d+)\s*$',log,re.M)!=['0']:
            raise ValueError((seed,level))
    row,=re.findall(r'^UVM_INFO .*\[NEW_UVM_PASS\] (.*)$',log,re.M)
    metrics={k:int(v) for k,v in re.findall(r'(\w+)=(\d+)',row)}
    if metrics['jobs']!=32 or metrics['flits']!=1536 or min(metrics[k] for k in
            ('two','full','stall','overlap','mixed','contended'))<=0:
        raise ValueError('missing traffic')
    if seed!=8911 and min(metrics[k] for k in ('down','crc','lost','replay','dup'))<=0:
        raise ValueError('missing injection')
    runs.append(dict(seed=seed,**metrics))
prior=json.loads((base/'formal/dma_ring/results.json').read_text())['cm2'][0]
if prior['jobs']!=32 or prior['flits']!=1536 or prior['replay']!=0:
    raise ValueError('baseline')
files=[s for s in (base/'uvm_tb/vcs/dma_pair/sources.f').read_text().splitlines()
       if s and not s.startswith('+')]+['uvm_tb/vcs/digits_int8/cases.txt']
print(json.dumps(dict(runs=runs,negative='8915 SHARD 1/1/2',single_cycles=prior['cycles'],
    clean_cycle_ratio=prior['cycles']/runs[0]['cycles'],
    sha256={name:hashlib.sha256((base/name).read_bytes()).hexdigest() for name in files}),indent=2))
