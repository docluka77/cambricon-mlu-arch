# Two concurrent DMA AllReduce jobs on four PCS links

The optional mlu_dma_pair endpoint has four live command slots and two
independent four-rank compute and storage contexts. Each context runs one
job at a time. Hosts can reuse a 32-bit tag, even across adjacent commands.
Slot parity selects the context. A younger result waits in HOLD for ordered
host retirement. This costs an extra compute context and can block a ready
younger job. The existing single-context endpoint remains available.

Each directed physical link carries both streams. An accepted packet stores
its owner in a two-entry FIFO. ACKs pop that FIFO, independent of the
current arbiter choice. The VC travels in bit 125 of the CRC-protected
header. This reserves the original logical channel bit on both ends.
Both endpoints must use this protocol. While both request, issued packets
alternate. Fairness counts grants, not cycles under link failure.

Run from the repository root using fresh output directories.

    python3 -B uvm_tb/vcs/run.py dma_pair --out "$OUT/uvm" --jobs 1
    python3 -B formal/dma_pair/receipt.py "$OUT/uvm/dma_pair"
    bash formal/dma_pair/run.sh "$OUT/edge"
    bash formal/dma_pair/queue.sh "$OUT/queue"

The node02 VCS X-2025.06-SP1 run checked 32 jobs per seed, including
each rank's signed partials, every hop and lane, and all four readbacks.
8911 is clean, 8912 introduces directed outages, 8913 mixes random faults,
8914 also removes all links simultaneously and repeats adjacent tags.
8915 deliberately corrupts the second input and must trip the shard checker.
The stored single-context clean run took 10,668 clocks vs 5,467 here.
These are simulation cycles on the same workload with randomized host
backpressure, different seeds and more compute hardware. They are not a
matched-stall comparison or a measured wall-clock chip throughput.

Yosys/slang and Bitwuzla passed assertions and reached covers for the
real dual-VC PCS link over 19 steps and the extracted host queue over
17 steps. The link proof permits arbitrary stalls, erasures and CRC
injection for four frames. The queue proof abstracts rank completion and
uses symbolic tags. Separate covers reach mixed credits, replay after
loss, a stalled host and a younger completion before the head drains.
This is bounded safety and reachability, with no claim of eventual
delivery during an indefinite outage, warm reset or rank loss.
