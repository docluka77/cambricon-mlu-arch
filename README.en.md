# Cambricon MLU590 / MLU690 architecture study

[中文主页](README.md) · [Phase 4A](docs/PHASE4A.md) · [Illustrated guide in Chinese](docs/ARCHITECTURE.md) · [Six figures in PDF](docs/figures/architecture.pdf) · [Editable draw.io source](docs/figures/architecture.drawio) · [Verification records](results/master_audit_summary.json)

Follow a 128-bit instruction from a Python reference model to a SystemVerilog scoreboard, banked memories and tensor writeback. A separate four-rank design lets you trace two AllReduce schedules and inspect how link replay stalls progress.

![One cluster with four IPUs and an MPU. An enlarged IPU shows how NRAM and WRAM feed tensor and vector operations.](docs/figures/chip.svg)

**Figure 1.** The [chip top](rtl/mlu_chip_top.sv) instantiates one [cluster](rtl/mlu_mtp_cluster.sv). Its four IPUs access a shared SRAM through the MPU and global memory through a separate arbiter. The inset shows two [IPU](rtl/mlu_ipu_core.sv) datapaths. Orange marks the MPU broadcast and the tensor interface.

> This independent project studies `MLUarch05` and `MLUarch06`. The instruction encoding, storage dimensions and cycle behavior describe this repository. Compatibility with vendor binaries and timing on commercial silicon remain unverified.

## Phase 4A · Development measurements

**Both compute blocks met the 1 GHz constraint at SS, TT and FF after routing.** SS setup slack reached **+3.846 ps** on TFU and **+5.557 ps** on VFU. The narrowest hold margin was **+1.302 ps** on TFU at FF.

> These block-level ASAP7 results come from an unmerged `…/oam-flow-control` working tree based on [`70f711c`](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9). The public commit is the control revision. The measured RTL changes are absent from both that commit and `main`.

