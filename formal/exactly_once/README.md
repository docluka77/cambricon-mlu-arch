# ACK erasure and exactly-once score delivery

There are two different receipt boundaries. The first guards the
unicast FIFO at each hop of the four-chip loopback. The second is
the destination score join for four real accelerator shards.

## Link

Set LINK_GUARD and ACK_ERASURE on mlu_4chip_oam_node. Tie drop_ack_i low
for normal operation. A high bit erases feedback after a successful
unicast receive on that lane. The sender retains the accepted word while
waiting for the ACK. The receiver advances its delivery phase only on
the first good transfer. The sender advances its phase only on the ACK.
A replay with different phases receives another ACK without another
FIFO write. Neither bit resets on local PCS reset. Compare protocol
state, not payload equality, since distinct flits can carry equal data.
The five-bit PCS sequence and CRC may change during re-encoding.
duplicate_o indicates suppressed copies per lane and cycle.

This alternating-bit model assumes one unacknowledged unicast per
physical hop and an ordered same-cycle feedback path. The phases are
internal to the loopback. A split endpoint needs an integrity-protected
phase on the wire. Unilateral reset of the delivery state, arbitrary
late ACKs and failover to another physical link are out of scope.
Collective control in the node uses its original path.

## Application

With ACK_ERASURE enabled on mlu_oam_recovery, drop_receipt_i erases the
return receipt for the current ingress score. Eight tags with four
independent shards each may be live. done records the first consumer
acceptance or deadline result. confirmed stops retries. Replaying a
committed tag/source regenerates the receipt and increments stale_o
without another join. A retired tag releases all credits even when
its last receipt was erased. A delayed response from a previous tag
generation cannot confirm a new reservation. Tags include a generation
and may not repeat while stale copies can exist. The current timeout
and retry limits still apply to shards that were never received.
Default configurations do not inject ACK faults.

## Reproduction

Run from the repository root with VCS/UVM, Yosys/slang and Bitwuzla.

```sh
python3 -B uvm_tb/vcs/run.py mlu_oam_cut mlu_oam_packets digits_four --out results --jobs 1
bash formal/exactly_once/run.sh proof
bash formal/oam_recovery/run.sh legacy_proof
bash formal/packet_retry/run.sh replay_proof
bash formal/link_guard/run.sh guard_proof
```

Seeds 859 through 862 erase the first ACK, cut the link at a header,
body 1, body 2 or tail, then erase three more receipts across recovery.
Each seed checks 384 flits including source, destination, sequence and
per-VC framing. Each observes five good receives of the targeted word
and four suppressions. Bypassing the FIFO qualifier by replacing
.in_valid(deliver) with .in_valid(data_rx) in a scratch netlist causes
seed 860 to fail ORDER at source 1, sequence 1 when 2 is expected.

| Four-chip Digits seed | Erasures | Suppressed | Completed samples | Cycles |
|---|---:|---:|---:|---:|
| 8790 control | 0 | 0 | 90 | 4,667 |
| 8800 application | 12 | 12 | 90 | 4,666 |
| 8801 link | 296 | 296 | 90 | 4,666 |

Each run checks 360 partials and 1,096 retired instructions with peak
occupancy eight. The two injection cases have different random seeds
and CRC patterns. These counts do not establish a speedup.
The two 20-step bounded proofs check acceptance versus ACK under
arbitrary erasures, retained payload, repeated receipts and stale
generation rejection. Covers include a duplicate after local reset
and exhaustion of both retries. Permanent loss does not imply liveness.

## Standalone mapping

Set VIEWS and CORNERS to absolute SG13 nominal and slow/fast library
directories with OpenSTA on PATH. Compare both runs at a 20 ns ideal
clock with 0.1 ns input slew, zero I/O delays and 5 fF output loads.

```sh
UNBUFFERED=1 bash formal/exactly_once/synth.sh direct
bash formal/exactly_once/synth.sh buffered
```

The raw recovery bridge with explicit receipts had SS slack −6.8179 ns
from active[4] to a retry counter. Four heavily loaded combinational
arcs dominated. ABC fanout buffering and sizing gave the following
estimates. The baseline uses the same RTL with erasures disabled.
The two mappings do not have identical gate decomposition.

| Block | Area µm² | SS setup ns | TT setup ns | FF setup ns | Min hold ns |
|---|---:|---:|---:|---:|---:|
| Link, bypass | 13096.23 | 16.8792 | 18.0171 | 18.6865 | 0.0000 |
| Link, qualified | 13263.11 | 17.1538 | 18.2084 | 18.8061 | 0.0702 |
| Bridge, implicit receipt | 475347.02 | 14.1458 | 16.2922 | 17.5172 | 0.0665 |
| Bridge, explicit receipt | 471964.00 | 14.1458 | 16.2922 | 17.5172 | 0.0672 |

Link bypass has a wire-through path. Link numbers exclude the router
and PCS. No routed parasitics or full-chip frequency are assumed.
