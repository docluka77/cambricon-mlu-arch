# Cambricon Siyuan MLU590 / MLU690 (`MLUarch05` / `MLUarch06`)
### Commercial-Grade Open-Source Programmable AI Accelerator RTL, Compiler, Fault-Tolerant CNCL Fabric, Multi-Tool Signoff & Real Hard-SRAM Physical Implementation
### 寒武纪思元 590 / 690（`MLUarch05` / `MLUarch06`）商用级开源可编程 AI 加速器全栈硬件复现（RTL · 编译器 · 真实模型 · 多芯片容错通信 · 形式化验证 · 硬 SRAM 物理实现）

[![Verilator Lint](https://img.shields.io/badge/Verilator_Lint-35%2F35_Modules_0_Warnings-brightgreen?style=for-the-badge)](rtl/)
[![Synopsys VCS UVM 1.2](https://img.shields.io/badge/Synopsys_VCS_%2B_UVM_1.2-15_Suites_%7C_61%2F61_PASS-success?style=for-the-badge)](uvm_tb/vcs/README.md)
[![Real AI Models](https://img.shields.io/badge/Real_AI_Models_vs_PyTorch-5%2F5_Bit--Exact_(6%2C592_Lanes)-blueviolet?style=for-the-badge)](models/build_and_verify_models.py)
[![Bitwuzla Formal](https://img.shields.io/badge/SymbiYosys_%2B_Bitwuzla-17%2F17_Proofs_PASS-blue?style=for-the-badge)](formal/)
[![Synopsys DC & Formality](https://img.shields.io/badge/Synopsys_DC_%2B_Formality-7%2F7_EC_(6%2C244_Pts)-orange?style=for-the-badge)](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)
[![ASAP7 7nm OpenROAD](https://img.shields.io/badge/ASAP7_7nm_FinFET-6_Blocks_0--DRC_%7C_144_Macros_0.71mm2-purple?style=for-the-badge)](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)
[![IHP SG13G2 Foundry](https://img.shields.io/badge/IHP_SG13G2_Foundry-216_Real_Macros_%7C_0_Blackboxes-teal?style=for-the-badge)](sram_ip/mlu_sram_sp_macro.sv)
[![License](https://img.shields.io/badge/License-Apache_2.0-yellow?style=for-the-badge)](LICENSE)

> **Quick Navigation**:
> [1. Overview](#1-overview--项目概述) ·
> [2. Architecture](#2-system--microarchitecture--系统与微架构设计) ·
> [3. BANG ISA & Real AI Models](#3-128-bit-bang-isa-compiler--end-to-end-real-ai-models--指令集编译器与真实模型闭环) ·
> [4. Multi-Chip CNCL Fabric](#4-multi-chip-mlu-link-fabric--fault-tolerant-7-op-cncl-collectives--多芯片容错通信) ·
> [5. Verification & Formal](#5-multi-tool-verification--formal-signoff--多工具验证与形式化签核) ·
> [6. Physical PPA](#6-physical-implementation--measured-before-vs-after-ppa--物理实现与前后实测-ppa) ·
> [7. Quick Start & Roadmap](#7-repository-layout-quick-start-roadmap--license--目录结构复现与路线图)

---

## 1. Overview | 项目概述

**English**: This repository delivers an end-to-end, tape-out-oriented open-source SystemVerilog reproduction of the **Cambricon Siyuan MLU590 (`MLUarch05`) / MLU690 (`MLUarch06`)** programmable AI accelerator ecosystem. Moving far beyond behavioral models or standalone MAC demos, the project spans:
- **35 zero-warning synthesizable SystemVerilog RTL & SRAM IP modules** (+ 1 shared package `mlu_pkg.sv`) with DFT reset synchronizers (`mlu_reset_sync`), glitch-free clock gating (`mlu_icg_cell`), and an ARM IHI 0022E-compliant **AXI4-Lite CSR/IMEM + AXI4 Master HBM SoC bridge** (`mlu_axi4_soc_bridge`).
- **Tape-out-refactored compute & memory datapaths**: shared `32×(9b×9b)` 2-stage pipelined fractal TFU (`-71.7%` DC area, `+54.9%` Fmax), zero-divider shared-16-multiplier VFU/SFU (`-59.4%` SG13G2 area), concurrent Dual-Pipe `IO-DMA` + `Move-DMA`, 64B cacheline hazard ICU, multiplier-free 2D stride DMA (`+41.7%` Fmax), grant-first NoC (`-24.6%` area), and `FULL_WORD_WRITE_ONLY=1` hard-SRAM ECC loop break (`+95%` Fmax, `-49.5%` power).
- **Real software-to-silicon execution**: a Python BANG ISA compiler (`compiler/`) compiling PyTorch-trained **MLP-3L**, **2D-CNN**, **INT4-Quant**, and **4-Chip Megatron Tensor-Parallel Transformer** (both clean and under **665 live PCS hard resets**) into 128-bit binaries executed cycle-accurately on Synopsys VCS RTL with **6,592 / 6,592 lanes bit-exact** against independent PyTorch/NumPy oracles.
- **Fault-tolerant multi-chip CNCL collectives**: scalable 4/8/16-stream shared-PCS DMA + 4-node & 8-node **7-op CNCL fabric** (`Broadcast`, `Reduce`, `ReduceScatter`, `AllGather`, `AllReduce`, `AllToAll`, `Barrier`) with reset-immune logical `dseq`, 8-state epoch exactly-once commit tracking, and zero silent corruptions under live CRC/ACK-drop/link-cut storms.
- **Dual-PDK physical & commercial EDA signoff**: **Synopsys VCS + UVM 1.2** (`15` suites / `61/61`), **SymbiYosys + Bitwuzla** (`17/17` formal proofs), **Synopsys Design Compiler + Formality** (`7/7` verified blocks, `6,244/6,244` compare points), **ASAP7 7nm FinFET 9-metal OpenROAD 0-DRC PnR + OpenRCX SPEF + 144-FakeRAM7-macro direct full-die `mlu_chip_top` (`2.04M` cells, `0.7133 mm²`, `0` blackboxes)**, paired with **IHP SG13G2 130nm real foundry hard-SRAM-macro silicon baseline (`216` real macros, `0` blackboxes, `4` 0-DRC blocks)**.

**中文简介**：本项目是对**寒武纪思元 MLU590（`MLUarch05`）/ MLU690（`MLUarch06`）**可编程 AI 加速器的商用级全栈开源硬件复现。仓库不仅完整保留了中科院计算所与寒武纪十年论文/专利脉络，更完成了面向真实流片的商用 RTL 架构重构、128-bit BANG ISA 编译器与真实模型执行闭环（含 4 芯片张量并行 Transformer 实时故障风暴下 100% 逐 bit 精确执行）、4/8 节点 7 算子 CNCL 容错集合通信、Synopsys VCS/UVM/DC/Formality 商用工具链签核，以及基于真实 IHP SG13G2 硬 SRAM 宏的 0-Blackbox 综合与 OpenROAD 0-DRC 物理实现。

### Headline Engineering Scoreboard | 核心实测指标总览

| Engineering Pillar | Measured Signoff Result | Evidence & Reproducer |
| :--- | :--- | :--- |
| **RTL Lint & DFT Hygiene** | **35 / 35** RTL/SRAM modules `0` warnings (`Verilator -Wall`); **`0`** `$_ALDFF_PN_` blackboxes | [`Makefile`](Makefile) (`make lint`), [`run_master_audit.py`](run_master_audit.py) |
| **Commercial Compute Refactor** | `mlu_ipu_core` SG13G2 logic **`-52.8%`** (`-56.7%` stdcells); TFU DC area **`-71.7%`**, Fmax **`+54.9%`**; VFU SG13G2 **`-59.4%`** | [`CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md`](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md) |
| **Hard-SRAM Macro Breakthrough** | `FULL_WORD_WRITE_ONLY=1` (`3` real SG13G2 macros): TT **`30.2 → 58.9 MHz (+95%)`**, power **`-49.5%`** | [`sram_ip/mlu_sram_sp_macro.sv`](sram_ip/mlu_sram_sp_macro.sv) |
| **Synopsys VCS + UVM 1.2** | **15 / 15 suites (`61 / 61` tests)** PASS / EXPECTED_FAIL + Real SG13G2 Hard SRAM VCS **PASS** | [`uvm_tb/vcs/README.md`](uvm_tb/vcs/README.md) (`make vcs`) |
| **Real AI Models vs. PyTorch** | **5 / 5 end-to-end workloads** (`MLP`, `CNN`, `INT4`, `4-Chip Transformer` clean & fault-storm): **6,592 / 6,592 lanes bit-exact**, **`2.3%–3.9%` faster** than Phase 1 | [`compiler/`](compiler/), [`models/build_and_verify_models.py`](models/build_and_verify_models.py) |
| **Multi-Chip CNCL Collectives** | 4/8/16 concurrent streams (`6,144` flits, `192` seq wraps) + 4/8-node 7-op CNCL: **7,680 / 7,680** PyTorch lanes bit-exact | [`rtl/mlu_collective_fabric.sv`](rtl/mlu_collective_fabric.sv), [`scripts/verify_collectives_golden.py`](scripts/verify_collectives_golden.py) |
| **Formal & Gate Equivalence** | **17 / 17** SymbiYosys + Bitwuzla proofs **PASS**; **7 / 7** Synopsys Formality blocks (**`6,244 / 6,244` compare points, 0 fail**) **SUCCEEDED** | [`formal/`](formal/), [`scripts/run_fm_signoff.sh`](scripts/run_fm_signoff.sh) |
| **ASAP7 7nm Physical Signoff (Primary)** | **6 blocks 0-DRC + OpenRCX 7nm SPEF** (`pmu` `1.38/1.90 GHz`, `bang_icu` `766/933 MHz`, `mfu_dma` `652/795 MHz`, `tx_lifecycle` `564/699 MHz`, `c2c_pcs` `395/530 MHz`, `2×FakeRAM7 SRAM` `0.00774 mm²`) + **direct full-die `mlu_chip_top` (`2.04M` cells + `144` macros = `0.7133 mm²`, `0` blackboxes)** | [`scripts/run_openroad_asap7_cambricon.sh`](scripts/run_openroad_asap7_cambricon.sh), [`scripts/run_asap7_top_sta.sh`](scripts/run_asap7_top_sta.sh) |
| **IHP SG13G2 130nm Foundry Baseline** | **4 blocks 0-DRC + OpenRCX SPEF** (incl. 3-hard-macro SRAM & 0-blackbox `pmu` @ `210.5 MHz` TT) + `216` real foundry hard macros | [`scripts/run_openroad_sg13_cambricon.sh`](scripts/run_openroad_sg13_cambricon.sh) |

> **Measurement Discipline**: All Synopsys DC, Formality, VCS, Bitwuzla, ASAP7 7nm FinFET, and IHP SG13G2 130nm numbers in Sections 1–6.4 are directly harvested from tool signoff logs. Multi-cluster 16–24 cluster commercial die projections and legacy Phase-0 Verilator/Yosys results are explicitly separated in Sections 5.4 and 6.5.

---

## 2. System & Microarchitecture | 系统与微架构设计

### 2.1 Full SoC & 4/8-Chip OAM Distributed Architecture

The top-level system exposes an industry-standard **AXI4-Lite Slave** (host CSR/IMEM/CmdQ programming) and a RAW-ordered **64-bit AXI4 Master** (off-chip HBM2e/HBM3e GDRAM) behind DFT-aware reset synchronization and glitch-free clock gating. Internally, a hardware command processor (`mlu_cmd_processor`) dispatches 128-bit BANG ISA programs into a Cambricon **MTP Cluster (`4× IPU + 1× MPU`)**, which attaches to a multi-chip **MLU-Link** ring/butterfly fabric supporting 4/8/16 concurrent streams and 7 hardware CNCL collective primitives with exactly-once fault recovery.

```mermaid
flowchart TB
  subgraph HOST["Host SoC / PCIe-DMA & External HBM2e/HBM3e"]
    AXIL["AXI4-Lite Master - Host CSR / IMEM / Ring CmdQ"]
    HBM["AXI4 Slave - External 64b HBM2e/HBM3e GDRAM"]
  end

  subgraph SOC["Commercial SoC Top: mlu_axi4_soc_bridge"]
    DFT["DFT Infrastructure: mlu_reset_sync + mlu_icg_cell"]
    CP["mlu_cmd_processor - Ring CmdQ, 4-Level HW Loop, 5 Precise Traps, IRQ"]
    subgraph CHIP["mlu_chip_top - Single Die / MTP Cluster (216 Real Hard SRAM Macros)"]
      subgraph MTP["mlu_mtp_cluster"]
        IPU0["IPU Core 0 - 48 Hard SRAM Macros"]
        IPU1["IPU Core 1 - 48 Hard SRAM Macros"]
        IPU2["IPU Core 2 - 48 Hard SRAM Macros"]
        IPU3["IPU Core 3 - 48 Hard SRAM Macros"]
        MPU["mlu_mpu_core + mlu_mpu_shared_sram - 24 Hard Macros, 1-to-4 Bcast, Atomic Add"]
      end
      NOC["mlu_link_noc_router - Grant-First 5-Port Wormhole, VC1 Priority, CUT_READY_LOOP"]
      PCS["mlu_c2c_serdes_pcs - 128b Flits, CRC-16-CCITT, Go-Back-N Replay"]
    end
  end

  subgraph FABRIC["Multi-Chip 4/8-Node OAM Distributed Fabric"]
    RLINK["mlu_reliable_pcs_link - 4/8/16 Streams, WD=4/8 Credits, Reset-Immune dseq"]
    TXL["mlu_tx_lifecycle_tracker - 8-State Epoch Exactly-Once Commit Guard"]
    CNCL["mlu_collective_fabric - 4/8-Node 7-Op CNCL: Bcast/Red/RS/AG/AR/A2A/Barrier"]
  end

  AXIL -->|"AXI4-Lite 32b"| CP
  CP <-->|"RAW-Ordered AXI4 Master 64b"| HBM
  DFT -.->|"rst_sync_n / gclk"| CP
  DFT -.->|"rst_sync_n / gclk"| CHIP
  CP -->|"128b BANG ISA + Sync/IRQ"| MTP
  MPU ==>|"256b 1-to-4 Multi-Cast Broadcast"| IPU0
  MPU ==>|"256b 1-to-4 Multi-Cast Broadcast"| IPU1
  MPU ==>|"256b 1-to-4 Multi-Cast Broadcast"| IPU2
  MPU ==>|"256b 1-to-4 Multi-Cast Broadcast"| IPU3
  MTP <--> NOC
  NOC <--> PCS
  PCS <-->|"128b MLU-Link C2C"| RLINK
  RLINK <--> TXL
  RLINK <--> CNCL
```

### 2.2 IPU Core Five-Pipe Microarchitecture & Concurrent Memory Hierarchy

Each **Intelligent Processing Unit (`mlu_ipu_core`)** implements Cambricon's decoupled load/store-free scratchpad architecture upgraded for commercial tape-out efficiency:
- **64-Byte Cacheline Hazard ICU (`mlu_bang_icu`, `HAZARD_SHIFT=6`)**: Decodes 128-bit BANG ISA instructions across 6 decoupled queues (`ICU`, `TFU`, `VFU`, `MFU`, `MPU`, `LLM-KV`), tracking RAW/WAR/WAW hazards at **64B granularity** (16× finer than 1 KB page blocking) to eliminate false stalls between neighboring activations/tensors.
- **True Concurrent Dual-Pipe DMA (`u_io_dma` + `u_move_dma`)**: Splits off-chip GDRAM streaming (`IO-DMA`) from on-chip `NRAM <-> WRAM <-> SRAM` movement (`Move-DMA`), overlapping HBM prefetch with local scratchpad movement and compute via per-bank 8-bank NRAM arbitration (proven live in `axi4_commercial_soc` with `dual_dma_overlap = 11` and yielding `2.3%–3.9%` faster end-to-end AI models).
- **Shared-Array 2-Stage Pipelined TFU (`mlu_tfu_fractal_mac`, `PIPELINE_EN=1`)**: Collapses 6 duplicate format datapaths into a single **shared `32×(9b×9b)` signed fractal multiplier bank** (plus `32×(4b×4b)` odd-nibble lanes for 64 INT4 MACs/cyc), split across Stage-1 decode/multiply and Stage-2 FP alignment + adder tree + accumulation, with a **1-cycle zero-skip fast path** for Cambricon-S 2:4/4×4 sparsity. Cuts DC area by **`-71.7%`** (`3.53×` smaller) and lifts Fmax by **`+54.9%`**.
- **Zero-Divider Shared-Multiplier VFU/SFU (`mlu_vfu_sfu_pipe`)**: Eliminates all **18 combinational 32-bit hardware dividers** via a shared Stage-1 64-entry PWL reciprocal + 1-step exact correction + multiply-shift dynamic scaling and a single **shared 16-lane multiplier bank**, maintaining exact 2-cycle latency across Softmax, RoPE, RMSNorm, SwiGLU, QuantStat, and Requant while slashing SG13G2 area by **`-59.4%`**.
- **Hard-SRAM SECDED Scratchpads (`FULL_WORD_WRITE_ONLY=1`)**: 8-bank XOR-swizzled NRAM (`24` hard macros) + ping-pong 4-bank sparse WRAM (`24` hard macros) with `(72,64)` Hsiao SECDED ECC and March-C- BIST. Setting `FULL_WORD_WRITE_ONLY=1` breaks the false combinational `A_DOUT -> ECC -> A_DIN` loop, raising hard-macro TT Fmax by **`+95%`** (`30.2 → 58.9 MHz`) and cutting power by **`-49.5%`**.

```mermaid
flowchart TB
  FETCH["128b BANG ISA Fetch"] --> ICU["mlu_bang_icu - 6-Queue Scoreboard, 64B Hazard Check, Barrier"]
  ICU --> PMU["mlu_pmu_clock_gate - 0-Cycle Wakeup Per-Engine Clock Gate"]

  subgraph PIPES["5 Concurrent Execution Pipes + Dual-Pipe DMA"]
    IODMA["u_io_dma - mlu_mfu_dma_engine Off-Chip GDRAM / No-Mult 2D Stride"]
    MVDMA["u_move_dma - mlu_mfu_dma_engine On-Chip NRAM / WRAM / SRAM Move"]
    TFU["mlu_tfu_fractal_mac - Shared 32x 9bx9b 2-Stage Pipe, 64 INT4 / 32 INT8-FP8 MACs"]
    VFU["mlu_vfu_sfu_pipe - Zero-Divider Shared-16-Mult, Softmax/RoPE/RMSNorm/SwiGLU"]
    KV["mlu_cambricon_llm_flash_kv - INT4/FP8 KV Quant-Pack + 8-Token SpecVerify"]
  end

  subgraph MEM["48 Real IHP SG13G2 Hard SRAM Macros per IPU Core"]
    NRAM["mlu_nram_banked_scratchpad - 8-Bank XOR Swizzle, 8x8 Transpose, SECDED, 24 Macros"]
    WRAM["mlu_wram_weight_buffer - Ping-Pong 4-Bank, 2:4 & 4x4 Sparse Decode, 24 Macros"]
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

### 2.3 RTL-Verified Geometry vs. Commercial MLU590 / MLU690 Architecture Mapping

To maintain strict transparency between **verified RTL parameters** and **full-die commercial scaling**, the table below maps each subsystem directly to `MLU590` (`MLUarch05`) and `MLU690` (`MLUarch06`):

| Architectural Dimension | Default Verified RTL (`mlu_chip_top` / `mlu_4chip_oam_node`) | Commercial Siyuan 590 (`MLUarch05`) | Commercial Siyuan 690 (`MLUarch06` + LLM) | Architectural Audit Status |
| :--- | :--- | :--- | :--- | :---: |
| **Cluster Hierarchy** | `1` MTP Cluster (`4× IPU + 1× MPU`), scalable to `4/8`-chip OAM | `16` Active Clusters (`64 IPU + 16 MPU`) | `24` Clusters (`96 IPU + 24 MPU`, chiplet) | Parameterized (`mlu_pkg.sv`) |
| **TFU Array / Core** | `64` INT4 or `32` INT8/FP8 MAC/cyc (2-stage shared fractal bank) | `8,192` INT8 MAC/cyc/die (`512 TOPS` @ 1 GHz) | `688 TFLOPS` FP8 / `345 TFLOPS` BF16 | Bit-exact & formally proven |
| **VFU / SFU Operators** | 8-lane `Q8.8`/INT32/INT8/INT4, Online Softmax, RoPE, RMSNorm, SwiGLU, Requant | Full BANG vector + SFU transcendental pipe | + Cambricon-Q online scale & LLM-KV pack | 81,984 lanes VCS + PyTorch verified |
| **On-Chip Scratchpads** | 8-bank NRAM (`24` macros) + Ping-Pong WRAM (`24` macros) + 8-bank MPU SRAM (`24` macros) = **`216` real macros/chip** | 768 KB NRAM + 512 KB WRAM/IPU + 4 MB Shared SRAM/Cluster | Unified high-capacity NRAM/WRAM + L2 | Hard-SRAM macro verified (VCS + STA) |
| **DMA Concurrency** | Dual-Pipe concurrent `IO-DMA` (GDRAM) + `Move-DMA` (on-chip) + 2D stride + zero-bitmap decomp | Multi-channel async IO-DMA + Move-DMA + 3D stride | + Flash-KV streaming DMA | Verified (`dual_dma_overlap=11`) |
| **Host & External Memory** | ARM AXI4-Lite Slave (CSR/IMEM/CmdQ) + RAW-ordered 64b AXI4 Master (HBM) + IRQ | PCIe Gen5 + 80 GB HBM2e (`2.0 TB/s`) | PCIe Gen5 + 128/144 GB HBM3e (`4.0 TB/s`) | Formally proven (`formal/axi4_bridge`) |
| **Multi-Chip Interconnect** | 128b MLU-Link flits, CRC-16, Go-Back-N, 4/8/16 streams, 7-op CNCL (4/8 nodes) | 512 GB/s MLU-Link C2C ring/mesh OAM | 512+ GB/s MLU-Link C2C + in-switch reduce | Full fault-storm closure |

### 2.4 Complete 35-Module Synthesizable RTL & SRAM IP Catalog

All **35 synthesizable modules** (+ [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv), **36 `.sv` files total**) pass `verilator --lint-only -Wall` with **0 warnings**:

| Layer | Module & Source Link | Architectural Role & Phase-2 Commercial Upgrades |
| :--- | :--- | :--- |
| **Shared ISA Package** | [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv) | 128-bit `mlu_inst_t` (36 opcodes, 6 engines, 8 spaces, 8 precisions, 4 sparsity modes) & 128-bit `mlu_noc_flit_t` |
| **SoC, DFT & Control (6)** | [`rtl/mlu_axi4_soc_bridge.sv`](rtl/mlu_axi4_soc_bridge.sv) | Commercial SoC wrapper: AXI4-Lite CSR/IMEM, RAW-ordered AXI4 Master HBM, DFT reset-sync & ICG |
| | [`rtl/mlu_reset_sync.sv`](rtl/mlu_reset_sync.sv) | 2-stage async-assert, sync-deassert reset synchronizer with `scan_mode_i` DFT bypass (`5` DC cells) |
| | [`rtl/mlu_icg_cell.sv`](rtl/mlu_icg_cell.sv) | Glitch-free negative-edge-latched ICG cell with `test_en_i` DFT bypass (`5` DC cells, `488 MHz`) |
| | [`rtl/mlu_cmd_processor.sv`](rtl/mlu_cmd_processor.sv) | Host MMIO ring CmdQ, IMEM fetch, 4-level HW loops, dynamic `OP_SET_CFG`, 5 precise exception traps, IRQ |
| | [`rtl/mlu_programmable_soc.sv`](rtl/mlu_programmable_soc.sv) | Single-chip (`mlu_programmable_soc`) & 4-chip (`mlu_4chip_programmable_system`) programmable SoC integration |
| | [`rtl/mlu_bang_icu.sv`](rtl/mlu_bang_icu.sv) | 128-bit BANG ISA decoder, 6-queue scoreboard, **64B cacheline hazard check**, Union-Task cluster barrier |
| **IPU Compute & Power (6)** | [`rtl/mlu_ipu_core.sv`](rtl/mlu_ipu_core.sv) | Full IPU core integrating ICU, PMU, NRAM, WRAM, **concurrent `u_io_dma` + `u_move_dma`**, TFU, VFU, LLM-KV |
| | [`rtl/mlu_tfu_fractal_mac.sv`](rtl/mlu_tfu_fractal_mac.sv) | **Shared `32×(9b×9b)` 2-stage pipelined** 8-precision fractal MAC + 1-cycle Cambricon-S zero-skip (`-71.7%` DC area) |
| | [`rtl/mlu_vfu_sfu_pipe.sv`](rtl/mlu_vfu_sfu_pipe.sv) | **Zero-divider, shared-16-mult** vector/SFU pipe: Online Softmax, RoPE, RMSNorm, SwiGLU, Requant (`-59.4%` SG13G2) |
| | [`rtl/mlu_mfu_dma_engine.sv`](rtl/mlu_mfu_dma_engine.sv) | **Multiplier-free incremental 2D stride DMA**, 1D, Gather/Scatter, Cambricon-X zero-bitmap decomp (`+41.7%` Fmax) |
| | [`rtl/mlu_cambricon_llm_flash_kv.sv`](rtl/mlu_cambricon_llm_flash_kv.sv) | Cambricon-LLM (MICRO'24) INT4/FP8 per-token KV quant-pack/dequant & 1-cycle 8-token speculative tree verify |
| | [`rtl/mlu_pmu_clock_gate.sv`](rtl/mlu_pmu_clock_gate.sv) | Per-engine dynamic clock/power gate with 0-cycle wakeup (0-DRC PnR @ `210.5 MHz` TT / `274.7 MHz` FF) |
| **SRAM IP & Scratchpads (5)** | [`sram_ip/mlu_sram_secded_ecc.sv`](sram_ip/mlu_sram_secded_ecc.sv) | Combinational `(72,64)` Hsiao odd-weight-column SECDED ECC encoder & SEC/DED decoder |
| | [`sram_ip/mlu_sram_sp_macro.sv`](sram_ip/mlu_sram_sp_macro.sv) | Single-port SRAM bank wrapping **ASAP7 7nm `2× fakeram7_2048x39`** (`USE_ASAP7_FAKERAM`) or **IHP SG13G2 3 real foundry macros** (`USE_REAL_SG13_SRAM_3CORNER`), March-C- BIST, **`FULL_WORD_WRITE_ONLY=1`** |
| | [`rtl/mlu_nram_banked_scratchpad.sv`](rtl/mlu_nram_banked_scratchpad.sv) | 8-bank XOR-swizzled NRAM (`24` hard macros) + 1-cycle 8×8 2D transpose crossbar + SECDED ECC |
| | [`rtl/mlu_wram_weight_buffer.sv`](rtl/mlu_wram_weight_buffer.sv) | Ping-pong 4-bank WRAM (`24` hard macros) + Cambricon-S 2:4 & 4×4 block sparsity decoder |
| | [`rtl/mlu_mpu_shared_sram.sv`](rtl/mlu_mpu_shared_sram.sv) | 8-bank cluster shared SRAM (`24` hard macros) w/ 1-to-4 multi-cast broadcast & in-SRAM atomic accumulation |
| **Cluster, Die & NoC/PCS (6)** | [`rtl/mlu_mpu_core.sv`](rtl/mlu_mpu_core.sv) | Memory Processing Unit (MPU) core with cluster shared SRAM & collective broadcast/reduce controller |
| | [`rtl/mlu_mtp_cluster.sv`](rtl/mlu_mtp_cluster.sv) | MLU-Link Tensor Processor (MTP) cluster (`4× IPU + 1× MPU` + 5-port GDRAM arbiter + Union-Task barrier) |
| | [`rtl/mlu_chip_top.sv`](rtl/mlu_chip_top.sv) | Single-die top integrating `mlu_mtp_cluster` + `mlu_link_noc_router` + `mlu_c2c_serdes_pcs` (`216` hard macros) |
| | [`rtl/mlu_link_noc_router.sv`](rtl/mlu_link_noc_router.sv) | **Grant-first single-mux** 5-port X-Y/ring wormhole router, VC1 AllReduce priority, `CUT_READY_LOOP` (`-24.6%` area) |
| | [`rtl/mlu_c2c_serdes_pcs.sv`](rtl/mlu_c2c_serdes_pcs.sv) | MLU-Link C2C SerDes PCS with link training, CRC-16-CCITT framing, NACK & Go-Back-N replay |
| | [`rtl/mlu_4chip_oam_node.sv`](rtl/mlu_4chip_oam_node.sv) | 4-Chip OAM server node integrating ring + diagonal butterfly MLU-Link interconnect |
| **Reliable Transport & 7-Op CNCL (12)** | [`rtl/mlu_reliable_pcs_link.sv`](rtl/mlu_reliable_pcs_link.sv) | Scalable multi-stream reliable PCS transport (WD=4/8 credit windows, reset-immune logical `dseq`, dup drop) |
| | [`rtl/mlu_tx_lifecycle_tracker.sv`](rtl/mlu_tx_lifecycle_tracker.sv) | 8-state epoch transaction lifecycle tracker enforcing `commit_cnt <= 1` exactly-once side-effect safety |
| | [`rtl/mlu_collective_fabric.sv`](rtl/mlu_collective_fabric.sv) | 4-node & 8-node **7-op CNCL collective fabric** (Broadcast, Reduce, RS, AG, AllReduce, AllToAll, Barrier) |
| | [`rtl/mlu_dma_multi_stream.sv`](rtl/mlu_dma_multi_stream.sv) | Scalable 4/8/16-stream shared-PCS DMA-to-AllReduce with age-fair RR arbitration & sequence wraparound |
| | [`rtl/mlu_dma_pair.sv`](rtl/mlu_dma_pair.sv) | Dual-stream shared-PCS DMA AllReduce with replay owner tracking & fault isolation |
| | [`rtl/mlu_dma_allreduce.sv`](rtl/mlu_dma_allreduce.sv) | Single-stream DMA → Matrix Engine → Ring AllReduce → SRAM writeback pipeline |
| | [`rtl/mlu_collective_window.sv`](rtl/mlu_collective_window.sv) | Dual-credit sliding window controller for multi-in-flight collective transactions |
| | [`rtl/mlu_pcs_ring.sv`](rtl/mlu_pcs_ring.sv) | 4-Rank signed Ring AllReduce over real PCS links with credit flow control |
| | [`rtl/mlu_link_guard.sv`](rtl/mlu_link_guard.sv) | Mid-packet link fault guard, CRC error quarantine, and stale-response suppression |
| | [`rtl/mlu_oam_recovery.sv`](rtl/mlu_oam_recovery.sv) | Multi-flit OAM link reset & replay recovery controller with non-duplicating side-effect protection |
| | [`rtl/mlu_oam_score_join.sv`](rtl/mlu_oam_score_join.sv) | Multi-rank AllReduce partial-sum score joiner with out-of-order response alignment |
| | [`rtl/mlu_sram_score_tx.sv`](rtl/mlu_sram_score_tx.sv) | SRAM-backed score transmitter and packetizer feeding PCS collective rings |

---

## 3. 128-Bit BANG ISA, Compiler & End-to-End Real AI Models | 指令集、编译器与真实模型闭环

### 3.1 128-Bit BANG ISA Instruction Encoding (`mlu_inst_t`)

Defined in [`rtl/mlu_pkg.sv`](rtl/mlu_pkg.sv) and mirrored bit-for-bit in [`compiler/mlu_isa.py`](compiler/mlu_isa.py), every instruction carries explicit engine routing, precision/sparsity metadata, explicit source/destination memory spaces, and queue-level dependency masks:

| Bits | Field | Width | Encoding & Architectural Semantics |
| :---: | :--- | :---: | :--- |
| `[127:122]` | `opcode` | 6b | **36 BANG opcodes**: Control/Sync (`0x00–0x07`, 8), TFU (`0x10–0x14`, 5), VFU/SFU (`0x20–0x2C`, 13), MFU DMA (`0x30–0x35`, 6), MPU Collective & LLM-KV (`0x38–0x3B`, 4) |
| `[121:119]` | `engine` | 3b | **6 execution queues**: `ENG_ICU_CTRL`, `ENG_TFU_MAT`, `ENG_VFU_VEC`, `ENG_MFU_DMA`, `ENG_MPU_COL`, `ENG_LLM_KV` |
| `[118:116]` | `prec` | 3b | **8 numeric formats**: `INT4`, `INT8`, `FP8_E4M3`, `FP8_E5M2`, `FP16`, `BF16`, `TF32`, `FP32` |
| `[115:114]` | `sparse_mode` | 2b | **4 sparsity modes**: `SPARSE_DENSE`, `SPARSE_2_OF_4`, `SPARSE_BLOCK_4X4`, `SPARSE_INDEXED` |
| `[113:111]` | `src_space` | 3b | **8 explicit spaces**: `NRAM`, `WRAM`, `SRAM`, `LDRAM`, `GDRAM`, `MLULK`, `FLASH`, `MMIO` |
| `[110:108]` | `dst_space` | 3b | Explicit destination aperture (load/store-free scratchpad ISA) |
| `[107:104]` | `dep_mask` | 4b | Explicit cross-queue barrier dependency mask |
| `[103:96]` | `tag_id` | 8b | Scoreboard instruction tag & 64B hazard tracking token |
| `[95:64]` | `dst_addr` | 32b | Destination base address (or control immediate) |
| `[63:32]` | `src0_addr` | 32b | Source 0 base address (NRAM / SRAM / GDRAM) |
| `[31:16]` | `src1_or_strd` | 16b | Source 1 offset (WRAM) or 2D DMA stride / loop config |
| `[15:0]` | `len_or_dims` | 16b | Transfer length or tiled GEMM `M / N / K` dimensions |

### 3.2 Software-to-Silicon Compilation Flow & 5-Model Bit-Exact Scoreboard

```text
PyTorch / NumPy Model Graph
  └── compiler/mlu_compiler.py & mlu_transformer_compiler.py (tiling + scratchpad allocator + 128b BANG emission)
        └── models/build_and_verify_models.py (generates IMEM hex, HBM weights/activations, golden checkpoints)
              └── Synopsys VCS RTL (mlu_programmable_soc / mlu_4chip_programmable_system via Host MMIO CmdQ)
                    └── Per-layer, per-lane, bit-by-bit verification vs. independent Fixed-Point & PyTorch FP32 oracles
```

All **5 real AI workloads** execute end-to-end on Phase-2 commercial RTL with **0 bit mismatches across 6,592 verified lanes** — and **every single model runs 2.3%–3.9% faster than Phase 1** because 64B ICU hazard checking and concurrent Dual-Pipe `IO-DMA`+`Move-DMA` eliminate false scratchpad stalls and more than pay back the 1-cycle pipelined TFU drain latency:

| Model Workload | Graph & Precision | Chips | Insts/Chip | Phase 1 Cyc | **Phase 2 Cyc** | Speedup | HW MACs | Verified Lanes | PyTorch FP32 Cosine |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mlp_3layer`** | PyTorch-trained `32→16→16→8` INT8 + Bias + ReLU + Requant | 1 | 69 | 910 | **885** | **-2.75%** | 1,280 | **72 / 72** (0 err) | **0.99980** (`pred 3==3`) |
| **`cnn_2d`** | Conv2D `3×3` + Bias + ReLU + HW `VMAX` `2×2` MaxPool2D + FC | 1 | 62 | 790 | **770** | **-2.53%** | 2,304 | **80 / 80** (0 err) | **1.00000** (exact int) |
| **`quant_int4`** | Cambricon-Q `INT4` `64→16` + `INT8` `16→8` mixed precision | 1 | 39 | 525 | **513** | **-2.29%** | 1,280 | **40 / 40** (0 err) | **1.00000** (exact int) |
| **`transformer_4chip` (Clean)** | 4-Chip Megatron Tensor-Parallel Decoder Layer: RMSNorm, Col-QKV, RoPE, Online Softmax, Row-O + **PCS AllReduce #1**, Resid, RMSNorm, Gate/Up, SwiGLU, Row-Down + **PCS AllReduce #2**, Resid | 4 | 1,049 | 10,417 | **10,015** | **-3.86%** | 71,680 (`7.16/cyc`) | **3,200 / 3,200** (0 err) | **0.99994** (`max abs 0.02388`) |
| **`transformer_4chip` (Fault Storm)** | Same 4-Chip Transformer under continuous **4 CRC flips, 66 replays & 665 live PCS hard resets** during both AllReduces | 4 | 1,049 | 10,689 | **10,316** (`+3.01%`) | **-3.49%** | 71,680 (`6.95/cyc`) | **3,200 / 3,200** (0 err) | **0.99994** (`1,536` flits, 0 err) |

---

## 4. Multi-Chip MLU-Link Fabric & Fault-Tolerant 7-Op CNCL Collectives | 多芯片容错通信

Built atop real 128-bit PCS links (`mlu_c2c_serdes_pcs` + `mlu_reliable_pcs_link` + `mlu_tx_lifecycle_tracker` + `mlu_collective_fabric`), the multi-chip fabric solves real distributed-training failure modes: mid-packet link cuts, ACK loss, CRC-16 corruption, timeout replay, PCS hard resets, stale responses, ID reuse, and sequence number wraparound — while guaranteeing **strictly at-most-once (`commit_cnt <= 1`)** side-effect accumulation per `{stream, tx_id, epoch}`.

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

### 5.1 Synopsys VCS (`X-2025.06-SP1`) + UVM 1.2 Zero-Regression Gate (`15 Suites / 61 Tests` + Hard SRAM Macro)

Every Phase-2 commercial RTL upgrade passed the complete **15-suite Synopsys VCS + UVM 1.2 regression (`61 / 61` PASS / EXPECTED_FAIL)** plus direct Verilog behavioral simulation of foundry IHP SG13G2 hard SRAM macros ([`uvm_tb/vcs/README.md`](uvm_tb/vcs/README.md)):

| Category | VCS + UVM 1.2 Suites | Verdict | Key Signoff Coverage |
| :--- | :--- | :---: | :--- |
| **Commercial SoC & Control** | `axi4_commercial_soc` (3/3), `prog_soc_ctrl` (1/1) | **4 / 4** | AXI4-Lite CSR/IMEM, RAW-ordered AXI4 HBM, Dual-DMA (`dual_dma_overlap=11`), 4-level loops, 5 traps, IRQ |
| **Compute & PyTorch Oracles** | `digits_int8` (4/4), `vfu_operators` (2/2), `torch_vfu` (4/4) | **10 / 10** | Pipelined `PIPELINE_EN=1` TFU, zero-divider VFU (**10,248 cmds / 81,984 lanes**), PyTorch 2.4.1 sweeps |
| **Multi-Stream & 7-Op CNCL** | `dma_pair` (5/5), `dma_multi_stream` (5/5), `dma_multi8` (4/4), `dma_multi16` (4/4), `coll_fabric4` (5/5), `coll_fabric8` (5/5) | **28 / 28** | 2/4/8/16 streams, WD=8, `192` seq wraps, 4-node & 8-node 7-op CNCL under live fault storms |
| **Memory, Broadcast & OAM** | `mlu_chip_memory_arch` (11/11), `mlu_bcast_receive` (1/1), `mpu_tx_hold` (5/5), `mlu_oam_packets` (2/2) | **19 / 19** | 8-bank ECC recovery, 24-beat broadcast + VC1 atomic add, multi-flit stall & packet boundary integrity |
| **Dual-PDK Hard SRAM VCS** | [`scripts/test_asap7_fakeram_vcs.sh`](scripts/test_asap7_fakeram_vcs.sh), [`scripts/test_real_sg13_sram_vcs.sh`](scripts/test_real_sg13_sram_vcs.sh) | **2 / 2 PASS** | ASAP7 7nm `2× fakeram7_2048x39` + IHP SG13G2 `2×8192x32 + 1×4096x16` (`FULL_WORD_WRITE_ONLY=1`), SEC/DED + March-C- BIST |

### 5.2 SymbiYosys + Bitwuzla Bounded Formal Verification (`17 / 17 Proofs PASSED`)

- **6 New Phase-1/2 Commercial Formal Suites (Assertions + All Reachability Covers)**:
  1. [`formal/axi4_bridge`](formal/axi4_bridge) (BMC depth 16 in 2s + 4 covers in 3s): Proves ARM IHI 0022E AXI4-Lite & AXI4 Master `VALID`/`READY` stability, RAW ordering, and 2-stage reset sync release. *Caught and eliminated a real combinational `ARVALID` drop-before-`ARREADY` protocol bug.*
  2. [`formal/tfu_pipelined`](formal/tfu_pipelined) (3 tasks in 137s): Proves bit-exact equivalence between pipelined `mlu_tfu_fractal_mac #(.PIPELINE_EN(1))` and combinational reference across all 6 precisions (`bmc_allprec`, depth 7), deep back-to-back multi-command + 4-beat `OP_BANG_GEMM_TILE` (`bmc_deep`, depth 12), and 1-cycle zero-skip / multi-beat covers (`cover`, 3/3).
  3. [`formal/tx_lifecycle`](formal/tx_lifecycle) (depth 18, 33s + 3 covers): Proves `commit_cnt <= 1`, stale-epoch drop, and cross-stream fault isolation.
  4. [`formal/reliable_link`](formal/reliable_link) (depth 16, 127s + 4 covers): Proves reset-immune logical `dseq` monotonicity, zero credit leak/overflow, and duplicate suppression.
  5. [`formal/coll_barrier`](formal/coll_barrier) (depth 14, 15s + 2 covers): Proves zero premature barrier release before all ranks arrive, including across link recovery.
  6. [`formal/cmd_processor`](formal/cmd_processor) (depth 16, 26s + 4 covers): Proves CmdQ ring pointer safety, 4-level HW loop termination, and precise trap halt/IRQ.
- **11 Baseline Multi-Chip Formal Proofs (`11 / 11 PASSED`)**: [`dma_pair`](formal/dma_pair), [`dma_ring`](formal/dma_ring), [`exactly_once`](formal/exactly_once), [`link_guard`](formal/link_guard), [`oam_recovery`](formal/oam_recovery), [`packet_retry`](formal/packet_retry), [`pcs_ring`](formal/pcs_ring), [`pcs_window`](formal/pcs_window), [`return_window`](formal/return_window), [`score_join`](formal/score_join), [`score_tx`](formal/score_tx).

### 5.3 Synopsys Formality RTL-vs-Gate Signoff & Verilator `-Wall` Lint

- **Synopsys Formality (`X-2025.06`)**: **7 / 7 verified commercial blocks — `6,244 / 6,244` compare points, `0` failing (`Verification SUCCEEDED`)**: `mlu_reset_sync` (`3/3`), `mlu_icg_cell` (`2/2`), `mlu_pmu_clock_gate` (`292/292`), `mlu_mfu_dma_engine` (`576/576`), `mlu_tx_lifecycle_tracker` (`1,049/1,049`), `mlu_c2c_serdes_pcs` (`1,560/1,560`), and `mlu_reliable_pcs_link` (`2,762/2,762`).
- **Full-Repo Static Lint**: **`35 / 35` synthesizable RTL & SRAM modules** pass `verilator --lint-only -Wall` with **`0` warnings** (`make lint`).

### 5.4 Phase-0 Open-Source Baseline Archive (18 Core Modules)

All foundational Phase-0 verification artifacts remain preserved and reproducible in the repository:
- **10 Accellera IEEE 1800.2-2020 UVM Suites + 500k-Cycle Soak** ([`results/COVERAGE_CLOSURE_REPORT.md`](results/COVERAGE_CLOSURE_REPORT.md), [`uvm_tb/uvm_soak_500k`](uvm_tb/uvm_soak_500k)): `100.00%` (`150/150`) functional bins, `98.51%` (`463/470`) line coverage, `99,960` retired BANG instructions & `16,025` injected CRC replays with `0` mismatches.
- **12-Module ASAP7 7nm Gate-Level Equivalence & 5,000-Cycle GLS** ([`formal/STAGE15_GATE_EQUIV_SUMMARY.md`](formal/STAGE15_GATE_EQUIV_SUMMARY.md), [`docs/GLS_ASAP7_NETLIST_VERIFICATION.md`](docs/GLS_ASAP7_NETLIST_VERIFICATION.md)): `568,014` ASAP7 cells proven via Yosys SAT miters (`12/12 Q.E.D.`) + `39,695` lockstep gate-vs-RTL checks (`0` errors, measured switching activity `α_eff = 0.1744`).
- **20-Mutant Adversarial Campaign** ([`formal/mutation_testing/MUTATION_REPORT.md`](formal/mutation_testing/MUTATION_REPORT.md)): `20 / 20` (`100.0%`) synthetic RTL bugs killed in `43.03 s`.

---

## 6. Physical Implementation & Measured Before-vs-After PPA | 物理实现与前后实测 PPA

### 6.1 Synopsys Design Compiler (`X-2025.06-SP4`, `lsi_10k.db`) Before-vs-After Commercial Refactor

| Module (`top`) | Phase 1 DC Cells / Area | **Phase 2 DC Cells / Area** | Area Impact | Phase 1 Crit (`ns`) | **Phase 2 Crit (`ns`)** | Timing Impact | Formality EC |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mlu_tfu_fractal_mac`** (`PIPELINE_EN=1`) | `181,588` / `664,430` | **`68,032` / `188,348`** | **`-71.7%` (3.53×)** | `118.60` | **`76.59`** | **`+54.9%` Fmax** | Bitwuzla 3-task PASS |
| **`mlu_vfu_sfu_pipe`** (Zero-Divider) | *Unshared 18-div* | **`71,824` / `215,013`** | **1st DC closure** | — | `182.73` | Shared 16-mult | VCS 81,984 lanes |
| **`mlu_link_noc_router`** (`CUT_READY_LOOP=1`) | `36,708` / `76,513` | **`26,467` / `57,704`** | **`-24.6%`** | `32.56` | **`31.96`** | Ready loop cut | DC closed |
| **`mlu_mfu_dma_engine`** (No-Mult 2D Stride) | `4,121` / `10,919` | **`4,343` / `10,650`** | **`-2.5%`** | `29.03` | **`20.49`** | **`+41.7%` Fmax** | **`576 / 576` PASS** |
| **`mlu_bang_icu`** (64B Hazard) | `3,608` / `13,681` | **`4,087` / `15,711`** | `+14.8%` *(16× finer)* | `13.26` | **`13.12`** | **`+1.1%` faster** | `932 / 940` direct |
| **`mlu_cmd_processor`** (`IMEM=64, CMDQ=8`) | `52,837` / `136,099` | **`54,600` / `133,713`** | **`-1.8%`** | `16.15` | `16.29` | Parity | Bitwuzla PASS |
| **`mlu_reliable_pcs_link`** (4-Stream, WD=4) | `13,412` / `49,580` | **`13,418` / `49,559`** | Parity | `35.04` | **`34.90`** | Parity | **`2,762 / 2,762` PASS** |
| **`mlu_c2c_serdes_pcs`** (CRC-16 + Replay) | `6,461` / `23,199` | **`6,461` / `23,199`** | Parity | `12.84` | **`12.84`** | Parity | **`1,560 / 1,560` PASS** |
| **`mlu_tx_lifecycle_tracker`** (8-State Epoch) | `4,496` / `15,504` | **`5,429` / `15,816`** | `+2.0%` | `13.16` | `16.23` | Clean | **`1,049 / 1,049` PASS** |
| **`mlu_pmu_clock_gate`** (Dynamic PMU) | `1,514` / `4,191` | **`1,514` / `4,191`** | Parity | `13.65` | **`13.65`** | Parity | **`292 / 292` PASS** |
| **`mlu_reset_sync`** (DFT 2-Stage Sync) | *New Phase 2* | **`5` / `25`** | DFT Ready | — | **`2.14`** | `467 MHz` | **`3 / 3` PASS** |
| **`mlu_icg_cell`** (DFT Glitch-Free ICG) | *New Phase 2* | **`5` / `18`** | DFT Ready | — | **`2.05`** | `488 MHz` | **`2 / 2` PASS** |

### 6.2 ASAP7 7nm FinFET Primary Physical Signoff (9-Metal M1–M9 OpenROAD 0-DRC + OpenRCX SPEF + Direct 144-Macro `mlu_chip_top`)

Using the official OpenROAD **ASAP7 7nm FinFET RVT PDK** (9-metal `M1–M9`, isolated SS `0.63V/100°C` · TT `0.70V/0°C` · FF `0.77V/25°C` OpenSTA, `rcx_patterns.rules`, and `fakeram7_2048x39` 7nm hard SRAM macros), **6 core subsystems closed at 0-DRC + real 7nm OpenRCX SPEF**, **5 heavyweight subsystems closed through Post-CTS / `repair_design` / GRT 3-corner OpenSTA**, and the entire **`mlu_chip_top` (`2,043,115` stdcells + `144` 7nm macros = `0.7133 mm²`)** synthesized directly with **`0` `$_ALDFF_PN_` blackboxes**:

| Subsystem (`top`) | Stage | 7nm Area (`µm²` / `mm²`, Util) | Wire (`µm`) / Vias | DRC | SPEF | SS (`0.63V`) | TT (`0.70V`) | FF (`0.77V`) | Shrink vs. 130nm |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`pmu_clock_gate`** (`1.6k` cells) | **0-DRC + RCX** | `230` (`0.00023 mm²`, 41%) | `5,222` / `13,469` | **0** | `1.61 MB` | **`924 MHz`** | **`1.378 GHz`** (`1.02 mW`) | **`1.902 GHz`** | **98.3×** |
| **`bang_icu`** (64B, `6.5k` cells) | **0-DRC + RCX** | `993` (`0.00099 mm²`, 32%) | `30,738` / `61,975` | **0** | `8.29 MB` | **`575 MHz`** | **`766 MHz`** (`11.1 mW`) | **`933 MHz`** | **53.0×** |
| **`mfu_dma_engine`** (`6.4k` cells) | **0-DRC + RCX** | `820` (`0.00082 mm²`, 32%) | `33,015` / `64,343` | **0** | `8.66 MB` | **`495 MHz`** | **`652 MHz`** (`6.53 mW`) | **`795 MHz`** | — |
| **`tx_lifecycle_tracker`** (`13.0k`) | **0-DRC + RCX** | `1,754` (`0.00175 mm²`, 26%) | `57,974` / `130,714` | **0** | `17.54 MB` | **`415 MHz`** | **`564 MHz`** (`10.2 mW`) | **`699 MHz`** | **70.2×** |
| **`c2c_serdes_pcs`** (`15.0k` cells) | **0-DRC + RCX** | `1,999` (`0.00200 mm²`, 33%) | `76,017` / `142,891` | **0** | `19.59 MB` | **`272 MHz`** | **`395 MHz`** (`91.0 mW`) | **`530 MHz`** | — |
| **`sram_ecc_fakeram7`** (**2× macro**) | **0-DRC + RCX** | `7,744` (`0.00774 mm²`, 40%) | `48,814` / `55,694` | **0** | `7.38 MB` | **`257 MHz`** | **`377 MHz`** (`10.6 mW`) | **`505 MHz`** | **279.4×** |
| **`cmd_processor`** (`94.5k` cells) | **Post-CTS+GRT** | `11,567` (`0.01157 mm²`, 29%) | *GRT buffered* | — | — | **`563 MHz`** | **`748 MHz`** (`2.99 mW`) | **`912 MHz`** | — |
| **`link_noc_router`** (`38.9k` cells) | **Post-CTS+GRT** | `4,932` (`0.00493 mm²`, 30%) | *GRT buffered* | — | — | **`294 MHz`** | **`427 MHz`** (`16.3 mW`) | **`568 MHz`** | **73.2×** |
| **`reliable_pcs_link`** (`32.1k`) | **Post-CTS+GRT** | `4,157` (`0.00416 mm²`, 30%) | *GRT buffered* | — | — | **`226 MHz`** | **`335 MHz`** | **`459 MHz`** | — |
| **`tfu_fractal_mac`** (`128.6k`) | **Post-CTS+GRT** | `16,711` (`0.01671 mm²`, 32%) | *GRT buffered* | — | — | **`262 MHz`** | **`376 MHz`** (`137 mW`) | **`496 MHz`** | **75.5×** |
| **`vfu_sfu_pipe`** (`162.2k` cells) | **Post-CTS+GRT** | `20,521` (`0.02052 mm²`, 32%) | *GRT buffered* | — | — | `85 MHz` | `127 MHz` *(comb SFU)* | `173 MHz` | **83.6×** |

| Direct 7nm Hierarchical / Full-Die Top | `fakeram7_2048x39` Macros | ASAP7 Stdcells | 7nm Logic (`mm²`) | 7nm Hard SRAM (`mm²`) | **Total 7nm Silicon (`mm²`)** | Shrink vs. SG13G2 | `$_ALDFF_PN_` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mlu_mpu_shared_sram`** (8-Bank) | **16** (`128 KB`) | `115,060` | `0.01377` | `0.05366` | **`0.0674`** (`79.6%` SRAM) | **274.2×** | **0** |
| **`mlu_mpu_core`** | **16** (`128 KB`) | `116,853` | `0.01399` | `0.05366` | **`0.0677`** (`79.3%` SRAM) | **273.5×** | **0** |
| **`mlu_ipu_core`** (Full IPU Core) | **32** (`256 KB`) | `504,603` | `0.05738` | `0.10732` | **`0.1647`** (`65.2%` SRAM) | **236.7×** | **0** |
| **`mlu_chip_top`** (**Direct Full-Die**) | **144** (`1.15 MB`) | **`2,043,115`** | **`0.23034`** | **`0.48296`** | **`0.7133`** (`67.7%` SRAM) | **245.3×** | **0** |

### 6.3 Real Foundry Baseline: IHP SG13G2 130nm Hard SRAM Macros (`24 / 48 / 216` Macros) & Zero-Blackbox Synthesis

Every 72-bit SRAM bank instantiates **3 foundry IHP SG13G2 130nm hard SRAM macros** (`2× RM_IHPSG13_1P_8192x32_c4` + `1× RM_IHPSG13_1P_4096x16_c3_bm_bist` = `2.1374 mm²/bank`, full SS/TT/FF `.lib`/`.lef`/`.v`). Adding `opt_dff` eliminated all `$_ALDFF_PN_` blackboxes (**`0` blackboxes across every subsystem**):

| Subsystem (`top`) | Hard SRAM Macros | Phase 1 SG13G2 Stdcells / Logic | **Phase 2 SG13G2 Stdcells / Logic** | Logic Area Delta | Hard Macro Area | Total Silicon | `$_ALDFF_PN_` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`mlu_tfu_fractal_mac`** (`PIPELINE_EN=1`) | 0 | `462,683` / `4.731 mm²` | **`128,230` / `1.261 mm²`** | **`-73.3%` (3.75×)** | — | **`1.261 mm²`** | **0** |
| **`mlu_vfu_sfu_pipe`** (Zero-Divider) | 0 | `438,650` / `4.223 mm²` | **`167,709` / `1.715 mm²`** | **`-59.4%` (2.46×)** | — | **`1.715 mm²`** | **0** |
| **`mlu_ipu_core`** (Full IPU Core) | **48** | `1,075,949` / `10.134 mm²` | **`465,705` / `4.786 mm²`** | **`-52.8%` (`-5.35 mm²`)** | `34.198 mm²` | **`38.984 mm²`** (`87.7%` SRAM) | **0** |
| **`mlu_mpu_shared_sram`** (8-Bank SRAM) | **24** | `57,948` / `0.884 mm²` | **`118,796` / `1.385 mm²`** | *0-blackbox FFs* | `17.099 mm²` | **`18.484 mm²`** (`92.5%` SRAM) | **0** |
| **`mlu_mpu_core`** (Cluster Memory Core) | **24** | `125,293` / `1.206 mm²` | **`120,366` / `1.407 mm²`** | `-3.9%` cells | `17.099 mm²` | **`18.506 mm²`** (`92.4%` SRAM) | **0** |
| **Composed `mlu_chip_top`** (`4×IPU + 1×MPU`) | **216** | `~4.46M` / `~42.1 mm²` | **`~2.03M` / `~21.1 mm²`** | **`-49.9%` (`-21.0 mm²`)** | **`153.893 mm²`** | **`~175.0 mm²`** (`87.9%` SRAM) | **0** |

### 6.4 IHP SG13G2 Foundry 0-DRC OpenROAD PnR + OpenRCX SPEF + 3-Corner OpenSTA

| Subsystem (`top`) | Hard Macros | Area (`mm²`) | Wire (`µm`) / Vias | DRC | SPEF | SS (`1.08V/125°C`) | TT (`1.20V/25°C`) | FF (`1.32V/-40°C`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`sram_ecc_hardmacro`** (Phase 1 0-DRC) | **3 real** | `2.163` | `704,985` / `21,763` | **0** | `2.9 MB` | `53.68 ns` (`18.6 MHz`) | `33.12 ns` (`30.2 MHz`) / `1.53 mW` | `21.99 ns` (`45.5 MHz`) / `1.87 mW` |
| **`sram_ecc_hardmacro`** (`FULL_WORD_WRITE_ONLY=1`) | **3 real** | `2.178` | *0-blackbox 3-corner* | — | — | **`27.50 ns` (`36.4 MHz`, +95%)** | **`16.97 ns` (`58.9 MHz`, +95%) / `0.77 mW` (-50%)** | **`11.10 ns` (`90.1 MHz`, +98%) / `0.87 mW` (-53%)** |
| **`tx_lifecycle_tracker`** | 0 | `0.123` | `469,591` / `98,229` | **0** | `13 MB` | `8.37 ns` (`119.5 MHz`) | `6.48 ns` (`154.3 MHz`) | **`5.39 ns` (`185.5 MHz`, 0 WNS)** |
| **`bang_icu`** (Phase 1 0-DRC) | 0 | `0.053` | `176,577` / `34,910` | **0** | `4.5 MB` | `11.80 ns` (`84.7 MHz`) | `8.40 ns` (`119.0 MHz`) | `6.40 ns` (`156.3 MHz`) |
| **`pmu_clock_gate`** (Phase 2 0-Blackbox) | 0 | `0.023` | `46,668` / `9,392` | **0** | `1.2 MB` | `6.75 ns` (`148.1 MHz`) | **`4.75 ns` (`210.5 MHz`, +1.25 ns)** | **`3.64 ns` (`274.7 MHz`, +2.36 ns)** |

### 6.5 Segregated Commercial Multi-Cluster Scaling & Academic/Patent Parity

- **Commercial 16–24 Cluster Die Projection** (full derivation in [`docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md`](docs/CAMBRICON_FULLSTACK_PPA_VERIFICATION_REPORT.md)): Anchored on our directly synthesized 7nm `mlu_chip_top` (`0.7133 mm²`, `2.04M` cells, `144` hard macros), scaling to 16–24 commercial clusters with wider TFU arrays, 64–128 MB SRAM, and HBM/PCIe/MLU-Link PHYs projects `480–660 mm²` (`512 TOPS` INT8 / `688 TFLOPS` FP8, `512+ GB/s` MLU-Link).
- **Literature, Patent & Commercial Parity Reports**:
  - **10 ICT-CAS Papers (`ASPLOS'14`–`MICRO'24`) & 6 CN Patents (`CN117744724A`, `CN110490315A`, `CN109740739A`, `CN105825225B`, `CN106203647B`, `CN111680778B`)**: [`docs/LITERATURE_PATENT_BENCHMARK_AUDIT.md`](docs/LITERATURE_PATENT_BENCHMARK_AUDIT.md)
  - **Cycle-Accurate Verilator AI Kernels (ResNet-50, Cambricon-Q, Cambricon-LLM, OAM AllReduce; `<1.7%` energy error)**: [`docs/BENCHMARK_SIMULATION_PARITY_REPORT.md`](docs/BENCHMARK_SIMULATION_PARITY_REPORT.md)
  - **Detailed Gap Closure Audit & Dual-Foundry (ASAP7/Sky130) Archive**: [`docs/MLU_ARCH_GAP_AUDIT.md`](docs/MLU_ARCH_GAP_AUDIT.md), [`synth/PPA_SUMMARY.md`](synth/PPA_SUMMARY.md)

---

## 7. Repository Layout, Quick Start, Roadmap & License | 目录结构、复现与路线图

### 7.1 Repository Directory Structure

```text
cambricon-mlu-arch/
├── rtl/                  # 33 synthesizable SystemVerilog RTL modules + mlu_pkg.sv (34 files)
├── sram_ip/              # (72,64) Hsiao SECDED ECC + Real IHP SG13G2 hard-macro wrapper (2 files)
├── compiler/             # 128-bit BANG ISA assembler, allocator, fixed-point oracle & Transformer compiler
├── models/               # End-to-end MLP-3L, 2D-CNN, INT4-Quant & 4-Chip Transformer builder & verifier
├── uvm_tb/
│   ├── vcs/              # 15 Synopsys VCS + UVM 1.2 suites (61 tests) + real_models_{1,4}chip + run.py
│   ├── uvm_*/            # 10 legacy Accellera UVM 2020.3.1 Verilator suites + 500k-cycle soak
│   └── gls_asap7_sim/    # 5,000-cycle post-synthesis ASAP7 7nm gate-level lockstep simulation
├── formal/               # 17 SymbiYosys + Bitwuzla proofs, 12 ASAP7 gate-equiv miters & 20-mutant suite
├── scripts/              # Synopsys DC/Formality, OpenROAD SG13G2 PnR/OpenRCX/3-corner STA & golden verifiers
├── arch_model/           # Python bit-exact BANG ISA & Cambricon-LLM/Q/S golden architectural simulator
├── benchmarks/           # Cycle-accurate Verilator RTL AI workload kernels & MLU590/MLU690 TOPS/W profiler
├── synth/                # ASAP7 7nm & SkyWater 130nm synthesis scripts, netlists & PPA summaries
├── energy_ppa/           # CMOS 65nm->7nm energy scaling & 10-paper/6-patent/5-MLU parity verifier
├── docs/                 # Architecture spec, Gap audit, Full-stack PPA signoff, GLS & literature reports
├── results/              # Merged coverage closure reports, annotated RTL & JSON verification audits
├── Makefile              # Unified one-click targets for lint, VCS, models, formal, DC/FM & OpenROAD
└── run_master_audit.py   # Automated 35-module lint & cross-document consistency auditor
```

### 7.2 Quick-Start Reproduction Commands

```bash
# 1. Zero-warning Verilator -Wall audit across all 35 synthesizable RTL & SRAM modules
make lint

# 2. Default open-source quick verification (Lint + Python Golden Model + Literature Parity + Audit)
make all

# 3. Compile real MLP-3L, 2D-CNN, INT4-Quant & 4-Chip Transformer BANG binaries (Python + PyTorch)
make models

# 4. Run full 15-suite Synopsys VCS + UVM 1.2 regression (61 test cases)
make vcs

# 5. Run SymbiYosys + Bitwuzla bounded formal & cover proofs (axi4_bridge, tfu_pipelined, etc.)
make sby-formal

# 6. Run Synopsys DC synthesis & SVF-guided Formality RTL-vs-Gate Equivalence (12 commercial blocks)
make dc-fm

# 7. Run ASAP7 7nm 9-metal OpenROAD PnR + OpenRCX SPEF + 3-corner STA & 144-macro full-die STA
make openroad-asap7
make asap7-top-sta

# 8. Run IHP SG13G2 130nm real foundry OpenROAD PnR + OpenRCX SPEF + hierarchical hard-SRAM STA
make openroad-sg13
make top-sta

# 9. Legacy Phase-0 open-source suites (Accellera UVM, ASAP7 gate-equiv, GLS, 20-mutant, 500k soak)
make uvm && make formal && make gate-equiv && make gls && make mutate && make soak
```

### 7.3 Roadmap Toward Production Tape-Out

- **Completed (Phase 1 + Phase 2 + ASAP7 7nm Dual-PDK Signoff)**: DFT reset-sync & ICG cells, 35/35 zero-warning RTL, 0 `$_ALDFF_PN_` blackboxes, ARM AXI4-Lite/AXI4 Master SoC bridge, shared-array 2-stage pipelined TFU, zero-divider VFU, Dual-Pipe concurrent DMA, 64B hazard ICU, `FULL_WORD_WRITE_ONLY=1` hard-SRAM loop break, 4/8/16-stream & 4/8-node 7-op CNCL fault-tolerant collectives, 5 real AI models bit-exact vs PyTorch, 17/17 Bitwuzla Formal, 7/7 Formality EC, **ASAP7 7nm 6-block 0-DRC PnR + 144-macro direct full-die `mlu_chip_top` (`0.7133 mm²`)**, and **IHP SG13G2 130nm real foundry 0-DRC PnR + 216-macro silicon baseline**.
- **Next Engineering Milestones (Phase 3)**:
  1. **Multi-Stage Pipelined VFU/SFU & 16×16 / 32×32 Systolic TFU**: Pipeline the remaining Stage-1 VFU transcendental paths (Exp/Rsqrt) to match TFU/ICU clock targets (`≥ 1.5 GHz` @ 7nm) and scale tile geometry with FP32 hardware accumulation.
  2. **Full-Chip Multi-Domain CDC / UPF / Scan-Chain Insertion**: Formal SpyGlass/JasperGold CDC signoff across PCIe/HBM/SerDes clock domains, IEEE 1801 UPF power-domain verification, and full-chip ATPG scan stitching.
  3. **Hierarchical Advanced-Node Macro PnR & MLIR/TorchInductor Backend**: 8+ metal hierarchical physical closure for `mlu_ipu_core` / `mlu_chip_top` and automated PyTorch FX / TorchInductor → BANG ISA lowering for full multi-layer LLMs.

---

## License | 开源协议

Released under the [Apache License 2.0](LICENSE). Intended for open-source silicon research, AI accelerator microarchitecture study, formal verification, and hardware/software co-design education.
