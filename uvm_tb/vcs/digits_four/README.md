# Four-chip INT8 classification and ordered retirement

The test connects four independent chip tops to the four OAM endpoints.
It reuses the [90 frozen binary digit samples and their attribution](../digits_int8/README.md).
Each IPU 0 computes two feature contributions. Only chip 0 adds the bias.
Each chip executes four initial weight transfers and three instructions
per sample, including the DMA that writes the computed score back into
SRAM. Four RTL bridges packetize the synchronous read responses. The
driver supplies input data, tags and control, never a computed packet.
Destination 3 receives three remote streams plus its local shard.

The receiver has eight credits. Reserve before issuing any shard, keep
each 32-bit tag unique until retirement, and send exactly one signed
score or explicit error per source. Results retire in reservation order.
The 34-bit sum is meaningful only when both error masks are zero. A
missing SRAM response or canceled read emits a terminal packet. Other
samples can complete without a reset. An unreserved tag, duplicate
source or malformed result raises a sticky protocol fault and stops new
admissions. Recovery from that fault requires reset. A permanently lost
packet without a terminal status still needs a system timeout policy.

The independent monitor checks every source SRAM read tag, partial
score, destination, receive mask, earliest visible result, held result,
age bound and host handshake. Seeds 8790 and 8791 require eight active
samples, reordered deliveries, output stalls, and CRC replay. Seed 8791
injects a missing read at index 21, a cancellation at 41, and both on
different chips at 58. Seeds 8792 and 8793 independently mutate the
expected sum and source and must fail at FOUR_SUM and FOUR_SOURCE.

From the repository root, use fresh output directories.

```sh
python3 -B uvm_tb/vcs/run.py digits_four digits_oam --jobs 1 --out build/four
bash formal/score_join/run.sh build/proof_join
bash formal/score_tx/run.sh
```

The 16-step Bitwuzla harness checks arbitrary signed values and error
masks on a fixed two-tag schedule. The younger tag completes first.
It covers a duplicate, mixed error masks and a sum below signed INT32.
This bound does not establish liveness for arbitrary network traffic.
