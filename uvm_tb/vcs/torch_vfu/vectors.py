"""Generate a seeded seven-op BANG corpus with ATen CPU kernels."""
import json
import os
import sys
from pathlib import Path
import torch
import torch.nn.functional as F


def pack(values):
    return sum((int(x)&65535) << (16*i) for i,x in enumerate(values))


def generate(path, seed):
    rng = torch.Generator().manual_seed(seed)
    edges = torch.tensor([-32768,-32767,-257,-1,0,1,256,32767])
    with path.open("w") as out:
        for n in range(1024):
            row, op = divmod(n, 8)
            a = torch.randint(-32768,32768,(8,),generator=rng)
            b = torch.randint(-32768,32768,(8,),generator=rng)
            if row % 4 == 0:
                a = edges.roll(row//4)
            rot = torch.polar(torch.ones(4,dtype=torch.float64),
                              torch.rand(4,dtype=torch.float64,generator=rng)*6.283185307179586)
            lut = torch.round(torch.view_as_real(rot)*256).long().reshape(-1)
            stats = torch.zeros(4,dtype=torch.int64)
            smmax = den = 0
            if op == 0:
                y = torch.add(a,b)
            elif op == 1:
                y = torch.div(torch.mul(a,b),256,rounding_mode="floor")
            elif op == 2:
                a = a[0].expand(8)
                y = torch.floor(torch.softmax(a.double()/256,0)*256)
                smmax,den = int(a[0]) & 65535, 2048
            elif op == 3:
                x = torch.view_as_complex(a.double().reshape(4,2))
                w = torch.view_as_complex(lut.double().reshape(4,2))
                y = torch.floor(torch.view_as_real(x*w/256).reshape(-1))
            elif op == 4:
                # Limit gamma to unit magnitude to express the tolerance in output LSBs.
                b = torch.randint(-256,257,(8,),generator=rng)
                if row < 16:
                    a = torch.full((8,), (1,32,128,256,512,4096,16384,-32768)[row%8])
                    b.fill_(256)
                y = torch.floor(F.rms_norm(a.double()/256,(8,),b.double()/256,eps=1/256)*256)
            elif op == 5:
                # Exactly representable gate outputs after quantization at -32, 0 and +32.
                a = (torch.randint(0,3,(8,),generator=rng)-1)*8192
                gate = torch.round(F.silu(a.double()/256)*256).long()
                y = torch.div(gate*b,256,rounding_mode="floor")
            else:
                limit = 7 if op == 6 else 127
                mag = int(torch.amax(torch.abs(a)))  # int64 magnitude includes 32768
                scale = max(1, mag//limit)
                y = torch.div(a,scale,rounding_mode="trunc").clamp(-limit-1,limit)
                stats = torch.tensor([a.amin(),a.amax(),mag,scale])
            tag = n % 256
            cmd = ((0x20+min(op,6))<<122) | (int(op!=6)<<116) | (tag<<96)
            vals = (op,tag,cmd,pack(a),pack(b),pack(lut),pack(y.clamp(-32768,32767)),pack(stats),smmax,den)
            print(*(format(x,"x") for x in vals),file=out)


def activation_sweep(path, seed):
    """Independent floating-point comparisons over nonuniform logits and gates."""
    rng = torch.Generator().manual_seed(seed)
    with path.open("w") as out:
        for n in range(512):
            op = 2 if n%2 == 0 else 5
            a = torch.randint(-2048,2049,(8,),generator=rng)
            b = torch.randint(-256,257,(8,),generator=rng)
            if n < 32:
                a = torch.tensor([-1537,-1025,-769,-513,-257,-1,0,1]) + n//2
            x = a.double()/256
            smmax = den = 0
            if op == 2:
                y = torch.floor(256*torch.softmax(x,0))
                smmax = int(a.max()) & 65535
                den = int(torch.round(256*torch.exp(x-x.max()).sum()))
            else:
                y = torch.floor(F.silu(x)*b.double())
            tag = n%256
            cmd = ((0x20+op)<<122) | (1<<116) | (tag<<96)
            vals = (op,tag,cmd,pack(a),pack(b),0,pack(y),0,smmax,den)
            print(*(format(v,"x") for v in vals),file=out)


if __name__ == "__main__":
    torch.set_num_threads(1)
    first = int(os.environ.get("OPLIB_SEED","41327"))
    for i in range(2):
        generate(Path(sys.argv[1])/("torch%d.txt" % i),first+i)
        activation_sweep(Path(sys.argv[1])/("math%d.txt" % i),first+i)

    (Path(sys.argv[1])/"oracle.json").write_text(json.dumps(
        dict(torch=torch.__version__, device="cpu", seeds=[first, first+1]), indent=2)+"\n")
