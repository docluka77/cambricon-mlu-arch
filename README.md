# Cambricon Siyuan MLU590 / MLU690 (`MLUarch05` / `MLUarch06`)
### Commercial-Grade Open-Source Programmable AI Accelerator RTL, `torch.fx` Compiler, Multi-Clock CDC & UPF 2.1, Fault-Tolerant CNCL Fabric, Multi-Tool Signoff & 7nm/130nm Hard-SRAM Physical Implementation
### 寒武纪思元 590 / 690（`MLUarch05` / `MLUarch06`）商用级开源可编程 AI 加速器全栈硬件复现（RTL · `torch.fx` 编译器 · 多时钟 CDC/UPF 2.1 · 容错集合通信 · 形式化签核 · 7nm/130nm 硬 SRAM 物理实现）

[![Verilator Lint](https://img.shields.io/badge/Verilator_Lint-38%2F38_Modules_0_Warnings-brightgreen?style=for-the-badge)](rtl/)
[![Synopsys VCS UVM 1.2](https://img.shields.io/badge/Synopsys_VCS_%2B_UVM_1.2-17_Suites_%7C_66%2F66_PASS-success?style=for-the-badge)](uvm_tb/vcs/README.md)
[![Real & FX AI Models](https://img.shields.io/badge/PyTorch_%2B_torch.fx_on_RTL-8%2F8_Bit--Exact_(6%2C848_Lanes)-blueviolet?style=for-the-badge)](compiler/mlu_fx_frontend.py)
[![Bitwuzla Formal](https://img.shields.io/badge/SymbiYosys_%2B_Bitwuzla-19%2F19_Proofs_PASS-blue?style=for-the-badge)](formal/)
[![Synopsys DC & Formality](https://img.shields.io/badge/Synopsys_DC_%2B_Formality-10%2F10_EC_(8%2C937_Pts)_%7C_UPF_2.1-orange?style=for-the-badge)](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)
[![ASAP7 7nm OpenROAD](https://img.shields.io/badge/ASAP7_7nm_FinFET-7_Blocks_0--DRC_%7C_1.0--1.9_GHz_FF-purple?style=for-the-badge)](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)
[![IHP SG13G2 Foundry](https://img.shields.io/badge/IHP_SG13G2_Foundry-216_Real_Macros_%7C_0_Blackboxes-teal?style=for-the-badge)](sram_ip/mlu_sram_sp_macro.sv)
[![License](https://img.shields.io/badge/License-Apache_2.0-yellow?style=for-the-badge)](LICENSE)

> **Quick Navigation**:
> [1. Overview](#1-overview--项目概述) ·
> [2. Architecture, CDC & UPF 2.1](#2-system--microarchitecture-cdc--upf-21--系统微架构多时钟域与低功耗签核) ·
> [3. BANG ISA & `torch.fx` Models](#3-128-bit-bang-isa-torchfx-compiler--8-real-ai-models--指令集编译器与真实模型闭环) ·
> [4. Multi-Chip CNCL Fabric](#4-multi-chip-mlu-link-fabric--fault-tolerant-7-op-cncl-collectives--多芯片容错通信) ·
> [5. Verification & Formal](#5-multi-tool-verification--formal-signoff--多工具验证与形式化签核) ·
> [6. 7nm / 130nm Physical PPA](#6-physical-implementation--measured-phase-13-ppa--物理实现与实测-ppa) ·
> [7. Quick Start & Roadmap](#7-repository-layout-quick-start-roadmap--license--目录结构复现与路线图)

---

## 1. Overview | 项目概述

**English**: This repository delivers an end-to-end, tape-out-oriented open-source SystemVerilog reproduction of the **Cambricon Siyuan MLU590 (`MLUarch05`) / MLU690 (`MLUarch06`)** programmable AI accelerator ecosystem. Moving far beyond behavioral models or standalone MAC demos, the project spans:
- **38 zero-warning synthesizable SystemVerilog RTL & SRAM IP modules** (+ 1 shared package `mlu_pkg.sv`) with DFT reset synchronizers (`mlu_reset_sync`), glitch-free clock gating (`mlu_icg_cell`), an ARM IHI 0022E-compliant **AXI4-Lite CSR/IMEM + AXI4 Master HBM bridge** (`mlu_axi4_soc_bridge`), a **3-clock-domain asynchronous CDC SoC** (`mlu_multidomain_soc_top` + Cummings Gray-coded `mlu_async_fifo_cdc`), and **IEEE 1801 UPF 2.1 multi-voltage power intent** (`power/mlu_chip_top.upf`, verified in Synopsys DC with `0` UPF errors).
- **Phase 3 GHz-class 7nm datapath & interconnect closure**: **7-stage deep-pipelined VFU/SFU** (`DEEP_PIPE=1`, **`3.48×`** 7nm speedup `127 → 442 MHz` TT / `599 MHz` FF, `2.81×` DC speedup), **3-stage GHz TFU** (`PIPE_STAGES=3`, shared `32×(9b×9b)` fractal MAC array, `701 MHz` internal MAC TT), **3-phase registered-scrub + 5-level balanced Hsiao ECC hard SRAM** (`2.06×` faster $\to$ **`775 MHz` TT / `1.004 GHz` FF** @ 0-DRC + SPEF with `2× fakeram7_2048x39`, `-35%` vias), **6-level balanced GF(2) CRC-16 C2C PCS** (`2.38×` faster $\to$ **`941 MHz` TT / `1.044 GHz` FF**, **`-75.5%`** power @ 0-DRC + SPEF), O(1) RR grant-first NoC (**`728 MHz` TT / `993 MHz` FF**, `-18.2%` area), Dual-Pipe concurrent `IO-DMA` + `Move-DMA`, and 64B hazard ICU (`766 / 933 MHz`).
- **Automated PyTorch `torch.fx` → BANG ISA compiler & 8 real AI models**: `compiler/mlu_fx_frontend.py` symbolically traces unmodified `torch.nn.Module` models, performs automatic operator fusion (`Linear+ReLU`, `Conv2d+ReLU`, `F.silu*up → OP_BANG_SWIGLU`, residual `VADD`, `MaxPool2d → VMAX`) + PTQ INT8/Q8.8 calibration + scratchpad allocation + 128-bit BANG codegen. All **8 real & `torch.fx` workloads** (`mlp_3layer`, `cnn_2d`, `quant_int4`, `fx_resmlp`, `fx_convpool`, `fx_swiglu_ffn`, and **4-Chip Megatron Tensor-Parallel Transformer** clean & under **769 live PCS hard resets**) execute on Synopsys VCS RTL with **`6,848 / 6,848` lanes 100% bit-exact** (`0.99969–0.99999` cosine similarity vs. PyTorch FP32).
- **Fault-tolerant multi-chip CNCL collectives**: scalable 4/8/16-stream shared-PCS DMA + 4-node & 8-node **7-op CNCL fabric** (`Broadcast`, `Reduce`, `ReduceScatter`, `AllGather`, `AllReduce`, `AllToAll`, `Barrier`) with reset-immune logical `dseq`, 8-state epoch exactly-once commit tracking, and zero silent corruptions under live CRC/ACK-drop/link-cut storms.
- **Dual-PDK physical & commercial EDA signoff**: **Synopsys VCS + UVM 1.2** (`17` suites / `66/66`), **SymbiYosys + Bitwuzla** (`19/19` formal suites incl. `multiclock on` CDC, 6-task TFU & 5-task VFU), **Synopsys DC (`15` blocks) + Formality (`10/10` blocks, `8,937/8,937` compare points) + DC UPF 2.1**, **ASAP7 7nm FinFET 9-metal OpenROAD (`7` blocks 0-DRC + OpenRCX SPEF reaching `1.00–1.90 GHz` FF, `5` heavyweight Post-CTS/GRT blocks, `144`-macro direct full-die `mlu_chip_top` = `0.7133 mm²`)**, paired with **IHP SG13G2 130nm real foundry hard-SRAM-macro silicon baseline (`216` real macros, `0` blackboxes, `4` 0-DRC blocks)**.

**中文简介**：本项目是对**寒武纪思元 MLU590（`MLUarch05`）/ MLU690（`MLUarch06`）**可编程 AI 加速器的商用级全栈开源硬件复现。在完整保留中科院计算所与寒武纪十年论文/专利脉络的基础上，仓库已全面完成三期商用流片级演进：涵盖 **38 个零告警可综合 RTL/SRAM 模块**、**三时钟域异步 CDC SoC 与 IEEE 1801 UPF 2.1 多电源域签核**、**ASAP7 7nm GHz 级微架构深流水重构**（7 级 VFU 提速 `3.48×`、C2C PCS 提速 `2.38×` 至 `1.044 GHz` FF 且功耗降 `75.5%`、双 7nm 硬 SRAM 宏提速 `2.06×` 至 `1.004 GHz` FF、异步 CDC FIFO 达 `1.192 GHz` TT / `1.402 GHz` FF）、**PyTorch `torch.fx` 全自动图编译前端与 8 套真实模型 VCS 逐 bit 精确执行**（含 4 芯片张量并行 Transformer 实时故障风暴闭环），以及 Synopsys VCS/UVM/DC/Formality 与双工艺（ASAP7 7nm + IHP SG13G2 130nm）OpenROAD 物理实现签核。

### Headline Engineering Scoreboard | 核心实测指标总览

| Engineering Pillar | Measured Signoff Result | Evidence & Reproducer |
| :--- | :--- | :--- |
| **RTL Lint & DFT Hygiene** | **38 / 38** RTL/SRAM modules `0` warnings (`Verilator -Wall`); **`0`** `$_ALDFF_PN_` blackboxes | [`Makefile`](Makefile) (`make lint`), [`run_master_audit.py`](run_master_audit.py) |
| **Phase 3 7nm GHz Microarch** | `vfu_sfu_pipe` **`3.48×`** (`127→442 MHz` TT / `599 MHz` FF); `c2c_pcs` **`2.38×`** (`941 MHz` TT / `1.044 GHz` FF, `-75.5%` pwr); `sram_fakeram7` **`2.06×`** (`775 MHz` TT / `1.004 GHz` FF, `-35%` vias); `noc` **`1.70×`** (`728/993 MHz`, `-18.2%` area) | [`CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md`](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md) |
| **Multi-Clock CDC & UPF 2.1** | `mlu_multidomain_soc_top` (`host`/`core`/`hbm` prime async ratios VCS **3/3**); `mlu_async_fifo_cdc` **Bitwuzla `multiclock on` PASS**, **Formality `1,134/1,134`**, **7nm 0-DRC @ `1.192 GHz` TT / `1.402 GHz` FF**; **Synopsys DC UPF 2.1**: `0` UPF errors (`7` domains, `6` switches, `4` retention [`721` ICU FFs/core], `5` PST states) | [`rtl/mlu_multidomain_soc_top.sv`](rtl/mlu_multidomain_soc_top.sv), [`power/mlu_chip_top.upf`](power/mlu_chip_top.upf) |
| **Synopsys VCS + UVM 1.2** | **17 / 17 suites (`66 / 66` tests)** PASS / EXPECTED_FAIL + Dual-PDK Hard SRAM VCS (**2/2 PASS**) | [`uvm_tb/vcs/README.md`](uvm_tb/vcs/README.md) (`make vcs`) |
| **PyTorch `torch.fx` & 8 AI Models** | **8 / 8 end-to-end VCS RTL runs** (`MLP`, `CNN`, `INT4`, **`FXResMLPNet`**, **`FXConvPoolNet`**, **`FXSwiGLUFFN`**, `4-Chip Transformer` clean & 769-reset fault storm): **`6,848 / 6,848` lanes bit-exact** (`0.99969–0.99999` cosine) | [`compiler/mlu_fx_frontend.py`](compiler/mlu_fx_frontend.py), [`scripts/run_all_models_and_fx_vcs.sh`](scripts/run_all_models_and_fx_vcs.sh) (`make fx-models`) |
| **Multi-Chip CNCL Collectives** | 4/8/16 concurrent streams (`6,144` flits, `192` seq wraps) + 4/8-node 7-op CNCL: **7,680 / 7,680** PyTorch lanes bit-exact | [`rtl/mlu_collective_fabric.sv`](rtl/mlu_collective_fabric.sv), [`scripts/verify_collectives_golden.py`](scripts/verify_collectives_golden.py) |
| **Formal & Gate Equivalence** | **19 / 19** SymbiYosys + Bitwuzla suites **PASS** (incl. `tfu_pipelined` 6/6, `vfu_deep_pipe` 5/5, `cdc_async_fifo` `multiclock`); **10 / 10** Synopsys Formality blocks (**`8,937 / 8,937` compare points, `0` fail**) **SUCCEEDED** | [`formal/`](formal/), [`scripts/run_dc_fm_cambricon.sh`](scripts/run_dc_fm_cambricon.sh) |
| **ASAP7 7nm Physical Signoff** | **7 blocks 0-DRC + OpenRCX 7nm SPEF** (`pmu` `1.38/1.90 GHz`, `async_fifo_cdc` `1.19/1.40 GHz`, `c2c_pcs` `941 MHz/1.04 GHz`, `2×FakeRAM7` `775 MHz/1.00 GHz`, `bang_icu` `766/933 MHz`, `mfu_dma` `652/795 MHz`, `tx_lifecycle` `564/699 MHz`) + **direct full-die `mlu_chip_top` (`2.04M` cells + `144` macros = `0.7133 mm²`, `0` blackboxes)** | [`scripts/run_openroad_asap7_cambricon.sh`](scripts/run_openroad_asap7_cambricon.sh), [`scripts/run_asap7_top_sta.sh`](scripts/run_asap7_top_sta.sh) |
| **IHP SG13G2 130nm Baseline** | **4 blocks 0-DRC + OpenRCX SPEF** (incl. 3-hard-macro SRAM & `pmu` @ `210.5 MHz` TT) + `216` real foundry hard macros | [`scripts/run_openroad_sg13_cambricon.sh`](scripts/run_openroad_sg13_cambricon.sh) |

> **Measurement Discipline**: All Synopsys DC, Formality, UPF 2.1, VCS, Bitwuzla, ASAP7 7nm FinFET, and IHP SG13G2 130nm numbers in Sections 1–6.4 are directly harvested from tool signoff logs. Multi-cluster 16–24 cluster commercial die projections and legacy Phase-0 Verilator/Yosys results are explicitly segregated in Sections 5.4 and 6.5.

---

## 2. System & Microarchitecture, CDC & UPF 2.1 | 系统微架构、多时钟域与低功耗签核

### 2.1 3-Clock-Domain Async SoC, IEEE 1801 UPF 2.1 & 4/8-Chip OAM Distributed Fabric

The production SoC top (`mlu_multidomain_soc_top`) isolates **three independent asynchronous clock domains** (`host_clk_i`, `core_clk_i`, `hbm_clk_i`) via four Cummings Gray-coded FWFT async FIFOs (`mlu_async_fifo_cdc`), 2-stage MTBF synchronizers (`mlu_cdc_sync`), and per-domain DFT reset synchronizers (`mlu_reset_sync`). Inside `core_clk_i`, `mlu_chip_top` is partitioned into **7 IEEE 1801 UPF 2.1 power domains** (`PD_AON`, `PD_IPU0..3`, `PD_MPU`, `PD_NOC_SERDES`) with 6 header switches, 6 clamp-0 output isolation strategies, 4 ICU retention strategies (`721` FFs/core), and 5 verified PST states.

```mermaid
flowchart TB
  subgraph HOST["Host Clock Domain (host_clk_i)"]
    AXIL["AXI4-Lite Slave - Host CSR / IMEM / Ring CmdQ"]
    CDC_H["2x mlu_async_fifo_cdc + mlu_cdc_sync (Gray CDC, 1.19 GHz TT / 1.40 GHz FF)"]
  end

  subgraph CORE["Core Compute Clock Domain (core_clk_i) - IEEE 1801 UPF 2.1 (7 Domains, 5 PST States)"]
    DFT["DFT: mlu_reset_sync + mlu_icg_cell (PD_AON)"]
    CP["mlu_cmd_processor - Ring CmdQ, 4-Level HW Loop, 5 Traps, IRQ (PD_AON)"]
    subgraph CHIP["mlu_chip_top - Single Die (144 ASAP7 7nm / 216 SG13G2 Hard SRAM Macros)"]
      subgraph MTP["mlu_mtp_cluster"]
        IPU0["IPU Core 0 (PD_IPU0, SW_IPU0, ISO_IPU0, RET_IPU0)"]
        IPU1["IPU Core 1 (PD_IPU1, SW_IPU1, ISO_IPU1, RET_IPU1)"]
        IPU2["IPU Core 2 (PD_IPU2, SW_IPU2, ISO_IPU2, RET_IPU2)"]
        IPU3["IPU Core 3 (PD_IPU3, SW_IPU3, ISO_IPU3, RET_IPU3)"]
        MPU["mlu_mpu_core + mlu_mpu_shared_sram (PD_MPU, 1-to-4 Bcast, Atomic Add)"]
      end
      NOC["mlu_link_noc_router - O(1) RR, CUT_READY_LOOP (PD_NOC_SERDES, 993 MHz FF)"]
      PCS["mlu_c2c_serdes_pcs - 6-Lvl GF(2) CRC-16, Go-Back-N (PD_NOC_SERDES, 1.044 GHz FF)"]
    end
  end

  subgraph HBM["HBM Clock Domain (hbm_clk_i)"]
    CDC_M["2x mlu_async_fifo_cdc (Gray CDC, RAW-Ordered Bridge)"]
    AXIM["AXI4 Master 64b - External HBM2e / HBM3e GDRAM"]
  end

  subgraph FABRIC["Multi-Chip 4/8-Node OAM Distributed Fabric"]
    RLINK["mlu_reliable_pcs_link - 4/8/16 Streams, WD=4/8 Credits, Reset-Immune dseq"]
    TXL["mlu_tx_lifecycle_tracker - 8-State Epoch Exactly-Once Commit Guard"]
    CNCL["mlu_collective_fabric - 4/8-Node 7-Op CNCL: Bcast/Red/RS/AG/AR/A2A/Barrier"]
  end

  AXIL <--> CDC_H
  CDC_H <--> CP
  CP <--> CDC_M
  CDC_M <--> AXIM
  DFT -.->|"rst_sync_n / gclk"| CP
  DFT -.->|"rst_sync_n / gclk"| CHIP
  CP -->|"128b BANG ISA + Sync/IRQ"| MTP
  MPU ==>|"256b 1-to-4 Bcast"| IPU0
  MPU ==>|"256b 1-to-4 Bcast"| IPU1
  MPU ==>|"256b 1-to-4 Bcast"| IPU2
  MPU ==>|"256b 1-to-4 Bcast"| IPU3
  MTP <--> NOC
  NOC <--> PCS
  PCS <-->|"128b MLU-Link C2C"| RLINK
  RLINK <--> TXL
  RLINK <--> CNCL
```

### 2.2 IPU Core Five-Pipe Microarchitecture & Phase-3 GHz Pipeline Upgrades

Each **Intelligent Processing Unit (`mlu_ipu_core`)** implements Cambricon's decoupled load/store-free scratchpad architecture upgraded for 7nm GHz closure:
- **64-Byte Cacheline Hazard ICU (`mlu_bang_icu`, `HAZARD_SHIFT=6`)**: Decodes 128-bit BANG ISA instructions across 6 decoupled queues (`ICU`, `TFU`, `VFU`, `MFU`, `MPU`, `LLM-KV`), tracking RAW/WAR/WAW hazards at **64B granularity** (`766 MHz` TT / `933 MHz` FF @ 7nm 0-DRC).
- **True Concurrent Dual-Pipe DMA (`u_io_dma` + `u_move_dma`)**: Splits off-chip GDRAM streaming (`IO-DMA`) from on-chip `NRAM <-> WRAM <-> SRAM` movement (`Move-DMA`), overlapping HBM prefetch with local scratchpad movement and compute (`dual_dma_overlap = 11`).
- **Shared-Array 3-Stage GHz Pipelined TFU (`mlu_tfu_fractal_mac`, `PIPELINE_EN=1, PIPE_STAGES=3`)**: Collapses 6 duplicate format datapaths into a single **shared `32×(9b×9b)` signed fractal multiplier bank** (plus `32×(4b×4b)` odd-nibble lanes for 64 INT4 MACs/cyc), cleanly balanced across **Stage-1 Gather+Unpack+Mult $\to$ Stage-2 FP Align+Pairs $\to$ Stage-3 Tree+Acc** with 1-cycle zero-skip fast path (`701 MHz` internal MAC TT, **6/6** Bitwuzla Formal PASS).
- **Zero-Divider 7-Stage Deep-Pipelined VFU/SFU (`mlu_vfu_sfu_pipe`, `DEEP_PIPE=1`)**: Eliminates all 18 combinational hardware dividers via a shared 64-entry PWL reciprocal + shared 16-lane multiplier bank, now deeply pipelined across **7 balanced stages (`S1A→S1B→S1C→S1D→S2A→S2B→S2C`)**, lifting 7nm Fmax by **`3.48×`** (`127 → 442 MHz` TT / `599 MHz` FF) and DC Fmax by **`2.81×`** (`182.7 → 65.0 ns`), while preserving legacy `DEEP_PIPE=0` backward compatibility.
- **3-Phase Registered-Scrub + 5-Level Balanced ECC Hard SRAM (`FULL_WORD_WRITE_ONLY=1`)**: 8-bank XOR-swizzled NRAM + ping-pong 4-bank sparse WRAM with **5-level log2 balanced `(72,64)` Hsiao SECDED ECC** and **3-phase registered background scrub (`SCRUB_RD→SCRUB_LATCH→SCRUB_WB`)**, doubling 7nm `2× fakeram7_2048x39` Fmax to **`775 MHz` TT (`+106%`) / `1.004 GHz` FF** at **0-DRC + 5.0 MB SPEF** (`-35%` vias).

```mermaid
flowchart TB
  FETCH["128b BANG ISA Fetch"] --> ICU["mlu_bang_icu - 6-Queue Scoreboard, 64B Hazard Check, Barrier (766/933 MHz)"]
  ICU --> PMU["mlu_pmu_clock_gate - 0-Cycle Wakeup + UPF Sleep/Isolate (1.38/1.90 GHz)"]

  subgraph PIPES["5 Concurrent Execution Pipes + Dual-Pipe DMA"]
    IODMA["u_io_dma - mlu_mfu_dma_engine Off-Chip GDRAM / No-Mult 2D Stride"]
    MVDMA["u_move_dma - mlu_mfu_dma_engine On-Chip NRAM / WRAM / SRAM Move"]
    TFU["mlu_tfu_fractal_mac - Shared 32x 9bx9b 3-Stage GHz Pipe (PIPE_STAGES=3)"]
    VFU["mlu_vfu_sfu_pipe - Zero-Divider 7-Stage GHz Pipe (DEEP_PIPE=1, 3.48x 7nm)"]
    KV["mlu_cambricon_llm_flash_kv - INT4/FP8 KV Quant-Pack + 8-Token SpecVerify"]
  end

  subgraph MEM["32 ASAP7 7nm FakeRAM7 / 48 SG13G2 Hard SRAM Macros per IPU Core"]
    NRAM["mlu_nram_banked_scratchpad - 8-Bank XOR Swizzle, 8x8 Transpose, 5-Lvl ECC, 3-Phase Scrub"]
    WRAM["mlu_wram_weight_buffer - Ping-Pong 4-Bank, 2:4 & 4x4 Sparse Decode, 3-Phase Scrub"]
  end

  ICU --> IODMA
  ICU --> MVDMA
  ICU --> TFU
  ICU --> VFU
  ICU --> KV
  IODMA <-->|"GDRAM Port"| NRAM
  MVDMA <-->|"Per-Bank Concurrent Port"| NRAM
  MVDMA -->|"Weight Load"| WRAM
  NRAM <--> TFU
  WRAM -->|"Sparse Weights"| TFU
  NRAM <--> VFU
  VFU -->|"In-Core Cambricon-Q Dyn Scale"| TFU
  NRAM <--> KV
```

### 2.3 Complete 38-Module Synthesizable RTL & SRAM IP Catalog

All **38 synthesizable modules** (+ [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv), **39 `.sv` files total**) pass `verilator --lint-only -Wall` with **0 warnings**:

| Layer | Module & Source Link | Architectural Role & Commercial Phase 1–3 Upgrades |
| :--- | :--- | :--- |
| **Shared ISA Package** | [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv) | 128-bit `mlu_inst_t` (36 opcodes, 6 engines, 8 spaces, 8 precisions, 4 sparsity modes) & 128-bit `mlu_noc_flit_t` |
| **SoC, CDC, DFT & Control (9)** | [`rtl/mlu_multidomain_soc_top.sv`](rtl/mlu_multidomain_soc_top.sv) | **3-clock-domain async SoC** (`host_clk_i`, `core_clk_i`, `hbm_clk_i`) w/ 4 Gray async FIFOs & CDC drop monitor |
| | [`rtl/mlu_async_fifo_cdc.sv`](rtl/mlu_async_fifo_cdc.sv) | **Cummings Gray-coded dual-clock FWFT async FIFO** (`1.192 GHz` TT / `1.402 GHz` FF 0-DRC, Formality `1,134/1,134`) |
| | [`rtl/mlu_cdc_sync.sv`](rtl/mlu_cdc_sync.sv) | Parameterized multi-stage MTBF synchronizer (`ASYNC_REG`, Formality `3/3` PASS) |
| | [`rtl/mlu_axi4_soc_bridge.sv`](rtl/mlu_axi4_soc_bridge.sv) | Commercial SoC wrapper: AXI4-Lite CSR/IMEM, RAW-ordered AXI4 Master HBM, DFT reset-sync & ICG |
| | [`rtl/mlu_reset_sync.sv`](rtl/mlu_reset_sync.sv) | 2-stage async-assert, sync-deassert reset synchronizer with `scan_mode_i` DFT bypass (Formality `3/3`) |
| | [`rtl/mlu_icg_cell.sv`](rtl/mlu_icg_cell.sv) | Glitch-free negative-edge-latched ICG cell with `test_en_i` DFT bypass (Formality `2/2`) |
| | [`rtl/mlu_cmd_processor.sv`](rtl/mlu_cmd_processor.sv) | Host MMIO ring CmdQ, IMEM fetch, 4-level HW loops, dynamic `OP_SET_CFG`, 5 precise traps, IRQ (`748/912 MHz`) |
| | [`rtl/mlu_programmable_soc.sv`](rtl/mlu_programmable_soc.sv) | Single-chip (`mlu_programmable_soc`) & 4-chip (`mlu_4chip_programmable_system`) programmable SoC integration |
| | [`rtl/mlu_bang_icu.sv`](rtl/mlu_bang_icu.sv) | 128-bit BANG ISA decoder, 6-queue scoreboard, **64B cacheline hazard check** (`766/933 MHz` 0-DRC) |
| **IPU Compute & Power (6)** | [`rtl/mlu_ipu_core.sv`](rtl/mlu_ipu_core.sv) | Full IPU core integrating ICU, PMU, NRAM, WRAM, concurrent `u_io_dma`+`u_move_dma`, 3-stage TFU, 7-stage VFU, KV |
| | [`rtl/mlu_tfu_fractal_mac.sv`](rtl/mlu_tfu_fractal_mac.sv) | **Shared `32×(9b×9b)` 3-stage GHz pipelined** 8-precision fractal MAC (`PIPE_STAGES=3`, 6/6 Bitwuzla Formal PASS) |
| | [`rtl/mlu_vfu_sfu_pipe.sv`](rtl/mlu_vfu_sfu_pipe.sv) | **Zero-divider, 7-stage GHz (`DEEP_PIPE=1`)** vector/SFU pipe (`3.48×` 7nm speedup, 5/5 Bitwuzla Formal PASS) |
| | [`rtl/mlu_mfu_dma_engine.sv`](rtl/mlu_mfu_dma_engine.sv) | **Multiplier-free incremental 2D stride DMA**, Gather/Scatter, Cambricon-X decomp (`652/795 MHz` 0-DRC, Formality `576/576`) |
| | [`rtl/mlu_cambricon_llm_flash_kv.sv`](rtl/mlu_cambricon_llm_flash_kv.sv) | Cambricon-LLM (MICRO'24) INT4/FP8 per-token KV quant-pack/dequant & 1-cycle 8-token speculative verify |
| | [`rtl/mlu_pmu_clock_gate.sv`](rtl/mlu_pmu_clock_gate.sv) | Per-engine dynamic clock/power gate w/ UPF `sram_slp`/`sram_dslp` (`1.38/1.90 GHz` 0-DRC, Formality `292/292`) |
| **SRAM IP & Scratchpads (5)** | [`sram_ip/mlu_sram_secded_ecc.sv`](sram_ip/mlu_sram_secded_ecc.sv) | **5-level log2 balanced XOR tree** `(72,64)` Hsiao odd-weight-column SECDED ECC encoder & decoder |
| | [`sram_ip/mlu_sram_sp_macro.sv`](sram_ip/mlu_sram_sp_macro.sv) | **3-phase registered-scrub** single-port bank wrapping ASAP7 `2× fakeram7_2048x39` (`775 MHz / 1.004 GHz` 0-DRC) or SG13G2 macros (Formality `1,556/1,556`) |
| | [`rtl/mlu_nram_banked_scratchpad.sv`](rtl/mlu_nram_banked_scratchpad.sv) | 8-bank XOR-swizzled NRAM + 1-cycle 8×8 2D transpose crossbar + SECDED ECC |
| | [`rtl/mlu_wram_weight_buffer.sv`](rtl/mlu_wram_weight_buffer.sv) | Ping-pong 4-bank WRAM + Cambricon-S 2:4 & 4×4 block sparsity decoder |
| | [`rtl/mlu_mpu_shared_sram.sv`](rtl/mlu_mpu_shared_sram.sv) | 8-bank cluster shared SRAM w/ 1-to-4 multi-cast broadcast & in-SRAM atomic accumulation |
| **Cluster, Die & NoC/PCS (6)** | [`rtl/mlu_mpu_core.sv`](rtl/mlu_mpu_core.sv) | Memory Processing Unit (MPU) core with cluster shared SRAM & collective broadcast/reduce controller |
| | [`rtl/mlu_mtp_cluster.sv`](rtl/mlu_mtp_cluster.sv) | MLU-Link Tensor Processor (MTP) cluster (`4× IPU + 1× MPU` + 5-port GDRAM arbiter + Union-Task barrier) |
| | [`rtl/mlu_chip_top.sv`](rtl/mlu_chip_top.sv) | Single-die top (`mlu_mtp_cluster` + NoC + PCS, `144` 7nm macros = `0.7133 mm²`, UPF 2.1 `7` power domains) |
| | [`rtl/mlu_link_noc_router.sv`](rtl/mlu_link_noc_router.sv) | **O(1) rotate-prioritize RR** grant-first 5-port router + balanced AllReduce tree (`728/993 MHz`, `-18.2%` 7nm area) |
| | [`rtl/mlu_c2c_serdes_pcs.sv`](rtl/mlu_c2c_serdes_pcs.sv) | **6-level balanced GF(2) CRC-16** C2C SerDes PCS (`941 MHz / 1.044 GHz` 0-DRC, `-75.5%` pwr, Formality `1,560/1,560`) |
| | [`rtl/mlu_4chip_oam_node.sv`](rtl/mlu_4chip_oam_node.sv) | 4-Chip OAM server node integrating ring + diagonal butterfly MLU-Link interconnect |
| **Reliable Transport & 7-Op CNCL (12)** | [`rtl/mlu_reliable_pcs_link.sv`](rtl/mlu_reliable_pcs_link.sv) | Scalable multi-stream reliable PCS transport (WD=4/8 credits, reset-immune `dseq`, Formality `2,762/2,762`) |
| | [`rtl/mlu_tx_lifecycle_tracker.sv`](rtl/mlu_tx_lifecycle_tracker.sv) | 8-state epoch transaction tracker enforcing `commit_cnt <= 1` (`564/699 MHz` 0-DRC, Formality `1,049/1,049`) |
| | [`rtl/mlu_collective_fabric.sv`](rtl/mlu_collective_fabric.sv) | 4-node & 8-node **7-op CNCL collective fabric** (Broadcast, Reduce, RS, AG, AllReduce, AllToAll, Barrier) |
| | [`rtl/mlu_dma_multi_stream.sv`](rtl/mlu_dma_multi_stream.sv) | Scalable 4/8/16-stream shared-PCS DMA-to-AllReduce with age-fair RR arbitration & sequence wraparound |
| | [`rtl/mlu_dma_pair.sv`](rtl/mlu_dma_pair.sv) · [`rtl/mlu_dma_allreduce.sv`](rtl/mlu_dma_allreduce.sv) · [`rtl/mlu_collective_window.sv`](rtl/mlu_collective_window.sv) · [`rtl/mlu_pcs_ring.sv`](rtl/mlu_pcs_ring.sv) · [`rtl/mlu_link_guard.sv`](rtl/mlu_link_guard.sv) · [`rtl/mlu_oam_recovery.sv`](rtl/mlu_oam_recovery.sv) · [`rtl/mlu_oam_score_join.sv`](rtl/mlu_oam_score_join.sv) · [`rtl/mlu_sram_score_tx.sv`](rtl/mlu_sram_score_tx.sv) | 8 foundational OAM PCS ring, dual-credit window, fault-quarantine, replay-recovery & score-join blocks |
| **Power Intent (1)** | [`power/mlu_chip_top.upf`](power/mlu_chip_top.upf) | **IEEE 1801 UPF 2.1**: 7 domains, 6 switches, 6 isolation, 4 ICU retention (`721` FFs/core), 5 PST states (Synopsys DC `0` errors) |

---

## 3. 128-Bit BANG ISA, `torch.fx` Compiler & 8 Real AI Models | 指令集、编译器与真实模型闭环

### 3.1 128-Bit BANG ISA Instruction Encoding (`mlu_inst_t`)

Defined in [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv) and mirrored bit-for-bit in [`compiler/mlu_isa.py`](compiler/mlu_isa.py):

| Bits | Field | Width | Encoding & Architectural Semantics |
| :---: | :--- | :---: | :--- |
| `[127:122]` | `opcode` | 6b | **36 BANG opcodes**: Control/Sync (`0x00–0x07`, 8), TFU (`0x10–0x14`, 5), VFU/SFU (`0x20–0x2C`, 13), MFU DMA (`0x30–0x35`, 6), MPU Collective & LLM-KV (`0x38–0x3B`, 4) |
| `[121:119]` | `engine` | 3b | **6 execution queues**: `ENG_ICU_CTRL`, `ENG_TFU_MAT`, `ENG_VFU_VEC`, `ENG_MFU_DMA`, `ENG_MPU_COL`, `ENG_LLM_KV` |
| `[118:116]` | `prec` | 3b | **8 numeric formats**: `INT4`, `INT8`, `FP8_E4M3`, `FP8_E5M2`, `FP16`, `BF16`, `TF32`, `FP32` |
| `[115:114]` | `sparse_mode` | 2b | **4 sparsity modes**: `SPARSE_DENSE`, `SPARSE_2_OF_4`, `SPARSE_BLOCK_4X4`, `SPARSE_INDEXED` |
| `[113:111]` / `[110:108]` | `src_space` / `dst_space` | 3b+3b | **8 explicit scratchpad apertures**: `NRAM`, `WRAM`, `SRAM`, `LDRAM`, `GDRAM`, `MLULK`, `FLASH`, `MMIO` |
| `[107:104]` / `[103:96]` | `dep_mask` / `tag_id` | 4b+8b | Cross-queue barrier dependency mask & 64B hazard scoreboard tracking token |
| `[95:64]` / `[63:32]` | `dst_addr` / `src0_addr` | 32b+32b | Destination and Source 0 base addresses (or control immediate) |
| `[31:16]` / `[15:0]` | `src1_or_strd` / `len_or_dims` | 16b+16b | WRAM offset / 2D DMA stride / loop config & transfer length or tiled GEMM `M / N / K` dimensions |

### 3.2 Automated PyTorch `torch.fx` Compilation Flow & 8-Model Bit-Exact Scoreboard

```text
Unmodified torch.nn.Module (PyTorch FP32)
  └── compiler/mlu_fx_frontend.py (torch.fx.symbolic_trace -> FP32 calibration -> Graph Fusion -> PTQ INT8/Q8.8)
        └── Scratchpad Allocator (NRAM/WRAM/GDRAM w/ row-0 guard) -> 128-bit BANG ISA Binary + Golden Checkpoints
              └── Synopsys VCS RTL (mlu_programmable_soc / mlu_4chip_programmable_system, 3-stage TFU + 7-stage VFU)
                    └── Per-layer, per-lane, bit-by-bit check vs. independent Fixed-Point & PyTorch FP32 oracles
```

All **8 real & automated `torch.fx` AI workloads** execute end-to-end on the final Phase-3 GHz RTL with **`6,848 / 6,848` hardware lanes 100% bit-exact (`0` errors)** — and thanks to the **`3.48×`** 7nm VFU speedup, wall-clock 4-Chip Transformer latency drops **`3.00×`** (`78.9 µs → 26.3 µs` @ measured 7nm TT `442 MHz`):

| # | Model Workload | Compiler Frontend & Architecture | Chips | Insts/Chip | Ph3 VCS Cyc | HW MACs | Verified Lanes | PyTorch FP32 Cosine |
| :-: | :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| 1 | **`mlp_3layer`** | PyTorch-trained `32→16→16→8` INT8 + Bias + ReLU + Requant | 1 | 69 | `950` | 1,280 | **72 / 72** (0 err) | **0.99980** (`pred 3==3`) |
| 2 | **`cnn_2d`** | Conv2D `3×3` + Bias + ReLU + HW `VMAX` `2×2` MaxPool2D + FC | 1 | 62 | `835` | 2,304 | **80 / 80** (0 err) | **1.00000** (exact int) |
| 3 | **`quant_int4`** | Cambricon-Q `INT4` `64→16` + `INT8` `16→8` mixed precision | 1 | 39 | `546` | 1,280 | **40 / 40** (0 err) | **1.00000** (exact int) |
| 4 | **`fx_resmlp`** *(NEW Ph3)* | **`torch.fx` Auto-Compiled `FXResMLPNet`**: `FusedLinearReLU` + residual `OP_BANG_VADD` | 1 | 142 | `1,957` | 2,816 | **136 / 136** (0 err) | **0.99999** (`pred 5==5`) |
| 5 | **`fx_convpool`** *(NEW Ph3)* | **`torch.fx` Auto-Compiled `FXConvPoolNet`**: Im2Col `FusedConv2dReLU` + `OP_BANG_VMAX` | 1 | 58 | `781` | 1,088 | **48 / 48** (0 err) | **0.99994** (`pred 3==3`) |
| 6 | **`fx_swiglu_ffn`** *(NEW Ph3)* | **`torch.fx` Auto-Compiled `FXSwiGLUFFN`**: Gate/Up + fused **`OP_BANG_SWIGLU`** + Down | 1 | 68 | `957` | 2,304 | **72 / 72** (0 err) | **0.99969** (`pred 5==5`) |
| 7 | **`transformer_4chip` (Clean)** | 4-Chip Megatron Tensor-Parallel Decoder Layer: RMSNorm, Col-QKV, RoPE, Softmax, Row-O + **PCS AllReduce #1**, Resid, RMSNorm, Gate/Up, SwiGLU, Row-Down + **PCS AllReduce #2**, Resid | 4 | 1,049 | `11,607` | 71,680 | **3,200 / 3,200** (0 err) | **0.99994** (`max abs 0.02388`) |
| 8 | **`transformer_4chip` (Fault Storm)** | Same 4-Chip Transformer under **6 CRC flips, 70 replays & 769 live PCS hard resets** during both AllReduces | 4 | 1,049 | `11,919` (`+2.69%`) | 71,680 | **3,200 / 3,200** (0 err) | **0.99994** (`1,536` flits, 0 err) |

---

## 4. Multi-Chip MLU-Link Fabric & Fault-Tolerant 7-Op CNCL Collectives | 多芯片容错通信

Built atop real 128-bit PCS links (`mlu_c2c_serdes_pcs` @ `941 MHz` TT / `1.044 GHz` FF 0-DRC + `mlu_reliable_pcs_link` + `mlu_tx_lifecycle_tracker` + `mlu_collective_fabric`), the multi-chip fabric solves real distributed-training failure modes: mid-packet link cuts, ACK loss, CRC-16 corruption, timeout replay, PCS hard resets, stale responses, ID reuse, and sequence number wraparound — while guaranteeing **strictly at-most-once (`commit_cnt <= 1`)** side-effect accumulation per `{stream, tx_id, epoch}`.

| Verification Suite | Concurrency & Topology | Workload Telemetry (Measured in VCS UVM 1.2) | Faults Injected & Survived | PyTorch/NumPy Oracle Check |
| :--- | :--- | :--- | :--- | :---: |
| [`uvm_tb/vcs/dma_pair`](uvm_tb/vcs/dma_pair) | 2 streams, WD=2, 4-Rank Ring | `32` jobs, `1,536` flits/seed (4 pos + 1 neg) | Replay owner tracking & fault isolation | **5 / 5 PASS/EXP_FAIL** |
| [`uvm_tb/vcs/dma_multi_stream`](uvm_tb/vcs/dma_multi_stream) | **4 streams**, WD=4, Age-Fair RR | `64` jobs, `3,072` flits, out-of-order + ID reuse | `2,007` replays, `312` PCS resets, `95` dup drops | **2,048 / 2,048 lanes exact** |
| [`uvm_tb/vcs/dma_multi8`](uvm_tb/vcs/dma_multi8) | **8 streams**, WD=8, Shared PCS | `80` jobs, `3,840` flits, continuous full load | `2,143` replays, `184` PCS resets | **2,560 / 2,560 lanes exact** |
| [`uvm_tb/vcs/dma_multi16`](uvm_tb/vcs/dma_multi16) | **16 streams**, WD=8, Seq Wrap | `128` jobs, `6,144` flits, **`192` seq wraparounds** | `1,885` replays, `137` PCS resets | **3,072 / 3,072 lanes exact** |
| [`uvm_tb/vcs/coll_fabric4`](uvm_tb/vcs/coll_fabric4) | **4-Node OAM**, all **7 CNCL ops** | Broadcast, Reduce, ReduceScatter, AllGather, AllReduce, AllToAll, Barrier | Clean + live CRC/ACK-drop/link-cut storm | **5 / 5 PASS/EXP_FAIL** |
| [`uvm_tb/vcs/coll_fabric8`](uvm_tb/vcs/coll_fabric8) | **8-Node Dual-OAM**, all **7 CNCL ops** | `1,430` flits across 8-rank multi-hop ring | `480` replays, `408` PCS resets, `150` dup drops | **5 / 5 PASS/EXP_FAIL** |

---

## 5. Multi-Tool Verification & Formal Signoff | 多工具验证与形式化签核

### 5.1 Synopsys VCS (`X-2025.06-SP1`) + UVM 1.2 Zero-Regression Gate (`17 Suites / 66 Tests` + Dual-PDK Hard SRAM)

Every Phase-3 RTL upgrade passes the complete **17-suite Synopsys VCS + UVM 1.2 regression (`66 / 66` PASS / EXPECTED_FAIL)** plus direct Verilog simulation of both ASAP7 7nm FakeRAM7 and IHP SG13G2 real foundry hard SRAM macros ([`uvm_tb/vcs/README.md`](uvm_tb/vcs/README.md)):

| Category | VCS + UVM 1.2 Suites | Verdict | Key Signoff Coverage |
| :--- | :--- | :---: | :--- |
| **Commercial SoC, CDC & Control** | `axi4_commercial_soc` (3/3), **`cdc_multiclock_soc` (3/3)**, `prog_soc_ctrl` (1/1) | **7 / 7** | AXI4-Lite CSR/IMEM, RAW-ordered AXI4 HBM, **3-clock prime-ratio async CDC** (`0` drops), Dual-DMA, 4-level loops, 5 traps, IRQ |
| **Compute, Deep-Pipe & PyTorch** | `digits_int8` (4/4), `vfu_operators` (2/2), **`vfu_deep_pipe` (2/2)**, `torch_vfu` (4/4) | **12 / 12** | 3-stage `PIPE_STAGES=3` TFU, **7-stage `DEEP_PIPE=1` VFU (10,248 cmds / 81,984 lanes bit-exact)**, PyTorch 2.4.1 sweeps |
| **Multi-Stream & 7-Op CNCL** | `dma_pair` (5/5), `dma_multi_stream` (5/5), `dma_multi8` (4/4), `dma_multi16` (4/4), `coll_fabric4` (5/5), `coll_fabric8` (5/5) | **28 / 28** | 2/4/8/16 streams, WD=8, `192` seq wraps, 4-node & 8-node 7-op CNCL under live fault storms |
| **Memory, Broadcast & OAM** | `mlu_chip_memory_arch` (11/11), `mlu_bcast_receive` (1/1), `mpu_tx_hold` (5/5), `mlu_oam_packets` (2/2) | **19 / 19** | 8-bank 3-phase scrub & 5-lvl ECC recovery, 24-beat broadcast + VC1 atomic add, multi-flit stall & packet boundary integrity |
| **Dual-PDK Hard SRAM VCS** | [`scripts/test_asap7_fakeram_vcs.sh`](scripts/test_asap7_fakeram_vcs.sh), [`scripts/test_real_sg13_sram_vcs.sh`](scripts/test_real_sg13_sram_vcs.sh) | **2 / 2 PASS** | ASAP7 7nm `2× fakeram7_2048x39` + IHP SG13G2 `2×8192x32 + 1×4096x16` (`FULL_WORD_WRITE_ONLY=1`), SEC/DED + March-C- BIST |

### 5.2 SymbiYosys + Bitwuzla Bounded Formal Verification (`19 / 19 Suites PASSED`) & Synopsys DC UPF 2.1

- **8 Commercial Phase 1–3 Formal Suites (Assertions + All Non-Vacuous Covers)**:
  1. [`formal/cdc_async_fifo`](formal/cdc_async_fifo) *(NEW Ph3, `multiclock on`)*: Proves Cummings Gray-coded `mlu_async_fifo_cdc` across arbitrary asynchronous `wclk_i`/`rclk_i` ratios (BMC depth 16 + 3/3 covers at depth 24: full, `0xA5` data transfer, MSB pointer wrap-around `>=5`, single-bit Gray invariant).
  2. [`formal/tfu_pipelined`](formal/tfu_pipelined) *(Upgraded Ph3, **6/6 tasks PASSED** in 280s)*: Proves bit-exact equivalence against combinational reference for **both `PIPE_STAGES=2` AND 3-stage `PIPE_STAGES=3`** across all 6 precisions, deep multi-command + 4-beat `OP_BANG_GEMM_TILE`, and all 3 reachability covers.
  3. [`formal/vfu_deep_pipe`](formal/vfu_deep_pipe) *(NEW Ph3, **5/5 tasks PASSED** in 315s)*: Proves bit-exact equivalence of 7-stage `mlu_vfu_sfu_pipe #(.DEEP_PIPE(1))` vs legacy 2-cycle golden (`DEEP_PIPE=0`) at depth 11 across `bmc_linear`, `bmc_mult`, `bmc_sfu`, plus `cover_linear` & `cover_sfu` (reached step 10).
  4. [`formal/axi4_bridge`](formal/axi4_bridge) (depth 16 + 4 covers): Proves ARM IHI 0022E AXI4-Lite & AXI4 Master `VALID`/`READY` stability, RAW ordering, and reset sync release.
  5. [`formal/tx_lifecycle`](formal/tx_lifecycle) (depth 18 + 3 covers): Proves `commit_cnt <= 1`, stale-epoch drop, and cross-stream fault isolation.
  6. [`formal/reliable_link`](formal/reliable_link) (depth 16 + 4 covers): Proves reset-immune logical `dseq` monotonicity, zero credit leak/overflow, and duplicate suppression.
  7. [`formal/coll_barrier`](formal/coll_barrier) (depth 14 + 2 covers): Proves zero premature barrier release before all ranks arrive, including across link recovery.
  8. [`formal/cmd_processor`](formal/cmd_processor) (depth 16 + 4 covers): Proves CmdQ ring pointer safety, 4-level HW loop termination, and precise trap halt/IRQ.
- **11 Baseline Multi-Chip Formal Proofs (`11 / 11 PASSED`)**: [`dma_pair`](formal/dma_pair), [`dma_ring`](formal/dma_ring), [`exactly_once`](formal/exactly_once), [`link_guard`](formal/link_guard), [`oam_recovery`](formal/oam_recovery), [`packet_retry`](formal/packet_retry), [`pcs_ring`](formal/pcs_ring), [`pcs_window`](formal/pcs_window), [`return_window`](formal/return_window), [`score_join`](formal/score_join), [`score_tx`](formal/score_tx).
- **Synopsys DC (`X-2025.06-SP4`) IEEE 1801 UPF 2.1 Signoff** ([`power/mlu_chip_top.upf`](power/mlu_chip_top.upf)): **0 UPF errors**, 7 power domains (`PD_AON`, `PD_IPU0..3`, `PD_MPU`, `PD_NOC_SERDES`), 6 switches (`SW_*`), 6 clamp-0 output isolation strategies (`ISO_*`), 4 ICU retention strategies (`RET_IPU0..3` binding `721` sequential FFs/core to PMU `sram_slp_o[0]`), and 5 verified PST states (`ACTIVE_FULL` $\to$ `DEEP_SLEEP_AON`, `0` `UNDEFINED` rails).

### 5.3 Synopsys Formality RTL-vs-Gate Signoff (`10 / 10` Blocks, `8,937` Pts) & Verilator `-Wall` Lint (`38 / 38`)

- **Synopsys Formality (`X-2025.06`)**: **10 / 10 verified commercial blocks — `8,937 / 8,937` compare points, `0` failing (`Verification SUCCEEDED`)**: `mlu_reset_sync` (`3/3`), `mlu_icg_cell` (`2/2`), **`mlu_cdc_sync` (`3/3`)**, **`mlu_async_fifo_cdc` (`1,134/1,134`)**, **`mlu_sram_sp_macro` (`1,556/1,556`)**, `mlu_pmu_clock_gate` (`292/292`), `mlu_mfu_dma_engine` (`576/576`), `mlu_tx_lifecycle_tracker` (`1,049/1,049`), **`mlu_c2c_serdes_pcs` (`1,560/1,560`)**, and `mlu_reliable_pcs_link` (`2,762/2,762`).
- **Full-Repo Static Lint**: **`38 / 38` synthesizable RTL & SRAM modules** pass `verilator --lint-only -Wall` with **`0` warnings** (`make lint`).

### 5.4 Phase-0 Open-Source Baseline Archive (18 Core Modules)

All foundational Phase-0 verification artifacts remain preserved and reproducible:
- **10 Accellera IEEE 1800.2-2020 UVM Suites + 500k-Cycle Soak** ([`results/COVERAGE_CLOSURE_REPORT.md`](results/COVERAGE_CLOSURE_REPORT.md), [`uvm_tb/uvm_soak_500k`](uvm_tb/uvm_soak_500k)): `100.00%` (`150/150`) functional bins, `98.51%` (`463/470`) line coverage, `99,960` retired BANG instructions & `16,025` injected CRC replays with `0` mismatches.
- **12-Module ASAP7 7nm Gate-Level Equivalence & 5,000-Cycle GLS** ([`formal/STAGE15_GATE_EQUIV_SUMMARY.md`](formal/STAGE15_GATE_EQUIV_SUMMARY.md), [`docs/GLS_ASAP7_NETLIST_VERIFICATION.md`](docs/GLS_ASAP7_NETLIST_VERIFICATION.md)): `568,014` ASAP7 cells proven via Yosys SAT miters (`12/12 Q.E.D.`) + `39,695` lockstep gate-vs-RTL checks (`0` errors, `α_eff = 0.1744`).
- **20-Mutant Adversarial Campaign** ([`formal/mutation_testing/MUTATION_REPORT.md`](formal/mutation_testing/MUTATION_REPORT.md)): `20 / 20` (`100.0%`) synthetic RTL bugs killed in `43.03 s`.

---

## 6. Physical Implementation & Measured Phase 1–3 PPA | 物理实现与实测 PPA

### 6.1 ASAP7 7nm FinFET Primary Physical Signoff (Phase 2 → Phase 3 GHz Timing Closure)

Using the official OpenROAD **ASAP7 7nm FinFET RVT PDK** (9-metal `M1–M9`, isolated SS `0.63V/100°C` · TT `0.70V/0°C` · FF `0.77V/25°C` OpenSTA, `rcx_patterns.rules`, and `fakeram7_2048x39` 7nm hard SRAM macros), **7 core subsystems closed at 0-DRC + real 7nm OpenRCX SPEF** (4 exceeding **`1.00–1.90 GHz` FF**), **5 heavyweight subsystems closed through Post-CTS / `repair_design` / GRT 3-corner OpenSTA**, and the entire **`mlu_chip_top` (`2,043,115` stdcells + `144` 7nm macros = `0.7133 mm²`)** synthesized directly with **`0` `$_ALDFF_PN_` blackboxes**:

| Subsystem (`top`) | Stage | 7nm Area (`µm²`, Util) | Wire (`µm`) / Vias | DRC / SPEF | SS (`0.63V`) | TT (`0.70V`) | FF (`0.77V`) | Phase 2 → 3 Gain |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **`pmu_clock_gate`** (`1.6k`) | **0-DRC + RCX** | `230` (41%) | `5,222` / `13,469` | **0** / `1.61 MB` | **`924 MHz`** | **`1.378 GHz`** (`1.02 mW`) | **`1.902 GHz`** | Baseline `>1.9 GHz` |
| **`async_fifo_cdc`** *(2-Clk, `5.9k`)* | **0-DRC + RCX** | `829` (35%) | `21,777` / `50,298` | **0** / `6.14 MB` | **`933 MHz`** | **`1.192 GHz`** (`11.5 mW`) | **`1.402 GHz`** | **NEW Phase 3 CDC** |
| **`c2c_serdes_pcs`** *(6-Lvl CRC, `13.7k`)* | **0-DRC + RCX** | **`1,829`** (32%) | `71,976` / `126,573` | **0** / `17.56 MB` | **`780 MHz`** | **`941 MHz`** (`22.3 mW`) | **`1.044 GHz`** | **`2.38×` TT**, **`-75.5%` pwr**, `-8.5%` area |
| **`sram_ecc_fakeram7`** *(2× 7nm Macro)* | **0-DRC + RCX** | **`7,378`** (38%) | `42,419` / `36,182` | **0** / `5.00 MB` | **`535 MHz`** | **`775 MHz`** (`20.4 mW`) | **`1.004 GHz`** | **`2.06×` TT**, **`-35%` vias**, `-4.7%` area |
| **`bang_icu`** (64B, `6.5k`) | **0-DRC + RCX** | `993` (32%) | `30,738` / `61,975` | **0** / `8.29 MB` | **`575 MHz`** | **`766 MHz`** (`11.1 mW`) | **`933 MHz`** | 64B hazard closed |
| **`mfu_dma_engine`** (`6.4k`) | **0-DRC + RCX** | `820` (32%) | `33,015` / `64,343` | **0** / `8.66 MB` | **`495 MHz`** | **`652 MHz`** (`6.53 mW`) | **`795 MHz`** | Multiplier-free 2D |
| **`tx_lifecycle_tracker`** (`13.0k`) | **0-DRC + RCX** | `1,754` (26%) | `57,974` / `130,714` | **0** / `17.54 MB` | **`415 MHz`** | **`564 MHz`** (`10.2 mW`) | **`699 MHz`** | 8-state epoch |
| **`cmd_processor`** (`94.5k`) | **Post-CTS+GRT** | `11,567` (29%) | *GRT buffered* | — | **`563 MHz`** | **`748 MHz`** (`2.99 mW`) | **`912 MHz`** | 4-level HW loops |
| **`link_noc_router`** *(O(1) RR, `32.4k`)* | **Post-CTS+GRT** | **`4,034`** (30%) | *GRT buffered* | — | **`488 MHz`** | **`728 MHz`** (`20.6 mW`) | **`993 MHz`** | **`1.70×` TT**, **`-18.2%` area** |
| **`tfu_fractal_mac`** *(3-Stage, `127k`)* | **Post-CTS+GRT** | **`16,466`** (33%) | *GRT buffered* | — | **`368 MHz`** | **`509 MHz`** *(int `701`)* | **`643 MHz`** | **`1.35×` TT**, `-1.5%` area |
| **`vfu_sfu_pipe`** *(7-Stage, `173k`)* | **Post-CTS+GRT** | `22,893` (32%) | *GRT buffered* | — | **`299 MHz`** | **`442 MHz`** (`766 mW`) | **`599 MHz`** | **`3.48×` TT** (`127→442 MHz`) |
| **`reliable_pcs_link`** (`32.1k`) | **Post-CTS+GRT** | `4,157` (30%) | *GRT buffered* | — | **`226 MHz`** | **`335 MHz`** | **`459 MHz`** | 4-stream WD=4 |

| Direct 7nm Hierarchical / Full-Die Top | `fakeram7_2048x39` Macros | ASAP7 Stdcells | 7nm Logic (`mm²`) | 7nm Hard SRAM (`mm²`) | **Total 7nm Silicon (`mm²`)** | Shrink vs. SG13G2 | `$_ALDFF_PN_` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mlu_mpu_shared_sram`** (8-Bank) | **16** (`128 KB`) | `115,060` | `0.01377` | `0.05366` | **`0.0674`** (`79.6%` SRAM) | **274.2×** | **0** |
| **`mlu_mpu_core`** | **16** (`128 KB`) | `116,853` | `0.01399` | `0.05366` | **`0.0677`** (`79.3%` SRAM) | **273.5×** | **0** |
| **`mlu_ipu_core`** (Full IPU Core) | **32** (`256 KB`) | `504,603` | `0.05738` | `0.10732` | **`0.1647`** (`65.2%` SRAM) | **236.7×** | **0** |
| **`mlu_chip_top`** (**Direct Full-Die**) | **144** (`1.15 MB`) | **`2,043,115`** | **`0.23034`** | **`0.48296`** | **`0.7133`** (`67.7%` SRAM) | **245.3×** | **0** |

### 6.2 Synopsys Design Compiler (`X-2025.06-SP4`, `lsi_10k.db`) & Formality (`15` DC Blocks, `10/10` EC)

Full 15-module Phase 1→3 DC & Formality table is detailed in [`docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md`](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md):
- **`mlu_vfu_sfu_pipe` (`DEEP_PIPE=1`)**: `182.73 ns` $\to$ **`65.00 ns` (`2.81×` faster)** in Synopsys DC (`79,427` cells).
- **`mlu_tfu_fractal_mac` (`PIPE_STAGES=3`)**: `-69.5%` area vs Phase 1 (`664,430 → 202,322`), `+56.3%` Fmax (`118.60 → 75.90 ns`).
- **New/Upgraded Formality Signoff**: `mlu_sram_sp_macro` (**`1,556/1,556`**), `mlu_async_fifo_cdc` (**`1,134/1,134`**), `mlu_cdc_sync` (**`3/3`**), `mlu_c2c_serdes_pcs` (**`1,560/1,560`**) — lifting aggregate Formality closure to **`10 / 10` blocks (`8,937 / 8,937` compare points, `0` failing)**.

### 6.3 Real Foundry Baseline: IHP SG13G2 130nm Hard SRAM Macros (`216` Macros, `0` Blackboxes, `4` 0-DRC Blocks)

Preserved verbatim as our open real-foundry tape-out anchor (`2× RM_IHPSG13_1P_8192x32_c4 + 1× RM_IHPSG13_1P_4096x16_c3_bm_bist` per bank): `mlu_ipu_core` logic `-52.8%` (`10.13 → 4.79 mm²`), `FULL_WORD_WRITE_ONLY=1` hard-SRAM bank `+95%` Fmax (`30.2 → 58.9 MHz` TT) & `-49.5%` power, `4` blocks closed at **0-DRC + real OpenRCX SPEF** (`sram_ecc_hardmacro`, `tx_lifecycle_tracker`, `bang_icu`, `pmu_clock_gate` @ `210.5 MHz` TT), and `216`-macro composed `mlu_chip_top` (`~175.0 mm²`, `0` blackboxes).

### 6.4 Segregated Commercial Multi-Cluster Scaling & Academic/Patent Parity

- **Commercial 16–24 Cluster Die Projection** ([`docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md`](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)): Anchored on our directly synthesized 7nm `mlu_chip_top` (`0.7133 mm²`, `2.04M` cells, `144` hard macros), scaling to 16–24 commercial clusters with wider TFU arrays, 64–128 MB SRAM, and HBM/PCIe/MLU-Link PHYs projects `480–660 mm²` (`512 TOPS` INT8 / `688 TFLOPS` FP8, `512+ GB/s` MLU-Link).
- **Literature, Patent & Benchmark Parity Reports**: [`docs/LITERATURE_PATENT_BENCHMARK_AUDIT.md`](docs/LITERATURE_PATENT_BENCHMARK_AUDIT.md) (10 ICT-CAS papers + 6 CN patents), [`docs/BENCHMARK_SIMULATION_PARITY_REPORT.md`](docs/BENCHMARK_SIMULATION_PARITY_REPORT.md), [`docs/MLU_ARCH_GAP_AUDIT.md`](docs/MLU_ARCH_GAP_AUDIT.md).

---

## 7. Repository Layout, Quick Start, Roadmap & License | 目录结构、复现与路线图

### 7.1 Repository Directory Structure

```text
cambricon-mlu-arch/
├── rtl/                  # 36 synthesizable SystemVerilog RTL modules + mlu_pkg.sv (37 files)
├── sram_ip/              # 5-lvl balanced (72,64) Hsiao SECDED ECC + 3-phase scrub Dual-PDK hard-macro wrapper (2 files)
├── power/                # IEEE 1801 UPF 2.1 multi-voltage power intent (7 domains, 6 switches, 4 retention, 5 PST states)
├── compiler/             # 128b BANG ISA assembler, allocator, Transformer compiler & automated PyTorch torch.fx frontend
├── models/               # End-to-end MLP-3L, 2D-CNN, INT4-Quant, 3 torch.fx models & 4-Chip Transformer verifiers
├── uvm_tb/
│   ├── vcs/              # 17 Synopsys VCS + UVM 1.2 suites (66 tests) + real_models_{1,4}chip + run.py
│   ├── uvm_*/            # 10 legacy Accellera UVM 2020.3.1 Verilator suites + 500k-cycle soak
│   └── gls_asap7_sim/    # 5,000-cycle post-synthesis ASAP7 7nm gate-level lockstep simulation
├── formal/               # 19 SymbiYosys + Bitwuzla proofs (incl. multiclock CDC, 6-task TFU, 5-task VFU) + 20-mutant suite
├── scripts/              # Synopsys DC/Formality, UPF audit, ASAP7 7nm & SG13G2 OpenROAD PnR/OpenRCX/STA & FX runner
├── arch_model/           # Python bit-exact BANG ISA & Cambricon-LLM/Q/S golden architectural simulator
├── benchmarks/           # Cycle-accurate Verilator RTL AI workload kernels & MLU590/MLU690 TOPS/W profiler
├── synth/                # ASAP7 7nm & SkyWater 130nm synthesis scripts, netlists & PPA summaries
├── energy_ppa/           # CMOS 65nm->7nm energy scaling & 10-paper/6-patent/5-MLU parity verifier
├── docs/                 # Architecture spec, Gap audit, Full-stack PPA signoff, GLS & literature reports
├── results/              # Merged coverage closure reports, annotated RTL & JSON verification audits
├── Makefile              # Unified one-click targets for lint, VCS, fx-models, UPF, formal, DC/FM & Dual-PDK OpenROAD
└── run_master_audit.py   # Automated 38-module lint & cross-document consistency auditor
```

### 7.2 Quick-Start Reproduction Commands

```bash
# 1. Zero-warning Verilator -Wall audit across all 38 synthesizable RTL & SRAM modules
make lint

# 2. Default open-source quick verification (Lint + Python Golden Model + Literature Parity + Audit)
make all

# 3. Validate IEEE 1801 UPF 2.1 multi-voltage power intent (7 domains, 5 PST states)
make upf-audit

# 4. Run all 8 real & automated torch.fx AI models bit-exact on Synopsys VCS RTL
make fx-models

# 5. Run full 17-suite Synopsys VCS + UVM 1.2 regression (66 test cases)
make vcs

# 6. Run SymbiYosys + Bitwuzla bounded formal & cover proofs (8 commercial suites incl. multiclock CDC/TFU/VFU)
make sby-formal

# 7. Run Synopsys DC synthesis & Formality RTL-vs-Gate Equivalence (15 DC blocks, 10/10 EC)
make dc-fm

# 8. Run ASAP7 7nm 9-metal OpenROAD PnR + OpenRCX SPEF + 3-corner STA (12 blocks) & 144-macro full-die STA
make openroad-asap7
make asap7-top-sta

# 9. Run IHP SG13G2 130nm real foundry OpenROAD PnR + OpenRCX SPEF + hierarchical hard-SRAM STA
make openroad-sg13
make top-sta
```

### 7.3 Roadmap Toward Production Tape-Out

- **Completed (Phase 1 + Phase 2 + Phase 3 GHz / Multi-Clock CDC / UPF 2.1 / `torch.fx` Signoff)**: 38/38 zero-warning RTL, 0 `$_ALDFF_PN_` blackboxes, ARM AXI4-Lite/AXI4 Master SoC bridge, **3-clock-domain Async CDC SoC + Bitwuzla `multiclock on` Formal + 1.19/1.40 GHz 0-DRC FIFO**, **IEEE 1801 UPF 2.1 verified in Synopsys DC (`0` errors, 7 domains, 5 PST states)**, **7-stage deep-pipe VFU (`3.48×` 7nm)**, **3-stage GHz TFU (6/6 Formal)**, **3-phase scrub / 5-lvl ECC `1.004 GHz` 7nm hard-SRAM bank**, **6-lvl GF(2) CRC `1.044 GHz` 7nm PCS (`-75.5%` power)**, **O(1) RR `993 MHz` NoC (`-18.2%` area)**, **automated PyTorch `torch.fx` → BANG ISA compiler + 8/8 real AI models (`6,848/6,848` lanes bit-exact)**, 17/17 VCS (`66/66`), 19/19 Bitwuzla Formal, 10/10 Formality EC (`8,937/8,937` pts), **ASAP7 7nm 7-block 0-DRC PnR + 144-macro direct full-die `mlu_chip_top` (`0.7133 mm²`)**, and **IHP SG13G2 130nm 216-macro real foundry baseline**.
- **Next Engineering Milestones (Phase 4)**:
  1. **All-Compute `1.0+ GHz` TT Closure**: Pipeline `tfu_fractal_mac`'s `quant_scale_i → result_data_o` output quantizer into a single shared 2-stage registered unit (`~35%` area drop + `>850 MHz` TT) and split `vfu_sfu_pipe`'s `S2C` 64-bit `OP_BANG_VREQUANT` adder/shifter across `S2B`/`S2C`.
  2. **Multi-Layer Transformer & KV-Cache `torch.fx` Lowering**: Extend `compiler/mlu_fx_frontend.py` to multi-layer autoregressive LLM decode graphs invoking `mlu_cambricon_llm_flash_kv` + multi-chip CNCL collectives automatically.
  3. **Hierarchical 7nm Macro PnR, Scan Stitching & Retention Binding**: Hierarchical blackbox floorplanning for `mlu_ipu_core` / `mlu_chip_top`, foundry `map_retention_cell` binding atop `power/mlu_chip_top.upf`, and full ATPG scan-chain insertion.

---

## License | 开源协议

Released under the [Apache License 2.0](LICENSE). Intended for open-source silicon research, AI accelerator microarchitecture study, formal verification, and hardware/software co-design education.
