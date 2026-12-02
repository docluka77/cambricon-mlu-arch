# MPU and chip-level VCS/UVM regression

The MPU tests exercise SRAM writes while transmitting reductions. A VC0 packet overwrites its word and a VC1 reduction adds to it, including when a local transmission is stalled. The three-beat tests stall the first, middle or final flit, compare its full 128 bits while held, and read back the source, destination and adjacent guard word. The chip-level broadcast test checks that a returning reduction waits for the SRAM port during a 24-beat broadcast.

With a destination initialized to 16, the VC0 overlap test originally read 19 after an incoming write of 3. Its repaired result is 3. Changing only the incoming VC to 1 yields 19. A separate chip-level test reads 19 after a reduction packet returns during broadcast.

Additional suites exercise eight physical SRAM banks, ECC injection at chip pins or directly in a storage cell, the PCS replay window, and packet boundaries and stalls in the four-chip OAM network. The storage-cell suite enables VCS HDL access at compile time.

Run from the repository root with Synopsys VCS and its bundled UVM 1.2 configured on PATH, a working simulator license, compatible C/C++ compilers, and Python 3.7 or later. The launcher accepts an unused output directory. Set VCS_CC and VCS_CXX when your simulator needs explicit compiler paths. Each suite keeps its compile log and a simulation log for each seed. The top-level results.tsv records the outcome of each case. An expected fault must trigger its named UVM checker. The native top suite also needs VCS_HOME and a C++17 compiler (CXX). The optional --coverage flag collects separate VCS databases for each case.

```bash
python3 -B uvm_tb/vcs/run.py mpu_tx_hold mlu_bcast_receive collective_rows_test --out build/vcs_directed --jobs 2
python3 -B uvm_tb/vcs/run.py mlu_link_pins mlu_chip_memory_arch mlu_chip_mpu_pin mlu_chip_cell_fault mlu_pcs_replay_window mlu_oam_stall_trace mlu_oam_packets --out build/vcs_extended --jobs 2 --coverage
```

## Vector and special-function operators

`vfu_operators` exercises VADD, Q8.8 VMUL, online Softmax, RoPE, RMSNorm, SwiGLU and dynamic INT4/INT8 quantization. Python generates the fixed-point expectations, including the piecewise approximations and stage-specific rounding. The scoreboard checks eight lane results and the completion tag for each command, as well as Softmax state and quantization statistics when valid. The 8,200-block constant Softmax stream crosses the old intermediate-product overflow threshold.

`digits_int8` also runs these instructions through chip 0's IPU 0 host interface. See its README for the operand layout.

```sh
python3 -B uvm_tb/vcs/run.py vfu_operators digits_int8 --out build/operator_checks
```
