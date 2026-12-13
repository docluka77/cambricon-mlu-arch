# Four-rank Ring AllReduce with PCS replay

Each rank starts with eight signed INT32 values and keeps eight signed
34-bit partials. Each step sends two flits for chunk (rank minus step)
modulo four. The predecessor supplies the previous chunk. Steps 0 to 2
add incoming words to local partials. Steps 3 to 5 copy completed sums.
Each rank advances independently when both outgoing words have been
acknowledged and both incoming words consumed. A result is held until
that client accepts it. All four clients must retire before a new vector.

Four unidirectional edges each instantiate the repository's
mlu_c2c_serdes_pcs, including CRC16, five-bit sequence numbers and
the hardware replay buffer. Only one flit is outstanding per edge.
The sender requests replay when a transfer has no response for eight
idle clocks. A receiver that already accepted a flit rejects its next
copy with the successor sequence. The sender interprets that indication
as cumulative confirmation, including across 31 to 0 wrap.

The wire model can erase a frame, corrupt the protected payload bit
or erase its synchronous response. The control channel cannot inject
old or forged responses. A down edge retains endpoint state and has to
return for progress. Unilateral reset, arbitrary feedback delay and
indefinite failure are outside this protocol. There is one vector in
flight. This is independent of the earlier multi-tag rooted broadcaster.

## Verification

From the repository root choose fresh output directories.

```sh
python3 -B uvm_tb/vcs/run.py pcs_ring --out ring_run --jobs 1
bash formal/pcs_ring/run.sh ring_formal
```

The testbench reads 360 partials from four actual chip instances after
their DMA, WRAM and INT8 matrix instructions. It checks the partials
and packs the SRAM results into twelve eight-element vectors, with six
zero pads. This staging is performed by the testbench. The ring itself
uses synthesizable rank and PCS logic. Another 52 vectors exercise
INT32 extremes and random lanes. The monitor independently computes
each hop's source set, expected sum, framing, sequence, lane, phase,
tag, destination and final data. It checks output stability on stalls.

[Four positive runs](results.json) cover 256 vectors with 12,288 accepted
flits, 384 sequence wraps and 8,192 checked output words. The 9,461
retries include backpressure. The runs include 1,737 injected CRC flips,
2,039 attempts on down edges and 1,303 lost successful receipts. Each
lost receipt was recovered through duplicate recognition. Seed 8824
changes one source after checking the SRAM data and fails RING_HOP at
vector 1, source 1, hop 0. In a separate build, removing duplicate_o
from acked_o makes seed 8821 fail the progress watchdog.

Two 18-step bounded proofs separate the failure domains. The arithmetic
harness connects the four actual rank state machines with reliable
transport, with one arbitrary INT32 value per rank replicated across its
lanes. The edge harness drives one actual PCS with three distinct words
and arbitrary stalls, corruption, wire loss and feedback erasure.
Covers reach a drained collective, a successful replay and drain after
a lost ACK. Simulation checks heterogeneous lanes and concurrent faults.
No unbounded liveness or physical SerDes claim is made.
