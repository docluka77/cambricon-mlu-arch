# Remote retirement of real INT8 digit scores

The host writes the existing [90 frozen samples](../digits_int8/README.md)
through the SRAM port on one chip. IPU 0 executes SRAM-to-NRAM DMA,
TFU matmul and NRAM-to-SRAM DMA for each sample. The four initial DMA
commands program WRAM. The check starts on the first accepted feature
write and ends when OAM endpoint 1 takes the result. The driver never
copies a computed score into a packet. The RTL bridge takes the lower
32 bits of the actual synchronous SRAM response. The OAM node contains
four routers and their PCS links. Only endpoint 0 has a compute chip
attached in this test.

The host must reserve the single slot before granting a score read.
On the response edge, cancel takes priority over missing valid. After
that edge even a cancellation cannot invalidate a response under stall.
The address field contains a 16-bit ordinal and the original 16-bit
dataset ID. The high payload word is SCOR for a valid result, MISS for
an absent response or CANC for a canceled request. Only SCOR contains
a signed logit. The other low words must be zero. Unexpected grants set
a sticky bridge fault. This protocol assumes fixed one-cycle SRAM reads.
There is no timeout or retry limit for a permanently blocked OAM link.

Run with the same VCS environment as the other suites.

```sh
python3 -B uvm_tb/vcs/run.py digits_oam --jobs 1 --out "$OUT"
bash formal/score_tx/run.sh
```

The UVM monitor recalculates the dot product from signed features and
weights and checks the frozen integer score before driving the sample.
It checks exact timing in the direct test, the tag and data on every
visible cycle, sequence wrap, backpressure stability, bounded drain
and matching CRC, NACK and replay counts in the stressed tests.

| Seed | Retired | SCOR | MISS | CANC | CRC / replays | Max age in clocks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 8780 direct | 90 | 90 | 0 | 0 | 0 / 0 | 33 |
| 8781 blocked | 90 | 90 | 0 | 0 | 102 / 102 | 1372 |
| 8784 recovery | 90 | 84 | 3 | 3 | 101 / 101 | 1371 |

Direct latency from OAM acceptance to remote handshake is four clocks.
Each run retires 274 instructions. The final recovery injection cancels
sample ordinal 64 and suppresses its response simultaneously. All 25
subsequent samples deliver normal scores. Faults are injected at the
bridge input and on the simulated PCS. Seeds 8782 and 8783 deliberately
corrupt the expected score and timing and must trip SCORE_REMOTE and
SCORE_DIRECT. The ten-step Yosys SAT check covers a one-entry ghost queue
and requires a reachable trace with both errors, stall, same-cycle slot
reuse and subsequent success. Its scope ends at the injection handshake.
