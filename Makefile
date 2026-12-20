# ==============================================================================
# Cambricon Siyuan 590 / 690 (MLUarch05 / MLUarch06 & Cambricon-LLM/Q/S)
# Top-Level Build, Verification, Real AI Model, Formal & Physical PPA Makefile
# ==============================================================================

SHELL := /bin/bash
PYTHON ?= python3
VERILATOR ?= verilator
YOSYS ?= yosys
VCS_JOBS ?= 2

UVM_SUITES := \
	uvm_sram_nram_wram \
	uvm_bang_icu_pmu \
	uvm_tfu_sparse_quant \
	uvm_vfu_llm_ops \
	uvm_mfu_dma_decomp \
	uvm_mlu_link_noc \
	uvm_mtp_cluster \
	uvm_mlu_chip_top \
	uvm_4chip_allreduce \
	uvm_cambricon_llm_kv

VCS_CORE_SUITES := \
	axi4_commercial_soc \
	prog_soc_ctrl \
	digits_int8 \
	vfu_operators \
	torch_vfu \
	dma_pair \
	dma_multi_stream \
	dma_multi8 \
	dma_multi16 \
	coll_fabric4 \
	coll_fabric8 \
	mlu_chip_memory_arch \
	mlu_bcast_receive \
	mpu_tx_hold \
	mlu_oam_packets

SBY_FORMAL_SUITES := \
	tx_lifecycle \
	reliable_link \
	coll_barrier \
	cmd_processor \
	axi4_bridge \
	tfu_pipelined

.PHONY: all help lint golden vcs models sby-formal dc-fm openroad-asap7 asap7-top-sta \
        openroad-sg13 top-sta uvm formal gate-equiv gls mutate soak benchmarks synth parity audit clean

all: lint golden parity audit

help:
	@echo "================================================================================"
	@echo " Cambricon Siyuan 590/690 (MLUarch05/06) Commercial RTL & Full-Stack Suite"
	@echo "================================================================================"
	@echo "  make lint          - Verilator -Wall zero-warning lint across all 35 RTL modules"
	@echo "  make golden        - Python bit-exact BANG ISA & Cambricon-LLM/Q/S Golden Model"
	@echo "  make vcs           - Synopsys VCS + UVM 1.2 15-suite regression (61 tests)"
	@echo "  make models        - Build & verify MLP/CNN/INT4/4-Chip Transformer bundles"
	@echo "  make sby-formal    - SymbiYosys + Bitwuzla bounded formal & cover proofs"
	@echo "  make dc-fm         - Synopsys DC synthesis + Formality SVF RTL-vs-Gate EC"
	@echo "  make openroad-asap7 - ASAP7 7nm 9-metal OpenROAD PnR + OpenRCX SPEF + 3-corner STA"
	@echo "  make asap7-top-sta - ASAP7 7nm FakeRAM7 (16/32/144 macros) IPU/MPU/Chip 3-corner STA"
	@echo "  make openroad-sg13 - IHP SG13G2 130nm foundry OpenROAD PnR + OpenRCX + 3-corner STA"
	@echo "  make top-sta       - IHP SG13G2 24/48 hard-SRAM-macro 3-corner OpenSTA"
	@echo "  make uvm           - Legacy 10 Accellera UVM 2020.3.1 Verilator suites"
	@echo "  make formal        - Legacy 10 Yosys SAT/BMC RTL formal suites"
	@echo "  make gate-equiv    - Legacy 12-module ASAP7 7nm gate-level SAT miters"
	@echo "  make gls           - Legacy 5,000-cycle ASAP7 7nm gate-level simulation"
	@echo "  make mutate        - 20-mutant adversarial fault-injection campaign"
	@echo "  make soak          - 500,000-cycle full-chip randomized BANG ISA soak test"
	@echo "  make benchmarks    - Cycle-accurate Verilator RTL workloads & TOPS/W profiler"
	@echo "  make synth         - Yosys ASAP7 7nm + SkyWater 130nm synthesis"
	@echo "  make parity        - CMOS energy scaling & 10-paper/6-patent/MLU590-690 parity"
	@echo "  make audit         - Automated regression & consistency auditor"
	@echo "  make clean         - Remove local simulation build caches"
	@echo "================================================================================"

lint:
	@echo "[LINT] Auditing all 35 SystemVerilog RTL modules with Verilator -Wall..."
	@$(PYTHON) run_master_audit.py --lint-all

golden:
	@echo "[GOLDEN] Running Python bit-exact BANG ISA & Cambricon-LLM/Q/S Golden Model..."
	@$(PYTHON) arch_model/test_cambricon_golden.py

vcs:
	@echo "[VCS-UVM] Running 15 Synopsys VCS + UVM 1.2 suites (61 test cases, --jobs $(VCS_JOBS))..."
	@$(PYTHON) -B uvm_tb/vcs/run.py $(VCS_CORE_SUITES) --out build/vcs_full --jobs $(VCS_JOBS)

