# DMA to four-rank Ring AllReduce

mlu_dma_allreduce accepts four unretired commands including the executing
one. Each command has a 32-bit tag, eight samples of eight signed INT8
features, eight signed weights and two signed bias bytes (64 times the
low byte plus the high byte). The input producer holds its command
through ready. The ordered result contains four copies of eight signed
34-bit sums. The controller holds the head until output acceptance.

Four mlu_chip_top instances run the BANG instruction streams. Each rank
loads two weights and its private activations through the shared SRAM.
Only rank zero adds the bias. Each chip retires four WRAM transfers and
eight sets of input DMA, MATMUL and output DMA, for 28 instructions.
The controller reads the DMA destination, runs ReduceScatter and
AllGather over four dedicated mlu_c2c_serdes_pcs links, then stores
and rereads the sums at SRAM words 64 through 71. The testbench drives
only descriptors, link conditions and output readiness. The internal
SRAM port is dedicated to this controller during the job.

The window mode sends both flits of a chunk before either receipt has
returned. ACK and NACK carry a cumulative prefix with a two-register
return path. A timeout requests replay at the oldest unconfirmed
sequence. The receive PCS rejects duplicates across 5-bit wrap.
Feedback can be erased but stays ordered. Forward progress requires
eventual link recovery and output service. All ranks share reset.
One collective uses the ring at a time. Other accepted commands wait
in FIFO order. The original single-credit mode remains the default.

## Reproduce

    python3 -B uvm_tb/vcs/run.py dma_ring pcs_ring --jobs 1 --out sim_out
    bash formal/dma_ring/run.sh window_proof
    bash formal/dma_ring/queue.sh queue_proof
    bash formal/pcs_ring/run.sh original_proof

The [receipt](results.json) includes four positive seeds, each with
90 held-out Digits samples and 166 random examples. An independent
scoreboard checks every rank's DMA result, every accepted hop and each
SRAM readback. The run crosses full queues, command tag wrap, sequence
wrap, lost ACKs, corruption, outages and stalled retirement. Seed 8905
changes one input and must fail the partial-result check.

The bounded checks cover a real PCS edge under arbitrary stalls and
erasures for 19 clocks, the rank arithmetic with reliable two-cycle
receipts for 30 clocks and the extracted FIFO with abstract completion
latencies for 26 clocks. Arithmetic uses a symbolic word per rank
replicated across lanes. The FIFO checks tags and one payload byte.
The integrated Yosys slang hierarchy and structural check reported zero
problems. These checks do not prove unbounded delivery or analog behavior.
