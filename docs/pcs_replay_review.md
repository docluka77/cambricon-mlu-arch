# PCS replay window review

## Interface boundary

The OAM node feeds transmitted frames through error injection and loops
the receiver NACK back into the same PCS on that edge. The chip top accepts
feedback from outside the chip and connects RX ready to the router. A
combinational dependency from TX ready to NACK would close a loop in OAM.
Keep TX ready dependent only on the registered replay state.

Five-bit sequence tags address eight physical slots. Before this change a
request for 31 immediately after reset made the PCS transmit uninitialized
history. An evicted ID could read an unrelated frame by low-bit aliasing.
When a new TX overwrote the oldest entry on the request edge, the first
replayed frame could also be wrong.

A saturating population count and five-bit modular age admit only live
requests. Age zero requires acceptance of that very frame. An invalid
request cannot start or restart replay. During a full-window overwrite a
one-frame bypass saves the pre-write word for the first replay cycle.
The replay continues through the new frame. A stale request arriving
after eviction is ignored. The interface has no epoch bit. Feedback must
arrive within the sender's retention window and cannot distinguish two
generations separated by 32 transmissions.

## Reproduction and scope

Use Yosys with slang and the project's VCS/UVM environment. OUT must
point to a fresh run root.

```bash
bash formal/pcs_window/run.sh
python3 -B uvm_tb/vcs/run.py mpu_tx_hold mlu_bcast_receive mlu_pcs_replay_window mlu_oam_packets mlu_oam_stall_trace mlu_link_pins collective_rows_test --jobs 1 --out "$OUT/link"
python3 -B uvm_tb/vcs/run.py vfu_operators vfu_dpi torch_vfu digits_int8 --jobs 1 --out "$OUT/arithmetic"
python3 -B uvm_tb/vcs/run.py mlu_chip_cell_fault mlu_chip_mpu_pin mlu_chip_memory_arch --jobs 1 --out "$OUT/chip"
```

The 13-sample black-box check starts with reset and uses absolute issued
indices. It covers control, valid and sequence through a full window.
The command `-falsify -prove hit 0` requires a witness for concurrent
eviction and restart. Its reported counterexample is expected. The
universal transition proof uses arbitrary frame contents and starting
sequence numbers including wrap. It independently enumerates the eight
resident sequence tags, checks saturation and replay progression and
compares all 128 bits of the first replay against the requested entry.
It assumes a legal initial population of at most eight, preserved by the
transition and established by reset.

The UVM test checks empty, stale and future feedback, current-frame
feedback, overlap at capacity, and invalid feedback during replay. After
reset it sends 115 frames, issues 30 requests and checks 130 replays per
seed, including restart at the final frame and multiple sequence wraps.
Both seeds 881 and 882 passed. The formal evidence uses depth eight.
The parameter guard permits power-of-two depths from two through sixteen.
There is no claim of eventual delivery under indefinite NACK.