models:
	@echo "[MODELS] Compiling real MLP-3L, 2D-CNN, INT4-Quant & 4-Chip Transformer BANG binaries..."
	@$(PYTHON) models/build_and_verify_models.py --build build/models_built

sby-formal:
	@echo "[SBY-FORMAL] Running SymbiYosys + Bitwuzla bounded model checking & covers..."
	@for s in $(SBY_FORMAL_SUITES); do \
		echo "  --> formal/$$s"; \
		bash formal/$$s/run.sh build/formal_$$s; \
	done

dc-fm:
	@echo "[DC+FORMALITY] Running Synopsys DC synthesis & SVF-guided Formality EC (12 blocks)..."
	@bash scripts/run_dc_fm_cambricon.sh build/dc_fm

openroad-asap7:
	@echo "[OPENROAD-ASAP7-7NM] Running ASAP7 7nm 9-metal PnR + OpenRCX SPEF + 3-corner OpenSTA..."
	@bash scripts/run_openroad_asap7_cambricon.sh build/openroad_asap7

asap7-top-sta:
	@echo "[ASAP7-7NM-TOP] Running ASAP7 7nm FakeRAM7 (16/32/144 macros) IPU/MPU/Chip 3-corner STA..."
	@bash scripts/run_asap7_top_sta.sh build/asap7_top_sta

openroad-sg13:
	@echo "[OPENROAD-SG13G2] Running IHP SG13G2 PnR + OpenRCX SPEF + 3-corner OpenSTA..."
	@bash scripts/run_openroad_sg13_cambricon.sh build/openroad_sg13

top-sta:
	@echo "[TOP-STA] Running hierarchical real-hard-SRAM-macro SG13G2 3-corner OpenSTA..."
	@bash scripts/run_sg13_top_sta.sh build/sg13_top_sta

uvm:
	@echo "[UVM] Executing all 10 Accellera UVM 2020.3.1 verification suites..."
	@for suite in $(UVM_SUITES); do \
		echo "  --> Running $$suite..."; \
		(cd uvm_tb/$$suite && bash run_$${suite}.sh); \
	done
	@$(PYTHON) results/parse_coverage.py

formal:
	@echo "[FORMAL] Running Yosys SAT/BMC RTL formal verification suites (10/10)..."
	@bash formal/run_stage9_formal.sh
	@bash formal/run_stage10_formal.sh
	@cd formal && $(YOSYS) -s prove_4chip_oam_node.ys > formal_4chip_oam_node.log 2>&1
	@cd formal && $(YOSYS) -s prove_cambricon_llm_kv.ys > formal_cambricon_llm_kv.log 2>&1

gate-equiv:
	@echo "[GATE-EQUIV] Proving 12-module ASAP7 7nm Gate-Level Netlist vs. RTL Equivalence..."
	@bash formal/run_stage15_gate_equiv.sh

gls:
	@echo "[GLS] Running 5,000-cycle post-synthesis ASAP7 7nm Gate-Level Netlist Simulation..."
	@bash uvm_tb/gls_asap7_sim/run_gls_asap7.sh

mutate:
	@echo "[MUTATION] Running 20-mutant adversarial formal & UVM fault-injection suite..."
	@$(PYTHON) formal/mutation_testing/run_20_mutants.py

soak:
	@echo "[SOAK] Running 500,000-cycle full-chip randomized stress test..."
	@cd uvm_tb/uvm_soak_500k && bash run_soak_500k.sh

benchmarks:
	@echo "[BENCHMARKS] Running cycle-accurate RTL AI workloads & full-chip TOPS/W simulator..."
	@if command -v $(VERILATOR) >/dev/null 2>&1; then \
		bash benchmarks/rtl_Verilator_bench/run_rtl_workloads.sh; \
	fi
	@$(PYTHON) benchmarks/run_cambricon_workload_benchmarks.py

synth:
	@echo "[SYNTH] Running dual-foundry (ASAP7 7nm + SkyWater 130nm) ASIC synthesis..."
	@bash synth/run_synth_all.sh
	@bash synth/run_refresh_36.sh

parity:
	@echo "[PARITY] Auditing CMOS energy scaling, 10 ICT-CAS papers, 6 CN patents & MLU590/690 specs..."
	@$(PYTHON) energy_ppa/cambricon_energy_efficiency_model.py
	@$(PYTHON) energy_ppa/verify_literature_patent_parity.py

audit:
	@echo "[AUDIT] Running Master Quantitative Audit..."
	@$(PYTHON) run_master_audit.py

clean:
	@echo "[CLEAN] Removing local simulation build caches..."
	@rm -rf build obj_dir obj_dir_* obj_stage* uvm_tb/obj_stage* uvm_tb/*/obj_dir uvm_tb/*/build formal/mutation_testing/work*
