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

## External operator library regression

The CPU oracle uses PyTorch 2.4.1, int64 tensor arithmetic for fixed-point contracts and float64 kernels for the mathematical comparisons. Each software seed covers all seven VFU opcodes plus both quantization precisions. It checks Q8.8 arithmetic, complex rotation using quantized coefficients, all-equal Softmax, SiLU gates at -32/0/+32 and unsigned absolute magnitudes bit for bit. RMSNorm uses epsilon 1/256 and gamma in [-1,1] with a three-output-code acceptance limit.

Two additional seeded sweeps compare nonuniform eight-lane Softmax and SwiGLU directly against PyTorch over Q8.8 input logits or gates in [-8,8]. The explicit output-error limits are 12 codes for Softmax and 21 for SwiGLU with unit-bounded up projections. The Softmax denominator must be within 140 Q8 codes, and the exact maximum and completion tag are also checked. The simulator logs measured maximum output errors. The `vfu_operators` and `vfu_dpi` suites separately check the implemented fixed-point algorithms bit for bit, including registered control flow. The long Softmax continuation is in `vfu_operators`.

The tested Python dependencies are listed in `uvm_tb/vcs/torch_vfu/requirements.txt`. The following example runs three reproducible batches from the repository root. Each batch uses two different CPU seeds. Use an unused output directory for each run. The build directory retains the generated vectors and software seed/version receipt alongside the VCS logs.

```sh
set -e
for seed in 41327 41329 41331; do
  OPLIB_SEED="$seed" python3 -B uvm_tb/vcs/run.py torch_vfu --out "build/torch_vfu-$seed" --jobs 1
done
```

## Commercial SoC, Multi-Clock CDC, Deep-Pipe VFU, Multi-Stream CNCL & End-to-End AI Model Suites

The full **17-suite commercial regression (`66` test cases)** covers the AXI4-Lite/AXI4 Master SoC bridge + Dual-Pipe DMA (`axi4_commercial_soc`), **3-clock-domain asynchronous CDC SoC (`cdc_multiclock_soc`, prime-ratio `host_clk` / `core_clk` / `hbm_clk`)**, **7-stage deep-pipelined GHz VFU (`vfu_deep_pipe`, 10,248 cmds / 81,984 lanes bit-exact)**, programmable command processor (`prog_soc_ctrl`), 2/4/8/16-stream fault-tolerant PCS rings (`dma_pair`, `dma_multi_stream`, `dma_multi8`, `dma_multi16`), 4-node & 8-node 7-op CNCL collective fabrics (`coll_fabric4`, `coll_fabric8`), and **8 real & automated `torch.fx` compiled AI model executions** (`real_models_1chip`, `real_models_4chip`, `scripts/run_all_models_and_fx_vcs.sh`):

```sh
# Run the complete 17-suite commercial VCS + UVM 1.2 regression (66 test cases)
make vcs

# Run all 8 real + automated torch.fx AI models end-to-end on Synopsys VCS RTL
make fx-models

# Or invoke targeted commercial SoC / CDC / deep-pipe / multi-stream / CNCL suites directly
python3 -B uvm_tb/vcs/run.py axi4_commercial_soc cdc_multiclock_soc vfu_deep_pipe prog_soc_ctrl dma_multi_stream dma_multi8 dma_multi16 coll_fabric4 coll_fabric8 --out build/vcs_commercial --jobs 2
```

