# OAM unicast retirement regression

Run from the repository root with VCS and UVM 1.2 available.

```sh
python3 -B uvm_tb/vcs/run.py mlu_oam_retirement mlu_oam_stall_trace mlu_oam_packets --out /path/to/new-run --jobs 1
```

Four sources each hold 512 distinct requests until TX handshake. All
four target the same chip on aperture 0 and VC 0. A destination pauses for
83 clocks out of 211 and also randomly stalls during the service window.
The positive tests cover each of the four hot destinations separately.

The scoreboard records a timestamp per source and sequence on acceptance.
RX may interleave sources. Each source must arrive in order at the selected
chip with the expected header bits 127..117 and all 96 address/payload bits.
Transport metadata in bits 116..96 can change in flight. All 128 bits must
stay stable while the sink is stalled. A request may wait at most 512 clocks
for admission and 512 from admission through retirement under this stimulus.
These limits apply to this test's sink schedule. An unbounded receiver stall
has no finite delivery bound. The test checks at least 64 drain cycles and
requires both source and sink pressure. Seed 87602 changes one expected bit
and must fail specifically at ENDPOINT_DATA.

| Seed | Destination | Accepted | Retired | Max admission wait | Max age |
| --- | --- | --- | --- | --- | --- |
| 87600 | 0 | 2048 | 2048 | 92 | 130 |
| 87603 | 1 | 2048 | 2048 | 91 | 130 |
| 87604 | 2 | 2048 | 2048 | 96 | 134 |
| 87601 | 3 | 2048 | 2048 | 94 | 151 |

The five prior stall traces and both packet tests passed in the same run.
This check covers the OAM transport. Collectives and compute use separate
tests. The pressure run does not establish their end-to-end correctness.
