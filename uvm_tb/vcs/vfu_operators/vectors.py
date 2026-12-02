from pathlib import Path
import random
import sys


def pack(values, width):
    mask = (1 << width) - 1
    return sum((int(x) & mask) << (i * width) for i, x in enumerate(values))


def clamp(x, lo, hi):
    return min(hi, max(lo, x))

from itertools import islice
from math import cos, sin, sqrt, tau


def exp_q8(d):
    # Table entries are (lower bound, upper endpoint, value at endpoint, slope).
    for low, high, value, slope in [(-256,0,256,162),(-512,-256,94,59),
            (-768,-512,35,22),(-1024,-768,13,8),(-1536,-1024,5,2)]:
        if d >= low:
            return max(1, value + (d-high)*slope//256)
    return 1


def gate_q8(x):
    g=abs(x)
    if g<=256: p=128+60*g//256
    elif g<=512: p=188+38*(g-256)//256
    elif g<=1024: p=226+25*(g-512)//512
    else: p=256
    return 256-p if x<0 else p


def rms_gain(a):
    variance = sum(x*x for x in a)//8 + 256
    half_exp = (variance.bit_length()-1-16)//2
    mantissa = variance >> (2*half_exp) if half_exp >= 0 else variance << (-2*half_exp)
    index, frac = divmod(mantissa-65536, 4096)
    left = round(65536/sqrt(1+index/16))
    right = round(65536/sqrt(1+(index+1)/16))
    gain = left-((left-right)*frac+2048)//4096
    return (gain + 2**(half_exp-1)) >> half_exp if half_exp > 0 else gain << -half_exp


def vectors():
    rng=random.Random(80137)
    edges=[-32768,-32767,-1025,-1024,-513,-512,-257,-256,-1,0,1,255,256,511,512,1023,1024,32766,32767]
    for n in range(256*8+8200):
        long_chain=n>=256*8
        op=2 if long_chain else n%8
        row=n//8
        def sample():
            return rng.choice(edges) if row%2 else rng.randint(-32768,32767)
        a=[sample() for _ in range(8)]
        b=[sample() for _ in a]
        rot=[]
        for k in range(4):
            angle=(row+7*k)*tau/64
            rot.extend([round(256*cos(angle)), round(256*sin(angle))])
        if op==2 and not long_chain and row%3==0:
            a=[rng.randrange(-256,257) for _ in a]
        if long_chain:
            a=[0]*8
        cont=(n>2048) if long_chain else (row%4!=0)
        hi,lo,am,sc=0,0,0,0
        smmax,den=0,0
        if op==0: out=[x+y for x,y in zip(a,b)]
        elif op==1: out=[x*y//256 for x,y in zip(a,b)]
        elif op==2:
            smmax=max(max(a),prev_max) if cont else max(a)
            exponentials=[exp_q8(x-smmax) for x in a]
            den=(prev_sum*exp_q8(prev_max-smmax)//256 if cont else 0)+sum(exponentials)
            out=[e*256//den for e in exponentials]
            prev_max,prev_sum=smmax,den
        elif op==3:
            out=[]
            for i in range(0,8,2):
                x,y=a[i:i+2]; c,s=rot[i:i+2]
                out.extend([(x*c-y*s)//256,(x*s+y*c)//256])
        elif op==4:
            gain=rms_gain(a)
            out=[(x*gain//65536)*y//256 for x,y in zip(a,b)]
        elif op==5: out=[(x*gate_q8(x)//256)*y//256 for x,y in zip(a,b)]
        else:
            hi,lo=max(a),min(a); am=max(map(abs,a))
            pos=7 if op==6 else 127
            sc=max(1,am//pos)
            out=[clamp((-1 if x<0 else 1)*(abs(x)//sc),-pos-1,pos) for x in a]
        opcode=0x20+min(op,6)
        tag=(n*57+19)%256
        cmd=(opcode<<122) | (int(op!=6)<<116) | (tag<<96) | (int(op==2 and cont)<<16)
        yield (op,tag,cmd,pack(a,16),pack(b,16),pack(rot,16),
               pack([clamp(x,-32768,32767) for x in out],16),
               pack([lo,hi,am,sc],16),smmax & 65535,den)


if __name__=="__main__":
    with (Path(sys.argv[1])/"vectors.txt").open("w") as f:
        cases = islice(vectors(), 32) if "--chip" in sys.argv[2:] else vectors()
        for row in cases:
            print(*(format(x,"x") for x in row),file=f)
