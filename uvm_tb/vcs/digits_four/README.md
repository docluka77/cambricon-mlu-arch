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
admissions. Recovery from that fault requires reset. The recovery bridge supplies terminal status for lost shards.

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

## Retry and terminal timeout

mlu_oam_recovery sits on both sides of the OAM node. It shadows actual
join reservations and pops and holds a copy of accepted source packets.
Each source has an output register. A held packet stays stable even when
the corresponding transaction has expired. Up to two retries can be
scheduled after 80 wait clocks each, independent of transport CRC retry.
The receiver uses the full 32-bit generation-qualified tag and source
mask. The host must not wrap a tag into reuse within packet lifetime.
The output is intended for the always-ready receive port of the join.
When the reservation age reaches 1200 clocks the bridge emits one MISS
per remaining source before accepting more data. Duplicate or old
packets are counted and discarded. Malformed headers are protocol errors.

Seed 8794 adds loss after the receiving router. It drops the first copy
of sample 12 from chip 2, all attempts for sample 38 from chip 1, and
all attempts for sample 52 from chips 0 and 3. One expired sample 38
response is inserted again after sample 48 retires. Check every original
and replay word, the retry cap, precise timeout windows, stale counter,
final masks, all unaffected samples, and reuse of the eight credits
without reset. The existing missing-read and cancellation cases remain
enabled. Permanent loss here means a packet black hole after acceptance.
A physically wedged sender that cannot accept any further traffic needs
a separate link-reset or rerouting policy.

```sh
bash formal/oam_recovery/run.sh build/recovery_proof
```

The bounded test uses shorter counters and arbitrary signed data. It
checks the original transfer and two retry cycles, success or expiration,
then both a duplicate and a stale packet with the previous generation.
Both cover statements must be reached in the 20-step trace.

Seed 8795 extends 8794 with a complete destination-side blackout of
chip 2 packets for samples 64 through 75. The loss lasts beyond the
eight available credits. All twelve samples must return only chip 2's
missing bit, each with exactly two retries. Samples 76 through 89
must then retire their correct integer scores without further chip 2
retries. No reset or software queue flush separates these phases.

## Sender link loss and local PCS recovery

Enable LINK_GUARD on the four-chip node and supply synchronous link_down_i
and link_locked_i per transmitter. The default leaves existing users in
bypass. A reported outage stops transmission immediately. A 16-cycle
outage or replay stall isolates the transmitter. During isolation only
recognized, standalone score, missing or cancellation flits can drain.
The existing end-to-end retry and expiration machinery owns recovery.
Unrelated payloads and open packets stay backpressured. This test does
not establish recovery of arbitrary multi-flit packets or model analog
link training.

Run the digits_four suite with the normal VCS driver. Seed 8796 takes
link zero down on sample 32. It holds the outage through 36 discarded
attempts, then removes lock once during retraining. Other links must
keep delivering packets. New admissions pause at sample 44 until the
local guard sees eight consecutive locked cycles. Checks include 90
ordered outcomes, 12 source-specific failures, two retries per affected
sample, one local recovery and no stale result. No chip reset is issued.
From the repository root, run bash formal/link_guard/run.sh with a fresh
output directory for a 20-step bounded check using three-cycle counters
and arbitrary down, backpressure and lock signals. Covers exercise a
flap during training and two separate recoveries.