[Measurements and methods (Chinese)](docs/PHASE4A.md) · [Eight figures in English (PDF)](docs/figures/phase4a/phase4a.pdf) · [Editable pipelines](docs/figures/phase4a/pipelines.drawio) · [Run the main branch](#first-run)

![Final DEF signal and clock centerlines on TFU and VFU, with separate 20 micrometre scale bars.](docs/figures/phase4a/routed.png)

**Detailed routes.** Line widths are enlarged. Supply grids, pins and via shapes are omitted. The [TFU placement](docs/figures/phase4a/tfu-layout.png) and [VFU placement](docs/figures/phase4a/vfu-layout.png) show individual cell footprints and a 14 × 14 µm routing window per block.

![Three TFU MAC stages feed a shared two-stage quantizer. Eight lanes take nine quantization cycles.](docs/figures/phase4a/tfu.svg)

**TFU.** Once the MAC drains, `QUANT_MM` rotates eight lanes through one multiplier. The pack stage emits the first byte in cycle two and the last in cycle nine.

![Seven VFU steps. VREQUANT splits a 48-bit arithmetic shift between the S2B and S2C stages.](docs/figures/phase4a/vfu.svg)

**VFU.** S2B combines two products, adds the rounding bias and shifts by whole bytes. S2C handles the remaining bits and saturation. The command port accepts work only in `IDLE`.

![Minimum setup and hold slack at SS, TT and FF with extracted parasitics and propagated clocks.](docs/figures/phase4a/corners.svg)

**Timing.** Each routed block uses one SPEF across three cell corners. Buffer changes eliminated 214 failing TFU endpoints and 365 failing VFU endpoints at SS. [Compare the 400 worst endpoints in each run.](docs/figures/phase4a/tail.svg)

![Matched RTL comparison at TT without wire RC, followed by a separate fixed-RTL comparison at SS after routing.](docs/figures/phase4a/ppa.svg)

**PPA.** In the controlled RVT comparison after clock tree synthesis, cell area fell 40.6% on TFU and 24.9% on VFU. Estimated power rose 7.5% on TFU and fell 77.0% on VFU. The top panel excludes wire RC. The bottom panel holds RTL fixed and includes extracted parasitics. Both use default switching activity. [Full results](docs/PHASE4A.md#ppa)

## First run

Run `make golden` from the repository root with Python 3 and NumPy. The [test](arch_model/test_cambricon_golden.py) checks 25 opcodes, instruction packing, CRC-16 and all 2,556 pairs of flipped bits in a 72-bit codeword. It rewrites [the reference vectors](arch_model/vectors/golden_vectors.json).

Try the NRAM address mapping directly. The Python interface takes byte addresses.

```bash
python3 - <<'PY'
from arch_model.cambricon_mlu_golden import CambriconMluGoldenModel as MLU

print([MLU.nram_bank_index(64 * i) for i in range(8)])
print([MLU.nram_bank_index(addr) for addr in (0, 72)])
PY
```

The first line prints `[0, 1, 2, 3, 4, 5, 6, 7]`. The second prints `[0, 0]`. XOR distributes a 64-byte stride across banks but still maps some different addresses to the same bank.

## Read the hardware

| Figure | What to follow | RTL |
|---|---|---|
| [1 · Cluster](docs/figures/chip.svg) | Four IPUs share an MPU, a barrier and a global-memory port | [Cluster](rtl/mlu_mtp_cluster.sv) · [MPU](rtl/mlu_mpu_core.sv) |
| [2 · Issue](docs/figures/issue.svg) | An eight-slot scoreboard can stall a tensor instruction while DMA is active | [Instruction fields](rtl/mlu_pkg.sv) · [ICU](rtl/mlu_bang_icu.sv) |
| [3 · Tensor unit](docs/figures/tensor.svg) | Two indices select activation bytes. A quantized result contains six raw accumulators and eight signed bytes | [TFU](rtl/mlu_tfu_fractal_mac.sv) · [Weight buffer](rtl/mlu_wram_weight_buffer.sv) |
| [4 · NRAM](docs/figures/banks.svg) | The low three row bits change the physical bank selection | [Scratchpad](rtl/mlu_nram_banked_scratchpad.sv) · [SECDED](sram_ip/mlu_sram_secded_ecc.sv) |
| [5 · AllReduce](docs/figures/collective.svg) | A four-rank state machine shares stall signals with the link layer | [Node](rtl/mlu_4chip_oam_node.sv) · [PCS](rtl/mlu_c2c_serdes_pcs.sv) |
| [6 · Development snapshot](docs/figures/development.svg) | FX lowering and three clock domains at `70f711c` | [FX frontend](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/compiler/mlu_fx_frontend.py) · [SoC](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/rtl/mlu_multidomain_soc_top.sv) |

## Four ranks, two schedules

![Starting at 1, 2, 4 and 8, all ranks reach 15 in three ring steps or two butterfly steps. The unicast path has separate replay feedback.](docs/figures/collective.svg)

**Figure 5.** Rank 0 adds 8, 4 and 2 in ring mode. In butterfly mode it first forms 3 and then adds its partner’s 12. A step counts one update of the reduction registers. Injected errors and PCS backpressure can add clock cycles. The unicast data path appears separately in panel c.

## What the published checks cover

The [audit summary](results/master_audit_summary.json) records 18 lint targets, 10 UVM suites and 10 property suites. The [coverage report](results/COVERAGE_CLOSURE_REPORT.md) counts 463 of 470 unique executable lines and 150 of 150 functional bins. The [mutation campaign](formal/mutation_testing/MUTATION_REPORT.md) detected 20 injected defects.

[Equivalence checks](formal/STAGE15_GATE_EQUIV_SUMMARY.md) cover 12 modules with individual assumptions and bounds. [Dynamic gate simulation](docs/GLS_ASAP7_NETLIST_VERIFICATION.md) covers eight blocks, with zero mismatches in 39,695 comparisons over 5,000 cycles. The [ASAP7 and SKY130 synthesis experiments](synth/PPA_SUMMARY.md) use reduced memory depths. They do not establish full-chip timing or silicon performance.

Run `make lint` with Verilator. Check the [Makefile](Makefile) and the suite scripts before launching larger experiments. Several archived launchers require site-specific tool paths and some UVM filenames differ from the aggregate target.

The [published development snapshot](https://github.com/docluka77/cambricon-mlu-arch/tree/70f711c300210c177a104e925f57156d987294d9) includes PyTorch FX, AXI, asynchronous FIFOs and [additional model runs](https://github.com/docluka77/cambricon-mlu-arch/blob/70f711c300210c177a104e925f57156d987294d9/scripts/run_all_models_and_fx_vcs.sh). Its build targets and results are separate from `main`.

[Sources and figure notes](docs/ARCHITECTURE.md#references) · [Apache License 2.0](LICENSE)
