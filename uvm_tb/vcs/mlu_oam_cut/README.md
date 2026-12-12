# Mid-packet outage at the OAM PCS

The synchronous loopback PCS acknowledges or rejects the current word
in its issue cycle and services a replay before accepting a new word.
If the link goes down on that replay, the PCS can consume its buffered
copy with no feedback. A later local PCS reset also clears its sequence
state. With LINK_GUARD enabled the node now retains one rejected
non-discardable unicast word outside that reset. Pending data blocks
new admissions on this link. A cut during replay forces retraining even
when down only pulses for one cycle. The first post-reset transfer
re-encodes the saved payload with the restarted PCS sequence. The RX
FIFO, router packet lock and arbitration state are not reset.

Run python3 -B uvm_tb/vcs/run.py mlu_oam_cut mlu_oam_packets digits_four
digits_oam --out results --jobs 1 from the repository root. The cut suite
rejects a selected flit and disconnects the link on its internal replay.
It checks the first retry word before PCS encoding, one isolated reset,
zero peer isolation, no discards, delivery and per-source per-VC order.
Every seed transfers 96 four-flit packets under randomized backpressure.

| Seed | Link | Flit | Down cycles | Cycles to ACK after initial NACK |
|---|---:|---|---:|---:|
| 855 | 0 | body 1 | 27 | 41 |
| 856 | 1 | body 2 | 1 | 27 |
| 857 | 1 | tail | 34 | 48 |
| 858 | 0 | header | 21 | 35 |

This tests one outstanding rejected transfer with same-cycle feedback.
It does not model asymmetric reset, lost ACK on a delivered packet,
multiple outstanding replays, permanent failover or all-reduce cuts.
Score-only expiration handling remains in the earlier digits_four test.

From the repository root, bash formal/packet_retry/run.sh PROOF runs a
20-step check with arbitrary payload and lock chatter, shortened counters
and a forced cut at the replay. The cover requires successful recovery.

## Incremental cost

Run bash formal/packet_retry/synth.sh OUT with absolute VIEWS and CORNERS
paths for the nominal and slow/fast SG13 standard-cell libraries, Yosys
with slang and OpenSTA. One link guard plus retained payload, excluding
PCS and routers, takes 12,918.11 µm² against 4,181.81 µm² for the guard.
At 20 ns, zero I/O delays and 5 fF loads, setup slack changed from
16.4937 to 11.8395 ns at SS, 17.7672 to 14.6731 ns at TT, and
18.5256 to 16.5087 ns at FF. Worst new hold slack was +0.0629 ns.
These are mapped standalone paths with ideal clock and no interconnect.
